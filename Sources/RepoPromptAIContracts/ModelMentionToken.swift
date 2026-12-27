import Foundation

/// A possible provider-qualified mention in the user's draft. Membership in a
/// live catalog is a separate decision. Escaped colons always denote file paths.
package struct ModelMentionToken {
    package let id: String
    package let range: Range<String.Index>

    private static let trailing = CharacterSet(charactersIn: ").,;:!?}")
    private static let reserved = CharacterSet(charactersIn: "\\<>|`@\"").union(.controlCharacters).union(.whitespacesAndNewlines)

    package static func isRepresentable(_ value: String) -> Bool {
        guard let colon = value.firstIndex(of: ":"), colon != value.startIndex,
              value.index(after: colon) < value.endIndex, value.rangeOfCharacter(from: reserved) == nil,
              let last = value.unicodeScalars.last, !trailing.contains(last)
        else { return false }
        var open = 0
        for character in value {
            if character == "[" { open += 1 }
            if character == "]" { open -= 1 }
            if open < 0 { return false }
        }
        return open == 0
    }

    package static func candidates(in text: String) -> [Self] {
        guard text.contains("@"), text.contains(":") else { return [] }
        var tokens: [Self] = []
        var i = text.startIndex
        while i < text.endIndex {
            let start = i
            let character = text[i]
            text.formIndex(after: &i)
            guard character == "@", start == text.startIndex || text[text.index(before: start)].isWhitespace else { continue }
            let body = i
            var end = i
            var depth = 0
            while i < text.endIndex, !text[i].isWhitespace {
                let next = text[i]
                text.formIndex(after: &i)
                if next == "[" { depth += 1 }
                if next == "]" {
                    if depth == 0 { continue }
                    depth -= 1
                }
                if !next.unicodeScalars.allSatisfy(trailing.contains) { end = i }
            }
            let id = String(text[body ..< end])
            if Self.isRepresentable(id) {
                tokens.append(Self(id: id, range: start ..< end))
            }
        }
        return tokens
    }
}
