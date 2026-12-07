import Foundation
import RepoPromptPersistence
import RepoPromptShared

/// Provenance follows the admitted deletion attempt, including dependency-injected callers.
package struct AgentSessionDeletionOrigin: Equatable {
    package let kind: OverseerScopeEnding.DeletionOrigin
    package let actorSessionID: UUID?

    package init(kind: OverseerScopeEnding.DeletionOrigin, actorSessionID: UUID?) {
        self.kind = kind
        self.actorSessionID = actorSessionID
    }

    package static let unknown = Self(kind: .unknown, actorSessionID: nil)

    package static func mcpClient(_ caller: UUID? = nil) -> Self {
        .init(kind: .mcpClient, actorSessionID: caller)
    }

    package static let userUI = Self(kind: .userUI, actorSessionID: nil)
    package static let automaticDiscard = Self(kind: .automaticDiscard, actorSessionID: nil)
    package static let composeTabBatch = Self(kind: .composeTabBatch, actorSessionID: nil)

    package static func agentCleanup(_ caller: UUID) -> Self {
        .init(kind: .agentCleanup, actorSessionID: caller)
    }

    package static let currentTaskLocal = BoxedTaskLocal<Self>(.unknown)
    package static var current: Self {
        currentTaskLocal.get()
    }
}

/// Refused at the destructive commit point: the caller's authority no longer holds.
package struct AgentSessionDestructiveCommitRefused: Error, Equatable {
    package init() {}
}
