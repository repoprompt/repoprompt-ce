import Foundation

/// Existing Codex configuration entry identity, captured before the broken-server cache await.
// Keep the checked package-boundary contract explicit for this shared identity value.
// swiftformat:disable:next redundantSendable
package struct CodexExecServerEntry: Equatable, Sendable {
    package let rawName: String
    package let normalizedName: String
    package let cliPathComponent: String

    private static let tomlBareKeyCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
    )

    package init(rawName: String, normalizedName: String, cliPathComponent: String) {
        self.rawName = rawName
        self.normalizedName = normalizedName
        self.cliPathComponent = cliPathComponent
    }

    package static func cliPathComponent(forNormalizedServerName name: String) -> String {
        guard !name.isEmpty else { return "\"\"" }
        if name.unicodeScalars.allSatisfy({ tomlBareKeyCharacters.contains($0) }) {
            return name
        }

        var escaped = ""
        escaped.reserveCapacity(name.count)
        for scalar in name.unicodeScalars {
            let character = Character(scalar)
            switch character {
            case "\"":
                escaped.append("\\\"")
            case "\\":
                escaped.append("\\\\")
            case "\n":
                escaped.append("\\n")
            case "\r":
                escaped.append("\\r")
            case "\t":
                escaped.append("\\t")
            default:
                if scalar.value < 32 || scalar.value == 127 {
                    escaped.append(String(format: "\\u%04X", scalar.value))
                } else {
                    escaped.append(character)
                }
            }
        }

        return "\"\(escaped)\""
    }
}
