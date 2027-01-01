import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// Runtime hydration/build values. Neither is persisted or reflected into a wire schema;
/// view-model aliases preserve source compatibility while loaders no longer name a VM.
package struct AgentBuiltTranscriptPresentation {
    package var localInputSeed = AgentSessionLinkRetainedLocalInputIndex.Seed()
    package let transcript: AgentTranscript
    package let baseProjection: AgentTranscriptProjection
    package let fullProjection: AgentTranscriptProjection
    package let workingProjection: AgentTranscriptProjection
    package let projection: AgentTranscriptProjection
    package let turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache]
    package let archivedSnapshot: AgentArchivedTranscriptSnapshot
    /// Semantic reuse evidence from the validated sanitizer prefix, not a claim that
    /// building the archive projection avoided traversal or reused its storage.
    package let reusesPreviousArchive: Bool
    package let projectionProtection: AgentTranscriptProjectionProtection
    package let canonicalVisibleRowCount: Int
    package let projectionCounts: AgentTranscriptProjectionCounts
    package let analyticsSnapshot: AgentTranscriptAnalyticsSnapshot
    package let sanitizedActivityCount: Int
    package let performanceSnapshot: AgentTranscriptPerformanceSnapshot
    package let rawToolResultPayloadRenderRevisionByItemID: [UUID: Int]

    package init(
        localInputSeed: AgentSessionLinkRetainedLocalInputIndex.Seed = AgentSessionLinkRetainedLocalInputIndex.Seed(),
        transcript: AgentTranscript,
        baseProjection: AgentTranscriptProjection,
        fullProjection: AgentTranscriptProjection,
        workingProjection: AgentTranscriptProjection,
        projection: AgentTranscriptProjection,
        turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache],
        archivedSnapshot: AgentArchivedTranscriptSnapshot,
        reusesPreviousArchive: Bool,
        projectionProtection: AgentTranscriptProjectionProtection,
        canonicalVisibleRowCount: Int,
        projectionCounts: AgentTranscriptProjectionCounts,
        analyticsSnapshot: AgentTranscriptAnalyticsSnapshot,
        sanitizedActivityCount: Int,
        performanceSnapshot: AgentTranscriptPerformanceSnapshot,
        rawToolResultPayloadRenderRevisionByItemID: [UUID: Int]
    ) {
        self.localInputSeed = localInputSeed
        self.transcript = transcript
        self.baseProjection = baseProjection
        self.fullProjection = fullProjection
        self.workingProjection = workingProjection
        self.projection = projection
        self.turnProjectionCaches = turnProjectionCaches
        self.archivedSnapshot = archivedSnapshot
        self.reusesPreviousArchive = reusesPreviousArchive
        self.projectionProtection = projectionProtection
        self.canonicalVisibleRowCount = canonicalVisibleRowCount
        self.projectionCounts = projectionCounts
        self.analyticsSnapshot = analyticsSnapshot
        self.sanitizedActivityCount = sanitizedActivityCount
        self.performanceSnapshot = performanceSnapshot
        self.rawToolResultPayloadRenderRevisionByItemID = rawToolResultPayloadRenderRevisionByItemID
    }
}

/// Proof about the installed display, relative to the newest canonical transcript.
/// Hidden changes can only shorten the equal prefix. A new turn can change retention
/// near the end, so never assume the whole preceding history is still identical.
package struct AgentTranscriptDisplayPrefix {
    private(set) var count: Int
    private(set) var finalTurn: AgentTranscriptTurn?

    init?(displayed transcript: AgentTranscript) {
        guard transcript.turns.count > 1 else { return nil }
        count = transcript.turns.count - 1
        finalTurn = transcript.turns.last
    }

    func retaining(equalTurns: Int, canReplaceFinalTurn: Bool) -> Self? {
        guard equalTurns > 0 else { return nil }
        var result = self
        result.count = min(count, equalTurns)
        if !canReplaceFinalTurn { result.finalTurn = nil }
        return result
    }
}

/// Canonical transcript maintenance result without display projection blocks or caches.
/// Used when a session has no attached interactive or peer display readers so saves,
/// retention compaction, local-input tracking, counts, and analytics stay exact with zero
/// display-only projection work.
package struct AgentCanonicalTranscriptUpdate {
    let displayedPrefix: AgentTranscriptDisplayPrefix?
    package let localInputSeed: AgentSessionLinkRetainedLocalInputIndex.Seed
    package let transcript: AgentTranscript
    package let projectionProtection: AgentTranscriptProjectionProtection
    package let canonicalVisibleRowCount: Int
    package let projectionCounts: AgentTranscriptProjectionCounts
    package let analyticsSnapshot: AgentTranscriptAnalyticsSnapshot
    package let sanitizedActivityCount: Int
    package let performanceSnapshot: AgentTranscriptPerformanceSnapshot

    package init(
        localInputSeed: AgentSessionLinkRetainedLocalInputIndex.Seed,
        transcript: AgentTranscript,
        projectionProtection: AgentTranscriptProjectionProtection,
        canonicalVisibleRowCount: Int,
        projectionCounts: AgentTranscriptProjectionCounts,
        analyticsSnapshot: AgentTranscriptAnalyticsSnapshot,
        sanitizedActivityCount: Int,
        displayedPrefix: AgentTranscriptDisplayPrefix? = nil,
        performanceSnapshot: AgentTranscriptPerformanceSnapshot
    ) {
        self.localInputSeed = localInputSeed
        self.transcript = transcript
        self.projectionProtection = projectionProtection
        self.canonicalVisibleRowCount = canonicalVisibleRowCount
        self.displayedPrefix = displayedPrefix
        self.projectionCounts = projectionCounts
        self.analyticsSnapshot = analyticsSnapshot
        self.sanitizedActivityCount = sanitizedActivityCount
        self.performanceSnapshot = performanceSnapshot
    }
}

