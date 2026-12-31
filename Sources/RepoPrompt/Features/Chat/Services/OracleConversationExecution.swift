import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

/// One admitted Oracle invocation. Conversation ownership comes from history, while prompt
/// inputs can belong to the launching parent of a delegated review.
@MainActor
struct OracleConversationExecution {
    typealias Context = OracleSendTabContext
    let store: DomainOracleConversationStore
    let groupRuntime: OracleGroupRuntime
    let history: OracleConversationHistory
    let resolver: OracleExecutionResolver
    let runtime: OracleHeadlessRuntime
    let files: WorkspaceFileContextStore
    let requireCurrent: @MainActor @Sendable () async throws -> Void

    struct Lane {
        var session: ChatSession
        let model: AIModel
        let configuration: OraclePromptConfiguration
    }

    struct Preparation {
        let ticket: OracleHistoryAdmission.Ticket
        let lanes: [Lane]
        let group: OracleGroupRuntime.Intent?
        let guidance: String?
        var frozenInput: OracleInput?
    }

    private func prepare(_ args: [String: Value], context: Context) async throws -> Preparation {
        do { return try await resolvePreparation(args, context: context) }
        catch let error as OracleExecutionResolutionError { throw ChatToolError.invalidParams(error.localizedDescription) }
    }

