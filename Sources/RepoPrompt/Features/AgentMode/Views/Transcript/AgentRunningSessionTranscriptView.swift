import RepoPromptDomainRuntime
import SwiftUI

struct AgentRunningSessionTranscriptSheet: ViewModifier {
    @ObservedObject var store: AgentRunningSessionTranscriptStore
    let windowID: Int

    func body(content: Content) -> some View {
        content.sheet(item: $store.transcript) { transcript in
            AgentRunningSessionTranscriptView(transcript: transcript, windowID: windowID)
        }
    }
}

private struct AgentRunningSessionTranscriptView: View {
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(transcript.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text("Read-only transcript")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let state = transcript.snapshot?.runState {
                    Text(status(for: state))
                        .foregroundStyle(.secondary)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if let snapshot = transcript.snapshot {
                if snapshot.archivedRows.isEmpty, snapshot.workingRows.isEmpty {
                    ContentUnavailableView("No messages yet", systemImage: "text.bubble")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(snapshot.archivedRows) { row in
                                AgentMessageBubble(item: row, windowID: windowID, isReadOnly: true)
                            }
                            ForEach(snapshot.workingRows) { row in
                                AgentMessageBubble(item: row, windowID: windowID, isReadOnly: true)
                            }
                        }
                        .padding()
                    }
                    .defaultScrollAnchor(.bottom)
                    .accessibilityIdentifier("agentRunningSessionTranscript")
                }
            } else {
                ContentUnavailableView("Session unavailable", systemImage: "text.bubble")
            }
        }
        .frame(minWidth: 540, idealWidth: 760, minHeight: 340, idealHeight: 600)
    }

    private func status(for state: AgentSessionRunState) -> String {
        switch state {
        case .running: "Running"
        case .waitingForApproval: "Waiting for approval"
        case .waitingForQuestion, .waitingForUser: "Waiting for input"
        case .completed: "Completed"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .idle: "Idle"
        }
    }
}
