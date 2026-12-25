import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Present-but-unreadable delivery evidence must never become legacy resend authority.
package enum AgentProviderSwitchDelivery: String, Codable, Equatable {
    case ready
    case sending

    package init(from decoder: Decoder) throws {
        let value = try? decoder.singleValueContainer().decode(String.self)
        self = value.flatMap(Self.init(rawValue:)) ?? .sending
    }
}

package extension KeyedDecodingContainer {
    /// Also used by the synthesized lightweight header decoder. Only an absent key is legacy.
    func decodeIfPresent(_ type: AgentProviderSwitchDelivery.Type, forKey key: Key) throws -> AgentProviderSwitchDelivery? {
        guard contains(key) else { return nil }
        return (try? decode(type, forKey: key)) ?? .sending
    }
}

// MARK: - Agent Session Error

package enum AgentSessionError: Error, LocalizedError {
    case emptySession
    case invalidFilename(String)
    case decodingFailed(DecodingError)
    case loadFailed(Error)
    case noActiveWorkspace
    case invalidHandoffCutoff
    case handoffExecutionLocationUnavailable(String)

    package var localizedDescription: String {
        switch self {
        case .emptySession:
            "Cannot save an empty agent session"
        case let .invalidFilename(name):
            "Invalid agent session filename: \(name)"
        case let .decodingFailed(error):
            "Failed to decode agent session: \(error.localizedDescription)"
        case let .loadFailed(error):
            "Failed to load agent session: \(error.localizedDescription)"
        case .noActiveWorkspace:
            "No active workspace for agent session"
        case .invalidHandoffCutoff:
            "The selected handoff point is no longer available in this session transcript."
        case let .handoffExecutionLocationUnavailable(reason):
            "Handoff did not open a new chat because it could not keep this conversation's worktree execution location. \(reason)"
        }
    }

    package var errorDescription: String? {
        localizedDescription
    }
}

package struct AgentTokenUsagePersist: Codable, Equatable {
    package let runID: UUID?
    package let turnID: UUID?
    package let promptTokens: Int
    package let completionTokens: Int
    package let contextUsedTokens: Int?
    /// A zero-cost boundary record: older occupancy cannot describe the compacted context.
    package let contextCompacted: Bool
    package let estimatedUserInputTokens: Int
    package let estimatedToolInputTokens: Int
    package let estimatedToolOutputTokens: Int
    package let timestamp: Date

    package init(
        runID: UUID? = nil,
        turnID: UUID? = nil,
        promptTokens: Int,
        completionTokens: Int,
        contextUsedTokens: Int? = nil,
        contextCompacted: Bool = false,
        estimatedUserInputTokens: Int = 0,
        estimatedToolInputTokens: Int = 0,
        estimatedToolOutputTokens: Int = 0,
        timestamp: Date = Date()
    ) {
        self.runID = runID
        self.turnID = turnID
        self.promptTokens = max(0, promptTokens)
        self.completionTokens = max(0, completionTokens)
        self.contextCompacted = contextCompacted
        if let contextUsedTokens {
            let normalized = max(0, contextUsedTokens)
            self.contextUsedTokens = normalized > 0 ? normalized : nil
        } else {
            self.contextUsedTokens = nil
        }
        self.estimatedUserInputTokens = max(0, estimatedUserInputTokens)
        self.estimatedToolInputTokens = max(0, estimatedToolInputTokens)
        self.estimatedToolOutputTokens = max(0, estimatedToolOutputTokens)
        self.timestamp = timestamp
    }

    package var estimatedInputTokens: Int {
        estimatedUserInputTokens + estimatedToolInputTokens + estimatedToolOutputTokens
    }

    package var providerTotalTokens: Int {
        promptTokens + completionTokens
    }

    package var totalTokens: Int {
        if let contextUsedTokens, contextUsedTokens > 0 {
            return contextUsedTokens
        }
        let provider = providerTotalTokens
        if provider > 0 {
            return provider
        }
        return estimatedInputTokens
    }

    package enum CodingKeys: String, CodingKey {
        case runID
        case turnID
        case promptTokens
        case completionTokens
        case contextUsedTokens
        case contextCompacted
        case estimatedUserInputTokens
        case estimatedToolInputTokens
        case estimatedToolOutputTokens
        case timestamp
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runID = try container.decodeIfPresent(UUID.self, forKey: .runID)
        turnID = try container.decodeIfPresent(UUID.self, forKey: .turnID)
        promptTokens = try max(0, container.decode(Int.self, forKey: .promptTokens))
        completionTokens = try max(0, container.decode(Int.self, forKey: .completionTokens))
        contextCompacted = try container.decodeIfPresent(Bool.self, forKey: .contextCompacted) ?? false
        if let decodedContext = try container.decodeIfPresent(Int.self, forKey: .contextUsedTokens) {
            let normalized = max(0, decodedContext)
            contextUsedTokens = normalized > 0 ? normalized : nil
        } else {
            contextUsedTokens = nil
        }
        estimatedUserInputTokens = try max(0, container.decodeIfPresent(Int.self, forKey: .estimatedUserInputTokens) ?? 0)
        estimatedToolInputTokens = try max(0, container.decodeIfPresent(Int.self, forKey: .estimatedToolInputTokens) ?? 0)
        estimatedToolOutputTokens = try max(0, container.decodeIfPresent(Int.self, forKey: .estimatedToolOutputTokens) ?? 0)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(runID, forKey: .runID)
        try container.encodeIfPresent(turnID, forKey: .turnID)
        try container.encode(promptTokens, forKey: .promptTokens)
        try container.encode(completionTokens, forKey: .completionTokens)
        try container.encodeIfPresent(contextUsedTokens, forKey: .contextUsedTokens)
        if contextCompacted { try container.encode(true, forKey: .contextCompacted) }
        try container.encode(estimatedUserInputTokens, forKey: .estimatedUserInputTokens)
        try container.encode(estimatedToolInputTokens, forKey: .estimatedToolInputTokens)
        try container.encode(estimatedToolOutputTokens, forKey: .estimatedToolOutputTokens)
        try container.encode(timestamp, forKey: .timestamp)
    }
}

