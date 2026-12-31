import Combine
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Storage is qualified by the admitted workspace, including its custom sidecar location.
/// The presenter observes completed writes and never supplies the conversation for a host send.
struct OracleConversationHistory {
    enum Change {
        case turnStarted(ChatSession, queryID: UUID, message: String, modelName: String, presenter: ObjectIdentifier?, cancel: @MainActor () -> Void)
        case turnProgress(sessionID: UUID, queryID: UUID, text: String, reasoning: String?)
        case turnFinished(sessionID: UUID, queryID: UUID)
        case saved(ChatSession)
        case group(OracleGroupDocument, invocationID: UUID?)
        case progress(OracleProgressEvent, OracleConversationOwner, invocationID: UUID)
        case groupLaneModel(OracleGroupMember, name: String, providerID: String?, groupID: OracleGroupID, owner: OracleConversationOwner, turnID: OracleTurnID, invocationID: UUID)
        case finished(invocationID: UUID)
    }

    @MainActor static let changes = PassthroughSubject<(UUID, Change), Never>()

    private struct ActiveTurn {
        let session: ChatSession
        let queryID: UUID
        let start: Change
        let cancel: @MainActor () -> Void
        var progress: Change?
        var saved: ChatSession?
    }

    private struct ActiveGroup {
        let workspaceID: UUID
        let document: OracleGroupDocument
        var laneProgress: [OracleLaneID: Change] = [:]
        var laneModels: [OracleLaneID: Change] = [:]
    }

    @MainActor private static var activeTurns: [UUID: ActiveTurn] = [:]
    @MainActor private static var activeGroups: [UUID: ActiveGroup] = [:]

    @MainActor
    static func cancelSingles(workspaceID: UUID) {
        for turn in activeTurns.values where turn.session.workspaceID == workspaceID && turn.session.oracleGroupID == nil {
            turn.cancel()
        }
    }

    @MainActor
    static func replay(workspaceID: UUID, receive: (Change) -> Void) {
        for (invocationID, group) in activeGroups where group.workspaceID == workspaceID {
            receive(.group(group.document, invocationID: invocationID))
            group.laneProgress.values.forEach(receive)
            group.laneModels.values.forEach(receive)
        }
        for turn in activeTurns.values where turn.session.workspaceID == workspaceID {
            receive(turn.start)
            if let progress = turn.progress { receive(progress) }
            if let saved = turn.saved { receive(.saved(saved)) }
        }
    }

    @MainActor
    func publish(_ change: Change) {
        switch change {
        case let .turnStarted(session, queryID, _, _, _, cancel):
            Self.activeTurns[session.id] = ActiveTurn(session: session, queryID: queryID, start: change, cancel: cancel)
        case let .turnProgress(sessionID, queryID, _, _):
            guard Self.activeTurns[sessionID]?.queryID == queryID else { return }
            Self.activeTurns[sessionID]?.progress = change
        case let .turnFinished(sessionID, queryID):
            guard Self.activeTurns[sessionID]?.queryID == queryID else { return }
            Self.activeTurns.removeValue(forKey: sessionID)
        case let .group(document, invocationID?):
            Self.activeGroups[invocationID] = ActiveGroup(workspaceID: workspace.id, document: document)
        case let .progress(event, _, id):
            if let lane = event.laneID, event.kind == .laneStarted || event.kind == .laneSettled {
                Self.activeGroups[id]?.laneProgress[lane] = change
            }
        case let .saved(session): Self.activeTurns[session.id]?.saved = session
        case let .finished(id): Self.activeGroups.removeValue(forKey: id)
        default: break
        }
        Self.changes.send((workspace.id, change))
    }

    @MainActor
    func publishGroupLaneModel(_ name: String, providerID: String?, member: OracleGroupMember, invocationID: UUID) {
        guard let group = Self.activeGroups[invocationID], group.workspaceID == workspace.id,
              group.document.members.contains(member), let turn = group.document.turns.last, turn.state == .prepared
        else { return }
        let change = Change.groupLaneModel(
            member, name: name, providerID: providerID, groupID: group.document.group.id,
            owner: group.document.owner, turnID: turn.id, invocationID: invocationID
        )
        Self.activeGroups[invocationID]?.laneModels[member.laneID] = change
        Self.changes.send((workspace.id, change))
    }

    let workspace: WorkspaceModel
    let data: ChatDataService
    let tabID: UUID
    let sessionID: UUID?
    let runID: UUID?
    var presenter: ObjectIdentifier?

    @concurrent
    func lookup(_ rawID: String?) async throws -> ChatSession {
        let trimmed = rawID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (trimmed?.isEmpty == false) ? trimmed : nil
        if let id, let uuid = UUID(uuidString: id), let session = try await data.oracleSession(id: uuid, workspace: workspace) {
            try requireOwner(session)
            return session
        }
        let files = try await data.chatSessionFiles(for: workspace)
        let stubs = await data.loadChatSessionStubs(from: files, for: workspace, maxConcurrent: 4).sessions
        let candidate: ChatSession
        if let id {
            let matches = stubs.filter { $0.id == UUID(uuidString: id) || $0.shortID == id }
            guard matches.count == 1, let match = matches.first else {
                throw ChatToolError.invalidParams("Chat with ID '\(id)' not found or ambiguous")
            }
            candidate = match
        } else {
            let eligible = stubs.filter(owns).sorted { $0.savedAt > $1.savedAt }
            guard let match = eligible.first(where: \.hasMessages) ?? eligible.first else {
                throw ChatToolError.invalidParams(OracleConversationHistory.oracleChatLogNoEligibleChatMessage(agentModeSessionID: sessionID, agentModeRunID: runID))
            }
            candidate = match
        }
        try requireOwner(candidate)
        guard let full = try await data.oracleSession(id: candidate.id, workspace: workspace),
              full.composeTabID == candidate.composeTabID, id == nil || full.shortID == id || full.id == UUID(uuidString: id ?? "")
        else { throw ChatToolError.invalidParams("Chat changed during lookup") }
        try requireOwner(full)
        return full
    }

