import AppKit
import Markdown
@testable import RepoPromptDesignSystem
import SwiftUI
import XCTest

final class EnhancedMarkdownBareURLTests: XCTestCase {
    func testBareProseURLLinksOnlyWhenPolicyEnabled() {
        let disabled = compile("Visit https://example.com", policy: .disabled)
        XCTAssertTrue(linkedSubstrings(in: disabled).isEmpty)

        let enabled = compile("Visit https://example.com", policy: .httpHTTPSOnly)
        XCTAssertEqual(linkedSubstrings(in: enabled), ["https://example.com"])
    }

    func testExplicitMarkdownLinkStillWorksWhenBareURLPolicyDisabled() throws {
        let attributed = compile("Visit [the docs](https://example.com/docs)", policy: .disabled)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["the docs"])
        let rawRange = try XCTUnwrap(linkRanges(in: attributed).first)
        XCTAssertEqual(
            attributed.attribute(.markdownRawLink, at: rawRange.location, effectiveRange: nil) as? String,
            "https://example.com/docs"
        )
    }

    func testInlineCodeURLDoesNotBecomeBareLink() {
        let attributed = compile("Inline `https://code.example` then https://prose.example", policy: .httpHTTPSOnly)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://prose.example"])
    }

    func testFencedCodeBlockURLDoesNotBecomeBareLink() {
        let markdown = """
        ```
        curl https://code.example
        ```

        Prose https://prose.example
        """
        let attributed = compile(markdown, policy: .httpHTTPSOnly)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://prose.example"])
    }

    func testPreviewLikeMarkdownProtectsInlineAndFencedCodeURLs() {
        let markdown = """
        Inline `https://inline-code.example` stays code.

        ```bash
        curl https://fenced-code.example
        ```

        Prose https://prose.example.
        """
        let attributed = compile(markdown, policy: .httpHTTPSOnly, suppressBareLinksTouchingEndBoundary: true)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://prose.example"])
    }

    func testPreviewBoundarySuppressionRemovesBareURLAtDocumentEnd() {
        let completeBeforeBoundary = compile(
            "Prose https://example.com.",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        XCTAssertEqual(linkedSubstrings(in: completeBeforeBoundary), ["https://example.com"])

        let touchingBoundary = compile(
            "Prose https://example.com",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        XCTAssertTrue(linkedSubstrings(in: touchingBoundary).isEmpty)

        assertSuppressedBareURLIsNotVisuallyMarked(touchingBoundary, urlText: "https://example.com")
    }

    func testExplicitMarkdownLinkAtDocumentEndSurvivesBoundarySuppression() throws {
        let attributed = compile(
            "Visit [the docs](https://example.com/docs)",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["the docs"])
        XCTAssertEqual(
            attributed.attribute(.markdownRawLink, at: linkRange.location, effectiveRange: nil) as? String,
            "https://example.com/docs"
        )
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    func testExplicitMarkdownLinkWithURLLabelSurvivesBoundarySuppression() throws {
        let attributed = compile(
            "[https://example.com](https://example.com/docs)",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://example.com"])
        XCTAssertEqual(
            attributed.attribute(.markdownRawLink, at: linkRange.location, effectiveRange: nil) as? String,
            "https://example.com/docs"
        )
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    func testImageGeneratedLinkAtDocumentEndSurvivesBoundarySuppression() throws {
        let attributed = compile(
            "![Diagram](https://example.com/image.png)",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["Diagram (example.com)"])
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    func testSymbolGeneratedLinkDoesNotReceiveBareURLMarker() throws {
        let attributed = compile(
            "``https://example.com/symbol``",
            policy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true,
            options: .parseSymbolLinks
        )
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)

        XCTAssertEqual(linkedSubstrings(in: attributed), ["https://example.com/symbol"])
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: linkRange.location, effectiveRange: nil))
    }

    @MainActor
    func testMarkdownWebLinkClickFallsThroughToAppKitDefaultOpening() throws {
        let attributed = compile("Visit https://example.com", policy: .httpHTTPSOnly)
        let linkRange = try XCTUnwrap(linkRanges(in: attributed).first)
        let textView = NSTextView()
        textView.textStorage?.setAttributedString(attributed)
        let coordinator = MarkdownTextViewCoordinator()

        XCTAssertFalse(try coordinator.textView(textView, clickedOnLink: XCTUnwrap(URL(string: "https://example.com")), at: linkRange.location))
    }

    func testRenderSignatureConfigurationIncludesBareURLPolicy() {
        let disabled = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .disabled
        )
        let enabled = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )

        XCTAssertNotEqual(disabled, enabled)
        XCTAssertFalse(disabled.hasSameRenderingConfiguration(as: enabled))
        XCTAssertNil(MarkdownStreamingAppendDelta.between(previous: disabled, requested: enabled))
    }

    func testRenderSignatureConfigurationIncludesBoundarySuppression() {
        let ordinary = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let preview = MarkdownRenderSignature(
            text: "https://example.com",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly,
            suppressBareLinksTouchingEndBoundary: true
        )

        XCTAssertNotEqual(ordinary, preview)
        XCTAssertFalse(ordinary.hasSameRenderingConfiguration(as: preview))
        XCTAssertNil(MarkdownStreamingAppendDelta.between(previous: ordinary, requested: preview))
    }

    private func assertSuppressedBareURLIsNotVisuallyMarked(
        _ attributed: NSAttributedString,
        urlText: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let range = (attributed.string as NSString).range(of: urlText)
        XCTAssertNotEqual(range.location, NSNotFound, file: file, line: line)
        guard range.location != NSNotFound else { return }

        XCTAssertNil(attributed.attribute(.link, at: range.location, effectiveRange: nil), file: file, line: line)
        XCTAssertNil(attributed.attribute(.repoPromptBareURLLink, at: range.location, effectiveRange: nil), file: file, line: line)
        XCTAssertNil(attributed.attribute(.underlineStyle, at: range.location, effectiveRange: nil), file: file, line: line)
        let foregroundColor = attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        XCTAssertFalse(foregroundColor?.isEqual(NSColor.linkColor) ?? false, file: file, line: line)
    }

    private func compile(
        _ markdown: String,
        policy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool = false,
        options: ParseOptions = []
    ) -> NSAttributedString {
        var compiler = EnhancedMarkdownCompiler()
        compiler.fontSize = 13
        compiler.bareURLLinkificationPolicy = policy
        compiler.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        return compiler.attributedString(from: Document(parsing: markdown, options: options))
    }
}

