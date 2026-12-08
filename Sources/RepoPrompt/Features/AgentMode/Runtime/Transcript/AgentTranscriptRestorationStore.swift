import Foundation
import RepoPromptAgentRuntime

/// Qualifies transcript presentation facts by owner, tab, session object, binding
/// incarnation and transition. Presentation-only; never an authorization token.
struct AgentSessionPresentationScope: Equatable {
    let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier?
    let binding: AgentPersistentSessionBindingIdentity?
    let bindingTransitionGeneration: UInt64
}

struct AgentPersistedLoadAttempt: Equatable {
    let scope: AgentSessionPresentationScope
    let attemptID: UUID
    let sourceItemsRevision: Int
    /// The loader's existing commit fence for this bound attempt (never a new authority).
    let commitToken: AgentPersistedHydrationCommitToken?
    /// The settled attempt an explicit Retry admitted this replacement for.
    let retriedAttemptID: UUID?

    init(
        scope: AgentSessionPresentationScope,
        attemptID: UUID,
        sourceItemsRevision: Int,
        commitToken: AgentPersistedHydrationCommitToken? = nil,
        retriedAttemptID: UUID? = nil
    ) {
        self.scope = scope
        self.attemptID = attemptID
        self.sourceItemsRevision = sourceItemsRevision
        self.commitToken = commitToken
        self.retriedAttemptID = retriedAttemptID
    }
}

enum AgentPersistedLoadExit: Equatable {
    case payloadApplied
    case missingPayload
    case loadFailed
    case cancelled
    case sourceRevisionSuperseded
    case persistenceSuppressed
}

struct AgentMissingPayloadOrigin: Equatable {
    let writer: AgentSessionRuntimeStore.WriterIdentity
    let directory: URL
    let document: URL

    @MainActor
    init(writer: AgentSessionRuntimeStore.WriterIdentity, workspace: some AgentSessionWorkspaceTarget, document: URL) {
        self.writer = writer
        directory = WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL
        self.document = document.standardizedFileURL
    }
}

struct AgentSessionPresentationRecord: Equatable {
    enum Phase: Equatable {
        case notStarted
        case loading(AgentPersistedLoadAttempt)
        case settled(AgentPersistedLoadAttempt, AgentPersistedLoadExit)
    }

    let scope: AgentSessionPresentationScope
    let phase: Phase
    var missingOrigin: AgentMissingPayloadOrigin?

    var attempt: AgentPersistedLoadAttempt? {
        switch phase {
        case .notStarted: nil
        case let .loading(attempt), let .settled(attempt, _): attempt
        }
    }
}

/// One current record per tab. A producer may unwind after its record has been
/// replaced, but only the current attempt may publish a restoration outcome.
@MainActor
final class AgentTranscriptRestorationStore {
    struct Producer {
        let attempt: AgentPersistedLoadAttempt
        let task: Task<Void, Never>
    }

    private(set) var records: [UUID: AgentSessionPresentationRecord] = [:]
    private var producers: [UUID: Producer] = [:]

    func record(for tabID: UUID) -> AgentSessionPresentationRecord? {
        records[tabID]
    }

    func producer(for tabID: UUID) -> Producer? {
        producers[tabID]
    }

    func expectSavedBinding(in scope: AgentSessionPresentationScope) {
        records[scope.tabID] = .init(scope: scope, phase: .notStarted)
    }

    func admit(
        in scope: AgentSessionPresentationScope,
        commitToken: AgentPersistedHydrationCommitToken,
        sourceItemsRevision: Int,
        retriedAttemptID: UUID?
    ) -> AgentPersistedLoadAttempt {
        let attempt = AgentPersistedLoadAttempt(
            scope: scope, attemptID: UUID(), sourceItemsRevision: sourceItemsRevision,
            commitToken: commitToken, retriedAttemptID: retriedAttemptID
        )
        records[scope.tabID] = .init(scope: scope, phase: .loading(attempt))
        return attempt
    }

    func trackProducer(_ task: Task<Void, Never>, attempt: AgentPersistedLoadAttempt) {
        guard records[attempt.scope.tabID]?.phase == .loading(attempt) else { return }
        producers[attempt.scope.tabID] = .init(attempt: attempt, task: task)
    }

    func finishProducer(_ task: Task<Void, Never>, tabID: UUID) {
        if producers[tabID]?.task == task { producers[tabID] = nil }
    }

    @discardableResult
    func settle(_ attempt: AgentPersistedLoadAttempt, exit: AgentPersistedLoadExit, missingOrigin: AgentMissingPayloadOrigin? = nil) -> Bool {
        let scope = attempt.scope
        guard records[scope.tabID]?.phase == .loading(attempt) else { return false }
        records[scope.tabID] = .init(scope: scope, phase: .settled(attempt, exit), missingOrigin: missingOrigin)
        return true
    }

    func invalidateBinding(for tabID: UUID) {
        records[tabID] = nil
    }

    func removeTab(_ tabID: UUID) {
        records[tabID] = nil
        producers[tabID] = nil
    }

    func removeAll() {
        records.removeAll()
        producers.removeAll()
    }
}
