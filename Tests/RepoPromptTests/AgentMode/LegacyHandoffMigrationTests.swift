import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import XCTest

final class LegacyHandoffMigrationTests: XCTestCase {
    func testMergedFolderRequiresEveryTabAndRetainsExactPayload() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Workspaces")
        let id = UUID()
        let tab = ComposeTabState(name: "Source", activeAgentSessionID: id)
        let extra = ComposeTabState(name: "Extra")
        var origin = WorkspaceModel(name: "Old", repoPaths: ["/project"], ephemeralFlag: false, composeTabs: [tab, extra])
        let folder = WorkspaceSessionSidecarMigration.workspaceDirectory(for: origin, root: root)
        let sessions = folder.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONEncoder().encode(origin).write(to: folder.appendingPathComponent("workspace.json"))
        var target = WorkspaceModel(
            name: "New", repoPaths: origin.repoPaths, customStoragePath: root.appendingPathComponent("Destination"),
            ephemeralFlag: false, composeTabs: [tab]
        )
        let question = AgentChatItem.user("Retained", sequenceIndex: 0)
        let saved = AgentSession(
            id: id, workspaceID: origin.id, composeTabID: tab.id, name: "Original",
            transcript: AgentTranscriptIO.importLegacyItems([question]), autoEditEnabled: false
        )
        let bytes = try JSONEncoder().encode(saved)
        let original = sessions.appendingPathComponent("AgentSession-\(id).json")
        try bytes.write(to: original)
        let backups = base.appendingPathComponent("workspace-cleanup-backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let intermediate = WorkspaceModel(name: "Temporary", repoPaths: origin.repoPaths)
        func record(_ source: WorkspaceModel, _ destination: WorkspaceModel) throws {
            func header(_ model: WorkspaceModel) -> [String: String] {
                ["name": model.name, "id": model.id.uuidString]
            }
            let group: [String: Any] = ["canonicalBeforeMerge": header(destination), "duplicatesBeforeDelete": [header(source)]]
            try JSONSerialization.data(withJSONObject: ["groups": [group]]).write(to: backups.appendingPathComponent("workspace-dedup-\(source.id).json"))
        }
        try record(origin, intermediate)
        try record(intermediate, target)
        let folders = try LegacyWorkspaceSessionMigration.folders(for: target.id, in: root)
        func sources(_ eligible: Set<UUID>) -> [LegacyWorkspaceSessionMigration.Source] {
            LegacyWorkspaceSessionMigration.sources(folders: folders, eligible: eligible, target: target, missing: [id])
        }
        XCTAssertTrue(sources([origin.id]).isEmpty)
        target.stashedTabs = [StashedTab(tab: extra)]
        XCTAssertTrue(sources([]).isEmpty)
        let source = try XCTUnwrap(sources([origin.id]).first)
        XCTAssertEqual(source.bindings, [tab.id: id])
        origin.customStoragePath = folder
        let service = AgentSessionDataService()
        let prepared = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        let batch = try XCTUnwrap(prepared)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(batch, source: source))
        try await service.commitWorkspaceSessionRehome(batch)
        let loaded = try await service.readSavedConversation(id: id, for: target)
        let restored = try XCTUnwrap(loaded)
        XCTAssertEqual(restored.workspaceID, target.id)
        XCTAssertEqual(restored.composeTabID, tab.id)
        XCTAssertEqual(restored.transcript?.turns.first?.request?.id, question.id)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.validatePreparedCopies(batch.copies))
    }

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
