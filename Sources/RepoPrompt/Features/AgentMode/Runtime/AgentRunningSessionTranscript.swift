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
    @Published private(set) var snapshot: Snapshot?
    private var observation: AnyCancellable?

    fileprivate init(writer: AgentSessionRuntimeStore.Writer, title: String) {
        self.title = title
        snapshot = Self.makeSnapshot(writer.session)
        let identity = writer.identity
        observation = writer.scope.presentation.transcriptChanges(for: writer.session)
            .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self, weak scope = writer.scope, weak session = writer.session] _ in
                guard let self else { return }
                guard let scope, let session,
                      case let .unique(current) = scope.resolveWriter(workspaceID: identity.workspaceID, sessionID: identity.sessionID),
                      current.identity == identity, current.session === session, session.hasLoadedPersistedState,
                      !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: identity.sessionID)
                else {
                    snapshot = nil
                    observation?.cancel()
                    return
                }
                // Projection invalidations can arrive during terminal publication. Deliver only
                // the committed view and let the host's next refresh supply any remaining changes.
                guard !session.terminalCommitInProgress else { return }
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
        workspaceID: UUID, tabID: UUID, sessionID: UUID, title: String
    ) -> AgentRunningSessionTranscript? {
        guard case let .unique(writer) = resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope !== self, writer.session.tabID == tabID,
              writer.session.hasLoadedPersistedState, !writer.session.terminalCommitInProgress,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !writer.scope.settlement(for: writer.session).canJoinHostDrain
        else { return nil }
        return AgentRunningSessionTranscript(writer: writer, title: title)
    }
}
