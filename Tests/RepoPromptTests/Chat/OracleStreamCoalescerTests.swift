import Foundation
@testable import RepoPromptApp
import XCTest

final class OracleStreamCoalescerTests: XCTestCase {
    func testActiveAndBackgroundCoalescingBoundsFlushFrequencyAndPreservesFullOutput() {
        var active = OracleStreamCoalescer(
            activeIntervalNanos: 33_000_000,
            backgroundIntervalNanos: 250_000_000
        )
        var activeFlushes = 0
        var lastSnapshot: OracleStreamCoalescer.FlushSnapshot?

        for i in 0 ..< 50 {
            let nowNanos = UInt64(i) * 5_000_000
            active.append(delta: "t\(i)-", reasoningDelta: nil)
            if active.shouldFlushNow(
                nowNanos: nowNanos,
                isActiveSession: true,
                sawText: true,
                forceImmediate: false
            ) {
                lastSnapshot = active.takeFlushSnapshot(nowNanos: nowNanos)
                activeFlushes += 1
            }
        }
        if active.hasPendingFlush {
            lastSnapshot = active.takeFlushSnapshot(nowNanos: 500_000_000)
            activeFlushes += 1
        }

        let expectedText = (0 ..< 50).map { "t\($0)-" }.joined()
        XCTAssertEqual(lastSnapshot?.content, expectedText)
        XCTAssertEqual(active.partialBuffer, expectedText)
        XCTAssertLessThanOrEqual(activeFlushes, 10)
        XCTAssertGreaterThan(activeFlushes, 1)

        var background = OracleStreamCoalescer(
            activeIntervalNanos: 33_000_000,
            backgroundIntervalNanos: 250_000_000
        )
        var backgroundFlushes = 0
        for i in 0 ..< 50 {
            let nowNanos = UInt64(i) * 5_000_000
            background.append(delta: "b\(i)", reasoningDelta: nil)
            if background.shouldFlushNow(
                nowNanos: nowNanos,
                isActiveSession: false,
                sawText: true,
                forceImmediate: false
            ) {
                _ = background.takeFlushSnapshot(nowNanos: nowNanos)
                backgroundFlushes += 1
            }
        }
        if background.hasPendingFlush {
            _ = background.takeFlushSnapshot(nowNanos: 500_000_000)
            backgroundFlushes += 1
        }
        XCTAssertEqual(backgroundFlushes, 2, "Background session should only flush on first text token and final flush within 250ms")
    }

    func testTrailingFlushUsesTheRemainingIntervalAfterSwitchingToTheForeground() {
        var coalescer = OracleStreamCoalescer(activeIntervalNanos: 33, backgroundIntervalNanos: 250)
        coalescer.append(delta: "one", reasoningDelta: nil)
        _ = coalescer.takeFlushSnapshot(nowNanos: 100)
        coalescer.append(delta: "two", reasoningDelta: nil)
        XCTAssertEqual(coalescer.remainingDelayNanos(nowNanos: 130, isActiveSession: false), 220)
        XCTAssertEqual(coalescer.remainingDelayNanos(nowNanos: 130, isActiveSession: true), 3)
        XCTAssertEqual(coalescer.remainingDelayNanos(nowNanos: 134, isActiveSession: true), 0)
        XCTAssertEqual(coalescer.takeFlushSnapshot(nowNanos: 134)?.content, "onetwo")
    }

    func testReasoningNormalizationRunsOnlyWhenReasoningDeltaArrives() {
        var coalescer = OracleStreamCoalescer(
            activeIntervalNanos: 33_000_000,
            backgroundIntervalNanos: 250_000_000
        )
        coalescer.append(delta: "", reasoningDelta: "**Step 1****Step 2**")
        let reasoningFlush = coalescer.takeFlushSnapshot(nowNanos: 0)
        XCTAssertEqual(reasoningFlush?.reasoning, "**Step 1**\n\n**Step 2**")
        XCTAssertEqual(coalescer.reasoningNormalizationCount, 1)

        for i in 1 ... 30 {
            let nowNanos = UInt64(i) * 40_000_000
            coalescer.append(delta: "word\(i) ", reasoningDelta: nil)
            let snapshot = coalescer.takeFlushSnapshot(nowNanos: nowNanos)
            XCTAssertEqual(snapshot?.reasoning, "**Step 1**\n\n**Step 2**")
        }

        XCTAssertEqual(
            coalescer.reasoningNormalizationCount,
            1,
            "Text-only chunks must not re-run ReasoningTextFormatter.normalize over the reasoning buffer"
        )
    }

    func testReasoningTextFormatterPreCompiledRegexMatchesPriorBehavior() {
        XCTAssertEqual(ReasoningTextFormatter.normalize(""), "")
        XCTAssertEqual(ReasoningTextFormatter.normalize("Plain **bold** text"), "Plain **bold** text")
        XCTAssertEqual(
            ReasoningTextFormatter.normalize("**First****Second****Third**"),
            "**First**\n\n**Second**\n\n**Third**"
        )
        XCTAssertEqual(
            ReasoningTextFormatter.normalize("**Heading****Unclosed tail"),
            "**Heading**\n\n**Unclosed tail"
        )
    }

    func testCachedMessageIndexTracksStableAndShiftedPositions() {
        var coalescer = OracleStreamCoalescer()
        let firstID = UUID()
        let targetID = UUID()
        let initial: [AIChatMessage] = [
            AIChatMessage(id: firstID, content: "user", isUser: true, sequenceIndex: 0),
            AIChatMessage(id: targetID, content: "", isUser: false, sequenceIndex: 1)
        ]

        XCTAssertEqual(coalescer.resolveMessageIndex(in: initial, id: targetID), 1)
        XCTAssertEqual(coalescer.resolveMessageIndex(in: initial, id: targetID), 1)

        let shifted = [AIChatMessage(id: UUID(), content: "prepended", isUser: true, sequenceIndex: 0)] + initial
        XCTAssertEqual(coalescer.resolveMessageIndex(in: shifted, id: targetID), 2)

        let removed = [initial[0]]
        XCTAssertNil(coalescer.resolveMessageIndex(in: removed, id: targetID))
    }
}
