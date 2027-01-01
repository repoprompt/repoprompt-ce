import Foundation
import RepoPromptAgentRuntime

/// What the Agent transcript pane should present for its current target.
enum AgentTranscriptPanePresentation: Equatable {
    case transcript
    case runningOrWaiting
    case resolving
    case restoring
    case sendingFirstMessage
    case welcome
    case unavailable(UnavailableReason, retry: AgentTranscriptRetryTarget?)
    case workspaceActivationFailed(AgentWorkspaceSessionIndexStore.SessionIndexOwner)

    enum UnavailableReason: Equatable {
        case missing
        case loadFailed
        case interrupted
        case persistenceSuppressed
        case workspaceUnavailable

        /// User-facing explanation; never raw paths or error descriptions (§4.5).
        var message: String {
            switch self {
            case .missing: "This saved conversation could not be found."
            case .loadFailed: "This saved conversation could not be loaded."
            case .interrupted: "Conversation restoration was interrupted."
            case .persistenceSuppressed: "Saved conversations are unavailable while session persistence is disabled."
            case .workspaceUnavailable: "This conversation\u{2019}s workspace is unavailable."
            }
        }

        fileprivate var settlementReason: AgentSelectedRestorationSettlement.Reason {
            switch self {
            case .missing: .missing
            case .loadFailed: .loadFailed
            case .interrupted: .interrupted
            case .persistenceSuppressed: .persistenceSuppressed
            case .workspaceUnavailable: .workspaceUnavailable
            }
        }
    }

    /// Fallback copy for `.runningOrWaiting` when no existing run status or interaction card is visible
    /// (§4.5); never duplicates an existing indicator.
    static func runningOrWaitingFallback(
        isWaitingForInput: Bool,
        isRunIndicatorVisible: Bool,
        isInteractionCardVisible: Bool
    ) -> String? {
        guard !isRunIndicatorVisible, !isInteractionCardVisible else { return nil }
        return isWaitingForInput ? "Waiting for input\u{2026}" : "Starting\u{2026}"
    }

    struct Input: Equatable {
        let target: AgentTranscriptPaneTarget
        let content: AgentTranscriptPaneContentFacts?
        let localConversation: LocalConversation?
        /// Scope of the session with a current run or pending interaction.
        let liveRunScope: AgentSessionPresentationScope?
        /// Current activation's workspace/binding discovery has not completed.
        let isDiscoveryPending: Bool
        let record: AgentSessionPresentationRecord?
        /// A returned presenter can display recovery from the exact runtime binding even
        /// before it has a presentation-local load receipt.
        var runtimeUnavailable: UnavailableReason?
    }

    struct LocalConversation: Equatable {
        let scope: AgentSessionPresentationScope
        let origin: AgentTabSession.LocalConversationOrigin
        let isSendingFirstMessage: Bool
    }

    private struct Restoration {
        let pane: AgentTranscriptPanePresentation
        let settlement: AgentSelectedRestorationSettlement

        init(_ pane: AgentTranscriptPanePresentation, _ settlement: AgentSelectedRestorationSettlement = .pending) {
            self.pane = pane
            self.settlement = settlement
        }
    }

    /// The pane and sidebar consume the same qualified history outcome. Live content
    /// can cover that outcome without making a pending restore settle.
    static func resolve(_ input: Input) -> AgentTranscriptPanePresentation {
        if case let .activationFailed(owner) = input.target.owner { return .workspaceActivationFailed(owner) }
        if let scope = currentScope(input.target) {
            if input.content?.canPresentExistingTranscript(for: input.target) == true { return .transcript }
            if input.liveRunScope == scope { return .runningOrWaiting }
        }
        return restoration(for: input).pane
    }

    static func restorationSettlement(_ input: Input) -> AgentSelectedRestorationSettlement {
        restoration(for: input).settlement
    }

    private static func currentScope(_ target: AgentTranscriptPaneTarget) -> AgentSessionPresentationScope? {
        guard let scope = target.scope, scope.tabID == target.tabID,
              case let .owner(owner) = target.owner, owner == scope.owner
        else { return nil }
        return scope
    }

    private static func restoration(for input: Input) -> Restoration {
        let target = input.target
        switch target.owner {
        case let .activationFailed(owner):
            return .init(.workspaceActivationFailed(owner), .settled(.workspaceUnavailable))
        case .settledUnowned(_, true):
            return .init(.unavailable(.workspaceUnavailable, retry: nil), .settled(.workspaceUnavailable))
        case .settledUnowned(_, false):
            return .init(.welcome, .settled(.workspaceUnavailable))
        case .awaitingOwner:
            return .init(.resolving)
        case .noWorkspace:
            return .init(target.scope == nil ? .welcome : .resolving)
        case .owner:
            break
        }

        guard let scope = currentScope(target) else {
            guard target.scope == nil else { return .init(.resolving) }
            let pane: AgentTranscriptPanePresentation = input.isDiscoveryPending ? .resolving : .welcome
            return .init(pane, target.tabID == nil ? .settled(.noSelection) : .pending)
        }
        if let local = input.localConversation, local.scope == scope,
           local.origin != .unbound || !input.isDiscoveryPending
        {
            return .init(local.isSendingFirstMessage ? .sendingFirstMessage : .welcome, .settled(.fresh))
        }
        let record = input.record.flatMap { $0.scope == scope ? $0 : nil }
        guard !input.isDiscoveryPending else { return .init(.resolving) }
        let runtimeRecovery = scope.binding.flatMap { _ in
            input.runtimeUnavailable.map { reason in
                Restoration(.unavailable(reason, retry: nil), .settled(reason.settlementReason))
            }
        }
        guard let record else {
            if input.record == nil, let runtimeRecovery { return runtimeRecovery }
            if input.record == nil, scope.binding == nil { return .init(.welcome, .settled(.unbound)) }
            return .init(.resolving)
        }
        if case .notStarted = record.phase, let runtimeRecovery {
            return runtimeRecovery
        }
        return savedHistory(record.phase, scope: scope, input: input)
    }

