import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptShared

// MARK: - Agent Chat Item Types

/// The type/category of an agent chat item
public enum AgentChatItemKind: String, Codable, Sendable {
    case user
    case assistant
    case assistantInline
    case toolCall
    case toolResult
    case system
    case error
    case thinking
}

public struct AgentMessageRuntimeFooter: Equatable, Sendable {
    public let itemID: UUID
    public let anchorDate: Date
    public let completedDate: Date?
    public let statusText: String

    public init(
        itemID: UUID,
        anchorDate: Date,
        completedDate: Date?,
        statusText: String
    ) {
        self.itemID = itemID
        self.anchorDate = anchorDate
        self.completedDate = completedDate
        self.statusText = statusText
    }
}

public enum AgentRuntimeDurationFormatter {
    public static func string(from anchorDate: Date, to date: Date) -> String {
        string(totalSeconds: max(0, Int(date.timeIntervalSince(anchorDate))))
    }

    public static func string(totalSeconds: Int) -> String {
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes)m \(String(format: "%02d", seconds))s"
    }
}

public enum AgentDisplayableText {
    public static func hasDisplayableBody(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            isDisplayableScalar(scalar)
        }
    }

    private static func isDisplayableScalar(_ scalar: UnicodeScalar) -> Bool {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) {
            return false
        }
        if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.illegalCharacters.contains(scalar) {
            return false
        }
        if isInvisibleFormatScalar(scalar) {
            return false
        }
        return true
    }

    private static func isInvisibleFormatScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x00AD, // SOFT HYPHEN
             0x034F, // COMBINING GRAPHEME JOINER
             0x061C, // ARABIC LETTER MARK
             0x2800, // BRAILLE PATTERN BLANK
             0x3164, // HANGUL FILLER
             0x115F ... 0x1160,
             0x17B4 ... 0x17B5,
             0x180E, // MONGOLIAN VOWEL SEPARATOR
             0x200B ... 0x200F,
             0x202A ... 0x202E,
             0x2060 ... 0x206F,
             0xFE00 ... 0xFE0F,
             0xFEFF,
             0xFFA0, // HALFWIDTH HANGUL FILLER
             0xFFF9 ... 0xFFFB,
             0x1BCA0 ... 0x1BCA3,
             0x1D173 ... 0x1D17A,
             0xE0000 ... 0xE0FFF:
            true
        default:
            false
        }
    }
}

// MARK: - Delegation Decision Metadata

/// Ordered app-authored notices, retaining the exact provider text for each decision.
public struct AgentDelegationDecisionBatch: Codable, Sendable, Equatable {
    package struct Decision: Codable, Equatable {
        package let outcome: String
        package let targetSessionID: UUID?
        package let text: String

        package init(
            outcome: String,
            targetSessionID: UUID?,
            text: String
        ) {
            self.outcome = outcome
            self.targetSessionID = targetSessionID
            self.text = text
        }
    }

    package let decisions: [Decision]

    package init(decisions: [Decision]) {
        self.decisions = decisions
    }

    package var text: String {
        decisions.map(\.text).joined(separator: "\n")
    }
}

// MARK: - Codex Goal Mode Metadata

public struct AgentCodexGoalModeMetadata: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, Equatable {
        case setObjective
        case show
        case pause
        case resume
        case clear
    }

    public let action: Action

    public init(action: Action) {
        self.action = action
    }
}

// MARK: - Cross-Session Attribution

/// Provenance for a user row that was delivered by another Agent session through a user-granted
/// oversight link (`agent_session_link.send`).
///
/// It is metadata only: the row's `text` stays exactly what the sending session wrote, so the
/// message reads identically whether it arrived locally or across a link. The badge and the
/// provider envelope are both derived from this value rather than from parsing the text.
///
/// Every field is additive and optional at the persistence boundary, so sessions written before
/// oversight existed decode with `nil` and sessions written after it remain readable by a build
/// that does not know the key.
public struct AgentCrossSessionAttribution: Codable, Sendable, Equatable, Hashable {
    /// Persistent session ID of the session that sent this message.
    public let sourceSessionID: UUID
    /// Display name of the sending session at delivery time. Never re-resolved: the badge must keep
    /// showing who sent it even after that session is renamed or closed.
    public let sourceName: String?
    /// The exact oversight link that authorized the delivery. Retained for auditability; it is never
    /// treated as live authority, which ends with the link.
    public let linkID: UUID

    public init(sourceSessionID: UUID, sourceName: String?, linkID: UUID) {
        self.sourceSessionID = sourceSessionID
        self.sourceName = sourceName
        self.linkID = linkID
    }
}

