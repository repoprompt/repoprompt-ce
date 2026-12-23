import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import SwiftUI

@MainActor
@Observable
final class AgentRuntimeSidebarViewModel {
    enum UsageSource: String, Equatable {
        case codexLive
        case toolDerived
        case unavailable
        case awaitingPostCompaction

        var label: String {
            switch self {
            case .codexLive:
                "Live"
            case .toolDerived:
                "Estimated (tools)"
            case .unavailable:
                "Unavailable"
            case .awaitingPostCompaction:
                "Awaiting post-compaction usage"
            }
        }
    }

    struct ContextSnapshot: Equatable {
        var updatedAt: Date?
        var usedTokens: Int?
        var awaitingPostCompactionUsage = false
        var claudeWakePressure: ClaudeWakeContextPressure.Presentation?
        var estimatedTranscriptTokens: Int?
        var contextWindowTokens: Int?
        var usageSource: UsageSource = .unavailable
        var selectionFileCount: Int?
        var selectionSummary: AgentContextSelectionSummary?
        var selectionTokens: Int?
        var selectionDeltaTokens: Int?
        var observedReadFileCount: Int = 0
        var tokenStatsTotal: Int?
        var selectedAgent: AgentProviderKind?
        var selectedModelRaw: String?

        /// The whole transcript is not an occupancy estimate once compaction invalidated it.
        var displayUsedTokens: Int? {
            awaitingPostCompactionUsage ? nil : (usedTokens ?? estimatedTranscriptTokens)
        }

        var displayUsageLabel: String {
            if awaitingPostCompactionUsage { return UsageSource.awaitingPostCompaction.label }
            return usedTokens != nil ? usageSource.label : "Estimated"
        }

