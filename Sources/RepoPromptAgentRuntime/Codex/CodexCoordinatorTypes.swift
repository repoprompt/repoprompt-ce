import Foundation

package enum CodexNativeSlashCommand: String, CaseIterable, Equatable {
    case compact
    case goal
    case computerUse = "computer-use"

    package var subtitle: String {
        switch self {
        case .compact:
            "Compact the active Codex thread context"
        case .goal:
            "Set or view the goal for a long-running Codex task"
        case .computerUse:
            "Guide Codex through a computer-use workflow"
        }
    }

    package var behavior: CodexNativeSlashCommandBehavior {
        switch self {
        case .compact, .goal:
            .controlPlane
        case .computerUse:
            .userTurnWrapper
        }
    }
}

package enum CodexNativeSlashCommandBehavior: Equatable {
    case controlPlane
    case userTurnWrapper
}

package enum CodexNativeSlashCommandExecutionResult: Equatable {
    case succeeded(String)
    case failed(String)
}

package enum CodexGoalSlashAction: Equatable {
    case show
    case clear
    case pause
    case resume
    case setObjective(String)
}

package struct CodexGoalObjectiveComposition: Equatable {
    package let objective: String

    package init(objective: String) {
        self.objective = objective
    }
}

package enum CodexGoalObjectiveCompositionResult: Equatable {
    case success(CodexGoalObjectiveComposition)
    case failure(String)
}

package enum CodexGoalSlashPolicy {
    package static let maxThreadGoalObjectiveCharacters = 4000

    package static func goalSlashAction(from argumentsText: String) -> CodexGoalSlashAction {
        let trimmed = argumentsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .show }
        switch trimmed.lowercased() {
        case "clear":
            return .clear
        case "pause":
            return .pause
        case "resume":
            return .resume
        default:
            return .setObjective(trimmed)
        }
    }

    package static func goalObjectiveValidationMessage(_ objective: String) -> String? {
        let actual = objective.count
        guard actual > maxThreadGoalObjectiveCharacters else { return nil }
        return "Goal objective is too long: \(formattedCharacterCount(actual)) characters. Limit: \(formattedCharacterCount(maxThreadGoalObjectiveCharacters)) characters. Put longer instructions in a file and refer to that file in the goal, for example: /goal follow the instructions in docs/goal.md."
    }

    package static func formattedCharacterCount(_ value: Int) -> String {
        let raw = String(value)
        var output = ""
        for (offset, character) in raw.reversed().enumerated() {
            if offset > 0, offset % 3 == 0 {
                output.append(",")
            }
            output.append(character)
        }
        return String(output.reversed())
    }
}

/// How an overseer-requested Codex compaction ended at its provider boundary.
package enum CodexOversightCompactionStart: Equatable {
    /// `thread/compact/start` was accepted; the compaction turn is running.
    case started
    /// Nothing was sent: the thread was unavailable, or admission no longer held after the
    /// session was prepared.
    case notStarted
    /// The request was attempted and failed; the run state was unwound exactly as the local
    /// `/compact` command unwinds it.
    case startFailed(String)
}
