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

    func testMeasuredHeightCacheBatchEvictionBoundsCapacityAndPreservesHotEntries() {
        let cache = AttributedTextMeasuredHeightCache()
        let retained = (0 ..< 520).map { NSAttributedString(string: "Line \($0)") }
        for index in 0 ..< 512 {
            cache.store(CGFloat(index + 1), for: retained[index], width: 600)
        }
        // Touch the first entry so it becomes hot before triggering batched LRU eviction.
        XCTAssertEqual(cache.lookup(retained[0], width: 600), 1)
        // Storing the 513th entry triggers batched eviction down to target, keeping hot + newest entries.
        cache.store(513, for: retained[512], width: 600)
        XCTAssertEqual(cache.lookup(retained[0], width: 600), 1, "Recently accessed entry must survive batched eviction")
        XCTAssertEqual(cache.lookup(retained[512], width: 600), 513, "Newly stored entry must survive batched eviction")
        XCTAssertNil(cache.lookup(retained[1], width: 600), "Oldest cold entry must be evicted when capacity is exceeded")
        XCTAssertNil(cache.lookup(retained[129], width: 600), "The batch must evict all 129 cold entries")
        XCTAssertEqual(cache.lookup(retained[130], width: 600), 131, "The next most recent entry remains cached")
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

    func testByteDistinctUnicodeWithIdenticalBoundsInvalidatesMarkdown() {
        let padding = String(repeating: "prefix-", count: 80)
        let first = padding + "\u{00E9}e\u{0301}"
        let second = padding + "e\u{0301}\u{00E9}"
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.utf8.count, second.utf8.count)
        XCTAssertFalse(first.utf8.elementsEqual(second.utf8))

        let firstSlice = MarkdownChunkSlice(startUTF8: 0, endUTF8: first.utf8.count, text: first)
        let secondSlice = MarkdownChunkSlice(startUTF8: 0, endUTF8: second.utf8.count, text: second)
        XCTAssertNotEqual(firstSlice, secondSlice)
        XCTAssertNotEqual(MarkdownTextView(text: first), MarkdownTextView(text: second))
        let a = MarkdownRenderSignature(
            text: first, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        let b = MarkdownRenderSignature(
            text: second, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(b.isAppendOnlyRelative(to: a))
        let bridged = NSMutableString(string: first)
        let copy = MarkdownChunkSlice(startUTF8: 0, endUTF8: first.utf8.count, text: bridged as String)
        XCTAssertEqual([firstSlice: "first"][copy], "first")
    }

    func testMarkdownEqualityRejectsSameLengthEditsAndRenderingChanges() {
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

        // Rendering configuration changes must invalidate equality even when text shares CoW storage.
        let baselineView = MarkdownTextView(text: largeOriginal)
        XCTAssertEqual(baselineView, MarkdownTextView(text: cowCopy))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, isMarkdown: false))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, allowInteraction: false))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, forceTextColor: .red))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, useMonospaced: true))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, bareURLLinkificationPolicy: .httpHTTPSOnly))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, suppressBareLinksTouchingEndBoundary: true))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, preservesTrailingParagraphBreak: true))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, renderCadence: .streamingCoalesced))
        XCTAssertNotEqual(baselineView, MarkdownTextView(text: cowCopy, allowsStreamingSegmentation: true))
    }

    func testChunkPlanCacheRefreshesTailAfterByteDistinctEditAndRevert() throws {
        let prefix = String(repeating: String(repeating: "a", count: 299) + "\n\n", count: 40)
        let original = prefix + "\u{00E9}e\u{0301}"
        let edited = prefix + "e\u{0301}\u{00E9}"
        XCTAssertEqual(original, edited)
        XCTAssertEqual(original.utf8.count, edited.utf8.count)
        let cache = MarkdownChunkPlanCache()
        let first = cache.plan(for: original)
        XCTAssertFalse(first.frozen.isEmpty)
        let copy = String(decoding: Array(original.utf8), as: UTF8.self)
        let hit = try XCTUnwrap(cache.cachedPlan(for: copy))
        XCTAssertEqual(first.frozen, hit.frozen)
        XCTAssertEqual(first.tail, hit.tail)

        for text in [edited, original] {
            XCTAssertNil(cache.cachedPlan(for: text))
            let plan = cache.plan(for: text)
            XCTAssertEqual(plan.frozen, first.frozen)
            XCTAssertTrue((plan.frozen.map(\.text) + [plan.tail.text]).joined().utf8.elementsEqual(text.utf8))
            let repeated = try XCTUnwrap(cache.cachedPlan(for: text))
            XCTAssertEqual(plan.tail, repeated.tail)
        }
        cache.removeAll()
        XCTAssertNil(cache.cachedPlan(for: original))
    }

    func testChunkPlanCacheStopsRetainingLargeUnsplitRepliesAsTheyGrow() {
        let cache = MarkdownChunkPlanCache()
        let small = "~~~swift\n" + String(repeating: "abc\n", count: 3000)
        let large = small + String(repeating: "def\n", count: 70000)
        XCTAssertTrue(cache.plan(for: small).frozen.isEmpty)
        XCTAssertNotNil(cache.cachedPlan(for: small))
        let expanded = cache.plan(for: large)
        XCTAssertTrue(expanded.frozen.isEmpty)
        XCTAssertEqual(expanded.tail.text, large)
        XCTAssertNil(cache.cachedPlan(for: small))
        XCTAssertNil(cache.cachedPlan(for: large))
        let fresh = MarkdownChunkPlanCache()
        XCTAssertEqual(fresh.plan(for: large).tail, expanded.tail)
        XCTAssertNil(fresh.cachedPlan(for: large))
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

    func testPlainTextFastPathMatchesEnhancedMarkdownCompilerBitForBit() throws {
        let signatures: [MarkdownRenderSignature] = [
            MarkdownRenderSignature(
                text: "[S0-D0000] " + String(repeating: "x", count: 116) + "\n[S0-D0001] " + String(repeating: "x", count: 116) + "\n",
                fontSize: 13,
                forceTextColor: nil,
                useMonospaced: false,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            ),
            MarkdownRenderSignature(
                text: "Plain ASCII prose with [brackets] and numbers 123, commas, and periods.\nSecond line without markdown.",
                fontSize: 14,
                forceTextColor: .red,
                useMonospaced: false,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            ),
            MarkdownRenderSignature(
                text: "Monospaced plain line one\nMonospaced plain line two\n",
                fontSize: 12,
                forceTextColor: nil,
                useMonospaced: true,
                bareURLLinkificationPolicy: .disabled
            )
        ]

        for sig in signatures {
            XCTAssertTrue(MarkdownPlainTextFastPath.isPlainParagraph(sig.text))
            let fast = MarkdownPlainTextFastPath.compilePlainParagraph(for: sig)
            var compiler = EnhancedMarkdownCompiler()
            compiler.fontSize = sig.fontSize
            compiler.forceTextColor = sig.forceTextColor
            compiler.useMonospaced = sig.useMonospaced
            compiler.bareURLLinkificationPolicy = sig.bareURLLinkificationPolicy
            let full = compiler.attributedString(from: Document(parsing: sig.text))
            XCTAssertTrue(fast.isEqual(to: full), "Fast path must match EnhancedMarkdownCompiler bit-for-bit")
            XCTAssertEqual(fast.length, MarkdownPlainTextFastPath.compiledPlainUTF16Length(for: sig.text))
        }

        // Incremental append sequence across single-newline deltas must match full compilation bit-for-bit.
        var accumulated = ""
        let mutableResult = NSMutableAttributedString()
        for index in 0 ..< 25 {
            let delta = String(format: "[S0-D%04d] ", index) + String(repeating: "x", count: 116) + "\n"
            let next = accumulated + delta
            let sig = MarkdownRenderSignature(
                text: next,
                fontSize: 13,
                forceTextColor: nil,
                useMonospaced: false,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            )
            if accumulated.isEmpty {
                XCTAssertTrue(MarkdownPlainTextFastPath.isPlainParagraph(next))
                mutableResult.setAttributedString(MarkdownPlainTextFastPath.compilePlainParagraph(for: sig))
            } else {
                let appendDelta = try XCTUnwrap(
                    MarkdownPlainTextFastPath.compilePlainAppendDelta(
                        previousText: accumulated,
                        fullText: next,
                        signature: sig
                    )
                )
                XCTAssertEqual(appendDelta.baseUTF16Length, mutableResult.length)
                mutableResult.append(appendDelta.suffix)
            }
            accumulated = next
        }
        var fullCompiler = EnhancedMarkdownCompiler()
        fullCompiler.fontSize = 13
        fullCompiler.bareURLLinkificationPolicy = .httpHTTPSOnly
        let fullCompiled = fullCompiler.attributedString(from: Document(parsing: accumulated))
        XCTAssertTrue(mutableResult.isEqual(to: fullCompiled))
        XCTAssertEqual(fullCompiler.compiledMetadata, .plain)

        // Markdown syntax, blank lines, links, leading/trailing spaces, and non-ASCII must be rejected.
        let nonPlainInputs = [
            "Paragraph one\n\nParagraph two",
            "Hello **bold** world",
            "Inline `code` span",
            "Visit https://example.com today",
            "Link [label](url)",
            "Ref [label][ref]",
            "# Heading line",
            "- list item",
            "1. ordered item",
            " Leading space line",
            "Trailing space ",
            "Line with trailing space \nNext line",
            "Pipe | table",
            "Entity &amp; value",
            "Unicode caf\u{00E9}"
        ]
        for sample in nonPlainInputs {
            XCTAssertFalse(
                MarkdownPlainTextFastPath.isPlainParagraph(sample),
                "Expected non-plain markdown to fall back to full parser: \(sample)"
            )
        }
        // Appending `(` after trailing `]` must be rejected by incremental check.
        XCTAssertFalse(
            MarkdownPlainTextFastPath.canAppendPlainSuffix(toPreviousText: "See [link]", fullText: "See [link](https://x)")
        )
    }

    func testAttributedTextViewIncrementalAppendMutatesStorageInPlaceAndPreservesMetadata() throws {
        let tv = CodeBlockTextView.makeTextKit1(containerWidth: 600)
        let coordinator = MarkdownTextViewCoordinator()
        let firstText = "[S0-D0000] alpha\n"
        let firstSig = MarkdownRenderSignature(
            text: firstText, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let firstPayload = MarkdownAttributedPayload(
            attributedString: MarkdownPlainTextFastPath.compilePlainParagraph(for: firstSig),
            metadata: .plain
        )
        let firstView = AttributedTextView(payload: firstPayload, isEditable: false, allowsTextSelection: true)
        firstView.updateTextView(tv, coordinator: coordinator, presentationVisible: true)
        XCTAssertEqual(tv.string, "[S0-D0000] alpha")

        let secondText = firstText + "[S0-D0001] beta\n"
        let secondSig = MarkdownRenderSignature(
            text: secondText, fontSize: 13, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let delta = try XCTUnwrap(
            MarkdownPlainTextFastPath.compilePlainAppendDelta(
                previousText: firstText,
                fullText: secondText,
                signature: secondSig
            )
        )
        let secondPayload = MarkdownAttributedPayload(
            incrementalParentID: firstPayload.id,
            baseUTF16Length: delta.baseUTF16Length,
            suffix: delta.suffix,
            fullPlainSignature: secondSig
        )
        let secondView = AttributedTextView(payload: secondPayload, isEditable: false, allowsTextSelection: true)
        secondView.updateTextView(tv, coordinator: coordinator, presentationVisible: true)
        XCTAssertEqual(tv.string, "[S0-D0000] alpha [S0-D0001] beta")

        // The native view missed an equal-length replacement while hidden. It must
        // materialize the new prefix instead of appending to the previous tab's text.
        let hiddenTV = CodeBlockTextView.makeTextKit1(containerWidth: 600)
        let otherText = String(repeating: "z", count: delta.baseUTF16Length)
        let other = MarkdownAttributedPayload(attributedString: NSAttributedString(string: otherText), metadata: .plain)
        AttributedTextView(payload: other, isEditable: false, allowsTextSelection: true)
            .updateTextView(hiddenTV, coordinator: coordinator, presentationVisible: true)
        firstView.updateTextView(hiddenTV, coordinator: coordinator, presentationVisible: false)
        XCTAssertEqual(hiddenTV.string, otherText)
        secondView.updateTextView(hiddenTV, coordinator: coordinator, presentationVisible: true)
        XCTAssertEqual(hiddenTV.string, tv.string)

        // A fresh CodeBlockTextView (e.g. after a tab switch) with no matching parent falls back
        // to materializing the complete plain paragraph cleanly.
        let freshTV = CodeBlockTextView.makeTextKit1(containerWidth: 600)
        secondView.updateTextView(freshTV, coordinator: coordinator, presentationVisible: true)
        XCTAssertEqual(freshTV.string, "[S0-D0000] alpha [S0-D0001] beta")
    }

    func testPlainStreamingDefersSmartPunctuationToTheParser() {
        for (prefix, suffix) in [("don", "'t"), ("say", " \"hello\""), ("go-", "- now"), ("wait.", "..")] {
            let source = prefix + suffix
            var compiler = EnhancedMarkdownCompiler()
            let rendered = compiler.attributedString(from: Document(parsing: source))
            XCTAssertNotEqual(rendered.string, source, "The parser transforms \(source)")
            XCTAssertFalse(MarkdownPlainTextFastPath.isPlainParagraph(source))
            XCTAssertTrue(MarkdownPlainTextFastPath.isPlainParagraph(prefix))
            XCTAssertFalse(MarkdownPlainTextFastPath.canAppendPlainSuffix(toPreviousText: prefix, fullText: source))
        }
    }

    func testInstalledIdentityLivesAcrossSkippedUpdatesWithoutKeepingThePayload() {
        let view = CodeBlockTextView.makeTextKit1(containerWidth: 600)
        let coordinator = MarkdownTextViewCoordinator()
        weak var installedID: MarkdownAttributedPayload.Identity?
        weak var installedPayload: MarkdownAttributedPayload?
        autoreleasepool {
            let first = MarkdownAttributedPayload(attributedString: NSAttributedString(string: "first"), metadata: .plain)
            installedID = first.id
            installedPayload = first
            AttributedTextView(payload: first, isEditable: false, allowsTextSelection: true)
                .updateTextView(view, coordinator: coordinator, presentationVisible: true)
        }
        XCTAssertNil(installedPayload)
        XCTAssertNotNil(installedID, "A skipped update cannot reuse the installed identity")
        AttributedTextView(attributedString: NSAttributedString(string: "next"), isEditable: false, allowsTextSelection: true)
            .updateTextView(view, coordinator: coordinator, presentationVisible: true)
        XCTAssertNil(installedID)
        XCTAssertEqual(view.string, "next")
    }

    func testEnhancedMarkdownCompilerReportsCodeBlockAndTableMetadata() {
        var codeCompiler = EnhancedMarkdownCompiler()
        _ = codeCompiler.attributedString(from: Document(parsing: "```swift\nlet x = 1\n```"))
        XCTAssertTrue(codeCompiler.compiledMetadata.containsCodeBlocks)
        XCTAssertFalse(codeCompiler.compiledMetadata.containsTextTables)

        var tableCompiler = EnhancedMarkdownCompiler()
        _ = tableCompiler.attributedString(from: Document(parsing: "| A | B |\n| - | - |\n| 1 | 2 |"))
        XCTAssertFalse(tableCompiler.compiledMetadata.containsCodeBlocks)
        XCTAssertTrue(tableCompiler.compiledMetadata.containsTextTables)
    }
}
