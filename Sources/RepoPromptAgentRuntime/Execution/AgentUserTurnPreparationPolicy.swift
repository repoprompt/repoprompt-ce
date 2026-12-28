import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package struct AgentSlashSkillToken: Equatable {
    package let name: String
    package let tokenRange: NSRange
    package let argumentsRange: NSRange

    package init(name: String, tokenRange: NSRange, argumentsRange: NSRange) {
        self.name = name
        self.tokenRange = tokenRange
        self.argumentsRange = argumentsRange
    }
}

/// Timing policy for waking MCP waiters when a local turn is submitted against an active controlled run.
package enum AgentMCPActiveInstructionDeliverySignalTiming: Equatable {
    /// The instruction can wake MCP waiters as soon as the local optimistic submit is accepted.
    case afterOptimisticSubmit
    /// The runtime has a provider-specific handoff path and wakes MCP waiters after provider send.
    case afterProviderSend
}

/// Pure, actor-independent user-turn preparation, validation, audit, and delivery-signal
/// policies extracted from `AgentModeViewModel`.
package enum AgentUserTurnPreparationPolicy {
    private static let taggedFileTrailingTrimSet = CharacterSet(charactersIn: ").,;:!?]}")
    private static let taggedFileTerminatingScalars = CharacterSet.whitespacesAndNewlines
    private static let slashSkillNameScalars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))

    package static let attachmentPathNoteHeader =
        "Attached files (to share one with the Oracle, pass its path in ask_oracle `attachments`):"

    /// Extract a slash-skill token only when `/` is the first non-whitespace character in the text.
    /// This allows literal slashes deeper in the input (e.g. file paths) without triggering skill expansion.
    package static func extractSlashSkillTokens(from text: String) -> [AgentSlashSkillToken] {
        guard !text.isEmpty else { return [] }
        let fullText = text as NSString
        let length = fullText.length
        guard length > 0 else { return [] }

        var slashIndex = 0
        while slashIndex < length {
            let ch = fullText.character(at: slashIndex)
            if let scalar = UnicodeScalar(ch), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                slashIndex += 1
                continue
            }
            break
        }
        guard slashIndex < length, fullText.character(at: slashIndex) == 47 /* "/" */ else {
            return []
        }

        var cursor = slashIndex + 1
        var hasNameCharacter = false
        var isInvalidToken = false
        while cursor < length {
            let current = fullText.character(at: cursor)
            guard let scalar = UnicodeScalar(current) else {
                isInvalidToken = true
                break
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                break
            }
            if slashSkillNameScalars.contains(scalar) {
                hasNameCharacter = true
                cursor += 1
                continue
            }
            if scalar == ":",
               fullText.substring(with: NSRange(location: slashIndex + 1, length: cursor - slashIndex - 1)).lowercased() == "skill"
            {
                hasNameCharacter = true
                cursor += 1
                continue
            }
            isInvalidToken = true
            break
        }

        guard hasNameCharacter, !isInvalidToken else { return [] }

        let nameRange = NSRange(location: slashIndex + 1, length: cursor - slashIndex - 1)
        let name = fullText.substring(with: nameRange)
        let tokenRange = NSRange(location: slashIndex, length: cursor - slashIndex)
        let argumentsRange = NSRange(location: cursor, length: length - cursor)
        return [AgentSlashSkillToken(name: name, tokenRange: tokenRange, argumentsRange: argumentsRange)]
    }

    package static func renderProviderMessage(
        text: String,
        attachments: [AgentFileAttachment],
        agent: AgentProviderKind
    ) -> String {
        guard !attachments.isEmpty else { return text }
        switch agent {
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .openCode, .cursor, .antigravity:
            return renderAtPathAttachmentMessage(text: text, attachments: attachments)
        case .codexExec, .grokBuild, .devin:
            // These transports deliver pixels natively but no file path, so the agent could not
            // otherwise name the file in ask_oracle `attachments`.
            return renderAttachmentPathNote(text: text, attachments: attachments)
        }
    }

    private static func renderAttachmentPathNote(text: String, attachments: [AgentFileAttachment]) -> String {
        let paths = attachments.compactMap { attachment -> String? in
            guard case let .localFile(path) = attachment.source else { return nil }
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !paths.isEmpty else { return text }
        let note = ([attachmentPathNoteHeader] + paths.map { "- \($0)" }).joined(separator: "\n")
        return text.isEmpty ? note : text + "\n\n" + note
    }

    private static func renderAtPathAttachmentMessage(text: String, attachments: [AgentFileAttachment]) -> String {
        var lines: [String] = []
        for attachment in attachments {
            switch attachment.source {
            case let .localFile(path):
                let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedPath.isEmpty else { continue }
                lines.append("@\(escapePathForAtCommand(trimmedPath))")
            case let .url(url):
                let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedURL.isEmpty else { continue }
                lines.append(trimmedURL)
            }
        }
        guard !lines.isEmpty else { return text }
        if !text.isEmpty {
            lines.append("")
            lines.append(text)
        }
        return lines.joined(separator: "\n")
    }

    package static func escapePathForAtCommand(_ path: String) -> String {
        var escaped = ""
        for character in path {
            switch character {
            case "\\", " ", ":", ",", ";", "!", "?", "(", ")", "[", "]", "{", "}":
                escaped.append("\\")
                escaped.append(character)
            default:
                escaped.append(character)
            }
        }
        return escaped
    }

    package static func extractTaggedPaths(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let scalars = Array(text.unicodeScalars)
        var ordered: [String] = []
        ordered.reserveCapacity(8)
        var seen = Set<String>()
        var index = 0

        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar == "@" else {
                index += 1
                continue
            }
            if index > 0 {
                let previous = scalars[index - 1]
                if !taggedFileTerminatingScalars.contains(previous) {
                    index += 1
                    continue
                }
            }

            var cursor = index + 1
            var tokenScalars: [UnicodeScalar] = []
            var isEscaped = false
            var lastEscapedEnd = 0

            while cursor < scalars.count {
                let current = scalars[cursor]
                if isEscaped {
                    tokenScalars.append(current)
                    lastEscapedEnd = tokenScalars.count
                    isEscaped = false
                    cursor += 1
                    continue
                }
                if current == "\\" {
                    isEscaped = true
                    cursor += 1
                    continue
                }
                if taggedFileTerminatingScalars.contains(current) {
                    break
                }
                tokenScalars.append(current)
                cursor += 1
            }

            while tokenScalars.count > lastEscapedEnd, let last = tokenScalars.last, taggedFileTrailingTrimSet.contains(last) {
                tokenScalars.removeLast()
            }
            let token = String(String.UnicodeScalarView(tokenScalars))
            if !token.isEmpty {
                let lowered = token.lowercased()
                if !lowered.hasPrefix("/"),
                   !lowered.hasPrefix("~"),
                   !lowered.hasPrefix("file://"),
                   seen.insert(token).inserted
                {
                    ordered.append(token)
                }
            }

            index = cursor
        }

        return ordered
    }

    package static func bubbleText(
        trimmedText: String,
        repromptedText: String?,
        activeWorkflowDisplayName: String?,
        attachmentCount: Int,
        taggedFileCount: Int,
        firstSlashArgumentsRange: NSRange?
    ) -> String {
        if !trimmedText.isEmpty {
            // When a slash-skill is active, strip the `/skillname` prefix from the bubble
            // so the user sees only their arguments (the skill pill shows the command name).
            if repromptedText == nil,
               let displayName = activeWorkflowDisplayName,
               displayName.hasPrefix("/"),
               let argsRange = firstSlashArgumentsRange
            {
                let argsText = (trimmedText as NSString)
                    .substring(with: argsRange)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return argsText.isEmpty ? trimmedText : argsText
            }
            return trimmedText
        }
        if attachmentCount > 0 {
            return "Sent \(attachmentCount) attachment\(attachmentCount == 1 ? "" : "s")"
        }
        return "Included \(taggedFileCount) file\(taggedFileCount == 1 ? "" : "s")"
    }

    package static func validateNativeSlashPreconditions(
        commandRawValue: String,
        isUserTurnWrapper: Bool,
        isCompact: Bool,
        isComputerUse: Bool,
        argumentsText: String,
        hasAttachmentsOrTaggedFiles: Bool,
        hasActiveWorkflow: Bool
    ) -> String? {
        if hasActiveWorkflow, isUserTurnWrapper {
            return "/\(commandRawValue) is a Codex native workflow that starts its own provider turn. Clear the selected prompt workflow before using it."
        }
        if hasAttachmentsOrTaggedFiles {
            let suffix = isComputerUse ? " yet" : ""
            return "The /\(commandRawValue) command cannot be used with attachments or tagged files\(suffix)."
        }
        if isCompact, !argumentsText.isEmpty {
            return "/compact does not take arguments."
        }
        return nil
    }

    package static func validateSlashSkillUsage(
        invocationCount: Int,
        hasActiveWorkflow: Bool
    ) -> String? {
        guard invocationCount > 0 else { return nil }
        if invocationCount > 1 {
            return "Only one /skill can be used per message."
        }
        if hasActiveWorkflow {
            return "Use either a selected workflow or a /skill, not both."
        }
        return nil
    }

    package static func mcpActiveInstructionDeliverySignalTiming(
        activeSteeringRoute: AgentSessionInputRouting.ActiveSteeringRoute?,
        selectedAgent: AgentProviderKind
    ) -> AgentMCPActiveInstructionDeliverySignalTiming {
        switch activeSteeringRoute {
        case .claudeNativeInterrupt, .acpPrompt:
            .afterProviderSend
        case nil:
            selectedAgent == .codexExec ? .afterProviderSend : .afterOptimisticSubmit
        }
    }

    package static func makeAutomationTurnAudit(
        turnID: UUID,
        createdAt: Date,
        routerEnabled: Bool,
        autoEffortEnabled: Bool,
        routerAudit: AgentAutomationTurnAudit.Feature?,
        autoEffortAudit: AgentAutomationTurnAudit.Feature?,
        acceptedProviderRaw: String,
        acceptedModelRaw: String,
        acceptedEffortRaw: String?,
        repromptAudit: AgentAutomationTurnAudit.Reprompt?
    ) -> AgentAutomationTurnAudit {
        let defaultRouterAudit = AgentAutomationTurnAudit.Feature(
            configured: routerEnabled,
            eligible: false,
            judgmentRequested: false,
            decision: routerEnabled ? .ineligible : .disabled
        )
        let defaultAutoAudit = AgentAutomationTurnAudit.Feature(
            configured: autoEffortEnabled,
            eligible: false,
            judgmentRequested: false,
            decision: autoEffortEnabled ? .ineligible : .disabled
        )
        return AgentAutomationTurnAudit(
            turnID: turnID,
            createdAt: createdAt,
            router: routerAudit ?? defaultRouterAudit,
            autoEffort: autoEffortAudit ?? defaultAutoAudit,
            acceptedProviderRaw: acceptedProviderRaw,
            acceptedModelRaw: acceptedModelRaw,
            acceptedEffortRaw: acceptedEffortRaw,
            reprompt: repromptAudit
        )
    }
}
