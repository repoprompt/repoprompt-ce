import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@MainActor
struct OracleBackgroundCaller {
    let owner: OracleBackgroundInvocationRegistry.Owner
    let runID: UUID
    let validate: @MainActor () -> Bool
    let bindingIsCurrent: @MainActor () -> Bool
    let admitsStart: @MainActor () -> Bool
    let installStopOwner: @MainActor () -> Bool
    let settled: @MainActor @Sendable () -> Void
    var isCurrent: Bool {
        validate()
    }
}

@MainActor
struct OracleBackgroundControl {
    struct QuerySnapshot {
        let outcome: OracleMessageFinalizationOutcome?
        let finalized: Bool
        let text: String?
    }

    let store: DomainOracleConversationStore
    let projectionMatches: (OracleGroupDocument, _ provenance: OracleBackgroundExecution, _ caller: OracleBackgroundCaller) async -> Bool
    let querySnapshot: (OracleBackgroundInvocationRegistry.QueryIdentity, OracleBackgroundCaller) async -> QuerySnapshot
    let recoverStandalone: (OracleBackgroundInvocationRegistry.SingleHandle, OracleBackgroundCaller) async -> ChatDataService.StandaloneRecovery
    let resolveOwnedStandaloneChatID: (String, OracleBackgroundCaller) async -> UUID?

    init(
        store: DomainOracleConversationStore,
        projectionMatches: @escaping (OracleGroupDocument, OracleBackgroundExecution, OracleBackgroundCaller) async -> Bool,
        querySnapshot: @escaping (OracleBackgroundInvocationRegistry.QueryIdentity, OracleBackgroundCaller) async -> QuerySnapshot,
        recoverStandalone: @escaping (OracleBackgroundInvocationRegistry.SingleHandle, OracleBackgroundCaller) async -> ChatDataService.StandaloneRecovery = { _, _ in .notFound },
        resolveOwnedStandaloneChatID: @escaping (String, OracleBackgroundCaller) async -> UUID? = { _, _ in nil }
    ) {
        self.store = store
        self.projectionMatches = projectionMatches
        self.querySnapshot = querySnapshot
        self.recoverStandalone = recoverStandalone
        self.resolveOwnedStandaloneChatID = resolveOwnedStandaloneChatID
    }

    let askOracleToolName = MCPWindowToolName.askOracle
    let oracleChatLogToolName = MCPWindowToolName.oracleChatLog
    var backgroundRegistry: OracleBackgroundInvocationRegistry {
        .shared
    }

    struct Prepared {
        let isGrouped: Bool
        let existingGroup: OracleGroupID?
        let singleChatID: UUID?
        let historyIsOpen: @MainActor () -> Bool
        let execute: @MainActor @Sendable (OracleBackgroundInvocationRegistry.Job) async throws -> Void
    }

