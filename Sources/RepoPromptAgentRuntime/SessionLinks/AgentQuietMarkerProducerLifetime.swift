import Foundation

/// Shared only by the existing wake attempt and callback-capable producer wrappers. No claim/cache
/// identity or dispatch authority: final ARC release merely invokes its exact-source cleanup hook.
/// The immutable closure can be released from any executor.
package final class AgentQuietMarkerProducerLifetime: @unchecked Sendable {
    private let onDeinit: @Sendable () -> Void

    package init(onDeinit: @escaping @Sendable () -> Void) {
        self.onDeinit = onDeinit
    }

    deinit {
        onDeinit()
    }
}
