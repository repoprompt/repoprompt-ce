import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPToolOutput

extension AgentSessionLinkMCPToolService {
    // MARK: - snooze_auto_wake

    /// Temporarily suppresses one exact outbound lane's ability to admit an automatic wake.
    ///
    /// Observer-local policy and nothing else: no receipt is applied, no queue entry is removed or
    /// baselined, no durable selection or link authority moves, and the overseen session is neither
    /// read nor told. That is why it authorizes against the same `.poll` grant the caller already
    /// holds over the lane rather than introducing a capability of its own.
    func executeSnoozeAutoWake(args: [String: Value]) async throws -> Value {
        let observerEndpoint = try await resolveCallerEndpointIdentity()
        guard let rawSessionID = AgentMCPToolHelpers.normalizedString(args["session_id"]),
              let targetSessionID = UUID(uuidString: rawSessionID)
        else {
            throw MCPError.invalidParams(
                "agent_session_link snooze_auto_wake requires a canonical session_id."
            )
        }
        let command = try Self.parseSnoozeCommand(args)
        let target = try await authorize(
            operation: .monitorSnoozeAutoWake,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        )
        // Derived from the authorized lease rather than from arguments: the caller names a session,
        // and only the grant it was just proved against can say which link generation that is.
        let reference = DomainAgentSessionLinkReference(
            linkID: target.lease.linkID,
            generation: target.lease.linkGeneration
        )
        let outcome: AgentSessionLinkAutoWakeSnoozeMutationOutcome
        switch await bridge.mutateAutoWakeSnooze(
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID,
            expectedReference: reference,
            command: command,
            origin: .agent
        ) {
        case let .success(value):
            outcome = value
        case let .failure(failure):
            throw Self.error(for: failure, targetSessionID: targetSessionID)
        }
        return .object([
            "result": .string(outcome.change.rawValue),
            "session_id": .string(targetSessionID.uuidString),
            "auto_wake_snooze": AgentSessionLinkResponseRenderer
                .autoWakeSnoozeValue(outcome.projection),
            // Truthful about the one thing this call cannot undo: past the provider boundary a set
            // applies only to later admission, and a clear cannot retract the call already running.
            "current_dispatch_already_started": .bool(outcome.currentDispatchAlreadyStarted)
        ])
    }

    /// Strict set/extend/clear parsing: either `clear: true`, or a set whose `duration_seconds` is
    /// optional and defaults to 600. The two forms are mutually exclusive, and naming neither is a
    /// set at the default horizon rather than an error — "snooze this lane" is the common call, and
    /// making it name a number would be ceremony.
    static func parseSnoozeCommand(
        _ args: [String: Value]
    ) throws -> AgentSessionLinkAutoWakeSnoozeCommand {
        let clear: Bool
        switch args["clear"] {
        case let .bool(value): clear = value
        case nil: clear = false
        default:
            throw MCPError.invalidParams(
                "agent_session_link snooze_auto_wake clear must be a Boolean."
            )
        }
        guard !clear || args["duration_seconds"] == nil else {
            throw MCPError.invalidParams(
                "agent_session_link snooze_auto_wake accepts either clear: true or duration_seconds, not both."
            )
        }
        guard !clear else { return .clear }
        return try .set(durationSeconds: Self.parseSnoozeDurationSeconds(args["duration_seconds"]))
    }

    /// Integer-only, and bounded before anything is authorized.
    ///
    /// A string or floating-point numeral is refused rather than coerced: `"600"` and `600.5` are
    /// both caller bugs, and silently rounding one of them would make the accepted horizon depend on
    /// how a client happened to encode its request.
    static func parseSnoozeDurationSeconds(_ value: Value?) throws -> Int {
        guard let value else { return AgentSessionLinkAutoWakeSnooze.defaultDurationSeconds }
        guard case let .int(seconds) = value,
              seconds >= AgentSessionLinkAutoWakeSnooze.minimumDurationSeconds,
              seconds <= AgentSessionLinkAutoWakeSnooze.maximumDurationSeconds
        else {
            throw MCPError.invalidParams(
                "agent_session_link snooze_auto_wake duration_seconds must be an integer from \(AgentSessionLinkAutoWakeSnooze.minimumDurationSeconds) through \(AgentSessionLinkAutoWakeSnooze.maximumDurationSeconds)."
            )
        }
        return seconds
    }

