import Foundation
import RepoPromptDomainRuntime

/// Normalized timing configuration for Codex liveness, stall-watchdog, and recovery bounds.
package struct CodexWatchdogConfiguration: Equatable {
    package let leaseRoutingTimeoutMs: Int
    package let idleShutdownDelayNanos: UInt64
    package let stallWatchdogPollIntervalNanos: UInt64
    package let stallWatchdogProbeThreshold: TimeInterval
    package let stallWatchdogRecoveryThreshold: TimeInterval
    package let transportClosedRecoveryGraceInterval: TimeInterval
    package let recoveryProbeTimeout: TimeInterval

    /// How long an unchanged active turn may stay silent before reattach: a silent extension
    /// or a provider capacity backoff. Twice the recovery threshold (600 s in production).
    package var activeTurnGraceInterval: TimeInterval {
        stallWatchdogRecoveryThreshold * 2
    }

    package init(
        leaseRoutingTimeoutMs: Int = 10000,
        idleShutdownDelayNanos: UInt64 = 300_000_000_000,
        stallWatchdogPollIntervalNanos: UInt64 = 5_000_000_000,
        stallWatchdogProbeThreshold: TimeInterval = 0,
        stallWatchdogRecoveryThreshold: TimeInterval = 0,
        transportClosedRecoveryGraceInterval: TimeInterval = 1.5,
        recoveryProbeTimeout: TimeInterval = 2.0
    ) {
        self.leaseRoutingTimeoutMs = max(500, leaseRoutingTimeoutMs)
        self.idleShutdownDelayNanos = max(1_000_000, idleShutdownDelayNanos)
        self.stallWatchdogPollIntervalNanos = max(10_000_000, stallWatchdogPollIntervalNanos)
        let normalizedProbeThreshold = max(0, stallWatchdogProbeThreshold)
        let normalizedRecoveryThreshold = max(0, stallWatchdogRecoveryThreshold)
        if normalizedProbeThreshold == 0 || normalizedRecoveryThreshold == 0 {
            self.stallWatchdogProbeThreshold = 0
            self.stallWatchdogRecoveryThreshold = 0
        } else {
            self.stallWatchdogProbeThreshold = normalizedProbeThreshold
            self.stallWatchdogRecoveryThreshold = max(normalizedProbeThreshold, normalizedRecoveryThreshold)
        }
        self.transportClosedRecoveryGraceInterval = max(0.1, transportClosedRecoveryGraceInterval)
        self.recoveryProbeTimeout = max(0.1, recoveryProbeTimeout)
    }
}

