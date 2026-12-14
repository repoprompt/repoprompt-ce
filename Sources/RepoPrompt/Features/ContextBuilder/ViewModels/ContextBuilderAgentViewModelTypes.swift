import AppKit
import Combine
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

// AgentLogEntry and AgentLogEntryType are defined in Models/Agent/AgentLogModels.swift

enum AgentRunState: Equatable {
    case idle
    case running(UUID)
    case completed
    case cancelled
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    static func == (lhs: AgentRunState, rhs: AgentRunState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.completed, .completed), (.cancelled, .cancelled):
            true
        case let (.running(a), .running(b)):
            a == b
        case let (.failed(a), .failed(b)):
            a == b
        default:
            false
        }
    }
}

struct AgentRun: Identifiable {
    let id = UUID()
    let timestamp: Date
    let log: [AgentLogEntry]
    let state: AgentRunState
}

// DiscoveryQuestion and UserQuestionResponse are defined in Models/Agent/UserInteractionModels.swift

/// Immutable origin of a generated Context Builder answer
struct ContextBuilderGeneratedAnswerRoute: Equatable {
    let workspaceID: UUID
    let tabID: UUID
    let chatID: String
}

/// Selected follow-up type for discovery auto-generate
enum ContextBuilderFollowUpType: String, CaseIterable, Codable {
    case plan
    case review
    case question

    /// Convert to HeadlessMode for generation
    var headlessMode: HeadlessMode {
        switch self {
        case .plan: .plan
        case .review: .review
        case .question: .chat
        }
    }

    /// Response type string for discovery prompt
    var responseTypeString: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .plan: "Plan"
        case .review: "Review"
        case .question: "Question"
        }
    }

    var icon: String {
        switch self {
        case .plan: "doc.text"
        case .review: "magnifyingglass"
        case .question: "questionmark.circle"
        }
    }

    var description: String {
        switch self {
        case .plan: "Generate an implementation plan"
        case .review: "Review code changes"
        case .question: "Answer a question about the codebase"
        }
    }

    /// Label for the Generate button ("Answer" instead of "Question")
    var buttonLabel: String {
        switch self {
        case .plan: "Plan"
        case .review: "Review"
        case .question: "Answer"
        }
    }
}

enum ContextBuilderMCPRoutingError: LocalizedError {
    case completedWithoutRoute(agentDisplayName: String, clientName: String)
    case routingFailed(agentDisplayName: String, clientName: String)

    var errorDescription: String? {
        switch self {
        case let .completedWithoutRoute(agentDisplayName, clientName):
            "mcp_completed_without_route: \(agentDisplayName) finished before opening the expected MCP client '\(clientName)'. No Context Builder selection was committed."
        case let .routingFailed(agentDisplayName, clientName):
            "mcp_routing_failed: \(agentDisplayName) lost ownership of the expected MCP client '\(clientName)' before routing committed. The run was terminated and MCP bootstrap state was released."
        }
    }
}

extension ContextBuilderAgentViewModel {
    @MainActor
    final class TabSession: ObservableObject {
        private static let maxLogEntries = 5

        let tabID: UUID
        let perfRecorder: any AgentModePerfRecording
        @Published var agentLog: [AgentLogEntry]
        /// Total tool calls for the current run (tracked separately since agentLog is limited)
        @Published var toolCallCount: Int = 0

        private static let assistantOutputDedupeKey = "assistant-output"

        private var logEntryIDByDedupeKey: [String: UUID] = [:]

        /// Inserts or updates a log entry at the front (newest-first) and trims to keep only the last `maxLogEntries`.
        /// When `dedupeKey` is supplied, subsequent entries with the same key update the existing visible row
        /// without incrementing the tool-call count.
        @discardableResult
        func appendLogEntry(_ entry: AgentLogEntry, dedupeKey: String? = nil) -> Bool {
            if let dedupeKey {
                if let existingID = logEntryIDByDedupeKey[dedupeKey],
                   let index = agentLog.firstIndex(where: { $0.id == existingID })
                {
                    let existingEntry = agentLog[index]
                    guard existingEntry.type != entry.type || existingEntry.message != entry.message else {
                        return false
                    }
                    agentLog[index] = AgentLogEntry(
                        id: existingEntry.id,
                        timestamp: entry.timestamp,
                        type: entry.type,
                        message: entry.message
                    )
                    return true
                }

                logEntryIDByDedupeKey[dedupeKey] = entry.id
            }

            if entry.type == .tool {
                toolCallCount += 1
            }
            agentLog.insert(entry, at: 0)
            trimLogEntriesIfNeeded()
            return true
        }