// MARK: - Agent Chat Item

package enum AgentToolArgumentPersistencePolicy {
    package static func sanitizedArgsJSON(toolName: String?, argsJSON: String?) -> String? {
        guard let argsJSON else { return nil }
        guard isOracleSendTool(toolName) else { return argsJSON }
        return OracleAttachmentContract.redactingArgsJSON(argsJSON)
    }

    /// Whether the tool name resolves to an Oracle send, using the canonical MCP
    /// name resolver plus a fail-closed suffix check for server prefixes the resolver does
    /// not own.
    private static func isOracleSendTool(_ toolName: String?) -> Bool {
        guard let toolName else { return false }
        let oracleTools = OracleAttachmentContract.oracleToolNames
        if let canonical = RepoPromptToolNameResolver.canonicalRepoPromptToolName(toolName), oracleTools.contains(canonical) {
            return true
        }
        let lowered = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return oracleTools.contains { name in
            lowered == name
                || lowered.hasSuffix("__\(name)")
                || lowered.hasSuffix(":\(name)")
                || lowered.hasSuffix(".\(name)")
        }
    }
}

/// A single item in an agent chat transcript (user message, assistant message, tool call, etc.)
public struct AgentChatItem: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public var kind: AgentChatItemKind

    /// Human-readable text shown in bubbles (for user/assistant/system/error kinds)
    public var text: String

    public var attachments: [AgentFileAttachment]

    /// Tagged file attachments (@ mentioned files) for this user turn
    public var taggedFileAttachments: [AgentTaggedFileAttachment]

    /// Tool metadata (for toolCall/toolResult kinds)
    public var toolName: String? {
        didSet {
            toolName = AgentToolNamePolicy.accepted(toolName)
            toolArgsJSON = AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
                toolName: toolName,
                argsJSON: toolArgsJSON
            )
        }
    }

    public var toolInvocationID: UUID?
    public var toolArgsJSON: String? {
        didSet {
            toolArgsJSON = AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
                toolName: toolName,
                argsJSON: toolArgsJSON
            )
        }
    }

    public var toolResultJSON: String? // Tool execution result JSON (for toolResult kind)
    public var toolIsError: Bool?

    /// Optional reasoning text (for models with extended thinking)
    public var reasoning: String?

    /// Sequence index for ordering within a session
    public var sequenceIndex: Int

    /// Whether this item is still being streamed (for partial updates)
    public var isStreaming: Bool

    /// Workflow used for this user message (nil for non-workflow messages)
    public var workflow: AgentWorkflowDefinition?

    /// Codex goal-mode metadata for user bubbles that represent `/goal` control-plane actions.
    public var codexGoalMode: AgentCodexGoalModeMetadata?

    /// True for local control-plane echoes that should display in chat but are not provider-backed user turns.
    public var isLocalControlPlaneEcho: Bool

    /// Positive retained composer authorship; absent means other or unknown.
    public var userInputOrigin: AgentUserInputOrigin?

    /// App-authored presentation metadata; never inferred from the row text.
    public var delegationDecisionBatch: AgentDelegationDecisionBatch?

    /// Set on attributed user deliveries and fixed-text system control rows.
    public var crossSessionAttribution: AgentCrossSessionAttribution?
    public var externalInputMetadata: AgentExternalInputMetadata?
    public var hasNonLocalProvenance: Bool {
        crossSessionAttribution != nil || externalInputMetadata != nil
    }

    /// Exact provider payload of an attributed user turn. It is never shown as the bubble text;
    /// ACP interrupted-turn replay uses it instead of impersonating the lane user's own words.
    public var dispatchedProviderText: String?

    /// Set only on the `.system` lane-update row of an accepted automatic wake.
    ///
    /// Local presentation only. `text` stays the generic canonical marker, which is what provider
    /// replay and every cross-session projection emit; this is the extra detail the person reading
    /// their own transcript gets, and nothing else.
    public var laneUpdateDisplayAttribution: AgentLaneUpdateDisplayAttribution?

    /// Typed recovery record for a `.system` provider-thread recovery notice.
    ///
    /// `text` remains the user-facing notice; this record carries the structured transition
    /// (reason, outcome, thread IDs) so the summary contract can keep it inspectable after
    /// retention drops the row.
    public var recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic?

    /// Host-certified membership of this exact source row. Never inferred from model text.
    public var quietCheckInWakeID: UUID?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: AgentChatItemKind,
        text: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        toolName: String? = nil,
        toolInvocationID: UUID? = nil,
        toolArgsJSON: String? = nil,
        toolResultJSON: String? = nil,
        toolIsError: Bool? = nil,
        reasoning: String? = nil,
        sequenceIndex: Int = 0,
        isStreaming: Bool = false,
        workflow: AgentWorkflowDefinition? = nil,
        codexGoalMode: AgentCodexGoalModeMetadata? = nil,
        isLocalControlPlaneEcho: Bool = false,
        userInputOrigin: AgentUserInputOrigin? = nil,
        delegationDecisionBatch: AgentDelegationDecisionBatch? = nil,
        crossSessionAttribution: AgentCrossSessionAttribution? = nil,
        externalInputMetadata: AgentExternalInputMetadata? = nil,
        dispatchedProviderText: String? = nil,
        laneUpdateDisplayAttribution: AgentLaneUpdateDisplayAttribution? = nil,
        recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic? = nil,
        quietCheckInWakeID: UUID? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.text = text
        self.attachments = attachments
        self.taggedFileAttachments = taggedFileAttachments
        self.toolName = AgentToolNamePolicy.accepted(toolName)
        self.toolInvocationID = toolInvocationID
        self.toolArgsJSON = AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
            toolName: self.toolName,
            argsJSON: toolArgsJSON
        )
        self.toolResultJSON = toolResultJSON
        self.toolIsError = toolIsError
        self.reasoning = reasoning
        self.sequenceIndex = sequenceIndex
        self.isStreaming = isStreaming
        self.workflow = workflow
        self.codexGoalMode = codexGoalMode
        self.isLocalControlPlaneEcho = isLocalControlPlaneEcho
        self.userInputOrigin = userInputOrigin
        self.delegationDecisionBatch = delegationDecisionBatch
        self.crossSessionAttribution = crossSessionAttribution
        self.externalInputMetadata = externalInputMetadata
        self.dispatchedProviderText = dispatchedProviderText
        self.laneUpdateDisplayAttribution = laneUpdateDisplayAttribution?.validated
        self.recoveryDiagnostic = recoveryDiagnostic
        self.quietCheckInWakeID = quietCheckInWakeID
    }

    public var hasDisplayableAssistantBody: Bool {
        guard kind == .assistant || kind == .assistantInline else { return false }
        return AgentDisplayableText.hasDisplayableBody(text)
    }

    // MARK: - Codable (backwards-compatible decoding for new fields)

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, kind, text, attachments, taggedFileAttachments
        case toolName, toolInvocationID, toolArgsJSON, toolResultJSON, toolIsError
        case reasoning, sequenceIndex, isStreaming, workflow, codexGoalMode, isLocalControlPlaneEcho
        case userInputOrigin
        case delegationDecisionBatch
        case crossSessionAttribution
        case externalInputMetadata
        case dispatchedProviderText
        case laneUpdateDisplayAttribution
        case recoveryDiagnostic
        case quietCheckInWakeID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        kind = try c.decode(AgentChatItemKind.self, forKey: .kind)
        text = try c.decode(String.self, forKey: .text)
        attachments = try c.decodeIfPresent([AgentFileAttachment].self, forKey: .attachments) ?? []
        taggedFileAttachments = try c.decodeIfPresent([AgentTaggedFileAttachment].self, forKey: .taggedFileAttachments) ?? []
        toolName = try AgentToolNamePolicy.accepted(c.decodeIfPresent(String.self, forKey: .toolName))
        toolInvocationID = try c.decodeIfPresent(UUID.self, forKey: .toolInvocationID)
        toolArgsJSON = try AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
            toolName: toolName,
            argsJSON: c.decodeIfPresent(String.self, forKey: .toolArgsJSON)
        )
        toolResultJSON = try c.decodeIfPresent(String.self, forKey: .toolResultJSON)
        toolIsError = try c.decodeIfPresent(Bool.self, forKey: .toolIsError)
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        sequenceIndex = try c.decode(Int.self, forKey: .sequenceIndex)
        isStreaming = try c.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        workflow = try c.decodeIfPresent(AgentWorkflowDefinition.self, forKey: .workflow)
        codexGoalMode = try c.decodeIfPresent(AgentCodexGoalModeMetadata.self, forKey: .codexGoalMode)
        isLocalControlPlaneEcho = try c.decodeIfPresent(Bool.self, forKey: .isLocalControlPlaneEcho) ?? false
        userInputOrigin = AgentUserInputOrigin(rawValue: (try? c.decode(String.self, forKey: .userInputOrigin)) ?? "")
        delegationDecisionBatch = try? c.decodeIfPresent(AgentDelegationDecisionBatch.self, forKey: .delegationDecisionBatch)
        crossSessionAttribution = try c.decodeIfPresent(
            AgentCrossSessionAttribution.self,
            forKey: .crossSessionAttribution
        )
        externalInputMetadata = AgentExternalInputMetadata.decode(from: c, forKey: .externalInputMetadata)
        dispatchedProviderText = try c.decodeIfPresent(String.self, forKey: .dispatchedProviderText)
        // Lossy on purpose: a malformed local-display blob is dropped, never propagated as a decode
        // failure that would take the whole transcript row with it.
        laneUpdateDisplayAttribution = try c.decodeIfPresent(
            AgentLaneUpdateDisplayAttribution.self,
            forKey: .laneUpdateDisplayAttribution
        )?.validated
        recoveryDiagnostic = try c.decodeIfPresent(
            AgentTranscriptRecoveryDiagnostic.self,
            forKey: .recoveryDiagnostic
        )
        quietCheckInWakeID = try? c.decode(UUID.self, forKey: .quietCheckInWakeID)
    }

    // MARK: - Factory Methods

    public static func user(_ text: String, attachments: [AgentFileAttachment] = [], taggedFileAttachments: [AgentTaggedFileAttachment] = [], sequenceIndex: Int = 0, workflow: AgentWorkflowDefinition? = nil, codexGoalMode: AgentCodexGoalModeMetadata? = nil, isLocalControlPlaneEcho: Bool = false, userInputOrigin: AgentUserInputOrigin? = nil, crossSessionAttribution: AgentCrossSessionAttribution? = nil, externalInputMetadata: AgentExternalInputMetadata? = nil, dispatchedProviderText: String? = nil) -> AgentChatItem {
        AgentChatItem(kind: .user, text: text, attachments: attachments, taggedFileAttachments: taggedFileAttachments, sequenceIndex: sequenceIndex, workflow: workflow, codexGoalMode: codexGoalMode, isLocalControlPlaneEcho: isLocalControlPlaneEcho, userInputOrigin: userInputOrigin, crossSessionAttribution: crossSessionAttribution, externalInputMetadata: externalInputMetadata, dispatchedProviderText: dispatchedProviderText)
    }

    public static func assistant(_ text: String, reasoning: String? = nil, sequenceIndex: Int = 0, isStreaming: Bool = false) -> AgentChatItem {
        AgentChatItem(kind: .assistant, text: text, reasoning: reasoning, sequenceIndex: sequenceIndex, isStreaming: isStreaming)
    }

    public static func assistantInline(_ text: String, sequenceIndex: Int = 0) -> AgentChatItem {
        AgentChatItem(kind: .assistantInline, text: text, sequenceIndex: sequenceIndex)
    }

    public static func toolCall(name: String, invocationID: UUID? = nil, argsJSON: String?, sequenceIndex: Int = 0) -> AgentChatItem {
        let acceptedName = AgentToolNamePolicy.accepted(name)
        return AgentChatItem(
            kind: .toolCall,
            text: acceptedName.map { "Using tool: \($0)" } ?? "Using tool",
            toolName: acceptedName,
            toolInvocationID: invocationID,
            toolArgsJSON: argsJSON,
            sequenceIndex: sequenceIndex
        )
    }

    public static func toolResult(name: String, invocationID: UUID? = nil, argsJSON: String? = nil, resultJSON: String, isError: Bool? = nil, sequenceIndex: Int = 0) -> AgentChatItem {
        AgentChatItem(kind: .toolResult, text: resultJSON, toolName: name, toolInvocationID: invocationID, toolArgsJSON: argsJSON, toolResultJSON: resultJSON, toolIsError: isError, sequenceIndex: sequenceIndex)
    }

    public static func system(
        _ text: String,
        sequenceIndex: Int = 0,
        recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic? = nil
    ) -> AgentChatItem {
        var item = AgentChatItem(kind: .system, text: text, sequenceIndex: sequenceIndex)
        // The row is the identity authority: the diagnostic is re-keyed to it so any later
        // summary extraction can rebuild the same row ID in compacted projections.
        item.recoveryDiagnostic = recoveryDiagnostic.map { diagnostic in
            var aligned = diagnostic
            aligned.align(to: item.id, timestamp: item.timestamp, sequenceIndex: item.sequenceIndex)
            return aligned
        }
        return item
    }

    /// The visible provenance row for one accepted automatic lane-update turn.
    ///
    /// Keyed by the wake ID so a duplicate acceptance callback is idempotent by identity rather than
    /// by text matching, and stamped with the physical acceptance time so the row cannot claim the
    /// model was told something before it was.
    ///
    /// The `text` deliberately says nothing about *which* sessions changed: the target UUIDs, names,
    /// and previews are agent-facing payload that belongs in the provider envelope, not in the local
    /// user's transcript, and this string is what provider replay and every cross-session projection
    /// serialize. It is `.system` rather than `.user` because RepoPrompt started this turn and must
    /// not claim the user's authorship.
    ///
    /// `displayAttribution` is the local-only exception: bounded, sanitized lane labels derived from
    /// the immutable rendered batch, shown to the person reading their own transcript and stripped
    /// from everything that leaves this machine's session file. It is optional and defaulted so the
    /// generic row remains constructible — and truthful — without it.
    public static func laneUpdateAutoWake(
        wakeID: UUID,
        acceptedAt: Date,
        sequenceIndex: Int = 0,
        displayAttribution: AgentLaneUpdateDisplayAttribution? = nil
    ) -> AgentChatItem {
        AgentChatItem(
            id: wakeID,
            timestamp: acceptedAt,
            kind: .system,
            text: AgentLaneUpdateDisplayAttribution.canonicalSystemText,
            sequenceIndex: sequenceIndex,
            laneUpdateDisplayAttribution: displayAttribution
        )
    }

    /// Fixed provider-replay text of an overseer compaction request row. It names no session and
    /// carries no observer-derived bytes, because system rows are replayed verbatim to providers.
    public static let overseerCompactionRequestText =
        "Context compaction was requested by an overseeing session."

    /// Fixed text of the note appended when an ACP provider accepts `/compact` and ends the command
    /// turn instantly with no output — the signature of a fire-and-forget slash command whose
    /// compaction keeps running in the provider's background, where the session's next prompt
    /// cancels it.
    public static let acpBackgroundCompactionNoteText =
        "The provider accepted the compaction; it may still be running in the background — sending "
            + "a message to this session in the next ~60–90 s can cancel it. Overseer messages and "
            + "automatic wakes are held until then."

    /// The visible provenance row for one overseer-requested context compaction.
    ///
    /// `.system`, never `.user`: RepoPrompt issued the provider command, not the target's user, and no
    /// `/compact` user message is fabricated. The observer's identity travels only in the typed
    /// `crossSessionAttribution`, which is local display metadata and never enters provider replay or
    /// the cross-session `read` projection (that classifies `.user` rows only). The row records the
    /// *request*; whether the compaction started or finished is told by the run's own rows.
    public static func overseerCompactionRequest(
        attribution: AgentCrossSessionAttribution,
        sequenceIndex: Int
    ) -> AgentChatItem {
        AgentChatItem(
            kind: .system,
            text: overseerCompactionRequestText,
            sequenceIndex: sequenceIndex,
            crossSessionAttribution: attribution
        )
    }

    /// Fixed replay-safe provenance. The continuation note remains only in the attempt record.
    public static func selfCompactionRequest(sequenceIndex: Int) -> AgentChatItem {
        AgentChatItem(
            kind: .system,
            text: "Context compaction was requested by this session.",
            sequenceIndex: sequenceIndex
        )
    }

    /// Fixed replay-safe cancellation text. The retained recovery note is not interpolated here.
    public static func selfCompactionCancelled(sequenceIndex: Int) -> AgentChatItem {
        AgentChatItem(
            kind: .system,
            text: "Scheduled self-compaction was cancelled before it reached the provider.",
            sequenceIndex: sequenceIndex
        )
    }

    /// Fixed replay-safe failure text; no note bytes or provider error are interpolated.
    public static func selfCompactionCouldNotStart(sequenceIndex: Int) -> AgentChatItem {
        AgentChatItem(
            kind: .system,
            text: "Self-compaction could not start. The continuation note was retained for recovery.",
            sequenceIndex: sequenceIndex
        )
    }

    /// Fixed replay-safe text for unverified completion: an ACP settle that never saw a vouched
    /// context drop, or a native command that outlived its deadline.
    /// The session resumes when completion is confirmed or on the next ordinary send;
    /// the continuation note is not interpolated here.
    public static func selfCompactionCompletionUnverified(sequenceIndex: Int) -> AgentChatItem {
        AgentChatItem(
            kind: .system,
            text: "Compaction is not confirmed yet. The session resumes when it is, or with your next message.",
            sequenceIndex: sequenceIndex
        )
    }

    /// Fixed replay-safe provenance; the provider input, not this row, contains the note.
    public static func selfCompactionNoteRestored(sequenceIndex: Int) -> AgentChatItem {
        AgentChatItem(
            kind: .system,
            text: "A continuation note from before compaction was restored to this session.",
            sequenceIndex: sequenceIndex
        )
    }

    /// Provider-replay-safe fact row: the overseer's name remains typed display metadata only.
    public static let overseerRunStoppedText = "Run stopped by an overseeing session."

    public static func overseerRunStopped(
        stopID: UUID,
        stoppedAt: Date,
        attribution: AgentCrossSessionAttribution,
        sequenceIndex: Int
    ) -> AgentChatItem {
        AgentChatItem(
            id: stopID,
            timestamp: stoppedAt,
            kind: .system,
            text: overseerRunStoppedText,
            sequenceIndex: sequenceIndex,
            crossSessionAttribution: attribution
        )
    }

    public static func error(_ text: String, sequenceIndex: Int = 0) -> AgentChatItem {
        AgentChatItem(kind: .error, text: text, sequenceIndex: sequenceIndex)
    }

    public static func thinking(_ text: String, sequenceIndex: Int = 0) -> AgentChatItem {
        AgentChatItem(kind: .thinking, text: text, sequenceIndex: sequenceIndex)
    }
}

