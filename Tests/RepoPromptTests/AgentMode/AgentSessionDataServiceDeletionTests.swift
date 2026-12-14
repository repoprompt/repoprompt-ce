import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import XCTest

final class AgentSessionDataServiceDeletionTests: XCTestCase {
    func testOwnedSubagentProvenanceRoundTripsThroughPayloadHeaderAndIndex() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let parent = UUID()
        var expectedCandidates: [UUID] = []
        for owner in [nil, parent] as [UUID?] {
            let session = AgentSession(
                id: UUID(), workspaceID: fixture.workspace.id, composeTabID: fixture.tabID,
                name: "Subagent", itemCount: 0, parentSessionID: parent, ownedSubagentOf: owner
            )
            let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
            let header = try await fixture.service.loadAgentSessionStub(from: url)
            let persisted = try await fixture.service.loadAgentSession(id: session.id, for: fixture.workspace)
            let index = try await fixture.service.fastMetadataRecordsIfAvailable(for: fixture.workspace)
            XCTAssertEqual(header.ownedSubagentOf, owner)
            XCTAssertEqual(persisted?.ownedSubagentOf, owner)
            let indexed = try XCTUnwrap(index?.records.first { $0.id == session.id })
            XCTAssertEqual(indexed.ownedSubagentOf, owner)
            XCTAssertEqual(indexed.parentSessionID, parent)
            let validated = try await fixture.service.ownedSubagentHeader(sessionID: session.id, ownerID: parent, workspace: fixture.workspace)
            if owner == nil {
                XCTAssertNil(validated)
            } else {
                XCTAssertEqual(validated?.id, session.id)
                expectedCandidates.append(session.id)
            }
        }
        let candidates = try await fixture.service.ownedSubagentCensus(ownerID: parent, workspace: fixture.workspace, checkBudget: {})
        XCTAssertEqual(candidates, expectedCandidates)
    }

    func testOwnedSubagentHeaderDoesNotRecoverOrPersistMissingMetadata() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let owner = UUID()
        let payload = AgentSession(workspaceID: fixture.workspace.id, ownedSubagentOf: owner)
        let url = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: payload.id))
        let encoded = try JSONEncoder().encode(payload)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields.removeValue(forKey: "itemCount")
        fields.removeValue(forKey: "transcriptProjectionCounts")
        fields.removeValue(forKey: "lastUserMessageAt")
        let original = try JSONSerialization.data(withJSONObject: fields)
        try original.write(to: url)
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.agentSessionsFolder.path).sorted()
        let denied = try await fixture.service.ownedSubagentHeader(sessionID: payload.id, ownerID: UUID(), workspace: fixture.workspace)
        XCTAssertNil(denied)
        let allowed = try await fixture.service.ownedSubagentHeader(sessionID: payload.id, ownerID: owner, workspace: fixture.workspace)
        XCTAssertNil(try XCTUnwrap(allowed).transcriptProjectionCounts, "Ownership admission must not normalize the payload")
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.agentSessionsFolder.path).sorted(), before)
    }

    func testOwnedSubagentCensusFindsPayloadMissingFromReadableIndex() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let owner = UUID()
        let indexed = AgentSession(workspaceID: fixture.workspace.id, ownedSubagentOf: owner)
        let uncovered = AgentSession(workspaceID: fixture.workspace.id, ownedSubagentOf: owner)
        let indexedURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: indexed.id))
        try writeSession(indexed, to: indexedURL)
        let record = AgentSessionMetadataRecord.record(from: indexed, fileURL: indexedURL, observedFileSize: nil, observedFileModificationDate: nil)
        let indexURL = fixture.agentSessionsFolder.appendingPathComponent("AgentSessionIndex.json")
        let indexBytes = try JSONEncoder().encode(AgentSessionMetadataIndex(entries: [record]))
        try indexBytes.write(to: indexURL)
        try writeSession(uncovered, to: fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: uncovered.id)))
        let readable = try await fixture.service.fastMetadataRecordsIfAvailable(for: fixture.workspace)
        XCTAssertEqual(readable?.records.map(\.id), [indexed.id])
        let candidates = try await fixture.service.ownedSubagentCensus(ownerID: owner, workspace: fixture.workspace, checkBudget: {})
        XCTAssertEqual(Set(candidates), [indexed.id, uncovered.id])
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
    }

    @MainActor
    func testOwnedSubagentDeletionWritesOneIndexPerNonemptyBatch() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let owner = UUID()
        let otherOwner = UUID()
        let ids = (0 ..< 1258).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        let protected = [owner, UUID(), UUID()]
        let records = try (ids + protected).map { id in
            let provenance: UUID? = if id == protected[1] { nil } else if id == protected[2] { otherOwner } else { owner }
            let session = AgentSession(
                id: id, workspaceID: fixture.workspace.id, name: "Subagent", itemCount: 0,
                parentSessionID: owner, ownedSubagentOf: provenance
            )
            let url = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: id))
            try writeSession(session, to: url)
            return AgentSessionMetadataRecord.record(
                from: session, fileURL: url, observedFileSize: nil, observedFileModificationDate: nil
            )
        }
        let indexURL = fixture.agentSessionsFolder.appendingPathComponent("AgentSessionIndex.json")
        try JSONEncoder().encode(AgentSessionMetadataIndex(entries: records)).write(to: indexURL)
        let clock = ContinuousClock()
        var expectedWrites = 0
        for offset in stride(from: 0, to: ids.count, by: 256) {
            let batch = Array(ids.dropFirst(offset).prefix(256))
            let result = try await fixture.service.deleteOwnedSubagents(
                batch, ownerID: owner, workspace: fixture.workspace, deadline: clock.now.advanced(by: .seconds(20)),
                canUnlink: { _ in true }
            )
            XCTAssertEqual(result.deleted, batch)
            XCTAssertNil(result.failedSessionID)
            XCTAssertFalse(result.indexWriteFailed)
            XCTAssertFalse(result.stoppedEarly)
            expectedWrites += 1
            let writes = await fixture.service.test_metadataIndexWriteCount(forAgentSessionsFolder: fixture.agentSessionsFolder)
            XCTAssertEqual(writes, expectedWrites)
        }
        let remaining = try await fixture.service.ownedSubagentCensus(ownerID: owner, workspace: fixture.workspace, checkBudget: {})
        XCTAssertTrue(remaining.isEmpty)
        let index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(Set(index.entries.map(\.id)), Set(protected))
    }

    func testOwnedSubagentDeletionRefusesBusyWriterWithoutWaitingForIt() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let owner = UUID()
        let session = AgentSession(
            id: fixture.sessionID, workspaceID: fixture.workspace.id, name: "Writer fence", itemCount: 0,
            parentSessionID: owner, ownedSubagentOf: owner
        )
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let writerFence = TestReleaseFence(name: "owned subagent writer")
        defer { writerFence.release() }
        await fixture.service.test_setBeforeSessionWriteHook { _ in await writerFence.enterAndWait() }
        let save = Task { try await fixture.service.saveAgentSession(session, for: fixture.workspace) }
        guard await writerFence.waitUntilEntered() else { return }
        let deadline = ContinuousClock().now.advanced(by: .seconds(5))
        let cleanup = Task {
            try await fixture.service.deleteOwnedSubagents(
                [session.id], ownerID: owner, workspace: fixture.workspace, deadline: deadline,
                canUnlink: { _ in true }
            )
        }
        let refused = expectation(description: "refused while the writer is still parked")
        let observer = Task {
            _ = await cleanup.result
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 2)
        writerFence.release()
        await observer.value
        _ = try await save.value
        let result = try await cleanup.value
        XCTAssertEqual(result.failedSessionID, session.id)
        XCTAssertTrue(result.deleted.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testRefusedDeletionAdmissionDoesNotInstallTombstone() async throws {
        let sessionID = UUID()
        do {
            _ = try await AgentSessionDurableDeletionReporter.beginDurableDeletion(
                sessionID: sessionID, admissionIsCurrent: { false }
            )
            XCTFail("A stale caller cannot install a deletion fence")
        } catch is AgentSessionDestructiveCommitRefused {
            XCTAssertFalse(AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID))
        }
    }

    func testOwnedSubagentFinalCommitRefusalPreservesFileAndIndex() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let owner = UUID()
        let session = AgentSession(
            id: fixture.sessionID, workspaceID: fixture.workspace.id, name: "Final fence", itemCount: 0,
            parentSessionID: owner, ownedSubagentOf: owner
        )
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let result = try await fixture.service.deleteOwnedSubagents(
            [session.id], ownerID: owner, workspace: fixture.workspace,
            deadline: ContinuousClock().now.advanced(by: .seconds(5)),
            commitIsCurrent: { id in !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: id) },
            canUnlink: { _ in true }
        )
        XCTAssertEqual(result.failedSessionID, session.id)
        XCTAssertTrue(result.deleted.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let index = try await fixture.service.fastMetadataRecordsIfAvailable(for: fixture.workspace)
        XCTAssertTrue(index?.records.contains { $0.id == session.id } == true)
    }

    func testOwnedSubagentDeletionReportsFirstRefusalWhenSessionsFolderVanishes() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        try FileManager.default.removeItem(at: fixture.agentSessionsFolder)
        let result = try await fixture.service.deleteOwnedSubagents(
            [fixture.sessionID, UUID()], ownerID: UUID(), workspace: fixture.workspace,
            deadline: ContinuousClock().now.advanced(by: .seconds(10)),
            canUnlink: { _ in XCTFail("A missing sessions folder cannot authorize unlink")
                return false
            }
        )
        XCTAssertEqual(result.failedSessionID, fixture.sessionID)
        XCTAssertFalse(result.stoppedEarly)
        XCTAssertTrue(result.deleted.isEmpty)
    }

    func testOwnedCleanupPreservesConflictingTranscriptsAndImagesAtAdmissionAndCommit() async throws {
        for lateConflict in [false, true] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
            let root = fixture.storageURL
            await fixture.service.test_setWorkspaceRootOverride(root)
            let id = UUID()
            let document = root.appendingPathComponent("Workspace-Original-\(id)/workspace.json")
            let workspace = WorkspaceModel(id: id, name: "Renamed", repoPaths: []).registered(at: document)
            try FileManager.default.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: document)
            let owner = UUID()
            let child = AgentSession(workspaceID: id, ownedSubagentOf: owner)
            let file = try await fixture.service.saveAgentSession(child, for: workspace)
            let folder = file.deletingLastPathComponent()
            let index = folder.appendingPathComponent("AgentSessionIndex.json")
            let original = try Data(contentsOf: file)
            let originalIndex = try Data(contentsOf: index)
            let other = root.appendingPathComponent("Workspace-Renamed-\(id)/AgentSessions")
            let sibling = other.appendingPathComponent(file.lastPathComponent)
            let different = try JSONEncoder().encode(AgentSession(id: child.id, workspaceID: id, name: "Other", ownedSubagentOf: owner))
            let images = [folder, other].map { $0.appendingPathComponent("attachments/\(child.id)/image.png") }
            let image = Data([1, 2, 3])
            for url in images {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try image.write(to: url)
            }
            if !lateConflict { try different.write(to: sibling) }
            let result = try await fixture.service.deleteOwnedSubagents(
                [child.id], ownerID: owner, workspace: workspace,
                deadline: ContinuousClock().now.advanced(by: .seconds(10)),
                commitIsCurrent: { _ in
                    if lateConflict { try different.write(to: sibling) }
                    return true
                }, canUnlink: { _ in true }
            )
            XCTAssertEqual(result.failedSessionID, child.id)
            XCTAssertTrue(result.deleted.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(try Data(contentsOf: index), originalIndex)
            XCTAssertEqual(try Data(contentsOf: sibling), different)
            for url in images {
                XCTAssertEqual(try Data(contentsOf: url), image)
            }
        }
    }

    func testOwnedSubagentExpiredDeadlineDoesNotAdmitUnlinkOrIndexWrite() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let owner = UUID()
        let session = AgentSession(
            id: fixture.sessionID, workspaceID: fixture.workspace.id, name: "Deadline", itemCount: 0,
            parentSessionID: owner, ownedSubagentOf: owner
        )
        let url = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let originalWrites = await fixture.service.test_metadataIndexWriteCount(forAgentSessionsFolder: fixture.agentSessionsFolder)
        let result = try await fixture.service.deleteOwnedSubagents(
            [session.id], ownerID: owner, workspace: fixture.workspace, deadline: ContinuousClock().now,
            canUnlink: { _ in false }
        )
        XCTAssertTrue(result.stoppedEarly)
        XCTAssertTrue(result.deleted.isEmpty)
        XCTAssertNil(result.failedSessionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let writes = await fixture.service.test_metadataIndexWriteCount(forAgentSessionsFolder: fixture.agentSessionsFolder)
        XCTAssertEqual(writes, originalWrites)
    }

    func testBatchDeleteIgnoresTraversalAndAbsoluteMetadataIndexFilenames() async throws {
        let cases: [(String, (URL) -> String)] = [
            ("traversal", { _ in "../external-sentinel.json" }),
            ("absolute", { storageURL in
                storageURL.appendingPathComponent("external-sentinel.json").path
            })
        ]

        for (label, filenameForStorageURL) in cases {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
            let sentinelURL = fixture.storageURL.appendingPathComponent("external-sentinel.json")
            try Data("sentinel-\(label)".utf8).write(to: sentinelURL, options: .atomic)
            try writeMetadataIndex(filename: filenameForStorageURL(fixture.storageURL), fixture: fixture)

            let failures = await fixture.service.deleteAgentSessions(
                forComposeTabIDs: [fixture.tabID],
                for: fixture.workspace
            )

            XCTAssertTrue(failures.isEmpty, "\(label): \(failures)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path), label)
        }
    }

    func testLateSiblingRefusesOrdinaryAndTabDeletionWithoutCommittingTombstone() async throws {
        for byTab in [false, true] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
            let root = fixture.storageURL
            await fixture.service.test_setWorkspaceRootOverride(root)
            let id = UUID()
            let document = root.appendingPathComponent("Workspace-Original-\(id)/workspace.json")
            let workspace = WorkspaceModel(id: id, name: "Renamed", repoPaths: []).registered(at: document)
            try FileManager.default.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: document)
            let session = AgentSession(workspaceID: id, composeTabID: fixture.tabID, name: "Keep")
            let file = try await fixture.service.saveAgentSession(session, for: workspace)
            let folder = file.deletingLastPathComponent()
            let index = folder.appendingPathComponent("AgentSessionIndex.json")
            let image = folder.appendingPathComponent("attachments/\(session.id)/image.png")
            try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: image)
            let original = try Data(contentsOf: file)
            let previousIndex = try Data(contentsOf: index)
            let other = root.appendingPathComponent("Workspace-Renamed-\(id)/AgentSessions/\(file.lastPathComponent)")
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fence: @Sendable () async -> Bool = {
                (try? original.write(to: other)) != nil
            }
            do {
                try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                    if byTab {
                        try await fixture.service.deleteAgentSessions(forComposeTabID: fixture.tabID, for: workspace)
                    } else {
                        try await fixture.service.deleteAgentSession(id: session.id, for: workspace)
                    }
                }
                XCTFail("Late history conflict was ignored")
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(try Data(contentsOf: other), original)
            XCTAssertEqual(try Data(contentsOf: index), previousIndex)
            XCTAssertEqual(try Data(contentsOf: image), Data([1]))
            try FileManager.default.removeItem(at: other)
            _ = try await fixture.service.saveAgentSession(session, for: workspace)
        }
    }

    func testDeleteRechecksSessionOwnerAndTabAssignmentAfterDraining() async throws {
        for byTab in [false, true] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
            let root = fixture.storageURL
            await fixture.service.test_setWorkspaceRootOverride(root)
            let id = UUID()
            let document = root.appendingPathComponent("Workspace-Original-\(id)/workspace.json")
            let workspace = WorkspaceModel(id: id, name: "Renamed", repoPaths: []).registered(at: document)
            try FileManager.default.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: document)
            let session = AgentSession(workspaceID: id, composeTabID: fixture.tabID, name: "Keep")
            let file = try await fixture.service.saveAgentSession(session, for: workspace)
            let folder = file.deletingLastPathComponent()
            let index = folder.appendingPathComponent("AgentSessionIndex.json")
            let original = try Data(contentsOf: file)
            let previousIndex = try Data(contentsOf: index)
            var reassigned = session
            if byTab { reassigned.composeTabID = UUID() } else { reassigned.workspaceID = UUID() }
            let replacement = try JSONEncoder().encode(reassigned)
            let fence: @Sendable () async -> Bool = {
                (try? replacement.write(to: file, options: .atomic)) != nil
            }
            do {
                try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                    if byTab {
                        try await fixture.service.deleteAgentSessions(forComposeTabID: fixture.tabID, for: workspace)
                    } else {
                        try await fixture.service.deleteAgentSession(id: session.id, for: workspace)
                    }
                }
                XCTFail("The session changed owners during the drain")
            } catch is AgentSessionDestructiveCommitRefused {}
            XCTAssertEqual(try Data(contentsOf: file), replacement)
            XCTAssertEqual(try Data(contentsOf: index), previousIndex)
            try original.write(to: file, options: .atomic)
            _ = try await fixture.service.saveAgentSession(session, for: workspace)
        }
    }

    func testDestructiveCommitFenceRefusesAfterAuthorityEndsAndKeepsTheFile() async throws {
        for authorityHolds in [false, true] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
            let filename = agentSessionFilename(for: fixture.sessionID)
            let fileURL = fixture.agentSessionsFolder.appendingPathComponent(filename)
            try writeSession(
                AgentSession(
                    id: fixture.sessionID, workspaceID: fixture.workspace.id, composeTabID: fixture.tabID,
                    name: "Fenced deletion", itemCount: 0
                ),
                to: fileURL
            )
            // The fence runs after admission and writer draining, at the commit point itself.
            let fence: @Sendable () async -> Bool = { authorityHolds }
            do {
                try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                    try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
                }
                XCTAssertTrue(authorityHolds, "a refused fence must throw")
            } catch is AgentSessionDestructiveCommitRefused {
                XCTAssertFalse(authorityHolds)
            }
            XCTAssertEqual(
                FileManager.default.fileExists(atPath: fileURL.path), !authorityHolds,
                "authority that ended before commit deletes nothing"
            )
        }
    }

    @MainActor
    func testPendingDeletionDoesNotDiscardAnAlreadyAdmittedSaveBeforeItsCommitFence() async throws {
        for authorityHolds in [false, true] {
            let registry = AgentSessionDeletionRegistry.shared
            registry.test_reset()
            let fixture = try makeFixture()
            addTeardownBlock {
                await fixture.service.test_setBeforeSessionWriteHook(nil)
                await MainActor.run { registry.test_reset() }
                try? FileManager.default.removeItem(at: fixture.storageURL)
            }
            var session = AgentSession(
                id: fixture.sessionID, workspaceID: fixture.workspace.id, composeTabID: fixture.tabID,
                name: "Before concurrent save", itemCount: 0
            )
            let fileURL = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
            let writerFence = TestReleaseFence(name: "admitted session writer")
            let commitFence = TestReleaseFence(name: "reversible deletion commit fence")
            defer {
                writerFence.release()
                commitFence.release()
            }
            await fixture.service.test_setBeforeSessionWriteHook { url in
                guard url.standardizedFileURL == fileURL.standardizedFileURL else { return }
                await writerFence.enterAndWait()
            }
            session.name = "Admitted save must survive refusal"
            let pendingSession = session
            let saveTask = Task { try await fixture.service.saveAgentSession(pendingSession, for: fixture.workspace) }
            addTeardownBlock {
                writerFence.release()
                commitFence.release()
                _ = await saveTask.result
            }
            guard await writerFence.waitUntilEntered() else { return }
            let deletionTask = Task {
                let fence: @Sendable () async -> Bool = {
                    await commitFence.enterAndWait()
                    return authorityHolds
                }
                try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                    try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
                }
            }
            addTeardownBlock {
                writerFence.release()
                commitFence.release()
                _ = await deletionTask.result
            }
            await fixture.service.test_waitUntilDeletionTombstone(for: fileURL)
            writerFence.release()
            guard await commitFence.waitUntilEntered() else { return }
            _ = try await saveTask.value

            XCTAssertTrue(registry.isDeletionInProgress(sessionID: fixture.sessionID))
            let duringAdmission = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: fileURL))
            XCTAssertEqual(duringAdmission.name, pendingSession.name)
            let metadataDuringAdmission = try await fixture.service.listAgentSessionsMeta(for: fixture.workspace)
            XCTAssertEqual(metadataDuringAdmission.first { $0.id == fixture.sessionID }?.name, pendingSession.name)
            await assertSaveBlockedByDeletion(pendingSession, fixture: fixture)

            commitFence.release()
            do {
                try await deletionTask.value
                XCTAssertTrue(authorityHolds)
            } catch is AgentSessionDestructiveCommitRefused {
                XCTAssertFalse(authorityHolds)
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: fileURL.path), !authorityHolds)
            if authorityHolds {
                XCTAssertEqual(registry.state(forSessionID: fixture.sessionID), .committed)
                let metadata = try await fixture.service.listAgentSessionsMeta(for: fixture.workspace)
                XCTAssertFalse(metadata.contains { $0.id == fixture.sessionID })
                await assertSaveBlockedByDeletion(pendingSession, fixture: fixture)
            } else {
                XCTAssertNil(registry.state(forSessionID: fixture.sessionID))
                let retained = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: fileURL))
                XCTAssertEqual(retained.name, pendingSession.name)
                session.name = "Save after refused deletion"
                _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
                let metadata = try await fixture.service.listAgentSessionsMeta(for: fixture.workspace)
                XCTAssertEqual(metadata.first { $0.id == fixture.sessionID }?.name, session.name)
            }
        }
    }

    @MainActor
    func testOverlappingDeletionRefusalCannotReleasePendingOrCommittedSaveFence() async throws {
        for refusalFinishesFirst in [false, true] {
            let registry = AgentSessionDeletionRegistry.shared
            registry.test_reset()
            let fixture = try makeFixture()
            addTeardownBlock {
                await MainActor.run { registry.test_reset() }
                try? FileManager.default.removeItem(at: fixture.storageURL)
            }
            let session = AgentSession(id: fixture.sessionID, workspaceID: fixture.workspace.id, composeTabID: fixture.tabID)
            let fileURL = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
            let refusedFence = TestReleaseFence(name: "overlapping refused deletion")
            let allowedFence = TestReleaseFence(name: "overlapping allowed deletion")
            defer {
                refusedFence.release()
                allowedFence.release()
            }
            let refusedTask = Task {
                let fence: @Sendable () async -> Bool = {
                    await refusedFence.enterAndWait()
                    return false
                }
                try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                    try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
                }
            }
            addTeardownBlock {
                refusedFence.release()
                allowedFence.release()
                _ = await refusedTask.result
            }
            guard await refusedFence.waitUntilEntered() else { return }
            let allowedTask = Task {
                let fence: @Sendable () async -> Bool = {
                    await allowedFence.enterAndWait()
                    return true
                }
                try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                    try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
                }
            }
            addTeardownBlock {
                refusedFence.release()
                allowedFence.release()
                _ = await allowedTask.result
            }
            guard await allowedFence.waitUntilEntered() else { return }
            if !refusalFinishesFirst {
                allowedFence.release()
                try await allowedTask.value
                XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
            }
            refusedFence.release()
            do {
                try await refusedTask.value
                XCTFail("The refused deletion must report refusal")
            } catch is AgentSessionDestructiveCommitRefused {}
            await assertSaveBlockedByDeletion(session, fixture: fixture)
            if refusalFinishesFirst {
                XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
                XCTAssertTrue(registry.isDeletionInProgress(sessionID: fixture.sessionID))
                allowedFence.release()
                try await allowedTask.value
            }
            XCTAssertEqual(registry.state(forSessionID: fixture.sessionID), .committed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
            await assertSaveBlockedByDeletion(session, fixture: fixture)
            let metadata = try await fixture.service.listAgentSessionsMeta(for: fixture.workspace)
            XCTAssertFalse(metadata.contains { $0.id == fixture.sessionID })
        }
    }

    @MainActor
    func testLateSaveCannotUnlinkAReplacementAfterDeletion() async throws {
        let registry = AgentSessionDeletionRegistry.shared
        registry.test_reset()
        defer { registry.test_reset() }
        for changeOwner in [false, true] {
            let fixture = try makeFixture()
            let document = fixture.storageURL.appendingPathComponent("workspace.json")
            let workspace = fixture.workspace.registered(at: document)
            try JSONEncoder().encode(workspace).write(to: document)
            let session = AgentSession(id: fixture.sessionID, workspaceID: workspace.id, composeTabID: fixture.tabID)
            let file = try await fixture.service.saveAgentSession(session, for: workspace)
            let fence = TestReleaseFence(name: "receipt issued before deletion and replacement")
            await fixture.service.test_setAfterSessionWriteHook { _ in await fence.enterAndWait() }
            let save = Task { try await fixture.service.saveAgentSession(session, for: workspace) }
            addTeardownBlock {
                fence.release()
                _ = await save.result
                await fixture.service.test_setAfterSessionWriteHook(nil)
                try? FileManager.default.removeItem(at: fixture.storageURL)
            }
            guard await fence.waitUntilEntered() else { return }
            let original = try Data(contentsOf: file)
            try await fixture.service.deleteAgentSession(id: session.id, for: workspace)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

            if changeOwner {
                try JSONEncoder().encode(["id": UUID()]).write(to: document, options: .atomic)
            }
            // The same bytes republished by another writer still have a different file identity.
            try original.write(to: file, options: .atomic)
            let index = fixture.agentSessionsFolder.appendingPathComponent("AgentSessionIndex.json")
            let sentinel = Data("replacement index".utf8)
            try sentinel.write(to: index, options: .atomic)
            fence.release()
            do {
                _ = try await save.value
                XCTFail("A late writer must observe the committed deletion")
            } catch let AgentSessionDataError.sessionDeleted(id) {
                XCTAssertEqual(id, session.id)
            }
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(try Data(contentsOf: index), sentinel)
        }
    }

    func testDeletionDoesNotFollowAReplacedAttachmentDirectory() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let session = AgentSession(id: fixture.sessionID, workspaceID: fixture.workspace.id, composeTabID: fixture.tabID)
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let image = try writeRetainedImage(in: store, sessionID: session.id)
        let other = fixture.storageURL.appendingPathComponent("unrelated")
        try FileManager.default.moveItem(at: store.rootURL, to: other)
        try FileManager.default.createSymbolicLink(at: store.rootURL, withDestinationURL: other)
        let before = try Data(contentsOf: image)
        try await fixture.service.deleteAgentSession(id: session.id, for: fixture.workspace)
        XCTAssertEqual(try Data(contentsOf: image), before)
    }

    @MainActor
    func testCommittedDeletionRejectsSaveReturningFromItsWrite() async throws {
        let registry = AgentSessionDeletionRegistry.shared
        registry.test_reset()
        let fixture = try makeFixture()
        addTeardownBlock {
            await fixture.service.test_setAfterSessionWriteHook(nil)
            await MainActor.run { registry.test_reset() }
            try? FileManager.default.removeItem(at: fixture.storageURL)
        }
        var session = AgentSession(id: fixture.sessionID, workspaceID: fixture.workspace.id, composeTabID: fixture.tabID)
        let fileURL = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        let metadataURL = fixture.agentSessionsFolder.appendingPathComponent("AgentSessionIndex.json")
        let writeCompletionFence = TestReleaseFence(name: "completed session write before deletion check")
        defer { writeCompletionFence.release() }
        await fixture.service.test_setAfterSessionWriteHook { url in
            guard url.standardizedFileURL == fileURL.standardizedFileURL else { return }
            await writeCompletionFence.enterAndWait()
        }
        session.name = "Save paused after writing its transcript"
        let pendingSession = session
        let saveTask = Task { try await fixture.service.saveAgentSession(pendingSession, for: fixture.workspace) }
        addTeardownBlock {
            writeCompletionFence.release()
            _ = await saveTask.result
        }
        guard await writeCompletionFence.waitUntilEntered() else { return }
        let deletionTask = Task { try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace) }
        addTeardownBlock {
            writeCompletionFence.release()
            _ = await deletionTask.result
        }
        await fixture.service.test_waitUntilDeletionTombstone(for: fileURL)
        let deletionState = await registry.waitForDeletionAttemptToSettle(sessionID: fixture.sessionID)
        XCTAssertEqual(deletionState, .committed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        writeCompletionFence.release()
        do {
            _ = try await saveTask.value
            XCTFail("A save returning after committed deletion must not acknowledge durability")
        } catch let AgentSessionDataError.sessionDeleted(sessionID) {
            XCTAssertEqual(sessionID, fixture.sessionID)
        }
        try await deletionTask.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let metadata = try await fixture.service.listAgentSessionsMeta(for: fixture.workspace)
        XCTAssertFalse(metadata.contains { $0.id == fixture.sessionID })
        let diskIndex = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: metadataURL))
        XCTAssertFalse(diskIndex.entries.contains { $0.id == fixture.sessionID })
        await assertSaveBlockedByDeletion(session, fixture: fixture)
    }

    func testBatchDeleteIgnoresNestedAndMalformedMetadataIndexFilenames() async throws {
        let cases: [(String, String, String)] = [
            ("nested", "nested/nested-sentinel.json", "nested/nested-sentinel.json"),
            ("malformed", "AgentSession-not-a-uuid.json", "AgentSession-not-a-uuid.json")
        ]

        for (label, indexFilename, targetRelativePath) in cases {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
            let targetURL = fixture.agentSessionsFolder.appendingPathComponent(targetRelativePath)
            try FileManager.default.createDirectory(
                at: targetURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("sentinel-\(label)".utf8).write(to: targetURL, options: .atomic)
            try writeMetadataIndex(filename: indexFilename, fixture: fixture)

            let failures = await fixture.service.deleteAgentSessions(
                forComposeTabIDs: [fixture.tabID],
                for: fixture.workspace
            )

            XCTAssertTrue(failures.isEmpty, "\(label): \(failures)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: targetURL.path), label)
        }
    }

    func testBatchDeleteRejectsMismatchedFilenameAndDecodedSessionID() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let otherSessionID = UUID()
        let mismatchedFilename = agentSessionFilename(for: otherSessionID)
        let mismatchedURL = fixture.agentSessionsFolder.appendingPathComponent(mismatchedFilename)
        try writeSession(
            AgentSession(
                id: fixture.sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: fixture.tabID,
                name: "Mismatched session identity",
                itemCount: 0
            ),
            to: mismatchedURL
        )
        try writeMetadataIndex(filename: mismatchedFilename, fixture: fixture)

        let failures = await fixture.service.deleteAgentSessions(
            forComposeTabIDs: [fixture.tabID],
            for: fixture.workspace
        )

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mismatchedURL.path))
    }

    func testBatchDeleteRejectsMismatchedComposeTabID() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let otherTabID = UUID()
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try writeSession(
            AgentSession(
                id: fixture.sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: otherTabID,
                name: "Mismatched tab identity",
                itemCount: 0
            ),
            to: sessionURL
        )
        try writeMetadataIndex(filename: sessionURL.lastPathComponent, fixture: fixture)

        let failures = await fixture.service.deleteAgentSessions(
            forComposeTabIDs: [fixture.tabID],
            for: fixture.workspace
        )

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionURL.path))
    }

    func testBatchDeleteRejectsSymlinkedSessionFileAndPreservesExternalSentinel() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let sentinelURL = fixture.storageURL.appendingPathComponent("symlink-sentinel.json")
        try writeSession(
            AgentSession(
                id: fixture.sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: fixture.tabID,
                name: "Symlink sentinel",
                itemCount: 0
            ),
            to: sentinelURL
        )
        let symlinkURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: sentinelURL)
        try writeMetadataIndex(filename: symlinkURL.lastPathComponent, fixture: fixture)

        let failures = await fixture.service.deleteAgentSessions(
            forComposeTabIDs: [fixture.tabID],
            for: fixture.workspace
        )

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))
    }

    func testBatchDeleteRemovesValidIndexedSessionFile() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try writeSession(
            AgentSession(
                id: fixture.sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: fixture.tabID,
                name: "Valid session",
                itemCount: 0
            ),
            to: sessionURL
        )
        try writeMetadataIndex(filename: sessionURL.lastPathComponent, fixture: fixture)

        let failures = await fixture.service.deleteAgentSessions(
            forComposeTabIDs: [fixture.tabID],
            for: fixture.workspace
        )

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionURL.path))
    }

    func testDeletingSessionRemovesItsRetainedAttachmentFolderOnly() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try writeSession(
            AgentSession(
                id: fixture.sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: fixture.tabID,
                name: "Session with images",
                itemCount: 0
            ),
            to: sessionURL
        )
        try writeMetadataIndex(filename: sessionURL.lastPathComponent, fixture: fixture)
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let ownImage = try writeRetainedImage(in: store, sessionID: fixture.sessionID)
        let otherImage = try writeRetainedImage(in: store, sessionID: UUID())

        let failures = await fixture.service.deleteAgentSessions(
            forComposeTabIDs: [fixture.tabID],
            for: fixture.workspace
        )

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownImage.deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherImage.path))
    }

    func testDeletingSessionByIDRemovesItsRetainedAttachmentFolder() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try writeSession(
            AgentSession(
                id: fixture.sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: fixture.tabID,
                name: "Session with images",
                itemCount: 0
            ),
            to: sessionURL
        )
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let ownImage = try writeRetainedImage(in: store, sessionID: fixture.sessionID)

        try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)

        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownImage.path))
    }

    func testDeletionDrainsPausedRetentionBeforeRemovingImages() async throws {
        try await checkPausedRetentionDeletion(authorityHolds: true)
    }

    func testFailedDeletionPreservesPausedRetentionAndItsRewrittenPaths() async throws {
        try await checkPausedRetentionDeletion(authorityHolds: false)
    }

    private func checkPausedRetentionDeletion(authorityHolds: Bool) async throws {
        let fixture = try makeFixture()
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try writeSession(AgentSession(id: fixture.sessionID, workspaceID: fixture.workspace.id, name: "Paused images", itemCount: 0), to: sessionURL)
        let attachment = try writeTemporaryImage(fixture: fixture)
        let gate = TestReleaseFence(name: "attachment move before deletion")
        defer { gate.release() }
        await fixture.service.test_setBeforeAttachmentRetentionHook { _ in await gate.enterAndWait() }
        let move = Task {
            await fixture.service.retainConsumedAttachments(
                [attachment], sessionID: fixture.sessionID, store: store, workspaceDirectory: fixture.storageURL
            )
        }
        addTeardownBlock {
            gate.release()
            _ = await move.value
            await fixture.service.test_setBeforeAttachmentRetentionHook(nil)
            try? FileManager.default.removeItem(at: fixture.storageURL)
        }
        guard await gate.waitUntilEntered() else { return }
        let deletion = Task {
            let fence: @Sendable () async -> Bool = { authorityHolds }
            try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
            }
        }
        addTeardownBlock {
            gate.release()
            _ = await deletion.result
        }
        await fixture.service.test_waitUntilDeletionTombstone(for: sessionURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionURL.path), "Deletion must wait for the admitted move")
        gate.release()
        do {
            try await deletion.value
            XCTAssertTrue(authorityHolds)
        } catch is AgentSessionDestructiveCommitRefused {
            XCTAssertFalse(authorityHolds)
        }
        let result = await move.value
        XCTAssertEqual(result.retained.isEmpty, authorityHolds, "Only committed deletions suppress rewritten paths")
        XCTAssertEqual(FileManager.default.fileExists(atPath: sessionURL.path), !authorityHolds)
        XCTAssertEqual(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: fixture.sessionID).path), !authorityHolds)
        if case let .localFile(path) = attachment.source {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    func testLateRetentionCannotRecreateDeletedSessionFolder() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let attachment = try writeTemporaryImage(fixture: fixture)
        // An absent transcript is still durably deleted and must fence a late worker admission.
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try await fixture.service.deleteAgentSessionFile(sessionURL)
        let result = await fixture.service.retainConsumedAttachments(
            [attachment], sessionID: fixture.sessionID, store: store, workspaceDirectory: fixture.storageURL
        )
        XCTAssertTrue(result.retained.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: fixture.sessionID).path))
        if case let .localFile(path) = attachment.source {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), "Rejected consumed images are cleaned up")
        }
    }

    func testDeletionDrainsHandoffCopyForBothSourceAndDestination() async throws {
        let policies: [AgentSessionAttachmentStore.HandoffMissingImagePolicy] = [.strict, .omitMissingImagesForHumanHandoff]
        for (deleteParent, policy) in policies.flatMap({ policy in [true, false].map { ($0, policy) } }) {
            let fixture = try makeFixture()
            let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
            let childID = UUID()
            let source = try writeTemporaryImage(fixture: fixture)
            let attachment = try XCTUnwrap(store.retain(
                [source], sessionID: fixture.sessionID,
                temporaryRoot: AgentAttachmentStore.managedStorageRootURL(for: fixture.storageURL)
            ).retained[source.id])
            guard case let .localFile(parentPath) = attachment.source else { return XCTFail("Missing parent image") }
            let originalBytes = try Data(contentsOf: URL(fileURLWithPath: parentPath))
            for id in [fixture.sessionID, childID] {
                try writeSession(
                    AgentSession(id: id, workspaceID: fixture.workspace.id, name: "Handoff copy", itemCount: 0),
                    to: fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: id))
                )
            }
            let gate = TestReleaseFence(name: "handoff copy before deletion")
            defer { gate.release() }
            await fixture.service.test_setBeforeHandoffAttachmentCopyHook { _ in await gate.enterAndWait() }
            let copy = Task {
                try await fixture.service.copyHandoffAttachments(
                    [attachment], sourceSessionID: fixture.sessionID, destinationSessionID: childID,
                    store: store, temporaryRoot: nil, missingImagePolicy: policy
                )
            }
            addTeardownBlock {
                gate.release()
                _ = await copy.result
                await fixture.service.test_setBeforeHandoffAttachmentCopyHook(nil)
                try? FileManager.default.removeItem(at: fixture.storageURL)
            }
            guard await gate.waitUntilEntered() else { return }
            let deletedID = deleteParent ? fixture.sessionID : childID
            let deletedURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: deletedID))
            let deletion = Task {
                try await fixture.service.deleteAgentSession(id: deletedID, for: fixture.workspace)
            }
            addTeardownBlock {
                gate.release()
                _ = await deletion.result
            }
            await fixture.service.test_waitUntilDeletionTombstone(for: deletedURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: deletedURL.path), "Deletion must join the admitted copy")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: parentPath)), originalBytes)
            gate.release()
            try await deletion.value
            do {
                let copied = try await copy.value
                XCTAssertTrue(deleteParent, "A committed child deletion must refuse copied paths")
                let child = try XCTUnwrap(copied[attachment.id])
                guard case let .localFile(childPath) = child.source else { return XCTFail("Missing child image") }
                XCTAssertTrue(store.isRetainedPath(childPath, sessionID: childID))
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: childPath)), originalBytes)
                XCTAssertFalse(FileManager.default.fileExists(atPath: parentPath))
            } catch let AgentSessionDataError.sessionDeleted(id) {
                XCTAssertFalse(deleteParent)
                XCTAssertEqual(id, childID)
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: childID).path))
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: parentPath)), originalBytes)
            }
            // The tombstone also refuses a later operation, rather than letting it recreate files.
            do {
                _ = try await fixture.service.copyHandoffAttachments(
                    [attachment], sourceSessionID: fixture.sessionID, destinationSessionID: childID,
                    store: store, temporaryRoot: nil, missingImagePolicy: policy
                )
                XCTFail("A deleted source or destination must close copy admission")
            } catch let AgentSessionDataError.sessionDeleted(id) {
                XCTAssertEqual(id, deletedID)
            }
        }
    }

    func testCancelledHandoffCopyLeavesParentUntouchedAndNoChildFiles() async throws {
        let fixture = try makeFixture()
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let attachment = try writeTemporaryImage(fixture: fixture)
        let childID = UUID()
        let gate = TestReleaseFence(name: "handoff copy before cancellation")
        defer { gate.release() }
        await fixture.service.test_setBeforeHandoffAttachmentCopyHook { _ in await gate.enterAndWait() }
        let copy = Task {
            try await fixture.service.copyHandoffAttachments(
                [attachment], sourceSessionID: fixture.sessionID, destinationSessionID: childID,
                store: store, temporaryRoot: AgentAttachmentStore.managedStorageRootURL(for: fixture.storageURL),
                missingImagePolicy: .omitMissingImagesForHumanHandoff
            )
        }
        addTeardownBlock {
            gate.release()
            _ = await copy.result
            await fixture.service.test_setBeforeHandoffAttachmentCopyHook(nil)
            try? FileManager.default.removeItem(at: fixture.storageURL)
        }
        guard await gate.waitUntilEntered() else { return }
        copy.cancel()
        gate.release()
        do {
            _ = try await copy.value
            XCTFail("Cancellation must fail the copy")
        } catch is CancellationError {}
        guard case let .localFile(path) = attachment.source else { return XCTFail("Missing source path") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: childID).path))
    }

    func testFailedDeletionReopensRetentionAdmission() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.storageURL) }
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let attachment = try writeTemporaryImage(fixture: fixture)
        let fence: @Sendable () async -> Bool = { false }
        do {
            try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
            }
            XCTFail("Deletion must fail when its authority ends")
        } catch is AgentSessionDestructiveCommitRefused {}
        let result = await fixture.service.retainConsumedAttachments(
            [attachment], sessionID: fixture.sessionID, store: store, workspaceDirectory: fixture.storageURL
        )
        XCTAssertNotNil(result.retained[attachment.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: fixture.sessionID).path))
    }

    func testLateRetentionWaitsForAllOverlappingFailedDeletions() async throws {
        try await checkLateRetentionAcrossOverlappingDeletions(secondDeletionCommits: false)
    }

    func testLateRetentionStaysFencedWhenAnOverlappingDeletionCommits() async throws {
        try await checkLateRetentionAcrossOverlappingDeletions(secondDeletionCommits: true)
    }

    private func checkLateRetentionAcrossOverlappingDeletions(secondDeletionCommits: Bool) async throws {
        let fixture = try makeFixture()
        let store = AgentSessionAttachmentStore(agentSessionsFolder: fixture.agentSessionsFolder)
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        try writeSession(AgentSession(id: fixture.sessionID, workspaceID: fixture.workspace.id, name: "Overlapping deletion", itemCount: 0), to: sessionURL)
        let attachment = try writeTemporaryImage(fixture: fixture)
        let firstGate = TestReleaseFence(name: "first deletion at commit")
        let secondGate = TestReleaseFence(name: "second deletion at commit")
        defer {
            firstGate.release()
            secondGate.release()
        }
        let firstDeletion = Task {
            let fence: @Sendable () async -> Bool = { await firstGate.enterAndWait()
                return false
            }
            try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                try await fixture.service.deleteAgentSessionFile(sessionURL)
            }
        }
        addTeardownBlock {
            firstGate.release()
            secondGate.release()
            _ = await firstDeletion.result
            try? FileManager.default.removeItem(at: fixture.storageURL)
        }
        guard await firstGate.waitUntilEntered() else { return }
        let secondDeletion = Task {
            let fence: @Sendable () async -> Bool = { await secondGate.enterAndWait()
                return secondDeletionCommits
            }
            try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
                try await fixture.service.deleteAgentSessionFile(sessionURL)
            }
        }
        addTeardownBlock {
            firstGate.release()
            secondGate.release()
            _ = await secondDeletion.result
        }
        guard await secondGate.waitUntilEntered() else { return }
        let retention = Task {
            await fixture.service.retainConsumedAttachments(
                [attachment], sessionID: fixture.sessionID, store: store, workspaceDirectory: fixture.storageURL
            )
        }
        addTeardownBlock {
            firstGate.release()
            secondGate.release()
            _ = await retention.value
        }
        try await AsyncTestWait.waitUntil("late retention waits for deletion outcomes") {
            await fixture.service.test_attachmentRetentionDeletionWaiterCount(for: sessionURL) == 1
        }
        firstGate.release()
        do {
            try await firstDeletion.value
            XCTFail("The first deletion must be refused")
        } catch is AgentSessionDestructiveCommitRefused {}
        let remainingWaiters = await fixture.service.test_attachmentRetentionDeletionWaiterCount(for: sessionURL)
        XCTAssertEqual(remainingWaiters, 1, "One failed attempt must not reopen admission while another owns deletion")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: fixture.sessionID).path))
        if case let .localFile(path) = attachment.source {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Reversible deletion must not discard a late consumed image")
        }
        secondGate.release()
        do {
            try await secondDeletion.value
            XCTAssertTrue(secondDeletionCommits)
        } catch is AgentSessionDestructiveCommitRefused {
            XCTAssertFalse(secondDeletionCommits)
        }
        let result = await retention.value
        XCTAssertEqual(Set(result.retained.keys), secondDeletionCommits ? [] : [attachment.id])
        XCTAssertEqual(FileManager.default.fileExists(atPath: sessionURL.path), !secondDeletionCommits)
        XCTAssertEqual(FileManager.default.fileExists(atPath: store.sessionFolderURL(sessionID: fixture.sessionID).path), !secondDeletionCommits)
        if let retained = result.retained[attachment.id], case let .localFile(path) = retained.source {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Failed deletions must leave a usable rewritten path")
        }
        if case let .localFile(path) = attachment.source {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    private func writeTemporaryImage(fixture: BatchDeleteFixture) throws -> AgentFileAttachment {
        let root = AgentAttachmentStore.managedStorageRootURL(for: fixture.storageURL)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = root.appendingPathComponent("\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        return AgentFileAttachment(source: .localFile(path: image.path), title: "Consumed image")
    }

    private func writeRetainedImage(in store: AgentSessionAttachmentStore, sessionID: UUID) throws -> URL {
        let folder = store.sessionFolderURL(sessionID: sessionID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let imageURL = folder.appendingPathComponent("\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imageURL)
        return imageURL
    }

    @MainActor
    func testTerminationRefusesDeletionWithoutDiscardingSaveBeforeAdmission() async throws {
        let registry = AgentSessionDeletionRegistry.shared
        registry.test_reset()
        let fixture = try makeFixture()
        addTeardownBlock {
            await fixture.service.test_setBeforeSessionWriteHook(nil)
            await fixture.service.test_setBeforeDeletionAdmissionHook(nil)
            await MainActor.run { registry.test_reset() }
            try? FileManager.default.removeItem(at: fixture.storageURL)
        }
        let sessionURL = fixture.agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: fixture.sessionID))
        var session = AgentSession(
            id: fixture.sessionID,
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Session preserved during termination",
            itemCount: 0
        )
        try writeSession(session, to: sessionURL)
        let saveFence = TestReleaseFence(name: "save before deletion admission")
        let admissionFence = TestReleaseFence(name: "deletion before registry admission")
        defer {
            saveFence.release()
            admissionFence.release()
        }
        await fixture.service.test_setBeforeSessionWriteHook { url in
            guard url.standardizedFileURL == sessionURL.standardizedFileURL else { return }
            await saveFence.enterAndWait()
        }
        await fixture.service.test_setBeforeDeletionAdmissionHook { url in
            guard url.standardizedFileURL == sessionURL.standardizedFileURL else { return }
            await admissionFence.enterAndWait()
        }
        session.name = "Save admitted before deletion"
        let pendingSession = session
        let saveTask = Task {
            try await fixture.service.saveAgentSession(
                pendingSession,
                for: fixture.workspace,
                preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: 0
            )
        }
        addTeardownBlock {
            saveFence.release()
            admissionFence.release()
            _ = await saveTask.result
        }
        guard await saveFence.waitUntilEntered() else { return }
        let deletionTask = Task {
            try await fixture.service.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
        }
        addTeardownBlock {
            saveFence.release()
            admissionFence.release()
            _ = await deletionTask.result
        }
        guard await admissionFence.waitUntilEntered() else { return }

        XCTAssertTrue(registry.freezeNewDeletionAdmissionForTermination())
        saveFence.release()
        let savedBeforeAdmission = try await saveTask.value
        XCTAssertEqual(savedBeforeAdmission.standardizedFileURL, sessionURL.standardizedFileURL)
        let beforeAdmission = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: sessionURL))
        XCTAssertEqual(beforeAdmission.name, pendingSession.name)

        admissionFence.release()
        do {
            try await deletionTask.value
            XCTFail("Termination must refuse deletion before the session file is removed")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected deletion error: \(error)")
        }

        let afterRejection = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: sessionURL))
        XCTAssertEqual(afterRejection.name, pendingSession.name)
        XCTAssertNil(registry.state(forSessionID: fixture.sessionID))
        session.name = "Saved after deletion was refused"
        let savedURL = try await fixture.service.saveAgentSession(
            session,
            for: fixture.workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: 0
        )
        XCTAssertEqual(savedURL.standardizedFileURL, sessionURL.standardizedFileURL)
        let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: sessionURL))
        XCTAssertEqual(saved.name, session.name)
    }

    private struct BatchDeleteFixture {
        let service: AgentSessionDataService
        let workspace: WorkspaceModel
        let storageURL: URL
        let agentSessionsFolder: URL
        let sessionID: UUID
        let tabID: UUID
    }

    @MainActor
    private func assertSaveBlockedByDeletion(
        _ session: AgentSession,
        fixture: BatchDeleteFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
            XCTFail("Deletion must keep new writes fenced", file: file, line: line)
        } catch let AgentSessionDataError.sessionDeleted(sessionID) {
            XCTAssertEqual(sessionID, session.id, file: file, line: line)
        } catch {
            XCTFail("Unexpected save error: \(error)", file: file, line: line)
        }
    }

    private func makeFixture() throws -> BatchDeleteFixture {
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionDataServiceDeletionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let agentSessionsFolder = storageURL.appendingPathComponent("AgentSessions", isDirectory: true)
        try FileManager.default.createDirectory(at: agentSessionsFolder, withIntermediateDirectories: true)
        let workspace = WorkspaceModel(
            name: "Agent Session Deletion",
            repoPaths: ["/tmp/repo"],
            customStoragePath: storageURL
        )
        return BatchDeleteFixture(
            service: AgentSessionDataService(),
            workspace: workspace,
            storageURL: storageURL,
            agentSessionsFolder: agentSessionsFolder,
            sessionID: UUID(),
            tabID: UUID()
        )
    }

    private func writeMetadataIndex(filename: String, fixture: BatchDeleteFixture) throws {
        let timestamp = Date(timeIntervalSinceReferenceDate: 1)
        let record = AgentSessionMetadataRecord(
            id: fixture.sessionID,
            filename: filename,
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Indexed session",
            savedAt: timestamp,
            lastUserMessageAt: nil,
            itemCount: 0,
            transcriptProjectionCounts: nil,
            hasUnknownConversationContent: false,
            agentKindRaw: nil,
            agentModelRaw: nil,
            agentReasoningEffortRaw: nil,
            lastRunStateRaw: nil,
            autoEditEnabled: true,
            parentSessionID: nil,
            isMCPOriginated: false,
            serializationVersion: nil,
            observedFileSize: nil,
            observedFileModificationDate: nil,
            lastIndexedAt: timestamp
        )
        let index = AgentSessionMetadataIndex(entries: [record])
        let indexURL = fixture.agentSessionsFolder.appendingPathComponent("AgentSessionIndex.json")
        try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
    }

    private func writeSession(_ session: AgentSession, to fileURL: URL) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(session).write(to: fileURL, options: .atomic)
    }

    private func agentSessionFilename(for id: UUID) -> String {
        "AgentSession-\(id.uuidString).json"
    }
}