@MainActor
final class MarkdownPresentationUpdateTests: XCTestCase {
    private final class TextEditRecorder: NSObject, NSTextStorageDelegate {
        var characterEditRanges: [NSRange] = []

        func textStorage(
            _: NSTextStorage,
            willProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange,
            changeInLength _: Int
        ) {
            if editedMask.contains(.editedCharacters) {
                characterEditRanges.append(editedRange)
            }
        }
    }

    func testHiddenUpdatesKeepSelectionAndRevealOnlyLatestLargeMarkdown() {
        let source = String(repeating: "## Section\n\nA **bold** paragraph with a [link](https://example.com).\n\n```swift\nlet value = 42\n```\n\n", count: 1200)
        var compiler = EnhancedMarkdownCompiler()
        let initial = compiler.attributedString(from: Document(parsing: source))
        let textView = CodeBlockTextView()
        let coordinator = MarkdownTextViewCoordinator()
        func render(_ text: NSAttributedString, visible: Bool) {
            AttributedTextView(attributedString: text, isEditable: false, allowsTextSelection: true)
                .updateTextView(textView, coordinator: coordinator, presentationVisible: visible)
        }
        render(initial, visible: true)
        let selection = NSRange(location: 100, length: 500)
        textView.setSelectedRange(selection)
        // AppKit normalizes text-storage attributes; preserve its installed representation.
        let installed = NSAttributedString(attributedString: textView.attributedString())
        let initialVersion = textView.contentVersion
        for index in 0 ..< 20 {
            render(NSAttributedString(string: source + "Intermediate \(index)"), visible: false)
        }
        XCTAssertTrue(textView.attributedString().isEqual(to: installed))
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertEqual(textView.contentVersion, initialVersion)

        let latest = NSMutableAttributedString(attributedString: initial)
        latest.append(NSAttributedString(string: "Latest state"))
        render(latest, visible: true)
        XCTAssertEqual(textView.string, latest.string)
        XCTAssertEqual(textView.contentVersion, initialVersion + 1)
        XCTAssertEqual(textView.selectedRange(), selection)
        let installedLatest = NSAttributedString(attributedString: textView.attributedString())
        render(installedLatest, visible: true)
        XCTAssertEqual(textView.contentVersion, initialVersion + 1, "An unchanged reveal must not replace text storage again")
    }

