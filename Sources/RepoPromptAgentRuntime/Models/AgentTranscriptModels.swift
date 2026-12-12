import CoreGraphics
import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

public enum AgentTranscriptRetentionTier: String, Codable, Sendable, CaseIterable {
    case full
    case condensed
    case summary
    case archived
}

public enum AgentTranscriptSpanLifecycle: String, Codable, Sendable, Equatable {
    case open
    case completed
    case failed
    case cancelled
}

public enum AgentTranscriptActivityRole: String, Codable, Sendable, Equatable {
    case assistant
    case progress
    case toolExecution
    case note
    case system
    case error
    case thinking
}

public enum AgentTranscriptToolStatus: String, Codable, Sendable, Equatable {
    case pending
    case running
    case success
    case warning
    case failed
    case cancelled
    case unknown
}

public struct AgentTranscriptToolExecution: Codable, Sendable, Equatable {
    public var stableExecutionID: String
    public var toolName: String?
    public var invocationID: UUID?
    public var argsJSON: String?
    public var resultJSON: String?
    public var toolIsError: Bool?
    public var status: AgentTranscriptToolStatus
    public var summaryOnly: Bool
    public var processID: String?
    public var exitCode: Int?
    public var summaryText: String?
    public var keyPaths: [String]

    public init(
        stableExecutionID: String,
        toolName: String?,
        invocationID: UUID?,
        argsJSON: String?,
        resultJSON: String?,
        toolIsError: Bool?,
        status: AgentTranscriptToolStatus,
        summaryOnly: Bool = false,
        processID: String? = nil,
        exitCode: Int? = nil,
        summaryText: String? = nil,
        keyPaths: [String] = []
    ) {
        self.stableExecutionID = stableExecutionID
        self.toolName = toolName
        self.invocationID = invocationID
        self.argsJSON = argsJSON
        self.resultJSON = resultJSON
        self.toolIsError = toolIsError
        self.status = status
        self.summaryOnly = summaryOnly
        self.processID = processID
        self.exitCode = exitCode
        self.summaryText = summaryText
        self.keyPaths = keyPaths
    }
}

public struct AgentTranscriptActivity: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var timestamp: Date
    public var sequenceIndex: Int
    public var role: AgentTranscriptActivityRole
    public var itemKind: AgentChatItemKind
    public var text: String
    public var attachments: [AgentFileAttachment]
    public var taggedFileAttachments: [AgentTaggedFileAttachment]
    public var workflow: AgentWorkflowDefinition?
    public var codexGoalMode: AgentCodexGoalModeMetadata?
    public var isLocalControlPlaneEcho: Bool?
    public var isStreaming: Bool
    public var toolExecution: AgentTranscriptToolExecution?
    public var reasoning: String?
    public var isSubstantiveAssistant: Bool
    public var sealsAssistantBoundary: Bool
    /// Defensive: canonical user rows travel as request anchors, but this carrier reconstructs any
    /// `itemKind` field-by-field, so a user row routed through it must not lose its provenance.
    public var userInputOrigin: AgentUserInputOrigin?
    public var delegationDecisionBatch: AgentDelegationDecisionBatch?
    public var crossSessionAttribution: AgentCrossSessionAttribution?
    public var externalInputMetadata: AgentExternalInputMetadata?
    public var hasNonLocalProvenance: Bool {
        crossSessionAttribution != nil || externalInputMetadata != nil
    }

    /// Local-display lane labels for an accepted `.system` lane-update row.
    ///
    /// Carried for the same reason as `crossSessionAttribution`: this is the carrier every retained
    /// activity is rebuilt from, so a field added to `AgentChatItem` alone would vanish the moment a
    /// turn was reloaded. Every projection that leaves the machine selects `text` explicitly, so
    /// carrying it here does not put it on the wire.
    public var laneUpdateDisplayAttribution: AgentLaneUpdateDisplayAttribution?

    /// Typed recovery record for a `.system` notice row. Same retention rationale as the
    /// fields above: the summary extraction reads it before the activity is trimmed.
    public var recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic?
    public var quietCheckInWakeID: UUID?

    public init(
        id: UUID,
        timestamp: Date,
        sequenceIndex: Int,
        role: AgentTranscriptActivityRole,
        itemKind: AgentChatItemKind,
        text: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        workflow: AgentWorkflowDefinition? = nil,
        codexGoalMode: AgentCodexGoalModeMetadata? = nil,
        isLocalControlPlaneEcho: Bool? = nil,
        isStreaming: Bool = false,
        toolExecution: AgentTranscriptToolExecution? = nil,
        reasoning: String? = nil,
        isSubstantiveAssistant: Bool = false,
        sealsAssistantBoundary: Bool = false,
        userInputOrigin: AgentUserInputOrigin? = nil,
        delegationDecisionBatch: AgentDelegationDecisionBatch? = nil,
        crossSessionAttribution: AgentCrossSessionAttribution? = nil,
        externalInputMetadata: AgentExternalInputMetadata? = nil,
        laneUpdateDisplayAttribution: AgentLaneUpdateDisplayAttribution? = nil,
        recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic? = nil,
        quietCheckInWakeID: UUID? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sequenceIndex = sequenceIndex
        self.role = role
        self.itemKind = itemKind
        self.text = text
        self.attachments = attachments
        self.taggedFileAttachments = taggedFileAttachments
        self.workflow = workflow
        self.codexGoalMode = codexGoalMode
        self.isLocalControlPlaneEcho = isLocalControlPlaneEcho
        self.isStreaming = isStreaming
        self.toolExecution = toolExecution
        self.reasoning = reasoning
        self.isSubstantiveAssistant = isSubstantiveAssistant
        self.sealsAssistantBoundary = sealsAssistantBoundary
        self.userInputOrigin = userInputOrigin
        self.delegationDecisionBatch = delegationDecisionBatch
        self.crossSessionAttribution = crossSessionAttribution
        self.externalInputMetadata = externalInputMetadata
        self.laneUpdateDisplayAttribution = laneUpdateDisplayAttribution?.validated
        self.recoveryDiagnostic = recoveryDiagnostic
        self.quietCheckInWakeID = quietCheckInWakeID
    }

    public init(from item: AgentChatItem, toolExecution: AgentTranscriptToolExecution? = nil, role: AgentTranscriptActivityRole? = nil, sealsAssistantBoundary: Bool = false) {
        id = item.id
        timestamp = item.timestamp
        sequenceIndex = item.sequenceIndex
        self.role = role ?? Self.defaultRole(for: item)
        itemKind = item.kind
        text = item.text
        attachments = item.attachments
        taggedFileAttachments = item.taggedFileAttachments
        workflow = item.workflow
        codexGoalMode = item.codexGoalMode
        isLocalControlPlaneEcho = item.isLocalControlPlaneEcho ? true : nil
        isStreaming = item.isStreaming
        self.toolExecution = toolExecution
        reasoning = item.reasoning
        isSubstantiveAssistant = Self.defaultIsSubstantiveAssistant(for: item)
        self.sealsAssistantBoundary = sealsAssistantBoundary
        userInputOrigin = item.userInputOrigin
        delegationDecisionBatch = item.delegationDecisionBatch
        crossSessionAttribution = item.crossSessionAttribution
        externalInputMetadata = item.externalInputMetadata
        laneUpdateDisplayAttribution = item.laneUpdateDisplayAttribution?.validated
        recoveryDiagnostic = item.recoveryDiagnostic
        quietCheckInWakeID = item.quietCheckInWakeID
        // The activity is the authoritative carrier once inside a turn: re-key the record
        // to this activity so sequence rewrites at append time cannot desync it.
        recoveryDiagnostic?.align(to: id, timestamp: timestamp, sequenceIndex: sequenceIndex)
    }

    public func toItem(text overrideText: String? = nil, isStreaming overrideStreaming: Bool? = nil) -> AgentChatItem {
        AgentChatItem(
            id: id,
            timestamp: timestamp,
            kind: itemKind,
            text: overrideText ?? text,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            toolName: toolExecution?.toolName,
            toolInvocationID: toolExecution?.invocationID,
            toolArgsJSON: toolExecution?.argsJSON,
            toolResultJSON: toolExecution?.resultJSON,
            toolIsError: toolExecution?.toolIsError,
            reasoning: reasoning,
            sequenceIndex: sequenceIndex,
            isStreaming: overrideStreaming ?? isStreaming,
            workflow: workflow,
            codexGoalMode: codexGoalMode,
            isLocalControlPlaneEcho: isLocalControlPlaneEcho ?? false,
            userInputOrigin: userInputOrigin,
            delegationDecisionBatch: delegationDecisionBatch,
            crossSessionAttribution: crossSessionAttribution,
            externalInputMetadata: externalInputMetadata,
            // Synthesized decoding cannot reject a malformed nested value without failing the whole
            // activity, so the drop happens here instead.
            laneUpdateDisplayAttribution: laneUpdateDisplayAttribution?.validated,
            recoveryDiagnostic: recoveryDiagnostic,
            quietCheckInWakeID: quietCheckInWakeID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, sequenceIndex, role, itemKind, text, attachments, taggedFileAttachments
        case workflow, codexGoalMode, isLocalControlPlaneEcho, isStreaming, toolExecution, reasoning
        case isSubstantiveAssistant, sealsAssistantBoundary, userInputOrigin, delegationDecisionBatch, crossSessionAttribution, externalInputMetadata
        case laneUpdateDisplayAttribution, recoveryDiagnostic, quietCheckInWakeID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        sequenceIndex = try c.decode(Int.self, forKey: .sequenceIndex)
        role = try c.decode(AgentTranscriptActivityRole.self, forKey: .role)
        itemKind = try c.decode(AgentChatItemKind.self, forKey: .itemKind)
        text = try c.decode(String.self, forKey: .text)
        attachments = try c.decode([AgentFileAttachment].self, forKey: .attachments)
        taggedFileAttachments = try c.decode([AgentTaggedFileAttachment].self, forKey: .taggedFileAttachments)
        workflow = try c.decodeIfPresent(AgentWorkflowDefinition.self, forKey: .workflow)
        codexGoalMode = try c.decodeIfPresent(AgentCodexGoalModeMetadata.self, forKey: .codexGoalMode)
        isLocalControlPlaneEcho = try c.decodeIfPresent(Bool.self, forKey: .isLocalControlPlaneEcho)
        isStreaming = try c.decode(Bool.self, forKey: .isStreaming)
        toolExecution = try c.decodeIfPresent(AgentTranscriptToolExecution.self, forKey: .toolExecution)
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        isSubstantiveAssistant = try c.decode(Bool.self, forKey: .isSubstantiveAssistant)
        sealsAssistantBoundary = try c.decode(Bool.self, forKey: .sealsAssistantBoundary)
        userInputOrigin = AgentUserInputOrigin(rawValue: (try? c.decode(String.self, forKey: .userInputOrigin)) ?? "")
        delegationDecisionBatch = try? c.decodeIfPresent(AgentDelegationDecisionBatch.self, forKey: .delegationDecisionBatch)
        crossSessionAttribution = try c.decodeIfPresent(AgentCrossSessionAttribution.self, forKey: .crossSessionAttribution)
        externalInputMetadata = AgentExternalInputMetadata.decode(from: c, forKey: .externalInputMetadata)
        laneUpdateDisplayAttribution = try c.decodeIfPresent(AgentLaneUpdateDisplayAttribution.self, forKey: .laneUpdateDisplayAttribution)?.validated
        recoveryDiagnostic = try c.decodeIfPresent(AgentTranscriptRecoveryDiagnostic.self, forKey: .recoveryDiagnostic)
        quietCheckInWakeID = try? c.decodeIfPresent(UUID.self, forKey: .quietCheckInWakeID)
    }

    package static func defaultRole(for item: AgentChatItem) -> AgentTranscriptActivityRole {
        switch item.kind {
        case .assistant, .assistantInline:
            .assistant
        case .toolCall, .toolResult:
            .toolExecution
        case .system:
            .system
        case .error:
            .error
        case .thinking:
            .thinking
        case .user:
            .note
        }
    }

    private static func defaultIsSubstantiveAssistant(for item: AgentChatItem) -> Bool {
        guard item.kind == .assistant || item.kind == .assistantInline else { return false }
        guard AgentDisplayableText.hasDisplayableBody(item.text) else { return false }
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !item.attachments.isEmpty || !item.taggedFileAttachments.isEmpty || item.workflow != nil {
            return true
        }
        if trimmed.contains("\n") || trimmed.count >= 80 || trimmed.contains("```") {
            return true
        }
        let markdownHeavyMarkers = ["- ", "* ", "1. ", "## ", "### "]
        if markdownHeavyMarkers.contains(where: { trimmed.contains($0) }) {
            return true
        }
        let lowered = trimmed.lowercased()
        let lowSignalPrefixes = [
            "checking", "looking", "searching", "reading", "running", "thinking",
            "inspecting", "opening", "fetching", "planning", "using tool", "verifying",
            "validating", "confirming", "reviewing", "scanning", "probing", "trying",
            "applying", "editing", "updating"
        ]
        if lowSignalPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return false
        }
        if let lastCharacter = trimmed.last, ".!?".contains(lastCharacter) {
            return true
        }
        if trimmed.contains(":"), trimmed.count >= 24 {
            return true
        }
        return false
    }
}

