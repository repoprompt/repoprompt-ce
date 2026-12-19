import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// A value-only view of the exact writer. The observation never acquires a presenter or writer claim.
@MainActor
final class AgentRunningSessionTranscript: ObservableObject, Identifiable {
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
    var sessionID: UUID { writerIdentity.sessionID }
    let title: String
    let isRetainedSession: Bool
    let isSubagent: Bool
    @Published private(set) var isLoading = false
    @Published private(set) var isDetached = false
    @Published private(set) var snapshot: Snapshot?
    private var observation: AnyCancellable?
    var onSnapshotUpdated: (@MainActor (Snapshot) -> Void)?
    var onWriterReleased: (@MainActor () -> Void)?

    init(writer: AgentSessionRuntimeStore.Writer, title: String) {
        writerIdentity = writer.identity
        self.title = title
        let activation = writer.currentCanonicalHost?.workspaceActivation
        let retained = activation?.retainedCarrierSessionID == writer.identity.sessionID
        isRetainedSession = retained
        isSubagent = retained && activation?.savedCarrierSessionID == nil
        isDetached = writer.hasDetachedCanonicalHost
        isLoading = !writer.session.hasLoadedPersistedState || writer.session.terminalCommitInProgress
        snapshot = isLoading ? nil : Self.makeSnapshot(writer)
        let identity = writer.identity
        // The projection installs its callbacks after initialization. Resolve them at delivery time.
        observation = writer.scope.presentation.transcriptChanges(for: writer.session)
            .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self, weak scope = writer.scope, weak session = writer.session] _ in
                guard let self else { return }
                guard let scope, let session,
                      case let .unique(current) = scope.resolveWriter(workspaceID: identity.workspaceID, sessionID: identity.sessionID),
                      current.identity == identity, current.session === session,
                      !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: identity.sessionID)
                else {
                    isLoading = false
                    snapshot = nil
                    observation?.cancel()
                    onWriterReleased?()
                    return
                }
                let detached = current.hasDetachedCanonicalHost
                if isDetached != detached { isDetached = detached }
                // The terminal barrier publishes a new invalidation when it releases the committed view.
                guard !session.terminalCommitInProgress else { return }
                guard session.hasLoadedPersistedState else {
                    isLoading = true
                    snapshot = nil
                    return
                }
                if isLoading { isLoading = false }
                let updated = Self.makeSnapshot(current)
                if snapshot != updated { snapshot = updated }
                // The preparation gate can open without changing any displayed values.
                onSnapshotUpdated?(updated)
            }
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
        let hidden = session.quietLedger.hiddenSourceIDs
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
            archivedRows: displayRows(archive.rows, blocks: archive.blocks, anchors: archive.rowAnchorIndex, hidden: hidden),
            workingRows: displayRows(working.workingRows, blocks: working.workingBlocks, anchors: working.rowAnchorIndex, hidden: hidden),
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

    private static func displayRows(
        _ rows: [AgentChatItem], blocks: [AgentTranscriptRenderBlock],
        anchors: [UUID: AgentTranscriptAnchor], hidden: Set<UUID>
    ) -> [AgentChatItem] {
        guard !hidden.isEmpty else { return rows }
        let presentation = AgentTranscriptPresentationSnapshot(visibleBlocks: blocks, visibleRows: rows, rowAnchorIndex: anchors)
        return AgentTranscriptProjectionBuilder.maskForLocalDisplay(
            presentation, archivedBlocks: [], hiddenSourceIDs: hidden
        ).presentation.visibleRows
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
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID)
        else { return nil }
        let displayName = title ?? writer.scope.persistence.composition?.displayName(tabID) ?? "Agent Session"
        return AgentRunningSessionTranscript(writer: writer, title: displayName)
    }
}
