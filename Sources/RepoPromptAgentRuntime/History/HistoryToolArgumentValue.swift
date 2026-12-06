/// Transport-neutral values used by the History tool.
/// An invalid value preserves the presence of a malformed or unused argument.
package enum HistoryToolArgumentValue: Equatable {
    case invalid
    case bool(Bool)
    case int(Int)
    case string(String)
    case strings([String])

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

    package var stringArrayValue: [String]? {
        guard case let .strings(value) = self else { return nil }
        return value
    }
}
