import Foundation
import MCP
import RepoPromptAgentRuntime

/// Bounded, opt-in presentation of an already authorized agent_manage listing.
/// Only indexed facts are used here. A page never hydrates transcripts or changes
/// which workspace, session or tab is selected in the app.
package struct AgentSessionLibrary {
    package struct Tab {
        let id: UUID
        let title: String
        let pinned: Bool
        let group: String?

        package init(id: UUID, title: String, pinned: Bool, group: String?) {
            self.id = id
            self.title = title
            self.pinned = pinned
            self.group = group
        }
    }

    private enum Section: String {
        case recent, pinned, active
    }

    private let section: Section
    private let search: String
    private let offset: Int
    private let limit: Int

    package init?(arguments args: [String: Value]) throws {
        guard let selection = args["library"] else { return nil }
        guard let choice = Section(rawValue: selection.stringValue ?? ""),
              args["query"] == nil || args["query"]?.stringValue != nil,
              args["offset"] == nil || args["offset"]?.intValue != nil,
              args["limit"] == nil || args["limit"]?.intValue != nil
        else { throw MCPError.invalidParams("Specify recent, pinned or active, with an optional text query and integer page bounds.") }
        section = choice
        search = args["query"]?.stringValue ?? ""
        offset = args["offset"]?.intValue ?? 0
        limit = args["limit"]?.intValue ?? 30
        guard search.utf8.count <= 512, offset >= 0, (1 ... 100).contains(limit) else {
            throw MCPError.invalidParams("Use a query up to 512 bytes, a nonnegative offset and a limit from 1 to 100.")
        }
    }

    private struct Match {
        let id: UUID
        let summary: [String: Value]
        let timestamp: String
        let score: Int
    }

    /// Reuse CE's session search semantics. Normalize only while searching.
    /// Offset applies after ranking, including a deterministic tie break for sessions saved together.
    @concurrent
    package func page(
        summaries: [[String: Value]],
        records: [AgentSessionMetadataRecord],
        tabs: [UUID: Tab],
        workspaceID: UUID
    ) async throws -> Value {
        let query = AgentSessionSearchQuery.parse(search)
        var indexed: [UUID: AgentSessionMetadataRecord] = [:]
        for row in records where row.workspaceID == nil || row.workspaceID == workspaceID {
            indexed[row.id] = row
        }
        var matches: [Match] = []
        var pinnedCount = 0
        var activeCount = 0
        for (index, summary) in summaries.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            guard let rawID = summary["session_id"]?.stringValue, let id = UUID(uuidString: rawID) else { continue }
            let tab = tabs[id]
            let pinned = tab?.pinned == true
            let state = summary["state"]?.stringValue
            let active = state == "running" || state == "waiting_for_input"
            if pinned { pinnedCount += 1 }
            if active { activeCount += 1 }
            if section == .pinned, !pinned { continue }
            if section == .active, !active { continue }
            let record = indexed[id]
            var score = 0
            if !query.isEmpty {
                let agent = summary["agent"]?.objectValue
                let fields = AgentSessionSearchFields(
                    title: summary["name"]?.stringValue,
                    primary: [tab?.title, record?.name, record?.originWorkflowDisplayName],
                    status: [state, summary["raw_state"]?.stringValue],
                    model: [agent?["id"]?.stringValue, agent?["model"]?.stringValue],
                    secondary: [tab?.group],
                    identifier: [rawID, tab?.id.uuidString]
                ).withFacets(isPinned: pinned, group: tab?.group)
                guard let rank = AgentSessionSearchMatcher.score(query: query, fields: fields) else { continue }
                score = rank.value
            }
            let modified = summary["last_modified"]?.stringValue ?? ""
            let timestamp = summary["is_live"]?.boolValue == true ? modified : record?.lastActivityAt.map(AgentMCPToolHelpers.timestamp) ?? modified
            matches.append(Match(id: id, summary: summary, timestamp: timestamp, score: score))
        }
        matches.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }
        let page = matches.dropFirst(offset).prefix(limit).map { match -> Value in
            var row = match.summary
            row["last_activity"] = .string(match.timestamp)
            if let tab = tabs[match.id] {
                row["tab_id"] = .string(tab.id.uuidString)
                row["tab_name"] = .string(tab.title)
                row["pinned"] = .bool(tab.pinned)
                if let group = tab.group { row["group"] = .string(group) }
            }
            if let record = indexed[match.id] {
                row["saved_name"] = .string(record.name)
                if !record.lacksTranscriptDerivedFields { row["saved_turns"] = .int(record.transcriptTurnCount) }
                if let workflow = record.originWorkflowDisplayName { row["workflow"] = .string(workflow) }
                // Help distinguish unnamed tabs without including full paths or prompt text.
                let files = record.keyPaths.sorted().prefix(3).compactMap { path in
                    path.split(separator: "/").last.map { Value.string(String($0.prefix(120))) }
                }
                if !files.isEmpty { row["file_names"] = .array(files) }
            }
            return .object(row)
        }
        return .object([
            "library": .string(section.rawValue),
            "workspace_id": .string(workspaceID.uuidString),
            "total_count": .int(summaries.count),
            "pinned_count": .int(pinnedCount),
            "active_count": .int(activeCount),
            "matching_count": .int(matches.count),
            "offset": .int(offset),
            "truncated": .bool(offset < matches.count - page.count),
            "sessions": .array(page)
        ])
    }
}
