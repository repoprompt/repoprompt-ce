import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// The local composer and a shared reader must identify the same run before Stop is admitted.
package struct AgentRunCancelTarget: Equatable {
    package let tabID: UUID
    package let expectedRunID: UUID?
    package let expectedActiveAgentSessionID: UUID?
    package let expectedRunAttemptID: UUID?
    package let expectedPendingUserInputReceipt: CodexServerRequestReceipt?
    package var expectedPendingComposerAttemptID: UUID?
    package var expectedPendingComposerSession: ObjectIdentifier?

    package init(
        tabID: UUID,
        expectedRunID: UUID?,
        expectedActiveAgentSessionID: UUID?,
        expectedRunAttemptID: UUID?,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt? = nil,
        expectedPendingComposerAttemptID: UUID? = nil,
        expectedPendingComposerSession: ObjectIdentifier? = nil
    ) {
        self.tabID = tabID
        self.expectedRunID = expectedRunID
        self.expectedActiveAgentSessionID = expectedActiveAgentSessionID
        self.expectedRunAttemptID = expectedRunAttemptID
        self.expectedPendingUserInputReceipt = expectedPendingUserInputReceipt
        self.expectedPendingComposerAttemptID = expectedPendingComposerAttemptID
        self.expectedPendingComposerSession = expectedPendingComposerSession
    }
}

/// Captured with the displayed transcript, before a button schedules any asynchronous work.
package struct AgentSharedTurnTarget: Equatable {
    package let cancellation: AgentRunCancelTarget
    package let fence: AgentRunStartStopFence
    package let provider: AgentProviderKind
    package let model: String
    package let state: AgentSessionRunState

    package init(
        cancellation: AgentRunCancelTarget,
        fence: AgentRunStartStopFence,
        provider: AgentProviderKind,
        model: String,
        state: AgentSessionRunState
    ) {
        self.cancellation = cancellation
        self.fence = fence
        self.provider = provider
        self.model = model
        self.state = state
    }
}