    private static func savedHistory(
        _ phase: AgentSessionPresentationRecord.Phase,
        scope: AgentSessionPresentationScope,
        input: Input
    ) -> Restoration {
        func projected(_ reason: AgentSelectedRestorationSettlement.Reason) -> Restoration {
            input.content?.scope == scope ? .init(.welcome, .settled(reason)) : .init(.restoring)
        }

        switch phase {
        case .notStarted:
            return .init(.restoring)
        case let .loading(attempt):
            return .init(attempt.scope == scope ? .restoring : .resolving)
        case let .settled(attempt, exit):
            guard attempt.scope == scope else { return .init(.resolving) }
            let retry = AgentTranscriptRetryTarget(
                target: input.target, attemptID: attempt.attemptID, sourceItemsRevision: attempt.sourceItemsRevision
            )
            switch exit {
            case .payloadApplied: return projected(.payloadApplied)
            case .sourceRevisionSuperseded: return projected(.localStateReclassified)
            case .missingPayload: return .init(.unavailable(.missing, retry: retry), .settled(.missing))
            case .loadFailed: return .init(.unavailable(.loadFailed, retry: retry), .settled(.loadFailed))
            case .cancelled: return .init(.unavailable(.interrupted, retry: retry), .settled(.interrupted))
            case .persistenceSuppressed: return .init(.unavailable(.persistenceSuppressed, retry: nil), .settled(.persistenceSuppressed))
            }
        }
    }
}

/// The selected pane target the classifier qualifies evidence against.
struct AgentTranscriptPaneTarget: Equatable {
    enum Owner: Equatable {
        case owner(AgentWorkspaceSessionIndexStore.SessionIndexOwner)
        /// Active ID published for an actual switch/queued adoption; owner not yet installed.
        case awaitingOwner(workspaceID: UUID)
        /// The current activation settled without an executable presenter.
        case activationFailed(AgentWorkspaceSessionIndexStore.SessionIndexOwner)
        /// Settled with no active workspace.
        case noWorkspace
        /// Active workspace settled without any owning runtime/adoption (authority-only projection).
        case settledUnowned(workspaceID: UUID, hasSelectedSavedBinding: Bool)
    }

    let owner: Owner
    /// Selected tab; nil when the workspace has no selection.
    let tabID: UUID?
    let sessionActivationGeneration: Int
    let scope: AgentSessionPresentationScope?

    /// Target of the empty, unresolved snapshot.
    static let unresolved = AgentTranscriptPaneTarget(owner: .noWorkspace, tabID: nil, sessionActivationGeneration: 0, scope: nil)
}

/// Admission result of an explicit Retry; never a success claim.
enum AgentTranscriptRetryResult: Equatable {
    case started
    case alreadyLoading
    case stale
    case notRetryable
}

/// Captured identity an explicit Retry must revalidate before admitting a load.
struct AgentTranscriptRetryTarget: Equatable {
    let target: AgentTranscriptPaneTarget
    let attemptID: UUID
    let sourceItemsRevision: Int
}

extension AgentSessionPresentationScope {
    /// A refused transition can advance generation without replacing the transcript.
    /// Only mounted content may use this comparison, never a pending action or load.
    func sharesMaterializedTranscript(with other: Self) -> Bool {
        owner == other.owner && tabID == other.tabID && sessionIdentity == other.sessionIdentity && binding == other.binding
    }
}

/// Scope-qualified content facts captured from the current transcript projection.
struct AgentTranscriptPaneContentFacts: Equatable {
    let scope: AgentSessionPresentationScope
    /// Current rows, including partial or unsaved local content.
    let hasUsableContent: Bool
    /// Archived history blocks reachable from this scope's projection.
    let hasArchivedHistory: Bool

    /// A rejected operation may advance currency without replacing committed content. Only
    /// materialized content ignores that transition counter; every identity still has to match.
    func canPresentExistingTranscript(for target: AgentTranscriptPaneTarget) -> Bool {
        guard hasUsableContent || hasArchivedHistory,
              let current = target.scope,
              current.tabID == target.tabID,
              case let .owner(owner) = target.owner,
              current.owner == owner
        else { return false }
        return scope.sharesMaterializedTranscript(with: current)
    }

    init(scope: AgentSessionPresentationScope, hasUsableContent: Bool, hasArchivedHistory: Bool = false) {
        self.scope = scope
        self.hasUsableContent = hasUsableContent
        self.hasArchivedHistory = hasArchivedHistory
    }
}
