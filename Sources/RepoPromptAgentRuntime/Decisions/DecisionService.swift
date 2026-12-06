import Foundation

package struct DecisionServiceCapabilities: Equatable {
    package struct FiniteChoice: Equatable {
        package let minimumChoices: Int
        package let maximumChoices: Int
        package let maximumContextBytes: Int
        package let maximumInstructionsBytes: Int
        package let maximumChoiceDescriptionBytes: Int
        package let maximumAggregateBytes: Int

        package init(
            minimumChoices: Int,
            maximumChoices: Int,
            maximumContextBytes: Int,
            maximumInstructionsBytes: Int,
            maximumChoiceDescriptionBytes: Int,
            maximumAggregateBytes: Int
        ) {
            self.minimumChoices = minimumChoices
            self.maximumChoices = maximumChoices
            self.maximumContextBytes = maximumContextBytes
            self.maximumInstructionsBytes = maximumInstructionsBytes
            self.maximumChoiceDescriptionBytes = maximumChoiceDescriptionBytes
            self.maximumAggregateBytes = maximumAggregateBytes
        }
    }

    package struct Evidence: Equatable {
        package let confidence: Bool
        package let probabilityDistribution: Bool
        package let usage: Bool

        package init(
            confidence: Bool,
            probabilityDistribution: Bool,
            usage: Bool
        ) {
            self.confidence = confidence
            self.probabilityDistribution = probabilityDistribution
            self.usage = usage
        }
    }

    package enum ContextKind: Hashable { case text }

    package let contextKinds: Set<ContextKind>
    package let finiteChoice: FiniteChoice
    package let evidence: Evidence

    package func supports(_ requirement: DecisionCapabilityRequirement, request: FiniteChoiceDecisionRequest) -> Bool {
        guard contextKinds.contains(requirement.contextKind),
              !requirement.requiresConfidence || evidence.confidence,
              !requirement.requiresProbabilities || evidence.probabilityDistribution,
              !requirement.requiresUsage || evidence.usage
        else { return false }
        let count = request.question.choices.count
        return count >= finiteChoice.minimumChoices
            && count <= finiteChoice.maximumChoices
            && request.textContext.utf8.count <= finiteChoice.maximumContextBytes
            && request.question.instructions.utf8.count <= finiteChoice.maximumInstructionsBytes
            && request.question.choices.allSatisfy {
                $0.description.utf8.count <= finiteChoice.maximumChoiceDescriptionBytes
            }
            && request.aggregateUTF8Bytes <= finiteChoice.maximumAggregateBytes
    }

    package var isValid: Bool {
        contextKinds.contains(.text)
            && finiteChoice.minimumChoices >= 2
            && finiteChoice.maximumChoices >= finiteChoice.minimumChoices
            && finiteChoice.maximumContextBytes > 0
            && finiteChoice.maximumInstructionsBytes > 0
            && finiteChoice.maximumChoiceDescriptionBytes > 0
            && finiteChoice.maximumAggregateBytes > 0
    }

    package init(
        contextKinds: Set<ContextKind>,
        finiteChoice: FiniteChoice,
        evidence: Evidence
    ) {
        self.contextKinds = contextKinds
        self.finiteChoice = finiteChoice
        self.evidence = evidence
    }
}

package struct DecisionCapabilityRequirement: Equatable {
    package let contextKind: DecisionServiceCapabilities.ContextKind
    package let requiresConfidence: Bool
    package let requiresProbabilities: Bool
    package let requiresUsage: Bool

    package static let textFiniteChoice = Self(
        contextKind: .text,
        requiresConfidence: false,
        requiresProbabilities: false,
        requiresUsage: false
    )

    package init(
        contextKind: DecisionServiceCapabilities.ContextKind,
        requiresConfidence: Bool,
        requiresProbabilities: Bool,
        requiresUsage: Bool
    ) {
        self.contextKind = contextKind
        self.requiresConfidence = requiresConfidence
        self.requiresProbabilities = requiresProbabilities
        self.requiresUsage = requiresUsage
    }
}

package extension FiniteChoiceDecisionRequest {
    var aggregateUTF8Bytes: Int {
        textContext.utf8.count
            + question.name.utf8.count
            + question.instructions.utf8.count
            + question.choices.reduce(0) { $0 + $1.opaqueKey.utf8.count + $1.description.utf8.count }
    }
}