    private func resolvePreparation(_ args: [String: Value], context: Context, resolvedExecution: ResolvedOracleExecution? = nil) async throws -> Preparation {
        let ticket = try context.historyTicket ?? OracleHistoryAdmission.shared.capture(workspaceID: history.workspace.id)
        try OracleHistoryAdmission.shared.require(ticket)
        try await requireCurrent()
        let profile = GlobalSettingsStore.shared.effectiveAgentModelsProfile(workspaceID: history.workspace.id)
        let snapshot = OracleSelectionSnapshot.mcp(profile: profile)
        let mode = args["mode"]?.stringValue ?? "chat"
        let owner = try OracleConversationOwner.appTab(workspaceID: history.workspace.id, tabID: history.tabID)
        let lanes: [Lane]
        let intent: OracleGroupRuntime.Intent?
        if let chatID = args["chat_id"]?.stringValue {
            let addressed = try await history.lookup(chatID)
            if let id = addressed.oracleGroupID {
                guard let group = try await store.load(groupID: .init(rawValue: id), owner: owner),
                      group.members.contains(where: { $0.memberID.rawValue == addressed.id })
                else {
                    throw ChatToolError.invalidParams("Canonical Oracle group was not found")
                }
                var members: [Lane] = []
                for member in group.members {
                    let existing = try await history.projection(member, in: group)
                    let session = existing ?? ChatSession(
                        id: member.memberID.rawValue, workspaceID: history.workspace.id, composeTabID: history.tabID,
                        agentModeSessionID: addressed.agentModeSessionID, agentModeRunID: addressed.agentModeRunID,
                        oracleGroupID: id, oracleLaneIndex: member.laneID.index, oracleGroupSize: group.group.size,
                        oracleModelRaw: member.model.modelID, name: Self.oracleProjectionName(base: group.name, laneIndex: member.laneID.index),
                        preferredAIModel: member.model.modelID, selectedChatPresetID: addressed.selectedChatPresetID,
                        oracleExecutionAuthority: addressed.oracleExecutionAuthority, shortID: member.publicChatID
                    )
                    let execution = try resolver.resolveConversation(modelString: member.model.modelID, persistedChatPresetID: session.oracleExecutionAuthority == .frozen ? session.selectedChatPresetID : nil, mode: mode, snapshot: snapshot)
                    members.append(.init(session: session, model: execution.primaryModel, configuration: execution.promptConfiguration))
                }
                guard members.contains(where: { $0.session.id == addressed.id && $0.session.fileURL != nil }) else {
                    throw ChatToolError.invalidParams("Addressed Oracle group member is unavailable")
                }
                lanes = members
                intent = .continuation(.init(group: group.group, owner: owner, observedRevision: group.revision, expectedRoster: group.roster))
            } else {
                let execution: ResolvedOracleExecution
                if addressed.oracleExecutionAuthority == .frozen {
                    guard let model = addressed.preferredAIModel else { throw ChatToolError.invalidParams("Oracle conversation has no persisted model") }
                    execution = try resolver.resolveConversation(modelString: model, persistedChatPresetID: addressed.selectedChatPresetID, mode: mode, snapshot: snapshot)
                } else {
                    execution = try resolver.resolve(choice: .automatic, mode: mode, snapshot: snapshot)
                }
                lanes = [.init(session: addressed, model: execution.primaryModel, configuration: execution.promptConfiguration)]
                intent = nil
            }
        } else {
            let execution = try resolvedExecution ?? resolver.resolve(
                choice: args["model"]?.stringValue.map(OracleStartChoice.oracleSend) ?? .automatic,
                mode: mode,
                snapshot: snapshot,
                additionalOracles: OracleAdditionalOraclesContract.parseArguments(args)
            )
            let roster = execution.roster
            let descriptor = try roster.count > 1 ? OracleGroupDescriptor(size: roster.count) : nil
            let name = ChatSession.validatedName(args["chat_name"]?.stringValue ?? "New Chat")
            lanes = execution.models.enumerated().map { index, model in
                let session = ChatSession(
                    workspaceID: history.workspace.id,
                    composeTabID: history.tabID,
                    agentModeSessionID: history.sessionID,
                    agentModeRunID: history.runID,
                    oracleGroupID: descriptor?.id.rawValue,
                    oracleLaneIndex: descriptor.map { _ in index },
                    oracleGroupSize: descriptor?.size,
                    oracleModelRaw: descriptor.map { _ in roster.orderedModels[index].modelID },
                    name: descriptor == nil ? name : OracleConversationExecution.oracleProjectionName(base: name, laneIndex: index),
                    preferredAIModel: model.rawValue,
                    selectedChatPresetID: execution.promptConfiguration.chatPresetID,
                    oracleExecutionAuthority: .frozen
                )
                return Lane(session: session, model: model, configuration: execution.promptConfiguration)
            }
            if let descriptor {
                let members = try lanes.enumerated().map { index, lane in
                    try OracleGroupMember(
                        laneID: OracleLaneID(index: index),
                        memberID: .init(rawValue: lane.session.id),
                        publicChatID: lane.session.shortID,
                        model: roster.orderedModels[index]
                    )
                }
                intent = .start(.init(group: descriptor, owner: owner, name: name, roster: roster, members: members))
            } else { intent = nil }
        }
        for lane in lanes {
            if case let .failure(error) = AttachmentPlanner.plan(OracleAttachmentSet(context.attachments), route: lane.model.attachmentRoute, limits: .production) {
                throw ChatToolError.invalidParams(error.localizedDescription)
            }
        }
        try await requireCurrent()
        for lane in lanes {
            try OracleHistoryAdmission.shared.require(ticket, sessionID: lane.session.id, groupID: lane.session.oracleGroupID)
        }
        return .init(ticket: ticket, lanes: lanes, group: intent, guidance: resolvedExecution.map(\.reconciliationGuidance) ?? profile.oracleReconciliationGuidance)
    }

    func prepareBackground(_ args: [String: Value], context: Context, worker: Self) async throws -> OracleBackgroundControl.Prepared {
        OracleHistoryAdmission.shared.beginTabWork(history.tabID)
        defer { OracleHistoryAdmission.shared.endTabWork(history.tabID) }
        let prepared = try await prepare(args, context: context)
        let existingGroup: OracleGroupID? = if case let .continuation(target)? = prepared.group { target.group.id } else { nil }
        let singleChatID = prepared.group == nil ? prepared.lanes.first?.session.id : nil
        return .init(isGrouped: prepared.group != nil, existingGroup: existingGroup, singleChatID: singleChatID, historyIsOpen: {
            OracleHistoryAdmission.shared.isCurrent(prepared.ticket, sessionID: singleChatID, groupID: prepared.lanes.first?.session.oracleGroupID)
        }) { job in
            _ = try await worker.execute(prepared, args: args, context: context, job: job)
        }
    }