    // MARK: - send

    /// One attributed message, delivered only while the target is atomically admitted as fully idle.
    ///
    /// Operational refusals are structured results rather than protocol errors: `target_not_idle`
    /// and friends are normal states the observer polls out of, and turning them into exceptions
    /// would push callers toward retry loops. Authorization failure stays an indistinguishable
    /// `MCPError` so an unlinked UUID reveals nothing.
    func executeSend(args: [String: Value]) async throws -> Value {
        let observerEndpoint = try await resolveCallerEndpointIdentity()
        guard let rawSessionID = AgentMCPToolHelpers.normalizedString(args["session_id"]),
              let targetSessionID = UUID(uuidString: rawSessionID)
        else {
            throw MCPError.invalidParams("agent_session_link send requires a canonical session_id.")
        }
        let message = try Self.parseSendMessage(args["message"])
        let idempotencyKey = try Self.parseIdempotencyKey(args["idempotency_key"])
        // Parsed here, resolved much later. Syntax is the caller's business and can be refused
        // before anything is authorized; *existence* is not, so the lookup itself waits until the
        // link is authorized and the ledger has had its say.
        let workflowReference = try AgentWorkflowReference.parse(args: args)
        let delivery = try Self.parseDelivery(args["delivery"])
        let replacePending = try Self.parseReplacePending(args["replace_pending"], delivery: delivery)

        let target = try await authorize(
            operation: .monitorSend,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        )
        switch delivery {
        case .immediate:
            return try await Self.sendOutcomeValue(
                bridge.send(
                    target: target,
                    message: message,
                    idempotencyKey: idempotencyKey,
                    workflowReference: workflowReference
                ),
                targetSessionID: targetSessionID
            )
        case .whenSendable:
            return try await Self.queueOutcomeValue(
                bridge.queueSend(
                    target: target,
                    message: message,
                    idempotencyKey: idempotencyKey,
                    workflowReference: workflowReference,
                    replacePending: replacePending
                ),
                targetSessionID: targetSessionID
            )
        }
    }

    // MARK: - compact

    /// Requests provider-native context compaction of one exact, fully idle overseen session.
    ///
    /// Authorized exactly like `send` (the `send_when_idle` grant) under its own operation identity,
    /// and admitted by the same readiness contract, so a target whose last turn failed on context
    /// length is admissible while one holding any interaction is `target_not_idle`. The provider
    /// command is RepoPrompt's own; nothing the caller writes reaches the provider. The result is
    /// `accepted` when the request was recorded — never proof that compaction finished.
    func executeCompact(args: [String: Value]) async throws -> Value {
        let observerEndpoint = try await resolveCallerEndpointIdentity()
        guard let rawSessionID = AgentMCPToolHelpers.normalizedString(args["session_id"]),
              let targetSessionID = UUID(uuidString: rawSessionID)
        else {
            throw MCPError.invalidParams("agent_session_link compact requires a canonical session_id.")
        }
        guard let rawKey = AgentMCPToolHelpers.normalizedString(args["idempotency_key"]) else {
            throw MCPError.invalidParams(
                "agent_session_link compact requires idempotency_key. Use a new key for a new "
                    + "compaction request and reuse a key only to retry the same request."
            )
        }
        let idempotencyKey = try Self.boundedIdempotencyKey(rawKey)
        let target = try await authorize(
            operation: .monitorCompact,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        )
        return try await Self.compactOutcomeValue(
            bridge.compact(target: target, idempotencyKey: idempotencyKey),
            targetSessionID: targetSessionID
        )
    }

    static func compactOutcomeValue(
        _ outcome: AgentSessionLinkRuntimeBridge.SendOutcome,
        targetSessionID: UUID
    ) throws -> Value {
        switch outcome {
        case let .receipt(receipt):
            return AgentSessionLinkResponseRenderer.compactReceiptValue(receipt)
        case let .blocked(failure):
            return AgentSessionLinkResponseRenderer.compactBlockedValue(
                failure,
                targetSessionID: targetSessionID
            )
        case .workflowUnavailable:
            // A compaction names no workflow, so the bridge can never produce this.
            throw MCPError.internalError("agent_session_link compact produced an unexpected workflow outcome.")
        case let .rejected(rejection):
            switch rejection {
            case .denied:
                throw Self.denialError(targetSessionID: targetSessionID)
            case .shuttingDown:
                throw MCPError.internalError("RepoPrompt is shutting down.")
            case .idempotencyConflict, .sendAlreadyInProgress, .deliveryLedgerFull,
                 .deliveryLedgerExhausted:
                return AgentSessionLinkResponseRenderer.compactRejectedValue(
                    rejection,
                    targetSessionID: targetSessionID
                )
            }
        }
    }

