import CryptoKit
import Foundation
import OSLog
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Single decision authority for Agent compose-tab/session identity transitions.
///
/// Callers may own presentation, persistence, provider, or MCP mechanics, but none of
/// those layers may independently retarget a live Agent operation. They consume the
/// immutable identities and typed decisions produced here.
struct AgentProvisionalAdmissionIdentity: Equatable, Hashable {
    let recoveryID: UUID
    let workspaceID: UUID
    let tabID: UUID
    let sessionID: UUID
    let replacementTabID: UUID
}

final class AgentProvisionalAdmissionClaim: Equatable {
    struct EmptyTabRestore: Hashable {
        struct Rename: Hashable {
            let applied: String
            let original: String
        }

        var wasForegroundDraft = false
        var rename: Rename?

        func apply(to tab: inout ComposeTabState) {
            tab.activeAgentSessionID = nil
            tab.isForegroundAgentDraft = wasForegroundDraft
            if let rename, tab.name == rename.applied { tab.name = rename.original }
        }
    }

    enum RecoveryMutation: Hashable {
        case removeTab
        case clearBinding(EmptyTabRestore)

        var isClearBinding: Bool {
            if case .clearBinding = self { return true }
            return false
        }
    }

    enum State: Equatable {
        case provisional
        case recoveringWorkspace
        case workspaceRecovered
        case blockedManual(WorkspacePersistenceFailureCategory)
        case complete
        case accepted
    }

    let identity: AgentProvisionalAdmissionIdentity
    @MainActor
    private(set) var state: State = .provisional

    /// A reused tab survives discard. Retain its exact compensation across retries.
    @MainActor
    private(set) var recoveryMutation: RecoveryMutation = .removeTab

    @MainActor
    func retainExistingTabBinding(wasForegroundDraft: Bool = false) {
        guard state == .provisional else { return }
        recoveryMutation = .clearBinding(.init(wasForegroundDraft: wasForegroundDraft))
    }

    @MainActor
    func retainProvisionalRename(applied: String, original: String) {
        guard state == .provisional, case var .clearBinding(restore) = recoveryMutation else { return }
        restore.rename = .init(applied: applied, original: original)
        recoveryMutation = .clearBinding(restore)
    }

    init(identity: AgentProvisionalAdmissionIdentity) {
        self.identity = identity
    }

    @MainActor
    @discardableResult
    func beginWorkspaceRecovery() -> Bool {
        transition(from: .provisional, to: .recoveringWorkspace)
    }

    @MainActor
    @discardableResult
    func markWorkspaceRecovered() -> Bool {
        transition(from: .recoveringWorkspace, to: .workspaceRecovered)
    }

    @MainActor
    @discardableResult
    func markComplete() -> Bool {
        switch state {
        case .provisional, .recoveringWorkspace, .workspaceRecovered:
            state = .complete
            return true
        case .blockedManual, .complete, .accepted:
            return false
        }
    }

    @MainActor
    @discardableResult
    func markBlockedForManualRecovery(_ category: WorkspacePersistenceFailureCategory) -> Bool {
        switch state {
        case .recoveringWorkspace:
            state = .blockedManual(category)
            return true
        case let .blockedManual(existing) where existing == category:
            return true
        case .blockedManual:
            return false
        case .provisional, .workspaceRecovered, .complete, .accepted:
            return false
        }
    }

    @MainActor
    @discardableResult
    func resumeBlockedWorkspaceRecovery() -> Bool {
        guard case .blockedManual = state else { return false }
        state = .recoveringWorkspace
        return true
    }

    @MainActor
    @discardableResult
    func markAccepted() -> Bool {
        transition(from: .provisional, to: .accepted)
    }

    static func == (lhs: AgentProvisionalAdmissionClaim, rhs: AgentProvisionalAdmissionClaim) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    private func transition(from expected: State, to replacement: State) -> Bool {
        guard state == expected else { return false }
        state = replacement
        return true
    }
}

@MainActor
final class AgentSessionLifecycleAuthority {
    struct Identity: Equatable, Hashable {
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID?
        let persistentBindingGeneration: UUID?
        let bindingTransitionGeneration: UInt64
    }

