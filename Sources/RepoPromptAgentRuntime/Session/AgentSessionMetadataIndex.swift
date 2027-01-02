import Foundation
import RepoPromptAIContracts
import RepoPromptSettingsCore

// MARK: - Agent Session Metadata

/// Lightweight metadata for agent session listing
package struct AgentSessionMeta {
    package let id: UUID
    package let composeTabID: UUID?
    package let name: String
    package let lastModified: Date
    package let itemCount: Int
    package let agentKind: String?
    package let agentModel: String?
    package let lastRunState: String?
    package let acpModelParameterSelections: [ACPModelParameterSelection]
    package let parentSessionID: UUID?
    package let createdByOverseerSessionID: UUID?
    package let isMCPOriginated: Bool
    package let worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary]
    package let activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary]

    package init(
        id: UUID,
        composeTabID: UUID?,
        name: String,
        lastModified: Date,
        itemCount: Int,
        agentKind: String?,
        agentModel: String?,
        lastRunState: String?,
        acpModelParameterSelections: [ACPModelParameterSelection],
        parentSessionID: UUID?,
        createdByOverseerSessionID: UUID?,
        isMCPOriginated: Bool,
        worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary],
        activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary]
    ) {
        self.id = id
        self.composeTabID = composeTabID
        self.name = name
        self.lastModified = lastModified
        self.itemCount = itemCount
        self.agentKind = agentKind
        self.agentModel = agentModel
        self.lastRunState = lastRunState
        self.acpModelParameterSelections = acpModelParameterSelections
        self.parentSessionID = parentSessionID
        self.createdByOverseerSessionID = createdByOverseerSessionID
        self.isMCPOriginated = isMCPOriginated
        self.worktreeBindingSummaries = worktreeBindingSummaries
        self.activeWorktreeMergeSummaries = activeWorktreeMergeSummaries
    }
}

package struct AgentSessionMetadataIndex: Codable, Equatable {
    /// 8 adds canonical transcript-turn counts for history analytics.
    ///
    /// Organizational placement (`organizationalParentID`, `delegationScopeID`) is additive and
    /// `decodeIfPresent` *without* a bump: a version bump makes every not-yet-reopened workspace's
    /// index unreadable to the cross-workspace `history` scan until rebuilt, which would change
    /// external `history` output. A record missing the fields falls back to spawn provenance, and
    /// placement only ever exists after this build writes it.
    package static let currentSchemaVersion = 8

    package var schemaVersion: Int
    package var generatedAt: Date
    package var lastReconciledAt: Date?
    package var entries: [AgentSessionMetadataRecord]
    package var quarantinedFiles: [AgentSessionMetadataQuarantineRecord]

    package init(
        schemaVersion: Int = Self.currentSchemaVersion,
        generatedAt: Date = Date(),
        lastReconciledAt: Date? = nil,
        entries: [AgentSessionMetadataRecord] = [],
        quarantinedFiles: [AgentSessionMetadataQuarantineRecord] = []
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.lastReconciledAt = lastReconciledAt
        self.entries = entries
        self.quarantinedFiles = quarantinedFiles
    }

    package enum CodingKeys: String, CodingKey {
        case schemaVersion
        case generatedAt
        case lastReconciledAt
        case entries
        case quarantinedFiles
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? -1
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        lastReconciledAt = try container.decodeIfPresent(Date.self, forKey: .lastReconciledAt)
        entries = try container.decodeIfPresent([AgentSessionMetadataRecord].self, forKey: .entries) ?? []
        quarantinedFiles = try container.decodeIfPresent([AgentSessionMetadataQuarantineRecord].self, forKey: .quarantinedFiles) ?? []
    }
}