final class AgentSessionMetadataCommitTests: XCTestCase {
    func testOlderWriteCompletionCannotReplaceNewerMetadata() async throws {
        let fixture = try makeFixture()
        let fence = TestReleaseFence(name: "older save before metadata publication")
        var session = fixture.session
        let fileURL = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        await fixture.service.test_setAfterSessionWriteHook { _ in await fence.enterAndWait() }
        session.name = "Older completed save"
        session.items = [
            AgentChatItemPersist(from: AgentChatItem(
                timestamp: Date(timeIntervalSinceReferenceDate: 100), kind: .user, text: "Older message"
            ))
        ]
        let olderSession = session
        let older = Task { try await fixture.service.saveAgentSession(olderSession, for: fixture.workspace) }
        addTeardownBlock {
            fence.release()
            _ = await older.result
            await fixture.service.test_setAfterSessionWriteHook(nil)
        }
        guard await fence.waitUntilEntered() else { return }
        await fixture.service.test_setAfterSessionWriteHook(nil)
        session.name = "Newer saved name"
        let latestUserMessageAt = Date(timeIntervalSinceReferenceDate: 300)
        session.items += [
            AgentChatItemPersist(from: AgentChatItem(
                timestamp: Date(timeIntervalSinceReferenceDate: 200), kind: .assistant, text: "Newer reply", sequenceIndex: 1
            )),
            AgentChatItemPersist(from: AgentChatItem(
                timestamp: latestUserMessageAt, kind: .user, text: "Newest message", sequenceIndex: 2
            ))
        ]
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        fence.release()
        _ = try await older.value

        try await assertStoredAndIndexed(
            session, fileURL: fileURL, fixture: fixture,
            expectedItemCount: 3, expectedLastUserMessageAt: latestUserMessageAt
        )
    }

