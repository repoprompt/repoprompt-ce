import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptVCS
import XCTest

private let issue863GateWatchdogNanoseconds: UInt64 = 5_000_000_000

final class AgentSessionDataServiceLoadRepairDeletionTests: XCTestCase {
    private struct RenamedTarget: AgentSessionWorkspaceTarget {
        let id: UUID
        let name = "Renamed"
        let isEphemeral = false
        let customStoragePath: URL? = nil
        let registeredDocumentURL: URL?
    }

    func testMalformedCodexWindowFieldsDoNotBlockFullOrHeaderDecode() throws {
        let saved = AgentSession(name: "Keep this chat", codexConversationID: "kept-thread")
        let bytes = try JSONEncoder().encode(saved)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        json["codexContextWindowSelection"] = 123
        json["codexWindowResumeThreadID"] = false
        let data = try JSONSerialization.data(withJSONObject: json)
        let full = try JSONDecoder().decode(AgentSession.self, from: data)
        let header = try JSONDecoder().decode(AgentSessionDataService.AgentSessionHeader.self, from: data)
        XCTAssertEqual(full.codexConversationID, saved.codexConversationID)
        XCTAssertEqual(header.codexConversationID, saved.codexConversationID)
        XCTAssertNil(full.codexContextWindowSelection)
        XCTAssertNil(full.codexWindowResumeThreadID)
        XCTAssertNil(header.codexContextWindowSelection?.value)
        XCTAssertNil(header.codexWindowResumeThreadID?.value)
    }