    func send(_ args: [String: Value], context: Context) async throws -> [String: Value] {
        OracleHistoryAdmission.shared.beginTabWork(history.tabID)
        defer { OracleHistoryAdmission.shared.endTabWork(history.tabID) }
        let prepared = try await prepare(args, context: context)
        return try await execute(prepared, args: args, context: context).fields
    }

    func sendContextBuilder(_ execution: ResolvedOracleExecution, mode: HeadlessMode, context: Context) async throws -> ChatSendReply {
        OracleHistoryAdmission.shared.beginTabWork(history.tabID)
        defer { OracleHistoryAdmission.shared.endTabWork(history.tabID) }
        let args: [String: Value] = ["mode": .string(mode.mcpModeName), "message": .string(context.packaging.promptText), "chat_name": .string("Context Builder")]
        var prepared = try await resolvePreparation(args, context: context, resolvedExecution: execution)
        guard prepared.group != nil else { return try await execute(prepared, args: args, context: context).reply }
        guard let message = context.packaging.prebuiltAIMessage else { throw ChatToolError.internalError("Missing frozen Context Builder message") }
        let pack = try await ContextBuilderFrozenOraclePack.make(
            mode: mode,
            prompt: context.packaging.promptText,
            selection: context.packaging.selection,
            message: message,
            store: store
        )
        prepared.frozenInput = pack.input
        do {
            let reply = try await execute(prepared, args: args, context: context).reply
            try await store.releaseArtifactReservation(pack.reservation, removeIfUnreferenced: false)
            return reply
        } catch {
            try await store.releaseArtifactReservation(pack.reservation, removeIfUnreferenced: true)
            throw error
        }
    }

    private struct Delivery {
        let reply: ChatSendReply
        let fields: [String: Value]
    }

