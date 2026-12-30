import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Complete executable identity used for candidate deduplication and commit/rollback.
/// It deliberately retains effort and normalized ACP parameters; provider/model alone is not executable identity.
package struct AgentRoutingExecutableTarget: Hashable {
    package let agentRaw: String
    package let modelRaw: String
    package let reasoningEffortRaw: String?
    package let modelParameters: [ACPModelParameterSelection]

    package init(
        agentRaw: String,
        modelRaw: String,
        reasoningEffortRaw: String?,
        modelParameters: [ACPModelParameterSelection]
    ) {
        self.agentRaw = agentRaw
        self.modelRaw = modelRaw
        let trimmedEffort = reasoningEffortRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reasoningEffortRaw = trimmedEffort?.isEmpty == true ? nil : trimmedEffort
        self.modelParameters = Self.canonicalParameters(modelParameters)
    }

    private static func canonicalParameters(_ parameters: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
        ACPModelParameterSelection.normalized(parameters).sorted {
            let lhs = ($0.providerID.rawValue, $0.baseModelRaw, $0.kind.rawValue, $0.configID, $0.valueRaw)
            let rhs = ($1.providerID.rawValue, $1.baseModelRaw, $1.kind.rawValue, $1.configID, $1.valueRaw)
            return lhs < rhs
        }
    }
}

/// An opaque provider value. An advertised value is not necessarily executable by this app.
package struct ExecutionEffortID: Hashable {
    package let rawValue: String

    package init(rawValue: String) {
        self.rawValue = rawValue
    }
}

package struct RoutingExecutionEffort: Equatable {
    package let id: ExecutionEffortID
    package let executableTarget: AgentRoutingExecutableTarget?

    package init(
        id: ExecutionEffortID,
        executableTarget: AgentRoutingExecutableTarget?
    ) {
        self.id = id
        self.executableTarget = executableTarget
    }

    package var isExecutable: Bool {
        executableTarget != nil
    }
}

package struct RoutingExecutionModelMetadata: Equatable {
    package let provider: AgentProviderKind
    package let baseModelRaw: String
    /// Exact advertised target raw value when `baseModelRaw` is a logical family base
    /// (for example Antigravity `gemini-4-neon` backed by advertised `gemini-4-neon-high`).
    package let baseTargetModelRaw: String?
    package let displayName: String
    package let isProviderDefault: Bool
    package let catalogOrder: Int
    package let advertisedOptionRawValues: [String]
    package let defaultEffortID: ExecutionEffortID?
    package let efforts: [RoutingExecutionEffort]

    package init(
        provider: AgentProviderKind,
        baseModelRaw: String,
        baseTargetModelRaw: String? = nil,
        displayName: String,
        isProviderDefault: Bool,
        catalogOrder: Int,
        advertisedOptionRawValues: [String],
        defaultEffortID: ExecutionEffortID?,
        efforts: [RoutingExecutionEffort]
    ) {
        self.provider = provider
        self.baseModelRaw = baseModelRaw
        self.baseTargetModelRaw = baseTargetModelRaw
        self.displayName = displayName
        self.isProviderDefault = isProviderDefault
        self.catalogOrder = catalogOrder
        self.advertisedOptionRawValues = advertisedOptionRawValues
        self.defaultEffortID = defaultEffortID
        self.efforts = efforts
    }

    package var baseTarget: AgentRoutingExecutableTarget {
        .init(agentRaw: provider.rawValue, modelRaw: baseTargetModelRaw ?? baseModelRaw, reasoningEffortRaw: nil, modelParameters: [])
    }
}
