import Foundation
import Observation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentSourceItemsMutation {
    case append(index: Int, itemKind: AgentChatItemKind)
    case replace(index: Int, previousKind: AgentChatItemKind, currentKind: AgentChatItemKind)
    case mutate(index: Int, itemKind: AgentChatItemKind)
    case remove(index: Int, itemKind: AgentChatItemKind)
    case replaceAll
    case structural
    case metadataRange(ClosedRange<Int>)

    package var changedIndexRange: ClosedRange<Int>? {
        switch self {
        case let .append(index, _),
             let .replace(index, _, _),
             let .mutate(index, _),
             let .remove(index, _):
            index ... index
        case let .metadataRange(range):
            range
        case .replaceAll, .structural:
            nil
        }
    }

    package var touchesUserItem: Bool {
        switch self {
        case let .append(_, itemKind),
             let .mutate(_, itemKind),
             let .remove(_, itemKind):
            itemKind == .user
        case let .replace(_, previousKind, currentKind):
            previousKind == .user || currentKind == .user
        case .metadataRange:
            false
        case .replaceAll, .structural:
            true
        }
    }

    package var isStructural: Bool {
        switch self {
        case .remove, .replaceAll, .structural:
            true
        case .append, .replace, .mutate, .metadataRange:
            false
        }
    }
}

package struct AgentPendingSourceItemsMutationSummary: Equatable {
    package var earliestChangedIndex: Int
    package var latestChangedIndex: Int
    package var containsRemoval: Bool
    package var containsReplaceAll: Bool
    package var containsUserMutation: Bool
    package var containsStructuralMutation: Bool

    package init(_ mutation: AgentSourceItemsMutation) {
        let changedRange = mutation.changedIndexRange
        earliestChangedIndex = changedRange?.lowerBound ?? 0
        latestChangedIndex = changedRange?.upperBound ?? Int.max
        containsRemoval = {
            if case .remove = mutation { return true }
            return false
        }()
        containsReplaceAll = {
            if case .replaceAll = mutation { return true }
            return false
        }()
        containsUserMutation = mutation.touchesUserItem
        containsStructuralMutation = mutation.isStructural
    }

    package mutating func merge(_ mutation: AgentSourceItemsMutation) {
        if let changedRange = mutation.changedIndexRange {
            earliestChangedIndex = min(earliestChangedIndex, changedRange.lowerBound)
            latestChangedIndex = max(latestChangedIndex, changedRange.upperBound)
        } else {
            earliestChangedIndex = 0
            latestChangedIndex = Int.max
        }
        if case .remove = mutation {
            containsRemoval = true
        }
        if case .replaceAll = mutation {
            containsReplaceAll = true
        }
        containsUserMutation = containsUserMutation || mutation.touchesUserItem
        containsStructuralMutation = containsStructuralMutation || mutation.isStructural
    }

    package var allowsIncrementalFinalTurnRebuild: Bool {
        !containsRemoval
            && !containsReplaceAll
            && !containsUserMutation
            && !containsStructuralMutation
    }
}