package extension AgentChatItem {
    func replacingID(_ newID: UUID) -> AgentChatItem {
        AgentChatItem(
            id: newID,
            timestamp: timestamp,
            kind: kind,
            text: text,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            toolName: toolName,
            toolInvocationID: toolInvocationID,
            toolArgsJSON: toolArgsJSON,
            toolResultJSON: toolResultJSON,
            toolIsError: toolIsError,
            reasoning: reasoning,
            sequenceIndex: sequenceIndex,
            isStreaming: isStreaming,
            workflow: workflow,
            codexGoalMode: codexGoalMode,
            isLocalControlPlaneEcho: isLocalControlPlaneEcho,
            userInputOrigin: userInputOrigin,
            delegationDecisionBatch: delegationDecisionBatch,
            crossSessionAttribution: crossSessionAttribution,
            externalInputMetadata: externalInputMetadata,
            dispatchedProviderText: dispatchedProviderText,
            laneUpdateDisplayAttribution: laneUpdateDisplayAttribution,
            quietCheckInWakeID: newID == id ? quietCheckInWakeID : nil
        )
    }
}

/// A positive authorship mark on retained local rows, never an external MCP field.
public enum AgentUserInputOrigin: String, Codable, Sendable, Equatable {
    case localComposer
}

/// App-owned provenance for noncomposer local client input. Labels are display data, not caller identity.
public struct AgentExternalInputMetadata: Codable, Sendable, Equatable, Hashable {
    public enum Origin: String, Codable, Sendable {
        case externalClient, agentsMap, mcpResident, unknownExternal
    }

