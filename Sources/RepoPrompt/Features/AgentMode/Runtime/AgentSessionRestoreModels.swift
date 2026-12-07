import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct AgentSessionSidebarBuildRequest {
    let workspace: WorkspaceModel
    let tabNameByID: [UUID: String]
    let validTabIDs: Set<UUID>
    let boundSessionIDByTabID: [UUID: UUID]
    let prioritizedTabID: UUID?

    init(
        workspace: WorkspaceModel,
        tabNameByID: [UUID: String],
        validTabIDs: Set<UUID>,
        boundSessionIDByTabID: [UUID: UUID] = [:],
        prioritizedTabID: UUID? = nil
    ) {
        self.workspace = workspace
        self.tabNameByID = tabNameByID
        self.validTabIDs = validTabIDs
        self.boundSessionIDByTabID = boundSessionIDByTabID
        self.prioritizedTabID = prioritizedTabID
    }
}

struct AgentSessionSidebarBuildBatch {
    let entriesBySessionID: [UUID: AgentSessionIndexEntry]
    let preferredSessionIDByTabID: [UUID: UUID]
}

struct AgentSessionSidebarBuildResult {
    let entriesBySessionID: [UUID: AgentSessionIndexEntry]
    let preferredSessionIDByTabID: [UUID: UUID]
}

struct AgentSessionHydrationRequest {
    let workspace: WorkspaceModel
    let tabID: UUID
    let sessionID: UUID
    let resolvedDisplayName: String
    let hasPendingQuestionUI: Bool
    let transcriptViewportState: AgentTranscriptViewportState
    let isCompressedHistoryRevealed: Bool
    let initialPerformanceSnapshot: AgentTranscriptPerformanceSnapshot
}

struct AgentSessionHydrationPayload {
    /// Exact storage request scope, including legacy payloads without an embedded workspace ID.
    let sourceWorkspaceID: UUID
    let sessionID: UUID
    let persistedSession: AgentSession
    let canonicalLiveItems: [AgentChatItem]
    let transcript: AgentTranscript
    let builtPresentation: AgentBuiltTranscriptPresentation
    let canReusePreparedTranscript: Bool
    let preparedWithPendingQuestionUI: Bool
    let normalizedRunState: AgentSessionRunState
    let normalizedSelection: AgentModelCatalog.NormalizedAgentSelection
    let lastUserMessageAt: Date?
    let restoredIndexEntry: AgentSessionIndexEntry
    let needsReloadMigrationSave: Bool
}