    func start(
        args: [String: Value],
        caller: OracleBackgroundCaller,
        invocationID: UUID,
        publicationHandoff: OracleBackgroundPublicationHandoff? = nil,
        prepare: () async throws -> Prepared
    ) async throws -> Value {
        guard caller.admitsStart() else { return OracleBackgroundControl.backgroundEnvelope(.unsupported, reason: "session") }
        let registry = backgroundRegistry
        do {
            if let rawChatID = args["chat_id"]?.stringValue,
               let busy = await standaloneBusyContinuation(rawChatID, caller: caller, includingForeground: true)
            {
                return busy
            }
            guard caller.admitsStart() else { return Self.backgroundEnvelope(.unsupported, reason: "session") }
            let prepared = try await prepare()
            guard caller.admitsStart() else { return OracleBackgroundControl.backgroundEnvelope(.unsupported, reason: "session") }
            if let group = prepared.existingGroup, let busy = authorizedLiveBackground(groupID: group, caller: caller) {
                return OracleBackgroundControl.backgroundEnvelope(.busy, reference: busy.reference, caller: caller)
            }
            if let chatID = prepared.singleChatID,
               let busy = standaloneBusy(chatID, caller: caller, includingForeground: true)
            {
                return busy
            }
            let admits: @MainActor @Sendable () -> Bool = { caller.admitsStart() && prepared.historyIsOpen() }
            guard admits() else { return OracleBackgroundControl.backgroundEnvelope(.busy, caller: caller) }
            guard caller.installStopOwner() else {
                return OracleBackgroundControl.backgroundEnvelope(.busy, caller: caller)
            }
            if registry.admissionIsClosed(for: caller.owner) {
                try registry.reopen(caller.owner, admissionIsCurrent: admits)
            }
            // Install only after preparation/validation, without a suspension before registry reservation.
            // A different binding's outstanding drain must never lose its session Stop pointer.
            let publication = publicationHandoff.map { handoff in
                OracleBackgroundInvocationRegistry.Publication(handoff) { @MainActor commit in
                    guard admits() else { throw CancellationError() }
                    try commit()
                }
            }
            let reference = try await registry.start(
                owner: caller.owner,
                runID: caller.runID,
                invocationID: invocationID,
                admissionIsCurrent: { admits() },
                settled: { @MainActor in caller.settled() },
                publication: publication,
                operation: prepared.execute
            )
            var receipt = OracleBackgroundControl.backgroundIdentity(reference, caller: caller)
            if case .single = reference.target {
                receipt["status"] = .string("running")
                return .object(receipt)
            }
            receipt.merge([
                "status": .string("running"), "chat_id": .string(reference.members[0].publicChatID),
                "oracle_count": .int(reference.members.count), "mode": args["mode"] ?? .string("chat"),
                "lanes": .array(reference.members.map { member in .object(OracleBackgroundControl.backgroundLane(member, status: "running")) })
            ]) { _, new in new }
            return .object(receipt)
        } catch let error as ChatToolError where error.code == .invalidParams { throw error }
        catch let error as OracleBackgroundInvocationRegistry.RegistryError {
            return OracleBackgroundControl.backgroundEnvelope(error == .limit ? .limit : error == .staleOwner ? .unsupported : error == .busy ? .busy : .unavailable, caller: caller, reason: error == .staleOwner ? "session" : nil)
        } catch is CancellationError { throw CancellationError() }
        catch OracleGroupClaimError.conflict { return await backgroundBusyAfterClaim(args: args, caller: caller) ?? OracleBackgroundControl.backgroundEnvelope(.busy, caller: caller) }
        catch { return OracleBackgroundControl.backgroundEnvelope(.unavailable, caller: caller) }
    }

    func backgroundBusyAfterClaim(args: [String: Value], caller: OracleBackgroundCaller?) async -> Value? {
        if let caller, let chatID = args["chat_id"]?.stringValue,
           let owner = try? OracleConversationOwner.appTab(workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID),
           let lookup = try? OracleMemberLookup(publicChatID: chatID),
           let group = try? await store.load(member: lookup, owner: owner),
           caller.isCurrent, let turn = group.turns.last, turn.state == .prepared, let provenance = turn.backgroundExecution,
           provenance.agentSessionID == caller.owner.binding.sessionID, provenance.agentRunID == caller.runID,
           await projectionMatches(group, provenance, caller)
        {
            let reference = OracleBackgroundInvocationRegistry.Reference(groupID: group.group.id, turnID: turn.id, members: group.members, provenance: provenance)
            return Self.backgroundEnvelope(.busy, reference: reference, caller: caller)
        }
        return nil
    }

    func authorizedLiveBackground(groupID: OracleGroupID, caller: OracleBackgroundCaller) -> OracleBackgroundInvocationRegistry.Snapshot? {
        backgroundRegistry.snapshot(for: caller.owner, includeFinished: false).invocations.first { $0.reference.groupID == groupID }
    }

