import Foundation

package enum AgentSessionName {
    /// Coalesces whitespace and falls back to "Agent Session" when empty.
    package static func validated(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = trimmed
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return collapsed.isEmpty ? "Agent Session" : collapsed
    }
}