    /// The exact tab content an independent host wrote to the canonical store for its live carrier
    /// (`context_builder` discovery's prompt and selection commit). The owning window
    /// never saw that write, so its claim still carries the pre-commit payload. Only a projection
    /// showing exactly this content proves the canonical tab is newer rather than damaged.
    struct HostContextCommit: Equatable {
        let id: UUID
        let sessionID: UUID?
        let name: String
        let selection: StoredSelection
        let promptText: String
        let contextOverrides: ContextBuilderOverrides

        init(id: UUID = UUID(), sessionID: UUID?, committedTab tab: ComposeTabState) {
            self.id = id
            self.sessionID = sessionID
            name = tab.name
            selection = tab.selection
            promptText = tab.promptText
            contextOverrides = tab.contextOverrides
        }

        func matches(_ tab: ComposeTabState) -> Bool {
            tab.activeAgentSessionID == sessionID
                && tab.name == name
                && tab.selection == selection
                && tab.promptText == promptText
                && tab.contextOverrides == contextOverrides
        }

        func applying(to tab: ComposeTabState) -> ComposeTabState {
            var next = tab
            next.name = name
            next.selection = selection
            next.promptText = promptText
            next.contextOverrides = contextOverrides
            return next
        }
    }

    struct ProtectionClaim: Equatable {
        let identity: Identity
        let tab: ComposeTabState
        let isLive: Bool
        let isActive: Bool
        let isPinned: Bool
        let hasActiveRun: Bool
        /// A host commit the window has not adopted yet, only for a live independent-host carrier.
        var hostContextCommit: HostContextCommit?

        var isProtected: Bool {
            isLive || isPinned
        }
    }

    struct MutationTarget: Equatable {
        let tabID: UUID
        let identity: Identity?
        let workspaceID: UUID?

        /// An unbound tab has no lifecycle identity yet. Retain the workspace that resolved it.
        init(tabID: UUID, identity: Identity?, unboundWorkspaceID: UUID? = nil) {
            self.tabID = tabID
            self.identity = identity
            workspaceID = identity?.workspaceID ?? unboundWorkspaceID
        }
    }

    enum CallerCategory: String {
        case agentRunStart = "agent_run_start"
        case agentSessionControl = "agent_session_control"
        case domainProjection = "domain_projection"
        case providerLifecycle = "provider_lifecycle"
    }

    enum Intent: String {
        case createOrContinue = "create_or_continue"
        case applyProjection = "apply_projection"
        case setStatus = "set_status"
        case shareThoughts = "share_thoughts"
        case waitForInstruction = "wait_for_instruction"
        case askUser = "ask_user"
        case providerStart = "provider_start"
    }

    enum Phase: String {
        case beforeBinding = "before_binding"
        case bindingPersisted = "binding_persisted"
        case beforeProviderStart = "before_provider_start"
        case afterProviderStart = "after_provider_start"
        case mutationValidation = "mutation_validation"
        case projectionReconciliation = "projection_reconciliation"
    }

    enum Decision: String {
        case admitted
        case protected
        case rejected
        case unchanged
    }

    enum RejectionReason: String, Error {
        case cancelled
        case workspacePersistenceRejected = "workspace_persistence_rejected"
        case workspaceChanged = "workspace_changed"
        case tabMissing = "tab_missing"
        case sessionMissing = "session_missing"
        case sessionIdentityChanged = "session_identity_changed"
        case bindingGenerationChanged = "binding_generation_changed"
        case transitionGenerationChanged = "transition_generation_changed"
    }

    enum AdmissionDecision: Equatable {
        case commit
        case rollback(RejectionReason)
    }

    enum DurableAdmissionDecision: Equatable {
        case commit
        case localRollback(RejectionReason)
        case recoverWorkspace(RejectionReason)
    }

    struct Event: Equatable {
        let caller: CallerCategory
        let intent: Intent
        let phase: Phase
        let decision: Decision
        let identity: Identity?
        let previousSessionID: UUID?
        let currentSessionID: UUID?
        let isPinned: Bool
        let isLive: Bool
        let isActive: Bool
        let isProtected: Bool
        let workspaceSaveResult: String
        let reason: String
    }

    struct ProjectionOutcome: Equatable {
        let workspaces: [WorkspaceModel]
        let protectedWorkspaceIDs: Set<UUID>
        let protectedClaimCount: Int
        /// Newly owed dirty/diagnostic notifications, not all applied repairs.
        let newlyRequiredRepairWorkspaceIDs: Set<UUID>
        /// Host commits this projection carried through; their owners consume them exactly once.
        var adoptedHostContextCommitIDs: Set<UUID> = []
        /// Tabs whose payload now comes from a host commit. A presented tab must refresh its live UI,
        /// or the window's next capture would snapshot the pre-commit prompt and selection again.
        var adoptedHostContextTabs: Set<WorkspaceSelectionIdentity> = []
    }

