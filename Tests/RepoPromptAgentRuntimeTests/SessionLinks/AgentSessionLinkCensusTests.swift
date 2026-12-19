import Foundation
import RepoPromptAgentRuntime
import XCTest

@MainActor
final class AgentSessionLinkCensusTests: XCTestCase {
    func testCensusRequiresMembershipAndRejectsOlderReadsEvenAfterMovingBack() throws {
        let id = UUID()
        let original = AgentSessionWorkspaceDescriptor(id: id, name: "Project", customStoragePath: URL(fileURLWithPath: "/first"))
        let other = AgentSessionWorkspaceDescriptor(id: id, name: "Project", customStoragePath: URL(fileURLWithPath: "/second"))
        var store = AgentSessionLinkCensusStore(workspaceID: id)
        XCTAssertNil(store.beginRefresh(for: original))
        XCTAssertEqual(store.acceptTabs([], revision: 1, workspace: original), .reconnect)
        let late = try XCTUnwrap(store.beginRefresh(for: original))
        XCTAssertEqual(store.acceptTabs([], revision: 2, workspace: other), .reconnect)
        XCTAssertNil(store.beginRefresh(for: original))
        XCTAssertEqual(store.acceptTabs([], revision: 3, workspace: original), .reconnect)
        XCTAssertFalse(store.finishRefresh(late, rows: []))
        XCTAssertNil(store.rebuild(index: .init(), sessions: [], isDeleted: { _ in false }))
        XCTAssertNil(store.snapshot(for: original))

        let superseded = try XCTUnwrap(store.beginRefresh(for: original))
        let current = try XCTUnwrap(store.beginRefresh(for: original))
        XCTAssertFalse(store.finishRefresh(superseded, rows: []))
        XCTAssertTrue(store.finishRefresh(current, rows: []))
        XCTAssertEqual(store.rebuild(index: .init(), sessions: [], isDeleted: { _ in false }), Set<UUID>())
        XCTAssertNotNil(store.snapshot(for: original))
        XCTAssertNil(store.snapshot(for: other))
        let missed = try XCTUnwrap(store.beginRefresh(for: original))
        XCTAssertTrue(store.finishRefresh(missed, rows: nil))
        XCTAssertNil(store.rebuild(index: .init(), sessions: [], isDeleted: { _ in false }))
        XCTAssertNotNil(store.snapshot(for: original))
        XCTAssertEqual(store.acceptTabs([], revision: 4, workspace: other), .reconnect)
        XCTAssertNil(store.snapshot(for: original))
        XCTAssertNil(store.snapshot(for: other))
        XCTAssertEqual(store.rebuild(index: .init(), sessions: [], isDeleted: { _ in false }), Set<UUID>())
        XCTAssertNil(store.snapshot(for: other))
    }

    func testCensusReattachesIndexWithoutAcceptingStaleMembership() {
        let id = UUID()
        let workspace = AgentSessionWorkspaceDescriptor(id: id, name: "Project")
        var store = AgentSessionLinkCensusStore(workspaceID: id)
        XCTAssertEqual(store.acceptTabs([], revision: 8, workspace: workspace), .reconnect)
        XCTAssertEqual(store.acceptTabs([], revision: 7, workspace: nil), .unchanged)
        XCTAssertEqual(store.acceptTabs([], revision: 8, workspace: workspace, titlesChanged: true), .rebuild)
        XCTAssertEqual(store.acceptTabs([], revision: 8, workspace: workspace, attaching: true), .reconnect)
        var index = AgentSessionLinkCensusStore.Index()
        index.merge(entries: [:], ready: true)
        index.merge(entries: [:], ready: false)
        XCTAssertEqual(store.rebuild(index: index, sessions: [], isDeleted: { _ in false }), Set<UUID>())
        XCTAssertNotNil(store.snapshot(for: workspace))
        XCTAssertEqual(store.acceptTabs([], revision: 9, workspace: nil), .reconnect)
        XCTAssertEqual(store.rebuild(index: .init(), sessions: [], isDeleted: { _ in false }), Set<UUID>())
        XCTAssertNil(store.snapshot(for: workspace))
    }

    func testSameDocumentWithNewStorageRejectsLateMetadata() throws {
        let id = UUID()
        let document = URL(fileURLWithPath: "/fixture/workspace.json")
        func workspace(_ storage: String) -> AgentSessionWorkspaceDescriptor {
            .init(id: id, name: "Sample", customStoragePath: URL(fileURLWithPath: storage), registeredDocumentURL: document)
        }
        let original = workspace("/original")
        let successor = workspace("/replacement")
        var cache = AgentSessionLinkCensusMetadata()
        cache.select(original)
        cache.accept([], for: original)
        cache.accept(nil, for: original)
        XCTAssertTrue(try XCTUnwrap(cache.records).isEmpty)
        cache.select(successor)
        XCTAssertNil(cache.records)
        cache.accept([], for: original)
        XCTAssertNil(cache.records)
        cache.accept([], for: successor)
        XCTAssertNotNil(cache.records)
        cache.select(nil)
        XCTAssertNil(cache.records)
    }

    func testSelfParentCanNeverConsumeAChildSlot() {
        let id = UUID()
        let census = AgentSessionLinkSubagentCensus(
            persisted: [], index: [], live: [.init(sessionID: id, parentSessionID: id, isLiveInFlight: true)]
        )
        XCTAssertNil(census.childrenByParent[id])
        XCTAssertEqual(census.counts(for: id).running, 0)
    }

    func testWriterChangesRevalidateParentAndIncarnationEvenWhenTabAndSessionIDsMatch() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let first = store.makeScope()
        let second = store.makeScope()
        defer {
            first.removeAllSessions()
            second.removeAllSessions()
        }
        let workspace = UUID()
        let tabID = UUID()
        let parent = UUID()
        let otherParent = UUID()
        let id = UUID()
        let siblingID = UUID()
        func child(_ id: UUID, parent: UUID) -> AgentTabSession {
            let session = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
            session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: id, workspaceID: workspace))
            session.parentSessionID = parent
            return session
        }
        let original = child(id, parent: parent)
        let sibling = child(siblingID, parent: otherParent)
        first.installSession(original)
        second.installSession(sibling)
        let sessions = store.censusSessions(workspaceID: workspace)
        XCTAssertEqual(sessions.count, 2)
        var census = AgentSessionLinkSubagentCensus(
            metadata: [], entries: [:], sessions: sessions, tabs: .init([]), isDeleted: { _ in false }
        )
        func update(_ id: UUID) -> Set<UUID>? {
            census.updateWriters([id]) { store.censusWriter(workspaceID: workspace, sessionID: $0) }
        }
        sibling.runState = .running
        XCTAssertEqual(update(siblingID), [otherParent])
        XCTAssertEqual(census.counts(for: otherParent).running, 1)
        original.parentSessionID = otherParent
        XCTAssertNil(update(id))
        original.parentSessionID = parent
        original.runState = .running
        first.removeSession(tabID: tabID)
        let successor = child(id, parent: parent)
        successor.runState = .running
        first.installSession(successor)
        XCTAssertNil(update(id))
        XCTAssertEqual(census.counts(for: parent).running, 0)
    }
}
