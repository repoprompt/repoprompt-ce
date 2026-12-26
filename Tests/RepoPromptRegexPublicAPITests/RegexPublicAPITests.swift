import Foundation
import RepoPromptRegexCore
import XCTest

/// External-consumer verification suite for the `RepoPromptRegex` library product.
///
/// Deliberately imports `RepoPromptRegexCore` without `@testable` and uses only the
/// `public` facade (`RegexToolkit`, `CompiledRegex`, `RegexMatchResult`, `RegexMatchSession`,
/// `RegexCompileOptions`, `RegexMatchLimits`, `RegexJITMode`, `RegexJITStatus`, `RegexError`).
final class RegexPublicAPITests: XCTestCase {
    func testPatternValidationIsAvailableToLibraryConsumers() {
        XCTAssertTrue(RegexToolkit.isValidPattern(#"^item-(\d+)$"#))
        XCTAssertFalse(RegexToolkit.isValidPattern("("))
    }

    func testCompileMatchUnicodeCapturesAndTextExtraction() throws {
        let regex = try CompiledRegex(#"^(é)(.)(?:-(opt))?$"#, jit: .disabled)
        XCTAssertEqual(regex.pattern, #"^(é)(.)(?:-(opt))?$"#)
        XCTAssertEqual(regex.compileOptions, .default)
        XCTAssertEqual(regex.jitStatus, .disabled)

        let subject = "é🙂"
        let match = try XCTUnwrap(regex.firstMatch(in: subject))
        XCTAssertEqual(match.byteRange, 0 ..< 6)
        XCTAssertEqual(match.captureByteRanges, [0 ..< 6, 0 ..< 2, 2 ..< 6, nil])
        XCTAssertEqual(match.matchedText(in: subject), "é🙂")
        XCTAssertEqual(match.captureText(at: 1, in: subject), "é")
        XCTAssertEqual(match.captureText(at: 2, in: subject), "🙂")
        XCTAssertNil(match.captureText(at: 3, in: subject))
        XCTAssertNil(match.captureText(at: 99, in: subject))

        XCTAssertTrue(try regex.containsMatch(in: "é🙂-opt"))
        XCTAssertFalse(try regex.containsMatch(in: "é"))
    }

    func testOptionsAllMatchesAndEarlyStopEnumeration() throws {
        let regex = try CompiledRegex(
            #"^item-(\d+)$"#,
            options: [.utf, .unicodeProperties, .caseInsensitive, .multiline],
            jit: .disabled
        )
        let subject = "ITEM-1\nother\nitem-22\nItem-333"

        let all = try regex.allMatches(in: subject)
        XCTAssertEqual(all.compactMap { $0.captureText(at: 1, in: subject) }, ["1", "22", "333"])

        let capped = try regex.allMatches(in: subject, limit: 2)
        XCTAssertEqual(capped.compactMap { $0.captureText(at: 1, in: subject) }, ["1", "22"])

        var visited: [String] = []
        try regex.enumerateMatches(in: subject) { match in
            if let text = match.matchedText(in: subject) {
                visited.append(text)
            }
            return false
        }
        XCTAssertEqual(visited, ["ITEM-1"])
    }

    func testLiteralMatchingEscapesSpecialCharactersAndQuoteTerminators() throws {
        let needle = #"left\E[a-z]+(right)"#
        let literalRegex = try CompiledRegex.literal(needle, caseInsensitive: true, jit: .disabled)

        XCTAssertTrue(try literalRegex.containsMatch(in: #"prefix LEFT\E[a-z]+(RIGHT) suffix"#))
        XCTAssertFalse(try literalRegex.containsMatch(in: #"left\Eabcright"#))
        XCTAssertEqual(CompiledRegex.escapedLiteralPattern(for: ""), "")
    }

    func testMatchSessionSequentialReuse() throws {
        let regex = try CompiledRegex(#"key=(\w+)"#, jit: .disabled)
        try regex.withMatchSession { session in
            XCTAssertTrue(try session.containsMatch(in: "key=alpha"))
            XCTAssertFalse(try session.containsMatch(in: "missing"))
            let subject = "first key=beta"
            let match = try XCTUnwrap(session.firstMatch(in: subject, startOffset: 6))
            XCTAssertEqual(match.captureText(at: 1, in: subject), "beta")
        }
    }

    func testMatchSessionValidatesUTF8Offsets() throws {
        for jit in [RegexJITMode.disabled, .auto] {
            let regex = try CompiledRegex("b", jit: jit)
            let subject = "éb"
            try regex.withMatchSession { session in
                for offset in [-1, 1, subject.utf8.count + 1] {
                    XCTAssertThrowsError(try session.containsMatch(in: subject, startOffset: offset)) { error in
                        guard case RegexError.match = error else {
                            return XCTFail("Expected RegexError.match, got \(error)")
                        }
                    }
                    XCTAssertThrowsError(try session.firstMatch(in: subject, startOffset: offset)) { error in
                        guard case RegexError.match = error else {
                            return XCTFail("Expected RegexError.match, got \(error)")
                        }
                    }
                }
                XCTAssertEqual(try session.firstMatch(in: subject, startOffset: 2)?.byteRange, 2 ..< 3)
                XCTAssertFalse(try session.containsMatch(in: subject, startOffset: subject.utf8.count))
            }
        }

        let byteMode = try CompiledRegex(".", options: [], jit: .auto)
        try byteMode.withMatchSession { session in
            XCTAssertEqual(try session.firstMatch(in: "é", startOffset: 1)?.byteRange, 1 ..< 2)
        }
    }

    func testEnumerationEmitsEachZeroWidthMatchOnce() throws {
        let regex = try CompiledRegex("(?=b)|$", jit: .disabled)
        let matches = try regex.allMatches(in: "éab")
        XCTAssertEqual(matches.map(\.byteRange), [3 ..< 3, 4 ..< 4])
    }

    func testCompileErrorMatchLimitsAndJITModes() throws {
        XCTAssertThrowsError(try CompiledRegex("(unclosed", jit: .disabled)) { error in
            guard case let RegexError.compile(pattern, _, _, message) = error else {
                return XCTFail("Expected RegexError.compile, got \(error)")
            }
            XCTAssertEqual(pattern, "(unclosed")
            XCTAssertFalse(message.isEmpty)
        }

        let backtracking = try CompiledRegex(#"^(a+)+$"#, jit: .disabled)
        let subject = String(repeating: "a", count: 64) + "!"
        XCTAssertThrowsError(
            try backtracking.firstMatch(in: subject, matchLimits: RegexMatchLimits(matchLimit: 1))
        ) { error in
            guard case let RegexError.matchLimitExceeded(kind, _, _) = error else {
                return XCTFail("Expected RegexError.matchLimitExceeded, got \(error)")
            }
            XCTAssertEqual(kind, .match)
        }

        let auto = try CompiledRegex(#"^ok$"#, jit: .auto)
        XCTAssertNotEqual(auto.jitStatus, .disabled)
        if CompiledRegex.isJITSupported {
            let required = try CompiledRegex(#"^ok$"#, jit: .required)
            XCTAssertTrue(required.jitStatus.isCompiled)
            XCTAssertTrue(try required.containsMatch(in: "ok"))
        }
    }
}
