import Foundation
import RepoPromptDomainRuntime

/// A request belongs to one live endpoint incarnation and one originating run attempt.
/// Persisting this identity is evidence for recovery, never authority to dispatch after restore.
package struct AgentSelfCompactOwner: Codable, Equatable {
    package let windowID: Int
    package let workspaceID: UUID
    package let tabID: UUID
    package let sessionID: UUID
    package let persistentBindingGeneration: UUID
    package let bindingTransitionGeneration: UInt64
    package let runID: UUID
    package let runAttemptID: UUID

    package init(
        windowID: Int,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        persistentBindingGeneration: UUID,
        bindingTransitionGeneration: UInt64,
        runID: UUID,
        runAttemptID: UUID
    ) {
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.sessionID = sessionID
        self.persistentBindingGeneration = persistentBindingGeneration
        self.bindingTransitionGeneration = bindingTransitionGeneration
        self.runID = runID
        self.runAttemptID = runAttemptID
    }
}

package struct AgentSelfCompactAttempt: Codable, Equatable {
    package enum Phase: String, CaseIterable, Codable {
        case scheduled
        case compactDispatchPending
        case dispatchingCompact
        case awaitingCompactTurn
        case acpSettling
        case awaitingNoteBoundary
        case noteDispatchPending
        case dispatchingNote
        case parked
    }

    package let id: UUID
    package let idempotencyKey: String
    package let noteDigest: String
    package let note: String
    package let owner: AgentSelfCompactOwner?
    package let acceptedAt: Date
    package var phase: Phase
    package var compactDispatchStarted = false
    package var admittedSupport: AgentSessionLinkCompactSupport?
    package var compactProviderConversation: String?
    /// Host maintenance never has a continuation note to carry, including after restore.
    package var claudeOverflowHoldID: UUID?
    package var claudePostCompactTokens: Int?
    package var noteDispatchStarted = false
    package var noteWasPrepended: Bool?
    package var compactRunID: UUID?
    package var compactRunAttemptID: UUID?
    package var compactTurnSucceeded: Bool?
    /// Vouched occupancy captured before the compact command withdrew it. Runtime evidence for an
    /// ACP drop check; a restored attempt never dispatches from this figure.
    package var usedTokensBeforeCompact: Int?
    /// Set when compaction completion could not be verified: an ACP command turn that ended without
    /// a vouched drop, a native command that outlived its deadline, or runtime teardown before the
    /// command turn settled. The note stays parked until its live request confirms completion or
    /// ordinary input carries it. The persisted key predates the native cases.
    package var acpCompletionUnverified: Bool?

    package init(
        id: UUID = UUID(),
        idempotencyKey: String,
        note: String,
        owner: AgentSelfCompactOwner? = nil,
        acceptedAt: Date = Date(),
        phase: Phase = .scheduled
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        noteDigest = AgentSessionSelfCompactNotePolicy.digest(of: note)
        self.note = note
        self.owner = owner
        self.acceptedAt = acceptedAt
        self.phase = phase
    }

    /// A timeout releases the hold, not the request's ability to accept correlated confirmation.
    /// The live completion coordinator separately fences parked requests by its runtime binding.
    package var canAcceptCompactConfirmation: Bool {
        guard !noteDispatchStarted else { return false }
        switch phase {
        case .dispatchingCompact, .awaitingCompactTurn:
            return true
        case .parked:
            return acpCompletionUnverified == true
        default:
            return false
        }
    }

    package var isValid: Bool {
        guard case .valid = AgentSessionSelfCompactNotePolicy.validation(of: note, maximum: nil) else { return false }
        return AgentSessionSelfCompactNotePolicy.idempotencyKeyIsValid(idempotencyKey)
            && noteDigest == AgentSessionSelfCompactNotePolicy.digest(of: note)
    }
}

