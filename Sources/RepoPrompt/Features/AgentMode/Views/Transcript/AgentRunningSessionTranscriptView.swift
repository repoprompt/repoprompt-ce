import Combine
import RepoPromptAgentRuntime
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

private enum AgentSessionTranscriptPresentation {
    static func statusLabel(for state: AgentSessionRunState, isStopping: Bool) -> String {
        if isStopping { return "Stopping…" }
        switch state {
        case .running: return "Running"
        case .waitingForApproval: return "Waiting for approval"
        case .waitingForQuestion, .waitingForUser: return "Waiting for input"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .idle: return "Idle"
        }
    }

    static func statusTint(for state: AgentSessionRunState, isStopping: Bool) -> Color {
        if isStopping { return .orange }
        switch state {
        case .running: return .accentColor
        case .waitingForApproval: return .orange
        case .waitingForQuestion, .waitingForUser: return .blue
        case .completed: return .green
        case .failed: return .red
        case .cancelled, .idle: return .secondary
        }
    }

    static func modelSummary(for snapshot: AgentRunningSessionTranscript.Snapshot) -> String {
        let provider = snapshot.providerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = snapshot.modelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !model.isEmpty {
            if !provider.isEmpty, !model.localizedCaseInsensitiveContains(provider) {
                parts.append(provider)
            }
            parts.append(model)
        } else if !provider.isEmpty {
            parts.append(provider)
        }
        if let effort = snapshot.effortDisplayName, !effort.isEmpty {
            parts.append(effort)
        }
        return parts.joined(separator: " · ")
    }
}

private struct AgentRunningSessionTranscriptView: View {
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(transcript.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: 6) {
                        Text("Read-only transcript")
                        if let snapshot = transcript.snapshot {
                            let summary = AgentSessionTranscriptPresentation.modelSummary(for: snapshot)
                            if !summary.isEmpty {
                                Text("·")
                                Text(summary)
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                if let snapshot = transcript.snapshot {
                    AgentSharedSessionStatusBadge(
                        state: snapshot.runState,
                        isStopping: snapshot.isStopping,
                        runningStatusText: nil
                    )
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            AgentSessionTranscriptRows(transcript: transcript, windowID: windowID, projection: nil)
        }
        .frame(minWidth: 540, idealWidth: 760, minHeight: 340, idealHeight: 600)
    }
}

private struct AgentSharedSessionStatusBadge: View {
    let state: AgentSessionRunState
    let isStopping: Bool
    let runningStatusText: String?

    var body: some View {
        let label = AgentSessionTranscriptPresentation.statusLabel(for: state, isStopping: isStopping)
        let tint = AgentSessionTranscriptPresentation.statusTint(for: state, isStopping: isStopping)
        HStack(spacing: 5) {
            if state == .running || isStopping {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
            }
            Text(runningStatusText ?? label)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.1), in: Capsule())
    }
}

private struct AgentSessionTranscriptRows: View {
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int
    let projection: AgentWindowSessionProjection?

    var body: some View {
        if let snapshot = transcript.snapshot {
            let hasRows = !snapshot.archivedRows.isEmpty || !snapshot.workingRows.isEmpty
            let hasInteractiveTail = projection != nil && (snapshot.pendingInteraction != nil || snapshot.runState == .running)
            if !hasRows, !hasInteractiveTail {
                ContentUnavailableView("No messages yet", systemImage: "text.bubble")
            } else {
                ScrollViewReader { proxy in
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
                            if let projection {
                                if snapshot.runState == .running {
                                    HStack(spacing: 8) {
                                        ProgressView()
                                            .controlSize(.small)
                                        Text(snapshot.runningStatusText ?? "Running…")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.top, 4)
                                }
                                // Delegation approvals belong to the loaded requester window only.
                                if let pending = snapshot.pendingInteraction {
                                    AgentSharedSessionPendingInteractionView(
                                        pending: pending,
                                        target: snapshot.turn.cancellation,
                                        projection: projection
                                    )
                                    .id(projection.id)
                                }
                            }
                        }
                        .padding()
                    }
                    .defaultScrollAnchor(.bottom)
                    .accessibilityIdentifier("agentRunningSessionTranscript")
                    .onReceive(projection?.revealRequests ?? Empty<UUID, Never>().eraseToAnyPublisher()) { tabID in
                        guard let projection, projection.tabID == tabID, snapshot.pendingInteraction != nil else { return }
                        proxy.scrollTo(projection.id, anchor: .bottom)
                    }
                }
            }
        } else if transcript.isLoading {
            ProgressView("Loading session…")
        } else {
            ContentUnavailableView("Session unavailable", systemImage: "text.bubble")
        }
    }
}

