import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class WorkspaceSessionLocationTests: XCTestCase {
    func testSaveAcceptsStableSameOwnerAfterAtomicWorkspaceReplacement() async throws {
        try await checkSave(.sameOwner)
    }

    func testSaveRejectsWorkspaceReassignedDuringValidation() async throws {
        try await checkSave(.differentOwner)
    }

    func testSaveRejectsContinuouslyChangingWorkspace() async throws {
        try await checkSave(.continuous)
    }

    private enum Replacement {
        case sameOwner, differentOwner, continuous
    }

    private func checkSave(_ replacement: Replacement) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-Example-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let initial = try JSONEncoder().encode(["id": id.uuidString])
        let next = try JSONEncoder().encode([
            "id": (replacement == .differentOwner ? UUID() : id).uuidString,
            "name": "Peer admission"
        ])
        let last = next + Data(" ".utf8)
        try initial.write(to: document)
        let workspace = AgentSessionWorkspaceDescriptor(id: id, name: "Example", registeredDocumentURL: document)
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(root)
        let session = AgentSession(workspaceID: id, name: "Configured")
        let file = directory.appendingPathComponent("AgentSessions/AgentSession-\(session.id).json")

        // Replace the real file between decoding its owner and checking its identity again.
        let replace: @Sendable (URL, Data) -> Void = { url, bytes in
            guard bytes == initial || (replacement == .continuous && bytes == next) else { return }
            do {
                try (bytes == initial ? next : last).write(to: url, options: .atomic)
            } catch {
                XCTFail("Could not replace the workspace document: \(error)")
            }
        }
        do {
            let saved = try await WorkspaceSessionLocation.afterOwnerReadForTesting.withValue(replace) {
                try await service.saveAgentSession(session, for: workspace, durability: .requireOwnCommit)
            }
            XCTAssertEqual(replacement, .sameOwner)
            XCTAssertEqual(saved.standardizedFileURL.path, file.standardizedFileURL.path)
            let loaded = try await service.readSavedConversation(id: session.id, for: workspace)
            XCTAssertEqual(loaded?.id, session.id)
            XCTAssertEqual(loaded?.workspaceID, id)
        } catch WorkspaceSessionLocation.Failure.unavailable {
            XCTAssertNotEqual(replacement, .sameOwner, "A peer saved the same workspace while the new session was being validated")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        XCTAssertEqual(try Data(contentsOf: document), replacement == .continuous ? last : next)
    }
}
