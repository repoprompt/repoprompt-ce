import Foundation
import os
import RepoPromptCodexProvider
import XCTest

final class CodexAssistantNormalizationTests: XCTestCase {
    private typealias Fixtures = CodexAssistantNormalizationFixtures
    private typealias Original = FrozenCodexAssistantNormalization

    func testOriginalAndOneShotMatchExpectedBytes() {
        for (text, delta, expected) in Fixtures.examples {
            let original = Original.normalizedAssistantDeltaForAppend(existingText: text, delta: delta)
            let actual = CodexProviderHelpers.normalizedAssistantDeltaForAppend(existingText: text, delta: delta)
            XCTAssertEqual(Array(original.utf8), Array(expected.utf8), "\(text) + \(delta)")
            XCTAssertEqual(Array(actual.utf8), Array(expected.utf8), "\(text) + \(delta)")
            checkBurst(row: text, deltas: [delta])
        }
    }

    func testSplitWordsAndFencesNormalizeAgainOnFlush() {
        for (row, deltas, pending, flushed) in Fixtures.bursts {
            let result = checkBurst(row: row, deltas: deltas)
            XCTAssertEqual(Array(result.pending.utf8), Array(pending.utf8))
            XCTAssertEqual(Array(result.flushed.utf8), Array(flushed.utf8))
        }
    }

    func testEveryScalarBoundaryIncludingDecoratedTicksAndSplitRuns() {
        let runs = (0 ... 18).map { String(repeating: "`", count: $0) + "done." }
        let samples = runs + [
            "```a`b``stub```done.",
            "`x``y`done.",
            "\u{0600}```done.",
            "``\u{1FEF}done.",
            "```\u{301}done.",
            "🇺🇸👨‍💻\r\ncafe\u{301}.",
            "done.\u{301}"
        ]
        for sample in samples {
            let scalars = sample.unicodeScalars.map { String($0) }
            for split in 0 ... scalars.count {
                let row = scalars.prefix(split).joined()
                checkBurst(row: row, deltas: Array(scalars.dropFirst(split)) + ["Next word"])
                checkBurst(row: row, deltas: [scalars.dropFirst(split).joined(), "Next word"])
            }
        }
        for stream in Fixtures.unicodeStreams {
            checkBurst(row: "", deltas: stream)
        }
    }

    @discardableResult
    private func checkBurst(row: String, deltas: [String]) -> (pending: String, flushed: String) {
        var committed = CodexAssistantNormalizationState()
        committed.append(row)
        var logical = committed
        var pending = ""
        for delta in deltas {
            let expected = Original.normalizedAssistantDeltaForAppend(existingText: row + pending, delta: delta)
            let actual = logical.normalizedDelta(delta, row: row, pending: pending)
            XCTAssertEqual(Array(actual.utf8), Array(expected.utf8), "\(row.debugDescription) + \(deltas)")
            logical.append(actual)
            pending += actual
        }
        let flushed = committed.normalizedDelta(pending, row: row)
        let expected = Original.normalizedAssistantDeltaForAppend(existingText: row, delta: pending)
        XCTAssertEqual(Array(flushed.utf8), Array(expected.utf8), "flush \(deltas)")
        return (pending, flushed)
    }

    #if DEBUG
        func testScannerVisitsOnlyNewASCIIInput() {
            for workload in Fixtures.Workload.allCases {
                for count in Fixtures.Workload.sizes {
                    let scanned = OSAllocatedUnfairLock(initialState: 0)
                    var state = CodexAssistantNormalizationState()
                    var text = ""
                    CodexAssistantNormalizationState.recordScan.withValue({ bytes in
                        scanned.withLock { $0 += bytes }
                    }) {
                        for delta in workload.deltas(count: count) {
                            let normalized = state.normalizedDelta(delta, row: text)
                            state.append(normalized)
                            text += normalized
                        }
                    }
                    let breaks = workload.expectedNewlines(count: count)
                    XCTAssertEqual(text.utf8.count(where: { $0 == 10 }), breaks)
                    XCTAssertEqual(scanned.withLock { $0 }, 64 * count + breaks)
                }
            }
        }
    #endif
}