public struct AgentTranscriptRequestAnchor: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var timestamp: Date
    public var sequenceIndex: Int
    public var text: String
    public var attachments: [AgentFileAttachment]
    public var taggedFileAttachments: [AgentTaggedFileAttachment]
    public var workflow: AgentWorkflowDefinition?
    public var codexGoalMode: AgentCodexGoalModeMetadata?
    public var isLocalControlPlaneEcho: Bool?
    /// Cross-session provenance for a user row delivered through an oversight link.
    ///
    /// Archived, condensed, and summary projections rebuild their user row from this anchor rather
    /// than retaining the original `AgentChatItem`, so omitting it here would silently drop the
    /// attribution badge as soon as a turn left the full retention tier.
    public var userInputOrigin: AgentUserInputOrigin?
    public var delegationDecisionBatch: AgentDelegationDecisionBatch?
    public var crossSessionAttribution: AgentCrossSessionAttribution?
    public var externalInputMetadata: AgentExternalInputMetadata?
    public var hasNonLocalProvenance: Bool {
        crossSessionAttribution != nil || externalInputMetadata != nil
    }

    public init(from item: AgentChatItem) {
        id = item.id
        timestamp = item.timestamp
        sequenceIndex = item.sequenceIndex
        text = item.text
        attachments = item.attachments
        taggedFileAttachments = item.taggedFileAttachments
        workflow = item.workflow
        codexGoalMode = item.codexGoalMode
        isLocalControlPlaneEcho = item.isLocalControlPlaneEcho ? true : nil
        userInputOrigin = item.userInputOrigin
        delegationDecisionBatch = item.delegationDecisionBatch
        crossSessionAttribution = item.crossSessionAttribution
        externalInputMetadata = item.externalInputMetadata
    }

    public func toItem() -> AgentChatItem {
        AgentChatItem(
            id: id,
            timestamp: timestamp,
            kind: .user,
            text: text,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            sequenceIndex: sequenceIndex,
            workflow: workflow,
            codexGoalMode: codexGoalMode,
            isLocalControlPlaneEcho: isLocalControlPlaneEcho ?? false,
            userInputOrigin: userInputOrigin,
            delegationDecisionBatch: delegationDecisionBatch,
            crossSessionAttribution: crossSessionAttribution,
            externalInputMetadata: externalInputMetadata
        )
    }
}

extension AgentTranscriptRequestAnchor {
    private enum CodingKeys: String, CodingKey {
        case id, timestamp, sequenceIndex, text, attachments, taggedFileAttachments
        case workflow, codexGoalMode, isLocalControlPlaneEcho, userInputOrigin, delegationDecisionBatch, crossSessionAttribution, externalInputMetadata
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        sequenceIndex = try c.decode(Int.self, forKey: .sequenceIndex)
        text = try c.decode(String.self, forKey: .text)
        attachments = try c.decode([AgentFileAttachment].self, forKey: .attachments)
        taggedFileAttachments = try c.decode([AgentTaggedFileAttachment].self, forKey: .taggedFileAttachments)
        workflow = try c.decodeIfPresent(AgentWorkflowDefinition.self, forKey: .workflow)
        codexGoalMode = try c.decodeIfPresent(AgentCodexGoalModeMetadata.self, forKey: .codexGoalMode)
        isLocalControlPlaneEcho = try c.decodeIfPresent(Bool.self, forKey: .isLocalControlPlaneEcho)
        userInputOrigin = AgentUserInputOrigin(rawValue: (try? c.decode(String.self, forKey: .userInputOrigin)) ?? "")
        delegationDecisionBatch = try? c.decodeIfPresent(AgentDelegationDecisionBatch.self, forKey: .delegationDecisionBatch)
        crossSessionAttribution = try c.decodeIfPresent(AgentCrossSessionAttribution.self, forKey: .crossSessionAttribution)
        externalInputMetadata = AgentExternalInputMetadata.decode(from: c, forKey: .externalInputMetadata)
    }
}

/// A bounded, typed record of an automatic provider-thread recovery transition — e.g. Codex
/// could not resume the previous thread and a fresh thread was started in its place.
///
/// Ordinary `.system` rows are dropped by retention demotion and cannot be rebuilt by
/// compacted projections, so a recovery notice stored only as row text is non-durable.
/// Carrying a payload-free diagnostic through the turn summary keeps the transition
/// inspectable — in compacted projections, `get_log`, and history — after the row is gone.
public struct AgentTranscriptRecoveryDiagnostic: Codable, Sendable, Equatable {
    /// Upper bound for the retained display text. Reuses the smallest per-entry
    /// budget `get_session` applies to comparable single-line entries (tool
    /// summaries and error rows clip at this bound). Recovery guidance must fit
    /// this budget, including the stopped-resume Handoff instructions.
    public static let maximumTextLength = 500
    /// Upper bound for retained provider conversation identifiers. Codex thread
    /// IDs (`thread.id` on the app-server wire) are UUID strings (36 characters);
    /// the bound covers a UUID plus a short provider prefix — anything longer is
    /// a payload, not an identifier.
    public static let maximumIdentifierLength = 64
    /// Upper bound for the machine-stable reason/outcome tokens. Tokens are wire
    /// identifiers and share the identifier budget, including recovery reasons
    /// retained from older app versions.
    public static let maximumTokenLength = maximumIdentifierLength
    /// Upper bound for diagnostics carried by a single turn summary. This is a
    /// malformed-payload guard, not a producer bound: a turn can emit multiple
    /// reconnect recovery records, including stopped oversized resumes, with no
    /// fixed producer limit. The value mirrors the per-turn entry
    /// budget the consumers enforce — `get_session` renders ≤20 entries per
    /// turn — so a corrupt persisted list can displace at most one turn's
    /// rendered entries, and read-time dedupe keeps distinct records intact.
    public static let maximumPerTurn = 20

