import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@MainActor
extension AgentTabSession {
    typealias ProviderSwitchContextSnapshot = AgentProviderSwitchContextSnapshot
    typealias WithdrawnContextCountVouch = AgentWithdrawnContextCountVouch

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
        contextUsageState.identityValidContextWindowCapacity(
            selectedAgent: selectedAgent,
            modelKey: AgentContextWindowCapacity.modelKey(forRaw: selectedModelRaw)
        )
    }

    func recordContextWindowCapacity(_ tokens: Int) {
        if contextUsageState.recordContextWindowCapacity(
            tokens,
            selectedAgent: selectedAgent,
            modelKey: AgentContextWindowCapacity.modelKey(forRaw: selectedModelRaw)
        ) {
            isDirty = true
        }
    }

    /// The auto-compact window, only while a Claude-native provider is selected.
    var activeClaudeAutoCompactWindowTokens: Int? {
        contextUsageState.activeClaudeAutoCompactWindowTokens(selectedAgent: selectedAgent)
    }

    func noteContextVouchTransition(from oldValue: ContextUsageVouch?, to newValue: ContextUsageVouch?) {
        if contextUsageState.noteVouchTransition(from: oldValue, to: newValue) {
            noteMonitorObservationInputsChanged()
        }
    }

    func noteContextExportChangedWithoutSnapshotWrite() {
        if contextUsageState.noteExportChangedWithoutSnapshotWrite() {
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
        _ = contextUsageState.beginVouchSignalBatch()
        changes()
        if contextUsageState.endVouchSignalBatch() {
            noteMonitorObservationInputsChanged()
        }
    }

    /// Dispatching a compaction invalidates the count (the window is unchanged) and holds off
    /// billed-count vouching for the rest of that turn. Returns the withdrawn vouch so a dispatch
    /// that is refused before anything is sent can put it back.
    @discardableResult
    func beginCompactionContextCountSuspension() -> WithdrawnContextCountVouch {
        let (withdrawn, shouldNotify) = contextUsageState.beginCompactionContextCountSuspension()
        selfCompactNativeCompletion?.noteVouchedContextCount(nil)
        if shouldNotify {
            noteMonitorObservationInputsChanged()
        }
        return withdrawn
    }

    func endCompactionContextCountSuspension() {
        contextUsageState.endCompactionContextCountSuspension()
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
        let (restored, shouldNotify) = contextUsageState.restoreContextCountVouchAfterUnsentCompaction(
            withdrawn,
            selectedAgent: selectedAgent,
            snapshotUsedTokens: contextUsageSnapshot?.used
        )
        guard restored else { return }
        selfCompactNativeCompletion?.noteVouchedContextCount(vouchedContextCount?.tokens)
        if shouldNotify {
            noteMonitorObservationInputsChanged()
        }
    }

    /// Records which figures a live usage report from the selected provider vouches for.
    func noteLiveContextUsageReport(contextUsedTokens: Int?, promptTokens: Int?, modelContextWindow: Int?) {
        let (shouldNotifyExport, didWriteCountVouch) = contextUsageState.noteLiveContextUsageReport(
            contextUsedTokens: contextUsedTokens,
            promptTokens: promptTokens,
            modelContextWindow: modelContextWindow,
            selectedAgent: selectedAgent,
            snapshot: contextUsageSnapshot
        )
        if didWriteCountVouch {
            selfCompactNativeCompletion?.noteVouchedContextCount(vouchedContextCount?.tokens)
        }
        if shouldNotifyExport {
            noteMonitorObservationInputsChanged()
        }
    }

    /// Context-usage facts exported to oversight and self-compaction admission.
    ///
    /// Usage written before the current provider was selected is not reported: a count or window is
    /// reported only while it still equals the value the current provider's own live usage report
    /// produced, since the last provider change, compaction (count only), or relaunch.
    var observationContextLoad: DomainAgentSessionContextLoad? {
        guard let usage = contextUsageSnapshot else { return nil }
        // `ACPContextUsageEstimator` stores a billed count only under `.turnFinalization` (a later
        // window-only update keeps that source), and occupancy only under `.acpUsageEvent`.
        let isACPBilledCount = selectedAgent.acpProviderID != nil && usage.source == .turnFinalization
        // A compaction signal carries the pre-compaction count forward; it no longer describes the
        // context, so only the window can still be current until the next usage report.
        let countIsCurrent = usage.source != .compactionSignal
            && !isACPBilledCount
            && usage.used.map { ContextUsageVouch(agent: selectedAgent, tokens: $0) }
            == vouchedContextCount
        let windowIsCurrent = usage.window.map { ContextUsageVouch(agent: selectedAgent, tokens: $0) }
            == vouchedContextWindow
        let countConfidence = countIsCurrent ? (vouchedContextCountConfidence ?? usage.confidence) : nil
        let confidence: DomainAgentSessionContextLoad.Confidence? = countConfidence.map { label in
            switch label {
            case .exact: .exact
            case .bestEffort: .bestEffort
            case .inferred: .inferred
            }
        }
        return DomainAgentSessionContextLoad(
            usedTokens: countIsCurrent ? usage.used : nil,
            windowTokens: windowIsCurrent ? usage.window : nil,
            confidence: confidence
        )
    }
}
