import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore

/// Shared metadata rendering and state filtering for agent_manage session responses.
/// Keeps the public state aliases identical across listing, create, resume, and stop.
@MainActor
enum AgentManageSessionSummary {
    static func object(
        sessionID: UUID?,
        name: String,
        lastModified: Date,
        itemCount: Int,
        agentRaw: String?,
        modelRaw: String?,
        stateRaw: String?,
        isLive: Bool,
        parentSessionID: UUID? = nil,
        isMCPOriginated: Bool = false,
        modelParameterSelections: [ACPModelParameterSelection] = []
    ) -> [String: Value] {
        let publicState = publicSessionState(raw: stateRaw)
        var obj: [String: Value] = [
            "session_id": sessionID.map { .string($0.uuidString) } ?? .null,
            "name": .string(name),
            "last_modified": .string(AgentMCPToolHelpers.timestamp(lastModified)),
            "item_count": .int(itemCount),
            "state": publicState.map(Value.string) ?? .null,
            "is_live": .bool(isLive)
        ]
        if let stateRaw, let publicState,
           normalizedStateToken(stateRaw) != normalizedStateToken(publicState)
        {
            obj["raw_state"] = .string(stateRaw)
        }
        if agentRaw != nil || modelRaw != nil {
            var agent: [String: Value] = [
                "id": agentRaw.map(Value.string) ?? .null,
                "model": modelRaw.map(Value.string) ?? .null
            ]
            let effectiveModelParameterSelections = AgentMCPModelParameterSupport.effectiveSelections(
                modelParameterSelections,
                agentRaw: agentRaw,
                modelRaw: modelRaw,
                resolver: ACPModelParameterResolver.effectiveSelections
            )
            if !effectiveModelParameterSelections.isEmpty {
                agent["model_parameters"] = .array(
                    AgentMCPModelParameterSupport.selectionValues(effectiveModelParameterSelections)
                )
            }
            obj["agent"] = .object(agent)
        }
        if let parentSessionID {
            obj["parent_session_id"] = .string(parentSessionID.uuidString)
        }
        if isMCPOriginated {
            obj["is_mcp_originated"] = .bool(true)
        }
        return obj
    }

    static func inventory(
        persisted: [AgentSessionMeta],
        index: [UUID: AgentSessionIndexEntry],
        normalizeSavedState: Bool,
        isLive: (AgentSessionIndexEntry) -> Bool
    ) -> [UUID: [String: Value]] {
        var entriesByID: [UUID: [String: Value]] = [:]
        entriesByID.reserveCapacity(max(persisted.count, index.count))
        // Indexed rows supersede disk rows, except for a missing spawn parent.
        // Avoid resolving provider parameters and formatting timestamps twice.
        let indexedIDs = Set(index.values.map(\.id))
        var parents: [UUID: UUID] = [:]
        for meta in persisted {
            if indexedIDs.contains(meta.id) {
                parents[meta.id] = meta.parentSessionID
                continue
            }
            entriesByID[meta.id] = object(
                sessionID: meta.id,
                name: meta.name,
                lastModified: meta.lastModified,
                itemCount: meta.itemCount,
                agentRaw: meta.agentKind,
                modelRaw: meta.agentModel,
                stateRaw: normalizeSavedState ? AgentSessionRestoreSupport.coldRestoredLastRunStateRaw(meta.lastRunState) : meta.lastRunState,
                isLive: false,
                parentSessionID: meta.parentSessionID,
                isMCPOriginated: meta.isMCPOriginated,
                modelParameterSelections: meta.acpModelParameterSelections
            )
        }

        for entry in index.values {
            if let parent = entry.parentSessionID { parents[entry.id] = parent }
            let live = isLive(entry)
            let state = normalizeSavedState && !live
                ? AgentSessionRestoreSupport.coldRestoredLastRunStateRaw(entry.lastRunStateRaw) : entry.lastRunStateRaw
            entriesByID[entry.id] = object(
                sessionID: entry.id,
                name: entry.name,
                lastModified: entry.savedAt,
                itemCount: entry.itemCount,
                agentRaw: entry.agentKindRaw,
                modelRaw: entry.agentModelRaw,
                stateRaw: state,
                isLive: live,
                parentSessionID: parents[entry.id],
                isMCPOriginated: entry.isMCPOriginated,
                modelParameterSelections: entry.acpModelParameterSelections
            )
        }
        return entriesByID
    }