    // MARK: - cancel_pending_send

    /// Removes this observer's own queued message for one target, if it is still cancellable.
    ///
    /// The key is required and matched exactly, so a cancel issued against an entry that has since
    /// been replaced reports `pending_send_mismatch` instead of silently discarding the newer one.
    func executeCancelPendingSend(args: [String: Value]) async throws -> Value {
        let observerEndpoint = try await resolveCallerEndpointIdentity()
        guard let rawSessionID = AgentMCPToolHelpers.normalizedString(args["session_id"]),
              let targetSessionID = UUID(uuidString: rawSessionID)
        else {
            throw MCPError.invalidParams(
                "agent_session_link cancel_pending_send requires a canonical session_id."
            )
        }
        let idempotencyKey = try Self.parseCancelIdempotencyKey(args["idempotency_key"])
        let target = try await authorize(
            operation: .monitorSend,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        )
        return try await Self.queueOutcomeValue(
            bridge.cancelPendingSend(target: target, idempotencyKey: idempotencyKey),
            targetSessionID: targetSessionID
        )
    }

    /// Shared rendering for every outcome the ordinary send path can produce.
    ///
    /// Single-sourced because an immediate send, a `when_sendable` call that drained straight away,
    /// and a queued admission that replayed a settled key must be indistinguishable to the caller:
    /// all three are the same delivery reported the same way.
    static func sendOutcomeValue(
        _ outcome: AgentSessionLinkRuntimeBridge.SendOutcome,
        targetSessionID: UUID
    ) throws -> Value {
        switch outcome {
        case let .receipt(receipt):
            return AgentSessionLinkResponseRenderer.sendReceiptValue(receipt)
        case let .blocked(failure):
            return AgentSessionLinkResponseRenderer.sendBlockedValue(
                failure,
                targetSessionID: targetSessionID
            )
        case let .workflowUnavailable(reference):
            // Same wording `agent_run` produces for the same mistake, and deliberately an error
            // rather than a result: nothing was delivered, nothing is pending, and the caller has to
            // change its arguments rather than poll.
            throw MCPError.invalidParams(AgentWorkflowReference.notFoundMessage(reference: reference))
        case let .rejected(rejection):
            switch rejection {
            case .denied:
                throw Self.denialError(targetSessionID: targetSessionID)
            case .shuttingDown:
                throw MCPError.internalError("RepoPrompt is shutting down.")
            case .idempotencyConflict, .sendAlreadyInProgress, .deliveryLedgerFull,
                 .deliveryLedgerExhausted:
                return AgentSessionLinkResponseRenderer.sendRejectedValue(
                    rejection,
                    targetSessionID: targetSessionID
                )
            }
        }
    }

    static func queueOutcomeValue(
        _ outcome: AgentSessionLinkRuntimeBridge.QueueOutcome,
        targetSessionID: UUID
    ) throws -> Value {
        switch outcome {
        case let .queued(replaced, duplicate):
            AgentSessionLinkResponseRenderer.queuedValue(
                targetSessionID: targetSessionID,
                replaced: replaced,
                duplicate: duplicate
            )
        case let .result(result):
            AgentSessionLinkResponseRenderer.queueResultValue(
                result,
                targetSessionID: targetSessionID
            )
        case let .send(sendOutcome):
            try sendOutcomeValue(sendOutcome, targetSessionID: targetSessionID)
        }
    }

    /// When the message is delivered. `immediate` is the historical behaviour and stays the default,
    /// so an existing caller's `send` is byte-for-byte the call it always was.
    enum SendDelivery: String, CaseIterable, Equatable {
        case immediate
        case whenSendable = "when_sendable"
    }

