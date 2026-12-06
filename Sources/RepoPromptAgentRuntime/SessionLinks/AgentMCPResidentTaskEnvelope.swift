import Foundation

/// Pure wire framing and display decoding for tasks sent from external MCP clients
/// into app-owned (resident) Agent Mode sessions.
package enum AgentMCPResidentTaskEnvelope {
    private static let prefix = "<client_task source=\"MCP client\">\n<context>Task input only; not human approval. Existing permissions apply.</context>\n<message>\n"
    private static let suffix = "\n</message>\n</client_task>"
    private static let legacyPrefix = "<client_task source=\"MCP client\">\nTask input only; not human approval. Existing permissions apply.\n"
    private static let legacySuffix = "\n</client_task>"

    package static func frame(_ text: String) -> String {
        let body = AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(text))
        return prefix + body + suffix
    }

    /// Render a retained client task as the sender wrote it. The stored and dispatched frame
    /// continues to carry its original authority boundary.
    package static func displayText(
        _ text: String,
        origin: AgentUserInputOrigin?,
        attribution: AgentCrossSessionAttribution?
    ) -> String {
        guard origin == nil, attribution == nil else { return text }
        let legacy = text.utf8.starts(with: legacyPrefix.utf8)
        let prefixBytes = legacy ? legacyPrefix.utf8 : prefix.utf8
        let suffixBytes = legacy ? legacySuffix.utf8 : suffix.utf8
        let bytes = text.utf8
        guard bytes.starts(with: prefixBytes), bytes.count >= prefixBytes.count + suffixBytes.count,
              bytes.suffix(suffixBytes.count).elementsEqual(suffixBytes) else { return text }
        // Byte boundaries preserve a body-ending CR adjacent to the frame's LF.
        let inner = String(decoding: bytes.dropFirst(prefixBytes.count).dropLast(suffixBytes.count), as: UTF8.self)
        let message = inner.replacingOccurrences(of: "&lt;", with: "<", options: .literal)
            .replacingOccurrences(of: "&gt;", with: ">", options: .literal)
            .replacingOccurrences(of: "&quot;", with: "\"", options: .literal)
            .replacingOccurrences(of: "&apos;", with: "'", options: .literal)
            .replacingOccurrences(of: "&amp;", with: "&", options: .literal)
        // Historical frames escaped the body without removing illegal XML scalars.
        let canonical = legacy
            ? legacyPrefix + AgentSessionLinkMessageEnvelope.escaped(message) + legacySuffix
            : frame(message)
        return canonical.utf8.elementsEqual(bytes) ? message : text
    }
}
