import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptVCS
import XCTest

final class AgentSessionWorktreeMergePersistenceTests: XCTestCase {
    func testOldAgentSessionJSONDecodesWithEmptyWorktreeMergeOperations() throws {
        let payload = """
        {
          "id": "00000000-0000-0000-0000-000000000201",
          "serializationVersion": 5,
          "name": "Legacy Merge Session",
          "savedAt": 0,
          "items": [],
          "autoEditEnabled": true,
          "worktreeBindings": []
        }
        """

        let decoded = try JSONDecoder().decode(AgentSession.self, from: Data(payload.utf8))

        XCTAssertEqual(decoded.serializationVersion, 5)
        XCTAssertTrue(decoded.worktreeMergeOperations.isEmpty)
    }

    func testAgentSessionRoundTripsActiveWorktreeMergeOperationsAsCurrentVersion() throws {
        let operation = makeOperation(status: .awaitingCommit, conflictFiles: [])
        let session = try AgentSession(
            id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000202")),
            name: "Merge Session",
            savedAt: Date(timeIntervalSinceReferenceDate: 10),
            autoEditEnabled: false,
            worktreeMergeOperations: [operation]
        )

        let encoded = try JSONEncoder().encode(session)
        let encodedString = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertTrue(encodedString.contains("worktreeMergeOperations"), encodedString)

        let decoded = try JSONDecoder().decode(AgentSession.self, from: encoded)

        XCTAssertEqual(decoded.serializationVersion, AgentSession.currentSerializationVersion)
        XCTAssertEqual(decoded.serializationVersion, 9)
        XCTAssertEqual(decoded.worktreeMergeOperations, [operation])
        XCTAssertEqual(decoded.worktreeMergeOperations.activeWorktreeMergeSummaries, try [XCTUnwrap(operation.activeSummary)])
    }

    func testDataServiceStubMetadataAndSidebarExposeActiveMergeSummaries() async throws {
        let service = AgentSessionDataService.shared
        let workspace = makeTemporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: try XCTUnwrap(workspace.customStoragePath)) }
        let operation = makeOperation(status: .conflicted, conflictFiles: ["Sources/App.swift"])
        let sessionID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000203"))
        let tabID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000204"))
        let session = AgentSession(
            id: sessionID,
            workspaceID: workspace.id,
            composeTabID: tabID,
            name: "Merge Metadata Session",
            savedAt: Date(timeIntervalSinceReferenceDate: 20),
            itemCount: 2,
            autoEditEnabled: true,
            worktreeMergeOperations: [operation]
        )

        let fileURL = try await service.saveAgentSession(
            session,
            for: workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: 2
        )
        let stub = try await service.loadAgentSessionStub(from: fileURL)
        let metadata = try await service.listAgentSessionsMeta(for: workspace)
        let sidebar = try await service.buildSidebarIndex(
            AgentSessionSidebarBuildRequest(
                workspace: workspace,
                tabNameByID: [tabID: "Merge Metadata Tab"],
                validTabIDs: [tabID],
                boundSessionIDByTabID: [tabID: sessionID]
            )
        )

        let summary = try XCTUnwrap(operation.activeSummary)
        XCTAssertEqual(stub.worktreeMergeOperations, [operation])
        XCTAssertEqual(stub.worktreeMergeOperations.activeWorktreeMergeSummaries, [summary])
        XCTAssertEqual(metadata.first?.activeWorktreeMergeSummaries, [summary])
        XCTAssertEqual(sidebar.entriesBySessionID[sessionID]?.activeWorktreeMergeSummaries, [summary])
    }

    private func makeOperation(
        status: AgentSessionWorktreeMergeOperation.Status,
        conflictFiles: [String] = [],
        previewArtifacts: GitWorktreeMergePreviewArtifacts? = GitWorktreeMergePreviewArtifacts(
            snapshotID: "snapshot-1",
            snapshotDirectory: "/tmp/snapshot-1",
            manifestPath: "/tmp/snapshot-1/manifest.json",
            mapPath: "/tmp/snapshot-1/MAP.txt",
            allPatchPath: "/tmp/snapshot-1/diff/all.patch",
            sidecarPath: "/tmp/snapshot-1/merge_preview.json"
        )
    ) -> AgentSessionWorktreeMergeOperation {
        let createdAt = Date(timeIntervalSinceReferenceDate: 100)
        let updatedAt = Date(timeIntervalSinceReferenceDate: 200)
        let source = GitWorktreeMergeEndpoint(
            worktreeID: "wt_source",
            repositoryID: "gitrepo_abc123",
            repoKey: "repo",
            path: "/tmp/repo-source",
            name: "feature-worktree",
            branch: "feature/merge",
            head: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            isMain: false
        )
        let target = GitWorktreeMergeEndpoint(
            worktreeID: "wt_target",
            repositoryID: "gitrepo_abc123",
            repoKey: "repo",
            path: "/tmp/repo-target",
            name: "main",
            branch: "main",
            head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            isMain: true
        )
        return AgentSessionWorktreeMergeOperation(
            id: "merge_test",
            source: source,
            target: target,
            mergeBase: "cccccccccccccccccccccccccccccccccccccccc",
            sourceHead: source.head,
            targetHeadBefore: target.head,
            sourceFingerprint: GitDiffFingerprint(
                headSHA: source.head,
                baseRef: "HEAD",
                statusHash: "source-clean",
                generatedAt: createdAt
            ),
            targetFingerprint: GitDiffFingerprint(
                headSHA: target.head,
                baseRef: "HEAD",
                statusHash: "target-clean",
                generatedAt: createdAt
            ),
            previewArtifacts: previewArtifacts,
            summary: GitWorktreeMergeSummary(commits: 2, files: 3, insertions: 10, deletions: 4),
            visualization: "target main <- source feature",
            status: status,
            conflictFiles: conflictFiles,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private func makeTemporaryWorkspace() -> AgentSessionWorkspaceDescriptor {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionWorktreeMergePersistenceTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return AgentSessionWorkspaceDescriptor(
            id: UUID(),
            name: "Worktree Merge Persistence",
            customStoragePath: directory
        )
    }
}
