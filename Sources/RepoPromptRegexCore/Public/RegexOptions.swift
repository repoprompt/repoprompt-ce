import Foundation

/// Compilation flags for ``CompiledRegex``.
public struct RegexCompileOptions: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Treat pattern and subject as UTF-8.
    public static let utf = RegexCompileOptions(rawValue: 1 << 0)
    /// Enable Unicode character properties (`\w`, `\d`, `\s`, `\p{...}`).
    public static let unicodeProperties = RegexCompileOptions(rawValue: 1 << 1)
    /// Perform case-insensitive matching.
    public static let caseInsensitive = RegexCompileOptions(rawValue: 1 << 2)
    /// Allow `^` and `$` to match line boundaries instead of only start/end of subject.
    public static let multiline = RegexCompileOptions(rawValue: 1 << 3)
    /// Allow `.` to match newline characters.
    public static let dotMatchesNewline = RegexCompileOptions(rawValue: 1 << 4)

    /// Standard UTF-8 + Unicode property matching defaults.
    public static let `default`: RegexCompileOptions = [.utf, .unicodeProperties]

    var pcre2Options: PCRE2CompileOptions {
        var result: PCRE2CompileOptions = []
        if contains(.utf) {
            result.insert(.utf)
        }
        if contains(.unicodeProperties) {
            result.insert(.unicodeProperties)
        }
        if contains(.caseInsensitive) {
            result.insert(.caseless)
        }
        if contains(.multiline) {
            result.insert(.multiline)
        }
        if contains(.dotMatchesNewline) {
            result.insert(.dotMatchesNewline)
        }
        return result
    }
}

/// Resource bounds for PCRE2 matching. Depth and heap limits apply to interpreted matching.
/// Select ``RegexJITMode/disabled`` when those limits must apply to every match.
public struct RegexMatchLimits: Equatable, Hashable, Sendable {
    public let matchLimit: UInt32?
    public let depthLimit: UInt32?
    public let heapLimitKiB: UInt32?

    public init(
        matchLimit: UInt32? = nil,
        depthLimit: UInt32? = nil,
        heapLimitKiB: UInt32? = nil
    ) {
        self.matchLimit = matchLimit
        self.depthLimit = depthLimit
        self.heapLimitKiB = heapLimitKiB
    }

    var pcre2Limits: PCRE2MatchLimits {
        PCRE2MatchLimits(
            matchLimit: matchLimit,
            depthLimit: depthLimit,
            heapLimitKiB: heapLimitKiB
        )
    }
}

/// Requested PCRE2 JIT compilation policy for ``CompiledRegex``.
public enum RegexJITMode: Equatable, Hashable, Sendable {
    case disabled
    case auto
    case required

    var pcre2Mode: PCRE2JITMode {
        switch self {
        case .disabled: .disabled
        case .auto: .auto
        case .required: .required
        }
    }
}

/// Observed PCRE2 JIT compilation status of a ``CompiledRegex`` instance.
public enum RegexJITStatus: Equatable, Hashable, Sendable {
    case disabled
    case unavailable(reason: String)
    case compiled(sizeBytes: Int)
    case fallback(errorCode: Int32, message: String)

    /// `true` when PCRE2 compiled native JIT code for this pattern.
    public var isCompiled: Bool {
        if case .compiled = self {
            return true
        }
        return false
    }

    init(_ status: PCRE2JITStatus) {
        switch status {
        case .disabled:
            self = .disabled
        case let .unavailable(reason):
            self = .unavailable(reason: reason)
        case let .compiled(sizeBytes):
            self = .compiled(sizeBytes: sizeBytes)
        case let .fallback(errorCode, message):
            self = .fallback(errorCode: errorCode, message: message)
        }
    }
}
