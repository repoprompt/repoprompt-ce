import Foundation

// Typed, `Codable & Sendable` reply DTOs for the `history` MCP tool operations.
//
// These replace the prior typeless `[String: Any]` bridge. Each DTO encodes to the
// exact JSON shape documented in the history query tools spec; the wrapping
// ``HistoryToolReply`` enum lets `HistoryMCPToolService.execute(args:scanner:)` return
// one typed value across all three ops plus the error case, which the provider then
// encodes via `Value(dto)` like every other window-tool provider.
//
// `list_sessions.files_touched` is capped to keep raw MCP payloads predictable;
// use `files_touched_count` to detect omitted paths.
// Optional response fields (`agent_kind`, `agent_model`, `last_run_state` on list;
// `turn_request_text` on search; `details` on time groups) are plain `Optional`
// properties, so they are omitted from the encoded JSON when absent — no per-field
// `if let { dict[…] = }` injection is required.

/// The single typed return value of `HistoryMCPToolService.execute`.
package enum HistoryToolReply {
    case listSessions(HistoryListSessionsReply)
    case search(HistorySearchReply)
    case time(HistoryTimeReply)
    case getSession(HistoryGetSessionReply)
    case error(HistoryErrorReply)
}

// MARK: - list_sessions

package struct HistoryListSessionsReply: Codable, Equatable {
    package struct SessionDTO: Codable, Equatable {
        package let sessionID: String
        package let sessionName: String
        package let workspaceName: String
        package let firstActivityAt: String
        package let lastActivityAt: String
        package let activeDurationSeconds: Int
        package let turnCount: Int
        package let projectedItemCount: Int
        package let toolCallCount: Int
        package let filesTouched: [String]
        package let filesTouchedCount: Int
        package let hadErrors: Bool
        package let agentKind: String?
        package let agentModel: String?
        package let lastRunState: String?

        private enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case sessionName = "session_name"
            case workspaceName = "workspace_name"
            case firstActivityAt = "first_activity_at"
            case lastActivityAt = "last_activity_at"
            case activeDurationSeconds = "active_duration_seconds"
            case turnCount = "turn_count"
            case projectedItemCount = "projected_item_count"
            case toolCallCount = "tool_call_count"
            case filesTouched = "files_touched"
            case filesTouchedCount = "files_touched_count"
            case hadErrors = "had_errors"
            case agentKind = "agent_kind"
            case agentModel = "agent_model"
            case lastRunState = "last_run_state"
        }

        package init(
            sessionID: String,
            sessionName: String,
            workspaceName: String,
            firstActivityAt: String,
            lastActivityAt: String,
            activeDurationSeconds: Int,
            turnCount: Int,
            projectedItemCount: Int,
            toolCallCount: Int,
            filesTouched: [String],
            filesTouchedCount: Int? = nil,
            hadErrors: Bool,
            agentKind: String? = nil,
            agentModel: String? = nil,
            lastRunState: String? = nil
        ) {
            self.sessionID = sessionID
            self.sessionName = sessionName
            self.workspaceName = workspaceName
            self.firstActivityAt = firstActivityAt
            self.lastActivityAt = lastActivityAt
            self.activeDurationSeconds = activeDurationSeconds
            self.turnCount = turnCount
            self.projectedItemCount = projectedItemCount
            self.toolCallCount = toolCallCount
            self.filesTouched = filesTouched
            self.filesTouchedCount = filesTouchedCount ?? filesTouched.count
            self.hadErrors = hadErrors
            self.agentKind = agentKind
            self.agentModel = agentModel
            self.lastRunState = lastRunState
        }
    }

    package let totalSessions: Int
    package let truncated: Bool
    package let sessionsScanned: Int
    package let scanTruncated: Bool
    package let scanDiagnostics: [HistoryScanDiagnostic]?
    package let totalsAreLowerBounds: Bool?
    package let skippedWorkspaces: [String]?
    package let sessions: [SessionDTO]

    private enum CodingKeys: String, CodingKey {
        case totalSessions = "total_sessions"
        case truncated
        case sessionsScanned = "sessions_scanned"
        case scanTruncated = "scan_truncated"
        case scanDiagnostics = "scan_diagnostics"
        case totalsAreLowerBounds = "totals_are_lower_bounds"
        case skippedWorkspaces = "skipped_workspaces"
        case sessions
    }

    package init(
        totalSessions: Int,
        truncated: Bool,
        sessionsScanned: Int,
        scanTruncated: Bool,
        scanDiagnostics: [HistoryScanDiagnostic]?,
        totalsAreLowerBounds: Bool?,
        skippedWorkspaces: [String]?,
        sessions: [SessionDTO]
    ) {
        self.totalSessions = totalSessions
        self.truncated = truncated
        self.sessionsScanned = sessionsScanned
        self.scanTruncated = scanTruncated
        self.scanDiagnostics = scanDiagnostics
        self.totalsAreLowerBounds = totalsAreLowerBounds
        self.skippedWorkspaces = skippedWorkspaces
        self.sessions = sessions
    }
}