    func testMetadataOnlyLoadCannotPublishOverANewerSave() async throws {
        let fixture = try makeFixture()
        let fence = TestReleaseFence(name: "loaded metadata before publication")
        var session = fixture.session
        let fileURL = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        await fixture.service.test_setBeforeLoadRepairWriteHook { _ in await fence.enterAndWait() }
        let loading = Task { try await fixture.service.loadAgentSession(from: fileURL) }
        addTeardownBlock {
            fence.release()
            _ = await loading.result
            await fixture.service.test_setBeforeLoadRepairWriteHook(nil)
        }
        guard await fence.waitUntilEntered() else { return }
        session.name = "Saved while old metadata was loading"
        _ = try await fixture.service.saveAgentSession(session, for: fixture.workspace)
        fence.release()
        _ = try await loading.value

        try await assertStoredAndIndexed(session, fileURL: fileURL, fixture: fixture)
    }

    func testCoalescedWritesPublishOnlyTheWinningPayloadAndKeepOtherFilesIndependent() async throws {
        let fixture = try makeFixture()
        let fence = TestReleaseFence(name: "first coalesced write")
        let fileURL = try await fixture.service.saveAgentSession(fixture.session, for: fixture.workspace)
        await fixture.service.test_setBeforeSessionWriteHook { url in
            guard url.standardizedFileURL == fileURL.standardizedFileURL else { return }
            await fence.enterAndWait()
        }
        var firstSession = fixture.session
        firstSession.name = "Superseded write"
        let firstPayload = firstSession
        let first = Task { try await fixture.service.saveAgentSession(firstPayload, for: fixture.workspace) }
        addTeardownBlock {
            fence.release()
            _ = await first.result
            await fixture.service.test_setBeforeSessionWriteHook(nil)
        }
        guard await fence.waitUntilEntered() else { return }
        var winner = fixture.session
        winner.name = "Winning coalesced write"
        let winningPayload = winner
        let second = Task { try await fixture.service.saveAgentSession(winningPayload, for: fixture.workspace) }
        addTeardownBlock {
            fence.release()
            _ = await second.result
        }
        try await AsyncTestWait.waitUntil("both coalesced writes admitted") {
            await fixture.service.test_pendingSessionWriteCount(for: fileURL) == 2
        }
        let independent = AgentSession(id: UUID(), workspaceID: fixture.workspace.id, name: "Independent session")
        let independentURL = try await fixture.service.saveAgentSession(independent, for: fixture.workspace)
        try await assertStoredAndIndexed(independent, fileURL: independentURL, fixture: fixture)
        fence.release()
        _ = try await first.value
        _ = try await second.value

        try await assertStoredAndIndexed(winner, fileURL: fileURL, fixture: fixture)
        let publicationCount = await fixture.service.test_pendingMetadataPublicationCount()
        XCTAssertEqual(publicationCount, 0)
    }

