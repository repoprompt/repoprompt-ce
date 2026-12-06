import Foundation

/// Local, non-content evidence for one accepted user turn. `turnID` is the existing
/// transcript request ID (and Claude usage turn ID), not an exported analytics ID.
package struct AgentAutomationTurnAudit: Codable, Equatable {
    package enum Decision: String, Codable {
        case disabled
        case ineligible
        case unavailable
        case selected
        case fallback
    }

    package enum Application: String, Codable {
        case notObserved
        /// A provider control call returned, but this is not proof of effective effort.
        case controlAccepted
        /// The provider accepted a turn. For Model Router this does not independently
        /// prove the selected target was effective; for Codex Auto effort the sent
        /// argument is revalidated at turn/start.
        case turnAccepted
        case fallbackToManual
        case failed
    }

    package struct Feature: Codable, Equatable {
        package var configured: Bool
        package var eligible: Bool
        package var judgmentRequested: Bool
        package var decision: Decision
        /// Non-content Jev choice, not proof of what the provider used.
        package var chosenModelRaw: String?
        package var chosenEffortRaw: String?
        /// A judged choice was replaced by a deterministic/manual fallback, including effort-only fallback.
        package var fallbackApplied = false
        package var application: Application = .notObserved
        /// Local advisory adjustment; contains no account, profile, or quota values.
        package var usageBalancingReason: String?
        package var usageBalancingProviderRaw: String?

        package func discardedAfterMCPReclassification() -> Self {
            var result = self
            if result.decision == .selected {
                result.fallbackApplied = true
                result.application = .fallbackToManual
            }
            return result
        }

        package init(
            configured: Bool,
            eligible: Bool,
            judgmentRequested: Bool,
            decision: Decision,
            chosenModelRaw: String? = nil,
            chosenEffortRaw: String? = nil,
            fallbackApplied: Bool = false,
            application: Application = .notObserved,
            usageBalancingReason: String? = nil,
            usageBalancingProviderRaw: String? = nil
        ) {
            self.configured = configured
            self.eligible = eligible
            self.judgmentRequested = judgmentRequested
            self.decision = decision
            self.chosenModelRaw = chosenModelRaw
            self.chosenEffortRaw = chosenEffortRaw
            self.fallbackApplied = fallbackApplied
            self.application = application
            self.usageBalancingReason = usageBalancingReason
            self.usageBalancingProviderRaw = usageBalancingProviderRaw
        }
    }

    package struct Reprompt: Codable, Equatable {
        package enum Outcome: String, Codable { case approved, sentOriginal, bypassed }
        package enum JudgedText: String, Codable { case approved, originalFallback }
        package enum Speculation: String, Codable { case none, reused, discardedEdited, discardedStale }
        package var outcome: Outcome
        package var automationJudgedText: JudgedText?
        package var routerSpeculation: Speculation = .none

        package init(
            outcome: Outcome,
            automationJudgedText: JudgedText? = nil,
            routerSpeculation: Speculation = .none
        ) {
            self.outcome = outcome
            self.automationJudgedText = automationJudgedText
            self.routerSpeculation = routerSpeculation
        }
    }

    package enum CodexDelivery: String, Codable {
        case start
        case steer
        case queuedFallback
        case fallbackStart
        case managedAuthReplay
    }

    package static let retainedTurnLimit = 128

    package var schemaVersion = 2
    package let turnID: UUID
    package let createdAt: Date
    package var router: Feature
    package var autoEffort: Feature
    /// Local selection, updated with the physical effort argument when a provider accepts a start.
    /// This is never proof of effective effort or billing.
    package var acceptedProviderRaw: String?
    package var acceptedModelRaw: String?
    package var acceptedEffortRaw: String?
    /// A physical provider send was attempted; a later acceptance is recorded separately.
    package var providerDispatchAttempted = false
    /// The provider accepted the user turn. This is not an effective-effort or billing receipt.
    package var providerTurnAccepted = false
    /// Codex's last observed delivery path. A queued fallback is local durability, not provider acceptance.
    package var codexDelivery: CodexDelivery?
    /// Optional and content-free, so historical audit records decode unchanged.
    package var reprompt: Reprompt?

    package mutating func recordCodexQueuedFallback() {
        codexDelivery = .queuedFallback
    }

    package mutating func recordCodexDispatch(_ delivery: CodexDelivery) {
        codexDelivery = delivery
        providerDispatchAttempted = true
    }

    package mutating func recordCodexStartAccepted(effortRaw: String?, autoEffortApplied: Bool) {
        providerTurnAccepted = true
        acceptedEffortRaw = effortRaw
        if router.decision == .selected {
            router.application = .turnAccepted
        }
        if autoEffort.decision == .selected {
            autoEffort.application = autoEffortApplied ? .turnAccepted : .fallbackToManual
            autoEffort.fallbackApplied = !autoEffortApplied
        }
    }

    package mutating func recordCodexSteerAccepted() {
        // A steer accepts content into an existing turn; it does not apply a new model selection.
        providerTurnAccepted = true
    }

    package mutating func recordClaudeTurnAccepted(autoEffortRaw: String?, manualEffortRaw: String) {
        providerTurnAccepted = true
        acceptedEffortRaw = autoEffortRaw ?? manualEffortRaw
        if router.decision == .selected {
            router.application = .turnAccepted
        }
        if autoEffort.decision == .selected {
            if autoEffortRaw != nil, autoEffort.application == .controlAccepted {
                autoEffort.application = .turnAccepted
            } else {
                autoEffort.application = .fallbackToManual
                autoEffort.fallbackApplied = true
            }
        }
    }

    package static func retain(_ records: [Self]) -> [Self] {
        Array(records.suffix(retainedTurnLimit))
    }

    package init(
        schemaVersion: Int = 2,
        turnID: UUID,
        createdAt: Date,
        router: Feature,
        autoEffort: Feature,
        acceptedProviderRaw: String? = nil,
        acceptedModelRaw: String? = nil,
        acceptedEffortRaw: String? = nil,
        providerDispatchAttempted: Bool = false,
        providerTurnAccepted: Bool = false,
        codexDelivery: CodexDelivery? = nil,
        reprompt: Reprompt? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.turnID = turnID
        self.createdAt = createdAt
        self.router = router
        self.autoEffort = autoEffort
        self.acceptedProviderRaw = acceptedProviderRaw
        self.acceptedModelRaw = acceptedModelRaw
        self.acceptedEffortRaw = acceptedEffortRaw
        self.providerDispatchAttempted = providerDispatchAttempted
        self.providerTurnAccepted = providerTurnAccepted
        self.codexDelivery = codexDelivery
        self.reprompt = reprompt
    }
}
