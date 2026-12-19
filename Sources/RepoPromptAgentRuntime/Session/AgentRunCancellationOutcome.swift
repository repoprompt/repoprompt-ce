import Foundation
import RepoPromptDomainRuntime

/// Runtime-only cancellation generation and binding-qualified managed-stop gate.
package struct AgentRunStopState {
    package private(set) var cancellationGeneration = UUID()
    package private(set) var cancellationCount: UInt64 = 0
    /// Advanced only by an explicit user or managed Stop. Queued cross-session deliveries key
    /// on this, so internal lifecycle cancellations (location change, instruction timeout,
    /// runtime shutdown) never withdraw an overseer's queued message as stopped.
    package private(set) var explicitStopGeneration = UUID()
    package private(set) var activeManagedStopID: UUID?
    package private(set) var activeManagedStopBinding: AgentPersistentSessionBindingIdentity?
    package private(set) var managedStopCleanupClaimed = false
    package private(set) var managedStopCleanupStarted = false
    package private(set) var managedStopClaimedAt: Date?

    package init() {}

    /// The single managed-stop bound: a claimed stop whose teardown outlives this deadline is
    /// retired. Provider-switch forcing waits on the same source, never a second number.
    package static let managedStopDeadlineSeconds: TimeInterval = 30

    package mutating func invalidateScheduledStarts() {
        cancellationGeneration = UUID()
        cancellationCount &+= 1
    }

    package mutating func invalidateQueuedDeliveries() {
        explicitStopGeneration = UUID()
    }

    package mutating func claimManagedStop(id: UUID, binding: AgentPersistentSessionBindingIdentity) -> Bool {
        // An in-place rebind retires the previous gate even if its cleanup timed out. Its
        // late release still carries the old binding and cannot release this successor.
        if activeManagedStopBinding != binding {
            clearManagedStop()
        }
        guard activeManagedStopID == nil else { return false }
        activeManagedStopID = id
        activeManagedStopBinding = binding
        managedStopCleanupClaimed = true
        managedStopCleanupStarted = false
        managedStopClaimedAt = Date()
        return true
    }

    package mutating func releaseManagedStop(id: UUID, binding: AgentPersistentSessionBindingIdentity) -> Bool {
        guard activeManagedStopID == id, activeManagedStopBinding == binding else { return false }
        clearManagedStop()
        return true
    }

    private mutating func clearManagedStop() {
        activeManagedStopID = nil
        activeManagedStopBinding = nil
        managedStopCleanupClaimed = false
        managedStopCleanupStarted = false
        managedStopClaimedAt = nil
    }

    package mutating func markCleanupStarted(id: UUID, binding: AgentPersistentSessionBindingIdentity) {
        guard activeManagedStopID == id, activeManagedStopBinding == binding else { return }
        managedStopCleanupStarted = true
    }

    package mutating func markCleanupUnclaimedIfNeverStarted(id: UUID, binding: AgentPersistentSessionBindingIdentity) {
        guard activeManagedStopID == id, activeManagedStopBinding == binding,
              !managedStopCleanupStarted
        else { return }
        managedStopCleanupClaimed = false
    }

    package mutating func forceRetireUnclaimedStop(
        binding: AgentPersistentSessionBindingIdentity?,
        runIsTerminal: Bool = false,
        now: Date = Date(),
        deadlineSeconds: TimeInterval = managedStopDeadlineSeconds
    ) -> Bool {
        guard activeManagedStopID != nil, activeManagedStopBinding == binding else { return false }
        let startedTeardownTimedOut = runIsTerminal && managedStopCleanupStarted
            && managedStopClaimedAt.map { now.timeIntervalSince($0) >= deadlineSeconds } == true
        guard !managedStopCleanupClaimed || startedTeardownTimedOut else { return false }
        clearManagedStop()
        return true
    }

    package func isStopping(binding: AgentPersistentSessionBindingIdentity?) -> Bool {
        activeManagedStopID != nil && activeManagedStopBinding == binding
    }

    #if DEBUG
        package mutating func test_ageManagedStopClaim(by interval: TimeInterval) {
            managedStopClaimedAt = managedStopClaimedAt?.addingTimeInterval(-interval)
        }
    #endif
}

package extension AgentRunStartStopFence {
    @MainActor
    init(session: AgentTabSession) {
        self.init(
            binding: session.persistentSessionBindingIdentity,
            cancellationGeneration: session.stopState.cancellationGeneration,
            cancellationCount: session.stopState.cancellationCount,
            explicitStopGeneration: session.stopState.explicitStopGeneration
        )
    }

    @MainActor
    func permitsStart(of session: AgentTabSession) -> Bool {
        binding == session.persistentSessionBindingIdentity
            && cancellationGeneration == session.stopState.cancellationGeneration
            && !session.stopState.isStopping(binding: binding)
    }

    /// A committed domain publication is not permission to launch its successor on a
    /// rebound incarnation or after Stop. Scope/object admission is checked by the caller.
    @MainActor
    func permitsTerminalSuccessor(
        of session: AgentTabSession,
        revision: AgentRunTerminalCommitRevision,
        publication: AgentRunTerminalPublicationResult
    ) -> Bool {
        let binding = revision.ownership.binding
        guard permitsStart(of: session),
              binding.tabID == session.tabID,
              binding.persistentSessionID == session.activeAgentSessionID,
              binding.persistentBindingGeneration == session.persistentSessionBindingIdentity?.generation,
              binding.bindingTransitionGeneration == session.bindingTransitionGeneration,
              !session.bindingTransitionInProgress,
              session.activeRunOwnership == nil || session.activeRunOwnership == revision.ownership
        else { return false }
        if let epoch = publication.successorEpoch {
            return session.mcpControlContext?.currentEpoch == epoch
        }
        return true
    }

    /// A queued inbound send survives internal lifecycle cancellations; only an explicit
    /// Stop (or a rebind or in-flight managed Stop) withdraws it.
    @MainActor
    func permitsQueuedDelivery(to session: AgentTabSession) -> Bool {
        binding == session.persistentSessionBindingIdentity
            && explicitStopGeneration == session.stopState.explicitStopGeneration
            && !session.stopState.isStopping(binding: binding)
    }
}

