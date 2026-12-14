import Combine
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Storage is qualified by the admitted workspace, including its custom sidecar location.
/// The presenter observes completed writes and never supplies the conversation for a host send.
@MainActor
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

    static let changes = PassthroughSubject<(UUID, Change), Never>()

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

    private static var activeTurns: [UUID: ActiveTurn] = [:]
    private static var activeGroups: [UUID: ActiveGroup] = [:]

    static func cancelSingles(workspaceID: UUID) {
        for turn in activeTurns.values where turn.session.workspaceID == workspaceID && turn.session.oracleGroupID == nil {
            turn.cancel()
        }
    }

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
        }, querySnapshot: { query, _ in await querySnapshot(query) }, recoverStandalone: { handle, caller in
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

    func ownedStandaloneChatID(_ raw: String) async -> UUID? {
        guard let session = try? await lookup(raw), session.oracleGroupID == nil else { return nil }
        return session.id
    }

    func querySnapshot(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) async -> OracleBackgroundControl.QuerySnapshot {
        guard let session = try? await data.oracleSession(id: query.sessionID, workspace: workspace),
              session.workspaceID == workspace.id, session.composeTabID == tabID, session.agentModeSessionID == sessionID,
              let stored = session.messages.first(where: { $0.id == query.queryID && !$0.isUser }) else { return .init(outcome: nil, finalized: false, text: nil) }
        return .init(outcome: .providerCompleted, finalized: true, text: stored.rawText)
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

    func save(_ session: ChatSession, ticket: OracleHistoryAdmission.Ticket, requireCurrent: @MainActor @Sendable () async throws -> Void) async throws -> ChatSession {
        try requireOwner(session)
        try await requireCurrent()
        let copy = try await data.saveOracleSession(session, for: workspace, requireCurrent: requireCurrent, requireHistory: {
            try OracleHistoryAdmission.shared.require(ticket, sessionID: session.id, groupID: session.oracleGroupID)
        })
        if OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: session.id, groupID: session.oracleGroupID) {
            publish(.saved(copy))
        }
        return copy
    }

    static func log(_ resolvedSession: ChatSession, args: [String: Value], tabID: UUID) -> [String: Value] {
        let limit: Int = {
            guard let rawLimit = args["limit"]?.intValue else { return 8 }
            return min(max(rawLimit, 1), 50)
        }()
        let includeUser = args["include_user"]?.boolValue ?? false

        let maxCharsPerMessage = 8000
        func compactOracleLogText(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > maxCharsPerMessage else { return trimmed }
            let endIndex = trimmed.index(trimmed.startIndex, offsetBy: maxCharsPerMessage)
            return String(trimmed[..<endIndex]) + "\n… [truncated]"
        }

        let filteredMessages = resolvedSession.messages.filter { includeUser || !$0.isUser }
        let trimmedMessages = Array(filteredMessages.suffix(limit))
        let msgArray: [Value] = trimmedMessages.map { msg in
            .object([
                "role": .string(msg.isUser ? "user" : "assistant"),
                "text": .string(compactOracleLogText(msg.rawText))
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
