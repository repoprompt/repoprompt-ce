import AppKit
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
        let leadIn = String(repeating: "Intro paragraph line with steady prose content.\n", count: 110) + "\n"
        let fencedCode = "```swift\n" + String(repeating: "let value = compute(1, 2, 3)\n", count: 180) + "```\n\n"
        let pipeTable = "| Col A | Col B |\n| --- | --- |\n" + String(repeating: "| row | val |\n", count: 140) + "\n"
        let tail = String(repeating: "Closing summary sentence for tail verification.\n", count: 90)
        let document = leadIn + fencedCode + pipeTable + tail

        let offsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: document)
        let plan = MarkdownChunkPlanner.slices(for: document, frozenEndOffsets: offsets)
        XCTAssertFalse(plan.frozen.isEmpty)

        let fenceStart = leadIn.utf8.count
        let fenceEnd = fenceStart + fencedCode.utf8.count
        let tableStart = fenceEnd
        let tableEnd = tableStart + pipeTable.utf8.count

        for slice in plan.frozen {
            let cut = slice.endUTF8
            XCTAssertFalse(cut > fenceStart && cut < fenceEnd, "Split cut \(cut) fell inside fenced code block [\(fenceStart), \(fenceEnd))")
            XCTAssertFalse(cut > tableStart && cut < tableEnd, "Split cut \(cut) fell inside pipe table [\(tableStart), \(tableEnd))")
        }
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