    static func parseDelivery(_ value: Value?) throws -> SendDelivery {
        guard let raw = AgentMCPToolHelpers.normalizedString(value)?.lowercased() else {
            return .immediate
        }
        guard let delivery = SendDelivery(rawValue: raw) else {
            throw MCPError.invalidParams(
                "agent_session_link send delivery must be immediate or when_sendable."
            )
        }
        return delivery
    }

    /// Rejected outright for an immediate send rather than ignored: `replace_pending` names a queue
    /// slot an immediate call never touches, so accepting it would confirm an intent the call cannot
    /// carry out.
    static func parseReplacePending(_ value: Value?, delivery: SendDelivery) throws -> Bool {
        let replacePending: Bool
        switch value {
        case let .bool(flag):
            replacePending = flag
        case .none, .some(.null):
            replacePending = false
        default:
            throw MCPError.invalidParams(
                "agent_session_link send replace_pending must be a Boolean."
            )
        }
        guard !replacePending || delivery == .whenSendable else {
            throw MCPError.invalidParams(
                "agent_session_link send replace_pending is only valid with delivery: \"when_sendable\"."
            )
        }
        return replacePending
    }

    /// Requires a genuine string. Coercing a number or bool into a message would let a malformed
    /// call deliver a turn the caller never intended to write.
    static func parseSendMessage(_ value: Value?) throws -> String {
        try parseMessage(value, op: "send")
    }

    /// The one message parser `send` and `steer` share, so both deliver exactly the same bytes under
    /// the same bounds; only the operation named in an error differs.
    static func parseMessage(_ value: Value?, op: String) throws -> String {
        guard case let .string(raw)? = value else {
            throw MCPError.invalidParams("agent_session_link \(op) requires a message string.")
        }
        // Control scalars are stripped here rather than only at the envelope so the digest, the
        // persisted transcript row, and the delivered body are all the same bytes. A body that was
        // nothing but control characters is empty by the time it means anything, and is refused as
        // such.
        //
        // Sanitizing strictly before trimming is what makes that last sentence true. Controls are not
        // whitespace, so trimming first leaves them in place at the ends and shields the whitespace
        // between them: `"\u{0} \u{0}"` trims to itself, sanitizes to a lone space, and passes the
        // non-empty check, appending a blank attributed row and starting a turn on the target for a
        // message with no content.
        let normalized = AgentSessionLinkMessageEnvelope
            .sanitizedBody(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw MCPError.invalidParams("agent_session_link \(op) message must not be empty.")
        }
        guard normalized.utf8.count <= DomainAgentSessionLinkTextBudget.messageMaxBytes else {
            throw MCPError.invalidParams(
                "agent_session_link \(op) message must be at most "
                    + "\(DomainAgentSessionLinkTextBudget.messageMaxBytes) UTF-8 bytes."
            )
        }
        // A second, independent ceiling. The one above bounds what the sender wrote; this one bounds
        // what the overseen session is actually handed, which XML escaping can inflate several times
        // over. Refused rather than truncated: silently delivering half a message is worse than
        // telling the sender to shorten it.
        guard AgentSessionLinkMessageEnvelope.renderedByteCountUpperBound(message: normalized)
            <= AgentSessionLinkMessageEnvelope.renderedMaxBytes
        else {
            throw MCPError.invalidParams(
                "agent_session_link \(op) message is too large once escaped for delivery. Shorten it, "
                    + "or reduce how many &, <, >, \" and ' characters it contains."
            )
        }
        return normalized
    }

    /// The key is always required and never derived from the message: two intentionally identical
    /// messages must remain separately deliverable over one long-lived link.
    static func parseIdempotencyKey(_ value: Value?) throws -> String {
        try parseIdempotencyKey(value, op: "send")
    }

    static func parseIdempotencyKey(_ value: Value?, op: String) throws -> String {
        guard let key = AgentMCPToolHelpers.normalizedString(value) else {
            throw MCPError.invalidParams(
                "agent_session_link \(op) requires idempotency_key. Use a new key for a new message "
                    + "and reuse a key only to retry the same delivery."
            )
        }
        return try boundedIdempotencyKey(key)
    }

