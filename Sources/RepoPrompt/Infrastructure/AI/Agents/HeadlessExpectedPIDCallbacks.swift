import Foundation

struct HeadlessExpectedPIDCallbacks {
    let register: @Sendable (pid_t, String, UUID) async -> Void
    let clear: @Sendable (pid_t, String, UUID) async -> Void

    static let live = Self(
        register: { await ServerNetworkManager.shared.registerExpectedAgentPID($0, for: $1, runID: $2) },
        clear: { await ServerNetworkManager.shared.clearExpectedAgentPID($0, for: $1, runID: $2) }
    )
}
