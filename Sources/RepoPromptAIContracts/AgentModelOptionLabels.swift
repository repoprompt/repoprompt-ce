import Foundation

/// Matches the first advertised label with the same case-insensitive model identifier.
package struct AgentModelOptionLabels {
    private let options: [AgentModelOption]
    private let index: [String: String]?

    package init(_ options: [AgentModelOption]) {
        self.options = options
        // Unicode case-insensitive matching can collapse distinct lowercase keys.
        if options.allSatisfy({ $0.rawValue.utf8.allSatisfy { $0 < 128 } }) {
            index = Dictionary(options.map { ($0.rawValue.lowercased(), $0.displayName) }, uniquingKeysWith: { first, _ in first })
        } else {
            index = nil
        }
    }

    package func label(for raw: String) -> String {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return raw }
        if let index, query.utf8.allSatisfy({ $0 < 128 }) { return index[query.lowercased()] ?? raw }
        return options.first { $0.rawValue.caseInsensitiveCompare(query) == .orderedSame }?.displayName ?? raw
    }
}
