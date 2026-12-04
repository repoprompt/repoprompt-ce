import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@MainActor
final class AgentTabSessionRestorationState {
    fileprivate(set) var persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    fileprivate(set) var bindingTransitionGeneration: UInt64 = 0
    fileprivate(set) var bindingTransitionInProgress = false
    fileprivate(set) var authoritativeHydratedBinding: AgentPersistentSessionBindingIdentity?
    fileprivate(set) var authoritativeHydratedBindingTransitionGeneration: UInt64?
    fileprivate(set) var restorationReadiness: AgentSessionRestorationReadiness = .unbound
}

@MainActor
extension AgentTabSession {
    var persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity? {
        bindingRestoration.persistentSessionBindingIdentity
    }

    var bindingTransitionGeneration: UInt64 {
        bindingRestoration.bindingTransitionGeneration
    }

    private(set) var bindingTransitionInProgress: Bool {
        get { bindingRestoration.bindingTransitionInProgress }
        set {
            let oldValue = bindingTransitionInProgress
            bindingRestoration.bindingTransitionInProgress = newValue
            if oldValue != bindingTransitionInProgress {
                noteMonitorObservationInputsChanged()
                AgentSessionLinkCandidateReadinessSignal.didChange()
                if !bindingTransitionInProgress {
                    onBindingTransitionSettled?(self)
                }
            }
        }
    }

    var authoritativeHydratedBinding: AgentPersistentSessionBindingIdentity? {
        bindingRestoration.authoritativeHydratedBinding
    }

    var authoritativeHydratedBindingTransitionGeneration: UInt64? {
        bindingRestoration.authoritativeHydratedBindingTransitionGeneration
    }

    /// Binding-qualified hydration proof for automatic oversight restoration.
    private(set) var restorationReadiness: AgentSessionRestorationReadiness {
        get { bindingRestoration.restorationReadiness }
        set {
            let oldValue = restorationReadiness
            if newValue != oldValue {
                objectWillChange.send()
            }
            bindingRestoration.restorationReadiness = newValue
            if oldValue != restorationReadiness {
                noteMonitorObservationInputsChanged()
                AgentSessionLinkCandidateReadinessSignal.didChange()
            }
        }
    }

    @discardableResult
    func beginPersistentBindingTransition() -> UInt64 {
        // The existing full endpoint is retired by this generation change. No saved verdicts.
        resetQuietLedgerForBinding()
        oversight.clearWakeSuppression()
        invalidateLocalInputStructure()
        oversight.overseerActivation = nil
        // Clear the outgoing proof before the generation moves so it cannot be observed under the
        // incoming incarnation.
        restorationReadiness = .unbound
        bindingRestoration.bindingTransitionGeneration &+= 1
        bindingTransitionInProgress = true
        // Terminal commit revisions are scoped to the binding captured by
        // their run ownership. A rebind must not carry that runtime-only
        // classification or publication result into another session.
        runLifecycle.invalidateTerminalRevisionForBindingTransition()
        bindingRestoration.authoritativeHydratedBinding = nil
        bindingRestoration.authoritativeHydratedBindingTransitionGeneration = nil
        return bindingTransitionGeneration
    }

    func installPersistentSessionBinding(_ binding: AgentPersistentSessionBindingIdentity?) {
        precondition(binding == nil || binding?.tabID == tabID)
        if persistentSessionBindingIdentity != binding {
            invalidateLocalInputStructure()
            oversight.overseerActivation = nil
            oversight.clearWakeSuppression()
            resetQuietLedgerForBinding()
        }
        bindingRestoration.persistentSessionBindingIdentity = binding
        persistentSessionBindingDidChange?()
        bindingTransitionInProgress = false
        restorationReadiness = currentRestorationBindingToken.map { .pending($0) } ?? .unbound
    }

    var currentRestorationBindingToken: AgentSessionRestorationBindingToken? {
        guard let persistentSessionBindingIdentity else { return nil }
        return AgentSessionRestorationBindingToken(
            bindingIdentity: persistentSessionBindingIdentity,
            bindingTransitionGeneration: bindingTransitionGeneration
        )
    }