// MARK: - Agent Session

/// A model's own context capacity, scoped to the provider and model it was reported for, so a
/// value from another model never bounds or sizes this one.
package struct AgentContextWindowCapacity: Codable, Equatable {
    package var tokens: Int
    package var agentRaw: String
    /// The base model without its effort suffix (see `modelKey(forRaw:)`): effort does not change capacity.
    package var modelRaw: String

    package init(
        tokens: Int,
        agentRaw: String,
        modelRaw: String
    ) {
        self.tokens = tokens
        self.agentRaw = agentRaw
        self.modelRaw = modelRaw
    }
}

/// Persisted agent mode session containing the chat transcript and configuration
package struct AgentSession: Codable, Identifiable, Equatable {
    // 9 adds the granular observer-session Auto-wake target UUID set.
    //
    // Organizational placement (`organizationalParentID`, `delegationScopeID`) is additive and
    // `decodeIfPresent` *without* a bump, matching the metadata index: a bump would make this build
    // rewrite every older session file on load and would not stop an older build from dropping the
    // fields on its own re-save. An older file decodes with no placement (spawn provenance applies).
    package static let currentSerializationVersion = 9
    package static let legacyUnversionedSerializationVersion = 0

    package let id: UUID
    package var serializationVersion: Int
    package var workspaceID: UUID?
    package var composeTabID: UUID?
    package var name: String
    package var savedAt: Date
    package var fileURL: URL?

    /// Last user interaction timestamp (user message or answered question)
    package var lastUserMessageAt: Date?

    /// Mutable full-detail working suffix retained for runtime compatibility and legacy decode.
    /// Newly persisted sessions store this empty and rebuild it from the transcript when needed.
    package var items: [AgentChatItemPersist]

    /// Structured transcript source of truth. Compacted turns may retain only summary shells.
    package var transcript: AgentTranscript?

    /// Optional lightweight item count for sessions where transcript/items are unloaded.
    package var itemCount: Int?

    /// Snapshot of canonical vs default-presented transcript counts.
    package var transcriptProjectionCounts: AgentTranscriptProjectionCounts?

    /// Agent kind used for this session (e.g., "claudeCode", "codexExec", "openCode")
    package var agentKind: String?

    /// Model used for this session (e.g., "sonnet", "opus", "codexMedium")
    package var agentModel: String?

    /// User-selected effort for this conversation (Codex or Claude-compatible providers).
    package var agentReasoningEffort: String?

    /// Explicit provider-advertised ACP model parameters, stored independently from the base model.
    package var acpModelParameterSelections: [ACPModelParameterSelection]

    /// State of the last run
    package var lastRunState: String?

    /// Workflow applied to the first accepted run. The identity is write-once.
    package var originWorkflowID: String?
    package var originWorkflowDisplayName: String?
    package var pendingComposerQueueRecovery: [AgentQueuedDraft]?

    /// Start time of the most recently accepted run. This is durable and is not
    /// the transient elapsed-timer value used while a run is active.
    package var lastRunStartedAt: Date?

    /// Provider-specific resumable session identifier (e.g., Claude CLI session_id)
    /// Used to resume conversations with --resume instead of replaying history
    package var providerSessionID: String?

    /// Provider-neutral cleanup metadata. This is distinct from resumability:
    /// a session ID may route cleanup, but does not imply remote deletion support.
    package var providerCleanupHandle: ProviderConversationCleanupHandle?
    package var subscriptionAccountBinding: AgentSessionSubscriptionBinding
    package var autoEditEnabled: Bool
    /// Whether this observer session may reserve one system-origin follow-up turn when sessions it
    /// oversees change status.
    ///
    /// Session configuration rather than link or global state: it is scoped to this observer, saved
    /// with it, and inert while the session oversees nothing. Nothing else about oversight is
    /// gated on it — status collection and natural-turn delivery are always on for a live, eligible
    /// direct link.
    package var autoWakeOnOversightUpdates: Bool
    /// Granular target selections preserved even while the master setting is on.
    package var agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID>
    package var routineWakeIntervalEnabled: Bool
    package var routineWakeIntervalSeconds: Int
    package var periodicIdleWakeEnabled: Bool
    /// Full-payload proof of an explicit opt-in to wake without an oversight relationship.
    package var periodicIdleWakeAllowsStandalone: Bool?
    package var periodicIdleWakeIntervalSeconds: Int

    /// Persisted per-turn token usage for non-Codex providers.
    /// Used to rebuild context usage after reopen/resume when tool payloads are pruned.
    package var providerTokenUsageByTurn: [AgentTokenUsagePersist]

    /// Bounded, local-only Jev decision and provider-application evidence keyed by transcript turn ID.
    package var automationTurnAudit: [AgentAutomationTurnAudit]

    /// Codex native session identifiers (v2 thread and rollout path)
    package var codexConversationID: String?
    package var codexRolloutPath: String?
    /// How the Codex conversation's base instructions were chosen; nil when unknown.
    package var codexInstructionMode: CodexThreadInstructionMode?

    /// Codex native session metadata
    package var codexModel: String?
    package var codexReasoningEffort: String?
    package var codexContextWindowSelection: String?
    package var codexWindowResumeThreadID: String?
    package var codexContextWindow: Int?
    package var codexLastTotalTokens: Int?
    package var codexTotalTotalTokens: Int?
    package var codexMcpSessionKey: String?
    /// The model's own context capacity, before any Claude auto-compact cap. `codexContextWindow`
    /// keeps the effective window; this is the validation ceiling for the provider and model it names.
    package var contextWindowCapacity: AgentContextWindowCapacity?
    package var claudeWakeCompactionSpentConversation: String?

    /// Parent session ID for thread nesting (child sessions spawned from another session)
    package var parentSessionID: UUID?

    /// Immutable creation provenance for an overseer-created top-level lane.
    package var createdByOverseerSessionID: UUID?
    package var ownedSubagentOf: UUID?

    /// Mutable organizational tree placement (delegation-scope `.tree` membership, re-parenting).
    ///
    /// Distinct from spawn provenance, which stays write-once: `nil` means "follow spawn provenance"
    /// (`parentSessionID`, then `createdByOverseerSessionID`). Only scope administration writes it.
    package var organizationalParentID: UUID?

    /// The delegation scope this session was created under, when one was live at creation.
    package var delegationScopeID: UUID?

    /// Whether this session was originally created by an MCP client (vs the user in the UI).
    /// Used to scope cleanup operations to MCP-originated sessions only.
    package var isMCPOriginated: Bool

    /// Persisted per-session logical-root to worktree bindings.
    /// Runtime cwd/path projection is resolved by downstream worktree-system layers.
    package var worktreeBindings: [AgentSessionWorktreeBinding]

    /// Persisted resumable worktree-merge operations for this Agent session.
    /// Patch contents live in merge preview artifacts, not in the session JSON.
    package var worktreeMergeOperations: [AgentSessionWorktreeMergeOperation]

    /// Pending handoff payload (injected into the provider-facing text on the destination tab's
    /// first user send, then cleared). Persisted so it survives close/reopen.
    package var pendingHandoffProviderSwitchDelivery: AgentProviderSwitchDelivery?
    package var pendingHandoffPayload: String?
    package var pendingHandoffAwaitsLocalClaudeOverflowInput: Bool?
    package var pendingHandoffCreatedAt: Date?
    package var pendingHandoffSourceItemID: UUID?
    package var pendingHandoffDefersProviderLockUntilSend: Bool
    /// A non-nil marker blocks every provider send until the user closes this incomplete fork.
    /// Kept in the session payload so saving, reopening, and restarting cannot silently choose the
    /// primary checkout when inherited worktree preparation did not complete.
    package var pendingHandoffExecutionLocationFailure: String?

    package static let incompleteHandoffExecutionLocationMessage =
        "This fork did not finish preparing its worktree. Close this partial chat and create a new fork from the source after its worktree is ready."

    /// Optional recovery data. A decoded attempt is never authority to resume provider work.
    package var selfCompactState: AgentSelfCompactState?
    /// Runtime-only: the decoded record was invalid and its original file needs preservation.
    package var selfCompactPersistenceWarning = false
    /// Runtime-only: decode-time reconciliation should be persisted after the source is safe to rewrite.
    package var selfCompactNeedsRecoveryRewrite = false

    package init(
        id: UUID = UUID(),
        serializationVersion: Int = AgentSession.currentSerializationVersion,
        workspaceID: UUID? = nil,
        composeTabID: UUID? = nil,
        name: String = "Agent Session",
        savedAt: Date = Date(),
        fileURL: URL? = nil,
        items: [AgentChatItemPersist] = [],
        transcript: AgentTranscript? = nil,
        itemCount: Int? = nil,
        transcriptProjectionCounts: AgentTranscriptProjectionCounts? = nil,
        lastUserMessageAt: Date? = nil,
        agentKind: String? = nil,
        agentModel: String? = nil,
        agentReasoningEffort: String? = nil,
        acpModelParameterSelections: [ACPModelParameterSelection] = [],
        lastRunState: String? = nil,
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil,
        providerSessionID: String? = nil,
        providerCleanupHandle: ProviderConversationCleanupHandle? = nil,
        subscriptionAccountBinding: AgentSessionSubscriptionBinding = .legacy,
        autoEditEnabled: Bool = true,
        autoWakeOnOversightUpdates: Bool = false,
        agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = [],
        routineWakeIntervalEnabled: Bool = false,
        routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeAllowsStandalone: Bool? = nil,
        periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
        providerTokenUsageByTurn: [AgentTokenUsagePersist] = [],
        automationTurnAudit: [AgentAutomationTurnAudit] = [],
        codexConversationID: String? = nil,
        codexRolloutPath: String? = nil,
        codexInstructionMode: CodexThreadInstructionMode? = nil,
        codexModel: String? = nil,
        codexReasoningEffort: String? = nil,
        codexContextWindowSelection: String? = nil,
        codexWindowResumeThreadID: String? = nil,
        codexContextWindow: Int? = nil,
        codexLastTotalTokens: Int? = nil,
        codexTotalTotalTokens: Int? = nil,
        codexMcpSessionKey: String? = nil,
        contextWindowCapacity: AgentContextWindowCapacity? = nil,
        claudeWakeCompactionSpentConversation: String? = nil,
        parentSessionID: UUID? = nil,
        createdByOverseerSessionID: UUID? = nil,
        ownedSubagentOf: UUID? = nil,
        organizationalParentID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        pendingHandoffProviderSwitchDelivery: AgentProviderSwitchDelivery? = nil,
        pendingHandoffPayload: String? = nil,
        pendingHandoffAwaitsLocalClaudeOverflowInput: Bool? = nil,
        pendingHandoffCreatedAt: Date? = nil,
        pendingHandoffSourceItemID: UUID? = nil,
        pendingHandoffDefersProviderLockUntilSend: Bool = false,
        pendingHandoffExecutionLocationFailure: String? = nil,
        selfCompactState: AgentSelfCompactState? = nil,
        isMCPOriginated: Bool = false,
        worktreeBindings: [AgentSessionWorktreeBinding] = [],
        worktreeMergeOperations: [AgentSessionWorktreeMergeOperation] = []
    ) {
        self.id = id
        self.serializationVersion = serializationVersion
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.name = name
        self.savedAt = savedAt
        self.fileURL = fileURL
        self.items = items
        self.transcript = transcript
        self.itemCount = itemCount
        self.transcriptProjectionCounts = transcriptProjectionCounts
        self.lastUserMessageAt = lastUserMessageAt
        self.agentKind = agentKind
        self.agentModel = agentModel
        self.agentReasoningEffort = agentReasoningEffort
        self.acpModelParameterSelections = ACPModelParameterSelection.normalized(acpModelParameterSelections)
        self.lastRunState = lastRunState
        self.originWorkflowID = originWorkflowID
        self.originWorkflowDisplayName = originWorkflowDisplayName
        self.lastRunStartedAt = lastRunStartedAt
        self.providerSessionID = providerSessionID
        self.providerCleanupHandle = providerCleanupHandle
        self.subscriptionAccountBinding = subscriptionAccountBinding
        self.autoEditEnabled = autoEditEnabled
        self.autoWakeOnOversightUpdates = autoWakeOnOversightUpdates
        self.agentSessionLinkAutoWakeTargetSessionIDs = agentSessionLinkAutoWakeTargetSessionIDs
        self.routineWakeIntervalEnabled = routineWakeIntervalEnabled
        self.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(routineWakeIntervalSeconds)
        self.periodicIdleWakeEnabled = periodicIdleWakeEnabled
        self.periodicIdleWakeAllowsStandalone = periodicIdleWakeAllowsStandalone
        self.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(periodicIdleWakeIntervalSeconds)
        self.providerTokenUsageByTurn = providerTokenUsageByTurn
        self.automationTurnAudit = AgentAutomationTurnAudit.retain(automationTurnAudit)
        self.codexConversationID = codexConversationID
        self.codexRolloutPath = codexRolloutPath
        self.codexInstructionMode = codexInstructionMode
        self.codexModel = codexModel
        self.codexReasoningEffort = codexReasoningEffort
        self.codexContextWindowSelection = codexContextWindowSelection
        self.codexWindowResumeThreadID = codexWindowResumeThreadID
        self.codexContextWindow = codexContextWindow
        self.codexLastTotalTokens = codexLastTotalTokens
        self.codexTotalTotalTokens = codexTotalTotalTokens
        self.codexMcpSessionKey = codexMcpSessionKey
        self.contextWindowCapacity = contextWindowCapacity
        self.claudeWakeCompactionSpentConversation = claudeWakeCompactionSpentConversation
        self.parentSessionID = parentSessionID
        self.createdByOverseerSessionID = createdByOverseerSessionID
        self.ownedSubagentOf = ownedSubagentOf
        self.organizationalParentID = organizationalParentID
        self.delegationScopeID = delegationScopeID
        self.pendingHandoffProviderSwitchDelivery = pendingHandoffProviderSwitchDelivery
        self.pendingHandoffPayload = pendingHandoffPayload
        self.pendingHandoffAwaitsLocalClaudeOverflowInput = pendingHandoffAwaitsLocalClaudeOverflowInput
        self.pendingHandoffCreatedAt = pendingHandoffCreatedAt
        self.pendingHandoffSourceItemID = pendingHandoffSourceItemID
        self.pendingHandoffDefersProviderLockUntilSend = pendingHandoffDefersProviderLockUntilSend
        self.pendingHandoffExecutionLocationFailure = pendingHandoffExecutionLocationFailure
        self.selfCompactState = selfCompactState
        self.isMCPOriginated = isMCPOriginated
        self.worktreeBindings = worktreeBindings
        self.worktreeMergeOperations = worktreeMergeOperations
    }

    package enum CodingKeys: String, CodingKey {
        case id
        case serializationVersion
        case workspaceID
        case composeTabID
        case name
        case savedAt
        case fileURL
        case items
        case transcript
        case itemCount
        case transcriptProjectionCounts
        case lastUserMessageAt
        case agentKind
        case agentModel
        case agentReasoningEffort
        case acpModelParameterSelections
        case lastRunState
        case originWorkflowID
        case originWorkflowDisplayName
        case pendingComposerQueueRecovery
        case lastRunStartedAt
        case providerSessionID
        case providerCleanupHandle
        case subscriptionAccountBinding
        case autoEditEnabled
        case autoWakeOnOversightUpdates
        case agentSessionLinkAutoWakeTargetSessionIDs
        case routineWakeIntervalEnabled
        case routineWakeIntervalSeconds
        case periodicIdleWakeEnabled
        case periodicIdleWakeAllowsStandalone
        case periodicIdleWakeIntervalSeconds
        case providerTokenUsageByTurn
        case automationTurnAudit
        case codexConversationID
        case codexRolloutPath
        case codexInstructionMode
        case codexModel
        case codexReasoningEffort
        case codexContextWindowSelection
        case codexWindowResumeThreadID
        case codexContextWindow
        case codexLastTotalTokens
        case codexTotalTotalTokens
        case codexMcpSessionKey
        case contextWindowCapacity
        case claudeWakeCompactionSpentConversation
        case parentSessionID
        case createdByOverseerSessionID
        case ownedSubagentOf
        case organizationalParentID
        case delegationScopeID
        case pendingHandoffProviderSwitchDelivery
        case pendingHandoffPayload
        case pendingHandoffAwaitsLocalClaudeOverflowInput
        case pendingHandoffCreatedAt
        case pendingHandoffSourceItemID
        case pendingHandoffDefersProviderLockUntilSend
        case pendingHandoffExecutionLocationFailure
        case selfCompactState
        case isMCPOriginated
        case worktreeBindings
        case worktreeMergeOperations
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        serializationVersion = try container.decodeIfPresent(Int.self, forKey: .serializationVersion)
            ?? Self.legacyUnversionedSerializationVersion
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID)
        composeTabID = try container.decodeIfPresent(UUID.self, forKey: .composeTabID)
        name = try container.decode(String.self, forKey: .name)
        savedAt = try container.decode(Date.self, forKey: .savedAt)
        fileURL = try container.decodeIfPresent(URL.self, forKey: .fileURL)
        items = try container.decodeIfPresent([AgentChatItemPersist].self, forKey: .items) ?? []
        transcript = try container.decodeIfPresent(AgentTranscript.self, forKey: .transcript)
        itemCount = try container.decodeIfPresent(Int.self, forKey: .itemCount)
        transcriptProjectionCounts = try container.decodeIfPresent(AgentTranscriptProjectionCounts.self, forKey: .transcriptProjectionCounts)
        lastUserMessageAt = try container.decodeIfPresent(Date.self, forKey: .lastUserMessageAt)
        agentKind = try container.decodeIfPresent(String.self, forKey: .agentKind)
        agentModel = try container.decodeIfPresent(String.self, forKey: .agentModel)
        agentReasoningEffort = try container.decodeIfPresent(String.self, forKey: .agentReasoningEffort)
        acpModelParameterSelections = try ACPModelParameterSelection.normalized(
            container.decodeIfPresent([ACPModelParameterSelection].self, forKey: .acpModelParameterSelections) ?? []
        )
        lastRunState = try container.decodeIfPresent(String.self, forKey: .lastRunState)
        originWorkflowID = try container.decodeIfPresent(String.self, forKey: .originWorkflowID)
        pendingComposerQueueRecovery = try container.decodeIfPresent([AgentQueuedDraft].self, forKey: .pendingComposerQueueRecovery)
        originWorkflowDisplayName = try container.decodeIfPresent(String.self, forKey: .originWorkflowDisplayName)
        lastRunStartedAt = try container.decodeIfPresent(Date.self, forKey: .lastRunStartedAt)
        providerSessionID = try container.decodeIfPresent(String.self, forKey: .providerSessionID)
        providerCleanupHandle = try container.decodeIfPresent(ProviderConversationCleanupHandle.self, forKey: .providerCleanupHandle)
        subscriptionAccountBinding = try container.decode(AgentSessionSubscriptionBinding.self, forKey: .subscriptionAccountBinding)
        autoEditEnabled = try container.decode(Bool.self, forKey: .autoEditEnabled)
        // Additive and `decodeIfPresent`: every session written before version 8 decodes as off.
        // Fresh live sessions now start on, but restore deliberately preserves this legacy value.
        let wakePreferences = try AgentSessionWakePreferences(from: decoder)
        autoWakeOnOversightUpdates = wakePreferences.autoWakeOnOversightUpdates
        agentSessionLinkAutoWakeTargetSessionIDs = wakePreferences.agentSessionLinkAutoWakeTargetSessionIDs
        routineWakeIntervalEnabled = wakePreferences.routineWakeIntervalEnabled
        routineWakeIntervalSeconds = wakePreferences.routineWakeIntervalSeconds
        periodicIdleWakeEnabled = wakePreferences.periodicIdleWakeEnabled
        periodicIdleWakeAllowsStandalone = try? container.decode(Bool.self, forKey: .periodicIdleWakeAllowsStandalone)
        periodicIdleWakeIntervalSeconds = wakePreferences.periodicIdleWakeIntervalSeconds
        providerTokenUsageByTurn = try container.decodeIfPresent([AgentTokenUsagePersist].self, forKey: .providerTokenUsageByTurn) ?? []
        automationTurnAudit = try AgentAutomationTurnAudit.retain(
            container.decodeIfPresent([AgentAutomationTurnAudit].self, forKey: .automationTurnAudit) ?? []
        )
        codexConversationID = try container.decodeIfPresent(String.self, forKey: .codexConversationID)
        codexRolloutPath = try container.decodeIfPresent(String.self, forKey: .codexRolloutPath)
        // Lenient: an unrecognized mode is treated as unknown rather than failing the session.
        let rawInstructionMode: String? = try? container.decodeIfPresent(String.self, forKey: .codexInstructionMode)
        codexInstructionMode = rawInstructionMode.flatMap(CodexThreadInstructionMode.init(rawValue:))
        codexModel = try container.decodeIfPresent(String.self, forKey: .codexModel)
        codexReasoningEffort = try container.decodeIfPresent(String.self, forKey: .codexReasoningEffort)
        codexWindowResumeThreadID = try? container.decodeIfPresent(String.self, forKey: .codexWindowResumeThreadID)
        codexContextWindowSelection = try? container.decodeIfPresent(String.self, forKey: .codexContextWindowSelection)
        codexContextWindow = try container.decodeIfPresent(Int.self, forKey: .codexContextWindow)
        codexLastTotalTokens = try container.decodeIfPresent(Int.self, forKey: .codexLastTotalTokens)
        codexTotalTotalTokens = try container.decodeIfPresent(Int.self, forKey: .codexTotalTotalTokens)
        codexMcpSessionKey = try container.decodeIfPresent(String.self, forKey: .codexMcpSessionKey)
        contextWindowCapacity = try? container.decodeIfPresent(AgentContextWindowCapacity.self, forKey: .contextWindowCapacity)
        claudeWakeCompactionSpentConversation = try? container.decodeIfPresent(String.self, forKey: .claudeWakeCompactionSpentConversation)
        parentSessionID = try container.decodeIfPresent(UUID.self, forKey: .parentSessionID)
        createdByOverseerSessionID = try container.decodeIfPresent(UUID.self, forKey: .createdByOverseerSessionID)
        ownedSubagentOf = try container.decodeIfPresent(UUID.self, forKey: .ownedSubagentOf)
        organizationalParentID = try container.decodeIfPresent(UUID.self, forKey: .organizationalParentID)
        delegationScopeID = try container.decodeIfPresent(UUID.self, forKey: .delegationScopeID)
        pendingHandoffProviderSwitchDelivery = try container.decodeIfPresent(AgentProviderSwitchDelivery.self, forKey: .pendingHandoffProviderSwitchDelivery)
        pendingHandoffPayload = try container.decodeIfPresent(String.self, forKey: .pendingHandoffPayload)
        pendingHandoffAwaitsLocalClaudeOverflowInput = try container.decodeIfPresent(Bool.self, forKey: .pendingHandoffAwaitsLocalClaudeOverflowInput)
        pendingHandoffCreatedAt = try container.decodeIfPresent(Date.self, forKey: .pendingHandoffCreatedAt)
        pendingHandoffSourceItemID = try container.decodeIfPresent(UUID.self, forKey: .pendingHandoffSourceItemID)
        pendingHandoffDefersProviderLockUntilSend = try container.decodeIfPresent(Bool.self, forKey: .pendingHandoffDefersProviderLockUntilSend) ?? false
        if container.contains(.pendingHandoffExecutionLocationFailure),
           try !container.decodeNil(forKey: .pendingHandoffExecutionLocationFailure)
        {
            // Unknown/future marker shapes and malformed values are still evidence of incomplete
            // execution preparation. Decode them as blocked, never as an ordinary unbound session.
            let reason = try? container.decode(String.self, forKey: .pendingHandoffExecutionLocationFailure)
            pendingHandoffExecutionLocationFailure = reason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? reason : Self.incompleteHandoffExecutionLocationMessage
        } else {
            pendingHandoffExecutionLocationFailure = nil
        }
        if container.contains(.selfCompactState), try !(container.decodeNil(forKey: .selfCompactState)) {
            do {
                var restored = try container.decode(AgentSelfCompactState.self, forKey: .selfCompactState)
                // Every decode, including an in-process reload, reconciles: a decoded attempt has no
                // live worker, so it becomes explicit recovery rather than resumable work.
                selfCompactNeedsRecoveryRewrite = restored.reconcileDecodedRecord()
                selfCompactState = restored
            } catch {
                // An optional maintenance record must not make the whole session unreadable.
                selfCompactPersistenceWarning = true
                selfCompactNeedsRecoveryRewrite = true
                selfCompactState = AgentSelfCompactState(latest: .malformedRecovery())
            }
        } else {
            selfCompactState = nil
        }
        isMCPOriginated = try container.decodeIfPresent(Bool.self, forKey: .isMCPOriginated) ?? false
        worktreeBindings = try container.decodeIfPresent([AgentSessionWorktreeBinding].self, forKey: .worktreeBindings) ?? []
        worktreeMergeOperations = try container.decodeIfPresent([AgentSessionWorktreeMergeOperation].self, forKey: .worktreeMergeOperations) ?? []
    }

    package static func validatedName(_ raw: String) -> String {
        AgentSessionName.validated(raw)
    }
}

