import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

/// One self-only MCP surface. Caller authority comes exclusively from server-owned run routing and
/// the immutable registration-time run attempt; tool arguments cannot name a target.
@MainActor
struct AgentSelfMCPToolService {
    typealias RequestMetadata = MCPRequestMetadata
    typealias Endpoint = DomainAgentSessionLinkEndpointIdentity
    typealias ObserverEndpointResolver = AgentSessionTargetOperationGuard.ObserverEndpointResolver

    enum Admission {
        case scheduled(AgentSelfCompactAttempt)
        case duplicate(requestID: UUID, status: AgentSelfCompactStatus?)
        case blocked(reason: String)
        case noteTooLong(byteCount: Int, maximum: Int, basis: String)
        case unavailable
    }

    let captureRequestMetadata: () async -> MCPRequestMetadata
    let requireTargetWindow: () throws -> WindowState
    let resolveObserverEndpoint: ObserverEndpointResolver
    let captureCallOrigin: () -> AgentSelfMCPCallOrigin?
    let enterNoop: (WindowState, AgentSelfMCPCallOrigin, UUID, Bool) -> Void
    let acceptNoop: (WindowState, AgentSelfMCPCallOrigin, Endpoint?, UUID) -> Void
    let readSelf: (WindowState, Endpoint, AgentSelfMCPCallOrigin) -> AgentSelfContextSnapshot?
    let scheduleCompact: (WindowState, Endpoint, AgentSelfMCPCallOrigin, String, String) async -> Admission
    var resolveWakeRoute: (MCPRequestMetadata, AgentSelfMCPCallOrigin) async -> WakeRoute? = { _, _ in nil }
    var isToolEnabled: () -> Bool = { ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSelf) }

    #if DEBUG
        var testBeforeWakeMutation: (() async -> Void)?
    #endif

    struct WakeRoute {
        let runtime: AgentSessionLinkExecutionRuntime
        let isCurrent: @MainActor () -> Bool
    }

    static let unavailableError = MCPError.invalidParams(
        "self_compact is available only to the calling Agent Mode session with a resolved live binding; no target selector grants access."
    )

    /// Ordinary host policy has already admitted this Agent Mode caller. This result acknowledges
    /// every body call, including stale/ineligible/duplicate declarations; only the ledger decides
    /// quietness. Schema, disabled-tool and transport failures remain in the normal host envelope.
    func executeNoop(args: [String: Value]) async throws -> Value {
        let origin = captureCallOrigin()
        let context = MCPInvocationContextBridge.current
        let window = try requireTargetWindow()
        if let origin, let context {
            enterNoop(window, origin, context.invocationID, args.isEmpty)
        }
        let metadata = await captureRequestMetadata()
        let endpoint = await AgentSessionTargetOperationGuard.resolveObserverEndpoint(
            metadata: metadata, targetWindow: window, resolveObserverEndpoint: resolveObserverEndpoint
        )
        if let origin, let context {
            acceptNoop(window, origin, window.isClosing ? nil : endpoint, context.invocationID)
        }
        return AgentSelfNoopTool.acknowledgement
    }

    nonisolated static let invalidWakePatchDetail = "Use at least one supported wake setting and only picker values."

    nonisolated static func parseWakePatch(_ args: [String: Value]) -> (Bool?, Int?, Bool?, Int?)? {
        var autoWake: Bool?, routine: Int?, keepAlive: Bool?, keepAliveSeconds: Int?
        guard !args.isEmpty else { return nil }
        for (key, value) in args {
            switch (key, value) {
            case let ("auto_wake_on_updates", .bool(enabled)): autoWake = enabled
            case let ("keep_alive_enabled", .bool(enabled)): keepAlive = enabled
            case let ("routine_interval_seconds", .int(seconds)) where seconds == 0 || AgentSessionLinkRoutineWakeInterval.optionsSeconds.contains(seconds):
                routine = seconds
            case let ("keep_alive_interval_seconds", .int(seconds)) where AgentSessionLinkPeriodicWakeInterval.optionsSeconds.contains(seconds):
                keepAliveSeconds = seconds
            default: return nil
            }
        }
        return (autoWake, routine, keepAlive, keepAliveSeconds)
    }

    func configureWake(
        args: [String: Value], settings: GlobalSettingsStore? = nil,
        authority: DomainAgentSessionLinkAuthority = AgentSessionLinkRuntimeBridge.sharedLinkAuthority
    ) async throws -> Value {
        #if DEBUG
            let beforeMutation = testBeforeWakeMutation
        #else
            let beforeMutation: (() async -> Void)? = nil
        #endif
        return try await Self.configureWake(
            args: args,
            captureCallOrigin: captureCallOrigin,
            captureRequestMetadata: captureRequestMetadata,
            resolveWakeRoute: resolveWakeRoute,
            settings: settings,
            authority: authority,
            beforeMutation: beforeMutation
        )
    }

    static func configureWake(
        args: [String: Value],
        captureCallOrigin: () -> AgentSelfMCPCallOrigin?,
        captureRequestMetadata: () async -> MCPRequestMetadata,
        resolveWakeRoute: (MCPRequestMetadata, AgentSelfMCPCallOrigin) async -> WakeRoute?,
        settings: GlobalSettingsStore? = nil,
        authority: DomainAgentSessionLinkAuthority = AgentSessionLinkRuntimeBridge.sharedLinkAuthority,
        beforeMutation: (() async -> Void)? = nil
    ) async throws -> Value {
        let denied: Value = .object([
            "result": .string("not_allowed"), "detail": .string("Wake settings are not available to this caller.")
        ])
        let settings = settings ?? GlobalSettingsStore.shared
        guard settings.allowsSelfWakeConfiguration(), let origin = captureCallOrigin() else { return denied }
        guard let (autoWake, routine, keepAlive, keepAliveSeconds) = Self.parseWakePatch(args) else {
            throw MCPError.invalidParams(Self.invalidWakePatchDetail)
        }
        let endpoint = origin.endpoint
        guard endpoint.hasResolvedPersistentBinding else { return denied }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        let changesAutoWake = autoWake != nil || routine != nil
        let outbound = changesAutoWake
            ? await authority.outboundGrantCommit(observerEndpoint: endpoint) : nil
        let metadata = await captureRequestMetadata()
        guard let route = await resolveWakeRoute(metadata, origin) else { return denied }
        if let beforeMutation { await beforeMutation() }
        let runtime = route.runtime
        guard !Task.isCancelled, !bridge.isFrozenForShutdown, route.isCurrent(),
              let session = origin.matchingSession(endpoint: endpoint, lookup: { runtime.sessions[$0] }, observerEndpoint: {
                  runtime.agentSessionLinkObserverEndpoint(tabID: $0)
              }), session.parentSessionID == nil, session.runState == .running, !session.terminalCommitInProgress,
              session.hasLoadedPersistedState,
              let command = runtime.admit(endpoint: endpoint), command.writer.session === session, command.isCurrent,
              settings.allowsSelfWakeConfiguration(),
              ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.selfConfigureWake)
        else { return denied }
        let routineSelection = routine.map {
            AgentSessionLinkRoutineWakeInterval.pickerSelection($0, retaining: session.oversight.routineWakeIntervalSeconds)
        }
        func mutate() -> [String: Value] {
            AgentSessionLinkExecutionRuntime.writeWakeSettings(
                session, autoWake: autoWake, routine: routineSelection, keepAlive: keepAlive, keepAliveSeconds: keepAliveSeconds
            )
        }
        let changed: [String: Value]
        if changesAutoWake, bridge.overseerBootstrapState(for: endpoint)?.activation == nil {
            guard let committed = outbound?.withLiveGrant(mutate) else { return denied }
            changed = committed
        } else {
            changed = mutate()
        }
        runtime.publishWakeSettings(changed, for: endpoint, session: session, owner: command.writer.scope)
        if changed["auto_wake_on_updates"] != nil {
            await bridge.refreshWakeSettingsProjection(for: endpoint)
        }
        var result: [String: Value] = ["result": .string("applied"), "changed": .object(changed)]
        if !changed.isEmpty {
            result["persistence"] = .string("requested")
        }
        return .object(result)
    }

    struct LiveSelf {
        let read: () -> AgentSelfContextSnapshot?
        let compact: (_ note: String, _ key: String) async -> Admission
    }

    func execute(args: [String: Value]) async throws -> Value {
        try await Self.execute(args: args, isEnabled: isToolEnabled) {
            // Capture the registration-time attempt before the first suspension.
            guard let origin = captureCallOrigin() else { throw Self.unavailableError }
            let metadata = await captureRequestMetadata()
            let window = try requireTargetWindow()
            guard !window.isClosing,
                  let endpoint = await AgentSessionTargetOperationGuard.resolveObserverEndpoint(
                      metadata: metadata, targetWindow: window, resolveObserverEndpoint: resolveObserverEndpoint
                  ), endpoint == origin.endpoint, endpoint.hasResolvedPersistentBinding
            else { throw Self.unavailableError }
            return LiveSelf(
                read: { readSelf(window, endpoint, origin) },
                compact: { await scheduleCompact(window, endpoint, origin, $0, $1) }
            )
        }
    }

    static func execute(
        args: [String: Value], isEnabled: () -> Bool, resolveSelf: () async throws -> LiveSelf
    ) async throws -> Value {
        guard isEnabled() else { throw MCPError.invalidParams("self_compact is disabled.") }
        guard let op = AgentMCPToolHelpers.normalizedString(args["op"])?.lowercased() else {
            throw MCPError.invalidParams("self_compact op is required: context or compact.")
        }
        let allowed: Set<String> = switch op {
        case "context": ["op"]
        case "compact": ["op", "note", "idempotency_key"]
        default: throw MCPError.invalidParams("Unknown self_compact op '\(op)'.")
        }
        for key in args.keys.sorted() where !allowed.contains(key) {
            throw MCPError.invalidParams("self_compact \(op) does not support '\(key)'.")
        }
        let caller = try await resolveSelf()
        switch op {
        case "context":
            guard let snapshot = caller.read() else { throw Self.unavailableError }
            return .object([
                "result": .string("ok"),
                "context": AgentSessionLinkResponseRenderer.contextLoadValue(snapshot.context),
                "self_compact": Self.statusValue(snapshot.selfCompact)
            ])
        case "compact":
            guard case let .string(note)? = args["note"] else {
                throw MCPError.invalidParams("self_compact compact note is required as a string.")
            }
            guard let snapshot = caller.read() else { throw Self.unavailableError }
            let bytes: Int
            switch AgentSessionSelfCompactNotePolicy.validation(of: note, maximum: nil) {
            case let .valid(byteCount): bytes = byteCount
            case .empty: throw MCPError.invalidParams("self_compact compact note must not be empty or whitespace-only.")
            case let .tooLong(byteCount, maximum):
                let limit = AgentSessionSelfCompactNotePolicy.noteLimit(windowTokens: snapshot.context?.windowTokens)
                throw Self.noteTooLongError(byteCount: byteCount, maximum: maximum, basis: limit.basis)
            case .invalidScalar:
                throw MCPError.invalidParams("self_compact compact note contains a disallowed control character.")
            }
            guard case let .string(key)? = args["idempotency_key"],
                  AgentSessionSelfCompactNotePolicy.idempotencyKeyIsValid(key),
                  !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw MCPError.invalidParams("self_compact compact idempotency_key is required (1...200 UTF-8 bytes).")
            }
            let admission = await caller.compact(note, key)
            switch admission {
            case let .scheduled(attempt):
                return .object([
                    "result": .string("scheduled"),
                    "request_id": .string(attempt.id.uuidString),
                    "provider": attempt.admittedSupport.map { .string($0.rawValue) } ?? .null,
                    "note_bytes": .int(bytes),
                    "duplicate": .bool(false),
                    "phase": .string(attempt.phase.rawValue),
                    "guidance": .string("No compaction has run yet; finish this turn normally. Do not park in wait_for_next_user_instruction or send a verification prompt.")
                ])
            case let .duplicate(requestID, status):
                return .object([
                    "result": .string(status?.phase == nil ? "settled" : "scheduled"),
                    "request_id": .string(requestID.uuidString),
                    "duplicate": .bool(true),
                    "self_compact": Self.statusValue(status),
                    "detail": .string("Identical retry of the active request or latest retained settlement; no new compaction was scheduled. Only these retained records are deduplicated.")
                ])
            case let .blocked(reason):
                return .object([
                    "result": .string("blocked"),
                    "reason": .string(reason),
                    "detail": .string(Self.blockedDetail(for: reason))
                ])
            case let .noteTooLong(byteCount, maximum, basis):
                throw Self.noteTooLongError(byteCount: byteCount, maximum: maximum, basis: basis)
            case .unavailable:
                throw Self.unavailableError
            }
        default:
            preconditionFailure("Validated self_compact operation")
        }
    }

    private static func noteTooLongError(byteCount: Int, maximum: Int, basis: String) -> MCPError {
        .invalidParams("self_compact compact note is \(byteCount) UTF-8 bytes; maximum \(maximum) for this session (\(basis)).")
    }

    private static func blockedDetail(for reason: String) -> String {
        switch reason {
        case "idempotency_conflict":
            "This key belongs to a different note in the active request or latest settlement. Use a fresh key; older keys are not retained for deduplication."
        case "compact_already_pending":
            "Another compact request is active. Deduplication covers only the active request and latest settlement; retry that request with its original key and note."
        case "not_supported":
            "RepoPrompt-driven compaction requires Claude Code, Codex, or a live ACP session advertising /compact."
        case "no_provider_session":
            "No live provider conversation is bound to this session."
        case "pending_interaction":
            "Resolve the pending prompt, approval, elicitation, or review before compacting."
        case "persistence_pending":
            "Durable session state is still being written; retry after it settles."
        case "persistence_indeterminate":
            "Durable session state could not be confirmed; no compaction was dispatched."
        case "session_not_exclusive":
            "Exclusive durable ownership could not be confirmed; compaction is refused."
        case "busy":
            "This session is not dispatchable now; retry after the turn settles."
        default:
            "Compaction was not scheduled."
        }
    }

    static func statusValue(_ status: AgentSelfCompactStatus?) -> Value {
        guard let status else { return .null }
        var value: [String: Value] = [
            "request_id": status.requestID.map { .string($0.uuidString) } ?? .null,
            "phase": status.phase.map { .string($0) } ?? .null,
            "outcome": status.outcome.map { .string($0.rawValue) } ?? .null,
            "completion_verified": status.completionVerified.map { .bool($0) } ?? .null,
            "note_delivery": status.noteDelivery.map { .string($0.rawValue) } ?? .null,
            "recovery_note": status.recoveryNote.map { .string($0) } ?? .null
        ]
        var details: [String] = []
        if status.phase == AgentSelfCompactAttempt.Phase.acpSettling.rawValue {
            details.append("ACP /compact may still be running; the note waits for a safe settle boundary.")
        }
        if status.outcome == .completionUnverified {
            details.append("Compaction completion is not verified.")
        }
        if status.noteDelivery == .parked {
            details.append("The note will be prepended to the next ordinary send; do not issue a verification prompt.")
        }
        if status.noteDelivery == .deliveryUnknown {
            details.append("Note delivery is unknown and is not automatically retried.")
        }
        if status.outcome == .recoveryRequired {
            details.append("The interrupted note is retained for explicit recovery, not automatically sent.")
        }
        if !details.isEmpty {
            value["detail"] = .string(details.joined(separator: " "))
        }
        return .object(value)
    }
}
