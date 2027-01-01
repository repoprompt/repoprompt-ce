import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentDerivedTranscriptRefreshReason: String {
    case liveMutation
    case saveSession
    case coldLoad
    case manualRefresh
}

/// Runtime transcript refresh and save snapshots. Optional publication is composed by the
/// caller after this synchronous state transition; no selected tab controls owned state.
@MainActor
package enum AgentSessionTranscriptRefreshRuntime {
    package nonisolated static let pendingToolFinalizationNonToolBoundary = 200

    package struct SavePreparation {
        package let snapshot: AgentPersistableTranscriptSnapshot
        package let shouldRefreshPresentation: Bool
        package let sourceItemsRevision: Int
    }

    /// Only immutable values cross the actor boundary. Keep session membership, binding and
    /// publication with the original writer. The same calculation also handles synchronous saves.
    private struct SaveInput {
        let state: AgentDerivedTranscriptSyncState
        let items: [AgentChatItem]
        let transcript: AgentTranscript
        let viewport: AgentTranscriptViewportState
        let mutationGeneration: UInt64
        let transcriptRevision: UInt64
        let active: Bool
        let cached: Bool
        let canReusePreviousDisplayProjection: Bool
        let previous: AgentBuiltTranscriptPresentation?
        let inputs: AgentSessionLinkRetainedLocalInputIndex
        let ephemeral: AgentEphemeralToolResultPayloadStore
        let compressedHistoryRevealed: Bool
    }

    private struct SaveResult {
        let snapshot: AgentPersistableTranscriptSnapshot
        let presentation: AgentBuiltTranscriptPresentation?
        let reconciledItems: [AgentChatItem]?
    }

    private struct RefreshInput {
        let tabID: UUID
        let reason: AgentDerivedTranscriptRefreshReason
        let buildDisplayProjection: Bool
        let canReusePreviousDisplayProjection: Bool
        let workingItemsSnapshot: [AgentChatItem]
        let sourceItemsRevisionAtStart: Int
        let nextSequenceIndex: Int
        let runState: AgentSessionRunState
        let selectedAgent: AgentProviderKind
        let hasPendingQuestionUI: Bool
        let hasPendingAskUser: Bool
        let existingTranscript: AgentTranscript
        let remoteTranscriptMutationRevision: UInt64
        let previousCanonicalCounts: AgentTranscriptProjectionCounts?
        let displayedPrefix: AgentTranscriptDisplayPrefix?
        let canonicalIsCurrent: Bool
        let viewportState: AgentTranscriptViewportState
        let projectionProtection: AgentTranscriptProjectionProtection
        let pendingMutationSummary: AgentPendingSourceItemsMutationSummary?
        let ephemeralPayloadByItemID: [UUID: String]
        let ephemeralPayloadRevisionByItemID: [UUID: Int]
        let localInputIndexEpoch: UUID
        let localInputIndexRevision: UInt64
        let trackedLocalInputIDs: Set<UUID>
        let baseTranscriptProjection: AgentTranscriptProjection
        let workingTranscriptProjection: AgentTranscriptProjection
        let archivedTranscriptSnapshot: AgentArchivedTranscriptSnapshot
        let transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot
        let turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache]
        let transcriptProjectionProtection: AgentTranscriptProjectionProtection
        let isCompressedHistoryRevealed: Bool
        let previousPerformanceSnapshot: AgentTranscriptPerformanceSnapshot
    }

    private struct IncrementalSummaryOnlyCompaction {
        let index: Int
        let compactedItem: AgentChatItem
        let retainedRawPayload: String
    }

    private enum RefreshPayload {
        case full(AgentBuiltTranscriptPresentation)
        case canonicalOnly(AgentCanonicalTranscriptUpdate)

        var transcript: AgentTranscript {
            switch self {
            case let .full(presentation): presentation.transcript
            case let .canonicalOnly(update): update.transcript
            }
        }

        var projectionProtection: AgentTranscriptProjectionProtection {
            switch self {
            case let .full(presentation): presentation.projectionProtection
            case let .canonicalOnly(update): update.projectionProtection
            }
        }

        var sanitizedActivityCount: Int {
            switch self {
            case let .full(presentation): presentation.sanitizedActivityCount
            case let .canonicalOnly(update): update.sanitizedActivityCount
            }
        }

        var includesDisplayProjection: Bool {
            if case .full = self { return true }
            return false
        }
    }

    private struct RefreshOutput {
        let payload: RefreshPayload
        let incrementalCompaction: IncrementalSummaryOnlyCompaction?
        let trimmedWorkingItems: [AgentChatItem]?
    }

    #if DEBUG
        private nonisolated static let offMainRefreshGates = OSAllocatedUnfairLock<[UUID: @Sendable (Bool) async -> Void]>(
            initialState: [:]
        )

        package static func test_setOffMainRefreshComputeGate(for tabID: UUID, _ gate: (@Sendable (Bool) async -> Void)?) {
            offMainRefreshGates.withLock { $0[tabID] = gate }
        }
    #endif

    package static func prepareSave(
        for session: AgentTabSession,
        isActiveOwnedForSave: Bool,
        hasDisplayReadersForBackgroundSave: Bool = false,
        perfRecorder: any AgentModePerfRecording,
        diagnosticPresentationID: @autoclosure () -> String,
        didRefreshDerivedState: (AgentTabSession) -> Void = { _ in }
    ) -> SavePreparation {
        let repaired = repairPendingToolsIfNeeded(for: session, active: isActiveOwnedForSave, perfRecorder: perfRecorder) == .repaired
        if repaired || (!isActiveOwnedForSave && hasPendingRefresh(for: session)) {
            refreshDerivedTranscriptState(
                for: session,
                reason: repaired ? .saveSession : session.pendingDerivedTranscriptRefreshReason ?? .liveMutation,
                buildDisplayProjection: isActiveOwnedForSave || hasDisplayReadersForBackgroundSave
            )
            didRefreshDerivedState(session)
        }
        let input = captureSaveInput(for: session, isActiveOwnedForSave: isActiveOwnedForSave)
        return applySaveResult(
            buildSaveResult(input), input: input, to: session, perfRecorder: perfRecorder, diagnosticPresentationID: diagnosticPresentationID
        )
    }

    package static func prepareSaveAsync(
        for session: AgentTabSession,
        isActiveOwnedForSave: () -> Bool,
        scope: AgentSessionRuntimeStore.Scope? = nil,
        perfRecorder: any AgentModePerfRecording,
        diagnosticPresentationID: () -> String,
        admissionIsCurrent: () -> Bool,
        didRefreshDerivedState: (AgentTabSession) -> Void = { _ in }
    ) async -> SavePreparation? {
        let binding = session.currentRestorationBindingToken
        let interruptedRepair = session.pendingDerivedTranscriptRefreshReason == .saveSession && session.derivedTranscriptRefreshTask == nil
        let outcome = repairPendingToolsIfNeeded(for: session, active: isActiveOwnedForSave(), scope: scope, perfRecorder: perfRecorder)
        guard outcome != .lostOwnership else { return nil }
        if outcome == .repaired || interruptedRepair {
            // Repair silently replaced source rows and retired their old refresh. Give the
            // writer's observation runtime responsibility for the replacement, including
            // canonical-only maintenance and reader changes while the worker is running.
            if let scope {
                guard let repair = scope.observation.schedulePendingToolRepairRefresh(for: session) else { return nil }
                await repair.value
                guard admissionIsCurrent(), session.currentRestorationBindingToken == binding,
                      scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false)
                else { return nil }
            } else {
                // A standalone session has no observation worker to finish the repair.
                refreshDerivedTranscriptState(
                    for: session,
                    reason: .saveSession,
                    buildDisplayProjection: isActiveOwnedForSave()
                )
                didRefreshDerivedState(session)
            }
        }
        let input = captureSaveInput(for: session, isActiveOwnedForSave: isActiveOwnedForSave())
        let result: SaveResult
        if input.cached {
            result = buildSaveResult(input)
        } else {
            result = await buildSaveResultOffMain(input)
            // Never install a computed projection, trim source rows or run a fallback for
            // an owner that lost admission while compaction was in flight.
            guard admissionIsCurrent(), session.currentRestorationBindingToken == binding else { return nil }
            let active = isActiveOwnedForSave()
            guard active == input.active, matchesSaveInput(input, session: session) else {
                // An admitted save must still complete if the stream advanced or the user
                // scrolled. Take one fresh, atomic snapshot instead of chasing a moving target.
                if let scope, !scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false) {
                    return nil
                }
                return prepareSave(
                    for: session,
                    isActiveOwnedForSave: active,
                    hasDisplayReadersForBackgroundSave: scope?.presentation.hasTranscriptDisplayReaders(for: session) == true,
                    perfRecorder: perfRecorder,
                    diagnosticPresentationID: diagnosticPresentationID(),
                    didRefreshDerivedState: didRefreshDerivedState
                )
            }
        }
        return applySaveResult(result, input: input, to: session, perfRecorder: perfRecorder, diagnosticPresentationID: diagnosticPresentationID)
    }

    private static func matchesSaveInput(_ input: SaveInput, session: AgentTabSession) -> Bool {
        let protection = transcriptProjectionProtection(for: session)
        guard session.persistenceMutationGeneration == input.mutationGeneration,
              AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: protection) == input.state,
              session.transcriptViewportState == input.viewport,
              session.remoteTranscriptMutationRevision == input.transcriptRevision,
              session.items == input.items
        else { return false }
        guard input.active else { return true }
        return session.isCompressedHistoryRevealed == input.compressedHistoryRevealed
            && session.localInputIndex.epoch == input.inputs.epoch
            && session.localInputIndex.revision == input.inputs.revision
            && session.ephemeralToolResultPayloads == input.ephemeral
    }

    private enum PendingToolRepair {
        case unchanged, repaired, lostOwnership
    }

    private static func repairPendingToolsIfNeeded(
        for session: AgentTabSession, active: Bool, scope: AgentSessionRuntimeStore.Scope? = nil, perfRecorder: any AgentModePerfRecording
    ) -> PendingToolRepair {
        guard !session.runState.isActive else { return .unchanged }
        var items = session.items
        let repairedCount = AgentTranscriptIO.finalizePendingToolCalls(
            in: &items,
            terminalState: session.runState,
            includeExplicitRepoPromptToolCalls: session.selectedAgent == .codexExec || session.selectedAgent.acpProviderID != nil,
            nonToolBoundary: pendingToolFinalizationNonToolBoundary
        )
        guard repairedCount > 0 else { return .unchanged }
        // Workspace resolution can suspend before preparation. A competing writer must
        // leave both the original pending calls and their scheduled work untouched.
        if let scope, !scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false) {
            return .lostOwnership
        }
        session.setItemsSilentlyForPendingToolFinalizationRepair(items)
        session.isDirty = true
        #if DEBUG
            perfRecorder.increment("save.session.localPendingToolRepair", tabID: session.tabID)
            perfRecorder.event(
                "save.session.localPendingToolRepair",
                tabID: session.tabID,
                fields: ["activeOwned": String(active), "repairedCount": String(repairedCount)]
            )
        #endif
        return .repaired
    }

    private static func hasPendingRefresh(for session: AgentTabSession) -> Bool {
        session.derivedTranscriptRefreshTask != nil || session.pendingDerivedTranscriptRefreshReason != nil
    }

    private static func captureSaveInput(for session: AgentTabSession, isActiveOwnedForSave: Bool) -> SaveInput {
        let state = AgentSessionTranscriptRuntime.syncState(
            for: session, projectionProtection: transcriptProjectionProtection(for: session)
        )
        // A cached canonical snapshot is sufficient for a background save. Active saves
        // may reconcile the source and cancel catch-up, so they must also own current rows.
        // An ordinary background save neither drains nor cancels pending observation work.
        let cached = (isActiveOwnedForSave || !hasPendingRefresh(for: session))
            && session.derivedTranscriptSyncState == state
            && (!isActiveOwnedForSave || (session.displayProjectionMatchesTranscript && session.displayProjectionSyncState == state))
        return SaveInput(
            state: state, items: session.items, transcript: session.transcript, viewport: session.transcriptViewportState,
            mutationGeneration: session.persistenceMutationGeneration, transcriptRevision: session.remoteTranscriptMutationRevision,
            active: isActiveOwnedForSave, cached: cached,
            canReusePreviousDisplayProjection: session.displayProjectionMatchesTranscript,
            previous: cached || isActiveOwnedForSave ? builtTranscriptPresentationSnapshot(for: session) : nil,
            inputs: session.localInputIndex, ephemeral: session.ephemeralToolResultPayloads,
            compressedHistoryRevealed: session.isCompressedHistoryRevealed
        )
    }

    /// Capture the live working suffix at the read boundary. A pending display refresh
    /// still owns its own publication and must not be joined or cancelled by an export.
    package static func transcriptForExport(for session: AgentTabSession) async -> AgentTranscript {
        let state = AgentSessionTranscriptRuntime.syncState(
            for: session, projectionProtection: transcriptProjectionProtection(for: session)
        )
        guard session.derivedTranscriptSyncState != state else { return session.transcript }
        return await buildExportOffMain(transcript: session.transcript, items: session.items, state: state)
    }

    @concurrent
    private nonisolated static func buildExportOffMain(
        transcript: AgentTranscript, items: [AgentChatItem], state: AgentDerivedTranscriptSyncState
    ) async -> AgentTranscript {
        rebuildLiveTranscript(transcript: transcript, items: items, state: state)
    }

    nonisolated static func rebuildLiveTranscript(
        transcript: AgentTranscript, items: [AgentChatItem], state: AgentDerivedTranscriptSyncState
    ) -> AgentTranscript {
        AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: transcript, workingItems: items, terminalState: state.runState,
            nextSequenceIndex: state.nextSequenceIndex,
            policy: .liveSession(hidePendingQuestionToolCall: state.hidePendingQuestionToolCall),
            protection: state.projectionProtection
        )
    }

    @concurrent
    private nonisolated static func buildSaveResultOffMain(_ input: SaveInput) async -> SaveResult {
        buildSaveResult(input)
    }

    private nonisolated static func buildSaveResult(_ input: SaveInput) -> SaveResult {
        let presentation: AgentBuiltTranscriptPresentation
        if input.cached, let previous = input.previous {
            presentation = previous
        } else {
            let transcript = rebuildLiveTranscript(transcript: input.transcript, items: input.items, state: input.state)
            guard let previous = input.previous else {
                let snapshot = persistableSnapshot(
                    from: transcript, previousSanitizedTranscript: input.transcript, workingItems: input.items
                )
                return SaveResult(snapshot: snapshot, presentation: nil, reconciledItems: nil)
            }
            presentation = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
                from: transcript,
                sourceItems: input.items,
                precomputedEphemeralPayloadByItemID: input.ephemeral.payloadByItemID,
                precomputedEphemeralPayloadRevisionByItemID: input.ephemeral.revisionByItemID,
                selectedAgent: input.state.selectedAgent,
                previousPerformanceSnapshot: previous.performanceSnapshot,
                trackedLocalInputIDs: Set(input.inputs.records.map(\.itemID)),
                previousSanitizedTranscript: input.transcript,
                previousBaseProjection: input.canReusePreviousDisplayProjection ? previous.baseProjection : nil,
                previousTurnProjectionCaches: input.canReusePreviousDisplayProjection ? previous.turnProjectionCaches : [:],
                previousProjectionProtection: input.canReusePreviousDisplayProjection ? previous.projectionProtection : .none,
                projectionProtection: transcriptProjectionProtection(for: transcript, viewportState: input.viewport),
                isCompressedHistoryRevealed: input.compressedHistoryRevealed,
                isColdLoad: false
            )
        }

        let snapshot = AgentPersistableTranscriptSnapshot(
            transcript: presentation.transcript,
            projectionCounts: presentation.projectionCounts,
            canonicalVisibleRowCount: presentation.canonicalVisibleRowCount,
            lastUserMessageAt: AgentTranscriptIO.lastUserInteractionDate(in: presentation.transcript)
                ?? AgentTranscriptIO.lastUserInteractionDate(in: input.items)
        )
        let policy = AgentTranscriptImportPolicy.liveSession(hidePendingQuestionToolCall: input.state.hidePendingQuestionToolCall)
        let shouldReconcile = input.active && (
            AgentTranscriptIO.containsExcludedLegacyItems(input.items, policy: policy)
                || AgentTranscriptIO.fullDetailTurnEnvelopeChanged(from: input.transcript, to: presentation.transcript)
                || (!input.cached && presentation.sanitizedActivityCount > 0)
        )
        return SaveResult(
            snapshot: snapshot,
            presentation: input.active && !input.cached ? presentation : nil,
            reconciledItems: shouldReconcile
                ? AgentTranscriptIO.workingSourceItems(from: presentation.transcript, preservingLiveInputFrom: input.items)
                : nil
        )
    }

    private static func applySaveResult(
        _ result: SaveResult,
        input: SaveInput,
        to session: AgentTabSession,
        perfRecorder: any AgentModePerfRecording,
        diagnosticPresentationID: () -> String
    ) -> SavePreparation {
        // A save may remove excluded source items, but cannot acknowledge a newer
        // message appended synchronously by an observer during that reconciliation.
        var snapshotRevision = input.state.sourceItemsRevision
        var changed = false
        if let presentation = result.presentation, let previous = input.previous {
            applyBuiltTranscriptPresentation(presentation, sourceItems: input.items, to: session)
            changed = session.transcript != previous.transcript
                || session.baseTranscriptProjection != previous.baseProjection
                || session.transcriptProjection != previous.projection
                || session.transcriptProjectionProtection != previous.projectionProtection
        } else if !input.active, !input.cached {
            #if DEBUG
                perfRecorder.increment("save.session.persistenceOnlySnapshot", tabID: session.tabID)
                perfRecorder.event("save.session.persistenceOnlySnapshot", tabID: session.tabID, fields: [
                    "currentTabID": diagnosticPresentationID(), "sourceItemsRevision": String(session.sourceItemsRevision)
                ])
            #endif
        }
        if let reconciled = result.reconciledItems, reconciled != session.items,
           session.sourceItemsRevision == snapshotRevision
        {
            let revision = snapshotRevision
            snapshotRevision &+= 1
            session.setItemsSilentlyForRetentionCompaction(reconciled)
            markDerivedTranscriptSynchronized(
                for: session,
                afterCompacting: revision,
                projectionProtection: session.transcriptProjectionProtection,
                includeDisplayProjection: session.displayProjectionMatchesTranscript
            )
            changed = true
        }
        return SavePreparation(snapshot: result.snapshot, shouldRefreshPresentation: changed, sourceItemsRevision: snapshotRevision)
    }

    private nonisolated static func logCodexDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard CodexDebugLogging.isEnabled else { return }
            print(message())
        #endif
    }

    private static func markDerivedTranscriptSynchronized(
        for session: AgentTabSession,
        afterCompacting revision: Int,
        projectionProtection: AgentTranscriptProjectionProtection,
        includeDisplayProjection: Bool
    ) {
        // A source observer may have appended more input synchronously during compaction.
        guard session.sourceItemsRevision == revision &+ 1 else { return }
        let state = AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: projectionProtection)
        session.derivedTranscriptSyncState = state
        if includeDisplayProjection {
            session.displayProjectionSyncState = state
        }
    }

    package static func refreshDerivedTranscriptState(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason = .manualRefresh,
        buildDisplayProjection: Bool = true
    ) {
        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
        let input = captureRefreshInput(
            for: session,
            reason: reason,
            buildDisplayProjection: buildDisplayProjection
        )
        session.pendingSourceItemsMutationSummary = nil
        session.pendingDerivedTranscriptRefreshReason = nil
        #if DEBUG || EDIT_FLOW_PERF
            let refreshStartedAt = CFAbsoluteTimeGetCurrent()
        #else
            let refreshStartedAt: CFAbsoluteTime = 0
        #endif
        let refreshSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.refreshTotal,
            EditFlowPerf.Dimensions(
                status: reason.rawValue,
                outcome: buildDisplayProjection ? "display" : "canonical_only",
                sourceItemCount: input.workingItemsSnapshot.count
            )
        )
        let output = computeDerivedTranscriptRefresh(input)
        applyDerivedTranscriptRefreshOutput(
            output,
            input: input,
            to: session,
            refreshSignpost: refreshSignpost,
            refreshStartedAt: refreshStartedAt
        )
    }

    /// Snapshots immutable transcript inputs on `@MainActor`, performs transcript import,
    /// sanitization, optional display projection construction, and retention-compaction calculation
    /// off `@MainActor`, then commits the built result only if the session did not advance while in flight.
    package static func refreshDerivedTranscriptStateOffMain(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        buildDisplayProjection: Bool = true,
        isCurrent: () -> Bool
    ) async -> Bool {
        let input = captureRefreshInput(
            for: session,
            reason: reason,
            buildDisplayProjection: buildDisplayProjection
        )
        #if DEBUG || EDIT_FLOW_PERF
            let refreshStartedAt = CFAbsoluteTimeGetCurrent()
        #else
            let refreshStartedAt: CFAbsoluteTime = 0
        #endif
        let refreshSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.refreshTotal,
            EditFlowPerf.Dimensions(
                status: reason.rawValue,
                outcome: buildDisplayProjection ? "display" : "canonical_only",
                sourceItemCount: input.workingItemsSnapshot.count
            )
        )
        let output = await computeDerivedTranscriptRefreshOffMain(input)
        guard isCurrent(), matchesRefreshInput(input, session: session) else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.refreshTotal,
                refreshSignpost,
                EditFlowPerf.Dimensions(
                    status: reason.rawValue,
                    outcome: "stale",
                    sourceItemCount: session.items.count
                )
            )
            return false
        }
        // Clear pending refresh bookkeeping synchronously before applying so retention
        // compaction cannot cancel the currently finishing refresh task.
        session.derivedTranscriptRefreshTask = nil
        session.pendingSourceItemsMutationSummary = nil
        session.pendingDerivedTranscriptRefreshReason = nil
        applyDerivedTranscriptRefreshOutput(
            output,
            input: input,
            to: session,
            refreshSignpost: refreshSignpost,
            refreshStartedAt: refreshStartedAt
        )
        return true
    }

    /// Compute against the proposed terminal state without changing the running session. The
    /// result is consumed only after the barrier has validated the attempt and installed that state.
    static func prepareTerminalRefresh(
        for session: AgentTabSession,
        terminalState: AgentSessionRunState,
        buildDisplayProjection: Bool
    ) async -> AgentDispatchCondition {
        let generation = session.derivedTranscriptRefreshGeneration
        let reason = session.pendingDerivedTranscriptRefreshReason ?? .liveMutation
        let input = captureRefreshInput(
            for: session,
            reason: reason,
            buildDisplayProjection: buildDisplayProjection,
            terminalState: terminalState
        )
        let startedAt = CFAbsoluteTimeGetCurrent()
        let output = await computeDerivedTranscriptRefreshOffMain(input)
        return {
            guard session.derivedTranscriptRefreshGeneration == generation,
                  session.pendingDerivedTranscriptRefreshReason ?? .liveMutation == reason,
                  matchesRefreshInput(input, session: session)
            else { return false }

            session.derivedTranscriptRefreshGeneration &+= 1
            session.derivedTranscriptRefreshTask?.cancel()
            session.derivedTranscriptRefreshTask = nil
            session.pendingSourceItemsMutationSummary = nil
            session.pendingDerivedTranscriptRefreshReason = nil
            applyDerivedTranscriptRefreshOutput(
                output, input: input, to: session, refreshSignpost: nil, refreshStartedAt: startedAt
            )
            return true
        }
    }

    private static func captureRefreshInput(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        buildDisplayProjection: Bool,
        terminalState: AgentSessionRunState? = nil
    ) -> RefreshInput {
        let existingTranscript = session.transcript
        let viewportState = session.transcriptViewportState
        let projectionProtection = transcriptProjectionProtection(
            for: existingTranscript,
            viewportState: viewportState
        )
        let canonical = session.uiState.canonicalProjection.flatMap {
            $0.revision == session.remoteTranscriptMutationRevision ? $0 : nil
        }
        let countsAreCurrent = canonical != nil
            || session.uiState.validatedReplyPresentationProjectionCountsRevision == session.remoteTranscriptMutationRevision
        let canReusePreviousDisplayProjection = buildDisplayProjection
            && (session.displayProjectionMatchesTranscript || canonical?.displayedPrefix != nil)
        return RefreshInput(
            tabID: session.tabID,
            reason: reason,
            buildDisplayProjection: buildDisplayProjection,
            canReusePreviousDisplayProjection: canReusePreviousDisplayProjection,
            workingItemsSnapshot: session.items,
            sourceItemsRevisionAtStart: session.sourceItemsRevision,
            nextSequenceIndex: session.nextSequenceIndex,
            runState: terminalState ?? session.runState,
            selectedAgent: session.selectedAgent,
            hasPendingQuestionUI: session.hasPendingQuestionUI,
            hasPendingAskUser: session.pendingAskUser != nil,
            existingTranscript: existingTranscript,
            remoteTranscriptMutationRevision: session.remoteTranscriptMutationRevision,
            previousCanonicalCounts: countsAreCurrent ? session.transcriptProjectionCounts : nil,
            displayedPrefix: !buildDisplayProjection && session.displayProjectionMatchesTranscript
                ? AgentTranscriptDisplayPrefix(displayed: existingTranscript) : canonical?.displayedPrefix,
            canonicalIsCurrent: canonical != nil && (terminalState == nil || terminalState == session.runState)
                && canReuseDerivedTranscriptForSave(for: session, projectionProtection: projectionProtection),
            viewportState: viewportState,
            projectionProtection: projectionProtection,
            pendingMutationSummary: reason == .liveMutation ? session.pendingSourceItemsMutationSummary : nil,
            ephemeralPayloadByItemID: session.ephemeralToolResultPayloadByItemID,
            ephemeralPayloadRevisionByItemID: session.ephemeralToolResultPayloadRevisionByItemID,
            localInputIndexEpoch: session.localInputIndex.epoch,
            localInputIndexRevision: session.localInputIndex.revision,
            trackedLocalInputIDs: Set(session.localInputIndex.records.map(\.itemID)),
            baseTranscriptProjection: canReusePreviousDisplayProjection ? session.baseTranscriptProjection : .empty,
            workingTranscriptProjection: canReusePreviousDisplayProjection ? session.workingTranscriptProjection : .empty,
            archivedTranscriptSnapshot: canReusePreviousDisplayProjection ? session.archivedTranscriptSnapshot : .empty,
            transcriptAnalyticsSnapshot: session.transcriptAnalyticsSnapshot,
            turnProjectionCaches: canReusePreviousDisplayProjection ? session.turnProjectionCaches : [:],
            transcriptProjectionProtection: session.transcriptProjectionProtection,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            previousPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )
    }

    private static func matchesRefreshInput(_ input: RefreshInput, session: AgentTabSession) -> Bool {
        session.sourceItemsRevision == input.sourceItemsRevisionAtStart
            && session.nextSequenceIndex == input.nextSequenceIndex
            && session.runState == input.runState
            && session.selectedAgent == input.selectedAgent
            && session.hasPendingQuestionUI == input.hasPendingQuestionUI
            && (session.pendingAskUser != nil) == input.hasPendingAskUser
            && session.remoteTranscriptMutationRevision == input.remoteTranscriptMutationRevision
            && (
                session.transcriptViewportState == input.viewportState
                    || transcriptProjectionProtection(for: session) == input.projectionProtection
            )
            && session.isCompressedHistoryRevealed == input.isCompressedHistoryRevealed
            && session.localInputIndex.epoch == input.localInputIndexEpoch
            && session.localInputIndex.revision == input.localInputIndexRevision
            && session.ephemeralToolResultPayloadRevisionByItemID == input.ephemeralPayloadRevisionByItemID
    }

    #if DEBUG
        private nonisolated static func currentThreadIsMain() -> Bool {
            Thread.isMainThread
        }
    #endif

    @concurrent
    private nonisolated static func computeDerivedTranscriptRefreshOffMain(_ input: RefreshInput) async -> RefreshOutput {
        #if DEBUG
            if let gate = offMainRefreshGates.withLock({ $0[input.tabID] }) {
                await gate(currentThreadIsMain())
            }
        #endif
        return computeDerivedTranscriptRefresh(input)
    }

    private nonisolated static func computeDerivedTranscriptRefresh(_ input: RefreshInput) -> RefreshOutput {
        let reason = input.reason
        let workingItemsSnapshot = input.workingItemsSnapshot
        let existingTranscript = input.existingTranscript
        let projectionProtection = input.projectionProtection
        let pendingMutationSummary = input.pendingMutationSummary
        #if DEBUG
            let debugMetricsEnabled = AgentTranscriptDebugInstrumentation.isEnabled
            let debugPendingMutationSummary: String?
            var debugIncrementalPath: String?
            let debugRefreshInputSignature: String?
            if debugMetricsEnabled {
                debugPendingMutationSummary = pendingMutationSummary.map {
                    [
                        "earliest=\($0.earliestChangedIndex)",
                        "latest=\($0.latestChangedIndex)",
                        "removal=\($0.containsRemoval)",
                        "replaceAll=\($0.containsReplaceAll)",
                        "user=\($0.containsUserMutation)",
                        "structural=\($0.containsStructuralMutation)",
                        "allowsIncremental=\($0.allowsIncrementalFinalTurnRebuild)"
                    ].joined(separator: ",")
                } ?? "nil"
                debugIncrementalPath = {
                    guard reason == .liveMutation else { return "full-rebuild:reason-\(reason.rawValue)" }
                    guard !input.hasPendingAskUser else { return "full-rebuild:pending-question" }
                    guard let pendingMutationSummary else { return "full-rebuild:missing-mutation-summary" }
                    guard pendingMutationSummary.allowsIncrementalFinalTurnRebuild else {
                        return "full-rebuild:mutation-disallows-incremental"
                    }
                    return "incremental-attempt"
                }()
                debugRefreshInputSignature = AgentTranscriptDebugInstrumentation.stableDigest([
                    AgentTranscriptDebugInstrumentation.itemIdentitySignature(workingItemsSnapshot),
                    "sourceRevision=\(input.sourceItemsRevisionAtStart)",
                    "nextSequence=\(input.nextSequenceIndex)",
                    "runState=\(input.runState.rawValue)",
                    "agent=\(input.selectedAgent.rawValue)",
                    "hidePendingQuestion=\(input.hasPendingQuestionUI)",
                    "projectionProtection=\(String(describing: projectionProtection))",
                    "compressedRevealed=\(input.isCompressedHistoryRevealed)"
                ])
            } else {
                debugPendingMutationSummary = nil
                debugIncrementalPath = nil
                debugRefreshInputSignature = nil
            }
        #endif
        #if DEBUG || EDIT_FLOW_PERF
            var performanceSnapshot = input.previousPerformanceSnapshot
            performanceSnapshot.lastSourceItemCount = workingItemsSnapshot.count
        #endif
        let importPolicy = AgentTranscriptImportPolicy.liveSession(
            hidePendingQuestionToolCall: input.hasPendingQuestionUI
        )
        Self.logCodexDebug(
            "[AgentModeVM][TranscriptOrder] refreshDerived tab=\(input.tabID) selectedAgent=\(input.selectedAgent.rawValue) sourceTail=\(Self.transcriptRowDebugWindow(workingItemsSnapshot))"
        )
        #if DEBUG || EDIT_FLOW_PERF
            let importStartedAt = CFAbsoluteTimeGetCurrent()
        #endif
        let importSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.importTranscript,
            EditFlowPerf.Dimensions(status: reason.rawValue, sourceItemCount: workingItemsSnapshot.count)
        )
        let importedTranscript: AgentTranscript
        var trustedIncrementalFinalTurnStartSequenceIndex: Int?
        var trustedEqualPrefixTurnCount: Int?
        if reason == .liveMutation, input.buildDisplayProjection, input.canonicalIsCurrent,
           pendingMutationSummary == nil, !input.hasPendingAskUser
        {
            // A reader arrived after canonical maintenance settled. The canonical input is
            // already current, even though its display projection has yet to catch up.
            importedTranscript = existingTranscript
            trustedEqualPrefixTurnCount = existingTranscript.turns.count
            #if DEBUG || EDIT_FLOW_PERF
                performanceSnapshot.lastIncrementalImportDurationMS = nil
            #endif
        } else if reason == .liveMutation,
                  !input.hasPendingAskUser,
                  let mutationSummary = pendingMutationSummary,
                  mutationSummary.allowsIncrementalFinalTurnRebuild
        {
            #if DEBUG || EDIT_FLOW_PERF
                let incrementalImportStartedAt = CFAbsoluteTimeGetCurrent()
                var incrementalImportOutcome = "fallback"
            #endif
            let incrementalImportSignpost = EditFlowPerf.begin(
                EditFlowPerf.Stage.Transcript.incrementalImport,
                EditFlowPerf.Dimensions(sourceItemCount: workingItemsSnapshot.count)
            )
            let usesDurableFrontier = (existingTranscript.compactionFrontier?.frozenPrefixTurnCount ?? 0) > 0
            #if DEBUG || EDIT_FLOW_PERF
                performanceSnapshot.incrementalImportAttemptCount += 1
                if usesDurableFrontier {
                    performanceSnapshot.frontierReuseAttemptCount += 1
                }
            #endif
            if let incrementalUpdate = AgentTranscriptIO.incrementallyUpdatedTranscriptForFinalTurnWithStatus(
                existingTranscript: existingTranscript,
                items: workingItemsSnapshot,
                earliestChangedIndex: mutationSummary.earliestChangedIndex,
                terminalState: input.runState,
                nextSequenceIndex: input.nextSequenceIndex,
                policy: importPolicy,
                protection: projectionProtection
            ) {
                importedTranscript = incrementalUpdate.transcript
                if incrementalUpdate.preservedAllPrecedingTurns,
                   importedTranscript.turns.count == existingTranscript.turns.count,
                   existingTranscript.turns.count > 1
                {
                    trustedEqualPrefixTurnCount = existingTranscript.turns.count - 1
                }
                if workingItemsSnapshot.indices.contains(mutationSummary.earliestChangedIndex) {
                    trustedIncrementalFinalTurnStartSequenceIndex =
                        workingItemsSnapshot[mutationSummary.earliestChangedIndex].sequenceIndex
                }
                #if DEBUG
                    debugIncrementalPath = usesDurableFrontier ? "incremental-success:frontier" : "incremental-success:no-frontier"
                #endif
                #if DEBUG || EDIT_FLOW_PERF
                    incrementalImportOutcome = "success"
                    performanceSnapshot.incrementalImportSuccessCount += 1
                    if usesDurableFrontier {
                        performanceSnapshot.frontierReuseSuccessCount += 1
                    }
                #endif
            } else {
                let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefixWithStatus(
                    existingTranscript: existingTranscript,
                    workingItems: workingItemsSnapshot,
                    terminalState: input.runState,
                    nextSequenceIndex: input.nextSequenceIndex,
                    policy: importPolicy,
                    protection: projectionProtection
                )
                importedTranscript = rebuilt.transcript
                if rebuilt.preservedFrozenPrefixTurnCount > 0 {
                    trustedEqualPrefixTurnCount = rebuilt.preservedFrozenPrefixTurnCount
                }
                #if DEBUG
                    debugIncrementalPath = usesDurableFrontier ? "incremental-fallback:frontier-rejected" : "incremental-fallback:no-frontier-rejected"
                #endif
                #if DEBUG || EDIT_FLOW_PERF
                    performanceSnapshot.incrementalImportFallbackCount += 1
                    if usesDurableFrontier {
                        performanceSnapshot.frontierReuseFallbackCount += 1
                    }
                #endif
            }
            #if DEBUG || EDIT_FLOW_PERF
                EditFlowPerf.end(
                    EditFlowPerf.Stage.Transcript.incrementalImport,
                    incrementalImportSignpost,
                    EditFlowPerf.Dimensions(
                        outcome: incrementalImportOutcome,
                        sourceItemCount: workingItemsSnapshot.count
                    )
                )
                let incrementalImportDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - incrementalImportStartedAt) * 1000)
                performanceSnapshot.lastIncrementalImportDurationMS = incrementalImportDurationMS
                performanceSnapshot.maxIncrementalImportDurationMS = max(
                    performanceSnapshot.maxIncrementalImportDurationMS ?? 0,
                    incrementalImportDurationMS
                )
            #else
                EditFlowPerf.end(EditFlowPerf.Stage.Transcript.incrementalImport, incrementalImportSignpost)
            #endif
        } else {
            #if DEBUG || EDIT_FLOW_PERF
                performanceSnapshot.lastIncrementalImportDurationMS = nil
            #endif
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefixWithStatus(
                existingTranscript: existingTranscript,
                workingItems: workingItemsSnapshot,
                terminalState: input.runState,
                nextSequenceIndex: input.nextSequenceIndex,
                policy: importPolicy,
                protection: projectionProtection
            )
            importedTranscript = rebuilt.transcript
            if reason != .coldLoad, rebuilt.preservedFrozenPrefixTurnCount > 0 {
                trustedEqualPrefixTurnCount = rebuilt.preservedFrozenPrefixTurnCount
            }
        }
        #if DEBUG
            if let debugPendingMutationSummary,
               let debugIncrementalPath,
               let debugRefreshInputSignature
            {
                AgentTranscriptDebugInstrumentation.emitRefreshAttempt(
                    tabID: input.tabID,
                    reason: reason.rawValue,
                    sourceItemsRevision: input.sourceItemsRevisionAtStart,
                    itemCount: workingItemsSnapshot.count,
                    nextSequenceIndex: input.nextSequenceIndex,
                    runState: input.runState.rawValue,
                    selectedAgent: input.selectedAgent.rawValue,
                    projectionProtection: String(describing: projectionProtection),
                    pendingMutationSummary: debugPendingMutationSummary,
                    incrementalPath: debugIncrementalPath,
                    inputSignature: debugRefreshInputSignature
                )
            }
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.importTranscript,
            importSignpost,
            EditFlowPerf.Dimensions(status: reason.rawValue, sourceItemCount: workingItemsSnapshot.count)
        )
        #if DEBUG || EDIT_FLOW_PERF
            let importDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - importStartedAt) * 1000)
            performanceSnapshot.lastImportDurationMS = importDurationMS
            performanceSnapshot.maxImportDurationMS = max(
                performanceSnapshot.maxImportDurationMS ?? 0,
                importDurationMS
            )
        #endif
        #if DEBUG || EDIT_FLOW_PERF
            let previousPerformanceSnapshotForBuild = performanceSnapshot
        #else
            let previousPerformanceSnapshotForBuild = AgentTranscriptPerformanceSnapshot.empty
        #endif
        let payload: RefreshPayload
        if input.buildDisplayProjection {
            let builtPresentation = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
                from: importedTranscript,
                sourceItems: workingItemsSnapshot,
                precomputedEphemeralPayloadByItemID: input.ephemeralPayloadByItemID,
                precomputedEphemeralPayloadRevisionByItemID: input.ephemeralPayloadRevisionByItemID,
                selectedAgent: input.selectedAgent,
                previousPerformanceSnapshot: previousPerformanceSnapshotForBuild,
                trackedLocalInputIDs: input.trackedLocalInputIDs,
                previousSanitizedTranscript: existingTranscript,
                previousDisplayedPrefix: input.displayedPrefix,
                previousBaseProjection: input.canReusePreviousDisplayProjection ? input.baseTranscriptProjection : nil,
                previousWorkingProjection: input.canReusePreviousDisplayProjection ? input.workingTranscriptProjection : nil,
                previousArchivedSnapshot: input.canReusePreviousDisplayProjection ? input.archivedTranscriptSnapshot : nil,
                previousAnalyticsSnapshot: input.transcriptAnalyticsSnapshot,
                previousTurnProjectionCaches: input.turnProjectionCaches,
                previousProjectionProtection: input.canReusePreviousDisplayProjection ? input.transcriptProjectionProtection : .none,
                projectionProtection: projectionProtection,
                isCompressedHistoryRevealed: input.isCompressedHistoryRevealed,
                isColdLoad: reason == .coldLoad,
                degradeCollapsedBlocksOnColdLoad: false,
                trustedIncrementalFinalTurnStartSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
                trustedEqualPrefixTurnCount: trustedEqualPrefixTurnCount
            )
            payload = .full(builtPresentation)
        } else {
            let canonicalUpdate = AgentSessionTranscriptBuilder.buildCanonicalTranscriptUpdate(
                from: importedTranscript,
                sourceItems: workingItemsSnapshot,
                precomputedEphemeralPayloadByItemID: input.ephemeralPayloadByItemID,
                precomputedEphemeralPayloadRevisionByItemID: input.ephemeralPayloadRevisionByItemID,
                selectedAgent: input.selectedAgent,
                previousPerformanceSnapshot: previousPerformanceSnapshotForBuild,
                trackedLocalInputIDs: input.trackedLocalInputIDs,
                previousSanitizedTranscript: existingTranscript,
                previousCanonicalCounts: input.previousCanonicalCounts,
                displayedPrefix: input.transcriptProjectionProtection == projectionProtection ? input.displayedPrefix : nil,
                previousAnalyticsSnapshot: input.transcriptAnalyticsSnapshot,
                projectionProtection: projectionProtection,
                trustedIncrementalFinalTurnStartSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
                trustedEqualPrefixTurnCount: trustedEqualPrefixTurnCount
            )
            payload = .canonicalOnly(canonicalUpdate)
        }
        let updatedTranscript = payload.transcript
        let sanitizedActivityCount = payload.sanitizedActivityCount
        let fullDetailTurnEnvelopeChanged: Bool = {
            if let trustedEqualPrefixTurnCount,
               trustedEqualPrefixTurnCount == existingTranscript.turns.count - 1,
               existingTranscript.turns.count == updatedTranscript.turns.count,
               let oldLast = existingTranscript.turns.last,
               let newLast = updatedTranscript.turns.last,
               oldLast.id == newLast.id,
               oldLast.retentionTier == newLast.retentionTier
            {
                return false
            }
            return AgentTranscriptIO.fullDetailTurnEnvelopeChanged(
                from: existingTranscript,
                to: updatedTranscript
            )
        }()
        let hasCompactedTranscriptPrefix = updatedTranscript.compactionFrontier != nil
            || updatedTranscript.turns.contains { $0.retentionTier != .full }
        let canReconcileForStandardRetention = (!input.runState.isActive || hasCompactedTranscriptPrefix)
            && (input.runState != .completed || hasCompactedTranscriptPrefix)
        let containsExcludedLegacyItems = AgentTranscriptIO.containsExcludedLegacyItems(
            workingItemsSnapshot,
            policy: importPolicy
        )
        let shouldReconcileWorkingItems: Bool = {
            guard canReconcileForStandardRetention else { return false }
            return containsExcludedLegacyItems
                || fullDetailTurnEnvelopeChanged
                || sanitizedActivityCount > 0
        }()
        let mayCompactActiveSummaryOnlyToolResults = !shouldReconcileWorkingItems
            && input.runState.isActive
            && !hasCompactedTranscriptPrefix
            && sanitizedActivityCount > 0
        let incrementalCompaction: IncrementalSummaryOnlyCompaction? = {
            guard sanitizedActivityCount > 0,
                  !containsExcludedLegacyItems,
                  !fullDetailTurnEnvelopeChanged,
                  let mutationSummary = pendingMutationSummary,
                  mutationSummary.earliestChangedIndex == mutationSummary.latestChangedIndex,
                  workingItemsSnapshot.indices.contains(mutationSummary.earliestChangedIndex)
            else {
                return nil
            }
            let changedIndex = mutationSummary.earliestChangedIndex
            let sourceItem = workingItemsSnapshot[changedIndex]
            guard let compactedItem = Self.transcriptItem(
                in: updatedTranscript,
                matching: sourceItem
            ),
                let retainedRawPayload = input.ephemeralPayloadByItemID[sourceItem.id],
                Self.canApplyActiveSummaryOnlyToolResultCompaction(
                    from: sourceItem,
                    to: compactedItem,
                    retainedPayload: retainedRawPayload
                )
            else {
                return nil
            }
            return IncrementalSummaryOnlyCompaction(
                index: changedIndex,
                compactedItem: compactedItem,
                retainedRawPayload: retainedRawPayload
            )
        }()
        let trimmedWorkingItems: [AgentChatItem]?
        if incrementalCompaction == nil,
           shouldReconcileWorkingItems || mayCompactActiveSummaryOnlyToolResults
        {
            let candidateWorkingItems = AgentTranscriptIO.workingSourceItems(
                from: updatedTranscript, preservingLiveInputFrom: workingItemsSnapshot
            )
            let canApplyWorkingItems = shouldReconcileWorkingItems
                || Self.canApplyActiveSummaryOnlyToolResultCompaction(
                    from: workingItemsSnapshot,
                    to: candidateWorkingItems,
                    retainedPayloadByItemID: input.ephemeralPayloadByItemID
                )
            trimmedWorkingItems = canApplyWorkingItems ? candidateWorkingItems : nil
        } else {
            trimmedWorkingItems = nil
        }
        return RefreshOutput(
            payload: payload,
            incrementalCompaction: incrementalCompaction,
            trimmedWorkingItems: trimmedWorkingItems
        )
    }

    private static func applyDerivedTranscriptRefreshOutput(
        _ output: RefreshOutput,
        input: RefreshInput,
        to session: AgentTabSession,
        refreshSignpost: EditFlowPerf.IntervalState?,
        refreshStartedAt: CFAbsoluteTime
    ) {
        switch output.payload {
        case let .full(builtPresentation):
            applyBuiltTranscriptPresentation(
                builtPresentation,
                sourceItems: input.workingItemsSnapshot,
                expectedSourceItemsRevision: input.sourceItemsRevisionAtStart,
                isLiveRefresh: input.reason == .liveMutation,
                to: session
            )
        case let .canonicalOnly(canonicalUpdate):
            _ = AgentSessionTranscriptRuntime.applyCanonical(
                canonicalUpdate,
                sourceItems: input.workingItemsSnapshot,
                expectedSourceItemsRevision: input.sourceItemsRevisionAtStart,
                to: session
            )
        }
        if session.sourceItemsRevision == input.sourceItemsRevisionAtStart {
            if let incremental = output.incrementalCompaction,
               session.replaceItemSilentlyForRetentionCompaction(
                   at: incremental.index,
                   with: incremental.compactedItem,
                   retainedRawPayload: incremental.retainedRawPayload
               )
            {
                markDerivedTranscriptSynchronized(
                    for: session,
                    afterCompacting: input.sourceItemsRevisionAtStart,
                    projectionProtection: output.payload.projectionProtection,
                    includeDisplayProjection: output.payload.includesDisplayProjection
                )
            } else if let trimmedWorkingItems = output.trimmedWorkingItems,
                      trimmedWorkingItems != session.items
            {
                session.setItemsSilentlyForRetentionCompaction(trimmedWorkingItems)
                markDerivedTranscriptSynchronized(
                    for: session,
                    afterCompacting: input.sourceItemsRevisionAtStart,
                    projectionProtection: output.payload.projectionProtection,
                    includeDisplayProjection: output.payload.includesDisplayProjection
                )
            }
        }
        #if DEBUG || EDIT_FLOW_PERF
            var finalPerformanceSnapshot = session.transcriptPerformanceSnapshot
            let refreshDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - refreshStartedAt) * 1000)
            finalPerformanceSnapshot.lastRefreshTotalDurationMS = refreshDurationMS
            finalPerformanceSnapshot.maxRefreshTotalDurationMS = max(
                finalPerformanceSnapshot.maxRefreshTotalDurationMS ?? 0,
                refreshDurationMS
            )
            finalPerformanceSnapshot.lastSourceItemCount = session.items.count
            session.transcriptPerformanceSnapshot = finalPerformanceSnapshot
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.refreshTotal,
            refreshSignpost,
            EditFlowPerf.Dimensions(
                status: input.reason.rawValue,
                outcome: output.payload.includesDisplayProjection ? "display" : "canonical_only",
                lineCount: session.transcriptCanonicalVisibleRowCount,
                sourceItemCount: session.items.count
            )
        )
    }

    private nonisolated static func canApplyActiveSummaryOnlyToolResultCompaction(
        from sourceItems: [AgentChatItem],
        to compactedItems: [AgentChatItem],
        retainedPayloadByItemID: [UUID: String]
    ) -> Bool {
        guard sourceItems.count == compactedItems.count else { return false }
        var foundSummaryOnlyToolResultCompaction = false
        for (sourceItem, compactedItem) in zip(sourceItems, compactedItems) {
            guard sourceItem != compactedItem else { continue }
            let retainedPayload = retainedPayloadByItemID[sourceItem.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard canApplyActiveSummaryOnlyToolResultCompaction(
                from: sourceItem,
                to: compactedItem,
                retainedPayload: retainedPayload
            ) else { return false }
            foundSummaryOnlyToolResultCompaction = true
        }
        return foundSummaryOnlyToolResultCompaction
    }

    private nonisolated static func canApplyActiveSummaryOnlyToolResultCompaction(
        from sourceItem: AgentChatItem,
        to compactedItem: AgentChatItem,
        retainedPayload: String
    ) -> Bool {
        guard sourceItem.id == compactedItem.id,
              sourceItem.timestamp == compactedItem.timestamp,
              sourceItem.kind == compactedItem.kind,
              sourceItem.attachments == compactedItem.attachments,
              sourceItem.taggedFileAttachments == compactedItem.taggedFileAttachments,
              sourceItem.toolName == compactedItem.toolName,
              sourceItem.toolInvocationID == compactedItem.toolInvocationID,
              sourceItem.toolArgsJSON == compactedItem.toolArgsJSON,
              sourceItem.reasoning == compactedItem.reasoning,
              sourceItem.sequenceIndex == compactedItem.sequenceIndex,
              sourceItem.isStreaming == compactedItem.isStreaming,
              sourceItem.workflow == compactedItem.workflow,
              sourceItem.codexGoalMode == compactedItem.codexGoalMode,
              sourceItem.isLocalControlPlaneEcho == compactedItem.isLocalControlPlaneEcho,
              sourceItem.kind == .toolResult,
              !sourceItem.isStreaming
        else {
            return false
        }
        let sourceResultJSON = sourceItem.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let compactedResultJSON = compactedItem.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sourceResultJSON.isEmpty,
              sourceResultJSON != compactedResultJSON,
              retainedPayload.trimmingCharacters(in: .whitespacesAndNewlines) == sourceResultJSON,
              AgentTranscriptToolNormalizer.isSummaryOnly(raw: compactedResultJSON)
        else {
            return false
        }
        var expectedCompactedItem = sourceItem
        expectedCompactedItem.text = compactedItem.text
        expectedCompactedItem.toolResultJSON = compactedItem.toolResultJSON
        expectedCompactedItem.toolIsError = compactedItem.toolIsError
        return expectedCompactedItem == compactedItem
    }

    private nonisolated static func transcriptItem(
        in transcript: AgentTranscript,
        matching sourceItem: AgentChatItem
    ) -> AgentChatItem? {
        guard let finalTurn = transcript.turns.last else { return nil }
        for span in finalTurn.responseSpans.reversed() {
            guard let firstSequenceIndex = span.activities.first?.sequenceIndex,
                  let lastSequenceIndex = span.activities.last?.sequenceIndex,
                  sourceItem.sequenceIndex >= firstSequenceIndex,
                  sourceItem.sequenceIndex <= lastSequenceIndex
            else {
                continue
            }
            var lowerBound = span.activities.startIndex
            var upperBound = span.activities.endIndex
            while lowerBound < upperBound {
                let midpoint = lowerBound + (upperBound - lowerBound) / 2
                if span.activities[midpoint].sequenceIndex < sourceItem.sequenceIndex {
                    lowerBound = midpoint + 1
                } else {
                    upperBound = midpoint
                }
            }
            guard lowerBound < span.activities.endIndex,
                  span.activities[lowerBound].sequenceIndex == sourceItem.sequenceIndex,
                  span.activities[lowerBound].id == sourceItem.id
            else {
                continue
            }
            return span.activities[lowerBound].toItem()
        }
        return nil
    }

    package nonisolated static func transcriptProjectionProtection(
        for transcript: AgentTranscript,
        viewportState: AgentTranscriptViewportState
    ) -> AgentTranscriptProjectionProtection {
        guard !transcript.turns.isEmpty else { return .none }
        return AgentTranscriptProjectionBuilder.projectionProtection(
            for: transcript,
            viewportState: viewportState
        )
    }

    package static func transcriptProjectionProtection(
        for session: AgentTabSession,
        transcript: AgentTranscript? = nil
    ) -> AgentTranscriptProjectionProtection {
        transcriptProjectionProtection(
            for: transcript ?? session.transcript,
            viewportState: session.transcriptViewportState
        )
    }

    private nonisolated static func persistableSnapshot(
        from transcript: AgentTranscript,
        previousSanitizedTranscript: AgentTranscript?,
        workingItems: [AgentChatItem]
    ) -> AgentPersistableTranscriptSnapshot {
        let sanitizeReusableTurnCount = AgentSessionTranscriptBuilder.commonEqualTurnPrefixCount(
            in: transcript,
            previousTranscript: previousSanitizedTranscript
        )
        let sanitizeMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
            transcript,
            previousSanitizedTranscript: previousSanitizedTranscript,
            reusablePrefixTurnCount: sanitizeReusableTurnCount > 0 ? sanitizeReusableTurnCount : nil,
            context: AgentToolResultProcessingContext(),
            purpose: .runtimePresentation
        )
        let sanitizedTranscript = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(
            in: sanitizeMetrics.transcript
        )
        let projectionCounts = AgentTranscriptProjectionBuilder.projectionCounts(for: sanitizedTranscript, replyPresentation: true)
        return AgentPersistableTranscriptSnapshot(
            transcript: sanitizedTranscript,
            projectionCounts: projectionCounts,
            canonicalVisibleRowCount: projectionCounts.canonicalVisibleRowCount,
            lastUserMessageAt: AgentTranscriptIO.lastUserInteractionDate(in: sanitizedTranscript)
                ?? AgentTranscriptIO.lastUserInteractionDate(in: workingItems)
        )
    }

    package static func canReuseDerivedTranscriptForSave(
        for session: AgentTabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) -> Bool {
        session.derivedTranscriptSyncState == AgentSessionTranscriptRuntime.syncState(
            for: session,
            projectionProtection: projectionProtection
        )
    }

    package static func canReuseDisplayProjection(
        for session: AgentTabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) -> Bool {
        session.displayProjectionMatchesTranscript && session.displayProjectionSyncState == AgentSessionTranscriptRuntime.syncState(
            for: session,
            projectionProtection: projectionProtection
        )
    }

    package static func builtTranscriptPresentationSnapshot(for session: AgentTabSession) -> AgentBuiltTranscriptPresentation {
        AgentBuiltTranscriptPresentation(
            transcript: session.transcript,
            baseProjection: session.baseTranscriptProjection,
            fullProjection: session.fullTranscriptProjection,
            workingProjection: session.workingTranscriptProjection,
            projection: session.transcriptProjection,
            turnProjectionCaches: session.turnProjectionCaches,
            archivedSnapshot: session.archivedTranscriptSnapshot,
            reusesPreviousArchive: false,
            projectionProtection: session.transcriptProjectionProtection,
            canonicalVisibleRowCount: session.transcriptCanonicalVisibleRowCount,
            projectionCounts: session.transcriptProjectionCounts,
            analyticsSnapshot: session.transcriptAnalyticsSnapshot,
            sanitizedActivityCount: 0,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            rawToolResultPayloadRenderRevisionByItemID: session.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    package static func applyBuiltTranscriptPresentation(
        _ presentation: AgentBuiltTranscriptPresentation,
        sourceItems: [AgentChatItem]? = nil,
        expectedSourceItemsRevision: Int? = nil,
        isLiveRefresh: Bool = false,
        to session: AgentTabSession
    ) {
        guard AgentSessionTranscriptRuntime.apply(
            presentation, sourceItems: sourceItems,
            expectedSourceItemsRevision: expectedSourceItemsRevision,
            isLiveRefresh: isLiveRefresh, to: session
        ) else {
            logCodexDebug(
                "[AgentModeVM][Transcript] skip applying stale built presentation tab=\(session.tabID) sourceItems=\(sourceItems?.count ?? 0) liveItems=\(session.items.count)"
            )
            return
        }
        logCodexDebug(
            "[AgentModeVM][TranscriptOrder] applyStructured tab=\(session.tabID) turns=\(presentation.transcript.turns.count) workingRowTail=\(transcriptRowDebugWindow(presentation.workingProjection.workingRows)) workingBlockTail=\(transcriptBlockDebugWindow(presentation.workingProjection.workingBlocks))"
        )
    }

    @discardableResult
    package static func applyTranscriptPresentation(
        _ transcript: AgentTranscript,
        sourceItems: [AgentChatItem]? = nil,
        to session: AgentTabSession,
        isColdLoad: Bool = false
    ) -> AgentBuiltTranscriptPresentation {
        let canonicalSourceItems = sourceItems ?? session.items
        let projectionProtection = transcriptProjectionProtection(
            for: session,
            transcript: transcript
        )
        let builtPresentation = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: transcript,
            sourceItems: canonicalSourceItems,
            precomputedEphemeralPayloadByItemID: canonicalSourceItems == session.items ? session.ephemeralToolResultPayloadByItemID : nil,
            precomputedEphemeralPayloadRevisionByItemID: canonicalSourceItems == session.items ? session.ephemeralToolResultPayloadRevisionByItemID : nil,
            selectedAgent: session.selectedAgent,
            previousPerformanceSnapshot: session.transcriptPerformanceSnapshot,
            trackedLocalInputIDs: Set(session.localInputIndex.records.map(\.itemID)),
            previousSanitizedTranscript: session.transcript,
            previousBaseProjection: session.displayProjectionMatchesTranscript ? session.baseTranscriptProjection : nil,
            previousTurnProjectionCaches: session.displayProjectionMatchesTranscript ? session.turnProjectionCaches : [:],
            previousProjectionProtection: session.displayProjectionMatchesTranscript ? session.transcriptProjectionProtection : .none,
            projectionProtection: projectionProtection,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            isColdLoad: isColdLoad
        )
        applyBuiltTranscriptPresentation(
            builtPresentation,
            sourceItems: canonicalSourceItems,
            to: session
        )
        return builtPresentation
    }

    private nonisolated static func transcriptRowDebugSummary(_ item: AgentChatItem) -> String {
        let label = item.toolName ?? item.kind.rawValue
        return "\(item.sequenceIndex):\(item.kind.rawValue):\(label):stream=\(item.isStreaming)"
    }

    package nonisolated static func transcriptRowDebugWindow(_ items: [AgentChatItem], limit: Int = 8) -> String {
        guard !items.isEmpty else { return "[]" }
        let rows = Array(items.suffix(limit)).map(transcriptRowDebugSummary)
        return "[\(rows.joined(separator: ", "))]"
    }

    private nonisolated static func transcriptBlockDebugSummary(_ block: AgentTranscriptRenderBlock) -> String {
        let rowSummary = block.rows.map { "\($0.sequenceIndex):\($0.kind.rawValue)" }.joined(separator: ",")
        return "\(block.kind.rawValue){\(rowSummary)}"
    }

    package nonisolated static func transcriptBlockDebugWindow(_ blocks: [AgentTranscriptRenderBlock], limit: Int = 8) -> String {
        guard !blocks.isEmpty else { return "[]" }
        let tail = Array(blocks.suffix(limit)).map(transcriptBlockDebugSummary)
        return "[\(tail.joined(separator: " | "))]"
    }
}