/// Owns source/run observation and coalesced transcript work. Optional presentation is not a
/// prerequisite for persistence or control publication. Existing session and save owners retain
/// their lifecycle, binding, restoration and durable-effect authority.
@MainActor
@Observable
package final class AgentSessionObservationRuntime {
    @ObservationIgnored private weak var scope: AgentSessionRuntimeStore.Scope?
    @ObservationIgnored package var coalescesDerivedRefresh: () -> Bool = { true }

    /// Opt-in lookup. Ordinary session map reads must not subscribe to unrelated tabs.
    package subscript(tabID: UUID) -> AgentTabSession? {
        access(keyPath: \.[tabID])
        return scope?.sessions[tabID]
    }

    /// The scope owns storage and indexes. Invalidate the derived lookup only after both agree.
    func membershipDidChange(for tabID: UUID) {
        withMutation(keyPath: \.[tabID]) {}
    }

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    package func install(on session: AgentTabSession) {
        session.onSourceItemsChanged = { [self] session, mutation in
            guard let scope, scope.sessions[session.tabID] === session, !scope.hasReleasedWriterClaims else { return }
            // Source mutations never release a restoration baseline. Durability starts from the
            // canonical source itself, not from a subsequent presentation refresh.
            scope.persistence.scheduleSave(for: session)
            scheduleDerivedTranscriptRefresh(for: session, reason: .liveMutation, mutation: mutation)
        }
        session.onTerminalCommitSettled = { [self] session in
            scope?.presentation.transcriptSnapshotChanged(session)
        }
        session.onOverseerActivationRetired = { [self] session, retired in
            // Notify the existing discovery owner synchronously for the retired identity.
            // Only presentation is deferred past the enclosing binding/provenance mutation.
            AgentSessionLinkInvalidationSink.overseerActivationRetired?(retired.endpoint.sessionID)
            scheduleOversightPresentation(for: session)
        }
        session.onBindingTransitionSettled = { [self] session in
            scheduleOversightPresentation(for: session)
            // Hydration clears pending mutations. Resume an interrupted local draft or a
            // failed transition only when those source rows are still owned here.
            guard session.derivedTranscriptRefreshTask == nil else { return }
            if session.pendingDerivedTranscriptRefreshReason == .saveSession {
                _ = schedulePendingToolRepairRefresh(for: session)
            } else if session.pendingDerivedTranscriptRefreshReason == .liveMutation,
                      canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false)
            {
                scheduleDerivedTranscriptRefresh(for: session, reason: .liveMutation)
            }
        }
        session.onRunStateChanged = { [self] session in
            guard let scope else { return }
            if !session.runState.isActive {
                _ = scope.turnTiming.completeNextAgentTurnRuntimeFooterIfNeeded(for: session, endedAt: Date())
            }
            if scope.sessions[session.tabID] === session, !scope.hasReleasedWriterClaims,
               session.hasLoadedPersistedState, session.runState != .idle,
               scope.persistence.composition?.isSuppressed() == false,
               scope.persistence.composition?.isRestoringConfiguration() == false
            {
                session.isDirty = true
                scope.persistence.scheduleSave(for: session)
            }
            scope.presentation.runStateChanged(session)
        }
        scope?.appDelegate?.installSessionStateObservation(for: session)
    }

    /// Derived projections may follow an unbound local draft, but a persistent session must
    /// belong to this scope's unique writer. Sidebar projections never elect that writer.
    /// The loaded-state exception preserves cancelled local source-drift presentation only.
    package func canSynchronizeDerivedTranscript(
        for session: AgentTabSession,
        requiringLoadedPersistedState: Bool = true
    ) -> Bool {
        guard let scope, scope.sessions[session.tabID] === session,
              !scope.hasReleasedWriterClaims, !session.bindingTransitionInProgress,
              session.hasLoadedPersistedState || !requiringLoadedPersistedState
        else { return false }
        guard let sessionID = session.activeAgentSessionID else { return true }
        guard case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
              writer.scope === scope, writer.session === session else { return false }
        return writer.isCurrent
    }

    /// The terminal barrier invokes this after settling attempt state and before capturing its
    /// publication revision. Use the originating writer, not new-command admission: retirement
    /// must still finish an accepted turn. Optional presentation cleanup cannot replace that writer.
    package func prepareTerminalPublication(for session: AgentTabSession) {
        guard let scope, let sessionID = session.activeAgentSessionID else { return }
        let resolution = scope.resolveWriter(sessionID: sessionID)
        guard case let .unique(writer) = resolution, writer.scope === scope, writer.session === session else {
            // A queued worker must not publish the terminal state after a competing
            // writer invalidates our claim. Leave the source mutation pending.
            if case .conflicting = resolution, let membership = session.derivedTranscriptRefreshMembership,
               scope.holds(membership, for: session)
            {
                session.derivedTranscriptRefreshTask?.cancel()
            }
            return
        }
        if session.runState == .failed || session.runState == .cancelled
            || (session.selectedAgent.acpProviderID != nil && session.acpController == nil)
        {
            scope.drafts.recoverFileQueue(session, message: "Recovered queued messages after the run ended")
            guard writer.isCurrent else { return }
        }
        scope.presentation.prepareTerminalPublication(session)
        guard writer.isCurrent else { return }
        let needsDisplay = scope.presentation.hasTranscriptDisplayReaders(for: session)
        scope.presentation.withActiveUISyncSuppressed {
            catchUpDerivedTranscriptIfNeeded(
                for: session,
                reason: .liveMutation,
                requireDisplayProjection: needsDisplay,
                publishPresentation: false
            )
        }
    }

    /// Async terminal publication entry point used by `AgentRunTerminalCommitBarrier`.
    /// Runs derived transcript refresh off `@MainActor` when coalesced refresh is enabled,
    /// falling back synchronously only if the session mutated mid-flight so the terminal
    /// publication envelope never observes a stale transcript.
    package func prepareTerminalPublicationAsync(for session: AgentTabSession) async {
        guard let scope, let sessionID = session.activeAgentSessionID else { return }
        let resolution = scope.resolveWriter(sessionID: sessionID)
        guard case let .unique(writer) = resolution, writer.scope === scope, writer.session === session else {
            if case .conflicting = resolution, let membership = session.derivedTranscriptRefreshMembership,
               scope.holds(membership, for: session)
            {
                session.derivedTranscriptRefreshTask?.cancel()
            }
            return
        }
        if session.runState == .failed || session.runState == .cancelled
            || (session.selectedAgent.acpProviderID != nil && session.acpController == nil)
        {
            scope.drafts.recoverFileQueue(session, message: "Recovered queued messages after the run ended")
            guard writer.isCurrent else { return }
        }
        scope.presentation.prepareTerminalPublication(session)
        guard writer.isCurrent else { return }
        let needsDisplay = scope.presentation.hasTranscriptDisplayReaders(for: session)
        guard canSynchronizeDerivedTranscript(for: session) else { return }
        guard !session.items.isEmpty || !session.transcript.turns.isEmpty
            || session.displayProjectionTranscriptRevision != nil else { return }
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session, transcript: session.transcript)
        let canReuse = needsDisplay
            ? AgentSessionTranscriptRefreshRuntime.canReuseDisplayProjection(for: session, projectionProtection: protection)
            : AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(for: session, projectionProtection: protection)
        guard !canReuse else { return }
        guard coalescesDerivedRefresh() else {
            scope.presentation.withActiveUISyncSuppressed {
                _ = catchUpDerivedTranscriptIfNeeded(
                    for: session,
                    reason: .liveMutation,
                    requireDisplayProjection: needsDisplay,
                    publishPresentation: false
                )
            }
            return
        }

        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
        let generation = session.derivedTranscriptRefreshGeneration
        let scheduledReason = session.pendingDerivedTranscriptRefreshReason ?? .liveMutation
        let applied = await AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptStateOffMain(
            for: session,
            reason: scheduledReason,
            buildDisplayProjection: needsDisplay,
            isCurrent: {
                writer.isCurrent && session.derivedTranscriptRefreshGeneration == generation
            },
            aroundApply: { apply in
                scope.presentation.withActiveUISyncSuppressed {
                    apply()
                }
            }
        )
        guard !applied, writer.isCurrent else { return }
        let latestNeedsDisplay = scope.presentation.hasTranscriptDisplayReaders(for: session)
        scope.presentation.withActiveUISyncSuppressed {
            _ = catchUpDerivedTranscriptIfNeeded(
                for: session,
                reason: .liveMutation,
                requireDisplayProjection: latestNeedsDisplay,
                publishPresentation: false
            )
        }
    }

    @discardableResult
    package func catchUpDerivedTranscriptIfNeeded(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        validateProjectionIntegrity: Bool = false,
        requireDisplayProjection: Bool = true,
        publishPresentation: Bool = true
    ) -> Bool {
        guard canSynchronizeDerivedTranscript(for: session) else { return false }
        // A canonical-only rollback can empty history while the old display still has rows.
        guard !session.items.isEmpty || !session.transcript.turns.isEmpty
            || session.displayProjectionTranscriptRevision != nil else { return false }
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session, transcript: session.transcript)
        let canReuse = requireDisplayProjection
            ? AgentSessionTranscriptRefreshRuntime.canReuseDisplayProjection(for: session, projectionProtection: protection)
            : AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(for: session, projectionProtection: protection)
        let projectionLooksStale = requireDisplayProjection && validateProjectionIntegrity && canReuse && derivedTranscriptProjectionLooksStale(for: session)
        guard !canReuse || projectionLooksStale else { return false }
        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
        let scheduledReason = session.pendingDerivedTranscriptRefreshReason ?? reason
        session.pendingDerivedTranscriptRefreshReason = nil
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(
            for: session,
            reason: scheduledReason,
            buildDisplayProjection: requireDisplayProjection
        )
        if publishPresentation, requireDisplayProjection {
            scope?.presentation.derivedTranscriptChanged(session)
        }
        return true
    }

    /// Ensures a session with attached display readers gets an up-to-date display projection
    /// without blocking `@MainActor` when coalesced refreshes are enabled.
    ///
    /// Returns `true` when an off-main display projection build is now in flight and will publish
    /// via `derivedTranscriptChanged(session)` upon completion. Returns `false` when the display
    /// projection is already current (or was synchronized synchronously because coalescing is off).
    @discardableResult
    package func scheduleDisplayProjectionCatchUpIfNeeded(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason = .liveMutation,
        validateProjectionIntegrity: Bool = false
    ) -> Bool {
        guard let owner = scope, canSynchronizeDerivedTranscript(for: session) else { return false }
        // A canonical-only rollback can empty history while the old display still has rows.
        guard !session.items.isEmpty || !session.transcript.turns.isEmpty
            || session.displayProjectionTranscriptRevision != nil else { return false }
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session, transcript: session.transcript)
        let canReuse = AgentSessionTranscriptRefreshRuntime.canReuseDisplayProjection(for: session, projectionProtection: protection)
        let projectionLooksStale = validateProjectionIntegrity && canReuse && derivedTranscriptProjectionLooksStale(for: session)
        guard !canReuse || projectionLooksStale else { return false }
        guard coalescesDerivedRefresh(),
              let readers = owner.presentation.captureDisplayReaderSnapshot(for: session)
        else {
            // A synchronous caller without an attachment has no future notification to wait on.
            _ = catchUpDerivedTranscriptIfNeeded(
                for: session,
                reason: reason,
                validateProjectionIntegrity: validateProjectionIntegrity,
                requireDisplayProjection: true,
                publishPresentation: false
            )
            return false
        }
        if canReuseScheduledRefresh(for: session, in: owner, needsDisplay: true, allowDelay: false) {
            session.pendingDerivedTranscriptRefreshReason = session.pendingDerivedTranscriptRefreshReason ?? reason
            return true
        }
        session.pendingDerivedTranscriptRefreshReason = session.pendingDerivedTranscriptRefreshReason ?? reason
        return enqueueRefresh(for: session, in: owner, readers: readers, delay: false)
    }

    private func canReuseScheduledRefresh(
        for session: AgentTabSession,
        in owner: AgentSessionRuntimeStore.Scope,
        needsDisplay: Bool,
        allowDelay: Bool
    ) -> Bool {
        guard session.derivedTranscriptRefreshTask?.isCancelled == false,
              allowDelay || !session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay,
              let scheduledOwner = session.derivedTranscriptRefreshMembership,
              owner.holds(scheduledOwner, for: session) else { return false }
        guard let readers = session.derivedTranscriptRefreshReaders else { return !needsDisplay }
        return needsDisplay && owner.presentation.isDisplayReaderSnapshotStillRelevant(readers, for: session)
    }

    private func derivedTranscriptProjectionLooksStale(for session: AgentTabSession) -> Bool {
        guard !session.transcript.turns.isEmpty else { return false }
        // Only an independent check against the transcript can validate the counts.
        // A truncated projection and the counts derived from it can agree with one another.
        let counts = session.transcriptProjectionCounts
        if session.uiState.validatedReplyPresentationProjectionCountsRevision != session.remoteTranscriptMutationRevision {
            let expected = AgentTranscriptProjectionBuilder.projectionCounts(for: session.transcript, replyPresentation: true)
            guard counts == expected else { return true }
            session.uiState.validatedReplyPresentationProjectionCountsRevision = session.remoteTranscriptMutationRevision
        }
        let presentedWorkingCount = AgentTranscriptProjectionBuilder.presentedItemCount(
            for: session.workingTranscriptProjection.workingBlocks
        )
        let presentedVisibleCount = AgentTranscriptProjectionBuilder.presentedItemCount(
            for: session.transcriptProjection.archivedBlocks
        ) + AgentTranscriptProjectionBuilder.presentedItemCount(
            for: session.transcriptProjection.workingBlocks
        )
        return max(presentedVisibleCount, presentedWorkingCount) < counts.defaultPresentedRowCount
    }

    private func scheduleOversightPresentation(for session: AgentTabSession) {
        Task { [weak self, weak session] in
            guard let self, let session, let scope, scope.sessions[session.tabID] === session else { return }
            scope.presentation.oversightBindingChanged(session)
        }
    }

    private func refreshDerivedTranscriptState(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        buildDisplayProjection: Bool = true
    ) {
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(
            for: session,
            reason: reason,
            buildDisplayProjection: buildDisplayProjection
        )
        if buildDisplayProjection {
            scope?.presentation.derivedTranscriptChanged(session)
        }
    }

    private func scheduleDerivedTranscriptRefresh(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason,
        mutation: AgentSourceItemsMutation? = nil
    ) {
        guard let owner = scope else { return }
        // Finalization can change an earlier turn. A subsequent tail edit cannot
        // narrow that work to the final turn or remove its writer checks.
        if session.pendingDerivedTranscriptRefreshReason == .saveSession {
            if session.derivedTranscriptRefreshTask == nil {
                _ = schedulePendingToolRepairRefresh(for: session)
            }
            return
        }
        let scheduleSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.scheduleRefresh,
            EditFlowPerf.Dimensions(
                status: reason.rawValue,
                sourceItemCount: session.items.count
            )
        )
        if reason == .liveMutation, let mutation {
            if var pendingSummary = session.pendingSourceItemsMutationSummary {
                pendingSummary.merge(mutation)
                session.pendingSourceItemsMutationSummary = pendingSummary
            } else {
                session.pendingSourceItemsMutationSummary = AgentPendingSourceItemsMutationSummary(mutation)
            }
        } else if reason != .liveMutation {
            session.pendingSourceItemsMutationSummary = nil
        }
        #if DEBUG || EDIT_FLOW_PERF
            session.transcriptPerformanceSnapshot.refreshRequestCount += 1
        #endif

        if session.bindingTransitionInProgress {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "binding-transition")
            )
            session.pendingDerivedTranscriptRefreshReason = reason
            return
        }

        if session.terminalCommitInProgress, case .metadataRange? = mutation {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "terminal-metadata-fold")
            )
            session.pendingDerivedTranscriptRefreshReason = .liveMutation
            return
        }

        guard reason == .liveMutation, coalescesDerivedRefresh() else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "immediate")
            )
            session.pendingDerivedTranscriptRefreshReason = nil
            session.derivedTranscriptRefreshGeneration &+= 1
            session.derivedTranscriptRefreshTask?.cancel()
            session.derivedTranscriptRefreshTask = nil
            #if DEBUG || EDIT_FLOW_PERF
                session.transcriptPerformanceSnapshot.refreshImmediateCount += 1
            #endif
            refreshDerivedTranscriptState(for: session, reason: reason)
            return
        }

        // Explicit reader demand drives both whether display projections are built and whether
        // live-output coalescing delays apply. Sessions with zero display readers maintain
        // canonical transcript state only (zero display-only projection builds).
        let hasDisplayReaders = owner.presentation.hasTranscriptDisplayReaders(for: session)
        let delaysForBackground = session.runState == .running
            && session.activeRunOwnership.map { session.isCurrentRunAttemptForCurrentBinding($0) } == true
            && session.pendingSourceItemsMutationSummary?.allowsIncrementalFinalTurnRebuild == true
            && !hasDisplayReaders
        if canReuseScheduledRefresh(for: session, in: owner, needsDisplay: hasDisplayReaders, allowDelay: delaysForBackground) {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.scheduleRefresh,
                scheduleSignpost,
                EditFlowPerf.Dimensions(status: reason.rawValue, outcome: "coalesced")
            )
            #if DEBUG || EDIT_FLOW_PERF
                session.transcriptPerformanceSnapshot.refreshCoalescedCount += 1
            #endif
            session.pendingDerivedTranscriptRefreshReason = .liveMutation
            return
        }

        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.scheduleRefresh,
            scheduleSignpost,
            EditFlowPerf.Dimensions(
                status: reason.rawValue,
                outcome: hasDisplayReaders ? "scheduled" : "scheduled_canonical"
            )
        )
        session.pendingDerivedTranscriptRefreshReason = .liveMutation
        let readers = hasDisplayReaders ? owner.presentation.captureDisplayReaderSnapshot(for: session) : nil
        enqueueRefresh(for: session, in: owner, readers: readers, delay: delaysForBackground)
    }

    /// A silent terminal repair invalidated the previous worker. Use the same writer and
    /// reader checks as live updates, with no delay for a completed turn.
    func schedulePendingToolRepairRefresh(for session: AgentTabSession) -> Task<Void, Never>? {
        guard let owner = scope, canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false) else {
            return nil
        }
        let readers = owner.presentation.captureDisplayReaderSnapshot(for: session)
        session.pendingDerivedTranscriptRefreshReason = .saveSession
        guard enqueueRefresh(for: session, in: owner, readers: readers, delay: false) else { return nil }
        return session.derivedTranscriptRefreshTask
    }

    /// A reader opening a transcript and a source mutation share the same admission and
    /// publication checks. Neither may inherit a pending build for a retired reader.
    @discardableResult
    private func enqueueRefresh(
        for session: AgentTabSession,
        in owner: AgentSessionRuntimeStore.Scope,
        readers: AgentSessionPresentationRuntime.DisplayReaderSnapshot?,
        delay: Bool
    ) -> Bool {
        session.derivedTranscriptRefreshGeneration &+= 1
        let scheduledGeneration = session.derivedTranscriptRefreshGeneration
        session.derivedTranscriptRefreshTask?.cancel()
        guard let membership = owner.membership(of: session) else {
            session.derivedTranscriptRefreshTask = nil
            return false
        }
        let transition = session.bindingTransitionGeneration
        session.derivedTranscriptRefreshMembership = membership.identity
        session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay = delay
        session.derivedTranscriptRefreshReaders = readers
        session.derivedTranscriptRefreshTask = Task { [self, owner, session] in
            let isTaskCurrent = {
                !Task.isCancelled && membership.isCurrent
                    && !session.bindingTransitionInProgress
                    && session.bindingTransitionGeneration == transition
                    && session.derivedTranscriptRefreshGeneration == scheduledGeneration
            }
            let isCurrent = {
                guard isTaskCurrent() else { return false }
                // Membership alone cannot rule out another scope claiming the same saved session.
                if session.pendingDerivedTranscriptRefreshReason == .saveSession,
                   !self.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false)
                {
                    return false
                }
                guard let readers else { return true }
                return owner.presentation.isDisplayReaderSnapshotStillRelevant(readers, for: session)
            }

            defer {
                if session.derivedTranscriptRefreshGeneration == scheduledGeneration {
                    session.derivedTranscriptRefreshTask = nil
                    // A final mutation still needs canonical maintenance if its last reader
                    // went away during computation. A superseding job owns its own cleanup.
                    if let readers, isTaskCurrent(), session.pendingDerivedTranscriptRefreshReason != nil,
                       !owner.presentation.isDisplayReaderSnapshotStillRelevant(readers, for: session)
                    {
                        let current = owner.presentation.captureDisplayReaderSnapshot(for: session)
                        enqueueRefresh(for: session, in: owner, readers: current, delay: false)
                    }
                }
            }
            if delay {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            // Coalesce one overlap off-main. If the stream outpaces both builds,
            // commit one fresh snapshot atomically rather than starve the visible turn.
            for _ in 0 ..< 2 {
                guard isCurrent(), let scheduledReason = session.pendingDerivedTranscriptRefreshReason else { return }
                let applied = await AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptStateOffMain(
                    for: session,
                    reason: scheduledReason,
                    buildDisplayProjection: readers != nil,
                    isCurrent: isCurrent
                )
                if applied {
                    guard isCurrent() else { return }
                    if readers != nil {
                        owner.presentation.derivedTranscriptChanged(session)
                    } else if owner.presentation.hasTranscriptDisplayReaders(for: session) {
                        _ = scheduleDisplayProjectionCatchUpIfNeeded(for: session, reason: .liveMutation)
                    }
                    return
                }
            }
            guard isCurrent(), let reason = session.pendingDerivedTranscriptRefreshReason else { return }
            session.derivedTranscriptRefreshTask = nil
            refreshDerivedTranscriptState(for: session, reason: reason, buildDisplayProjection: readers != nil)
        }
        return true
    }
}
