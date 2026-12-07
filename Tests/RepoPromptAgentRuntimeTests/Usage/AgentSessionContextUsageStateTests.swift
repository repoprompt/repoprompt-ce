import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import XCTest

final class AgentSessionContextUsageStateTests: XCTestCase {
    func testIdentityValidContextWindowCapacityRequiresMatchingProviderAndModel() {
        var state = AgentSessionContextUsageState()
        XCTAssertTrue(state.recordContextWindowCapacity(200_000, selectedAgent: .claudeCode, modelKey: "claude-opus-4-6"))
        XCTAssertFalse(state.recordContextWindowCapacity(200_000, selectedAgent: .claudeCode, modelKey: "claude-opus-4-6"))
        XCTAssertEqual(state.identityValidContextWindowCapacity(selectedAgent: .claudeCode, modelKey: "claude-opus-4-6"), 200_000)
        XCTAssertNil(state.identityValidContextWindowCapacity(selectedAgent: .codexExec, modelKey: "claude-opus-4-6"))
        XCTAssertNil(state.identityValidContextWindowCapacity(selectedAgent: .claudeCode, modelKey: "claude-sonnet-4-6"))
    }

    func testLiveContextUsageReportVouchesExactAndBestEffortAndWithdrawsOnConflict() {
        var state = AgentSessionContextUsageState()
        let snapshot = ContextUsageSnapshot(used: 50000, window: 200_000, confidence: .exact, source: .claudeUsageEvent)

        let bestEffort = state.noteLiveContextUsageReport(
            contextUsedTokens: nil,
            promptTokens: 50000,
            modelContextWindow: 200_000,
            selectedAgent: .claudeCode,
            snapshot: snapshot
        )
        XCTAssertTrue(bestEffort.shouldNotifyExport)
        XCTAssertTrue(bestEffort.didWriteCountVouch)
        XCTAssertEqual(state.vouchedContextCount, AgentContextUsageVouch(agent: .claudeCode, tokens: 50000))
        XCTAssertEqual(state.vouchedContextCountConfidence, .bestEffort)
        XCTAssertEqual(state.vouchedContextWindow, AgentContextUsageVouch(agent: .claudeCode, tokens: 200_000))

        // Re-vouching the same count with an exact occupancy report upgrades confidence and notifies export.
        let exact = state.noteLiveContextUsageReport(
            contextUsedTokens: 50000,
            promptTokens: nil,
            modelContextWindow: nil,
            selectedAgent: .claudeCode,
            snapshot: snapshot
        )
        XCTAssertTrue(exact.shouldNotifyExport)
        XCTAssertEqual(state.vouchedContextCountConfidence, .exact)

        // A conflicting count withdraws the vouch and clears confidence.
        let conflict = state.noteLiveContextUsageReport(
            contextUsedTokens: 12000,
            promptTokens: nil,
            modelContextWindow: nil,
            selectedAgent: .claudeCode,
            snapshot: snapshot
        )
        XCTAssertTrue(conflict.shouldNotifyExport)
        XCTAssertNil(state.vouchedContextCount)
        XCTAssertNil(state.vouchedContextCountConfidence)
    }

    func testCompactionSuspensionAndRevisionGuardedRestore() {
        var state = AgentSessionContextUsageState()
        let snapshot = ContextUsageSnapshot(used: 80000, window: 200_000, confidence: .exact, source: .claudeUsageEvent)
        _ = state.noteLiveContextUsageReport(
            contextUsedTokens: 80000,
            promptTokens: nil,
            modelContextWindow: 200_000,
            selectedAgent: .claudeCode,
            snapshot: snapshot
        )

        let (withdrawn, shouldNotify) = state.beginCompactionContextCountSuspension()
        XCTAssertTrue(shouldNotify)
        XCTAssertTrue(state.contextCountVouchAwaitsOccupancyReport)
        XCTAssertNil(state.vouchedContextCount)
        XCTAssertEqual(withdrawn.vouch?.tokens, 80000)

        // Unsent compaction restores the vouch if no intervening write occurred.
        let restored = state.restoreContextCountVouchAfterUnsentCompaction(
            withdrawn,
            selectedAgent: .claudeCode,
            snapshotUsedTokens: 80000
        )
        XCTAssertTrue(restored.restored)
        XCTAssertTrue(restored.shouldNotifyExport)
        XCTAssertEqual(state.vouchedContextCount?.tokens, 80000)
        XCTAssertEqual(state.vouchedContextCountConfidence, .exact)

        // An intervening count withdrawal bumps revision so a stale withdrawn vouch cannot restore.
        let (withdrawnAgain, _) = state.beginCompactionContextCountSuspension()
        _ = state.setVouchedContextCount(nil)
        let staleRestore = state.restoreContextCountVouchAfterUnsentCompaction(
            withdrawnAgain,
            selectedAgent: .claudeCode,
            snapshotUsedTokens: 80000
        )
        XCTAssertFalse(staleRestore.restored)
        XCTAssertNil(state.vouchedContextCount)
    }
}