        /// Context window with a known model or provider fallback when the provider hasn't reported
        /// one yet; nil when the window is unknown, so the UI never presents a guess as fact.
        /// With a known agent, encoded selections (`base:effort`) resolve through
        /// `resolvedModel(forRaw:agentKind:)`; without one, only an exact raw match
        /// can be trusted because the specifier grammar is agent-specific.
        var effectiveContextWindowTokens: Int? {
            if let contextWindowTokens {
                return contextWindowTokens
            }
            let model: AgentModel? = if let selectedAgent {
                AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent)
            } else {
                selectedModelRaw.flatMap(AgentModel.init(rawValue:))
            }
            if let selectedAgent,
               let compatibleContextWindow = ClaudeCompatibleModelCatalogAdapter.contextWindowTokens(
                   forRequestedModelRaw: selectedModelRaw,
                   agentKind: selectedAgent
               )
            {
                return compatibleContextWindow
            }
            if let modelContextWindow = model?.contextWindowTokens {
                return modelContextWindow
            }
            switch selectedAgent {
            case .grokBuild: return 500_000 // grok 4.5/4.6 advertise totalContextTokens 500000
            case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible,
                 .openCode, .cursor, .antigravity, .codexExec, .devin, .none:
                return nil
            }
        }
    }

    private(set) var snapshot: ContextSnapshot = .init()
    private(set) var latestContextBuilderResult: ToolResultDTOs.ContextBuilderDTO?

    private struct SelectionToolMetrics: Equatable {
        let fileCount: Int
        let tokens: Int?
        let timestamp: Date
    }

    private static func trustedSelectionTokens(
        from metrics: SelectionToolMetrics?,
        liveSelectionFileCount: Int?,
        liveSelectionSummary: AgentContextSelectionSummary?
    ) -> Int? {
        guard let metrics else { return nil }
        if let liveSelectionSummary,
           liveSelectionSummary.slicedFileCount > 0 || liveSelectionSummary.sliceRangeCount > 0
        {
            return nil
        }
        guard let liveSelectionFileCount else {
            return metrics.tokens
        }
        guard liveSelectionFileCount > 0 else {
            return nil
        }
        guard metrics.fileCount == liveSelectionFileCount else {
            return nil
        }
        return metrics.tokens
    }

    private struct TimestampedToolResult<Value: Equatable>: Equatable {
        let value: Value
        let timestamp: Date
    }

    @ObservationIgnored private var latestWorkspaceContext: TimestampedToolResult<ToolResultDTOs.PromptContextDTO>?
    @ObservationIgnored private var latestManageSelection: TimestampedToolResult<ToolResultDTOs.SelectionReply>?
    @ObservationIgnored private var observedReadFiles: Set<String> = []
    @ObservationIgnored private var processedItemIDs: Set<UUID> = []
    @ObservationIgnored private var activeTranscriptFirstItemID: UUID?
    @ObservationIgnored private var lastSeenCodexUsage: AgentContextUsage?
    @ObservationIgnored private var lastUpdatedAt: Date?

    func update(
        snapshot transcriptSnapshot: AgentTranscriptAnalyticsSnapshot,
        codexUsage: AgentContextUsage?,
        claudeWakePressure: ClaudeWakeContextPressure.Presentation? = nil,
        liveSelectedFileCount: Int? = nil,
        liveSelectionSummary: AgentContextSelectionSummary? = nil,
        selectedAgent: AgentProviderKind? = nil,
        selectedModelRaw: String? = nil
    ) {
        activeTranscriptFirstItemID = nil
        processedItemIDs.removeAll()
        // Only bump `lastUpdatedAt` when meaningful runtime inputs actually change.
        // Updating the timestamp unconditionally defeats the downstream snapshot
        // equality guard in `AgentRuntimeMetricsUIStore` and causes revision churn.
        var meaningfulChange = false

        let nextObservedReadFiles = transcriptSnapshot.observedReadFiles
        if nextObservedReadFiles != observedReadFiles {
            observedReadFiles = nextObservedReadFiles
            meaningfulChange = true
        }

        let nextWorkspaceContextItem = transcriptSnapshot.latestWorkspaceContextItem
        let nextWorkspaceContext = nextWorkspaceContextItem.flatMap { item in
            ToolJSON.decodeResult(ToolResultDTOs.PromptContextDTO.self, from: item.toolResultJSON).map {
                TimestampedToolResult(value: $0, timestamp: item.timestamp)
            }
        }
        if nextWorkspaceContext != latestWorkspaceContext {
            latestWorkspaceContext = nextWorkspaceContext
            meaningfulChange = true
        }

        let nextManageSelectionItem = transcriptSnapshot.latestManageSelectionItem
        let nextManageSelection = nextManageSelectionItem.flatMap { item in
            ToolJSON.decodeResult(ToolResultDTOs.SelectionReply.self, from: item.toolResultJSON).map {
                TimestampedToolResult(value: $0, timestamp: item.timestamp)
            }
        }
        if nextManageSelection != latestManageSelection {
            latestManageSelection = nextManageSelection
            meaningfulChange = true
        }

        let nextContextBuilderResult = transcriptSnapshot.latestContextBuilderItem.flatMap {
            ToolJSON.decodeResult(ToolResultDTOs.ContextBuilderDTO.self, from: $0.toolResultJSON)
        }
        if nextContextBuilderResult != latestContextBuilderResult {
            latestContextBuilderResult = nextContextBuilderResult
            meaningfulChange = true
        }

        if lastSeenCodexUsage != codexUsage {
            lastSeenCodexUsage = codexUsage
            meaningfulChange = true
        }

        if meaningfulChange {
            lastUpdatedAt = Date()
        }

        updateContextSnapshot(
            estimatedTranscriptTokens: transcriptSnapshot.estimatedTranscriptTokens,
            codexUsage: codexUsage,
            claudeWakePressure: claudeWakePressure,
            liveSelectedFileCount: liveSelectedFileCount,
            liveSelectionSummary: liveSelectionSummary,
            selectedAgent: selectedAgent ?? transcriptSnapshot.selectedAgent,
            selectedModelRaw: selectedModelRaw
        )
    }

    private func updateContextSnapshot(
        estimatedTranscriptTokens: Int?,
        codexUsage: AgentContextUsage?,
        claudeWakePressure: ClaudeWakeContextPressure.Presentation? = nil,
        liveSelectedFileCount: Int?,
        liveSelectionSummary: AgentContextSelectionSummary?,
        selectedAgent: AgentProviderKind?,
        selectedModelRaw: String?
    ) {
        let previousSnapshot = snapshot
        var next = ContextSnapshot()
        next.updatedAt = lastUpdatedAt
        next.observedReadFileCount = observedReadFiles.count
        next.estimatedTranscriptTokens = estimatedTranscriptTokens
        next.claudeWakePressure = claudeWakePressure

        let toolTotalTokens = latestWorkspaceContext?.value.tokenStats?.total ?? latestManageSelection?.value.tokenStats?.total
        next.tokenStatsTotal = toolTotalTokens

        if let codexUsage {
            let last = codexUsage.lastTotalTokens ?? 0
            let total = codexUsage.totalTotalTokens ?? 0
            let used = last > 0 ? last : total
            next.usedTokens = used > 0 ? used : nil
            next.contextWindowTokens = codexUsage.modelContextWindow
            next.awaitingPostCompactionUsage = codexUsage.awaitingPostCompactionUsage == true
            next.usageSource = next.awaitingPostCompactionUsage ? .awaitingPostCompaction
                : (next.usedTokens != nil ? .codexLive : .unavailable)
        } else if let toolTotalTokens {
            next.usedTokens = toolTotalTokens
            next.contextWindowTokens = nil
            next.usageSource = .toolDerived
        } else {
            next.usageSource = .unavailable
        }

        let selectionToolMetrics = latestToolSelectionMetrics()
        let selectionFiles = liveSelectionSummary?.totalExplicitFileCount ?? liveSelectedFileCount ?? selectionToolMetrics?.fileCount
        let selectionTokens = Self.trustedSelectionTokens(
            from: selectionToolMetrics,
            liveSelectionFileCount: selectionFiles,
            liveSelectionSummary: liveSelectionSummary
        )
        next.selectionSummary = liveSelectionSummary
        next.selectionTokens = selectionTokens

        if let selectionFiles {
            next.selectionFileCount = selectionFiles
        }

        if let previousTokens = previousSnapshot.selectionTokens,
           let selectionTokens,
           previousTokens != selectionTokens
        {
            next.selectionDeltaTokens = selectionTokens - previousTokens
        }

        next.selectedAgent = selectedAgent
        next.selectedModelRaw = selectedModelRaw

        if snapshot != next {
            snapshot = next
        }
    }

    func update(
        items: [AgentChatItem],
        codexUsage: AgentContextUsage?,
        liveSelectedFileCount: Int? = nil,
        liveSelectionSummary: AgentContextSelectionSummary? = nil,
        selectedAgent: AgentProviderKind? = nil,
        selectedModelRaw: String? = nil
    ) {
        resetIfTranscriptChanged(items: items)
        processNewItems(items)

        if lastSeenCodexUsage != codexUsage {
            lastSeenCodexUsage = codexUsage
            lastUpdatedAt = Date()
        }

        let transcriptChars = items.reduce(0) { $0 + $1.text.count }
        updateContextSnapshot(
            estimatedTranscriptTokens: transcriptChars > 0 ? transcriptChars / 4 : nil,
            codexUsage: codexUsage,
            liveSelectedFileCount: liveSelectedFileCount,
            liveSelectionSummary: liveSelectionSummary,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw
        )
    }

    private func latestToolSelectionMetrics() -> SelectionToolMetrics? {
        let workspaceMetrics = latestWorkspaceContext.flatMap { result -> SelectionToolMetrics? in
            guard let selection = result.value.selection else { return nil }
            return SelectionToolMetrics(
                fileCount: selection.files.count,
                tokens: selection.totalTokens,
                timestamp: result.timestamp
            )
        }
        let manageSelectionMetrics = latestManageSelection.flatMap { result -> SelectionToolMetrics? in
            guard let files = result.value.files else { return nil }
            return SelectionToolMetrics(
                fileCount: files.count,
                tokens: result.value.totalTokens,
                timestamp: result.timestamp
            )
        }

        switch (workspaceMetrics, manageSelectionMetrics) {
        case let (workspaceMetrics?, manageSelectionMetrics?):
            return manageSelectionMetrics.timestamp >= workspaceMetrics.timestamp
                ? manageSelectionMetrics
                : workspaceMetrics
        case let (workspaceMetrics?, nil):
            return workspaceMetrics
        case let (nil, manageSelectionMetrics?):
            return manageSelectionMetrics
        case (nil, nil):
            return nil
        }
    }

    private func resetIfTranscriptChanged(items: [AgentChatItem]) {
        let firstID = items.first?.id
        if firstID != activeTranscriptFirstItemID {
            activeTranscriptFirstItemID = firstID
            processedItemIDs.removeAll()
            latestWorkspaceContext = nil
            latestManageSelection = nil
            latestContextBuilderResult = nil
            observedReadFiles.removeAll()
            lastUpdatedAt = nil
        }
    }

    private func processNewItems(_ items: [AgentChatItem]) {
        for item in items where !processedItemIDs.contains(item.id) {
            processedItemIDs.insert(item.id)
            process(item)
        }
    }

    private func process(_ item: AgentChatItem) {
        guard let toolName = normalizedToolCardName(item.toolName) else { return }
        let normalized = toolName.lowercased()

        if item.kind == .toolCall, normalized == "read_file",
           let args = ToolJSON.decodeArgs(ToolArgsDTOs.ReadFileArgs.self, from: item.toolArgsJSON),
           let path = args.path?.trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty
        {
            observedReadFiles.insert(path)
            lastUpdatedAt = item.timestamp
        }

        guard item.kind == .toolResult else { return }
        switch normalized {
        case "workspace_context":
            if let dto = ToolJSON.decodeResult(ToolResultDTOs.PromptContextDTO.self, from: item.toolResultJSON) {
                latestWorkspaceContext = TimestampedToolResult(value: dto, timestamp: item.timestamp)
                lastUpdatedAt = item.timestamp
            }
        case "manage_selection":
            if let dto = ToolJSON.decodeResult(ToolResultDTOs.SelectionReply.self, from: item.toolResultJSON) {
                latestManageSelection = TimestampedToolResult(value: dto, timestamp: item.timestamp)
                lastUpdatedAt = item.timestamp
            }
        case "context_builder":
            if let dto = ToolJSON.decodeResult(ToolResultDTOs.ContextBuilderDTO.self, from: item.toolResultJSON) {
                latestContextBuilderResult = dto
                lastUpdatedAt = item.timestamp
            }
        case "read_file":
            if let dto = ToolJSON.decodeResult(ToolResultDTOs.ReadFileReply.self, from: item.toolResultJSON),
               let path = dto.displayPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty
            {
                observedReadFiles.insert(path)
                lastUpdatedAt = item.timestamp
            }
        default:
            break
        }
    }
}
