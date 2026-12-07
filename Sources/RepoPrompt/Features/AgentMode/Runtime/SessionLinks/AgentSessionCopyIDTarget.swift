import AppKit

/// Default clipboard writer. Injected in tests so a copy assertion never touches the real
/// pasteboard.
enum AgentSessionCopyIDClipboard {
    static func write(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}
