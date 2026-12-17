import AppKit
import Foundation
@testable import RepoPromptDesignSystem
import XCTest

final class CodeHighlighterBackgroundSafetyTests: XCTestCase {
    func testBackgroundHighlightingWithoutExplicitAppearanceDoesNotDeadlockMainThread() {
        XCTAssertTrue(Thread.isMainThread)
        let code = "func greet(name: String) -> String {\n    return \"Hello, \\(name)\"\n}"
        let completed = DispatchSemaphore(value: 0)
        var highlightedAttributeCount = 0

        DispatchQueue.global(qos: .userInitiated).async {
            let attributed = NSMutableAttributedString(string: code)
            CodeHighlighter.applyHighlighting(to: attributed, code: code, darkAppearance: nil)
            attributed.enumerateAttribute(
                .foregroundColor,
                in: NSRange(location: 0, length: attributed.length)
            ) { value, _, _ in
                if value != nil {
                    highlightedAttributeCount += 1
                }
            }
            completed.signal()
        }

        // Under the legacy DispatchQueue.main.sync lookup, blocking main here guaranteed a deadlock.
        let result = completed.wait(timeout: .now() + 2)
        XCTAssertEqual(result, .success, "Background highlighting must never block on DispatchQueue.main.sync")
        XCTAssertGreaterThan(highlightedAttributeCount, 0)
    }

    @MainActor
    func testCodeHighlightCacheAppliesHighlightingOnMainActor() {
        let code = "let count = 42"
        let highlighted = CodeHighlightCache.shared.highlighted(code, language: "swift", fontPointSize: 12)
        XCTAssertEqual(highlighted.string, code)
    }
}
