import Foundation
import RepoPromptAgentRuntime

extension AgentSessionHostDrainRuntime.EffectJoin {
    static func selfCompact(_ links: AgentSessionLinkExecutionRuntime) -> Self {
        .init(hasPending: { links.hasPendingSelfCompactEffects(for: $0) }, drain: {
            await links.drainPendingSelfCompactEffects(for: $0)
        }, hasPendingInScope: {
            links.hasPendingSelfCompactEffects()
        }, drainScope: {
            await links.drainPendingSelfCompactEffects()
        })
    }
}

extension AgentSessionHostDrainRuntime.Adapters {
    /// Use only while captured controllers remain installed AND readable after the join.
    /// A retirement that closes transport must instead supply an exact positive closed-receipt
    /// probe (originating controller/run/binding, completed teardown, no domain registration).
    /// Read errors are failures, never idle evidence. Preserve controller identity through
    /// release; clearing/replacing a pointer is not an acknowledgement of its cleanup.
    static func live(
        managedInput: AgentSessionHostDrainRuntime.EffectJoin?,
        selfCompact: AgentSessionHostDrainRuntime.EffectJoin?,
        finishProvider: @escaping @MainActor @Sendable (AgentTabSession) async throws -> Void
    ) -> Self {
        .init(managedInput: managedInput, selfCompact: selfCompact, finishProvider: finishProvider, probe: { session, current in
            let claude = session.claudeController
            let acp = session.acpController
            let codex = session.codexController
            if let claude {
                let busy = await claude.hasTurnInFlight
                guard current(), !busy else { return false }
            }
            if let acp {
                let busy = await acp.hasExecutionInFlight
                guard current(), !busy else { return false }
            }
            if let codex {
                let snapshot = try await codex.readThreadSnapshot(includeTurns: false, timeout: 2)
                guard current(), snapshot.runtimeStatus == .idle, !snapshot.hasActiveTurn else { return false }
                let tools = await codex.outstandingBlockingNativeToolCallNames()
                guard current(), tools.isEmpty else { return false }
            }
            if let id = session.activeAgentSessionID {
                let registered = await AgentRunSessionStore.hasActiveRegistration(sessionID: id)
                guard current(), !registered else { return false }
            }
            return current()
        })
    }
}
