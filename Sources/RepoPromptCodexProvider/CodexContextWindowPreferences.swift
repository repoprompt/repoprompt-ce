import Foundation

package enum CodexContextWindowPreferences {
    package enum Selection: String, CaseIterable {
        case codexDefault = "default"
        case tokens300K = "300000"
        case tokens400K = "400000"
        case tokens500K = "500000"
        case tokens600K = "600000"
        case tokens700K = "700000"
        case tokens800K = "800000"
        case tokens900K = "900000"
        case tokens1M = "1000000"

        package var tokens: Int? {
            Int(rawValue)
        }

        package var label: String {
            tokens == nil ? compactLabel : "\(compactLabel) tokens"
        }

        package var compactLabel: String {
            guard let tokens else { return "Codex default" }
            return tokens == 1_000_000 ? "1M" : "\(tokens / 1000)K"
        }
    }

    package static let key = "codexContextWindowSelection"

    package static func selection(defaults: UserDefaults = .standard) -> Selection {
        selection(raw: defaults.string(forKey: key))
    }

    package static func selection(raw: String?) -> Selection {
        if raw == "750000" { return .tokens800K }
        return raw.flatMap(Selection.init(rawValue:)) ?? .codexDefault
    }

    package static func setSelection(_ selection: Selection, defaults: UserDefaults = .standard) {
        if selection == .codexDefault {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(selection.rawValue, forKey: key)
        }
    }

    package static func cliArguments(_ selection: Selection) -> [String] {
        overrides(selection).sorted { $0.key < $1.key }.flatMap { ["-c", "\($0.key)=\($0.value)"] }
    }

    package static func overrides(_ selection: Selection) -> [String: Int] {
        guard let tokens = selection.tokens else { return [:] }
        return ["model_context_window": tokens, "model_auto_compact_token_limit": tokens * 9 / 10]
    }
}
