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

/// Typed presenter attached to `AgentSessionPresentationRuntime` for an exact `AgentTabSession`.
/// Replaces per-session heap closure bags with direct protocol dispatch.
@MainActor
package protocol AgentSessionPresenter: AnyObject {
    func activityChanged(_ session: AgentTabSession, isActive: Bool)
    func refresh(_ session: AgentTabSession, urgent: Bool, scope: AgentSessionPresentationRefreshScope)
    func turnComplete(_ session: AgentTabSession)
    func turnFailed(_ session: AgentTabSession, error: String?)
    func assistantDelta(_ session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64)
    func derivedTranscript(_ session: AgentTabSession)
    func prepareTerminal(_ session: AgentTabSession)
    func composerClaim(_ session: AgentTabSession)
    func composerStartWithdrawal(_ session: AgentTabSession, attemptID: UUID)
    func binding(_ session: AgentTabSession)
    func interaction(_ session: AgentTabSession)
    func elapsedTime(_ session: AgentTabSession)
    func runState(_ session: AgentTabSession)
    func oversightBinding(_ session: AgentTabSession)
    func oversightProjection(_ session: AgentTabSession)
    func oversightPolicy(_ session: AgentTabSession)
    func permissions(_ session: AgentTabSession)
    func providerSwitchSummary(tabID: UUID)
    func worktreeOperations(_ session: AgentTabSession)
    func draftChanged(_ session: AgentTabSession, previousText: String)
    func draftRestored(_ session: AgentTabSession, event: AgentComposerDraftRestorationEvent)
    func modelConfiguration(_ session: AgentTabSession, selection: AgentModelCatalogSelection)
    func reasoningEffort(_ session: AgentTabSession)
    func mcpControl(_ session: AgentTabSession, controlled: Bool)
    func hydration(_ session: AgentTabSession, event: AgentSessionHydrationProjection)
    func saveCommitted(_ session: AgentTabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int)
    func isAvailable() -> Bool
    func admitsNewWork() -> Bool
    func isActivelyPresenting(_ session: AgentTabSession) -> Bool
    func canPublishActiveTranscriptBindings(for session: AgentTabSession) -> Bool
    func codexSelection(_ session: AgentTabSession)
    func sessionDisplayName(for session: AgentTabSession) -> String?
}

package extension AgentSessionPresenter {
    func activityChanged(_: AgentTabSession, isActive _: Bool) {}
    func refresh(_: AgentTabSession, urgent _: Bool, scope _: AgentSessionPresentationRefreshScope) {}
    func turnComplete(_: AgentTabSession) {}
    func turnFailed(_: AgentTabSession, error _: String?) {}
    func assistantDelta(_: AgentTabSession, sourceItemsRevision _: Int, flushGeneration _: UInt64) {}
    func derivedTranscript(_: AgentTabSession) {}
    func prepareTerminal(_: AgentTabSession) {}
    func composerClaim(_: AgentTabSession) {}
    func composerStartWithdrawal(_: AgentTabSession, attemptID _: UUID) {}
    func binding(_: AgentTabSession) {}
    func interaction(_: AgentTabSession) {}
    func elapsedTime(_: AgentTabSession) {}
    func runState(_: AgentTabSession) {}
    func oversightBinding(_: AgentTabSession) {}
    func oversightProjection(_: AgentTabSession) {}
    func oversightPolicy(_: AgentTabSession) {}
    func permissions(_: AgentTabSession) {}
    func providerSwitchSummary(tabID _: UUID) {}
    func worktreeOperations(_: AgentTabSession) {}
    func draftChanged(_: AgentTabSession, previousText _: String) {}
    func draftRestored(_: AgentTabSession, event _: AgentComposerDraftRestorationEvent) {}
    func modelConfiguration(_: AgentTabSession, selection _: AgentModelCatalogSelection) {}
    func reasoningEffort(_: AgentTabSession) {}
    func mcpControl(_: AgentTabSession, controlled _: Bool) {}
    func hydration(_: AgentTabSession, event _: AgentSessionHydrationProjection) {}
    func saveCommitted(_: AgentTabSession, receipt _: AgentSessionSaveRuntime.Receipt, canonicalItemCount _: Int) {}
    func isAvailable() -> Bool {
        true
    }

    func admitsNewWork() -> Bool {
        true
    }

    func isActivelyPresenting(_: AgentTabSession) -> Bool {
        false
    }

    func canPublishActiveTranscriptBindings(for _: AgentTabSession) -> Bool {
        true
    }

    func codexSelection(_: AgentTabSession) {}
    func sessionDisplayName(for _: AgentTabSession) -> String? {
        nil
    }
}

