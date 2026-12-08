import Foundation
import RepoPromptAIContracts

/// The single synchronous application of a built transcript to runtime state. No active
/// tab, UI publication, workspace model or provider factory participates in hydration.
@MainActor
package enum AgentSessionTranscriptRuntime {
    package static func materializedProjection(for session: AgentTabSession) -> AgentTranscriptProjection {
        let projection = session.isCompressedHistoryRevealed ? session.fullTranscriptProjection : session.workingTranscriptProjection
        return AgentTranscriptProjectionBuilder.tailWindowedProjection(
            from: projection, transcript: session.transcript, isExpanded: session.isTranscriptWindowExpanded
        )
    }

    package static func syncState(
        for session: AgentTabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) -> AgentDerivedTranscriptSyncState {
        .init(
            sourceItemsRevision: session.sourceItemsRevision,
            nextSequenceIndex: session.nextSequenceIndex,
            runState: session.runState,
            selectedAgent: session.selectedAgent,
            hidePendingQuestionToolCall: session.hasPendingQuestionUI,
            projectionProtection: projectionProtection
        )
    }

    @discardableResult
    package static func apply(
        _ presentation: AgentBuiltTranscriptPresentation,
        sourceItems: [AgentChatItem]? = nil,
        reconcilesQuietSourceRetirement: Bool = true,
        isLiveRefresh: Bool = false,
        preparedHydrationSyncState: AgentDerivedTranscriptSyncState? = nil,
        to session: AgentTabSession
    ) -> Bool {
        guard sourceItems == nil || sourceItems == session.items else {
            session.compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap()
            return false
        }
        let previousQuietSourceAnchors = reconcilesQuietSourceRetirement ? session.fullTranscriptProjection.rowAnchorIndex : [:]
        session.transcript = presentation.transcript
        session.installLocalInputSeed(presentation.localInputSeed)
        session.baseTranscriptProjection = presentation.baseProjection
        session.fullTranscriptProjection = presentation.fullProjection
        session.workingTranscriptProjection = presentation.workingProjection
        session.turnProjectionCaches = presentation.turnProjectionCaches
        // Only a synchronous live refresh may retain the installed archive. Explicit
        // apply/hydration, replacement and reset remain writers, even at the same revision.
        if !isLiveRefresh || !presentation.reusesPreviousArchive {
            session.archivedTranscriptSnapshot = presentation.archivedSnapshot
        } else {
            #if DEBUG
                assert(presentation.archivedSnapshot == session.archivedTranscriptSnapshot, "Live refresh archive reuse must preserve the installed snapshot")
            #endif
        }
        session.transcriptProjection = materializedProjection(for: session)
        if reconcilesQuietSourceRetirement { session.reconcileQuietSourceIDs(previousAnchors: previousQuietSourceAnchors) }
        session.transcriptProjectionProtection = presentation.projectionProtection
        session.transcriptCanonicalVisibleRowCount = presentation.canonicalVisibleRowCount
        session.transcriptProjectionCounts = presentation.projectionCounts
        session.transcriptAnalyticsSnapshot = presentation.analyticsSnapshot
        session.rawToolResultPayloadRenderRevisionByItemID = presentation.rawToolResultPayloadRenderRevisionByItemID
        #if DEBUG || EDIT_FLOW_PERF
            session.transcriptPerformanceSnapshot = presentation.performanceSnapshot
        #else
            session.transcriptPerformanceSnapshot = .empty
        #endif
        session.derivedTranscriptSyncState = preparedHydrationSyncState ?? syncState(for: session, projectionProtection: presentation.projectionProtection)
        return true
    }
}
