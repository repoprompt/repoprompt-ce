import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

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

        package func currentExecutableHostStorage(for session: AgentTabSession) -> AnyObject? {
            guard disposition(for: session) == .current else { return nil }
            return scope?.executableHostStorage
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
            return current.scope === scope && current.session === session
                && current.identity == identity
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

    /// Narrow app-owned capability hooks consumed by runtime store, settlement, persistence,
    /// save, and observation without pulling app sub-runtimes into `RepoPromptAgentRuntime`.
    @MainActor
    package struct ScopeAppHooks {
        package var retainedCarrierSessionID: () -> UUID? = { nil }
        package var applyPermissionProfileChange: (AgentTabSession) -> Void = { _ in }
        package var installSessionStateObservation: (AgentTabSession) -> Void = { _ in }
        package var adoptReadyApprovalPayload: (AgentTabSession) -> Void = { _ in }
        package var providerSwitchBlocksSave: (AgentTabSession) -> Bool = { _ in false }
        package var pendingAttachmentSweepProtection: () -> (sessionIDs: Set<UUID>, temporaryPaths: Set<String>) = { ([], []) }
        package var hasPendingAttachmentRetention: () -> Bool = { false }
        package var hasPendingAttachmentRetentionForSession: (AgentTabSession) -> Bool = { _ in false }
        package var hasPendingWorktreeTransitions: () -> Bool = { false }
        package var hasPendingInteractionEffects: () -> Bool = { false }
        package var hasPendingInteractionEffectsForSession: (AgentTabSession) -> Bool = { _ in false }
        package var hasPendingLinkSendOrStopEffects: () -> Bool = { false }
        package var hasPendingLinkSelfCompactEffects: () -> Bool = { false }
        package var hasPendingLinkEffectsForSession: (ObjectIdentifier) -> Bool = { _ in false }
        package var hasInstalledLinkOrExecutionOwner: () -> Bool = { false }
        package var providerSwitchTerminalIsSettled: (AgentTabSession) -> Bool = { _ in false }
        package var hasBlockingContextBuilderRun: (ObjectIdentifier) -> Bool = { _ in false }
        package var shouldCheckDetachedFinalSaveFailureOnSettlement: () -> Bool = { false }
        package var onObservedMCPStateChange: (AgentTabSession) -> Void = { _ in }
        package var onSignalMCPInstructionDelivered: (AgentTabSession) async -> Void = { _ in }
        package var drainAttachmentRetention: () async -> Void = {}
        package var drainAttachmentRetentionForSession: (AgentTabSession) async -> Void = { _ in }
        package var drainInteractionEffects: () async -> Void = {}
        package var drainInteractionEffectsForSession: (AgentTabSession) async -> Void = { _ in }
        package var drainLinkSendAndStopEffects: () async -> Void = {}
        package var drainLinkSendEffectsForSession: @MainActor (AgentTabSession) async -> Void = { _ in }
        package var drainLinkStopEffectsForSession: @MainActor (AgentTabSession) async -> Void = { _ in }
        package var drainWorktreeTransitions: () async -> Void = {}

        package init() {}
    }

    private struct WeakScope {
        weak var value: Scope?
        /// Strong ownership is explicit for executable activations only. Legacy presentation
        /// scopes remain weak; retaining an activation neither retires it nor fences commands.
        var retainedHostStorage: AnyObject?
    }

    private var scopes: [UUID: WeakScope] = [:]
    // Only index membership. The installed session remains the sole source of run state.
    private var scopeIDsBySessionID: [UUID: Set<UUID>] = [:]
    var writerChanges = WriterChanges()

    private func removeScope(_ id: UUID, from sessionID: UUID) {
        scopeIDsBySessionID[sessionID]?.remove(id)
        if scopeIDsBySessionID[sessionID]?.isEmpty == true { scopeIDsBySessionID.removeValue(forKey: sessionID) }
        invalidateWriterRunState(sessionID: sessionID)
    }

    /// Retain the executable owner, not merely the weak writer census, through recovery.
    private var drainingHosts: [UUID: AgentSessionHostDrainRuntime] = [:]

    /// A window-owned lane can also carry parent metadata. Only an exact retained
    /// child needs its lineage and saves projected across presentation scopes.
    func indexedRetainedChild(workspaceID: UUID, sessionID: UUID) -> Writer? {
        guard let ids = scopeIDsBySessionID[sessionID],
              case let .unique(writer) = resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID, candidates: ids.compactMap { scopes[$0] }
              ), writer.scope.appHooks.retainedCarrierSessionID() == sessionID,
              let parent = writer.session.parentSessionID, parent != sessionID,
              deletionStatus(sessionID) == .live else { return nil }
        return writer
    }

    package func foreignParent(workspaceID: UUID, tabID: UUID, sessionID: UUID, excluding scopeID: UUID) -> UUID? {
        guard let writer = indexedRetainedChild(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope.id != scopeID, writer.binding.tabID == tabID, writer.session.tabID == tabID,
              !writer.scope.isRetiring, !writer.scope.isAwaitingWorkspaceAdoption,
              writer.scope.sessionRemovalDrains[ObjectIdentifier(writer.session)] == nil,
              laneArchiveTargets[sessionID] == nil else { return nil }
        return writer.session.parentSessionID
    }

    let indexCommits = IndexCommits()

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
            scopes[scope.id]?.retainedHostStorage = nil
        }
        drainingHosts[scope.id] = nil
    }

    package func retainExecutableHostStorage(_ host: AnyObject, for scope: Scope) {
        precondition(scopes[scope.id]?.value === scope)
        precondition(scopes[scope.id]?.retainedHostStorage == nil || scopes[scope.id]?.retainedHostStorage === host)
        scopes[scope.id]?.retainedHostStorage = host
    }

    /// Shutdown/lifetime composition snapshots the same executable owners that ordinary
    /// presentation detachment preserves. This census creates no writer or command authority.
    package var retainedExecutionHostStorage: [AnyObject] {
        scopes.values.compactMap(\.retainedHostStorage)
    }

    package var retainedDrains: [AgentSessionHostDrainRuntime] {
        Array(drainingHosts.values)
    }

    package var retainedSessionRemovalDrains: [AgentSessionHostDrainRuntime] {
        scopes.values.compactMap { $0.retainedHostStorage != nil ? $0.value : nil }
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
            }
            isHeld = true
            return true
        }

        package func release() {
            guard isHeld else { return }
            for target in targets {
                store.laneArchiveTargets.removeValue(forKey: target.sessionID)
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
            let pending = scope.appHooks.pendingAttachmentSweepProtection()
            sessionIDs.formUnion(pending.sessionIDs)
            paths.formUnion(pending.temporaryPaths)
            for session in scope.sessions.values {
                if let sessionID = session.activeAgentSessionID { sessionIDs.insert(sessionID) }
                var attachments = session.pendingFileAttachments + session.attachmentsPendingProviderConsumptionCleanup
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
                reference.value?.appHooks.applyPermissionProfileChange(session)
            }
        }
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
        package weak var executableHostStorage: AnyObject?

        /// Opaque storage box for app-owned sub-runtimes (`AgentSessionAppScopeServices`).
        package var appServicesStorage: AnyObject?

        /// Narrow app-owned capability hooks installed by app composition/lazy app service box.
        package var appHooks = ScopeAppHooks()

        package func installExecutableHostStorage(_ host: AnyObject) {
            precondition(executableHostStorage == nil)
            executableHostStorage = host
        }

        /// Opt in only when canonical host composition is ready to own the activation. Losing
        /// a presenter then leaves this exact scope admitted; no drain/Stop is implied.
        package func retainExecutableHost() {
            guard let executableHostStorage else { preconditionFailure("An executable scope requires its actual host") }
            precondition(!hasReleasedWriterClaims && !isRetiring)
            store.retainExecutableHostStorage(executableHostStorage, for: self)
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
                || appHooks.hasPendingAttachmentRetention()
                || appHooks.hasPendingWorktreeTransitions()
                || continuation.hasPendingStarts
                || appHooks.hasPendingInteractionEffects()
                || !sessionRemovalDrains.isEmpty
                || messageDelivery.hasPending()
                || appHooks.hasPendingLinkSendOrStopEffects()
                || appHooks.hasPendingLinkSelfCompactEffects()
        }

        /// The host fences readiness synchronously when destructive owner adoption is queued,
        /// and releases it only after that adoption's discard slice (or its own abandoned exit).
        package private(set) var isAwaitingWorkspaceAdoption = false

        package func setWorkspaceAdoptionPending(_ pending: Bool) {
            isAwaitingWorkspaceAdoption = pending
        }

        package private(set) var isRetiring = false
        package private(set) var hasReleasedWriterClaims = false

        /// Called before yielding to teardown. This does not invalidate originating IO tokens.
        package func beginRetirement() {
            guard !isRetiring else { return }
            isRetiring = true
            // No successor can start in this scope. Park only user-queued turns before
            // cancellation or a failed run can strand them behind the drain's start barrier.
            for session in sessions.values {
                presentation.transcriptSnapshotChanged(session)
                let drafts = AgentSessionPayloadBuilder.queuedDrafts(session) ?? []
                let changed = drafts != session.composerState.recoveredQueue
                session.composerState.retire(with: drafts)
                if session.runLifecycle.queuedFollowUpReservation?.composerTurnID != nil {
                    session.mcpFollowUpRunPending = false
                }
                session.pendingInstructions.removeAll { $0.queuedTurn != nil }
                if changed { session.isDirty = true }
            }
        }

        /// Legacy prepared-owner compatibility. Its existing callers have not installed the
        /// executable host drain/wakeup contract; do not tighten this policy before cutover.
        @discardableResult
        package func releaseWriterClaimsAfterDrain() -> Bool {
            guard isRetiring, saveQueue.inFlightSessionIDs.isEmpty,
                  !appHooks.hasPendingAttachmentRetention(),
                  !appHooks.hasPendingWorktreeTransitions(),
                  !continuation.hasPendingStarts,
                  !appHooks.hasPendingLinkSendOrStopEffects(),
                  sessions.values.allSatisfy({ settlement(for: $0).legacyDrainCanRelease }) else { return false }
            replaceSessions([:])
            hasReleasedWriterClaims = true
            return true
        }

        /// A never-published candidate rejected before it had a link runtime owns no link
        /// effects. Verify that there is nothing admitted before releasing any of its resources.
        package func releaseUnpublishedWriterClaims() -> Bool {
            guard sessions.isEmpty, !appHooks.hasInstalledLinkOrExecutionOwner(),
                  retainedDrain == nil, !appHooks.hasPendingInteractionEffects()
            else { return false }
            return releaseWriterClaimsAfterDrain()
        }

        /// Host-only full policy, after exact producer/provider/domain joins and final saves.
        /// Legacy prepared teardown continues to call the compatibility entry point above.
        @discardableResult
        package func releaseWriterClaimsAfterHostDrain() -> Bool {
            guard retainedDrain?.hasEffectCapabilities == true,
                  retainedDrain?.hasPendingScopeEffects == false,
                  sessions.isEmpty, !appHooks.hasPendingInteractionEffects() else { return false }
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
            guard !appHooks.hasPendingWorktreeTransitions(), settlement(for: session).isSettled else { return false }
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
            for (tabID, session) in previous where sessions[tabID] !== session {
                store.refreshBindingObservation(for: session)
                updateLiveSessionBindingIndex(tabID: tabID)
            }
            for (tabID, session) in sessions where previous[tabID] !== session {
                store.refreshBindingObservation(for: session)
                updateLiveSessionBindingIndex(tabID: tabID)
            }
            presentation.refreshDetachedState()
            noteSettlementChanged()
        }

        fileprivate func holdsSlot(session: AgentTabSession, incarnationID: UUID, binding: AgentPersistentSessionBindingIdentity?) -> Bool {
            !hasReleasedWriterClaims && sessions[session.tabID] === session
                && incarnations.claim(for: session.tabID)?.incarnationID == incarnationID
                && session.persistentSessionBindingIdentity == binding
        }

        package func holds(_ identity: MembershipIdentity, for session: AgentTabSession) -> Bool {
            identity.scopeID == id && holdsSlot(session: session, incarnationID: identity.incarnationID, binding: identity.binding)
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
            if let previous = incarnations.claim(for: tabID)?.sessionID {
                incarnations.remove(tabID: tabID)
                if incarnations.tabIDs(for: previous).isEmpty {
                    store.removeScope(id, from: previous)
                } else {
                    store.invalidateWriterRunState(sessionID: previous)
                }
            }
            guard let session = sessions[tabID] else {
                incarnations.remove(tabID: tabID)
                return
            }
            incarnations.install(tabID: tabID, sessionID: session.activeAgentSessionID)
            if let sessionID = session.activeAgentSessionID {
                store.scopeIDsBySessionID[sessionID, default: []].insert(id)
                store.invalidateWriterRunState(sessionID: sessionID)
            }
            noteSettlementChanged()
        }
    }
}