    /// The key names *which* queued message to cancel, so it is required for the same reason the
    /// cancel is matched on it: a keyless cancel would remove whatever happened to occupy the slot,
    /// including a replacement the caller has not seen.
    static func parseCancelIdempotencyKey(_ value: Value?) throws -> String {
        guard let key = AgentMCPToolHelpers.normalizedString(value) else {
            throw MCPError.invalidParams(
                "agent_session_link cancel_pending_send requires the idempotency_key of the queued "
                    + "message. Poll the session to see the current pending_send."
            )
        }
        return try boundedIdempotencyKey(key)
    }

    static func boundedIdempotencyKey(_ key: String) throws -> String {
        guard key.utf8.count <= DomainAgentSessionLinkTextBudget.idempotencyKeyMaxBytes else {
            throw MCPError.invalidParams(
                "idempotency_key must be at most "
                    + "\(DomainAgentSessionLinkTextBudget.idempotencyKeyMaxBytes) UTF-8 bytes."
            )
        }
        return key
    }

    // MARK: - Parsing

    struct TargetRequest {
        let sessionIDs: [UUID]
        let isSingle: Bool
    }

    /// Accepts exactly one target form. Duplicates are rejected and fan-out is capped, which bounds
    /// one call without capping how many links may be active.
    static func parseTargets(_ args: [String: Value]) throws -> TargetRequest {
        let single = AgentMCPToolHelpers.normalizedString(args["session_id"])
        var many: [Value]?
        switch args["session_ids"] {
        case .none, .some(.null):
            many = nil
        case let .some(.array(values)):
            many = values
        case .some:
            throw MCPError.invalidParams("session_ids must be an array of session UUID strings.")
        }

        // Bare wait cursors have already been resolved through the caller's authority records.
        if single == nil, many == nil, case let .array(cursors)? = args["cursors"], !cursors.isEmpty {
            guard cursors.allSatisfy({ $0.objectValue?["session_id"]?.stringValue != nil }) else {
                throw MCPError.invalidParams(
                    "Resolved wait cursors must be {session_id, cursor} objects. "
                        + "Replay returned wait_cursor strings through agent_session_link wait."
                )
            }
            many = cursors.map { $0.objectValue?["session_id"] ?? .null }
        }
        switch (single, many) {
        case (nil, nil):
            throw MCPError.invalidParams("Provide exactly one of session_id or session_ids (wait may instead pass only cursors).")
        case (.some, .some):
            throw MCPError.invalidParams("session_id and session_ids are mutually exclusive.")
        case let (.some(raw), nil):
            guard let sessionID = UUID(uuidString: raw) else {
                throw MCPError.invalidParams("session_id must be a canonical session UUID.")
            }
            return TargetRequest(sessionIDs: [sessionID], isSingle: true)
        case let (nil, .some(values)):
            guard !values.isEmpty else {
                throw MCPError.invalidParams("session_ids must contain at least one session UUID.")
            }
            guard values.count <= DomainAgentSessionLinkAuthority.waitFanOutLimit else {
                throw MCPError.invalidParams(
                    "session_ids accepts at most \(DomainAgentSessionLinkAuthority.waitFanOutLimit) "
                        + "targets per call."
                )
            }
            var seen: Set<UUID> = []
            var sessionIDs: [UUID] = []
            sessionIDs.reserveCapacity(values.count)
            for value in values {
                guard let raw = AgentMCPToolHelpers.normalizedString(value),
                      let sessionID = UUID(uuidString: raw)
                else {
                    throw MCPError.invalidParams("session_ids entries must be canonical session UUIDs.")
                }
                guard seen.insert(sessionID).inserted else {
                    throw MCPError.invalidParams("session_ids must not contain duplicates.")
                }
                sessionIDs.append(sessionID)
            }
            return TargetRequest(sessionIDs: sessionIDs, isSingle: false)
        }
    }

    static func parsePredicate(_ value: Value?) throws -> DomainAgentSessionLinkWaitPredicate {
        guard let raw = AgentMCPToolHelpers.normalizedString(value)?.lowercased() else {
            return .change
        }
        guard let predicate = DomainAgentSessionLinkWaitPredicate(rawValue: raw) else {
            throw MCPError.invalidParams("until must be change, idle, or sendable.")
        }
        return predicate
    }

    static func parseDirection(_ value: Value?) throws -> AgentSessionLinkReadDirectionInput {
        guard let raw = AgentMCPToolHelpers.normalizedString(value)?.lowercased() else {
            return .tail
        }
        guard let direction = AgentSessionLinkReadDirectionInput(rawValue: raw) else {
            throw MCPError.invalidParams("from must be tail or start.")
        }
        return direction
    }