package struct AgentSessionMetadataRecord: Codable, Equatable, Identifiable {
    package var id: UUID
    package var filename: String
    package var workspaceID: UUID?
    package var composeTabID: UUID?
    package var name: String
    package var savedAt: Date
    package var lastUserMessageAt: Date?
    package var itemCount: Int
    package var transcriptProjectionCounts: AgentTranscriptProjectionCounts?
    package var hasUnknownConversationContent: Bool
    package var agentKindRaw: String?
    package var agentModelRaw: String?
    package var agentReasoningEffortRaw: String?
    package var acpModelParameterSelections: [ACPModelParameterSelection]
    package var lastRunStateRaw: String?
    package var originWorkflowID: String?
    package var originWorkflowDisplayName: String?
    package var lastRunStartedAt: Date?
    package var autoEditEnabled: Bool
    /// Deliberately **not** listed in `lacksTranscriptDerivedFields`: this is session configuration,
    /// not a transcript-derived completeness signal, so a record missing it is not stale.
    package var autoWakeOnOversightUpdates: Bool
    package var agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID>
    package var routineWakeIntervalEnabled: Bool
    package var routineWakeIntervalSeconds: Int
    package var periodicIdleWakeEnabled: Bool
    package var periodicIdleWakeIntervalSeconds: Int
    package var parentSessionID: UUID?
    package var createdByOverseerSessionID: UUID?
    package var ownedSubagentOf: UUID?
    /// Mutable organizational placement; `nil` follows spawn provenance. Deliberately **not** listed
    /// in `lacksTranscriptDerivedFields`: it is session configuration, not transcript-derived.
    package var organizationalParentID: UUID?
    package var delegationScopeID: UUID?
    package var isMCPOriginated: Bool
    package var worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary]
    package var activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary]
    package var serializationVersion: Int?
    package var observedFileSize: Int64?
    package var observedFileModificationDate: Date?
    package var lastIndexedAt: Date
    package var firstActivityAt: Date?
    package var lastActivityAt: Date?
    package var keyPaths: Set<String>
    package var coveredTurnDurationSeconds: Int
    package var interActiveIntervalGapSeconds: [Int]
    package var toolCallCount: Int
    package var transcriptTurnCount: Int

    /// Default idle threshold in minutes. Gaps between merged active intervals longer than this are idle.
    package static let defaultIdleThresholdMinutes = 10

    package var activityDate: Date {
        AgentSessionRestoreSupport.sidebarActivityDate(lastUserMessageAt: lastUserMessageAt, savedAt: savedAt)
    }

    /// Active duration at the default idle threshold, derived from the stored primitives.
    package var activeDurationSeconds: Int {
        activeDurationSeconds(thresholdMinutes: Self.defaultIdleThresholdMinutes)
    }

    /// Active duration at a custom idle threshold (minutes). Gaps greater than the threshold are idle;
    /// gaps less than or equal are active and merged in.
    package func activeDurationSeconds(thresholdMinutes: Int) -> Int {
        let thresholdSeconds = thresholdMinutes * 60
        let activeGaps = interActiveIntervalGapSeconds.reduce(0) { $0 + ($1 <= thresholdSeconds ? $1 : 0) }
        return coveredTurnDurationSeconds + activeGaps
    }

    /// True when this record carries no transcript-derived fields, i.e. it was built from a
    /// transcript-less stub during a cheap `rebuildMetadataIndex` pass. The history tool uses this to
    /// decide which records need on-demand enrichment: any populated transcript-derived field implies a real
    /// transcript was already seen (the save/load path), so the record is passed through unchanged.
    ///
    /// Maintenance: any new transcript-derived field must be added to this check, or a stub-built
    /// record carrying it would be misclassified as indexed and silently skip on-demand enrichment.
    package var lacksTranscriptDerivedFields: Bool {
        firstActivityAt == nil
            && lastActivityAt == nil
            && coveredTurnDurationSeconds == 0
            && interActiveIntervalGapSeconds.isEmpty
            && keyPaths.isEmpty
            && toolCallCount == 0
            && transcriptTurnCount == 0
    }

    package init(
        id: UUID,
        filename: String,
        workspaceID: UUID?,
        composeTabID: UUID?,
        name: String,
        savedAt: Date,
        lastUserMessageAt: Date?,
        itemCount: Int,
        transcriptProjectionCounts: AgentTranscriptProjectionCounts?,
        hasUnknownConversationContent: Bool,
        agentKindRaw: String?,
        agentModelRaw: String?,
        agentReasoningEffortRaw: String?,
        acpModelParameterSelections: [ACPModelParameterSelection] = [],
        lastRunStateRaw: String?,
        autoEditEnabled: Bool,
        autoWakeOnOversightUpdates: Bool = false,
        agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = [],
        routineWakeIntervalEnabled: Bool = false,
        routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
        parentSessionID: UUID?,
        createdByOverseerSessionID: UUID? = nil,
        ownedSubagentOf: UUID? = nil,
        organizationalParentID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        isMCPOriginated: Bool,
        worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = [],
        activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] = [],
        serializationVersion: Int?,
        observedFileSize: Int64?,
        observedFileModificationDate: Date?,
        lastIndexedAt: Date,
        firstActivityAt: Date? = nil,
        lastActivityAt: Date? = nil,
        keyPaths: Set<String> = [],
        coveredTurnDurationSeconds: Int = 0,
        interActiveIntervalGapSeconds: [Int] = [],
        toolCallCount: Int = 0,
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil,
        transcriptTurnCount: Int = 0
    ) {
        self.id = id
        self.filename = filename
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.name = name
        self.savedAt = savedAt
        self.lastUserMessageAt = lastUserMessageAt
        self.itemCount = itemCount
        self.transcriptProjectionCounts = transcriptProjectionCounts
        self.hasUnknownConversationContent = hasUnknownConversationContent
        self.agentKindRaw = agentKindRaw
        self.agentModelRaw = agentModelRaw
        self.agentReasoningEffortRaw = agentReasoningEffortRaw
        self.acpModelParameterSelections = ACPModelParameterSelection.normalized(acpModelParameterSelections)
        self.lastRunStateRaw = lastRunStateRaw
        self.originWorkflowID = originWorkflowID
        self.originWorkflowDisplayName = originWorkflowDisplayName
        self.lastRunStartedAt = lastRunStartedAt
        self.autoEditEnabled = autoEditEnabled
        self.autoWakeOnOversightUpdates = autoWakeOnOversightUpdates
        self.agentSessionLinkAutoWakeTargetSessionIDs = agentSessionLinkAutoWakeTargetSessionIDs
        self.routineWakeIntervalEnabled = routineWakeIntervalEnabled
        self.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(routineWakeIntervalSeconds)
        self.periodicIdleWakeEnabled = periodicIdleWakeEnabled
        self.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(periodicIdleWakeIntervalSeconds)
        self.parentSessionID = parentSessionID
        self.createdByOverseerSessionID = createdByOverseerSessionID
        self.ownedSubagentOf = ownedSubagentOf
        self.organizationalParentID = organizationalParentID
        self.delegationScopeID = delegationScopeID
        self.isMCPOriginated = isMCPOriginated
        self.worktreeBindingSummaries = worktreeBindingSummaries
        self.activeWorktreeMergeSummaries = activeWorktreeMergeSummaries
        self.serializationVersion = serializationVersion
        self.observedFileSize = observedFileSize
        self.observedFileModificationDate = observedFileModificationDate
        self.lastIndexedAt = lastIndexedAt
        self.firstActivityAt = firstActivityAt
        self.lastActivityAt = lastActivityAt
        self.keyPaths = keyPaths
        self.coveredTurnDurationSeconds = coveredTurnDurationSeconds
        self.interActiveIntervalGapSeconds = interActiveIntervalGapSeconds
        self.toolCallCount = toolCallCount
        self.transcriptTurnCount = transcriptTurnCount
    }

    package enum CodingKeys: String, CodingKey {
        case id
        case filename
        case workspaceID
        case composeTabID
        case name
        case savedAt
        case lastUserMessageAt
        case itemCount
        case transcriptProjectionCounts
        case hasUnknownConversationContent
        case agentKindRaw
        case agentModelRaw
        case agentReasoningEffortRaw
        case acpModelParameterSelections
        case lastRunStateRaw
        case originWorkflowID
        case originWorkflowDisplayName
        case lastRunStartedAt
        case autoEditEnabled
        case autoWakeOnOversightUpdates
        case agentSessionLinkAutoWakeTargetSessionIDs
        case routineWakeIntervalEnabled
        case routineWakeIntervalSeconds
        case periodicIdleWakeEnabled
        case periodicIdleWakeIntervalSeconds
        case parentSessionID
        case createdByOverseerSessionID
        case ownedSubagentOf
        case organizationalParentID
        case delegationScopeID
        case isMCPOriginated
        case worktreeBindingSummaries
        case activeWorktreeMergeSummaries
        case serializationVersion
        case observedFileSize
        case observedFileModificationDate
        case lastIndexedAt
        case firstActivityAt
        case lastActivityAt
        case keyPaths
        case coveredTurnDurationSeconds
        case interActiveIntervalGapSeconds
        case toolCallCount
        case transcriptTurnCount
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        filename = try container.decode(String.self, forKey: .filename)
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID)
        composeTabID = try container.decodeIfPresent(UUID.self, forKey: .composeTabID)
        name = try container.decode(String.self, forKey: .name)
        savedAt = try container.decode(Date.self, forKey: .savedAt)
        lastUserMessageAt = try container.decodeIfPresent(Date.self, forKey: .lastUserMessageAt)
        itemCount = try container.decode(Int.self, forKey: .itemCount)
        transcriptProjectionCounts = try container.decodeIfPresent(AgentTranscriptProjectionCounts.self, forKey: .transcriptProjectionCounts)
        hasUnknownConversationContent = try container.decodeIfPresent(Bool.self, forKey: .hasUnknownConversationContent) ?? false
        agentKindRaw = try container.decodeIfPresent(String.self, forKey: .agentKindRaw)
        agentModelRaw = try container.decodeIfPresent(String.self, forKey: .agentModelRaw)
        agentReasoningEffortRaw = try container.decodeIfPresent(String.self, forKey: .agentReasoningEffortRaw)
        acpModelParameterSelections = try ACPModelParameterSelection.normalized(
            container.decodeIfPresent(
                [ACPModelParameterSelection].self,
                forKey: .acpModelParameterSelections
            ) ?? []
        )
        lastRunStateRaw = try container.decodeIfPresent(String.self, forKey: .lastRunStateRaw)
        originWorkflowID = try container.decodeIfPresent(String.self, forKey: .originWorkflowID)
        originWorkflowDisplayName = try container.decodeIfPresent(String.self, forKey: .originWorkflowDisplayName)
        lastRunStartedAt = try container.decodeIfPresent(Date.self, forKey: .lastRunStartedAt)
        autoEditEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoEditEnabled) ?? true
        let wakePreferences = try AgentSessionWakePreferences(from: decoder)
        autoWakeOnOversightUpdates = wakePreferences.autoWakeOnOversightUpdates
        agentSessionLinkAutoWakeTargetSessionIDs = wakePreferences.agentSessionLinkAutoWakeTargetSessionIDs
        routineWakeIntervalEnabled = wakePreferences.routineWakeIntervalEnabled
        routineWakeIntervalSeconds = wakePreferences.routineWakeIntervalSeconds
        periodicIdleWakeEnabled = wakePreferences.periodicIdleWakeEnabled
        periodicIdleWakeIntervalSeconds = wakePreferences.periodicIdleWakeIntervalSeconds
        parentSessionID = try container.decodeIfPresent(UUID.self, forKey: .parentSessionID)
        createdByOverseerSessionID = try container.decodeIfPresent(UUID.self, forKey: .createdByOverseerSessionID)
        ownedSubagentOf = try container.decodeIfPresent(UUID.self, forKey: .ownedSubagentOf)
        organizationalParentID = try container.decodeIfPresent(UUID.self, forKey: .organizationalParentID)
        delegationScopeID = try container.decodeIfPresent(UUID.self, forKey: .delegationScopeID)
        isMCPOriginated = try container.decodeIfPresent(Bool.self, forKey: .isMCPOriginated) ?? false
        worktreeBindingSummaries = try container.decodeIfPresent([AgentSessionWorktreeBindingSummary].self, forKey: .worktreeBindingSummaries) ?? []
        activeWorktreeMergeSummaries = try container.decodeIfPresent([AgentSessionWorktreeMergeSummary].self, forKey: .activeWorktreeMergeSummaries) ?? []
        serializationVersion = try container.decodeIfPresent(Int.self, forKey: .serializationVersion)
        observedFileSize = try container.decodeIfPresent(Int64.self, forKey: .observedFileSize)
        observedFileModificationDate = try container.decodeIfPresent(Date.self, forKey: .observedFileModificationDate)
        lastIndexedAt = try container.decodeIfPresent(Date.self, forKey: .lastIndexedAt) ?? savedAt
        firstActivityAt = try container.decodeIfPresent(Date.self, forKey: .firstActivityAt)
        lastActivityAt = try container.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        keyPaths = try container.decodeIfPresent(Set<String>.self, forKey: .keyPaths) ?? []
        coveredTurnDurationSeconds = try container.decodeIfPresent(Int.self, forKey: .coveredTurnDurationSeconds) ?? 0
        interActiveIntervalGapSeconds = try container.decodeIfPresent([Int].self, forKey: .interActiveIntervalGapSeconds) ?? []
        toolCallCount = try container.decodeIfPresent(Int.self, forKey: .toolCallCount) ?? 0
        transcriptTurnCount = try container.decodeIfPresent(Int.self, forKey: .transcriptTurnCount) ?? 0
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(filename, forKey: .filename)
        try container.encodeIfPresent(workspaceID, forKey: .workspaceID)
        try container.encodeIfPresent(composeTabID, forKey: .composeTabID)
        try container.encode(name, forKey: .name)
        try container.encode(savedAt, forKey: .savedAt)
        try container.encodeIfPresent(lastUserMessageAt, forKey: .lastUserMessageAt)
        try container.encode(itemCount, forKey: .itemCount)
        try container.encodeIfPresent(transcriptProjectionCounts, forKey: .transcriptProjectionCounts)
        if hasUnknownConversationContent {
            try container.encode(true, forKey: .hasUnknownConversationContent)
        }
        try container.encodeIfPresent(agentKindRaw, forKey: .agentKindRaw)
        try container.encodeIfPresent(agentModelRaw, forKey: .agentModelRaw)
        try container.encodeIfPresent(agentReasoningEffortRaw, forKey: .agentReasoningEffortRaw)
        if !acpModelParameterSelections.isEmpty {
            try container.encode(acpModelParameterSelections, forKey: .acpModelParameterSelections)
        }
        try container.encodeIfPresent(lastRunStateRaw, forKey: .lastRunStateRaw)
        try container.encodeIfPresent(originWorkflowID, forKey: .originWorkflowID)
        try container.encodeIfPresent(originWorkflowDisplayName, forKey: .originWorkflowDisplayName)
        try container.encodeIfPresent(lastRunStartedAt, forKey: .lastRunStartedAt)
        if !autoEditEnabled {
            try container.encode(false, forKey: .autoEditEnabled)
        }
        if autoWakeOnOversightUpdates {
            try container.encode(true, forKey: .autoWakeOnOversightUpdates)
        }
        if !agentSessionLinkAutoWakeTargetSessionIDs.isEmpty {
            try container.encode(agentSessionLinkAutoWakeTargetSessionIDs, forKey: .agentSessionLinkAutoWakeTargetSessionIDs)
        }
        if routineWakeIntervalEnabled {
            try container.encode(true, forKey: .routineWakeIntervalEnabled)
        }
        if routineWakeIntervalSeconds != AgentSessionLinkRoutineWakeInterval.defaultSeconds {
            try container.encode(routineWakeIntervalSeconds, forKey: .routineWakeIntervalSeconds)
        }
        if periodicIdleWakeEnabled {
            try container.encode(true, forKey: .periodicIdleWakeEnabled)
        }
        if periodicIdleWakeIntervalSeconds != AgentSessionLinkPeriodicWakeInterval.defaultSeconds {
            try container.encode(periodicIdleWakeIntervalSeconds, forKey: .periodicIdleWakeIntervalSeconds)
        }
        try container.encodeIfPresent(parentSessionID, forKey: .parentSessionID)
        try container.encodeIfPresent(createdByOverseerSessionID, forKey: .createdByOverseerSessionID)
        try container.encodeIfPresent(ownedSubagentOf, forKey: .ownedSubagentOf)
        try container.encodeIfPresent(organizationalParentID, forKey: .organizationalParentID)
        try container.encodeIfPresent(delegationScopeID, forKey: .delegationScopeID)
        if isMCPOriginated {
            try container.encode(true, forKey: .isMCPOriginated)
        }
        if !worktreeBindingSummaries.isEmpty {
            try container.encode(worktreeBindingSummaries, forKey: .worktreeBindingSummaries)
        }
        if !activeWorktreeMergeSummaries.isEmpty {
            try container.encode(activeWorktreeMergeSummaries, forKey: .activeWorktreeMergeSummaries)
        }
        try container.encodeIfPresent(serializationVersion, forKey: .serializationVersion)
        try container.encodeIfPresent(observedFileSize, forKey: .observedFileSize)
        try container.encodeIfPresent(observedFileModificationDate, forKey: .observedFileModificationDate)
        if lastIndexedAt != savedAt {
            try container.encode(lastIndexedAt, forKey: .lastIndexedAt)
        }
        try container.encodeIfPresent(firstActivityAt, forKey: .firstActivityAt)
        try container.encodeIfPresent(lastActivityAt, forKey: .lastActivityAt)
        if !keyPaths.isEmpty {
            try container.encode(keyPaths, forKey: .keyPaths)
        }
        if coveredTurnDurationSeconds != 0 {
            try container.encode(coveredTurnDurationSeconds, forKey: .coveredTurnDurationSeconds)
        }
        if !interActiveIntervalGapSeconds.isEmpty {
            try container.encode(interActiveIntervalGapSeconds, forKey: .interActiveIntervalGapSeconds)
        }
        if toolCallCount != 0 {
            try container.encode(toolCallCount, forKey: .toolCallCount)
        }
        if transcriptTurnCount != 0 {
            try container.encode(transcriptTurnCount, forKey: .transcriptTurnCount)
        }
    }

    package func sidebarEntry(tabID overrideTabID: UUID? = nil, displayName: String? = nil) -> AgentSessionIndexEntry? {
        guard let tabID = overrideTabID ?? composeTabID else { return nil }
        return AgentSessionIndexEntry(
            id: id,
            tabID: tabID,
            name: AgentSessionRestoreSupport.normalizedSessionTitle(displayName ?? name),
            lastUserMessageAt: lastUserMessageAt,
            savedAt: savedAt,
            lastRunStateRaw: lastRunStateRaw,
            itemCount: itemCount,
            agentKindRaw: agentKindRaw,
            agentModelRaw: agentModelRaw,
            agentReasoningEffortRaw: agentReasoningEffortRaw,
            acpModelParameterSelections: acpModelParameterSelections,
            autoEditEnabled: autoEditEnabled,
            autoWakeOnOversightUpdates: autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: periodicIdleWakeIntervalSeconds,
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: createdByOverseerSessionID,
            organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID,
            hasUnknownConversationContent: hasUnknownConversationContent,
            isMCPOriginated: isMCPOriginated,
            worktreeBindingSummaries: worktreeBindingSummaries,
            activeWorktreeMergeSummaries: activeWorktreeMergeSummaries,
            originWorkflowID: originWorkflowID,
            originWorkflowDisplayName: originWorkflowDisplayName,
            lastRunStartedAt: lastRunStartedAt
        )
    }

    package func agentSessionMeta(lastModifiedOverride: Date? = nil) -> AgentSessionMeta {
        AgentSessionMeta(
            id: id,
            composeTabID: composeTabID,
            name: AgentSessionRestoreSupport.normalizedSessionTitle(name),
            lastModified: lastModifiedOverride ?? observedFileModificationDate ?? savedAt,
            itemCount: itemCount,
            agentKind: agentKindRaw,
            agentModel: agentModelRaw,
            lastRunState: lastRunStateRaw,
            acpModelParameterSelections: acpModelParameterSelections,
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: createdByOverseerSessionID,
            isMCPOriginated: isMCPOriginated,
            worktreeBindingSummaries: worktreeBindingSummaries,
            activeWorktreeMergeSummaries: activeWorktreeMergeSummaries
        )
    }

    package func matchesIndexedSessionMetadata(_ other: AgentSessionMetadataRecord) -> Bool {
        id == other.id
            && filename == other.filename
            && workspaceID == other.workspaceID
            && composeTabID == other.composeTabID
            && name == other.name
            && savedAt == other.savedAt
            && lastUserMessageAt == other.lastUserMessageAt
            && itemCount == other.itemCount
            && transcriptProjectionCounts == other.transcriptProjectionCounts
            && hasUnknownConversationContent == other.hasUnknownConversationContent
            && agentKindRaw == other.agentKindRaw
            && agentModelRaw == other.agentModelRaw
            && agentReasoningEffortRaw == other.agentReasoningEffortRaw
            && acpModelParameterSelections == other.acpModelParameterSelections
            && lastRunStateRaw == other.lastRunStateRaw
            && originWorkflowID == other.originWorkflowID
            && originWorkflowDisplayName == other.originWorkflowDisplayName
            && lastRunStartedAt == other.lastRunStartedAt
            && autoEditEnabled == other.autoEditEnabled
            && autoWakeOnOversightUpdates == other.autoWakeOnOversightUpdates
            && agentSessionLinkAutoWakeTargetSessionIDs == other.agentSessionLinkAutoWakeTargetSessionIDs
            && routineWakeIntervalEnabled == other.routineWakeIntervalEnabled
            && routineWakeIntervalSeconds == other.routineWakeIntervalSeconds
            && periodicIdleWakeEnabled == other.periodicIdleWakeEnabled
            && periodicIdleWakeIntervalSeconds == other.periodicIdleWakeIntervalSeconds
            && parentSessionID == other.parentSessionID
            && createdByOverseerSessionID == other.createdByOverseerSessionID
            && ownedSubagentOf == other.ownedSubagentOf
            && organizationalParentID == other.organizationalParentID
            && delegationScopeID == other.delegationScopeID
            && isMCPOriginated == other.isMCPOriginated
            && worktreeBindingSummaries == other.worktreeBindingSummaries
            && activeWorktreeMergeSummaries == other.activeWorktreeMergeSummaries
            && serializationVersion == other.serializationVersion
            && observedFileSize == other.observedFileSize
            && observedFileModificationDate == other.observedFileModificationDate
            && firstActivityAt == other.firstActivityAt
            && lastActivityAt == other.lastActivityAt
            && keyPaths == other.keyPaths
            && coveredTurnDurationSeconds == other.coveredTurnDurationSeconds
            && interActiveIntervalGapSeconds == other.interActiveIntervalGapSeconds
            && toolCallCount == other.toolCallCount
            && transcriptTurnCount == other.transcriptTurnCount
    }

    package static func record(
        from session: AgentSession,
        fileURL: URL,
        observedFileSize: Int64?,
        observedFileModificationDate: Date?,
        lastIndexedAt: Date? = nil
    ) -> AgentSessionMetadataRecord {
        let turns = session.transcript?.turns ?? []
        let aggregatedKeyPaths = Self.computeKeyPaths(from: turns)
        let activityBounds = Self.computeActivityBounds(from: turns)
        let durationPrimitives = Self.computeDurationPrimitives(from: turns)
        let computedToolCallCount = Self.computeToolCallCount(from: turns)

        return AgentSessionMetadataRecord(
            id: session.id,
            filename: fileURL.lastPathComponent,
            workspaceID: session.workspaceID,
            composeTabID: session.composeTabID,
            name: AgentSessionRestoreSupport.normalizedSessionTitle(session.name),
            savedAt: session.savedAt,
            lastUserMessageAt: session.lastUserMessageAt,
            itemCount: session.effectiveItemCount,
            transcriptProjectionCounts: session.transcriptProjectionCounts,
            hasUnknownConversationContent: AgentSessionRestoreSupport.hasUnknownConversationContent(in: session),
            agentKindRaw: session.agentKind,
            agentModelRaw: session.agentModel,
            agentReasoningEffortRaw: session.agentReasoningEffort,
            acpModelParameterSelections: session.acpModelParameterSelections,
            lastRunStateRaw: session.lastRunState,
            autoEditEnabled: session.autoEditEnabled,
            autoWakeOnOversightUpdates: session.autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: session.agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: session.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: session.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: session.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: session.periodicIdleWakeIntervalSeconds,
            parentSessionID: session.parentSessionID,
            createdByOverseerSessionID: session.createdByOverseerSessionID,
            ownedSubagentOf: session.ownedSubagentOf,
            organizationalParentID: session.organizationalParentID,
            delegationScopeID: session.delegationScopeID,
            isMCPOriginated: session.isMCPOriginated,
            worktreeBindingSummaries: session.worktreeBindings.worktreeBindingSummaries,
            activeWorktreeMergeSummaries: session.worktreeMergeOperations.activeWorktreeMergeSummaries,
            serializationVersion: session.serializationVersion,
            observedFileSize: observedFileSize,
            observedFileModificationDate: observedFileModificationDate,
            lastIndexedAt: lastIndexedAt ?? session.savedAt,
            firstActivityAt: activityBounds.first,
            lastActivityAt: activityBounds.last,
            keyPaths: aggregatedKeyPaths,
            coveredTurnDurationSeconds: durationPrimitives.coveredSeconds,
            interActiveIntervalGapSeconds: durationPrimitives.gapSeconds,
            toolCallCount: computedToolCallCount,
            originWorkflowID: session.originWorkflowID,
            originWorkflowDisplayName: session.originWorkflowDisplayName,
            lastRunStartedAt: session.lastRunStartedAt,
            transcriptTurnCount: turns.count
        )
    }

    /// Aggregate file key paths across turns: prefers compacted summary `keyPaths`, falling back to
    /// walking tool executions in response-span activities. Shared by the index factory and the
    /// history tool's on-demand enrichment so key-path extraction has one definition.
    private static func computeKeyPaths(from turns: [AgentTranscriptTurn]) -> Set<String> {
        var collected: Set<String> = []
        for turn in turns {
            if let summaryPaths = turn.summary?.keyPaths, !summaryPaths.isEmpty {
                collected.formUnion(summaryPaths)
                continue
            }
            for span in turn.responseSpans {
                for activity in span.activities {
                    guard let exec = activity.toolExecution else { continue }
                    collected.formUnion(exec.keyPaths)
                }
            }
        }
        return collected
    }

    /// Return a copy with the transcript-derived fields (activity bounds, keyPaths, toolCount,
    /// duration primitives) recomputed from `turns`. The `history` tool calls this to enrich index
    /// records that were rebuilt from lightweight stubs (`firstActivityAt == nil`) on demand, so the
    /// shared `rebuildMetadataIndex` path — which feeds the agent-mode sidebar and workspace restore —
    /// never decodes full session transcripts just to precompute fields only history consumes. Records
    /// already fully indexed (via the save/load path) need not call this.
    package func enrichingTranscriptDerivedFields(from turns: [AgentTranscriptTurn]) -> AgentSessionMetadataRecord {
        var copy = self
        let bounds = Self.computeActivityBounds(from: turns)
        let primitives = Self.computeDurationPrimitives(from: turns)
        copy.firstActivityAt = bounds.first
        copy.lastActivityAt = bounds.last
        copy.keyPaths = Self.computeKeyPaths(from: turns)
        copy.coveredTurnDurationSeconds = primitives.coveredSeconds
        copy.interActiveIntervalGapSeconds = primitives.gapSeconds
        copy.toolCallCount = Self.computeToolCallCount(from: turns)
        copy.transcriptTurnCount = turns.count
        return copy
    }

    package func preservingTranscriptDerivedFields(from existing: AgentSessionMetadataRecord) -> AgentSessionMetadataRecord {
        var copy = self
        copy.firstActivityAt = existing.firstActivityAt
        copy.lastActivityAt = existing.lastActivityAt
        copy.keyPaths = existing.keyPaths
        copy.coveredTurnDurationSeconds = existing.coveredTurnDurationSeconds
        copy.interActiveIntervalGapSeconds = existing.interActiveIntervalGapSeconds
        copy.toolCallCount = existing.toolCallCount
        copy.transcriptTurnCount = existing.transcriptTurnCount
        return copy
    }

    /// Compute first and last activity timestamps from transcript turns.
    private static func computeActivityBounds(from turns: [AgentTranscriptTurn]) -> (first: Date?, last: Date?) {
        var first: Date?
        var last: Date?

        func include(_ date: Date?) {
            guard let date else { return }
            if first.map({ date < $0 }) ?? true {
                first = date
            }
            if last.map({ date > $0 }) ?? true {
                last = date
            }
        }

        for turn in turns {
            include(turn.startedAt)
            include(turn.lastActivityAt)
            include(turn.completedAt)
            for activity in turn.allActivities {
                include(activity.timestamp)
            }
        }

        return (first, last)
    }

    /// Compute tool call count from transcript turns.
    /// Compacted turns retain only `summary.toolCount`; active turns retain tool execution activities.
    private static func computeToolCallCount(from turns: [AgentTranscriptTurn]) -> Int {
        turns.reduce(0) { total, turn in
            if let summaryToolCount = turn.summary?.toolCount, summaryToolCount > 0 {
                return total + summaryToolCount
            }
            return total + turn.responseSpans.reduce(0) { spanTotal, span in
                spanTotal + span.activities.count(where: { $0.toolExecution != nil })
            }
        }
    }

    /// Sorts and merges overlapping/contiguous intervals (sorted by start, then end) so nested
    /// or overlapping turns are never double-counted. Zero-duration (point) intervals are retained.
    /// Shared between persisted duration-primitive computation and per-group history attribution.
    package static func mergedIntervals(_ intervals: [(start: Date, end: Date)]) -> [(start: Date, end: Date)] {
        guard !intervals.isEmpty else { return [] }
        let sorted = intervals.sorted { lhs, rhs in
            lhs.start < rhs.start || (lhs.start == rhs.start && lhs.end < rhs.end)
        }
        var merged: [(start: Date, end: Date)] = [sorted[0]]
        for interval in sorted.dropFirst() {
            let lastIndex = merged.count - 1
            if interval.start > merged[lastIndex].end {
                merged.append(interval)
            } else {
                merged[lastIndex].end = max(merged[lastIndex].end, interval.end)
            }
        }
        return merged
    }

    /// Active duration for an arbitrary interval set: merged covered time plus inter-interval gaps
    /// `<= thresholdMinutes`. Mirrors per-record ``activeDurationSeconds(thresholdMinutes:)`` so
    /// calendar `history.time` attribution agrees with session/workspace grouping.
    package static func activeDurationSeconds(intervals: [(start: Date, end: Date)], thresholdMinutes: Int) -> Int {
        let merged = mergedIntervals(intervals)
        guard !merged.isEmpty else { return 0 }
        let thresholdSeconds = thresholdMinutes * 60
        var covered = 0
        var activeGaps = 0
        for (index, interval) in merged.enumerated() {
            covered += Int(interval.end.timeIntervalSince(interval.start))
            if index > 0 {
                let gap = Int(interval.start.timeIntervalSince(merged[index - 1].end))
                if gap > 0, gap <= thresholdSeconds { activeGaps += gap }
            }
        }
        return max(0, covered + activeGaps)
    }

    /// Convert a turn into observed work intervals. Provider response spans are continuous active
    /// intervals; request, summary, turn-boundary, and individual activity timestamps are points.
    /// This preserves measured provider work without treating a turn that waits hours or days for
    /// an approval/resume as continuously active.
    package static func activityIntervals(from turn: AgentTranscriptTurn) -> [(start: Date, end: Date)] {
        var timestamps: [Date] = [turn.startedAt]
        if let requestTimestamp = turn.request?.timestamp { timestamps.append(requestTimestamp) }
        if let lastUserInteractionAt = turn.summary?.lastUserInteractionAt { timestamps.append(lastUserInteractionAt) }
        if let lastActivityAt = turn.lastActivityAt { timestamps.append(lastActivityAt) }
        if let completedAt = turn.completedAt { timestamps.append(completedAt) }
        var intervals: [(start: Date, end: Date)] = []
        for span in turn.responseSpans {
            timestamps.append(span.startedAt)
            if let lastActivityAt = span.lastActivityAt { timestamps.append(lastActivityAt) }
            if let completedAt = span.completedAt { timestamps.append(completedAt) }
            timestamps.append(contentsOf: span.activities.map(\.timestamp))
            let spanEnd = span.completedAt ?? span.lastActivityAt ?? span.startedAt
            if spanEnd >= span.startedAt {
                intervals.append((start: span.startedAt, end: spanEnd))
            }
        }
        intervals.append(contentsOf: Array(Set(timestamps)).sorted().map { (start: $0, end: $0) })
        return intervals
    }

    package static func computeDurationPrimitives(from turns: [AgentTranscriptTurn]) -> (coveredSeconds: Int, gapSeconds: [Int]) {
        let intervals = turns.flatMap(Self.activityIntervals(from:))
        let merged = mergedIntervals(intervals)
        guard !merged.isEmpty else { return (0, []) }

        var coveredSeconds = 0
        var gapSeconds: [Int] = []
        for (index, interval) in merged.enumerated() {
            coveredSeconds += Int(interval.end.timeIntervalSince(interval.start))
            if index > 0 {
                let gap = Int(interval.start.timeIntervalSince(merged[index - 1].end))
                if gap > 0 { gapSeconds.append(gap) }
            }
        }
        return (max(0, coveredSeconds), gapSeconds)
    }
}