    var qualifiedRestorationReadiness: AgentSessionRestorationReadiness {
        guard let current = currentRestorationBindingToken else { return .unbound }
        guard restorationReadiness.bindingToken == current else { return .pending(current) }
        return restorationReadiness
    }

    var isAwaitingWorkspaceAdoption: Bool {
        workspaceAdoptionPending()
    }

    static let loadingAdmissionFailureMessage = "Wait for this session to finish loading."

    /// Only a fully restored or configured-and-saved binding admits ordinary operations and saves.
    var permitsBoundOperationAndSave: Bool {
        !bindingTransitionInProgress && !isAwaitingWorkspaceAdoption
            && qualifiedRestorationReadiness.permitsBoundOperationAndSave
    }

    var restorationAdmissionFailureMessage: String? {
        guard !bindingTransitionInProgress else { return Self.loadingAdmissionFailureMessage }
        return qualifiedRestorationReadiness.operationAdmissionFailureMessage
    }

    /// Persisted handoff recovery remains its own blocker after payload restoration succeeds.
    var operationAdmissionFailureMessage: String? {
        if isAwaitingWorkspaceAdoption { return Self.loadingAdmissionFailureMessage }
        if subscriptionAccountBinding.blocksProviderOperations { return AgentSessionSubscriptionBinding.notRunnableMessage }
        return restorationAdmissionFailureMessage ?? pendingHandoff.executionLocationFailure
    }

    typealias LocalConversationOrigin = AgentLocalConversationOrigin

    /// New Session opens a draft that the first accepted input binds in place.
    var isUnsentForegroundComposer: Bool {
        unboundConversationOrigin == .foregroundDraft
    }

    func initializeUnboundConversation(isForegroundDraft: Bool = false) {
        precondition(currentRestorationBindingToken == nil)
        unboundConversationOrigin = isForegroundDraft ? .foregroundDraft : .unbound
        hasLoadedPersistedState = true
    }

    /// Creation provenance for the current binding survives the first configured save.
    var localConversationOrigin: LocalConversationOrigin? {
        switch qualifiedRestorationReadiness {
        case .unbound: unboundConversationOrigin
        case .creating, .authoritative(_, .freshBindingDurablyCreated): .createdBinding
        case .pending, .interrupted, .authoritative, .terminal: nil
        }
    }

    var isComposerStartPending: Bool {
        guard let receipt = composerStartCancellation else { return false }
        return !receipt.isWithdrawn && !receipt.isFinalized
    }

    var creationState: AgentSessionRestorationReadiness.CreationState? {
        qualifiedRestorationReadiness.creationState
    }

    var isSavingInitialConfiguration: Bool {
        guard let activeCreationSaveOwnerID else { return false }
        return creationState?.ownerID == activeCreationSaveOwnerID
    }

    var creationConfigurationStamp: Data? {
        guard let state = creationState,
              case let .readyToPersist(configurationStamp) = state.phase else { return nil }
        return configurationStamp
    }

    /// Consume actual allocation provenance before exposing a new session to other operations.
    @discardableResult
    func acceptFreshCreation(
        _ claim: AgentSessionCreationClaim,
        workspaceID: UUID
    ) -> AgentSessionCreationHandle? {
        guard !isAwaitingWorkspaceAdoption,
              let token = claim.consume(for: self, workspaceID: workspaceID) else { return nil }
        restorationReadiness = .creating(token, .init(
            workspaceID: workspaceID, ownerID: claim.ownerID, phase: .preparing
        ))
        hasLoadedPersistedState = true
        isDirty = true
        let handle = AgentSessionCreationHandle(
            workspaceID: workspaceID, session: self, bindingToken: token,
            ownerID: claim.ownerID, expectedConfigurationStamp: nil
        )
        claim.creationHandle = handle
        return handle
    }

    func creationHandleIsCurrent(_ handle: AgentSessionCreationHandle) -> Bool {
        guard handle.session === self, !bindingTransitionInProgress,
              currentRestorationBindingToken == handle.bindingToken,
              let state = creationState,
              state.workspaceID == handle.workspaceID, state.ownerID == handle.ownerID else { return false }
        if let expected = handle.expectedConfigurationStamp {
            return creationConfigurationStamp == expected
        }
        return true
    }

