import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class AgentSessionDiskPersistenceTests: XCTestCase {
    func testWorkspaceDirectoryResolvesStandardCustomAndEphemeralTargetsHeadlessly() throws {
        let root = URL(fileURLWithPath: "/tmp/rpce-headless-workspaces", isDirectory: true)
        let workspaceID = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))

        let standard = AgentSessionWorkspaceDescriptor(id: workspaceID, name: "My Project")
        let resolvedStandard = WorkspaceSessionSidecarMigration.workspaceDirectory(for: standard, root: root)
        XCTAssertEqual(
            resolvedStandard.lastPathComponent,
            WorkspaceDirectoryName.directoryName(name: "My Project", id: workspaceID)
        )

        let customPath = URL(fileURLWithPath: "/tmp/custom-storage-root", isDirectory: true)
        let custom = AgentSessionWorkspaceDescriptor(
            id: workspaceID,
            name: "Ignored",
            customStoragePath: customPath
        )
        XCTAssertEqual(
            WorkspaceSessionSidecarMigration.workspaceDirectory(for: custom, root: root),
            customPath.standardizedFileURL
        )

        let ephemeral = AgentSessionWorkspaceDescriptor(id: workspaceID, name: "Scratch", isEphemeral: true)
        XCTAssertEqual(
            WorkspaceSessionSidecarMigration.workspaceDirectory(for: ephemeral, root: root),
            WorkspaceEphemeralStorage.directory(for: workspaceID)
        )
    }

    func testDiskWriterCommitsAtomicallyAndIssuesMetadataReceiptWhenUnchanged() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionDiskPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("AgentSession-headless.json")
        let payload = Data(#"{"id":"test"}"#.utf8)
        let writer = AgentSessionDiskWriter()

        let receipt = try await writer.enqueueAndWait(data: payload, url: fileURL)
        XCTAssertNotNil(receipt)
        XCTAssertEqual(receipt?.observedFileSize, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: fileURL), payload)

        let unchangedReceipt = await writer.metadataReceiptIfUnchanged(data: payload, url: fileURL)
        XCTAssertNotNil(unchangedReceipt)
        let staleReceipt = await writer.metadataReceiptIfUnchanged(data: Data(#"{"id":"other"}"#.utf8), url: fileURL)
        XCTAssertNil(staleReceipt)
    }
}
