import Foundation
import RepoPromptAgentProviderContracts

/// The selectable models in a native Claude Code initialize response. The host owns
/// catalog policy, including which models already ship and how to display them.
package struct ClaudeNativeModelList {
    package struct Model {
        package let id: String
        package let displayName: String?
        package let description: String?
        package let efforts: Set<ClaudeCodeEffortLevel>
    }

    package let models: [Model]
    package let aliases: [String: String]
    package let storageJSON: String

    package init?(modelsJSON: String) {
        guard let rows = (try? JSONSerialization.jsonObject(with: Data(modelsJSON.utf8))) as? [Any] else { return nil }
        var order: [String] = []
        var choices: [String: (model: Model, priority: Int)] = [:]
        var disabled: Set<String> = []
        var resolutions: [String: String] = [:]
        var sanitized: [[String: Any]] = []
        for case let row as [String: Any] in rows {
            guard let value = Self.normalized(row["value"]) else { continue }
            let direct = Self.isConcreteID(value)
            guard let id = direct ? value : Self.normalized(row["resolvedModel"]).map(Self.strippingLongContext),
                  Self.isConcreteID(id)
            else { continue }

            // Retain only model metadata. Never persist arbitrary fields from the CLI.
            var record: [String: Any] = ["value": value]
            if !direct { record["resolvedModel"] = id }
            if row["disabled"] as? Bool == true {
                if direct {
                    disabled.insert(id)
                    record["disabled"] = true
                    sanitized.append(record)
                }
                continue
            }
            if !direct { resolutions[value] = id }
            let levels = row["supportedEffortLevels"] as? [Any]
            let supportsEffort = row["supportsEffort"] as? Bool
            let efforts = Set((levels ?? []).compactMap { ClaudeCodeEffortLevel.parse($0 as? String) })
            let model = Model(
                id: id,
                displayName: direct ? row["displayName"] as? String : nil,
                description: row["description"] as? String,
                efforts: supportsEffort == false ? [] : efforts
            )
            record["displayName"] = model.displayName
            record["description"] = model.description
            record["supportsEffort"] = supportsEffort
            if levels != nil { record["supportedEffortLevels"] = model.efforts.map(\.rawValue).sorted() }
            sanitized.append(record)

            // Direct entries own their capabilities even when "default" came first.
            let priority = (direct ? 2 : 0) + (levels != nil || supportsEffort == false ? 1 : 0)
            if let current = choices[id] {
                guard current.priority < priority else { continue }
            } else {
                order.append(id)
            }
            choices[id] = (model, priority)
        }
        models = order.compactMap { disabled.contains($0) ? nil : choices[$0]?.model }
        guard !models.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: sanitized, options: .sortedKeys)
        else { return nil }
        aliases = resolutions.filter { !disabled.contains($0.value) }
        storageJSON = String(decoding: data, as: UTF8.self)
    }

    /// The context suffix is a modifier, not a model version. Colons encode effort in the host.
    package static func isConcreteID(_ id: String) -> Bool {
        let base = strippingLongContext(id)
        return base.contains(where: \.isNumber)
            && base.range(of: #"^claude-[a-z0-9]+(?:[.-][a-z0-9]+)*$"#, options: .regularExpression) != nil
    }

    package static func strippingLongContext(_ id: String) -> String {
        id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id
    }

    private static func normalized(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.lowercased()
    }
}