    private func standaloneBusyContinuation(_ rawID: String, caller: OracleBackgroundCaller, includingForeground: Bool) async -> Value? {
        guard caller.isCurrent else { return nil }
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }
        if let chatID = UUID(uuidString: trimmedID) {
            // An exact reservation can already belong to this caller before the chat is saved.
            let reserved = standaloneBusy(chatID, caller: caller, includingForeground: false)
            if reserved != nil || !includingForeground { return reserved }
        }
        guard let chatID = await resolveOwnedStandaloneChatID(trimmedID, caller), caller.isCurrent else { return nil }
        return standaloneBusy(chatID, caller: caller, includingForeground: includingForeground)
    }

    private func standaloneBusy(_ chatID: UUID, caller: OracleBackgroundCaller, includingForeground: Bool) -> Value? {
        if let owner = backgroundRegistry.singleReservation(chatID: chatID) {
            guard owner == caller.owner else { return nil }
            return Self.backgroundEnvelope(.busy, reference: backgroundRegistry.liveSingle(chatID: chatID, owner: caller.owner), caller: caller)
        }
        guard includingForeground,
              OracleHistoryAdmission.shared.activeTurn(for: chatID)?.workspaceID == caller.owner.workspaceID
        else { return nil }
        return Self.backgroundEnvelope(.busy, caller: caller)
    }

    func backgroundBusyContinuation(chatID: String, caller: OracleBackgroundCaller) async -> Value? {
        if let busy = await standaloneBusyContinuation(chatID, caller: caller, includingForeground: false) {
            return busy
        }
        guard let owner = try? OracleConversationOwner.appTab(workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID),
              let lookup = try? OracleMemberLookup(publicChatID: chatID),
              let group = try? await store.load(member: lookup, owner: owner),
              caller.isCurrent, let live = authorizedLiveBackground(groupID: group.group.id, caller: caller),
              live.reference.provenance.agentRunID == caller.runID, await projectionMatches(group, live.reference.provenance, caller)
        else { return nil }
        return Self.backgroundEnvelope(.busy, reference: live.reference, caller: caller)
    }

    func executeBackgroundOracleControl(args: [String: Value], caller: OracleBackgroundCaller?, cancel: Bool) async throws -> Value {
        let standaloneCancel = cancel && args["oracle_group_id"] == nil && args["chat_id"] != nil
        let allowed = if cancel {
            standaloneCancel ? ["op", "chat_id", "oracle_turn_id"] : ["op", "oracle_group_id", "oracle_turn_id"]
        } else { ["op", "oracle_group_id", "oracle_turn_id", "chat_id", "include_finished"] }
        let unsupported = args.keys.filter { !$0.hasPrefix("_") && !allowed.contains($0) }.sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams("\(cancel ? askOracleToolName : oracleChatLogToolName) only accepts: \(allowed.joined(separator: ", ")). Unsupported args: \(unsupported.joined(separator: ", "))")
        }
        let groupID = try OracleBackgroundContract.uuid(args, "oracle_group_id").map(OracleGroupID.init(rawValue:))
        let turnID = try OracleBackgroundContract.uuid(args, "oracle_turn_id").map(OracleTurnID.init(rawValue:))
        let includeFinished = try OracleBackgroundContract.boolean(args, "include_finished", default: true)
        let chatID: String?
        if let value = args["chat_id"] {
            guard let text = value.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw OracleBackgroundContract.invalid("chat_id", expected: "non-empty string") }
            chatID = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else { chatID = nil }
        let singleChatID = (groupID == nil && turnID.map { OracleBackgroundContract.isStandaloneTurnID($0.rawValue) } == true)
            ? chatID.flatMap(UUID.init(uuidString:)) : nil
        if standaloneCancel, singleChatID == nil {
            throw OracleBackgroundContract.invalidConstraint("cancel needs oracle_turn_id and full chat_id UUID")
        }
        if cancel, !standaloneCancel, groupID == nil || turnID == nil {
            throw OracleBackgroundContract.invalidConstraint("cancel needs both Oracle IDs")
        }
        if turnID != nil, groupID == nil, chatID == nil { throw OracleBackgroundContract.invalidConstraint("turn ID needs group ID or chat_id") }
        if args["include_finished"] != nil, groupID != nil || chatID != nil || turnID != nil { throw OracleBackgroundContract.invalidConstraint("include_finished needs no selector") }
        guard let caller, caller.isCurrent else {
            return Self.backgroundEnvelope(.unsupported, reason: "session")
        }
        if let singleChatID, let turnID {
            return await controlStandaloneBackground(.init(chatID: singleChatID, turnID: turnID.rawValue), caller: caller, cancel: cancel)
        }
        if groupID == nil, chatID == nil {
            return backgroundList(caller: caller, includeFinished: includeFinished)
        }
        let canonicalOwner = try OracleConversationOwner.appTab(workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID)
        var document: OracleGroupDocument?
        let beforeLoad = backgroundRegistry.awarenessVersion(for: caller.owner).generation
        do {
            if let groupID { document = try await store.load(groupID: groupID, owner: canonicalOwner) }
            else if let chatID { document = try await store.load(member: OracleMemberLookup(publicChatID: chatID), owner: canonicalOwner) }
            else { document = nil }
            // A completed worker can publish, release its claim and be evicted during the load.
            // Reload only this target once; uncertainty must not masquerade as interruption.
            if document?.turns.last?.state == .prepared,
               backgroundRegistry.awarenessVersion(for: caller.owner).generation != beforeLoad,
               let id = document?.group.id
            {
                let beforeReload = backgroundRegistry.awarenessVersion(for: caller.owner).generation
                document = try await store.load(groupID: id, owner: canonicalOwner)
                if document?.turns.last?.state == .prepared,
                   backgroundRegistry.awarenessVersion(for: caller.owner).generation != beforeReload
                {
                    return Self.backgroundEnvelope(.unavailable, caller: caller)
                }
            }
        } catch OraclePersistenceError.ownerMismatch { return Self.backgroundEnvelope(.notFound, caller: caller) }
        catch OraclePersistenceError.ambiguousMemberAlias { return Self.backgroundEnvelope(.notFound, caller: caller) }
        catch { return Self.backgroundEnvelope(.unavailable, caller: caller) }
        guard caller.isCurrent, let document,
              let turn = turnID.flatMap({ id in document.turns.first { $0.id == id } }) ?? (turnID == nil ? document.turns.last : nil),
              let provenance = turn.backgroundExecution,
              provenance.agentSessionID == caller.owner.binding.sessionID,
              await projectionMatches(document, provenance, caller)
        else { return Self.backgroundEnvelope(.notFound, caller: caller) }
        if let chatID, !document.members.contains(where: { $0.publicChatID == chatID }) {
            throw OracleBackgroundContract.invalidConstraint("group ID and chat_id must match")
        }
        let reference = OracleBackgroundInvocationRegistry.Reference(groupID: document.group.id, turnID: turn.id, members: document.members, provenance: provenance)
        let current = backgroundRegistry.snapshot(for: caller.owner).invocations.first { $0.reference == reference }
        if cancel {
            if turn.state != .terminal, current?.phase.isLive == true {
                guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
                do { _ = try backgroundRegistry.cancel(owner: caller.owner, reference: reference) }
                catch { return Self.backgroundEnvelope(.notFound, caller: caller) }
                return Self.backgroundEnvelope(.cancelling, reference: reference, caller: caller)
            }
            return Self.backgroundEnvelope(.notRunning, reference: reference, caller: caller)
        }
        if turn.state == .terminal {
            return try backgroundTerminalValue(document: document, turn: turn, reference: reference, caller: caller)
        }
        if current?.groupStatus != nil {
            return await backgroundReloadPublished(reference: reference, caller: caller)
        }
        guard let current, current.phase.isLive else {
            if current?.phase == .orphaned { return Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) }
            guard case var .object(interrupted) = Self.backgroundEnvelope(.interrupted, reference: reference, caller: caller) else { preconditionFailure() }
            interrupted["chat_id"] = .string(reference.members[0].publicChatID)
            interrupted["mode"] = .string(turn.input.mode.rawValue)
            interrupted["lanes"] = .array(reference.members.map { member in
                var lane = Self.backgroundLane(member, status: "interrupted")
                lane["answer_ready"] = .bool(false)
                lane["partial"] = .bool(false)
                lane["truncated"] = .bool(false)
                return .object(lane)
            })
            return .object(interrupted)
        }
        var lanes: [Value] = [], unavailable = false
        for member in reference.members {
            let index = member.laneID.index
            var status = current.laneOutcomes[index]?.rawValue ?? "running"
            var response: String?, partial = false
            if let query = current.queries[index] {
                let snapshot = await querySnapshot(query, caller)
                let outcome = snapshot.outcome
                if case .providerCompleted? = outcome, snapshot.finalized {
                    status = "completed"
                    response = snapshot.text
                    if response?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { unavailable = true
                        response = nil
                    }
                } else if let outcome {
                    if case .cancelled = outcome { status = "cancelled" } else { status = "failed" }
                    response = snapshot.text
                    partial = response?.isEmpty == false
                } else if status == "completed" { unavailable = true }
            } else if status == "completed" { unavailable = true }
            var lane = Self.backgroundLane(member, status: status)
            lane["answer_ready"] = .bool(status == "completed" && response != nil)
            lane["partial"] = .bool(partial)
            lane["truncated"] = .bool((response?.count ?? 0) > 8000)
            if let response {
                let text = String(response.prefix(8000))
                if partial { lane["error"] = .object(["partial_response": .string(text)]) }
                else { lane["response"] = .string(text) }
            }
            lanes.append(.object(lane))
        }
        guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
        let latest = backgroundRegistry.snapshot(for: caller.owner).invocations.first { $0.reference == reference }
        if latest?.groupStatus != nil || latest?.phase.isLive != true {
            return await backgroundReloadPublished(reference: reference, caller: caller)
        }
        var object = Self.backgroundIdentity(reference, caller: caller)
        object["status"] = .string(latest?.phase == .cancelling ? "cancelling" : "running")
        object["mode"] = .string(turn.input.mode.rawValue)
        object["chat_id"] = .string(reference.members[0].publicChatID)
        object["lanes"] = .array(lanes)
        if unavailable, case let .object(envelope) = Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) { object.merge(envelope) { _, new in new } }
        return .object(object)
    }

    private func backgroundReloadPublished(reference: OracleBackgroundInvocationRegistry.Reference, caller: OracleBackgroundCaller) async -> Value {
        do {
            let owner = try OracleConversationOwner.appTab(workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID)
            guard let groupID = reference.groupID else { return Self.backgroundEnvelope(.unavailable, caller: caller) }
            let loaded = try await store.load(groupID: groupID, owner: owner)
            guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
            guard let document = loaded, let turn = document.turns.first(where: { $0.id == reference.turnID }),
                  turn.backgroundExecution == reference.provenance,
                  await projectionMatches(document, reference.provenance, caller), turn.state == .terminal
            else { return Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) }
            return try backgroundTerminalValue(document: document, turn: turn, reference: reference, caller: caller)
        } catch { return Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) }
    }

    private func backgroundTerminalValue(document: OracleGroupDocument, turn: OracleTurnRecord, reference: OracleBackgroundInvocationRegistry.Reference, caller: OracleBackgroundCaller) throws -> Value {
        guard let status = turn.status, turn.results.count == document.members.count else { return Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) }
        let result = try OracleGroupResult(groupID: document.group.id, status: status, oracleResults: turn.results, warnings: turn.warnings)
        var object = OracleConversationExecution.oracleGroupValue(result, mode: turn.input.mode.rawValue, tabContext: nil, reconciliationGuidance: GlobalSettingsStore.shared.effectiveAgentModelsProfile(workspaceID: caller.owner.workspaceID).oracleReconciliationGuidance)
        object.merge(Self.backgroundIdentity(reference, caller: caller)) { _, new in new }
        return .object(object)
    }

    private func controlStandaloneBackground(
        _ handle: OracleBackgroundInvocationRegistry.SingleHandle, caller: OracleBackgroundCaller, cancel: Bool
    ) async -> Value {
        let registry = backgroundRegistry
        if let item = registry.singleSnapshot(handle, owner: caller.owner) {
            if !cancel { return .object(Self.standaloneBackgroundSnapshot(item, caller: caller, includeAnswer: true)) }
            guard item.phase.isLive else { return Self.backgroundEnvelope(.notRunning, reference: item.reference, caller: caller) }
            guard (try? registry.cancel(owner: caller.owner, reference: item.reference)) == true else {
                return Self.backgroundEnvelope(.notFound, caller: caller)
            }
            return Self.backgroundEnvelope(.cancelling, reference: item.reference, caller: caller)
        }
        if cancel { return Self.backgroundEnvelope(.notFound, caller: caller) }
        if let owner = registry.singleReservation(chatID: handle.chatID), owner != caller.owner {
            return Self.backgroundEnvelope(.notFound, caller: caller)
        }
        if registry.hasSingleReservation(handle) {
            return Self.backgroundEnvelope(.unavailable, caller: caller)
        }
        let saved = await recoverStandalone(handle, caller)
        guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
        if let item = registry.singleSnapshot(handle, owner: caller.owner) {
            return .object(Self.standaloneBackgroundSnapshot(item, caller: caller, includeAnswer: true))
        }
        let identity: [String: Value] = ["chat_id": .string(handle.chatID.uuidString), "oracle_turn_id": .string(handle.turnID.uuidString), "answer_ready": .bool(false)]
        switch saved {
        case .notFound:
            return Self.backgroundEnvelope(.notFound, caller: caller)
        case .interrupted:
            guard case var .object(result) = Self.backgroundEnvelope(.interrupted, caller: caller) else { preconditionFailure() }
            result.merge(identity) { _, value in value }
            return .object(result)
        case let .saved(text):
            var result = identity
            result["status"] = .string("recovered")
            result["saved_text"] = .string(text)
            result["message"] = .string("Saved assistant text; completion is unverified.")
            return .object(result)
        }
    }

    private static func standaloneBackgroundSnapshot(
        _ item: OracleBackgroundInvocationRegistry.Snapshot, caller: OracleBackgroundCaller, includeAnswer: Bool
    ) -> [String: Value] {
        var result = backgroundIdentity(item.reference, caller: caller)
        result["answer_ready"] = .bool(false)
        switch item.phase {
        case .preparing, .awaitingHandoff, .running: result["status"] = .string("running")
        case .cancelling: result["status"] = .string("cancelling")
        case .orphaned: result["status"] = .string("unavailable")
        case .settled:
            switch item.singleOutcome {
            case let .completed(answer, saved):
                result["status"] = .string("completed")
                result["answer_ready"] = .bool(true)
                if includeAnswer { result["answer"] = .string(answer) }
                if !saved { result["message"] = .string("Final save failed; recovery after restart may be unavailable.") }
            case .cancelled: result["status"] = .string("cancelled")
            case .failed, nil:
                result["status"] = .string("unavailable")
                result["message"] = .string("Oracle did not complete this turn. Start a new call if needed.")
            }
        }
        return result
    }

    func backgroundList(caller: OracleBackgroundCaller, includeFinished: Bool) -> Value {
        let snapshot = backgroundRegistry.snapshot(for: caller.owner, includeFinished: includeFinished)
        let open = snapshot.invocations.filter(\.phase.isLive)
        let ready = open.reduce(0) { $0 + $1.laneOutcomes.values.count(where: { $0 == .completed }) }
        var object: [String: Value] = [
            "status": .string(snapshot.invocations.isEmpty ? "empty" : "listed"), "scope": .string("current_process"),
            "count": .int(snapshot.invocations.count), "open_count": .int(open.count), "answer_ready_count": .int(ready),
            "retention_limit": .int(OracleBackgroundInvocationRegistry.inactiveSessionLimit), "history_truncated": .bool(snapshot.historyTruncated),
            "backend": .string("app"), "context_id": .string(caller.owner.binding.tabID.uuidString), "agent_session_id": .string(caller.owner.binding.sessionID.uuidString),
            "turns": .array(snapshot.invocations.map { item in
                if case .single = item.reference.target {
                    return .object(Self.standaloneBackgroundSnapshot(item, caller: caller, includeAnswer: false))
                }
                var turn = Self.backgroundIdentity(item.reference, caller: caller)
                turn["status"] = .string(item.phase == .orphaned ? "unavailable" : item.phase == .cancelling ? "cancelling" : item.phase.isLive ? "running" : item.groupStatus?.rawValue ?? "unavailable")
                turn["lanes"] = .array(item.reference.members.map { member in
                    var lane = Self.backgroundLane(member, status: item.laneOutcomes[member.laneID.index]?.rawValue ?? (item.phase.isLive ? "running" : "interrupted"))
                    lane["answer_ready"] = .bool(item.phase.isLive && item.laneOutcomes[member.laneID.index] == .completed)
                    return .object(lane)
                })
                return .object(turn)
            })
        ]
        if snapshot.invocations.isEmpty {
            object["code"] = .string("oracle_background_empty")
            object["message"] = .string(OracleBackgroundContract.ResultCode.empty.message)
            object["next_action"] = .null
        }
        return .object(object)
    }

    static func backgroundLane(_ member: OracleGroupMember, status: String) -> [String: Value] {
        ["lane_index": .int(member.laneID.index), "chat_id": .string(member.publicChatID), "model_id": .string(member.model.modelID), "status": .string(status)]
    }

    static func backgroundIdentity(_ reference: OracleBackgroundInvocationRegistry.Reference, caller: OracleBackgroundCaller) -> [String: Value] {
        var identity: [String: Value] = [
            "oracle_turn_id": .string(reference.turnID.rawValue.uuidString),
            "agent_session_id": .string(reference.provenance.agentSessionID.uuidString),
            "agent_run_id": .string(reference.provenance.agentRunID.uuidString),
            "backend": .string("app"),
            "context_id": .string(caller.owner.binding.tabID.uuidString)
        ]
        switch reference.target {
        case let .grouped(id, _, _): identity["oracle_group_id"] = .string(id.rawValue.uuidString)
        case let .single(handle, mode):
            identity["chat_id"] = .string(handle.chatID.uuidString)
            identity["mode"] = .string(mode)
            identity["oracle_count"] = .int(1)
        }
        return identity
    }

    static func backgroundEnvelope(_ code: OracleBackgroundContract.ResultCode, reference: OracleBackgroundInvocationRegistry.Reference? = nil, caller: OracleBackgroundCaller? = nil, reason: String? = nil) -> Value {
        var object: [String: Value] = ["status": .string(code.status), "code": .string("oracle_background_" + code.rawValue), "message": .string(code.message), "next_action": .null]
        if let caller {
            object.merge(["backend": .string("app"), "context_id": .string(caller.owner.binding.tabID.uuidString), "agent_session_id": .string(caller.owner.binding.sessionID.uuidString)]) { _, new in new }
            if let reference { object.merge(backgroundIdentity(reference, caller: caller)) { _, new in new } }
        }
        if let reason { object["reason"] = .string(reason) }
        if [.busy, .notFound, .notRunning, .cancelling, .unavailable].contains(code) {
            var args: [String: Value] = ["op": .string("collect")]
            if let reference {
                switch reference.target {
                case let .grouped(id, _, _): args["oracle_group_id"] = .string(id.rawValue.uuidString)
                case let .single(handle, _): args["chat_id"] = .string(handle.chatID.uuidString)
                }
                args["oracle_turn_id"] = .string(reference.turnID.rawValue.uuidString)
            }
            object["next_action"] = .object(["tool": .string("oracle_chat_log"), "arguments": .object(args)])
        }
        return .object(object)
    }
}