    @concurrent
    func revalidateContinuation(_ observed: ChatSession) async throws -> ChatSession {
        guard let file = observed.fileURL else { return observed }
        // Directory listing for a short ID can canonicalize system storage
        // aliases such as /var independently of exact-ID lookup.
        guard let current = try await data.oracleSession(id: observed.id, workspace: workspace),
              current.savedAt == observed.savedAt,
              current.oracleGroupID == observed.oracleGroupID,
              current.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == file.standardizedFileURL.resolvingSymlinksInPath().path
        else {
            throw ChatToolError.invalidParams("Oracle conversation changed during execution")
        }
        try requireOwner(current)
        return current
    }

    @concurrent
    func projection(_ member: OracleGroupMember, in group: OracleGroupDocument) async throws -> ChatSession? {
        guard let session = try await data.oracleSession(id: member.memberID.rawValue, workspace: workspace) else {
            guard !group.turns.contains(where: { turn in
                turn.results.contains { $0.laneIndex == member.laneID.index && ($0.response != nil || $0.error?.partialResponse != nil) }
            }) else {
                throw ChatToolError.invalidParams("Oracle conversation history is unavailable. Restore the chat history or set new_chat=true.")
            }
            return nil
        }
        try requireOwner(session)
        guard session.oracleGroupID == group.group.id.rawValue, session.oracleLaneIndex == member.laneID.index,
              session.oracleGroupSize == group.group.size, session.shortID == member.publicChatID,
              session.oracleModelRaw == member.model.modelID else { throw ChatToolError.invalidParams("Oracle group projection changed") }
        return session
    }

    @MainActor
    func backgroundControl(store: DomainOracleConversationStore) -> OracleBackgroundControl {
        .init(store: store, projectionMatches: { group, provenance, caller in
            for member in group.members {
                do {
                    if let session = try await data.oracleSession(id: member.memberID.rawValue, workspace: workspace) {
                        guard session.workspaceID == workspace.id, session.composeTabID == caller.owner.binding.tabID,
                              session.oracleGroupID == group.group.id.rawValue, session.oracleLaneIndex == member.laneID.index,
                              session.shortID == member.publicChatID, session.agentModeSessionID == provenance.agentSessionID,
                              session.agentModeRunID == provenance.agentRunID else { return false }
                    }
                } catch { return false }
            }
            return true
        }, querySnapshot: { query, _ in await querySnapshot(query) }, scopedQuerySnapshot: { context, _ in
            await querySnapshot(context)
        }, recoverStandalone: { handle, caller in
            await data.recoverStandaloneTurn(
                chatID: handle.chatID, turnID: handle.turnID, workspace: workspace,
                tabID: caller.owner.binding.tabID, agentSessionID: caller.owner.binding.sessionID
            )
        }, resolveOwnedStandaloneChatID: { raw, caller in
            guard workspace.id == caller.owner.workspaceID, tabID == caller.owner.binding.tabID,
                  sessionID == caller.owner.binding.sessionID, runID == caller.runID
            else { return nil }
            return await ownedStandaloneChatID(raw)
        })
    }

    @concurrent
    func ownedStandaloneChatID(_ raw: String) async -> UUID? {
        guard let session = try? await lookup(raw), session.oracleGroupID == nil else { return nil }
        return session.id
    }

    @concurrent
    func querySnapshot(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) async -> OracleBackgroundControl.QuerySnapshot {
        guard let session = try? await data.oracleSession(id: query.sessionID, workspace: workspace),
              session.workspaceID == workspace.id, session.composeTabID == tabID, session.agentModeSessionID == sessionID
        else { return .init(outcome: nil, finalized: false, text: nil) }
        let matches = session.messages.filter { $0.id == query.queryID }
        guard matches.count == 1, let stored = matches.first, !stored.isUser else {
            return .init(outcome: nil, finalized: false, text: nil)
        }
        return .init(outcome: .providerCompleted, finalized: true, text: stored.rawText)
    }

    func querySnapshot(_ context: OracleBackgroundControl.ScopedQueryContext) async -> OracleBackgroundControl.QuerySnapshot {
        guard context.query.sessionID == context.member.memberID.rawValue,
              let settledOutcome = context.settledLaneOutcome,
              let session = try? await data.oracleSession(id: context.query.sessionID, workspace: workspace),
              session.id == context.member.memberID.rawValue,
              session.workspaceID == workspace.id,
              session.composeTabID == tabID,
              session.oracleGroupID == context.group.group.id.rawValue,
              session.oracleLaneIndex == context.member.laneID.index,
              session.oracleGroupSize == context.group.group.size,
              session.shortID == context.member.publicChatID,
              session.oracleModelRaw == context.member.model.modelID,
              session.agentModeSessionID == context.provenance.agentSessionID,
              session.agentModeRunID == context.provenance.agentRunID
        else { return .init(outcome: nil, finalized: false, text: nil) }
        let matches = session.messages.filter { $0.id == context.query.queryID }
        guard matches.count == 1, let stored = matches.first, !stored.isUser else {
            return .init(outcome: nil, finalized: false, text: nil)
        }
        let outcome: OracleMessageFinalizationOutcome = switch settledOutcome {
        case .completed: .providerCompleted
        case .cancelled: .cancelled
        case .failed: .failed(message: "Lane failed")
        }
        return .init(outcome: outcome, finalized: true, text: stored.rawText)
    }

    private func owns(_ session: ChatSession) -> Bool {
        session.workspaceID == workspace.id && session.composeTabID == tabID &&
            OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(session, agentModeSessionID: sessionID, agentModeRunID: runID)
    }

    private func requireOwner(_ session: ChatSession) throws {
        guard session.workspaceID == workspace.id, session.composeTabID == tabID else {
            throw ChatToolError.invalidParams("Chat with ID '\(session.shortID)' belongs to a different tab or workspace")
        }
        guard owns(session) else {
            throw ChatToolError.invalidParams(OracleConversationHistory.oracleOwnerRefusalMessage(chatID: session.shortID, session: session, agentModeSessionID: sessionID))
        }
    }