/// Exact-object claim installed synchronously after the management fence.
@MainActor
package struct AgentRunCancellationAdmission {
    package enum Scope {
        case activeRun
        case pendingStart
        /// An exact runtime wait can predate run ownership. Only its originating wait claim
        /// may use this case; ordinary active-run Stop still requires non-nil ownership.
        case instructionWaitTimeout
    }

    package let scope: Scope
    package let session: AgentTabSession
    package let binding: AgentPersistentSessionBindingIdentity
    package let expectedOwnership: AgentRunOwnership?
    package let expectedRunID: UUID?
    package let cancellationGeneration: UUID
    package let pendingStartFence: AgentRunStartStopFence?
    package var expectedComposerAttemptID: UUID?
    package let validateAndClaim: @MainActor () -> Bool

    package init(
        scope: Scope,
        session: AgentTabSession,
        binding: AgentPersistentSessionBindingIdentity,
        expectedOwnership: AgentRunOwnership?,
        expectedRunID: UUID?,
        cancellationGeneration: UUID,
        pendingStartFence: AgentRunStartStopFence?,
        expectedComposerAttemptID: UUID? = nil,
        validateAndClaim: @escaping @MainActor () -> Bool
    ) {
        self.scope = scope
        self.session = session
        self.binding = binding
        self.expectedOwnership = expectedOwnership
        self.expectedRunID = expectedRunID
        self.cancellationGeneration = cancellationGeneration
        self.pendingStartFence = pendingStartFence
        self.expectedComposerAttemptID = expectedComposerAttemptID
        self.validateAndClaim = validateAndClaim
    }

    package func claim(for candidate: AgentTabSession) -> Bool {
        guard candidate === session,
              candidate.persistentSessionBindingIdentity == binding,
              candidate.stopState.cancellationGeneration == cancellationGeneration
        else { return false }
        switch scope {
        case .activeRun:
            guard let expectedOwnership, let expectedRunID,
                  candidate.runState.isActive,
                  !candidate.terminalCommitInProgress,
                  candidate.activeRunOwnership == expectedOwnership,
                  candidate.runID == expectedRunID
            else { return false }
        case .instructionWaitTimeout:
            guard candidate.runState == .waitingForUser,
                  !candidate.terminalCommitInProgress,
                  candidate.activeRunOwnership == expectedOwnership,
                  candidate.runID == expectedRunID else { return false }
        case .pendingStart:
            guard candidate.activeRunOwnership == nil,
                  pendingStartFence?.permitsStart(of: candidate) ?? true else { return false }
            if let expectedComposerAttemptID {
                guard let start = candidate.composerStartCancellation,
                      start.attemptID == expectedComposerAttemptID, start.canWithdraw(on: candidate) else { return false }
            } else {
                guard candidate.composerStartCancellation == nil,
                      candidate.hasPendingDirectSends || candidate.mcpFollowUpRunPending || !candidate.pendingInstructions.isEmpty else { return false }
            }
        }
        return validateAndClaim()
    }
}

/// Causal observation of this cancellation's primary terminal commit, not a lifecycle re-read.
@MainActor
package final class AgentRunCancellationOutcomeRecorder {
    package let expectedOwnership: AgentRunOwnership
    package let expectedRunID: UUID?
    package let expectedBinding: AgentPersistentSessionBindingIdentity
    package var onAcceptedPrimaryPublication: ((AgentRunTerminalCommitRevision) -> Void)?

    package private(set) var initiatedCancellation = false
    package private(set) var primaryRevision: AgentRunTerminalCommitRevision?
    package private(set) var publicationResult: AgentRunTerminalPublicationResult?
    package private(set) var teardownCompleted = false

    package init(
        expectedOwnership: AgentRunOwnership,
        expectedRunID: UUID?,
        expectedBinding: AgentPersistentSessionBindingIdentity,
        onAcceptedPrimaryPublication: ((AgentRunTerminalCommitRevision) -> Void)? = nil
    ) {
        self.expectedOwnership = expectedOwnership
        self.expectedRunID = expectedRunID
        self.expectedBinding = expectedBinding
        self.onAcceptedPrimaryPublication = onAcceptedPrimaryPublication
    }

    package func recordCancellationInitiated() {
        initiatedCancellation = true
    }

    package func recordPrimaryPublication(
        revision: AgentRunTerminalCommitRevision,
        result: AgentRunTerminalPublicationResult,
        session: AgentTabSession
    ) {
        guard initiatedCancellation,
              primaryRevision == nil,
              revision.ownership == expectedOwnership,
              revision.expectedRunID == expectedRunID,
              revision.terminalState == .cancelled
        else { return }
        primaryRevision = revision
        publicationResult = result
        if case .accepted = result, session.persistentSessionBindingIdentity == expectedBinding {
            onAcceptedPrimaryPublication?(revision)
        }
    }

    package func recordTeardownCompleted() {
        teardownCompleted = true
    }
}
