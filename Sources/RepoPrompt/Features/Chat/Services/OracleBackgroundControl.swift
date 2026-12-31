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
    struct ScopedQueryContext {
        let query: OracleBackgroundInvocationRegistry.QueryIdentity
        let group: OracleGroupDocument
        let member: OracleGroupMember
        let provenance: OracleBackgroundExecution
        let settledLaneOutcome: OracleLaneResultStatus?
    }

    struct QuerySnapshot {
        let outcome: OracleMessageFinalizationOutcome?
        let finalized: Bool
        let text: String?
    }

    let store: DomainOracleConversationStore
    let projectionMatches: (OracleGroupDocument, _ provenance: OracleBackgroundExecution, _ caller: OracleBackgroundCaller) async -> Bool
    let querySnapshot: (OracleBackgroundInvocationRegistry.QueryIdentity, OracleBackgroundCaller) async -> QuerySnapshot
    let scopedQuerySnapshot: ((ScopedQueryContext, OracleBackgroundCaller) async -> QuerySnapshot)?
    let recoverStandalone: (OracleBackgroundInvocationRegistry.SingleHandle, OracleBackgroundCaller) async -> ChatDataService.StandaloneRecovery
    let resolveOwnedStandaloneChatID: (String, OracleBackgroundCaller) async -> UUID?

    init(
        store: DomainOracleConversationStore,
        projectionMatches: @escaping (OracleGroupDocument, OracleBackgroundExecution, OracleBackgroundCaller) async -> Bool,
        querySnapshot: @escaping (OracleBackgroundInvocationRegistry.QueryIdentity, OracleBackgroundCaller) async -> QuerySnapshot,
        scopedQuerySnapshot: ((ScopedQueryContext, OracleBackgroundCaller) async -> QuerySnapshot)? = nil,
        recoverStandalone: @escaping (OracleBackgroundInvocationRegistry.SingleHandle, OracleBackgroundCaller) async -> ChatDataService.StandaloneRecovery = { _, _ in .notFound },
        resolveOwnedStandaloneChatID: @escaping (String, OracleBackgroundCaller) async -> UUID? = { _, _ in nil }
    ) {
        self.store = store
        self.projectionMatches = projectionMatches
        self.querySnapshot = querySnapshot
        self.scopedQuerySnapshot = scopedQuerySnapshot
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
        } else { ["op", "oracle_group_id", "oracle_turn_id", "chat_id", "include_finished", "page"] }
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
        let pageRequest = cancel ? nil : try OracleLogPage.parseCollectRequest(
            args: args, groupID: groupID, turnID: turnID, chatID: chatID, singleChatID: singleChatID
        )
        guard let caller, caller.isCurrent else {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.unsupported, reason: "session")
                : Self.backgroundEnvelope(.unsupported, reason: "session")
        }
        if let singleChatID, let turnID {
            return try await controlStandaloneBackground(
                .init(chatID: singleChatID, turnID: turnID.rawValue),
                caller: caller,
                cancel: cancel,
                pageRequest: pageRequest,
                rawArgs: args
            )
        }
        if groupID == nil, chatID == nil {
            return backgroundList(caller: caller, includeFinished: includeFinished)
        }
        let canonicalOwner = try OracleConversationOwner.appTab(workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID)
        var document: OracleGroupDocument?
        let beforeLoad = backgroundRegistry.awarenessVersion(for: caller.owner).generation
        do {
            if cancel {
                if let groupID { document = try await store.load(groupID: groupID, owner: canonicalOwner) }
                else if let chatID { document = try await store.load(member: OracleMemberLookup(publicChatID: chatID), owner: canonicalOwner) }
                else { document = nil }
            } else {
                if let groupID { document = try await store.loadLogSnapshot(.group(groupID), owner: canonicalOwner) }
                else if let chatID { document = try await store.loadLogSnapshot(.member(OracleMemberLookup(publicChatID: chatID)), owner: canonicalOwner) }
                else { document = nil }
            }
            // A completed worker can publish, release its claim and be evicted during the load.
            // Reload only this target once; uncertainty must not masquerade as interruption.
            if document?.turns.last?.state == .prepared,
               backgroundRegistry.awarenessVersion(for: caller.owner).generation != beforeLoad,
               let id = document?.group.id
            {
                let beforeReload = backgroundRegistry.awarenessVersion(for: caller.owner).generation
                document = cancel
                    ? try await store.load(groupID: id, owner: canonicalOwner)
                    : try await store.loadLogSnapshot(.group(id), owner: canonicalOwner)
                if document?.turns.last?.state == .prepared,
                   backgroundRegistry.awarenessVersion(for: caller.owner).generation != beforeReload
                {
                    return pageRequest != nil
                        ? Self.pagedBackgroundFailure(.unavailable, caller: caller)
                        : Self.backgroundEnvelope(.unavailable, caller: caller)
                }
            }
        } catch OraclePersistenceError.ownerMismatch {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        } catch OraclePersistenceError.ambiguousMemberAlias {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        } catch {
            guard caller.isCurrent else {
                return pageRequest != nil
                    ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                    : Self.backgroundEnvelope(.notFound, caller: caller)
            }
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.unavailable, caller: caller)
                : Self.backgroundEnvelope(.unavailable, caller: caller)
        }
        guard caller.isCurrent, let document,
              let turn = turnID.flatMap({ id in document.turns.first { $0.id == id } }) ?? (turnID == nil ? document.turns.last : nil),
              let provenance = turn.backgroundExecution,
              provenance.agentSessionID == caller.owner.binding.sessionID,
              await projectionMatches(document, provenance, caller),
              caller.isCurrent
        else {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        }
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
        if let pageRequest {
            return try await pagedGroupCollect(
                document: document,
                turn: turn,
                reference: reference,
                current: current,
                caller: caller,
                selectedChatID: chatID,
                pageRequest: pageRequest,
                rawArgs: args
            )
        }
        if turn.state == .terminal {
            return try await backgroundTerminalValue(document: document, turn: turn, reference: reference, caller: caller)
        }
        if current?.groupStatus != nil {
            return try await backgroundReloadPublished(reference: reference, caller: caller)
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
        let extracted = await extractLiveGroupLanes(
            document: document,
            reference: reference,
            current: current,
            caller: caller,
            memberIndices: Array(reference.members.indices)
        )
        guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
        let latest = backgroundRegistry.snapshot(for: caller.owner).invocations.first { $0.reference == reference }
        if latest?.groupStatus != nil || latest?.phase.isLive != true {
            return try await backgroundReloadPublished(reference: reference, caller: caller)
        }
        var lanes: [Value] = []
        var unavailable = false
        for item in extracted {
            if item.unavailable { unavailable = true }
            var lane = Self.backgroundLane(item.member, status: item.status)
            lane["answer_ready"] = .bool(item.answerReady)
            lane["partial"] = .bool(item.partial)
            lane["truncated"] = .bool(false)
            if let text = item.text {
                if item.partial { lane["error"] = .object(["partial_response": .string(text)]) }
                else { lane["response"] = .string(text) }
            }
            lanes.append(.object(lane))
        }
        let actions = await Self.buildGroupCollectActions(
            groupID: document.group.id.rawValue,
            turnID: turn.id.rawValue,
            lanes: extracted
        )
        guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
        let postHashLatest = backgroundRegistry.snapshot(for: caller.owner).invocations.first { $0.reference == reference }
        if postHashLatest?.groupStatus != nil || postHashLatest?.phase.isLive != true {
            return try await backgroundReloadPublished(reference: reference, caller: caller)
        }
        var object = Self.backgroundIdentity(reference, caller: caller)
        object["status"] = .string(postHashLatest?.phase == .cancelling ? "cancelling" : "running")
        object["mode"] = .string(turn.input.mode.rawValue)
        object["chat_id"] = .string(reference.members[0].publicChatID)
        object["lanes"] = .array(lanes)
        if !actions.isEmpty { object["actions"] = .array(actions) }
        if unavailable, case let .object(envelope) = Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) { object.merge(envelope) { _, new in new } }
        return .object(object)
    }

    private struct ExtractedLaneSource {
        let member: OracleGroupMember
        let status: String
        let answerReady: Bool
        let partial: Bool
        let source: OracleLogPage.SourceKind?
        let text: String?
        let unavailable: Bool
    }

    private func queryLaneSnapshot(
        query: OracleBackgroundInvocationRegistry.QueryIdentity,
        document: OracleGroupDocument,
        member: OracleGroupMember,
        provenance: OracleBackgroundExecution,
        settledLaneOutcome: OracleLaneResultStatus?,
        caller: OracleBackgroundCaller
    ) async -> QuerySnapshot {
        if let scopedQuerySnapshot {
            let context = ScopedQueryContext(
                query: query,
                group: document,
                member: member,
                provenance: provenance,
                settledLaneOutcome: settledLaneOutcome
            )
            return await scopedQuerySnapshot(context, caller)
        }
        return await querySnapshot(query, caller)
    }

    private func extractLiveGroupLanes(
        document: OracleGroupDocument,
        reference: OracleBackgroundInvocationRegistry.Reference,
        current: OracleBackgroundInvocationRegistry.Snapshot,
        caller: OracleBackgroundCaller,
        memberIndices: [Int]
    ) async -> [ExtractedLaneSource] {
        var results: [ExtractedLaneSource] = []
        results.reserveCapacity(memberIndices.count)
        for index in memberIndices {
            let member = reference.members[index]
            let settledOutcome = current.laneOutcomes[index]
            var status = settledOutcome?.rawValue ?? "running"
            var response: String?
            var partial = false
            var unavailable = false
            if let query = current.queries[index] {
                let snapshot = await queryLaneSnapshot(
                    query: query,
                    document: document,
                    member: member,
                    provenance: reference.provenance,
                    settledLaneOutcome: settledOutcome,
                    caller: caller
                )
                let outcome = snapshot.outcome
                if case .providerCompleted? = outcome, snapshot.finalized {
                    status = "completed"
                    response = snapshot.text
                    if response?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                        unavailable = true
                        response = nil
                    }
                } else if let outcome {
                    if case .cancelled = outcome { status = "cancelled" } else { status = "failed" }
                    response = snapshot.text
                    partial = response?.isEmpty == false
                } else if status == "completed" {
                    unavailable = true
                }
            } else if status == "completed" {
                unavailable = true
            }
            let answerReady = status == "completed" && response != nil
            let source: OracleLogPage.SourceKind? = if answerReady {
                .response
            } else if partial, response != nil {
                .partialResponse
            } else {
                nil
            }
            results.append(ExtractedLaneSource(
                member: member,
                status: status,
                answerReady: answerReady,
                partial: partial,
                source: source,
                text: source != nil ? response : nil,
                unavailable: unavailable
            ))
        }
        return results
    }

    private static func extractTerminalGroupLanes(
        document: OracleGroupDocument,
        turn: OracleTurnRecord,
        memberIndices: [Int]
    ) -> [ExtractedLaneSource] {
        memberIndices.map { index in
            let member = document.members[index]
            let laneResult = turn.results[index]
            let status = laneResult.status.rawValue
            if laneResult.status == .completed, let resp = laneResult.response {
                return ExtractedLaneSource(
                    member: member, status: status, answerReady: true, partial: false,
                    source: .response, text: resp, unavailable: false
                )
            } else if let partial = laneResult.error?.partialResponse, !partial.isEmpty {
                return ExtractedLaneSource(
                    member: member, status: status, answerReady: false, partial: true,
                    source: .partialResponse, text: partial, unavailable: false
                )
            } else {
                return ExtractedLaneSource(
                    member: member, status: status, answerReady: false, partial: false,
                    source: nil, text: nil, unavailable: false
                )
            }
        }
    }

    private struct GroupCollectActionSeed {
        let laneIndex: Int
        let memberID: UUID
        let publicChatID: String
        let source: OracleLogPage.SourceKind
        let status: String
        let text: String
    }

    private static func buildGroupCollectActions(
        groupID: UUID,
        turnID: UUID,
        lanes: [ExtractedLaneSource]
    ) async -> [Value] {
        let seeds: [GroupCollectActionSeed] = lanes.compactMap { lane in
            guard let source = lane.source, let text = lane.text else { return nil }
            return GroupCollectActionSeed(
                laneIndex: lane.member.laneID.index,
                memberID: lane.member.memberID.rawValue,
                publicChatID: lane.member.publicChatID,
                source: source,
                status: lane.status,
                text: text
            )
        }
        return await Task.detached(priority: .userInitiated) {
            seeds.map { seed in
                let locator = OracleLogPage.makeAppBackgroundGroupLocator(
                    groupID: groupID,
                    laneIndex: seed.laneIndex,
                    memberID: seed.memberID,
                    publicChatID: seed.publicChatID,
                    turnID: turnID,
                    source: seed.source,
                    outcome: seed.status,
                    text: seed.text
                )
                return OracleLogPage.ActionEntry(
                    index: .laneIndex(seed.laneIndex),
                    role: .assistant,
                    source: seed.source,
                    totalBytes: seed.text.utf8.count,
                    nextActionArguments: [
                        "op": .string("collect"),
                        "oracle_group_id": .string(groupID.uuidString),
                        "oracle_turn_id": .string(turnID.uuidString),
                        "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                    ]
                ).toValue()
            }
        }.value
    }

    private static func exactPinnedRetryArguments(
        from rawArgs: [String: Value],
        pageRequest: OracleLogPage.CollectRequest
    ) -> [String: Value]? {
        guard case let .slice(locator?, _, _, _) = pageRequest else { return nil }
        _ = locator
        var copy = rawArgs.filter { !$0.key.hasPrefix("_") }
        copy["op"] = .string("collect")
        return copy
    }

    private static func pagedTargetIndices(
        members: [OracleGroupMember],
        selectedChatID: String?,
        pageRequest: OracleLogPage.CollectRequest
    ) -> [Int] {
        if case let .slice(locator?, _, _, _) = pageRequest,
           let laneIndex = locator.laneIndex,
           members.indices.contains(laneIndex)
        {
            return [laneIndex]
        }
        if let selectedChatID,
           let idx = members.firstIndex(where: { $0.publicChatID == selectedChatID })
        {
            return [idx]
        }
        return Array(members.indices)
    }

    private static func pagedDiscoveryLaneSummary(_ item: ExtractedLaneSource) -> Value {
        var lane: [String: Value] = [
            "lane_index": .int(item.member.laneID.index),
            "chat_id": .string(item.member.publicChatID),
            "status": .string(item.status),
            "answer_ready": .bool(item.answerReady),
            "partial": .bool(item.partial)
        ]
        if item.unavailable {
            lane["unavailable"] = .bool(true)
        }
        return .object(lane)
    }

    private static func buildPagedGroupDiscoveryObject(
        reference: OracleBackgroundInvocationRegistry.Reference,
        turn: OracleTurnRecord,
        caller: OracleBackgroundCaller,
        status: String,
        selectedChatID: String?,
        extracted: [ExtractedLaneSource],
        actions: [Value]
    ) throws -> Value {
        var object = Self.backgroundIdentity(reference, caller: caller)
        object["status"] = .string(status)
        object["mode"] = .string(turn.input.mode.rawValue)
        object["chat_id"] = .string(selectedChatID ?? reference.members[0].publicChatID)
        object["next_action"] = .null
        object["page"] = .object([
            "actions": .array(actions),
            "lanes": .array(extracted.map(Self.pagedDiscoveryLaneSummary))
        ])
        try OracleLogPage.verifyCompactEnvelopeFits(object)
        return .object(object)
    }

    private static func buildPagedGroupSlice(
        chosen: ExtractedLaneSource,
        document: OracleGroupDocument,
        turn: OracleTurnRecord,
        reference: OracleBackgroundInvocationRegistry.Reference,
        caller: OracleBackgroundCaller,
        locator: OracleLogPage.BodyLocator?,
        offset: Int,
        maxBytes: Int,
        explicitMaxBytes: Bool
    ) async throws -> [String: Value]? {
        guard let source = chosen.source, let text = chosen.text else { return nil }
        let groupID = document.group.id.rawValue
        let turnID = turn.id.rawValue
        var baseFields = Self.backgroundIdentity(reference, caller: caller)
        baseFields["chat_id"] = .string(chosen.member.publicChatID)
        baseFields["lane_index"] = .int(chosen.member.laneID.index)
        baseFields["mode"] = .string(turn.input.mode.rawValue)
        baseFields["status"] = .string(chosen.status)
        baseFields["answer_ready"] = .bool(chosen.answerReady)
        baseFields["partial"] = .bool(chosen.partial)
        let nextBaseArgs: [String: Value] = [
            "op": .string("collect"),
            "oracle_group_id": .string(groupID.uuidString),
            "oracle_turn_id": .string(turnID.uuidString)
        ]
        let chosenLaneIndex = chosen.member.laneID.index
        let chosenMemberID = chosen.member.memberID.rawValue
        let chosenPublicChatID = chosen.member.publicChatID
        let chosenStatus = chosen.status
        return try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
            let expected = OracleLogPage.makeAppBackgroundGroupLocator(
                groupID: groupID,
                laneIndex: chosenLaneIndex,
                memberID: chosenMemberID,
                publicChatID: chosenPublicChatID,
                turnID: turnID,
                source: source,
                outcome: chosenStatus,
                text: text
            )
            if let locator, expected != locator {
                throw MCPError.invalidParams("Paged background lane changed; run fresh discovery with page:{}.")
            }
            return try OracleLogPage.sliceBody(
                text: text, locator: expected, role: .assistant, source: source, outcome: chosenStatus,
                offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes,
                baseFields: baseFields,
                extraPageFields: ["lane_index": .int(chosenLaneIndex)],
                nextActionBaseArguments: nextBaseArgs
            )
        }.value
    }

    private static func selectPagedSliceLane(
        extracted: [ExtractedLaneSource],
        hasExplicitTarget: Bool,
        reference: OracleBackgroundInvocationRegistry.Reference,
        caller: OracleBackgroundCaller,
        retryArgs: [String: Value]?
    ) throws -> (lane: ExtractedLaneSource?, failure: Value?) {
        if hasExplicitTarget {
            guard let single = extracted.first else {
                return (nil, pagedBackgroundFailure(.notFound, caller: caller))
            }
            guard single.source != nil, single.text != nil else {
                let transient = single.status == "running" || single.status == "cancelling" || single.unavailable
                return (nil, pagedBackgroundFailure(.unavailable, reference: reference, caller: caller, retryArguments: transient ? retryArgs : nil))
            }
            return (single, nil)
        }
        let recoverable = extracted.filter { $0.source != nil && $0.text != nil }
        if recoverable.isEmpty {
            return (nil, pagedBackgroundFailure(.unavailable, reference: reference, caller: caller, retryArguments: retryArgs))
        }
        guard recoverable.count == 1, let single = recoverable.first else {
            throw MCPError.invalidParams("Multiple recoverable lanes exist; pass chat_id or page.id from page:{}.")
        }
        return (single, nil)
    }

    private func revalidateLiveGroupOrRespond(
        reference: OracleBackgroundInvocationRegistry.Reference,
        baseline: OracleBackgroundInvocationRegistry.Snapshot,
        baselineVersion: (epoch: UUID?, generation: UInt64),
        checkedLaneIndices: [Int],
        caller: OracleBackgroundCaller,
        pageRequest: OracleLogPage.CollectRequest,
        selectedChatID: String?,
        rawArgs: [String: Value],
        retryArgs: [String: Value]?
    ) async throws -> (latest: OracleBackgroundInvocationRegistry.Snapshot?, response: Value?) {
        guard caller.isCurrent else {
            return (nil, Self.pagedBackgroundFailure(.notFound, caller: caller))
        }
        let ownerSnapshot = backgroundRegistry.snapshot(for: caller.owner)
        guard let latest = ownerSnapshot.invocations.first(where: { $0.reference == reference }),
              latest.groupStatus == nil, latest.phase.isLive
        else {
            let reloaded = try await backgroundReloadPublished(
                reference: reference, caller: caller, pageRequest: pageRequest,
                selectedChatID: selectedChatID, rawArgs: rawArgs
            )
            return (nil, reloaded)
        }
        let unchanged = ownerSnapshot.epoch == baselineVersion.epoch
            && ownerSnapshot.generation == baselineVersion.generation
            && checkedLaneIndices.allSatisfy { idx in
                latest.queries[idx] == baseline.queries[idx]
                    && latest.laneOutcomes[idx] == baseline.laneOutcomes[idx]
            }
        guard unchanged else {
            return (nil, Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller, retryArguments: retryArgs))
        }
        return (latest, nil)
    }

    private func pagedGroupCollect(
        document: OracleGroupDocument,
        turn: OracleTurnRecord,
        reference: OracleBackgroundInvocationRegistry.Reference,
        current: OracleBackgroundInvocationRegistry.Snapshot?,
        caller: OracleBackgroundCaller,
        selectedChatID: String?,
        pageRequest: OracleLogPage.CollectRequest,
        rawArgs: [String: Value]
    ) async throws -> Value {
        let retryArgs = Self.exactPinnedRetryArguments(from: rawArgs, pageRequest: pageRequest)
        if case let .slice(locator?, _, _, _) = pageRequest {
            guard let laneIndex = locator.laneIndex, document.members.indices.contains(laneIndex) else {
                throw MCPError.invalidParams("page.id lane index is out of bounds for this group.")
            }
            if let selectedChatID, document.members[laneIndex].publicChatID != selectedChatID {
                throw MCPError.invalidParams("page.id and chat_id refer to different group members.")
            }
        }
        let targetIndices = Self.pagedTargetIndices(
            members: document.members, selectedChatID: selectedChatID, pageRequest: pageRequest
        )

        if turn.state == .terminal {
            return try await pagedTerminalGroupCollect(
                document: document, turn: turn, reference: reference, caller: caller,
                selectedChatID: selectedChatID, targetIndices: targetIndices, pageRequest: pageRequest
            )
        }
        if current?.groupStatus != nil {
            return try await backgroundReloadPublished(
                reference: reference, caller: caller, pageRequest: pageRequest,
                selectedChatID: selectedChatID, rawArgs: rawArgs
            )
        }
        guard let current, current.phase.isLive else {
            if current?.phase == .orphaned {
                return Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            return Self.pagedBackgroundFailure(.interrupted, reference: reference, caller: caller)
        }

        let baselineVersion = backgroundRegistry.awarenessVersion(for: caller.owner)
        let extracted = await extractLiveGroupLanes(
            document: document, reference: reference, current: current, caller: caller, memberIndices: targetIndices
        )
        let checkedIndices = extracted.map(\.member.laneID.index)
        let initialCheck = try await revalidateLiveGroupOrRespond(
            reference: reference, baseline: current, baselineVersion: baselineVersion,
            checkedLaneIndices: checkedIndices, caller: caller, pageRequest: pageRequest,
            selectedChatID: selectedChatID, rawArgs: rawArgs, retryArgs: retryArgs
        )
        if let early = initialCheck.response { return early }

        switch pageRequest {
        case .discover:
            let actions = await Self.buildGroupCollectActions(
                groupID: document.group.id.rawValue, turnID: turn.id.rawValue, lanes: extracted
            )
            let postHash = try await revalidateLiveGroupOrRespond(
                reference: reference, baseline: current, baselineVersion: baselineVersion,
                checkedLaneIndices: checkedIndices, caller: caller, pageRequest: pageRequest,
                selectedChatID: selectedChatID, rawArgs: rawArgs, retryArgs: retryArgs
            )
            if let early = postHash.response { return early }
            return try Self.buildPagedGroupDiscoveryObject(
                reference: reference, turn: turn, caller: caller,
                status: postHash.latest?.phase == .cancelling ? "cancelling" : "running",
                selectedChatID: selectedChatID, extracted: extracted, actions: actions
            )

        case let .slice(locator, offset, maxBytes, explicitMaxBytes):
            let selection = try Self.selectPagedSliceLane(
                extracted: extracted, hasExplicitTarget: locator != nil || selectedChatID != nil,
                reference: reference, caller: caller, retryArgs: retryArgs
            )
            guard let chosen = selection.lane else {
                return selection.failure ?? Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            guard let response = try await Self.buildPagedGroupSlice(
                chosen: chosen, document: document, turn: turn, reference: reference, caller: caller,
                locator: locator, offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes
            ) else {
                return Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            let postHash = try await revalidateLiveGroupOrRespond(
                reference: reference, baseline: current, baselineVersion: baselineVersion,
                checkedLaneIndices: [chosen.member.laneID.index], caller: caller, pageRequest: pageRequest,
                selectedChatID: selectedChatID, rawArgs: rawArgs, retryArgs: retryArgs
            )
            return postHash.response ?? .object(response)
        }
    }

    private func pagedTerminalGroupCollect(
        document: OracleGroupDocument,
        turn: OracleTurnRecord,
        reference: OracleBackgroundInvocationRegistry.Reference,
        caller: OracleBackgroundCaller,
        selectedChatID: String?,
        targetIndices: [Int],
        pageRequest: OracleLogPage.CollectRequest
    ) async throws -> Value {
        guard let groupStatus = turn.status, turn.results.count == document.members.count else {
            return Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
        }
        let baselineEpoch = backgroundRegistry.awarenessVersion(for: caller.owner).epoch
        let extracted = Self.extractTerminalGroupLanes(document: document, turn: turn, memberIndices: targetIndices)
        switch pageRequest {
        case .discover:
            let actions = await Self.buildGroupCollectActions(
                groupID: document.group.id.rawValue, turnID: turn.id.rawValue, lanes: extracted
            )
            guard caller.isCurrent else { return Self.pagedBackgroundFailure(.notFound, caller: caller) }
            if let baselineEpoch, backgroundRegistry.awarenessVersion(for: caller.owner).epoch != baselineEpoch {
                return Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            return try Self.buildPagedGroupDiscoveryObject(
                reference: reference, turn: turn, caller: caller,
                status: groupStatus.rawValue, selectedChatID: selectedChatID, extracted: extracted, actions: actions
            )

        case let .slice(locator, offset, maxBytes, explicitMaxBytes):
            let selection = try Self.selectPagedSliceLane(
                extracted: extracted, hasExplicitTarget: locator != nil || selectedChatID != nil,
                reference: reference, caller: caller, retryArgs: nil
            )
            guard let chosen = selection.lane else {
                return selection.failure ?? Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            guard let response = try await Self.buildPagedGroupSlice(
                chosen: chosen, document: document, turn: turn, reference: reference, caller: caller,
                locator: locator, offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes
            ) else {
                return Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            guard caller.isCurrent else { return Self.pagedBackgroundFailure(.notFound, caller: caller) }
            if let baselineEpoch, backgroundRegistry.awarenessVersion(for: caller.owner).epoch != baselineEpoch {
                return Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
            }
            return .object(response)
        }
    }

    private func backgroundReloadPublished(
        reference: OracleBackgroundInvocationRegistry.Reference,
        caller: OracleBackgroundCaller,
        pageRequest: OracleLogPage.CollectRequest? = nil,
        selectedChatID: String? = nil,
        rawArgs: [String: Value] = [:]
    ) async throws -> Value {
        let retryArgs = pageRequest.flatMap { Self.exactPinnedRetryArguments(from: rawArgs, pageRequest: $0) }
        do {
            let owner = try OracleConversationOwner.appTab(workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID)
            guard let groupID = reference.groupID else {
                return pageRequest != nil
                    ? Self.pagedBackgroundFailure(.unavailable, caller: caller)
                    : Self.backgroundEnvelope(.unavailable, caller: caller)
            }
            let loaded = try await store.loadLogSnapshot(.group(groupID), owner: owner)
            guard caller.isCurrent else {
                return pageRequest != nil
                    ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                    : Self.backgroundEnvelope(.notFound, caller: caller)
            }
            guard let document = loaded,
                  let turn = document.turns.first(where: { $0.id == reference.turnID }),
                  turn.backgroundExecution == reference.provenance,
                  await projectionMatches(document, reference.provenance, caller),
                  caller.isCurrent
            else {
                return pageRequest != nil
                    ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                    : Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller)
            }
            guard turn.state == .terminal else {
                return pageRequest != nil
                    ? Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller, retryArguments: retryArgs)
                    : Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller)
            }
            if let pageRequest {
                let targetIndices = Self.pagedTargetIndices(
                    members: document.members, selectedChatID: selectedChatID, pageRequest: pageRequest
                )
                return try await pagedTerminalGroupCollect(
                    document: document,
                    turn: turn,
                    reference: reference,
                    caller: caller,
                    selectedChatID: selectedChatID,
                    targetIndices: targetIndices,
                    pageRequest: pageRequest
                )
            }
            return try await backgroundTerminalValue(document: document, turn: turn, reference: reference, caller: caller)
        } catch let error as MCPError {
            throw error
        } catch OraclePersistenceError.ownerMismatch, OraclePersistenceError.ambiguousMemberAlias {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        } catch {
            guard caller.isCurrent else {
                return pageRequest != nil
                    ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                    : Self.backgroundEnvelope(.notFound, caller: caller)
            }
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.unavailable, reference: reference, caller: caller)
                : Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller)
        }
    }

    private func backgroundTerminalValue(document: OracleGroupDocument, turn: OracleTurnRecord, reference: OracleBackgroundInvocationRegistry.Reference, caller: OracleBackgroundCaller) async throws -> Value {
        guard let status = turn.status, turn.results.count == document.members.count else { return Self.backgroundEnvelope(.unavailable, reference: reference, caller: caller) }
        let result = try OracleGroupResult(groupID: document.group.id, status: status, oracleResults: turn.results, warnings: turn.warnings)
        let extracted = Self.extractTerminalGroupLanes(document: document, turn: turn, memberIndices: Array(document.members.indices))
        let actions = await Self.buildGroupCollectActions(
            groupID: document.group.id.rawValue,
            turnID: turn.id.rawValue,
            lanes: extracted
        )
        guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
        var object = OracleConversationExecution.oracleGroupValue(result, mode: turn.input.mode.rawValue, tabContext: nil, reconciliationGuidance: GlobalSettingsStore.shared.effectiveAgentModelsProfile(workspaceID: caller.owner.workspaceID).oracleReconciliationGuidance)
        object.merge(Self.backgroundIdentity(reference, caller: caller)) { _, new in new }
        if !actions.isEmpty { object["actions"] = .array(actions) }
        return .object(object)
    }

    private func standaloneLiveCollectResponse(
        _ item: OracleBackgroundInvocationRegistry.Snapshot,
        handle: OracleBackgroundInvocationRegistry.SingleHandle,
        caller: OracleBackgroundCaller,
        pageRequest: OracleLogPage.CollectRequest?,
        retryArgs: [String: Value]?
    ) async throws -> Value {
        if let pageRequest {
            return try await pagedStandaloneLiveSnapshot(
                item, handle: handle, caller: caller, pageRequest: pageRequest, retryArgs: retryArgs
            )
        }
        var object = Self.standaloneBackgroundSnapshot(item, caller: caller, includeAnswer: true)
        if case .settled = item.phase, case let .completed(answer, _)? = item.singleOutcome {
            let action = await Self.buildStandaloneCollectAction(
                chatID: handle.chatID, turnID: handle.turnID,
                source: .answer, outcome: "completed", text: answer
            )
            guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
            guard let latest = backgroundRegistry.singleSnapshot(handle, owner: caller.owner),
                  case .settled = latest.phase,
                  case let .completed(latestAnswer, _)? = latest.singleOutcome,
                  latestAnswer.utf8.elementsEqual(answer.utf8)
            else {
                return Self.backgroundEnvelope(.unavailable, caller: caller)
            }
            object["actions"] = .array([action])
        }
        return .object(object)
    }

    private func controlStandaloneBackground(
        _ handle: OracleBackgroundInvocationRegistry.SingleHandle,
        caller: OracleBackgroundCaller,
        cancel: Bool,
        pageRequest: OracleLogPage.CollectRequest? = nil,
        rawArgs: [String: Value] = [:]
    ) async throws -> Value {
        let registry = backgroundRegistry
        let retryArgs = pageRequest.flatMap { Self.exactPinnedRetryArguments(from: rawArgs, pageRequest: $0) }
        if let item = registry.singleSnapshot(handle, owner: caller.owner) {
            if !cancel {
                return try await standaloneLiveCollectResponse(
                    item, handle: handle, caller: caller, pageRequest: pageRequest, retryArgs: retryArgs
                )
            }
            guard item.phase.isLive else { return Self.backgroundEnvelope(.notRunning, reference: item.reference, caller: caller) }
            guard (try? registry.cancel(owner: caller.owner, reference: item.reference)) == true else {
                return Self.backgroundEnvelope(.notFound, caller: caller)
            }
            return Self.backgroundEnvelope(.cancelling, reference: item.reference, caller: caller)
        }
        if cancel { return Self.backgroundEnvelope(.notFound, caller: caller) }
        if let owner = registry.singleReservation(chatID: handle.chatID), owner != caller.owner {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        }
        if registry.hasSingleReservation(handle) {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.unavailable, caller: caller, retryArguments: retryArgs)
                : Self.backgroundEnvelope(.unavailable, caller: caller)
        }
        let saved = await recoverStandalone(handle, caller)
        guard caller.isCurrent else {
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        }
        if let item = registry.singleSnapshot(handle, owner: caller.owner) {
            return try await standaloneLiveCollectResponse(
                item, handle: handle, caller: caller, pageRequest: pageRequest, retryArgs: retryArgs
            )
        }
        let identity: [String: Value] = [
            "chat_id": .string(handle.chatID.uuidString),
            "oracle_turn_id": .string(handle.turnID.uuidString),
            "answer_ready": .bool(false),
            "backend": .string("app"),
            "context_id": .string(caller.owner.binding.tabID.uuidString),
            "agent_session_id": .string(caller.owner.binding.sessionID.uuidString)
        ]
        switch saved {
        case .notFound:
            return pageRequest != nil
                ? Self.pagedBackgroundFailure(.notFound, caller: caller)
                : Self.backgroundEnvelope(.notFound, caller: caller)
        case .interrupted:
            if pageRequest != nil {
                guard case var .object(failure) = Self.pagedBackgroundFailure(.interrupted, caller: caller) else { preconditionFailure() }
                failure["chat_id"] = .string(handle.chatID.uuidString)
                failure["oracle_turn_id"] = .string(handle.turnID.uuidString)
                failure["answer_ready"] = .bool(false)
                return .object(failure)
            }
            guard case var .object(result) = Self.backgroundEnvelope(.interrupted, caller: caller) else { preconditionFailure() }
            result.merge(["chat_id": .string(handle.chatID.uuidString), "oracle_turn_id": .string(handle.turnID.uuidString), "answer_ready": .bool(false)]) { _, value in value }
            return .object(result)
        case let .saved(text):
            if let pageRequest {
                return try await pagedStandaloneSource(
                    handle: handle,
                    source: .savedText,
                    outcome: "recovered",
                    text: text,
                    baseFields: identity.merging([
                        "status": .string("recovered"),
                        "partial": .bool(false),
                        "message": .string("Saved assistant text; completion is unverified.")
                    ]) { _, new in new },
                    caller: caller,
                    pageRequest: pageRequest
                )
            }
            let action = await Self.buildStandaloneCollectAction(
                chatID: handle.chatID, turnID: handle.turnID,
                source: .savedText, outcome: "recovered", text: text
            )
            guard caller.isCurrent else { return Self.backgroundEnvelope(.notFound, caller: caller) }
            let result: [String: Value] = [
                "chat_id": .string(handle.chatID.uuidString),
                "oracle_turn_id": .string(handle.turnID.uuidString),
                "answer_ready": .bool(false),
                "status": .string("recovered"),
                "saved_text": .string(text),
                "message": .string("Saved assistant text; completion is unverified."),
                "actions": .array([action])
            ]
            return .object(result)
        }
    }

    private func pagedStandaloneLiveSnapshot(
        _ item: OracleBackgroundInvocationRegistry.Snapshot,
        handle: OracleBackgroundInvocationRegistry.SingleHandle,
        caller: OracleBackgroundCaller,
        pageRequest: OracleLogPage.CollectRequest,
        retryArgs: [String: Value]?
    ) async throws -> Value {
        if case .settled = item.phase, case let .completed(answer, saved)? = item.singleOutcome {
            var baseFields = Self.standaloneBackgroundSnapshot(item, caller: caller, includeAnswer: false)
            baseFields["partial"] = .bool(false)
            if !saved {
                baseFields["message"] = .string("Final save failed; recovery after restart may be unavailable.")
            }
            return try await pagedStandaloneSource(
                handle: handle,
                source: .answer,
                outcome: "completed",
                text: answer,
                baseFields: baseFields,
                caller: caller,
                pageRequest: pageRequest,
                revalidateRetained: { [backgroundRegistry] in
                    guard let latest = backgroundRegistry.singleSnapshot(handle, owner: caller.owner),
                          case .settled = latest.phase,
                          case let .completed(latestAnswer, _)? = latest.singleOutcome
                    else {
                        return false
                    }
                    return latestAnswer.utf8.elementsEqual(answer.utf8)
                }
            )
        }
        let status = switch item.phase {
        case .preparing, .awaitingHandoff, .running: "running"
        case .cancelling: "cancelling"
        case .orphaned: "unavailable"
        case .settled:
            switch item.singleOutcome {
            case .cancelled: "cancelled"
            default: "unavailable"
            }
        }
        if case .discover = pageRequest {
            var result = Self.standaloneBackgroundSnapshot(item, caller: caller, includeAnswer: false)
            result["next_action"] = .null
            result["page"] = .object([
                "actions": .array([]),
                "unavailable": .array([.object(["row": .int(0), "status": .string(status)])])
            ])
            try OracleLogPage.verifyCompactEnvelopeFits(result)
            return .object(result)
        }
        let isTransient = item.phase.isLive
        return Self.pagedBackgroundFailure(
            .unavailable,
            reference: item.reference,
            caller: caller,
            retryArguments: isTransient ? retryArgs : nil
        )
    }

    private func pagedStandaloneSource(
        handle: OracleBackgroundInvocationRegistry.SingleHandle,
        source: OracleLogPage.SourceKind,
        outcome: String,
        text: String,
        baseFields: [String: Value],
        caller: OracleBackgroundCaller,
        pageRequest: OracleLogPage.CollectRequest,
        revalidateRetained: (@MainActor () -> Bool)? = nil
    ) async throws -> Value {
        switch pageRequest {
        case .discover:
            let action = await Self.buildStandaloneCollectAction(
                chatID: handle.chatID, turnID: handle.turnID,
                source: source, outcome: outcome, text: text
            )
            guard caller.isCurrent else { return Self.pagedBackgroundFailure(.notFound, caller: caller) }
            if let revalidateRetained, !revalidateRetained() {
                return Self.pagedBackgroundFailure(.unavailable, caller: caller)
            }
            var result = baseFields
            result["next_action"] = .null
            result["page"] = .object(["actions": .array([action])])
            try OracleLogPage.verifyCompactEnvelopeFits(result)
            return .object(result)

        case let .slice(locator, offset, maxBytes, explicitMaxBytes):
            let chatID = handle.chatID
            let turnID = handle.turnID
            let nextBaseArgs: [String: Value] = [
                "op": .string("collect"),
                "chat_id": .string(chatID.uuidString),
                "oracle_turn_id": .string(turnID.uuidString)
            ]
            let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                let expected = OracleLogPage.makeAppBackgroundStandaloneLocator(
                    chatID: chatID, turnID: turnID, source: source, outcome: outcome, text: text
                )
                if let locator, expected != locator {
                    throw MCPError.invalidParams("Paged background answer changed; run fresh discovery with page:{}.")
                }
                return try OracleLogPage.sliceBody(
                    text: text, locator: expected, role: .assistant, source: source, outcome: outcome,
                    offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes,
                    baseFields: baseFields, nextActionBaseArguments: nextBaseArgs
                )
            }.value
            guard caller.isCurrent else { return Self.pagedBackgroundFailure(.notFound, caller: caller) }
            if let revalidateRetained, !revalidateRetained() {
                return Self.pagedBackgroundFailure(.unavailable, caller: caller)
            }
            return .object(response)
        }
    }

    private static func buildStandaloneCollectAction(
        chatID: UUID,
        turnID: UUID,
        source: OracleLogPage.SourceKind,
        outcome: String,
        text: String
    ) async -> Value {
        await Task.detached(priority: .userInitiated) {
            let locator = OracleLogPage.makeAppBackgroundStandaloneLocator(
                chatID: chatID, turnID: turnID, source: source, outcome: outcome, text: text
            )
            return OracleLogPage.ActionEntry(
                index: .row(0),
                role: .assistant,
                source: source,
                totalBytes: text.utf8.count,
                nextActionArguments: [
                    "op": .string("collect"),
                    "chat_id": .string(chatID.uuidString),
                    "oracle_turn_id": .string(turnID.uuidString),
                    "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                ]
            ).toValue()
        }.value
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

    static func pagedBackgroundFailure(
        _ code: OracleBackgroundContract.ResultCode,
        reference: OracleBackgroundInvocationRegistry.Reference? = nil,
        caller: OracleBackgroundCaller? = nil,
        reason: String? = nil,
        retryArguments: [String: Value]? = nil
    ) -> Value {
        var object: [String: Value] = [
            "status": .string(code.status),
            "code": .string("oracle_background_" + code.rawValue),
            "message": .string(code.message)
        ]
        if let caller {
            object.merge([
                "backend": .string("app"),
                "context_id": .string(caller.owner.binding.tabID.uuidString),
                "agent_session_id": .string(caller.owner.binding.sessionID.uuidString)
            ]) { _, new in new }
            if let reference { object.merge(backgroundIdentity(reference, caller: caller)) { _, new in new } }
        }
        if let reason { object["reason"] = .string(reason) }
        if let retryArguments {
            object["next_action"] = .object([
                "tool": .string(MCPWindowToolName.oracleChatLog),
                "arguments": .object(retryArguments)
            ])
        }
        return .object(object)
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