    public let origin: Origin
    public let clientLabel: String?
    public let context: String?

    public init(origin: Origin, clientLabel: String? = nil, context: String? = nil) {
        self.origin = origin
        self.clientLabel = clientLabel.flatMap { ExternalClientSend.isValidLabel($0) ? $0 : nil }
        self.context = context.flatMap { ExternalClientSend.isValidContext($0) ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey { case origin, clientLabel, context }

    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            origin: (try? box.decode(Origin.self, forKey: .origin)) ?? .unknownExternal,
            clientLabel: try? box.decode(String.self, forKey: .clientLabel),
            context: try? box.decode(String.self, forKey: .context)
        )
    }

    static func decode<Key: CodingKey>(from box: KeyedDecodingContainer<Key>, forKey key: Key) -> Self? {
        guard box.contains(key) else { return nil }
        // A present but malformed value (including explicit null) must not erase provenance.
        return (try? box.decode(Self.self, forKey: key)) ?? Self(origin: .unknownExternal)
    }
}

// MARK: - Persistence Model

/// Persisted version of AgentChatItem for storage
public struct AgentChatItemPersist: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public var kind: AgentChatItemKind
    public var text: String
    public var attachments: [AgentFileAttachment]
    public var taggedFileAttachments: [AgentTaggedFileAttachment]
    public var toolName: String? {
        didSet {
            toolName = AgentToolNamePolicy.accepted(toolName)
            toolArgsJSON = AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
                toolName: toolName,
                argsJSON: toolArgsJSON
            )
        }
    }

    public var toolInvocationID: UUID?
    public var toolArgsJSON: String? {
        didSet {
            toolArgsJSON = AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
                toolName: toolName,
                argsJSON: toolArgsJSON
            )
        }
    }

    public var toolResultJSON: String?
    public var toolIsError: Bool?
    public var toolResultStatus: String?
    public var reasoning: String?
    public var sequenceIndex: Int
    public var workflow: AgentWorkflowDefinition?
    public var codexGoalMode: AgentCodexGoalModeMetadata?
    public var isLocalControlPlaneEcho: Bool
    public var userInputOrigin: AgentUserInputOrigin?
    public var delegationDecisionBatch: AgentDelegationDecisionBatch?
    public var crossSessionAttribution: AgentCrossSessionAttribution?
    public var externalInputMetadata: AgentExternalInputMetadata?
    public var hasNonLocalProvenance: Bool {
        crossSessionAttribution != nil || externalInputMetadata != nil
    }

    public var dispatchedProviderText: String?
    /// Local-display lane labels for an accepted lane-update row. Persisted with the session file
    /// and nowhere else; see `AgentLaneUpdateDisplayAttribution`.
    public var laneUpdateDisplayAttribution: AgentLaneUpdateDisplayAttribution?
    /// Typed recovery record for a `.system` recovery notice row; bounded, payload-free.
    public var recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic?

    /// Host-certified membership of this exact source row. Never inferred from model text.
    public var quietCheckInWakeID: UUID?

    public init(from item: AgentChatItem, sanitizeToolResults: Bool = true) {
        id = item.id
        timestamp = item.timestamp
        kind = item.kind
        attachments = item.attachments
        taggedFileAttachments = item.taggedFileAttachments
        toolName = AgentToolNamePolicy.accepted(item.toolName)
        toolInvocationID = item.toolInvocationID
        let copiedToolArgs = sanitizeToolResults && (item.kind == .toolCall || item.kind == .toolResult) ? nil : item.toolArgsJSON
        toolArgsJSON = AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
            toolName: toolName,
            argsJSON: copiedToolArgs
        )
        reasoning = item.reasoning
        sequenceIndex = item.sequenceIndex
        workflow = item.workflow
        codexGoalMode = item.codexGoalMode
        isLocalControlPlaneEcho = item.isLocalControlPlaneEcho
        userInputOrigin = item.userInputOrigin
        delegationDecisionBatch = item.delegationDecisionBatch
        crossSessionAttribution = item.crossSessionAttribution
        externalInputMetadata = item.externalInputMetadata
        dispatchedProviderText = item.dispatchedProviderText
        laneUpdateDisplayAttribution = item.laneUpdateDisplayAttribution?.validated
        recoveryDiagnostic = item.recoveryDiagnostic
        quietCheckInWakeID = item.quietCheckInWakeID
        toolResultStatus = nil

        if sanitizeToolResults, item.kind == .toolResult {
            let persistedSummary = AgentToolResultPersistencePolicy.persistedToolResultSummary(for: item)
            let statusWord = persistedSummary?.statusWord
                ?? AgentTranscriptToolStatusSemantics.persistedStatusWord(
                    from: AgentTranscriptToolNormalizer.status(for: item)
                )
            let minimalJSON = persistedSummary?.resultJSON
                ?? AgentToolResultPersistencePolicy.minimalResultJSON(
                    statusWord: statusWord,
                    normalizedToolName: AgentToolResultPersistencePolicy.normalizedToolName(item.toolName),
                    summaryText: AgentToolResultPersistencePolicy.storageSafeSummaryText(
                        toolName: item.toolName,
                        status: AgentTranscriptToolNormalizer.status(for: item)
                    )
                )
            toolResultStatus = statusWord
            text = minimalJSON
            toolResultJSON = minimalJSON
            toolIsError = persistedSummary?.toolIsError ?? item.toolIsError
        } else if sanitizeToolResults, item.kind == .toolCall {
            text = AgentToolResultPersistencePolicy.sanitizedToolCallText(toolName: item.toolName)
            toolResultJSON = nil
            toolIsError = item.toolIsError
        } else {
            text = item.text
            toolResultJSON = item.toolResultJSON
            toolIsError = item.toolIsError
        }
    }

    public func toItem() -> AgentChatItem {
        let restoredResultJSON: String? = {
            guard kind == .toolResult else { return toolResultJSON }
            let trimmed = toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed?.isEmpty == false {
                return toolResultJSON
            }
            let status = Self.normalizedStatusWord(toolResultStatus)
                ?? Self.normalizedStatusWordFromError(toolIsError)
                ?? "unknown"
            return AgentToolResultPersistencePolicy.minimalResultJSON(
                statusWord: status,
                normalizedToolName: AgentToolResultPersistencePolicy.normalizedToolName(toolName)
            )
        }()
        let restoredText: String = {
            guard kind == .toolResult else { return text }
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty {
                return text
            }
            return restoredResultJSON ?? text
        }()
        return AgentChatItem(
            id: id,
            timestamp: timestamp,
            kind: kind,
            text: restoredText,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            toolName: toolName,
            toolInvocationID: toolInvocationID,
            toolArgsJSON: toolArgsJSON,
            toolResultJSON: restoredResultJSON,
            toolIsError: toolIsError,
            reasoning: reasoning,
            sequenceIndex: sequenceIndex,
            isStreaming: false,
            workflow: workflow,
            codexGoalMode: codexGoalMode,
            isLocalControlPlaneEcho: isLocalControlPlaneEcho,
            userInputOrigin: userInputOrigin,
            delegationDecisionBatch: delegationDecisionBatch,
            crossSessionAttribution: crossSessionAttribution,
            externalInputMetadata: externalInputMetadata,
            dispatchedProviderText: dispatchedProviderText,
            laneUpdateDisplayAttribution: laneUpdateDisplayAttribution,
            recoveryDiagnostic: recoveryDiagnostic,
            quietCheckInWakeID: quietCheckInWakeID
        )
    }

    private static func normalizedStatusWordFromError(_ toolIsError: Bool?) -> String? {
        guard let toolIsError else { return nil }
        return toolIsError ? "failed" : "success"
    }

    private static func normalizedStatusWord(_ raw: String?) -> String? {
        let normalized = AgentTranscriptToolStatusSemantics.normalizedStatusWord(raw)
        switch normalized {
        case "cancelled": return "failed"
        case "pending": return "running"
        default: return normalized
        }
    }

    package enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case kind
        case text
        case attachments
        case taggedFileAttachments
        case toolName
        case toolInvocationID
        case toolArgsJSON
        case toolResultJSON
        case toolIsError
        case toolResultStatus
        case reasoning
        case sequenceIndex
        case workflow
        case codexGoalMode
        case isLocalControlPlaneEcho
        case userInputOrigin
        case delegationDecisionBatch
        case crossSessionAttribution
        case externalInputMetadata
        case dispatchedProviderText
        case laneUpdateDisplayAttribution
        case recoveryDiagnostic
        case quietCheckInWakeID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        kind = try container.decode(AgentChatItemKind.self, forKey: .kind)
        text = try container.decode(String.self, forKey: .text)
        attachments = try container.decodeIfPresent([AgentFileAttachment].self, forKey: .attachments) ?? []
        taggedFileAttachments = try container.decodeIfPresent([AgentTaggedFileAttachment].self, forKey: .taggedFileAttachments) ?? []
        toolName = try AgentToolNamePolicy.accepted(container.decodeIfPresent(String.self, forKey: .toolName))
        toolInvocationID = try container.decodeIfPresent(UUID.self, forKey: .toolInvocationID)
        toolArgsJSON = try AgentToolArgumentPersistencePolicy.sanitizedArgsJSON(
            toolName: toolName,
            argsJSON: container.decodeIfPresent(String.self, forKey: .toolArgsJSON)
        )
        toolResultJSON = try container.decodeIfPresent(String.self, forKey: .toolResultJSON)
        toolIsError = try container.decodeIfPresent(Bool.self, forKey: .toolIsError)
        toolResultStatus = try container.decodeIfPresent(String.self, forKey: .toolResultStatus)
        reasoning = try container.decodeIfPresent(String.self, forKey: .reasoning)
        sequenceIndex = try container.decode(Int.self, forKey: .sequenceIndex)
        workflow = try container.decodeIfPresent(AgentWorkflowDefinition.self, forKey: .workflow)
        codexGoalMode = try container.decodeIfPresent(AgentCodexGoalModeMetadata.self, forKey: .codexGoalMode)
        isLocalControlPlaneEcho = try container.decodeIfPresent(Bool.self, forKey: .isLocalControlPlaneEcho) ?? false
        userInputOrigin = AgentUserInputOrigin(rawValue: (try? container.decode(String.self, forKey: .userInputOrigin)) ?? "")
        delegationDecisionBatch = try? container.decodeIfPresent(AgentDelegationDecisionBatch.self, forKey: .delegationDecisionBatch)
        crossSessionAttribution = try container.decodeIfPresent(
            AgentCrossSessionAttribution.self,
            forKey: .crossSessionAttribution
        )
        externalInputMetadata = AgentExternalInputMetadata.decode(from: container, forKey: .externalInputMetadata)
        dispatchedProviderText = try container.decodeIfPresent(String.self, forKey: .dispatchedProviderText)
        laneUpdateDisplayAttribution = try container.decodeIfPresent(
            AgentLaneUpdateDisplayAttribution.self,
            forKey: .laneUpdateDisplayAttribution
        )?.validated
        recoveryDiagnostic = try container.decodeIfPresent(
            AgentTranscriptRecoveryDiagnostic.self,
            forKey: .recoveryDiagnostic
        )
        quietCheckInWakeID = try? container.decode(UUID.self, forKey: .quietCheckInWakeID)
    }
}

// MARK: - Run State
