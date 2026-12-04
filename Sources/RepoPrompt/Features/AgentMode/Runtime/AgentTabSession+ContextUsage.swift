import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@MainActor
extension AgentTabSession {
    /// A transient rollback value, not another occupancy owner or persisted record. Callers restore
    /// only under their exact mutation claim and only with definite pre-write evidence.
    struct ProviderSwitchContextSnapshot {
        let usage: ContextUsageSnapshot?
        let codexUsage: AgentContextUsage?
        let compactedAt: Date?
        let count: ContextUsageVouch?
        let window: ContextUsageVouch?
        let confidence: ContextUsageSnapshotConfidence?
        let pendingTokens: [Int]
        let accumulator: AgentNonCodexTurnTokenAccumulator?
    }

    func captureProviderSwitchContext() -> ProviderSwitchContextSnapshot {
        .init(
            usage: contextUsageSnapshot,
            codexUsage: codexContextUsage,
            compactedAt: contextCompactedAt,
            count: vouchedContextCount,
            window: vouchedContextWindow,
            confidence: vouchedContextCountConfidence,
            pendingTokens: pendingNonCodexUserInputTokenQueue,
            accumulator: activeNonCodexTurnTokenAccumulator
        )
    }

    func restoreProviderSwitchContext(_ snapshot: ProviderSwitchContextSnapshot) {
        contextUsageSnapshot = snapshot.usage
        codexContextUsage = snapshot.codexUsage
        contextCompactedAt = snapshot.compactedAt
        batchingContextVouchSignals {
            vouchedContextCount = snapshot.count
            vouchedContextWindow = snapshot.window
            vouchedContextCountConfidence = snapshot.confidence
        }
        pendingNonCodexUserInputTokenQueue = snapshot.pendingTokens
        activeNonCodexTurnTokenAccumulator = snapshot.accumulator
    }

    /// The stored capacity, only while the provider and base model it was reported for stay selected.
    var identityValidContextWindowCapacity: Int? {
        guard let contextWindowCapacity,
              contextWindowCapacity.tokens > 0,
              contextWindowCapacity.agentRaw == selectedAgent.rawValue,
              contextWindowCapacity.modelRaw == AgentContextWindowCapacity.modelKey(forRaw: selectedModelRaw)
        else { return nil }
        return contextWindowCapacity.tokens
    }

    func recordContextWindowCapacity(_ tokens: Int) {
        guard tokens > 0 else { return }
        let next = AgentContextWindowCapacity(
            tokens: tokens,
            agentRaw: selectedAgent.rawValue,
            modelRaw: AgentContextWindowCapacity.modelKey(forRaw: selectedModelRaw)
        )
        guard contextWindowCapacity != next else { return }
        contextWindowCapacity = next
        isDirty = true
    }

    /// The auto-compact window, only while a Claude-native provider is selected.
    var activeClaudeAutoCompactWindowTokens: Int? {
        selectedAgent.usesClaudeNativeRuntime ? claudeAutoCompactWindowTokens : nil
    }

    /// A vouch appearing or disappearing changes what oversight exports even when no other
    /// observation input moved (a model switch or compaction on an idle target withdraws one; a report
    /// that re-confirms an unchanged stored figure establishes one), so it republishes the snapshot.
    /// A vouch moving from one figure to another rides the report that wrote the figure.
    ///
    /// Invariant: every path that moves a vouch between figures does so while applying the report that
    /// wrote the new figure into `contextUsageSnapshot`, so presence changes (and label changes, see
    /// `noteLiveContextUsageReport`) are the only vouch-only changes to the export.
    func noteContextVouchTransition(from oldValue: ContextUsageVouch?, to newValue: ContextUsageVouch?) {
        guard (oldValue == nil) != (newValue == nil) else { return }
        noteContextExportChangedWithoutSnapshotWrite()
    }

    func noteContextExportChangedWithoutSnapshotWrite() {
        if contextVouchSignalBatchDepth > 0 {
            contextVouchSignalPending = true
        } else {
            noteMonitorObservationInputsChanged()
        }
    }

    /// The last occupancy describes the last input, never an unmeasured successor. A new
    /// controller or conversation must also re-vouch for the effective window.
    func invalidateClaudeWakeUsage(includingWindow: Bool = false) {
        guard selectedAgent == .claudeCode else { return }
        batchingContextVouchSignals {
            vouchedContextCount = nil
            if includingWindow { vouchedContextWindow = nil }
        }
    }

    /// Withdraws the count vouch (the stored figure stays in the ring) and re-evaluates the window
    /// vouch against `modelContextWindow`, republishing at most once for both.
    func withdrawContextCountVouch(notingWindow modelContextWindow: Int?) {
        batchingContextVouchSignals {
            vouchedContextCount = nil
            noteLiveContextUsageReport(contextUsedTokens: nil, promptTokens: nil, modelContextWindow: modelContextWindow)
        }
    }