// MARK: - AgentSession Extensions

package extension AgentSession {
    /// Canonical item count for UI and sorting when `items` may be unloaded.
    var effectiveItemCount: Int {
        effectiveCanonicalItemCount
    }

    var effectiveCanonicalItemCount: Int {
        if let transcriptProjectionCounts {
            return transcriptProjectionCounts.canonicalVisibleRowCount
        }
        if let itemCount {
            return itemCount
        }
        if let transcript {
            return AgentTranscriptProjectionBuilder.projectionCounts(for: transcript).canonicalVisibleRowCount
        }
        return items.count
    }

    var effectiveDefaultPresentedItemCount: Int {
        if let transcriptProjectionCounts {
            return transcriptProjectionCounts.defaultPresentedRowCount
        }
        if let transcript {
            return AgentTranscriptProjectionBuilder.projectionCounts(for: transcript).defaultPresentedRowCount
        }
        if let itemCount {
            return itemCount
        }
        return items.count
    }

    func visibleItemCount(showCompressedHistory: Bool) -> Int {
        showCompressedHistory ? effectiveCanonicalItemCount : effectiveDefaultPresentedItemCount
    }

    var resolvedProviderCleanupHandle: ProviderConversationCleanupHandle? {
        guard !subscriptionAccountBinding.blocksProviderOperations else { return nil }
        return ProviderConversationCleanupHandle.resolved(
            provider: agentKind ?? AgentProviderKind.claudeCode.rawValue,
            explicit: providerCleanupHandle,
            providerSessionID: providerSessionID,
            codexConversationID: codexConversationID,
            codexRolloutPath: codexRolloutPath
        )
    }

    var hasItems: Bool {
        effectiveItemCount > 0
    }

    /// Returns true if this session is a lightweight stub (items unloaded)
    var isListStub: Bool {
        items.isEmpty && transcript == nil && itemCount != nil
    }

    /// Returns a lightweight copy suitable for session lists (drops heavy payloads)
    func listStub() -> AgentSession {
        var copy = self
        copy.itemCount = effectiveCanonicalItemCount
        copy.items = []
        copy.transcript = nil
        return copy
    }

    /// Converts the session into renderable chat rows, including compacted transcript summaries.
    func toLiveItems() -> [AgentChatItem] {
        if let transcript {
            let projection = AgentTranscriptProjectionBuilder.build(from: transcript)
            return (projection.archivedRows + projection.workingRows).sorted { lhs, rhs in
                if lhs.sequenceIndex == rhs.sequenceIndex {
                    return lhs.timestamp < rhs.timestamp
                }
                return lhs.sequenceIndex < rhs.sequenceIndex
            }
        }
        return items.map { $0.toItem() }
    }

    /// Returns only the mutable full-detail suffix used by runtime/live refresh logic.
    func workingSourceItems() -> [AgentChatItem] {
        if let transcript {
            return AgentTranscriptIO.workingSourceItems(from: transcript)
        }
        return items.map { $0.toItem() }
    }

    /// Creates a new session with updated items from live chat items
    func withItems(_ liveItems: [AgentChatItem]) -> AgentSession {
        var copy = self
        copy.items = liveItems.map { AgentChatItemPersist(from: $0) }
        let transcript = AgentTranscriptIO.buildTranscript(
            from: liveItems,
            nextSequenceIndex: (liveItems.map(\.sequenceIndex).max() ?? -1) + 1,
            policy: .canonical
        )
        copy.transcript = transcript
        let projectionCounts = AgentTranscriptProjectionBuilder.projectionCounts(for: transcript)
        copy.itemCount = projectionCounts.canonicalVisibleRowCount
        copy.transcriptProjectionCounts = projectionCounts
        copy.lastUserMessageAt = AgentTranscriptIO.lastUserInteractionDate(in: transcript)
        copy.savedAt = Date()
        return copy
    }
}