// MARK: - search

package struct HistorySearchReply: Codable, Equatable {
    package struct MatchDTO: Codable, Equatable {
        package let sessionID: String
        package let sessionName: String
        package let workspaceName: String
        package let turnIndex: Int
        package let role: String
        package let timestamp: String
        package let snippet: String
        package let source: String
        package let turnRequestText: String?

        private enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case sessionName = "session_name"
            case workspaceName = "workspace_name"
            case turnIndex = "turn_index"
            case role
            case timestamp
            case snippet
            case source
            case turnRequestText = "turn_request_text"
        }

        package init(
            sessionID: String,
            sessionName: String,
            workspaceName: String,
            turnIndex: Int,
            role: String,
            timestamp: String,
            snippet: String,
            source: String,
            turnRequestText: String? = nil
        ) {
            self.sessionID = sessionID
            self.sessionName = sessionName
            self.workspaceName = workspaceName
            self.turnIndex = turnIndex
            self.role = role
            self.timestamp = timestamp
            self.snippet = snippet
            self.source = source
            self.turnRequestText = turnRequestText
        }
    }

    package let totalMatches: Int
    package let truncated: Bool
    /// True when the per-session transcript scan hit `maxSessionsScanned` before
    /// exhausting the filtered set (distinct from `truncated`, which reflects the
    /// match `limit`). Surface so callers know the scan — not just the results — was
    /// bounded.
    package let scanTruncated: Bool
    package let scanDiagnostics: [HistoryScanDiagnostic]?
    package let totalsAreLowerBounds: Bool?
    package let sessionsScanned: Int
    package let skippedWorkspaces: [String]?
    package let results: [MatchDTO]

    private enum CodingKeys: String, CodingKey {
        case totalMatches = "total_matches"
        case truncated
        case scanTruncated = "scan_truncated"
        case scanDiagnostics = "scan_diagnostics"
        case totalsAreLowerBounds = "totals_are_lower_bounds"
        case sessionsScanned = "sessions_scanned"
        case skippedWorkspaces = "skipped_workspaces"
        case results
    }

    package init(
        totalMatches: Int,
        truncated: Bool,
        scanTruncated: Bool,
        scanDiagnostics: [HistoryScanDiagnostic]?,
        totalsAreLowerBounds: Bool?,
        sessionsScanned: Int,
        skippedWorkspaces: [String]?,
        results: [MatchDTO]
    ) {
        self.totalMatches = totalMatches
        self.truncated = truncated
        self.scanTruncated = scanTruncated
        self.scanDiagnostics = scanDiagnostics
        self.totalsAreLowerBounds = totalsAreLowerBounds
        self.sessionsScanned = sessionsScanned
        self.skippedWorkspaces = skippedWorkspaces
        self.results = results
    }
}

// MARK: - time

