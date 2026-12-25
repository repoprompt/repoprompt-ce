import Foundation
import RepoPromptDomainRuntime

/// Proof is not release: callers must complete their existing stop/route fences after the await,
/// then synchronously obtain this typed handoff and invoke the provider without an app-owned hop.
@MainActor
package enum AgentSessionLinkProviderInputRelease {
    package struct Proof {
        package let claim: AgentSessionLinkOutboundPromptClaim?
        fileprivate let authorized: Bool
        fileprivate let managedAuthorizations: [DomainAgentSessionManagedObservationRequirement: DomainAgentSessionLinkCommitAuthorization]?
        fileprivate let withdrawal: DomainOverseerMessageWithdrawal?

        package func replacingClaim(_ replacement: AgentSessionLinkOutboundPromptClaim?) -> Proof {
            Proof(
                claim: replacement,
                authorized: authorized && replacement?.localInput == claim?.localInput,
                managedAuthorizations: managedAuthorizations,
                withdrawal: replacement?.overseerMessage == claim?.overseerMessage ? withdrawal : nil
            )
        }

        fileprivate func permitsManagedMetadata(_ candidate: AgentSessionLinkOutboundPromptClaim) -> Bool {
            guard !candidate.managedMetadataRequirements.isEmpty else { return true }
            guard !Task.isCancelled, let managedAuthorizations else { return false }
            // Reordering or removing rows does not require new authority. A newly added exact
            // requirement still fails closed until a later dispatch proves it.
            return candidate.managedMetadataRequirements.allSatisfy { requirement in
                guard let authorization = managedAuthorizations[requirement] else { return false }
                let lease = authorization.lease
                return lease.observer == candidate.observerEndpoint && lease.target == requirement.target
                    && lease.linkID == requirement.reference.linkID && lease.linkGeneration == requirement.reference.generation
                    && lease.capability == .manage && (try? authorization.withAuthorization { true }) == true
            }
        }

        fileprivate func permitsOverseerMessage(
            _ candidate: AgentSessionLinkOutboundPromptClaim,
            allowed: Bool,
            stillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool
        ) -> Bool {
            guard let message = candidate.overseerMessage else { return true }
            guard !Task.isCancelled, allowed, let withdrawal,
                  claim?.overseerMessage == message, candidate.observerEndpoint == message.observerEndpoint,
                  stillAuthorized(message), !Task.isCancelled
            else { return false }
            return withdrawal.messageStillLive(
                reference: message.reference, observer: message.observerEndpoint, source: message.sourceEndpoint
            )
        }
    }

    package struct ReleasedDispatchContext {
        package let claim: AgentSessionLinkOutboundPromptClaim?
        package let fragment: String?
        package let mustAbortDispatch: Bool
        package let disclosedLocalInputs: Bool
        package var tabNamingCue: String?

        fileprivate init(
            claim: AgentSessionLinkOutboundPromptClaim?,
            fragment: String?,
            mustAbortDispatch: Bool,
            disclosedLocalInputs: Bool
        ) {
            self.claim = claim
            self.fragment = fragment
            self.mustAbortDispatch = mustAbortDispatch
            self.disclosedLocalInputs = disclosedLocalInputs
        }

        package func text(_ undecorated: String) -> String {
            AgentSessionLinkPromptComposer.decorated(undecorated, tabNamingCue: tabNamingCue, fragment: fragment)
        }

        package func message(_ undecorated: AgentMessage) -> AgentMessage {
            var result = undecorated
            result.userMessage = text(result.userMessage)
            return result
        }
    }

    package static func prove(
        _ claim: AgentSessionLinkOutboundPromptClaim?,
        managedProof: (DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]? = { _, _ in nil },
        overseerMessageProof: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) async -> DomainOverseerMessageWithdrawal? = { _ in nil },
        readProof: (AgentSessionLinkLocalInputDecoration) async -> Bool
    ) async -> Proof {
        var managedAuthorizations: [DomainAgentSessionManagedObservationRequirement: DomainAgentSessionLinkCommitAuthorization]?
        if let claim, !claim.managedMetadataRequirements.isEmpty, let observer = claim.observerEndpoint,
           let issued = await managedProof(observer, claim.managedMetadataRequirements)
        {
            managedAuthorizations = Dictionary(issued.map {
                (.init(reference: .init(linkID: $0.lease.linkID, generation: $0.lease.linkGeneration), target: $0.lease.target), $0)
            }, uniquingKeysWith: { first, _ in first })
        }
        let withdrawal: DomainOverseerMessageWithdrawal? = if let message = claim?.overseerMessage {
            await overseerMessageProof(message)
        } else {
            nil
        }
        let authorized: Bool = if let decoration = claim?.localInput {
            await readProof(decoration)
        } else {
            false
        }
        return Proof(
            claim: claim,
            authorized: authorized && !Task.isCancelled,
            managedAuthorizations: managedAuthorizations,
            withdrawal: Task.isCancelled ? nil : withdrawal
        )
    }

    /// Recovery reuses already accepted bytes, not whatever content remains owed. Callers pass
    /// the existing epoch/inventory reuse decision after their final suspension; live Manage
    /// and overseer-message fences (Computer Use wall + exact link) are checked here even when
    /// no passive row or pending claim remains.
    package static func handoffAcceptedReplay(
        _ claim: AgentSessionLinkOutboundPromptClaim?, proof: Proof?, isCurrent: Bool,
        requiresLaneBatch: Bool,
        allowsOverseerMessages: Bool = false,
        isOverseerMessageStillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool = { _ in false },
        wakeClaimSupportsAdmission: (AgentSessionLinkOutboundPromptClaim) -> Bool = { _ in false }
    ) -> ReleasedDispatchContext {
        guard let claim, isCurrent, claim.localInput == nil,
              claim.managedMetadataRequirements.isEmpty || proof?.permitsManagedMetadata(claim) == true
        else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: requiresLaneBatch, disclosedLocalInputs: false)
        }
        var releasedClaim: AgentSessionLinkOutboundPromptClaim? = claim
        if claim.overseerMessage != nil {
            let permitted = proof?.permitsOverseerMessage(
                claim, allowed: allowsOverseerMessages, stillAuthorized: isOverseerMessageStillAuthorized
            ) == true
            if !permitted {
                let stripped = claim.strippingOverseerMessage
                if requiresLaneBatch {
                    guard let stripped, stripped.passive != nil,
                          stripped.managedMetadataRequirements.isEmpty || proof?.permitsManagedMetadata(stripped) == true,
                          wakeClaimSupportsAdmission(stripped)
                    else {
                        return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
                    }
                    return ReleasedDispatchContext(claim: stripped, fragment: stripped.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
                }
                releasedClaim = stripped
            }
        }
        if requiresLaneBatch {
            guard let finalClaim = releasedClaim, wakeClaimSupportsAdmission(finalClaim) else {
                return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
            }
            return ReleasedDispatchContext(claim: finalClaim, fragment: finalClaim.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
        }
        return ReleasedDispatchContext(claim: releasedClaim, fragment: releasedClaim?.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
    }

    /// All synchronous checks and consumption happen in this same MainActor turn. Failed optional
    /// authorization is baseline fallback, never an exception or a new dispatch refusal.
    package static func handoff(
        original: AgentSessionLinkOutboundPromptClaim?,
        proof: Proof,
        allowsOverseerMessages: Bool = false,
        isOverseerMessageStillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool = { _ in false },
        wakeClaimSupportsAdmission: (AgentSessionLinkOutboundPromptClaim) -> Bool = { _ in false },
        current: () -> AgentSessionLinkPromptClaimOutcome,
        isPending: (AgentSessionLinkOutboundPromptClaim) -> Bool,
        consume: (AgentSessionLinkLocalInputDecoration) -> Bool
    ) -> ReleasedDispatchContext {
        guard let original else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: false, disclosedLocalInputs: false)
        }
        guard proof.permitsManagedMetadata(original) else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: original.dispatchID.isAutoWakeFamily, disclosedLocalInputs: false)
        }
        // Manage proof and overseer-message proof suspend and cover only their respective rows.
        // Reclaim the entire pending batch afterwards so watch rows, observer eligibility, and the
        // Computer Use wall cannot be bypassed. Already accepted recovery uses handoffAcceptedReplay.
        if original.managedMetadataRequirements.isEmpty,
           original.localInput == nil,
           original.overseerMessage == nil,
           !original.dispatchID.isAutoWakeFamily || isPending(original)
        {
            return ReleasedDispatchContext(claim: original, fragment: original.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
        }
        let outcome = current()
        guard !outcome.mustAbortDispatch else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
        }
        var chosen = outcome.claim
        if let candidate = chosen, !proof.permitsManagedMetadata(candidate) {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: original.dispatchID.isAutoWakeFamily, disclosedLocalInputs: false)
        }
        if let candidate = chosen, candidate.overseerMessage != nil {
            let permitted = proof.permitsOverseerMessage(
                candidate, allowed: allowsOverseerMessages, stillAuthorized: isOverseerMessageStillAuthorized
            )
            if !permitted {
                let stripped = candidate.strippingOverseerMessage
                if original.dispatchID.isAutoWakeFamily {
                    guard let stripped, stripped.passive != nil,
                          wakeClaimSupportsAdmission(stripped)
                    else {
                        return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
                    }
                }
                chosen = stripped
            }
        }
        if original.dispatchID.isAutoWakeFamily, let candidate = chosen,
           original.overseerMessage != nil || candidate.overseerMessage != nil,
           !wakeClaimSupportsAdmission(candidate)
        {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
        }
        guard let decoration = original.localInput else {
            return ReleasedDispatchContext(claim: chosen, fragment: chosen?.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
        }
        if chosen == original, proof.claim == original, proof.authorized,
           !Task.isCancelled, isPending(original), consume(decoration)
        {
            return ReleasedDispatchContext(claim: original, fragment: decoration.fragment, mustAbortDispatch: false, disclosedLocalInputs: true)
        }
        // Includes drift, concurrent consumption, accepted replay, revoked Read and edited content.
        // Reclaim once after the proof hop; the new claim's optional decoration is never upgraded.
        return ReleasedDispatchContext(claim: chosen, fragment: chosen?.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
    }
}
