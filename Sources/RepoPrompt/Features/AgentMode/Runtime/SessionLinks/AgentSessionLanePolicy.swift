import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Pre-allocation policy for ordinary, top-level sessions created by an overseer.
enum AgentSessionLanePolicy {
    static let agentSessionLaneMaximumCount = 12

    enum RoleResolutionError: Error, Equatable {
        case roleUnavailable
    }

    struct RoleSelection: Equatable {
        let role: AgentModelCatalog.TaskLabelKind
        let agentRaw: String
        let modelRaw: String
        let reasoningEffortRaw: String?
        let modelParameterSelections: [ACPModelParameterSelection]
    }

    @MainActor
    static func matches(
        _ selection: AgentSessionLanePolicy.RoleSelection,
        session: AgentTabSession
    ) -> Bool {
        guard session.selectedAgent.rawValue == selection.agentRaw,
              selection.reasoningEffortRaw.map({ session.selectedReasoningEffortRaw == $0 }) ?? true
        else { return false }
        if session.selectedAgent == .codexExec {
            let requested = CodexModelSpecifier(raw: selection.modelRaw)
            let installed = CodexModelSpecifier(raw: session.selectedModelRaw)
            return requested.baseModel == installed.baseModel
                && requested.serviceTier == installed.serviceTier
        }
        if session.selectedAgent.usesClaudeNativeRuntime {
            return ClaudeModelSpecifier(raw: selection.modelRaw).baseModel
                == ClaudeModelSpecifier(raw: session.selectedModelRaw).baseModel
        }
        return session.selectedModelRaw == selection.modelRaw
    }

    static func resolveModel(
        _ modelID: String,
        availability: AgentModelCatalog.AvailabilityContext
    ) throws -> RoleSelection {
        let selection = try AgentModelCatalogRuntime.shared.selection(modelID, availability: availability)
        guard AgentModelCatalog.AgentSelectionSurface.general.allows(selection.agent) else {
            throw AgentModelCatalogRuntime.AdmissionError.unavailable
        }
        // Default selection label only: lane creation consumes the model fields and creates
        // an ordinary top-level session, without installing an MCP task role or permissions.
        return RoleSelection(
            role: .pair, agentRaw: selection.agent.rawValue,
            modelRaw: selection.storedModelRaw, reasoningEffortRaw: selection.reasoningEffortRaw,
            modelParameterSelections: []
        )
    }

    @MainActor
    static func resolveRole(
        _ rawRole: String?,
        availability: AgentModelCatalog.AvailabilityContext,
        workspaceID: UUID,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) throws -> RoleSelection {
        let normalized = rawRole?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "pair"
        guard let role = AgentModelCatalog.TaskLabelKind(rawValue: normalized) else {
            throw RoleResolutionError.roleUnavailable
        }
        let effective: AgentModelCatalog.NormalizedAgentSelection
        let modelParameters: [ACPModelParameterSelection]
        if let resolution = MCPAgentRoleDefaultsService.effectiveSelection(
            for: role,
            availability: availability,
            workspaceID: workspaceID,
            settingsStore: settingsStore
        ) {
            guard !resolution.overrideUnavailable else { throw RoleResolutionError.roleUnavailable }
            effective = resolution.effective
            modelParameters = resolution.modelParameters
        } else {
            // A lane may use an executable explicit pin even when the role chain has no
            // recommendation. Do not synthesize a recommendation row or substitute a pin.
            let store = settingsStore ?? GlobalSettingsStore.shared
            guard let storedSelection = MCPAgentRoleDefaultsService.executableStoredSelection(
                for: role,
                overrides: store.mcpAgentRoleOverrides(workspaceID: workspaceID),
                roleModelParameters: store.mcpAgentRoleModelParameters(workspaceID: workspaceID),
                availability: availability
            ) else { throw RoleResolutionError.roleUnavailable }
            effective = storedSelection.selection
            modelParameters = storedSelection.modelParameters
        }
        guard AgentModelCatalog.AgentSelectionSurface.general.allows(effective.agent),
              AgentModelCatalog.isValid(
                  rawModel: effective.modelRaw,
                  for: effective.agent,
                  availability: availability
              )
        else {
            throw RoleResolutionError.roleUnavailable
        }
        let effort: (model: String?, effort: String?) = switch effective.agent {
        case .antigravity, .devin:
            // These providers encode effort in the model ID, not in a separate session field.
            (effective.modelRaw, nil)
        default:
            AgentExternalMCPRunStarter.extractReasoningEffort(from: effective.modelRaw)
        }
        return RoleSelection(
            role: role,
            agentRaw: effective.agent.rawValue,
            modelRaw: effort.model ?? effective.modelRaw,
            reasoningEffortRaw: effort.effort,
            modelParameterSelections: modelParameters
        )
    }
}