private struct AgentSharedSessionPendingInteractionView: View {
    let pending: AgentRunningSessionTranscript.PendingInteraction
    let target: AgentRunCancelTarget
    let projection: AgentWindowSessionProjection

    var body: some View {
        switch pending {
        case let .codexHookReview(request, _):
            CodexHookReviewCard(
                request: request,
                isStrictModeEnabled: { projection.isCodexHookApprovalStrictModeEnabled() },
                onDecision: { decision in
                    try await projection.submitCodexHookReviewDecision(requestID: request.id, decision: decision)
                }
            )
            .id("sharedPendingCodexHookReview:\(request.id)")
        case let .applyEditsReview(review):
            AgentApplyEditsReviewCard(
                review: review,
                onAccept: {
                    Task { await projection.submitApplyEditsReviewDecision(reviewID: review.id, decision: .accept) }
                },
                onReject: { reason in
                    Task { await projection.submitApplyEditsReviewDecision(reviewID: review.id, decision: .reject(reason: reason)) }
                }
            )
            .id("sharedPendingApplyEditsReview:\(review.id)")
        case let .worktreeMergeReview(review):
            AgentWorktreeMergeReviewCard(
                review: review,
                onAccept: {
                    projection.submitWorktreeMergeReviewDecision(reviewID: review.id, decision: .accept)
                },
                onCancel: { reason in
                    projection.submitWorktreeMergeReviewDecision(reviewID: review.id, decision: .reject(reason: reason))
                }
            )
            .id("sharedPendingWorktreeMergeReview:\(review.id)")
        case let .approval(request, allowsRememberedDecision):
            AgentApprovalCard(
                request: request,
                allowsRememberedDecision: allowsRememberedDecision,
                onDecision: { decision in
                    projection.submitApprovalDecision(requestID: request.id, decision: decision)
                }
            )
            .id("sharedPendingApproval:\(request.id)")
        case let .permissions(request):
            AgentPermissionsApprovalCard(
                request: request,
                onDecision: { decision in
                    projection.submitPermissionsDecision(requestID: request.id, decision: decision)
                }
            )
            .id("sharedPendingPermissions:\(request.id)")
        case let .mcpElicitation(request):
            AgentMCPElicitationCard(
                request: request,
                onResponse: { response in
                    projection.submitMCPElicitationResponse(requestID: request.id, response: response)
                }
            )
            .id("sharedPendingMCPElicitation:\(request.id)")
        case let .userInput(request, allowsRememberedDecision):
            AgentRequestUserInputCard(
                request: request,
                allowsRememberedDecision: allowsRememberedDecision,
                onSubmit: { response in
                    projection.submitUserInputResponse(requestID: request.id, response: response)
                },
                onStop: {
                    Task { _ = await projection.stop(target) }
                }
            )
            .id("sharedPendingUserInput:\(request.id)")
        case let .askUser(pendingAskUser):
            AgentAskUserWizardCard(
                pending: pendingAskUser,
                onDraftChange: { questionID, draft in
                    projection.updateAskUserDraft(
                        interactionID: pendingAskUser.interaction.id,
                        questionID: questionID,
                        draft: draft
                    )
                },
                onQuestionIndexChange: { index in
                    projection.updateAskUserQuestionIndex(
                        interactionID: pendingAskUser.interaction.id,
                        index: index
                    )
                },
                onSubmit: {
                    projection.resolveAskUserResponse(interactionID: pendingAskUser.interaction.id, skipAll: false)
                },
                onSkipAll: {
                    projection.resolveAskUserResponse(interactionID: pendingAskUser.interaction.id, skipAll: true)
                },
                onUserActivity: {
                    projection.noteAskUserCardActivity(interactionID: pendingAskUser.interaction.id)
                },
                latestDraft: { questionID in
                    projection.latestAnswer(interactionID: pendingAskUser.interaction.id, questionID: questionID)
                }
            )
            .id("sharedPendingAskUser:\(pendingAskUser.id)")
        }
    }
}

