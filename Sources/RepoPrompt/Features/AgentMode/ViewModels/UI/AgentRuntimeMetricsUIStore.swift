import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

@MainActor
@Observable
final class AgentRuntimeMetricsUIStore {
    @ObservationIgnored var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    let runtimeVM = AgentRuntimeSidebarViewModel()
    private(set) var revision: Int = 0

    func update(
        transcriptSnapshot: AgentTranscriptAnalyticsSnapshot,
        codexUsage: AgentContextUsage?,
        liveSelectedFileCount: Int?,
        liveSelectionSummary: AgentContextSelectionSummary? = nil,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        claudeWakePressure: ClaudeWakeContextPressure.Presentation? = nil
    ) {
        let previousSnapshot = runtimeVM.snapshot
        runtimeVM.update(
            snapshot: transcriptSnapshot,
            codexUsage: codexUsage,
            claudeWakePressure: claudeWakePressure,
            liveSelectedFileCount: liveSelectedFileCount,
            liveSelectionSummary: liveSelectionSummary,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw
        )
        let didPublish = runtimeVM.snapshot != previousSnapshot
        if didPublish {
            revision &+= 1
        }
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                "runtimeMetrics",
                published: didPublish,
                details: [
                    "revision": String(revision),
                    "usedTokens": runtimeVM.snapshot.usedTokens.map(String.init) ?? "nil",
                    "estimatedTranscriptTokens": runtimeVM.snapshot.estimatedTranscriptTokens.map(String.init) ?? "nil",
                    "selectionFileCount": runtimeVM.snapshot.selectionFileCount.map(String.init) ?? "nil",
                    "selectionSliceRanges": runtimeVM.snapshot.selectionSummary.map { String($0.sliceRangeCount) } ?? "nil",
                    "updatedAtChanged": String(runtimeVM.snapshot.updatedAt != previousSnapshot.updatedAt)
                ]
            )
        #endif
    }
}