    /// Stable outcome token for "the previous thread could not be resumed and a fresh
    /// thread was started in its place".
    public static let freshThreadStartedOutcome = "freshThreadStarted"
    public static let resumeStoppedOutcome = "resumeStopped"
    public static let resumeFrameTooLargeReason = "resumeFrameTooLarge"
    public static let resumeTimedOutReason = "resumeTimedOut"

    /// Identity of the originating recovery row. Compacted projections reuse it as the
    /// rebuilt row's ID so dedup and `up_to_item_id` cutoff handling stay stable.
    public var id: UUID
    /// When the transition was recorded (mirrors the originating row).
    public var timestamp: Date
    /// Ordering of the originating row, so compacted projections re-seat the notice at
    /// its original position.
    public var sequenceIndex: Int
    /// Machine-stable reason token (e.g. `resumeFrameTooLarge`), never a rendered sentence.
    public var reason: String
    /// Machine-stable outcome token (e.g. `freshThreadStarted`).
    public var outcome: String
    /// Provider conversation bound before the transition, if any.
    public var previousConversationID: String?
    /// Provider conversation bound after the transition, if any.
    public var replacementConversationID: String?
    /// The bounded display line the live row showed, retained verbatim.
    public var text: String
    /// Only system/error notices are allowed; old persisted diagnostics default to system.
    public var itemKind: AgentChatItemKind

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        sequenceIndex: Int = 0,
        reason: String,
        outcome: String,
        previousConversationID: String? = nil,
        replacementConversationID: String? = nil,
        text: String,
        itemKind: AgentChatItemKind = .system
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sequenceIndex = sequenceIndex
        self.reason = Self.clamped(reason, limit: Self.maximumTokenLength)
        self.outcome = Self.clamped(outcome, limit: Self.maximumTokenLength)
        self.previousConversationID = previousConversationID.map {
            Self.clamped($0, limit: Self.maximumIdentifierLength)
        }
        self.replacementConversationID = replacementConversationID.map {
            Self.clamped($0, limit: Self.maximumIdentifierLength)
        }
        self.text = Self.clamped(text, limit: Self.maximumTextLength)
        self.itemKind = itemKind == .error ? .error : .system
    }

    /// Re-keys the record to the row that carries it. Every carrier boundary (item,
    /// activity, compacted row) is authoritative for identity and ordering.
    package mutating func align(to rowID: UUID, timestamp: Date, sequenceIndex: Int) {
        id = rowID
        self.timestamp = timestamp
        self.sequenceIndex = sequenceIndex
    }

    /// Dedupes by row identity and applies the per-turn bound. Used by every consumer of a
    /// summary's diagnostic list so a malformed persisted value self-heals at read time.
    /// Identity (not content) is the dedupe key: two distinct rows may share identical
    /// fields, and each row ID must stay resolvable for cutoff anchors.
    package static func normalizedList(
        _ diagnostics: [AgentTranscriptRecoveryDiagnostic]?
    ) -> [AgentTranscriptRecoveryDiagnostic] {
        guard let diagnostics else { return [] }
        var seenRowIDs = Set<UUID>()
        var result: [AgentTranscriptRecoveryDiagnostic] = []
        for diagnostic in diagnostics where seenRowIDs.insert(diagnostic.id).inserted {
            result.append(diagnostic)
            if result.count >= maximumPerTurn {
                break
            }
        }
        return result
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            timestamp: c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date(),
            sequenceIndex: c.decodeIfPresent(Int.self, forKey: .sequenceIndex) ?? 0,
            reason: c.decodeIfPresent(String.self, forKey: .reason) ?? "",
            outcome: c.decodeIfPresent(String.self, forKey: .outcome) ?? "",
            previousConversationID: c.decodeIfPresent(String.self, forKey: .previousConversationID),
            replacementConversationID: c.decodeIfPresent(String.self, forKey: .replacementConversationID),
            text: c.decodeIfPresent(String.self, forKey: .text) ?? "",
            itemKind: (try? c.decodeIfPresent(AgentChatItemKind.self, forKey: .itemKind)) ?? .system
        )
    }

    private static func clamped(_ value: String, limit: Int) -> String {
        guard value.count > limit else { return value }
        return String(value.prefix(limit))
    }
}

public struct AgentTranscriptTurnSummary: Codable, Sendable, Equatable {
    public var middleSummaryItemID: UUID
    public var requestText: String?
    public var conclusionText: String?
    public var compactConclusionText: String?
    public var middleSummaryText: String?
    public var toolCount: Int
    public var notableToolNames: [String]
    public var keyPaths: [String]
    public var compactedActivityCount: Int
    public var hadWarning: Bool
    public var hadError: Bool
    public var lastUserInteractionAt: Date?
    /// Typed recovery transitions that occurred inside this turn, captured from the
    /// activities before retention trimming so the notice remains renderable after the
    /// `.system` row itself is gone.
    public var recoveryDiagnostics: [AgentTranscriptRecoveryDiagnostic]?

    public init(
        middleSummaryItemID: UUID = UUID(),
        requestText: String?,
        conclusionText: String?,
        compactConclusionText: String?,
        middleSummaryText: String?,
        toolCount: Int,
        notableToolNames: [String],
        keyPaths: [String],
        compactedActivityCount: Int,
        hadWarning: Bool,
        hadError: Bool,
        lastUserInteractionAt: Date? = nil,
        recoveryDiagnostics: [AgentTranscriptRecoveryDiagnostic]? = nil
    ) {
        self.middleSummaryItemID = middleSummaryItemID
        self.requestText = requestText
        self.conclusionText = conclusionText
        self.compactConclusionText = compactConclusionText
        self.middleSummaryText = middleSummaryText
        self.toolCount = toolCount
        self.notableToolNames = notableToolNames
        self.keyPaths = keyPaths
        self.compactedActivityCount = compactedActivityCount
        self.hadWarning = hadWarning
        self.hadError = hadError
        self.lastUserInteractionAt = lastUserInteractionAt
        self.recoveryDiagnostics = recoveryDiagnostics
    }

    /// Deduped (by row identity) and capped view of `recoveryDiagnostics`. Consumers use
    /// this so a malformed or over-cap persisted summary self-heals at read time.
    public var normalizedRecoveryDiagnostics: [AgentTranscriptRecoveryDiagnostic] {
        AgentTranscriptRecoveryDiagnostic.normalizedList(recoveryDiagnostics)
    }
}

package struct AgentTranscriptFullRenderGroupedHistoryCache: Equatable {
    package let detailedToolTailLimit: Int
    package let collapseDigest: String
    package let activityRevision: UUID
    package let summary: AgentTranscriptGroupedHistorySummary

    package init(
        detailedToolTailLimit: Int,
        collapseDigest: String,
        activityRevision: UUID,
        summary: AgentTranscriptGroupedHistorySummary
    ) {
        self.detailedToolTailLimit = detailedToolTailLimit
        self.collapseDigest = collapseDigest
        self.activityRevision = activityRevision
        self.summary = summary
    }
}

/// Local-only formatter inputs. Reuse the existing bounded summaries, never retained source arrays.
public struct AgentTranscriptQuietLocalTurn: Codable, Sendable, Equatable {
    public var summary: AgentTranscriptTurnSummary?
    public var conclusionActivityID: UUID?
    public var completedAt: Date?

    public init(
        summary: AgentTranscriptTurnSummary? = nil,
        conclusionActivityID: UUID? = nil,
        completedAt: Date? = nil
    ) {
        self.summary = summary
        self.conclusionActivityID = conclusionActivityID
        self.completedAt = completedAt
    }
}

public struct AgentTranscriptQuietLocalSpan: Codable, Sendable, Equatable {
    public var collapsedSummary: AgentTranscriptGroupedHistorySummary?

    public init(collapsedSummary: AgentTranscriptGroupedHistorySummary?) {
        self.collapsedSummary = collapsedSummary
    }

    private enum CodingKeys: String, CodingKey { case collapsedSummary }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An explicit null is a valid empty local span; a missing field is not proof.
        guard container.contains(.collapsedSummary) else {
            throw DecodingError.keyNotFound(CodingKeys.collapsedSummary, .init(codingPath: decoder.codingPath, debugDescription: "Missing local summary"))
        }
        collapsedSummary = try container.decodeIfPresent(AgentTranscriptGroupedHistorySummary.self, forKey: .collapsedSummary)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(collapsedSummary, forKey: .collapsedSummary)
    }
}

