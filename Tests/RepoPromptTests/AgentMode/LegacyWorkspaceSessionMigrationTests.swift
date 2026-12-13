import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class LegacyWorkspaceSessionMigrationTests: XCTestCase {
    @MainActor
    func testMissingConversationRejectsWriterInAnotherScope() {
        let store = AgentSessionRuntimeStore()
        let local = store.makeScope()
        let other = store.makeScope()
        let workspace = UUID(), tab = UUID(), id = UUID()
        func permitsRestore() -> Bool {
            LegacyWorkspaceSessionMigration.permitsRestore(tabID: tab, sessionID: id, workspaceID: workspace, in: local)
        }
        XCTAssertTrue(permitsRestore())
        let writer = other.makeSession(tabID: tab)
        writer.installPersistentSessionBinding(.init(tabID: tab, sessionID: id, workspaceID: workspace))
        other.installSession(writer)
        XCTAssertFalse(permitsRestore())
        other.removeSession(tabID: tab)
        let reader = local.makeSession(tabID: tab)
        reader.installPersistentSessionBinding(.init(tabID: tab, sessionID: id, workspaceID: workspace))
        local.installSession(reader)
        XCTAssertTrue(permitsRestore())
        reader.isDirty = true
        XCTAssertFalse(permitsRestore())
    }

    func testEveryNewSessionFileRequiresItsExactMissingBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID()
        let tabs = [ComposeTabState(name: "First", activeAgentSessionID: first), ComposeTabState(name: "Second", activeAgentSessionID: second)]
        let origin = WorkspaceModel(
            name: "Source", repoPaths: ["/project"], customStoragePath: root.appendingPathComponent("origin"),
            ephemeralFlag: false, composeTabs: tabs
        )
        let target = WorkspaceModel(
            name: "Target", repoPaths: origin.repoPaths, customStoragePath: root.appendingPathComponent("target"),
            ephemeralFlag: false, composeTabs: tabs
        )
        let bindings = [tabs[0].id: first, tabs[1].id: second]
        let source = LegacyWorkspaceSessionMigration.Source(workspace: origin, bindings: bindings)
        let service = AgentSessionDataService()
        for (tab, id) in bindings {
            let session = AgentSession(id: id, workspaceID: origin.id, composeTabID: tab, name: "History")
            _ = try await service.saveAgentSession(session, for: origin)
        }
        let prepared = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        let batch = try XCTUnwrap(prepared)
        XCTAssertFalse(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: [tabs[0].id: first]))
        XCTAssertFalse(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: [tabs[0].id: second, tabs[1].id: first]))
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: bindings))
        let existing = try XCTUnwrap(batch.copies.first { $0.destinationURL.lastPathComponent == "AgentSession-\(second).json" })
        try FileManager.default.createDirectory(at: batch.destinationFolder, withIntermediateDirectories: true)
        try existing.data.write(to: existing.destinationURL)
        let retry = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(XCTUnwrap(retry), source: source, absent: [tabs[0].id: first]))
    }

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
        let document = folder.appendingPathComponent("workspace.json")
        let intact = try Data(contentsOf: document)
        var corrupt = try XCTUnwrap(JSONSerialization.jsonObject(with: intact) as? [String: Any])
        var rows = try XCTUnwrap(corrupt["composeTabs"] as? [Any])
        rows[1] = 42
        corrupt["composeTabs"] = rows
        let malformed = try JSONSerialization.data(withJSONObject: corrupt)
        XCTAssertTrue(try JSONDecoder().decode(WorkspaceModel.self, from: malformed).composeTabsDecodeWasLossy)
        try malformed.write(to: document)
        XCTAssertTrue(sources([origin.id]).isEmpty)
        var ambiguous = origin
        ambiguous.stashedTabs = [StashedTab(tab: extra)]
        try JSONEncoder().encode(ambiguous).write(to: document)
        XCTAssertTrue(sources([origin.id]).isEmpty)
        try intact.write(to: document)
        target.composeTabsDroppedDuringDecode = 1
        XCTAssertTrue(sources([origin.id]).isEmpty)
        target.composeTabsDroppedDuringDecode = 0
        let source = try XCTUnwrap(sources([origin.id]).first)
        XCTAssertEqual(source.bindings, [tab.id: id])
        let destination = try XCTUnwrap(target.customStoragePath)
        func stillMatches(_ current: WorkspaceModel) -> Bool {
            LegacyWorkspaceSessionMigration.acceptsDestination(current, for: source, directory: destination, root: root)
        }
        XCTAssertTrue(stillMatches(target))
        var moved = target
        moved.customStoragePath = root.appendingPathComponent("Different")
        XCTAssertFalse(stillMatches(moved))
        moved = target
        moved.repoPaths = ["/different"]
        XCTAssertFalse(stillMatches(moved))
        moved = target
        moved.stashedTabs.append(StashedTab(tab: ComposeTabState(name: "Conflict", activeAgentSessionID: id)))
        XCTAssertFalse(stillMatches(moved))
        moved = target
        moved.stashedTabs = []
        XCTAssertFalse(stillMatches(moved))
        // A second claimant is ambiguous even if its workspace document is missing.
        let competing = try XCTUnwrap(folders[intermediate.id]).appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: competing, withIntermediateDirectories: true)
        try bytes.write(to: competing.appendingPathComponent(original.lastPathComponent))
        XCTAssertTrue(sources([origin.id, intermediate.id]).isEmpty)
        XCTAssertTrue(sources([origin.id]).isEmpty)
        try record(target, origin)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.folders(for: target.id, in: root).isEmpty)
        origin.customStoragePath = folder
        let service = AgentSessionDataService()
        let prepared = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        let batch = try XCTUnwrap(prepared)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: [tab.id: id]))
        try await service.commitWorkspaceSessionRehome(batch)
        let loaded = try await service.readSavedConversation(id: id, for: target)
        let restored = try XCTUnwrap(loaded)
        XCTAssertEqual(restored.workspaceID, target.id)
        XCTAssertEqual(restored.composeTabID, tab.id)
        XCTAssertEqual(restored.transcript?.turns.first?.request?.id, question.id)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.validatePreparedCopies(batch.copies))
    }
}