package struct AgentSelfCompactSettlement: Codable, Equatable {
    package enum Outcome: String, Codable {
        case noteAccepted
        case compacted
        case cancelled
        case failed
        case completionUnverified
        case deliveryUnknown
        case recoveryRequired
    }

    package enum NoteDelivery: String, Codable {
        case accepted
        case deliveryUnknown
        case notSent
        case parked
        case prepended
    }

    package let requestID: UUID?
    package let idempotencyKey: String?
    package let noteDigest: String?
    package let outcome: Outcome
    package let noteDelivery: NoteDelivery
    package let completionVerified: Bool
    package let settledAt: Date
    /// Present when explicit recovery is needed; never stored in a system-row text.
    package let recoveryNote: String?

    package static func recoveryRequired(from attempt: AgentSelfCompactAttempt, at date: Date = Date()) -> Self {
        // The dispatching phase is durably saved before transport, but the later attempted
        // marker is debounced. A crash after provider acceptance can restore that older record.
        let delivery: NoteDelivery = if attempt.noteDispatchStarted
            || attempt.phase == .dispatchingNote || attempt.phase == .parked
        {
            // An ordinary send can accept a parked note before its debounced attempt marker
            // or settlement is saved. The old parked snapshot cannot prove non-delivery.
            .deliveryUnknown
        } else {
            .notSent
        }
        return Self(
            requestID: attempt.id,
            idempotencyKey: attempt.idempotencyKey,
            noteDigest: attempt.noteDigest,
            outcome: .recoveryRequired,
            noteDelivery: delivery,
            completionVerified: false,
            settledAt: date,
            recoveryNote: attempt.claudeOverflowHoldID == nil ? attempt.note : nil
        )
    }

    package static func malformedRecovery(at date: Date = Date()) -> Self {
        Self(
            requestID: nil,
            idempotencyKey: nil,
            noteDigest: nil,
            outcome: .recoveryRequired,
            noteDelivery: .notSent,
            completionVerified: false,
            settledAt: date,
            recoveryNote: nil
        )
    }

    package var isValid: Bool {
        if let idempotencyKey {
            guard requestID != nil,
                  AgentSessionSelfCompactNotePolicy.idempotencyKeyIsValid(idempotencyKey),
                  let noteDigest, noteDigest.count == 64
            else { return false }
        }
        guard let recoveryNote else { return true }
        guard case .valid = AgentSessionSelfCompactNotePolicy.validation(of: recoveryNote, maximum: nil) else { return false }
        return noteDigest == nil || noteDigest == AgentSessionSelfCompactNotePolicy.digest(of: recoveryNote)
    }

    package init(
        requestID: UUID?,
        idempotencyKey: String?,
        noteDigest: String?,
        outcome: Outcome,
        noteDelivery: NoteDelivery,
        completionVerified: Bool,
        settledAt: Date,
        recoveryNote: String?
    ) {
        self.requestID = requestID
        self.idempotencyKey = idempotencyKey
        self.noteDigest = noteDigest
        self.outcome = outcome
        self.noteDelivery = noteDelivery
        self.completionVerified = completionVerified
        self.settledAt = settledAt
        self.recoveryNote = recoveryNote
    }
}