package extension AgentSessionRuntimeStore {
    /// Store-wide invalidation for readers that have no presentation attachment to the writer.
    internal struct WriterChanges {
        fileprivate let broadcaster = AgentRuntimeEventBroadcaster<Set<UUID>>()
        fileprivate var pending: Set<UUID> = []
    }

    func observeWriterRunStateChanges(_ receive: @escaping (Set<UUID>) -> Void) -> AgentRuntimeSubscription {
        writerChanges.broadcaster.observe(receive)
    }

    /// Deliver after synchronous replacement/rebinding has finished, including both sides of a conflict.
    func invalidateWriterRunState(sessionID: UUID) {
        withdrawStartupCatalog(sessionID: sessionID)
        let schedule = writerChanges.pending.isEmpty
        writerChanges.pending.insert(sessionID)
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let changed = writerChanges.pending
            writerChanges.pending = []
            writerChanges.broadcaster.send(changed)
        }
    }
}

/// Optional exact-object presentation attachment. This is not a writer registration or a run
/// lifecycle owner: detach only stops projections. Runtime activity is updated even when no
/// presenter exists, and a late detach token cannot disconnect a newer presenter.
@MainActor
package final class AgentSessionPresentationRuntime {
    package typealias DestinationCurrentCheck = @MainActor () -> Bool

    package init() {}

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

    package enum TranscriptReaderKind: Equatable, Hashable {
        case interactive
        case peer
    }

    package struct TranscriptReaderToken: Equatable, Hashable {
        fileprivate let sessionIdentity: ObjectIdentifier
        fileprivate let readerID: UUID
        package let kind: TranscriptReaderKind
    }

    package struct DisplayReaderSnapshot: Equatable {
        fileprivate let sessionIdentity: ObjectIdentifier
        fileprivate let readerIDs: Set<UUID>
        fileprivate let wasInteractivePresenter: Bool
    }

    private struct TranscriptReaderEntry {
        weak var session: AgentTabSession?
        let token: TranscriptReaderToken
    }

    package var detachedSink: DetachedSink?
    private let transcriptChanges = AgentRuntimeEventBroadcaster<ObjectIdentifier?>()
    private var transcriptReaders: [ObjectIdentifier: [UUID: TranscriptReaderEntry]] = [:]
    private var transcriptReaderGenerations: [ObjectIdentifier: UInt64] = [:]

    /// Registers explicit transcript display demand keyed by writer incarnation and reader token.
    /// Cancelling the returned subscription (or releasing it) removes only that exact reader token.
    package func registerTranscriptReader(
        for session: AgentTabSession,
        kind: TranscriptReaderKind
    ) -> (token: TranscriptReaderToken, subscription: AgentRuntimeSubscription) {
        let identity = ObjectIdentifier(session)
        pruneDeadTranscriptReaders(for: identity)
        let token = TranscriptReaderToken(sessionIdentity: identity, readerID: UUID(), kind: kind)
        transcriptReaders[identity, default: [:]][token.readerID] = TranscriptReaderEntry(
            session: session,
            token: token
        )
        transcriptReaderGenerations[identity, default: 0] &+= 1
        let subscription = AgentRuntimeSubscription { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.unregisterTranscriptReader(token)
                }
            } else {
                Task { [weak self] in
                    await self?.unregisterTranscriptReader(token)
                }
            }
        }
        return (token, subscription)
    }

    /// Synchronously unregisters the exact reader token if it is still installed.
    package func unregisterTranscriptReader(_ token: TranscriptReaderToken) {
        guard var byID = transcriptReaders[token.sessionIdentity],
              byID.removeValue(forKey: token.readerID) != nil
        else {
            return
        }
        if byID.isEmpty {
            transcriptReaders.removeValue(forKey: token.sessionIdentity)
        } else {
            transcriptReaders[token.sessionIdentity] = byID
        }
        transcriptReaderGenerations[token.sessionIdentity, default: 0] &+= 1
    }

    package func isTranscriptReaderCurrent(
        _ token: TranscriptReaderToken,
        for session: AgentTabSession
    ) -> Bool {
        let identity = ObjectIdentifier(session)
        guard token.sessionIdentity == identity,
              let entry = transcriptReaders[identity]?[token.readerID],
              entry.session === session
        else {
            return false
        }
        return true
    }

    package func transcriptReaderGeneration(for session: AgentTabSession) -> UInt64 {
        transcriptReaderGenerations[ObjectIdentifier(session)] ?? 0
    }

    package func hasRegisteredTranscriptReader(
        for session: AgentTabSession,
        kind: TranscriptReaderKind? = nil
    ) -> Bool {
        let identity = ObjectIdentifier(session)
        pruneDeadTranscriptReaders(for: identity)
        guard let byID = transcriptReaders[identity] else { return false }
        return byID.values.contains { entry in
            entry.session === session && (kind == nil || entry.token.kind == kind)
        }
    }

    /// Whether any interactive pane or live peer transcript reader currently requires display projections.
    package func hasTranscriptDisplayReaders(for session: AgentTabSession) -> Bool {
        hasRegisteredTranscriptReader(for: session) || isActivelyPresenting(session)
    }

    package func captureDisplayReaderSnapshot(for session: AgentTabSession) -> DisplayReaderSnapshot {
        let identity = ObjectIdentifier(session)
        pruneDeadTranscriptReaders(for: identity)
        let readerIDs: Set<UUID> = if let byID = transcriptReaders[identity] {
            Set(byID.values.compactMap { $0.session === session ? $0.token.readerID : nil })
        } else {
            []
        }
        return DisplayReaderSnapshot(
            sessionIdentity: identity,
            readerIDs: readerIDs,
            wasInteractivePresenter: isActivelyPresenting(session)
        )
    }

    /// True while at least one originating display reader from `snapshot` is still attached.
    /// Rejects delayed builds whose originating reader detached (even if a newer reader attached later).
    package func isDisplayReaderSnapshotStillRelevant(
        _ snapshot: DisplayReaderSnapshot,
        for session: AgentTabSession
    ) -> Bool {
        let identity = ObjectIdentifier(session)
        guard snapshot.sessionIdentity == identity else { return false }
        if snapshot.wasInteractivePresenter, isActivelyPresenting(session) {
            return true
        }
        guard !snapshot.readerIDs.isEmpty else { return false }
        pruneDeadTranscriptReaders(for: identity)
        guard let byID = transcriptReaders[identity] else { return false }
        return snapshot.readerIDs.contains { readerID in
            byID[readerID]?.session === session
        }
    }

    private func pruneDeadTranscriptReaders(for identity: ObjectIdentifier) {
        guard var byID = transcriptReaders[identity] else { return }
        let previousCount = byID.count
        byID = byID.filter { $0.value.session != nil }
        guard byID.count != previousCount else { return }
        if byID.isEmpty {
            transcriptReaders.removeValue(forKey: identity)
        } else {
            transcriptReaders[identity] = byID
        }
    }

    /// A transcript reader observes values without becoming an interactive presenter.
    /// Registers peer display demand for the lifetime of the returned subscription.
    package func observeTranscriptChanges(
        for session: AgentTabSession,
        _ receive: @escaping () -> Void
    ) -> AgentRuntimeSubscription {
        observeTranscriptChangesWithReader(for: session, kind: .peer) { _ in
            receive()
        }.subscription
    }

    /// Registers a token-qualified transcript display reader and delivers changes only while
    /// that exact reader token remains installed for the session.
    package func observeTranscriptChangesWithReader(
        for session: AgentTabSession,
        kind: TranscriptReaderKind = .peer,
        _ receive: @escaping (TranscriptReaderToken) -> Void
    ) -> (token: TranscriptReaderToken, subscription: AgentRuntimeSubscription) {
        let identity = ObjectIdentifier(session)
        pruneDeadTranscriptReaders(for: identity)
        let token = TranscriptReaderToken(sessionIdentity: identity, readerID: UUID(), kind: kind)
        transcriptReaders[identity, default: [:]][token.readerID] = TranscriptReaderEntry(
            session: session,
            token: token
        )
        transcriptReaderGenerations[identity, default: 0] &+= 1
        let observer = transcriptChanges.observe { [weak self, weak session] changedIdentity in
            guard changedIdentity == nil || changedIdentity == identity else { return }
            guard let self, let session, isTranscriptReaderCurrent(token, for: session) else { return }
            receive(token)
        }
        let subscription = AgentRuntimeSubscription { [weak self] in
            observer.cancel()
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.unregisterTranscriptReader(token)
                }
            } else {
                Task { [weak self] in
                    await self?.unregisterTranscriptReader(token)
                }
            }
        }
        return (token, subscription)
    }

    package func transcriptSnapshotChanged(_ session: AgentTabSession) {
        transcriptChanges.send(ObjectIdentifier(session))
    }

    package func notifyTranscriptReaders() {
        transcriptChanges.send(nil)
    }

    package func hasPresenter(for session: AgentTabSession) -> Bool {
        presenter(for: session) != nil
    }

    package func isActivelyPresenting(_ session: AgentTabSession) -> Bool {
        presenter(for: session)?.isActivelyPresenting(session) == true
    }

    package func canPublishActiveTranscriptBindings(for session: AgentTabSession) -> Bool {
        presenter(for: session)?.canPublishActiveTranscriptBindings(for: session) ?? true
    }

    package func codexSelectionChanged(_ session: AgentTabSession) {
        presenter(for: session)?.codexSelection(session)
    }

    package func sessionDisplayName(for session: AgentTabSession) -> String? {
        presenter(for: session)?.sessionDisplayName(for: session)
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
        weak var session: AgentTabSession?
        let attachment: Attachment
        let presenter: any AgentSessionPresenter
        let isDestinationCurrent: DestinationCurrentCheck?
    }

    private func isEntryAvailable(_ entry: Entry) -> Bool {
        if let isDestinationCurrent = entry.isDestinationCurrent, !isDestinationCurrent() {
            return false
        }
        return entry.presenter.isAvailable()
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var activeUISyncSuppressionDepth = 0
    /// The bridge's display state for this host. A presenter can attach at any time
    /// and read the same generation-qualified rows.
    package var monitorProjectionStorage: [DomainAgentSessionLinkEndpointIdentity: Any] = [:]

    package func oversightProjectionChanged(_ session: AgentTabSession) {
        presenter(for: session)?.oversightProjection(session)
    }

    package func oversightPolicyChanged(_ session: AgentTabSession) {
        presenter(for: session)?.oversightPolicy(session)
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
        presenter(for: session)?.composerStartWithdrawal(session, attemptID: attemptID)
    }

    package func composerClaimChanged(_ session: AgentTabSession) {
        presenter(for: session)?.composerClaim(session)
        requestUIRefresh(for: session, urgent: true)
    }

    package func prepareTerminalPublication(_ session: AgentTabSession) {
        presenter(for: session)?.prepareTerminal(session)
    }

    package func attach(_ session: AgentTabSession, presenter: any AgentSessionPresenter) -> Attachment {
        attach(session, presenter: presenter, isDestinationCurrent: nil)
    }

    private func attach(
        _ session: AgentTabSession,
        presenter: any AgentSessionPresenter,
        isDestinationCurrent: DestinationCurrentCheck?
    ) -> Attachment {
        entries = entries.filter { $0.value.session != nil }
        let attachment = Attachment(sessionIdentity: ObjectIdentifier(session), generation: UUID())
        entries[attachment.sessionIdentity] = Entry(
            session: session,
            attachment: attachment,
            presenter: presenter,
            isDestinationCurrent: isDestinationCurrent
        )
        refreshDetachedState()
        return attachment
    }

    /// Seed only the exact attachment that survives both authority checks. Projection hooks can
    /// synchronously replace the destination; an obsolete candidate must not remove its successor.
    package func attachCurrent(
        _ session: AgentTabSession,
        presenter: any AgentSessionPresenter,
        isDestinationCurrent: @escaping DestinationCurrentCheck,
        seed: (AgentTabSession) -> Void
    ) -> Attachment? {
        guard isDestinationCurrent(), presenter.isAvailable() else { return nil }
        let identity = ObjectIdentifier(session)
        let incumbent = entries[identity]
        let attachment = attach(session, presenter: presenter, isDestinationCurrent: isDestinationCurrent)
        func candidateIsCurrent() -> Bool {
            isDestinationCurrent() && presenter.isAvailable() && entries[identity]?.attachment == attachment
        }
        func rollBackCandidate() {
            let validIncumbent = incumbent.map { $0.session === session && isEntryAvailable($0) } == true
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
        guard let entry = qualifiedEntry(for: session), entry.presenter.admitsNewWork(),
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry.attachment
    }

    private func qualifiedEntry(for session: AgentTabSession) -> Entry? {
        let identity = ObjectIdentifier(session)
        guard let entry = entries[identity], entry.session === session,
              isEntryAvailable(entry),
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry
    }

    private func presenter(for session: AgentTabSession) -> (any AgentSessionPresenter)? {
        qualifiedEntry(for: session)?.presenter
    }

    package func assistantDeltaApplied(_ session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64) {
        presenter(for: session)?.assistantDelta(session, sourceItemsRevision: sourceItemsRevision, flushGeneration: flushGeneration)
        transcriptSnapshotChanged(session)
    }

    package func mcpControlChanged(_ session: AgentTabSession, controlled: Bool) {
        if let presenter = presenter(for: session) {
            presenter.mcpControl(session, controlled: controlled)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func hydrationProjected(_ session: AgentTabSession, event: AgentSessionHydrationProjection) {
        presenter(for: session)?.hydration(session, event: event)
        transcriptSnapshotChanged(session)
    }

    package func sessionSaveCommitted(_ session: AgentTabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        presenter(for: session)?.saveCommitted(session, receipt: receipt, canonicalItemCount: canonicalItemCount)
        transcriptSnapshotChanged(session)
    }

    package func permissionsChanged(_ session: AgentTabSession) {
        presenter(for: session)?.permissions(session)
        transcriptSnapshotChanged(session)
    }

    package func worktreeOperationsChanged(_ session: AgentTabSession) {
        presenter(for: session)?.worktreeOperations(session)
        transcriptSnapshotChanged(session)
    }

    package func draftChanged(_ session: AgentTabSession, previousText: String) {
        presenter(for: session)?.draftChanged(session, previousText: previousText)
    }

    package func draftRestored(_ session: AgentTabSession, event: AgentComposerDraftRestorationEvent) {
        presenter(for: session)?.draftRestored(session, event: event)
    }

    package func modelConfigurationChanged(_ session: AgentTabSession, selection: AgentModelCatalogSelection) {
        presenter(for: session)?.modelConfiguration(session, selection: selection)
        transcriptSnapshotChanged(session)
    }

    package func reasoningEffortChanged(_ session: AgentTabSession) {
        presenter(for: session)?.reasoningEffort(session)
        transcriptSnapshotChanged(session)
    }

    package func oversightBindingChanged(_ session: AgentTabSession) {
        presenter(for: session)?.oversightBinding(session)
    }

    package func runStateChanged(_ session: AgentTabSession) {
        if let presenter = presenter(for: session) {
            presenter.runState(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func elapsedTimeChanged(_ session: AgentTabSession) {
        presenter(for: session)?.elapsedTime(session)
    }

    package func providerSwitchSummaryChanged(_ session: AgentTabSession) {
        presenter(for: session)?.providerSwitchSummary(tabID: session.tabID)
    }

    package func bindingChanged(_ session: AgentTabSession) {
        if let presenter = presenter(for: session) {
            presenter.binding(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func interactionChanged(_ session: AgentTabSession) {
        if let presenter = presenter(for: session) {
            presenter.interaction(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func derivedTranscriptChanged(_ session: AgentTabSession) {
        presenter(for: session)?.derivedTranscript(session)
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
        presenter(for: session)?.activityChanged(session, isActive: isActive)
    }

    package func requestUIRefresh(for session: AgentTabSession, urgent: Bool = false, scope: AgentSessionPresentationRefreshScope = .full) {
        presenter(for: session)?.refresh(session, urgent: urgent, scope: scope)
        transcriptSnapshotChanged(session)
    }

    package func makeRunHooks() -> AgentRunPresentationHooks {
        .init(
            setAgentRunActive: { [self] session, isActive in
                setAgentRunActive(session, isActive: isActive)
            },
            requestUIRefresh: { [self] session, urgent in requestUIRefresh(for: session, urgent: urgent) },
            notifyAgentTurnComplete: { [self] session in
                if let presenter = presenter(for: session) { presenter.turnComplete(session) }
                else { detachedSink?.turnComplete(session) }
            },
            notifyAgentTurnFailed: { [self] session, error in
                if let presenter = presenter(for: session) { presenter.turnFailed(session, error: error) }
                else { detachedSink?.turnFailed(session, error) }
            }
        )
    }
}

package extension AgentSessionRuntimeStore {
    internal typealias IndexCommits = AgentRuntimeEventBroadcaster<(WriterIdentity, AgentSessionIndexEntry)>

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

    func observeIndexCommits(_ receive: @escaping (WriterIdentity, AgentSessionIndexEntry) -> Void) -> AgentRuntimeSubscription {
        indexCommits.observe { [weak self] identity, entry in
            // A previous subscriber can synchronously replace the binding.
            guard self?.indexedRetainedChild(workspaceID: identity.workspaceID, sessionID: entry.id)?.identity == identity else { return }
            receive(identity, entry)
        }
    }
}
