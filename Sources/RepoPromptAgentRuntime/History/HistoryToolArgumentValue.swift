import Foundation

/// Transport-neutral JSON argument value accepted by ``HistoryMCPToolService``.
/// Mirrors `MCP.Value` scalar/container semantics so `RepoPromptAgentRuntime` stays
/// decoupled from the `MCP` transport module.
package enum HistoryToolArgumentValue: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([HistoryToolArgumentValue])
    case object([String: HistoryToolArgumentValue])

    package var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    package var intValue: Int? {
        guard case let .int(value) = self else { return nil }
        return value
    }

    package var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    package var arrayValue: [HistoryToolArgumentValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }
}