    /// Cursor map for a wait. Single-target waits use `cursor`; multi-target waits use `cursors`.
    static func parseWaitCursors(
        _ args: [String: Value],
        request: TargetRequest
    ) throws -> [UUID: String] {
        let single = AgentMCPToolHelpers.normalizedString(args["cursor"])
        var entries: [Value]?
        switch args["cursors"] {
        case .none, .some(.null):
            entries = nil
        case let .some(.array(values)):
            entries = values
        case .some:
            throw MCPError.invalidParams("cursors must be an array of returned wait_cursor strings or {session_id, cursor} objects.")
        }
        guard single == nil || entries == nil else {
            throw MCPError.invalidParams("cursor and cursors are mutually exclusive.")
        }
        if let single {
            guard request.isSingle, let sessionID = request.sessionIDs.first else {
                throw MCPError.invalidParams("Use cursors with session_ids; cursor applies to session_id.")
            }
            return [sessionID: single]
        }
        guard let entries else { return [:] }
        let requested = Set(request.sessionIDs)
        var result: [UUID: String] = [:]
        for entry in entries {
            guard case let .object(fields) = entry,
                  let rawSessionID = AgentMCPToolHelpers.normalizedString(fields["session_id"]),
                  let sessionID = UUID(uuidString: rawSessionID),
                  let cursor = AgentMCPToolHelpers.normalizedString(fields["cursor"])
            else {
                throw MCPError.invalidParams("cursors entries require session_id and cursor strings.")
            }
            guard requested.contains(sessionID) else {
                throw MCPError.invalidParams(
                    "cursors contains \(sessionID.uuidString), which is not in session_ids."
                )
            }
            guard result.updateValue(cursor, forKey: sessionID) == nil else {
                throw MCPError.invalidParams("cursors must not repeat a session_id.")
            }
        }
        return result
    }

    static func parseInt(_ value: Value?) -> Int? {
        switch value {
        case let .int(intValue):
            intValue
        case let .double(doubleValue):
            // Out-of-`Int`-range JSON numerals arrive here, not in `.int`; saturate rather than trap
            // so the budget clamps at the call sites decide the effective value.
            AgentMCPToolHelpers.saturatingInt(fromDouble: doubleValue)
        case let .string(raw):
            Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            nil
        }
    }

    func validateAllowedKeys(
        _ args: [String: Value],
        op: String,
        allowed: Set<String>
    ) throws {
        for key in args.keys.sorted() where !allowed.contains(key) {
            throw MCPError.invalidParams(
                "agent_session_link \(op) does not support '\(key)'. "
                    + "Supported fields: \(allowed.sorted().joined(separator: ", "))."
            )
        }
    }

    static let listKeys: Set<String> = ["op", "cursor", "max_items"]
    static let pollKeys: Set<String> = ["op", "session_id", "session_ids"]
    static let waitKeys: Set<String> = [
        "op", "session_id", "session_ids", "cursor", "cursors", "until", "timeout_seconds"
    ]
    static let readKeys: Set<String> = [
        "op", "session_id", "cursor", "from", "max_items", "max_output_bytes"
    ]
    static let sendKeys: Set<String> = [
        "op", "session_id", "message", "idempotency_key", "workflow_id", "workflow_name",
        "delivery", "replace_pending"
    ]
    static let cancelPendingSendKeys: Set<String> = ["op", "session_id", "idempotency_key"]
    /// Deliberately no text field: the provider command is fixed by RepoPrompt, so there is nothing
    /// a caller could phrase, and no `session_ids`, queue, or workflow form either.
    static let compactKeys: Set<String> = ["op", "session_id", "idempotency_key"]
    static let setWaitingOnKeys: Set<String> = ["op", "summary", "clear"]
    /// `clear` is shared with `set_waiting_on` and `duration_seconds` belongs to nothing else: the two
    /// are mutually exclusive, which this schema shape cannot express and the service enforces.
    static let snoozeAutoWakeKeys: Set<String> = ["op", "session_id", "duration_seconds", "clear"]
    static let requestAttentionKeys: Set<String> = ["op", "observer_session_id"]
    static let messageOverseerKeys: Set<String> = ["op", "message", "observer_session_id"]
    /// The same answer fields `agent_run respond` accepts, minus `amendment` and workflow selection:
    /// an observer may not amend exec policy or start a workflow on another session's behalf.
    static let respondKeys: Set<String> = [
        "op", "session_id", "interaction_id", "response", "answers", "skip", "content", "meta"
    ]
    /// Deliberately no workflow, delivery mode, or queue flag: a steer is one instruction delivered
    /// now, into whatever the target is doing, under its own current settings.
    static let steerKeys: Set<String> = ["op", "session_id", "message", "idempotency_key"]
    static let setModelKeys: Set<String> = ["op", "session_id", "model_id"]
    static let createLaneKeys: Set<String> = [
        "op", "idempotency_key", "role", "model_id", "session_name", "workspace", "message",
        "workflow_id", "workflow_name"
    ]
    static let retireLaneKeys: Set<String> = ["op", "session_id"]
    static let stopKeys: Set<String> = ["op", "session_id", "idempotency_key"]
    // The caller still comes only from server-owned run routing. `observer_session_id` is a selector
    // over that caller's exact inbound grants, never a caller identity or an authority claim.

