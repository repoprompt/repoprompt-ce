import RepoPromptInstrumentation
import SwiftUI

package extension EnvironmentValues {
    @Entry var agentModePerfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
}
