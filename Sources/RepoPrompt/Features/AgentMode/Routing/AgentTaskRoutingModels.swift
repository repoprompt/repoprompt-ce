import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Auto Workflow shares Model Router's service, but has independent enablement and cancellation.
struct AutoWorkflowConfiguration: Equatable {
    let enabled: Bool
    let selectedBackendRawValue: String?
    let revision: UInt64

    var selectedBackendID: DecisionServiceID? {
        guard let raw = selectedBackendRawValue,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return DecisionServiceID(rawValue: raw)
    }
}

struct AgentTaskRoutingCandidateDescriptor: Codable, Equatable {
    let opaqueKey: String
    let roleLabels: [String]
    let targetDescription: String
    let rubricVersion: String
    let rubric: String
}

enum AgentTaskRoutingScope: String, Codable, Equatable {
    case primarySession
    case subagent
}

enum AgentTaskRoutingDecisionStage: String, Codable, Equatable {
    case model
    case effort
}

struct AgentTaskRouterConfiguration: Equatable {
    enum Validity: Equatable {
        case valid
        case disabled
        case backendMissing
        case fewerThanTwoRoles
        case noAllowedProviders
    }

    let enabled: Bool
    let selectedBackendID: DecisionServiceID?
    let selectedBackendRawValue: String?
    let candidateRoles: [AgentModelCatalog.TaskLabelKind]
    let allowedProviders: Set<AgentProviderKind>
    let candidateRolesMaterialized: Bool
    let allowedProvidersMaterialized: Bool
    let unknownRoleRawValues: [String]
    let unknownProviderRawValues: [String]
    let primaryProvider: AgentProviderKind?
    let subagentProvider: AgentProviderKind?
    let customInstructions: String
    let validity: Validity
    let revision: UInt64
    var usageBalancing = AgentUsageBalancingConfiguration()
    var allowPaidFastRouting = false
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
