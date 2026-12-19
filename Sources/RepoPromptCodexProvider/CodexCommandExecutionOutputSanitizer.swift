import Foundation

package enum CommandExecutionOutputSanitizer {
    private static let escapeChar = "\u{001B}"
    private static let csiRegex = try! NSRegularExpression(
        pattern: #"(?:\x1B\[|\x9B)[0-?]*[ -/]*[@-~]"#,
        options: []
    )
    private static let oscRegex = try! NSRegularExpression(
        pattern: #"\x1B\][\s\S]*?(?:\x07|\x1B\\)"#,
        options: []
    )
    private static let dcsRegex = try! NSRegularExpression(
        pattern: #"\x1B[P^_X][\s\S]*?\x1B\\"#,
        options: []
    )
    private static let singleEscapeRegex = try! NSRegularExpression(
        pattern: #"\x1B[@-Z\\-_]"#,
        options: []
    )

    package static func sanitize(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        guard requiresSanitization(raw) else { return raw }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        text = stripEscapeSequences(text)
        text = applyBackspaces(text)
        text = applyCarriageReturnOverwrite(text)
        text = stripUnwantedControlScalars(text)
        return text
    }

    private static func stripEscapeSequences(_ input: String) -> String {
        guard input.contains(escapeChar) || input.contains("\u{009B}") else { return input }
        let fullRange = NSRange(input.startIndex ..< input.endIndex, in: input)
        var output = csiRegex.stringByReplacingMatches(in: input, options: [], range: fullRange, withTemplate: "")
        let rangeAfterCSI = NSRange(output.startIndex ..< output.endIndex, in: output)
        output = oscRegex.stringByReplacingMatches(in: output, options: [], range: rangeAfterCSI, withTemplate: "")
        let rangeAfterOSC = NSRange(output.startIndex ..< output.endIndex, in: output)
        output = dcsRegex.stringByReplacingMatches(in: output, options: [], range: rangeAfterOSC, withTemplate: "")
        let rangeAfterDCS = NSRange(output.startIndex ..< output.endIndex, in: output)
        output = singleEscapeRegex.stringByReplacingMatches(in: output, options: [], range: rangeAfterDCS, withTemplate: "")
        return output
    }

    private static func requiresSanitization(_ input: String) -> Bool {
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x1B, 0x9B, 0x08, 0x0D:
                return true
            case 0x00 ... 0x1F where scalar.value != 0x09 && scalar.value != 0x0A:
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func applyBackspaces(_ input: String) -> String {
        guard input.contains("\u{0008}") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            if scalar.value == 0x08 {
                if !output.isEmpty {
                    output.removeLast()
                }
                continue
            }
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    private static func applyCarriageReturnOverwrite(_ input: String) -> String {
        guard input.contains("\r") else { return input }
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false)
        let rewritten = lines.map { line -> String in
            guard let segment = line.split(separator: "\r", omittingEmptySubsequences: false).last else { return "" }
            return String(segment)
        }
        return rewritten.joined(separator: "\n")
    }

    private static func stripUnwantedControlScalars(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x09, 0x0A:
                output.unicodeScalars.append(scalar)
            case 0x20 ... 0x10FFFF:
                output.unicodeScalars.append(scalar)
            default:
                continue
            }
        }
        return output
    }
}
