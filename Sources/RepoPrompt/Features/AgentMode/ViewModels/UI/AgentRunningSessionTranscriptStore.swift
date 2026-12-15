import Combine
import Foundation

@MainActor
final class AgentRunningSessionTranscriptStore: ObservableObject {
    @Published var transcript: AgentRunningSessionTranscript?
}

extension AgentModeViewModel {
    @discardableResult
    func presentRunningSessionTranscript(
        tabID: UUID, expectedSessionID: UUID?, in workspace: WorkspaceModel
    ) -> Bool {
        let tabs = workspace.composeTabs.lazy.filter { $0.id == tabID }
        let stashedTabs = workspace.stashedTabs.lazy.map(\.tab)
        let matches = Array(tabs.prefix(2)) + Array(stashedTabs.filter { $0.id == tabID }.prefix(2))
        // The Overseer supplies an exact saved session. A different chat can be selected in
        // that carrier while the historical session still owns a background run.
        guard matches.count == 1, let tab = matches.first,
              let sessionID = expectedSessionID ?? tab.activeAgentSessionID,
              !workspace.composeTabs.contains(where: { $0.id != tabID && $0.activeAgentSessionID == sessionID }),
              !stashedTabs.contains(where: { $0.id != tabID && $0.activeAgentSessionID == sessionID }),
              let transcript = runtimeSessionStore.runningSessionTranscript(
                  workspaceID: workspace.id, tabID: tabID, sessionID: sessionID,
                  title: tab.activeAgentSessionID == sessionID ? tab.name : nil
              )
        else { return false }
        ui.runningSessionTranscript.transcript = transcript
        if sidebarForeignWriters[tabID]?.identity == transcript.writerIdentity {
            acknowledgeSidebarRunAttention(tabID: tabID)
        }
        return true
    }
}