    func testStrictSaveRefusesSupersededSubmissionAndAcceptsCommittedWinner() async throws {
        let fixture = try makeFixture()
        let fence = TestReleaseFence(name: "strict save commit")
        let fileURL = try await fixture.service.saveAgentSession(fixture.session, for: fixture.workspace)
        await fixture.service.test_setBeforeSessionWriteHook { url in
            guard url.standardizedFileURL == fileURL.standardizedFileURL else { return }
            await fence.enterAndWait()
        }
        var superseded = fixture.session
        superseded.name = "Superseded strict submission"
        let firstPayload = superseded
        let first = Task {
            try await fixture.service.saveAgentSession(firstPayload, for: fixture.workspace, durability: .requireOwnCommit)
        }
        addTeardownBlock {
            fence.release()
            _ = await first.result
            await fixture.service.test_setBeforeSessionWriteHook(nil)
        }
        guard await fence.waitUntilEntered() else { return }

        var committed = fixture.session
        committed.name = "Committed strict submission"
        let winningPayload = committed
        let second = Task {
            try await fixture.service.saveAgentSession(winningPayload, for: fixture.workspace, durability: .requireOwnCommit)
        }
        addTeardownBlock {
            fence.release()
            _ = await second.result
        }
        try await AsyncTestWait.waitUntil("both strict saves admitted") {
            await fixture.service.test_pendingSessionWriteCount(for: fileURL) == 2
        }
        fence.release()

        switch await first.result {
        case .failure(AgentSessionDataService.StrictSaveError.superseded):
            break
        default:
            XCTFail("A superseded strict save must not report durable success")
        }
        let committedURL = try await second.value
        XCTAssertEqual(committedURL, fileURL)
        try await assertStoredAndIndexed(committed, fileURL: fileURL, fixture: fixture)
    }