    private func execute(_ prepared: Preparation, args: [String: Value], context: Context, job: OracleBackgroundInvocationRegistry.Job? = nil) async throws -> Delivery {
        // Roots or the catalog can be revoked while an upstream provider is silent. Race
        // execution against the captured authority and join both tasks before returning.
        try await withThrowingTaskGroup(of: Delivery.self) { group in
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(2))
                    try await requireCurrent()
                }
            }
            group.addTask {
                try await dispatch(prepared, args: args, context: context, job: job)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func dispatch(_ prepared: Preparation, args: [String: Value], context: Context, job: OracleBackgroundInvocationRegistry.Job?) async throws -> Delivery {
        let message = args["message"]?.stringValue ?? ""
        guard let mode = OracleMode(rawValue: args["mode"]?.stringValue ?? "chat") else { throw ChatToolError.invalidParams("Invalid Oracle mode") }
        try await requireCurrent()
        try OracleHistoryAdmission.shared.require(prepared.ticket, sessionID: prepared.lanes[0].session.id, groupID: prepared.lanes[0].session.oracleGroupID)
        guard let intent = prepared.group else {
            var lane = prepared.lanes[0]
            let queryID: UUID
            if let job {
                guard OracleHistoryAdmission.shared.activeTurn(for: lane.session.id) == nil else {
                    throw OracleBackgroundInvocationRegistry.RegistryError.busy
                }
                let handle = OracleBackgroundInvocationRegistry.SingleHandle(
                    chatID: lane.session.id,
                    turnID: OracleBackgroundContract.makeStandaloneTurnID()
                )
                try job.reserveSingle(handle, mode: mode.rawValue)
                lane = try await prepareStandaloneRecoverySkeleton(lane, turnID: handle.turnID, context: context, ticket: prepared.ticket)
                try await job.preparedSingle()
                try Task.checkCancellation()
                queryID = handle.turnID
                let query = OracleBackgroundInvocationRegistry.QueryIdentity(sessionID: lane.session.id, queryID: queryID)
                do {
                    try job.registerSingleQuery(
                        identity: query,
                        isCurrent: { @MainActor identity in
                            OracleHistoryAdmission.shared.activeTurn(for: identity.sessionID)?.queryID == identity.queryID
                        },
                        cancel: { @MainActor identity in
                            await runtime.cancelStream(for: identity.queryID)
                        }
                    )
                } catch {
                    job.cancelExecution()
                    throw error
                }
            } else {
                guard OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: lane.session.id) == nil else {
                    throw ChatToolError.invalidParams("Oracle work is busy. Collect its result before continuing.")
                }
                queryID = UUID()
            }
            let response: String
            let saved: Bool
            do {
                let streamed = try await executeStreamingLane(lane, queryID: queryID, message: message, context: context, ticket: prepared.ticket, tolerateFinalSaveFailure: job != nil)
                response = streamed.text
                saved = streamed.saved
                if !streamed.saved {
                    try await requireCurrent()
                    try OracleHistoryAdmission.shared.require(prepared.ticket, sessionID: lane.session.id)
                    try Task.checkCancellation()
                }
                if let job { job.recordSingleOutcome(.completed(response, saved: streamed.saved)) }
            } catch {
                if let job { job.recordSingleOutcome(job.isCancellationRequested ? .cancelled : .failed) }
                throw error
            }
            let actions: [Value]? = if job == nil, saved {
                await [OracleConversationHistory.buildStandaloneRowAction(
                    chatID: lane.session.id, rowID: queryID, text: response
                )]
            } else {
                nil
            }
            try await requireCurrent()
            try OracleHistoryAdmission.shared.require(prepared.ticket, sessionID: lane.session.id)
            try Task.checkCancellation()
            let reply = ChatSendReply(chatId: lane.session.id, shortId: lane.session.shortID, mode: mode.rawValue, response: response, errors: nil, actions: actions)
            guard case var .object(value) = reply.toMCPValue() else { throw ChatToolError.internalError("Failed to encode Oracle reply") }
            value["context_id"] = .string(history.tabID.uuidString)
            value["agent_session_id"] = history.sessionID.map { .string($0.uuidString) }
            value["agent_run_id"] = history.runID.map { .string($0.uuidString) }
            return .init(reply: reply, fields: value)
        }
        let id = job?.provenance.invocationID ?? UUID()
        let request = try OracleGroupRuntime.Request(
            invocationID: id,
            runID: history.runID ?? id,
            claimID: UUID(),
            input: prepared.frozenInput ?? OracleInput(mode: mode, userMessage: message),
            intent: intent,
            agentSessionID: history.sessionID,
            backgroundExecution: job?.provenance
        )
        let owner = try OracleConversationOwner.appTab(workspaceID: history.workspace.id, tabID: history.tabID)
        let callbacks = OracleGroupRuntime.Callbacks(prepared: { document in
            try await requireCurrent()
            if case .continuation = intent, prepared.lanes.contains(where: { $0.session.fileURL == nil }) {
                // Recheck every sibling under the group claim before restoring an empty projection.
                for (member, lane) in zip(document.members, prepared.lanes) {
                    let current = try await history.projection(member, in: document)
                    guard current?.fileURL == lane.session.fileURL,
                          current == nil || current?.savedAt == lane.session.savedAt
                    else {
                        throw ChatToolError.invalidParams("Oracle group projection changed")
                    }
                }
            }
            for lane in prepared.lanes where lane.session.fileURL == nil {
                _ = try await history.save(lane.session, ticket: prepared.ticket, requireCurrent: requireCurrent)
            }
            try await OracleHistoryAdmission.shared.require(prepared.ticket, groupID: document.group.id.rawValue)
            await history.publish(.group(document, invocationID: id))
            if let turn = document.turns.last { await context.toolSettlement?.prepared(document.group.id, turn.id) }
            try await job?.prepared(document)
        }, executeLane: { invocation in
            var lane = prepared.lanes[invocation.member.laneID.index]
            if lane.session.fileURL == nil { lane.session = try await history.lookup(lane.session.id.uuidString) }
            let query = OracleBackgroundInvocationRegistry.QueryIdentity(sessionID: lane.session.id, queryID: UUID())
            try job?.registerQuery(laneIndex: invocation.member.laneID.index, identity: query, isCurrent: { $0 == query }, cancel: { _ in
                await runtime.cancelStream(for: query.queryID)
            })
            return try await executeGroupLane(lane, queryID: query.queryID, message: message, context: context, invocation: invocation, invocationID: id, ticket: prepared.ticket)
        }, progress: { event in
            await history.publish(.progress(event, owner, invocationID: id))
            if event.kind == .laneSettled, let index = event.laneID?.index, let status = event.text.flatMap(OracleLaneResultStatus.init(rawValue:)), let sequence = event.sequence {
                job?.recordLaneOutcome(status, laneIndex: index, sequence: sequence)
            }
        })
        defer { history.publish(.finished(invocationID: id)) }
        guard let groupID = prepared.lanes[0].session.oracleGroupID else { throw ChatToolError.internalError("Missing prepared Oracle group") }
        let completion = try await OracleHistoryAdmission.shared.executeGroup(ticket: prepared.ticket, groupID: groupID) {
            try await groupRuntime.execute(request, callbacks: callbacks)
        }
        try job?.recordPublishedTurn(completion.terminalDocument)
        try OracleHistoryAdmission.shared.require(prepared.ticket, groupID: completion.result.groupID.rawValue)
        history.publish(.group(completion.terminalDocument, invocationID: nil))
        if let turn = completion.terminalDocument.turns.last { context.toolSettlement?.settled(completion.result, turn.id, prepared.guidance) }
        let groupActions: [Value]? = if job == nil {
            await {
                let built = await OracleConversationHistory.buildForegroundGroupActions(document: completion.terminalDocument)
                return built.isEmpty ? nil : built
            }()
        } else {
            nil
        }
        try await requireCurrent()
        try OracleHistoryAdmission.shared.require(prepared.ticket, groupID: completion.result.groupID.rawValue)
        try Task.checkCancellation()
        let group = ContextBuilderOracleGroupReply(result: completion.result, reconciliationGuidance: prepared.guidance)
        let reply = group.chatReply(primarySessionID: prepared.lanes[0].session.id, mode: mode.rawValue, actions: groupActions)
        return .init(reply: reply, fields: Self.oracleGroupValue(completion.result, mode: mode.rawValue, tabContext: context, reconciliationGuidance: prepared.guidance, actions: groupActions))
    }

    private struct StreamedLaneResult {
        let text: String
        let saved: Bool
    }

    private func prepareStandaloneRecoverySkeleton(_ lane: Lane, turnID: UUID, context: Context, ticket: OracleHistoryAdmission.Ticket) async throws -> Lane {
        var session = try await history.revalidateContinuation(lane.session)
        session.pendingStandaloneOracleTurnIDs = (session.pendingStandaloneOracleTurnIDs ?? []) + [turnID]
        session.messageCount = session.messages.count
        session.selectedFilePaths = context.packaging.selection.selectedPaths
        session.preferredAIModel = lane.model.rawValue
        session.selectedChatPresetID = lane.configuration.chatPresetID
        session.oracleExecutionAuthority = .frozen
        session = try await history.save(session, ticket: ticket, requireCurrent: requireCurrent)
        return Lane(session: session, model: lane.model, configuration: lane.configuration)
    }

    private func executeStreamingLane(
        _ lane: Lane,
        queryID: UUID,
        message: String,
        context: Context,
        ticket: OracleHistoryAdmission.Ticket,
        onStarted: ((String) -> Void)? = nil,
        onDelta: (@Sendable (String) async -> Void)? = nil,
        onPartial: ((String) -> Void)? = nil,
        tolerateFinalSaveFailure: Bool = false
    ) async throws -> StreamedLaneResult {
        let admission = OracleHistoryAdmission.shared
        try admission.require(ticket, sessionID: lane.session.id, groupID: lane.session.oracleGroupID)
        try Task.checkCancellation()
        let turn = try admission.beginTurn(
            sessionID: lane.session.id, workspaceID: history.workspace.id, workspace: history.workspace, queryID: queryID, origin: .shared
        )
        defer { admission.finishTurn(turn) }
        let executionSession = try await history.revalidateContinuation(lane.session)
        try admission.require(ticket, sessionID: lane.session.id, groupID: lane.session.oracleGroupID)
        try admission.requirePublication(turn)
        try Task.checkCancellation()
        let executionLane = Lane(session: executionSession, model: lane.model, configuration: lane.configuration)
        let modelName = lane.model.displayName
        let task = Task {
            try await executeLane(executionLane, message: message, context: context, queryID: queryID, modelName: modelName, ticket: ticket, onDelta: onDelta, tolerateFinalSaveFailure: tolerateFinalSaveFailure) { @MainActor text, reasoning in
                guard OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: lane.session.id, groupID: lane.session.oracleGroupID) else { return }
                onPartial?(text)
                history.publish(.turnProgress(sessionID: lane.session.id, queryID: queryID, text: text, reasoning: reasoning))
            }
        }
        history.publish(.turnStarted(executionSession, queryID: queryID, message: message, modelName: modelName, presenter: history.presenter, cancel: { task.cancel() }))
        onStarted?(modelName)
        defer { history.publish(.turnFinished(sessionID: lane.session.id, queryID: queryID)) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func executeGroupLane(
        _ lane: Lane,
        queryID: UUID,
        message: String,
        context: Context,
        invocation: OracleGroupRuntime.LaneInvocation,
        invocationID: UUID,
        ticket: OracleHistoryAdmission.Ticket
    ) async throws -> OracleLaneExecutionResponse {
        let profile = AppOracleGroupRouting.executionProfile(for: lane.model)
        var capturedModelName: String?
        var partial: String?
        do {
            let streamed = try await executeStreamingLane(
                lane, queryID: queryID, message: message, context: context, ticket: ticket,
                onStarted: { name in
                    capturedModelName = name
                    history.publishGroupLaneModel(name, providerID: profile?.providerID, member: invocation.member, invocationID: invocationID)
                },
                onDelta: { await invocation.context.emitDelta($0) },
                onPartial: { text in
                    if !text.isEmpty { partial = text }
                }
            )
            return .init(response: streamed.text, executionProfile: profile, capturedModelName: capturedModelName, assistantReplyID: queryID)
        } catch {
            if let authorityFailure = error as? MCPFileToolAuthorityFailure {
                throw authorityFailure
            }
            if let scopeCheck = context.worktreeScopeIsCurrent, await !scopeCheck() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            if var text = partial {
                _ = ChatNameExtractor.extractAndRemove(from: &text)
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                partial = text.isEmpty ? nil : text
            }
            if error is CancellationError || Task.isCancelled {
                throw OracleLaneCancellation(partialResponse: partial, executionProfile: profile, capturedModelName: capturedModelName)
            }
            throw OracleLaneFailure(message: error.localizedDescription, partialResponse: partial, executionProfile: profile, capturedModelName: capturedModelName)
        }
    }

    private func executeLane(_ lane: Lane, message: String, context: Context, queryID: UUID, modelName: String, ticket: OracleHistoryAdmission.Ticket, onDelta: (@Sendable (String) async -> Void)?, tolerateFinalSaveFailure: Bool = false, onProgress: (@MainActor @Sendable (String, String?) -> Void)? = nil) async throws -> StreamedLaneResult {
        try await requireCurrent()
        var session = lane.session
        let paths = context.packaging.selection.selectedPaths
        let next = (session.messages.map(\.sequenceIndex).max() ?? -1) + 1
        let previews = try await AIChatFileAttachment.thumbnails(from: context.attachments)
        session.messages.append(.init(isUser: true, rawText: message, sequenceIndex: next, allowedFilePaths: paths, fileAttachments: previews.isEmpty ? nil : previews))
        let conversation = session.messages.map { ConversationEntry(role: $0.isUser ? .user : .assistant, content: $0.rawText) }
        var prompt = try await OraclePromptPackaging.package(lane.configuration, source: context.packaging, store: files, conversation: conversation)
        prompt.attachments = context.attachments
        try await requireCurrent()
        try Task.checkCancellation()
        try OracleHistoryAdmission.shared.require(ticket, sessionID: session.id, groupID: session.oracleGroupID)
        if session.oracleGroupID == nil, OracleBackgroundContract.isStandaloneTurnID(queryID) {
            session.messageCount = session.messages.count
            session.selectedFilePaths = paths
            session.preferredAIModel = lane.model.rawValue
            session.selectedChatPresetID = lane.configuration.chatPresetID
            session.oracleExecutionAuthority = .frozen
            session = try await history.save(session, ticket: ticket, requireCurrent: requireCurrent)
            try OracleHistoryAdmission.shared.require(ticket, sessionID: session.id, groupID: session.oracleGroupID)
            try await requireCurrent()
        }
        let output = try await runtime.execute(message: prompt, model: lane.model, tabID: queryID, completionPolicy: .providerCompleted, onDelta: onDelta, onProgress: onProgress)
        await runtime.cleanup(output.providerCleanupHandle, model: lane.model)
        try await requireCurrent()
        var reply = output.text
        if let name = ChatNameExtractor.extractAndRemove(from: &reply), session.name == "New Chat" {
            session.name = ChatSession.validatedName(name)
        }
        reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { throw OracleContextBuilderCompletionError.emptyProcessedContent }
        session.messages.append(.init(
            id: queryID,
            isUser: false,
            rawText: reply,
            sequenceIndex: next + 1,
            allowedFilePaths: paths,
            promptTokens: output.tokenInfo.promptTokens,
            completionTokens: output.tokenInfo.completionTokens,
            cost: output.tokenInfo.cost,
            modelName: modelName
        ))
        session.messageCount = session.messages.count
        session.selectedFilePaths = paths
        session.preferredAIModel = lane.model.rawValue
        session.selectedChatPresetID = lane.configuration.chatPresetID
        session.oracleExecutionAuthority = .frozen
        let unresolvedTurnIDs = session.pendingStandaloneOracleTurnIDs?.filter { $0 != queryID }
        session.pendingStandaloneOracleTurnIDs = unresolvedTurnIDs?.isEmpty == false ? unresolvedTurnIDs : nil
        do {
            _ = try await history.save(session, ticket: ticket, requireCurrent: requireCurrent)
        } catch {
            if tolerateFinalSaveFailure, !(error is CancellationError), !Task.isCancelled, !(error is MCPFileToolAuthorityFailure) {
                try await requireCurrent()
                try OracleHistoryAdmission.shared.require(ticket, sessionID: session.id, groupID: session.oracleGroupID)
                try Task.checkCancellation()
                return StreamedLaneResult(text: reply, saved: false)
            }
            throw error
        }
        return StreamedLaneResult(text: reply, saved: true)
    }
}

