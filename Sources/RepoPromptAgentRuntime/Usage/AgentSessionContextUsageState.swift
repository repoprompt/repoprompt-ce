import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// A transient rollback value, not another occupancy owner or persisted record. Callers restore
/// only under their exact mutation claim and only with definite pre-write evidence.
package struct AgentProviderSwitchContextSnapshot {
    package let usage: ContextUsageSnapshot?
    package let codexUsage: AgentContextUsage?
    package let compactedAt: Date?
    package let count: AgentContextUsageVouch?
    package let window: AgentContextUsageVouch?
    package let confidence: ContextUsageSnapshotConfidence?
    package let pendingTokens: [Int]
    package let accumulator: AgentNonCodexTurnTokenAccumulator?

    package init(
        usage: ContextUsageSnapshot?,
        codexUsage: AgentContextUsage?,
        compactedAt: Date?,
        count: AgentContextUsageVouch?,
        window: AgentContextUsageVouch?,
        confidence: ContextUsageSnapshotConfidence?,
        pendingTokens: [Int],
        accumulator: AgentNonCodexTurnTokenAccumulator?
    ) {
        self.usage = usage
        self.codexUsage = codexUsage
        self.compactedAt = compactedAt
        self.count = count
        self.window = window
        self.confidence = confidence
        self.pendingTokens = pendingTokens
        self.accumulator = accumulator
    }
}

/// A count vouch withdrawn at a compaction dispatch, with the revision the withdrawal produced.
package struct AgentWithdrawnContextCountVouch: Equatable {
    package let vouch: AgentContextUsageVouch?
    package let confidence: ContextUsageSnapshotConfidence?
    package let revision: UInt64

    package init(
        vouch: AgentContextUsageVouch?,
        confidence: ContextUsageSnapshotConfidence?,
        revision: UInt64
    ) {
        self.vouch = vouch
        self.confidence = confidence
        self.revision = revision
    }
}

