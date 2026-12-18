import AppKit
@testable import RepoPromptDesignSystem
import SwiftUI
import XCTest

@MainActor
final class MarkdownFontEnvironmentTests: XCTestCase {
    private struct Content: View {
        let preset: FontScalePreset

        var body: some View {
            VStack {
                MarkdownTextView(text: "sample prose").equatable()
                SyntaxHighlightedCodeBlock(code: "sampleCode").equatable()
            }
            .environment(\.repoPromptFontScalePreset, preset)
        }
    }

    func testUnchangedEquatableContentFollowsTheHostingWindowsPreset() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Content(preset: .normal))
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        func renderedSize(_ text: String, in view: NSView) -> CGFloat? {
            if let field = view as? CodeBlockTextView, field.string.hasPrefix(text),
               let font = field.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            {
                return font.pointSize
            }
            for child in view.subviews {
                if let size = renderedSize(text, in: child) { return size }
            }
            return nil
        }

        for preset in [FontScalePreset.normal, .extraLarge, .large] {
            host.rootView = Content(preset: preset)
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            let prose = try XCTUnwrap(renderedSize("sample prose", in: host))
            let code = try XCTUnwrap(renderedSize("sampleCode", in: host))
            XCTAssertEqual(prose, CGFloat(preset.rawValue), accuracy: 0.1)
            XCTAssertEqual(code, 13 * preset.scaleFactor, accuracy: 0.1)
        }
    }
}