package struct HistoryTimeReply: Codable, Equatable {
    package struct GroupDTO: Codable, Equatable {
        package struct DetailDTO: Codable, Equatable {
            package let sessionID: String
            package let sessionName: String
            package let activeDurationSeconds: Int
            package let turnCount: Int

            private enum CodingKeys: String, CodingKey {
                case sessionID = "session_id"
                case sessionName = "session_name"
                case activeDurationSeconds = "active_duration_seconds"
                case turnCount = "turn_count"
            }

            package init(
                sessionID: String,
                sessionName: String,
                activeDurationSeconds: Int,
                turnCount: Int
            ) {
                self.sessionID = sessionID
                self.sessionName = sessionName
                self.activeDurationSeconds = activeDurationSeconds
                self.turnCount = turnCount
            }
        }

        package let key: String
        package let sessions: Int
        package let activeDurationSeconds: Int
        package let turnCount: Int
        package let toolCallCount: Int
        package let details: [DetailDTO]?

        private enum CodingKeys: String, CodingKey {
            case key
            case sessions
            case activeDurationSeconds = "active_duration_seconds"
            case turnCount = "turn_count"
            case toolCallCount = "tool_call_count"
            case details
        }

        package init(
            key: String,
            sessions: Int,
            activeDurationSeconds: Int,
            turnCount: Int,
            toolCallCount: Int,
            details: [DetailDTO]? = nil
        ) {
            self.key = key
            self.sessions = sessions
            self.activeDurationSeconds = activeDurationSeconds
            self.turnCount = turnCount
            self.toolCallCount = toolCallCount
            self.details = details
        }
    }

    package let totalSessions: Int
    package let totalActiveDurationSeconds: Int
    package let truncated: Bool
    package let sessionsScanned: Int
    package let scanTruncated: Bool
    package let scanDiagnostics: [HistoryScanDiagnostic]?
    package let totalsAreLowerBounds: Bool?
    package let skippedWorkspaces: [String]?
    package let groups: [GroupDTO]

    private enum CodingKeys: String, CodingKey {
        case totalSessions = "total_sessions"
        case totalActiveDurationSeconds = "total_active_duration_seconds"
        case truncated
        case sessionsScanned = "sessions_scanned"
        case scanTruncated = "scan_truncated"
        case scanDiagnostics = "scan_diagnostics"
        case totalsAreLowerBounds = "totals_are_lower_bounds"
        case skippedWorkspaces = "skipped_workspaces"
        case groups
    }

    package init(
        totalSessions: Int,
        totalActiveDurationSeconds: Int,
        truncated: Bool,
        sessionsScanned: Int,
        scanTruncated: Bool,
        scanDiagnostics: [HistoryScanDiagnostic]?,
        totalsAreLowerBounds: Bool?,
        skippedWorkspaces: [String]?,
        groups: [GroupDTO]
    ) {
        self.totalSessions = totalSessions
        self.totalActiveDurationSeconds = totalActiveDurationSeconds
        self.truncated = truncated
        self.sessionsScanned = sessionsScanned
        self.scanTruncated = scanTruncated
        self.scanDiagnostics = scanDiagnostics
        self.totalsAreLowerBounds = totalsAreLowerBounds
        self.skippedWorkspaces = skippedWorkspaces
        self.groups = groups
    }
}

// MARK: - get_session

