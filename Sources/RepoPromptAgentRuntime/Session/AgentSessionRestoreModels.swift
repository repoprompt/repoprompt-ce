import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

package struct AgentNormalizedSelection: Equatable {
    package let agent: AgentProviderKind
    package let modelRaw: String

    package init(agent: AgentProviderKind, modelRaw: String) {
        self.agent = agent
        self.modelRaw = modelRaw
    }
}

package struct AgentSessionSidebarBuildRequest {
    package let workspace: AgentSessionWorkspaceDescriptor
    package let tabNameByID: [UUID: String]
    package let validTabIDs: Set<UUID>
    package let boundSessionIDByTabID: [UUID: UUID]
    package let prioritizedTabID: UUID?

    package init(
        workspace: some AgentSessionWorkspaceTarget,
        tabNameByID: [UUID: String],
        validTabIDs: Set<UUID>,
        boundSessionIDByTabID: [UUID: UUID] = [:],
        prioritizedTabID: UUID? = nil
    ) {
        self.workspace = AgentSessionWorkspaceDescriptor(workspace)
        self.tabNameByID = tabNameByID
        self.validTabIDs = validTabIDs
        self.boundSessionIDByTabID = boundSessionIDByTabID
        self.prioritizedTabID = prioritizedTabID
    }
}

package struct AgentSessionSidebarBuildBatch {
    package let entriesBySessionID: [UUID: AgentSessionIndexEntry]
    package let preferredSessionIDByTabID: [UUID: UUID]

    package init(
        entriesBySessionID: [UUID: AgentSessionIndexEntry],
        preferredSessionIDByTabID: [UUID: UUID]
    ) {
        self.entriesBySessionID = entriesBySessionID
        self.preferredSessionIDByTabID = preferredSessionIDByTabID
    }
}

package struct AgentSessionSidebarBuildResult {
    package let entriesBySessionID: [UUID: AgentSessionIndexEntry]
    package let preferredSessionIDByTabID: [UUID: UUID]

    package init(
        entriesBySessionID: [UUID: AgentSessionIndexEntry],
        preferredSessionIDByTabID: [UUID: UUID]
    ) {
        self.entriesBySessionID = entriesBySessionID
        self.preferredSessionIDByTabID = preferredSessionIDByTabID
    }
}

package struct AgentSessionHydrationRequest {
    package let workspace: AgentSessionWorkspaceDescriptor
    package let tabID: UUID
    package let sessionID: UUID
    package let resolvedDisplayName: String
    package let hasPendingQuestionUI: Bool
    package let transcriptViewportState: AgentTranscriptViewportState
    package let isCompressedHistoryRevealed: Bool
    package let initialPerformanceSnapshot: AgentTranscriptPerformanceSnapshot

    package init(
        workspace: some AgentSessionWorkspaceTarget,
        tabID: UUID,
        sessionID: UUID,
        resolvedDisplayName: String,
        hasPendingQuestionUI: Bool,
        transcriptViewportState: AgentTranscriptViewportState,
        isCompressedHistoryRevealed: Bool,
        initialPerformanceSnapshot: AgentTranscriptPerformanceSnapshot
    ) {
        self.workspace = AgentSessionWorkspaceDescriptor(workspace)
        self.tabID = tabID
        self.sessionID = sessionID
        self.resolvedDisplayName = resolvedDisplayName
        self.hasPendingQuestionUI = hasPendingQuestionUI
        self.transcriptViewportState = transcriptViewportState
        self.isCompressedHistoryRevealed = isCompressedHistoryRevealed
        self.initialPerformanceSnapshot = initialPerformanceSnapshot
    }
}

package struct AgentSessionHydrationPayload {
    /// Exact storage request scope, including legacy payloads without an embedded workspace ID.
    package let sourceWorkspaceID: UUID
    package let sessionID: UUID
    package let persistedSession: AgentSession
    package let unavailableQueuedFiles: Set<UUID>
    package let canonicalLiveItems: [AgentChatItem]
    package let transcript: AgentTranscript
    package let builtPresentation: AgentBuiltTranscriptPresentation
    package let canReusePreparedTranscript: Bool
    package let preparedWithPendingQuestionUI: Bool
    package let normalizedRunState: AgentSessionRunState
    package let normalizedSelection: AgentNormalizedSelection
    package let lastUserMessageAt: Date?
    package let restoredIndexEntry: AgentSessionIndexEntry
    package let needsReloadMigrationSave: Bool

    package init(
        sourceWorkspaceID: UUID,
        sessionID: UUID,
        persistedSession: AgentSession,
        unavailableQueuedFiles: Set<UUID> = [],
        canonicalLiveItems: [AgentChatItem],
        transcript: AgentTranscript,
        builtPresentation: AgentBuiltTranscriptPresentation,
        canReusePreparedTranscript: Bool,
        preparedWithPendingQuestionUI: Bool,
        normalizedRunState: AgentSessionRunState,
        normalizedSelection: AgentNormalizedSelection,
        lastUserMessageAt: Date?,
        restoredIndexEntry: AgentSessionIndexEntry,
        needsReloadMigrationSave: Bool
    ) {
        self.sourceWorkspaceID = sourceWorkspaceID
        self.sessionID = sessionID
        self.persistedSession = persistedSession
        self.unavailableQueuedFiles = unavailableQueuedFiles
        self.canonicalLiveItems = canonicalLiveItems
        self.transcript = transcript
        self.builtPresentation = builtPresentation
        self.canReusePreparedTranscript = canReusePreparedTranscript
        self.preparedWithPendingQuestionUI = preparedWithPendingQuestionUI
        self.normalizedRunState = normalizedRunState
        self.normalizedSelection = normalizedSelection
        self.lastUserMessageAt = lastUserMessageAt
        self.restoredIndexEntry = restoredIndexEntry
        self.needsReloadMigrationSave = needsReloadMigrationSave
    }
}
