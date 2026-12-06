import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package struct AgentLocalComposerCandidate {
    package let itemID: UUID
    package let fence: AgentRunStartStopFence
    package var position: Int?

    package init(
        itemID: UUID,
        fence: AgentRunStartStopFence,
        position: Int? = nil
    ) {
        self.itemID = itemID
        self.fence = fence
        self.position = position
    }
}

package enum AgentLocalComposerDisposition {
    case retained
    case rolledBack
}

package struct AgentDeferredActiveAgentRunTimerRollback {
    package let originalStartedAt: Date?

    package init(originalStartedAt: Date?) {
        self.originalStartedAt = originalStartedAt
    }
}

package enum AgentRunningStatusSource: Equatable {
    case transport
    case reasoning
    case reconnect
}

package struct AgentCodexReasoningSegmentState {
    package var summaryMarkdown: String
    package var bodyMarkdown: String
    package var transcriptItemID: UUID?
    package var statusTitle: String?

    package init(
        summaryMarkdown: String = "",
        bodyMarkdown: String = "",
        transcriptItemID: UUID? = nil,
        statusTitle: String? = nil
    ) {
        self.summaryMarkdown = summaryMarkdown
        self.bodyMarkdown = bodyMarkdown
        self.transcriptItemID = transcriptItemID
        self.statusTitle = statusTitle
    }
}

package struct AgentTurnRuntimeAnchor: Equatable {
    package let userItemID: UUID
    package let userSequenceIndex: Int
    package let startedAt: Date

    package init(
        userItemID: UUID,
        userSequenceIndex: Int,
        startedAt: Date
    ) {
        self.userItemID = userItemID
        self.userSequenceIndex = userSequenceIndex
        self.startedAt = startedAt
    }
}

/// A context figure and the provider whose own live usage report produced it.
package struct AgentContextUsageVouch: Equatable {
    package let agent: AgentProviderKind
    package let tokens: Int

    package init(
        agent: AgentProviderKind,
        tokens: Int
    ) {
        self.agent = agent
        self.tokens = tokens
    }
}

/// The model epoch an ACP `usage_update` occupancy report belongs to, marked for the current
/// turn only. Consumed at turn finalization and cleared when a turn begins; kept on the session
/// so it can never outlive or be inherited across session objects.
package struct AgentContextOccupancyEpoch: Equatable {
    package let agent: AgentProviderKind
    package let modelRaw: String

    package init(
        agent: AgentProviderKind,
        modelRaw: String
    ) {
        self.agent = agent
        self.modelRaw = modelRaw
    }
}

package enum AgentLocalConversationOrigin: Equatable {
    case unbound
    case foregroundDraft
    case createdBinding
}

package struct AgentPersistentBindingTransitionToken: Equatable {
    package let tabID: UUID
    package let sessionIdentity: ObjectIdentifier
    package let binding: AgentPersistentSessionBindingIdentity?
    package let transitionGeneration: UInt64
    package let sourceItemsRevision: Int

    package init(
        tabID: UUID,
        sessionIdentity: ObjectIdentifier,
        binding: AgentPersistentSessionBindingIdentity?,
        transitionGeneration: UInt64,
        sourceItemsRevision: Int
    ) {
        self.tabID = tabID
        self.sessionIdentity = sessionIdentity
        self.binding = binding
        self.transitionGeneration = transitionGeneration
        self.sourceItemsRevision = sourceItemsRevision
    }
}

package struct AgentToolCorrelationScanResult {
    package let indices: [Int]
    package let scannedItemCount: Int

    package var lastIndex: Int? {
        indices.last
    }

    package init(
        indices: [Int],
        scannedItemCount: Int
    ) {
        self.indices = indices
        self.scannedItemCount = scannedItemCount
    }
}