nonisolated extension OracleConversationExecution {
    static func oracleProjectionName(base: String, laneIndex: Int) -> String {
        laneIndex == 0 ? base : "\(base) · \(oracleLabel(laneIndex: laneIndex))"
    }

    static func oracleLabel(laneIndex: Int) -> String {
        OracleRosterContract.displayLabel(laneIndex: laneIndex)
    }

    static func oracleGroupValue(
        _ result: OracleGroupResult,
        mode: String,
        tabContext: OracleSendTabContext?,
        reconciliationGuidance: String? = nil,
        actions: [Value]? = nil
    ) -> [String: Value] {
        var object = ContextBuilderOracleGroupReply(
            result: result, reconciliationGuidance: reconciliationGuidance
        ).toMCPFields()
        object.merge([
            "chat_id": .string(result.primary.chatID),
            "mode": .string(mode),
            "response": result.primary.response.map(Value.string) ?? .null,
            "backend": .string("app")
        ]) { _, new in new }
        if let actions, !actions.isEmpty {
            object["actions"] = .array(actions)
        }
        if let tabID = tabContext?.tabID { object["context_id"] = .string(tabID.uuidString) }
        if let sessionID = tabContext?.agentModeSessionID {
            object["agent_session_id"] = .string(sessionID.uuidString)
        }
        if let runID = tabContext?.agentModeRunID {
            object["agent_run_id"] = .string(runID.uuidString)
        }
        return object
    }
}