    @concurrent
    func save(_ session: ChatSession, ticket: OracleHistoryAdmission.Ticket, requireCurrent: @MainActor @Sendable () async throws -> Void) async throws -> ChatSession {
        try requireOwner(session)
        try await requireCurrent()
        let copy = try await data.saveOracleSession(session, for: workspace, requireCurrent: requireCurrent, requireHistory: { @MainActor in
            try OracleHistoryAdmission.shared.require(ticket, sessionID: session.id, groupID: session.oracleGroupID)
        })
        await MainActor.run {
            if OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: session.id, groupID: session.oracleGroupID) {
                publish(.saved(copy))
            }
        }
        return copy
    }

    static func projectedRowText(_ message: StoredMessage) -> String {
        message.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct RowSnapshot {
        let id: UUID
        let isUser: Bool
        let text: String
        let timestamp: Date
    }

    private struct MergedGroupSource {
        enum Origin {
            case row(id: UUID, isUser: Bool)
            case turnResult(turnID: UUID, source: OracleLogPage.SourceKind, outcome: String)
        }

        let origin: Origin
        let text: String
        let sortDate: Date
        let tieID: UUID

        var role: OracleLogPage.Role {
            switch origin {
            case let .row(_, isUser): isUser ? .user : .assistant
            case .turnResult: .assistant
            }
        }

        var locatorKind: OracleLogPage.LocatorKind {
            switch origin {
            case .row: .appGroupRow
            case .turnResult: .appGroupTurnResult
            }
        }

        var itemUUID: UUID {
            switch origin {
            case let .row(id, _): id
            case let .turnResult(turnID, _, _): turnID
            }
        }
    }

    private func appTabOwner() throws -> OracleConversationOwner {
        try OracleConversationOwner.appTab(workspaceID: workspace.id, tabID: tabID)
    }

    private func baseMetadata(chatID: String, session: ChatSession, groupID: UUID? = nil) -> [String: Value] {
        var result: [String: Value] = [
            "chat_id": .string(chatID),
            "context_id": .string(tabID.uuidString)
        ]
        if let groupID {
            result["oracle_group_id"] = .string(groupID.uuidString)
        }
        if let agentModeSessionID = session.agentModeSessionID {
            result["agent_session_id"] = .string(agentModeSessionID.uuidString)
        }
        if let agentModeRunID = session.agentModeRunID {
            result["agent_run_id"] = .string(agentModeRunID.uuidString)
        }
        return result
    }

    private static func messageIDCounts(_ messages: [StoredMessage]) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(messages.count)
        for msg in messages {
            counts[msg.id, default: 0] += 1
        }
        return counts
    }

    private static func uniqueRowSnapshots(_ messages: [StoredMessage]) -> (snapshots: [RowSnapshot], counts: [UUID: Int]) {
        let counts = messageIDCounts(messages)
        let snapshots = messages.compactMap { msg -> RowSnapshot? in
            guard counts[msg.id] == 1 else { return nil }
            return RowSnapshot(id: msg.id, isUser: msg.isUser, text: projectedRowText(msg), timestamp: msg.timestamp)
        }
        return (snapshots, counts)
    }

    private static func buildMergedGroupSources(
        session: ChatSession,
        group: OracleGroupDocument,
        laneIndex: Int,
        includeUser: Bool
    ) -> [MergedGroupSource] {
        let (uniqueRows, _) = uniqueRowSnapshots(session.messages)
        let assistantRowsByID = Dictionary(uniqueKeysWithValues: uniqueRows.filter { !$0.isUser }.map { ($0.id, $0) })

        var suppressedRowIDs = Set<UUID>()
        var canonicalEntries: [MergedGroupSource] = []

        for turn in group.turns where turn.state == .terminal && turn.backgroundExecution == nil {
            guard turn.results.indices.contains(laneIndex) else { continue }
            let laneResult = turn.results[laneIndex]
            let sortDate = turn.finishedAt ?? turn.startedAt
            if laneResult.status == .completed {
                guard let response = laneResult.response else { continue }
                if let replyID = laneResult.assistantReplyID, let linkedRow = assistantRowsByID[replyID] {
                    if linkedRow.text.utf8.elementsEqual(response.utf8) {
                        continue
                    }
                }
                canonicalEntries.append(MergedGroupSource(
                    origin: .turnResult(turnID: turn.id.rawValue, source: .response, outcome: laneResult.status.rawValue),
                    text: response,
                    sortDate: sortDate,
                    tieID: turn.id.rawValue
                ))
            } else if let partial = laneResult.error?.partialResponse, !partial.isEmpty {
                if let replyID = laneResult.assistantReplyID, assistantRowsByID[replyID] != nil {
                    suppressedRowIDs.insert(replyID)
                }
                canonicalEntries.append(MergedGroupSource(
                    origin: .turnResult(turnID: turn.id.rawValue, source: .partialResponse, outcome: laneResult.status.rawValue),
                    text: partial,
                    sortDate: sortDate,
                    tieID: turn.id.rawValue
                ))
            }
        }

        var merged: [MergedGroupSource] = []
        for row in uniqueRows {
            if suppressedRowIDs.contains(row.id) { continue }
            if !includeUser, row.isUser { continue }
            merged.append(MergedGroupSource(
                origin: .row(id: row.id, isUser: row.isUser),
                text: row.text,
                sortDate: row.timestamp,
                tieID: row.id
            ))
        }
        merged.append(contentsOf: canonicalEntries)
        merged.sort { lhs, rhs in
            if lhs.sortDate != rhs.sortDate {
                return lhs.sortDate < rhs.sortDate
            }
            return lhs.tieID.uuidString < rhs.tieID.uuidString
        }
        return merged
    }

    private func resolvePinnedGroupMember(
        publicChatID: String,
        expectedGroupID: UUID,
        expectedLaneIndex: Int,
        store: DomainOracleConversationStore
    ) async throws -> (group: OracleGroupDocument, member: OracleGroupMember, session: ChatSession) {
        let owner = try appTabOwner()
        let loaded: OracleGroupDocument?
        do {
            loaded = try await store.loadLogSnapshot(
                .member(OracleMemberLookup(publicChatID: publicChatID)),
                owner: owner
            )
        } catch OraclePersistenceError.ownerMismatch, OraclePersistenceError.ambiguousMemberAlias {
            throw MCPError.invalidParams("Paged Oracle group source is unavailable for this run.")
        } catch {
            throw MCPError.invalidParams("Paged Oracle group source is unavailable.")
        }
        guard let group = loaded,
              group.group.id.rawValue == expectedGroupID,
              group.members.indices.contains(expectedLaneIndex)
        else {
            throw MCPError.invalidParams("Paged Oracle group source is stale or unavailable.")
        }
        let matchingMembers = group.members.filter { $0.publicChatID == publicChatID }
        guard matchingMembers.count == 1,
              let member = matchingMembers.first,
              member.laneID.index == expectedLaneIndex
        else {
            throw MCPError.invalidParams("Paged Oracle group member did not match.")
        }
        let session: ChatSession?
        do {
            session = try await projection(member, in: group)
        } catch {
            throw MCPError.invalidParams("Paged Oracle group projection is unavailable or unauthorized.")
        }
        guard let session else {
            throw MCPError.invalidParams("Paged Oracle group projection is unavailable.")
        }
        return (group, member, session)
    }

    func readLog(
        args: [String: Value],
        store: DomainOracleConversationStore,
        revalidate: (@MainActor () async throws -> Void)? = nil
    ) async throws -> [String: Value] {
        let includeUser = args["include_user"]?.boolValue ?? false
        let rawChatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageRequest = try OracleLogPage.parseReadRequest(args, headless: false)

        switch pageRequest {
        case nil:
            let resolvedSession = try await lookup(rawChatID)
            try await revalidate?()
            var result = Self.log(resolvedSession, args: args, tabID: tabID)
            let limit: Int = {
                guard let rawLimit = args["limit"]?.intValue else { return 8 }
                return min(max(rawLimit, 1), 50)
            }()
            let counts = Self.messageIDCounts(resolvedSession.messages)
            let filteredMessages = resolvedSession.messages.filter { includeUser || !$0.isUser }
            let trimmedMessages = Array(filteredMessages.suffix(limit))
            let trimmedSnapshots: [(index: Int, snapshot: RowSnapshot)] = trimmedMessages.enumerated().compactMap { idx, msg in
                guard counts[msg.id] == 1 else { return nil }
                return (idx, RowSnapshot(id: msg.id, isUser: msg.isUser, text: Self.projectedRowText(msg), timestamp: msg.timestamp))
            }
            if resolvedSession.oracleGroupID == nil {
                let chatUUID = resolvedSession.id
                let actions = await Task.detached(priority: .userInitiated) {
                    trimmedSnapshots.map { entry -> Value in
                        let role: OracleLogPage.Role = entry.snapshot.isUser ? .user : .assistant
                        let locator = OracleLogPage.makeAppStandaloneRowLocator(
                            chatID: chatUUID,
                            rowID: entry.snapshot.id,
                            role: role,
                            text: entry.snapshot.text
                        )
                        var actionArgs: [String: Value] = [
                            "op": .string("read"),
                            "chat_id": .string(chatUUID.uuidString),
                            "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                        ]
                        if entry.snapshot.isUser {
                            actionArgs["include_user"] = .bool(true)
                        }
                        return OracleLogPage.ActionEntry(
                            index: .row(entry.index),
                            role: role,
                            source: .text,
                            totalBytes: entry.snapshot.text.utf8.count,
                            nextActionArguments: actionArgs
                        ).toValue()
                    }
                }.value
                if !actions.isEmpty {
                    result["actions"] = .array(actions)
                }
            } else if let groupUUID = resolvedSession.oracleGroupID,
                      let owner = try? appTabOwner(),
                      let group = try? await store.loadLogSnapshot(.member(OracleMemberLookup(publicChatID: resolvedSession.shortID)), owner: owner),
                      group.group.id.rawValue == groupUUID,
                      let member = group.members.first(where: { $0.publicChatID == resolvedSession.shortID && $0.memberID.rawValue == resolvedSession.id }),
                      await (try? projection(member, in: group)) != nil
            {
                let suppressedPartialRowIDs = Set(group.turns.compactMap { turn -> UUID? in
                    guard turn.state == .terminal, turn.backgroundExecution == nil,
                          turn.results.indices.contains(member.laneID.index) else { return nil }
                    let laneResult = turn.results[member.laneID.index]
                    guard laneResult.status != .completed,
                          let partial = laneResult.error?.partialResponse, !partial.isEmpty else { return nil }
                    return laneResult.assistantReplyID
                })
                let groupID = group.group.id.rawValue
                let laneIndex = member.laneID.index
                let memberID = member.memberID.rawValue
                let publicChatID = member.publicChatID
                let eligible = trimmedSnapshots.filter { !suppressedPartialRowIDs.contains($0.snapshot.id) }
                let actions = await Task.detached(priority: .userInitiated) {
                    eligible.map { entry -> Value in
                        let role: OracleLogPage.Role = entry.snapshot.isUser ? .user : .assistant
                        let locator = OracleLogPage.makeAppGroupRowLocator(
                            groupID: groupID,
                            laneIndex: laneIndex,
                            memberID: memberID,
                            publicChatID: publicChatID,
                            rowID: entry.snapshot.id,
                            role: role,
                            text: entry.snapshot.text
                        )
                        var actionArgs: [String: Value] = [
                            "op": .string("read"),
                            "chat_id": .string(publicChatID),
                            "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                        ]
                        if entry.snapshot.isUser {
                            actionArgs["include_user"] = .bool(true)
                        }
                        return OracleLogPage.ActionEntry(
                            index: .row(entry.index),
                            role: role,
                            source: .text,
                            totalBytes: entry.snapshot.text.utf8.count,
                            nextActionArguments: actionArgs
                        ).toValue()
                    }
                }.value
                if !actions.isEmpty {
                    result["actions"] = .array(actions)
                }
            }
            try await revalidate?()
            return result

        case let .discover(limit):
            let resolvedSession = try await lookup(rawChatID)
            try await revalidate?()
            if resolvedSession.oracleGroupID == nil {
                let counts = Self.messageIDCounts(resolvedSession.messages)
                let filtered = resolvedSession.messages.filter { counts[$0.id] == 1 && (includeUser || !$0.isUser) }
                let tail = filtered.suffix(limit).map {
                    RowSnapshot(id: $0.id, isUser: $0.isUser, text: Self.projectedRowText($0), timestamp: $0.timestamp)
                }
                let chatUUID = resolvedSession.id
                let baseFields = baseMetadata(chatID: chatUUID.uuidString, session: resolvedSession)
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let items = tail.map { row -> OracleLogPage.DiscoveryItem in
                        let role: OracleLogPage.Role = row.isUser ? .user : .assistant
                        let locator = OracleLogPage.makeAppStandaloneRowLocator(
                            chatID: chatUUID, rowID: row.id, role: role, text: row.text
                        )
                        var actionArgs: [String: Value] = [
                            "op": .string("read"),
                            "chat_id": .string(chatUUID.uuidString),
                            "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                        ]
                        if row.isUser { actionArgs["include_user"] = .bool(true) }
                        return OracleLogPage.DiscoveryItem(
                            locator: locator, role: role, source: .text,
                            totalBytes: row.text.utf8.count, nextActionArguments: actionArgs
                        )
                    }
                    var contArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(chatUUID.uuidString)]
                    if includeUser { contArgs["include_user"] = .bool(true) }
                    return try OracleLogPage.buildDiscoveryResponse(
                        items: items,
                        startRow: 0,
                        baseFields: baseFields,
                        continuationBaseArguments: contArgs,
                        makeContinuationLocator: { remaining, nextStartRow in
                            OracleLogPage.makeDiscoveryLocator(
                                kind: .appStandaloneDiscovery,
                                chatBinding: [chatUUID.uuidString],
                                includeUser: includeUser,
                                startRow: nextStartRow,
                                remainingLocators: remaining.map(\.locator)
                            )
                        }
                    )
                }.value
                try await revalidate?()
                return response
            } else {
                guard let groupUUID = resolvedSession.oracleGroupID,
                      let laneIndex = resolvedSession.oracleLaneIndex
                else {
                    throw MCPError.invalidParams("Oracle group projection metadata is incomplete.")
                }
                let (group, member, session) = try await resolvePinnedGroupMember(
                    publicChatID: resolvedSession.shortID,
                    expectedGroupID: groupUUID,
                    expectedLaneIndex: laneIndex,
                    store: store
                )
                try await revalidate?()
                let merged = Self.buildMergedGroupSources(
                    session: session, group: group, laneIndex: member.laneID.index, includeUser: includeUser
                )
                let tail = Array(merged.suffix(limit))
                let groupID = group.group.id.rawValue
                let memberID = member.memberID.rawValue
                let publicChatID = member.publicChatID
                let resolvedLane = member.laneID.index
                let baseFields = baseMetadata(chatID: publicChatID, session: session, groupID: groupID)
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let items = Self.discoveryItems(
                        for: tail, groupID: groupID, laneIndex: resolvedLane,
                        memberID: memberID, publicChatID: publicChatID
                    )
                    var contArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(publicChatID)]
                    if includeUser { contArgs["include_user"] = .bool(true) }
                    return try OracleLogPage.buildDiscoveryResponse(
                        items: items,
                        startRow: 0,
                        baseFields: baseFields,
                        continuationBaseArguments: contArgs,
                        makeContinuationLocator: { remaining, nextStartRow in
                            OracleLogPage.makeDiscoveryLocator(
                                kind: .appGroupDiscovery,
                                chatBinding: [groupID.uuidString, String(resolvedLane), memberID.uuidString, publicChatID],
                                includeUser: includeUser,
                                groupID: groupID,
                                laneIndex: resolvedLane,
                                startRow: nextStartRow,
                                remainingLocators: remaining.map(\.locator)
                            )
                        }
                    )
                }.value
                try await revalidate?()
                return response
            }

        case let .discoverContinue(locator):
            guard let rawChatID else {
                throw MCPError.invalidParams("Discovery continuation requires chat_id.")
            }
            switch locator.kind {
            case .appStandaloneDiscovery:
                guard let chatUUID = UUID(uuidString: rawChatID),
                      let session = try await data.oracleSession(id: chatUUID, workspace: workspace),
                      session.oracleGroupID == nil,
                      owns(session)
                else {
                    throw MCPError.invalidParams("Paged Oracle source is unavailable or stale.")
                }
                try await revalidate?()
                let counts = Self.messageIDCounts(session.messages)
                let filtered = session.messages.filter { counts[$0.id] == 1 && (includeUser || !$0.isUser) }
                guard let startIndex = filtered.firstIndex(where: { $0.id == locator.firstItemUUID }),
                      startIndex + locator.remainingCount <= filtered.count
                else {
                    throw MCPError.invalidParams("Discovery batch is stale; run page:{} again.")
                }
                let window = filtered[startIndex ..< (startIndex + locator.remainingCount)].map {
                    RowSnapshot(id: $0.id, isUser: $0.isUser, text: Self.projectedRowText($0), timestamp: $0.timestamp)
                }
                let baseFields = baseMetadata(chatID: chatUUID.uuidString, session: session)
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let items = window.map { row -> OracleLogPage.DiscoveryItem in
                        let role: OracleLogPage.Role = row.isUser ? .user : .assistant
                        let itemLocator = OracleLogPage.makeAppStandaloneRowLocator(
                            chatID: chatUUID, rowID: row.id, role: role, text: row.text
                        )
                        var actionArgs: [String: Value] = [
                            "op": .string("read"),
                            "chat_id": .string(chatUUID.uuidString),
                            "page": .object(["id": .string(itemLocator.rawValue), "offset": .int(0)])
                        ]
                        if row.isUser { actionArgs["include_user"] = .bool(true) }
                        return OracleLogPage.DiscoveryItem(
                            locator: itemLocator, role: role, source: .text,
                            totalBytes: row.text.utf8.count, nextActionArguments: actionArgs
                        )
                    }
                    let expected = OracleLogPage.makeDiscoveryLocator(
                        kind: .appStandaloneDiscovery,
                        chatBinding: [chatUUID.uuidString],
                        includeUser: includeUser,
                        startRow: locator.startRow,
                        remainingLocators: items.map(\.locator)
                    )
                    guard expected == locator else {
                        throw MCPError.invalidParams("Discovery batch is stale; run page:{} again.")
                    }
                    var contArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(chatUUID.uuidString)]
                    if includeUser { contArgs["include_user"] = .bool(true) }
                    return try OracleLogPage.buildDiscoveryResponse(
                        items: items,
                        startRow: locator.startRow,
                        baseFields: baseFields,
                        continuationBaseArguments: contArgs,
                        makeContinuationLocator: { remaining, nextStartRow in
                            OracleLogPage.makeDiscoveryLocator(
                                kind: .appStandaloneDiscovery,
                                chatBinding: [chatUUID.uuidString],
                                includeUser: includeUser,
                                startRow: nextStartRow,
                                remainingLocators: remaining.map(\.locator)
                            )
                        }
                    )
                }.value
                try await revalidate?()
                return response

            case .appGroupDiscovery:
                guard let groupID = locator.groupID, let laneIndex = locator.laneIndex else {
                    throw MCPError.invalidParams("Invalid group discovery locator.")
                }
                let (group, member, session) = try await resolvePinnedGroupMember(
                    publicChatID: rawChatID,
                    expectedGroupID: groupID,
                    expectedLaneIndex: laneIndex,
                    store: store
                )
                try await revalidate?()
                let merged = Self.buildMergedGroupSources(
                    session: session, group: group, laneIndex: member.laneID.index, includeUser: includeUser
                )
                guard let startIndex = merged.firstIndex(where: {
                    $0.locatorKind == locator.firstKind && $0.itemUUID == locator.firstItemUUID
                }), startIndex + locator.remainingCount <= merged.count else {
                    throw MCPError.invalidParams("Discovery batch is stale; run page:{} again.")
                }
                let window = Array(merged[startIndex ..< (startIndex + locator.remainingCount)])
                let memberID = member.memberID.rawValue
                let publicChatID = member.publicChatID
                let baseFields = baseMetadata(chatID: publicChatID, session: session, groupID: groupID)
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let items = Self.discoveryItems(
                        for: window, groupID: groupID, laneIndex: laneIndex,
                        memberID: memberID, publicChatID: publicChatID
                    )
                    let expected = OracleLogPage.makeDiscoveryLocator(
                        kind: .appGroupDiscovery,
                        chatBinding: [groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID],
                        includeUser: includeUser,
                        groupID: groupID,
                        laneIndex: laneIndex,
                        startRow: locator.startRow,
                        remainingLocators: items.map(\.locator)
                    )
                    guard expected == locator else {
                        throw MCPError.invalidParams("Discovery batch is stale; run page:{} again.")
                    }
                    var contArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(publicChatID)]
                    if includeUser { contArgs["include_user"] = .bool(true) }
                    return try OracleLogPage.buildDiscoveryResponse(
                        items: items,
                        startRow: locator.startRow,
                        baseFields: baseFields,
                        continuationBaseArguments: contArgs,
                        makeContinuationLocator: { remaining, nextStartRow in
                            OracleLogPage.makeDiscoveryLocator(
                                kind: .appGroupDiscovery,
                                chatBinding: [groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID],
                                includeUser: includeUser,
                                groupID: groupID,
                                laneIndex: laneIndex,
                                startRow: nextStartRow,
                                remainingLocators: remaining.map(\.locator)
                            )
                        }
                    )
                }.value
                try await revalidate?()
                return response

            default:
                throw MCPError.invalidParams("Unsupported discovery locator for app read.")
            }

        case let .slice(locator, offset, maxBytes, explicitMaxBytes):
            guard let rawChatID else {
                throw MCPError.invalidParams("Pinned read paging requires chat_id.")
            }
            switch locator.kind {
            case .appStandaloneRow:
                guard let chatUUID = UUID(uuidString: rawChatID),
                      let session = try await data.oracleSession(id: chatUUID, workspace: workspace),
                      session.oracleGroupID == nil,
                      owns(session)
                else {
                    throw MCPError.invalidParams("Paged Oracle source is unavailable or unauthorized.")
                }
                let matches = session.messages.filter { $0.id == locator.itemUUID }
                guard matches.count == 1, let row = matches.first else {
                    throw MCPError.invalidParams("Paged Oracle row is missing or ambiguous.")
                }
                if row.isUser, !includeUser {
                    throw MCPError.invalidParams("Reading a user row requires include_user=true on every call.")
                }
                let role: OracleLogPage.Role = row.isUser ? .user : .assistant
                let text = Self.projectedRowText(row)
                let baseFields = baseMetadata(chatID: chatUUID.uuidString, session: session)
                var nextBaseArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(chatUUID.uuidString)]
                if row.isUser || includeUser {
                    nextBaseArgs["include_user"] = .bool(true)
                }
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let expected = OracleLogPage.makeAppStandaloneRowLocator(
                        chatID: chatUUID, rowID: row.id, role: role, text: text
                    )
                    guard expected == locator else {
                        throw MCPError.invalidParams("Paged Oracle row changed; run fresh discovery with page:{}.")
                    }
                    return try OracleLogPage.sliceBody(
                        text: text, locator: locator, role: role, source: .text, outcome: "completed",
                        offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes,
                        baseFields: baseFields, nextActionBaseArguments: nextBaseArgs
                    )
                }.value
                try await revalidate?()
                return response

            case .appGroupRow:
                guard let groupID = locator.groupID, let laneIndex = locator.laneIndex else {
                    throw MCPError.invalidParams("Invalid group row locator.")
                }
                let (group, member, session) = try await resolvePinnedGroupMember(
                    publicChatID: rawChatID,
                    expectedGroupID: groupID,
                    expectedLaneIndex: laneIndex,
                    store: store
                )
                let matches = session.messages.filter { $0.id == locator.itemUUID }
                guard matches.count == 1, let row = matches.first else {
                    throw MCPError.invalidParams("Paged Oracle row is missing or ambiguous.")
                }
                if row.isUser, !includeUser {
                    throw MCPError.invalidParams("Reading a user row requires include_user=true on every call.")
                }
                // Never expose a failed/cancelled canonical partial disguised as a completed row.
                let isSuppressedPartial = group.turns.contains { turn in
                    guard turn.state == .terminal, turn.backgroundExecution == nil,
                          turn.results.indices.contains(laneIndex) else { return false }
                    let laneResult = turn.results[laneIndex]
                    return laneResult.status != .completed
                        && laneResult.error?.partialResponse?.isEmpty == false
                        && laneResult.assistantReplyID == row.id
                }
                guard !isSuppressedPartial else {
                    throw MCPError.invalidParams("Paged Oracle row is superseded by a canonical partial; run fresh discovery with page:{}.")
                }
                let role: OracleLogPage.Role = row.isUser ? .user : .assistant
                let text = Self.projectedRowText(row)
                let memberID = member.memberID.rawValue
                let publicChatID = member.publicChatID
                let baseFields = baseMetadata(chatID: publicChatID, session: session, groupID: groupID)
                var nextBaseArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(publicChatID)]
                if row.isUser || includeUser {
                    nextBaseArgs["include_user"] = .bool(true)
                }
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let expected = OracleLogPage.makeAppGroupRowLocator(
                        groupID: groupID, laneIndex: laneIndex, memberID: memberID,
                        publicChatID: publicChatID, rowID: row.id, role: role, text: text
                    )
                    guard expected == locator else {
                        throw MCPError.invalidParams("Paged Oracle row changed; run fresh discovery with page:{}.")
                    }
                    return try OracleLogPage.sliceBody(
                        text: text, locator: locator, role: role, source: .text, outcome: "completed",
                        offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes,
                        baseFields: baseFields,
                        extraPageFields: ["lane_index": .int(laneIndex)],
                        nextActionBaseArguments: nextBaseArgs
                    )
                }.value
                try await revalidate?()
                return response

            case .appGroupTurnResult:
                guard let groupID = locator.groupID, let laneIndex = locator.laneIndex else {
                    throw MCPError.invalidParams("Invalid group turn locator.")
                }
                let (group, member, session) = try await resolvePinnedGroupMember(
                    publicChatID: rawChatID,
                    expectedGroupID: groupID,
                    expectedLaneIndex: laneIndex,
                    store: store
                )
                guard let turn = group.turns.first(where: { $0.id.rawValue == locator.itemUUID }),
                      turn.state == .terminal,
                      turn.backgroundExecution == nil,
                      turn.results.indices.contains(laneIndex)
                else {
                    throw MCPError.invalidParams("Paged Oracle turn result is unavailable for this read route.")
                }
                let laneResult = turn.results[laneIndex]
                let source: OracleLogPage.SourceKind
                let text: String
                let isPartial: Bool
                if laneResult.status == .completed, let response = laneResult.response {
                    source = .response
                    text = response
                    isPartial = false
                } else if let partial = laneResult.error?.partialResponse, !partial.isEmpty {
                    source = .partialResponse
                    text = partial
                    isPartial = true
                } else {
                    throw MCPError.invalidParams("Paged Oracle turn result has no recoverable text.")
                }
                let outcome = laneResult.status.rawValue
                let memberID = member.memberID.rawValue
                let publicChatID = member.publicChatID
                var baseFields = baseMetadata(chatID: publicChatID, session: session, groupID: groupID)
                baseFields["partial"] = .bool(isPartial)
                var nextBaseArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(publicChatID)]
                if includeUser {
                    nextBaseArgs["include_user"] = .bool(true)
                }
                let turnID = turn.id.rawValue
                let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                    let expected = OracleLogPage.makeAppGroupTurnResultLocator(
                        groupID: groupID, laneIndex: laneIndex, memberID: memberID,
                        publicChatID: publicChatID, turnID: turnID,
                        source: source, outcome: outcome, text: text
                    )
                    guard expected == locator else {
                        throw MCPError.invalidParams("Paged Oracle turn result changed; run fresh discovery with page:{}.")
                    }
                    return try OracleLogPage.sliceBody(
                        text: text, locator: locator, role: .assistant, source: source, outcome: outcome,
                        offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes,
                        baseFields: baseFields,
                        extraPageFields: [
                            "lane_index": .int(laneIndex),
                            "turn_id": .string(turnID.uuidString)
                        ],
                        nextActionBaseArguments: nextBaseArgs
                    )
                }.value
                try await revalidate?()
                return response

            default:
                throw MCPError.invalidParams("Unsupported locator kind for app read.")
            }
        }
    }

    private nonisolated static func discoveryItems(
        for sources: [MergedGroupSource],
        groupID: UUID,
        laneIndex: Int,
        memberID: UUID,
        publicChatID: String
    ) -> [OracleLogPage.DiscoveryItem] {
        sources.map { item in
            switch item.origin {
            case let .row(id, isUser):
                let role: OracleLogPage.Role = isUser ? .user : .assistant
                let locator = OracleLogPage.makeAppGroupRowLocator(
                    groupID: groupID, laneIndex: laneIndex, memberID: memberID,
                    publicChatID: publicChatID, rowID: id, role: role, text: item.text
                )
                var actionArgs: [String: Value] = [
                    "op": .string("read"),
                    "chat_id": .string(publicChatID),
                    "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                ]
                if isUser { actionArgs["include_user"] = .bool(true) }
                return OracleLogPage.DiscoveryItem(
                    locator: locator, role: role, source: .text,
                    totalBytes: item.text.utf8.count, nextActionArguments: actionArgs
                )
            case let .turnResult(turnID, source, outcome):
                let locator = OracleLogPage.makeAppGroupTurnResultLocator(
                    groupID: groupID, laneIndex: laneIndex, memberID: memberID,
                    publicChatID: publicChatID, turnID: turnID,
                    source: source, outcome: outcome, text: item.text
                )
                let actionArgs: [String: Value] = [
                    "op": .string("read"),
                    "chat_id": .string(publicChatID),
                    "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                ]
                return OracleLogPage.DiscoveryItem(
                    locator: locator, role: .assistant, source: source,
                    totalBytes: item.text.utf8.count, nextActionArguments: actionArgs
                )
            }
        }
    }

    static func buildStandaloneRowAction(chatID: UUID, rowID: UUID, text: String) async -> Value {
        await Task.detached(priority: .userInitiated) {
            let locator = OracleLogPage.makeAppStandaloneRowLocator(
                chatID: chatID, rowID: rowID, role: .assistant, text: text
            )
            return OracleLogPage.ActionEntry(
                index: .row(0),
                role: .assistant,
                source: .text,
                totalBytes: text.utf8.count,
                nextActionArguments: [
                    "op": .string("read"),
                    "chat_id": .string(chatID.uuidString),
                    "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                ]
            ).toValue()
        }.value
    }

    private struct ForegroundGroupActionSeed {
        let laneIndex: Int
        let memberID: UUID
        let publicChatID: String
        let source: OracleLogPage.SourceKind
        let outcome: String
        let text: String
    }

    static func buildForegroundGroupActions(document: OracleGroupDocument) async -> [Value] {
        guard let turn = document.turns.last,
              turn.state == .terminal,
              turn.backgroundExecution == nil,
              turn.results.count == document.members.count
        else { return [] }
        let groupID = document.group.id.rawValue
        let turnID = turn.id.rawValue
        let seeds: [ForegroundGroupActionSeed] = turn.results.enumerated().compactMap { index, laneResult in
            let member = document.members[index]
            if laneResult.status == .completed, let response = laneResult.response {
                return ForegroundGroupActionSeed(
                    laneIndex: index,
                    memberID: member.memberID.rawValue,
                    publicChatID: member.publicChatID,
                    source: .response,
                    outcome: laneResult.status.rawValue,
                    text: response
                )
            } else if let partial = laneResult.error?.partialResponse, !partial.isEmpty {
                return ForegroundGroupActionSeed(
                    laneIndex: index,
                    memberID: member.memberID.rawValue,
                    publicChatID: member.publicChatID,
                    source: .partialResponse,
                    outcome: laneResult.status.rawValue,
                    text: partial
                )
            }
            return nil
        }
        return await Task.detached(priority: .userInitiated) {
            seeds.map { seed in
                let locator = OracleLogPage.makeAppGroupTurnResultLocator(
                    groupID: groupID, laneIndex: seed.laneIndex, memberID: seed.memberID,
                    publicChatID: seed.publicChatID, turnID: turnID,
                    source: seed.source, outcome: seed.outcome, text: seed.text
                )
                return OracleLogPage.ActionEntry(
                    index: .laneIndex(seed.laneIndex),
                    role: .assistant,
                    source: seed.source,
                    totalBytes: seed.text.utf8.count,
                    nextActionArguments: [
                        "op": .string("read"),
                        "chat_id": .string(seed.publicChatID),
                        "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                    ]
                ).toValue()
            }
        }.value
    }

    static func log(_ resolvedSession: ChatSession, args: [String: Value], tabID: UUID) -> [String: Value] {
        let limit: Int = {
            guard let rawLimit = args["limit"]?.intValue else { return 8 }
            return min(max(rawLimit, 1), 50)
        }()
        let includeUser = args["include_user"]?.boolValue ?? false

        let filteredMessages = resolvedSession.messages.filter { includeUser || !$0.isUser }
        let trimmedMessages = Array(filteredMessages.suffix(limit))
        let msgArray: [Value] = trimmedMessages.map { msg in
            .object([
                "role": .string(msg.isUser ? "user" : "assistant"),
                "text": .string(projectedRowText(msg))
            ])
        }

        var result: [String: Value] = [
            "action": .string("log"),
            "chat_id": .string(resolvedSession.shortID),
            "messages": .array(msgArray),
            "context_id": .string(tabID.uuidString)
        ]
        if let agentModeSessionID = resolvedSession.agentModeSessionID {
            result["agent_session_id"] = .string(agentModeSessionID.uuidString)
        }
        if let agentModeRunID = resolvedSession.agentModeRunID {
            result["agent_run_id"] = .string(agentModeRunID.uuidString)
        }
        return result
    }
}

extension OracleConversationHistory {
    static func sessionMatchesOracleOwner(
        _ session: ChatSession,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        allowUnownedLegacy: Bool
    ) -> Bool {
        if !allowUnownedLegacy {
            return session.agentModeSessionID == agentModeSessionID
                && session.agentModeRunID == agentModeRunID
        }
        guard agentModeSessionID != nil || agentModeRunID != nil else {
            return session.agentModeSessionID == nil && session.agentModeRunID == nil
        }

        let sessionIsUnowned = session.agentModeSessionID == nil && session.agentModeRunID == nil
        if sessionIsUnowned {
            return allowUnownedLegacy
        }

        if let agentModeSessionID {
            guard session.agentModeSessionID == agentModeSessionID else { return false }
            if let agentModeRunID {
                if let sessionRunID = session.agentModeRunID {
                    return sessionRunID == agentModeRunID
                }
                return allowUnownedLegacy
            }
            return true
        }

        if let agentModeRunID {
            if let sessionRunID = session.agentModeRunID {
                return sessionRunID == agentModeRunID
            }
            return allowUnownedLegacy && session.agentModeSessionID == nil
        }

        return true
    }

    static func sessionMatchesOracleOwnerForExplicitContinuation(
        _ session: ChatSession,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?
    ) -> Bool {
        sessionMatchesOracleOwner(
            session,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            allowUnownedLegacy: false
        )
    }

    static func verifiedStandaloneRowActions(
        chatID: UUID,
        queryID: UUID,
        response: String,
        workspace: WorkspaceModel?,
        tabID: UUID?,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        chatData: ChatDataService
    ) async -> [Value]? {
        guard let workspace,
              let tabID,
              let persisted = try? await chatData.oracleSession(id: chatID, workspace: workspace),
              persisted.oracleGroupID == nil,
              persisted.workspaceID == workspace.id,
              persisted.composeTabID == tabID,
              sessionMatchesOracleOwnerForExplicitContinuation(
                  persisted,
                  agentModeSessionID: agentModeSessionID,
                  agentModeRunID: agentModeRunID
              )
        else { return nil }
        let matches = persisted.messages.filter { $0.id == queryID }
        guard matches.count == 1, let row = matches.first, !row.isUser else { return nil }
        let rowText = projectedRowText(row)
        guard rowText == response.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return await [buildStandaloneRowAction(chatID: chatID, rowID: queryID, text: rowText)]
    }

    /// Text for a chat refused by ``sessionMatchesOracleOwnerForExplicitContinuation``. It changes
    /// only the message: a chat stamped with the caller's own Agent session can differ only in its
    /// run, so that case names the run limit and the next step. Every other mismatch keeps the
    /// generic text and reveals nothing about another owner.
    static func oracleOwnerRefusalMessage(
        chatID: String,
        session: ChatSession,
        agentModeSessionID: UUID?
    ) -> String {
        guard let agentModeSessionID, session.agentModeSessionID == agentModeSessionID else {
            return "Chat with ID '\(chatID)' belongs to a different Agent Mode owner"
        }
        return "Chat with ID '\(chatID)' belongs to this Agent session but not to its current run. "
            + "Oracle chats can be continued or read only from the run that created them, and the run can change, "
            + "for example after Stop, Clear chat, or an app relaunch. "
            + "Start a new Oracle chat (new_chat: true) and restate the context you need."
    }

    /// `oracle_chat_log` text when the tab has no chat the caller may read without a `chat_id`.
    static func oracleChatLogNoEligibleChatMessage(agentModeSessionID: UUID?, agentModeRunID: UUID?) -> String {
        guard agentModeSessionID != nil || agentModeRunID != nil else {
            return "No chats found in the current tab"
        }
        return "No Oracle chats from this Agent session's current run were found in the current tab. "
            + "oracle_chat_log cannot read chats from an earlier run (for example before Stop, Clear chat, or an app relaunch) "
            + "or from another Agent session; start a new Oracle chat instead."
    }
}
