import Combine
import Foundation
import Observation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// A value-only view of the exact writer. The observation never acquires a presenter or writer claim.
@MainActor
@Observable
final class AgentRunningSessionTranscript: Identifiable {
    enum PendingInteraction: Equatable {
        case codexHookReview(AgentCodexHookReviewRequest, isStrictModeEnabled: Bool)
        case applyEditsReview(PendingApplyEditsReview)
        case worktreeMergeReview(PendingWorktreeMergeReview)
        case approval(AgentApprovalRequest, allowsRememberedDecision: Bool)
        case permissions(AgentPermissionsRequest)
        case mcpElicitation(AgentMCPElicitationRequest)
        case userInput(AgentRequestUserInputRequest, allowsRememberedDecision: Bool)
        case askUser(AgentAskUserPendingState)
    }

    struct Snapshot: Equatable {
        let archivedRows: [AgentChatItem]
        let workingRows: [AgentChatItem]
        let runState: AgentSessionRunState
        let runningStatusText: String?
        let selectedAgent: AgentProviderKind
        let providerDisplayName: String
        let modelDisplayName: String
        let effortDisplayName: String?
        let turn: AgentSharedTurnTarget
        let isStopping: Bool
        let isMCPControlled: Bool
        let canHandOffToLocalTab: Bool
        var pendingInteraction: PendingInteraction?
    }

    let id = UUID()
    let writerIdentity: AgentSessionRuntimeStore.WriterIdentity
    var sessionID: UUID {
        writerIdentity.sessionID
    }

    let title: String
    let isRetainedSession: Bool
    let isSubagent: Bool
    private(set) var isLoading = false
    private(set) var isDetached = false
    private(set) var snapshot: Snapshot?
    private(set) var interactiveRouteRevision: UInt64 = 0
    @ObservationIgnored private var observation: AnyCancellable?
    @ObservationIgnored private var runtimeObservations: [AgentRuntimeSubscription] = []
    @ObservationIgnored private var deletion: AnyCancellable?
    @ObservationIgnored var onSnapshotUpdated: (@MainActor (Snapshot) -> Void)?
    @ObservationIgnored var onWriterReleased: (@MainActor () -> Void)?

    func noteInteractiveRouteChanged() {
        interactiveRouteRevision &+= 1
    }