public struct AgentTranscriptProviderResponseSpan: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var providerTurnID: String?
    public var runID: UUID?
    public var lifecycle: AgentTranscriptSpanLifecycle
    public var startedAt: Date
    public var lastActivityAt: Date?
    public var completedAt: Date?
    public var activities: [AgentTranscriptActivity] {
        didSet {
            activityRevision = UUID()
        }
    }

    /// In-memory change marker; never encoded or used for durable equality.
    package var activityRevision = UUID()
    /// Durable for compacted turns; rebuildable cache for full turns.
    public var collapsedSummary: AgentTranscriptGroupedHistorySummary?
    public var quietLocal: AgentTranscriptQuietLocalSpan?
    /// Transient in-memory cache for completed full-turn grouped-history rendering.
    package var fullRenderGroupedHistoryCache: AgentTranscriptFullRenderGroupedHistoryCache?

    public init(
        id: UUID = UUID(),
        providerTurnID: String? = nil,
        runID: UUID? = nil,
        lifecycle: AgentTranscriptSpanLifecycle = .open,
        startedAt: Date,
        lastActivityAt: Date? = nil,
        completedAt: Date? = nil,
        activities: [AgentTranscriptActivity] = [],
        collapsedSummary: AgentTranscriptGroupedHistorySummary? = nil
    ) {
        self.id = id
        self.providerTurnID = providerTurnID
        self.runID = runID
        self.lifecycle = lifecycle
        self.startedAt = startedAt
        self.lastActivityAt = lastActivityAt
        self.completedAt = completedAt
        self.activities = activities
        self.collapsedSummary = collapsedSummary
        quietLocal = nil
        fullRenderGroupedHistoryCache = nil
    }

    package enum CodingKeys: String, CodingKey {
        case id
        case providerTurnID
        case runID
        case lifecycle
        case startedAt
        case lastActivityAt
        case completedAt
        case activities
        case collapsedSummary
        case quietLocal
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        providerTurnID = try container.decodeIfPresent(String.self, forKey: .providerTurnID)
        runID = try container.decodeIfPresent(UUID.self, forKey: .runID)
        lifecycle = try container.decode(AgentTranscriptSpanLifecycle.self, forKey: .lifecycle)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        lastActivityAt = try container.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        activities = try container.decodeIfPresent([AgentTranscriptActivity].self, forKey: .activities) ?? []
        collapsedSummary = try container.decodeIfPresent(AgentTranscriptGroupedHistorySummary.self, forKey: .collapsedSummary)
        quietLocal = try? container.decodeIfPresent(AgentTranscriptQuietLocalSpan.self, forKey: .quietLocal)
        fullRenderGroupedHistoryCache = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(providerTurnID, forKey: .providerTurnID)
        try container.encodeIfPresent(runID, forKey: .runID)
        try container.encode(lifecycle, forKey: .lifecycle)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encodeIfPresent(lastActivityAt, forKey: .lastActivityAt)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        try container.encode(activities, forKey: .activities)
        try container.encodeIfPresent(collapsedSummary, forKey: .collapsedSummary)
        try container.encodeIfPresent(quietLocal, forKey: .quietLocal)
    }

    public static func == (lhs: AgentTranscriptProviderResponseSpan, rhs: AgentTranscriptProviderResponseSpan) -> Bool {
        lhs.id == rhs.id
            && lhs.providerTurnID == rhs.providerTurnID
            && lhs.runID == rhs.runID
            && lhs.lifecycle == rhs.lifecycle
            && lhs.startedAt == rhs.startedAt
            && lhs.lastActivityAt == rhs.lastActivityAt
            && lhs.completedAt == rhs.completedAt
            && lhs.activities == rhs.activities
            && lhs.collapsedSummary == rhs.collapsedSummary
            && lhs.quietLocal == rhs.quietLocal
    }

    public var hasStoredActivities: Bool {
        !activities.isEmpty
    }
}

public struct AgentTranscriptTurn: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var request: AgentTranscriptRequestAnchor?
    public var responseSpans: [AgentTranscriptProviderResponseSpan]
    public var conclusionActivityID: UUID?
    public var retentionTier: AgentTranscriptRetentionTier
    /// Durable for non-full turns; rebuildable cache for full turns.
    public var summary: AgentTranscriptTurnSummary?
    public var quietLocal: AgentTranscriptQuietLocalTurn?
    public var terminalState: AgentSessionRunState?
    public var startedAt: Date
    public var lastActivityAt: Date?
    public var completedAt: Date?
    /// Durable visibility cap for completed full turns whose tool history collapsed.
    /// `nil` means no cap was needed; frozen caps limit this turn but do not reserve global tail budget.
    public var frozenDetailedToolTailLimit: Int?

    public init(
        id: UUID = UUID(),
        request: AgentTranscriptRequestAnchor? = nil,
        responseSpans: [AgentTranscriptProviderResponseSpan] = [],
        conclusionActivityID: UUID? = nil,
        retentionTier: AgentTranscriptRetentionTier = .full,
        summary: AgentTranscriptTurnSummary? = nil,
        terminalState: AgentSessionRunState? = nil,
        startedAt: Date,
        lastActivityAt: Date? = nil,
        completedAt: Date? = nil,
        frozenDetailedToolTailLimit: Int? = nil
    ) {
        self.id = id
        self.request = request
        self.responseSpans = responseSpans
        self.conclusionActivityID = conclusionActivityID
        self.retentionTier = retentionTier
        self.summary = summary
        quietLocal = nil
        self.terminalState = terminalState
        self.startedAt = startedAt
        self.lastActivityAt = lastActivityAt
        self.completedAt = completedAt
        self.frozenDetailedToolTailLimit = frozenDetailedToolTailLimit
    }

    package enum CodingKeys: String, CodingKey {
        case id
        case request
        case responseSpans
        case conclusionActivityID
        case retentionTier
        case summary
        case quietLocal
        case terminalState
        case startedAt
        case lastActivityAt
        case completedAt
        case frozenDetailedToolTailLimit
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        request = try container.decodeIfPresent(AgentTranscriptRequestAnchor.self, forKey: .request)
        responseSpans = try container.decodeIfPresent([AgentTranscriptProviderResponseSpan].self, forKey: .responseSpans) ?? []
        conclusionActivityID = try container.decodeIfPresent(UUID.self, forKey: .conclusionActivityID)
        retentionTier = try container.decode(AgentTranscriptRetentionTier.self, forKey: .retentionTier)
        summary = try container.decodeIfPresent(AgentTranscriptTurnSummary.self, forKey: .summary)
        quietLocal = try? container.decodeIfPresent(AgentTranscriptQuietLocalTurn.self, forKey: .quietLocal)
        terminalState = try container.decodeIfPresent(AgentSessionRunState.self, forKey: .terminalState)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        lastActivityAt = try container.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        frozenDetailedToolTailLimit = try container.decodeIfPresent(Int.self, forKey: .frozenDetailedToolTailLimit)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(request, forKey: .request)
        try container.encode(responseSpans, forKey: .responseSpans)
        try container.encodeIfPresent(conclusionActivityID, forKey: .conclusionActivityID)
        try container.encode(retentionTier, forKey: .retentionTier)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(quietLocal, forKey: .quietLocal)
        try container.encodeIfPresent(terminalState, forKey: .terminalState)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encodeIfPresent(lastActivityAt, forKey: .lastActivityAt)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        try container.encodeIfPresent(frozenDetailedToolTailLimit, forKey: .frozenDetailedToolTailLimit)
    }

    public var isCompleted: Bool {
        completedAt != nil || !(terminalState?.isActive ?? false)
    }

    public var allActivities: [AgentTranscriptActivity] {
        responseSpans.flatMap(\.activities).sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
    }

    public var hasStoredActivities: Bool {
        responseSpans.contains(where: { !$0.activities.isEmpty })
    }

    public var isStructurallyCompacted: Bool {
        retentionTier != .full && !hasStoredActivities
    }
}

public struct AgentTranscriptCompactionFrontier: Codable, Sendable, Equatable {
    public var version: Int
    public var frozenPrefixTurnCount: Int
    public var lastFrozenTurnID: UUID

    public init(version: Int = 1, frozenPrefixTurnCount: Int, lastFrozenTurnID: UUID) {
        self.version = version
        self.frozenPrefixTurnCount = frozenPrefixTurnCount
        self.lastFrozenTurnID = lastFrozenTurnID
    }
}

public struct AgentTranscript: Codable, Sendable, Equatable {
    public var version: Int
    public var turns: [AgentTranscriptTurn]
    public var nextSequenceIndex: Int
    public var compactionFrontier: AgentTranscriptCompactionFrontier?

    public init(
        version: Int = 3,
        turns: [AgentTranscriptTurn] = [],
        nextSequenceIndex: Int = 0,
        compactionFrontier: AgentTranscriptCompactionFrontier? = nil
    ) {
        self.version = version
        self.turns = turns
        self.nextSequenceIndex = nextSequenceIndex
        self.compactionFrontier = compactionFrontier
    }

    public static let empty = AgentTranscript()

    public var allActivities: [AgentTranscriptActivity] {
        turns.flatMap(\.allActivities).sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
    }
}

public enum AgentTranscriptAnchor: Hashable, Sendable {
    case request(turnID: UUID)
    case activity(turnID: UUID, spanID: UUID, activityID: UUID)
    case conclusion(turnID: UUID, activityID: UUID)
    case summary(turnID: UUID)
    case groupedHistory(turnID: UUID, spanID: UUID)
}

