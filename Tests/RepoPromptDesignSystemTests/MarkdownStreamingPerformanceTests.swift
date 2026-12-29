import AppKit
import Markdown
import QuartzCore
@testable import RepoPromptDesignSystem
import SwiftUI
import XCTest

@MainActor
final class MarkdownStreamingPerformanceTests: XCTestCase {
    func testChunkPlannerIsAppendStableAndMatchesFullScan() {
        let paragraph = String(repeating: "Alpha beta gamma delta epsilon zeta eta theta.\n", count: 8) + "\n"
        let prefix = String(repeating: paragraph, count: 35)
        let extended = prefix + String(repeating: paragraph, count: 35)

        let prefixOffsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: prefix)
        let extendedOffsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: extended)

        XCTAssertFalse(prefixOffsets.isEmpty)
        XCTAssertGreaterThan(extendedOffsets.count, prefixOffsets.count)
        XCTAssertEqual(Array(extendedOffsets.prefix(prefixOffsets.count)), prefixOffsets)

        let incrementalCache = MarkdownChunkPlanCache()
        let firstPlan = incrementalCache.plan(for: prefix)
        let secondPlan = incrementalCache.plan(for: extended)
        let fullScan = MarkdownChunkPlanner.slices(for: extended, frozenEndOffsets: extendedOffsets)

        XCTAssertEqual(firstPlan.frozen.map(\.endUTF8), prefixOffsets)
        XCTAssertEqual(secondPlan.frozen, fullScan.frozen)
        XCTAssertEqual(secondPlan.tail, fullScan.tail)
        XCTAssertEqual((secondPlan.frozen.map(\.text) + [secondPlan.tail.text]).joined(), extended)
    }

    func testChunkPlannerDoesNotSplitInsideFencedCodeBlockOrPipeTable() {
        let paragraph = String(repeating: "Intro paragraph line with steady prose content.\n", count: 8) + "\n"
        let leadIn = String(repeating: paragraph, count: 21)
        let innerFence = "```\n\n" + String(repeating: "let value = compute(1, 2, 3)\n\n", count: 180)
        let fencedCode = "````swift\n" + innerFence + "````\n\n"
        let pipeTable = "Col A | Col B\n--- | ---\n" + String(repeating: "row | val\n", count: 140) + "\n"
        let tail = String(repeating: paragraph, count: 25)
        let document = leadIn + fencedCode + pipeTable + tail

        let offsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: document)
        let plan = MarkdownChunkPlanner.slices(for: document, frozenEndOffsets: offsets)
        XCTAssertFalse(plan.frozen.isEmpty)

        let fenceStart = leadIn.utf8.count
        let fenceEnd = fenceStart + fencedCode.utf8.count
        let tableStart = fenceEnd
        let tableEnd = tableStart + pipeTable.utf8.count
        XCTAssertTrue(offsets.contains(where: { $0 < fenceStart }))
        XCTAssertTrue(offsets.contains(where: { $0 > tableEnd }))

        for slice in plan.frozen {
            let cut = slice.endUTF8
            XCTAssertFalse(cut > fenceStart && cut < fenceEnd, "Split cut \(cut) fell inside fenced code block [\(fenceStart), \(fenceEnd))")
            XCTAssertFalse(cut > tableStart && cut < tableEnd, "Split cut \(cut) fell inside pipe table [\(tableStart), \(tableEnd))")
        }
    }

    func testChunkPlanCacheRequiresAnExactFrozenPrefix() throws {
        let original = String(repeating: String(repeating: "a", count: 299) + "\n\n", count: 40)
        let cache = MarkdownChunkPlanCache()
        let originalPlan = cache.plan(for: original)
        let firstSlice = try XCTUnwrap(originalPlan.frozen.first)

        let changedOffset = 1024
        XCTAssertLessThan(changedOffset, firstSlice.endUTF8 - 32)
        var editedBytes = Array(original.utf8)
        editedBytes[changedOffset] = 0x62
        let edited = String(decoding: editedBytes, as: UTF8.self)
        let editedPlan = cache.plan(for: edited)
        XCTAssertFalse(editedPlan.frozen.isEmpty)
        XCTAssertTrue((editedPlan.frozen.map(\.text) + [editedPlan.tail.text]).joined().utf8.elementsEqual(editedBytes))
    }

    func testChunkPlannerKeepsSetextHeadingAndLateReferenceDefinitionIntact() {
        let heading = String(repeating: "x", count: 8200) + "\n---\n\n"
        let paragraphs = String(repeating: String(repeating: "tail ", count: 80) + "\n\n", count: 36)
        let setextOffsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: heading + paragraphs)
        XCTAssertFalse(setextOffsets.isEmpty)
        XCTAssertTrue(setextOffsets.allSatisfy { $0 >= heading.utf8.count })

        let referenceText = "Read [the reference][link].\n\n" + paragraphs
        let cache = MarkdownChunkPlanCache()
        XCTAssertFalse(cache.plan(for: referenceText).frozen.isEmpty)
        let withDefinition = referenceText + "[link]: https://example.com\n"
        let linkedPlan = cache.plan(for: withDefinition)
        XCTAssertTrue(linkedPlan.frozen.isEmpty)
        XCTAssertEqual(linkedPlan.tail.text, withDefinition)
    }

    func testFrozenChunkCompilerPreservesParagraphSeparation() {
        var compiler = EnhancedMarkdownCompiler()
        let expected = compiler.attributedString(from: Document(parsing: "First paragraph.\n\nNext paragraph.")).string
        compiler.preservesTrailingParagraphBreak = true
        let frozen = compiler.attributedString(from: Document(parsing: "First paragraph.\n\n")).string
        compiler.preservesTrailingParagraphBreak = false
        let tail = compiler.attributedString(from: Document(parsing: "Next paragraph.")).string
        XCTAssertEqual(frozen + tail, expected)
    }

    func testCompiledAttributionCachePreservesTheSourceTextEncoding() {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        XCTAssertEqual(composed, decomposed)
        let composedKey = MarkdownRenderSignature(
            text: composed, fontSize: 14, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        let decomposedKey = MarkdownRenderSignature(
            text: decomposed, fontSize: 14, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        let cache = MarkdownCompiledAttributionCache()
        cache.store(NSAttributedString(string: composed), for: composedKey)
        XCTAssertNotNil(cache.lookup(composedKey))
        XCTAssertNil(cache.lookup(decomposedKey))
    }

    func testCompiledAttributionCacheKeysTheActualCodeAppearance() {
        let source = "```swift\nlet value = 1\n```"
        let document = Document(parsing: source)
        let cache = MarkdownCompiledAttributionCache()
        var compiler = EnhancedMarkdownCompiler()

        let lightSignature = MarkdownRenderSignature(
            text: source, fontSize: 13, forceTextColor: nil, useMonospaced: false,
            bareURLLinkificationPolicy: .disabled, darkCodeHighlighting: false
        )
        compiler.darkCodeHighlighting = lightSignature.darkCodeHighlighting
        let light = compiler.attributedString(from: document)
        cache.store(light, for: lightSignature)

        let darkSignature = MarkdownRenderSignature(
            text: source, fontSize: 13, forceTextColor: nil, useMonospaced: false,
            bareURLLinkificationPolicy: .disabled, darkCodeHighlighting: true
        )
        XCTAssertNil(cache.lookup(darkSignature))
        compiler.darkCodeHighlighting = darkSignature.darkCodeHighlighting
        let dark = compiler.attributedString(from: document)
        let lightColor = light.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let darkColor = dark.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertNotNil(lightColor)
        XCTAssertNotNil(darkColor)
        XCTAssertNotEqual(lightColor, darkColor)
    }

    func testCompiledAttributionCacheStoresLooksUpAndBoundsEntries() {
        let cache = MarkdownCompiledAttributionCache()
        let signature = MarkdownRenderSignature(
            text: "Hello **world**",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let compiled = NSAttributedString(string: "Hello world")

        XCTAssertNil(cache.lookup(signature))
        cache.store(compiled, for: signature)
        XCTAssertTrue(cache.lookup(signature) === compiled)

        for index in 0 ..< 160 {
            let sig = MarkdownRenderSignature(
                text: "Entry \(index) payload",
                fontSize: 13,
                forceTextColor: nil,
                useMonospaced: false,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            )
            cache.store(NSAttributedString(string: sig.text), for: sig)
        }
        // Original oldest entry must have been evicted under the 128-entry LRU ceiling.
        XCTAssertNil(cache.lookup(signature))
    }

    func testMeasuredHeightCacheReusesMatchingWidthAndDoesNotRetainOwner() {
        let cache = AttributedTextMeasuredHeightCache()
        let first = NSAttributedString(string: "Measured text")
        cache.store(42.5, for: first, width: 640)
        XCTAssertEqual(cache.lookup(first, width: 640), 42.5)
        XCTAssertNil(cache.lookup(first, width: 500))

        weak var weakTransient: NSAttributedString?
        autoreleasepool {
            let transient = NSAttributedString(string: "Ephemeral measured text")
            weakTransient = transient
            cache.store(18.0, for: transient, width: 640)
            XCTAssertEqual(cache.lookup(transient, width: 640), 18.0)
        }
        XCTAssertNil(weakTransient, "AttributedTextMeasuredHeightCache must not strongly retain NSAttributedString keys")
    }

    func testStreamingCompilePolicyAndAppendDelta() {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let baseText = String(repeating: "a", count: 12000)
        let appendedText = baseText + " line\nmore\n"
        let prev = MarkdownRenderSignature(
            text: baseText,
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let next = MarkdownRenderSignature(
            text: appendedText,
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )

        let delta = MarkdownStreamingAppendDelta.between(previous: prev, requested: next)
        XCTAssertEqual(delta, MarkdownStreamingAppendDelta(appendedCharacterCount: 11, appendedNewlineCount: 2))

        let throttled = MarkdownStreamingCompilePolicy.decision(
            cadence: .streamingCoalesced,
            hasCompiledText: true,
            lastPublishedSignature: prev,
            requestedSignature: next,
            lastPublishedAt: now.addingTimeInterval(-0.005),
            now: now
        )
        if case let .compileAfter(delay) = throttled {
            XCTAssertGreaterThan(delay, 0)
        } else {
            XCTFail("Expected throttled .compileAfter decision for large streaming append within minimum interval, got \(throttled)")
        }

        let immediate = MarkdownStreamingCompilePolicy.decision(
            cadence: .streamingCoalesced,
            hasCompiledText: true,
            lastPublishedSignature: prev,
            requestedSignature: next,
            lastPublishedAt: now.addingTimeInterval(-0.05),
            now: now
        )
        XCTAssertEqual(immediate, .compileNow)
    }

    func testUTF8TextEqualityAndSignaturePreservesByteDistinctUnicodeEqualLengthEditsAndConfigInvalidation() {
        let composed = String(repeating: "prefix-", count: 80) + "\u{00E9}" + String(repeating: "-suffix", count: 80)
        let decomposed = String(repeating: "prefix-", count: 80) + "e\u{0301}" + String(repeating: "-suffix", count: 80)
        XCTAssertEqual(composed, decomposed, "Swift String equality treats NFC and NFD as canonically equal")
        XCTAssertFalse(MarkdownUTF8TextComparison.bytesEqual(composed, decomposed))

        // Equal-byte-length distinct Unicode (same UTF-8 byte length, different bytes).
        let equalLenA = String(repeating: "block-", count: 500) + "\u{00E9}a"
        let equalLenB = String(repeating: "block-", count: 500) + "a\u{00E9}"
        XCTAssertEqual(equalLenA.utf8.count, equalLenB.utf8.count)
        XCTAssertFalse(MarkdownUTF8TextComparison.bytesEqual(equalLenA, equalLenB))

        // Shared CoW storage and distinct equal-content allocations both compare equal.
        let largeOriginal = String(repeating: "Alpha beta gamma delta epsilon.\n", count: 1024)
        let cowCopy = largeOriginal
        let distinctCopy = String(decoding: Array(largeOriginal.utf8), as: UTF8.self)
        XCTAssertTrue(MarkdownUTF8TextComparison.bytesEqual(largeOriginal, cowCopy))
        XCTAssertTrue(MarkdownUTF8TextComparison.bytesEqual(largeOriginal, distinctCopy))

        // Equal-length single-byte edits at start, middle, and end must compare unequal.
        for offset in [0, largeOriginal.utf8.count / 2, largeOriginal.utf8.count - 1] {
            var mutatedBytes = Array(largeOriginal.utf8)
            mutatedBytes[offset] = mutatedBytes[offset] == 0x5A ? 0x59 : 0x5A
            let mutated = String(decoding: mutatedBytes, as: UTF8.self)
            XCTAssertEqual(mutated.utf8.count, largeOriginal.utf8.count)
            XCTAssertFalse(MarkdownUTF8TextComparison.bytesEqual(largeOriginal, mutated))

            let baseView = MarkdownTextView(text: largeOriginal)
            let mutatedView = MarkdownTextView(text: mutated)
            XCTAssertNotEqual(baseView, mutatedView)

            let baseSig = MarkdownRenderSignature(
                text: largeOriginal, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
            )
            let mutatedSig = MarkdownRenderSignature(
                text: mutated, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
            )
            XCTAssertNotEqual(baseSig, mutatedSig)
            XCTAssertFalse(mutatedSig.isAppendOnlyRelative(to: baseSig))
        }

        // Byte-distinct Unicode must invalidate MarkdownTextView, MarkdownRenderSignature, and MarkdownChunkSlice.
        XCTAssertNotEqual(MarkdownTextView(text: composed), MarkdownTextView(text: decomposed))
        XCTAssertNotEqual(
            MarkdownChunkSlice(startUTF8: 0, endUTF8: composed.utf8.count, text: composed),
            MarkdownChunkSlice(startUTF8: 0, endUTF8: decomposed.utf8.count, text: decomposed)
        )
        let composedSig = MarkdownRenderSignature(
            text: composed, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        let decomposedSig = MarkdownRenderSignature(
            text: decomposed, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        XCTAssertNotEqual(composedSig, decomposedSig)
        XCTAssertFalse(decomposedSig.isAppendOnlyRelative(to: composedSig))

        // Rendering configuration changes must invalidate equality even when text shares CoW storage.
        let baselineView = MarkdownTextView(text: largeOriginal, isMarkdown: true, allowInteraction: true, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled, suppressBareLinksTouchingEndBoundary: false, preservesTrailingParagraphBreak: false, renderCadence: .immediate, allowsStreamingSegmentation: false)
        XCTAssertEqual(baselineView, MarkdownTextView(text: cowCopy, isMarkdown: true, allowInteraction: true, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled, suppressBareLinksTouchingEndBoundary: false, preservesTrailingParagraphBreak: false, renderCadence: .immediate, allowsStreamingSegmentation: false))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, isMarkdown: false))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, allowInteraction: false))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, forceTextColor: .red))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, useMonospaced: true))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, bareURLLinkificationPolicy: .httpHTTPSOnly))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, suppressBareLinksTouchingEndBoundary: true))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, preservesTrailingParagraphBreak: true))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, renderCadence: .streamingCoalesced))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, allowsStreamingSegmentation: true))

        // Chunk plan cache exact-repeat fast path must return identical slices and still reject equal-length prefix edits.
        let paragraph = String(repeating: "Steady streaming markdown prose content.\n", count: 8) + "\n"
        let chunkable = String(repeating: paragraph, count: 40)
        let chunkCache = MarkdownChunkPlanCache()
        let first = chunkCache.plan(for: chunkable)
        let repeated = chunkCache.plan(for: chunkable)
        XCTAssertFalse(first.frozen.isEmpty)
        XCTAssertEqual(first.frozen, repeated.frozen)
        XCTAssertEqual(first.tail, repeated.tail)
    }

    func testCodeBlockTextViewKeepsBackingSublayersSynchronousWhileAttached() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let textView = CodeBlockTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.wantsLayer = true
        window.contentView?.addSubview(textView)

        guard let hostLayer = textView.layer else {
            XCTFail("Expected layer-backed CodeBlockTextView")
            return
        }
        let child = CALayer()
        child.drawsAsynchronously = true
        hostLayer.addSublayer(child)
        XCTAssertFalse(child.drawsAsynchronously, "Sublayers attached to CodeBlockTextView must be forced synchronous")

        child.drawsAsynchronously = true
        XCTAssertFalse(child.drawsAsynchronously, "Subsequent async toggles on attached sublayers must be reset to synchronous")

        textView.removeFromSuperview()
        child.drawsAsynchronously = true
        XCTAssertTrue(child.drawsAsynchronously, "Observers must detach once the text view leaves its window")
    }

    func testMakeTextKit1ConfiguresContainerAndMentionTextViewKeepsSublayersSynchronous() {
        let tk1 = CodeBlockTextView.makeTextKit1(containerWidth: 512)
        XCTAssertNotNil(tk1.layoutManager)
        XCTAssertEqual(tk1.layoutManager?.allowsNonContiguousLayout, false)
        XCTAssertEqual(tk1.textContainer?.widthTracksTextView, false)
        XCTAssertEqual(tk1.textContainer?.lineFragmentPadding, 0)
        XCTAssertEqual(tk1.textContainer?.containerSize.width ?? 0, 512, accuracy: 0.5)

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let mention = MentionTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        mention.wantsLayer = true
        window.contentView?.addSubview(mention)
        guard let hostLayer = mention.layer else {
            XCTFail("Expected layer-backed MentionTextView")
            return
        }
        let child = CALayer()
        child.drawsAsynchronously = true
        hostLayer.addSublayer(child)
        XCTAssertFalse(child.drawsAsynchronously)
        mention.removeFromSuperview()
        child.drawsAsynchronously = true
        XCTAssertTrue(child.drawsAsynchronously)
    }
}