package extension AgentSessionRuntimeStore {
    /// Immutable canonical live-transcript snapshot for read-only clients (Remote, history, attachments).
    /// Includes raw source-item mutations while the derived canonical transcript refresh is pending.
    struct LiveTranscriptState: Equatable {
        package let ownerIdentity: ObjectIdentifier
        package let tabID: UUID
        package let sessionID: UUID?
        package let workspaceID: UUID?
        package let transcript: AgentTranscript
        package let workingItems: [AgentChatItem]
        package let mutationRevision: UInt64
        package let sourceItemsRevision: Int
        package let ephemeralToolResultPayloads: [UUID: String]
        package let hasLoadedPersistedState: Bool
        package let selectedAgent: AgentProviderKind
        package let selectedModelRaw: String
        package let selectedReasoningEffortRaw: String?
        package let selectedClaudeEffortRaw: String?

        package init(
            ownerIdentity: ObjectIdentifier,
            tabID: UUID,
            sessionID: UUID?,
            workspaceID: UUID?,
            transcript: AgentTranscript,
            workingItems: [AgentChatItem],
            mutationRevision: UInt64,
            sourceItemsRevision: Int,
            ephemeralToolResultPayloads: [UUID: String],
            hasLoadedPersistedState: Bool,
            selectedAgent: AgentProviderKind,
            selectedModelRaw: String,
            selectedReasoningEffortRaw: String?,
            selectedClaudeEffortRaw: String?
        ) {
            self.ownerIdentity = ownerIdentity
            self.tabID = tabID
            self.sessionID = sessionID
            self.workspaceID = workspaceID
            self.transcript = transcript
            self.workingItems = workingItems
            self.mutationRevision = mutationRevision
            self.sourceItemsRevision = sourceItemsRevision
            self.ephemeralToolResultPayloads = ephemeralToolResultPayloads
            self.hasLoadedPersistedState = hasLoadedPersistedState
            self.selectedAgent = selectedAgent
            self.selectedModelRaw = selectedModelRaw
            self.selectedReasoningEffortRaw = selectedReasoningEffortRaw
            self.selectedClaudeEffortRaw = selectedClaudeEffortRaw
        }
    }

    /// Immutable pending interaction snapshot projected out of a live writer.
    enum LivePendingInteractionSnapshot: Equatable {
        case codexHookReview(AgentCodexHookReviewRequest)
        case applyEditsReview(PendingApplyEditsReview)
        case worktreeMergeReview(PendingWorktreeMergeReview)
        case approval(AgentApprovalRequest)
        case permissions(AgentPermissionsRequest)
        case mcpElicitation(AgentMCPElicitationRequest)
        case userInput(AgentRequestUserInputRequest, allowsRememberedDecision: Bool)
        case askUser(AgentAskUserPendingState)
    }

    /// Immutable peer-window transcript snapshot read from a live `Writer`.
    struct LivePeerTranscriptReadSnapshot: Equatable {
        package let identity: WriterIdentity
        package let tabID: UUID
        package let archivedRows: [AgentChatItem]
        package let workingRows: [AgentChatItem]
        package let runState: AgentSessionRunState
        package let runningStatusText: String?
        package let selectedAgent: AgentProviderKind
        package let selectedModelRaw: String
        package let selectedReasoningEffortRaw: String?
        package let selectedClaudeEffortRaw: String?
        package let turnTarget: AgentSharedTurnTarget
        package let isStopping: Bool
        package let isMCPControlled: Bool
        package let hasLoadedPersistedState: Bool
        package let terminalCommitInProgress: Bool
        package let restorationReadiness: AgentSessionRestorationReadiness
        package let pendingInteraction: LivePendingInteractionSnapshot?
    }

    /// Immutable bounded summary & transcript-tail snapshot for secondary browsers (Command Center, Remote history).
    struct LiveConversationTailSnapshot: Equatable {
        package let tabID: UUID
        package let sessionID: UUID?
        package let workspaceID: UUID?
        package let transcript: AgentTranscript
        package let workingItems: [AgentChatItem]
        package let selectedAgent: AgentProviderKind
        package let selectedModelRaw: String
        package let runState: AgentSessionRunState
        package let lastActivityAt: Date
        package let activeAgentRunStartedAt: Date?
        package let canonicalVisibleRowCount: Int
        package let hasPendingInteraction: Bool
        package let terminalCommitInProgress: Bool
        package let permitsBoundOperationAndSave: Bool
        package let restorationBindingToken: AgentSessionRestorationBindingToken?
    }

    static func captureCancelTarget(
        tabID: UUID,
        session: AgentTabSession,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt? = nil
    ) -> AgentRunCancelTarget {
        let canWithdraw = session.composerStartCancellation?.canWithdraw(on: session) == true
        return AgentRunCancelTarget(
            tabID: tabID,
            expectedRunID: session.runID,
            expectedActiveAgentSessionID: session.activeAgentSessionID,
            expectedRunAttemptID: session.activeRunAttemptID,
            expectedPendingUserInputReceipt: expectedPendingUserInputReceipt,
            expectedPendingComposerAttemptID: canWithdraw ? session.composerStartCancellation?.attemptID : nil,
            expectedPendingComposerSession: canWithdraw ? ObjectIdentifier(session) : nil
        )
    }

    static func captureSharedTurnTarget(for session: AgentTabSession) -> AgentSharedTurnTarget {
        AgentSharedTurnTarget(
            cancellation: captureCancelTarget(
                tabID: session.tabID,
                session: session,
                expectedPendingUserInputReceipt: session.pendingUserInputRequest?.receipt
            ),
            fence: AgentRunStartStopFence(session: session),
            provider: session.selectedAgent,
            model: session.selectedModelRaw,
            state: session.runState
        )
    }

    static func permitsSubmission(_ target: AgentSharedTurnTarget, to session: AgentTabSession) -> Bool {
        // The new claim may install its own pending start. Its identity is checked by submissions.
        target.fence.permitsStart(of: session)
            && target.fence == AgentRunStartStopFence(session: session)
            && target.provider == session.selectedAgent
            && target.model == session.selectedModelRaw
            && target.cancellation.expectedRunID == session.runID
            && target.cancellation.expectedRunAttemptID == session.activeRunAttemptID
            && target.cancellation.expectedActiveAgentSessionID == session.activeAgentSessionID
            && target.cancellation.expectedPendingUserInputReceipt == session.pendingUserInputRequest?.receipt
            && target.state == session.runState
            && !session.terminalCommitInProgress
    }

    /// Reads canonical live transcript state, including raw source-item mutations while
    /// canonical transcript refresh is pending.
    static func readLiveTranscriptState(for session: AgentTabSession) -> LiveTranscriptState {
        let combinedRevision = session.remoteTranscriptMutationRevision
            &+ UInt64(bitPattern: Int64(session.sourceItemsRevision))
        let resolvedTranscript: AgentTranscript = if session.derivedTranscriptSyncState?.sourceItemsRevision == session.sourceItemsRevision
            || session.items.isEmpty
        {
            session.transcript
        } else {
            AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: session.transcript,
                workingItems: session.items,
                terminalState: session.runState,
                nextSequenceIndex: session.nextSequenceIndex,
                protection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(
                    for: session,
                    transcript: session.transcript
                )
            )
        }
        return LiveTranscriptState(
            ownerIdentity: ObjectIdentifier(session),
            tabID: session.tabID,
            sessionID: session.activeAgentSessionID,
            workspaceID: session.persistentSessionBindingIdentity?.workspaceID,
            transcript: resolvedTranscript,
            workingItems: session.items,
            mutationRevision: combinedRevision,
            sourceItemsRevision: session.sourceItemsRevision,
            ephemeralToolResultPayloads: session.ephemeralToolResultPayloadByItemID,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            selectedClaudeEffortRaw: session.selectedClaudeEffortRaw
        )
    }

    static func readConversationTailSnapshot(for session: AgentTabSession) -> LiveConversationTailSnapshot {
        LiveConversationTailSnapshot(
            tabID: session.tabID,
            sessionID: session.activeAgentSessionID,
            workspaceID: session.persistentSessionBindingIdentity?.workspaceID,
            transcript: session.transcript,
            workingItems: session.items,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            runState: session.runState,
            lastActivityAt: session.lastActivityAt,
            activeAgentRunStartedAt: session.activeAgentRunStartedAt,
            canonicalVisibleRowCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            hasPendingInteraction: session.hasPendingQuestionUI
                || session.pendingApproval != nil
                || session.pendingPermissionsRequest != nil
                || session.pendingApplyEditsReview != nil
                || session.pendingWorktreeMergeReview != nil
                || session.pendingCodexHookReview != nil,
            terminalCommitInProgress: session.terminalCommitInProgress,
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave,
            restorationBindingToken: session.currentRestorationBindingToken
        )
    }

    static func readPendingInteractionSnapshot(for session: AgentTabSession) -> LivePendingInteractionSnapshot? {
        if let request = session.pendingCodexHookReview {
            return .codexHookReview(request)
        }
        if let review = session.pendingApplyEditsReview {
            return .applyEditsReview(review)
        }
        if let mergeReview = session.pendingWorktreeMergeReview {
            return .worktreeMergeReview(mergeReview)
        }
        if let approval = session.pendingApproval {
            return .approval(approval)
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

package extension AgentSessionRuntimeStore.Writer {
    /// Reads canonical live transcript state only if this writer is still the current unique owner.
    func readLiveTranscriptState() -> AgentSessionRuntimeStore.LiveTranscriptState? {
        guard isCurrent else { return nil }
        return AgentSessionRuntimeStore.readLiveTranscriptState(for: session)
    }

    /// Reads an immutable peer-window transcript snapshot only if this writer is still current.
    func readPeerTranscriptSnapshot() -> AgentSessionRuntimeStore.LivePeerTranscriptReadSnapshot? {
        guard isCurrent else { return nil }
        let runningStatus = session.runningStatusText?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentSessionRuntimeStore.LivePeerTranscriptReadSnapshot(
            identity: identity,
            tabID: session.tabID,
            archivedRows: session.archivedTranscriptSnapshot.rows,
            workingRows: session.workingTranscriptProjection.workingRows,
            runState: session.runState,
            runningStatusText: runningStatus?.isEmpty == false ? runningStatus : nil,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            selectedClaudeEffortRaw: session.selectedClaudeEffortRaw,
            turnTarget: AgentSessionRuntimeStore.captureSharedTurnTarget(for: session),
            isStopping: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            isMCPControlled: session.mcpControlContext != nil,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            terminalCommitInProgress: session.terminalCommitInProgress,
            restorationReadiness: session.qualifiedRestorationReadiness,
            pendingInteraction: AgentSessionRuntimeStore.readPendingInteractionSnapshot(for: session)
        )
    }

    /// Reads an immutable conversation tail summary only if this writer is still current.
    func readConversationTailSnapshot() -> AgentSessionRuntimeStore.LiveConversationTailSnapshot? {
        guard isCurrent else { return nil }
        return AgentSessionRuntimeStore.readConversationTailSnapshot(for: session)
    }

    /// Captures the exact turn target only if this writer is still current.
    func readSharedTurnTarget() -> AgentSharedTurnTarget? {
        guard isCurrent else { return nil }
        return AgentSessionRuntimeStore.captureSharedTurnTarget(for: session)
    }

    /// Reads the current ask-user draft for an exact interaction/question pair without exposing
    /// mutable session state to peer presentation clients.
    func readAskUserDraft(interactionID: UUID, questionID: String) -> AgentAskUserDraft? {
        guard isCurrent,
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              pending.interaction.questions.contains(where: { $0.id == questionID })
        else { return nil }
        return pending.draftsByQuestionID[questionID] ?? AgentAskUserDraft()
    }

    /// Reads the current ask-user pending state snapshot only if this writer is still current.
    func readPendingAskUser() -> AgentAskUserPendingState? {
        guard isCurrent else { return nil }
        return session.pendingAskUser
    }
}