        /// Applies the bounded preview produced by the active run's linear output accumulator.
        @discardableResult
        func applyAssistantOutputPreview(_ preview: String?) -> Bool {
            guard let preview, !preview.isEmpty else {
                return removeLogEntry(dedupeKey: Self.assistantOutputDedupeKey)
            }
            return appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .assistant, message: preview),
                dedupeKey: Self.assistantOutputDedupeKey
            )
        }

        /// Clears the log and resets run-scoped log state for a new run.
        func resetLog() {
            agentLog = []
            toolCallCount = 0
            logEntryIDByDedupeKey = [:]
            lastAgentOutput = nil
            usedAgentOutputAsPrompt = false
        }

        private func trimLogEntriesIfNeeded() {
            guard agentLog.count > Self.maxLogEntries else { return }
            agentLog.removeLast(agentLog.count - Self.maxLogEntries)
            pruneDedupeKeysForVisibleLog()
        }

        private func pruneDedupeKeysForVisibleLog() {
            let visibleIDs = Set(agentLog.map(\.id))
            logEntryIDByDedupeKey = logEntryIDByDedupeKey.filter { visibleIDs.contains($0.value) }
        }

        private func removeLogEntry(dedupeKey: String) -> Bool {
            guard let existingID = logEntryIDByDedupeKey.removeValue(forKey: dedupeKey),
                  let index = agentLog.firstIndex(where: { $0.id == existingID })
            else {
                return false
            }
            agentLog.remove(at: index)
            return true
        }

        @Published var agentRunState: AgentRunState
        @Published var isAgentBusy: Bool
        @Published var isCancelling: Bool
        /// Latches user cancel intent for the active discover run.
        /// Used to suppress automatic follow-up generation even if the run exits as completed.
        var didUserCancelActiveContextBuilderRun: Bool = false
        @Published var runHistory: [AgentRun]
        /// Agent/model selection is global and shared across workspaces and tabs.
        @Published var contextBuilderInstructions: String
        /// Selected context builder prompt IDs for this tab
        @Published var selectedContextBuilderPromptIDs: Set<UUID> = []
        /// Immutable origin of the generated answer (wiped on new discovery run)
        @Published var generatedAnswerRoute: ContextBuilderGeneratedAnswerRoute?

        // Per-tab plan UI state
        @Published var isBackgroundPlanGenerating: Bool
        @Published var backgroundPlanError: String?
        @Published var backgroundPlanResponseText: String?
        @Published var backgroundPlanReasoningText: String?
        var backgroundPlanResponsePreviewText: String?
        var backgroundPlanReasoningPreviewText: String?

        /// Generation-safe ownership token for an MCP-controlled discovery/follow-up operation.
        var mcpControlToken: UUID?
        var isMCPControlledRun: Bool {
            mcpControlToken != nil
        }

        /// Workspace authority for an MCP-controlled run. Nil for ordinary UI sessions.
        var mcpWorkspaceID: UUID?

        /// MCP response_type requested (plan/question/review/clarify) - only set during MCP runs
        var mcpResponseType: String?

        /// Model name that will be used for MCP plan generation (resolved at run start)
        var mcpPlanModel: String?

        /// True if agent output was copied to prompt area (set during completion)
        var usedAgentOutputAsPrompt: Bool = false

        /// Last extracted agent output (set during completion for MCP snapshot)
        var lastAgentOutput: String?

        // MARK: - Run-Start Captured State (prevents tab bleed)

        /// Prompt text captured when discovery run started
        var runStartPromptText: String?
        /// File selection captured when discovery run started
        var runStartSelection: StoredSelection?
        /// Selected Context Builder prompt IDs captured when run started
        var runStartContextBuilderPromptIDs: Set<UUID>?
        /// Origin-resolved behavior captured with the prompt and selection
        var runStartBehavior: ContextBuilderRunBehavior?
        /// Agent/model used for the most recent run (kept for log display + cleanup)
        var lastRunAgentKind: AgentProviderKind?
        var lastRunModelRaw: String?

        // MARK: - Clarifying Questions State

        /// Pending structured ask_user interaction from the agent awaiting user response
        @Published var pendingAskUser: AgentAskUserPendingState?
        /// Continuation to resume after user responds (internal, not published)
        var askUserContinuation: CheckedContinuation<AgentAskUserResponse, Error>?
        /// Run that owns the pending interaction and all timeout/response callbacks.
        var pendingAskUserRunID: UUID?
        /// Task for question timeout handling
        var askUserTimeoutTask: Task<Void, Never>?
        var askUserDeadline: DomainInteractionBroker.Deadline?
        /// Generation token for timeout reset/cancellation races
        var pendingAskUserTimeoutGeneration: UInt64 = 0

        private(set) var runLifecycleTracker = AgentRunLifecycleTracker()
        var activeRunOwnership: AgentRunOwnership? {
            runLifecycleTracker.activeOwnership
        }

        var activeRunAttemptID: UUID? {
            activeRunOwnership?.attemptID
        }

        var activeRunLiveness: AgentRunLivenessSnapshot? {
            runLifecycleTracker.liveness
        }

        var boundClientID: String?

        // MARK: - Background Plan Generation (per-tab tracking)

        /// Task handle for this tab's background plan generation
        var backgroundPlanTask: Task<Void, Never>?
        var backgroundPlanGenerationID: UUID?

        /// Live single-Oracle chat session used by the exact N=1 follow-up path.
        var followUpOracleSessionID: UUID?

        /// Generic N>1 post-discovery state and the task that must drain before replacement.
        var followUpOracleGroupState = ContextBuilderOracleGroupState()
        var followUpOracleGroupTask: Task<OracleGroupRuntime.Completion, Error>?
        var followUpOracleGroupSupervision: ContextBuilderOracleGroupSupervision?

        /// Per-tab selected follow-up type for automatic analysis
        var selectedFollowUpType: ContextBuilderFollowUpType = .plan

        @discardableResult
        func beginRunAttempt(source: String) -> AgentRunOwnership {
            let ownership = runLifecycleTracker.begin(tabID: tabID, persistentSessionID: nil)
            #if DEBUG
                perfRecorder.increment("contextBuilder.run.lifecycle.attempt.started")
                perfRecorder.increment("contextBuilder.run.lifecycle.attempt.started.source.\(source)")
            #endif
            return ownership
        }

        @discardableResult
        func recordRunProgress(
            ownership: AgentRunOwnership,
            kind: AgentRunLivenessSignalKind,
            stage: AgentRunLifecycleStage,
            retryIntent: AgentRunRetryIntent = .none,
            timestampUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
        ) -> AgentRunProgressAcceptance {
            let result = runLifecycleTracker.record(
                ownership: ownership,
                kind: kind,
                stage: stage,
                retryIntent: retryIntent,
                timestampUptimeNanoseconds: timestampUptimeNanoseconds
            )
            #if DEBUG
                if case let .rejected(reason) = result {
                    perfRecorder.increment("contextBuilder.run.lifecycle.progress.rejected.\(reason.rawValue)", tabID: tabID)
                }
            #endif
            return result
        }

        @discardableResult
        func endRunAttempt(ifCurrent ownership: AgentRunOwnership, source: String) -> Bool {
            guard runLifecycleTracker.end(ifCurrent: ownership) else { return false }
            recordRunAttemptEnded(source: source)
            return true
        }

        @discardableResult
        func endCurrentRunAttempt(source: String) -> Bool {
            guard let ownership = activeRunOwnership else { return false }
            guard runLifecycleTracker.end(ifCurrent: ownership) else { return false }
            recordRunAttemptEnded(source: source)
            return true
        }

        private func recordRunAttemptEnded(source: String) {
            #if DEBUG
                perfRecorder.increment("contextBuilder.run.lifecycle.attempt.ended")
                perfRecorder.increment("contextBuilder.run.lifecycle.attempt.ended.source.\(source)")
            #endif
        }

        init(tabID: UUID, perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()) {
            self.tabID = tabID
            self.perfRecorder = perfRecorder
            agentLog = []
            agentRunState = .idle
            isAgentBusy = false
            isCancelling = false
            didUserCancelActiveContextBuilderRun = false
            runHistory = []
            contextBuilderInstructions = ""
            generatedAnswerRoute = nil
            isBackgroundPlanGenerating = false
            backgroundPlanError = nil
            backgroundPlanResponseText = nil
            backgroundPlanReasoningText = nil
            backgroundPlanResponsePreviewText = nil
            backgroundPlanReasoningPreviewText = nil
            mcpControlToken = nil
            mcpWorkspaceID = nil
            followUpOracleSessionID = nil
            followUpOracleGroupTask = nil
            followUpOracleGroupSupervision = nil
            pendingAskUser = nil
            askUserContinuation = nil
            pendingAskUserRunID = nil
            askUserTimeoutTask = nil
            pendingAskUserTimeoutGeneration = 0
            selectedFollowUpType = .plan
        }
    }

    // MARK: - MCP Programmatic Run Support

    /// Immutable terminal handoff for an MCP-controlled Context Builder run.
    struct MCPContextBuilderRunCompletion {
        let runID: UUID
        let tabID: UUID
        let identity: WorkspaceSelectionIdentity?
        let agentKind: AgentProviderKind?
        let modelRaw: String?
        let terminalDisposition: ContextBuilderRunTerminalOutcome
        /// Combined assistant output text from the agent run.
        let agentOutput: String?
        /// True if agent output was copied to the prompt area (prompt was empty).
        let usedAgentOutputAsPrompt: Bool
        /// Exact workspace/tab value captured by the terminal commit before child cleanup.
        let committedTab: MCPServerViewModel.ContextBuilderCommittedTabSnapshot?
        var discoveryBudgetReached = false

        var runState: AgentRunState {
            terminalDisposition.runState
        }
    }
}