package struct HistoryGetSessionReply: Codable, Equatable {
    package struct TokenUsageDTO: Codable, Equatable {
        package let runID: String?
        package let turnID: String?
        package let inputTokens: Int
        package let outputTokens: Int
        package let contextUsedTokens: Int?
        package let estimatedUserInputTokens: Int
        package let estimatedToolInputTokens: Int
        package let estimatedToolOutputTokens: Int
        package let timestamp: String

        private enum CodingKeys: String, CodingKey {
            case runID = "run_id"
            case turnID = "turn_id"
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case contextUsedTokens = "context_used_tokens"
            case estimatedUserInputTokens = "estimated_user_input_tokens"
            case estimatedToolInputTokens = "estimated_tool_input_tokens"
            case estimatedToolOutputTokens = "estimated_tool_output_tokens"
            case timestamp
        }

        package init(
            runID: String?,
            turnID: String?,
            inputTokens: Int,
            outputTokens: Int,
            contextUsedTokens: Int?,
            estimatedUserInputTokens: Int,
            estimatedToolInputTokens: Int,
            estimatedToolOutputTokens: Int,
            timestamp: String
        ) {
            self.runID = runID
            self.turnID = turnID
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.contextUsedTokens = contextUsedTokens
            self.estimatedUserInputTokens = estimatedUserInputTokens
            self.estimatedToolInputTokens = estimatedToolInputTokens
            self.estimatedToolOutputTokens = estimatedToolOutputTokens
            self.timestamp = timestamp
        }
    }

    package struct TokenUsageSummaryDTO: Codable, Equatable {
        package let providerInputTokens: Int
        package let providerOutputTokens: Int
        package let estimatedToolInputTokens: Int
        package let estimatedToolOutputTokens: Int
        package let attributedRunCount: Int
        package let unattributedUsageCount: Int
        package let codexLastContextTokens: Int?
        package let codexTotalTokens: Int?

        private enum CodingKeys: String, CodingKey {
            case providerInputTokens = "provider_input_tokens"
            case providerOutputTokens = "provider_output_tokens"
            case estimatedToolInputTokens = "estimated_tool_input_tokens"
            case estimatedToolOutputTokens = "estimated_tool_output_tokens"
            case attributedRunCount = "attributed_run_count"
            case unattributedUsageCount = "unattributed_usage_count"
            case codexLastContextTokens = "codex_last_context_tokens"
            case codexTotalTokens = "codex_total_tokens"
        }

        package init(
            providerInputTokens: Int,
            providerOutputTokens: Int,
            estimatedToolInputTokens: Int,
            estimatedToolOutputTokens: Int,
            attributedRunCount: Int,
            unattributedUsageCount: Int,
            codexLastContextTokens: Int?,
            codexTotalTokens: Int?
        ) {
            self.providerInputTokens = providerInputTokens
            self.providerOutputTokens = providerOutputTokens
            self.estimatedToolInputTokens = estimatedToolInputTokens
            self.estimatedToolOutputTokens = estimatedToolOutputTokens
            self.attributedRunCount = attributedRunCount
            self.unattributedUsageCount = unattributedUsageCount
            self.codexLastContextTokens = codexLastContextTokens
            self.codexTotalTokens = codexTotalTokens
        }
    }

    package struct EntryDTO: Codable, Equatable {
        package let role: String
        package let timestamp: String?
        package let text: String
        package let truncated: Bool?

        package init(role: String, timestamp: String? = nil, text: String, truncated: Bool = false) {
            self.role = role
            self.timestamp = timestamp
            self.text = text
            self.truncated = truncated ? true : nil
        }
    }

    package struct TurnDTO: Codable, Equatable {
        package let turnIndex: Int
        package let startedAt: String
        package let requestText: String?
        package let toolCallSummary: String?
        package let runIDs: [String]
        package let tokenUsage: [TokenUsageDTO]
        package let entries: [EntryDTO]
        package let truncated: Bool
        package let entriesOmitted: Int?

        private enum CodingKeys: String, CodingKey {
            case turnIndex = "turn_index"
            case startedAt = "started_at"
            case requestText = "request_text"
            case toolCallSummary = "tool_call_summary"
            case runIDs = "run_ids"
            case tokenUsage = "token_usage"
            case entries
            case truncated
            case entriesOmitted = "entries_omitted"
        }

        package init(
            turnIndex: Int,
            startedAt: String,
            requestText: String?,
            toolCallSummary: String?,
            runIDs: [String] = [],
            tokenUsage: [TokenUsageDTO] = [],
            entries: [EntryDTO],
            truncated: Bool,
            entriesOmitted: Int? = nil
        ) {
            self.turnIndex = turnIndex
            self.startedAt = startedAt
            self.requestText = requestText
            self.toolCallSummary = toolCallSummary
            self.runIDs = runIDs
            self.tokenUsage = tokenUsage
            self.entries = entries
            self.truncated = truncated
            self.entriesOmitted = entriesOmitted
        }
    }

    package let sessionID: String
    package let sessionName: String
    package let workspaceName: String
    package let totalTurns: Int
    package let returnedTurnStart: Int
    package let returnedTurnEnd: Int
    package let truncated: Bool
    package let scanTruncated: Bool?
    package let scanDiagnostics: [HistoryScanDiagnostic]?
    package let tokenUsageSummary: TokenUsageSummaryDTO
    package let turns: [TurnDTO]

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case sessionName = "session_name"
        case workspaceName = "workspace_name"
        case totalTurns = "total_turns"
        case returnedTurnStart = "returned_turn_start"
        case returnedTurnEnd = "returned_turn_end"
        case truncated
        case scanTruncated = "scan_truncated"
        case scanDiagnostics = "scan_diagnostics"
        case tokenUsageSummary = "token_usage_summary"
        case turns
    }

    package init(
        sessionID: String,
        sessionName: String,
        workspaceName: String,
        totalTurns: Int,
        returnedTurnStart: Int,
        returnedTurnEnd: Int,
        truncated: Bool,
        scanTruncated: Bool?,
        scanDiagnostics: [HistoryScanDiagnostic]?,
        tokenUsageSummary: TokenUsageSummaryDTO,
        turns: [TurnDTO]
    ) {
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.workspaceName = workspaceName
        self.totalTurns = totalTurns
        self.returnedTurnStart = returnedTurnStart
        self.returnedTurnEnd = returnedTurnEnd
        self.truncated = truncated
        self.scanTruncated = scanTruncated
        self.scanDiagnostics = scanDiagnostics
        self.tokenUsageSummary = tokenUsageSummary
        self.turns = turns
    }
}

// MARK: - error

package struct HistoryErrorReply: Codable, Equatable {
    package let error: String
    package let retryable: Bool?
    package let scanTruncated: Bool?
    package let scanDiagnostics: [HistoryScanDiagnostic]?
    package let suggestion: String?

    package init(
        error: String,
        retryable: Bool? = nil,
        scanTruncated: Bool? = nil,
        scanDiagnostics: [HistoryScanDiagnostic]? = nil,
        suggestion: String? = nil
    ) {
        self.error = error
        self.retryable = retryable
        self.scanTruncated = scanTruncated
        self.scanDiagnostics = scanDiagnostics
        self.suggestion = suggestion
    }

    private enum CodingKeys: String, CodingKey {
        case error
        case retryable
        case scanTruncated = "scan_truncated"
        case scanDiagnostics = "scan_diagnostics"
        case suggestion
    }
}
