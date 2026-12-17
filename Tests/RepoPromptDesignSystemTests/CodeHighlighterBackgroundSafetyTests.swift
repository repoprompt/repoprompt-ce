import AppKit
import Foundation
import os
@testable import RepoPromptDesignSystem
import XCTest

final class CodeHighlighterBackgroundSafetyTests: XCTestCase {
    @MainActor
    func testBackgroundHighlightingWithoutExplicitAppearanceDoesNotDeadlockMainThread() {
        XCTAssertTrue(Thread.isMainThread)
        let code = "func greet(name: String) -> String {\n    return \"Hello, \\(name)\"\n}"
        let completed = DispatchSemaphore(value: 0)
        let didHighlight = OSAllocatedUnfairLock(initialState: false)

        DispatchQueue.global(qos: .userInitiated).async {
            let attributed = NSMutableAttributedString(string: code)
            CodeHighlighter.applyHighlighting(to: attributed, code: code, darkAppearance: nil)
            let hasKeywordColor = attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) is NSColor
            didHighlight.withLock { $0 = hasKeywordColor }
            completed.signal()
        }

        // Under the legacy DispatchQueue.main.sync lookup, blocking main here guaranteed a deadlock.
        let result = completed.wait(timeout: .now() + 2)
        XCTAssertEqual(result, .success, "Background highlighting must never block on DispatchQueue.main.sync")
        guard result == .success else { return }
        XCTAssertTrue(didHighlight.withLock { $0 })
    }

    @MainActor
    func testCodeHighlightCacheSeparatesKeywordColorsByAppearance() throws {
        let code = "let count = 42"
        let cache = CodeHighlightCache()
        func keywordColor(dark: Bool) throws -> NSColor {
            let highlighted = cache.highlighted(code, language: "swift", fontPointSize: 12, darkAppearance: dark)
            return try XCTUnwrap(highlighted.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        }
        let light = try keywordColor(dark: false)
        XCTAssertNotEqual(try keywordColor(dark: true), light)
        XCTAssertEqual(try keywordColor(dark: false), light)
    }
}