    func testCoalescedWriterReturnsReceiptOnlyToTheCommittedOwner() async throws {
        let fixture = try makeFixture()
        let writer = AgentSessionDiskWriter()
        let fence = TestReleaseFence(name: "first coalesced write")
        let fileURL = fixture.storageURL.appendingPathComponent("coalesced.json")
        await writer.test_setBeforeWriteHook { url in
            guard url == fileURL.standardizedFileURL else { return }
            await fence.enterAndWait()
        }
        let first = Task { try await writer.enqueueAndWait(data: Data("first".utf8), url: fileURL) }
        addTeardownBlock {
            fence.release()
            _ = await first.result
        }
        guard await fence.waitUntilEntered() else { return }
        let winningData = Data("winning coalesced payload".utf8)
        let second = Task { try await writer.enqueueAndWait(data: winningData, url: fileURL) }
        addTeardownBlock {
            fence.release()
            _ = await second.result
        }
        try await AsyncTestWait.waitUntil("both coalesced writes admitted") {
            await writer.test_pendingWriteCount(for: fileURL) == 2
        }
        let independentURL = fixture.storageURL.appendingPathComponent("independent.json")
        let independentReceipt = try await writer.enqueueAndWait(data: Data("independent".utf8), url: independentURL)
        XCTAssertNotNil(independentReceipt)
        XCTAssertEqual(try Data(contentsOf: independentURL), Data("independent".utf8))
        fence.release()
        let firstReceipt = try await first.value
        let winningReceipt = try await second.value
        XCTAssertNil(firstReceipt, "A superseded caller has no metadata publication authority")
        let receipt = try XCTUnwrap(winningReceipt)
        XCTAssertEqual(try Data(contentsOf: fileURL), winningData)
        XCTAssertEqual(receipt.observedFileSize, Int64(winningData.count))
        let signature = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
        XCTAssertEqual(receipt.observedFileModificationDate, signature.contentModificationDate)
    }

