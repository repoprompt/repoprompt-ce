import Foundation
import os
@testable import RepoPromptAgentRuntime
import XCTest

final class WorkspaceSessionLocationTests: XCTestCase {
    private func makeWorkspace(at root: URL, name: String) throws -> (id: UUID, document: URL, location: WorkspaceSessionLocation) {
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-\(name)-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(["id": id.uuidString, "name": name])
        try bytes.write(to: document)
        let descriptor = AgentSessionWorkspaceDescriptor(id: id, name: name, registeredDocumentURL: document)
        return (id, document, WorkspaceSessionLocation(descriptor, root: root))
    }

    func testValidationRequiresCompleteDocumentWithMatchingTopLevelOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try makeWorkspace(at: root, name: "Example")
        let id = workspace.id

        for valid in [
            "\u{FEFF}  " + #"{"composeTabs":[{"id":"\#(UUID())","text":"\"quoted}\""}], "id" : "\#(id)"}"#,
            #"{"\u0069d":"\#(id)"}"#
        ] {
            try Data(valid.utf8).write(to: workspace.document, options: .atomic)
            try workspace.location.validate(folder: "AgentSessions")
        }

        for invalid in [
            #"{"nested":{"id":"\#(id)"}}"#,
            #"{"id":"not-a-uuid"}"#,
            #"{"composeTabs":[}, "id":"\#(id)"}"#,
            #"{"id":"\#(id)","tabs":["#,
            #"{"id":"\#(id)"} trailing"#
        ] {
            try Data(invalid.utf8).write(to: workspace.document, options: .atomic)
            XCTAssertThrowsError(try workspace.location.validate(folder: "AgentSessions"), invalid) { error in
                guard case WorkspaceSessionLocation.Failure.unavailable = error else {
                    return XCTFail("Unexpected validation error \(error)")
                }
            }
        }
    }

    func testMultiWorkspaceValidationPreservesIndependentOwnerCacheEntriesAndDetectsMutation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        // A full cache must retain both new peers and evict the oldest entry.
        let oldest = try makeWorkspace(at: root, name: "Oldest")
        try oldest.location.validate(folder: "AgentSessions")
        for index in 1 ..< 64 {
            let other = try makeWorkspace(at: root, name: "Other\(index)")
            try other.location.validate(folder: "AgentSessions")
        }
        let wsA = try makeWorkspace(at: root, name: "Alpha")
        let wsB = try makeWorkspace(at: root, name: "Beta")

        let reads = OSAllocatedUnfairLock(initialState: 0)
        try WorkspaceSessionLocation.afterOwnerReadForTesting.withValue({ _, _ in
            reads.withLock { $0 += 1 }
        }) {
            try wsA.location.validate(folder: "AgentSessions")
            try wsB.location.validate(folder: "AgentSessions")
            XCTAssertEqual(reads.withLock { $0 }, 2)

            // Re-validating A after B must hit A's cached stamp without re-reading disk.
            try wsA.location.validate(folder: "AgentSessions")
            try wsB.location.validate(folder: "AgentSessions")
            XCTAssertEqual(reads.withLock { $0 }, 2)

            try oldest.location.validate(folder: "AgentSessions")
            XCTAssertEqual(reads.withLock { $0 }, 3)

            // Rewriting A with a different owner must immediately invalidate and reject.
            let reassigned = try JSONEncoder().encode(["id": UUID().uuidString, "name": "Reassigned"])
            try reassigned.write(to: wsA.document, options: .atomic)
            XCTAssertThrowsError(try wsA.location.validate(folder: "AgentSessions")) { error in
                guard case WorkspaceSessionLocation.Failure.unavailable = error else {
                    XCTFail("Expected unavailable, got \(error)")
                    return
                }
            }
        }
    }

    func testSaveAcceptsStableSameOwnerAfterAtomicWorkspaceReplacement() async throws {
        try await checkSave(.sameOwner)
    }

    func testSaveRejectsWorkspaceReassignedDuringValidation() async throws {
        try await checkSave(.differentOwner)
    }

    func testSaveRejectsContinuouslyChangingWorkspace() async throws {
        try await checkSave(.continuous)
    }

    func testSaveRejectsTruncatedReplacementEvenWhenOwnerMatches() async throws {
        try await checkSave(.truncated)
    }

    private enum Replacement {
        case sameOwner, differentOwner, continuous, truncated
    }

    private func checkSave(_ replacement: Replacement) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let directory = root.appendingPathComponent("Workspace-Example-\(id)")
        let document = directory.appendingPathComponent("workspace.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let initial = try JSONEncoder().encode(["id": id.uuidString])
        let next: Data = if replacement == .truncated {
            Data(#"{"id":"\#(id)","composeTabs":["#.utf8)
        } else {
            try JSONEncoder().encode([
                "id": (replacement == .differentOwner ? UUID() : id).uuidString,
                "name": "Peer admission"
            ])
        }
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
