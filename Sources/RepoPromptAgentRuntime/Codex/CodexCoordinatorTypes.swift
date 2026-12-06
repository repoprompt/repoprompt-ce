import Foundation
import RepoPromptShared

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

    package static func composeGoalObjective(
        rawObjective: String,
        selectedWorkflow: AgentWorkflowDefinition?,
        housekeeping: RepoPromptWorkflowPrompts.Housekeeping
    ) -> CodexGoalObjectiveCompositionResult {
        let rawObjective = rawObjective.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message = goalObjectiveValidationMessage(rawObjective) {
            return .failure(message)
        }
        guard let selectedWorkflow else {
            return .success(CodexGoalObjectiveComposition(objective: rawObjective))
        }

        let description = selectedWorkflow.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tooltip = selectedWorkflow.tooltipText?.trimmingCharacters(in: .whitespacesAndNewlines)
        var contextLines = [
            "User goal:",
            rawObjective,
            "",
            "RepoPrompt workflow context:",
            "Workflow: \(selectedWorkflow.displayName)"
        ]
        if let description, !description.isEmpty {
            contextLines.append("Description: \(description)")
        } else if let tooltip, !tooltip.isEmpty {
            contextLines.append("Description: \(tooltip)")
        }
        contextLines.append("Apply this workflow's intent while pursuing the Codex goal. This is goal context, not a separate user turn.")
        let contextBlock = contextLines.joined(separator: "\n")

        let instructionSourceCandidates = [
            selectedWorkflow.wrapUserText(
                rawObjective,
                housekeeping: housekeeping
            ),
            description,
            tooltip,
            selectedWorkflow.displayName
        ]
        let instructionSource = instructionSourceCandidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? selectedWorkflow.displayName
        let instructionsPrefix = "\n\nWorkflow instructions:\n"
        let fixedCount = contextBlock.count + instructionsPrefix.count
        guard fixedCount < maxThreadGoalObjectiveCharacters else {
            return .failure("Goal objective is too long to include the selected workflow context. Shorten the objective or clear the selected workflow before using /goal.")
        }
        let budget = maxThreadGoalObjectiveCharacters - fixedCount
        let instructionExcerpt: String
        if instructionSource.count <= budget {
            instructionExcerpt = instructionSource
        } else {
            let prefixLength = max(0, budget - 1)
            let prefix = instructionSource.prefix(prefixLength)
            instructionExcerpt = "\(prefix)…"
        }
        return .success(CodexGoalObjectiveComposition(
            objective: contextBlock + instructionsPrefix + instructionExcerpt
        ))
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

package struct CodexRecoveryAttemptKey: Hashable {
    package let runID: UUID
    package let runAttemptID: UUID

    package init(runID: UUID, runAttemptID: UUID) {
        self.runID = runID
        self.runAttemptID = runAttemptID
    }
}

package enum CodexStallRecoveryReason: Equatable {
    case activeReattach
    case idle
    case probeFailure
}

package enum CodexRecoveryTrigger: Equatable {
    case unexpectedStreamEnd
    case stallWatchdog

    package var reconnectSource: String {
        switch self {
        case .unexpectedStreamEnd:
            "unexpected-stream-end-recovery"
        case .stallWatchdog:
            "stall-watchdog-recovery"
        }
    }
}

package enum CodexRecoveryOutcome: Equatable {
    case recovered
    case skipped
    case unrecoverable(String?)
}

/// Raw values are persisted in `AgentTranscriptRecoveryDiagnostic.reason`; a case
/// rename would change stored tokens, so treat case names as a stable wire contract.
package enum CodexNativeSessionFallbackReason: String, Equatable {
    case missingRollout
}

package enum CodexLiveBashRunningApplyResult: Equatable {
    case noChange
    case liveStateOnly
    case materializedTranscript

    package var didChange: Bool {
        switch self {
        case .noChange:
            false
        case .liveStateOnly, .materializedTranscript:
            true
        }
    }

    package mutating func merge(_ other: CodexLiveBashRunningApplyResult) {
        switch (self, other) {
        case (.materializedTranscript, _), (_, .materializedTranscript):
            self = .materializedTranscript
        case (.liveStateOnly, _), (_, .liveStateOnly):
            self = .liveStateOnly
        case (.noChange, .noChange):
            self = .noChange
        }
    }
}

package struct CodexRunningBashProcessScanEntry: Equatable {
    package let index: Int
    package let processID: String

    package init(index: Int, processID: String) {
        self.index = index
        self.processID = processID
    }
}

package struct CodexRunningBashProcessScan: Equatable {
    package let entries: [CodexRunningBashProcessScanEntry]
    package let processIDs: Set<String>

    package init(entries: [CodexRunningBashProcessScanEntry], processIDs: Set<String>) {
        self.entries = entries
        self.processIDs = processIDs
    }
}
