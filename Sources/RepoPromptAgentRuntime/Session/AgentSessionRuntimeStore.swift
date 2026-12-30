import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// Typed lifetime owner retained by `AgentSessionHostDrainRuntime` through retirement/recovery.
package protocol AgentSessionDrainOwner: AnyObject {}

/// Typed executable host owner attached to an `AgentSessionRuntimeStore.Scope`.
package protocol AgentSessionExecutableHost: AgentSessionDrainOwner {}

/// Typed app-layer capability delegate consumed by runtime store, settlement, persistence,
/// save, drain, and observation without pulling app sub-runtimes into `RepoPromptAgentRuntime`.
@MainActor
package protocol AgentSessionScopeAppDelegate: AnyObject {
    var retainedCarrierSessionID: UUID? { get }
    func applyPermissionProfileChange(to session: AgentTabSession)
    func installSessionStateObservation(for session: AgentTabSession)
    func adoptReadyApprovalPayload(for session: AgentTabSession)
    func providerSwitchBlocksSave(for session: AgentTabSession) -> Bool
    func submitDirectFollowUp(_ input: AgentDirectSendQueue.Input, to session: AgentTabSession) async
    func protectQueuedFiles(for session: AgentTabSession, reservationID: UUID)
    func settleQueuedFiles(for session: AgentTabSession, reservationID: UUID, sent: Bool)
    func pendingAttachmentSweepProtection() -> (sessionIDs: Set<UUID>, temporaryPaths: Set<String>)
    func hasPendingAttachmentRetention() -> Bool
    func hasPendingAttachmentRetention(for session: AgentTabSession) -> Bool
    func hasPendingWorktreeTransitions() -> Bool
    func hasPendingInteractionEffects() -> Bool
    func hasPendingInteractionEffects(for session: AgentTabSession) -> Bool
    func hasPendingLinkSendOrStopEffects() -> Bool
    func hasPendingLinkSelfCompactEffects() -> Bool
    func hasPendingLinkEffects(forSessionIdentity identity: ObjectIdentifier) -> Bool
    func hasInstalledLinkOrExecutionOwner() -> Bool
    func providerSwitchTerminalIsSettled(for session: AgentTabSession) -> Bool
    func hasBlockingContextBuilderRun(forSessionIdentity identity: ObjectIdentifier) -> Bool
    func shouldCheckDetachedFinalSaveFailureOnSettlement() -> Bool
    func onObservedMCPStateChange(for session: AgentTabSession)
    func onSignalMCPInstructionDelivered(for session: AgentTabSession) async
    func drainAttachmentRetention() async
    func drainAttachmentRetention(for session: AgentTabSession) async
    func drainInteractionEffects() async
    func drainInteractionEffects(for session: AgentTabSession) async
    func drainLinkSendAndStopEffects() async
    func drainLinkSendEffects(for session: AgentTabSession) async
    func drainLinkStopEffects(for session: AgentTabSession) async
    func drainWorktreeTransitions() async
}

package extension AgentSessionScopeAppDelegate {
    var retainedCarrierSessionID: UUID? {
        nil
    }

    func applyPermissionProfileChange(to _: AgentTabSession) {}
    func installSessionStateObservation(for _: AgentTabSession) {}
    func adoptReadyApprovalPayload(for _: AgentTabSession) {}
    func providerSwitchBlocksSave(for _: AgentTabSession) -> Bool {
        false
    }

    func protectQueuedFiles(for _: AgentTabSession, reservationID _: UUID) {}
    func settleQueuedFiles(for _: AgentTabSession, reservationID _: UUID, sent _: Bool) {}
    func pendingAttachmentSweepProtection() -> (sessionIDs: Set<UUID>, temporaryPaths: Set<String>) {
        ([], [])
    }

    func hasPendingAttachmentRetention() -> Bool {
        false
    }

    func hasPendingAttachmentRetention(for _: AgentTabSession) -> Bool {
        false
    }

    func hasPendingWorktreeTransitions() -> Bool {
        false
    }

    func hasPendingInteractionEffects() -> Bool {
        false
    }

    func hasPendingInteractionEffects(for _: AgentTabSession) -> Bool {
        false
    }

    func hasPendingLinkSendOrStopEffects() -> Bool {
        false
    }

    func hasPendingLinkSelfCompactEffects() -> Bool {
        false
    }

    func hasPendingLinkEffects(forSessionIdentity _: ObjectIdentifier) -> Bool {
        false
    }

    func hasInstalledLinkOrExecutionOwner() -> Bool {
        false
    }

    func providerSwitchTerminalIsSettled(for _: AgentTabSession) -> Bool {
        false
    }

    func hasBlockingContextBuilderRun(forSessionIdentity _: ObjectIdentifier) -> Bool {
        false
    }

    func shouldCheckDetachedFinalSaveFailureOnSettlement() -> Bool {
        false
    }

    func onObservedMCPStateChange(for _: AgentTabSession) {}
    func onSignalMCPInstructionDelivered(for _: AgentTabSession) async {}
    func drainAttachmentRetention() async {}
    func drainAttachmentRetention(for _: AgentTabSession) async {}
    func drainInteractionEffects() async {}
    func drainInteractionEffects(for _: AgentTabSession) async {}
    func drainLinkSendAndStopEffects() async {}
    func drainLinkSendEffects(for _: AgentTabSession) async {}
    func drainLinkStopEffects(for _: AgentTabSession) async {}
    func drainWorktreeTransitions() async {}
}