package struct AgentDerivedTranscriptSyncState: Equatable {
    package let sourceItemsRevision: Int
    package let nextSequenceIndex: Int
    package let runState: AgentSessionRunState
    package let selectedAgent: AgentProviderKind
    package let hidePendingQuestionToolCall: Bool
    package let projectionProtection: AgentTranscriptProjectionProtection

    package init(
        sourceItemsRevision: Int,
        nextSequenceIndex: Int,
        runState: AgentSessionRunState,
        selectedAgent: AgentProviderKind,
        hidePendingQuestionToolCall: Bool,
        projectionProtection: AgentTranscriptProjectionProtection
    ) {
        self.sourceItemsRevision = sourceItemsRevision
        self.nextSequenceIndex = nextSequenceIndex
        self.runState = runState
        self.selectedAgent = selectedAgent
        self.hidePendingQuestionToolCall = hidePendingQuestionToolCall
        self.projectionProtection = projectionProtection
    }
}

/// Pure transcript construction shared by live sessions and window-free saved payloads.
/// Cache reuse, identity, sanitization and instrumentation stay single-sourced here.
package enum AgentSessionTranscriptBuilder {
    private struct CanonicalCoreResult {
        let processingContext: AgentToolResultProcessingContext
        let capturedPayloadByItemID: [UUID: String]
        let capturedPayloadRevisionByItemID: [UUID: Int]
        let capturedPayloadBytes: Int
        let payloadScannedItemCount: Int
        let payloadCaptureDurationMS: Double
        let sanitizeDurationMS: Double
        let sanitizedTranscript: AgentTranscript
        let sanitizedActivityCount: Int
        let sanitizeReusedTurnCount: Int
        let localInputSeed: AgentSessionLinkRetainedLocalInputIndex.Seed
        let analyticsSnapshot: AgentTranscriptAnalyticsSnapshot
        var performanceSnapshot: AgentTranscriptPerformanceSnapshot
    }

    private nonisolated static func buildCanonicalCore(
        from transcript: AgentTranscript,
        sourceItems: [AgentChatItem],
        precomputedEphemeralPayloadByItemID: [UUID: String]?,
        precomputedEphemeralPayloadRevisionByItemID: [UUID: Int]?,
        selectedAgent: AgentProviderKind,
        previousPerformanceSnapshot: AgentTranscriptPerformanceSnapshot,
        trackedLocalInputIDs: Set<UUID>,
        previousSanitizedTranscript: AgentTranscript?,
        previousAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot?,
        trustedIncrementalFinalTurnStartSequenceIndex: Int?,
        trustedEqualPrefixTurnCount: Int?
    ) -> CanonicalCoreResult {
        let processingContext = AgentToolResultProcessingContext()
        #if DEBUG || EDIT_FLOW_PERF
            let payloadCaptureStartedAt = CFAbsoluteTimeGetCurrent()
        #endif
        let payloadSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.payloadMap,
            EditFlowPerf.Dimensions(
                outcome: precomputedEphemeralPayloadByItemID == nil ? "full_rebuild" : "precomputed",
                sourceItemCount: sourceItems.count
            )
        )
        let capturedPayloadByItemID: [UUID: String]
        let capturedPayloadRevisionByItemID: [UUID: Int]
        let payloadScannedItemCount: Int
        if let precomputedEphemeralPayloadByItemID {
            capturedPayloadByItemID = precomputedEphemeralPayloadByItemID
            capturedPayloadRevisionByItemID = precomputedEphemeralPayloadRevisionByItemID ?? [:]
            payloadScannedItemCount = 0
        } else {
            capturedPayloadByItemID = rebuildEphemeralToolResultPayloadMap(from: sourceItems, context: processingContext)
            capturedPayloadRevisionByItemID = Dictionary(
                uniqueKeysWithValues: capturedPayloadByItemID.keys.map { ($0, 1) }
            )
            payloadScannedItemCount = sourceItems.count
        }
        #if DEBUG || EDIT_FLOW_PERF
            let capturedPayloadBytes = capturedPayloadByItemID.values.reduce(0) {
                $0 + $1.lengthOfBytes(using: .utf8)
            }
        #else
            let capturedPayloadBytes = 0
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.payloadMap,
            payloadSignpost,
            EditFlowPerf.Dimensions(
                outcome: precomputedEphemeralPayloadByItemID == nil ? "full_rebuild" : "precomputed",
                sourceItemCount: payloadScannedItemCount,
                retainedPayloadCount: capturedPayloadByItemID.count,
                retainedPayloadBytes: capturedPayloadBytes
            )
        )
        #if DEBUG || EDIT_FLOW_PERF
            let payloadCaptureDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - payloadCaptureStartedAt) * 1000)
            var performanceSnapshot = previousPerformanceSnapshot
            let sanitizeStartedAt = CFAbsoluteTimeGetCurrent()
        #else
            let payloadCaptureDurationMS = 0.0
            var performanceSnapshot = AgentTranscriptPerformanceSnapshot.empty
        #endif
        let sanitizeSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.sanitize,
            EditFlowPerf.Dimensions(sourceItemCount: sourceItems.count)
        )
        let validatedTrustedPrefixCount: Int? = {
            if let trustedEqualPrefixTurnCount,
               trustedEqualPrefixTurnCount > 0,
               let previousSanitizedTranscript,
               transcript.turns.count >= trustedEqualPrefixTurnCount,
               previousSanitizedTranscript.turns.count >= trustedEqualPrefixTurnCount,
               transcript.turns[trustedEqualPrefixTurnCount - 1].id
               == previousSanitizedTranscript.turns[trustedEqualPrefixTurnCount - 1].id
            {
                var extendedCount = trustedEqualPrefixTurnCount
                let limit = min(transcript.turns.count, previousSanitizedTranscript.turns.count)
                while extendedCount < limit,
                      transcript.turns[extendedCount] == previousSanitizedTranscript.turns[extendedCount]
                {
                    extendedCount += 1
                }
                return extendedCount
            }
            return nil
        }()
        let sanitizeReusableTurnCount: Int = validatedTrustedPrefixCount
            ?? commonEqualTurnPrefixCount(
                in: transcript,
                previousTranscript: previousSanitizedTranscript
            )
        #if DEBUG || EDIT_FLOW_PERF
            if sanitizeReusableTurnCount > 0 {
                performanceSnapshot.sanitizeReuseAttemptCount += 1
            }
        #endif
        let sanitizeMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
            transcript,
            previousSanitizedTranscript: previousSanitizedTranscript,
            reusablePrefixTurnCount: sanitizeReusableTurnCount > 0 ? sanitizeReusableTurnCount : nil,
            trustedReusablePrefixTurnCount: validatedTrustedPrefixCount,
            trustedIncrementalFinalTurnStartSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
            context: processingContext,
            purpose: .runtimePresentation
        )
        let sanitizedTranscript = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(
            in: sanitizeMetrics.transcript,
            reusablePrefixTurnCount: sanitizeMetrics.reusedTurnCount
        )
        #if DEBUG || EDIT_FLOW_PERF
            if sanitizeReusableTurnCount > 0 {
                if sanitizeMetrics.reusedTurnCount > 0 {
                    performanceSnapshot.sanitizeReuseSuccessCount += 1
                } else {
                    performanceSnapshot.sanitizeReuseFallbackCount += 1
                }
                performanceSnapshot.lastSanitizeReusedTurnCount = sanitizeMetrics.reusedTurnCount
            } else {
                performanceSnapshot.lastSanitizeReusedTurnCount = nil
            }
            let sanitizeDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - sanitizeStartedAt) * 1000)
        #else
            let sanitizeDurationMS = 0.0
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.sanitize,
            sanitizeSignpost,
            EditFlowPerf.Dimensions(
                outcome: sanitizeMetrics.reusedTurnCount > 0 ? "reused_prefix" : "rebuilt",
                sanitizedActivityCount: sanitizeMetrics.sanitizedActivityCount
            )
        )
        var localInputSeedBuilder = AgentSessionLinkRetainedLocalInputIndex.SeedBuilder(trackedIDs: trackedLocalInputIDs)
        let analytics: AgentTranscriptAnalyticsSnapshot
        if sanitizeMetrics.reusedTurnCount == sanitizedTranscript.turns.count - 1,
           let previousSanitizedTranscript,
           let previousAnalyticsSnapshot,
           let incrementalAnalytics = AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
               from: sanitizedTranscript,
               previousTranscript: previousSanitizedTranscript,
               previousSnapshot: previousAnalyticsSnapshot,
               selectedAgent: selectedAgent
           )
        {
            if !trackedLocalInputIDs.isEmpty {
                for turn in sanitizedTranscript.turns {
                    if let request = turn.request {
                        localInputSeedBuilder.append(request)
                    }
                }
            }
            analytics = incrementalAnalytics
        } else {
            analytics = AgentTranscriptAnalyticsBuilder.build(
                from: sanitizedTranscript, selectedAgent: selectedAgent,
                visitRequest: { localInputSeedBuilder.append($0) }
            )
        }
        return CanonicalCoreResult(
            processingContext: processingContext,
            capturedPayloadByItemID: capturedPayloadByItemID,
            capturedPayloadRevisionByItemID: capturedPayloadRevisionByItemID,
            capturedPayloadBytes: capturedPayloadBytes,
            payloadScannedItemCount: payloadScannedItemCount,
            payloadCaptureDurationMS: payloadCaptureDurationMS,
            sanitizeDurationMS: sanitizeDurationMS,
            sanitizedTranscript: sanitizedTranscript,
            sanitizedActivityCount: sanitizeMetrics.sanitizedActivityCount,
            sanitizeReusedTurnCount: sanitizeMetrics.reusedTurnCount,
            localInputSeed: localInputSeedBuilder.makeSeed(),
            analyticsSnapshot: analytics,
            performanceSnapshot: performanceSnapshot
        )
    }

    /// Maintains canonical transcript state (sanitization, retention metadata, local input seed,
    /// projection counts, and analytics) without building display projection blocks or caches.
    package nonisolated static func buildCanonicalTranscriptUpdate(
        from transcript: AgentTranscript,
        sourceItems: [AgentChatItem],
        precomputedEphemeralPayloadByItemID: [UUID: String]? = nil,
        precomputedEphemeralPayloadRevisionByItemID: [UUID: Int]? = nil,
        selectedAgent: AgentProviderKind,
        previousPerformanceSnapshot: AgentTranscriptPerformanceSnapshot,
        trackedLocalInputIDs: Set<UUID> = [],
        previousSanitizedTranscript: AgentTranscript? = nil,
        previousCanonicalCounts: AgentTranscriptProjectionCounts? = nil,
        displayedPrefix: AgentTranscriptDisplayPrefix? = nil,
        previousAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot? = nil,
        projectionProtection: AgentTranscriptProjectionProtection = .none,
        trustedIncrementalFinalTurnStartSequenceIndex: Int? = nil,
        trustedEqualPrefixTurnCount: Int? = nil
    ) -> AgentCanonicalTranscriptUpdate {
        let projectionSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.projectionBuild,
            EditFlowPerf.Dimensions(outcome: "canonical_only", sourceItemCount: sourceItems.count)
        )
        var core = buildCanonicalCore(
            from: transcript,
            sourceItems: sourceItems,
            precomputedEphemeralPayloadByItemID: precomputedEphemeralPayloadByItemID,
            precomputedEphemeralPayloadRevisionByItemID: precomputedEphemeralPayloadRevisionByItemID,
            selectedAgent: selectedAgent,
            previousPerformanceSnapshot: previousPerformanceSnapshot,
            trackedLocalInputIDs: trackedLocalInputIDs,
            previousSanitizedTranscript: previousSanitizedTranscript,
            previousAnalyticsSnapshot: previousAnalyticsSnapshot,
            trustedIncrementalFinalTurnStartSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
            trustedEqualPrefixTurnCount: trustedEqualPrefixTurnCount
        )
        let allReused = core.sanitizeReusedTurnCount == core.sanitizedTranscript.turns.count
            && previousSanitizedTranscript?.turns.count == core.sanitizedTranscript.turns.count
        let change = previousSanitizedTranscript.flatMap { previous -> AgentTranscriptProjectionBuilder.FinalFullTurnChange? in
            guard !allReused, previousCanonicalCounts != nil || displayedPrefix != nil else { return nil }
            return AgentTranscriptProjectionBuilder.finalFullTurnChange(
                from: core.sanitizedTranscript, previous: previous, reusedTurnCount: core.sanitizeReusedTurnCount
            )
        }
        let projectionCounts: AgentTranscriptProjectionCounts = if let previousCanonicalCounts, allReused {
            previousCanonicalCounts
        } else if let previousCanonicalCounts, let change {
            previousCanonicalCounts.adjustingFullTurn(by: change.rowDelta)
        } else {
            AgentTranscriptProjectionBuilder.projectionCounts(for: core.sanitizedTranscript, replyPresentation: true)
        }
        let canonicalVisibleRowCount = projectionCounts.canonicalVisibleRowCount
        #if DEBUG || EDIT_FLOW_PERF
            core.performanceSnapshot.lastPayloadCaptureDurationMS = core.payloadCaptureDurationMS
            core.performanceSnapshot.maxPayloadCaptureDurationMS = max(
                core.performanceSnapshot.maxPayloadCaptureDurationMS ?? 0,
                core.payloadCaptureDurationMS
            )
            core.performanceSnapshot.lastSanitizeDurationMS = core.sanitizeDurationMS
            core.performanceSnapshot.maxSanitizeDurationMS = max(
                core.performanceSnapshot.maxSanitizeDurationMS ?? 0,
                core.sanitizeDurationMS
            )
            core.performanceSnapshot.lastPayloadCaptureScannedItemCount = core.payloadScannedItemCount
            core.performanceSnapshot.lastSanitizedActivityCount = core.sanitizedActivityCount
            core.performanceSnapshot.retainedRawPayloadEntryCount = core.capturedPayloadByItemID.count
            core.performanceSnapshot.retainedRawPayloadTotalBytes = core.capturedPayloadBytes
            let toolProcessingMetrics = core.processingContext.snapshotMetrics()
            core.performanceSnapshot.lastToolProcessingMetrics = toolProcessingMetrics
            core.performanceSnapshot.cumulativeToolProcessingMetrics.add(toolProcessingMetrics)
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.projectionBuild,
            projectionSignpost,
            EditFlowPerf.Dimensions(
                outcome: "canonical_only",
                lineCount: canonicalVisibleRowCount,
                sourceItemCount: sourceItems.count,
                retainedPayloadCount: core.capturedPayloadByItemID.count,
                retainedPayloadBytes: core.capturedPayloadBytes
            )
        )
        return AgentCanonicalTranscriptUpdate(
            localInputSeed: core.localInputSeed,
            transcript: core.sanitizedTranscript,
            projectionProtection: projectionProtection,
            canonicalVisibleRowCount: canonicalVisibleRowCount,
            projectionCounts: projectionCounts,
            analyticsSnapshot: core.analyticsSnapshot,
            sanitizedActivityCount: core.sanitizedActivityCount,
            displayedPrefix: displayedPrefix?.retaining(
                equalTurns: core.sanitizeReusedTurnCount, canReplaceFinalTurn: allReused || change != nil
            ),
            performanceSnapshot: core.performanceSnapshot
        )
    }

    package nonisolated static func buildTranscriptPresentation(
        from transcript: AgentTranscript,
        sourceItems: [AgentChatItem],
        precomputedEphemeralPayloadByItemID: [UUID: String]? = nil,
        precomputedEphemeralPayloadRevisionByItemID: [UUID: Int]? = nil,
        selectedAgent: AgentProviderKind,
        previousPerformanceSnapshot: AgentTranscriptPerformanceSnapshot,
        trackedLocalInputIDs: Set<UUID> = [],
        previousSanitizedTranscript: AgentTranscript? = nil,
        previousDisplayedPrefix: AgentTranscriptDisplayPrefix? = nil,
        previousBaseProjection: AgentTranscriptProjection? = nil,
        previousWorkingProjection: AgentTranscriptProjection? = nil,
        previousArchivedSnapshot: AgentArchivedTranscriptSnapshot? = nil,
        previousAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot? = nil,
        previousTurnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:],
        previousProjectionProtection: AgentTranscriptProjectionProtection = .none,
        projectionProtection: AgentTranscriptProjectionProtection = .none,
        isCompressedHistoryRevealed: Bool = false,
        isColdLoad: Bool = false,
        degradeCollapsedBlocksOnColdLoad: Bool = true,
        trustedIncrementalFinalTurnStartSequenceIndex: Int? = nil,
        trustedEqualPrefixTurnCount: Int? = nil
    ) -> AgentBuiltTranscriptPresentation {
        #if DEBUG || EDIT_FLOW_PERF
            let buildStartedAt = CFAbsoluteTimeGetCurrent()
        #endif
        let projectionSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.projectionBuild,
            EditFlowPerf.Dimensions(sourceItemCount: sourceItems.count)
        )
        let core = buildCanonicalCore(
            from: transcript,
            sourceItems: sourceItems,
            precomputedEphemeralPayloadByItemID: precomputedEphemeralPayloadByItemID,
            precomputedEphemeralPayloadRevisionByItemID: precomputedEphemeralPayloadRevisionByItemID,
            selectedAgent: selectedAgent,
            previousPerformanceSnapshot: previousPerformanceSnapshot,
            trackedLocalInputIDs: trackedLocalInputIDs,
            previousSanitizedTranscript: previousSanitizedTranscript,
            previousAnalyticsSnapshot: previousAnalyticsSnapshot,
            trustedIncrementalFinalTurnStartSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
            trustedEqualPrefixTurnCount: trustedEqualPrefixTurnCount
        )
        let processingContext = core.processingContext
        let capturedPayloadByItemID = core.capturedPayloadByItemID
        let capturedPayloadRevisionByItemID = core.capturedPayloadRevisionByItemID
        let capturedPayloadBytes = core.capturedPayloadBytes
        let payloadScannedItemCount = core.payloadScannedItemCount
        let payloadCaptureDurationMS = core.payloadCaptureDurationMS
        let sanitizeDurationMS = core.sanitizeDurationMS
        let sanitizedTranscript = core.sanitizedTranscript
        let sanitizeReusedTurnCount = core.sanitizeReusedTurnCount
        // The sanitizer compares canonical revisions. The displayed final turn can
        // lag behind even when the entire canonical transcript is unchanged.
        let displayedPrefixCount = min(sanitizeReusedTurnCount, previousDisplayedPrefix?.count ?? sanitizeReusedTurnCount)
        let canReplaceFinalTurn = previousDisplayedPrefix == nil || previousDisplayedPrefix?.finalTurn != nil
        let sanitizedActivityCount = core.sanitizedActivityCount
        var performanceSnapshot = core.performanceSnapshot
        func rebuildProjection() -> AgentTranscriptProjectionBuildResult {
            AgentTranscriptProjectionBuilder.buildWithCaches(
                from: sanitizedTranscript,
                protection: projectionProtection,
                turnCaches: previousDisplayedPrefix == nil ? previousTurnProjectionCaches : [:],
                context: processingContext,
                replyPresentation: true
            )
        }
        let baseProjection: AgentTranscriptProjection
        let fastWorkingProjection: AgentTranscriptProjection?
        let updatedTurnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache]
        if !isColdLoad,
           let previousSanitizedTranscript,
           let previousBaseProjection,
           let previousWorkingProjection,
           canReplaceFinalTurn, displayedPrefixCount > 0,
           displayedPrefixCount == sanitizedTranscript.turns.count - 1,
           let fastUpdate = AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
               from: sanitizedTranscript,
               previousTranscript: previousSanitizedTranscript,
               previousBaseProjection: previousBaseProjection,
               displayedFinalTurn: previousDisplayedPrefix?.finalTurn,
               previousWorkingProjection: previousWorkingProjection,
               previousProtection: previousProjectionProtection,
               protection: projectionProtection,
               turnCaches: previousTurnProjectionCaches,
               context: processingContext,
               replyPresentation: true
           )
        {
            baseProjection = fastUpdate.baseProjection
            fastWorkingProjection = fastUpdate.workingProjection
            updatedTurnProjectionCaches = fastUpdate.updatedTurnCaches
            #if DEBUG || EDIT_FLOW_PERF
                performanceSnapshot.projectionReuseAttemptCount += 1
                performanceSnapshot.projectionReuseSuccessCount += 1
                performanceSnapshot.lastProjectionReusedTurnCount = displayedPrefixCount
            #endif
        } else {
            fastWorkingProjection = nil
            let projectionReusableTurnCount = AgentTranscriptIO.validatedReusableFrozenPrefixTurnCount(in: sanitizedTranscript) ?? 0
            let frozenDisplayCount = min(projectionReusableTurnCount, displayedPrefixCount)
            if !isColdLoad, previousDisplayedPrefix != nil, let previousBaseProjection,
               projectionProtection == previousProjectionProtection, frozenDisplayCount > 0
            {
                // Only the frozen part is independent of the current tool-detail budget.
                // Filter by the proven turn IDs. The old suffix can have different aliases,
                // retention tiers and even a different number of turns.
                let prefix = AgentTranscriptProjectionBuilder.reusableProjectionPrefix(
                    from: previousBaseProjection,
                    turnIDs: Set(sanitizedTranscript.turns.prefix(frozenDisplayCount).map(\.id)),
                    turnCount: frozenDisplayCount
                )
                let result = AgentTranscriptProjectionBuilder.buildProjection(
                    from: sanitizedTranscript, protection: projectionProtection,
                    reusablePrefix: prefix, turnCaches: [:], processingContext: processingContext,
                    replyPresentation: true
                )
                baseProjection = result.projection
                updatedTurnProjectionCaches = result.updatedTurnCaches
                #if DEBUG || EDIT_FLOW_PERF
                    performanceSnapshot.projectionReuseAttemptCount += 1
                    performanceSnapshot.projectionReuseSuccessCount += 1
                    performanceSnapshot.lastProjectionReusedTurnCount = frozenDisplayCount
                #endif
            } else if previousDisplayedPrefix == nil, projectionReusableTurnCount > 0,
                      let previousSanitizedTranscript,
                      !previousSanitizedTranscript.turns.isEmpty,
                      let previousBaseProjection
            {
                #if DEBUG || EDIT_FLOW_PERF
                    performanceSnapshot.projectionReuseAttemptCount += 1
                #endif
                if let reusedProjection = AgentTranscriptProjectionBuilder.buildReusingFrozenPrefix(
                    from: sanitizedTranscript,
                    previousTranscript: previousSanitizedTranscript,
                    previousProjection: previousBaseProjection,
                    previousProtection: previousProjectionProtection,
                    previousReplyPresentation: true,
                    protection: projectionProtection,
                    reusableFrozenPrefixTurnCount: projectionReusableTurnCount,
                    validatedEqualPrefixTurnCount: sanitizeReusedTurnCount,
                    turnCaches: previousTurnProjectionCaches,
                    context: processingContext,
                    replyPresentation: true
                ) {
                    baseProjection = reusedProjection.projection
                    updatedTurnProjectionCaches = reusedProjection.updatedTurnCaches
                    #if DEBUG || EDIT_FLOW_PERF
                        performanceSnapshot.projectionReuseSuccessCount += 1
                        performanceSnapshot.lastProjectionReusedTurnCount = projectionReusableTurnCount
                    #endif
                } else {
                    let buildResult = rebuildProjection()
                    baseProjection = buildResult.projection
                    updatedTurnProjectionCaches = buildResult.updatedTurnCaches
                    #if DEBUG || EDIT_FLOW_PERF
                        performanceSnapshot.projectionReuseFallbackCount += 1
                        performanceSnapshot.lastProjectionReusedTurnCount = 0
                    #endif
                }
            } else {
                let buildResult = rebuildProjection()
                baseProjection = buildResult.projection
                updatedTurnProjectionCaches = buildResult.updatedTurnCaches
                #if DEBUG || EDIT_FLOW_PERF
                    performanceSnapshot.lastProjectionReusedTurnCount = nil
                #endif
            }
        }
        let rawToolResultPayloadRenderRevisionByItemID: [UUID: Int]
        if capturedPayloadRevisionByItemID.isEmpty {
            rawToolResultPayloadRenderRevisionByItemID = [:]
        } else {
            var filtered: [UUID: Int] = [:]
            filtered.reserveCapacity(capturedPayloadRevisionByItemID.count)
            for block in baseProjection.workingBlocks {
                for row in block.rows where row.kind == .toolResult {
                    if let revision = capturedPayloadRevisionByItemID[row.id] {
                        filtered[row.id] = revision
                    }
                }
            }
            if filtered.count < capturedPayloadRevisionByItemID.count {
                for block in baseProjection.archivedBlocks {
                    for row in block.rows where row.kind == .toolResult {
                        if let revision = capturedPayloadRevisionByItemID[row.id] {
                            filtered[row.id] = revision
                        }
                    }
                    if filtered.count == capturedPayloadRevisionByItemID.count {
                        break
                    }
                }
            }
            rawToolResultPayloadRenderRevisionByItemID = filtered
        }
        let fullProjection = degradeCollapsedTranscriptBlocksIfNeeded(
            baseProjection,
            isColdLoad: isColdLoad && degradeCollapsedBlocksOnColdLoad
        )
        // The sanitizer already validated the equal prefix. With the same protection and no
        // archived turns at or after `sanitizeReusedTurnCount`, no archived projection block can change.
        // Forward that existing proof; do not compare/scan the archive a second time here.
        let reusesPreviousArchive: Bool = {
            guard !isColdLoad,
                  previousBaseProjection != nil,
                  previousArchivedSnapshot != nil, canReplaceFinalTurn,
                  projectionProtection == previousProjectionProtection,
                  sanitizeReusedTurnCount > 0,
                  let previousSanitizedTranscript
            else {
                return false
            }
            if trustedIncrementalFinalTurnStartSequenceIndex != nil,
               sanitizeReusedTurnCount == sanitizedTranscript.turns.count - 1,
               previousSanitizedTranscript.turns.count == sanitizedTranscript.turns.count,
               previousSanitizedTranscript.turns.last?.id == sanitizedTranscript.turns.last?.id,
               previousSanitizedTranscript.turns.last?.retentionTier == .full,
               sanitizedTranscript.turns.last?.retentionTier == .full
            {
                return true
            }
            return previousSanitizedTranscript.turns.dropFirst(sanitizeReusedTurnCount)
                .allSatisfy { $0.retentionTier != .archived }
                && sanitizedTranscript.turns.dropFirst(sanitizeReusedTurnCount)
                .allSatisfy { $0.retentionTier != .archived }
        }()
        let workingProjection = fastWorkingProjection
            ?? AgentTranscriptProjectionBuilder.workingProjection(from: fullProjection)
        let archivedSnapshot: AgentArchivedTranscriptSnapshot = if reusesPreviousArchive, let previousArchivedSnapshot {
            previousArchivedSnapshot
        } else {
            AgentTranscriptProjectionBuilder.archivedSnapshot(from: fullProjection)
        }
        let projection = isCompressedHistoryRevealed ? fullProjection : workingProjection
        let projectionCounts: AgentTranscriptProjectionCounts = if reusesPreviousArchive, let previousArchivedSnapshot {
            AgentTranscriptProjectionBuilder.projectionCounts(
                workingBlocks: baseProjection.workingBlocks,
                archivedPresentedRowCount: previousArchivedSnapshot.presentedRowCount
            )
        } else {
            AgentTranscriptProjectionBuilder.projectionCounts(for: baseProjection)
        }
        let canonicalVisibleRowCount = projectionCounts.canonicalVisibleRowCount
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled, let previousBaseProjection {
                // Keep identity hashing lazy when only other metrics are requested.
                AgentTranscriptDebugInstrumentation.emitProjectionIdentity({
                    let previousRows = previousBaseProjection.archivedRows + previousBaseProjection.workingRows
                    let newRows = baseProjection.archivedRows + baseProjection.workingRows
                    let previousBlocks = previousBaseProjection.archivedBlocks + previousBaseProjection.workingBlocks
                    let newBlocks = baseProjection.archivedBlocks + baseProjection.workingBlocks
                    let previousRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(previousRows)
                    let newRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(newRows)
                    let previousRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(previousRows)
                    let newRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(newRows)
                    let previousBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(previousBlocks)
                    let newBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(newBlocks)
                    let previousBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(previousBlocks)
                    let newBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(newBlocks)
                    return .init(
                        previousRowCount: previousRows.count,
                        newRowCount: newRows.count,
                        previousBlockCount: previousBlocks.count,
                        newBlockCount: newBlocks.count,
                        rowSemanticDigest: newRowSemanticDigest,
                        previousRowSemanticDigest: previousRowSemanticDigest,
                        rowIdentityDigest: newRowIdentityDigest,
                        previousRowIdentityDigest: previousRowIdentityDigest,
                        blockSemanticDigest: newBlockSemanticDigest,
                        previousBlockSemanticDigest: previousBlockSemanticDigest,
                        blockIdentityDigest: newBlockIdentityDigest,
                        previousBlockIdentityDigest: previousBlockIdentityDigest,
                        rowIdentityDrift: newRowSemanticDigest == previousRowSemanticDigest && newRowIdentityDigest != previousRowIdentityDigest,
                        blockIdentityDrift: newBlockSemanticDigest == previousBlockSemanticDigest && newBlockIdentityDigest != previousBlockIdentityDigest
                    )
                }())
            }
        #endif
        #if DEBUG || EDIT_FLOW_PERF
            let buildDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - buildStartedAt) * 1000)
            performanceSnapshot.projectionBuildCount += 1
            performanceSnapshot.lastProjectionBuildDurationMS = buildDurationMS
            performanceSnapshot.lastPayloadCaptureDurationMS = payloadCaptureDurationMS
            performanceSnapshot.maxPayloadCaptureDurationMS = max(
                performanceSnapshot.maxPayloadCaptureDurationMS ?? 0,
                payloadCaptureDurationMS
            )
            performanceSnapshot.lastSanitizeDurationMS = sanitizeDurationMS
            performanceSnapshot.maxSanitizeDurationMS = max(
                performanceSnapshot.maxSanitizeDurationMS ?? 0,
                sanitizeDurationMS
            )
            performanceSnapshot.maxProjectionBuildDurationMS = max(
                performanceSnapshot.maxProjectionBuildDurationMS ?? 0,
                buildDurationMS
            )
            performanceSnapshot.lastPayloadCaptureScannedItemCount = payloadScannedItemCount
            performanceSnapshot.lastSanitizedActivityCount = sanitizedActivityCount
            performanceSnapshot.retainedRawPayloadEntryCount = capturedPayloadByItemID.count
            performanceSnapshot.retainedRawPayloadTotalBytes = capturedPayloadBytes
            let toolProcessingMetrics = processingContext.snapshotMetrics()
            performanceSnapshot.lastToolProcessingMetrics = toolProcessingMetrics
            performanceSnapshot.cumulativeToolProcessingMetrics.add(toolProcessingMetrics)
            EditFlowPerf.event(
                EditFlowPerf.Stage.Transcript.toolProcessing,
                EditFlowPerf.Dimensions(
                    sanitizedActivityCount: sanitizedActivityCount,
                    retainedPayloadCount: capturedPayloadByItemID.count,
                    retainedPayloadBytes: capturedPayloadBytes,
                    jsonParseAttemptCount: toolProcessingMetrics.jsonParseAttemptCount,
                    jsonParseCacheHitCount: toolProcessingMetrics.jsonParseCacheHitCount,
                    jsonParseCacheMissCount: toolProcessingMetrics.jsonParseCacheMissCount,
                    jsonParseSuccessCount: toolProcessingMetrics.jsonParseSuccessCount,
                    jsonParseFailureCount: toolProcessingMetrics.jsonParseFailureCount,
                    jsonParseByteCount: toolProcessingMetrics.jsonParseByteCount,
                    toolExecutionCacheHitCount: toolProcessingMetrics.toolExecutionCacheHitCount,
                    toolExecutionCacheMissCount: toolProcessingMetrics.toolExecutionCacheMissCount,
                    bashMetadataCacheHitCount: toolProcessingMetrics.bashMetadataCacheHitCount,
                    bashMetadataCacheMissCount: toolProcessingMetrics.bashMetadataCacheMissCount,
                    regexCaptureCallCount: toolProcessingMetrics.regexCaptureCallCount
                )
            )
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.projectionBuild,
                projectionSignpost,
                EditFlowPerf.Dimensions(
                    outcome: performanceSnapshot.lastProjectionReusedTurnCount.map { $0 > 0 ? "reused_prefix" : "fallback" } ?? "built",
                    lineCount: canonicalVisibleRowCount,
                    sourceItemCount: sourceItems.count,
                    retainedPayloadCount: capturedPayloadByItemID.count,
                    retainedPayloadBytes: capturedPayloadBytes
                )
            )
            if isColdLoad {
                performanceSnapshot.lastColdLoadProjectionBuildDurationMS = buildDurationMS
            }
        #endif
        return AgentBuiltTranscriptPresentation(
            localInputSeed: core.localInputSeed,
            transcript: sanitizedTranscript,
            baseProjection: baseProjection,
            fullProjection: fullProjection,
            workingProjection: workingProjection,
            projection: projection,
            turnProjectionCaches: updatedTurnProjectionCaches,
            archivedSnapshot: archivedSnapshot,
            reusesPreviousArchive: reusesPreviousArchive,
            projectionProtection: projectionProtection,
            canonicalVisibleRowCount: canonicalVisibleRowCount,
            projectionCounts: projectionCounts,
            analyticsSnapshot: core.analyticsSnapshot,
            sanitizedActivityCount: sanitizedActivityCount,
            performanceSnapshot: performanceSnapshot,
            rawToolResultPayloadRenderRevisionByItemID: rawToolResultPayloadRenderRevisionByItemID
        )
    }

    package nonisolated static func rebuildEphemeralToolResultPayloadMap(
        from items: [AgentChatItem],
        context: AgentToolResultProcessingContext? = nil,
        diagnosticContext: String? = nil
    ) -> [UUID: String] {
        var payloadByItemID: [UUID: String] = [:]
        var firstRetainedItemByID: [UUID: (index: Int, item: AgentChatItem)] = [:]
        for (index, item) in items.enumerated() {
            guard let retainedPayload = AgentToolResultPersistencePolicy.retainedEphemeralRawPayload(for: item, context: context) else {
                continue
            }
            if let firstPayload = payloadByItemID[item.id] {
                let first = firstRetainedItemByID[item.id] ?? (index: index, item: item)
                AgentSourceItemIDRepair.logDuplicateRetainedToolResultPayload(
                    duplicateID: item.id,
                    firstIndex: first.index,
                    duplicateIndex: index,
                    firstItem: first.item,
                    duplicateItem: item,
                    firstPayload: firstPayload,
                    duplicatePayload: retainedPayload,
                    context: diagnosticContext,
                    toolResultContext: context
                )
                continue
            }
            payloadByItemID[item.id] = retainedPayload
            firstRetainedItemByID[item.id] = (index, item)
        }
        return payloadByItemID
    }

    package nonisolated static func commonEqualTurnPrefixCount(
        in transcript: AgentTranscript,
        previousTranscript: AgentTranscript?
    ) -> Int {
        guard let previousTranscript else { return 0 }
        let limit = min(transcript.turns.count, previousTranscript.turns.count)
        guard limit > 0 else { return 0 }
        var count = 0
        while count < limit,
              transcript.turns[count] == previousTranscript.turns[count]
        {
            count += 1
        }
        return count
    }

    private nonisolated static func degradeCollapsedTranscriptBlocksIfNeeded(
        _ projection: AgentTranscriptProjection,
        isColdLoad: Bool
    ) -> AgentTranscriptProjection {
        guard isColdLoad else { return projection }
        return AgentTranscriptProjection(
            workingBlocks: projection.workingBlocks.map(degradeCollapsedTranscriptBlockIfNeeded),
            archivedBlocks: projection.archivedBlocks.map(degradeCollapsedTranscriptBlockIfNeeded),
            workingRows: projection.workingRows,
            archivedRows: projection.archivedRows,
            rowAnchorIndex: projection.rowAnchorIndex,
            anchorBlockIndex: projection.anchorBlockIndex,
            workingUnitCount: projection.workingUnitCount
        )
    }

    private nonisolated static func degradeCollapsedTranscriptBlockIfNeeded(
        _ block: AgentTranscriptRenderBlock
    ) -> AgentTranscriptRenderBlock {
        guard block.defaultPresentation == .collapsed else { return block }
        if block.kind == .activityCluster, !block.rows.isEmpty {
            return AgentTranscriptRenderBlock(
                id: block.id,
                kind: block.kind,
                turnID: block.turnID,
                spanID: block.spanID,
                retentionTier: block.retentionTier,
                rows: [],
                isArchived: block.isArchived,
                primaryAnchor: block.primaryAnchor,
                anchorActivityID: block.anchorActivityID,
                activityIDs: block.activityIDs,
                clusterSummary: block.clusterSummary,
                groupedHistory: block.groupedHistory,
                defaultPresentation: block.defaultPresentation
            )
        }
        guard block.kind == .groupedHistory,
              let groupedHistory = block.groupedHistory,
              !groupedHistory.sections.isEmpty
        else {
            return block
        }
        return AgentTranscriptRenderBlock(
            id: block.id,
            kind: block.kind,
            turnID: block.turnID,
            spanID: block.spanID,
            retentionTier: block.retentionTier,
            rows: block.rows,
            isArchived: block.isArchived,
            primaryAnchor: block.primaryAnchor,
            anchorActivityID: block.anchorActivityID,
            activityIDs: block.activityIDs,
            clusterSummary: block.clusterSummary,
            groupedHistory: .init(summary: groupedHistory.summary, sections: []),
            defaultPresentation: block.defaultPresentation
        )
    }
}
