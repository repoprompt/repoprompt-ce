import Combine
import Foundation
import RepoPromptDomainRuntime

/// In-memory projection scope; no persisted or reflected type identity is changed.
package enum AgentSessionPresentationRefreshScope: String, Equatable, Hashable {
    case full
    case transcriptRuntime
    case runtimeMetrics
}

package enum AgentSessionHydrationProjection {
    case sortDate(Date?)
    case restored(AgentSessionIndexEntry)
}

package extension AgentSessionRuntimeStore {
    /// Store-wide invalidation for readers that have no presentation attachment to the writer.
    internal struct WriterChanges {
        fileprivate let subject = PassthroughSubject<Set<UUID>, Never>()
        fileprivate var pending: Set<UUID> = []
    }

    var writerRunStateChanges: AnyPublisher<Set<UUID>, Never> {
        writerChanges.subject.eraseToAnyPublisher()
    }

    /// Deliver after synchronous replacement/rebinding has finished, including both sides of a conflict.
    func invalidateWriterRunState(sessionID: UUID) {
        let schedule = writerChanges.pending.isEmpty
        writerChanges.pending.insert(sessionID)
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let changed = writerChanges.pending
            writerChanges.pending = []
            writerChanges.subject.send(changed)
        }
    }
}

/// Optional exact-object presentation attachment. This is not a writer registration or a run
/// lifecycle owner: detach only stops projections. Runtime activity is updated even when no
/// presenter exists, and a late detach token cannot disconnect a newer presenter.
@MainActor
package final class AgentSessionPresentationRuntime {
    package init() {}

    package struct Sink {
        package let activityChanged: (AgentTabSession, Bool) -> Void
        package let refresh: (AgentTabSession, Bool, AgentSessionPresentationRefreshScope) -> Void
        package let turnComplete: (AgentTabSession) -> Void
        package let turnFailed: (AgentTabSession, String?) -> Void
        package var assistantDelta: ((AgentTabSession, Int, UInt64) -> Void)?
        package var derivedTranscript: ((AgentTabSession) -> Void)?
        package var prepareTerminal: ((AgentTabSession) -> Void)?
        package var composerClaim: ((AgentTabSession) -> Void)?
        package var composerStartWithdrawal: ((AgentTabSession, UUID) -> Void)?
        package var binding: ((AgentTabSession) -> Void)?
        package var interaction: ((AgentTabSession) -> Void)?
        package var elapsedTime: ((AgentTabSession) -> Void)?
        package var runState: ((AgentTabSession) -> Void)?
        package var oversightBinding: ((AgentTabSession) -> Void)?
        package var oversightProjection: ((AgentTabSession) -> Void)?
        package var oversightPolicy: ((AgentTabSession) -> Void)?
        package var permissions: ((AgentTabSession) -> Void)?
        package var providerSwitchSummary: ((UUID) -> Void)?
        package var worktreeOperations: ((AgentTabSession) -> Void)?
        package var draftChanged: ((AgentTabSession, String) -> Void)?
        package var draftRestored: ((AgentTabSession, AgentComposerDraftRestorationEvent) -> Void)?
        package var modelConfiguration: ((AgentTabSession, AgentModelCatalogSelection) -> Void)?
        package var reasoningEffort: ((AgentTabSession) -> Void)?
        package var mcpControl: ((AgentTabSession, Bool) -> Void)?
        package var hydration: ((AgentTabSession, AgentSessionHydrationProjection) -> Void)?
        package var saveCommitted: ((AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void)?
        package var isAvailable: (() -> Bool)?
        package var admitsNewWork: (() -> Bool)?
        package var isActivelyPresenting: ((AgentTabSession) -> Bool)?
        package var canPublishActiveTranscriptBindings: ((AgentTabSession) -> Bool)?
        package var codexSelection: ((AgentTabSession) -> Void)?
        package var sessionDisplayName: ((AgentTabSession) -> String?)?

        package init(
            activityChanged: @escaping (AgentTabSession, Bool) -> Void,
            refresh: @escaping (AgentTabSession, Bool, AgentSessionPresentationRefreshScope) -> Void,
            turnComplete: @escaping (AgentTabSession) -> Void,
            turnFailed: @escaping (AgentTabSession, String?) -> Void,
            assistantDelta: ((AgentTabSession, Int, UInt64) -> Void)? = nil,
            derivedTranscript: ((AgentTabSession) -> Void)? = nil,
            prepareTerminal: ((AgentTabSession) -> Void)? = nil,
            composerClaim: ((AgentTabSession) -> Void)? = nil,
            composerStartWithdrawal: ((AgentTabSession, UUID) -> Void)? = nil,
            binding: ((AgentTabSession) -> Void)? = nil,
            interaction: ((AgentTabSession) -> Void)? = nil,
            elapsedTime: ((AgentTabSession) -> Void)? = nil,
            runState: ((AgentTabSession) -> Void)? = nil,
            oversightBinding: ((AgentTabSession) -> Void)? = nil,
            oversightProjection: ((AgentTabSession) -> Void)? = nil,
            oversightPolicy: ((AgentTabSession) -> Void)? = nil,
            permissions: ((AgentTabSession) -> Void)? = nil,
            providerSwitchSummary: ((UUID) -> Void)? = nil,
            worktreeOperations: ((AgentTabSession) -> Void)? = nil,
            draftChanged: ((AgentTabSession, String) -> Void)? = nil,
            draftRestored: ((AgentTabSession, AgentComposerDraftRestorationEvent) -> Void)? = nil,
            modelConfiguration: ((AgentTabSession, AgentModelCatalogSelection) -> Void)? = nil,
            reasoningEffort: ((AgentTabSession) -> Void)? = nil,
            mcpControl: ((AgentTabSession, Bool) -> Void)? = nil,
            hydration: ((AgentTabSession, AgentSessionHydrationProjection) -> Void)? = nil,
            saveCommitted: ((AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void)? = nil,
            isAvailable: (() -> Bool)? = nil,
            admitsNewWork: (() -> Bool)? = nil,
            isActivelyPresenting: ((AgentTabSession) -> Bool)? = nil,
            canPublishActiveTranscriptBindings: ((AgentTabSession) -> Bool)? = nil,
            codexSelection: ((AgentTabSession) -> Void)? = nil,
            sessionDisplayName: ((AgentTabSession) -> String?)? = nil
        ) {
            self.activityChanged = activityChanged
            self.refresh = refresh
            self.turnComplete = turnComplete
            self.turnFailed = turnFailed
            self.assistantDelta = assistantDelta
            self.derivedTranscript = derivedTranscript
            self.prepareTerminal = prepareTerminal
            self.composerClaim = composerClaim
            self.composerStartWithdrawal = composerStartWithdrawal
            self.binding = binding
            self.interaction = interaction
            self.elapsedTime = elapsedTime
            self.runState = runState
            self.oversightBinding = oversightBinding
            self.oversightProjection = oversightProjection
            self.oversightPolicy = oversightPolicy
            self.permissions = permissions
            self.providerSwitchSummary = providerSwitchSummary
            self.worktreeOperations = worktreeOperations
            self.draftChanged = draftChanged
            self.draftRestored = draftRestored
            self.modelConfiguration = modelConfiguration
            self.reasoningEffort = reasoningEffort
            self.mcpControl = mcpControl
            self.hydration = hydration
            self.saveCommitted = saveCommitted
            self.isAvailable = isAvailable
            self.admitsNewWork = admitsNewWork
            self.isActivelyPresenting = isActivelyPresenting
            self.canPublishActiveTranscriptBindings = canPublishActiveTranscriptBindings
            self.codexSelection = codexSelection
            self.sessionDisplayName = sessionDisplayName
        }
    }

    /// App-only projection. This sink cannot mutate a view model or supply runtime commands.
    package struct DetachedSink {
        package let turnComplete: (AgentTabSession) -> Void
        package let turnFailed: (AgentTabSession, String?) -> Void
        package let stateChanged: () -> Void

        package init(
            turnComplete: @escaping (AgentTabSession) -> Void,
            turnFailed: @escaping (AgentTabSession, String?) -> Void,
            stateChanged: @escaping () -> Void
        ) {
            self.turnComplete = turnComplete
            self.turnFailed = turnFailed
            self.stateChanged = stateChanged
        }
    }

    package var detachedSink: DetachedSink?
    private let transcriptChanges = PassthroughSubject<ObjectIdentifier?, Never>()

    /// A transcript reader observes values without becoming an interactive presenter.
    package func transcriptChanges(for session: AgentTabSession) -> AnyPublisher<Void, Never> {
        let identity = ObjectIdentifier(session)
        return transcriptChanges.filter { $0 == nil || $0 == identity }.map { _ in () }.eraseToAnyPublisher()
    }

    package func transcriptSnapshotChanged(_ session: AgentTabSession) {
        transcriptChanges.send(ObjectIdentifier(session))
    }

    package func hasPresenter(for session: AgentTabSession) -> Bool {
        sink(for: session) != nil
    }

    package func isActivelyPresenting(_ session: AgentTabSession) -> Bool {
        sink(for: session)?.isActivelyPresenting?(session) == true
    }

    package func canPublishActiveTranscriptBindings(for session: AgentTabSession) -> Bool {
        sink(for: session)?.canPublishActiveTranscriptBindings?(session) ?? true
    }

    package func codexSelectionChanged(_ session: AgentTabSession) {
        sink(for: session)?.codexSelection?(session)
    }

    package func sessionDisplayName(for session: AgentTabSession) -> String? {
        sink(for: session)?.sessionDisplayName?(session)
    }

    package func refreshDetachedState() {
        detachedSink?.stateChanged()
        transcriptChanges.send(nil)
    }

    package struct Attachment: Equatable {
        fileprivate let sessionIdentity: ObjectIdentifier
        fileprivate let generation: UUID
    }

    private struct Entry {
        package weak var session: AgentTabSession?
        package let attachment: Attachment
        package let sink: Sink
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var activeUISyncSuppressionDepth = 0
    /// The bridge's display state for this host. A presenter can attach at any time
    /// and read the same generation-qualified rows.
    package var monitorProjectionStorage: [DomainAgentSessionLinkEndpointIdentity: Any] = [:]

    package func oversightProjectionChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightProjection?(session)
    }

    package func oversightPolicyChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightPolicy?(session)
    }

    package var isActiveUISyncSuppressed: Bool {
        activeUISyncSuppressionDepth > 0
    }

    @discardableResult
    package func withActiveUISyncSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        activeUISyncSuppressionDepth += 1
        defer { activeUISyncSuppressionDepth -= 1 }
        return try body()
    }

    package func composerStartWithdrawn(_ session: AgentTabSession, attemptID: UUID) {
        sink(for: session)?.composerStartWithdrawal?(session, attemptID)
    }

    package func composerClaimChanged(_ session: AgentTabSession) {
        sink(for: session)?.composerClaim?(session)
        requestUIRefresh(for: session, urgent: true)
    }

    package func prepareTerminalPublication(_ session: AgentTabSession) {
        sink(for: session)?.prepareTerminal?(session)
    }

    package func attach(_ session: AgentTabSession, sink: Sink) -> Attachment {
        entries = entries.filter { $0.value.session != nil }
        let attachment = Attachment(sessionIdentity: ObjectIdentifier(session), generation: UUID())
        entries[attachment.sessionIdentity] = Entry(session: session, attachment: attachment, sink: sink)
        refreshDetachedState()
        return attachment
    }

    /// Seed only the exact attachment that survives both authority checks. Projection hooks can
    /// synchronously replace the destination; an obsolete candidate must not remove its successor.
    package func attachCurrent(
        _ session: AgentTabSession,
        sink: Sink,
        isDestinationCurrent: @escaping @MainActor () -> Bool,
        seed: @MainActor (AgentTabSession) -> Void
    ) -> Attachment? {
        guard isDestinationCurrent(), sink.isAvailable?() != false else { return nil }
        var qualifiedSink = sink
        qualifiedSink.isAvailable = { isDestinationCurrent() && sink.isAvailable?() != false }
        let identity = ObjectIdentifier(session)
        let incumbent = entries[identity]
        let attachment = attach(session, sink: qualifiedSink)
        func candidateIsCurrent() -> Bool {
            qualifiedSink.isAvailable?() == true && entries[identity]?.attachment == attachment
        }
        func rollBackCandidate() {
            let validIncumbent = incumbent?.session === session && incumbent?.sink.isAvailable?() != false
            guard entries[identity]?.attachment == attachment else { return }
            entries[identity] = validIncumbent ? incumbent : nil
            refreshDetachedState()
        }
        guard candidateIsCurrent() else {
            rollBackCandidate()
            return nil
        }
        seed(session)
        guard candidateIsCurrent() else {
            rollBackCandidate()
            return nil
        }
        return attachment
    }

    package func detach(_ attachment: Attachment) {
        guard entries[attachment.sessionIdentity]?.attachment == attachment else { return }
        entries.removeValue(forKey: attachment.sessionIdentity)
        refreshDetachedState()
    }

    package func currentAttachment(for session: AgentTabSession) -> Attachment? {
        qualifiedEntry(for: session)?.attachment
    }

    /// A closing presenter can still receive terminal projection without admitting work.
    package func admissionAttachment(for session: AgentTabSession) -> Attachment? {
        let identity = ObjectIdentifier(session)
        guard let entry = qualifiedEntry(for: session), entry.sink.admitsNewWork?() != false,
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry.attachment
    }

    private func qualifiedEntry(for session: AgentTabSession) -> Entry? {
        let identity = ObjectIdentifier(session)
        guard let entry = entries[identity], entry.session === session,
              entry.sink.isAvailable?() != false,
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry
    }

    private func sink(for session: AgentTabSession) -> Sink? {
        qualifiedEntry(for: session)?.sink
    }

    package func assistantDeltaApplied(_ session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64) {
        sink(for: session)?.assistantDelta?(session, sourceItemsRevision, flushGeneration)
        transcriptSnapshotChanged(session)
    }

    package func mcpControlChanged(_ session: AgentTabSession, controlled: Bool) {
        if let sink = sink(for: session) { sink.mcpControl?(session, controlled) }
        else { refreshDetachedState() }
    }

    package func hydrationProjected(_ session: AgentTabSession, event: AgentSessionHydrationProjection) {
        sink(for: session)?.hydration?(session, event)
        transcriptSnapshotChanged(session)
    }

    package func sessionSaveCommitted(_ session: AgentTabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        sink(for: session)?.saveCommitted?(session, receipt, canonicalItemCount)
        transcriptSnapshotChanged(session)
    }

    package func permissionsChanged(_ session: AgentTabSession) {
        sink(for: session)?.permissions?(session)
    }

    package func worktreeOperationsChanged(_ session: AgentTabSession) {
        sink(for: session)?.worktreeOperations?(session)
    }

    package func draftChanged(_ session: AgentTabSession, previousText: String) {
        sink(for: session)?.draftChanged?(session, previousText)
    }

    package func draftRestored(_ session: AgentTabSession, event: AgentComposerDraftRestorationEvent) {
        sink(for: session)?.draftRestored?(session, event)
    }

    package func modelConfigurationChanged(_ session: AgentTabSession, selection: AgentModelCatalogSelection) {
        sink(for: session)?.modelConfiguration?(session, selection)
    }

    package func reasoningEffortChanged(_ session: AgentTabSession) {
        sink(for: session)?.reasoningEffort?(session)
    }

    package func oversightBindingChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightBinding?(session)
    }

    package func runStateChanged(_ session: AgentTabSession) {
        if let sink = sink(for: session) {
            sink.runState?(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func elapsedTimeChanged(_ session: AgentTabSession) {
        sink(for: session)?.elapsedTime?(session)
    }

    package func providerSwitchSummaryChanged(_ session: AgentTabSession) {
        sink(for: session)?.providerSwitchSummary?(session.tabID)
    }

    package func bindingChanged(_ session: AgentTabSession) {
        if let sink = sink(for: session) {
            sink.binding?(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func interactionChanged(_ session: AgentTabSession) {
        if let sink = sink(for: session) { sink.interaction?(session) }
        else { refreshDetachedState() }
    }

    package func derivedTranscriptChanged(_ session: AgentTabSession) {
        sink(for: session)?.derivedTranscript?(session)
        transcriptSnapshotChanged(session)
    }

    package static func applyRunActivity(to session: AgentTabSession, isActive: Bool) {
        if isActive {
            if session.activeAgentRunStartedAt == nil { session.activeAgentRunStartedAt = Date() }
        } else {
            session.activeAgentRunStartedAt = nil
            session.deferredActiveAgentRunTimerRollback = nil
        }
    }

    package func setAgentRunActive(_ session: AgentTabSession, isActive: Bool) {
        Self.applyRunActivity(to: session, isActive: isActive)
        sink(for: session)?.activityChanged(session, isActive)
    }

    package func requestUIRefresh(for session: AgentTabSession, urgent: Bool = false, scope: AgentSessionPresentationRefreshScope = .full) {
        sink(for: session)?.refresh(session, urgent, scope)
        transcriptSnapshotChanged(session)
    }

    package func makeRunHooks() -> AgentRunPresentationHooks {
        .init(
            setAgentRunActive: { [self] session, isActive in
                setAgentRunActive(session, isActive: isActive)
            },
            requestUIRefresh: { [self] session, urgent in requestUIRefresh(for: session, urgent: urgent) },
            notifyAgentTurnComplete: { [self] session in
                if let sink = sink(for: session) { sink.turnComplete(session) }
                else { detachedSink?.turnComplete(session) }
            },
            notifyAgentTurnFailed: { [self] session, error in
                if let sink = sink(for: session) { sink.turnFailed(session, error) }
                else { detachedSink?.turnFailed(session, error) }
            }
        )
    }
}

package extension AgentSessionRuntimeStore {
    internal typealias IndexCommits = PassthroughSubject<(WriterIdentity, AgentSessionIndexEntry), Never>

    internal func publishIndexCommit(_ receipt: AgentSessionSaveRuntime.Receipt, writer: Writer, count: Int) {
        let payload = receipt.payload
        guard let parent = payload.parentSessionID, parent == writer.session.parentSessionID,
              receipt.writerIdentity == writer.identity, receipt.binding == writer.restoration,
              payload.id == writer.identity.sessionID, payload.workspaceID == writer.identity.workspaceID,
              payload.composeTabID == writer.binding.tabID,
              indexedRetainedChild(workspaceID: writer.identity.workspaceID, sessionID: payload.id)?.identity == writer.identity else { return }
        indexCommits.send((writer.identity, AgentSessionRestoreSupport.buildSidebarIndexEntry(
            from: payload, tabID: writer.binding.tabID, name: payload.name, itemCount: count
        )))
    }

    func observeIndexCommits(_ receive: @escaping (WriterIdentity, AgentSessionIndexEntry) -> Void) -> AnyCancellable {
        indexCommits.sink { [weak self] identity, entry in
            // A previous subscriber can synchronously replace the binding.
            guard self?.indexedRetainedChild(workspaceID: identity.workspaceID, sessionID: entry.id)?.identity == identity else { return }
            receive(identity, entry)
        }
    }
}