    init(writer: AgentSessionRuntimeStore.Writer, title: String) {
        writerIdentity = writer.identity
        self.title = title
        let activation = writer.currentCanonicalHost?.workspaceActivation
        let retained = activation?.retainedCarrierSessionID == writer.identity.sessionID
        isRetainedSession = retained
        isSubagent = retained && activation?.savedCarrierSessionID == nil
        isDetached = writer.hasDetachedCanonicalHost
        update(writer)
        let identity = writer.identity
        deletion = AgentSessionDeletionRegistry.shared.observeDeletion(of: identity.sessionID) { [weak self, weak store = writer.scope.store] in
            guard store?.deletionStatus(identity.sessionID) == .deleted else { return }
            self?.invalidate()
        }
        let trigger = PassthroughSubject<Void, Never>()
        // The projection installs its callbacks after initialization. Resolve them at delivery time.
        observation = trigger
            .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self, weak scope = writer.scope, weak session = writer.session] _ in
                guard let self else { return }
                guard let scope, let session else {
                    invalidate()
                    onWriterReleased?()
                    return
                }
                let resolution = scope.resolveWriter(workspaceID: identity.workspaceID, sessionID: identity.sessionID)
                switch resolution {
                case let .unique(current) where current.identity == identity && current.session === session:
                    update(current)
                case .unavailable(.absent), .unique:
                    invalidate()
                    onWriterReleased?()
                case .conflicting, .unavailable:
                    // A transition or a competing claim may clear. Never expose stale rows while waiting.
                    snapshot = nil
                    isLoading = false
                }
            }
        runtimeObservations = [
            writer.scope.store.observeWriterRunStateChanges { ids in
                guard ids.contains(identity.sessionID) else { return }
                trigger.send(())
            },
            writer.scope.presentation.observeTranscriptChanges(for: writer.session) {
                trigger.send(())
            }
        ]
    }

    @ObservationIgnored private var hasCarrier = true

    func setCarrierAvailable(_ available: Bool, writer: AgentSessionRuntimeStore.Writer?) {
        guard available != hasCarrier else { return }
        hasCarrier = available
        guard available else {
            snapshot = nil
            isLoading = false
            return
        }
        if let writer, writer.identity == writerIdentity, observation != nil {
            update(writer)
        } else {
            onWriterReleased?()
        }
    }

    private func invalidate() {
        observation = nil
        runtimeObservations.removeAll()
        deletion = nil
        isLoading = false
        snapshot = nil
    }

    private func update(_ writer: AgentSessionRuntimeStore.Writer) {
        let detached = writer.hasDetachedCanonicalHost
        if isDetached != detached { isDetached = detached }
        guard hasCarrier, writer.scope.store.deletionStatus(sessionID) == .live,
              !isRetainedSession || writer.isRetainedTranscriptSource,
              let readSnapshot = writer.readPeerTranscriptSnapshot()
        else {
            // Keep observing until the writer actually releases its claim.
            snapshot = nil
            isLoading = false
            return
        }
        if readSnapshot.terminalCommitInProgress {
            if snapshot == nil { isLoading = true }
            return
        }
        let readiness = readSnapshot.restorationReadiness
        guard readSnapshot.hasLoadedPersistedState, !isRetainedSession || readiness.isAuthoritative else {
            snapshot = nil
            if case .failedBeforeConfiguration = readiness.creationState?.phase {
                isLoading = false
            } else {
                isLoading = !readiness.isInterrupted && readiness.terminalFailure == nil
            }
            return
        }
        if isLoading { isLoading = false }
        let updated = Self.makeSnapshot(writer: writer, readSnapshot: readSnapshot)
        if snapshot != updated { snapshot = updated }
        // The preparation gate can open without changing any displayed values.
        onSnapshotUpdated?(updated)
    }

    /// Keep input feedback independent of the throttled transcript rows.
    func publishAnswers(_ pending: AgentAskUserPendingState?) {
        guard let pending, case let .askUser(displayed)? = snapshot?.pendingInteraction,
              displayed.interaction.id == pending.interaction.id, displayed != pending else { return }
        snapshot?.pendingInteraction = .askUser(pending)
    }

    private static func makeSnapshot(
        writer: AgentSessionRuntimeStore.Writer,
        readSnapshot: AgentSessionRuntimeStore.LivePeerTranscriptReadSnapshot
    ) -> Snapshot {
        let host = writer.currentCanonicalHost
        let activation = host?.workspaceActivation
        let availability = activation?.modelAvailability ?? .current
        let modelDisplayName = AgentModelCatalog.displayName(
            for: readSnapshot.selectedModelRaw,
            agentKind: readSnapshot.selectedAgent,
            availability: availability,
            includeEffortSuffix: false
        )
        let effortDisplayName = effortLabel(for: readSnapshot)
        let isRetained = activation?.retainedCarrierSessionID == writer.identity.sessionID
        let canHandOff: Bool = if isRetained {
            host != nil
                && host?.retainedControlRegistration == nil
                && !readSnapshot.isMCPControlled
                && writer.scope.settlement(for: writer.session).canJoinHostDrain
        } else {
            writer.hasDetachedCanonicalHost
        }
        return Snapshot(
            archivedRows: readSnapshot.archivedRows,
            workingRows: readSnapshot.workingRows,
            runState: readSnapshot.runState,
            runningStatusText: readSnapshot.runningStatusText,
            selectedAgent: readSnapshot.selectedAgent,
            providerDisplayName: readSnapshot.selectedAgent.displayName,
            modelDisplayName: modelDisplayName,
            effortDisplayName: effortDisplayName,
            turn: readSnapshot.turnTarget,
            isStopping: readSnapshot.isStopping,
            isMCPControlled: readSnapshot.isMCPControlled || host?.retainedControlRegistration != nil,
            canHandOffToLocalTab: canHandOff,
            pendingInteraction: pendingInteraction(
                from: readSnapshot.pendingInteraction,
                writer: writer,
                interactions: writer.scope.installedInteractions
            )
        )
    }

    private static func effortLabel(for readSnapshot: AgentSessionRuntimeStore.LivePeerTranscriptReadSnapshot) -> String? {
        if readSnapshot.selectedAgent.usesClaudeTooling {
            let raw = readSnapshot.selectedClaudeEffortRaw ?? readSnapshot.selectedReasoningEffortRaw
            if let parsed = ClaudeCodeEffortLevel.parse(raw) {
                return parsed.displayName
            }
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed?.capitalized : nil
        }
        let raw = readSnapshot.selectedReasoningEffortRaw
        if let parsed = CodexReasoningEffort.parse(raw) {
            return parsed.displayName
        }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed?.capitalized : nil
    }

    private static func pendingInteraction(
        from interaction: AgentSessionRuntimeStore.LivePendingInteractionSnapshot?,
        writer: AgentSessionRuntimeStore.Writer,
        interactions: AgentSessionInteractionRuntime?
    ) -> PendingInteraction? {
        guard let interaction else { return nil }
        switch interaction {
        case let .codexHookReview(request):
            let strict = interactions?.isCodexHookApprovalStrictModeEnabled(for: writer.session) ?? true
            return .codexHookReview(request, isStrictModeEnabled: strict)
        case let .applyEditsReview(review):
            return .applyEditsReview(review)
        case let .worktreeMergeReview(mergeReview):
            return .worktreeMergeReview(mergeReview)
        case let .approval(approval):
            let allowsRemembered: Bool = if writer.session.permissionProfile != .mcpSafeDefaults,
                                            let decision = approval.rememberedDecision
            {
                AgentSessionInteractionRuntime.allowsApprovalDecision(
                    decision,
                    request: approval,
                    session: writer.session,
                    rememberExplicitSessionApproval: true
                )
            } else {
                false
            }
            return .approval(approval, allowsRememberedDecision: allowsRemembered)
        case let .permissions(request):
            return .permissions(request)
        case let .mcpElicitation(request):
            return .mcpElicitation(request)
        case let .userInput(request, allowsRememberedDecision):
            return .userInput(request, allowsRememberedDecision: allowsRememberedDecision)
        case let .askUser(pendingAskUser):
            return .askUser(pendingAskUser)
        }
    }
}

