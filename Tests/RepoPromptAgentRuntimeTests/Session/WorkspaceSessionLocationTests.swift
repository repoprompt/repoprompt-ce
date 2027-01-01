import Foundation
import os
@testable import RepoPromptAgentRuntime
import XCTest

final class WorkspaceSessionLocationTests: XCTestCase {
    func testFastDecodeDocumentOwnerIDHandlesNestedIDsWhitespaceBOMAndEscapes() {
        let expected = UUID()
        let decoyA = UUID()
        let decoyB = UUID()

        // Typical WorkspaceModel layout: `"id"` first, followed by large nested arrays.
        let standard = Data("""
        {
          "id": "\(expected.uuidString)",
          "name": "Large Workspace",
          "tabs": [{"id": "\(decoyA.uuidString)", "prompt": "quoted \\"brace}\\" text"}]
        }
        """.utf8)
        XCTAssertEqual(WorkspaceSessionLocation.fastDecodeDocumentOwnerID(from: standard), expected)

        // Top-level `"id"` appearing AFTER nested objects/arrays containing `"id"` keys.
        let nestedBefore = Data("""
        \u{FEFF}  {
          "nested": { "id": "\(decoyA.uuidString)", "text": "has \\"quote\\" and } brace" },
          "list": [ { "id": "\(decoyB.uuidString)" }, 42, true, null ],
          "id" : "\(expected.uuidString)"
        }
        """.utf8)
        XCTAssertEqual(WorkspaceSessionLocation.fastDecodeDocumentOwnerID(from: nestedBefore), expected)

        // Escaped key/value returns nil from fast path so caller falls back to JSONDecoder.
        let escapedKey = Data(#"{"\u0069d":"\#(expected.uuidString)"}"#.utf8)
        XCTAssertNil(WorkspaceSessionLocation.fastDecodeDocumentOwnerID(from: escapedKey))

        // Invalid JSON or non-UUID values return nil.
        XCTAssertNil(WorkspaceSessionLocation.fastDecodeDocumentOwnerID(from: Data(#"{"id":"not-a-uuid"}"#.utf8)))
        XCTAssertNil(WorkspaceSessionLocation.fastDecodeDocumentOwnerID(from: Data("not json".utf8)))
        XCTAssertNil(WorkspaceSessionLocation.fastDecodeDocumentOwnerID(from: Data(#"{"nested":{"id":"\#(expected.uuidString)"}}"#.utf8)))
    }

    func testMultiWorkspaceValidationPreservesIndependentOwnerCacheEntriesAndDetectsMutation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeWorkspace(name: String) throws -> (id: UUID, document: URL, location: WorkspaceSessionLocation) {
            let id = UUID()
            let directory = root.appendingPathComponent("Workspace-\(name)-\(id)")
            let document = directory.appendingPathComponent("workspace.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let bytes = try JSONEncoder().encode(["id": id.uuidString, "name": name])
            try bytes.write(to: document)
            let descriptor = AgentSessionWorkspaceDescriptor(id: id, name: name, registeredDocumentURL: document)
            return (id, document, WorkspaceSessionLocation(descriptor, root: root))
        }

        let wsA = try makeWorkspace(name: "Alpha")
        let wsB = try makeWorkspace(name: "Beta")

        let readURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        try WorkspaceSessionLocation.afterOwnerReadForTesting.withValue({ url, _ in
            readURLs.withLock { $0.append(url) }
        }) {
            try wsA.location.validate(folder: "AgentSessions")
            try wsB.location.validate(folder: "AgentSessions")
            XCTAssertEqual(readURLs.withLock { $0.count }, 2)

            // Re-validating A after B must hit A's cached stamp without re-reading disk.
            try wsA.location.validate(folder: "AgentSessions")
            try wsB.location.validate(folder: "AgentSessions")
            XCTAssertEqual(readURLs.withLock { $0.count }, 2)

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
