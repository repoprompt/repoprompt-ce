import Foundation

package struct CodexComputerUseActivation: Equatable {
    package let id: UUID
    package let createdAt: Date

    package init(id: UUID, createdAt: Date) {
        self.id = id
        self.createdAt = createdAt
    }
}

package struct AgentCodexWatchdogState: Equatable {
    package var lastProgressAt: Date?
    package var progressGeneration: UInt64
    package var suppressUntil: Date?
    /// Bounded, in-memory identity for the last ambiguous upstream probe.
    /// Never logged or persisted; real provider/tool progress clears it.
    package var lastAmbiguousProbeKind: String?
    package var lastAmbiguousProbeFingerprint: String?
    package var ambiguousActiveProbeCount: Int
    /// Extra time granted to an unchanged active turn before the watchdog may reattach.
    /// Read only by the active-turn probe decision; real Codex progress clears it.
    package var activeTurnGrace: ActiveTurnGrace?
    /// Progress generation that already used the one-time "still in progress" extension.
    package var stillInProgressGraceGeneration: UInt64?
    /// Watchdog-owned status pill text, cleared with the grace when Codex progresses.
    package var ownedStatusText: String?
    /// Turn that already received the capacity transcript notice; survives watchdog resets.
    package var capacityNoticeTurnKey: String?

    package struct ActiveTurnGrace: Equatable {
        package enum Reason: Equatable {
            case stillInProgress
            case capacityRetry
        }

        package var until: Date
        package var reason: Reason

        package init(until: Date, reason: Reason) {
            self.until = until
            self.reason = reason
        }
    }

    package init(
        lastProgressAt: Date? = nil,
        progressGeneration: UInt64 = 0,
        suppressUntil: Date? = nil,
        lastAmbiguousProbeKind: String? = nil,
        lastAmbiguousProbeFingerprint: String? = nil,
        ambiguousActiveProbeCount: Int = 0,
        activeTurnGrace: ActiveTurnGrace? = nil,
        stillInProgressGraceGeneration: UInt64? = nil,
        ownedStatusText: String? = nil,
        capacityNoticeTurnKey: String? = nil
    ) {
        self.lastProgressAt = lastProgressAt
        self.progressGeneration = progressGeneration
        self.suppressUntil = suppressUntil
        self.lastAmbiguousProbeKind = lastAmbiguousProbeKind
        self.lastAmbiguousProbeFingerprint = lastAmbiguousProbeFingerprint
        self.ambiguousActiveProbeCount = ambiguousActiveProbeCount
        self.activeTurnGrace = activeTurnGrace
        self.stillInProgressGraceGeneration = stillInProgressGraceGeneration
        self.ownedStatusText = ownedStatusText
        self.capacityNoticeTurnKey = capacityNoticeTurnKey
    }
}

package enum AgentCodexNativeStartupDisposition: Equatable {
    case fresh
    case resumed
    case resumeFellBackToFresh
    case resumeTimedOut
}

/// Exact provider reference known to exceed the resume frame budget in this session.
package struct AgentCodexOversizedResumeTarget: Equatable {
    package var conversationID: String?
    package var rolloutPath: String?

    package init(conversationID: String? = nil, rolloutPath: String? = nil) {
        self.conversationID = conversationID
        self.rolloutPath = rolloutPath
    }
}

package struct AgentCodexResumeTimeoutState: Equatable {
    package var conversationID: String?
    package var rolloutPath: String?
    package var consecutiveTimeouts: Int

    package init(conversationID: String? = nil, rolloutPath: String? = nil, consecutiveTimeouts: Int = 0) {
        self.conversationID = conversationID
        self.rolloutPath = rolloutPath
        self.consecutiveTimeouts = consecutiveTimeouts
    }
}

package struct AgentCodexNativeToolLivenessState: Equatable {
    package struct Key: Hashable {
        package let invocationID: UUID?
        package let fallbackSignature: String

        package init(invocationID: UUID?, fallbackSignature: String) {
            self.invocationID = invocationID
            self.fallbackSignature = fallbackSignature
        }
    }

    package struct Execution: Equatable {
        package let toolName: String
        package let turnID: String?
        package let startedAt: Date
        package var lastSignalAt: Date
        package var processID: String?
        package var sawRunningUpdate: Bool

        package init(
            toolName: String,
            turnID: String?,
            startedAt: Date,
            lastSignalAt: Date,
            processID: String? = nil,
            sawRunningUpdate: Bool = false
        ) {
            self.toolName = toolName
            self.turnID = turnID
            self.startedAt = startedAt
            self.lastSignalAt = lastSignalAt
            self.processID = processID
            self.sawRunningUpdate = sawRunningUpdate
        }
    }

    package var inFlight: [Key: Execution]

    package init(inFlight: [Key: Execution] = [:]) {
        self.inFlight = inFlight
    }
}