extension AgentSessionRuntimeStore.Scope {
    /// A window already presenting this writer can use its ordinary chat view, even mid-run.
    /// Read access to a different runtime requires the exact saved carrier, never just its tab title.
    func runningSessionTranscript(
        workspaceID: UUID, tabID: UUID, sessionID: UUID, title: String?
    ) -> AgentRunningSessionTranscript? {
        guard case let .unique(writer) = resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope !== self,
              let readSnapshot = writer.readPeerTranscriptSnapshot(),
              readSnapshot.tabID == tabID,
              readSnapshot.runState.isActive,
              readSnapshot.hasLoadedPersistedState,
              !readSnapshot.terminalCommitInProgress,
              writer.scope.store.deletionStatus(sessionID) == .live
        else { return nil }
        let displayName = title ?? writer.scope.persistence.composition?.displayName(tabID) ?? "Agent Session"
        return AgentRunningSessionTranscript(writer: writer, title: displayName)
    }
}

extension AgentSessionRuntimeStore.Writer {
    var isRetainedTranscriptSource: Bool {
        !scope.isAwaitingWorkspaceAdoption && scope.sessionRemovalDrains[ObjectIdentifier(session)] == nil
            && currentCanonicalHost?.workspaceActivation?.retainedCarrierSessionID == identity.sessionID
    }
}
