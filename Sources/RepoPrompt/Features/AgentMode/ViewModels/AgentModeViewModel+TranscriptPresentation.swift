import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    private nonisolated static func transcriptPresentationMetadata(
        from visibleRows: [AgentChatItem],
        workingBlocks: [AgentTranscriptRenderBlock],
        transcript: AgentTranscript,
        runState: AgentSessionRunState
    ) -> AgentTranscriptPresentationMetadata {
        let (activeContextBuilderCallID, activeContextBuilderResultID) = activeContextBuilderItems(in: visibleRows)
        let mostRecentEditID = visibleRows.last(where: { item in
            guard item.kind == .toolResult,
                  let toolName = normalizedToolCardName(item.toolName)
            else {
                return false
            }
            return toolName == "apply_edits" || toolName == "apply_patch"
        })?.id
        var recentAssistantItemIDs = Set(
            visibleRows
                .filter { $0.kind == .assistant || $0.kind == .assistantInline }
                .suffix(2)
                .map(\.id)
        )
        if runState.isActive,
           let previousTurn = transcript.turns.dropLast().last
        {
            let previousTurnConclusionAssistantID = previousTurn.conclusionActivityID
                ?? previousTurn.allActivities.reversed().first(where: { activity in
                    activity.itemKind == .assistant || activity.itemKind == .assistantInline
                })?.id
            if let previousTurnConclusionAssistantID {
                recentAssistantItemIDs.insert(previousTurnConclusionAssistantID)
            }
        }
        let latestUserMessageID = visibleRows.last(where: { $0.kind == .user })?.id
        let dynamicSummaryLockTargetTurnID: UUID? = {
            guard runState.isActive,
                  let latestTurn = transcript.turns.last else { return nil }
            let hasToolActivity = latestTurn.allActivities.contains {
                $0.itemKind == .toolCall || $0.itemKind == .toolResult
            }
            let hasDynamicSummaryBlock = workingBlocks.contains {
                $0.turnID == latestTurn.id && ($0.kind == .activityCluster || $0.kind == .groupedHistory)
            }
            guard hasToolActivity || hasDynamicSummaryBlock else { return nil }
            return latestTurn.id
        }()
        return .init(
            latestUserMessageID: latestUserMessageID,
            latestTurnID: transcript.turns.last?.id,
            dynamicSummaryLockTargetTurnID: dynamicSummaryLockTargetTurnID,
            recentAssistantItemIDs: recentAssistantItemIDs,
            activeContextBuilderCallItemID: activeContextBuilderCallID,
            activeContextBuilderResultItemID: activeContextBuilderResultID,
            mostRecentEditItemID: mostRecentEditID
        )
    }

    private func transcriptPresentationSnapshot(
        from session: TabSession,
        revision: Int
    ) -> AgentTranscriptPresentationSnapshot {
        let visibleProjection = session.transcriptProjection
        let workingProjection = session.workingTranscriptProjection
        let archivedHistoryState = session.archivedTranscriptSnapshot.historyState
        let nextVisibleBlocks = visibleProjection.archivedBlocks.isEmpty
            ? visibleProjection.workingBlocks
            : visibleProjection.archivedBlocks + visibleProjection.workingBlocks
        let nextVisibleRows = visibleProjection.archivedRows.isEmpty
            ? visibleProjection.workingRows
            : visibleProjection.archivedRows + visibleProjection.workingRows
        let isCapped = archivedHistoryState.hasArchivedHistory && !session.isCompressedHistoryRevealed
        return .init(
            tabID: session.tabID,
            revision: revision,
            visibleBlocks: nextVisibleBlocks,
            workingBlocks: workingProjection.workingBlocks,
            visibleRows: nextVisibleRows,
            workingRows: workingProjection.workingRows,
            rowAnchorIndex: visibleProjection.rowAnchorIndex,
            anchorBlockIndex: visibleProjection.anchorBlockIndex,
            archivedHistoryState: archivedHistoryState,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: session.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: isCapped,
            bindingsHydrated: session.authoritativeHydratedBindingTransitionGeneration != nil,
            hydratedPersistentBinding: session.authoritativeHydratedBinding,
            hydratedBindingTransitionGeneration: session.authoritativeHydratedBindingTransitionGeneration,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            metadata: Self.transcriptPresentationMetadata(
                from: nextVisibleRows,
                workingBlocks: workingProjection.workingBlocks,
                transcript: session.transcript,
                runState: session.runState
            ),
            rawToolResultPayloadRenderRevisionByItemID: session.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    func loadingTranscriptPresentationSnapshot(tabID: UUID?, revision: Int) -> AgentTranscriptPresentationSnapshot {
        AgentTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: revision,
            bindingsHydrated: false
        )
    }

    func publishLoadingTranscriptPresentation(tabID: UUID?) {
        let currentSnapshot = activeTranscriptPresentation
        let isDuplicateLoadingSnapshot = currentSnapshot.tabID == tabID
            && !currentSnapshot.bindingsHydrated
            && currentSnapshot.visibleBlocks.isEmpty
            && currentSnapshot.workingBlocks.isEmpty
            && currentSnapshot.visibleRows.isEmpty
            && currentSnapshot.workingRows.isEmpty
            && currentSnapshot.archivedHistoryState == .empty
        // A loading frame is no scope's committed projection (§4.1).
        let hadContentScope = activeTranscriptPresentationScope != nil
        activeTranscriptPresentationScope = nil
        guard !isDuplicateLoadingSnapshot else {
            if hadContentScope, !isActiveUISyncSuppressed {
                syncTranscriptUIState()
            }
            return
        }

        activeTranscriptPresentation = loadingTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: currentSnapshot.revision &+ 1
        )
    }

    private var allowsHeadlessActiveTranscriptBindingPublication: Bool {
        #if DEBUG
            if test_currentTabIDOverride != nil {
                return false
            }
        #endif
        return promptManager == nil
    }

    /// Presentation eligibility is separate from runtime transcript materialization. A sidebar
    /// that has moved to another saved conversation must not display this writer's old rows.
    /// The loaded-state exception is reserved for cancelled local source-drift projection (§4.3).
    func canPresentDerivedTranscript(
        for session: TabSession,
        requiringLoadedPersistedState: Bool = true
    ) -> Bool {
        guard runtimeSessionStore.observation.canSynchronizeDerivedTranscript(
            for: session, requiringLoadedPersistedState: requiringLoadedPersistedState
        ) else { return false }
        if let binding = session.persistentSessionBindingIdentity,
           let workspaceManager,
           workspaceManager.activeAgentSessionID(forTabID: session.tabID) != binding.sessionID
        { return false }
        return true
    }

    /// Shared ownership predicate for work that may build or publish active transcript bindings.
    ///
    /// A session is active-owned when it is the current tab for this view model/window.
    /// Headless/test harness contexts without a prompt manager may also keep publishing the
    /// already-owned transcript presentation, preserving the existing publication fallback.
    func canBuildOrPublishActiveTranscriptBindings(for session: TabSession) -> Bool {
        guard canPresentDerivedTranscript(for: session) else { return false }
        if currentTabID == session.tabID {
            return true
        }
        guard allowsHeadlessActiveTranscriptBindingPublication else {
            return false
        }
        return activeTranscriptPresentation.tabID == nil
            || activeTranscriptPresentation.tabID == session.tabID
    }

    @discardableResult
    func publishTranscriptPresentation(from session: TabSession, forceRevision: Bool = false) -> Bool {
        let currentSnapshot = activeTranscriptPresentation
        let candidateSnapshot = transcriptPresentationSnapshot(
            from: session,
            revision: currentSnapshot.revision
        )
        let contentChanged = !candidateSnapshot.contentEqualsExcludingPerformance(currentSnapshot)
        #if DEBUG || EDIT_FLOW_PERF
            let performanceChanged = candidateSnapshot.performanceSnapshot != currentSnapshot.performanceSnapshot
        #else
            let performanceChanged = false
        #endif
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                let candidateRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(candidateSnapshot.visibleRows)
                let currentRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(currentSnapshot.visibleRows)
                let candidateRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(candidateSnapshot.visibleRows)
                let currentRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(currentSnapshot.visibleRows)
                let candidateBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(candidateSnapshot.visibleBlocks)
                let currentBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(currentSnapshot.visibleBlocks)
                let candidateBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(candidateSnapshot.visibleBlocks)
                let currentBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(currentSnapshot.visibleBlocks)
                let candidateSemanticDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    candidateRowSemanticDigest,
                    candidateBlockSemanticDigest,
                    "archived=\(String(describing: candidateSnapshot.archivedHistoryState))",
                    "revealed=\(candidateSnapshot.isCompressedHistoryRevealed)",
                    "capped=\(candidateSnapshot.isWindowCappedWhileActive)",
                    "hydrated=\(candidateSnapshot.bindingsHydrated)",
                    "metadata=\(String(describing: candidateSnapshot.metadata))"
                ])
                let currentSemanticDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    currentRowSemanticDigest,
                    currentBlockSemanticDigest,
                    "archived=\(String(describing: currentSnapshot.archivedHistoryState))",
                    "revealed=\(currentSnapshot.isCompressedHistoryRevealed)",
                    "capped=\(currentSnapshot.isWindowCappedWhileActive)",
                    "hydrated=\(currentSnapshot.bindingsHydrated)",
                    "metadata=\(String(describing: currentSnapshot.metadata))"
                ])
                let candidateIdentityDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    candidateRowIdentityDigest,
                    candidateBlockIdentityDigest,
                    candidateSemanticDigest
                ])
                let currentIdentityDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    currentRowIdentityDigest,
                    currentBlockIdentityDigest,
                    currentSemanticDigest
                ])
                AgentTranscriptDebugInstrumentation.emitPresentationPublish(.init(
                    visibleRowCount: candidateSnapshot.visibleRows.count,
                    workingRowCount: candidateSnapshot.workingRows.count,
                    visibleBlockCount: candidateSnapshot.visibleBlocks.count,
                    workingBlockCount: candidateSnapshot.workingBlocks.count,
                    contentChanged: contentChanged,
                    performanceChanged: performanceChanged,
                    forceRevision: forceRevision,
                    willAssignSnapshot: contentChanged || performanceChanged || forceRevision,
                    willIncrementRevision: contentChanged || forceRevision,
                    semanticDigest: candidateSemanticDigest,
                    previousSemanticDigest: currentSemanticDigest,
                    identityDigest: candidateIdentityDigest,
                    previousIdentityDigest: currentIdentityDigest,
                    rowSemanticDigest: candidateRowSemanticDigest,
                    previousRowSemanticDigest: currentRowSemanticDigest,
                    rowIdentityDigest: candidateRowIdentityDigest,
                    previousRowIdentityDigest: currentRowIdentityDigest,
                    blockSemanticDigest: candidateBlockSemanticDigest,
                    previousBlockSemanticDigest: currentBlockSemanticDigest,
                    blockIdentityDigest: candidateBlockIdentityDigest,
                    previousBlockIdentityDigest: currentBlockIdentityDigest,
                    semanticNoOpPublishOpportunity: !contentChanged && (performanceChanged || forceRevision),
                    rowIdentityDrift: candidateRowSemanticDigest == currentRowSemanticDigest && candidateRowIdentityDigest != currentRowIdentityDigest,
                    blockIdentityDrift: candidateBlockSemanticDigest == currentBlockSemanticDigest && candidateBlockIdentityDigest != currentBlockIdentityDigest
                ))
            }
        #endif
        guard contentChanged || performanceChanged || forceRevision else {
            return false
        }
        #if DEBUG || EDIT_FLOW_PERF
            if contentChanged {
                session.transcriptPerformanceSnapshot.projectionPublishCount += 1
            }
        #endif
        let nextRevision = (contentChanged || forceRevision)
            ? currentSnapshot.revision &+ 1
            : currentSnapshot.revision
        activeTranscriptPresentationScope = sessions[session.tabID] === session ? transcriptPresentationScope(for: session) : nil
        activeTranscriptPresentation = AgentTranscriptPresentationSnapshot(
            tabID: candidateSnapshot.tabID,
            revision: nextRevision,
            visibleBlocks: candidateSnapshot.visibleBlocks,
            workingBlocks: candidateSnapshot.workingBlocks,
            visibleRows: candidateSnapshot.visibleRows,
            workingRows: candidateSnapshot.workingRows,
            rowAnchorIndex: candidateSnapshot.rowAnchorIndex,
            anchorBlockIndex: candidateSnapshot.anchorBlockIndex,
            archivedHistoryState: candidateSnapshot.archivedHistoryState,
            isCompressedHistoryRevealed: candidateSnapshot.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: candidateSnapshot.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: candidateSnapshot.isWindowCappedWhileActive,
            bindingsHydrated: candidateSnapshot.bindingsHydrated,
            hydratedPersistentBinding: candidateSnapshot.hydratedPersistentBinding,
            hydratedBindingTransitionGeneration: candidateSnapshot.hydratedBindingTransitionGeneration,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            metadata: candidateSnapshot.metadata,
            rawToolResultPayloadRenderRevisionByItemID: candidateSnapshot.rawToolResultPayloadRenderRevisionByItemID
        )
        if !isActiveUISyncSuppressed {
            let isSameTabActiveStreamFlush = session.runState.isActive
                && session.tabID == currentSnapshot.tabID
                && !forceRevision
            let now = ProcessInfo.processInfo.systemUptime
            if !isSameTabActiveStreamFlush || (now - lastStreamingRuntimeMetricsSyncUptime) >= 0.25 {
                syncRuntimeMetricsUIState()
            }
            syncRunInteractionUIState()
        }
        return contentChanged
    }

    #if DEBUG
        @discardableResult
        func test_publishTranscriptPresentation(tabID: UUID, forceRevision: Bool = false) -> Bool {
            guard let session = sessions[tabID] else { return false }
            return publishTranscriptPresentation(from: session, forceRevision: forceRevision)
        }

        func test_publishLoadingTranscriptPresentation(tabID: UUID?) {
            publishLoadingTranscriptPresentation(tabID: tabID)
        }
    #endif

    func setActiveTranscriptBindingsHydrated(_ value: Bool) {
        if !value {
            if let tabID = activeTranscriptPresentation.tabID {
                sessions[tabID]?.clearCurrentBindingHydration()
            }
            publishLoadingTranscriptPresentation(tabID: activeTranscriptPresentation.tabID)
            return
        }
        let snapshot = activeTranscriptPresentation
        guard let tabID = snapshot.tabID,
              let session = sessions[tabID],
              session.hasLoadedPersistedState,
              !session.bindingTransitionInProgress
        else {
            return
        }
        session.markCurrentBindingHydrated()
        let hydratedBinding = session.authoritativeHydratedBinding
        let hydratedTransitionGeneration = session.authoritativeHydratedBindingTransitionGeneration
        guard !snapshot.bindingsHydrated
            || snapshot.hydratedPersistentBinding != hydratedBinding
            || snapshot.hydratedBindingTransitionGeneration != hydratedTransitionGeneration
        else {
            return
        }
        activeTranscriptPresentation = .init(
            tabID: snapshot.tabID,
            revision: snapshot.revision,
            visibleBlocks: snapshot.visibleBlocks,
            workingBlocks: snapshot.workingBlocks,
            visibleRows: snapshot.visibleRows,
            workingRows: snapshot.workingRows,
            rowAnchorIndex: snapshot.rowAnchorIndex,
            anchorBlockIndex: snapshot.anchorBlockIndex,
            archivedHistoryState: snapshot.archivedHistoryState,
            isCompressedHistoryRevealed: snapshot.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: snapshot.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: snapshot.isWindowCappedWhileActive,
            bindingsHydrated: value,
            hydratedPersistentBinding: hydratedBinding,
            hydratedBindingTransitionGeneration: hydratedTransitionGeneration,
            performanceSnapshot: snapshot.performanceSnapshot,
            metadata: snapshot.metadata,
            rawToolResultPayloadRenderRevisionByItemID: snapshot.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    func setCompressedHistoryVisibility(tabID: UUID, isRevealed: Bool) {
        guard let session = session(for: tabID, createIfNeeded: false) else { return }
        guard session.isCompressedHistoryRevealed != isRevealed else { return }
        session.isCompressedHistoryRevealed = isRevealed
        session.transcriptProjection = AgentSessionTranscriptRuntime.materializedProjection(for: session)
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return }
        _ = publishTranscriptPresentation(from: session)
    }

    func setTranscriptWindowExpanded(tabID: UUID, isExpanded: Bool) {
        guard let session = session(for: tabID, createIfNeeded: false) else { return }
        guard session.isTranscriptWindowExpanded != isExpanded else { return }
        session.isTranscriptWindowExpanded = isExpanded
        session.transcriptProjection = AgentSessionTranscriptRuntime.materializedProjection(for: session)
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return }
        _ = publishTranscriptPresentation(from: session)
    }

    private func makeActiveTranscriptFollowBindingState(
        from session: TabSession
    ) -> ActiveTranscriptFollowBindingState {
        ActiveTranscriptFollowBindingState(
            tabID: session.tabID,
            viewportState: session.transcriptViewportState,
            armingState: session.transcriptAutoFollowArmingState
        )
    }

    private func syncActiveTranscriptFollowBindings(from session: TabSession) {
        let nextState = makeActiveTranscriptFollowBindingState(from: session)
        guard activeTranscriptFollowBindingState != nextState else { return }
        activeTranscriptFollowBindingState = nextState
    }

    func republishTranscriptPresentationForRunStateChangeIfNeeded(_ session: TabSession) {
        // Run facts are pane status even before the transcript is publishable (§4.4 row 3).
        if session.tabID == currentTabID, sessions[session.tabID] === session {
            syncTranscriptUIState()
        }
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return }
        if currentTabID == session.tabID {
            updateBindingsFromSession(session)
        } else {
            catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
            _ = publishTranscriptPresentation(from: session)
        }
    }

    private func permissionControlsExternallyManagedReason(for session: TabSession) -> String? {
        providerBindingService.externallyManagedPermissionReason(
            isSubagent: usesSubagentPermissionPolicy(session),
            isMCPControlled: session.mcpControlContext != nil,
            permissionProfile: session.permissionProfile
        )
    }

    @discardableResult
    func updatePermissionBindingState(from session: TabSession, syncUI: Bool = true) -> Bool {
        let externallyManagedReason = permissionControlsExternallyManagedReason(for: session)
        let usesSubagentPolicy = usesSubagentPermissionPolicy(session)
        let nextState = ActivePermissionChromeState(
            permissionProfile: session.permissionProfile,
            isSubagent: usesSubagentPolicy,
            externallyManagedReason: externallyManagedReason
        )
        var didChange = false
        if activePermissionChromeState != nextState {
            activePermissionChromeState = nextState
            didChange = true
        }

        let nextControlsBinding = providerBindingService.controlsBinding(
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            claudeEffortLevel: session.selectedAgent.usesClaudeTooling
                ? claudeCoordinator.currentClaudeEffortLevel(for: session) : nil,
            permissionProfile: session.permissionProfile,
            isSubagent: usesSubagentPolicy,
            externallyManagedReason: externallyManagedReason
        )
        if activeProviderControlsBinding != nextControlsBinding {
            activeProviderControlsBinding = nextControlsBinding
            didChange = true
        }
        if didChange, syncUI {
            syncComposerUIState(tabID: session.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        return didChange
    }

    func applySessionToBindings(_ session: TabSession) {
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else {
            if session.tabID == currentTabID, !publishRetainedLocalProjection(session) {
                publishLoadingTranscriptPresentation(tabID: session.tabID)
            }
            return
        }
        session.markCurrentBindingHydrated()
        runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            isRestoringState = true
            defer { isRestoringState = false }

            // Native Codex owns its item-scoped buffer and does not use the background delay.
            if session.selectedAgent != .codexExec, !session.pendingAssistantDelta.isEmpty {
                streamRuntime.flushPendingAssistantDelta(session)
            }
            catchUpDerivedTranscriptForActiveBindingIfNeeded(
                for: session,
                reason: .liveMutation,
                validateProjectionIntegrity: true
            )
            publishTranscriptPresentation(from: session, forceRevision: false)

            let nextLiveBashExecutionByItemID = session.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
            }
            if runState != session.runState {
                runState = session.runState
            }
            if waitingPrompt != session.uiWaitingPrompt {
                waitingPrompt = session.uiWaitingPrompt
            }
            if runningStatusText != session.runningStatusText {
                runningStatusText = session.runningStatusText
            }
            if activeAgentRunStartedAt != session.activeAgentRunStartedAt {
                activeAgentRunStartedAt = session.activeAgentRunStartedAt
            }
            if pendingAskUser != session.uiPendingAskUser {
                pendingAskUser = session.uiPendingAskUser
            }
            if pendingApproval != session.uiPendingApproval {
                pendingApproval = session.uiPendingApproval
            }
            if pendingPermissionsRequest != session.uiPendingPermissionsRequest {
                pendingPermissionsRequest = session.uiPendingPermissionsRequest
            }
            if pendingMCPElicitationRequest != session.uiPendingMCPElicitationRequest {
                pendingMCPElicitationRequest = session.uiPendingMCPElicitationRequest
            }
            if pendingApplyEditsReview != session.uiPendingApplyEditsReview {
                pendingApplyEditsReview = session.uiPendingApplyEditsReview
            }
            if pendingWorktreeMergeReview != session.uiPendingWorktreeMergeReview {
                pendingWorktreeMergeReview = session.uiPendingWorktreeMergeReview
            }
            if autoEditEnabled != session.autoEditEnabled {
                autoEditEnabled = session.autoEditEnabled
            }
            updatePermissionBindingState(from: session, syncUI: false)
            if contextUsage != session.codexContextUsage {
                contextUsage = session.codexContextUsage
            }
            if contextUsageSnapshot != session.contextUsageSnapshot {
                contextUsageSnapshot = session.contextUsageSnapshot
            }
            syncActiveTranscriptFollowBindings(from: session)
            if pendingFileAttachments != session.pendingFileAttachments {
                pendingFileAttachments = session.pendingFileAttachments
            }
            if pendingTaggedFileAttachments != session.pendingTaggedFileAttachments {
                pendingTaggedFileAttachments = session.pendingTaggedFileAttachments
            }
            if selectedAgent != session.selectedAgent {
                selectedAgent = session.selectedAgent
            }
            if selectedModelRaw != session.selectedModelRaw {
                selectedModelRaw = session.selectedModelRaw
            }
            if selectedReasoningEffortRaw != session.selectedReasoningEffortRaw {
                selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
            }
            if selectedWorkflow != session.selectedWorkflow {
                selectedWorkflow = session.selectedWorkflow
            }
            if autoEditPermissionGuidance != nil {
                autoEditPermissionGuidance = nil
            }
        }

        refreshAutoEditPermissionGuidanceForActiveSession(syncUI: false)
        updateDynamicModelPolling()
        syncAllActiveUIState(tabID: session.tabID)
    }

    func clearBindings() {
        runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            activeSessionLoadInProgressTabID = nil
            isRestoringState = true
            defer { isRestoringState = false }

            activeTranscriptPresentationScope = nil
            activeTranscriptPresentation = .init(
                revision: activeTranscriptPresentation.revision &+ 1
            )
            activeTranscriptFollowBindingState = .init()
            activeBashLiveExecutionByItemID = [:]
            runState = .idle
            waitingPrompt = nil
            runningStatusText = nil
            activeAgentRunStartedAt = nil
            pendingAskUser = nil
            pendingApproval = nil
            pendingPermissionsRequest = nil
            pendingMCPElicitationRequest = nil
            pendingApplyEditsReview = nil
            pendingWorktreeMergeReview = nil
            autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
            activePermissionChromeState = .userConfigured
            activeProviderControlsBinding = nil
            autoEditPermissionGuidance = nil
            contextUsage = nil
            contextUsageSnapshot = nil
            pendingFileAttachments = []
            pendingTaggedFileAttachments = []
            selectedWorkflow = nil
        }
        updateDynamicModelPolling()
        syncAllActiveUIState()
    }

    #if DEBUG
        private func recordAgentPerfSessionSnapshot(_ session: TabSession, source: String) {
            guard perfRecorder.isEnabled else { return }
            let projectionCacheRowCount = session.turnProjectionCaches.values.reduce(0) { partial, cache in
                partial + cache.workingRows.count + cache.archivedRows.count
            }
            let projectionCacheBlockCount = session.turnProjectionCaches.values.reduce(0) { partial, cache in
                partial + cache.workingBlocks.count + cache.archivedBlocks.count
            }
            let ephemeralPayloadBytes = session.ephemeralToolResultPayloadByItemID.values.reduce(0) { partial, payload in
                partial + payload.utf8.count
            }
            let bashLiveOutputBytes = session.bashLiveExecutionByKey.values.reduce(0) { partial, state in
                partial + (state.output?.utf8.count ?? 0)
            }
            let pendingCommandOutputBytes = session.pendingCommandRunningByKey.values.reduce(0) { partial, update in
                partial + (update.appendedOutput?.utf8.count ?? 0)
            }
            let codexReasoningBytes = session.codexReasoningSegmentsByKey.values.reduce(0) { partial, segment in
                partial + segment.summaryMarkdown.utf8.count + segment.bodyMarkdown.utf8.count
            }
            let claudeReasoningStatusBytes = session.claudeReasoningStatusBuffer.utf8.count
            let pendingClaudeReasoningStatusBytes = session.claudeReasoningStatusPendingText?.utf8.count ?? 0
            let pendingAssistantDeltaBytes = session.pendingAssistantDelta.utf8.count
            let reasoningBytes = codexReasoningBytes
                + claudeReasoningStatusBytes
                + pendingClaudeReasoningStatusBytes
                + pendingAssistantDeltaBytes
            let pendingInstructionBytes = session.pendingInstructions.reduce(0) { partial, instruction in
                partial + instruction.providerText.utf8.count
            }
            let ownership = session.activeRunOwnership
            let liveness = session.activeRunLiveness
            let nowUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            let ageMilliseconds: (UInt64?) -> AgentPerfSnapshotValue = { timestamp in
                guard let timestamp, timestamp <= nowUptimeNanoseconds else { return .null }
                return .double(Double(nowUptimeNanoseconds - timestamp) / 1_000_000)
            }

            var snapshotFields: [String: AgentPerfSnapshotValue] = [:]
            snapshotFields["source"] = AgentPerfSnapshotValue(source)
            snapshotFields["agent"] = AgentPerfSnapshotValue(session.selectedAgent.rawValue)
            snapshotFields["runState"] = AgentPerfSnapshotValue(String(describing: session.runState))
            snapshotFields["runAttemptID"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.attemptID))
            snapshotFields["runBindingTabID"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.binding.tabID))
            snapshotFields["runBindingPersistentSessionID"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.binding.persistentSessionID))
            snapshotFields["runBindingGeneration"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.binding.generation))
            snapshotFields["runLifecycleStage"] = AgentPerfSnapshotValue(liveness?.stage.rawValue ?? "nil")
            snapshotFields["runRetryIntent"] = AgentPerfSnapshotValue(liveness?.retryIntent.rawValue ?? "nil")
            snapshotFields["runProgressSequence"] = AgentPerfSnapshotValue(liveness?.lastAcceptedSequence ?? 0)
            snapshotFields["runLastSignalAgeMS"] = ageMilliseconds(liveness?.lastSignalUptimeNanoseconds)
            snapshotFields["runLastRealProgressAgeMS"] = ageMilliseconds(liveness?.lastRealProgressUptimeNanoseconds)
            snapshotFields["runLastHeartbeatAgeMS"] = ageMilliseconds(liveness?.lastHeartbeatUptimeNanoseconds)
            snapshotFields["items"] = AgentPerfSnapshotValue(session.items.count)
            snapshotFields["turns"] = AgentPerfSnapshotValue(session.transcript.turns.count)
            snapshotFields["baseWorkingRows"] = AgentPerfSnapshotValue(session.baseTranscriptProjection.workingRows.count)
            snapshotFields["baseArchivedRows"] = AgentPerfSnapshotValue(session.baseTranscriptProjection.archivedRows.count)
            snapshotFields["fullWorkingRows"] = AgentPerfSnapshotValue(session.fullTranscriptProjection.workingRows.count)
            snapshotFields["fullArchivedRows"] = AgentPerfSnapshotValue(session.fullTranscriptProjection.archivedRows.count)
            snapshotFields["workingRows"] = AgentPerfSnapshotValue(session.workingTranscriptProjection.workingRows.count)
            snapshotFields["visibleRows"] = AgentPerfSnapshotValue(session.transcriptProjection.workingRows.count + session.transcriptProjection.archivedRows.count)
            snapshotFields["turnProjectionCaches"] = AgentPerfSnapshotValue(session.turnProjectionCaches.count)
            snapshotFields["projectionCacheRows"] = AgentPerfSnapshotValue(projectionCacheRowCount)
            snapshotFields["projectionCacheBlocks"] = AgentPerfSnapshotValue(projectionCacheBlockCount)
            snapshotFields["ephemeralPayloads"] = AgentPerfSnapshotValue(session.ephemeralToolResultPayloadByItemID.count)
            snapshotFields["ephemeralPayloadBytes"] = AgentPerfSnapshotValue(ephemeralPayloadBytes)
            snapshotFields["bashLiveExecutions"] = AgentPerfSnapshotValue(session.bashLiveExecutionByKey.count)
            snapshotFields["bashLiveOutputBytes"] = AgentPerfSnapshotValue(bashLiveOutputBytes)
            snapshotFields["pendingCommandRunning"] = AgentPerfSnapshotValue(session.pendingCommandRunningByKey.count)
            snapshotFields["pendingCommandOutputBytes"] = AgentPerfSnapshotValue(pendingCommandOutputBytes)
            snapshotFields["reasoningSegments"] = AgentPerfSnapshotValue(session.codexReasoningSegmentsByKey.count)
            snapshotFields["reasoningBytes"] = AgentPerfSnapshotValue(reasoningBytes)
            snapshotFields["runtimeFooters"] = AgentPerfSnapshotValue(session.agentMessageRuntimeFootersByItemID.count)
            snapshotFields["pendingInstructions"] = AgentPerfSnapshotValue(session.pendingInstructions.count)
            snapshotFields["pendingInstructionBytes"] = AgentPerfSnapshotValue(pendingInstructionBytes)
            snapshotFields["providerTokenUsageTurns"] = AgentPerfSnapshotValue(session.providerTokenUsageByTurn.count)
            snapshotFields["dirty"] = AgentPerfSnapshotValue(session.isDirty)
            perfRecorder.recordSessionSnapshot(tabID: session.tabID, fields: snapshotFields)
        }

        /// Diagnostic-only helper: record an `AgentModePerfDiagnostics` session snapshot for
        /// every live `TabSession`, or for the subset of tabs in `tabIDs` when provided.
        ///
        /// Used by the hidden `agent_perf_metrics` diagnostics op so scripted multi-window
        /// validation can populate `latest_session_snapshots` without forcing each Agent tab
        /// foreground. Does not invoke `updateBindingsFromSession`, `syncAllActiveUIState`,
        /// or any UI publish path — it only reads `sessions.values` and hands each session to
        /// the existing snapshot recorder.
        ///
        /// - Parameters:
        ///   - source: Source label written into each snapshot's `source` field.
        ///   - tabIDs: Optional allow-list. When non-nil, only tabs whose `TabSession.tabID`
        ///     is contained in the set are snapshotted.
        /// - Returns: The tab IDs for which snapshots were recorded.
        @discardableResult
        func test_recordPerfSessionSnapshotsForAllTabs(
            source: String,
            tabIDs: Set<UUID>? = nil
        ) -> [UUID] {
            guard perfRecorder.isEnabled else { return [] }
            var recorded: [UUID] = []
            recorded.reserveCapacity(sessions.count)
            for session in sessions.values {
                if let tabIDs, !tabIDs.contains(session.tabID) {
                    continue
                }
                recordAgentPerfSessionSnapshot(session, source: source)
                recorded.append(session.tabID)
            }
            return recorded
        }
    #endif

    func requestUIRefresh(
        tabID: UUID,
        urgent: Bool = false,
        scope: UIRefreshScope = .full
    ) {
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment(urgent ? "ui.refresh.request.urgent" : "ui.refresh.request.coalesced", tabID: tabID)
                perfRecorder.increment("ui.refresh.request.scope.\(scope.rawValue)", tabID: tabID)
                perfRecorder.event(
                    "ui.refresh.request",
                    tabID: tabID,
                    fields: [
                        "urgent": String(urgent),
                        "scope": scope.rawValue,
                        "pendingBeforeInsert": String(pendingUIRefreshScopesByTabID.count),
                        "hasScheduledFlush": String(uiRefreshTask != nil)
                    ]
                )
            }
        #endif
        let existingScopes = pendingUIRefreshScopesByTabID[tabID] ?? []
        if scope == .full || existingScopes.contains(.full) {
            pendingUIRefreshScopesByTabID[tabID] = [.full]
            pendingAssistantPresentationByTabID.removeValue(forKey: tabID)
        } else {
            pendingUIRefreshScopesByTabID[tabID] = existingScopes.union([scope])
        }
        // Eagerly detect run-state transitions so background-tab sidebar rows
        // get their unseen badge even when the tab isn't the current one and
        // won't go through the active-tab-only `updateBindingsFromSession`.
        if let session = sessions[tabID] {
            observeSidebarRunStateTransition(for: session)
        }
        if urgent {
            flushPendingUIRefresh(cancelScheduled: true)
            return
        }
        scheduleUIRefreshFlushIfNeeded()
    }

    func requestAssistantPresentationRefresh(
        session: TabSession,
        sourceItemsRevision: Int,
        flushGeneration: UInt64
    ) {
        let request = AssistantPresentationRequest(
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            persistentBinding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: sourceItemsRevision,
            flushGeneration: flushGeneration
        )
        guard canAdmitAssistantPresentationRequest(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedBeforeAdmission", tabID: session.tabID)
            #endif
            return
        }
        pendingAssistantPresentationByTabID[session.tabID] = request
        #if DEBUG
            perfRecorder.increment("ui.assistantPresentation.admitted", tabID: session.tabID)
        #endif
        scheduleUIRefreshFlushIfNeeded()
    }

    private func canAdmitAssistantPresentationRequest(
        _ request: AssistantPresentationRequest,
        session: TabSession
    ) -> Bool {
        guard currentTabID == request.tabID,
              sessions[request.tabID] === session,
              ObjectIdentifier(session) == request.sessionIdentity,
              activeSessionLoadInProgressTabID != request.tabID,
              !session.bindingTransitionInProgress,
              session.hasLoadedPersistedState,
              session.persistentSessionBindingIdentity == request.persistentBinding,
              session.bindingTransitionGeneration == request.bindingTransitionGeneration,
              session.sourceItemsRevision == request.sourceItemsRevision,
              session.assistantDeltaFlushGeneration == request.flushGeneration,
              activeTranscriptPresentation.tabID == request.tabID,
              activeTranscriptPresentation.bindingsHydrated,
              activeTranscriptPresentation.hydratedPersistentBinding == request.persistentBinding,
              activeTranscriptPresentation.hydratedBindingTransitionGeneration == request.bindingTransitionGeneration,
              !(pendingUIRefreshScopesByTabID[request.tabID]?.contains(.full) ?? false)
        else {
            return false
        }
        return true
    }

    private func scheduleUIRefreshFlushIfNeeded() {
        guard uiRefreshTask == nil else { return }
        uiRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.uiRefreshCoalesceDelayNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flushPendingUIRefresh()
        }
    }

    func flushPendingUIRefresh(cancelScheduled: Bool = false) {
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        if cancelScheduled {
            uiRefreshTask?.cancel()
        }
        uiRefreshTask = nil
        guard !pendingUIRefreshScopesByTabID.isEmpty || !pendingAssistantPresentationByTabID.isEmpty else {
            #if DEBUG
                perfRecorder.event("ui.refresh.flushSkipped", fields: ["reason": "empty", "cancelScheduled": String(cancelScheduled)])
            #endif
            return
        }
        let scopesByTabID = pendingUIRefreshScopesByTabID
        let assistantPresentationRequests = pendingAssistantPresentationByTabID
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()
        #if DEBUG
            perfRecorder.increment("ui.refresh.flush")
            perfRecorder.event(
                "ui.refresh.flushStart",
                fields: [
                    "tabCount": String(scopesByTabID.count),
                    "cancelScheduled": String(cancelScheduled)
                ]
            )
        #endif
        var didRequestFullRefresh = false
        for (tabID, scopes) in scopesByTabID {
            guard let session = sessions[tabID] else { continue }
            if scopes.contains(.full) {
                #if DEBUG
                    perfRecorder.increment("ui.refresh.flush.scope.full", tabID: tabID)
                #endif
                didRequestFullRefresh = true
                updateBindingsFromSession(session)
            } else {
                performScopedUIRefresh(session: session, scopes: scopes)
            }
        }
        // Sidebar revision is already bumped by dedicated publishers (sessions,
        // sessionIndex, sessionListSortDates, sessionListCacheReady, runState,
        // tabsWithActiveAgentRun, mcpControlledTabIDs, sidebar search, visible
        // count, session name updates). Syncing here without `refresh: true`
        // keeps the snapshot fresh without publishing a new revision on every
        // provider event flush.
        if didRequestFullRefresh {
            syncSidebarUIState()
        }
        for (tabID, request) in assistantPresentationRequests {
            guard let session = sessions[tabID] else { continue }
            performAssistantPresentationRefresh(session: session, request: request)
        }
        #if DEBUG
            if let diagnosticsStartMS {
                perfRecorder.event(
                    "ui.refresh.flushComplete",
                    fields: [
                        "tabCount": String(scopesByTabID.count),
                        "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS)
                    ]
                )
            }
        #endif
    }

    func removePendingUIRefresh(for tabID: UUID) {
        pendingUIRefreshScopesByTabID.removeValue(forKey: tabID)
        pendingAssistantPresentationByTabID.removeValue(forKey: tabID)
        guard pendingUIRefreshScopesByTabID.isEmpty, pendingAssistantPresentationByTabID.isEmpty else { return }
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
    }

    private func performAssistantPresentationRefresh(
        session: TabSession,
        request: AssistantPresentationRequest
    ) {
        guard canAdmitAssistantPresentationRequest(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedAtFlush", tabID: session.tabID)
            #endif
            return
        }

        let didRefreshDerivedTranscript = runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
        }
        guard canAdmitAssistantPresentationRequest(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedAfterCatchUp", tabID: session.tabID)
            #endif
            return
        }

        if !didRefreshDerivedTranscript {
            runtimeSessionStore.presentation.withActiveUISyncSuppressed {
                _ = publishTranscriptPresentation(from: session)
            }
        }
        syncTranscriptUIState()
        #if DEBUG
            perfRecorder.increment("ui.assistantPresentation.published", tabID: session.tabID)
        #endif
    }

    private func performScopedUIRefresh(
        session: TabSession,
        scopes: Set<UIRefreshScope>
    ) {
        guard session.tabID == currentTabID else {
            #if DEBUG
                perfRecorder.event(
                    "ui.refresh.scopedSkipped",
                    tabID: session.tabID,
                    fields: [
                        "reason": "inactiveTab",
                        "currentTabID": perfRecorder.shortID(currentTabID),
                        "scopes": scopes.map(\.rawValue).sorted().joined(separator: ",")
                    ]
                )
            #endif
            return
        }

        if scopes.contains(.transcriptRuntime) {
            // Deferred owner-side catch-up, never on the ledger/mask callback stack.
            // In particular an occurrence can release staged rows without adding text.
            if !session.terminalCommitInProgress {
                _ = runtimeSessionStore.presentation.withActiveUISyncSuppressed {
                    catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
                }
            }
            #if DEBUG
                perfRecorder.increment("ui.refresh.flush.scope.transcriptRuntime", tabID: session.tabID)
            #endif
            let nextLiveBashExecutionByItemID = session.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
            } else {
                syncTranscriptUIState()
            }
        }

        if scopes.contains(.runtimeMetrics) {
            #if DEBUG
                perfRecorder.increment("ui.refresh.flush.scope.runtimeMetrics", tabID: session.tabID)
            #endif
            let didChangeUsage = contextUsage != session.codexContextUsage
            let didChangeSnapshot = contextUsageSnapshot != session.contextUsageSnapshot
            if didChangeSnapshot {
                contextUsageSnapshot = session.contextUsageSnapshot
            }
            if didChangeUsage {
                contextUsage = session.codexContextUsage
            } else if didChangeSnapshot {
                syncRuntimeMetricsUIState()
            }
        }

        #if DEBUG
            perfRecorder.event(
                "ui.refresh.scopedComplete",
                tabID: session.tabID,
                fields: [
                    "scopes": scopes.map(\.rawValue).sorted().joined(separator: ",")
                ]
            )
        #endif
    }

    func updateBindingsFromSession(_ session: TabSession) {
        providerSwitchPreviewDidChange(session)
        #if DEBUG
            test_updateBindingsCallCount += 1
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
            perfRecorder.increment("ui.updateBindings.called", tabID: session.tabID)
        #endif
        // Run-state transition observation runs before the inactive-tab guard
        // so background sessions still raise sidebar attention badges when
        // providers call updateBindings directly (e.g. draft attachments).
        observeSidebarRunStateTransition(for: session)
        guard session.tabID == currentTabID else {
            #if DEBUG
                perfRecorder.increment("ui.updateBindings.skippedInactive", tabID: session.tabID)
                perfRecorder.event(
                    "ui.updateBindings.skipped",
                    tabID: session.tabID,
                    fields: [
                        "reason": "inactiveTab",
                        "currentTabID": perfRecorder.shortID(currentTabID)
                    ]
                )
            #endif
            return
        }
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else {
            if !publishRetainedLocalProjection(session) {
                publishLoadingTranscriptPresentation(tabID: session.tabID)
            }
            return
        }

        var invalidation: ActiveUIInvalidation = []
        var shouldRefreshSidebarForRunState = false
        let previousTranscriptPresentation = activeTranscriptPresentation
        let previousTranscriptSnapshot = ui.transcript.snapshot
        let previousRunInteractionSnapshot = ui.runInteraction.snapshot

        if ui.composer.props.currentTabID != session.tabID {
            invalidation.insert(.composer)
        }
        if ui.statusPills.snapshot.currentTabID != session.tabID {
            invalidation.insert(.statusPills)
        }
        if previousTranscriptSnapshot.currentTabID != session.tabID {
            invalidation.insert(.transcript)
        }
        if previousRunInteractionSnapshot.currentTabID != session.tabID {
            invalidation.insert(.runInteraction)
        }

        runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            isRestoringState = true
            defer { isRestoringState = false }

            catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
            publishTranscriptPresentation(from: session)
            if activeTranscriptPresentation != previousTranscriptPresentation {
                invalidation.formUnion([.transcript, .runtimeMetrics, .runInteraction])
            }
            let nextLiveBashExecutionByItemID = session.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
                invalidation.insert(.transcript)
            }
            if previousTranscriptSnapshot.runtimeFooterByItemID != session.agentMessageRuntimeFootersByItemID {
                invalidation.insert(.transcript)
            }
            if runState != session.runState {
                runState = session.runState
                invalidation.formUnion([.composer, .statusPills, .runInteraction])
                shouldRefreshSidebarForRunState = true
            }
            if waitingPrompt != session.uiWaitingPrompt {
                waitingPrompt = session.uiWaitingPrompt
                invalidation.formUnion([.composer, .runInteraction])
            }
            if runningStatusText != session.runningStatusText {
                runningStatusText = session.runningStatusText
                invalidation.insert(.runInteraction)
            }
            if activeAgentRunStartedAt != session.activeAgentRunStartedAt {
                activeAgentRunStartedAt = session.activeAgentRunStartedAt
                invalidation.insert(.runInteraction)
            }
            if pendingAskUser != session.uiPendingAskUser {
                pendingAskUser = session.uiPendingAskUser
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.pendingUserInputRequest != session.uiPendingUserInputRequest {
                invalidation.insert(.runInteraction)
            }
            if pendingApproval != session.uiPendingApproval {
                pendingApproval = session.uiPendingApproval
                invalidation.insert(.runInteraction)
            }
            if pendingPermissionsRequest != session.uiPendingPermissionsRequest {
                pendingPermissionsRequest = session.uiPendingPermissionsRequest
                invalidation.insert(.runInteraction)
            }
            if pendingApplyEditsReview != session.uiPendingApplyEditsReview {
                pendingApplyEditsReview = session.uiPendingApplyEditsReview
                invalidation.insert(.runInteraction)
            }
            if pendingWorktreeMergeReview != session.uiPendingWorktreeMergeReview {
                pendingWorktreeMergeReview = session.uiPendingWorktreeMergeReview
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.activeRunID != session.runID {
                invalidation.insert(.runInteraction)
            }
            let nextLatestUserSequenceIndex = session.items.last(where: { $0.kind == .user })?.sequenceIndex
            if previousRunInteractionSnapshot.latestUserSequenceIndex != nextLatestUserSequenceIndex {
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.canForkCurrentSession != canForkCurrentSession {
                invalidation.insert(.runInteraction)
            }
            if autoEditEnabled != session.autoEditEnabled {
                autoEditEnabled = session.autoEditEnabled
                invalidation.formUnion([.composer, .statusPills])
            }
            if updatePermissionBindingState(from: session, syncUI: false) {
                invalidation.formUnion([.composer, .statusPills])
            }
            if contextUsage != session.codexContextUsage {
                contextUsage = session.codexContextUsage
                invalidation.insert(.runtimeMetrics)
            }
            if contextUsageSnapshot != session.contextUsageSnapshot {
                contextUsageSnapshot = session.contextUsageSnapshot
                invalidation.insert(.runtimeMetrics)
            }
            let previousFollowBindingState = activeTranscriptFollowBindingState
            syncActiveTranscriptFollowBindings(from: session)
            if activeTranscriptFollowBindingState != previousFollowBindingState {
                invalidation.insert(.transcript)
            }
            if pendingFileAttachments != session.pendingFileAttachments {
                pendingFileAttachments = session.pendingFileAttachments
                invalidation.insert(.composer)
            }
            if pendingTaggedFileAttachments != session.pendingTaggedFileAttachments {
                pendingTaggedFileAttachments = session.pendingTaggedFileAttachments
                invalidation.insert(.composer)
            }
            if selectedAgent != session.selectedAgent {
                selectedAgent = session.selectedAgent
                invalidation.formUnion([.composer, .statusPills, .runtimeMetrics, .runInteraction])
            }
            if selectedModelRaw != session.selectedModelRaw {
                selectedModelRaw = session.selectedModelRaw
                invalidation.formUnion([.composer, .runtimeMetrics, .runInteraction])
            }
            if selectedReasoningEffortRaw != session.selectedReasoningEffortRaw {
                selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
                invalidation.formUnion([.composer, .runInteraction])
            }
            if selectedWorkflow != session.selectedWorkflow {
                selectedWorkflow = session.selectedWorkflow
                invalidation.insert(.statusPills)
            }
        }
        if shouldRefreshSidebarForRunState {
            syncSidebarUIState(refresh: true, reason: .runState)
        }
        if refreshAutoEditPermissionGuidanceForActiveSession(syncUI: false) {
            invalidation.insert(.statusPills)
        }
        let runtimeSnapshot = ui.runtimeMetrics.runtimeVM.snapshot
        let analyticsSnapshot = session.transcriptAnalyticsSnapshot
        if runtimeSnapshot.estimatedTranscriptTokens != analyticsSnapshot.estimatedTranscriptTokens
            || runtimeSnapshot.observedReadFileCount != analyticsSnapshot.observedReadFiles.count
            || runtimeSnapshot.selectedAgent != session.selectedAgent
            || runtimeSnapshot.selectedModelRaw != session.selectedModelRaw
            || runtimeSnapshot.claudeWakePressure != .init(session: session)
        {
            invalidation.insert(.runtimeMetrics)
        }
        if contextUsage == nil,
           analyticsSnapshot.latestWorkspaceContextItem != nil
           || analyticsSnapshot.latestManageSelectionItem != nil
           || analyticsSnapshot.latestContextBuilderItem != nil,
           runtimeSnapshot.usageSource == .unavailable
        {
            invalidation.insert(.runtimeMetrics)
        }
        if !invalidation.contains(.composer), ui.composer.props != makeComposerProps(tabID: session.tabID) {
            invalidation.insert(.composer)
        }
        if invalidation.isEmpty {
            #if DEBUG
                perfRecorder.event("ui.updateBindings.noUISync", tabID: session.tabID)
            #endif
        } else {
            syncActiveUIState(tabID: session.tabID, invalidation: invalidation)
        }
        let visibleProjection = session.transcriptProjection
        let workingProjection = session.workingTranscriptProjection
        #if DEBUG
            if let diagnosticsStartMS {
                perfRecorder.event(
                    "ui.updateBindings.complete",
                    tabID: session.tabID,
                    fields: [
                        "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                        "runState": String(describing: session.runState),
                        "items": String(session.items.count),
                        "workingRows": String(workingProjection.workingRows.count),
                        "visibleRows": String(visibleProjection.archivedRows.count + visibleProjection.workingRows.count),
                        "pendingApproval": String(session.pendingApproval != nil),
                        "liveBash": String(session.bashLiveExecutionByKey.count),
                        "runtimeFooters": String(session.agentMessageRuntimeFootersByItemID.count),
                        "syncComposer": String(invalidation.contains(.composer)),
                        "syncStatus": String(invalidation.contains(.statusPills)),
                        "syncRuntime": String(invalidation.contains(.runtimeMetrics)),
                        "syncTranscript": String(invalidation.contains(.transcript)),
                        "syncRun": String(invalidation.contains(.runInteraction))
                    ]
                )
            }
            recordAgentPerfSessionSnapshot(session, source: "updateBindings")
        #endif
        Self.logCodexDebug("[AgentModeVM][Transcript] updateBindings tab=\(session.tabID) runState=\(session.runState) sourceItems=\(session.items.count) workingRows=\(workingProjection.workingRows.count) visibleRows=\(visibleProjection.archivedRows.count + visibleProjection.workingRows.count) archivedHidden=\(session.archivedTranscriptSnapshot.historyState.hasArchivedHistory && !session.isCompressedHistoryRevealed) pendingApproval=\(session.pendingApproval != nil)")
        Self.logCodexDebug(
            "[AgentModeVM][TranscriptOrder] updateBindings tab=\(session.tabID) sourceTail=\(AgentSessionTranscriptRefreshRuntime.transcriptRowDebugWindow(session.items)) workingRowTail=\(AgentSessionTranscriptRefreshRuntime.transcriptRowDebugWindow(workingProjection.workingRows)) workingBlockTail=\(AgentSessionTranscriptRefreshRuntime.transcriptBlockDebugWindow(workingProjection.workingBlocks))"
        )
    }

    func selectWorkflow(_ workflow: AgentWorkflowDefinition?, tabID requested: UUID? = nil) {
        guard let tabID = requested ?? currentTabID else { return }
        if tabID != currentTabID {
            guard let session = sessions[tabID], let id = session.activeAgentSessionID,
                  let command = try? runtimeCommand(sessionID: id), command.writer.session === session else { return }
        }
        let session = session(for: tabID)
        let priorRecovery = session.composerState.recoveredQueue
        session.userWorkflowSelectionMutationGeneration &+= 1
        session.selectedWorkflow = workflow
        if session.composerState.recoveredQueue != priorRecovery {
            session.isDirty = true
            persistenceRuntime.scheduleSave(for: session)
        }
        if tabID == currentTabID {
            selectedWorkflow = workflow
            syncComposerUIState(tabID: tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        providerSwitchPreviewDidChange(session)
    }

    func normalizeTranscriptFollowStateForViewActivation(tabID: UUID?) {
        guard let tabID,
              let session = session(for: tabID, createIfNeeded: false)
        else {
            return
        }
        guard session.tabID == currentTabID || promptManager == nil else { return }
        applyTranscriptViewportBindingState(
            to: session,
            viewportState: .liveBottom,
            armingState: .armed
        )
        if session.tabID == currentTabID {
            syncActiveTranscriptFollowBindings(from: session)
        }
    }

    func setTranscriptAutoFollowArmingState(
        tabID: UUID,
        state: AgentTranscriptAutoFollowArmingState
    ) {
        let session = session(for: tabID)
        applyTranscriptViewportBindingState(
            to: session,
            viewportState: session.transcriptViewportState,
            armingState: state
        )
    }

    func setTranscriptDetachedFromLiveBottom(
        tabID: UUID,
        isDetached: Bool,
        armingState: AgentTranscriptAutoFollowArmingState? = nil
    ) {
        let session = session(for: tabID)
        if !isDetached {
            applyTranscriptViewportBindingState(
                to: session,
                viewportState: .liveBottom,
                armingState: .armed
            )
            return
        }

        applyTranscriptViewportBindingState(
            to: session,
            viewportState: AgentTranscriptViewportState(
                isDetachedFromLiveBottom: true,
                detachedAuthority: nil
            ),
            armingState: armingState
        )
    }

    func refreshDerivedTranscriptState(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason = .manualRefresh,
        publishActivePresentation: Bool = true
    ) {
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: reason)
        if publishActivePresentation { publishDerivedTranscriptState(for: session) }
    }

    func publishDerivedTranscriptState(for session: TabSession) {
        if canBuildOrPublishActiveTranscriptBindings(for: session) {
            let publishSignpost = EditFlowPerf.begin(
                EditFlowPerf.Stage.Transcript.publish,
                EditFlowPerf.Dimensions(lineCount: session.transcriptCanonicalVisibleRowCount)
            )
            _ = publishTranscriptPresentation(from: session)
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.publish,
                publishSignpost,
                EditFlowPerf.Dimensions(lineCount: session.transcriptCanonicalVisibleRowCount)
            )
        } else {
            // Retained cancelled-drift scope: publish this already-built local projection (§4.3).
            publishRetainedLocalProjection(session)
        }
    }

    private func markDerivedTranscriptSynchronized(
        for session: TabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) {
        session.derivedTranscriptSyncState = AgentSessionTranscriptRuntime.syncState(
            for: session,
            projectionProtection: projectionProtection
        )
    }

    @discardableResult
    private func catchUpDerivedTranscriptIfNeeded(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason,
        validateProjectionIntegrity: Bool = false,
        publishActivePresentation: Bool = true
    ) -> Bool {
        runtimeSessionStore.observation.catchUpDerivedTranscriptIfNeeded(
            for: session, reason: reason,
            validateProjectionIntegrity: validateProjectionIntegrity,
            publishPresentation: publishActivePresentation
        )
    }

    @discardableResult
    private func catchUpDerivedTranscriptForActiveBindingIfNeeded(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason,
        validateProjectionIntegrity: Bool = false
    ) -> Bool {
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return false }
        return catchUpDerivedTranscriptIfNeeded(
            for: session,
            reason: reason,
            validateProjectionIntegrity: validateProjectionIntegrity
        )
    }

    #if DEBUG
        /// W0 paired harness access to the existing live-refresh commit, not a new owner.
        func test_applyQuietW0ScalePresentation(_ presentation: BuiltTranscriptPresentation, to session: TabSession) {
            AgentSessionTranscriptRefreshRuntime.applyBuiltTranscriptPresentation(presentation, sourceItems: session.items, isLiveRefresh: true, to: session)
        }
    #endif

    @discardableResult
    private func hydrateSession(
        _ session: TabSession,
        withCanonicalItems canonicalItems: [AgentChatItem],
        transcript: AgentTranscript,
        reason: TabSession.SilentItemReplacementReason,
        isColdLoad: Bool = false,
        builtPresentation: BuiltTranscriptPresentation? = nil
    ) -> BuiltTranscriptPresentation {
        session.setItemsSilently(canonicalItems, reason: reason)
        if let builtPresentation {
            AgentSessionTranscriptRefreshRuntime.applyBuiltTranscriptPresentation(
                builtPresentation,
                sourceItems: canonicalItems,
                to: session
            )
            return builtPresentation
        }
        return AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(
            transcript,
            sourceItems: canonicalItems,
            to: session,
            isColdLoad: isColdLoad
        )
    }

    func resolvedSessionDisplayName(for tabID: UUID) -> String {
        normalizedSessionTitle(workspaceManager?.composeTabName(with: tabID))
    }

    func codexThreadDisplayName(for tabID: UUID) -> String {
        let composeName = workspaceManager?.composeTabName(with: tabID)
        if let composeName,
           !composeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return AgentSession.validatedName(composeName)
        }
        if let sessionID = boundSessionID(for: tabID),
           let entry = ownerValidatedSessionIndex[sessionID]
        {
            return AgentSession.validatedName(entry.name)
        }
        return AgentSession.validatedName(normalizedSessionTitle(composeName))
    }

    func normalizedSessionTitle(_ raw: String?) -> String {
        AgentSessionRestoreSupport.normalizedSessionTitle(raw)
    }

    func upsertSessionIndex(
        sessionID: UUID,
        tabID: UUID,
        name: String,
        lastUserMessageAt: Date?,
        savedAt: Date,
        lastRunStateRaw: String?,
        itemCount: Int,
        agentKindRaw: String?,
        agentModelRaw: String?,
        agentReasoningEffortRaw: String?,
        acpModelParameterSelections: [ACPModelParameterSelection] = [],
        autoEditEnabled: Bool,
        autoWakeOnOversightUpdates: Bool = false,
        agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = [],
        routineWakeIntervalEnabled: Bool = false,
        routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
        parentSessionID: UUID? = nil,
        createdByOverseerSessionID: UUID? = nil,
        organizationalParentID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        hasUnknownConversationContent: Bool = false,
        isMCPOriginated: Bool = false,
        worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = [],
        activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] = [],
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil
    ) {
        applyLocalSessionIndexUpsert(AgentSessionIndexEntry(
            id: sessionID,
            tabID: tabID,
            name: name,
            lastUserMessageAt: lastUserMessageAt,
            savedAt: savedAt,
            lastRunStateRaw: lastRunStateRaw,
            itemCount: itemCount,
            agentKindRaw: agentKindRaw,
            agentModelRaw: agentModelRaw,
            agentReasoningEffortRaw: agentReasoningEffortRaw,
            acpModelParameterSelections: acpModelParameterSelections,
            autoEditEnabled: autoEditEnabled,
            autoWakeOnOversightUpdates: autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: AgentSessionLinkRoutineWakeInterval.normalized(routineWakeIntervalSeconds),
            periodicIdleWakeEnabled: periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: AgentSessionLinkPeriodicWakeInterval.normalized(periodicIdleWakeIntervalSeconds),
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: createdByOverseerSessionID,
            organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID,
            hasUnknownConversationContent: hasUnknownConversationContent,
            isMCPOriginated: isMCPOriginated,
            worktreeBindingSummaries: worktreeBindingSummaries,
            activeWorktreeMergeSummaries: activeWorktreeMergeSummaries,
            originWorkflowID: originWorkflowID,
            originWorkflowDisplayName: originWorkflowDisplayName,
            lastRunStartedAt: lastRunStartedAt
        ))
    }

    func cleanupLegacyMCPRunRoutingIfPresent(
        boundSessionID: UUID?,
        liveSession: TabSession?,
        explicitRunID: UUID? = nil,
        reason: String
    ) async {
        _ = boundSessionID
        let host = runtimeHost
        // Originating controllers or bootstrap rollback consume independent registrations. A late
        // presenter discard carries only a run ID and cannot clean an independent host or successor.
        guard canonicalWorkspaceHostPreparation == nil,
              host.route.identity.kind == .legacyWindow,
              let runID = explicitRunID ?? liveSession?.runID else { return }
        await host.cleanupRunRouting(.legacyWindow(runID: runID), reason: reason)
    }

    func removeSessionIndex(sessionID: UUID) {
        applyLocalSessionIndexRemoval(sessionID: sessionID)
    }

    func removeSessionIndex(forTabID tabID: UUID) {
        let ids = ownerValidatedSessionIndex.values.filter { $0.tabID == tabID }.map(\.id)
        for id in ids {
            applyLocalSessionIndexRemoval(sessionID: id)
        }
    }

    var ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
        sessionIndexStore.ownerValidatedSessionIndex
    }

    var ownerValidatedSessionListSortDates: [UUID: Date] {
        sessionIndexStore.ownerValidatedSessionListSortDates
    }

    var ownerValidatedSessionListCacheReady: Bool {
        sessionIndexStore.ownerValidatedSessionListCacheReady
    }

    var ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        sessionIndexStore.ownerValidatedSidebarRestoreBaseline
    }

    /// Sidebar rows need the current index owner. Execution host readiness gates the transcript.
    var isSidebarOwnerPending: Bool {
        if case .awaitingOwner = sessionIndexPresentationOwner() {
            true
        } else {
            false
        }
    }

    /// Positional restoration inputs every sidebar cache and fingerprint keys on (§5.6).
    var sidebarRestorePresentationKey: SidebarRestorePresentationKey {
        let baseline = ownerValidatedSidebarRestoreBaseline
        return SidebarRestorePresentationKey(
            baselineOwner: baseline?.owner,
            baselineRevision: baseline?.revision,
            isOwnerPending: isSidebarOwnerPending
        )
    }

    func cancelSessionIndexRefresh() {
        if let token = activeSessionIndexRefreshToken,
           sessionIndexStore.isOwnerCurrent(token.owner)
        {
            publishSessionIndexReplacement(activeSessionIndexRefreshBaselineEntries, token: token)
        }
        sessionListCacheTask?.cancel()
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    func installSessionIndexOwner(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?
    ) {
        guard sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) else { return }
        cancelSessionIndexRefresh()
        peerIndexObservation = nil
        pendingPeerBindings.removeAll()
        if owner.workspaceID != nil {
            peerIndexObservation = runtimeSessionStore.store.observeIndexCommits { [weak self] identity, entry in
                self?.receivePeerIndexEntry(entry, from: identity, owner: owner)
            }
        }
        sessionIndexStore.installOwner(owner, workspace: workspace)
        lastSidebarContentFingerprint = nil
        #if DEBUG
            if let baseline = sessionIndexStore.sidebarRestoreBaseline, baseline.owner == owner {
                restorePerfRecorder.event(
                    "sidebarRestore.baselineCaptured",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(owner.workspaceID),
                        "activationEpoch": "\(owner.activationEpoch)",
                        "revision": "\(baseline.revision)",
                        "coveredTabs": "\(baseline.entries.count)"
                    ]
                )
            }
        #endif
    }

    private func receivePeerIndexEntry(
        _ entry: AgentSessionIndexEntry, from identity: AgentSessionRuntimeStore.WriterIdentity, owner: SessionIndexOwner
    ) {
        guard identity.workspaceID == owner.workspaceID, identity.scopeID != runtimeSessionStore.id,
              !hasDetachedClosingPresentation, !hasPreparedForWindowClose, sessionIndexStore.isOwnerCurrent(owner),
              let manager = workspaceManager, manager.activeWorkspaceID == owner.workspaceID,
              !sessionIndexStore.sessionIndexLocalRemovals.contains(entry.id),
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: entry.id),
              ownerValidatedSessionIndex[entry.id].map({ $0.tabID == entry.tabID }) != false else { return }
        pendingPeerBindings[entry.tabID] = nil
        let carriers = manager.sessionCarriers(sessionIDs: [entry.id], tabIDs: [entry.tabID])
        guard carriers.count <= 1 else { return }
        if let carrier = carriers.first {
            guard carrier.workspaceID == owner.workspaceID, carrier.tab.id == entry.tabID else { return }
            if carrier.tab.activeAgentSessionID == nil, entry.parentSessionID != nil {
                // A new carrier may be absent, but an existing empty tab must first confirm its
                // binding. Keep only its latest receipt and wait for the indexed publication.
                pendingPeerBindings[entry.tabID] = manager.$workspaces.dropFirst().map { _ in () }
                    .receive(on: DispatchQueue.main)
                    .filter { [weak manager] in
                        guard let tab = manager?.uniqueSessionCarrier(tabID: entry.tabID)?.tab else { return true }
                        return tab.activeAgentSessionID != nil
                    }
                    .prefix(1).sink { [weak self] in
                        guard let self, sessionIndexStore.isOwnerCurrent(owner) else { return }
                        pendingPeerBindings[entry.tabID] = nil
                        guard workspaceManager?.uniqueSessionCarrier(tabID: entry.tabID)?.tab.activeAgentSessionID == entry.id else { return }
                        switch runtimeSessionStore.resolveWriter(sessionID: entry.id) {
                        case .unavailable(.absent): break
                        case let .unique(writer) where writer.identity == identity: break
                        default: return
                        }
                        receivePeerIndexEntry(entry, from: identity, owner: owner)
                    }
                return
            }
            guard carrier.tab.activeAgentSessionID == entry.id else { return }
        }
        guard sessions[entry.tabID] == nil else { return }
        sessionIndexStore.applyLocalUpsert(entry)
    }

    func publishSessionIndexReplacement(
        _ base: [UUID: AgentSessionIndexEntry],
        token: SessionIndexRefreshToken
    ) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        let replacement = sessionIndexStore.sessionIndexEntriesApplyingLocalOverlay(to: base)
        sessionIndexStore.setSessionIndexAndRebuildSortDates(replacement)
    }

    func applyLocalSessionIndexUpsert(_ entry: AgentSessionIndexEntry) {
        sessionIndexStore.applyLocalUpsert(entry)
    }

    private func applyLocalSessionIndexRemoval(sessionID: UUID) {
        sessionIndexStore.applyLocalRemoval(sessionID: sessionID)
    }

    func currentWorkspaceSnapshot(for owner: SessionIndexOwner) -> WorkspaceModel? {
        if let workspace = workspaceManager?.activeWorkspace,
           workspace.id == owner.workspaceID
        {
            return workspace
        }
        if let workspace = lastKnownWorkspaceSnapshot,
           workspace.id == owner.workspaceID
        {
            return workspace
        }
        return nil
    }
}