package struct AgentSessionMetadataQuarantineRecord: Codable, Equatable {
    package var filename: String
    package var observedFileSize: Int64?
    package var observedFileModificationDate: Date?
    package var errorDescription: String
    package var lastAttemptedAt: Date

    package init(
        filename: String,
        observedFileSize: Int64? = nil,
        observedFileModificationDate: Date? = nil,
        errorDescription: String,
        lastAttemptedAt: Date
    ) {
        self.filename = filename
        self.observedFileSize = observedFileSize
        self.observedFileModificationDate = observedFileModificationDate
        self.errorDescription = errorDescription
        self.lastAttemptedAt = lastAttemptedAt
    }
}

package extension [AgentSessionMetadataRecord] {
    static func isOrderedBefore(
        _ lhs: AgentSessionMetadataRecord,
        _ rhs: AgentSessionMetadataRecord
    ) -> Bool {
        if lhs.activityDate != rhs.activityDate {
            return lhs.activityDate > rhs.activityDate
        }
        if lhs.savedAt != rhs.savedAt {
            return lhs.savedAt > rhs.savedAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    func isSortedForAgentSessionMetadataIndex() -> Bool {
        guard count > 1 else { return true }
        for index in 1 ..< count where Self.isOrderedBefore(self[index], self[index - 1]) {
            return false
        }
        return true
    }

    func sortedForAgentSessionMetadataIndex() -> [AgentSessionMetadataRecord] {
        guard !isSortedForAgentSessionMetadataIndex() else { return self }
        return sorted(by: Self.isOrderedBefore)
    }
}
