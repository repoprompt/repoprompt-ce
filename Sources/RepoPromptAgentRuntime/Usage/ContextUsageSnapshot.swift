import Foundation
import RepoPromptDomainRuntime

package enum ContextUsageSnapshotSource: String, Codable, Equatable {
    case claudeUsageEvent
    case geminiUsageEvent
    case codexNativeUsage
    case acpUsageEvent
    case turnFinalization
    case persistedTurns
    case compactionSignal
}

package enum ContextUsageSnapshotConfidence: String, Codable, Equatable {
    case exact
    case bestEffort
    case inferred
}

package struct ContextUsageSnapshot: Codable, Equatable {
    package var used: Int?
    package var window: Int?
    package var confidence: ContextUsageSnapshotConfidence
    package var source: ContextUsageSnapshotSource
    package var compactedAt: Date?

    package init(
        used: Int?,
        window: Int?,
        confidence: ContextUsageSnapshotConfidence,
        source: ContextUsageSnapshotSource,
        compactedAt: Date? = nil
    ) {
        self.used = used
        self.window = window
        self.confidence = confidence
        self.source = source
        self.compactedAt = compactedAt
    }
}

package extension ContextUsageSnapshot {
    static func fromAgentContextUsage(
        _ usage: AgentContextUsage?,
        source: ContextUsageSnapshotSource,
        confidence: ContextUsageSnapshotConfidence,
        compactedAt: Date? = nil
    ) -> ContextUsageSnapshot? {
        let used = usage?.lastTotalTokens
        let window = usage?.modelContextWindow
        guard used != nil || window != nil || compactedAt != nil else { return nil }
        return ContextUsageSnapshot(
            used: used,
            window: window,
            confidence: confidence,
            source: source,
            compactedAt: compactedAt
        )
    }
}

package typealias ProviderTurnContextUsageBuilder = (_ turns: [AgentTokenUsagePersist], _ modelContextWindow: Int?) -> AgentContextUsage?
