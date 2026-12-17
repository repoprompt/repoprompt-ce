import Combine
import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    func remoteCodexToolBinding() -> (binding: AgentProviderControlsBinding, isMutable: Bool) {
        let binding = providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
        let hasActiveCodexRun = sessions.values.contains {
            $0.selectedAgent == .codexExec && $0.runState.isActive
        }
        return (binding, !hasActiveCodexRun)
    }

    func mcpApplyRemoteCodexToolMutation(
        settingID: String,
        enabled: Bool,
        expectedRevision: Int
    ) throws -> AgentProviderControlsBinding {
        let current = remoteCodexToolBinding()
        guard current.isMutable else {
            throw MCPError.invalidParams("Tool controls are locked during an active Codex run.")
        }
        guard current.binding.revision == expectedRevision else {
            throw MCPError.invalidParams("Tool settings changed on the Mac. Refresh and try again.")
        }
        let mutation: CodexToolSettingMutation
        switch settingID {
        case "bash": mutation = .bashTool(enabled: enabled)
        case "search": mutation = .searchTool(enabled: enabled)
        case "goals": mutation = .goalSupport(enabled: enabled)
        case "reasoning_summaries": mutation = .reasoningSummaries(enabled: enabled)
        default:
            guard settingID.hasPrefix("mcp:"),
                  let tools = current.binding.codexTools
            else { throw MCPError.invalidParams("Unknown Codex tool setting.") }
            let serverName = String(settingID.dropFirst(4))
            guard let entry = tools.mcpServerEntries.first(where: {
                $0.normalizedName.caseInsensitiveCompare(serverName) == .orderedSame
            }) else { throw MCPError.invalidParams("That MCP server is no longer available.") }
            guard entry.normalizedName.caseInsensitiveCompare(MCPIntegrationHelper.repoPromptMCPServerName) != .orderedSame else {
                throw MCPError.invalidParams("RepoPromptCE is required and cannot be disabled.")
            }
            mutation = .mcpServer(normalizedName: entry.normalizedName, enabled: enabled)
        }
        applyCodexToolSettingMutation(mutation)
        return providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
    }

    static func remoteSelectableDiscoveryAgent(
        for agent: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentModelCatalog.DiscoveryAgent? {
        guard AgentModelCatalog.isAgentAvailable(agent, availability: availability) else { return nil }
        let options = codexCoordinator.modelOptions(
            for: agent,
            availability: availability,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: false
        )
        let visible = options.filter { !$0.isPlaceholderDefault }
        let selectable = visible.isEmpty ? options : visible
        guard !selectable.isEmpty else { return nil }
        return AgentModelCatalog.discoveryAgent(
            agent,
            availability: availability,
            modelOptions: selectable,
            preferredModelRaw: AgentModelCatalog.defaultModelRaw(
                for: agent,
                availability: availability,
                codexDynamicModels: codexDynamicModels
            )
        )
    }

    static func remoteDiscoveryAgents(
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> [AgentProviderKind: AgentModelCatalog.DiscoveryAgent] {
        AgentModelCatalog.selectableAgents(availability: availability).reduce(into: [:]) { result, agent in
            result[agent] = remoteSelectableDiscoveryAgent(
                for: agent,
                availability: availability,
                codexCoordinator: codexCoordinator,
                codexDynamicModels: codexDynamicModels
            )
        }
    }

    static func remoteSessionSelectionCapabilities(
        for session: TabSession,
        availability: AgentModelCatalog.AvailabilityContext,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> AgentSessionSelectionCapabilities? {
        let allowedAgents = AgentModelCatalog.selectableAgents(availability: availability).filter {
            discoveryAgents[$0] != nil && session.permitsMCPProviderSelection($0)
        }
        return buildRemoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[session.selectedAgent],
            allowedAgents: allowedAgents,
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw,
            isMutable: !session.runState.isActive && !hasBlockingInteraction(session)
                && session.pendingHandoff.providerSwitchDelivery == nil
        )
    }

    static func remoteDefaultSelection(
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentSessionResolvedConfiguration {
        let normalized = freshComposerSelection(
            availability: availability,
            codexDynamicModels: codexDynamicModels
        )
        let discoveryAgent = remoteSelectableDiscoveryAgent(
            for: normalized.agent,
            availability: availability,
            codexCoordinator: codexCoordinator,
            codexDynamicModels: codexDynamicModels
        )
        let selectedModel = discoveryAgent.flatMap {
            Self.discoveryModel(matching: normalized.modelRaw, in: $0)
        }
        let preferredEffort = normalized.agent == .codexExec
            ? CodexAgentToolPreferences.lastUsedReasoningEffort(forModelRaw: normalized.modelRaw)?.rawValue
            : nil
        return AgentSessionResolvedConfiguration(
            agentRaw: normalized.agent.rawValue,
            modelRaw: selectedModel?.id ?? normalized.modelRaw,
            reasoningEffortRaw: selectedModel.flatMap {
                try? resolveRemoteReasoningEffort(for: $0, agent: normalized.agent, currentEffort: preferredEffort)
            }
        )
    }

    func remoteSelectableDiscoveryAgent(
        for agent: AgentProviderKind
    ) -> AgentModelCatalog.DiscoveryAgent? {
        guard availableAgents.contains(agent) else { return nil }
        let options = modelOptions(for: agent, includeClaudeEffortVariants: false)
        let visible = options.filter { !$0.isPlaceholderDefault }
        let selectable = visible.isEmpty ? options : visible
        guard !selectable.isEmpty else { return nil }

        return AgentModelCatalog.discoveryAgent(
            agent,
            availability: agentAvailabilityContext,
            modelOptions: selectable,
            preferredModelRaw: defaultModelRaw(for: agent)
        )
    }

    /// Pre-indexed model lookup for a `DiscoveryAgent` so snapshot projection resolves
    /// hundreds of persisted sessions in O(1) without rescanning model lists or hitting UserDefaults.
    struct RemoteDiscoveryModelLookup {
        let discoveryAgent: AgentModelCatalog.DiscoveryAgent
        let allowedModelRawValues: [String]
        private let byLowercasedID: [String: AgentModelCatalog.DiscoveryModel]
        private let byLowercasedStartTarget: [String: AgentModelCatalog.DiscoveryModel]
        private let byLowercasedCodexSlug: [String: AgentModelCatalog.DiscoveryModel]
        private let codexCatalogRecords: [CodexDynamicModelRecord]

        init(
            discoveryAgent: AgentModelCatalog.DiscoveryAgent,
            codexCatalogRecords: [CodexDynamicModelRecord] = []
        ) {
            self.discoveryAgent = discoveryAgent
            allowedModelRawValues = discoveryAgent.models.filter(\.available).map(\.id)
            var byID: [String: AgentModelCatalog.DiscoveryModel] = [:]
            var byTarget: [String: AgentModelCatalog.DiscoveryModel] = [:]
            var bySlug: [String: AgentModelCatalog.DiscoveryModel] = [:]
            let records = discoveryAgent.agent == .codexExec
                ? (codexCatalogRecords.isEmpty ? CodexDynamicModelStore.load() : codexCatalogRecords)
                : []
            self.codexCatalogRecords = records
            for model in discoveryAgent.models {
                let idKey = model.id.lowercased()
                if byID[idKey] == nil {
                    byID[idKey] = model
                }
                for target in model.startTargets {
                    let targetKey = target.modelRaw.lowercased()
                    if byTarget[targetKey] == nil {
                        byTarget[targetKey] = model
                    }
                }
                if discoveryAgent.agent == .codexExec {
                    let slugKey = Self.codexSlug(forModelRaw: model.id, records: records)
                    if bySlug[slugKey] == nil {
                        bySlug[slugKey] = model
                    }
                }
            }
            byLowercasedID = byID
            byLowercasedStartTarget = byTarget
            byLowercasedCodexSlug = bySlug
        }

        func matching(_ rawModel: String) -> AgentModelCatalog.DiscoveryModel? {
            let lowered = rawModel.lowercased()
            if let exact = byLowercasedID[lowered] {
                return exact
            }
            if let targetMatch = byLowercasedStartTarget[lowered] {
                return targetMatch
            }
            guard discoveryAgent.agent == .codexExec else { return nil }
            let requestedSlug = Self.codexSlug(forModelRaw: rawModel, records: codexCatalogRecords)
            return byLowercasedCodexSlug[requestedSlug]
        }

        private static func codexSlug(forModelRaw rawModel: String, records: [CodexDynamicModelRecord]) -> String {
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
            else {
                return AgentModel.defaultModel.rawValue
            }
            let baseID = CodexServiceTierVariantCatalog.serviceTierAwareBaseID(
                for: trimmed,
                catalogRecords: { records }
            )
            let normalized = baseID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized.isEmpty ? AgentModel.defaultModel.rawValue : normalized
        }
    }

    static func remoteDiscoveryModelLookups(
        from discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> [AgentProviderKind: RemoteDiscoveryModelLookup] {
        let codexRecords = discoveryAgents[.codexExec] != nil ? CodexDynamicModelStore.load() : []
        return discoveryAgents.mapValues { agent in
            RemoteDiscoveryModelLookup(
                discoveryAgent: agent,
                codexCatalogRecords: agent.agent == .codexExec ? codexRecords : []
            )
        }
    }

    func remoteDiscoveryAgents() -> [AgentProviderKind: AgentModelCatalog.DiscoveryAgent] {
        availableAgents.reduce(into: [:]) { result, agent in
            result[agent] = remoteSelectableDiscoveryAgent(for: agent)
        }
    }

    func mcpSessionSelectionCapabilities(
        tabID: UUID,
        sessionID: UUID,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent],
        discoveryLookups: [AgentProviderKind: RemoteDiscoveryModelLookup]? = nil
    ) -> AgentSessionSelectionCapabilities? {
        guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[session.selectedAgent],
            discoveryLookup: discoveryLookups?[session.selectedAgent],
            allowedAgents: availableAgents.filter { discoveryAgents[$0] != nil && canSelectAgent($0, for: session) },
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw,
            isMutable: !session.runState.isActive && !Self.hasBlockingInteraction(session)
                && session.pendingHandoff.providerSwitchDelivery == nil
        )
    }

    func mcpPersistedSessionSelectionCapabilities(
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        isMutable: Bool,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent],
        discoveryLookups: [AgentProviderKind: RemoteDiscoveryModelLookup]? = nil
    ) -> AgentSessionSelectionCapabilities? {
        guard let agentRaw,
              let agent = AgentProviderKind(rawValue: agentRaw),
              let modelRaw,
              !modelRaw.isEmpty
        else {
            return nil
        }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[agent],
            discoveryLookup: discoveryLookups?[agent],
            allowedAgents: availableAgents.filter {
                discoveryAgents[$0] != nil && ($0 == agent || (agent.usesClaudeNativeRuntime && $0.usesClaudeNativeRuntime))
            },
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable
        )
    }

    private func remoteSessionSelectionCapabilities(
        discoveryAgent: AgentModelCatalog.DiscoveryAgent?,
        discoveryLookup: RemoteDiscoveryModelLookup? = nil,
        allowedAgents: [AgentProviderKind],
        modelRaw: String,
        reasoningEffortRaw: String?,
        isMutable: Bool
    ) -> AgentSessionSelectionCapabilities? {
        Self.buildRemoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgent,
            discoveryLookup: discoveryLookup,
            allowedAgents: allowedAgents,
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable
        )
    }

    static func buildRemoteSessionSelectionCapabilities(
        discoveryAgent: AgentModelCatalog.DiscoveryAgent?,
        discoveryLookup: RemoteDiscoveryModelLookup? = nil,
        allowedAgents: [AgentProviderKind],
        modelRaw: String,
        reasoningEffortRaw: String?,
        isMutable: Bool
    ) -> AgentSessionSelectionCapabilities? {
        guard let discoveryAgent else { return nil }
        let discoveryModel = discoveryLookup?.matching(modelRaw) ?? Self.discoveryModel(matching: modelRaw, in: discoveryAgent)
        let efforts = discoveryModel?.remoteReasoningEfforts(for: discoveryAgent.agent).map(\.id) ?? []
        let selectionReason = isMutable ? nil : "Model and reasoning controls are locked in the current chat state."
        let allowedModels = discoveryLookup?.allowedModelRawValues ?? discoveryAgent.models.filter(\.available).map(\.id)
        return AgentSessionSelectionCapabilities(
            allowedAgentRawValues: allowedAgents.map(\.rawValue),
            allowedModelRawValues: allowedModels,
            allowedReasoningEffortRawValues: efforts,
            resolvedModelRaw: discoveryModel?.id ?? modelRaw,
            resolvedReasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable,
            agentUnavailableReason: allowedAgents.count > 1 ? selectionReason : "Start a new chat to switch providers.",
            selectionUnavailableReason: selectionReason
        )
    }

    static func resolveRemoteReasoningEffort(
        for model: AgentModelCatalog.DiscoveryModel,
        agent: AgentProviderKind,
        requestedEffort: String? = nil,
        currentEffort: String?
    ) throws -> String? {
        let allowed = model.remoteReasoningEfforts(for: agent).map(\.id)
        if let requestedEffort {
            let normalized = agent == .codexExec
                ? CodexReasoningEffort.parse(requestedEffort)?.rawValue
                : requestedEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let normalized, allowed.contains(normalized) else {
                throw MCPError.invalidParams("The requested reasoning effort is unavailable for \(model.name).")
            }
            return normalized
        }
        if let currentEffort, allowed.contains(currentEffort) { return currentEffort }
        return model.remoteDefaultReasoningEffort(for: agent)
    }

    func resolveRemoteLaunchSelection(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?
    ) async throws -> AgentSessionResolvedConfiguration {
        let session = await ensureSessionReady(tabID: tabID)
        let requestedAgent: AgentProviderKind
        if let agentRaw {
            guard let exactAgent = availableAgents.first(where: {
                $0.rawValue.caseInsensitiveCompare(agentRaw) == .orderedSame
            }) else {
                throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
            }
            requestedAgent = exactAgent
        } else {
            requestedAgent = session.selectedAgent
        }
        guard let discoveryAgent = remoteSelectableDiscoveryAgent(for: requestedAgent) else {
            throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
        }

        let currentModel = requestedAgent == session.selectedAgent
            ? Self.discoveryModel(matching: session.selectedModelRaw, in: discoveryAgent)
            : nil
        let requestedModel: AgentModelCatalog.DiscoveryModel
        if let modelRaw {
            guard let exactModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent),
                  exactModel.available
            else {
                throw MCPError.invalidParams("The requested model is unavailable for \(requestedAgent.displayName).")
            }
            requestedModel = exactModel
        } else if let currentModel {
            requestedModel = currentModel
        } else if let defaultModel = Self.defaultDiscoveryModel(in: discoveryAgent) {
            requestedModel = defaultModel
        } else {
            throw MCPError.invalidParams("No configurable model is available for \(requestedAgent.displayName).")
        }

        let currentEffort: String? = if requestedModel.id == currentModel?.id {
            requestedAgent.usesClaudeNativeRuntime ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        } else {
            nil
        }
        let requestedEffort = try Self.resolveRemoteReasoningEffort(
            for: requestedModel, agent: requestedAgent, requestedEffort: reasoningEffortRaw, currentEffort: currentEffort
        )

        return AgentSessionResolvedConfiguration(
            agentRaw: requestedAgent.rawValue,
            modelRaw: requestedModel.id,
            reasoningEffortRaw: requestedEffort
        )
    }

    func currentRemoteSelection(tabID: UUID, sessionID: UUID) -> AgentSessionResolvedConfiguration? {
        guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
        let model = remoteSelectableDiscoveryAgent(for: session.selectedAgent).flatMap {
            Self.discoveryModel(matching: session.selectedModelRaw, in: $0)
        }
        return AgentSessionResolvedConfiguration(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: model?.id ?? session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        )
    }

    func mcpConfigureRemoteSession(
        tabID: UUID,
        sessionID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: MCPWorkspaceTargetAuthority? = nil
    ) async throws -> AgentSessionResolvedConfiguration {
        if let existing = sessions[tabID],
           existing.activeAgentSessionID == sessionID,
           existing.runState.isActive || Self.hasBlockingInteraction(existing)
        {
            throw MCPError.invalidParams("Model and effort controls are locked during an active run.")
        }
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        guard session.activeAgentSessionID == sessionID else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        guard !session.runState.isActive, !Self.hasBlockingInteraction(session) else {
            throw MCPError.invalidParams("Model and effort controls are locked during an active run.")
        }

        let requestedAgent: AgentProviderKind
        if let agentRaw {
            guard let exactAgent = availableAgents.first(where: {
                $0.rawValue.caseInsensitiveCompare(agentRaw) == .orderedSame
            }), canSelectAgent(exactAgent, for: session) else {
                throw MCPError.invalidParams("The provider is locked for this chat. Start a new chat to switch providers.")
            }
            requestedAgent = exactAgent
        } else {
            requestedAgent = session.selectedAgent
        }
        guard let discoveryAgent = remoteSelectableDiscoveryAgent(for: requestedAgent) else {
            throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
        }

        let currentModel = requestedAgent == session.selectedAgent
            ? Self.discoveryModel(matching: session.selectedModelRaw, in: discoveryAgent)
            : nil
        let requestedModel: AgentModelCatalog.DiscoveryModel
        if let modelRaw {
            guard let exactModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent),
                  exactModel.available
            else {
                throw MCPError.invalidParams("The requested model is unavailable for \(requestedAgent.displayName).")
            }
            requestedModel = exactModel
        } else if let currentModel {
            requestedModel = currentModel
        } else if let defaultModel = Self.defaultDiscoveryModel(in: discoveryAgent) {
            requestedModel = defaultModel
        } else {
            throw MCPError.invalidParams("No configurable model is available for \(requestedAgent.displayName).")
        }

        let currentEffort: String? = if requestedModel.id == currentModel?.id {
            requestedAgent.usesClaudeNativeRuntime ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        } else {
            nil
        }
        let requestedEffort = try Self.resolveRemoteReasoningEffort(
            for: requestedModel, agent: requestedAgent, requestedEffort: reasoningEffortRaw, currentEffort: currentEffort
        )

        try await mcpConfigureSession(
            tabID: tabID,
            agentRaw: requestedAgent.rawValue,
            modelRaw: requestedModel.id,
            reasoningEffortRaw: requestedEffort,
            requireInactiveRunState: true,
            validateDispatch: validateDispatch,
            workspaceAuthority: workspaceAuthority
        )
        let resolvedModel = Self.discoveryModel(matching: session.selectedModelRaw, in: discoveryAgent)
        return AgentSessionResolvedConfiguration(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: resolvedModel?.id ?? session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        )
    }

    static func discoveryModel(
        matching rawModel: String,
        in agent: AgentModelCatalog.DiscoveryAgent
    ) -> AgentModelCatalog.DiscoveryModel? {
        if let exact = agent.models.first(where: { $0.id.caseInsensitiveCompare(rawModel) == .orderedSame }) {
            return exact
        }
        if let targetMatch = agent.models.first(where: { model in
            model.startTargets.contains { $0.modelRaw.caseInsensitiveCompare(rawModel) == .orderedSame }
        }) {
            return targetMatch
        }
        guard agent.agent == .codexExec else { return nil }
        let requestedSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: rawModel)
        return agent.models.first { model in
            CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: model.id)
                .caseInsensitiveCompare(requestedSlug) == .orderedSame
        }
    }

    private static func defaultDiscoveryModel(
        in agent: AgentModelCatalog.DiscoveryAgent
    ) -> AgentModelCatalog.DiscoveryModel? {
        if let defaultTargetModel = agent.models.first(where: { $0.startTargets.contains(where: \.isDefault) }) {
            return defaultTargetModel
        }
        if let defaultRaw = agent.defaults.modelRaw,
           let match = discoveryModel(matching: defaultRaw, in: agent)
        {
            return match
        }
        return agent.models.first(where: \.available)
    }

    static func hasBlockingInteraction(_ session: TabSession) -> Bool {
        session.pendingAskUser != nil
            || session.pendingUserInputRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || session.pendingApproval != nil
            || session.pendingPermissionsRequest != nil
            || session.pendingCodexHookReview != nil
            || session.pendingWorktreeMergeReview != nil
            || session.pendingApplyEditsReview != nil
    }
}