/// Pure Codex watchdog, waiting-flag, retry-notice, and command-execution terminal status helpers.
package enum CodexWatchdogPolicy {
    package static let stillInProgressStatusText = "Still working — no updates from Codex for 5 min."
    package static let capacityRetryNoticeText =
        "Model at capacity. Codex is retrying automatically; this can take several minutes."

    package static func capacityRetryStatusText(attempt: Int, maxAttempts: Int) -> String {
        "Model at capacity. Codex retries automatically (\(attempt)/\(maxAttempts))."
    }

    /// Codex marks a provider capacity rejection in a retry notice's details
    /// ("Selected model is at capacity. …") or, structurally, as `serverOverloaded`.
    package static func isCapacityRetryError(
        additionalDetails: String?,
        codexErrorInfo: String?
    ) -> Bool {
        if let details = additionalDetails,
           details.range(of: "selected model is at capacity", options: .caseInsensitive) != nil
        {
            return true
        }
        guard let info = codexErrorInfo else { return false }
        let normalized = info.lowercased().filter { $0 != "_" && $0 != "-" }
        return normalized.contains("serveroverloaded")
    }

    /// Parses Codex's "Reconnecting... n/m" retry notice into its retry number and limit.
    package static func retryAttempt(fromReconnectMessage message: String) -> (attempt: Int, maxAttempts: Int)? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("reconnecting"),
              let range = trimmed.range(of: #"(\d+)\s*/\s*(\d+)"#, options: .regularExpression)
        else {
            return nil
        }
        let parts = trimmed[range].split(separator: "/").map {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 2,
              let attempt = parts[0],
              let maxAttempts = parts[1],
              attempt >= 1,
              attempt <= maxAttempts
        else {
            return nil
        }
        return (attempt, maxAttempts)
    }

    package static func capacityNoticeTurnKey(
        authoritativeTurnID: String?,
        notificationTurnID: String?,
        activeRunAttemptID: UUID?
    ) -> String {
        nonEmptyTrimmed(authoritativeTurnID)
            ?? nonEmptyTrimmed(notificationTurnID)
            ?? activeRunAttemptID.map { "attempt:\($0.uuidString)" }
            ?? "run"
    }

    package static func referenceDate(
        lastProgressAt: Date?,
        lastEventAt: Date?,
        lastUserMessageAt: Date?,
        lastActivityAt: Date
    ) -> Date {
        lastProgressAt
            ?? lastEventAt
            ?? lastUserMessageAt
            ?? lastActivityAt
    }

    package static func isWaitingOnUserInputFlag(_ flag: String) -> Bool {
        let normalized = normalizedActiveFlag(flag)
        return normalized.contains("waiting")
            && normalized.contains("user")
            && normalized.contains("input")
    }

    package static func isWaitingOnApprovalFlag(_ flag: String) -> Bool {
        let normalized = normalizedActiveFlag(flag)
        return normalized.contains("waiting")
            && normalized.contains("approval")
    }

    package static func resultPayloadIsRunningCommandExecution(_ raw: String?) -> Bool {
        guard let raw,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return false
        }
        let normalizedType = type
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard normalizedType == "commandexecution" else { return false }
        return BashToolResultParser.parseLivenessMetadata(raw: raw).isRunning
    }

    package static func withCommandExecutionTerminalStatus(raw: String?, status: String) -> String {
        let trimmedRaw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var object: [String: Any] = [:]
        if let raw,
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            object = json
        } else if !trimmedRaw.isEmpty {
            object["aggregatedOutput"] = trimmedRaw
        }

        if (object["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            object["type"] = "commandExecution"
        }
        object["status"] = status

        if object["processId"] == nil, let processID = object["process_id"] {
            object["processId"] = processID
        }
        object.removeValue(forKey: "process_id")

        let hasExitCode =
            object["exitCode"] != nil
                || object["exit_code"] != nil
                || object["code"] != nil
        if !hasExitCode {
            switch status {
            case "completed":
                object["exitCode"] = 0
            case "failed", "cancelled", "canceled":
                object["exitCode"] = 1
            default:
                break
            }
        }

        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let json = String(data: data, encoding: .utf8)
        else {
            return #"{"type":"commandExecution","status":"\#(status)"}"#
        }
        return json
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedActiveFlag(_ flag: String) -> String {
        flag
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .lowercased()
    }
}

/// Pure Codex approval, permissions, and MCP tool-call auto-approval response builders.
package enum CodexApprovalPolicy {
    package static func computerUseAllowsDecision(
        _ decision: AgentApprovalDecision,
        computerUseEnabled: Bool
    ) -> Bool {
        guard computerUseEnabled else { return true }
        switch decision {
        case .acceptForSession, .acceptWithExecpolicyAmendment:
            return false
        case .accept, .decline, .cancel:
            return true
        }
    }

    package static func allowsApprovalDecision(
        _ decision: AgentApprovalDecision,
        request: AgentApprovalRequest,
        computerUseEnabled: Bool
    ) -> Bool {
        guard request.allows(decision) else { return false }
        guard case .codex = request.requestID else { return true }
        return computerUseAllowsDecision(decision, computerUseEnabled: computerUseEnabled)
    }

    /// Returns true when all questions in a `requestUserInput` event are MCP tool-call approval
    /// prompts. RepoPrompt hosts the MCP server, so it can unconditionally trust its own tools.
    package static func shouldAutoApproveMCPToolRequest(_ request: AgentRequestUserInputRequest) -> Bool {
        guard !request.questions.isEmpty else { return false }
        return request.questions.allSatisfy { $0.id.hasPrefix("mcp_tool_call_approval") }
    }

    /// Builds an auto-approval response that answers each MCP approval question with a
    /// session-scoped option when available, falling back to the first option label.
    package static func buildAutoApprovalResponse(for request: AgentRequestUserInputRequest) -> AgentRequestUserInputResponse {
        var answers: [String: [String]] = [:]
        for question in request.questions where question.id.hasPrefix("mcp_tool_call_approval") {
            let label = question.options.first(where: { $0.label == "Allow for this session" })?.label
                ?? question.options.first?.label
                ?? "Allow"
            answers[question.id] = [label]
        }
        return AgentRequestUserInputResponse(answersByQuestionID: answers)
    }

    package static func buildPermissionsResult(
        decision: AgentApprovalDecision,
        request: AgentPermissionsRequest
    ) -> [String: Any] {
        let permissions: [String: Any]
        let scope: String
        switch decision {
        case .accept:
            permissions = request.permissionsObject
            scope = "turn"
        case .acceptForSession:
            permissions = request.permissionsObject
            scope = "session"
        case .decline, .cancel, .acceptWithExecpolicyAmendment:
            permissions = [:]
            scope = "turn"
        }
        return [
            "permissions": permissions,
            "scope": scope,
            "strictAutoReview": false
        ]
    }

    package static func buildApprovalResult(
        decision: AgentApprovalDecision,
        request: AgentApprovalRequest
    ) -> [String: Any]? {
        guard request.allows(decision) else { return nil }
        // The server request id already scopes routing. Keep payload to `{ decision }`.
        let decisionValue: String
        switch decision {
        case .accept:
            decisionValue = "accept"
        case .decline:
            decisionValue = "decline"
        case .cancel:
            decisionValue = "cancel"
        case .acceptForSession:
            decisionValue = "acceptForSession"
        case let .acceptWithExecpolicyAmendment(amendment):
            guard let parsed = AgentApprovalDecision.parseExecpolicyAmendment(amendment) else { return nil }
            return [
                "decision": [
                    "acceptWithExecpolicyAmendment": [
                        "execpolicy_amendment": parsed
                    ]
                ]
            ]
        }
        return ["decision": decisionValue]
    }
}