/// Fixed outputs are independent of the reference. Compare the returned delta, not the full row.
enum CodexAssistantNormalizationFixtures {
    static let examples: [(existingText: String, delta: String, expected: String)] = [
        ("", "Next", "Next"),
        ("done.", "", ""),
        ("done.", "Next", "\nNext"),
        ("done.", "Next word!", "\nNext word!"),
        ("done.", "Next!", "Next!"),
        ("done.", "Next2", "Next2"),
        ("done.", " Next", " Next"),
        ("done.", "\nNext", "\nNext"),
        ("done.", "next", "next"),
        ("done.", "- Next", "- Next"),
        ("done.", "1. Next", "1. Next"),
        ("done.", "## Heading", "## Heading"),
        ("done.", "Next\n- item", "\nNext\n- item"),
        ("done.", "E\u{301}lan", "\nE\u{301}lan"),
        ("done.", "API word", "API word"),
        ("done.", "I'm ready", "\nI'm ready"),
        ("done.", "It’s ready", "\nIt’s ready"),
        ("done.", "Next\r\nline", "\nNext\r\nline"),
        ("done!", "Next", "Next"),
        ("done. ", "Next", "Next"),
        ("D.", "Next", "Next"),
        ("1.", "Next", "Next"),
        (".", "Next", "Next"),
        ("cafe\u{301}.", "Élan", "\nÉlan"),
        ("`done.", "Next", "Next"),
        ("``done.", "Next", "\nNext"),
        ("```done.", "Next", "Next"),
        ("````done.", "Next", "Next"),
        ("`````done.", "Next", "Next"),
        ("``````done.", "Next", "\nNext"),
        ("```````done.", "Next", "Next"),
        ("`code` done.", "Next", "\nNext"),
        ("```code``` done.", "Next", "\nNext"),
        ("```a`b``` done.", "Next", "Next")
    ]

    /// Enqueue against committed + pending, then normalize the combined pending text against committed.
    static let bursts: [(committed: String, deltas: [String], pending: String, flushedDelta: String)] = [
        ("done.", ["T", "he"], "The", "\nThe"),
        ("done.", ["The", " rest"], "\nThe rest", "\nThe rest"),
        ("done.", ["A", "PI"], "API", "API"),
        ("`", ["`", "`done.", "Next"], "``done.Next", "``done.Next"),
        ("``", ["`", "```done.", "Next"], "````done.\nNext", "````done.\nNext")
    ]

    /// Compare each append to the frozen Foundation behavior, including splits within a grapheme.
    static let unicodeStreams = [
        ["``", "`", "\u{301}", "done.", "Next"],
        ["`", "\u{1FEF}", "`done.", "Next"],
        ["\u{0600}", "`", "done.", "Next"],
        ["cafe", "\u{301}", ".", "Élan"],
        ["done.", "\u{301}", "Next"],
        ["\r", "\n", "🇺", "🇸", "👨", "\u{200D}", "💻", "done.", "Next"]
    ]

    /// Fixed 64-byte ASCII inputs for linear-scan assertions. Expected LF counts exclude input bytes.
    enum Workload: CaseIterable {
        case ordinary
        case sentenceHeavy

        static let sizes = [1000, 2000]

        func deltas(count: Int) -> [String] {
            let delta = switch self {
            case .ordinary: String(repeating: "word ", count: 12) + "word"
            case .sentenceHeavy: "Word " + String(repeating: "word ", count: 11) + "end."
            }
            return Array(repeating: delta, count: count)
        }

        func expectedNewlines(count: Int) -> Int {
            switch self {
            case .ordinary: 0
            case .sentenceHeavy: max(0, count - 1)
            }
        }
    }
}

/// Reference implementation matching the pre-incremental CodexProviderHelpers normalization. Keep independent of production normalization.
enum FrozenCodexAssistantNormalization {
    static func normalizedAssistantDeltaForAppend(existingText: String, delta: String) -> String {
        guard shouldInsertAssistantSentenceBreak(existingText: existingText, delta: delta) else {
            return delta
        }
        return "\n" + delta
    }

    private static func shouldInsertAssistantSentenceBreak(existingText: String, delta: String) -> Bool {
        guard !existingText.isEmpty, !delta.isEmpty else { return false }
        guard !isInsideFencedCodeBlock(existingText) else { return false }
        guard !isInsideInlineCodeSpan(existingText) else { return false }
        guard let lastCharacter = existingText.last, lastCharacter == "." else { return false }
        guard let previousCharacter = existingText.dropLast().last, previousCharacter.isLowercase else { return false }
        return startsWithSentenceLikeWord(delta)
    }

    private static func startsWithSentenceLikeWord(_ text: String) -> Bool {
        guard let firstCharacter = text.first, !firstCharacter.isWhitespace, firstCharacter.isUppercase else {
            return false
        }
        var sawLowercase = false
        var sawLetter = false
        for character in text {
            if character.isLetter {
                sawLetter = true
                if character.isLowercase {
                    sawLowercase = true
                }
                continue
            }
            if character == "'" || character == "’" {
                continue
            }
            if character.isWhitespace {
                return sawLetter && sawLowercase
            }
            return false
        }
        return sawLetter && sawLowercase
    }

    private static func isInsideFencedCodeBlock(_ text: String) -> Bool {
        let fenceCount = text.components(separatedBy: "```").count - 1
        return fenceCount.isMultiple(of: 2) == false
    }

    private static func isInsideInlineCodeSpan(_ text: String) -> Bool {
        let backtickCount = text.replacingOccurrences(of: "```", with: "").count(where: { $0 == "`" })
        return backtickCount.isMultiple(of: 2) == false
    }
}