// MARK: - Conversation History Builder

package extension AgentSession {
    /// Builds a conversation history string suitable for sending to an agent on session resume.
    /// This allows the agent to continue where it left off.
    func buildConversationHistory() -> String {
        if let transcript {
            return AgentTranscriptIO.buildConversationHistory(from: transcript)
        }
        return AgentTranscriptIO.buildConversationHistory(
            from: AgentTranscriptIO.buildTranscript(
                from: items.map { $0.toItem() },
                nextSequenceIndex: (items.map(\.sequenceIndex).max() ?? -1) + 1,
                policy: .canonical,
                compact: false
            )
        )
    }
}

/// Shared additive wake-preference decoding for durable payloads and metadata indexes.
/// Missing legacy fields remain off even though fresh live sessions may default on.
package struct AgentSessionWakePreferences: Decodable {
    package let autoWakeOnOversightUpdates: Bool
    package let agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID>
    package let routineWakeIntervalEnabled: Bool
    package let routineWakeIntervalSeconds: Int
    package let periodicIdleWakeEnabled: Bool
    package let periodicIdleWakeIntervalSeconds: Int

    private enum CodingKeys: String, CodingKey {
        case autoWakeOnOversightUpdates
        case agentSessionLinkAutoWakeTargetSessionIDs
        case routineWakeIntervalEnabled
        case routineWakeIntervalSeconds
        case periodicIdleWakeEnabled
        case periodicIdleWakeIntervalSeconds
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoWakeOnOversightUpdates = try container.decodeIfPresent(
            Bool.self,
            forKey: .autoWakeOnOversightUpdates
        ) ?? false
        agentSessionLinkAutoWakeTargetSessionIDs = try container.decodeIfPresent(
            Set<UUID>.self,
            forKey: .agentSessionLinkAutoWakeTargetSessionIDs
        ) ?? []
        routineWakeIntervalEnabled = try container.decodeIfPresent(Bool.self, forKey: .routineWakeIntervalEnabled) ?? false
        routineWakeIntervalSeconds = try AgentSessionLinkRoutineWakeInterval.normalized(
            container.decodeIfPresent(Int.self, forKey: .routineWakeIntervalSeconds)
                ?? AgentSessionLinkRoutineWakeInterval.defaultSeconds
        )
        periodicIdleWakeEnabled = try container.decodeIfPresent(Bool.self, forKey: .periodicIdleWakeEnabled) ?? false
        periodicIdleWakeIntervalSeconds = try AgentSessionLinkPeriodicWakeInterval.normalized(
            container.decodeIfPresent(Int.self, forKey: .periodicIdleWakeIntervalSeconds)
                ?? AgentSessionLinkPeriodicWakeInterval.defaultSeconds
        )
    }
}
