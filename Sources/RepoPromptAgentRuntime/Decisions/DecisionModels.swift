import Foundation

/// Stable exact service identity; unknown persisted IDs remain distinct and never fall back.
package struct DecisionServiceID: RawRepresentable, Codable, Hashable, Comparable {
    package let rawValue: String

    package init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    package static let jev = Self(rawValue: "jev")
    package static let openAIDecisions = Self(rawValue: "openai-decisions")
}

package struct DecisionConsumerID: RawRepresentable, Codable, Hashable {
    package let rawValue: String

    package static let modelRouter = Self(rawValue: "model-router")
    package static let autoEffort = Self(rawValue: "auto-effort")
    package static let autoWorkflow = Self(rawValue: "auto-workflow")

    package init(
        rawValue: String
    ) {
        self.rawValue = rawValue
    }
}

package struct DecisionChoice: Equatable {
    package let opaqueKey: String
    package let description: String

    package init(
        opaqueKey: String,
        description: String
    ) {
        self.opaqueKey = opaqueKey
        self.description = description
    }
}

package struct FiniteChoiceQuestion: Equatable {
    package let name: String
    package let instructions: String
    package let choices: [DecisionChoice]

    package init(
        name: String,
        instructions: String,
        choices: [DecisionChoice]
    ) {
        self.name = name
        self.instructions = instructions
        self.choices = choices
    }
}

package struct DecisionPolicyIdentity: Equatable {
    package let id: String
    package let version: String

    package init(
        id: String,
        version: String
    ) {
        self.id = id
        self.version = version
    }
}

package struct FiniteChoiceDecisionRequest: Equatable {
    package static let currentContractVersion = "rpce.finite-choice.v1"

    package let requestID: UUID
    package let consumerID: DecisionConsumerID
    package let contractVersion: String
    package let policy: DecisionPolicyIdentity
    package let textContext: String
    /// V1 deliberately has one text question, not a batch or an image payload.
    package let question: FiniteChoiceQuestion

    package init(
        requestID: UUID,
        consumerID: DecisionConsumerID,
        contractVersion: String,
        policy: DecisionPolicyIdentity,
        textContext: String,
        question: FiniteChoiceQuestion
    ) {
        self.requestID = requestID
        self.consumerID = consumerID
        self.contractVersion = contractVersion
        self.policy = policy
        self.textContext = textContext
        self.question = question
    }
}

package struct DecisionChoiceValue: Equatable {
    package let opaqueKey: String
    package let value: Double

    package init(
        opaqueKey: String,
        value: Double
    ) {
        self.opaqueKey = opaqueKey
        self.value = value
    }
}

package enum DecisionValueSemantics: String, Equatable {
    case independentScore
    case probability
}

package struct DecisionUsage: Equatable {
    package let inputTokens: Int?
    package let outputTokens: Int?

    package init(
        inputTokens: Int?,
        outputTokens: Int?
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

package struct DecisionEvidence: Equatable {
    package let acceptancePolicyVersion: String
    package let confidence: Double?
    /// Arrays retain duplicate wire entries until validation; dictionaries would silently erase them.
    package let scores: [DecisionChoiceValue]?
    package let scoreSemantics: DecisionValueSemantics?
    package let probabilities: [DecisionChoiceValue]?
    package let probabilitySemantics: DecisionValueSemantics?
    package let usage: DecisionUsage?

    package init(
        acceptancePolicyVersion: String,
        confidence: Double?,
        scores: [DecisionChoiceValue]?,
        scoreSemantics: DecisionValueSemantics?,
        probabilities: [DecisionChoiceValue]?,
        probabilitySemantics: DecisionValueSemantics?,
        usage: DecisionUsage?
    ) {
        self.acceptancePolicyVersion = acceptancePolicyVersion
        self.confidence = confidence
        self.scores = scores
        self.scoreSemantics = scoreSemantics
        self.probabilities = probabilities
        self.probabilitySemantics = probabilitySemantics
        self.usage = usage
    }
}

package enum DecisionFailureCategory: String, Equatable {
    case authentication
    case invalidRequest
    case rateLimited
    case overloaded
    case transport
    case timeout
    case invalidResponse
    case policyUnavailable
}

package enum DecisionOutcome: Equatable {
    case selected(opaqueKey: String, evidence: DecisionEvidence?)
    case abstained(reasonCode: String, evidence: DecisionEvidence?)
    case failed(category: DecisionFailureCategory, retryable: Bool, evidence: DecisionEvidence?)
    case cancelled

    package static let invalidRequest: Self = .failed(category: .invalidRequest, retryable: false, evidence: nil)
    package static let invalidResponse: Self = .failed(category: .invalidResponse, retryable: false, evidence: nil)
    package static let unavailable: Self = .failed(category: .policyUnavailable, retryable: false, evidence: nil)
}

package enum DecisionReadiness: Equatable {
    case ready(generation: UInt64, policyVersion: String)
    case needsConfiguration(generation: UInt64, reason: String)
    case validating(generation: UInt64)
    case policyUnavailable(generation: UInt64, reason: String)
    case temporarilyUnavailable(generation: UInt64, reason: String)

    package var generation: UInt64 {
        switch self {
        case let .ready(generation, _),
             let .needsConfiguration(generation, _),
             let .validating(generation),
             let .policyUnavailable(generation, _),
             let .temporarilyUnavailable(generation, _):
            generation
        }
    }

    package var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    package var settingsSymbolName: String {
        switch self {
        case .ready: "checkmark.circle.fill"
        case .validating: "hourglass"
        case .needsConfiguration: "key.fill"
        case .policyUnavailable: "info.circle"
        case .temporarilyUnavailable: "exclamationmark.triangle.fill"
        }
    }
}
