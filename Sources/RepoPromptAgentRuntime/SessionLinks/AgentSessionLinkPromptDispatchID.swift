import Foundation

/// Identifies one logical outbound dispatch across transport retries.
///
/// At the same revision, retries reuse their previously rendered fragment. Each provider family
/// builds its ID from the most stable identifier it owns for a user-visible turn, using the queue
/// entry ID when available or the run/attempt identity.
package struct AgentSessionLinkPromptDispatchID: Hashable, CustomStringConvertible {
    package let rawValue: String

    package init(rawValue: String) {
        self.rawValue = rawValue
    }

    private init(_ family: String, _ identifier: String) {
        rawValue = "\(family):\(identifier)"
    }

    package var description: String {
        rawValue
    }

    // MARK: Codex

    /// One call of `sendCodexNativeMessage`, stable across its internal auth-retry attempts.
    package static func codexNativeSend(_ id: UUID) -> Self {
        .init("codex.send", id.uuidString)
    }

    /// One queued Codex fallback entry, stable across queue draining and redispatch.
    package static func codexFallback(queueID: UUID) -> Self {
        .init("codex.fallback", queueID.uuidString)
    }

    // MARK: Claude-compatible

    /// One call of `sendClaudeNativeMessage`, stable across its bounded controller-retry loop.
    package static func claudeNativeSend(_ id: UUID) -> Self {
        .init("claude.native", id.uuidString)
    }

    // MARK: Headless (Claude headless and generic providers)

    package static func headlessRun(runID: UUID) -> Self {
        .init("headless.run", runID.uuidString)
    }

    // MARK: ACP

    package static func acpPromptTurn(runAttemptID: UUID) -> Self {
        .init("acp.prompt", runAttemptID.uuidString)
    }

    package static func acpActiveSteering(batchID: UUID) -> Self {
        .init("acp.steer", batchID.uuidString)
    }

    // MARK: Waiting-instruction continuation

    private static let waitingContinuationFamily = "waiting.continuation"

    package static func waitingContinuation(waitID: UUID) -> Self {
        .init(waitingContinuationFamily, waitID.uuidString)
    }

    /// Whether the input returns as an instruction tool result instead of a provider prompt.
    package var isWaitingContinuation: Bool {
        rawValue.hasPrefix("\(Self.waitingContinuationFamily):")
    }

    // MARK: Auto-wake

    private static let autoWakeFamily = "lane.autowake"

    /// One logical auto-wake follow-up, stable across every internal transport retry of that wake.
    package static func autoWake(wakeID: UUID) -> Self {
        .init(autoWakeFamily, wakeID.uuidString)
    }

    /// Whether this value claims the reserved Auto-wake family, **regardless of whether it parses**.
    package var isAutoWakeFamily: Bool {
        rawValue.hasPrefix("\(Self.autoWakeFamily):")
    }

    /// The wake this dispatch names, or `nil` for any ordinary dispatch **and** for a malformed value
    /// in the reserved Auto-wake family. Pair it with `isAutoWakeFamily` to tell those two apart.
    package var autoWakeID: UUID? {
        let prefix = "\(Self.autoWakeFamily):"
        guard rawValue.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(rawValue.dropFirst(prefix.count)))
    }
}