    // MARK: - Denials

    /// Uniform denial for a named-but-unauthorized target.
    ///
    /// It is deliberately identical whether the UUID is unknown, belongs to an unrelated live
    /// session, or names a link that was just revoked, so a caller cannot probe for existence.
    nonisolated static func denialError(targetSessionID: UUID?) -> MCPError {
        guard let targetSessionID else {
            return MCPError.invalidParams("No active session link for one or more requested sessions. If your own session just reloaded or rebound, refresh `list` once; an old target ID is not authority.")
        }
        return MCPError.invalidParams("No active session link for '\(targetSessionID.uuidString)'. If your own session just reloaded or rebound, refresh `list` once; an old target ID is not authority.")
    }

    /// Denial for a caller that holds no oversight authority at all.
    static let unavailableError = MCPError.invalidParams(
        "agent_session_link is not available for this session on this exact route. From a supported Agent Mode session, call become_overseer with the exact target session_id and optional message to request one target-scoped approval and automatic preparation/link/dispatch without another user turn. session_admin scope_status lists operations and current grants when available. Activation alone grants no target authority."
    )

    static func outboundOperationUnavailableError(_ operation: String) -> MCPError {
        MCPError.invalidParams(
            "agent_session_link \(operation) requires an active outbound oversight link for this exact session."
        )
    }

    /// Uniform inverse denial. It never says whether the selector exists, is stale, or belongs to an
    /// observer that has another live incarnation.
    static let requestAttentionDeniedError = MCPError.invalidParams(
        "No active inbound session link authorizes request_attention for this exact session."
    )
    static let messageOverseerDeniedError = MCPError.invalidParams(
        "No active inbound session link authorizes message_overseer for this exact session."
    )

    static func error(
        for failure: AgentSessionLinkRuntimeBridge.AuthorizationFailure,
        targetSessionID: UUID?
    ) -> MCPError {
        switch failure {
        case .denied:
            denialError(targetSessionID: targetSessionID)
        case .shuttingDown:
            MCPError.internalError("RepoPrompt is shutting down.")
        case .managementNotGranted:
            // Only management operations can produce this, and they render it as a structured
            // result before reaching here. Anywhere else it keeps the ordinary denial.
            denialError(targetSessionID: targetSessionID)
        }
    }

    /// Snooze routing failures, mapped so only the one a caller can act on is distinguishable.
    ///
    /// A lane that is no longer the current generation reuses the ordinary indistinguishable denial,
    /// exactly as every other target-bearing operation does: "revoked between authorization and
    /// mutation" and "never linked" must read the same.
    static func error(
        for failure: AgentSessionLinkAutoWakeSnoozeFailure,
        targetSessionID: UUID?
    ) -> MCPError {
        switch failure {
        case .observerUnavailable:
            unavailableError
        case .staleReference:
            denialError(targetSessionID: targetSessionID)
        case .laneNotEffectivelySelected:
            MCPError.invalidParams(
                "Auto-wake snooze requires this outbound lane to be currently selected."
            )
        case .shuttingDown:
            MCPError.internalError("RepoPrompt is shutting down.")
        }
    }
}
