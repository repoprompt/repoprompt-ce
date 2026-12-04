import Foundation

/// Immutable identity carried to the final provider input seam. A pipeline start is not an
/// acknowledgment that the bytes reached the provider.
package struct AgentSelfCompactionDispatchID: Equatable {
    package enum Stage: Equatable {
        case compact
        case note
    }

    package let requestID: UUID
    package let stage: Stage

    package init(
        requestID: UUID,
        stage: Stage
    ) {
        self.requestID = requestID
        self.stage = stage
    }
}

/// Whether a target's provider can take an overseer compaction right now.
package enum AgentSessionLinkCompactSupport: String, Codable, Equatable {
    /// Codex: native `thread/compact/start` on the existing thread.
    case codex
    /// Claude Code: the bare native `/compact` command in the existing provider conversation.
    case claudeCode
    /// An ACP session whose live controller currently advertises `compact` in the existing provider
    /// session: the bare `/compact` as the whole `session/prompt`. Live-unverified.
    case acpAdvertisedCommand
    /// No verified native compaction path for this runtime. Never downgraded to a message.
    case notSupported
    /// No live provider session to compact: no recorded conversation, or a remembered one whose
    /// controller is absent, still opening, or has not reported its command surface yet.
    case noProviderSession
}

package enum AgentNativeCompactDispatchResult: Equatable {
    case started
    case notStarted
    case startFailed
}
