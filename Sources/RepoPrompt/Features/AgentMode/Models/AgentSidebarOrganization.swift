import Foundation

/// How sessions are ordered within the Agent Mode sidebar.
///
/// Switching sort modes is purely presentational and never erases saved manual
/// `pinnedOrder`, `sidebarGroupOrder`, or `sidebarGroupItemOrder` ranks.
enum AgentSidebarSortMode: String, CaseIterable, Hashable, Codable, Identifiable {
    case recentActivity
    case custom
    case name
    case attention

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .recentActivity: "Recent Activity"
        case .custom: "Custom Order"
        case .name: "Name"
        case .attention: "Needs Attention"
        }
    }

    var supportsDirection: Bool {
        switch self {
        case .recentActivity, .name: true
        case .custom, .attention: false
        }
    }

    /// Whether ungrouped unpinned sessions use Today / Yesterday / Previous date buckets.
    var usesDateBuckets: Bool {
        switch self {
        case .recentActivity, .custom: true
        case .name, .attention: false
        }
    }

    var forwardDirectionLabel: String {
        switch self {
        case .recentActivity: "Newest First"
        case .name: "A → Z"
        case .custom: "Manual Order"
        case .attention: "Needs Attention First"
        }
    }

    var reversedDirectionLabel: String {
        switch self {
        case .recentActivity: "Oldest First"
        case .name: "Z → A"
        case .custom: "Manual Order"
        case .attention: "Needs Attention First"
        }
    }
}

struct AgentSidebarSortConfiguration: Equatable, Hashable, Codable {
    var mode: AgentSidebarSortMode = .recentActivity
    var isReversed: Bool = false

    static let `default` = AgentSidebarSortConfiguration()

    var isDefault: Bool {
        self == .default
    }

    var effectiveIsReversed: Bool {
        mode.supportsDirection && isReversed
    }

    var summaryLabel: String {
        switch mode {
        case .recentActivity:
            isReversed ? "Recent Activity (Oldest First)" : "Recent Activity"
        case .custom:
            "Custom Order"
        case .name:
            isReversed ? "Name (Z → A)" : "Name (A → Z)"
        case .attention:
            "Needs Attention"
        }
    }
}

/// Typed identifier for every collapsible section in the Agent Mode sidebar.
/// Using a typed enum prevents collisions between built-in sections and user-created group names.
enum AgentSidebarSectionID: Hashable, Codable {
    case pinned
    case group(String)
    case dateBucket(AgentSidebarDateSectionBucket)
    case allSessions
    case overseers
    case overseenElsewhere
    case archived

    var groupName: String? {
        if case let .group(name) = self { return name }
        return nil
    }

    var isPinned: Bool {
        self == .pinned
    }

    var isUngroupedSessionBucket: Bool {
        switch self {
        case .dateBucket, .allSessions: true
        case .pinned, .group, .overseers, .overseenElsewhere, .archived: false
        }
    }

    var storageKey: String {
        switch self {
        case .pinned:
            return "pinned"
        case let .group(name):
            return "group:\(name)"
        case let .dateBucket(bucket):
            switch bucket {
            case .pinned: return "date:pinned"
            case .today: return "date:today"
            case .yesterday: return "date:yesterday"
            case .previous: return "date:previous"
            }
        case .allSessions:
            return "allSessions"
        case .overseers:
            return "overseers"
        case .overseenElsewhere:
            return "overseenElsewhere"
        case .archived:
            return "archived"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "pinned":
            self = .pinned
        case "date:pinned":
            self = .dateBucket(.pinned)
        case "date:today":
            self = .dateBucket(.today)
        case "date:yesterday":
            self = .dateBucket(.yesterday)
        case "date:previous":
            self = .dateBucket(.previous)
        case "allSessions":
            self = .allSessions
        case "overseers":
            self = .overseers
        case "overseenElsewhere":
            self = .overseenElsewhere
        case "archived":
            self = .archived
        default:
            if storageKey.hasPrefix("group:") {
                let name = String(storageKey.dropFirst("group:".count))
                guard !name.isEmpty else { return nil }
                self = .group(name)
            } else {
                return nil
            }
        }
    }

    static func encodeStorage(_ sections: Set<AgentSidebarSectionID>) -> String {
        let keys = sections.map(\.storageKey).sorted()
        guard let data = try? JSONEncoder().encode(keys),
              let string = String(data: data, encoding: .utf8)
        else { return "[]" }
        return string
    }

    static func decodeStorage(_ raw: String) -> Set<AgentSidebarSectionID> {
        guard let data = raw.data(using: .utf8),
              let keys = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(keys.compactMap(Self.init(storageKey:)))
    }
}

enum AgentSidebarReorderDirection: Hashable {
    case top
    case up
    case down
}
