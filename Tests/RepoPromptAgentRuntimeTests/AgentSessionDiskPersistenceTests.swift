import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class AgentSessionDiskPersistenceTests: XCTestCase {
    func testSidecarCommitFailureWithdrawsOnlyThePublishedFiles() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let original = Data("existing".utf8)
        let updated = Data("migrated".utf8)
        func copy(_ name: String, to url: URL, state: WorkspaceSessionSidecarPreparedDestinationState) throws -> WorkspaceSessionSidecarPreparedCopy {
            let file = source.appendingPathComponent("AgentSession-\(name).json")
            try updated.write(to: file)
            return .init(
                sourceURL: file, expectedSourceData: updated, destinationURL: url, data: updated,
                modificationDate: nil, destinationState: state
            )
        }
        let added = destination.appendingPathComponent("added.json")
        let replaced = destination.appendingPathComponent("replaced.json")
        let existing = destination.appendingPathComponent("existing.json")
        try original.write(to: replaced)
        try original.write(to: existing)
        // The final path is absent at preflight, but its parent is a regular file.
        let batch = try WorkspaceSessionSidecarPreparedBatch(
            sourceFolder: source, destinationFolder: destination, filenamePrefix: "AgentSession-",
            copies: [
                copy("first", to: added, state: .absent),
                copy("second", to: replaced, state: .replace(expectedData: original)),
                copy("third", to: existing, state: .verifyOnly(expectedData: original)),
                copy("last", to: existing.appendingPathComponent("blocked.json"), state: .absent)
            ]
        )
        try WorkspaceSessionSidecarMigration.validatePreparedSources(batch)
        try WorkspaceSessionSidecarMigration.validatePreparedCopies(batch.copies)
        XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.commitPreparedBatch(batch))
        XCTAssertFalse(manager.fileExists(atPath: added.path))
        XCTAssertEqual(try Data(contentsOf: replaced), original)
        XCTAssertEqual(try Data(contentsOf: existing), original)
        try WorkspaceSessionSidecarMigration.validatePreparedSources(batch)
    }

    func testRetirementReadsSessionDirectoryCreatedDuringAbsenceCheck() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let sessions = root.appendingPathComponent("AgentSessions", isDirectory: true)
        let child = sessions.appendingPathComponent("AgentSession-\(UUID().uuidString).json")

        let files = try AgentSessionDataService.retirementDirectoryContents(at: sessions) {
            do {
                return try manager.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)
            } catch {
                // Publish the peer's first session between the failed scan and its parent check.
                try manager.createDirectory(at: sessions, withIntermediateDirectories: false)
                try Data().write(to: child)
                throw error
            }
        }
        XCTAssertEqual(files.map(\.lastPathComponent), [child.lastPathComponent])
    }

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
