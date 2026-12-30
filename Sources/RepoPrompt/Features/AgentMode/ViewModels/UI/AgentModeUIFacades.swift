import Foundation
import RepoPromptInstrumentation

@MainActor
final class AgentModeUIFacades {
    let composer = AgentComposerUIStore()
    let statusPills = AgentStatusPillsUIStore()
    let runtimeMetrics = AgentRuntimeMetricsUIStore()
    let contextDrawer = AgentContextDrawerUIStore()
    let sessionSidebar = AgentSessionSidebarUIStore()
    let transcript: AgentTranscriptUIStore
    let sharedSession = AgentWindowSessionStore()
    let peerSessionIndex = AgentPeerSessionIndexObserver()
    let runningSessionTranscript = AgentRunningSessionTranscriptStore()
    let runInteraction = AgentRunInteractionUIStore()
    let sessionBanners = AgentSessionBannerUIStore()

    /// Mounted views own the store. Its callbacks retain the window that owns this facade.
    private weak var cachedRootsSidebarStore: AgentWorkspaceRootsSidebarStore?

    func rootsSidebarStore(make: () -> AgentWorkspaceRootsSidebarStore) -> AgentWorkspaceRootsSidebarStore {
        if let cachedRootsSidebarStore {
            return cachedRootsSidebarStore
        }
        let store = make()
        cachedRootsSidebarStore = store
        return store
    }

    init(
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        disclosures: AgentTranscriptDisclosureStore? = nil
    ) {
        transcript = AgentTranscriptUIStore(disclosures: disclosures)
        composer.perfRecorder = perfRecorder
        statusPills.perfRecorder = perfRecorder
        runtimeMetrics.perfRecorder = perfRecorder
        sessionSidebar.perfRecorder = perfRecorder
        transcript.perfRecorder = perfRecorder
        runInteraction.perfRecorder = perfRecorder
        sessionBanners.perfRecorder = perfRecorder
    }
}
