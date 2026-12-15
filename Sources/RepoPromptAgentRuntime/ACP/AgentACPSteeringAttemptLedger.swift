import Foundation
import RepoPromptACPProviders

/// In-memory, attempt-scoped owner for ACP active steering readiness, single in-flight batch
/// reservation, exact terminal cut, and bounded logical predecessor provenance.
///
/// Installed synchronously on `AgentTabSession` before `.running` is published. Never persisted,
/// never mirrors controller terminal state, and never owns queue or claim storage.
@MainActor
package final class AgentACPSteeringAttemptLedger {
    /// The startup task owns this input after installation. Only a completed producer
    /// and its physical write receipt can distinguish an unwritten prompt from an
    /// uncertain send. Stop cannot replay it just because no reply arrived.
    @MainActor
    package final class InitialDelivery {
        package private(set) var installed = false
        package var receipt: ACPAgentSessionController.PromptWriteReceipt?
        private var settle: ((Bool) -> Void)?

        package init(settle: @escaping (Bool) -> Void) {
            self.settle = settle
        }

        package func install() {
            installed = true
        }

        package func finish() {
            let complete = settle
            settle = nil
            guard installed else { return }
            complete?(receipt?.mayHaveBeenWritten == true)
        }
    }

    package enum Phase: Equatable {
        case starting
        case ready
        case awaitingTerminal
        case closed(reason: String)
    }

    /// Replayable provider-facing user intent captured from an actually dispatched producer
    /// (never inferred from transcript order and never containing system/oversight supplements).
    package struct ReplayableUserIntent: Equatable {
        package let sourceID: UUID
        package let providerText: String
        package let managed: AgentTabSession.ACPSteeringManagedContext?
        package let runtimeInputAdmission: AgentProviderInputAdmission?

        package init(
            sourceID: UUID,
            providerText: String,
            managed: AgentTabSession.ACPSteeringManagedContext? = nil,
            runtimeInputAdmission: AgentProviderInputAdmission? = nil
        ) {
            self.sourceID = sourceID
            self.providerText = providerText
            self.managed = managed
            self.runtimeInputAdmission = runtimeInputAdmission
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sourceID == rhs.sourceID && lhs.providerText == rhs.providerText
        }
    }

    package enum PredecessorProvenance: Equatable {
        case none
        case confirmed([ReplayableUserIntent])
        case unknown
    }

    package struct InFlightBatch {
        package let batchID: UUID
        package let entries: [AgentTabSession.ACPSteeringInstruction]
        package let writeReceipt: ACPAgentSessionController.PromptWriteReceipt
        package var wasActuallyCancelled: Bool = false
    }

    package let ownership: AgentRunOwnership
    package private(set) var phase: Phase
    package private(set) var consumerReady: Bool
    package private(set) var initialPromptWritten: Bool
    package private(set) var inFlight: InFlightBatch?
    private var claimedBatchIDs: Set<UUID> = []
    package private(set) var predecessorProvenance: PredecessorProvenance

    /// One-shot callback fired when `.starting` transitions to `.ready` (both consumer installed
    /// and initial prompt A written to wire).
    package var onReady: (@MainActor () -> Void)?

    package init(
        ownership: AgentRunOwnership,
        initiallyReady: Bool = false,
        initialProvenance: [ReplayableUserIntent] = []
    ) {
        self.ownership = ownership
        if initiallyReady {
            phase = .ready
            consumerReady = true
            initialPromptWritten = true
        } else {
            phase = .starting
            consumerReady = false
            initialPromptWritten = false
        }
        predecessorProvenance = initialProvenance.isEmpty ? .none : .confirmed(initialProvenance)
    }

    package var isReady: Bool {
        phase == .ready
    }

    package var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }

    package func markConsumerReady() {
        guard phase == .starting else { return }
        consumerReady = true
        promoteToReadyIfPossible()
    }

    package func noteInitialPromptWritten(provenance: [ReplayableUserIntent]) {
        guard !isClosed else { return }
        initialPromptWritten = true
        predecessorProvenance = provenance.isEmpty ? .none : .confirmed(provenance)
        if phase == .starting {
            promoteToReadyIfPossible()
        }
    }

    private func promoteToReadyIfPossible() {
        guard phase == .starting, consumerReady, initialPromptWritten else { return }
        phase = .ready
        let callback = onReady
        onReady = nil
        callback?()
    }

    @discardableResult
    package func reserveBatch(
        batchID: UUID,
        entries: [AgentTabSession.ACPSteeringInstruction],
        writeReceipt: ACPAgentSessionController.PromptWriteReceipt
    ) -> InFlightBatch? {
        guard phase == .ready, inFlight == nil, !entries.isEmpty else { return nil }
        let batch = InFlightBatch(
            batchID: batchID,
            entries: entries,
            writeReceipt: writeReceipt
        )
        inFlight = batch
        return batch
    }

    package func canWrite(batchID: UUID) -> Bool {
        phase == .ready && inFlight?.batchID == batchID
    }

    package func recordActualCancel(batchID: UUID) {
        guard var batch = inFlight, batch.batchID == batchID else { return }
        batch.wasActuallyCancelled = true
        inFlight = batch
    }

    package func recordConfirmedWrite(batchID: UUID, messages: [ReplayableUserIntent]) {
        guard inFlight?.batchID == batchID else { return }
        predecessorProvenance = messages.isEmpty ? .none : .confirmed(messages)
    }

    /// The prompt RPC and the event consumer finish independently. Once the
    /// provider has the prompt, only the terminal consumer can decide whether
    /// the next queued instruction should roll over or be withdrawn.
    package func finishPrompt(batchID: UUID, confirmedMessages: [ReplayableUserIntent]?) {
        guard inFlight?.batchID == batchID else { return }
        if let confirmedMessages {
            recordConfirmedWrite(batchID: batchID, messages: confirmedMessages)
        } else {
            predecessorProvenance = .unknown
        }
        inFlight = nil
        if phase == .ready { phase = .awaitingTerminal }
    }

    package func releaseInFlight(batchID: UUID) {
        guard inFlight?.batchID == batchID else { return }
        inFlight = nil
    }

    package func wasClaimedForRecovery(batchID: UUID) -> Bool {
        claimedBatchIDs.contains(batchID)
    }

    package func takeUnwrittenForTerminal(
        ownership: AgentRunOwnership
    ) -> [AgentTabSession.ACPSteeringInstruction]? {
        guard self.ownership == ownership, let batch = inFlight else { return nil }
        guard batch.writeReceipt.tryRevokeBeforeWrite() else {
            // Controller already claimed physical write admission (or wrote); this batch
            // retains its own receipt owner and cannot be reclaimed as unwritten.
            return nil
        }
        inFlight = nil
        claimedBatchIDs.insert(batch.batchID)
        return batch.entries
    }

    /// Closes the ledger on synchronous session disposal / ephemeral teardown and revokes any
    /// un-admitted in-flight write receipt without marking local drafts as claimed, so a
    /// cancelled flush task still restores local drafts if needed.
    package func closeWithoutClaimingLocalDrafts(reason: String) {
        onReady = nil
        _ = inFlight?.writeReceipt.tryRevokeBeforeWrite()
        if !isClosed {
            phase = .closed(reason: reason)
        }
    }

    /// Returns eligible confirmed predecessor intents excluding `excludedSourceIDs` and any
    /// managed predecessor whose authority/liveness fence is no longer current.
    package func interruptedMessages(
        excluding excludedSourceIDs: Set<UUID>,
        isManagedCurrent: (AgentTabSession.ACPSteeringManagedContext, AgentProviderInputAdmission?) -> Bool
    ) -> [ReplayableUserIntent] {
        guard case let .confirmed(intents) = predecessorProvenance else { return [] }
        return intents.filter { intent in
            guard !excludedSourceIDs.contains(intent.sourceID) else { return false }
            guard !intent.providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            if let managed = intent.managed {
                return isManagedCurrent(managed, intent.runtimeInputAdmission)
            }
            return true
        }
    }

    @discardableResult
    package func close(
        ownership: AgentRunOwnership,
        reason: String
    ) -> [AgentTabSession.ACPSteeringInstruction]? {
        guard self.ownership == ownership else { return nil }
        onReady = nil
        let unwritten = takeUnwrittenForTerminal(ownership: ownership)
        if !isClosed {
            phase = .closed(reason: reason)
        }
        return unwritten
    }
}
