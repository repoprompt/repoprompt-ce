import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import XCTest

final class LegacyHandoffMigrationTests: XCTestCase {
    func testOnlyMatchingCopiesCanImportAnIsolatedPrefixAndNeverOverwrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chats = root.appendingPathComponent("Chats")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        let workspace = WorkspaceModel(name: "Fixture", repoPaths: [], customStoragePath: root, ephemeralFlag: false)
        let tab = UUID(), sourceTab = UUID(), sourceID = UUID(), destination = UUID()
        let time = Date(timeIntervalSinceReferenceDate: 500)
        let chatStore = ChatDataService()

        func chat(_ ids: [UUID], owner: UUID?) throws {
            let id = UUID()
            var row: [String: Any] = [
                "id": id.uuidString, "workspaceID": workspace.id.uuidString,
                "composeTabID": (owner == nil ? tab : sourceTab).uuidString,
                "savedAt": owner == nil ? 500 : 400, "name": "Repeated title",
                "messages": ids.map { ["id": $0.uuidString] }
            ]
            row["agentModeSessionID"] = owner?.uuidString
            try JSONSerialization.data(withJSONObject: row).write(to: chats.appendingPathComponent("ChatSession-\(id).json"))
        }
        let first = [UUID(), UUID()]
        try chat(first, owner: sourceID)
        try chat(first, owner: nil)
        let one = try await chatStore.handoffHeaders(for: workspace)
        XCTAssertTrue(LegacyHandoffMigration.copies(one, missing: [tab]).isEmpty)
        let second = [UUID(), UUID()]
        try chat(second, owner: sourceID)
        try chat(second, owner: nil)
        let headers = try await chatStore.handoffHeaders(for: workspace)
        let match = try XCTUnwrap(LegacyHandoffMigration.copies(headers, missing: [tab])[tab])
        XCTAssertEqual(match.copiedAt, time)
        XCTAssertEqual(match.source.sessionID, sourceID)
        XCTAssertTrue(LegacyHandoffMigration.copies(headers, missing: [UUID()]).isEmpty)
        try chat(first, owner: UUID())
        let conflicting = try await chatStore.handoffHeaders(for: workspace)
        XCTAssertTrue(LegacyHandoffMigration.copies(conflicting, missing: [tab]).isEmpty)

        let question = AgentChatItem(timestamp: time.addingTimeInterval(-1), kind: .user, text: "Before", sequenceIndex: 0)
        let answer = AgentChatItem(timestamp: time.addingTimeInterval(1), kind: .assistant, text: "After", sequenceIndex: 1)
        let source = AgentSession(
            id: sourceID, workspaceID: workspace.id, composeTabID: sourceTab,
            transcript: AgentTranscriptIO.importLegacyItems([question, answer]),
            providerSessionID: "source-only", autoEditEnabled: true, parentSessionID: UUID()
        )
        let child = try XCTUnwrap(LegacyHandoffMigration.reconstruct(
            source: source, copy: match, workspaceID: workspace.id, tabID: tab, sessionID: destination, name: "Renamed"
        ))
        XCTAssertNil(child.providerSessionID)
        XCTAssertNil(child.parentSessionID)
        XCTAssertFalse(child.autoEditEnabled)
        XCTAssertEqual(child.pendingHandoffSourceItemID, question.id)
        XCTAssertTrue(try XCTUnwrap(child.pendingHandoffPayload).contains("Before"))
        XCTAssertFalse(try XCTUnwrap(child.pendingHandoffPayload).contains("After"))
        let service = AgentSessionDataService()
        let file = try await service.saveAgentSession(child, for: workspace, durability: .createIfAbsent)
        let bytes = try Data(contentsOf: file)
        let read = try await service.readSavedConversation(id: destination, for: workspace)
        let restored = try XCTUnwrap(read)
        XCTAssertEqual(restored.composeTabID, tab)
        XCTAssertEqual(restored.pendingHandoffPayload, child.pendingHandoffPayload)
        let transcript = try AgentTranscriptIO.buildForkTranscriptXML(from: XCTUnwrap(restored.transcript))
        XCTAssertTrue(transcript.contains("Before"))
        XCTAssertFalse(transcript.contains("After"))
        do {
            var replacement = child
            replacement.name = "Stale import"
            _ = try await service.saveAgentSession(replacement, for: workspace, durability: .createIfAbsent)
            XCTFail("A second importer must not replace an existing transcript")
        } catch {
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }
}