    func testCommittedWriteKeepsItsReceiptWhenSuccessorFailsInTheSameDrain() async throws {
        let fixture = try makeFixture()
        let firstFence = TestReleaseFence(name: "A before disk")
        let secondFence = TestReleaseFence(name: "B after A committed, before disk")
        let publicationFence = TestReleaseFence(name: "receipt before metadata publication")
        let fileURL = try await fixture.service.saveAgentSession(fixture.session, for: fixture.workspace)
        await fixture.service.test_setBeforeSessionWriteHook { _ in await firstFence.enterAndWait() }
        var session = fixture.session
        session.name = "Last successful write"
        let messageDate = Date(timeIntervalSinceReferenceDate: 300)
        session.items = [AgentChatItemPersist(from: AgentChatItem(
            timestamp: messageDate, kind: .user, text: "Committed message"
        ))]
        let successfulPayload = session
        let successful = Task { try await fixture.service.saveAgentSession(successfulPayload, for: fixture.workspace) }
        addTeardownBlock {
            firstFence.release()
            secondFence.release()
            publicationFence.release()
            _ = await successful.result
            await fixture.service.test_setBeforeSessionWriteHook(nil)
            await fixture.service.test_setAfterSessionWriteHook(nil)
        }
        guard await firstFence.waitUntilEntered() else { return }
        await fixture.service.test_setBeforeSessionWriteHook { _ in await secondFence.enterAndWait() }
        var failedSession = session
        failedSession.name = "Must not be indexed"
        failedSession.items = []
        let failedPayload = failedSession
        let failed = Task { try await fixture.service.saveAgentSession(failedPayload, for: fixture.workspace) }
        addTeardownBlock {
            firstFence.release()
            secondFence.release()
            publicationFence.release()
            _ = await failed.result
        }
        try await AsyncTestWait.waitUntil("A and B admitted to the same drain") {
            await fixture.service.test_pendingSessionWriteCount(for: fileURL) == 2
        }
        firstFence.release()
        guard await secondFence.waitUntilEntered() else { return }
        let committedData = try Data(contentsOf: fileURL)
        let committed = try JSONDecoder().decode(AgentSession.self, from: committedData)
        XCTAssertEqual(committed.name, successfulPayload.name, "A physically committed before B starts")
        let backupURL = fixture.storageURL.appendingPathComponent("successful-session-backup.json")
        try FileManager.default.moveItem(at: fileURL, to: backupURL)
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        try Data("block atomic replacement".utf8).write(to: fileURL.appendingPathComponent("sentinel"))
        let obstructedWaiterCount = await fixture.service.test_pendingSessionWriteCount(for: fileURL)
        XCTAssertEqual(obstructedWaiterCount, 2, "The obstruction must not hide the admitted drain")
        // Hold successful callbacks until the original committed inode is restored. B must fail
        // a real atomic replacement; neither caller has left this disk-writer drain yet.
        await fixture.service.test_setAfterSessionWriteHook { _ in await publicationFence.enterAndWait() }
        secondFence.release()
        try await AsyncTestWait.waitUntil("same drain finished before restoring A") {
            await fixture.service.test_pendingSessionWriteCount(for: fileURL) == 0
        }
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.moveItem(at: backupURL, to: fileURL)
        XCTAssertEqual(try Data(contentsOf: fileURL), committedData)
        publicationFence.release()
        switch await failed.result {
        case .success:
            XCTFail("Replacing a directory with session data must fail")
        case let .failure(error):
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
            XCTAssertEqual((error as NSError).code, CocoaError.fileWriteUnknown.rawValue)
        }
        switch await successful.result {
        case let .success(savedURL):
            XCTAssertEqual(savedURL, fileURL)
        case let .failure(error):
            XCTFail("A committed successfully and must not receive B's error: \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), committedData, "No caller may replace restored A during publication")
        try await assertStoredAndIndexed(
            session, fileURL: fileURL, fixture: fixture,
            expectedItemCount: 1, expectedLastUserMessageAt: messageDate
        )
        let publicationCount = await fixture.service.test_pendingMetadataPublicationCount()
        XCTAssertEqual(publicationCount, 0)
    }

    private struct Fixture {
        let service: AgentSessionDataService
        let workspace: WorkspaceModel
        let session: AgentSession
        let storageURL: URL
    }

    private func makeFixture() throws -> Fixture {
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionMetadataCommitTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: storageURL, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: storageURL) }
        let workspace = WorkspaceModel(name: "Metadata receipts", repoPaths: [], customStoragePath: storageURL)
        return Fixture(
            service: AgentSessionDataService(), workspace: workspace,
            session: AgentSession(id: UUID(), workspaceID: workspace.id, name: "Initial session"),
            storageURL: storageURL
        )
    }

