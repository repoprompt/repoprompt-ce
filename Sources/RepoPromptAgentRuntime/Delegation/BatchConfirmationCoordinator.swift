import Foundation
import Observation
import RepoPromptDomainRuntime

/// One row on a batch confirmation card.
package struct BatchConfirmationItem: Identifiable, Hashable {
    package let sessionID: UUID
    package let title: String
    /// Human-readable per-item effect, for example "Unbind worktree and mark stale".
    package let effect: String
    /// Exact release effects shown to the user, not a selector to resolve again at apply time.
    package let worktreeIDs: Set<String>?

    package init(sessionID: UUID, title: String, effect: String, worktreeIDs: Set<String>? = nil) {
        self.sessionID = sessionID
        self.title = title
        self.effect = effect
        self.worktreeIDs = worktreeIDs
    }

    package var id: UUID {
        sessionID
    }
}

/// One batch confirmation card (design §2.5).
///
/// It is bound to the exact scope generation, operation, idempotency key, and item set it was
/// created for. The user may untick individual items; approval authorizes only the ticked subset.
/// Cards never pass through the oversight transport: they are presentation plus an authority input.
package struct PendingBatchConfirmation: Identifiable, Equatable {
    package enum State: Equatable {
        case pending
        case approved
        /// The approval is being applied right now. It authorizes nothing further, so a concurrent
        /// replay cannot double-apply; a failed application returns the card to `approved`.
        case applying
        /// The approval was applied successfully and cannot be replayed.
        case consumed
        case denied(reason: String?)
        /// The bound scope was revoked, expired, or re-generated before a decision.
        case invalidated
    }

    package let id: UUID
    package let scopeID: UUID
    package let scopeGeneration: UInt64
    package let operation: DomainAgentSessionTargetOperation
    package let idempotencyKey: String
    package let granteeSessionID: UUID
    /// The tab whose Agent Mode view shows the card.
    package let granteeTabID: UUID?
    package let reason: DomainDelegationScopeConfirmationReason
    package let items: [BatchConfirmationItem]
    /// `DomainDelegationScopeArgumentsDigest` of the arguments the card was raised for.
    package let argumentsDigest: String
    package let createdAt: Date
    package var untickedSessionIDs: Set<UUID> = []
    package var state: State = .pending

    package var itemSessionIDs: Set<UUID> {
        Set(items.map(\.sessionID))
    }

    package var approvedSessionIDs: Set<UUID> {
        itemSessionIDs.subtracting(untickedSessionIDs)
    }

    /// The domain authority input, available only once the user approved.
    package var domainConfirmation: DomainDelegationScopeConfirmation? {
        guard state == .approved else { return nil }
        return DomainDelegationScopeConfirmation(
            confirmationID: id,
            scopeID: scopeID,
            scopeGeneration: scopeGeneration,
            operation: operation,
            idempotencyKey: idempotencyKey,
            approvedSessionIDs: approvedSessionIDs,
            argumentsDigest: argumentsDigest
        )
    }

    package init(
        id: UUID,
        scopeID: UUID,
        scopeGeneration: UInt64,
        operation: DomainAgentSessionTargetOperation,
        idempotencyKey: String,
        granteeSessionID: UUID,
        granteeTabID: UUID?,
        reason: DomainDelegationScopeConfirmationReason,
        items: [BatchConfirmationItem],
        argumentsDigest: String,
        createdAt: Date,
        untickedSessionIDs: Set<UUID> = [],
        state: State = .pending
    ) {
        self.id = id
        self.scopeID = scopeID
        self.scopeGeneration = scopeGeneration
        self.operation = operation
        self.idempotencyKey = idempotencyKey
        self.granteeSessionID = granteeSessionID
        self.granteeTabID = granteeTabID
        self.reason = reason
        self.items = items
        self.argumentsDigest = argumentsDigest
        self.createdAt = createdAt
        self.untickedSessionIDs = untickedSessionIDs
        self.state = state
    }
}

package enum BatchConfirmationRequestResult: Equatable {
    case created(PendingBatchConfirmation)
    /// An identical retry under the same key: same scope generation, operation, item set, and
    /// arguments.
    case existing(PendingBatchConfirmation)
    /// The key is already bound to a different request.
    case idempotencyConflict
    /// The grantee already has the maximum number of undecided cards.
    case tooManyPending
}

