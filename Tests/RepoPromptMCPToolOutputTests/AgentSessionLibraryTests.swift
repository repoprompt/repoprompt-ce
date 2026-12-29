import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptMCPToolOutput
import XCTest

@MainActor
final class AgentSessionLibraryTests: XCTestCase {
    private let workspace = UUID()

    private func row(_ id: UUID, _ name: String, _ state: String = "completed") -> [String: Value] {
        [
            "session_id": .string(id.uuidString), "name": .string(name),
            "state": .string(state), "last_modified": .string("2026-12-29T00:00:00.000Z"),
            "agent": .object(["model": .string("Opus")])
        ]
    }

    func testSearchRunsAcrossWholeInventoryBeforePagingAndUsesNativeGroups() async throws {
        let id = UUID()
        let tabID = UUID()
        var rows = (1 ... 2100).map { row(UUID(), "Session \($0)") }
        rows.append(row(id, "T60"))
        let tabs = [id: AgentSessionLibrary.Tab(id: tabID, title: "Review payment retry", pinned: true, group: "Commerce")]
        let library = try XCTUnwrap(AgentSessionLibrary(arguments: [
            "library": .string("recent"), "query": .string("group:Commerce retry opus is:pinned"), "limit": .int(1)
        ]))
        let result = try await library.page(summaries: rows, records: [], tabs: tabs, workspaceID: workspace)
        let page = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(page["total_count"], .int(2101))
        XCTAssertEqual(page["truncated"], .bool(false))
        XCTAssertEqual(page["matching_count"], .int(1))
        let match = try XCTUnwrap(page["sessions"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(match["session_id"], .string(id.uuidString))
        XCTAssertEqual(match["tab_id"], .string(tabID.uuidString))
        XCTAssertEqual(match["tab_name"], .string("Review payment retry"))
    }

    func testStablePagesCountOnlyMatchingRowsAndAvoidOffsetOverflow() async throws {
        let ids = (0 ..< 3).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        let rows = [row(ids[1], "New release", "waiting_for_input"), row(ids[2], "Other"), row(ids[0], "Build", "running")]
        for (offset, expected, more) in [(0, [ids[0]], true), (1, [ids[1]], false), (Int.max, [], false)] {
            let library = try XCTUnwrap(AgentSessionLibrary(arguments: [
                "library": .string("active"), "offset": .int(offset), "limit": .int(1)
            ]))
            let result = try await library.page(summaries: rows, records: [], tabs: [:], workspaceID: workspace)
            let page = try XCTUnwrap(result.objectValue)
            XCTAssertEqual(page["matching_count"], .int(2))
            XCTAssertEqual(page["truncated"], .bool(more))
            XCTAssertEqual(page["sessions"]?.arrayValue?.compactMap { $0.objectValue?["session_id"]?.stringValue }, expected.map(\.uuidString))
        }
    }

    func testOnlyEnrichAuthorizedIDsWithSameWorkspaceMetadata() async throws {
        let id = UUID(), other = UUID()
        let now = Date(timeIntervalSince1970: 1_788_888_888)
        let record = AgentSessionMetadataRecord(
            id: id, filename: "session", workspaceID: workspace, composeTabID: nil, name: "Trace retry",
            savedAt: now, lastUserMessageAt: nil, itemCount: 28, transcriptProjectionCounts: nil,
            hasUnknownConversationContent: false, agentKindRaw: nil, agentModelRaw: nil,
            agentReasoningEffortRaw: nil, lastRunStateRaw: nil, autoEditEnabled: false, parentSessionID: nil,
            isMCPOriginated: false, serializationVersion: nil, observedFileSize: nil, observedFileModificationDate: nil,
            lastIndexedAt: now, lastActivityAt: now, keyPaths: ["/sensitive/folder/Billing.swift"], transcriptTurnCount: 3
        )
        var wrong = record
        wrong.workspaceID = UUID()
        wrong.name = "Unrelated"
        var unlisted = record
        unlisted.id = other
        let library = try XCTUnwrap(AgentSessionLibrary(arguments: ["library": .string("pinned")]))
        let result = try await library.page(
            summaries: [row(id, "T1"), row(UUID(), "Not pinned")],
            records: [record, wrong, unlisted],
            tabs: [id: .init(id: UUID(), title: "T1", pinned: true, group: nil)], workspaceID: workspace
        )
        let rows = try XCTUnwrap(result.objectValue?["sessions"]?.arrayValue)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.objectValue?["file_names"], .array([.string("Billing.swift")]))
        XCTAssertEqual(rows.first?.objectValue?["saved_name"], .string("Trace retry"))
        XCTAssertEqual(rows.first?.objectValue?["saved_turns"], .int(3))
    }

    func testInvalidBoundsAndUnknownViewsRejectInsteadOfWidening() throws {
        XCTAssertNil(try AgentSessionLibrary(arguments: ["limit": .int(25)]))
        for args: [String: Value] in [
            ["library": .string("all")], ["library": .string("recent"), "limit": .int(101)],
            ["library": .string("active"), "query": .string(String(repeating: "あ", count: 180))],
            ["library": .string("recent"), "offset": .int(-1)], ["library": .string("recent"), "query": .bool(true)]
        ] {
            XCTAssertThrowsError(try AgentSessionLibrary(arguments: args))
        }
    }
}