public enum AgentTranscriptViewportTargetID: Hashable, Sendable {
    case row(UUID)
    case block(String)
}

package enum AgentDetachedAuthorityFamily: Equatable {
    case request(UUID)
    case responseSpan(turnID: UUID, spanID: UUID)
    case conclusion(UUID)
    case summary(UUID)
}

package func agentDetachedAuthorityFamily(for anchor: AgentTranscriptAnchor?) -> AgentDetachedAuthorityFamily? {
    guard let anchor else { return nil }
    switch anchor {
    case let .request(turnID):
        return .request(turnID)
    case let .activity(turnID, spanID, _), let .groupedHistory(turnID, spanID):
        return .responseSpan(turnID: turnID, spanID: spanID)
    case let .conclusion(turnID, _):
        return .conclusion(turnID)
    case let .summary(turnID):
        return .summary(turnID)
    }
}

package struct DetachedViewportAuthority: Equatable {
    package let targetID: AgentTranscriptViewportTargetID?
    package let anchor: AgentTranscriptAnchor?
    package let sequenceIndex: Int?
    package let blockID: String?
    package let viewportMinY: CGFloat?

    package var family: AgentDetachedAuthorityFamily? {
        agentDetachedAuthorityFamily(for: anchor)
    }

    package var specificityRank: Int {
        switch (anchor, targetID) {
        case (.activity(_, _, _), .row(_)):
            4
        case (.activity(_, _, _), _):
            3
        case (.groupedHistory(_, _), .row(_)):
            3
        case (.groupedHistory(_, _), _):
            1
        case (_, .row(_)):
            2
        case (_, .block(_)):
            1
        case (.request(_), _), (.conclusion(_, _), _), (.summary(_), _):
            2
        case (nil, nil):
            0
        }
    }

    package func isSameFamily(as other: DetachedViewportAuthority) -> Bool {
        family != nil && family == other.family
    }

    package init(
        targetID: AgentTranscriptViewportTargetID?,
        anchor: AgentTranscriptAnchor?,
        sequenceIndex: Int?,
        blockID: String?,
        viewportMinY: CGFloat?
    ) {
        self.targetID = targetID
        self.anchor = anchor
        self.sequenceIndex = sequenceIndex
        self.blockID = blockID
        self.viewportMinY = viewportMinY
    }
}

package func preferredDetachedPersistenceAuthority(
    stored: DetachedViewportAuthority?,
    live: DetachedViewportAuthority?
) -> DetachedViewportAuthority? {
    guard let live else { return stored }
    guard let stored else { return live }
    guard stored.isSameFamily(as: live) else {
        return live
    }
    if stored.specificityRank > live.specificityRank {
        return stored
    }
    return live
}

package struct AgentDetachedRebaseDecisionContext {
    package let storedFamily: AgentDetachedAuthorityFamily?
    package let liveFamily: AgentDetachedAuthorityFamily?
    package let deltaY: CGFloat?
    package let viewportHeight: CGFloat
    package let missingLiveAuthorityCount: Int

    package init(
        storedFamily: AgentDetachedAuthorityFamily?,
        liveFamily: AgentDetachedAuthorityFamily?,
        deltaY: CGFloat?,
        viewportHeight: CGFloat,
        missingLiveAuthorityCount: Int
    ) {
        self.storedFamily = storedFamily
        self.liveFamily = liveFamily
        self.deltaY = deltaY
        self.viewportHeight = viewportHeight
        self.missingLiveAuthorityCount = missingLiveAuthorityCount
    }
}

package enum AgentDetachedRebaseAction: Equatable {
    case none
    case acceptDrift
    case restoreIntent
}

package func decideAgentDetachedRebaseAction(_ context: AgentDetachedRebaseDecisionContext) -> AgentDetachedRebaseAction {
    if context.liveFamily == nil {
        return context.missingLiveAuthorityCount <= 1 ? .acceptDrift : .restoreIntent
    }
    if let storedFamily = context.storedFamily,
       let liveFamily = context.liveFamily,
       storedFamily != liveFamily
    {
        return .restoreIntent
    }
    guard let deltaY = context.deltaY else { return .acceptDrift }
    let magnitude = abs(deltaY)
    if magnitude <= 8 {
        return .none
    }
    if magnitude <= 24 {
        return .acceptDrift
    }
    let compensationUpperBound = min(96, context.viewportHeight * 0.18)
    if magnitude <= compensationUpperBound {
        return .restoreIntent
    }
    return .restoreIntent
}

package struct AgentTranscriptViewportState: Equatable {
    package var isDetachedFromLiveBottom: Bool
    package var detachedAuthority: DetachedViewportAuthority?

    package static let liveBottom = Self(isDetachedFromLiveBottom: false, detachedAuthority: nil)

    package var effectiveDetachedAuthority: DetachedViewportAuthority? {
        isDetachedFromLiveBottom ? detachedAuthority : nil
    }

    package init(
        isDetachedFromLiveBottom: Bool,
        detachedAuthority: DetachedViewportAuthority? = nil
    ) {
        self.isDetachedFromLiveBottom = isDetachedFromLiveBottom
        self.detachedAuthority = detachedAuthority
    }
}

package enum AgentTranscriptProjectionProtection: Equatable {
    case none
    case protectedTurn(UUID)

    package var protectedTurnID: UUID? {
        guard case let .protectedTurn(turnID) = self else { return nil }
        return turnID
    }
}

public enum AgentTranscriptRenderBlockKind: String, Sendable, Equatable {
    case request
    case activityCluster
    case groupedHistory
    case collapsedHistoryRange
    case standaloneAssistant
    case standaloneTool
    case standaloneNote
    case middleSummary
    case conclusion
}

public enum AgentTranscriptBlockPresentation: String, Sendable, Equatable {
    case expanded
    case collapsed
}

public enum AgentTranscriptCollapsedSummaryStatus: String, Codable, Sendable, Equatable {
    case neutral
    case running
    case warning
    case failure
}

public struct AgentTranscriptCollapsedSummaryDisplay: Codable, Sendable, Equatable {
    public let title: String
    public let count: Int?
    public let detailText: String?
    /// Narration text (assistant message excerpt), shown on the detail row when present.
    public let narrationText: String?
    /// Tool group chip text (e.g. "Read File ×11, Edit ×2"), shown on the title row when narration is present.
    public let toolGroupText: String?
    public let status: AgentTranscriptCollapsedSummaryStatus

    public init(
        title: String,
        count: Int? = nil,
        detailText: String? = nil,
        narrationText: String? = nil,
        toolGroupText: String? = nil,
        status: AgentTranscriptCollapsedSummaryStatus = .neutral
    ) {
        self.title = title
        self.count = count
        self.detailText = detailText
        self.narrationText = narrationText
        self.toolGroupText = toolGroupText
        self.status = status
    }
}

/// Pre-computed tool group for display in collapsed cluster cards.
/// Built once in the service layer so the view doesn't need to recompute.
public struct ClusterToolGroup: Codable, Sendable, Equatable {
    public let icon: String
    public let label: String

    public init(icon: String, label: String) {
        self.icon = icon
        self.label = label
    }
}

public struct AgentTranscriptClusterSummary: Codable, Sendable, Equatable {
    public let toolCount: Int
    public let toolNames: [String]
    public let toolNameCounts: [String: Int]
    /// Pre-computed grouped chips (Navigation ×4, Edit ×2, etc.) — ready for direct rendering.
    public let toolGroups: [ClusterToolGroup]
    public let keyPaths: [String]
    public let containsRunningWork: Bool
    public let containsFailure: Bool
    public let containsWarning: Bool
    public let shortNarration: String?
    public let collapsedDisplay: AgentTranscriptCollapsedSummaryDisplay?

    public init(
        toolCount: Int,
        toolNames: [String],
        toolNameCounts: [String: Int] = [:],
        toolGroups: [ClusterToolGroup] = [],
        keyPaths: [String],
        containsRunningWork: Bool,
        containsFailure: Bool,
        containsWarning: Bool,
        shortNarration: String?,
        collapsedDisplay: AgentTranscriptCollapsedSummaryDisplay? = nil
    ) {
        self.toolCount = toolCount
        self.toolNames = toolNames
        self.toolNameCounts = toolNameCounts
        self.toolGroups = toolGroups
        self.keyPaths = keyPaths
        self.containsRunningWork = containsRunningWork
        self.containsFailure = containsFailure
        self.containsWarning = containsWarning
        self.shortNarration = shortNarration
        self.collapsedDisplay = collapsedDisplay
    }
}

public enum AgentTranscriptGroupedSectionKind: String, Sendable, Equatable {
    case assistant
    case tools
    case progress
    case notes
    case mixed
}

public struct AgentTranscriptGroupedHistorySummary: Codable, Sendable, Equatable {
    public let hiddenToolCardCount: Int
    public let hiddenAssistantCount: Int
    public let hiddenProgressCount: Int
    public let hiddenNoteCount: Int
    public let toolSummary: AgentTranscriptClusterSummary?
    public let collapsedDisplay: AgentTranscriptCollapsedSummaryDisplay?

