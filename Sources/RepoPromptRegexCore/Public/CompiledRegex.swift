import Foundation

/// A reusable, single-consumer match session created by ``CompiledRegex/withMatchSession(matchLimits:_:)``.
///
/// Reusing a session across multiple subjects avoids per-match PCRE2 match-data allocation churn.
/// A session owns mutable match buffers and is intentionally not `Sendable`; confine each session
/// to one sequential execution context.
/// Offsets range from zero through the subject's UTF-8 byte count. In UTF mode,
/// they must also lie on a Unicode scalar boundary.
public final class RegexMatchSession {
    private let inner: PCRE2Regex.MatchSession

    init(inner: PCRE2Regex.MatchSession) {
        self.inner = inner
    }

    /// Returns `true` if the pattern matches `subject` starting at UTF-8 byte `startOffset`.
    public func containsMatch(in subject: String, startOffset: Int = 0) throws -> Bool {
        do {
            return try inner.containsMatch(in: subject, startOffset: startOffset)
        } catch let error as PCRE2Error {
            throw RegexError.map(error)
        }
    }

    /// Returns the first match in `subject` starting at UTF-8 byte `startOffset`, or `nil`.
    public func firstMatch(in subject: String, startOffset: Int = 0) throws -> RegexMatchResult? {
        do {
            return try inner.firstMatch(in: subject, startOffset: startOffset).map(RegexMatchResult.init)
        } catch let error as PCRE2Error {
            throw RegexError.map(error)
        }
    }
}

/// Thread-safe compiled PCRE2 regular expression with optional JIT acceleration and match limits.
///
/// ``CompiledRegex`` layers a small, stable `public` facade over `RepoPromptRegexCore`'s
/// PCRE2 engine without exposing `CSwiftPCRE2` C symbols or internal match buffers.
public final class CompiledRegex: Sendable {
    /// `true` when the embedded PCRE2 runtime was built with JIT support.
    public static var isJITSupported: Bool {
        PCRE2BuildConfiguration.isJITSupported
    }

    /// Returns a PCRE2 pattern that matches `literal` verbatim (including embedded `\E` sequences).
    public static func escapedLiteralPattern(for literal: String) -> String {
        PCRE2Literal.escapedPattern(for: literal)
    }

    /// Original pattern string passed to ``init(_:options:jit:)``.
    public let pattern: String
    /// Compilation options applied to this pattern.
    public let compileOptions: RegexCompileOptions
    /// Effective JIT compilation status of this pattern.
    public let jitStatus: RegexJITStatus

    private let inner: PCRE2Regex

    /// Compiles `pattern` with the specified options and JIT policy.
    public init(
        _ pattern: String,
        options: RegexCompileOptions = .default,
        jit: RegexJITMode = .auto
    ) throws {
        do {
            let compiled = try PCRE2Regex(
                pattern,
                options: options.pcre2Options,
                jit: jit.pcre2Mode
            )
            self.pattern = compiled.pattern
            compileOptions = options
            jitStatus = RegexJITStatus(compiled.jitStatus)
            inner = compiled
        } catch let error as PCRE2Error {
            throw RegexError.map(error)
        }
    }

    /// Compiles a pattern matching `text` literally.
    public static func literal(
        _ text: String,
        caseInsensitive: Bool = false,
        jit: RegexJITMode = .auto
    ) throws -> CompiledRegex {
        var options: RegexCompileOptions = .default
        if caseInsensitive {
            options.insert(.caseInsensitive)
        }
        return try CompiledRegex(escapedLiteralPattern(for: text), options: options, jit: jit)
    }

    /// Returns `true` when the pattern matches anywhere in `subject`.
    public func containsMatch(
        in subject: String,
        matchLimits: RegexMatchLimits? = nil
    ) throws -> Bool {
        try withMatchSession(matchLimits: matchLimits) { session in
            try session.containsMatch(in: subject)
        }
    }

    /// Returns the first match in `subject`, or `nil` when no match exists.
    public func firstMatch(
        in subject: String,
        matchLimits: RegexMatchLimits? = nil
    ) throws -> RegexMatchResult? {
        do {
            return try inner.firstMatch(
                in: subject,
                matchLimits: matchLimits?.pcre2Limits
            ).map(RegexMatchResult.init)
        } catch let error as PCRE2Error {
            throw RegexError.map(error)
        }
    }

    /// Returns all non-overlapping matches in `subject`, optionally capped at `limit`.
    public func allMatches(
        in subject: String,
        limit: Int? = nil,
        matchLimits: RegexMatchLimits? = nil
    ) throws -> [RegexMatchResult] {
        var matches: [RegexMatchResult] = []
        try enumerateMatches(in: subject, limit: limit, matchLimits: matchLimits) { match in
            matches.append(match)
            return true
        }
        return matches
    }

    /// Enumerates non-overlapping matches in `subject`; return `false` from `body` to stop early.
    public func enumerateMatches(
        in subject: String,
        limit: Int? = nil,
        matchLimits: RegexMatchLimits? = nil,
        _ body: (RegexMatchResult) throws -> Bool
    ) throws {
        do {
            try inner.enumerateMatches(
                in: subject,
                limit: limit,
                matchLimits: matchLimits?.pcre2Limits
            ) { match in
                try body(RegexMatchResult(match))
            }
        } catch let error as PCRE2Error {
            throw RegexError.map(error)
        }
    }

    /// Executes `body` with a reusable single-consumer ``RegexMatchSession``.
    public func withMatchSession<R>(
        matchLimits: RegexMatchLimits? = nil,
        _ body: (RegexMatchSession) throws -> R
    ) throws -> R {
        do {
            return try inner.withMatchSession(matchLimits: matchLimits?.pcre2Limits) { session in
                try body(RegexMatchSession(inner: session))
            }
        } catch let error as PCRE2Error {
            throw RegexError.map(error)
        }
    }
}
