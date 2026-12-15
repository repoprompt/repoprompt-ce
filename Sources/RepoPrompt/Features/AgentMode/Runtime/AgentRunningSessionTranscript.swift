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
    let writerIdentity: AgentSessionRuntimeStore.WriterIdentity
    let title: String
    @Published private(set) var isLoading = false
    @Published private(set) var isDetached = false
    @Published private(set) var snapshot: Snapshot?
    private var observation: AnyCancellable?

    init(writer: AgentSessionRuntimeStore.Writer, title: String) {
        writerIdentity = writer.identity
        self.title = title
        isDetached = writer.hasDetachedCanonicalHost
        isLoading = !writer.session.hasLoadedPersistedState || writer.session.terminalCommitInProgress
        snapshot = isLoading ? nil : Self.makeSnapshot(writer.session)
        let identity = writer.identity
        observation = writer.scope.presentation.transcriptChanges(for: writer.session)
            .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self, weak scope = writer.scope, weak session = writer.session] _ in
                guard let self else { return }
                guard let scope, let session,
                      case let .unique(current) = scope.resolveWriter(workspaceID: identity.workspaceID, sessionID: identity.sessionID),
                      current.identity == identity, current.session === session,
                      !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: identity.sessionID)
                else {
                    isLoading = false
                    snapshot = nil
                    observation?.cancel()
                    return
                }
                let detached = current.hasDetachedCanonicalHost
                if isDetached != detached { isDetached = detached }
                // The terminal barrier publishes a new invalidation when it releases the committed view.
                guard !session.terminalCommitInProgress else { return }
                guard session.hasLoadedPersistedState else {
                    isLoading = true
                    snapshot = nil
                    return
                }
                if isLoading { isLoading = false }
                let updated = Self.makeSnapshot(session)
                if snapshot != updated { snapshot = updated }
            }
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