    public init(
        hiddenToolCardCount: Int,
        hiddenAssistantCount: Int,
        hiddenProgressCount: Int,
        hiddenNoteCount: Int,
        toolSummary: AgentTranscriptClusterSummary?,
        collapsedDisplay: AgentTranscriptCollapsedSummaryDisplay? = nil
    ) {
        self.hiddenToolCardCount = hiddenToolCardCount
        self.hiddenAssistantCount = hiddenAssistantCount
        self.hiddenProgressCount = hiddenProgressCount
        self.hiddenNoteCount = hiddenNoteCount
        self.toolSummary = toolSummary
        self.collapsedDisplay = collapsedDisplay
    }
}

public struct AgentTranscriptGroupedSection: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: AgentTranscriptGroupedSectionKind
    public let title: String?
    public let icon: String?
    public let childBlocks: [AgentTranscriptRenderBlock]
    public let clusterSummary: AgentTranscriptClusterSummary?

    public init(
        id: String,
        kind: AgentTranscriptGroupedSectionKind,
        title: String? = nil,
        icon: String? = nil,
        childBlocks: [AgentTranscriptRenderBlock],
        clusterSummary: AgentTranscriptClusterSummary? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.icon = icon
        self.childBlocks = childBlocks
        self.clusterSummary = clusterSummary
    }
}

public struct AgentTranscriptGroupedHistory: Sendable, Equatable {
    public let summary: AgentTranscriptGroupedHistorySummary
    public let sections: [AgentTranscriptGroupedSection]

    public init(
        summary: AgentTranscriptGroupedHistorySummary,
        sections: [AgentTranscriptGroupedSection]
    ) {
        self.summary = summary
        self.sections = sections
    }
}

public struct AgentTranscriptCollapsedHistoryRange: Sendable, Equatable {
    public let hiddenTurnCount: Int

    public init(hiddenTurnCount: Int) {
        self.hiddenTurnCount = max(0, hiddenTurnCount)
    }
}

/// Lossless summary inputs omitted from rendered sections, not source rows or an ID index.
/// All content is generated with the existing materialized block and dies with that value.
package struct AgentTranscriptDisplaySummaryInput: Equatable {
    package struct Row: Equatable {
        package let id: UUID
        package let kind: AgentChatItemKind
        package let hasAssistantBody: Bool
        package let narration: String?

        package init(
            id: UUID,
            kind: AgentChatItemKind,
            hasAssistantBody: Bool,
            narration: String?
        ) {
            self.id = id
            self.kind = kind
            self.hasAssistantBody = hasAssistantBody
            self.narration = narration
        }
    }

    package let blockID: String
    package let kind: AgentTranscriptRenderBlockKind
    package let primaryAnchor: AgentTranscriptAnchor?
    package let anchorActivityID: UUID?
    package let activityIDs: [UUID]

    package init(
        blockID: String,
        kind: AgentTranscriptRenderBlockKind,
        primaryAnchor: AgentTranscriptAnchor?,
        anchorActivityID: UUID?,
        activityIDs: [UUID],
        rows: [Row]
    ) {
        self.blockID = blockID
        self.kind = kind
        self.primaryAnchor = primaryAnchor
        self.anchorActivityID = anchorActivityID
        self.activityIDs = activityIDs
        self.rows = rows
    }

    package let rows: [Row]
}

public struct AgentTranscriptRenderBlock: Identifiable, Sendable, Equatable {
    /// No raw rows/payloads. Full groups reuse sections and only retain a summary-only prefix.
    package var displaySummaryInputs: [AgentTranscriptDisplaySummaryInput] = []
    public let id: String
    public let kind: AgentTranscriptRenderBlockKind
    public let turnID: UUID
    public let spanID: UUID?
    public let retentionTier: AgentTranscriptRetentionTier
    public let rows: [AgentChatItem]
    public let isArchived: Bool
    public let primaryAnchor: AgentTranscriptAnchor?
    public let anchorActivityID: UUID?
    public let activityIDs: [UUID]
    public let clusterSummary: AgentTranscriptClusterSummary?
    public let groupedHistory: AgentTranscriptGroupedHistory?
    public let collapsedHistoryRange: AgentTranscriptCollapsedHistoryRange?
    public let defaultPresentation: AgentTranscriptBlockPresentation

    public init(
        id: String,
        kind: AgentTranscriptRenderBlockKind,
        turnID: UUID,
        spanID: UUID? = nil,
        retentionTier: AgentTranscriptRetentionTier,
        rows: [AgentChatItem],
        isArchived: Bool,
        primaryAnchor: AgentTranscriptAnchor? = nil,
        anchorActivityID: UUID? = nil,
        activityIDs: [UUID] = [],
        clusterSummary: AgentTranscriptClusterSummary? = nil,
        groupedHistory: AgentTranscriptGroupedHistory? = nil,
        collapsedHistoryRange: AgentTranscriptCollapsedHistoryRange? = nil,
        defaultPresentation: AgentTranscriptBlockPresentation = .expanded
    ) {
        self.id = id
        self.kind = kind
        self.turnID = turnID
        self.spanID = spanID
        self.retentionTier = retentionTier
        self.rows = rows
        self.isArchived = isArchived
        self.primaryAnchor = primaryAnchor
        self.anchorActivityID = anchorActivityID
        self.activityIDs = activityIDs
        self.clusterSummary = clusterSummary
        self.groupedHistory = groupedHistory
        self.collapsedHistoryRange = collapsedHistoryRange
        self.defaultPresentation = defaultPresentation
    }
}

public struct AgentTranscriptProjection: Sendable, Equatable {
    public var workingBlocks: [AgentTranscriptRenderBlock]
    public var archivedBlocks: [AgentTranscriptRenderBlock]
    public var workingRows: [AgentChatItem]
    public var archivedRows: [AgentChatItem]
    public var rowAnchorIndex: [UUID: AgentTranscriptAnchor]
    public var anchorBlockIndex: [AgentTranscriptAnchor: String]
    public var workingUnitCount: Int

    public init(
        workingBlocks: [AgentTranscriptRenderBlock] = [],
        archivedBlocks: [AgentTranscriptRenderBlock] = [],
        workingRows: [AgentChatItem] = [],
        archivedRows: [AgentChatItem] = [],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor] = [:],
        anchorBlockIndex: [AgentTranscriptAnchor: String] = [:],
        workingUnitCount: Int = 0
    ) {
        self.workingBlocks = workingBlocks
        self.archivedBlocks = archivedBlocks
        self.workingRows = workingRows
        self.archivedRows = archivedRows
        self.rowAnchorIndex = rowAnchorIndex
        self.anchorBlockIndex = anchorBlockIndex
        self.workingUnitCount = workingUnitCount
    }

    public static let empty = AgentTranscriptProjection()
}

package struct AgentTranscriptPresentationMetadata: Equatable {
    package let latestUserMessageID: UUID?
    package let latestTurnID: UUID?
    package let dynamicSummaryLockTargetTurnID: UUID?
    package let recentAssistantItemIDs: Set<UUID>
    package let activeContextBuilderCallItemID: UUID?
    package let activeContextBuilderResultItemID: UUID?
    package let mostRecentEditItemID: UUID?

    package init(
        latestUserMessageID: UUID? = nil,
        latestTurnID: UUID? = nil,
        dynamicSummaryLockTargetTurnID: UUID? = nil,
        recentAssistantItemIDs: Set<UUID> = [],
        activeContextBuilderCallItemID: UUID? = nil,
        activeContextBuilderResultItemID: UUID? = nil,
        mostRecentEditItemID: UUID? = nil
    ) {
        self.latestUserMessageID = latestUserMessageID
        self.latestTurnID = latestTurnID
        self.dynamicSummaryLockTargetTurnID = dynamicSummaryLockTargetTurnID
        self.recentAssistantItemIDs = recentAssistantItemIDs
        self.activeContextBuilderCallItemID = activeContextBuilderCallItemID
        self.activeContextBuilderResultItemID = activeContextBuilderResultItemID
        self.mostRecentEditItemID = mostRecentEditItemID
    }

    package static let empty = AgentTranscriptPresentationMetadata()
}

