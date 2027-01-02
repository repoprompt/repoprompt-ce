import Foundation

package enum RepoPromptRegexRuntime {
    package static var pcre2JITMode: PCRE2JITMode {
        // getenv, not ProcessInfo: this is read per file, and ProcessInfo copies the whole environment.
        pcre2JITMode(from: getenv("REPOPROMPT_PCRE2_JIT").map { String(cString: $0) })
    }

    package static func pcre2JITMode(from rawValue: String?) -> PCRE2JITMode {
        let normalized = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch normalized {
        case "0", "false", "off", "no", "disable", "disabled":
            return .disabled
        case "require", "required":
            return .required
        default:
            return .auto
        }
    }
}