/// Owns pending batch confirmation cards. Process-local; cards do not survive relaunch.
@MainActor
@Observable
package final class BatchConfirmationCoordinator {
    private struct Key: Hashable {
        let granteeSessionID: UUID
        let idempotencyKey: String
    }

    /// Bounded retention of decided cards so `confirmation_status` can report outcomes.
    package static let maxRetainedConfirmations = 256
    /// Undecided cards per grantee. Keeps an agent minting new keys from flooding the user.
    package static let maxPendingPerGrantee = 8

    package private(set) var confirmations: [UUID: PendingBatchConfirmation] = [:]
    @ObservationIgnored private var confirmationIDByKey: [Key: UUID] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let makeUUID: () -> UUID

    package init(now: @escaping () -> Date = Date.init, makeUUID: @escaping () -> UUID = UUID.init) {
        self.now = now
        self.makeUUID = makeUUID
    }

    package func request(
        scope: DomainDelegationScopeRecord,
        operation: DomainAgentSessionTargetOperation,
        idempotencyKey: String,
        granteeTabID: UUID?,
        reason: DomainDelegationScopeConfirmationReason,
        items: [BatchConfirmationItem],
        argumentsDigest: String = ""
    ) -> BatchConfirmationRequestResult {
        let key = Key(granteeSessionID: scope.grant.granteeSessionID, idempotencyKey: idempotencyKey)
        if let existingID = confirmationIDByKey[key], let existing = confirmations[existingID] {
            // Same key with different arguments is a conflict, never the earlier card.
            let sameRequest = existing.scopeID == scope.id
                && existing.scopeGeneration == scope.generation
                && existing.operation == operation
                && existing.argumentsDigest == argumentsDigest
                && existing.itemSessionIDs == Set(items.map(\.sessionID))
            return sameRequest ? .existing(existing) : .idempotencyConflict
        }
        let pendingForGrantee = confirmations.values.count(where: {
            $0.granteeSessionID == scope.grant.granteeSessionID && $0.state == .pending
        })
        guard pendingForGrantee < Self.maxPendingPerGrantee else { return .tooManyPending }
        let confirmation = PendingBatchConfirmation(
            id: makeUUID(),
            scopeID: scope.id,
            scopeGeneration: scope.generation,
            operation: operation,
            idempotencyKey: idempotencyKey,
            granteeSessionID: scope.grant.granteeSessionID,
            granteeTabID: granteeTabID,
            reason: reason,
            items: items,
            argumentsDigest: argumentsDigest,
            createdAt: now()
        )
        confirmations[confirmation.id] = confirmation
        confirmationIDByKey[key] = confirmation.id
        order.append(confirmation.id)
        trimRetention()
        return .created(confirmation)
    }

    /// Ticks or unticks one item on a pending card. Ignored once decided.
    package func setItem(_ sessionID: UUID, ticked: Bool, confirmationID: UUID) {
        guard var confirmation = confirmations[confirmationID],
              confirmation.state == .pending,
              confirmation.itemSessionIDs.contains(sessionID)
        else { return }
        if ticked {
            confirmation.untickedSessionIDs.remove(sessionID)
        } else {
            confirmation.untickedSessionIDs.insert(sessionID)
        }
        confirmations[confirmationID] = confirmation
    }

    /// Approves the ticked subset. An approval with every item unticked is a denial.
    @discardableResult
    package func approve(confirmationID: UUID) -> DomainDelegationScopeConfirmation? {
        guard var confirmation = confirmations[confirmationID], confirmation.state == .pending else { return nil }
        guard !confirmation.approvedSessionIDs.isEmpty else {
            confirmation.state = .denied(reason: "No items were selected.")
            confirmations[confirmationID] = confirmation
            return nil
        }
        confirmation.state = .approved
        confirmations[confirmationID] = confirmation
        return confirmation.domainConfirmation
    }

    /// Claims an approved card for one application before the handler runs. Returns `false` if the
    /// card is not (or no longer) approved, so a concurrent replay cannot apply it twice.
    @discardableResult
    package func beginApplying(confirmationID: UUID) -> Bool {
        guard var confirmation = confirmations[confirmationID], confirmation.state == .approved else { return false }
        confirmation.state = .applying
        confirmations[confirmationID] = confirmation
        return true
    }

    /// Settles a claimed card: `consumed` only after the handler succeeded; a failure returns it to
    /// `approved` so the same approval can be retried.
    package func finishApplying(confirmationID: UUID, succeeded: Bool) {
        guard var confirmation = confirmations[confirmationID], confirmation.state == .applying else { return }
        confirmation.state = succeeded ? .consumed : .approved
        confirmations[confirmationID] = confirmation
    }

    package func deny(confirmationID: UUID, reason: String? = nil) {
        guard var confirmation = confirmations[confirmationID], confirmation.state == .pending else { return }
        confirmation.state = .denied(reason: reason)
        confirmations[confirmationID] = confirmation
    }

    /// Invalidates every undecided or approved-but-unused card bound to the scope (revocation,
    /// expiry, re-generation). An approval for a generation that no longer exists authorizes nothing.
    package func invalidate(scopeID: UUID) {
        for (id, confirmation) in confirmations
            where confirmation.scopeID == scopeID && (confirmation.state == .pending || confirmation.state == .approved)
        {
            var updated = confirmation
            updated.state = .invalidated
            confirmations[id] = updated
        }
    }

    /// The card, but only for the session it was created for.
    package func confirmation(id: UUID, granteeSessionID: UUID) -> PendingBatchConfirmation? {
        guard let confirmation = confirmations[id], confirmation.granteeSessionID == granteeSessionID else {
            return nil
        }
        return confirmation
    }

    package func pendingConfirmations(forTab tabID: UUID, sessionID: UUID) -> [PendingBatchConfirmation] {
        // Observe the collection even when order is empty so the first card appears.
        let cards = confirmations
        return order.compactMap { cards[$0] }
            .filter { $0.granteeTabID == tabID && $0.granteeSessionID == sessionID && $0.state == .pending }
    }

    /// Rebinding a tab cannot present or apply the previous session's unused approval.
    package func invalidateStaleConfirmations(tabID: UUID, currentSessionID: UUID?) {
        for (id, card) in confirmations where card.granteeTabID == tabID
            && card.granteeSessionID != currentSessionID
            && (card.state == .pending || card.state == .approved)
        {
            var updated = card
            updated.state = .invalidated
            confirmations[id] = updated
        }
    }

    /// Invalidates a grantee's undecided cards whose tab no longer shows it, even when that tab's view
    /// is not on screen to run `invalidateStaleConfirmations`. Such a card could never be presented
    /// again, so it must not keep holding one of the grantee's pending slots.
    package func invalidateUnpresentableConfirmations(granteeSessionID: UUID, liveBoundSession: @MainActor (UUID) -> UUID?) {
        for (id, card) in confirmations where card.granteeSessionID == granteeSessionID
            && (card.state == .pending || card.state == .approved)
        {
            guard let tabID = card.granteeTabID, liveBoundSession(tabID) != granteeSessionID else { continue }
            var updated = card
            updated.state = .invalidated
            confirmations[id] = updated
        }
    }

    /// UI actions re-read the live binding rather than trusting the rendered card's tab.
    package func isCurrentPresentation(confirmationID: UUID, tabID: UUID, sessionID: UUID?) -> Bool {
        guard let card = confirmations[confirmationID] else { return false }
        return card.granteeTabID == tabID && card.granteeSessionID == sessionID && card.state == .pending
    }

    private func trimRetention() {
        while order.count > Self.maxRetainedConfirmations {
            // Pending, approved and applying cards retain their idempotency-key ownership.
            guard let index = order.firstIndex(where: {
                switch confirmations[$0]?.state {
                case .consumed, .denied, .invalidated: true
                default: false
                }
            }) else { return }
            let id = order.remove(at: index)
            if let removed = confirmations.removeValue(forKey: id) {
                confirmationIDByKey.removeValue(forKey: Key(
                    granteeSessionID: removed.granteeSessionID,
                    idempotencyKey: removed.idempotencyKey
                ))
            }
        }
    }
}
