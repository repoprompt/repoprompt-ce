import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation

package enum AgentAttachmentTurnState: Equatable {
    case idle
    case reserved(reservationID: UUID, attachments: [AgentFileAttachment])
    case consumed(reservationID: UUID, attachments: [AgentFileAttachment])
}

package struct AgentFreshTaskRoutingOwnership<Result: Sendable> {
    package let requestID: UUID
    package let sourceTabID: UUID
    package let destinationTabID: UUID
    package let task: Task<Result, Never>
    package var cancellationRequestID: UUID?

    package init(
        requestID: UUID,
        sourceTabID: UUID,
        destinationTabID: UUID,
        task: Task<Result, Never>,
        cancellationRequestID: UUID? = nil
    ) {
        self.requestID = requestID
        self.sourceTabID = sourceTabID
        self.destinationTabID = destinationTabID
        self.task = task
        self.cancellationRequestID = cancellationRequestID
    }
}

package struct AgentExecutionWorktreeSelection: Equatable, Identifiable {
    package let repositoryID: String
    package let repoKey: String
    package let worktreeID: String
    package let path: String
    package let name: String?
    package let branch: String?
    package let head: String?
    package let isDetached: Bool
    package let label: String
    package let colorHex: String?
    package let isLocked: Bool
    package let lockReason: String?
    package let isPrunable: Bool
    package let prunableReason: String?

    package init(
        repositoryID: String,
        repoKey: String,
        worktreeID: String,
        path: String,
        name: String?,
        branch: String?,
        head: String?,
        isDetached: Bool,
        label: String,
        colorHex: String?,
        isLocked: Bool,
        lockReason: String?,
        isPrunable: Bool,
        prunableReason: String?
    ) {
        self.repositoryID = repositoryID
        self.repoKey = repoKey
        self.worktreeID = worktreeID
        self.path = path
        self.name = name
        self.branch = branch
        self.head = head
        self.isDetached = isDetached
        self.label = label
        self.colorHex = colorHex
        self.isLocked = isLocked
        self.lockReason = lockReason
        self.isPrunable = isPrunable
        self.prunableReason = prunableReason
    }

    package var id: String {
        presentationID
    }

    /// Stable SwiftUI identity for picker presentation. Selection semantics
    /// remain repositoryID + worktreeID; this ID also includes the normalized
    /// path so malformed duplicate Git records cannot collide in ForEach.
    package var presentationID: String {
        let checkoutPath = CheckoutPathIdentity.canonicalPathOrOriginal(path)
        return "\(repositoryID)::\(worktreeID)::\(checkoutPath)"
    }
}

package enum AgentInitialStartLocation: Equatable {
    case local
    case newWorktree
    case existingWorktree(AgentExecutionWorktreeSelection)

    package var label: String {
        switch self {
        case .local:
            "Work locally"
        case .newWorktree:
            "New worktree"
        case let .existingWorktree(selection):
            selection.label
        }
    }
}

package enum AgentTranscriptAutoFollowArmingState: String, Codable, Equatable {
    case armed
    case disarmedAfterManualDetach
}

package struct AgentBashLiveExecutionState: Equatable {
    private static let runningStatusWords: Set<String> = ["running", "in_progress", "inprogress", "in-progress", "pending"]

    package let executionKey: String
    package let transcriptItemID: UUID
    package let toolName: String
    package let invocationID: UUID?
    package let fallbackSignature: String
    package var processID: String?
    package var command: String?
    package var statusWord: String?
    package var exitCode: Int?
    package var output: String?
    package var isSummaryOnly: Bool
    package var lastSignalAt: Date

    package init(
        executionKey: String,
        transcriptItemID: UUID,
        toolName: String,
        invocationID: UUID?,
        fallbackSignature: String,
        processID: String? = nil,
        command: String? = nil,
        statusWord: String? = nil,
        exitCode: Int? = nil,
        output: String? = nil,
        isSummaryOnly: Bool,
        lastSignalAt: Date
    ) {
        self.executionKey = executionKey
        self.transcriptItemID = transcriptItemID
        self.toolName = toolName
        self.invocationID = invocationID
        self.fallbackSignature = fallbackSignature
        self.processID = processID
        self.command = command
        self.statusWord = statusWord
        self.exitCode = exitCode
        self.output = output
        self.isSummaryOnly = isSummaryOnly
        self.lastSignalAt = lastSignalAt
    }

    package var isRunning: Bool {
        guard let statusWord = statusWord?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !statusWord.isEmpty
        else {
            return exitCode == nil
        }
        return Self.runningStatusWords.contains(statusWord)
    }

    package var parsedResult: BashToolResultParser.ParsedResult {
        .init(
            isRunning: isRunning,
            command: command,
            statusWord: statusWord,
            exitCode: exitCode,
            output: output,
            processID: processID,
            isSummaryOnly: isSummaryOnly
        )
    }

    package var renderedResultJSON: String {
        BashToolResultParser.resultJSON(
            statusWord: statusWord ?? (isRunning ? "running" : "completed"),
            command: command,
            processID: processID,
            output: output,
            exitCode: exitCode,
            summaryOnly: isSummaryOnly
        )
    }
}