    @discardableResult
    func markCreationReady(_ handle: AgentSessionCreationHandle, configurationStamp: Data) -> Bool {
        guard creationHandleIsCurrent(handle), let state = creationState else { return false }
        switch state.phase {
        case .preparing:
            restorationReadiness = .creating(handle.bindingToken, .init(
                workspaceID: state.workspaceID, ownerID: state.ownerID,
                phase: .readyToPersist(configurationStamp: configurationStamp)
            ))
            return true
        case let .readyToPersist(existing):
            return existing == configurationStamp
        case .failedBeforeConfiguration:
            return false
        }
    }

    /// The saver supplies the stamp of its actual payload after its exact commit fence succeeds.
    @discardableResult
    func acknowledgeConfiguredCreationSave(
        _ handle: AgentSessionCreationHandle,
        configurationStamp: Data
    ) -> Bool {
        guard creationHandleIsCurrent(handle), creationConfigurationStamp == configurationStamp else { return false }
        restorationReadiness = .authoritative(handle.bindingToken, .freshBindingDurablyCreated)
        return true
    }

    func failCreationPreparation(_ handle: AgentSessionCreationHandle, message: String) {
        guard creationHandleIsCurrent(handle), let state = creationState,
              case .preparing = state.phase else { return }
        restorationReadiness = .creating(handle.bindingToken, .init(
            workspaceID: state.workspaceID, ownerID: state.ownerID,
            phase: .failedBeforeConfiguration(message)
        ))
    }

    /// A retry captures existing ready provenance; it cannot mint or reconstruct preparation.
    func captureCreationRetryHandle() -> AgentSessionCreationHandle? {
        guard !bindingTransitionInProgress,
              let token = currentRestorationBindingToken, let state = creationState,
              case let .readyToPersist(configurationStamp) = state.phase else { return nil }
        return AgentSessionCreationHandle(
            workspaceID: state.workspaceID, session: self, bindingToken: token,
            ownerID: state.ownerID, expectedConfigurationStamp: configurationStamp
        )
    }

    func recordRestorationAuthoritative(_ source: AgentSessionRestorationReadiness.Source) {
        // Fresh authority requires the owner's configured payload stamp, never a generic save.
        guard source == .persistedPayloadApplied, !qualifiedRestorationReadiness.isCreating,
              let current = currentRestorationBindingToken else { return }
        restorationReadiness = .authoritative(current, source)
    }

    /// Remap an earned proof only across the single refused transition that invalidated it.
    /// The view model additionally checks runtime-map ownership and the workspace carrier.
    func restoreReadinessAfterRefusedTransition(
        _ previousReadiness: AgentSessionRestorationReadiness,
        expectedTransition: AgentPersistentBindingTransitionToken
    ) {
        guard !bindingTransitionInProgress,
              persistentBindingTransitionToken() == expectedTransition,
              restorationReadiness == .unbound,
              case let .authoritative(previous, source) = previousReadiness,
              let current = currentRestorationBindingToken,
              previous.bindingIdentity == current.bindingIdentity,
              previous.bindingTransitionGeneration &+ 1 == current.bindingTransitionGeneration
        else { return }
        restorationReadiness = .authoritative(current, source)
        markCurrentBindingHydrated()
    }

    func recordRestorationAuthoritativeIfNeeded(_ source: AgentSessionRestorationReadiness.Source) {
        guard !qualifiedRestorationReadiness.isAuthoritative else { return }
        recordRestorationAuthoritative(source)
    }

    func recordRestorationTerminal(_ failure: AgentSessionRestorationReadiness.Failure) {
        guard !qualifiedRestorationReadiness.isCreating,
              let current = currentRestorationBindingToken else { return }
        restorationReadiness = .terminal(current, failure)
    }

    func recordRestorationInterrupted() {
        guard !bindingTransitionInProgress,
              case let .pending(current) = qualifiedRestorationReadiness else { return }
        restorationReadiness = .interrupted(current)
    }

