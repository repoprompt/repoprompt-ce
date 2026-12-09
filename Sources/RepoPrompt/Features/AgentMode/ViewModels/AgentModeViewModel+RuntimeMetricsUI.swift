import Foundation

@MainActor
extension AgentModeViewModel {
    func syncRuntimeMetricsUIState(
        liveSelectedFileCount: Int? = nil,
        liveSelectionSummary: AgentContextSelectionSummary? = nil
    ) {
        #if DEBUG
            test_syncRuntimeMetricsCallCount += 1
        #endif
        lastStreamingRuntimeMetricsSyncUptime = ProcessInfo.processInfo.systemUptime
        ui.runtimeMetrics.update(
            transcriptSnapshot: activeTranscriptAnalyticsSnapshot,
            codexUsage: contextUsage,
            liveSelectedFileCount: liveSelectedFileCount,
            liveSelectionSummary: liveSelectionSummary,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            claudeWakePressure: activeSession.flatMap { .init(session: $0) }
        )
    }
}