    /// Applies several vouch changes and republishes at most once, after all of them.
    func batchingContextVouchSignals(_ changes: () -> Void) {
        contextVouchSignalBatchDepth += 1
        changes()
        contextVouchSignalBatchDepth -= 1
        guard contextVouchSignalBatchDepth == 0, contextVouchSignalPending else { return }
        contextVouchSignalPending = false
        noteMonitorObservationInputsChanged()
    }

    /// A count vouch withdrawn at a compaction dispatch, with the revision the withdrawal produced.
    struct WithdrawnContextCountVouch {
        let vouch: ContextUsageVouch?
        fileprivate let confidence: ContextUsageSnapshotConfidence?
        fileprivate let revision: UInt64
    }

    /// Dispatching a compaction invalidates the count (the window is unchanged) and holds off
    /// billed-count vouching for the rest of that turn. Returns the withdrawn vouch so a dispatch
    /// that is refused before anything is sent can put it back.
    @discardableResult
    func beginCompactionContextCountSuspension() -> WithdrawnContextCountVouch {
        let withdrawn = vouchedContextCount
        let withdrawnConfidence = vouchedContextCountConfidence
        vouchedContextCount = nil
        contextCountVouchAwaitsOccupancyReport = true
        return WithdrawnContextCountVouch(
            vouch: withdrawn,
            confidence: withdrawnConfidence,
            revision: contextCountVouchRevision
        )
    }

    func endCompactionContextCountSuspension() {
        contextCountVouchAwaitsOccupancyReport = false
    }

    /// True while a fire-and-forget ACP compaction may still be running in the provider's background.
    var isSettlingACPBackgroundCompaction: Bool {
        guard let deadline = acpBackgroundCompactionSettlesAt else { return false }
        return deadline > Date()
    }

    /// Holds automatic and overseer deliveries off this session for `duration`, then lifts the hold
    /// and publishes the change. A newer hold replaces an older one.
    func beginACPBackgroundCompactionSettle(duration: TimeInterval) {
        acpBackgroundCompactionSettleTask?.cancel()
        let deadline = Date().addingTimeInterval(max(0, duration))
        acpBackgroundCompactionSettlesAt = deadline
        acpBackgroundCompactionSettleTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled,
                  let self,
                  acpBackgroundCompactionSettlesAt == deadline
            else { return }
            acpBackgroundCompactionSettleTask = nil
            acpBackgroundCompactionSettlesAt = nil
        }
    }

    /// Lifts the hold early: a new turn already started (and would have cancelled any background
    /// compaction), so holding further protects nothing.
    func endACPBackgroundCompactionSettle() {
        acpBackgroundCompactionSettleTask?.cancel()
        acpBackgroundCompactionSettleTask = nil
        acpBackgroundCompactionSettlesAt = nil
    }

    /// Restores a vouch withdrawn by a compaction that never reached the provider, but only if no
    /// usage report has vouched for or withdrawn the count since, and it still describes the stored
    /// count for the same provider.
    func restoreContextCountVouchAfterUnsentCompaction(_ withdrawn: WithdrawnContextCountVouch) {
        guard let vouch = withdrawn.vouch,
              contextCountVouchRevision == withdrawn.revision,
              vouchedContextCount == nil,
              vouch.agent == selectedAgent,
              contextUsageSnapshot?.used == vouch.tokens
        else { return }
        vouchedContextCount = vouch
        vouchedContextCountConfidence = withdrawn.confidence
    }

    /// Records which figures a live usage report from the selected provider vouches for. The report's
    /// context count (or, only when it carried none, its prompt count) vouches for the stored count
    /// only if they match; a conflicting count (for example one the estimator rejected and replaced
    /// with a carried-forward or smaller fallback value) withdraws the vouch. The window works the
    /// same way. Reports without a positive count or window (output-only usage) change nothing, so a
    /// reported zero stays unvouched, matching the estimators' "zero means absent" convention.
    func noteLiveContextUsageReport(contextUsedTokens: Int?, promptTokens: Int?, modelContextWindow: Int?) {
        let reportsOccupancy = (contextUsedTokens ?? 0) > 0
        let reportedCount = reportsOccupancy ? contextUsedTokens : promptTokens
        batchingContextVouchSignals {
            if let reportedCount, reportedCount > 0 {
                if contextUsageSnapshot?.used == reportedCount {
                    let previousLabel = vouchedContextCount == nil ? nil : vouchedContextCountConfidence
                    vouchedContextCount = ContextUsageVouch(agent: selectedAgent, tokens: reportedCount)
                    vouchedContextCountConfidence = reportsOccupancy ? .exact : .bestEffort
                    // The same figure re-vouched by a different kind of report changes only its label.
                    if let previousLabel, previousLabel != vouchedContextCountConfidence {
                        noteContextExportChangedWithoutSnapshotWrite()
                    }
                } else {
                    vouchedContextCount = nil
                }
            }
            if let window = modelContextWindow, window > 0 {
                vouchedContextWindow = contextUsageSnapshot?.window == window
                    ? ContextUsageVouch(agent: selectedAgent, tokens: window)
                    : nil
            }
        }
    }
}