    func testRegisteredSessionSurvivesRenameAndConflictingSiblingIsNeverOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-Original-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        let target = RenamedTarget(id: id, registeredDocumentURL: document)
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        let session = AgentSession(workspaceID: id, name: "Original")
        let filename = "AgentSessions/AgentSession-\(session.id).json"
        let canonical = directory.appendingPathComponent(filename)
        let sibling = root.appendingPathComponent("Workspace-Renamed-\(id)").appendingPathComponent(filename)
        try FileManager.default.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["id": id]).write(to: document)
        let original = try JSONEncoder().encode(session)
        try original.write(to: canonical)
        let projection = try await service.readSavedConversationProjection(id: session.id, for: target)
        XCTAssertEqual(projection?.name, "Original")
        XCTAssertEqual(try Data(contentsOf: canonical), original)
        let loaded = try await service.loadAgentSession(id: session.id, for: target)
        XCTAssertEqual(loaded?.name, "Original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sibling.deletingLastPathComponent().path))
        try FileManager.default.createDirectory(at: sibling.deletingLastPathComponent(), withIntermediateDirectories: true)
        var other = session
        other.name = "Divergent"
        let divergent = try JSONEncoder().encode(other)
        try divergent.write(to: sibling)
        let before = try Data(contentsOf: canonical)
        do {
            _ = try await service.readSavedConversationProjection(id: session.id, for: target)
            XCTFail("Conflicting history was exported")
        } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
        do {
            _ = try await service.loadAgentSession(id: session.id, for: target)
            XCTFail("Conflicting history was presented")
        } catch {}
        do {
            _ = try await service.saveAgentSession(session, for: target)
            XCTFail("Conflicting history was overwritten")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: sibling), divergent)
        XCTAssertEqual(try Data(contentsOf: canonical), before)
    }

    func testRawHistoryVetoesAccessAndLateAbsenceWithoutBecomingASaveTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        for (name, sanitized) in [("B/C", "B_C"), (" Edge ", "Edge")] {
            let id = UUID()
            let directory = root.appendingPathComponent("Workspace-\(sanitized)-\(id)")
            let document = directory.appendingPathComponent("workspace.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(["id": id]).write(to: document)
            let target = AgentSessionWorkspaceDescriptor(id: id, name: name, registeredDocumentURL: document)
            let location = WorkspaceSessionLocation(target, root: root)
            let session = AgentSession(workspaceID: id, name: "Registered")
            let filename = "AgentSessions/AgentSession-\(session.id).json"
            let canonical = directory.appendingPathComponent(filename)
            let raw = root.appendingPathComponent("Workspace-\(name)-\(id)")
            let other = raw.appendingPathComponent(filename)
            XCTAssertTrue(service.confirmsMissingSavedConversation(id: session.id, location: location))
            XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
            let bytes = try JSONEncoder().encode(session)
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: other)
            XCTAssertFalse(service.confirmsMissingSavedConversation(id: session.id, location: location))
            do {
                _ = try await service.readSavedConversationProjection(id: session.id, for: target)
                XCTFail("A historical transcript must not become the export source")
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
            do {
                _ = try await service.saveAgentSession(session, for: target)
                XCTFail("A historical transcript must not be shadowed")
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
            XCTAssertEqual(try Data(contentsOf: other), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: canonical.path))
            let chats = raw.appendingPathComponent("Chats")
            XCTAssertFalse(try location.hasSecondaryFolder("Chats"))
            try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: false)
            XCTAssertTrue(try location.hasSecondaryFolder("Chats"))
            let chat = "ChatSession-\(UUID()).json"
            try location.validate(folder: "Chats", filename: chat)
            try Data().write(to: chats.appendingPathComponent(chat))
            XCTAssertThrowsError(try location.validate(folder: "Chats", filename: chat)) { error in
                guard case WorkspaceSessionLocation.Failure.conflictingHistory = error else { return XCTFail("Unexpected failure: \(error)") }
            }
        }
    }

    func testNewCustomWorkspaceCannotUsePriorOwnersCachedDestination() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let document = folder.appendingPathComponent("workspace.json")
        let initial = AgentSessionWorkspaceDescriptor(id: UUID(), name: "First", customStoragePath: folder, registeredDocumentURL: document)
        let replacement = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Next", customStoragePath: folder, registeredDocumentURL: document)
        let service = AgentSessionDataService()
        try JSONEncoder().encode(["id": initial.id]).write(to: document)
        let session = AgentSession(workspaceID: initial.id, name: "First")
        let file = try await service.saveAgentSession(session, for: initial)
        let original = try Data(contentsOf: file)
        try JSONEncoder().encode(["id": replacement.id]).write(to: document, options: .atomic)
        var other = session
        other.workspaceID = replacement.id
        other.name = "Next"
        do {
            _ = try await service.saveAgentSession(other, for: replacement)
            XCTFail("New owner reused the previous workspace's cached destination")
        } catch WorkspaceSessionLocation.Failure.unavailable {}
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testQueuedSaveAndReadRejectReusedRegistrationUntilOwnerReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-Original-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        let target = AgentSessionWorkspaceDescriptor(RenamedTarget(id: id, registeredDocumentURL: document))
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(["id": id]).write(to: document)
        let session = AgentSession(workspaceID: id, name: "First")
        let canonical = try await service.saveAgentSession(session, for: target)
        XCTAssertEqual(canonical.deletingLastPathComponent().deletingLastPathComponent().path, directory.standardizedFileURL.path)
        let original = try Data(contentsOf: canonical)
        let replacement = try JSONEncoder().encode(["id": UUID()])
        await service.test_setBeforeSessionWriteHook { _ in try? replacement.write(to: document, options: .atomic) }
        var next = session
        next.name = "Would overwrite a different workspace"
        do {
            _ = try await service.saveAgentSession(next, for: target)
            XCTFail("Queued save followed a reused registration")
        } catch WorkspaceSessionLocation.Failure.unavailable {}
        await service.test_setBeforeSessionWriteHook(nil)
        XCTAssertEqual(try Data(contentsOf: canonical), original)
        do {
            _ = try await service.readSavedConversationProjection(id: session.id, for: target)
            XCTFail("Read trusted a stale workspace registration")
        } catch WorkspaceSessionLocation.Failure.unavailable {}
        try JSONEncoder().encode(["id": id]).write(to: document, options: .atomic)
        _ = try await service.saveAgentSession(next, for: target)
        XCTAssertNotEqual(try Data(contentsOf: canonical), original)
    }

    func testSessionMigrationRejectsConflictingHistoryCreatedAfterPreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        func target() throws -> RenamedTarget {
            let id = UUID()
            let directory = root.appendingPathComponent("Workspace-Original-\(id)")
            let document = directory.appendingPathComponent("workspace.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(["id": id]).write(to: document)
            return RenamedTarget(id: id, registeredDocumentURL: document)
        }
        let source = try target(), destination = try target()
        let session = AgentSession(workspaceID: source.id, name: "Retired session")
        let saved = try await service.saveAgentSession(session, for: source)
        let before = try Data(contentsOf: saved)
        let pending = try await service.prepareWorkspaceSessionRehome(from: source, to: destination)
        let batch = try XCTUnwrap(pending)
        let copy = try XCTUnwrap(batch.copies.first)
        let sibling = root.appendingPathComponent("Workspace-Renamed-\(destination.id)/AgentSessions")
            .appendingPathComponent(saved.lastPathComponent)
        try FileManager.default.createDirectory(at: sibling.deletingLastPathComponent(), withIntermediateDirectories: true)
        try before.write(to: sibling)
        do {
            try await service.commitWorkspaceSessionRehome(batch)
            XCTFail("A second history appeared between planning and commit")
        } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.destinationURL.path))
        XCTAssertEqual(try Data(contentsOf: saved), before)
        XCTAssertEqual(try Data(contentsOf: sibling), before)
        try FileManager.default.removeItem(at: sibling)
        try await service.commitWorkspaceSessionRehome(batch)
        let restored = try await service.readSavedConversation(id: session.id, for: destination)
        XCTAssertEqual(restored?.workspaceID, destination.id)
        XCTAssertEqual(restored?.name, session.name)

        // A byte-for-byte match no longer belongs to the batch after its directory is reassigned.
        let destinationDocument = try XCTUnwrap(destination.registeredDocumentURL)
        let sourceDocument = try XCTUnwrap(source.registeredDocumentURL)
        let index = batch.destinationFolder.appendingPathComponent("AgentSessionIndex.json")
        let sentinel = Data("new owner".utf8)
        try JSONEncoder().encode(["id": UUID()]).write(to: destinationDocument, options: .atomic)
        try sentinel.write(to: index, options: .atomic)
        let unresolved = await service.rollbackWorkspaceSessionRehome(batch)
        XCTAssertEqual(unresolved, [copy.destinationURL])
        XCTAssertEqual(try Data(contentsOf: copy.destinationURL), copy.data)
        XCTAssertEqual(try Data(contentsOf: index), sentinel)

        // Once only the source has changed, the destination is ours to withdraw.
        try JSONEncoder().encode(["id": destination.id]).write(to: destinationDocument, options: .atomic)
        try JSONEncoder().encode(["id": UUID()]).write(to: sourceDocument, options: .atomic)
        let remaining = await service.rollbackWorkspaceSessionRehome(batch)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.destinationURL.path))
        XCTAssertEqual(try Data(contentsOf: saved), before)

        // The registered owner is unchanged, but another writer replaced the exact bytes.
        try JSONEncoder().encode(["id": source.id]).write(to: sourceDocument, options: .atomic)
        try await service.commitWorkspaceSessionRehome(batch)
        try copy.data.write(to: copy.destinationURL, options: .atomic)
        let republished = await service.rollbackWorkspaceSessionRehome(batch)
        XCTAssertEqual(republished, [copy.destinationURL])
        XCTAssertEqual(try Data(contentsOf: copy.destinationURL), copy.data)
    }

    func testQueuedRegisteredWriteRejectsNewConflictAndSecondaryOnlyHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-Original-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        let target = AgentSessionWorkspaceDescriptor(RenamedTarget(id: id, registeredDocumentURL: document))
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(["id": id]).write(to: document)
        let session = AgentSession(workspaceID: id, name: "First")
        let canonical = try await service.saveAgentSession(session, for: target)
        XCTAssertEqual(canonical.deletingLastPathComponent().deletingLastPathComponent().path, directory.standardizedFileURL.path)
        let original = try Data(contentsOf: canonical)
        let other = root.appendingPathComponent("Workspace-Renamed-\(id)/AgentSessions")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let sibling = other.appendingPathComponent(canonical.lastPathComponent)
        var next = session
        next.name = "Second"
        let conflict = try JSONEncoder().encode(next)
        await service.test_setBeforeSessionWriteHook { _ in try? conflict.write(to: sibling) }
        do {
            _ = try await service.saveAgentSession(next, for: target)
            XCTFail("Queued write ignored a new conflict")
        } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
        XCTAssertEqual(try Data(contentsOf: canonical), original)
        XCTAssertEqual(try Data(contentsOf: sibling), conflict)
        await service.test_setBeforeSessionWriteHook(nil)
        try FileManager.default.removeItem(at: canonical)
        do {
            _ = try await service.saveAgentSession(session, for: target)
            XCTFail("Secondary-only history must not be shadowed")
        } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: canonical.path))
        XCTAssertEqual(try Data(contentsOf: sibling), conflict)
    }

    func testLoadRepairRechecksSiblingAndRejectsRedirectedStorage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-Original-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        let target = RenamedTarget(id: id, registeredDocumentURL: document)
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        let legacy = AgentSession(serializationVersion: 1, workspaceID: id)
        let filename = "AgentSession-\(legacy.id).json"
        let folder = directory.appendingPathComponent("AgentSessions")
        let secondary = root.appendingPathComponent("Workspace-Renamed-\(id)/AgentSessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondary, withIntermediateDirectories: true)
        try JSONEncoder().encode(["id": id]).write(to: document)
        let file = folder.appendingPathComponent(filename)
        let original = try JSONEncoder().encode(legacy)
        try original.write(to: file)
        let other = secondary.appendingPathComponent(filename)
        await service.test_setBeforeLoadRepairWriteHook { _ in try? original.write(to: other) }
        do {
            _ = try await service.loadAgentSession(id: legacy.id, for: target)
            XCTFail("A suspended repair must not split two identical copies")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: other), original)
        await service.test_setBeforeLoadRepairWriteHook(nil)
        // Simulate offline archival of the secondary outside the active namespace.
        try FileManager.default.moveItem(at: secondary, to: root.appendingPathComponent("Backup"))
        let recovered = try await service.loadAgentSession(id: legacy.id, for: target)
        XCTAssertEqual(recovered?.id, legacy.id)
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Held"))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root.appendingPathComponent("Backup"))
        do {
            _ = try await service.saveAgentSession(legacy, for: target)
            XCTFail("Redirected session directory accepted")
        } catch WorkspaceSessionLocation.Failure.unavailable {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Backup").appendingPathComponent(filename)), original)
    }

    func testSessionSaveReservesWriterBeforeEncodingAndKeepsEarlierReceiptOnFailure() async throws {
        let service = AgentSessionDataService()
        let workspace = makeTemporaryWorkspace()
        let root = try XCTUnwrap(workspace.customStoragePath)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = AgentSession(workspaceID: workspace.id, name: "Committed")
        let file = try await service.saveAgentSession(session, for: workspace)
        let gate = Issue863TestAsyncGate()
        let watchdog = makeGateWatchdog(for: gate)
        defer { watchdog.cancel() }
        await service.test_setBeforeSessionWriteHook { _ in await gate.wait() }
        let first = Task {
            var snapshot = session
            snapshot.name = "First"
            return try await service.saveAgentSession(snapshot, for: workspace, durability: .requireOwnCommit)
        }
        guard await gate.waitUntilEntered() else {
            _ = await first.result
            return XCTFail("First save did not reach the writer")
        }

        // A non-finite date makes encoding fail. Even that failure must be ordered
        // behind the first write, never bypassing the per-file writer.
        let second = Task {
            var snapshot = session
            snapshot.name = "Unencodable"
            snapshot.lastRunStartedAt = Date(timeIntervalSinceReferenceDate: .infinity)
            return try await service.saveAgentSession(snapshot, for: workspace, durability: .requireOwnCommit)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await service.test_pendingSessionWriteCount(for: file) < 2, ContinuousClock.now < deadline {
            await Task.yield()
        }
        let queuedCount = await service.test_pendingSessionWriteCount(for: file)
        await gate.open()
        let committed = try await first.value
        XCTAssertEqual(queuedCount, 2)
        XCTAssertEqual(committed, file)
        do {
            _ = try await second.value
            XCTFail("Invalid date must fail encoding")
        } catch EncodingError.invalidValue {}
        XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file)).name, "First")
        let metadata = try await service.fastMetadataRecordsIfAvailable(for: workspace)
        XCTAssertEqual(metadata?.records.map(\.name), ["First"])
    }

    func testStubRepairCannotOverwriteANewerCommittedSave() async throws {
        let service = AgentSessionDataService()
        let workspace = makeTemporaryWorkspace()
        let root = try XCTUnwrap(workspace.customStoragePath)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let file = try await seedLegacySession(service: service, workspace: workspace, sessionID: id)
        try await removeMetadataIndex(for: service, nextTo: file)
        let newer = AgentSession(id: id, workspaceID: workspace.id, name: "New transcript")
        await service.test_setBeforeLoadRepairWriteHook { [weak service] _ in
            do {
                _ = try await service?.saveAgentSession(newer, for: workspace, durability: .requireOwnCommit)
            } catch {
                XCTFail("Newer save failed: \(error)")
            }
        }
        _ = try await service.loadAgentSessionStub(from: file, recoverMissingMetadata: true, persistRecoveredMetadata: true)
        await service.test_setBeforeLoadRepairWriteHook(nil)
        XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file)).name, newer.name)
        let metadata = try await service.fastMetadataRecordsIfAvailable(for: workspace)
        XCTAssertEqual(metadata?.records.map(\.name), [newer.name])
    }

    func testStaleLoadRepairCannotDisplaceQueuedSave() async throws {
        let workspace = makeTemporaryWorkspace()
        let root = try XCTUnwrap(workspace.customStoragePath)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = AgentSessionDataService()
        let legacy = AgentSession(serializationVersion: 1, workspaceID: workspace.id)
        let file = try await service.saveAgentSession(legacy, for: workspace)
        try JSONEncoder().encode(legacy).write(to: file)
        let gate = Issue863TestAsyncGate()
        let watchdog = makeGateWatchdog(for: gate)
        defer { watchdog.cancel() }
        await service.test_setBeforeSessionWriteHook { _ in await gate.wait() }
        func save(_ name: String) async throws {
            var session = legacy
            session.name = name
            _ = try await service.saveAgentSession(session, for: workspace)
        }
        let first = Task { try await save("First") }
        guard await gate.waitUntilEntered() else { return XCTFail("First save did not start") }
        let second = Task { try await save("Second") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await service.test_pendingSessionWriteCount(for: file) < 2 {
            guard ContinuousClock.now < deadline else { return XCTFail("Second save did not queue") }
            await Task.yield()
        }
        // On the broken writer the repair becomes waiter three. A refused repair returns immediately.
        let release = Task {
            while !Task.isCancelled, await service.test_pendingSessionWriteCount(for: file) < 3 {
                await Task.yield()
            }
            await gate.open()
        }
        _ = try? await service.loadAgentSession(id: legacy.id, for: workspace)
        release.cancel()
        await release.value
        _ = await first.result
        _ = await second.result
        XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file)).name, "Second")
    }

    func testLoadReconciliationDoesNotResurrectAfterDeletion() async throws {
        let service = AgentSessionDataService()
        let workspace = makeTemporaryWorkspace()
        let storageURL = try XCTUnwrap(workspace.customStoragePath)
        let reconciliationGate = Issue863TestAsyncGate()
        let cleanup = Issue863TestRepairCleanup(service: service, gate: reconciliationGate)
        addTeardownBlock {
            await cleanup.finish()
            try? FileManager.default.removeItem(at: storageURL)
        }

        let sessionID = UUID()
        let session = AgentSession(
            id: sessionID,
            workspaceID: workspace.id,
            name: "Reconciliation Delete Race",
            savedAt: Date(timeIntervalSinceReferenceDate: 10),
            itemCount: 0,
            autoEditEnabled: true,
            worktreeMergeOperations: [makeActiveMergeOperation()]
        )
        let fileURL = try await service.saveAgentSession(
            session,
            for: workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: 0
        )
        await service.test_setWorktreeMergeReconciliationHooks(
            AgentSessionWorktreeMergeReconciliationHooks { _ in
                await reconciliationGate.wait()
                return AgentSessionWorktreeMergeReconciliationInspection(
                    targetMergeInProgress: true,
                    targetHead: nil
                )
            }
        )

        let loadTask = Task {
            try await service.loadAgentSession(from: fileURL)
        }
        await cleanup.registerLoadTask(loadTask)
        await cleanup.registerWatchdog(makeGateWatchdog(for: reconciliationGate))
        guard await reconciliationGate.waitUntilEntered() else {
            XCTFail("Load reconciliation did not reach its deterministic gate")
            return
        }

        let deleteTask = Task {
            try await service.deleteAgentSession(id: sessionID, for: workspace)
        }
        await cleanup.registerDeleteTask(deleteTask)
        try await deleteTask.value
        await reconciliationGate.open()

        do {
            _ = try await loadTask.value
            XCTFail("A load repair resumed after deletion and unexpectedly succeeded")
        } catch {
            assertLoadFailedWithSessionDeleted(error, sessionID: sessionID)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNil(try metadataRecord(sessionID, nextTo: fileURL))
    }

    func testStubRecoveryDoesNotResurrectAfterDeletion() async throws {
        let service = AgentSessionDataService()
        let workspace = makeTemporaryWorkspace()
        let storageURL = try XCTUnwrap(workspace.customStoragePath)
        let recoveryGate = Issue863TestAsyncGate()
        let cleanup = Issue863TestRepairCleanup(service: service, gate: recoveryGate)
        addTeardownBlock {
            await cleanup.finish()
            try? FileManager.default.removeItem(at: storageURL)
        }

        let sessionID = UUID()
        let fileURL = try await seedLegacySession(
            service: service,
            workspace: workspace,
            sessionID: sessionID
        )
        await service.test_setBeforeLoadRepairWriteHook { url in
            guard url == fileURL.standardizedFileURL else { return }
            await recoveryGate.wait()
        }

        let recoveryTask = Task {
            try await service.loadAgentSessionStub(
                from: fileURL,
                recoverMissingMetadata: true,
                persistRecoveredMetadata: true
            )
        }
        await cleanup.registerLoadTask(recoveryTask)
        await cleanup.registerWatchdog(makeGateWatchdog(for: recoveryGate))
        guard await recoveryGate.waitUntilEntered() else {
            XCTFail("Stub recovery did not reach its deterministic gate")
            return
        }

        let deleteTask = Task {
            try await service.deleteAgentSession(id: sessionID, for: workspace)
        }
        await cleanup.registerDeleteTask(deleteTask)
        try await deleteTask.value
        await recoveryGate.open()

        let recovered = try await recoveryTask.value
        XCTAssertEqual(recovered.id, sessionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNil(try metadataRecord(sessionID, nextTo: fileURL))
    }

    func testStubRecoveryPersistsForNondeletedSession() async throws {
        let service = AgentSessionDataService()
        let workspace = makeTemporaryWorkspace()
        let storageURL = try XCTUnwrap(workspace.customStoragePath)
        let recoveryGate = Issue863TestAsyncGate()
        let cleanup = Issue863TestRepairCleanup(service: service, gate: recoveryGate)
        addTeardownBlock {
            await cleanup.finish()
            try? FileManager.default.removeItem(at: storageURL)
        }

        let sessionID = UUID()
        let fileURL = try await seedLegacySession(
            service: service,
            workspace: workspace,
            sessionID: sessionID
        )
        try await removeMetadataIndex(for: service, nextTo: fileURL)
        XCTAssertNil(try metadataRecord(sessionID, nextTo: fileURL))

        await service.test_setBeforeLoadRepairWriteHook { url in
            guard url == fileURL.standardizedFileURL else { return }
            await recoveryGate.wait()
        }

        let recoveryTask = Task {
            try await service.loadAgentSessionStub(
                from: fileURL,
                recoverMissingMetadata: true,
                persistRecoveredMetadata: true
            )
        }
        await cleanup.registerLoadTask(recoveryTask)
        await cleanup.registerWatchdog(makeGateWatchdog(for: recoveryGate))
        guard await recoveryGate.waitUntilEntered() else {
            XCTFail("Stub recovery did not reach its deterministic gate")
            return
        }

        await recoveryGate.open()
        _ = try await recoveryTask.value

        let repaired = try JSONDecoder().decode(
            AgentSession.self,
            from: Data(contentsOf: fileURL)
        )
        XCTAssertEqual(repaired.serializationVersion, AgentSession.currentSerializationVersion)

        let record = try XCTUnwrap(try metadataRecord(sessionID, nextTo: fileURL))
        XCTAssertEqual(record.id, sessionID)
        XCTAssertEqual(record.filename, fileURL.lastPathComponent)
        XCTAssertEqual(record.serializationVersion, AgentSession.currentSerializationVersion)
        XCTAssertEqual(record.itemCount, repaired.effectiveItemCount)
    }

    func testLoadReconciliationPersistsForNondeletedSession() async throws {
        let service = AgentSessionDataService()
        let workspace = makeTemporaryWorkspace()
        let storageURL = try XCTUnwrap(workspace.customStoragePath)
        let repairGate = Issue863TestAsyncGate()
        let cleanup = Issue863TestRepairCleanup(service: service, gate: repairGate)
        addTeardownBlock {
            await cleanup.finish()
            try? FileManager.default.removeItem(at: storageURL)
        }

        let sessionID = UUID()
        let fileURL = try await service.saveAgentSession(
            AgentSession(
                id: sessionID,
                workspaceID: workspace.id,
                name: "Full Load Repair Control",
                savedAt: Date(timeIntervalSinceReferenceDate: 30),
                itemCount: 0,
                autoEditEnabled: true,
                worktreeMergeOperations: [makeActiveMergeOperation()]
            ),
            for: workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: 0
        )
        try await removeMetadataIndex(for: service, nextTo: fileURL)
        XCTAssertNil(try metadataRecord(sessionID, nextTo: fileURL))

        await service.test_setWorktreeMergeReconciliationHooks(
            AgentSessionWorktreeMergeReconciliationHooks { _ in
                AgentSessionWorktreeMergeReconciliationInspection(
                    targetMergeInProgress: true,
                    targetHead: nil
                )
            }
        )
        await service.test_setBeforeLoadRepairWriteHook { url in
            guard url == fileURL.standardizedFileURL else { return }
            await repairGate.wait()
        }

        let loadTask = Task {
            try await service.loadAgentSession(from: fileURL)
        }
        await cleanup.registerLoadTask(loadTask)
        await cleanup.registerWatchdog(makeGateWatchdog(for: repairGate))
        guard await repairGate.waitUntilEntered() else {
            XCTFail("Full load repair did not reach its deterministic write gate")
            return
        }

        await repairGate.open()
        let loaded = try await loadTask.value
        XCTAssertEqual(loaded.worktreeMergeOperations.first?.status, .awaitingCommit)

        let repaired = try JSONDecoder().decode(
            AgentSession.self,
            from: Data(contentsOf: fileURL)
        )
        XCTAssertEqual(repaired.worktreeMergeOperations.first?.status, .awaitingCommit)

        let record = try XCTUnwrap(try metadataRecord(sessionID, nextTo: fileURL))
        XCTAssertEqual(record.id, sessionID)
        XCTAssertEqual(record.filename, fileURL.lastPathComponent)
        XCTAssertEqual(record.serializationVersion, AgentSession.currentSerializationVersion)
        XCTAssertEqual(record.activeWorktreeMergeSummaries.map(\.status), [.awaitingCommit])
    }

    private func seedLegacySession(
        service: AgentSessionDataService,
        workspace: AgentSessionWorkspaceDescriptor,
        sessionID: UUID
    ) async throws -> URL {
        let seeded = AgentSession(
            id: sessionID,
            workspaceID: workspace.id,
            name: "Legacy Stub Recovery",
            savedAt: Date(timeIntervalSinceReferenceDate: 20),
            itemCount: 0,
            autoEditEnabled: true
        )
        let fileURL = try await service.saveAgentSession(
            seeded,
            for: workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: 0
        )
        var legacy = seeded
        legacy.serializationVersion = AgentSession.currentSerializationVersion - 1
        legacy.itemCount = nil
        legacy.transcriptProjectionCounts = nil
        legacy.lastUserMessageAt = nil
        let data = try JSONEncoder().encode(legacy)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func removeMetadataIndex(
        for service: AgentSessionDataService,
        nextTo fileURL: URL
    ) async throws {
        let folder = fileURL.deletingLastPathComponent()
        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        try FileManager.default.removeItem(at: indexURL)
        await service.test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
    }

    private func metadataRecord(
        _ sessionID: UUID,
        nextTo fileURL: URL
    ) throws -> AgentSessionMetadataRecord? {
        let indexURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("AgentSessionIndex.json")
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return nil }
        let data = try Data(contentsOf: indexURL)
        let index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: data)
        return index.entries.first { $0.id == sessionID }
    }

    private func assertLoadFailedWithSessionDeleted(
        _ error: Error,
        sessionID: UUID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let loadError = error as? AgentSessionDataError else {
            XCTFail("Expected AgentSessionDataError.loadFailed(sessionDeleted), got \(error)", file: file, line: line)
            return
        }
        guard case let .loadFailed(underlying) = loadError else {
            XCTFail("Expected AgentSessionDataError.loadFailed(sessionDeleted), got \(error)", file: file, line: line)
            return
        }
        guard let deletionError = underlying as? AgentSessionDataError else {
            XCTFail("Expected loadFailed to wrap sessionDeleted, got \(underlying)", file: file, line: line)
            return
        }
        guard case let .sessionDeleted(deletedSessionID) = deletionError else {
            XCTFail("Expected loadFailed to wrap sessionDeleted, got \(underlying)", file: file, line: line)
            return
        }
        XCTAssertEqual(deletedSessionID, sessionID, file: file, line: line)
    }

    private func makeGateWatchdog(for gate: Issue863TestAsyncGate) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(nanoseconds: issue863GateWatchdogNanoseconds)
            } catch {
                return
            }
            await gate.expireEntryWaitIfNeeded()
        }
    }

    private func makeActiveMergeOperation() -> AgentSessionWorktreeMergeOperation {
        let source = GitWorktreeMergeEndpoint(
            worktreeID: "issue863-source",
            repositoryID: "issue863-repository",
            repoKey: "issue863",
            path: "/tmp/issue863-source",
            name: "source",
            branch: "feature/issue863",
            head: "source-head",
            isMain: false
        )
        let target = GitWorktreeMergeEndpoint(
            worktreeID: "issue863-target",
            repositoryID: "issue863-repository",
            repoKey: "issue863",
            path: "/tmp/issue863-target",
            name: "main",
            branch: "main",
            head: "target-head",
            isMain: true
        )
        return AgentSessionWorktreeMergeOperation(
            id: "issue863-merge",
            source: source,
            target: target,
            mergeBase: "merge-base",
            sourceHead: source.head,
            targetHeadBefore: target.head,
            status: .applying
        )
    }

    private func makeTemporaryWorkspace() -> AgentSessionWorkspaceDescriptor {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionDataServiceLoadRepairDeletionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return AgentSessionWorkspaceDescriptor(
            id: UUID(),
            name: "Agent Session Load Repair",
            customStoragePath: directory
        )
    }
}

