import Foundation

/// A single regex match with UTF-8 byte ranges for the full match and capture groups.
public struct RegexMatchResult: Equatable, Hashable, Sendable {
    /// UTF-8 byte range of the full match within the subject string.
    public let byteRange: Range<Int>
    /// UTF-8 byte ranges for capture groups, where index `0` is the full match and `nil` denotes an unmatched optional group.
    public let captureByteRanges: [Range<Int>?]

    public init(byteRange: Range<Int>, captureByteRanges: [Range<Int>?]) {
        self.byteRange = byteRange
        self.captureByteRanges = captureByteRanges
    }

    init(_ match: PCRE2Match) {
        byteRange = match.byteRange
        captureByteRanges = match.captureByteRanges
    }

    /// Extracts the matched substring from `subject` using ``byteRange``.
    public func matchedText(in subject: String) -> String? {
        Self.substring(forUTF8ByteRange: byteRange, in: subject)
    }

    /// Extracts the substring for capture group `index` (`0` = full match) from `subject`.
    public func captureText(at index: Int, in subject: String) -> String? {
        guard captureByteRanges.indices.contains(index),
              let range = captureByteRanges[index]
        else {
            return nil
        }
        return Self.substring(forUTF8ByteRange: range, in: subject)
    }

    private static func substring(forUTF8ByteRange range: Range<Int>, in subject: String) -> String? {
        let utf8 = subject.utf8
        guard range.lowerBound >= 0, range.upperBound <= utf8.count else {
            return nil
        }
        let start = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
        let end = utf8.index(utf8.startIndex, offsetBy: range.upperBound)
        return String(utf8[start ..< end])
    }
}

/// Resource limit exceeded during regex matching.
public enum RegexLimitKind: Equatable, Hashable, Sendable {
    case match
    case depth
    case heap
    case jitStack

    init(_ kind: PCRE2LimitKind) {
        switch kind {
        case .match: self = .match
        case .depth: self = .depth
        case .heap: self = .heap
        case .jitStack: self = .jitStack
        }
    }
}

/// Errors thrown by ``CompiledRegex`` and ``RegexMatchSession``.
public enum RegexError: Error, Equatable, Sendable, LocalizedError {
    case compile(pattern: String, offset: Int, code: Int32, message: String)
    case match(code: Int32, message: String)
    case matchLimitExceeded(kind: RegexLimitKind, code: Int32, message: String)
    case jitRequiredButUnavailable(String)
    case internalError(String)

    public var errorDescription: String? {
        switch self {
        case let .compile(pattern, offset, code, message):
            "Regex compile error at byte offset \(offset) for pattern \(String(reflecting: pattern)) (\(code)): \(message)"
        case let .match(code, message):
            "Regex match error (\(code)): \(message)"
        case let .matchLimitExceeded(kind, code, message):
            "Regex match limit exceeded (\(kind), \(code)): \(message)"
        case let .jitRequiredButUnavailable(message):
            "Regex JIT required but unavailable: \(message)"
        case let .internalError(message):
            "Regex runtime internal error: \(message)"
        }
    }

    static func map(_ error: PCRE2Error) -> RegexError {
        switch error {
        case let .compile(pattern, offset, code, message):
            .compile(pattern: pattern, offset: offset, code: code, message: message)
        case let .match(code, message):
            .match(code: code, message: message)
        case let .matchLimitExceeded(kind, code, message):
            .matchLimitExceeded(kind: RegexLimitKind(kind), code: code, message: message)
        case let .jitRequiredButUnavailable(message):
            .jitRequiredButUnavailable(message)
        case let .internalInvariant(message):
            .internalError(message)
        }
    }
}