/// Pure, callback-free state machine for context-window capacity and live usage vouching.
/// Side-effecting callers inspect returned transition flags to republish observation snapshots,
/// mark sessions dirty, or notify native compaction completion coordinators.
package struct AgentSessionContextUsageState {
    package var claudeAutoCompactWindowTokens: Int?
    package var contextWindowCapacity: AgentContextWindowCapacity?
    package var contextCompactedAt: Date?
    package var vouchedContextCount: AgentContextUsageVouch?
    package var vouchedContextWindow: AgentContextUsageVouch?
    package var vouchedContextCountConfidence: ContextUsageSnapshotConfidence?
    package var contextVouchSignalBatchDepth: Int = 0
    package var contextVouchSignalPending: Bool = false
    package var acpOccupancyReportThisTurn: AgentContextOccupancyEpoch?
    package var contextCountVouchRevision: UInt64 = 0
    package var contextCountVouchAwaitsOccupancyReport: Bool = false

    package init() {}

    package func identityValidContextWindowCapacity(
        selectedAgent: AgentProviderKind,
        modelKey: String
    ) -> Int? {
        guard let contextWindowCapacity,
              contextWindowCapacity.tokens > 0,
              contextWindowCapacity.agentRaw == selectedAgent.rawValue,
              contextWindowCapacity.modelRaw == modelKey
        else { return nil }
        return contextWindowCapacity.tokens
    }

    @discardableResult
    package mutating func recordContextWindowCapacity(
        _ tokens: Int,
        selectedAgent: AgentProviderKind,
        modelKey: String
    ) -> Bool {
        guard tokens > 0 else { return false }
        let next = AgentContextWindowCapacity(
            tokens: tokens,
            agentRaw: selectedAgent.rawValue,
            modelRaw: modelKey
        )
        guard contextWindowCapacity != next else { return false }
        contextWindowCapacity = next
        return true
    }

    package func activeClaudeAutoCompactWindowTokens(selectedAgent: AgentProviderKind) -> Int? {
        selectedAgent.usesClaudeNativeRuntime ? claudeAutoCompactWindowTokens : nil
    }

    /// Sets `vouchedContextCount`, bumping `contextCountVouchRevision`, clearing confidence on nil,
    /// and returning whether an unbatched export-change signal must be emitted.
    @discardableResult
    package mutating func setVouchedContextCount(_ newValue: AgentContextUsageVouch?) -> Bool {
        let oldValue = vouchedContextCount
        vouchedContextCount = newValue
        contextCountVouchRevision &+= 1
        if newValue == nil { vouchedContextCountConfidence = nil }
        return noteVouchTransition(from: oldValue, to: newValue)
    }

    /// Sets `vouchedContextWindow` and returns whether an unbatched export-change signal must be emitted.
    @discardableResult
    package mutating func setVouchedContextWindow(_ newValue: AgentContextUsageVouch?) -> Bool {
        let oldValue = vouchedContextWindow
        vouchedContextWindow = newValue
        return noteVouchTransition(from: oldValue, to: newValue)
    }

    @discardableResult
    package mutating func noteVouchTransition(
        from oldValue: AgentContextUsageVouch?,
        to newValue: AgentContextUsageVouch?
    ) -> Bool {
        guard (oldValue == nil) != (newValue == nil) else { return false }
        return noteExportChangedWithoutSnapshotWrite()
    }

    @discardableResult
    package mutating func noteExportChangedWithoutSnapshotWrite() -> Bool {
        if contextVouchSignalBatchDepth > 0 {
            contextVouchSignalPending = true
            return false
        }
        return true
    }

    @discardableResult
    package mutating func beginVouchSignalBatch() -> Bool {
        contextVouchSignalBatchDepth += 1
        return false
    }

    @discardableResult
    package mutating func endVouchSignalBatch() -> Bool {
        contextVouchSignalBatchDepth -= 1
        guard contextVouchSignalBatchDepth == 0, contextVouchSignalPending else { return false }
        contextVouchSignalPending = false
        return true
    }

    @discardableResult
    package mutating func beginCompactionContextCountSuspension() -> (withdrawn: AgentWithdrawnContextCountVouch, shouldNotifyExport: Bool) {
        let withdrawn = vouchedContextCount
        let withdrawnConfidence = vouchedContextCountConfidence
        let shouldNotify = setVouchedContextCount(nil)
        contextCountVouchAwaitsOccupancyReport = true
        return (
            AgentWithdrawnContextCountVouch(
                vouch: withdrawn,
                confidence: withdrawnConfidence,
                revision: contextCountVouchRevision
            ),
            shouldNotify
        )
    }

    package mutating func endCompactionContextCountSuspension() {
        contextCountVouchAwaitsOccupancyReport = false
    }

    /// Restores a vouch withdrawn by a compaction that never reached the provider, returning
    /// whether the vouch was restored and whether an export signal should fire.
    @discardableResult
    package mutating func restoreContextCountVouchAfterUnsentCompaction(
        _ withdrawn: AgentWithdrawnContextCountVouch,
        selectedAgent: AgentProviderKind,
        snapshotUsedTokens: Int?
    ) -> (restored: Bool, shouldNotifyExport: Bool) {
        guard let vouch = withdrawn.vouch,
              contextCountVouchRevision == withdrawn.revision,
              vouchedContextCount == nil,
              vouch.agent == selectedAgent,
              snapshotUsedTokens == vouch.tokens
        else { return (false, false) }
        let shouldNotify = setVouchedContextCount(vouch)
        vouchedContextCountConfidence = withdrawn.confidence
        return (true, shouldNotify)
    }

    /// Records which figures a live usage report from the selected provider vouches for.
    /// Returns whether an export-change notification should fire and whether `vouchedContextCount`
    /// was written during this report (so callers can notify native compaction coordinators).
    @discardableResult
    package mutating func noteLiveContextUsageReport(
        contextUsedTokens: Int?,
        promptTokens: Int?,
        modelContextWindow: Int?,
        selectedAgent: AgentProviderKind,
        snapshot: ContextUsageSnapshot?
    ) -> (shouldNotifyExport: Bool, didWriteCountVouch: Bool) {
        let reportsOccupancy = (contextUsedTokens ?? 0) > 0
        let reportedCount = reportsOccupancy ? contextUsedTokens : promptTokens
        var didWriteCountVouch = false
        _ = beginVouchSignalBatch()
        if let reportedCount, reportedCount > 0 {
            didWriteCountVouch = true
            if snapshot?.used == reportedCount {
                let previousLabel = vouchedContextCount == nil ? nil : vouchedContextCountConfidence
                _ = setVouchedContextCount(AgentContextUsageVouch(agent: selectedAgent, tokens: reportedCount))
                vouchedContextCountConfidence = reportsOccupancy ? .exact : .bestEffort
                if let previousLabel, previousLabel != vouchedContextCountConfidence {
                    _ = noteExportChangedWithoutSnapshotWrite()
                }
            } else {
                _ = setVouchedContextCount(nil)
            }
        }
        if let window = modelContextWindow, window > 0 {
            let nextWindow = snapshot?.window == window
                ? AgentContextUsageVouch(agent: selectedAgent, tokens: window)
                : nil
            _ = setVouchedContextWindow(nextWindow)
        }
        let shouldNotifyExport = endVouchSignalBatch()
        return (shouldNotifyExport, didWriteCountVouch)
    }
}