package protocol DecisionService: Sendable {
    var id: DecisionServiceID { get }
    var displayName: String { get }
    var capabilities: DecisionServiceCapabilities { get }
    func readinessSnapshot() async -> DecisionReadiness
    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome
}

/// Backend-owned credential/configuration authority. Generic Settings receives redacted
/// presentation and action results, never a stored secret.
package protocol DecisionServiceConfigurationController: Sendable {
    func readinessSnapshot() async -> DecisionReadiness
    func readinessUpdates() async -> AsyncStream<DecisionReadiness>
    func perform(_ action: DecisionServiceSettingsAction) async -> DecisionServiceSettingsActionResult
    func bootstrapStoredConfigurationIfNeeded() async
    func cancelAndAdvanceGeneration() async
}

package enum DecisionAuthenticationKind: Equatable {
    case apiKey
    case oauth
    case localConfiguration
    case none
}

package struct DecisionCredentialContextSummary: Equatable {
    package let contextID: String
    package let ownerLabel: String
    package let accountLabel: String?
    package let billingContextDescription: String?
    package let isVerified: Bool

    package init(
        contextID: String,
        ownerLabel: String,
        accountLabel: String?,
        billingContextDescription: String?,
        isVerified: Bool
    ) {
        self.contextID = contextID
        self.ownerLabel = ownerLabel
        self.accountLabel = accountLabel
        self.billingContextDescription = billingContextDescription
        self.isVerified = isVerified
    }
}

package struct DecisionServiceConfigurationRegistration {
    package let presentation: DecisionServiceSettingsPresentation
    package let controller: any DecisionServiceConfigurationController
    package let authenticationKind: DecisionAuthenticationKind
    package let credentialContext: DecisionCredentialContextSummary?

    package init(
        presentation: DecisionServiceSettingsPresentation,
        controller: any DecisionServiceConfigurationController,
        authenticationKind: DecisionAuthenticationKind = .apiKey,
        credentialContext: DecisionCredentialContextSummary? = nil
    ) {
        self.presentation = presentation
        self.controller = controller
        self.authenticationKind = authenticationKind
        self.credentialContext = credentialContext
    }
}

package struct DecisionServiceRegistration {
    package let id: DecisionServiceID
    package let displayName: String
    package let service: any DecisionService
    package let capabilities: DecisionServiceCapabilities
    package let configuration: DecisionServiceConfigurationRegistration?
    package let displayOrder: Int

    package init(
        service: any DecisionService,
        configuration: DecisionServiceConfigurationRegistration? = nil,
        displayOrder: Int = 1000
    ) {
        id = service.id
        displayName = service.displayName
        self.service = service
        capabilities = service.capabilities
        self.configuration = configuration
        self.displayOrder = displayOrder
    }
}

package enum DecisionServiceRegistryError: Error, Equatable {
    case invalidServiceID
    case duplicateServiceID(DecisionServiceID)
    case invalidCapabilities(DecisionServiceID)
}

/// Immutable compile-time registration table. Lookup is exact, including persisted unknown IDs.
package actor DecisionServiceRegistry {
    private let registrationsByID: [DecisionServiceID: DecisionServiceRegistration]
    private let orderedIDs: [DecisionServiceID]

    package init(registrations: [DecisionServiceRegistration]) throws {
        var byID: [DecisionServiceID: DecisionServiceRegistration] = [:]
        for registration in registrations {
            guard !registration.id.rawValue.isEmpty else { throw DecisionServiceRegistryError.invalidServiceID }
            guard byID[registration.id] == nil else {
                throw DecisionServiceRegistryError.duplicateServiceID(registration.id)
            }
            guard registration.capabilities.isValid else {
                throw DecisionServiceRegistryError.invalidCapabilities(registration.id)
            }
            byID[registration.id] = registration
        }
        registrationsByID = byID
        orderedIDs = byID.values.sorted {
            ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id)
        }.map(\.id)
    }

    package func registrations() -> [DecisionServiceRegistration] {
        orderedIDs.compactMap { registrationsByID[$0] }
    }

    package func registration(for id: DecisionServiceID) -> DecisionServiceRegistration? {
        registrationsByID[id]
    }

    package func compatibleRegistrations(
        with requirement: DecisionCapabilityRequirement,
        request: FiniteChoiceDecisionRequest
    ) -> [DecisionServiceRegistration] {
        orderedIDs.compactMap { id in
            guard let registration = registrationsByID[id],
                  registration.capabilities.supports(requirement, request: request)
            else { return nil }
            return registration
        }
    }
}