    func resetInterruptedRestorationToPending() {
        guard !bindingTransitionInProgress,
              case let .interrupted(token) = qualifiedRestorationReadiness,
              let current = currentRestorationBindingToken,
              current == token else { return }
        restorationReadiness = .pending(current)
    }

    func finishPersistentBindingTransition(generation: UInt64) {
        guard bindingTransitionGeneration == generation else { return }
        bindingTransitionInProgress = false
    }

    func markCurrentBindingHydrated() {
        guard hasLoadedPersistedState, !bindingTransitionInProgress else { return }
        bindingRestoration.authoritativeHydratedBinding = persistentSessionBindingIdentity
        bindingRestoration.authoritativeHydratedBindingTransitionGeneration = bindingTransitionGeneration
    }

    func clearCurrentBindingHydration() {
        bindingRestoration.authoritativeHydratedBinding = nil
        bindingRestoration.authoritativeHydratedBindingTransitionGeneration = nil
    }

    var hasBindingBlockingInteraction: Bool {
        waitingPrompt != nil
            || instructionContinuation != nil
            || pendingAskUser != nil
            || pendingUserInputRequest != nil
            || pendingApproval != nil
            || hasActiveCodexHookGateOperation
            || pendingPermissionsRequest != nil
            || pendingMCPElicitationRequest != nil
            || pendingApplyEditsReview != nil
            || pendingWorktreeMergeReview != nil
            || !queuedUserInputRequests.isEmpty
            || !queuedMCPElicitationRequests.isEmpty
    }

    func persistentBindingTransitionToken() -> AgentPersistentBindingTransitionToken {
        AgentPersistentBindingTransitionToken(
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(self),
            binding: persistentSessionBindingIdentity,
            transitionGeneration: bindingTransitionGeneration,
            sourceItemsRevision: sourceItemsRevision
        )
    }

    #if DEBUG
        func testInstallPersistentSessionBinding(sessionID: UUID?) {
            _ = beginPersistentBindingTransition()
            installPersistentSessionBinding(
                sessionID.map { AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: $0) }
            )
        }
    #endif
}

/// A captured creation owner. Construction stays with allocation consumption or an exact ready retry.
struct AgentSessionCreationHandle: Equatable {
    let workspaceID: UUID
    let session: AgentTabSession
    let bindingToken: AgentSessionRestorationBindingToken
    let ownerID: UUID
    let expectedConfigurationStamp: Data?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspaceID == rhs.workspaceID
            && lhs.session === rhs.session
            && lhs.bindingToken == rhs.bindingToken
            && lhs.ownerID == rhs.ownerID
            && lhs.expectedConfigurationStamp == rhs.expectedConfigurationStamp
    }

    fileprivate init(
        workspaceID: UUID,
        session: AgentTabSession,
        bindingToken: AgentSessionRestorationBindingToken,
        ownerID: UUID,
        expectedConfigurationStamp: Data?
    ) {
        self.workspaceID = workspaceID
        self.session = session
        self.bindingToken = bindingToken
        self.ownerID = ownerID
        self.expectedConfigurationStamp = expectedConfigurationStamp
    }
}

/// A single-use proof from the owner that actually allocates the new session and creation owner IDs.
@MainActor
final class AgentSessionCreationClaim {
    let workspaceID: UUID
    let sessionID = UUID()
    let ownerID = UUID()
    fileprivate(set) var creationHandle: AgentSessionCreationHandle?
    private var wasConsumed = false

    init(workspaceID: UUID) {
        self.workspaceID = workspaceID
    }

    fileprivate func consume(
        for session: AgentTabSession,
        workspaceID currentWorkspaceID: UUID
    ) -> AgentSessionRestorationBindingToken? {
        guard !wasConsumed else { return nil }
        wasConsumed = true
        guard workspaceID == currentWorkspaceID, !session.bindingTransitionInProgress,
              let token = session.currentRestorationBindingToken,
              token.bindingIdentity.sessionID == sessionID,
              token.bindingIdentity.tabID == session.tabID,
              session.qualifiedRestorationReadiness == .pending(token) else { return nil }
        return token
    }
}
