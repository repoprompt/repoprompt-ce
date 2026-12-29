import Foundation

/// Demote-only heuristic: a command that matches is never approvable from a notification. It can only
/// remove Approve, never add it, so false positives cost one click and false negatives still pass
/// through every other gate.
package enum AgentNotificationCommandRiskClassifier {
    private static let chainingTokens = [";", "&&", "||", "|", "`", "$(", ">", "<", "&", "\\"]

    private static let riskyPatterns: [NSRegularExpression] = [
        #"\b(sudo|su|doas)\b"#,
        #"\b(rm|rmdir|unlink|shred|srm|trash)\b"#,
        #"\bgit\s+push\b.*(\s-f\b|--force|--mirror|--delete|\s-d\b|\s\+)"#,
        #"\bgit\s+reset\b.*--hard"#,
        #"\bgit\s+clean\b"#,
        #"\bgit\s+(checkout|restore)\b.*(\s--\s|\s\.$|--staged|--worktree)"#,
        #"\bgit\s+branch\b.*\s-(D|d)\b"#,
        #"\bgit\s+stash\s+(drop|clear)\b"#,
        #"\bgit\s+(filter-branch|filter-repo|update-ref|reflog\s+expire|gc\b.*--prune)"#,
        #"\b(dd|mkfs(\.\w+)?|diskutil|fdisk|newfs\w*|asr)\b"#,
        #"\b(chmod|chown|chgrp|chflags)\b"#,
        #"\b(eval|exec|xargs|source)\b"#,
        #"\b(sh|bash|zsh|fish|dash|ksh|python\d*(\.\d+)?|node|ruby|perl|php|osascript)\s+-\w*[ce]\b"#,
        #"\b(curl|wget)\b.*\s-(o|O)\b"#,
        #"\b(launchctl|security|defaults|csrutil|nvram|spctl|systemsetup|pmset|crontab|tccutil)\b"#,
        #"\b(kill|killall|pkill|shutdown|reboot|halt)\b"#,
        #"\bfind\b.*\s-(delete|exec|execdir|ok)\b"#,
        #"\b(npm|pnpm|yarn|cargo|gem|twine|pod)\s+(publish|yank|unpublish|owner)\b"#,
        #"\bgh\s+\S+\s+(delete|merge|close)\b"#,
        #"\bdocker\s+(system\s+prune|rm|rmi|volume\s+rm)\b"#,
        #"\bmv\b.*\s/(\s|$)"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    package static func isHighRisk(_ command: String) -> Bool {
        if chainingTokens.contains(where: { command.contains($0) }) {
            return true
        }
        let range = NSRange(command.startIndex ..< command.endIndex, in: command)
        return riskyPatterns.contains { $0.firstMatch(in: command, options: [], range: range) != nil }
    }

    /// Single line, non-blank, no control characters, not padded, and within `maximumLength`.
    package static func isDisplayableVerbatim(_ text: String, maximumLength: Int) -> Bool {
        guard !text.isEmpty, text.count <= maximumLength else { return false }
        guard text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