/// At most one active request and one latest settlement. Older keys may be reused by design.
package struct AgentSelfCompactState: Codable, Equatable {
    package static let currentVersion = 1
    private var version = currentVersion

    package enum Reservation: Equatable {
        case scheduled(AgentSelfCompactAttempt)
        case duplicate(UUID)
        case conflict
        case alreadyPending
        case invalidNote(AgentSessionSelfCompactNotePolicy.Validation)
        case invalidIdempotencyKey
    }

    package var active: AgentSelfCompactAttempt?
    package var latest: AgentSelfCompactSettlement?

    package init(active: AgentSelfCompactAttempt? = nil, latest: AgentSelfCompactSettlement? = nil) {
        self.active = active
        self.latest = latest
    }

    package enum CodingKeys: String, CodingKey {
        case version
        case active
        case latest
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Unknown self-compaction state version"
            )
        }
        active = try container.decodeIfPresent(AgentSelfCompactAttempt.self, forKey: .active)
        latest = try container.decodeIfPresent(AgentSelfCompactSettlement.self, forKey: .latest)
        guard active != nil || latest != nil,
              active?.isValid != false,
              latest?.isValid != false
        else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid self-compaction record")
            )
        }
    }

    package mutating func reserve(
        note: String,
        idempotencyKey: String,
        maximumNoteUTF8Bytes: Int,
        owner: AgentSelfCompactOwner? = nil,
        at date: Date = Date()
    ) -> Reservation {
        let validation = AgentSessionSelfCompactNotePolicy.validation(of: note, maximum: nil)
        guard case let .valid(byteCount) = validation else { return .invalidNote(validation) }
        guard AgentSessionSelfCompactNotePolicy.idempotencyKeyIsValid(idempotencyKey) else {
            return .invalidIdempotencyKey
        }
        // Retained requests were already admitted. An identical retry is not a new admission,
        // even if the window has since shrunk or become unknown. Only a retained-key match is
        // worth hashing; a fresh key is size-checked before its note is digested.
        if let active, active.idempotencyKey == idempotencyKey {
            return active.noteDigest == AgentSessionSelfCompactNotePolicy.digest(of: note)
                ? .duplicate(active.id) : .conflict
        }
        if active == nil, let latest, latest.idempotencyKey == idempotencyKey {
            guard latest.noteDigest == AgentSessionSelfCompactNotePolicy.digest(of: note),
                  let requestID = latest.requestID else { return .conflict }
            return .duplicate(requestID)
        }
        guard byteCount <= maximumNoteUTF8Bytes else {
            return .invalidNote(.tooLong(byteCount: byteCount, maximum: maximumNoteUTF8Bytes))
        }
        guard active == nil else { return .alreadyPending }
        let attempt = AgentSelfCompactAttempt(
            idempotencyKey: idempotencyKey,
            note: note,
            owner: owner,
            acceptedAt: date
        )
        active = attempt
        return .scheduled(attempt)
    }

    /// Binds the command before its provider RPC. A completion may arrive before the RPC returns.
    package mutating func bindCompactRun(_ dispatchID: AgentSelfCompactionDispatchID, runID: UUID?, attemptID: UUID?) -> Bool {
        guard dispatchID.stage == .compact,
              active?.id == dispatchID.requestID,
              active?.phase == .dispatchingCompact || active?.phase == .awaitingCompactTurn,
              let runID, let attemptID
        else { return false }
        active?.compactRunID = runID
        active?.compactRunAttemptID = attemptID
        return true
    }

    package mutating func noteWillAttempt(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        guard dispatchID.stage == .note,
              active?.id == dispatchID.requestID,
              active?.phase == .dispatchingNote || active?.phase == .parked,
              active?.noteDispatchStarted == false
        else { return false }
        let wasParked = active?.phase == .parked
        active?.phase = .dispatchingNote
        active?.noteDispatchStarted = true
        active?.noteWasPrepended = wasParked
        return true
    }

    package mutating func noteAccepted(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        guard dispatchID.stage == .note,
              active?.id == dispatchID.requestID,
              active?.phase == .dispatchingNote,
              active?.noteDispatchStarted == true
        else { return false }
        let unverified = active?.acpCompletionUnverified == true
        settle(
            unverified ? .completionUnverified : .noteAccepted,
            noteDelivery: active?.noteWasPrepended == true ? .prepended : .accepted,
            completionVerified: unverified ? false : active?.compactTurnSucceeded == true
        )
        return true
    }

    package mutating func noteDefinitivelyNotAttempted(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        guard dispatchID.stage == .note,
              active?.id == dispatchID.requestID,
              active?.phase == .dispatchingNote
        else { return false }
        active?.phase = .parked
        active?.noteDispatchStarted = false
        return true
    }

    package mutating func noteTransportFailed(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        guard dispatchID.stage == .note,
              active?.id == dispatchID.requestID,
              active?.phase == .dispatchingNote
        else { return false }
        if active?.noteDispatchStarted == true {
            settle(
                .deliveryUnknown, noteDelivery: .deliveryUnknown,
                completionVerified: active?.acpCompletionUnverified != true && active?.compactTurnSucceeded == true
            )
        } else {
            active?.phase = .parked
        }
        return true
    }

    package mutating func settle(
        _ outcome: AgentSelfCompactSettlement.Outcome,
        noteDelivery: AgentSelfCompactSettlement.NoteDelivery,
        completionVerified: Bool,
        at date: Date = Date()
    ) {
        guard let active else { return }
        latest = AgentSelfCompactSettlement(
            requestID: active.id,
            idempotencyKey: active.idempotencyKey,
            noteDigest: active.noteDigest,
            outcome: outcome,
            noteDelivery: noteDelivery,
            completionVerified: completionVerified,
            settledAt: date,
            recoveryNote: outcome == .noteAccepted || active.claudeOverflowHoldID != nil ? nil : active.note
        )
        self.active = nil
    }

    /// Every persisted phase, including parked, is inert once decoded. This runs on every decode of
    /// a session record, including an in-process reload, not only on a cold launch: a decoded record
    /// has no live worker, so it is never authority to resume dispatch.
    @discardableResult
    package mutating func reconcileDecodedRecord(at date: Date = Date()) -> Bool {
        guard let active else { return false }
        latest = .recoveryRequired(from: active, at: date)
        self.active = nil
        return true
    }

    /// Runtime teardown drops the completion worker. Release every hold that only that worker could
    /// settle: a request that never reached the provider is cancelled, and an unsent note after a
    /// started compact command is parked for the next ordinary send (unverified unless the command
    /// turn was already proven). A note whose physical send already started is left to its sender,
    /// which always settles it on acceptance or transport failure.
    @discardableResult
    package mutating func releaseForRuntimeTeardown() -> Bool {
        guard let attempt = active, !attempt.noteDispatchStarted else { return false }
        if attempt.claudeOverflowHoldID != nil {
            settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            return true
        }
        switch attempt.phase {
        case .parked:
            return false
        case .scheduled, .compactDispatchPending:
            settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        case .dispatchingCompact, .awaitingCompactTurn, .acpSettling,
             .awaitingNoteBoundary, .noteDispatchPending, .dispatchingNote:
            if attempt.compactTurnSucceeded != true || attempt.acpCompletionUnverified == true {
                active?.acpCompletionUnverified = true
            }
            active?.phase = .parked
        }
        return true
    }

    /// Managed Stop yields to the self-compaction hold only while RepoPrompt itself owns an unsent
    /// provider dispatch. The originating turn (`scheduled`) is the caller's own work, and a stop
    /// ending it non-completed already cancels the request; a parked note or a note whose send has
    /// started is ordinary provider work that Stop must be able to end.
    package var blocksManagedStop: Bool {
        guard let active else { return false }
        switch active.phase {
        case .scheduled, .parked:
            return false
        case .dispatchingNote:
            return !active.noteDispatchStarted
        case .compactDispatchPending, .dispatchingCompact, .awaitingCompactTurn, .acpSettling,
             .awaitingNoteBoundary, .noteDispatchPending:
            return true
        }
    }

    /// Overseer delivery stays blocked while compaction or its settle hold owns the next input.
    /// A parked note does not: the next ordinary send carries it.
    package var blocksOverseerDelivery: Bool {
        guard let phase = active?.phase else { return false }
        return phase != .parked
    }

    /// Periodic wakes stay blocked for every live attempt. Notification wakes may carry a verified,
    /// unattempted parked note after the app-side owner fence has been checked.
    package var blocksAutomaticWake: Bool {
        active != nil
    }

    /// A settlement that could not confirm its save or its note stays unresolved until a later turn
    /// ends with a reply. This is derived from saved turns, so records written before this rule
    /// existed resolve on load, and `latest` keeps its recovery note either way.
    package func hasUnresolvedSettlement(in transcript: AgentTranscript) -> Bool {
        guard let latest,
              latest.outcome == .recoveryRequired || latest.outcome == .deliveryUnknown
              || latest.noteDelivery == .deliveryUnknown
        else { return false }
        // A turn already open at settlement can end later without proving anything, so compare starts.
        return !transcript.turns.reversed().prefix { $0.startedAt > latest.settledAt }.contains(where: \.endedWithReply)
    }

    /// Runtime evidence only: decoded attempts are reconciled to inert recovery before admission.
    package var verifiedParkedNoteOwner: AgentSelfCompactOwner? {
        guard let attempt = active, attempt.phase == .parked,
              attempt.compactTurnSucceeded == true, attempt.acpCompletionUnverified != true,
              !attempt.noteDispatchStarted
        else { return nil }
        return attempt.owner
    }

    /// Reading the frame does not consume it; only final provider acknowledgment can do that.
    package var parkedNote: (dispatchID: AgentSelfCompactionDispatchID, frame: String)? {
        guard let attempt = active, attempt.claudeOverflowHoldID == nil,
              attempt.phase == .parked, !attempt.noteDispatchStarted else { return nil }
        return (.init(requestID: attempt.id, stage: .note), AgentSelfCompactNoteEnvelope.frame(attempt.note))
    }

    package var status: AgentSelfCompactStatus? {
        if let active {
            let unverified = active.acpCompletionUnverified == true && active.phase == .parked
            return AgentSelfCompactStatus(
                requestID: active.id,
                phase: active.phase.rawValue,
                outcome: unverified ? .completionUnverified : nil,
                completionVerified: unverified ? false : nil,
                noteDelivery: active.phase == .parked ? .parked : nil,
                recoveryNote: unverified && active.claudeOverflowHoldID == nil ? active.note : nil
            )
        }
        guard let latest else { return nil }
        return AgentSelfCompactStatus(
            requestID: latest.requestID,
            phase: nil,
            outcome: latest.outcome,
            completionVerified: latest.completionVerified,
            noteDelivery: latest.noteDelivery,
            recoveryNote: latest.recoveryNote
        )
    }
}