package struct AgentTranscriptPresentationSnapshot: Equatable {
    package let tabID: UUID?
    package let revision: Int
    package let visibleBlocks: [AgentTranscriptRenderBlock]
    package let workingBlocks: [AgentTranscriptRenderBlock]
    package let visibleRows: [AgentChatItem]
    package let workingRows: [AgentChatItem]
    package let rowAnchorIndex: [UUID: AgentTranscriptAnchor]
    package let anchorBlockIndex: [AgentTranscriptAnchor: String]
    package let archivedHistoryState: AgentArchivedHistoryState
    package let isCompressedHistoryRevealed: Bool
    package let isTranscriptWindowExpanded: Bool
    package let isWindowCappedWhileActive: Bool
    package let bindingsHydrated: Bool
    package let hydratedPersistentBinding: AgentPersistentSessionBindingIdentity?
    package let hydratedBindingTransitionGeneration: UInt64?
    package let performanceSnapshot: AgentTranscriptPerformanceSnapshot
    package let metadata: AgentTranscriptPresentationMetadata
    package let rawToolResultPayloadRenderRevisionByItemID: [UUID: Int]

    package init(
        tabID: UUID? = nil,
        revision: Int = 0,
        visibleBlocks: [AgentTranscriptRenderBlock] = [],
        workingBlocks: [AgentTranscriptRenderBlock] = [],
        visibleRows: [AgentChatItem] = [],
        workingRows: [AgentChatItem] = [],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor] = [:],
        anchorBlockIndex: [AgentTranscriptAnchor: String] = [:],
        archivedHistoryState: AgentArchivedHistoryState = .empty,
        isCompressedHistoryRevealed: Bool = false,
        isTranscriptWindowExpanded: Bool = false,
        isWindowCappedWhileActive: Bool = false,
        bindingsHydrated: Bool = true,
        hydratedPersistentBinding: AgentPersistentSessionBindingIdentity? = nil,
        hydratedBindingTransitionGeneration: UInt64? = nil,
        performanceSnapshot: AgentTranscriptPerformanceSnapshot = .empty,
        metadata: AgentTranscriptPresentationMetadata = .empty,
        rawToolResultPayloadRenderRevisionByItemID: [UUID: Int] = [:]
    ) {
        self.tabID = tabID
        self.revision = revision
        self.visibleBlocks = visibleBlocks
        self.workingBlocks = workingBlocks
        self.visibleRows = visibleRows
        self.workingRows = workingRows
        self.rowAnchorIndex = rowAnchorIndex
        self.anchorBlockIndex = anchorBlockIndex
        self.archivedHistoryState = archivedHistoryState
        self.isCompressedHistoryRevealed = isCompressedHistoryRevealed
        self.isTranscriptWindowExpanded = isTranscriptWindowExpanded
        self.isWindowCappedWhileActive = isWindowCappedWhileActive
        self.bindingsHydrated = bindingsHydrated
        self.hydratedPersistentBinding = hydratedPersistentBinding
        self.hydratedBindingTransitionGeneration = hydratedBindingTransitionGeneration
        self.performanceSnapshot = performanceSnapshot
        self.metadata = metadata
        self.rawToolResultPayloadRenderRevisionByItemID = rawToolResultPayloadRenderRevisionByItemID
    }

    private static func arraysEqualFast<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        let sameStorage = lhs.withUnsafeBufferPointer { lhsBuffer in
            rhs.withUnsafeBufferPointer { rhsBuffer in
                lhsBuffer.baseAddress == rhsBuffer.baseAddress
            }
        }
        if sameStorage { return true }
        return lhs.last == rhs.last && lhs == rhs
    }

    package func contentEqualsExcludingPerformance(_ other: Self) -> Bool {
        guard tabID == other.tabID,
              archivedHistoryState == other.archivedHistoryState,
              isCompressedHistoryRevealed == other.isCompressedHistoryRevealed,
              isTranscriptWindowExpanded == other.isTranscriptWindowExpanded,
              isWindowCappedWhileActive == other.isWindowCappedWhileActive,
              bindingsHydrated == other.bindingsHydrated,
              hydratedPersistentBinding == other.hydratedPersistentBinding,
              hydratedBindingTransitionGeneration == other.hydratedBindingTransitionGeneration,
              metadata == other.metadata,
              rawToolResultPayloadRenderRevisionByItemID == other.rawToolResultPayloadRenderRevisionByItemID,
              Self.arraysEqualFast(visibleBlocks, other.visibleBlocks),
              Self.arraysEqualFast(workingBlocks, other.workingBlocks),
              Self.arraysEqualFast(visibleRows, other.visibleRows),
              Self.arraysEqualFast(workingRows, other.workingRows)
        else {
            return false
        }
        return rowAnchorIndex == other.rowAnchorIndex
            && anchorBlockIndex == other.anchorBlockIndex
    }

    package func hasVisiblePresentationDelta(comparedTo other: Self) -> Bool {
        visibleBlocks != other.visibleBlocks
            || visibleRows != other.visibleRows
            || archivedHistoryState != other.archivedHistoryState
            || isCompressedHistoryRevealed != other.isCompressedHistoryRevealed
            || isTranscriptWindowExpanded != other.isTranscriptWindowExpanded
            || isWindowCappedWhileActive != other.isWindowCappedWhileActive
            || rawToolResultPayloadRenderRevisionByItemID != other.rawToolResultPayloadRenderRevisionByItemID
    }

    package static let empty = AgentTranscriptPresentationSnapshot()
}

package struct AgentArchivedHistoryState: Equatable {
    package let hasArchivedHistory: Bool
    package let presentedRowCount: Int
    package let blockCount: Int

    package init(
        hasArchivedHistory: Bool = false,
        presentedRowCount: Int = 0,
        blockCount: Int = 0
    ) {
        self.hasArchivedHistory = hasArchivedHistory
        self.presentedRowCount = max(0, presentedRowCount)
        self.blockCount = max(0, blockCount)
    }

    package static let empty = AgentArchivedHistoryState()
}

package struct AgentArchivedTranscriptSnapshot: Equatable {
    package let blocks: [AgentTranscriptRenderBlock]
    package let rows: [AgentChatItem]
    package let rowAnchorIndex: [UUID: AgentTranscriptAnchor]
    package let anchorBlockIndex: [AgentTranscriptAnchor: String]
    package let compressedItems: [CompressedTranscriptItem]
    package let presentedRowCount: Int
    package let blockCount: Int

    package init(
        blocks: [AgentTranscriptRenderBlock] = [],
        rows: [AgentChatItem] = [],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor] = [:],
        anchorBlockIndex: [AgentTranscriptAnchor: String] = [:],
        compressedItems: [CompressedTranscriptItem] = [],
        presentedRowCount: Int = 0,
        blockCount: Int = 0
    ) {
        self.blocks = blocks
        self.rows = rows
        self.rowAnchorIndex = rowAnchorIndex
        self.anchorBlockIndex = anchorBlockIndex
        self.compressedItems = compressedItems
        self.presentedRowCount = max(0, presentedRowCount)
        self.blockCount = max(0, blockCount)
    }

    package var historyState: AgentArchivedHistoryState {
        .init(
            hasArchivedHistory: !blocks.isEmpty || !rows.isEmpty,
            presentedRowCount: presentedRowCount,
            blockCount: blockCount
        )
    }

    package static let empty = AgentArchivedTranscriptSnapshot()
}

public struct AgentTranscriptProjectionCounts: Codable, Sendable, Equatable {
    public let canonicalVisibleRowCount: Int
    public let defaultPresentedRowCount: Int

    public var hiddenArchivedRowCount: Int {
        max(0, canonicalVisibleRowCount - defaultPresentedRowCount)
    }

    public init(
        canonicalVisibleRowCount: Int = 0,
        defaultPresentedRowCount: Int = 0
    ) {
        self.canonicalVisibleRowCount = max(0, canonicalVisibleRowCount)
        self.defaultPresentedRowCount = max(0, min(defaultPresentedRowCount, self.canonicalVisibleRowCount))
    }

    public static let zero = AgentTranscriptProjectionCounts()
}

package struct AgentToolResultProcessingMetrics: Equatable {
    package var jsonParseAttemptCount: Int
    package var jsonParseCacheHitCount: Int
    package var jsonParseCacheMissCount: Int
    package var jsonParseSuccessCount: Int
    package var jsonParseFailureCount: Int
    package var jsonParseByteCount: Int
    package var toolExecutionCacheHitCount: Int
    package var toolExecutionCacheMissCount: Int
    package var bashMetadataCacheHitCount: Int
    package var bashMetadataCacheMissCount: Int
    package var regexCaptureCallCount: Int

    package init(
        jsonParseAttemptCount: Int = 0,
        jsonParseCacheHitCount: Int = 0,
        jsonParseCacheMissCount: Int = 0,
        jsonParseSuccessCount: Int = 0,
        jsonParseFailureCount: Int = 0,
        jsonParseByteCount: Int = 0,
        toolExecutionCacheHitCount: Int = 0,
        toolExecutionCacheMissCount: Int = 0,
        bashMetadataCacheHitCount: Int = 0,
        bashMetadataCacheMissCount: Int = 0,
        regexCaptureCallCount: Int = 0
    ) {
        self.jsonParseAttemptCount = jsonParseAttemptCount
        self.jsonParseCacheHitCount = jsonParseCacheHitCount
        self.jsonParseCacheMissCount = jsonParseCacheMissCount
        self.jsonParseSuccessCount = jsonParseSuccessCount
        self.jsonParseFailureCount = jsonParseFailureCount
        self.jsonParseByteCount = jsonParseByteCount
        self.toolExecutionCacheHitCount = toolExecutionCacheHitCount
        self.toolExecutionCacheMissCount = toolExecutionCacheMissCount
        self.bashMetadataCacheHitCount = bashMetadataCacheHitCount
        self.bashMetadataCacheMissCount = bashMetadataCacheMissCount
        self.regexCaptureCallCount = regexCaptureCallCount
    }

    package static let zero = AgentToolResultProcessingMetrics()

    package mutating func add(_ other: AgentToolResultProcessingMetrics) {
        jsonParseAttemptCount += other.jsonParseAttemptCount
        jsonParseCacheHitCount += other.jsonParseCacheHitCount
        jsonParseCacheMissCount += other.jsonParseCacheMissCount
        jsonParseSuccessCount += other.jsonParseSuccessCount
        jsonParseFailureCount += other.jsonParseFailureCount
        jsonParseByteCount += other.jsonParseByteCount
        toolExecutionCacheHitCount += other.toolExecutionCacheHitCount
        toolExecutionCacheMissCount += other.toolExecutionCacheMissCount
        bashMetadataCacheHitCount += other.bashMetadataCacheHitCount
        bashMetadataCacheMissCount += other.bashMetadataCacheMissCount
        regexCaptureCallCount += other.regexCaptureCallCount
    }
}