private actor Issue863TestRepairCleanup {
    private let service: AgentSessionDataService
    private let gate: Issue863TestAsyncGate
    private var loadTask: Task<AgentSession, Error>?
    private var deleteTask: Task<Void, Error>?
    private var watchdogTask: Task<Void, Never>?
    private var hasFinished = false

    init(service: AgentSessionDataService, gate: Issue863TestAsyncGate) {
        self.service = service
        self.gate = gate
    }

    func registerLoadTask(_ task: Task<AgentSession, Error>) {
        loadTask = task
    }

    func registerDeleteTask(_ task: Task<Void, Error>) {
        deleteTask = task
    }

    func registerWatchdog(_ task: Task<Void, Never>) {
        watchdogTask = task
    }

    func finish() async {
        guard !hasFinished else { return }
        hasFinished = true

        await gate.open()

        watchdogTask?.cancel()
        if let watchdogTask {
            await watchdogTask.value
        }

        loadTask?.cancel()
        if let loadTask {
            _ = await loadTask.result
        }

        deleteTask?.cancel()
        if let deleteTask {
            _ = await deleteTask.result
        }

        await service.test_setWorktreeMergeReconciliationHooks(nil)
        await service.test_setBeforeLoadRepairWriteHook(nil)
    }
}

private actor Issue863TestAsyncGate {
    private var enteredContinuation: CheckedContinuation<Bool, Never>?
    private var enteredWaiterID: UUID?
    private var openContinuation: CheckedContinuation<Void, Never>?
    private var openWaiterID: UUID?
    private var hasEntered = false
    private var isOpen = false

    func wait() async {
        if !hasEntered {
            hasEntered = true
            let continuation = enteredContinuation
            enteredContinuation = nil
            enteredWaiterID = nil
            continuation?.resume(returning: true)
        }
        guard !isOpen, !Task.isCancelled else { return }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if isOpen || Task.isCancelled {
                    continuation.resume()
                } else {
                    openWaiterID = waiterID
                    openContinuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelOpenWaiter(id: waiterID) }
        }
    }

    func waitUntilEntered() async -> Bool {
        guard !hasEntered, !isOpen, !Task.isCancelled else {
            return hasEntered
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if hasEntered {
                    continuation.resume(returning: true)
                } else if isOpen || Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    enteredWaiterID = waiterID
                    enteredContinuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelEnteredWaiter(id: waiterID) }
        }
    }

    func expireEntryWaitIfNeeded() {
        guard !hasEntered else { return }
        open()
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true

        let entered = enteredContinuation
        enteredContinuation = nil
        enteredWaiterID = nil
        entered?.resume(returning: hasEntered)

        let open = openContinuation
        openContinuation = nil
        openWaiterID = nil
        open?.resume()
    }

    private func cancelEnteredWaiter(id: UUID) {
        guard enteredWaiterID == id else { return }
        let continuation = enteredContinuation
        enteredContinuation = nil
        enteredWaiterID = nil
        continuation?.resume(returning: false)
    }

    private func cancelOpenWaiter(id: UUID) {
        guard openWaiterID == id else { return }
        let continuation = openContinuation
        openContinuation = nil
        openWaiterID = nil
        continuation?.resume()
    }
}