/// This pane keeps its own scroll and input state. Only value snapshots
/// arrive here. The existing owner handles every submission, stop, and approval.
struct AgentSharedSessionView: View {
    let projection: AgentWindowSessionProjection
    @ObservedObject var transcript: AgentRunningSessionTranscript
    let windowID: Int
    let draft: AgentWindowSessionDraft

    var body: some View {
        let snapshot = transcript.snapshot
        let readOnly = projection.isRetainedSession && !projection.hasInteractiveRoute
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(transcript.title)
                            .font(.headline)
                            .lineLimit(1)
                        if projection.isSubagent {
                            Text("Subagent")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                        if snapshot?.isMCPControlled == true {
                            Text("Controlled")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                    }
                    if let snapshot {
                        let summary = AgentSessionTranscriptPresentation.modelSummary(for: snapshot)
                        if !summary.isEmpty {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .accessibilityIdentifier("agentSharedSessionModelSummary")
                        }
                    }
                }
                Spacer()
                if let snapshot {
                    AgentSharedSessionStatusBadge(
                        state: snapshot.runState,
                        isStopping: snapshot.isStopping,
                        runningStatusText: nil
                    )
                }
                if readOnly {
                    Text("Read-only")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if projection.isRetainedSession {
                    if snapshot?.canHandOffToLocalTab == true {
                        Button("Continue Here") {
                            Task { await projection.resumeHere() }
                        }
                    }
                } else if transcript.isDetached {
                    Button("Continue Here") {
                        Task { await projection.resumeHere() }
                    }
                } else {
                    Button("Show Original Window") {
                        Task { await projection.reveal() }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            AgentSessionTranscriptRows(transcript: transcript, windowID: windowID, projection: readOnly ? nil : projection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            // Preserve the pending send and its result across a writer detach or reload.
            AgentSharedSessionComposerBar(
                projection: projection,
                draft: draft,
                turn: snapshot?.turn,
                canSend: !readOnly && projection.canSend,
                isActive: !readOnly && (snapshot?.runState.isActive == true || snapshot?.turn.cancellation.expectedPendingComposerAttemptID != nil),
                isStopping: snapshot?.isStopping == true
            )
        }
    }
}

/// Isolates draft typing from `AgentSharedSessionView` so keystrokes never re-evaluate
/// the shared transcript stack.
private struct AgentSharedSessionComposerBar: View {
    let projection: AgentWindowSessionProjection
    @ObservedObject var draft: AgentWindowSessionDraft
    let turn: AgentSharedTurnTarget?
    let canSend: Bool
    let isActive: Bool
    let isStopping: Bool
    @State private var sending = false
    @State private var stopping = false
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 6) {
            if let notice, !notice.isEmpty {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if canSend || isActive {
                HStack(alignment: .bottom, spacing: 8) {
                    if canSend {
                        TextField(
                            isActive ? "Message or steer this session" : "Message this session",
                            text: $draft.text,
                            axis: .vertical
                        )
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1 ... 8)
                        .onSubmit { send() }
                        Button("Send") { send() }
                            .disabled(
                                sending || stopping || isStopping
                                    || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                    } else {
                        Spacer()
                    }
                    if isActive {
                        Button(role: .destructive) {
                            stopRun()
                        } label: {
                            Label(stopping || isStopping ? "Stopping…" : "Stop", systemImage: "stop.fill")
                        }
                        .disabled(stopping || isStopping)
                        .accessibilityIdentifier("agentSharedSessionStopButton")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private func send() {
        let text = draft.text
        guard let turn, canSend, !sending, !stopping, !isStopping,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        sending = true
        notice = nil
        Task {
            defer { sending = false }
            switch await projection.send(text, expected: turn) {
            case .submitted:
                break
            case let .blocked(message):
                notice = message
            }
        }
    }

    private func stopRun() {
        guard let target = turn?.cancellation, isActive, !stopping, !isStopping else { return }
        stopping = true
        notice = nil
        Task {
            defer { stopping = false }
            _ = await projection.stop(target)
        }
    }
}
