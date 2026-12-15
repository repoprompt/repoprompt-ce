import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// A value-only view of the exact writer. The observation never acquires a presenter or writer claim.
@MainActor
final class AgentRunningSessionTranscript: ObservableObject, Identifiable {
    struct Snapshot: Equatable {
        let archivedRows: [AgentChatItem]
        let workingRows: [AgentChatItem]
        let runState: AgentSessionRunState
    }

    let id = UUID()
    let title: String
    @Published private(set) var isLoading = false
    @Published private(set) var isDetached = false
    @Published private(set) var snapshot: Snapshot?
    private var observation: AnyCancellable?
    private var deletion: AnyCancellable?
    private var carrier: AnyCancellable?

    init(
        writer: AgentSessionRuntimeStore.Writer, title: String,
        carrierChanges: AnyPublisher<Void, Never>? = nil, selectionIsCurrent: (@MainActor () -> Bool)? = nil
    ) {
        self.title = title
        isDetached = writer.hasDetachedCanonicalHost
        refresh(writer.session, requiresAuthority: selectionIsCurrent != nil)
        let identity = writer.identity
        deletion = AgentSessionDeletionRegistry.shared.observeDeletion(of: identity.sessionID) { [weak self] in
            self?.invalidate()
        }
        // Published workspaces emit before the keyed carrier index is updated.
        carrier = carrierChanges?.receive(on: DispatchQueue.main)
            .sink { [weak self] in
                if selectionIsCurrent?() == false { self?.invalidate() }
            }
        // A competing claim can appear in a different scope without touching this transcript.
        let membership = writer.scope.store.writerRunStateChanges.filter { $0.contains(identity.sessionID) }.map { _ in () }
        observation = writer.scope.presentation.transcriptChanges(for: writer.session)
            .merge(with: membership)
            .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self, weak scope = writer.scope, weak session = writer.session] _ in
                guard let self else { return }
                guard let scope, let session,
                      case let .unique(current) = scope.resolveWriter(workspaceID: identity.workspaceID, sessionID: identity.sessionID),
                      current.identity == identity, current.session === session,
                      !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: identity.sessionID),
                      selectionIsCurrent == nil || (selectionIsCurrent?() == true && current.isRetainedTranscriptSource)
                else {
                    invalidate()
                    return
                }
                let detached = current.hasDetachedCanonicalHost
                if isDetached != detached { isDetached = detached }
                refresh(session, requiresAuthority: selectionIsCurrent != nil)
            }
    }

    private func invalidate() {
        observation?.cancel()
        deletion?.cancel()
        carrier?.cancel()
        isLoading = false
        snapshot = nil
    }

    private func refresh(_ session: AgentTabSession, requiresAuthority: Bool) {
        // Keep the last committed view until the terminal barrier releases.
        if session.terminalCommitInProgress {
            if snapshot == nil { isLoading = true }
            return
        }
        let readiness = session.qualifiedRestorationReadiness
        guard session.hasLoadedPersistedState, !requiresAuthority || readiness.isAuthoritative else {
            snapshot = nil
            if case .failedBeforeConfiguration = readiness.creationState?.phase {
                isLoading = false
            } else {
                isLoading = !readiness.isInterrupted && readiness.terminalFailure == nil
            }
            return
        }
        if isLoading { isLoading = false }
        let updated = Self.makeSnapshot(session)
        if snapshot != updated { snapshot = updated }
    }

    private static func makeSnapshot(_ session: AgentTabSession) -> Snapshot {
        let working = session.workingTranscriptProjection
        let archive = session.archivedTranscriptSnapshot
        let hidden = session.quietLedger.hiddenSourceIDs
        return Snapshot(
            archivedRows: displayRows(archive.rows, blocks: archive.blocks, anchors: archive.rowAnchorIndex, hidden: hidden),
            workingRows: displayRows(working.workingRows, blocks: working.workingBlocks, anchors: working.rowAnchorIndex, hidden: hidden),
            runState: session.runState
        )
    }

    private static func displayRows(
        _ rows: [AgentChatItem], blocks: [AgentTranscriptRenderBlock],
        anchors: [UUID: AgentTranscriptAnchor], hidden: Set<UUID>
    ) -> [AgentChatItem] {
        guard !hidden.isEmpty else { return rows }
        let presentation = AgentTranscriptPresentationSnapshot(visibleBlocks: blocks, visibleRows: rows, rowAnchorIndex: anchors)
        return AgentTranscriptProjectionBuilder.maskForLocalDisplay(
            presentation, archivedBlocks: [], hiddenSourceIDs: hidden
        ).presentation.visibleRows
    }
}

extension AgentSessionRuntimeStore.Writer {
    var isRetainedTranscriptSource: Bool {
        !scope.isAwaitingWorkspaceAdoption && scope.sessionRemovalDrains[ObjectIdentifier(session)] == nil
            && currentCanonicalHost?.workspaceActivation?.retainedCarrierSessionID == identity.sessionID
    }
}

extension AgentSessionRuntimeStore.Scope {
    /// A window already presenting this writer can use its ordinary chat view, even mid-run.
    /// Read access to a different runtime requires the exact saved carrier, never just its tab title.
    func runningSessionTranscript(
        workspaceID: UUID, tabID: UUID, sessionID: UUID, title: String?
    ) -> AgentRunningSessionTranscript? {
        guard case let .unique(writer) = resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope !== self, writer.session.tabID == tabID, writer.session.runState.isActive,
              writer.session.hasLoadedPersistedState, !writer.session.terminalCommitInProgress,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID)
        else { return nil }
        let displayName = title ?? writer.scope.persistence.composition?.displayName(tabID) ?? "Agent Session"
        return AgentRunningSessionTranscript(writer: writer, title: displayName)
    }
}