final class AgentSessionMetadataIndexCoalescingTests: XCTestCase {
    func testMalformedQueuedAttachmentsCannotEraseOtherDraftsDuringLoadRepair() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let session = fixture.session(name: "Unreadable queue")
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let queue: [[String: Any]] = [
            ["text": "keep me", "tags": []],
            ["text": "future payload", "tags": [], "attachments": 42]
        ]
        object["pendingComposerQueueRecovery"] = queue
        let source = try JSONSerialization.data(withJSONObject: object)
        try source.write(to: url, options: .atomic)
        do {
            _ = try await fixture.service.loadAgentSession(from: url)
            XCTFail("An incompatible queue cannot be replaced with an empty queue")
        } catch let AgentSessionDataError.loadFailed(error) {
            guard case let DecodingError.typeMismatch(_, context) = error else { throw error }
            XCTAssertEqual(context.codingPath.last?.stringValue, "attachments")
        }
        XCTAssertEqual(try Data(contentsOf: url), source)
    }

    func testSessionWriterRepairsAndReleasesQueuedFileProtection() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var session = fixture.session(name: "Queued")
        let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("contents".utf8).write(to: file)
        let attachment = AgentFileAttachment(source: .localFile(path: file.path), kind: .text)
        session.pendingComposerQueueRecovery = [.init(text: "later", attachments: [attachment], tags: [], workflow: nil)]
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let marker = AgentSessionAttachmentStore.queuedFileMarker(for: url, temporaryRoot: root)
        defer { try? FileManager.default.removeItem(at: marker) }
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: marker)), [file.lastPathComponent])
        try Data("invalid".utf8).write(to: marker, options: .atomic)
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: marker)), [file.lastPathComponent])
        try await fixture.service.deleteAgentSession(id: session.id, for: fixture.workspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testColdIndexUpsertCannotAdoptReplacementWorkspace() async throws {
        let fixture = Fixture()
        let read = MetadataIndexCoalescingGate()
        defer {
            read.release()
            fixture.cleanUp()
        }
        let service = fixture.service
        let owner = fixture.workspace
        let folder = try await service.ensureAgentSessionsFolder(for: owner)
        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        let replacement = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Replacement", customStoragePath: fixture.root)
        let session = fixture.session(name: "Active under the original owner")
        await service.setIndexGates(read: read)
        let pending = Task { try await service.saveAgentSession(session, for: owner) }
        guard await read.waitUntilEntered() else { return }

        _ = try await service.existingAgentSessionsFolder(for: replacement)
        let replacementBytes = try JSONEncoder().encode(AgentSessionMetadataIndex())
        try replacementBytes.write(to: indexURL, options: .atomic)
        read.release()
        _ = try await pending.value
        XCTAssertEqual(try Data(contentsOf: indexURL), replacementBytes)
        let cached = await service.test_cachedMetadataIndexEntryCount(forAgentSessionsFolder: folder)
        XCTAssertNil(cached)
    }

    func testColdReadRejectsReplacementDirectoryWithSameWorkspace() async throws {
        let fixture = Fixture()
        let read = MetadataIndexCoalescingGate()
        defer {
            read.release()
            fixture.cleanUp()
        }
        let service = fixture.service
        let owner = fixture.workspace
        let folder = try await service.ensureAgentSessionsFolder(for: owner)
        let original = fixture.root.appendingPathComponent("PreviousSessions", isDirectory: true)
        let session = fixture.session(name: "Saved before move")
        await service.setIndexGates(read: read)
        let pending = Task { try await service.saveAgentSession(session, for: owner) }
        guard await read.waitUntilEntered() else { return }

        try FileManager.default.moveItem(at: folder, to: original)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        let sentinel = try JSONEncoder().encode(AgentSessionMetadataIndex())
        try sentinel.write(to: indexURL)
        read.release()
        let saved = try await pending.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.appendingPathComponent(saved.lastPathComponent).path))
        XCTAssertEqual(try Data(contentsOf: indexURL), sentinel)
        let cached = await service.test_cachedMetadataIndexEntryCount(forAgentSessionsFolder: folder)
        XCTAssertNil(cached)
        let current = try await service.fastMetadataRecordsIfAvailable(for: owner)
        XCTAssertEqual(current?.records.map(\.id), [])
    }

    func testRebuildDoesNotRollBackNewerSortedRowsDuringCommit() async throws {
        let fixture = Fixture()
        let commit = MetadataIndexCoalescingGate()
        defer {
            commit.release()
            fixture.cleanUp()
        }
        let service = fixture.service
        let owner = fixture.workspace
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var session = fixture.session(name: "Old")
        session.savedAt = date
        session.lastUserMessageAt = date
        var other = fixture.session(name: "Other")
        other.savedAt = date.addingTimeInterval(1)
        other.lastUserMessageAt = other.savedAt
        let folder = try await service.saveAgentSession(session, for: owner, preparation: .alreadyCanonicalTranscript).deletingLastPathComponent()
        _ = try await service.saveAgentSession(other, for: owner, preparation: .alreadyCanonicalTranscript)
        await service.test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("AgentSessionIndex.json"))

        await service.setIndexGates(commit: commit)
        let rebuild = Task { try await service.sidebarStreamMetadataRecords(for: owner) }
        guard await commit.waitUntilEntered() else { return }
        session.savedAt = date.addingTimeInterval(2)
        session.lastUserMessageAt = session.savedAt
        session.name = "Edited during rebuild"
        let edited = session
        let update = Task { try await service.saveAgentSession(edited, for: owner, preparation: .alreadyCanonicalTranscript) }
        guard await fixture.gate.waitUntilEntered() else {
            commit.release()
            _ = try await update.value
            _ = try await rebuild.value
            return
        }
        let pending = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        let flush = try XCTUnwrap(pending)
        commit.release()
        _ = try await update.value
        let rows = try await rebuild.value
        fixture.gate.release()
        await flush.value
        let expected = [session.name, other.name]
        XCTAssertEqual(rows.map(\.name), expected)
        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.name), expected)
    }

    func testPruneReportsInvalidationEvenWhenOriginalOwnerReturns() async throws {
        let fixture = Fixture()
        let commit = MetadataIndexCoalescingGate()
        defer {
            commit.release()
            fixture.cleanUp()
        }
        let service = fixture.service
        let owner = fixture.workspace
        let session = fixture.session(name: "Original")
        let folder = try await service.saveAgentSession(session, for: owner).deletingLastPathComponent()
        let replacement = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Replacement", customStoragePath: fixture.root)
        await service.setIndexGates(commit: commit)
        let prune = Task {
            try await service.pruneMetadataRecords(matching: { $0.id == session.id }, folder: folder)
        }
        guard await commit.waitUntilEntered() else { return }
        _ = try await service.existingAgentSessionsFolder(for: replacement)
        _ = try await service.existingAgentSessionsFolder(for: owner)
        commit.release()
        do {
            try await prune.value
            XCTFail("An invalidated prune did not publish its changes")
        } catch WorkspaceSessionLocation.Failure.unavailable {}
        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.id), [session.id])
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(files.filter { $0.hasPrefix(".AgentSessionIndex-") }.isEmpty)
    }

    func testInFlightPruneCannotPublishIntoReplacedDirectory() async throws {
        let fixture = Fixture()
        let commit = MetadataIndexCoalescingGate()
        defer {
            commit.release()
            fixture.cleanUp()
        }
        let service = fixture.service
        let session = fixture.session(name: "Moving")
        let folder = try await service.saveAgentSession(session, for: fixture.workspace).deletingLastPathComponent()
        let other = fixture.session(name: "Also moving")
        _ = try await service.saveAgentSession(other, for: fixture.workspace)
        let original = fixture.root.appendingPathComponent("PreviousSessions", isDirectory: true)
        await service.setIndexGates(commit: commit)
        let prune = Task {
            try await service.pruneMetadataRecords(matching: { $0.id == session.id }, folder: folder)
        }
        guard await commit.waitUntilEntered() else { return }
        let matched = XCTestExpectation(description: "Second prune joined the writer")
        let queued = Task {
            try await service.pruneMetadataRecords(matching: { row in
                guard row.id == other.id else { return false }
                matched.fulfill()
                return true
            }, folder: folder)
        }
        let result = await XCTWaiter.fulfillment(of: [matched], timeout: 10)
        XCTAssertEqual(result, .completed)
        try FileManager.default.moveItem(at: folder, to: original)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let replacement = folder.appendingPathComponent("AgentSessionIndex.json")
        let sentinel = Data("replacement workspace index".utf8)
        try sentinel.write(to: replacement)
        commit.release()
        for work in [prune, queued] {
            do {
                try await work.value
                XCTFail("Neither the staged nor the pending prune may publish to another directory")
            } catch WorkspaceSessionLocation.Failure.unavailable {}
        }
        XCTAssertEqual(try Data(contentsOf: replacement), sentinel)
        XCTAssertEqual(try Set(fixture.index(in: original).entries.map(\.id)), [session.id, other.id])
        let oldFiles = try FileManager.default.contentsOfDirectory(atPath: original.path)
        XCTAssertFalse(oldFiles.contains { $0.hasPrefix(".AgentSessionIndex-") })
        let cached = await service.test_cachedMetadataIndexEntryCount(forAgentSessionsFolder: folder)
        XCTAssertNil(cached)
    }

    func testDuplicateMembershipIsRepairedBeforeSaveReturns() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let session = fixture.session(name: "Only session")
        let folder = try await fixture.service.saveAgentSession(session, for: fixture.workspace).deletingLastPathComponent()
        var malformed = try fixture.index(in: folder)
        let row = try XCTUnwrap(malformed.entries.first)
        var sameName = row
        sameName.id = UUID()
        var sameID = row
        sameID.filename = "AgentSession-\(UUID().uuidString).json"
        malformed.entries = [sameName, row, sameID, row]
        try JSONEncoder().encode(malformed).write(to: folder.appendingPathComponent("AgentSessionIndex.json"), options: .atomic)
        await fixture.service.test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let rows = try fixture.index(in: folder).entries
        XCTAssertEqual(rows.map(\.id), [row.id])
        XCTAssertEqual(rows.map(\.filename), [row.filename])
    }

    func testDelayedFlushCannotOverwriteReassignedWorkspaceIndex() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let document = fixture.root.appendingPathComponent("workspace.json")
        let owner = AgentSessionWorkspaceDescriptor(
            id: fixture.workspace.id, name: "Original", customStoragePath: fixture.root, registeredDocumentURL: document
        )
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        try JSONEncoder().encode(["id": owner.id]).write(to: document)
        var session = fixture.session(name: "First")
        let folder = try await fixture.service.saveAgentSession(session, for: owner).deletingLastPathComponent()
        session.name = "Awaiting coalesced metadata"
        _ = try await fixture.service.saveAgentSession(session, for: owner)
        let pending = await fixture.service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        let flush = try XCTUnwrap(pending)
        guard await fixture.gate.waitUntilEntered() else { return }
        let index = folder.appendingPathComponent("AgentSessionIndex.json")
        let sentinel = Data("replacement workspace index".utf8)
        try JSONEncoder().encode(["id": UUID()]).write(to: document, options: .atomic)
        try sentinel.write(to: index, options: .atomic)
        fixture.gate.release()
        await flush.value
        XCTAssertEqual(try Data(contentsOf: index), sentinel)
        let cached = await fixture.service.test_cachedMetadataIndexEntryCount(forAgentSessionsFolder: folder)
        XCTAssertNil(cached)
    }

    func testBurstUpdatesShareOneFixedWindowAndPublishLatestFileReceipts() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let service = fixture.service
        var sessions = (0 ..< 3).map { fixture.session(name: "Initial \($0)") }
        var urls: [URL] = []
        for session in sessions {
            try await urls.append(service.saveAgentSession(session, for: fixture.workspace))
        }
        let folder = try XCTUnwrap(urls.first?.deletingLastPathComponent())
        let original = try fixture.index(in: folder)
        let writesBefore = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)

        var firstWindow: Task<Void, Never>?
        for update in 0 ..< 20 {
            for i in sessions.indices {
                sessions[i].name = "Latest \(i) update \(update)"
                _ = try await service.saveAgentSession(sessions[i], for: fixture.workspace)
                if firstWindow == nil {
                    firstWindow = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
                }
            }
        }
        XCTAssertEqual(try fixture.index(in: folder), original, "Existing-row updates must not rewrite the index per save")
        let pending = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        let flush = try XCTUnwrap(pending)
        XCTAssertEqual(pending, firstWindow, "Later updates must not reset a busy folder's deadline")
        guard await fixture.gate.waitUntilEntered() else { return }
        let memory = try await service.fastMetadataRecordsIfAvailable(for: fixture.workspace)
        XCTAssertEqual(Set(memory?.records.map(\.name) ?? []), Set(sessions.map(\.name)))
        fixture.gate.release()
        await flush.value

        let index = try fixture.index(in: folder)
        XCTAssertEqual(Set(index.entries.map(\.name)), Set(sessions.map(\.name)))
        for url in urls {
            let record = try XCTUnwrap(index.entries.first { $0.filename == url.lastPathComponent })
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            XCTAssertEqual(record.observedFileSize, values.fileSize.map(Int64.init))
            XCTAssertEqual(record.observedFileModificationDate, values.contentModificationDate)
        }
        let writesAfter = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        XCTAssertEqual(writesAfter - writesBefore, 1, "Sixty saves in one folder/window must emit just one index write")
        let remaining = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        XCTAssertNil(remaining)
    }

    func testFoldersHaveIndependentCoalescingWindows() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let other = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Other folder", customStoragePath: fixture.root.appendingPathComponent("Other"))
        var pending: [Task<Void, Never>] = []
        var expected: [(URL, UUID, String)] = []
        for workspace in [fixture.workspace, other] {
            var session = AgentSession(id: UUID(), workspaceID: workspace.id, name: "Before", savedAt: Date(), itemCount: 0, autoEditEnabled: false)
            let url = try await fixture.service.saveAgentSession(session, for: workspace)
            let folder = url.deletingLastPathComponent()
            for update in 0 ..< 5 {
                session.name = "Latest \(workspace.name) \(update)"
                _ = try await fixture.service.saveAgentSession(session, for: workspace)
            }
            let task = await fixture.service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
            try pending.append(XCTUnwrap(task))
            expected.append((folder, session.id, session.name))
        }
        fixture.gate.release()
        for task in pending {
            await task.value
        }
        for (folder, id, name) in expected {
            let index = try fixture.index(in: folder)
            XCTAssertEqual(index.entries.map(\.id), [id])
            XCTAssertEqual(index.entries.map(\.name), [name])
            let writes = await fixture.service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
            XCTAssertEqual(writes, 2, "Each folder has one insertion and one batched update")
        }
    }

    func testNewMembershipFlushesPendingRowsAndCancelledTimerCannotOverwriteDeletion() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var first = fixture.session(name: "First")
        let url = try await fixture.service.saveAgentSession(first, for: fixture.workspace)
        let folder = url.deletingLastPathComponent()
        first.name = "Updated first"
        _ = try await fixture.service.saveAgentSession(first, for: fixture.workspace)
        let pending = await fixture.service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        let obsoleteFlush = try XCTUnwrap(pending)
        guard await fixture.gate.waitUntilEntered() else { return }
        let second = fixture.session(name: "Second")
        _ = try await fixture.service.saveAgentSession(second, for: fixture.workspace)
        XCTAssertEqual(try Set(fixture.index(in: folder).entries.map(\.name)), [first.name, second.name])
        first.name = "Deleted before flush"
        _ = try await fixture.service.saveAgentSession(first, for: fixture.workspace)
        let deletePending = await fixture.service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        let deletedFlush = try XCTUnwrap(deletePending)
        try await fixture.service.deleteAgentSession(id: first.id, for: fixture.workspace)
        fixture.gate.release()
        await obsoleteFlush.value
        await deletedFlush.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.id), [second.id])
    }

    func testFlushPendingMetadataIndexUpdatesPersistsCoalescedRowsAndPassesEntryCount() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let gate = fixture.gate
        let service = AgentSessionDataService(metadataIndexUpdateDelayForEntryCount: { count in
            XCTAssertEqual(count, 2)
            await gate.enterAndWait()
        })
        var first = fixture.session(name: "First")
        let second = fixture.session(name: "Second")
        let url = try await service.saveAgentSession(first, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        let folder = url.deletingLastPathComponent()
        _ = try await service.saveAgentSession(second, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        first.name = "Updated during coalescing"
        _ = try await service.saveAgentSession(first, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        guard await gate.waitUntilEntered() else { return }
        XCTAssertEqual(try fixture.index(in: folder).entries.first(where: { $0.id == first.id })?.name, "First")

        await service.flushPendingMetadataIndexUpdates()

        let flushed = try fixture.index(in: folder)
        XCTAssertEqual(flushed.entries.first(where: { $0.id == first.id })?.name, first.name)
        XCTAssertTrue(flushed.entries.contains { $0.id == second.id })
        let remainingTask = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        XCTAssertNil(remainingTask)
    }

    func testReconcileRepairsReplacedIndexEvenWhenCachedRowsMatch() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let session = fixture.session(name: "Still on disk")
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        let folder = url.deletingLastPathComponent()
        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        let byteCount = try Data(contentsOf: indexURL).count
        try Data(repeating: 0, count: byteCount).write(to: indexURL, options: .atomic)

        _ = try await fixture.service.indexedAgentSessionMetadataRecords(for: fixture.workspace)
        await fixture.service.test_waitForMetadataIndexReconciliation(forAgentSessionsFolder: folder)

        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.id), [session.id])
        let writes = await fixture.service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        XCTAssertEqual(writes, 2)
    }

    func testReconcileRepairsUnpublishedRowsAfterFailedFlush() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var session = fixture.session(name: "Original")
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        let folder = url.deletingLastPathComponent()
        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        let backup = folder.appendingPathComponent("PreviousIndex")
        session.name = "Updated"
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        guard await fixture.gate.waitUntilEntered() else { return }

        // Block atomic publication without changing the authoritative session.
        let files = FileManager.default
        try files.moveItem(at: indexURL, to: backup)
        try files.createDirectory(at: indexURL, withIntermediateDirectories: false)
        await fixture.service.flushPendingMetadataIndexUpdates()
        try files.removeItem(at: indexURL)
        try files.moveItem(at: backup, to: indexURL)
        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.name), ["Original"])

        _ = try await fixture.service.indexedAgentSessionMetadataRecords(for: fixture.workspace)
        await fixture.service.test_waitForMetadataIndexReconciliation(forAgentSessionsFolder: folder)

        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.name), ["Updated"])
    }

    func testReconcileDoesNotReuseStaleMetricsForDifferentSessionMetadata() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let session = fixture.session(name: "No transcript")
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace, preparation: .alreadyCanonicalTranscript)
        let folder = url.deletingLastPathComponent()
        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        var stale = try fixture.index(in: folder)
        let persistedAt = try XCTUnwrap(stale.entries.first).savedAt
        stale.entries[0].savedAt = persistedAt.addingTimeInterval(-60)
        stale.entries[0].toolCallCount = 8
        stale.entries[0].keyPaths = ["Stale.swift"]
        try JSONEncoder().encode(stale).write(to: indexURL, options: .atomic)

        let restarted = AgentSessionDataService()
        _ = try await restarted.indexedAgentSessionMetadataRecords(for: fixture.workspace)
        await restarted.test_waitForMetadataIndexReconciliation(forAgentSessionsFolder: folder)

        let repaired = try XCTUnwrap(fixture.index(in: folder).entries.first)
        XCTAssertEqual(repaired.savedAt, persistedAt)
        XCTAssertTrue(repaired.lacksTranscriptDerivedFields)
    }

    func testReconcileRepairsUnflushedUpdatesFromAuthoritativeSessionFiles() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var session = fixture.session(name: "Before interrupted window")
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        session.name = "Durable session, stale derived index"
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let folder = url.deletingLastPathComponent()
        // Simulate losing the pending timer/cache at process exit, not a graceful flush.
        await fixture.service.test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
        let restarted = AgentSessionDataService()
        _ = try await restarted.indexedAgentSessionMetadataRecords(for: fixture.workspace)
        await restarted.test_waitForMetadataIndexReconciliation(forAgentSessionsFolder: folder)
        let records = try await restarted.indexedAgentSessionMetadataRecords(for: fixture.workspace)
        XCTAssertEqual(records.map(\.name), [session.name])
        XCTAssertEqual(try fixture.index(in: folder).entries.map(\.name), [session.name])
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("IndexCoalescing-\(UUID())")
        let gate = MetadataIndexCoalescingGate()
        let workspace: AgentSessionWorkspaceDescriptor
        let service: AgentSessionDataService

        init() {
            workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Index coalescing", customStoragePath: root)
            let gate = gate
            service = AgentSessionDataService(metadataIndexUpdateDelay: { await gate.enterAndWait() })
        }

        func session(name: String) -> AgentSession {
            AgentSession(id: UUID(), workspaceID: workspace.id, name: name, savedAt: Date(), itemCount: 0, autoEditEnabled: false)
        }

        func index(in folder: URL) throws -> AgentSessionMetadataIndex {
            try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: folder.appendingPathComponent("AgentSessionIndex.json")))
        }

        func cleanUp() {
            gate.release()
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private extension AgentSessionDataService {
    func setIndexGates(read: MetadataIndexCoalescingGate? = nil, commit: MetadataIndexCoalescingGate? = nil) {
        testBeforeMetadataIndexRead = nil
        testBeforeMetadataIndexCommit = nil
        if let read { testBeforeMetadataIndexRead = { await read.enterAndWait() } }
        if let commit { testBeforeMetadataIndexCommit = { await commit.enterAndWait() } }
    }
}

private final class MetadataIndexCoalescingGate: @unchecked Sendable {
    private let lock = NSLock()
    private let entry = XCTestExpectation(description: "Metadata index coalescing window opened")
    private var entered = false
    private var released = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var cancelledWaiters = Set<UUID>()

    func enterAndWait() async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                let notifyEntered = !entered
                entered = true
                let shouldResume = released || Task.isCancelled || cancelledWaiters.remove(waiterID) != nil
                if !shouldResume {
                    waiters[waiterID] = continuation
                }
                lock.unlock()
                if notifyEntered {
                    entry.fulfill()
                }
                if shouldResume {
                    continuation.resume()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation = waiters.removeValue(forKey: waiterID)
            if continuation == nil {
                cancelledWaiters.insert(waiterID)
            }
            lock.unlock()
            continuation?.resume()
        }
    }

    func waitUntilEntered() async -> Bool {
        let result = await XCTWaiter.fulfillment(of: [entry], timeout: 10)
        XCTAssertEqual(result, .completed, "The metadata index producer did not open its coalescing window")
        return result == .completed
    }

    func release() {
        lock.lock()
        released = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for continuation in pending {
            continuation.resume()
        }
    }
}