/// Process-owned live-object authority. Scopes retain objects; legacy scopes remain weak so
/// presentation disposal cannot leave phantom claims. Explicit executable activations retain
/// their actual host in that same census until full retirement acknowledgement, independently
/// of presentation. Neither registration nor run lifecycle
/// is duplicated here: those remain with the domain store and attempt/terminal owners.
@MainActor
package final class AgentSessionRuntimeStore {
    package let deletionStatus: @MainActor (UUID) -> AgentSessionDeletionStatus
    private let reconcileContextWindow: @MainActor (AgentTabSession) -> Void
    private let configureScope: @MainActor (Scope) -> Void

    package init(
        deletionStatus: @escaping @MainActor (UUID) -> AgentSessionDeletionStatus,
        reconcileContextWindow: @escaping @MainActor (AgentTabSession) -> Void,
        configureScope: @escaping @MainActor (Scope) -> Void = { _ in }
    ) {
        self.deletionStatus = deletionStatus
        self.reconcileContextWindow = reconcileContextWindow
        self.configureScope = configureScope
    }

    package enum Unavailable: Equatable {
        case absent, unscopedBinding, bindingTransition
    }

    package enum BindingRejection: Equatable {
        case conflictingWriter, retiring
    }

    package enum WriterResolution {
        case unavailable(Unavailable)
        case unique(Writer)
        case conflicting
    }

    /// Value identity carried by commands, queries and acknowledgements. The scope identifies
    /// the owner; the claim incarnation also fences object replacement and claim reacquisition.
    package struct WriterIdentity: Equatable {
        package let scopeID: UUID
        package let incarnationID: UUID
        package let workspaceID: UUID
        package let restoration: AgentSessionRestorationBindingToken

        package init(
            scopeID: UUID,
            incarnationID: UUID,
            workspaceID: UUID,
            restoration: AgentSessionRestorationBindingToken
        ) {
            self.scopeID = scopeID
            self.incarnationID = incarnationID
            self.workspaceID = workspaceID
            self.restoration = restoration
        }

        package var sessionID: UUID {
            restoration.bindingIdentity.sessionID
        }
    }

    package struct Query {
        package let identity: WriterIdentity
        package let runState: AgentSessionRunState
        package let commandRejection: CommandRejection?
    }

    package enum CommandRequirement {
        case restored
        case creation(AgentSessionCreationHandle)
    }

    package enum CommandRejection: Error, Equatable {
        case staleWriter, retiring, deleted, restorationUnavailable
    }

    /// Admission is not authorization. Callers retain their existing consent, operation and
    /// cancellation fences and must revalidate this capability after every suspension.
    @MainActor
    package struct Command {
        package let writer: Writer
        package let requirement: CommandRequirement
        package var identity: WriterIdentity {
            writer.identity
        }

        package var isCurrent: Bool {
            writer.commandRejection(requirement) == nil
        }
    }

    /// Persistent tasks remember their admitted writer without retaining the scope through its
    /// session/task graph. This is not new admission and cannot adopt a replacement writer.
    @MainActor
    package struct WriterReceipt {
        package enum Disposition {
            case current, ownedSuspended, claimLost
        }

        private weak var scope: Scope?
        private let identity: WriterIdentity

        package init?(_ command: Command) {
            guard case .restored = command.requirement else { return nil }
            scope = command.writer.scope
            identity = command.identity
        }

        package func currentExecutableHostHandle(for session: AgentTabSession) -> (any AgentSessionExecutableHost)? {
            guard disposition(for: session) == .current else { return nil }
            return scope?.executableHostHandle
        }

        package func disposition(for session: AgentTabSession) -> Disposition {
            guard let writer = scope?.originatingWriter(identity: identity, session: session) else {
                return .claimLost
            }
            if case .success = writer.admitCommand(.restored) { return .current }
            return .ownedSuspended
        }
    }

    /// Exact-object capability. Holding one keeps its scope alive across suspension; it does
    /// not grant consent, bypass restoration, or survive replacement/rebinding in the store.
    @MainActor
    package struct Writer {
        package let scope: Scope
        package let session: AgentTabSession
        package let binding: AgentPersistentSessionBindingIdentity
        package let restoration: AgentSessionRestorationBindingToken
        package let identity: WriterIdentity

        package func query() -> Query? {
            guard isCurrent else { return nil }
            return Query(identity: identity, runState: session.runState, commandRejection: commandRejection(.restored))
        }

        package func admitCommand(_ requirement: CommandRequirement = .restored) -> Result<Command, CommandRejection> {
            if let rejection = commandRejection(requirement) { return .failure(rejection) }
            return .success(Command(writer: self, requirement: requirement))
        }

        fileprivate func commandRejection(_ requirement: CommandRequirement) -> CommandRejection? {
            guard isCurrent else { return .staleWriter }
            guard !scope.isRetiring else { return .retiring }
            guard scope.store.deletionStatus(binding.sessionID) == .live else { return .deleted }
            guard scope.store.laneArchiveTargets[binding.sessionID] == nil,
                  scope.sessionRemovalDrains[ObjectIdentifier(session)] == nil else { return .retiring }
            guard !scope.isAwaitingWorkspaceAdoption else { return .restorationUnavailable }
            switch requirement {
            case .restored:
                guard session.permitsBoundOperationAndSave else { return .restorationUnavailable }
            case let .creation(handle):
                guard session.creationHandleIsCurrent(handle) else { return .restorationUnavailable }
            }
            return nil
        }

        /// Originating teardown may run while binding preparation has suspended command
        /// admission. It still belongs to this exact, exclusive claim, never a reacquisition.
        /// This is not permission to publish control or start another operation.
        package var ownsPersistentClaim: Bool {
            scope.holdsSlot(session: session, incarnationID: identity.incarnationID, binding: binding)
                && !scope.store.hasOtherClaim(sessionID: binding.sessionID, scope: scope, session: session)
        }

        package var isCurrent: Bool {
            guard let workspaceID = binding.workspaceID,
                  case let .unique(current) = scope.store.resolveWriter(workspaceID: workspaceID, sessionID: binding.sessionID)
            else { return false }
            return matches(current)
        }

        /// Presentation reads can use the membership index and must stop during deletion.
        /// Originating cleanup still uses isCurrent through a reversible deletion.
        var isCurrentForLiveRead: Bool {
            guard let workspaceID = binding.workspaceID,
                  let current = scope.store.indexedWriter(workspaceID: workspaceID, sessionID: binding.sessionID)
            else { return false }
            return matches(current)
        }

        private func matches(_ current: Writer) -> Bool {
            current.scope === scope && current.session === session && current.identity == identity
        }
    }

    /// Reference-free provenance for long-lived projections. This is not command authority.
    package struct MembershipIdentity: Equatable {
        fileprivate let scopeID: UUID
        fileprivate let incarnationID: UUID
        fileprivate let binding: AgentPersistentSessionBindingIdentity?
    }

    /// Provenance for binding preparation, including an unbound local draft. This is not a
    /// restored command or permission to save. Keeping it across an await cannot adopt a
    /// remove/re-add of the same object, even when its persistent binding is unchanged.
    @MainActor
    package struct Membership {
        fileprivate let scope: Scope
        fileprivate let session: AgentTabSession
        fileprivate let incarnationID: UUID
        fileprivate let binding: AgentPersistentSessionBindingIdentity?

        package var identity: MembershipIdentity {
            .init(scopeID: scope.id, incarnationID: incarnationID, binding: binding)
        }

        package var isCurrent: Bool {
            scope.holdsSlot(session: session, incarnationID: incarnationID, binding: binding)
        }

        /// New binding work needs exclusive ownership; originating transition cleanup may
        /// still use isCurrent while retirement or a conflicting claim blocks new work.
        package var permitsBindingPreparation: Bool {
            isCurrent && !scope.isRetiring && !scope.isAwaitingWorkspaceAdoption
                && !scope.store.scopes.values.contains { reference in
                    guard let other = reference.value, other !== scope else { return false }
                    return other.sessions[session.tabID] === session
                }
                && (binding.map { !scope.store.hasOtherClaim(sessionID: $0.sessionID, scope: scope, session: session) } ?? true)
        }
    }

    private struct WeakScope {
        weak var value: Scope?
        /// Strong ownership is explicit for executable activations only. Legacy presentation
        /// scopes remain weak; retaining an activation neither retires it nor fences commands.
        var retainedHost: (any AgentSessionExecutableHost)?
    }

    private var scopes: [UUID: WeakScope] = [:]
    // Only index membership. The installed session remains the sole source of run state.
    private var scopeIDsBySessionID: [UUID: Set<UUID>] = [:]
    var writerChanges = WriterChanges()

    /// Only outstanding startup projections, keyed like writer invalidation. Withdraw synchronously,
    /// before the coalesced presentation signal, including when another scope claims this ID.
    private var startupWithdrawals: [UUID: () -> Void] = [:]

    package func observeStartupWriter(sessionID: UUID, withdraw: @escaping () -> Void) {
        withdrawStartupCatalog(sessionID: sessionID)
        startupWithdrawals[sessionID] = withdraw
    }

    func withdrawStartupCatalog(sessionID: UUID) {
        startupWithdrawals.removeValue(forKey: sessionID)?()
    }

    private func removeScope(_ id: UUID, from sessionID: UUID) {
        scopeIDsBySessionID[sessionID]?.remove(id)
        if scopeIDsBySessionID[sessionID]?.isEmpty == true { scopeIDsBySessionID.removeValue(forKey: sessionID) }
        invalidateWriterRunState(sessionID: sessionID)
    }

    package struct WriterRunState: Equatable {
        package let identity: WriterIdentity
        package let state: AgentSessionRunState
        package let parentSessionID: UUID?
    }

    let indexCommits = IndexCommits()

    private func indexedWriter(workspaceID: UUID, sessionID: UUID) -> Writer? {
        guard deletionStatus(sessionID) == .live, let ids = scopeIDsBySessionID[sessionID],
              case let .unique(writer) = resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID, candidates: ids.compactMap { scopes[$0] }
              ) else { return nil }
        return writer
    }

    /// Snapshot only the fields needed by the census. No session, scope or
    /// writer capability escapes into the counts or the presentation cache.
    private func censusInput(
        _ session: AgentTabSession, sessionID: UUID, writer: WriterIdentity?
    ) -> AgentSessionLinkSubagentCensus.LiveInput {
        .init(
            sessionID: sessionID, tabID: session.tabID, writer: writer, parent: session.parentSessionID,
            loaded: session.hasLoadedPersistedState, running: session.runState.isActive, activity: session.lastActivityAt
        )
    }

    /// An attempted deletion can still roll back. Commands and presentation
    /// admission continue to require a live writer.
    package func censusWriter(
        workspaceID: UUID, sessionID: UUID, includingUnscoped: (AgentTabSession) -> Bool = { _ in false }
    ) -> AgentSessionLinkSubagentCensus.LiveInput? {
        guard let ids = scopeIDsBySessionID[sessionID], deletionStatus(sessionID) != .deleted else { return nil }
        let candidates = ids.compactMap { scopes[$0] }
        switch resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID, candidates: candidates) {
        case let .unique(writer):
            return censusInput(writer.session, sessionID: sessionID, writer: writer.identity)
        case .unavailable(.unscopedBinding):
            for scope in candidates.compactMap(\.value) {
                for tabID in scope.liveSessionTabIDs(for: sessionID) {
                    guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID,
                          !session.bindingTransitionInProgress, includingUnscoped(session) else { continue }
                    return censusInput(session, sessionID: sessionID, writer: nil)
                }
            }
            return nil
        default:
            return nil
        }
    }

    /// Full snapshots and individual invalidations must agree when a conflicting
    /// claim disappears and a local child becomes the only remaining writer.
    package func censusSessions(
        workspaceID: UUID, includingUnscoped: (AgentTabSession) -> Bool = { _ in false }
    ) -> [AgentSessionLinkSubagentCensus.LiveInput] {
        scopeIDsBySessionID.keys.compactMap {
            censusWriter(workspaceID: workspaceID, sessionID: $0, includingUnscoped: includingUnscoped)
        }
    }

    private func retainedParent(of writer: Writer) -> UUID? {
        guard writer.scope.appDelegate?.retainedCarrierSessionID == writer.identity.sessionID,
              let parent = writer.session.parentSessionID, parent != writer.identity.sessionID else { return nil }
        return parent
    }

    func indexedRetainedChild(workspaceID: UUID, sessionID: UUID) -> Writer? {
        guard let writer = indexedWriter(workspaceID: workspaceID, sessionID: sessionID),
              retainedParent(of: writer) != nil else { return nil }
        return writer
    }

    package func writerRunState(workspaceID: UUID, tabID: UUID, sessionID: UUID) -> WriterRunState? {
        writerRunState(workspaceID: workspaceID, sessionID: sessionID, includingTab: { $0 == tabID })?.status
    }

    private func writerRunState(
        workspaceID: UUID, sessionID: UUID, includingTab: (UUID) -> Bool
    ) -> (tabID: UUID, status: WriterRunState)? {
        guard let writer = indexedWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.session.tabID == writer.binding.tabID, includingTab(writer.session.tabID),
              !writer.scope.isRetiring, !writer.scope.isAwaitingWorkspaceAdoption,
              writer.scope.sessionRemovalDrains[ObjectIdentifier(writer.session)] == nil,
              laneArchiveTargets[sessionID] == nil else { return nil }
        let status = WriterRunState(identity: writer.identity, state: writer.session.runState, parentSessionID: retainedParent(of: writer))
        return (writer.session.tabID, status)
    }

    /// Intersect before resolving any writer. Resolving a session reads observable binding state,
    /// including when its writer turns out to belong to another workspace.
    package func writerRunStatesBySessionID(
        workspaceID: UUID, matching sessionIDs: Set<UUID>, includingTab: (UUID) -> Bool
    ) -> [UUID: (tabID: UUID, status: WriterRunState)] {
        guard !sessionIDs.isEmpty, !scopeIDsBySessionID.isEmpty else { return [:] }
        var result: [UUID: (tabID: UUID, status: WriterRunState)] = [:]
        func collect(_ id: UUID) {
            result[id] = writerRunState(workspaceID: workspaceID, sessionID: id, includingTab: includingTab)
        }
        if sessionIDs.count < scopeIDsBySessionID.count {
            for id in sessionIDs where scopeIDsBySessionID[id] != nil {
                collect(id)
            }
        } else {
            for id in scopeIDsBySessionID.keys where sessionIDs.contains(id) {
                collect(id)
            }
        }
        return result
    }

    /// Retain the executable owner, not merely the weak writer census, through recovery.
    private var drainingHosts: [UUID: AgentSessionHostDrainRuntime] = [:]

    package func retainDrain(_ drain: AgentSessionHostDrainRuntime, for scope: Scope) {
        precondition(drainingHosts[scope.id] == nil)
        drainingHosts[scope.id] = drain
    }

    package func retainedDrain(for scope: Scope) -> AgentSessionHostDrainRuntime? {
        drainingHosts[scope.id]
    }

    package func acknowledgeDrain(for scope: Scope) {
        if drainingHosts[scope.id]?.outcome == .released {
            // The drain publishes released only after its resource-release producer completes.
            // A cancelled observer or failed/manual recovery acknowledgement cannot drop this.
            scopes[scope.id]?.retainedHost = nil
        }
        drainingHosts[scope.id] = nil
    }

    package func retainExecutableHost(_ host: any AgentSessionExecutableHost, for scope: Scope) {
        precondition(scopes[scope.id]?.value === scope)
        precondition(scopes[scope.id]?.retainedHost == nil || scopes[scope.id]?.retainedHost === host)
        scopes[scope.id]?.retainedHost = host
    }

    /// Shutdown/lifetime composition snapshots the same executable owners that ordinary
    /// presentation detachment preserves. This census creates no writer or command authority.
    package var retainedExecutableHosts: [any AgentSessionExecutableHost] {
        scopes.values.compactMap(\.retainedHost)
    }

    package var retainedDrains: [AgentSessionHostDrainRuntime] {
        Array(drainingHosts.values)
    }

    package var retainedSessionRemovalDrains: [AgentSessionHostDrainRuntime] {
        scopes.values.compactMap { $0.retainedHost != nil ? $0.value : nil }
            .flatMap(\.sessionRemovalDrains.values)
    }

    package func liveLaneChildRetirementRecords() -> [AgentSessionLaneChildRetirementRecord] {
        scopes.values.compactMap(\.value).flatMap { $0.liveLaneChildRetirementRecords() }
    }

    private var laneArchiveTargets: [UUID: AgentSessionLaneArchiveTarget] = [:]

    package func hasLaneArchiveClaim(_ target: AgentSessionLaneArchiveTarget) -> Bool {
        laneArchiveTargets[target.sessionID] == target
    }

    package func makeLaneArchiveAdmission(_ targets: Set<AgentSessionLaneArchiveTarget>) -> LaneArchiveAdmission {
        LaneArchiveAdmission(store: self, targets: targets)
    }

    @MainActor
    package final class LaneArchiveAdmission {
        private let store: AgentSessionRuntimeStore
        private let targets: Set<AgentSessionLaneArchiveTarget>
        package private(set) var isHeld = false

        fileprivate init(store: AgentSessionRuntimeStore, targets: Set<AgentSessionLaneArchiveTarget>) {
            self.store = store
            self.targets = targets
        }

        package func acquire() -> Bool {
            guard !isHeld, targets.allSatisfy({ store.laneArchiveTargets[$0.sessionID] == nil }) else { return false }
            for target in targets {
                store.laneArchiveTargets[target.sessionID] = target
                store.invalidateWriterRunState(sessionID: target.sessionID)
            }
            isHeld = true
            return true
        }

        package func release() {
            guard isHeld else { return }
            for target in targets {
                store.laneArchiveTargets.removeValue(forKey: target.sessionID)
                store.invalidateWriterRunState(sessionID: target.sessionID)
            }
            isHeld = false
        }
    }

    package func makeScope() -> Scope {
        scopes = scopes.filter { $0.value.value != nil }
        let scope = Scope(store: self)
        scopes[scope.id] = WeakScope(value: scope)
        configureScope(scope)
        return scope
    }

    /// UI replicas never enter this store. Multiple live claims remain conflicts even when
    /// their metadata agrees; a selected tab/window is not a tie breaker.
    package func resolveWriter(workspaceID: UUID, sessionID: UUID) -> WriterResolution {
        resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID)
    }

    #if DEBUG
        package var test_onWriterResolution: (() -> Void)?
        package var test_onWriterScopeVisit: (() -> Void)?
    #endif

    package func resolveWriter(sessionID: UUID, expectedWorkspaceID: UUID? = nil) -> WriterResolution {
        #if DEBUG
            test_onWriterResolution?()
        #endif
        return resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID, candidates: scopes.values)
    }

    private func resolveWriter(
        sessionID: UUID, expectedWorkspaceID: UUID?, candidates: some Sequence<WeakScope>
    ) -> WriterResolution {
        var match: (Scope, AgentTabSession)?
        for reference in candidates {
            #if DEBUG
                test_onWriterScopeVisit?()
            #endif
            guard let scope = reference.value else { continue }
            for tabID in scope.liveSessionTabIDs(for: sessionID) {
                guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID else { continue }
                guard match == nil else { return .conflicting }
                match = (scope, session)
            }
        }
        guard let (scope, session) = match, let binding = session.persistentSessionBindingIdentity else {
            return .unavailable(.absent)
        }
        guard let boundWorkspaceID = binding.workspaceID else { return .unavailable(.unscopedBinding) }
        if let expectedWorkspaceID, boundWorkspaceID != expectedWorkspaceID { return .conflicting }
        guard !session.bindingTransitionInProgress, let restoration = session.currentRestorationBindingToken else {
            return .unavailable(.bindingTransition)
        }
        guard let incarnationID = scope.incarnations.claim(for: session.tabID)?.incarnationID else { return .unavailable(.absent) }
        return .unique(Writer(
            scope: scope, session: session, binding: binding, restoration: restoration,
            identity: WriterIdentity(scopeID: scope.id, incarnationID: incarnationID, workspaceID: boundWorkspaceID, restoration: restoration)
        ))
    }

    private func hasOtherClaim(sessionID: UUID, scope: Scope, session: AgentTabSession) -> Bool {
        scopes.values.contains { reference in
            guard let owner = reference.value else { return false }
            return owner.liveSessionTabIDs(for: sessionID).contains { tabID in
                owner !== scope || owner.sessions[tabID] !== session
            }
        }
    }

    /// Admission is distinct from the originating writer capability: final IO must keep its
    /// exact writer while retirement refuses a successor, even with no presentation or registry row.
    package func hasRetiringWriter(sessionID: UUID) -> Bool {
        scopes.values.contains { reference in
            guard let scope = reference.value else { return false }
            return scope.isRetiring && !scope.liveSessionTabIDs(for: sessionID).isEmpty
        }
    }

    /// Includes window-free owners and pending operations that keep a scope alive. Neither a
    /// selected window nor writer election may make live files eligible for garbage collection.
    package func attachmentSweepProtection() -> (sessionIDs: Set<UUID>, temporaryPaths: Set<String>) {
        var sessionIDs: Set<UUID> = []
        var paths: Set<String> = []
        for scope in scopes.values.compactMap(\.value) {
            if let pending = scope.appDelegate?.pendingAttachmentSweepProtection() {
                sessionIDs.formUnion(pending.sessionIDs)
                paths.formUnion(pending.temporaryPaths)
            }
            for session in scope.sessions.values {
                if let sessionID = session.activeAgentSessionID { sessionIDs.insert(sessionID) }
                var attachments = session.pendingFileAttachments + session.attachmentsPendingProviderConsumptionCleanup
                attachments += session.pendingInstructions.flatMap(\.followUpAttachments)
                attachments += session.composerState.recoveredQueue.flatMap(\.attachments)
                attachments += session.pendingACPSteeringInstructions.flatMap(\.attachments)
                attachments += session.pendingClaudeSteeringInstructions.flatMap(\.attachments)
                if let scheduled = session.scheduledACPFollowUp {
                    attachments += scheduled.instruction.followUpAttachments
                    attachments += scheduled.queuedInstructions.flatMap(\.instruction.followUpAttachments)
                }
                attachments += session.composerState.dispatchingTurns.flatMap(\.instruction.followUpAttachments)
                switch session.attachmentTurnState {
                case .idle: break
                case let .reserved(_, turnAttachments), let .consumed(_, turnAttachments):
                    attachments.append(contentsOf: turnAttachments)
                }
                paths.formUnion(attachments.compactMap(AgentImageAttachmentAvailabilityResolver.path(for:)))
            }
        }
        return (sessionIDs, paths)
    }

    private func refreshBindingObservation(for session: AgentTabSession) {
        let owners = scopes.values.compactMap(\.value).filter { $0.sessions[session.tabID] === session }
        guard !owners.isEmpty else {
            session.withdrawStartupCatalog()
            session.writerStore = nil
            session.persistentSessionBindingDidChange = nil
            session.permissionProfileDidChange = nil
            session.workspaceAdoptionPending = { false }
            return
        }
        // Read through the actual holders without retaining their session/scope graphs. Multiple
        // claims remain conflicts; none can hide another holder's negative readiness fence.
        let references = owners.map { WeakScope(value: $0) }
        session.workspaceAdoptionPending = {
            references.contains { $0.value?.isAwaitingWorkspaceAdoption == true }
        }
        session.permissionProfileDidChange = { [weak session] in
            guard let session else { return }
            for reference in references {
                reference.value?.appDelegate?.applyPermissionProfileChange(to: session)
            }
        }
        session.writerStore = self
        session.persistentSessionBindingDidChange = { [weak self, weak session] discardedRecovery in
            guard let self, let session else { return }
            for reference in scopes.values {
                guard let scope = reference.value, scope.sessions[session.tabID] === session else { continue }
                if discardedRecovery {
                    scope.drafts.ledger.retireRecovery(tabID: session.tabID)
                }
                scope.updateLiveSessionBindingIndex(tabID: session.tabID)
            }
        }
    }

    /// A lifetime scope, not a window. Only this scope stores its live objects and reverse
    /// binding index. Presentation publishes around replacement, not from this authority.
    @MainActor
    package final class Scope {
        package let id = UUID()
        package let store: AgentSessionRuntimeStore

        /// Composition lookup only. Writer resolution/admission remains with this store; a saved
        /// load returning another scope must reuse its actual host rather than wrap it again.
        package weak var executableHostHandle: (any AgentSessionExecutableHost)?

        /// Typed app-layer capability delegate and service box (`AgentSessionAppScopeServices`).
        package var appDelegate: (any AgentSessionScopeAppDelegate)?

        package func installExecutableHostHandle(_ host: any AgentSessionExecutableHost) {
            precondition(executableHostHandle == nil)
            executableHostHandle = host
        }

        /// Opt in only when canonical host composition is ready to own the activation. Losing
        /// a presenter then leaves this exact scope admitted; no drain/Stop is implied.
        package func retainExecutableHost() {
            guard let executableHostHandle else { preconditionFailure("An executable scope requires its actual host") }
            precondition(!hasReleasedWriterClaims && !isRetiring)
            store.retainExecutableHost(executableHostHandle, for: self)
        }

        package var retainedDrain: AgentSessionHostDrainRuntime? {
            store.retainedDrain(for: self)
        }

        package func retainDrain(_ drain: AgentSessionHostDrainRuntime) {
            store.retainDrain(drain, for: self)
        }

        package func acknowledgeDrain() {
            store.acknowledgeDrain(for: self)
        }

        package func resolveWriter(sessionID: UUID, expectedWorkspaceID: UUID? = nil) -> WriterResolution {
            store.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
        }

        /// Reconstitute an originating receipt from its stored value identity, never from
        /// today's occupant. Binding preparation may drain this claim; admission still uses
        /// Writer.isCurrent and admitCommand. No claim is created by this lookup.
        package func originatingWriter(identity: WriterIdentity, session: AgentTabSession) -> Writer? {
            guard identity.scopeID == id,
                  identity.restoration.bindingIdentity == session.persistentSessionBindingIdentity else { return nil }
            let writer = Writer(
                scope: self, session: session, binding: identity.restoration.bindingIdentity,
                restoration: identity.restoration, identity: identity
            )
            return writer.ownsPersistentClaim ? writer : nil
        }

        /// Resource cleanup must recognize the structural installation holder even when raw
        /// conflicting claims make every writer unavailable. This is not command admission.
        /// Copies of a context do not become holders merely by naming the same receipts.
        package func hasOtherControlResourceHolder(_ context: AgentMCPControlContext, excluding session: AgentTabSession) -> Bool {
            store.scopes.values.contains { reference in
                guard let owner = reference.value else { return false }
                return owner.sessions.values.contains { candidate in
                    guard owner !== self || candidate !== session,
                          let installed = candidate.mcpControlContext,
                          installed.writerIdentity.scopeID == owner.id,
                          installed.writerIdentity.restoration.bindingIdentity.tabID == candidate.tabID,
                          owner.incarnations.claim(for: candidate.tabID)?.incarnationID == installed.writerIdentity.incarnationID
                    else { return false }
                    return installed.registration == context.registration
                        || (context.autoEditOverride != nil && installed.autoEditOverride == context.autoEditOverride)
                }
            }
        }

        /// Read provenance is not command admission. The installed control receipt remains
        /// readable while its exact claim is suspended or another claim makes writes ambiguous.
        /// A real binding install or release/reacquire rotates the claim and invalidates it.
        package func matchesControlReadIdentity(_ identity: WriterIdentity, session: AgentTabSession) -> Bool {
            identity.scopeID == id && !hasReleasedWriterClaims
                && sessions[session.tabID] === session
                && session.persistentSessionBindingIdentity == identity.restoration.bindingIdentity
                && session.persistentSessionBindingIdentity?.workspaceID == identity.workspaceID
                && incarnations.claim(for: session.tabID)?.sessionID == identity.sessionID
                && incarnations.claim(for: session.tabID)?.incarnationID == identity.incarnationID
        }

        package var settlementObservers: [UUID: AsyncStream<Void>.Continuation] = [:]

        package let presentation = AgentSessionPresentationRuntime()
        package var detachedNotificationCleanup: (@Sendable () -> Void)?

        deinit {
            detachedNotificationCleanup?()
            let ids = Array(incarnations.sessionIDs)
            guard !ids.isEmpty else { return }
            DispatchQueue.main.async { [weak store, id] in
                for sessionID in ids {
                    store?.removeScope(id, from: sessionID)
                }
            }
        }

        package lazy var turnTiming = AgentSessionTurnTimingRuntime(presentation: presentation)
        package let messageDelivery = AgentSessionMessageDelivery()
        package lazy var observation = AgentSessionObservationRuntime(scope: self)

        /// Construct the actual observed runtime object; UI defaults and saved hydration are
        /// applied by composition before admitting it into this scope's binding index.
        package func makeSession(tabID: UUID, perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()) -> AgentTabSession {
            let session = AgentTabSession(
                tabID: tabID, perfRecorder: perfRecorder, reconcileContextWindow: store.reconcileContextWindow
            )
            observation.install(on: session)
            return session
        }

        package lazy var submissions = AgentSessionComposerSubmitRuntime(scope: self)
        package lazy var continuation = AgentSessionRunContinuationRuntime(scope: self)
        package lazy var persistence = AgentSessionPersistenceRuntime(scope: self)
        package lazy var drafts = AgentSessionDraftRuntime(scope: self)
        package var saveQueue: AgentSessionSaveQueue {
            persistence.queue
        }

        package func liveLaneChildRetirementRecords() -> [AgentSessionLaneChildRetirementRecord] {
            sessions.values.compactMap { session in
                guard let id = session.activeAgentSessionID else { return nil }
                return .init(
                    sessionID: id,
                    parentSessionID: session.parentSessionID,
                    blocksRetirement: !settlement(for: session).canJoinHostDrain,
                    source: session.hasLoadedPersistedState ? .hydratedSession : .unhydratedSession
                )
            }
        }

        /// Scope-owned producers can still owe acknowledgements after their last session leaves
        /// the runtime map. Do not infer that the host is idle from an empty map alone.
        package var hasPendingHostEffects: Bool {
            !saveQueue.inFlightSessionIDs.isEmpty
                || appDelegate?.hasPendingAttachmentRetention() == true
                || appDelegate?.hasPendingWorktreeTransitions() == true
                || continuation.hasPendingStarts
                || appDelegate?.hasPendingInteractionEffects() == true
                || !sessionRemovalDrains.isEmpty
                || messageDelivery.hasPending()
                || appDelegate?.hasPendingLinkSendOrStopEffects() == true
                || appDelegate?.hasPendingLinkSelfCompactEffects() == true
        }

        /// The host fences readiness synchronously when destructive owner adoption is queued,
        /// and releases it only after that adoption's discard slice (or its own abandoned exit).
        package private(set) var isAwaitingWorkspaceAdoption = false

        package func setWorkspaceAdoptionPending(_ pending: Bool) {
            guard pending != isAwaitingWorkspaceAdoption else { return }
            isAwaitingWorkspaceAdoption = pending
            for id in incarnations.sessionIDs {
                store.invalidateWriterRunState(sessionID: id)
            }
        }

        package private(set) var isRetiring = false
        package private(set) var hasReleasedWriterClaims = false

        /// Called before yielding to teardown. This does not invalidate originating IO tokens.
        package func beginRetirement() {
            guard !isRetiring else { return }
            isRetiring = true
            for id in incarnations.sessionIDs {
                store.invalidateWriterRunState(sessionID: id)
            }
            // No successor can start in this scope. Park only user-queued turns before
            // cancellation or a failed run can strand them behind the drain's start barrier.
            for session in sessions.values {
                session.withdrawDirectSends()
                let drafts = AgentSessionPayloadBuilder.queuedDrafts(session, includingDispatches: false) ?? []
                let changed = drafts != session.composerState.recoveredQueue
                session.composerState.retire(with: drafts)
                if session.runLifecycle.queuedFollowUpReservation?.composerTurnID != nil {
                    session.mcpFollowUpRunPending = false
                }
                session.pendingInstructions.removeAll { $0.queuedTurn != nil }
                if changed { session.isDirty = true }
            }
            presentation.notifyTranscriptReaders()
        }

        /// Legacy prepared-owner compatibility. Its existing callers have not installed the
        /// executable host drain/wakeup contract; do not tighten this policy before cutover.
        @discardableResult
        package func releaseWriterClaimsAfterDrain() -> Bool {
            guard isRetiring, saveQueue.inFlightSessionIDs.isEmpty,
                  appDelegate?.hasPendingAttachmentRetention() != true,
                  appDelegate?.hasPendingWorktreeTransitions() != true,
                  !continuation.hasPendingStarts,
                  appDelegate?.hasPendingLinkSendOrStopEffects() != true,
                  sessions.values.allSatisfy({ settlement(for: $0).legacyDrainCanRelease }) else { return false }
            replaceSessions([:])
            hasReleasedWriterClaims = true
            return true
        }

        /// A never-published candidate rejected before it had a link runtime owns no link
        /// effects. Verify that there is nothing admitted before releasing any of its resources.
        package func releaseUnpublishedWriterClaims() -> Bool {
            guard sessions.isEmpty, appDelegate?.hasInstalledLinkOrExecutionOwner() != true,
                  retainedDrain == nil, appDelegate?.hasPendingInteractionEffects() != true
            else { return false }
            return releaseWriterClaimsAfterDrain()
        }

        /// Host-only full policy, after exact producer/provider/domain joins and final saves.
        /// Legacy prepared teardown continues to call the compatibility entry point above.
        @discardableResult
        package func releaseWriterClaimsAfterHostDrain() -> Bool {
            guard retainedDrain?.hasEffectCapabilities == true,
                  retainedDrain?.hasPendingScopeEffects == false,
                  sessions.isEmpty, appDelegate?.hasPendingInteractionEffects() != true else { return false }
            return releaseWriterClaimsAfterDrain()
        }

        /// A committed carrier removal drains one writer without retiring its siblings.
        @discardableResult
        package func releaseWriterClaim(for session: AgentTabSession, after removal: AgentSessionRemovalReason? = nil) -> Bool {
            if let removal {
                guard sessionRemovalDrains[ObjectIdentifier(session)]?.sessionRemoval == removal else { return false }
                if removal == .deletion {
                    guard let id = session.activeAgentSessionID,
                          store.deletionStatus(id) == .deleted else { return false }
                }
            } else if !isRetiring { return false }
            guard appDelegate?.hasPendingWorktreeTransitions() != true, settlement(for: session).isSettled else { return false }
            var remaining = sessions
            remaining.removeValue(forKey: session.tabID)
            if isRetiring { releasedSessionTabIDs.insert(session.tabID) }
            replaceSessions(remaining, acknowledgingRemoval: removal.map { _ in ObjectIdentifier(session) })
            return true
        }

        package var sessionRemovalDrains: [ObjectIdentifier: AgentSessionHostDrainRuntime] = [:]
        package private(set) var sessions: [UUID: AgentTabSession] = [:]
        private var releasedSessionTabIDs: Set<UUID> = []
        fileprivate var incarnations = AgentSessionIncarnationIndex()

        fileprivate init(store: AgentSessionRuntimeStore) {
            self.store = store
        }

        /// Install or replace one live session in this scope without cloning the entire map externally.
        package func installSession(_ session: AgentTabSession) {
            var next = sessions
            next[session.tabID] = session
            replaceSessions(next, acknowledgingRemoval: nil)
        }

        /// Remove one live session from this scope by tab ID.
        package func removeSession(tabID: UUID) {
            guard sessions[tabID] != nil else { return }
            var next = sessions
            next.removeValue(forKey: tabID)
            replaceSessions(next, acknowledgingRemoval: nil)
        }

        /// Remove all live sessions from this scope.
        package func removeAllSessions() {
            guard !sessions.isEmpty else { return }
            replaceSessions([:], acknowledgingRemoval: nil)
        }

        package func replaceSessions(_ replacement: [UUID: AgentTabSession]) {
            replaceSessions(replacement, acknowledgingRemoval: nil)
        }

        private func replaceSessions(_ replacement: [UUID: AgentTabSession], acknowledgingRemoval: ObjectIdentifier?) {
            guard !hasReleasedWriterClaims || replacement.isEmpty else { return }
            let previous = sessions
            sessions = replacement.filter { !releasedSessionTabIDs.contains($0.key) }
            if !sessionRemovalDrains.isEmpty || !store.laneArchiveTargets.isEmpty {
                // An archive may still fence new admission while the full host drain acknowledges
                // this writer. Retain only participants whose release has not been acknowledged.
                for (tabID, session) in previous where !releasedSessionTabIDs.contains(tabID) && ObjectIdentifier(session) != acknowledgingRemoval {
                    let archiving = session.activeAgentSessionID.map { store.laneArchiveTargets[$0] != nil } == true
                    if archiving || sessionRemovalDrains[ObjectIdentifier(session)] != nil {
                        sessions[tabID] = session
                    }
                }
            }
            var changedTabs: [UUID] = []
            for (tabID, session) in previous where sessions[tabID] !== session {
                if sessions[tabID] == nil { changedTabs.append(tabID) }
                store.refreshBindingObservation(for: session)
                updateLiveSessionBindingIndex(tabID: tabID)
            }
            for (tabID, session) in sessions where previous[tabID] !== session {
                changedTabs.append(tabID)
                store.refreshBindingObservation(for: session)
                updateLiveSessionBindingIndex(tabID: tabID)
            }
            presentation.refreshDetachedState()
            noteSettlementChanged()
            for tabID in changedTabs {
                observation.membershipDidChange(for: tabID)
            }
        }

        fileprivate func holdsSlot(session: AgentTabSession, incarnationID: UUID, binding: AgentPersistentSessionBindingIdentity?) -> Bool {
            !hasReleasedWriterClaims && sessions[session.tabID] === session
                && incarnations.claim(for: session.tabID)?.incarnationID == incarnationID
                && session.persistentSessionBindingIdentity == binding
        }

        package func holds(_ identity: MembershipIdentity, for session: AgentTabSession) -> Bool {
            identity.scopeID == id && holdsSlot(session: session, incarnationID: identity.incarnationID, binding: identity.binding)
        }

        /// A terminal hook can still seal accepted text on a removed object. A delayed flush
        /// requires live membership, and neither operation may follow a new installation.
        func canSealAssistantDelta(_ identity: MembershipIdentity, for session: AgentTabSession) -> Bool {
            if holds(identity, for: session) { return true }
            return identity.scopeID == id && identity.binding == session.persistentSessionBindingIdentity
                && sessions[session.tabID] !== session && session.writerStore == nil
        }

        /// Presentation follows this installed object through an authorized same-object rebind.
        /// This is not command admission and never follows a removed/reinstalled incarnation.
        package func holdsPresentationIncarnation(of writer: WriterIdentity, session: AgentTabSession) -> Bool {
            writer.scopeID == id && sessions[session.tabID] === session
                && incarnations.claim(for: session.tabID)?.incarnationID == writer.incarnationID
        }

        package func membership(of session: AgentTabSession) -> Membership? {
            guard !hasReleasedWriterClaims, sessions[session.tabID] === session,
                  let claim = incarnations.claim(for: session.tabID) else { return nil }
            return Membership(scope: self, session: session, incarnationID: claim.incarnationID, binding: session.persistentSessionBindingIdentity)
        }

        package func bindingRejection(_ sessionID: UUID, on session: AgentTabSession) -> BindingRejection? {
            guard store.laneArchiveTargets[sessionID] == nil else { return .retiring }
            guard !store.hasOtherClaim(sessionID: sessionID, scope: self, session: session) else { return .conflictingWriter }
            if sessions[session.tabID] === session, session.activeAgentSessionID == sessionID {
                return hasReleasedWriterClaims ? .retiring : nil
            }
            return isRetiring || store.hasRetiringWriter(sessionID: sessionID) ? .retiring : nil
        }

        package func permitsBinding(_ sessionID: UUID, on session: AgentTabSession) -> Bool {
            bindingRejection(sessionID, on: session) == nil
        }

        package func hasLaneArchiveClaim(_ target: AgentSessionLaneArchiveTarget) -> Bool {
            store.hasLaneArchiveClaim(target)
        }

        package func resolveWriter(workspaceID: UUID, sessionID: UUID) -> WriterResolution {
            store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID)
        }

        package func liveSessionTabIDs(for sessionID: UUID) -> Set<UUID> {
            incarnations.tabIDs(for: sessionID)
        }

        fileprivate func updateLiveSessionBindingIndex(tabID: UUID) {
            let oldID = incarnations.claim(for: tabID)?.sessionID
            incarnations.remove(tabID: tabID)
            if let previous = oldID {
                if incarnations.tabIDs(for: previous).isEmpty {
                    store.removeScope(id, from: previous)
                } else {
                    store.invalidateWriterRunState(sessionID: previous)
                }
            }
            guard let session = sessions[tabID] else { return }
            incarnations.install(tabID: tabID, sessionID: session.activeAgentSessionID)
            // A removed session may still finish its own stream, but its buffered text must
            // never survive a reinstall, even if this same object is immediately removed again.
            if let owner = session.uiState.assistantDeltaMembership,
               store.scopes[owner.scopeID]?.value?.holds(owner, for: session) != true
            {
                session.clearPendingAssistantDelta()
            }
            if let sessionID = session.activeAgentSessionID {
                store.scopeIDsBySessionID[sessionID, default: []].insert(id)
                store.invalidateWriterRunState(sessionID: sessionID)
            }
            noteSettlementChanged()
        }
    }
}
