import Foundation

struct HeadlessExpectedPIDCallbacks {
    let register: @Sendable (pid_t, String, UUID) async -> Void
    let clear: @Sendable (pid_t, String, UUID) async -> Void
    let runBindingTicket: String?

    init(
        register: @escaping @Sendable (pid_t, String, UUID) async -> Void,
        clear: @escaping @Sendable (pid_t, String, UUID) async -> Void,
        runBindingTicket: String? = nil
    ) {
        self.register = register
        self.clear = clear
        self.runBindingTicket = runBindingTicket
    }

    static let live = Self(
        register: { await ServerNetworkManager.shared.registerExpectedAgentPID($0, for: $1, runID: $2) },
        clear: { await ServerNetworkManager.shared.clearExpectedAgentPID($0, for: $1, runID: $2) }
    )
}
