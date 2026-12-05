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
        let stashed = workspace.stashedTabs.lazy.map(\.tab).filter { $0.id == tabID }
        let matches = Array(tabs.prefix(2)) + Array(stashed.prefix(2))
        guard matches.count == 1, let tab = matches.first, let sessionID = tab.activeAgentSessionID,
              expectedSessionID == nil || expectedSessionID == sessionID,
              let transcript = runtimeSessionStore.runningSessionTranscript(
                  workspaceID: workspace.id, tabID: tabID, sessionID: sessionID, title: tab.name
              )
        else { return false }
        ui.runningSessionTranscript.transcript = transcript
        return true
    }
}