extension ContextBuilderAgentViewModel.TabSession {
    /// Called only after the runtime settled and artifact reservation release succeeded.
    /// A failed primary is a group outcome, not a failure to deliver the group.
    @MainActor
    func completeOracleGroupReply(
        _ groupReply: ContextBuilderOracleGroupReply,
        generation: UInt64,
        originWorkspaceID: UUID,
        mode: HeadlessMode
    ) throws -> ChatSendReply {
        try Task.checkCancellation()
        guard followUpOracleGroupState.generation == generation else { throw CancellationError() }
        guard followUpOracleGroupState.matchesFinalResult(groupReply.result, generation: generation),
              let primary = followUpOracleGroupState.members.first
        else {
            throw ChatToolError.internalError("Context Builder Oracle group result did not match its prepared members")
        }
        let primaryResult = groupReply.result.primary
        let reply = groupReply.chatReply(primarySessionID: primary.sessionID, mode: mode.mcpModeName)
        isBackgroundPlanGenerating = false
        backgroundPlanResponseText = reply.response ?? primaryResult.error?.partialResponse
        backgroundPlanReasoningText = nil
        backgroundPlanError = primaryResult.status == .completed ? nil :
            ContextBuilderOraclePrimaryCompletionError.notCompleted(
                status: primaryResult.status,
                code: primaryResult.error?.code ?? "oracle_primary_not_completed",
                message: primaryResult.error?.message ?? "Primary Oracle did not complete successfully."
            ).localizedDescription
        generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
            workspaceID: originWorkspaceID,
            tabID: tabID,
            chatID: primary.chatID
        )
        followUpOracleGroupState.finish(generation: generation)
        followUpOracleGroupTask = nil
        followUpOracleGroupSupervision = nil
        return reply
    }

    @MainActor
    var planStatus: ContextBuilderPlanStatus {
        if isBackgroundPlanGenerating { return .generating }
        if let error = backgroundPlanError { return .error(error) }
        if let route = generatedAnswerRoute {
            return .ready(route: route, previewText: backgroundPlanResponsePreviewText ?? backgroundPlanResponseText)
        }
        return .idle
    }

    @MainActor
    var failedAnswerRoute: ContextBuilderGeneratedAnswerRoute? {
        guard !isBackgroundPlanGenerating, backgroundPlanError != nil else { return nil }
        return generatedAnswerRoute
    }
}

// MARK: - Context Builder Plan Status

enum ContextBuilderPlanStatus: Equatable {
    case idle
    case generating
    case ready(route: ContextBuilderGeneratedAnswerRoute, previewText: String?)
    case error(String)

    static func == (lhs: ContextBuilderPlanStatus, rhs: ContextBuilderPlanStatus) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.generating, .generating):
            true
        case let (.ready(a, _), .ready(b, _)):
            a == b
        case let (.error(a), .error(b)):
            a == b
        default:
            false
        }
    }
}

// MARK: - Context Builder Generation Errors

enum ContextBuilderGenerationError: LocalizedError {
    case emptyPrompt
    case missingTab
    case missingWorkspace
    case oracleModelUnavailable(String)
    case askUserAlreadyPending

    var errorDescription: String? {
        switch self {
        case .emptyPrompt: "Context Builder has no prompt to generate from."
        case .missingTab: "Unable to locate the Context Builder tab."
        case .missingWorkspace: "Unable to locate the Context Builder workspace."
        case let .oracleModelUnavailable(message): message
        case .askUserAlreadyPending: "ask_user is already waiting for a response in this Context Builder session."
        }
    }
}
