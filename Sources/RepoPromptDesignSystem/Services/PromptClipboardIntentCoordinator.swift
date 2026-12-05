import AppKit

@MainActor
package final class PromptClipboardIntentCoordinator {
    package static let shared = PromptClipboardIntentCoordinator()

    private var generation: UInt = 0

    private init() {}

    package func begin() -> UInt {
        generation &+= 1
        return generation
    }

    package func isCurrent(_ candidate: UInt) -> Bool {
        candidate == generation
    }

    package func write(
        _ content: String,
        intent: UInt,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard isCurrent(intent) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(content, forType: .string)
    }

    package func buildAndWrite(
        intent: UInt,
        to pasteboard: NSPasteboard = .general,
        build: () async -> String?
    ) async -> Bool {
        guard let content = await build() else { return false }
        return write(content, intent: intent, to: pasteboard)
    }
}
