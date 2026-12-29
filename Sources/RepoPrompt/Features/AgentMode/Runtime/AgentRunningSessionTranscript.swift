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
    private let trigger = PassthroughSubject<Void, Never>()
    @ObservationIgnored private var writerObservation: AgentRuntimeSubscription?
    @ObservationIgnored private var transcriptObservation: AgentRuntimeSubscription?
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
        let identity = writer.identity
        deletion = AgentSessionDeletionRegistry.shared.observeDeletion(of: identity.sessionID) { [weak self, weak store = writer.scope.store] in
            guard store?.deletionStatus(identity.sessionID) == .deleted else { return }
            self?.invalidate()
        }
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
        writerObservation = writer.scope.store.observeWriterRunStateChanges { [trigger] ids in
            guard ids.contains(identity.sessionID) else { return }
            trigger.send(())
        }
        observeTranscript(of: writer)
        update(writer)
    }

    private func observeTranscript(of writer: AgentSessionRuntimeStore.Writer) {
        transcriptObservation = writer.scope.presentation.observeTranscriptChanges(for: writer.session) { [trigger] in
            trigger.send(())
        }
    }

    @ObservationIgnored private var hasCarrier = true

    func setCarrierAvailable(_ available: Bool, writer: AgentSessionRuntimeStore.Writer?) {
        guard available != hasCarrier else { return }
        hasCarrier = available
        guard available else {
            transcriptObservation = nil
            snapshot = nil
            isLoading = false
            return
        }
        if let writer, writer.identity == writerIdentity, observation != nil {
            observeTranscript(of: writer)
            update(writer)
        } else {
            onWriterReleased?()
        }
    }

    private func invalidate() {
        observation = nil
        writerObservation = nil
        transcriptObservation = nil
        deletion = nil
        isLoading = false
        snapshot = nil
    }

    /// A route can join this exact display build. Unconfigured, retired and terminal
    /// writers have no display work for the route to wait on.
    func refreshForRoute(_ writer: AgentSessionRuntimeStore.Writer) -> Task<Void, Never>? {
        guard observation != nil, writer.identity == writerIdentity, writer.isCurrent else { return nil }
        return update(writer)
    }

    @discardableResult
    private func update(_ writer: AgentSessionRuntimeStore.Writer) -> Task<Void, Never>? {
        let session = writer.session
        let detached = writer.hasDetachedCanonicalHost
        if isDetached != detached { isDetached = detached }
        guard hasCarrier, writer.scope.store.deletionStatus(sessionID) == .live,
              !isRetainedSession || writer.isRetainedTranscriptSource
        else {
            // Keep observing until the writer actually releases its claim.
            snapshot = nil
            isLoading = false
            return nil
        }
        if session.terminalCommitInProgress {
            if snapshot == nil { isLoading = true }
            return nil
        }
        let readiness = session.qualifiedRestorationReadiness
        guard session.hasLoadedPersistedState, !isRetainedSession || readiness.isAuthoritative else {
            snapshot = nil
            if case .failedBeforeConfiguration = readiness.creationState?.phase {
                isLoading = false
            } else {
                isLoading = !readiness.isInterrupted && readiness.terminalFailure == nil
            }
            return nil
        }
        if writer.scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(
            for: session,
            reason: .liveMutation
        ) {
            if snapshot == nil { isLoading = true }
            return session.derivedTranscriptRefreshTask
        }
        if isLoading { isLoading = false }
        let updated = Self.makeSnapshot(writer)
        if snapshot != updated { snapshot = updated }
        // The preparation gate can open without changing any displayed values.
        onSnapshotUpdated?(updated)
        return nil
    }

    /// Keep input feedback independent of the throttled transcript rows.
    func publishAnswers(_ pending: AgentAskUserPendingState?) {
        guard let pending, case let .askUser(displayed)? = snapshot?.pendingInteraction,
              displayed.interaction.id == pending.interaction.id, displayed != pending else { return }
        snapshot?.pendingInteraction = .askUser(pending)
    }

    private static func makeSnapshot(_ writer: AgentSessionRuntimeStore.Writer) -> Snapshot {
        let session = writer.session
        let working = session.workingTranscriptProjection
        let archive = session.archivedTranscriptSnapshot
        let host = writer.currentCanonicalHost
        let activation = host?.workspaceActivation
        let availability = activation?.modelAvailability ?? .current
        let modelDisplayName = AgentModelCatalog.displayName(
            for: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            availability: availability,
            includeEffortSuffix: false
        )
        let effortDisplayName = effortLabel(for: session)
        let isRetained = activation?.retainedCarrierSessionID == writer.identity.sessionID
        let canHandOff: Bool = if isRetained {
            host != nil
                && host?.retainedControlRegistration == nil
                && session.mcpControlContext == nil
                && writer.scope.settlement(for: session).canJoinHostDrain
        } else {
            writer.hasDetachedCanonicalHost
        }
        let runningStatus = session.runningStatusText?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Snapshot(
            archivedRows: archive.rows,
            workingRows: working.workingRows,
            runState: session.runState,
            runningStatusText: runningStatus?.isEmpty == false ? runningStatus : nil,
            selectedAgent: session.selectedAgent,
            providerDisplayName: session.selectedAgent.displayName,
            modelDisplayName: modelDisplayName,
            effortDisplayName: effortDisplayName,
            turn: AgentSharedTurnTarget(session),
            isStopping: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            isMCPControlled: session.mcpControlContext != nil || host?.retainedControlRegistration != nil,
            canHandOffToLocalTab: canHandOff,
            pendingInteraction: pendingInteraction(for: session, interactions: writer.scope.installedInteractions)
        )
    }

    private static func effortLabel(for session: AgentTabSession) -> String? {
        if session.selectedAgent.usesClaudeTooling {
            let raw = session.selectedClaudeEffortRaw ?? session.selectedReasoningEffortRaw
            if let parsed = ClaudeCodeEffortLevel.parse(raw) {
                return parsed.displayName
            }
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed?.capitalized : nil
        }
        let raw = session.selectedReasoningEffortRaw
        if let parsed = CodexReasoningEffort.parse(raw) {
            return parsed.displayName
        }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed?.capitalized : nil
    }

    private static func pendingInteraction(
        for session: AgentTabSession,
        interactions: AgentSessionInteractionRuntime?
    ) -> PendingInteraction? {
        if let request = session.pendingCodexHookReview {
            let strict = interactions?.isCodexHookApprovalStrictModeEnabled(for: session) ?? true
            return .codexHookReview(request, isStrictModeEnabled: strict)
        }
        if let review = session.pendingApplyEditsReview {
            return .applyEditsReview(review)
        }
        if let mergeReview = session.pendingWorktreeMergeReview {
            return .worktreeMergeReview(mergeReview)
        }
        if let approval = session.pendingApproval {
            let allowsRemembered: Bool = if session.permissionProfile != .mcpSafeDefaults,
                                            let decision = approval.rememberedDecision
            {
                AgentSessionInteractionRuntime.allowsApprovalDecision(
                    decision,
                    request: approval,
                    session: session,
                    rememberExplicitSessionApproval: true
                )
            } else {
                false
            }
            return .approval(approval, allowsRememberedDecision: allowsRemembered)
        }
        if let request = session.pendingPermissionsRequest {
            return .permissions(request)
        }
        if let request = session.pendingMCPElicitationRequest {
            return .mcpElicitation(request)
        }
        if let request = session.pendingUserInputRequest {
            let allowsRemembered = session.codexControllerFeatureState?.computerUseEnabled != true
            return .userInput(request, allowsRememberedDecision: allowsRemembered)
        }
        if let pendingAskUser = session.pendingAskUser {
            return .askUser(pendingAskUser)
        }
        return nil
    }
}

extension AgentSessionRuntimeStore.Scope {
    /// A window already presenting this writer can use its ordinary chat view, even mid-run.
    /// Read access to a different runtime requires the exact saved carrier, never just its tab title.
    func runningSessionTranscript(
        workspaceID: UUID, tabID: UUID, sessionID: UUID, title: String?
    ) -> AgentRunningSessionTranscript? {
        guard case let .unique(writer) = resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope !== self, writer.session.tabID == tabID, writer.session.runState.isActive,
              writer.session.hasLoadedPersistedState, !writer.session.terminalCommitInProgress,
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