    func testStreamingAppendPreservesSelectionAndRemeasures() {
        let textView = CodeBlockTextView()
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        let coordinator = MarkdownTextViewCoordinator()
        func render(_ text: NSAttributedString) {
            AttributedTextView(attributedString: text, isEditable: false, allowsTextSelection: true)
                .updateTextView(textView, coordinator: coordinator, presentationVisible: true)
        }

        let initial = NSAttributedString(string: "中文 mixed with English 👩🏽‍💻", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        render(initial)
        let selection = NSRange(location: 0, length: 2)
        textView.setSelectedRange(selection)
        let initialHeight = textView.measuredHeight(constrainedTo: 240)
        let initialVersion = textView.contentVersion

        let next = NSMutableAttributedString(attributedString: initial)
        let suffix = NSAttributedString(string: "\n新增內容")
        next.append(suffix)
        let edits = TextEditRecorder()
        textView.textStorage?.delegate = edits
        let published = NSAttributedString(attributedString: next)
        render(published)
        XCTAssertEqual(textView.string, next.string)
        XCTAssertEqual(edits.characterEditRanges, [NSRange(location: initial.length, length: suffix.length)])
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertGreaterThan(textView.measuredHeight(constrainedTo: 240), initialHeight)
        XCTAssertEqual(textView.contentVersion, initialVersion + 1)

        render(published)
        XCTAssertEqual(textView.contentVersion, initialVersion + 1)

        render(next)
        let versionBeforeAttributeEdit = textView.contentVersion
        next.addAttribute(.foregroundColor, value: NSColor.red, range: selection)
        next.append(suffix)
        render(next)
        XCTAssertEqual(textView.string, next.string)
        XCTAssertEqual(textView.contentVersion, versionBeforeAttributeEdit + 1)
        XCTAssertEqual(textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .red)
    }

    func testHiddenSizingDoesNotCacheEmptyLayoutForMarkdownInput() {
        let attributed = NSAttributedString(
            string: String(repeating: "A line of Markdown\n", count: 20),
            attributes: [.font: NSFont.systemFont(ofSize: 14)]
        )
        let view = AttributedTextView(attributedString: attributed, isEditable: false, allowsTextSelection: true)
        let textView = CodeBlockTextView.makeTextKit1(containerWidth: 200)
        let proposal = ProposedViewSize(width: 200, height: nil)
        let coordinator = MarkdownTextViewCoordinator()

        view.updateTextView(textView, coordinator: coordinator, presentationVisible: false)
        let emptySize = view.resolvedSize(for: proposal, textView: textView)
        XCTAssertTrue(textView.string.isEmpty)
        XCTAssertNil(AttributedTextMeasuredHeightCache.shared.lookup(attributed, width: 200))

        view.updateTextView(textView, coordinator: coordinator, presentationVisible: true)
        let populatedSize = view.resolvedSize(for: proposal, textView: textView)
        XCTAssertEqual(textView.string, attributed.string)
        XCTAssertGreaterThan(populatedSize.height, emptySize.height)
        XCTAssertEqual(AttributedTextMeasuredHeightCache.shared.lookup(attributed, width: 200), populatedSize.height)
        XCTAssertNil(AttributedTextMeasuredHeightCache.shared.lookup(attributed, width: 200.1))
    }

    func testHiddenEditableContentStillUpdates() {
        let textView = CodeBlockTextView()
        let coordinator = MarkdownTextViewCoordinator()
        let text = NSAttributedString(string: "Latest editable draft")
        AttributedTextView(attributedString: text, isEditable: true, allowsTextSelection: true)
            .updateTextView(textView, coordinator: coordinator, presentationVisible: false)
        XCTAssertEqual(textView.string, text.string)
        XCTAssertTrue(textView.isEditable)
        XCTAssertEqual(textView.contentVersion, 1)
    }

    func testInteractionFlagsAreRepairedAndDelegateRefreshDoesNotReplaceEqualContent() {
        let textView = CodeBlockTextView()
        let text = NSAttributedString(string: "Selectable markdown")
        let view = AttributedTextView(attributedString: text, isEditable: false, allowsTextSelection: true)
        let first = MarkdownTextViewCoordinator()
        view.updateTextView(textView, coordinator: first, presentationVisible: true)
        let version = textView.contentVersion
        textView.isEditable = true
        textView.isSelectable = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.isGrammarCheckingEnabled = true
        textView.isAutomaticSpellingCorrectionEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = true
        textView.isAutomaticTextReplacementEnabled = true
        let next = MarkdownTextViewCoordinator()
        let installed = NSAttributedString(attributedString: textView.attributedString())
        AttributedTextView(attributedString: installed, isEditable: false, allowsTextSelection: true)
            .updateTextView(textView, coordinator: next, presentationVisible: true)
        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertFalse(textView.isContinuousSpellCheckingEnabled)
        XCTAssertFalse(textView.isGrammarCheckingEnabled)
        XCTAssertFalse(textView.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(textView.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(textView.isAutomaticTextReplacementEnabled)
        XCTAssertTrue(textView.delegate === next)
        XCTAssertEqual(textView.contentVersion, version)
    }

    func testAttributedTextViewResolvedSizeNeverReturnsInfinityOrThrashesCacheOnWiderProposal() {
        let longText = NSAttributedString(
            string: String(repeating: "Oracle markdown line with enough words to wrap across multiple lines. ", count: 24),
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        let textView = CodeBlockTextView()
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.textContainerInset = .zero
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        let coordinator = MarkdownTextViewCoordinator()
        let view = AttributedTextView(attributedString: longText, isEditable: false, allowsTextSelection: true)
        view.updateTextView(textView, coordinator: coordinator, presentationVisible: true)

        // Unconstrained `.infinity` proposal before any measurement must stay finite.
        let initialInfinitySize = view.resolvedSize(
            for: ProposedViewSize(width: .infinity, height: nil),
            textView: textView
        )
        XCTAssertTrue(initialInfinitySize.width.isFinite)
        XCTAssertTrue(initialInfinitySize.height.isFinite)

        // Start with narrower bounds, then propose a wider finite width (e.g. popover / split expansion).
        textView.setFrameSize(NSSize(width: 300, height: 100))
        let narrowHeight = textView.measuredHeight(constrainedTo: 300)
        XCTAssertGreaterThan(narrowHeight, 0)

        let widerSize = view.resolvedSize(
            for: ProposedViewSize(width: 720, height: nil),
            textView: textView
        )
        XCTAssertEqual(widerSize.width, 720, accuracy: 0.5)
        XCTAssertLessThan(widerSize.height, narrowHeight)

        // Assigning the returned size must preserve the measurement cache without invalidating.
        var ensureLayoutCount = 0
        #if DEBUG
            let previousSink = AgentTranscriptTailRenderProbe.sink
            AgentTranscriptTailRenderProbe.sink = { event in
                if case .native(.ensureLayout, _, _) = event {
                    ensureLayoutCount += 1
                }
            }
            defer { AgentTranscriptTailRenderProbe.sink = previousSink }
        #endif
        textView.setFrameSize(widerSize)
        let repeatSize = view.resolvedSize(
            for: ProposedViewSize(width: 720, height: nil),
            textView: textView
        )
        XCTAssertEqual(repeatSize.width, widerSize.width, accuracy: 0.5)
        XCTAssertEqual(repeatSize.height, widerSize.height, accuracy: 0.5)
        XCTAssertEqual(ensureLayoutCount, 0, "Matching setFrameSize must not invalidate the cached height")

        // Subsequent `.infinity` proposal must report the finite measured width, never `.infinity`.
        let subsequentInfinitySize = view.resolvedSize(
            for: ProposedViewSize(width: .infinity, height: nil),
            textView: textView
        )
        XCTAssertTrue(subsequentInfinitySize.width.isFinite)
        XCTAssertEqual(subsequentInfinitySize.width, 720, accuracy: 0.5)
        XCTAssertEqual(subsequentInfinitySize.height, widerSize.height, accuracy: 0.5)
    }
}