    enum ProjectionRepairBaseline: Equatable {
        case working(revision: UInt64, digest: String)
        case absent
    }

    private struct ProjectionTabState: Equatable {
        let composeTabs: [ComposeTabState]
        let stashedTabs: [StashedTab]

        init(_ workspace: WorkspaceModel) {
            composeTabs = workspace.composeTabs
            stashedTabs = workspace.stashedTabs
        }
    }

    private enum RepairedProjectionState: Equatable {
        case tabs(ProjectionTabState)
        case restoredWorkspace(WorkspaceModel)
    }

    private struct RepairNotificationState {
        let baseline: ProjectionRepairBaseline
        var lastNotifiedRepair: RepairedProjectionState?
    }

    /// Notification bookkeeping, not save acknowledgment. Local/self-echo no-ops
    /// cannot prove canonical convergence. Retain one target per protected workspace
    /// until its baseline changes or protection expires; failed saves remain dirty.
    private var repairNotificationsByWorkspaceID: [UUID: RepairNotificationState] = [:]

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "RepoPrompt",
        category: "AgentSessionLifecycle"
    )

    #if DEBUG
        private static var eventObserver: ((Event) -> Void)?

        static func setEventObserverForTesting(_ observer: ((Event) -> Void)?) {
            eventObserver = observer
        }
    #endif

    func validateMutationTarget(
        expected: Identity,
        current: ProtectionClaim?
    ) -> Result<MutationTarget, RejectionReason> {
        guard let current else { return .failure(.tabMissing) }
        guard current.identity.tabID == expected.tabID else { return .failure(.tabMissing) }
        guard current.identity.sessionID == expected.sessionID else {
            return .failure(.sessionIdentityChanged)
        }
        guard current.identity.persistentBindingGeneration == expected.persistentBindingGeneration else {
            return .failure(.bindingGenerationChanged)
        }
        guard current.identity.bindingTransitionGeneration == expected.bindingTransitionGeneration else {
            return .failure(.transitionGenerationChanged)
        }
        return .success(MutationTarget(tabID: expected.tabID, identity: expected))
    }

    /// Owns the commit/rollback decision for every create-or-continue admission.
    /// Presentation and persistence layers provide facts but do not independently
    /// decide whether provider-visible identity may be published.
    func decideAdmission(
        persistence: WorkspacePersistenceOutcome,
        targetWorkspaceID: UUID,
        bindingStillCurrent: Bool
    ) -> AdmissionDecision {
        guard persistence.acceptedForLifecycleAdmission else {
            return .rollback(.workspacePersistenceRejected)
        }
        guard persistence.workspaceID == targetWorkspaceID else {
            return .rollback(.workspaceChanged)
        }
        guard bindingStillCurrent else {
            return .rollback(.sessionIdentityChanged)
        }
        return .commit
    }

    func decideDurableAdmission(
        receipt: AgentAdmissionPersistenceReceipt,
        targetWorkspaceID: UUID,
        bindingStillCurrent: Bool,
        isCancelled: Bool
    ) -> DurableAdmissionDecision {
        let hasCanonicalCommit = switch receipt.commitEvidence {
        case .none: false
        case .canonicalWorking, .journaled, .saved: true
        }
        let durabilityRequiresRecovery = hasCanonicalCommit || {
            if case .persisted = receipt.outcome { return true }
            return false
        }()

        if isCancelled {
            return durabilityRequiresRecovery
                ? .recoverWorkspace(.cancelled)
                : .localRollback(.cancelled)
        }
        if let persistedWorkspaceID = receipt.outcome.workspaceID,
           persistedWorkspaceID != targetWorkspaceID
        {
            return durabilityRequiresRecovery
                ? .recoverWorkspace(.workspaceChanged)
                : .localRollback(.workspaceChanged)
        }
        guard bindingStillCurrent else {
            return durabilityRequiresRecovery
                ? .recoverWorkspace(.sessionIdentityChanged)
                : .localRollback(.sessionIdentityChanged)
        }

        switch receipt.commitEvidence {
        case .saved, .journaled:
            // The publisher proved durable placement of this exact carrier.
            return .commit
        case .canonicalWorking:
            return .recoverWorkspace(.workspacePersistenceRejected)
        case .none:
            switch receipt.outcome {
            case .persisted:
                return .recoverWorkspace(.workspacePersistenceRejected)
            case let .notRequired(workspaceID):
                return workspaceID == targetWorkspaceID
                    ? .commit
                    : .localRollback(.workspaceChanged)
            case .rejected:
                return .localRollback(.workspacePersistenceRejected)
            }
        }
    }

    #if DEBUG
        private(set) var test_projectionTabIndexVisits = 0
        private(set) var test_projectionCarrierVisits = 0
    #endif

    func reconcileProjection(
        projectedWorkspaces: [WorkspaceModel],
        currentWorkspaces: [WorkspaceModel],
        claims: [ProtectionClaim],
        repairBaselines: [UUID: ProjectionRepairBaseline] = [:]
    ) -> ProjectionOutcome {
        #if DEBUG
            test_projectionTabIndexVisits = 0
            test_projectionCarrierVisits = 0
        #endif
        let protectedClaims = claims.filter(\.isProtected)
        let currentByID = Dictionary(
            currentWorkspaces.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let protectedIDs = Set(protectedClaims.map(\.identity.workspaceID))
        repairNotificationsByWorkspaceID = repairNotificationsByWorkspaceID.filter {
            protectedIDs.contains($0.key) && currentByID[$0.key]?.isEphemeral == false
        }
        for (workspaceID, baseline) in repairBaselines
            where protectedIDs.contains(workspaceID) && currentByID[workspaceID]?.isEphemeral == false
        {
            // Canonical working revisions advance monotonically; a replay of an
            // older observation must not re-arm an already-notified repair.
            if let previous = repairNotificationsByWorkspaceID[workspaceID]?.baseline,
               case let .working(previousRevision, _) = previous,
               case let .working(revision, _) = baseline,
               revision < previousRevision
            {
                continue
            }
            // Re-arm even on a no-op: absent -> present -> absent is new damage.
            if repairNotificationsByWorkspaceID[workspaceID]?.baseline != baseline {
                repairNotificationsByWorkspaceID[workspaceID] = RepairNotificationState(baseline: baseline)
            }
        }
        guard !protectedClaims.isEmpty else {
            return ProjectionOutcome(
                workspaces: projectedWorkspaces,
                protectedWorkspaceIDs: [],
                protectedClaimCount: 0,
                newlyRequiredRepairWorkspaceIDs: []
            )
        }

        let claimsByWorkspace = Dictionary(grouping: protectedClaims, by: { $0.identity.workspaceID })
        var reconciled = projectedWorkspaces
        var protectedWorkspaceIDs = Set<UUID>()
        var protectedClaimCount = 0
        var newlyRequiredRepairWorkspaceIDs = Set<UUID>()
        var adoptedHostContextCommitIDs = Set<UUID>()
        var adoptedHostContextTabs = Set<WorkspaceSelectionIdentity>()

        for (workspaceID, workspaceClaims) in claimsByWorkspace {
            guard let currentWorkspace = currentByID[workspaceID] else { continue }
            let projectedIndex: Int
            if let existingIndex = reconciled.firstIndex(where: { $0.id == workspaceID }) {
                projectedIndex = existingIndex
            } else {
                reconciled.append(currentWorkspace)
                projectedIndex = reconciled.index(before: reconciled.endIndex)
                protectedWorkspaceIDs.insert(workspaceID)
                protectedClaimCount += workspaceClaims.count
                if requiresRepairNotification(
                    workspaceID: workspaceID,
                    baseline: repairBaselines[workspaceID],
                    repairedState: .restoredWorkspace(currentWorkspace)
                ) {
                    newlyRequiredRepairWorkspaceIDs.insert(workspaceID)
                    recordProjectionProtection(
                        claims: workspaceClaims,
                        previousTabs: [],
                        reason: "workspace_missing_from_projection"
                    )
                }
                continue
            }

            let previous = reconciled[projectedIndex]
            var next = previous
            let protectedTabIDs = Set(workspaceClaims.map(\.identity.tabID))
            next.stashedTabs.removeAll { protectedTabIDs.contains($0.tab.id) }

            // Attempt-local indexes preserve first-match semantics for damaged duplicate IDs.
            // Session carriers follow replacements and insertions in claim order.
            let previousTabsByID = Dictionary(previous.composeTabs.map { tab in
                #if DEBUG
                    test_projectionTabIndexVisits += 1
                #endif
                return (tab.id, tab)
            }, uniquingKeysWith: { first, _ in first })
            let previousStashedTabIDs = Set(previous.stashedTabs.map { stash in
                #if DEBUG
                    test_projectionTabIndexVisits += 1
                #endif
                return stash.tab.id
            })
            let currentIndicesByID = Dictionary(currentWorkspace.composeTabs.enumerated().map { index, tab in
                #if DEBUG
                    test_projectionTabIndexVisits += 1
                #endif
                return (tab.id, index)
            }, uniquingKeysWith: { first, _ in first })
            var nextIndicesByID: [UUID: Int] = [:]
            var sessionCarriers: [UUID: Set<Int>] = [:]
            func indexTabs() {
                nextIndicesByID.removeAll(keepingCapacity: true)
                sessionCarriers.removeAll(keepingCapacity: true)
                for (index, tab) in next.composeTabs.enumerated() {
                    #if DEBUG
                        test_projectionTabIndexVisits += 1
                    #endif
                    if nextIndicesByID[tab.id] == nil { nextIndicesByID[tab.id] = index }
                    if let sessionID = tab.activeAgentSessionID {
                        sessionCarriers[sessionID, default: []].insert(index)
                    }
                }
            }
            indexTabs()
            var preservedTabsByID: [UUID: ComposeTabState] = [:]
            for claim in workspaceClaims {
                let tabID = claim.identity.tabID
                if let sessionID = claim.identity.sessionID {
                    for tabIndex in sessionCarriers[sessionID] ?? [] {
                        #if DEBUG
                            test_projectionCarrierVisits += 1
                        #endif
                        guard next.composeTabs[tabIndex].id != tabID else { continue }
                        next.composeTabs[tabIndex].activeAgentSessionID = nil
                        sessionCarriers[sessionID]?.remove(tabIndex)
                    }
                }
                if let index = nextIndicesByID[tabID] {
                    if let previousSessionID = next.composeTabs[index].activeAgentSessionID {
                        sessionCarriers[previousSessionID]?.remove(index)
                    }
                    var preserved = claim.tab
                    // A canonical rename from a default placeholder title on the same live carrier
                    // (e.g. independent-host `set_status`) must project through rather than being
                    // reverted to the stale default name.
                    if preserved.hasDefaultName,
                       !next.composeTabs[index].hasDefaultName,
                       next.composeTabs[index].activeAgentSessionID == claim.identity.sessionID
                    {
                        preserved.name = next.composeTabs[index].name
                        preserved.lastModified = max(preserved.lastModified, next.composeTabs[index].lastModified)
                    }
                    // An independent host's own commit for this live carrier is newer than the
                    // window's payload, not damage. Carry exactly that content through once;
                    // any other canonical difference still yields to the window's claim.
                    if let commit = claim.hostContextCommit,
                       commit.sessionID == claim.identity.sessionID,
                       commit.matches(next.composeTabs[index])
                    {
                        preserved = commit.applying(to: preserved)
                        preserved.lastModified = max(preserved.lastModified, next.composeTabs[index].lastModified)
                        adoptedHostContextCommitIDs.insert(commit.id)
                        adoptedHostContextTabs.insert(WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID))
                    }
                    preservedTabsByID[tabID] = preserved
                    next.composeTabs[index] = preserved
                    if let sessionID = preserved.activeAgentSessionID {
                        sessionCarriers[sessionID, default: []].insert(index)
                    }
                    if preserved.id != tabID { indexTabs() }
                } else if let localIndex = currentIndicesByID[tabID] {
                    next.composeTabs.insert(claim.tab, at: min(localIndex, next.composeTabs.count))
                    // Structural repair shifts positions; ordinary overlays never rebuild.
                    indexTabs()
                } else {
                    let index = next.composeTabs.count
                    next.composeTabs.append(claim.tab)
                    if nextIndicesByID[claim.tab.id] == nil { nextIndicesByID[claim.tab.id] = index }
                    if let sessionID = claim.tab.activeAgentSessionID {
                        sessionCarriers[sessionID, default: []].insert(index)
                    }
                }
            }

            guard next != previous else { continue }
            reconciled[projectedIndex] = next
            protectedWorkspaceIDs.insert(workspaceID)
            let changedClaims = workspaceClaims.filter { claim in
                let previousTab = previousTabsByID[claim.identity.tabID]
                let expectedTab = preservedTabsByID[claim.identity.tabID] ?? claim.tab
                return previousTab != expectedTab
                    || previousStashedTabIDs.contains(claim.identity.tabID)
            }
            protectedClaimCount += changedClaims.count
            if requiresRepairNotification(
                workspaceID: workspaceID,
                baseline: repairBaselines[workspaceID],
                repairedState: .tabs(ProjectionTabState(next))
            ) {
                newlyRequiredRepairWorkspaceIDs.insert(workspaceID)
                recordProjectionProtection(
                    claims: changedClaims,
                    previousTabs: previous.composeTabs,
                    reason: "stale_projection_reconciled"
                )
            }
        }

        return ProjectionOutcome(
            workspaces: reconciled,
            protectedWorkspaceIDs: protectedWorkspaceIDs,
            protectedClaimCount: protectedClaimCount,
            newlyRequiredRepairWorkspaceIDs: newlyRequiredRepairWorkspaceIDs,
            adoptedHostContextCommitIDs: adoptedHostContextCommitIDs,
            adoptedHostContextTabs: adoptedHostContextTabs
        )
    }

    private func requiresRepairNotification(
        workspaceID: UUID,
        baseline: ProjectionRepairBaseline?,
        repairedState: RepairedProjectionState
    ) -> Bool {
        // Legacy disk/hybrid projections without canonical evidence keep their
        // existing behavior and cannot overwrite revisioned notification state.
        guard let baseline else { return true }
        guard var notification = repairNotificationsByWorkspaceID[workspaceID],
              notification.baseline == baseline
        else { return false }
        guard notification.lastNotifiedRepair != repairedState else { return false }
        notification.lastNotifiedRepair = repairedState
        repairNotificationsByWorkspaceID[workspaceID] = notification
        return true
    }

    func record(_ event: Event) {
        let identity = event.identity
        let line = [
            "caller=\(event.caller.rawValue)",
            "intent=\(event.intent.rawValue)",
            "phase=\(event.phase.rawValue)",
            "decision=\(event.decision.rawValue)",
            "workspace=\(Self.hashedID(identity?.workspaceID))",
            "tab=\(Self.hashedID(identity?.tabID))",
            "session=\(Self.hashedID(identity?.sessionID))",
            "previousSession=\(Self.hashedID(event.previousSessionID))",
            "currentSession=\(Self.hashedID(event.currentSessionID))",
            "binding=\(Self.hashedID(identity?.persistentBindingGeneration))",
            "transition=\(identity.map { String($0.bindingTransitionGeneration) } ?? "nil")",
            "pinned=\(event.isPinned)",
            "live=\(event.isLive)",
            "active=\(event.isActive)",
            "protected=\(event.isProtected)",
            "workspaceSave=\(Self.sanitizedCategory(event.workspaceSaveResult))",
            "reason=\(Self.sanitizedCategory(event.reason))"
        ].joined(separator: " ")
        Self.logger.notice("\(line, privacy: .public)")
        #if DEBUG
            Self.eventObserver?(event)
        #endif
    }

    private func recordProjectionProtection(
        claims: [ProtectionClaim],
        previousTabs: [ComposeTabState],
        reason: String
    ) {
        // One event per affected identity, capped to keep a damaged projection bounded.
        for claim in claims.prefix(8) {
            let previousSessionID = previousTabs
                .first(where: { $0.id == claim.identity.tabID })?
                .activeAgentSessionID
            record(Event(
                caller: .domainProjection,
                intent: .applyProjection,
                phase: .projectionReconciliation,
                decision: .protected,
                identity: claim.identity,
                previousSessionID: previousSessionID,
                currentSessionID: claim.identity.sessionID,
                isPinned: claim.isPinned,
                isLive: claim.isLive,
                isActive: claim.isActive,
                isProtected: true,
                workspaceSaveResult: "pending_recovery",
                reason: reason
            ))
        }
    }

    private static func hashedID(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        let digest = SHA256.hash(data: Data(id.uuidString.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitizedCategory(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let scalars = raw.unicodeScalars.prefix(64).map { allowed.contains($0) ? Character(String($0)) : "_" }
        return String(scalars)
    }
}