package struct AgentTranscriptPerformanceSnapshot: Equatable {
    package var projectionBuildCount: Int
    package var projectionPublishCount: Int
    package var lastProjectionBuildDurationMS: Double?
    package var maxProjectionBuildDurationMS: Double?
    package var lastColdLoadProjectionBuildDurationMS: Double?
    package var refreshRequestCount: Int
    package var refreshCoalescedCount: Int
    package var refreshImmediateCount: Int
    package var lastRefreshTotalDurationMS: Double?
    package var maxRefreshTotalDurationMS: Double?
    package var lastImportDurationMS: Double?
    package var maxImportDurationMS: Double?
    package var incrementalImportAttemptCount: Int
    package var incrementalImportSuccessCount: Int
    package var incrementalImportFallbackCount: Int
    package var frontierReuseAttemptCount: Int
    package var frontierReuseSuccessCount: Int
    package var frontierReuseFallbackCount: Int
    package var lastIncrementalImportDurationMS: Double?
    package var maxIncrementalImportDurationMS: Double?
    package var lastPayloadCaptureDurationMS: Double?
    package var maxPayloadCaptureDurationMS: Double?
    package var lastSanitizeDurationMS: Double?
    package var maxSanitizeDurationMS: Double?
    package var sanitizeReuseAttemptCount: Int
    package var sanitizeReuseSuccessCount: Int
    package var sanitizeReuseFallbackCount: Int
    package var projectionReuseAttemptCount: Int
    package var projectionReuseSuccessCount: Int
    package var projectionReuseFallbackCount: Int
    package var lastSourceItemCount: Int?
    package var lastPayloadCaptureScannedItemCount: Int?
    package var lastSanitizedActivityCount: Int?
    package var lastSanitizeReusedTurnCount: Int?
    package var lastProjectionReusedTurnCount: Int?
    package var retainedRawPayloadEntryCount: Int
    package var retainedRawPayloadTotalBytes: Int
    package var lastToolProcessingMetrics: AgentToolResultProcessingMetrics
    package var cumulativeToolProcessingMetrics: AgentToolResultProcessingMetrics

    package init(
        projectionBuildCount: Int = 0,
        projectionPublishCount: Int = 0,
        lastProjectionBuildDurationMS: Double? = nil,
        maxProjectionBuildDurationMS: Double? = nil,
        lastColdLoadProjectionBuildDurationMS: Double? = nil,
        refreshRequestCount: Int = 0,
        refreshCoalescedCount: Int = 0,
        refreshImmediateCount: Int = 0,
        lastRefreshTotalDurationMS: Double? = nil,
        maxRefreshTotalDurationMS: Double? = nil,
        lastImportDurationMS: Double? = nil,
        maxImportDurationMS: Double? = nil,
        incrementalImportAttemptCount: Int = 0,
        incrementalImportSuccessCount: Int = 0,
        incrementalImportFallbackCount: Int = 0,
        frontierReuseAttemptCount: Int = 0,
        frontierReuseSuccessCount: Int = 0,
        frontierReuseFallbackCount: Int = 0,
        lastIncrementalImportDurationMS: Double? = nil,
        maxIncrementalImportDurationMS: Double? = nil,
        lastPayloadCaptureDurationMS: Double? = nil,
        maxPayloadCaptureDurationMS: Double? = nil,
        lastSanitizeDurationMS: Double? = nil,
        maxSanitizeDurationMS: Double? = nil,
        sanitizeReuseAttemptCount: Int = 0,
        sanitizeReuseSuccessCount: Int = 0,
        sanitizeReuseFallbackCount: Int = 0,
        projectionReuseAttemptCount: Int = 0,
        projectionReuseSuccessCount: Int = 0,
        projectionReuseFallbackCount: Int = 0,
        lastSourceItemCount: Int? = nil,
        lastPayloadCaptureScannedItemCount: Int? = nil,
        lastSanitizedActivityCount: Int? = nil,
        lastSanitizeReusedTurnCount: Int? = nil,
        lastProjectionReusedTurnCount: Int? = nil,
        retainedRawPayloadEntryCount: Int = 0,
        retainedRawPayloadTotalBytes: Int = 0,
        lastToolProcessingMetrics: AgentToolResultProcessingMetrics = .zero,
        cumulativeToolProcessingMetrics: AgentToolResultProcessingMetrics = .zero
    ) {
        self.projectionBuildCount = projectionBuildCount
        self.projectionPublishCount = projectionPublishCount
        self.lastProjectionBuildDurationMS = lastProjectionBuildDurationMS
        self.maxProjectionBuildDurationMS = maxProjectionBuildDurationMS
        self.lastColdLoadProjectionBuildDurationMS = lastColdLoadProjectionBuildDurationMS
        self.refreshRequestCount = refreshRequestCount
        self.refreshCoalescedCount = refreshCoalescedCount
        self.refreshImmediateCount = refreshImmediateCount
        self.lastRefreshTotalDurationMS = lastRefreshTotalDurationMS
        self.maxRefreshTotalDurationMS = maxRefreshTotalDurationMS
        self.lastImportDurationMS = lastImportDurationMS
        self.maxImportDurationMS = maxImportDurationMS
        self.incrementalImportAttemptCount = incrementalImportAttemptCount
        self.incrementalImportSuccessCount = incrementalImportSuccessCount
        self.incrementalImportFallbackCount = incrementalImportFallbackCount
        self.frontierReuseAttemptCount = frontierReuseAttemptCount
        self.frontierReuseSuccessCount = frontierReuseSuccessCount
        self.frontierReuseFallbackCount = frontierReuseFallbackCount
        self.lastIncrementalImportDurationMS = lastIncrementalImportDurationMS
        self.maxIncrementalImportDurationMS = maxIncrementalImportDurationMS
        self.lastPayloadCaptureDurationMS = lastPayloadCaptureDurationMS
        self.maxPayloadCaptureDurationMS = maxPayloadCaptureDurationMS
        self.lastSanitizeDurationMS = lastSanitizeDurationMS
        self.maxSanitizeDurationMS = maxSanitizeDurationMS
        self.sanitizeReuseAttemptCount = sanitizeReuseAttemptCount
        self.sanitizeReuseSuccessCount = sanitizeReuseSuccessCount
        self.sanitizeReuseFallbackCount = sanitizeReuseFallbackCount
        self.projectionReuseAttemptCount = projectionReuseAttemptCount
        self.projectionReuseSuccessCount = projectionReuseSuccessCount
        self.projectionReuseFallbackCount = projectionReuseFallbackCount
        self.lastSourceItemCount = lastSourceItemCount
        self.lastPayloadCaptureScannedItemCount = lastPayloadCaptureScannedItemCount
        self.lastSanitizedActivityCount = lastSanitizedActivityCount
        self.lastSanitizeReusedTurnCount = lastSanitizeReusedTurnCount
        self.lastProjectionReusedTurnCount = lastProjectionReusedTurnCount
        self.retainedRawPayloadEntryCount = retainedRawPayloadEntryCount
        self.retainedRawPayloadTotalBytes = retainedRawPayloadTotalBytes
        self.lastToolProcessingMetrics = lastToolProcessingMetrics
        self.cumulativeToolProcessingMetrics = cumulativeToolProcessingMetrics
    }

    package static let empty = AgentTranscriptPerformanceSnapshot()
}

package struct AgentTranscriptAnalyticsSnapshot: Equatable {
    package var observedReadFiles: Set<String>
    package var latestWorkspaceContextItem: AgentChatItem?
    package var latestManageSelectionItem: AgentChatItem?
    package var latestContextBuilderItem: AgentChatItem?
    package let estimatedTranscriptTokens: Int?
    package var selectedAgent: AgentProviderKind?
    /// Exact input to the estimate, available when built from a transcript.
    let transcriptCharacterCount: Int?

    package init(
        observedReadFiles: Set<String> = [],
        latestWorkspaceContextItem: AgentChatItem? = nil,
        latestManageSelectionItem: AgentChatItem? = nil,
        latestContextBuilderItem: AgentChatItem? = nil,
        estimatedTranscriptTokens: Int? = nil,
        selectedAgent: AgentProviderKind? = nil,
        transcriptCharacterCount: Int? = nil
    ) {
        self.observedReadFiles = observedReadFiles
        self.latestWorkspaceContextItem = latestWorkspaceContextItem
        self.latestManageSelectionItem = latestManageSelectionItem
        self.latestContextBuilderItem = latestContextBuilderItem
        self.estimatedTranscriptTokens = if let transcriptCharacterCount {
            transcriptCharacterCount > 0 ? transcriptCharacterCount / 4 : nil
        } else {
            estimatedTranscriptTokens
        }
        self.selectedAgent = selectedAgent
        self.transcriptCharacterCount = transcriptCharacterCount
    }
}
