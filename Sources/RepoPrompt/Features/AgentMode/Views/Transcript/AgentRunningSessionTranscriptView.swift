import RepoPromptDomainRuntime
import SwiftUI

struct AgentRunningSessionTranscriptSheet: ViewModifier {
    @Bindable var store: AgentRunningSessionTranscriptStore
    let windowID: Int

    func body(content: Content) -> some View {
        content.sheet(item: $store.transcript) { transcript in
            AgentRunningSessionTranscriptView(transcript: transcript, windowID: windowID)
        }
    }
}

struct AgentRunningSessionTranscriptView: View {
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int
    var isSheet = true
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
                if isSheet {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding()
            Divider()
            AgentSessionTranscriptRows(transcript: transcript, windowID: windowID)
        }
        .frame(minWidth: isSheet ? 540 : nil, idealWidth: isSheet ? 760 : nil, minHeight: isSheet ? 340 : nil, idealHeight: isSheet ? 600 : nil)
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

private struct AgentSessionTranscriptRows: View {
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int

    var body: some View {
        if let snapshot = transcript.snapshot {
            if snapshot.archivedRows.isEmpty, snapshot.workingRows.isEmpty {
                ContentUnavailableView("No messages yet", systemImage: "text.bubble")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !snapshot.archivedRows.isEmpty {
                            TranscriptRowStack(rows: snapshot.archivedRows, spacing: 12) { row in
                                AgentMessageBubble(item: row, windowID: windowID, isReadOnly: true)
                            }
                        }
                        if !snapshot.workingRows.isEmpty {
                            TranscriptRowStack(rows: snapshot.workingRows, spacing: 12) { row in
                                AgentMessageBubble(item: row, windowID: windowID, isReadOnly: true)
                            }
                        }
                    }
                    .padding()
                }
                .defaultScrollAnchor(.bottom)
                .accessibilityIdentifier("agentRunningSessionTranscript")
            }
        } else if transcript.isLoading {
            ProgressView("Loading session…")
        } else {
            ContentUnavailableView("Session unavailable", systemImage: "text.bubble")
        }
    }
}

/// This pane keeps its own scroll and input state. Only value snapshots
/// arrive here. The existing owner handles every submission and approval.
struct AgentSharedSessionView: View {
    let projection: AgentWindowSessionProjection
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int
    let draft: AgentWindowSessionDraft

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(transcript.title).font(.headline).lineLimit(1)
                Spacer()
                if transcript.isDetached {
                    Button("Continue Here") {
                        Task { await projection.resumeHere() }
                    }
                } else {
                    Button("Show Original Window") {
                        Task { await projection.reveal() }
                    }
                }
            }
            .padding()
            Divider()
            AgentSessionTranscriptRows(transcript: transcript, windowID: windowID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            // Preserve the pending send and its result across a writer detach or reload.
            AgentSharedSessionComposerBar(
                projection: projection,
                draft: draft,
                canSend: !transcript.isDetached && transcript.snapshot != nil
            )
        }
    }
}

/// Isolates draft typing from `AgentSharedSessionView` so keystrokes never re-evaluate
/// the shared transcript stack.
private struct AgentSharedSessionComposerBar: View {
    let projection: AgentWindowSessionProjection
    @ObservedObject var draft: AgentWindowSessionDraft
    let canSend: Bool
    @State private var sending = false
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            if let notice { Text(notice).foregroundStyle(.secondary).padding(.horizontal) }
            if canSend {
                HStack {
                    TextField("Message this session", text: $draft.text, axis: .vertical)
                        .lineLimit(1 ... 8)
                        .onSubmit { send() }
                    Button("Send") { send() }
                        .disabled(sending || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding()
            }
        }
    }

    private func send() {
        let text = draft.text
        guard canSend, !sending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sending = true
        notice = nil
        Task {
            defer { sending = false }
            switch await projection.send(text) {
            case .submitted:
                if draft.text == text { draft.text = "" }
            case let .blocked(message):
                notice = message
            }
        }
    }
}
