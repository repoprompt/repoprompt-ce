import Foundation
import MCP
import RepoPromptDomainRuntime

protocol DirectHeadlessOracleStore: OracleGroupStore, OracleArtifactStore {
    func loadMostRecentConversation(owner: OracleConversationOwner) async throws -> OracleStoredConversation?
    func loadLogSnapshot(_ query: OracleGroupLogSnapshotQuery, owner: OracleConversationOwner) async throws -> OracleGroupDocument?
}

extension DomainOracleConversationStore: DirectHeadlessOracleStore {}

actor DirectHeadlessOracleAdapter {
    enum AdapterError: Error, LocalizedError, Equatable {
        case contextPackRequired
        case contextPackRequiresOracleGroup
        case unsupportedContextBuilderArgument(String)
        case unsupportedContextBuilderDiscovery
        case invalidContextBuilderResponseType
        case invalidContextBuilderArguments
        case invalidContextPackReference
        case contextPackUnavailable
        case invalidContextPack
        case contextPackModeMismatch
        case continuationMissing
        case continuationChanged
        case invalidPreparedTurn
        case singleLaneBypassRequired
        case appOnlyOraclePreset
        case unsupportedProviderOverride
        case unsupportedAttachments
        case unknownChatID
        case rosterConflict
        case missingPreparedInvocation
        case childCarrierMismatch

        var errorDescription: String? {
            switch self {
            case .contextPackRequired:
                "context_pack_required: grouped Context Builder execution requires a frozen canonical context pack."
            case .contextPackRequiresOracleGroup:
                "context_pack_requires_oracle_group: a supplied frozen pack is supported only with multiple configured Oracles; use instructions for a single Oracle."
            case let .unsupportedContextBuilderArgument(key):
                "context_builder_unsupported_argument: '\(key)' is unsupported in direct-headless Context Builder; discovery, exports, and app presets require the app-backed tool."
            case .unsupportedContextBuilderDiscovery:
                "context_builder_discovery_unsupported: direct-headless Context Builder does not discover files or commit selections. Use the app-backed tool for clarify/discovery."
            case .invalidContextBuilderResponseType:
                "context_builder_invalid_response_type: use question, plan, or review; omitted response_type defaults to question (one-shot inference, not discovery)."
            case .invalidContextBuilderArguments:
                "context_builder_invalid_arguments: supply exactly one non-empty string instructions or canonical context_pack_ref, with an optional string model."
            case .invalidContextPackReference:
                "context_pack_invalid_reference: use oracle-pack:sha256:<64 lowercase hexadecimal characters>, not a file URI or app export path."
            case .contextPackUnavailable:
                "context_pack_unavailable: the canonical frozen pack could not be loaded from this headless profile's artifact store."
            case .invalidContextPack:
                "context_pack_invalid: the stored artifact is not a current canonical frozen Context Builder pack."
            case .contextPackModeMismatch:
                "context_pack_mode_mismatch: response_type must match the frozen pack's response mode."
            case .continuationMissing:
                "oracle_continuation_missing: the durable Oracle conversation was removed. Start a new chat with new_chat=true."
            case .continuationChanged:
                "oracle_continuation_changed: the durable Oracle conversation changed between preparation and execution ownership validation; inspect its state before continuing."
            case .invalidPreparedTurn:
                "oracle_invalid_prepared_turn: the durable Oracle conversation is not prepared for this invocation."
            case .singleLaneBypassRequired:
                "oracle_single_lane_bypass_required: a single Oracle must use the direct conversation route."
            case .appOnlyOraclePreset:
                "oracle_preset is available only through the app-backed Context Builder."
            case .unsupportedProviderOverride:
                "Direct Oracle provider overrides are unsupported; select a model or start a new chat."
            case .unsupportedAttachments:
                OracleAttachmentContract.headlessUnsupportedMessage()
            case .unknownChatID:
                "Unknown Oracle chat_id. Start a new chat with ask_oracle and new_chat=true."
            case .rosterConflict:
                "oracle_roster_conflict: the configured Oracle roster differs from this durable conversation. Start a new chat with new_chat=true."
            case .missingPreparedInvocation:
                "Oracle launch preparation was not available for this invocation."
            case .childCarrierMismatch:
                "Prepared Oracle child-launch carriers do not match the frozen lane plan."
            }
        }
    }

    private enum Route {
        case direct(modelID: String, conversationID: UUID?)
        case startGroup(group: OracleGroupDescriptor, roster: OracleRoster, members: [OracleGroupMember])
        case continueGroup(groupID: OracleGroupID, expectedRevision: UInt64, roster: OracleRoster)
    }

    enum PreparedRoute {
        /// A nil ID starts a chat; otherwise continue the direct conversation selected during preparation.
        case direct(modelID: String, conversationID: UUID?)
        case group
    }

    private struct InvocationPlan {
        let invocationID: UUID
        let runID: UUID
        let claimID: UUID?
        let input: OracleInput
        let route: Route
        let childLaunchPlan: DomainChildLaunchPlan
    }

    private let owner: OracleConversationOwner
    private let rosterResolver: DirectHeadlessOracleRosterResolver
    private let store: any DirectHeadlessOracleStore
    private let provider: DirectHeadlessProviderCoordinator
    private let groupRuntime: OracleGroupRuntime
    private var plansByInvocationID: [UUID: InvocationPlan] = [:]
    private var isShuttingDown = false

    init(
        profileIdentifier: String,
        rosterResolver: DirectHeadlessOracleRosterResolver,
        store: any DirectHeadlessOracleStore,
        claimManager: OracleGroupClaimManager,
        provider: DirectHeadlessProviderCoordinator
    ) throws {
        owner = try OracleConversationOwner(kind: "direct-headless", identifier: profileIdentifier)
        self.rosterResolver = rosterResolver
        self.store = store
        self.provider = provider
        groupRuntime = OracleGroupRuntime(store: store, claimManager: claimManager)
    }

    func configuredRoster() async throws -> OracleRoster {
        try await rosterResolver.resolveRoster(for: OracleRosterResolutionRequest(newChat: true))
    }

    func resolveChildLaunchPlan(
        toolName: String,
        arguments: [String: Value],
        securityContext: DomainToolInvocationSecurityContext
    ) async throws -> DomainChildLaunchPlan {
        guard !isShuttingDown else { throw CancellationError() }
        let plan = try await makeInvocationPlan(
            toolName: toolName,
            arguments: arguments,
            invocationID: securityContext.invocationID,
            runID: securityContext.principal.runID ?? UUID()
        )
        guard !isShuttingDown else { throw CancellationError() }
        plansByInvocationID[plan.invocationID] = plan
        return plan.childLaunchPlan
    }

    func consumePreparedRoute(request: DomainPhysicalToolRequest) throws -> PreparedRoute {
        guard let invocationID = request.securityContext?.invocationID,
              let plan = plansByInvocationID[invocationID]
        else {
            throw AdapterError.missingPreparedInvocation
        }
        guard plan.claimID != nil else {
            plansByInvocationID.removeValue(forKey: invocationID)
            guard case let .direct(modelID, conversationID) = plan.route else {
                throw AdapterError.missingPreparedInvocation
            }
            return .direct(modelID: modelID, conversationID: conversationID)
        }
        return .group
    }

    func discardPreparedInvocation(plan: DomainChildLaunchPlan) {
        let launchIDs = plan.lanes.map(\.launchID)
        guard let invocationID = plansByInvocationID.first(where: {
            $0.value.runID == plan.runID && $0.value.childLaunchPlan.lanes.map(\.launchID) == launchIDs
        })?.key else { return }
        plansByInvocationID.removeValue(forKey: invocationID)
    }

    func start(arguments: [String: Value], request: DomainPhysicalToolRequest) async throws -> Value {
        let plan = try await consumePlan(toolName: "ask_oracle", arguments: arguments, request: request)
        return try await execute(plan, request: request)
    }

    func `continue`(arguments: [String: Value], request: DomainPhysicalToolRequest) async throws -> Value {
        let plan = try await consumePlan(toolName: "oracle_send", arguments: arguments, request: request)
        return try await execute(plan, request: request)
    }

    func buildContext(arguments: [String: Value], request: DomainPhysicalToolRequest) async throws -> Value {
        let plan = try await consumePlan(toolName: "context_builder", arguments: arguments, request: request)
        return try await execute(plan, request: request)
    }

    private struct HeadlessGroupTurnItem {
        let turnID: UUID
        let role: OracleLogPage.Role
        let source: OracleLogPage.SourceKind
        let outcome: String
        let text: String

        var locatorKind: OracleLogPage.LocatorKind {
            role == .user ? .headlessGroupUser : .headlessGroupAssistant
        }
    }

    func log(chatID: String?, limit: Int) async throws -> Value {
        try await readLog(chatID: chatID, limit: limit, includeUser: false, pageRequest: nil)
    }

    func readLog(
        chatID: String?,
        limit: Int,
        includeUser: Bool,
        pageRequest: OracleLogPage.ReadRequest?
    ) async throws -> Value {
        let clampedLimit = max(1, min(limit, OracleLogPage.maxDiscoveryLimit))

        switch pageRequest {
        case let .slice(locator, offset, maxBytes, explicitMaxBytes):
            guard let chatID,
                  let groupID = locator.groupID,
                  let laneIndex = locator.laneIndex,
                  locator.kind == .headlessGroupUser || locator.kind == .headlessGroupAssistant
            else {
                throw MCPError.invalidParams("Invalid headless group page locator.")
            }
            let (group, member) = try await loadPinnedGroupMember(
                publicChatID: chatID, expectedGroupID: groupID, expectedLaneIndex: laneIndex
            )
            guard let turn = group.turns.first(where: { $0.id.rawValue == locator.itemUUID }),
                  turn.state == .terminal
            else {
                throw MCPError.invalidParams("Paged headless group turn is unavailable.")
            }
            let role: OracleLogPage.Role
            let source: OracleLogPage.SourceKind
            let outcome: String
            let text: String
            var isPartial = false
            if locator.kind == .headlessGroupUser {
                guard includeUser else {
                    throw MCPError.invalidParams("Reading a user row requires include_user=true on every call.")
                }
                role = .user
                source = .text
                outcome = "completed"
                text = turn.input.userMessage
            } else {
                guard turn.results.indices.contains(laneIndex) else {
                    throw MCPError.invalidParams("Paged headless group lane is unavailable.")
                }
                let laneResult = turn.results[laneIndex]
                role = .assistant
                outcome = laneResult.status.rawValue
                if laneResult.status == .completed, let response = laneResult.response {
                    source = .response
                    text = response
                } else if let partial = laneResult.error?.partialResponse, !partial.isEmpty {
                    source = .partialResponse
                    text = partial
                    isPartial = true
                } else {
                    throw MCPError.invalidParams("Paged headless group lane has no recoverable text.")
                }
            }
            let owner = owner
            let memberID = member.memberID.rawValue
            let publicChatID = member.publicChatID
            let turnID = turn.id.rawValue
            var baseFields: [String: Value] = [
                "backend": .string("headless"),
                "chat_id": .string(publicChatID),
                "oracle_group_id": .string(groupID.uuidString),
                "lane_index": .int(laneIndex),
                "oracle_count": .int(group.group.size),
                "root_chat_id": .string(group.members[0].publicChatID)
            ]
            if role == .assistant {
                baseFields["partial"] = .bool(isPartial)
            }
            var nextBaseArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(publicChatID)]
            if role == .user || includeUser { nextBaseArgs["include_user"] = .bool(true) }
            let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
                let expected = OracleLogPage.makeHeadlessGroupTurnLocator(
                    owner: owner, groupID: groupID, laneIndex: laneIndex,
                    memberID: memberID, publicChatID: publicChatID, turnID: turnID,
                    role: role, source: source, outcome: outcome, text: text
                )
                guard expected == locator else {
                    throw MCPError.invalidParams("Paged headless group source changed; run fresh discovery with page:{}.")
                }
                return try OracleLogPage.sliceBody(
                    text: text, locator: locator, role: role, source: source, outcome: outcome,
                    offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes,
                    baseFields: baseFields,
                    extraPageFields: [
                        "lane_index": .int(laneIndex),
                        "turn_id": .string(turnID.uuidString)
                    ],
                    nextActionBaseArguments: nextBaseArgs
                )
            }.value
            return .object(response)

        case let .discoverContinue(locator):
            guard let chatID,
                  locator.kind == .headlessGroupDiscovery,
                  let groupID = locator.groupID,
                  let laneIndex = locator.laneIndex
            else {
                throw MCPError.invalidParams("Invalid headless group discovery locator.")
            }
            let (group, member) = try await loadPinnedGroupMember(
                publicChatID: chatID, expectedGroupID: groupID, expectedLaneIndex: laneIndex
            )
            let filtered = Self.groupTurnItems(turns: group.turns, laneIndex: laneIndex, includeUser: includeUser)
            guard let startIndex = filtered.firstIndex(where: {
                $0.locatorKind == locator.firstKind && $0.turnID == locator.firstItemUUID
            }), startIndex + locator.remainingCount <= filtered.count else {
                throw MCPError.invalidParams("Discovery batch is stale; run page:{} again.")
            }
            let window = Array(filtered[startIndex ..< (startIndex + locator.remainingCount)])
            return try await buildGroupDiscoveryValue(
                group: group, member: member, window: window,
                includeUser: includeUser, startRow: locator.startRow,
                expectedLocator: locator
            )

        case nil, .discover:
            if let chatID {
                let lookup = try OracleMemberLookup(publicChatID: chatID)
                if let group = try await store.loadLogSnapshot(.member(lookup), owner: owner) {
                    let matches = group.members.filter { $0.publicChatID == chatID }
                    guard matches.count == 1, let member = matches.first else {
                        throw AdapterError.unknownChatID
                    }
                    if case let .discover(discoverLimit) = pageRequest {
                        let filtered = Self.groupTurnItems(turns: group.turns, laneIndex: member.laneID.index, includeUser: includeUser)
                        let tail = Array(filtered.suffix(max(1, min(discoverLimit, OracleLogPage.maxDiscoveryLimit))))
                        return try await buildGroupDiscoveryValue(
                            group: group, member: member, window: tail,
                            includeUser: includeUser, startRow: 0, expectedLocator: nil
                        )
                    }
                    return await groupLog(group, member: member, limit: clampedLimit, includeUser: includeUser)
                }
                guard let uuid = UUID(uuidString: chatID) else {
                    throw MCPError.invalidParams("unknown chat_id")
                }
                return try await provider.readConversationLog(
                    id: uuid, limit: clampedLimit, includeUser: includeUser, pageRequest: pageRequest
                )
            }

            let latestDirect = await provider.latestConversationReference()
            if let group = try await store.loadLogSnapshot(.latest, owner: owner),
               Self.prefersGroup(group, overDirectUpdatedAt: latestDirect?.updatedAt),
               let primary = group.members.first
            {
                if case let .discover(discoverLimit) = pageRequest {
                    let filtered = Self.groupTurnItems(turns: group.turns, laneIndex: primary.laneID.index, includeUser: includeUser)
                    let tail = Array(filtered.suffix(max(1, min(discoverLimit, OracleLogPage.maxDiscoveryLimit))))
                    return try await buildGroupDiscoveryValue(
                        group: group, member: primary, window: tail,
                        includeUser: includeUser, startRow: 0, expectedLocator: nil
                    )
                }
                return await groupLog(group, member: primary, limit: clampedLimit, includeUser: includeUser)
            }
            return try await provider.readConversationLog(
                id: nil, limit: clampedLimit, includeUser: includeUser, pageRequest: pageRequest
            )
        }
    }

    private func loadPinnedGroupMember(
        publicChatID: String,
        expectedGroupID: UUID,
        expectedLaneIndex: Int
    ) async throws -> (OracleGroupDocument, OracleGroupMember) {
        let lookup = try OracleMemberLookup(publicChatID: publicChatID)
        let loaded: OracleGroupDocument?
        do {
            loaded = try await store.loadLogSnapshot(.member(lookup), owner: owner)
        } catch OraclePersistenceError.ownerMismatch, OraclePersistenceError.ambiguousMemberAlias {
            throw MCPError.invalidParams("Paged headless group source is unavailable for this profile.")
        }
        guard let group = loaded,
              group.group.id.rawValue == expectedGroupID,
              group.members.indices.contains(expectedLaneIndex)
        else {
            throw MCPError.invalidParams("Paged headless group source is stale or unavailable.")
        }
        let matches = group.members.filter { $0.publicChatID == publicChatID }
        guard matches.count == 1, let member = matches.first, member.laneID.index == expectedLaneIndex else {
            throw MCPError.invalidParams("Paged headless group member did not match.")
        }
        return (group, member)
    }

    private func buildGroupDiscoveryValue(
        group: OracleGroupDocument,
        member: OracleGroupMember,
        window: [HeadlessGroupTurnItem],
        includeUser: Bool,
        startRow: Int,
        expectedLocator: OracleLogPage.DiscoveryLocator?
    ) async throws -> Value {
        let owner = owner
        let groupID = group.group.id.rawValue
        let laneIndex = member.laneID.index
        let memberID = member.memberID.rawValue
        let publicChatID = member.publicChatID
        let baseFields: [String: Value] = [
            "backend": .string("headless"),
            "chat_id": .string(publicChatID),
            "oracle_group_id": .string(groupID.uuidString),
            "lane_index": .int(laneIndex),
            "oracle_count": .int(group.group.size),
            "root_chat_id": .string(group.members[0].publicChatID)
        ]
        let chatBinding = [
            owner.kind, owner.identifier,
            groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID
        ]
        let response = try await Task.detached(priority: .userInitiated) { () throws -> [String: Value] in
            let items = window.map { item -> OracleLogPage.DiscoveryItem in
                let locator = OracleLogPage.makeHeadlessGroupTurnLocator(
                    owner: owner, groupID: groupID, laneIndex: laneIndex,
                    memberID: memberID, publicChatID: publicChatID, turnID: item.turnID,
                    role: item.role, source: item.source, outcome: item.outcome, text: item.text
                )
                var actionArgs: [String: Value] = [
                    "op": .string("read"),
                    "chat_id": .string(publicChatID),
                    "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                ]
                if item.role == .user { actionArgs["include_user"] = .bool(true) }
                return OracleLogPage.DiscoveryItem(
                    locator: locator, role: item.role, source: item.source,
                    totalBytes: item.text.utf8.count, nextActionArguments: actionArgs
                )
            }
            if let expectedLocator {
                let actual = OracleLogPage.makeDiscoveryLocator(
                    kind: .headlessGroupDiscovery,
                    chatBinding: chatBinding,
                    includeUser: includeUser,
                    groupID: groupID,
                    laneIndex: laneIndex,
                    startRow: startRow,
                    remainingLocators: items.map(\.locator)
                )
                guard actual == expectedLocator else {
                    throw MCPError.invalidParams("Discovery batch is stale; run page:{} again.")
                }
            }
            var contArgs: [String: Value] = ["op": .string("read"), "chat_id": .string(publicChatID)]
            if includeUser { contArgs["include_user"] = .bool(true) }
            return try OracleLogPage.buildDiscoveryResponse(
                items: items,
                startRow: startRow,
                baseFields: baseFields,
                continuationBaseArguments: contArgs,
                makeContinuationLocator: { remaining, nextStartRow in
                    OracleLogPage.makeDiscoveryLocator(
                        kind: .headlessGroupDiscovery,
                        chatBinding: chatBinding,
                        includeUser: includeUser,
                        groupID: groupID,
                        laneIndex: laneIndex,
                        startRow: nextStartRow,
                        remainingLocators: remaining.map(\.locator)
                    )
                }
            )
        }.value
        return .object(response)
    }

    func shutdown() {
        isShuttingDown = true
        plansByInvocationID.removeAll()
    }

    private func consumePlan(
        toolName: String,
        arguments: [String: Value],
        request: DomainPhysicalToolRequest
    ) async throws -> InvocationPlan {
        try OracleBackgroundContract.refuseHeadlessOptIn(tool: toolName, arguments: arguments)
        guard !isShuttingDown else { throw CancellationError() }
        if let invocationID = request.securityContext?.invocationID,
           let plan = plansByInvocationID.removeValue(forKey: invocationID)
        {
            return plan
        }
        guard request.securityContext == nil else { throw AdapterError.missingPreparedInvocation }
        let plan = try await makeInvocationPlan(
            toolName: toolName,
            arguments: arguments,
            invocationID: UUID(),
            runID: UUID()
        )
        guard !isShuttingDown else { throw CancellationError() }
        return plan
    }

    private func makeInvocationPlan(
        toolName: String,
        arguments: [String: Value],
        invocationID: UUID,
        runID: UUID
    ) async throws -> InvocationPlan {
        try OracleBackgroundContract.refuseHeadlessOptIn(tool: toolName, arguments: arguments)
        if toolName == "context_builder" {
            try Self.validateContextBuilderArguments(arguments)
        }
        if arguments["provider"] != nil { throw AdapterError.unsupportedProviderOverride }
        // v1.6.0's headless backend rejected `images` too, so the alias stays unsupported here.
        if OracleAttachmentContract.redactedArgumentKeys.contains(where: { arguments[$0] != nil }) {
            throw AdapterError.unsupportedAttachments
        }
        let additionalOracles: [String]?
        let route: OracleConversationRoute
        let input: OracleInput
        let resolvedStartRoster: OracleRoster?
        if toolName == "context_builder" {
            additionalOracles = nil
            let mode = try Self.contextBuilderMode(arguments["response_type"]?.stringValue)
            let roster = try await rosterResolver.resolveRoster(for: OracleRosterResolutionRequest(
                primaryModelOverride: arguments["model"]?.stringValue,
                newChat: true
            ))
            if roster.count == 1, arguments["context_pack_ref"] != nil {
                throw AdapterError.contextPackRequiresOracleGroup
            }

            if let rawReference = arguments["context_pack_ref"]?.stringValue {
                let reference: OracleFrozenPackReference
                do {
                    reference = try OracleFrozenPackReference(rawValue: rawReference)
                } catch {
                    throw AdapterError.invalidContextPackReference
                }
                let data: Data
                do {
                    data = try await store.loadArtifact(id: reference.artifactID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw AdapterError.contextPackUnavailable
                }
                let pack: OracleFrozenContextPack
                do {
                    pack = try OracleFrozenContextPack.decodeCanonical(data)
                } catch {
                    throw AdapterError.invalidContextPack
                }
                guard pack.mode == mode else { throw AdapterError.contextPackModeMismatch }
                input = try OracleInput(
                    mode: mode,
                    userMessage: pack.content,
                    context: OracleContextEnvelope(
                        content: .durableArtifact(id: reference.artifactID),
                        sha256: reference.artifactID,
                        provenance: pack.provenance
                    )
                )
            } else {
                guard let instructions = arguments["instructions"]?.stringValue else {
                    throw MCPError.invalidParams("context_builder requires instructions or context_pack_ref")
                }
                guard roster.count == 1 else { throw AdapterError.contextPackRequired }
                input = try OracleInput(mode: mode, userMessage: instructions)
            }
            route = .start(primaryModelOverride: arguments["model"]?.stringValue)
            resolvedStartRoster = roster
        } else {
            additionalOracles = try OracleAdditionalOraclesContract.parseArguments(arguments)
            guard let message = arguments["message"]?.stringValue else {
                throw MCPError.invalidParams("\(toolName) requires message")
            }
            input = try OracleInput(mode: Self.oracleMode(arguments["mode"]?.stringValue), userMessage: message)
            route = try OracleConversationRoute.resolve(
                chatID: arguments["chat_id"]?.stringValue,
                newChat: arguments["new_chat"]?.boolValue == true,
                modelOverride: arguments["model"]?.stringValue,
                whenMissingChatID: toolName == "oracle_send" ? .continueCurrent : .startNew,
                additionalOracles: additionalOracles
            )
            resolvedStartRoster = nil
        }

        switch route {
        case let .start(primaryModelOverride):
            let roster = if let resolvedStartRoster {
                resolvedStartRoster
            } else {
                try await rosterResolver.resolveRoster(for: OracleRosterResolutionRequest(
                    primaryModelOverride: primaryModelOverride,
                    newChat: true,
                    additionalOracles: additionalOracles
                ))
            }
            try await provider.validateOracleRoster(roster)
            if roster.count == 1 {
                let childPlan = try Self.childPlan(runID: runID, roster: roster)
                return InvocationPlan(
                    invocationID: invocationID,
                    runID: runID,
                    claimID: nil,
                    input: input,
                    route: .direct(modelID: roster.primary.modelID, conversationID: nil),
                    childLaunchPlan: childPlan
                )
            }
            let group = try OracleGroupDescriptor(size: roster.count)
            let members = try roster.orderedModels.enumerated().map { laneIndex, model in
                try OracleGroupMember(
                    laneID: OracleLaneID(index: laneIndex),
                    publicChatID: UUID().uuidString,
                    model: model
                )
            }
            let claimID = UUID()
            let childPlan = try Self.childPlan(
                runID: runID,
                group: group,
                claimID: claimID,
                roster: roster
            )
            return InvocationPlan(
                invocationID: invocationID,
                runID: runID,
                claimID: claimID,
                input: input,
                route: .startGroup(group: group, roster: roster, members: members),
                childLaunchPlan: childPlan
            )

        case let .continuation(chatID):
            if let group = try await store.load(member: OracleMemberLookup(publicChatID: chatID), owner: owner) {
                return try await groupContinuationPlan(
                    group: group,
                    invocationID: invocationID,
                    runID: runID,
                    input: input
                )
            }
            guard let conversationID = UUID(uuidString: chatID),
                  await provider.conversationReference(id: conversationID) != nil
            else {
                throw MCPError.invalidParams("Unknown direct Oracle chat_id. Use a direct-conversation chat_id or set new_chat=true.")
            }
            let configured = try await rosterResolver.resolveRoster(for: OracleRosterResolutionRequest(newChat: false))
            let directRoster = try OracleRoster(primary: configured.primary)
            try await provider.validateOracleRoster(directRoster)
            let childPlan = try Self.childPlan(runID: runID, roster: directRoster)
            return InvocationPlan(
                invocationID: invocationID,
                runID: runID,
                claimID: nil,
                input: input,
                route: .direct(modelID: directRoster.primary.modelID, conversationID: conversationID),
                childLaunchPlan: childPlan
            )

        case .implicitContinuation:
            let latestDirect = await provider.latestConversationReference()
            if case let .group(group)? = try await store.loadMostRecentConversation(owner: owner),
               Self.prefersGroup(group, overDirectUpdatedAt: latestDirect?.updatedAt)
            {
                return try await groupContinuationPlan(
                    group: group,
                    invocationID: invocationID,
                    runID: runID,
                    input: input
                )
            }
            let configured = try await rosterResolver.resolveRoster(for: OracleRosterResolutionRequest(newChat: false))
            let directRoster = try OracleRoster(primary: configured.primary)
            try await provider.validateOracleRoster(directRoster)
            return try InvocationPlan(
                invocationID: invocationID,
                runID: runID,
                claimID: nil,
                input: input,
                route: .direct(
                    modelID: directRoster.primary.modelID,
                    conversationID: latestDirect?.id
                ),
                childLaunchPlan: Self.childPlan(runID: runID, roster: directRoster)
            )
        }
    }

    private static func prefersGroup(
        _ group: OracleGroupDocument,
        overDirectUpdatedAt latestDirectAt: Date?
    ) -> Bool {
        latestDirectAt.map { $0 <= group.updatedAt } ?? true
    }

    private func groupContinuationPlan(
        group: OracleGroupDocument,
        invocationID: UUID,
        runID: UUID,
        input: OracleInput
    ) async throws -> InvocationPlan {
        try await provider.validateOracleRoster(group.roster)
        let claimID = UUID()
        let childPlan = try Self.childPlan(
            runID: runID,
            group: group.group,
            claimID: claimID,
            roster: group.roster
        )
        return InvocationPlan(
            invocationID: invocationID,
            runID: runID,
            claimID: claimID,
            input: input,
            route: .continueGroup(
                groupID: group.group.id,
                expectedRevision: group.revision,
                roster: group.roster
            ),
            childLaunchPlan: childPlan
        )
    }

    private func execute(_ plan: InvocationPlan, request: DomainPhysicalToolRequest) async throws -> Value {
        switch plan.route {
        case .direct:
            throw AdapterError.missingPreparedInvocation
        case let .startGroup(group, roster, members):
            guard !isShuttingDown else { throw CancellationError() }
            guard let claimID = plan.claimID else { throw AdapterError.childCarrierMismatch }
            let bundle = try groupCarrierBundle(for: plan, group: group)
            let completion = try await executeGrouped(
                OracleGroupRuntime.Request(
                    invocationID: plan.invocationID,
                    runID: plan.runID,
                    claimID: claimID,
                    input: plan.input,
                    intent: .start(
                        .init(
                            group: group,
                            owner: owner,
                            name: String(plan.input.userMessage.prefix(80)),
                            roster: roster,
                            members: members
                        )
                    )
                ),
                bundle: bundle,
                request: request
            )
            return await Self.groupValue(completion.result, terminalDocument: completion.terminalDocument, owner: owner)
        case let .continueGroup(groupID, expectedRevision, roster):
            guard !isShuttingDown else { throw CancellationError() }
            guard let claimID = plan.claimID else { throw AdapterError.childCarrierMismatch }
            let group = try OracleGroupDescriptor(id: groupID, size: roster.count)
            let bundle = try groupCarrierBundle(for: plan, group: group)
            let completion = try await executeGrouped(
                OracleGroupRuntime.Request(
                    invocationID: plan.invocationID,
                    runID: plan.runID,
                    claimID: claimID,
                    input: plan.input,
                    intent: .continuation(
                        .init(
                            group: group,
                            owner: owner,
                            observedRevision: expectedRevision,
                            expectedRoster: roster
                        )
                    )
                ),
                bundle: bundle,
                request: request
            )
            return await Self.groupValue(completion.result, terminalDocument: completion.terminalDocument, owner: owner)
        }
    }

    private func executeGrouped(
        _ request: OracleGroupRuntime.Request,
        bundle: DomainChildLaunchCarrierBundle,
        request physicalRequest: DomainPhysicalToolRequest
    ) async throws -> OracleGroupRuntime.Completion {
        let provider = provider
        do {
            return try await groupRuntime.execute(
                request,
                callbacks: .init(
                    executeLane: { invocation in
                        guard let carrier = bundle.carrier(for: invocation.member.laneID) else {
                            throw AdapterError.childCarrierMismatch
                        }
                        let prompt = Self.prompt(
                            turns: invocation.priorTerminalTurns,
                            laneIndex: invocation.member.laneID.index,
                            next: invocation.context.input.userMessage
                        )
                        let response = try await provider.runProviderOnce(
                            message: prompt,
                            providerID: invocation.member.model.providerID,
                            model: invocation.member.model.modelID,
                            request: physicalRequest,
                            purpose: .oracleGroup,
                            carrierEnvironment: carrier.environment
                        )
                        return OracleLaneExecutionResponse(response: response)
                    }
                )
            )
        } catch let error as OracleGroupRuntime.RuntimeError {
            throw mapRuntimeError(error)
        }
    }

    private func mapRuntimeError(_ error: OracleGroupRuntime.RuntimeError) -> Error {
        switch error {
        case .settlementFailed:
            error
        case .rosterConflict:
            AdapterError.rosterConflict
        case .continuationMissing:
            AdapterError.continuationMissing
        case .continuationChanged:
            AdapterError.continuationChanged
        case .invalidPreparedTurn:
            AdapterError.invalidPreparedTurn
        case .singleLaneBypassRequired:
            AdapterError.singleLaneBypassRequired
        }
    }

    private func groupCarrierBundle(
        for plan: InvocationPlan,
        group: OracleGroupDescriptor
    ) throws -> DomainChildLaunchCarrierBundle {
        guard let bundle = DomainChildLaunchContext.bundle,
              bundle.plan.runID == plan.runID,
              bundle.plan.oracleGroupID == group.id,
              bundle.plan.oracleGroupClaimID == plan.claimID,
              bundle.carriers.count == group.size,
              bundle.plan.lanes.map(\.launchID) == plan.childLaunchPlan.lanes.map(\.launchID),
              bundle.plan.lanes.map(\.providerIdentifier) == plan.childLaunchPlan.lanes.map(\.providerIdentifier),
              bundle.plan.lanes.map(\.oracleLaneID) == plan.childLaunchPlan.lanes.map(\.oracleLaneID)
        else {
            throw AdapterError.childCarrierMismatch
        }
        return bundle
    }

    private func groupLog(_ group: OracleGroupDocument, member: OracleGroupMember, limit: Int, includeUser: Bool) async -> Value {
        let laneIndex = member.laneID.index
        let allItems = Self.groupTurnItems(turns: group.turns, laneIndex: laneIndex, includeUser: true, includeEmptyPartial: true)
        let trimmed = Array(allItems.suffix(limit))
        let messages: [Value] = trimmed.map { item in
            .object(["role": .string(item.role.rawValue), "text": .string(item.text)])
        }
        let owner = owner
        let groupID = group.group.id.rawValue
        let memberID = member.memberID.rawValue
        let publicChatID = member.publicChatID
        let actions = await Task.detached(priority: .userInitiated) {
            trimmed.enumerated().compactMap { idx, item -> Value? in
                if item.role == .user, !includeUser { return nil }
                if item.source == .partialResponse, item.text.isEmpty { return nil }
                let locator = OracleLogPage.makeHeadlessGroupTurnLocator(
                    owner: owner, groupID: groupID, laneIndex: laneIndex,
                    memberID: memberID, publicChatID: publicChatID, turnID: item.turnID,
                    role: item.role, source: item.source, outcome: item.outcome, text: item.text
                )
                var actionArgs: [String: Value] = [
                    "op": .string("read"),
                    "chat_id": .string(publicChatID),
                    "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                ]
                if item.role == .user { actionArgs["include_user"] = .bool(true) }
                return OracleLogPage.ActionEntry(
                    index: .row(idx),
                    role: item.role,
                    source: item.source,
                    totalBytes: item.text.utf8.count,
                    nextActionArguments: actionArgs
                ).toValue()
            }
        }.value
        var object: [String: Value] = [
            "chat_id": .string(publicChatID),
            "messages": .array(messages),
            "oracle_group_id": .string(groupID.uuidString),
            "lane_index": .int(laneIndex),
            "oracle_count": .int(group.group.size),
            "root_chat_id": .string(group.members[0].publicChatID)
        ]
        if !actions.isEmpty {
            object["actions"] = .array(actions)
        }
        return .object(object)
    }

    private static func childPlan(
        runID: UUID,
        group: OracleGroupDescriptor? = nil,
        claimID: UUID? = nil,
        roster: OracleRoster
    ) throws -> DomainChildLaunchPlan {
        let lanes = try roster.orderedModels.enumerated().map { index, model in
            try DomainChildLaunchLanePlan(
                providerIdentifier: model.providerID ?? DirectHeadlessOracleRosterResolver.providerID,
                oracleLaneID: group == nil ? nil : OracleLaneID(index: index)
            )
        }
        return try DomainChildLaunchPlan(
            runID: runID,
            oracleGroupID: group?.id,
            oracleGroupClaimID: claimID,
            lanes: lanes,
            approvalMetadata: ["oracle_count": "\(roster.count)"]
        )
    }

    private static func prompt(turns: [OracleTurnRecord], laneIndex: Int, next: String) -> String {
        var messages: [(String, String)] = []
        for turn in turns where turn.state == .terminal {
            messages.append(("user", turn.input.userMessage))
            guard turn.results.indices.contains(laneIndex) else { continue }
            let result = turn.results[laneIndex]
            if let response = result.response ?? result.error?.partialResponse {
                messages.append(("assistant", response))
            }
        }
        guard !messages.isEmpty else { return next }
        return messages.map { "\($0.0): \($0.1)" }.joined(separator: "\n\n") + "\n\nuser: " + next
    }

    private static func groupTurnItems(
        turns: [OracleTurnRecord],
        laneIndex: Int,
        includeUser: Bool,
        includeEmptyPartial: Bool = false
    ) -> [HeadlessGroupTurnItem] {
        var items: [HeadlessGroupTurnItem] = []
        for turn in turns where turn.state == .terminal {
            if includeUser {
                items.append(HeadlessGroupTurnItem(
                    turnID: turn.id.rawValue,
                    role: .user,
                    source: .text,
                    outcome: "completed",
                    text: turn.input.userMessage
                ))
            }
            guard turn.results.indices.contains(laneIndex) else { continue }
            let result = turn.results[laneIndex]
            if result.status == .completed, let response = result.response {
                items.append(HeadlessGroupTurnItem(
                    turnID: turn.id.rawValue,
                    role: .assistant,
                    source: .response,
                    outcome: result.status.rawValue,
                    text: response
                ))
            } else if let partial = result.error?.partialResponse, includeEmptyPartial || !partial.isEmpty {
                items.append(HeadlessGroupTurnItem(
                    turnID: turn.id.rawValue,
                    role: .assistant,
                    source: .partialResponse,
                    outcome: result.status.rawValue,
                    text: partial
                ))
            }
        }
        return items
    }

    private static func oracleMode(_ raw: String?) throws -> OracleMode {
        guard let raw else { return .chat }
        guard let mode = OracleMode(rawValue: raw) else {
            throw MCPError.invalidParams("Oracle mode must be chat, plan, or review.")
        }
        return mode
    }

    static let contextBuilderArgumentNames: Set<String> = [
        "instructions", "context_pack_ref", "response_type", "model"
    ]

    /// Validate before route/launch preparation so unsupported app capabilities never
    /// cause provider work or changes to durable conversation state.
    nonisolated static func validateContextBuilderArguments(_ arguments: [String: Value]) throws {
        if arguments["oracle_preset"] != nil { throw AdapterError.appOnlyOraclePreset }
        if arguments["provider"] != nil { throw AdapterError.unsupportedProviderOverride }
        if let unsupported = arguments.keys.sorted().first(where: { !contextBuilderArgumentNames.contains($0) }) {
            throw AdapterError.unsupportedContextBuilderArgument(unsupported)
        }
        for key in contextBuilderArgumentNames where arguments[key] != nil {
            guard arguments[key]?.stringValue != nil else { throw AdapterError.invalidContextBuilderArguments }
        }
        if let model = arguments["model"]?.stringValue,
           model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            throw AdapterError.invalidContextBuilderArguments
        }
        _ = try contextBuilderMode(arguments["response_type"]?.stringValue)
        let hasInstructions = arguments["instructions"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasPack = arguments["context_pack_ref"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard hasInstructions != hasPack,
              !(arguments["instructions"] != nil && arguments["context_pack_ref"] != nil)
        else { throw AdapterError.invalidContextBuilderArguments }
    }

    private nonisolated static func contextBuilderMode(_ raw: String?) throws -> OracleMode {
        switch raw {
        case nil, "question": .chat
        case "plan": .plan
        case "review": .review
        case "clarify": throw AdapterError.unsupportedContextBuilderDiscovery
        default: throw AdapterError.invalidContextBuilderResponseType
        }
    }

    private struct HeadlessGroupActionSeed {
        let laneIndex: Int
        let memberID: UUID
        let publicChatID: String
        let source: OracleLogPage.SourceKind
        let outcome: String
        let text: String
    }

    private static func groupValue(
        _ result: OracleGroupResult,
        terminalDocument: OracleGroupDocument,
        owner: OracleConversationOwner
    ) async -> Value {
        var object = OracleGroupMCPCodec.groupFields(result)
        object.merge([
            "chat_id": .string(result.primary.chatID),
            "response": result.primary.response.map(Value.string) ?? .null,
            "backend": .string("headless")
        ]) { _, new in new }
        if let turn = terminalDocument.turns.last,
           turn.state == .terminal,
           turn.results.count == terminalDocument.members.count
        {
            let groupID = terminalDocument.group.id.rawValue
            let turnID = turn.id.rawValue
            let seeds: [HeadlessGroupActionSeed] = turn.results.enumerated().compactMap { index, laneResult in
                let member = terminalDocument.members[index]
                if laneResult.status == .completed, let response = laneResult.response {
                    return HeadlessGroupActionSeed(
                        laneIndex: index,
                        memberID: member.memberID.rawValue,
                        publicChatID: member.publicChatID,
                        source: .response,
                        outcome: laneResult.status.rawValue,
                        text: response
                    )
                } else if let partial = laneResult.error?.partialResponse, !partial.isEmpty {
                    return HeadlessGroupActionSeed(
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
            let actions = await Task.detached(priority: .userInitiated) {
                seeds.map { seed in
                    let locator = OracleLogPage.makeHeadlessGroupTurnLocator(
                        owner: owner,
                        groupID: groupID,
                        laneIndex: seed.laneIndex,
                        memberID: seed.memberID,
                        publicChatID: seed.publicChatID,
                        turnID: turnID,
                        role: .assistant,
                        source: seed.source,
                        outcome: seed.outcome,
                        text: seed.text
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
            if !actions.isEmpty {
                object["actions"] = .array(actions)
            }
        }
        return .object(object)
    }
}