    static func overlayLiveSessions(
        in entriesByID: inout [UUID: [String: Value]],
        localScope: AgentSessionRuntimeStore.Scope,
        workspaceID: UUID,
        tabName: (UUID) -> String?,
        detachedName: (AgentSessionRuntimeStore.Writer) -> String
    ) {
        for session in localScope.sessions.values {
            guard let id = session.activeAgentSessionID else { continue }
            entriesByID[id] = liveObject(
                session, id: id, name: tabName(session.tabID) ?? "Agent Session", previous: entriesByID[id]
            )
        }

        // Overlay live sessions owned by detached-retained canonical hosts for this workspace.
        for host in AgentSessionRuntimeStore.shared.retainedExecutionHosts {
            guard host.scope !== localScope,
                  host.route.identity.kind == .independent,
                  !host.route.isClosing,
                  !host.scope.isRetiring,
                  let activation = host.workspaceActivation,
                  activation.isCurrent,
                  activation.key.owner.workspaceID == workspaceID,
                  activation.owns(scope: host.scope, route: host.route),
                  !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { continue }
            for session in host.scope.sessions.values {
                guard let activeSessionID = session.activeAgentSessionID,
                      entriesByID[activeSessionID]?["is_live"]?.boolValue != true,
                      case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                          workspaceID: workspaceID, sessionID: activeSessionID
                      ),
                      writer.scope === host.scope,
                      writer.session === session
                else { continue }
                entriesByID[activeSessionID] = liveObject(
                    session, id: activeSessionID, name: detachedName(writer),
                    previous: entriesByID[activeSessionID]
                )
            }
        }
    }

    private static func liveObject(
        _ session: AgentTabSession,
        id: UUID,
        name: String,
        previous: [String: Value]?
    ) -> [String: Value] {
        object(
            sessionID: id,
            name: name,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            // A loading carrier has no provenance yet. Keep its immutable spawn parent until
            // a completed load supplies an authoritative parent (including nil).
            parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID
                : previous?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        )
    }

    static func matchesState(object: [String: Value], filter: String) -> Bool {
        let filterAliases = sessionStateAliases(for: filter)
        guard !filterAliases.isEmpty else { return false }
        let stateAliases = sessionStateAliases(for: object["state"]?.stringValue)
        let rawStateAliases = sessionStateAliases(for: object["raw_state"]?.stringValue)
        return !stateAliases.isDisjoint(with: filterAliases)
            || !rawStateAliases.isDisjoint(with: filterAliases)
    }

    private static func sessionStateAliases(for raw: String?) -> Set<String> {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        let compact = normalizedStateToken(raw)
        var aliases: Set<String> = [compact]
        if let publicState = publicSessionState(raw: raw) {
            aliases.insert(normalizedStateToken(publicState))
        }
        if aliases.contains(where: isWaitingStateToken) {
            aliases.formUnion([
                normalizedStateToken(AgentRunMCPSnapshot.Status.waitingForInput.rawValue),
                normalizedStateToken(AgentSessionRunState.waitingForUser.rawValue),
                normalizedStateToken(AgentSessionRunState.waitingForQuestion.rawValue),
                normalizedStateToken(AgentSessionRunState.waitingForApproval.rawValue)
            ])
        }
        return aliases
    }

    private static func publicSessionState(raw stateRaw: String?) -> String? {
        guard let stateRaw = stateRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !stateRaw.isEmpty else { return nil }
        if let runState = AgentSessionRunState(rawValue: stateRaw) {
            switch runState {
            case .waitingForUser, .waitingForQuestion, .waitingForApproval:
                return AgentRunMCPSnapshot.Status.waitingForInput.rawValue
            case .idle, .running, .completed, .cancelled, .failed:
                return runState.rawValue
            }
        }
        let compact = normalizedStateToken(stateRaw)
        if isWaitingStateToken(compact) {
            return AgentRunMCPSnapshot.Status.waitingForInput.rawValue
        }
        return stateRaw
    }

    private static func normalizedStateToken(_ state: String) -> String {
        state
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    private static func isWaitingStateToken(_ token: String) -> Bool {
        [
            normalizedStateToken(AgentRunMCPSnapshot.Status.waitingForInput.rawValue),
            normalizedStateToken(AgentSessionRunState.waitingForUser.rawValue),
            normalizedStateToken(AgentSessionRunState.waitingForQuestion.rawValue),
            normalizedStateToken(AgentSessionRunState.waitingForApproval.rawValue)
        ].contains(token)
    }
}
