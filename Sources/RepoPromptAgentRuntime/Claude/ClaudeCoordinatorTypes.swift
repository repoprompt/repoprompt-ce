import Foundation

package enum ClaudeEnsureSessionOutcome: Equatable {
    case ready
    case failed(message: String)
    case superseded
}

package enum ClaudeNativeSendOutcome: Equatable {
    case sent
    case failed(message: String)
    case superseded
}