    private func assertStoredAndIndexed(
        _ expected: AgentSession, fileURL: URL, fixture: Fixture,
        expectedItemCount: Int? = nil, expectedLastUserMessageAt: Date? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let data = try Data(contentsOf: fileURL)
        let stored = try JSONDecoder().decode(AgentSession.self, from: data)
        XCTAssertEqual(stored.name, expected.name, file: file, line: line)
        let fast = try await fixture.service.fastMetadataRecordsIfAvailable(for: fixture.workspace)
        let record = try XCTUnwrap(fast?.records.first { $0.id == expected.id }, file: file, line: line)
        XCTAssertEqual(record.name, expected.name, file: file, line: line)
        let expectedRecord = AgentSessionMetadataRecord.record(
            from: stored, fileURL: fileURL, observedFileSize: nil, observedFileModificationDate: nil
        )
        XCTAssertEqual(record.savedAt, stored.savedAt, file: file, line: line)
        XCTAssertEqual(record.transcriptProjectionCounts, expectedRecord.transcriptProjectionCounts, file: file, line: line)
        XCTAssertEqual(record.transcriptTurnCount, expectedRecord.transcriptTurnCount, file: file, line: line)
        XCTAssertEqual(record.firstActivityAt, expectedRecord.firstActivityAt, file: file, line: line)
        XCTAssertEqual(record.lastActivityAt, expectedRecord.lastActivityAt, file: file, line: line)
        if let expectedItemCount {
            XCTAssertEqual(stored.itemCount, expectedItemCount, file: file, line: line)
            XCTAssertEqual(record.itemCount, expectedItemCount, file: file, line: line)
            XCTAssertEqual(record.lastUserMessageAt, expectedLastUserMessageAt, file: file, line: line)
        }
        XCTAssertEqual(record.observedFileSize, Int64(data.count), file: file, line: line)
        let signature = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
        XCTAssertEqual(record.observedFileModificationDate, signature.contentModificationDate, file: file, line: line)
        let indexURL = fileURL.deletingLastPathComponent().appendingPathComponent("AgentSessionIndex.json")
        let index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: indexURL))
        let diskRecord = index.entries.first { $0.id == expected.id }
        XCTAssertEqual(diskRecord?.name, expected.name, file: file, line: line)
        XCTAssertEqual(diskRecord?.savedAt, stored.savedAt, file: file, line: line)
        XCTAssertEqual(diskRecord?.transcriptProjectionCounts, expectedRecord.transcriptProjectionCounts, file: file, line: line)
        XCTAssertEqual(diskRecord?.transcriptTurnCount, expectedRecord.transcriptTurnCount, file: file, line: line)
        XCTAssertEqual(diskRecord?.firstActivityAt, expectedRecord.firstActivityAt, file: file, line: line)
        XCTAssertEqual(diskRecord?.lastActivityAt, expectedRecord.lastActivityAt, file: file, line: line)
        XCTAssertEqual(diskRecord?.observedFileSize, Int64(data.count), file: file, line: line)
        XCTAssertEqual(diskRecord?.observedFileModificationDate, signature.contentModificationDate, file: file, line: line)
        if let expectedItemCount {
            XCTAssertEqual(diskRecord?.itemCount, expectedItemCount, file: file, line: line)
            XCTAssertEqual(diskRecord?.lastUserMessageAt, expectedLastUserMessageAt, file: file, line: line)
        }
    }
}
