import Foundation
import os

/// The app and the standalone CLI each install their own live diagnostic preferences.
package enum RuntimeDiagnosticFlag: String {
    case editFlow = "editFlowPerfEnabled"
    case responseDelivery = "enableMCPResponseDeliveryTrace"
    case agentPerformance = "enableAgentModePerfDiagnostics"

    package typealias Reader = @Sendable (RuntimeDiagnosticFlag) -> Bool

    /// Keep the function inside a value to avoid a new closure conversion on every lock writeback.
    private struct Provider {
        let read: Reader
    }

    private static let reader = OSAllocatedUnfairLock(initialState: Provider(read: { _ in false }))

    @discardableResult
    package static func installReader(_ read: @escaping Reader) -> Reader {
        // Return the previous capture so its teardown runs outside the lock.
        let previous = reader.withLock { current in
            defer { current = Provider(read: read) }
            return current
        }
        return previous.read
    }

    package var isEnabled: Bool {
        let provider = Self.reader.withLock { $0 }
        return provider.read(self)
    }
}
