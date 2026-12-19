import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

package extension AgentSessionLinkPendingInteractionInspection {
    static let instructionWaitNote =
        "This session is waiting for its next instruction, not asking a question. If your user's instruction calls for it, use `steer` to direct this managed session."

    /// The exact redacted object measured for the hard cap and, if it fits, emitted on the wire.
    func projectedObject() -> [String: Value]? {
        guard let interaction else { return nil }
        if manualOnlyReason == .tooLarge {
            return [
                "interaction_id": .string(interaction.id.uuidString),
                "kind": .string(interaction.kind.rawValue),
                "respondable": .bool(false),
                "manual_only_reason": .string(AgentSessionLinkInteractionManualOnlyReason.tooLarge.rawValue)
            ]
        }
        var object = interaction.asObject()
        object["interaction_id"] = .string(interaction.id.uuidString)
        object["respondable"] = .bool(manualOnlyReason == nil)
        object["manual_only_reason"] = manualOnlyReason.map { .string($0.rawValue) } ?? .null
        if manualOnlyReason != nil {
            object["options"] = .array([])
            if case let .array(fields)? = object["fields"] {
                object["fields"] = .array(fields.map { field in
                    guard case var .object(value) = field else { return field }
                    value["options"] = .array([])
                    return .object(value)
                })
            }
        }
        if manualOnlyReason == .instructionPrompt {
            object["note"] = .string(Self.instructionWaitNote)
        }
        return object
    }

    var exceedsPromptLimit: Bool {
        if manualOnlyReason == .tooLarge { return true }
        guard let object = projectedObject() else { return false }
        guard let bytes = try? JSONEncoder().encode(Value.object(object)).count else { return true }
        return bytes > Self.promptMaxBytes
    }
}