private extension AgentTranscriptTurn {
    /// A stopped or failed turn can hold a partial reply, so only a recorded completion counts.
    /// A local row can also sit in a completed turn, so a reply must be there too. The conclusion
    /// covers compacted turns, whose rows may be gone.
    var endedWithReply: Bool {
        terminalState == .completed && (conclusionActivityID != nil || responseSpans.contains { span in
            span.activities.contains { $0.itemKind == .assistant || $0.itemKind == .assistantInline }
        })
    }
}

/// A stable context response model; the load itself remains the existing poll value.
package struct AgentSelfContextSnapshot {
    package let context: DomainAgentSessionContextLoad?
    package let selfCompact: AgentSelfCompactStatus?

    package init(
        context: DomainAgentSessionContextLoad?,
        selfCompact: AgentSelfCompactStatus?
    ) {
        self.context = context
        self.selfCompact = selfCompact
    }
}

package struct AgentSelfCompactStatus: Equatable {
    package let requestID: UUID?
    package let phase: String?
    package let outcome: AgentSelfCompactSettlement.Outcome?
    package let completionVerified: Bool?
    package let noteDelivery: AgentSelfCompactSettlement.NoteDelivery?
    package let recoveryNote: String?

    package init(
        requestID: UUID?,
        phase: String?,
        outcome: AgentSelfCompactSettlement.Outcome?,
        completionVerified: Bool?,
        noteDelivery: AgentSelfCompactSettlement.NoteDelivery?,
        recoveryNote: String?
    ) {
        self.requestID = requestID
        self.phase = phase
        self.outcome = outcome
        self.completionVerified = completionVerified
        self.noteDelivery = noteDelivery
        self.recoveryNote = recoveryNote
    }
}
