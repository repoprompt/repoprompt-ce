import RepoPromptDesignSystem
import SwiftUI

enum ChatTranscriptActionPolicy: Equatable {
    case standard
    case nonMutating

    /// Whether this transcript exposes controls that mutate chat or workspace state.
    var allowsMutatingActions: Bool {
        self == .standard
    }

    /// Popovers can display a sibling session without switching chat focus.
    /// Message IDs can be shared across forks, so the row must keep its owner.
    func mutationSessionID(rendered: UUID?, current: UUID?) -> UUID? {
        allowsMutatingActions && rendered == current ? rendered : nil
    }

    /// Whether this transcript displays provider token accounting.
    var showsTokenUsage: Bool {
        self == .standard
    }
}

enum ChatTranscriptNearBottomZone: Equatable {
    case near
    case hysteresis
    case away

    static let enterNearThreshold: CGFloat = 24
    static let leaveNearThreshold: CGFloat = 60

    static func classify(contentHeight: CGFloat, visibleMaxY: CGFloat) -> Self {
        let distanceToBottom = max(0, contentHeight - visibleMaxY)
        if distanceToBottom <= enterNearThreshold {
            return .near
        }
        if distanceToBottom > leaveNearThreshold {
            return .away
        }
        return .hysteresis
    }

    func updatedNearBottom(current: Bool) -> Bool {
        switch self {
        case .near:
            true
        case .away:
            false
        case .hysteresis:
            current
        }
    }
}

struct ChatMessagesView: View {
    let viewModel: OracleViewModel

    /// Tracks whether we automatically scroll to bottom when new messages arrive.
    @Binding var autoScrollEnabled: Bool

    /// Extra space reserved for the floating composer.
    let bottomOcclusion: CGFloat

    /// Whether to show interactive scroll controls inside the transcript.
    let showsScrollControls: Bool

    /// Whether to auto-scroll to bottom when the view appears.
    let autoScrollOnAppear: Bool

    /// Optional transcript session to render without changing global chat focus.
    let sessionIDOverride: UUID?

    /// Controls which message actions this transcript presentation exposes.
    let actionPolicy: ChatTranscriptActionPolicy

    /// Supplied only by the multi-Oracle result popover; exact reply identity gates its footer.
    let oracleResult: OracleMemberPresentation?

    /// Tracks if we're near the bottom of the scrollable area.
    @State private var isNearBottom = true

    @State private var didChatChange = false

    @State private var scrollWorkGate = WorkItemGate()
    @State private var transcriptRevision = 0

    @State private var loadingSessionID: UUID?
    @State private var pinnedOverrideSessionID: UUID?

    /// Used to reset AppKit scroll position and cached row heights on session switches.
    @State private var refreshToken = UUID()
    @State private var scrollToBottomToken: UInt64 = 0
    @State private var scrollToBottomAnimated = false

    private struct MessageRowRenderKey: Equatable {
        let message: AIChatMessage
        let isLatestMessage: Bool
        let oracleElapsedSeconds: Double?
        let mutationSessionID: UUID?
        let isSessionStreaming: Bool
        let debugMode: Bool
        let actionPolicy: ChatTranscriptActionPolicy
    }

    init(
        viewModel: OracleViewModel,
        autoScrollEnabled: Binding<Bool>,
        bottomOcclusion: CGFloat,
        showsScrollControls: Bool = true,
        autoScrollOnAppear: Bool = true,
        sessionIDOverride: UUID? = nil,
        actionPolicy: ChatTranscriptActionPolicy = .standard,
        oracleResult: OracleMemberPresentation? = nil
    ) {
        self.viewModel = viewModel
        _autoScrollEnabled = autoScrollEnabled
        self.bottomOcclusion = bottomOcclusion
        self.showsScrollControls = showsScrollControls
        self.autoScrollOnAppear = autoScrollOnAppear
        self.sessionIDOverride = sessionIDOverride
        self.actionPolicy = actionPolicy
        self.oracleResult = oracleResult
    }

    private var renderedSessionID: UUID? {
        sessionIDOverride ?? viewModel.currentSessionID
    }

    private var renderedMessages: [AIChatMessage] {
        _ = transcriptRevision
        return viewModel.messagesSnapshot(for: sessionIDOverride)
    }

    private var isRenderedSessionStreaming: Bool {
        viewModel.isSessionStreaming(renderedSessionID)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            appKitMessagesList

            // --------------------------------------------------------------------------
            // Bottom-right overlay: scroll to bottom button
            // --------------------------------------------------------------------------
            VStack(spacing: 12) {
                if showsScrollControls, shouldShowScrollToBottomButton {
                    Button(action: handleBottomButtonTap) {
                        Image(systemName: "arrow.down.circle.fill")
                            .resizable()
                            .frame(width: 30, height: 30)
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(SmallRoundButtonStyle())
                    .hoverTooltip("Scroll to bottom")
                }
            }
            .padding(.trailing, 16)
            .padding(.bottom, 16 + bottomOcclusion)

            if sessionIDOverride == nil, let switchingSessionID = viewModel.sessionSwitchInProgressID {
                sessionSwitchOverlay(for: switchingSessionID)
            } else if let loadingSessionID {
                sessionSwitchOverlay(for: loadingSessionID)
            }
        }
        .onAppear {
            if autoScrollOnAppear {
                scrollToBottom(true, false)
            }
        }
        .onReceive(viewModel.transcriptChanges(for: renderedSessionID)) { changedSessionID in
            // The displayed session can change before SwiftUI replaces the old subscription.
            guard changedSessionID == renderedSessionID else { return }
            transcriptRevision &+= 1
        }
        .task(id: sessionIDOverride) {
            guard let sessionIDOverride else {
                loadingSessionID = nil
                releasePinnedOverrideSession()
                return
            }
            pinOverrideSession(sessionIDOverride)
            let needsLoad = viewModel.sessionNeedsMessageLoad(for: sessionIDOverride)
            didChatChange = autoScrollOnAppear && renderedMessages.isEmpty
            if needsLoad {
                loadingSessionID = sessionIDOverride
                _ = await viewModel.ensureSessionMessagesLoaded(sessionIDOverride)
                if !Task.isCancelled, loadingSessionID == sessionIDOverride {
                    loadingSessionID = nil
                }
            } else {
                loadingSessionID = nil
            }
        }
        .onDisappear {
            scrollWorkGate.cancel()
            loadingSessionID = nil
            releasePinnedOverrideSession()
        }
        .onChange(of: bottomOcclusion) { _, _ in
            guard autoScrollEnabled else { return }
            scrollToBottom(true, false)
        }
        .onChange(of: renderedMessages) { _, _ in
            if autoScrollEnabled || didChatChange {
                scrollToBottom(didChatChange, !didChatChange)
                didChatChange = false
            }
        }
        .onChange(of: isRenderedSessionStreaming) { _, isInProgress in
            if isInProgress {
                setAutoScrollEnabled(true)
                scrollToBottom(false)
            } else {
                setAutoScrollEnabled(false)
            }
        }
        .onChange(of: renderedSessionID) { _, _ in
            guard sessionIDOverride == nil else { return }
            scrollWorkGate.cancel()
            didChatChange = true
            refreshToken = UUID()
            if isRenderedSessionStreaming {
                setAutoScrollEnabled(true)
            }
        }
    }

    // MARK: - Virtualized AppKit Transcript

    private var appKitMessagesList: some View {
        let messages = renderedMessages
        let latestMessageID = messages.last?.id
        let owner = actionPolicy.mutationSessionID(
            rendered: renderedSessionID,
            current: viewModel.sessionSwitchInProgressID == nil ? viewModel.currentSessionID : nil
        )
        let isSessionStreaming = owner != nil && isRenderedSessionStreaming
        let debugMode = viewModel.debugMode
        let rows = messages.map { message in
            AppKitVirtualizedListRow(
                id: message.id,
                renderKey: MessageRowRenderKey(
                    message: message,
                    isLatestMessage: message.id == latestMessageID,
                    oracleElapsedSeconds: oracleResult?.completedElapsedSeconds(for: message),
                    mutationSessionID: owner,
                    isSessionStreaming: message.isUser && isSessionStreaming,
                    debugMode: !message.isUser && debugMode,
                    actionPolicy: actionPolicy
                ),
                estimatedHeight: message.isUser ? 72 : 160
            )
        }
        return AppKitVirtualizedListView(
            resetToken: refreshToken,
            rows: rows,
            contentInsets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16),
            rowSpacing: 20,
            bottomPadding: max(0, bottomOcclusion),
            observesDynamicHeight: true,
            pinToBottom: autoScrollEnabled,
            scrollToBottomToken: scrollToBottomToken,
            scrollToBottomAnimated: scrollToBottomAnimated,
            onScrollGeometryChanged: { contentHeight, visibleMaxY in
                let zone = ChatTranscriptNearBottomZone.classify(
                    contentHeight: contentHeight,
                    visibleMaxY: visibleMaxY
                )
                let next = zone.updatedNearBottom(current: isNearBottom)
                if next != isNearBottom {
                    isNearBottom = next
                }
            },
            onUserWheelInteraction: {
                scrollWorkGate.cancel()
                didChatChange = false
                setAutoScrollEnabled(false)
            }
        ) { _, key in
            AnyView(
                MessageBubble(
                    message: key.message,
                    viewModel: viewModel,
                    isLatestMessage: key.isLatestMessage,
                    actionPolicy: key.actionPolicy,
                    oracleElapsedSeconds: key.oracleElapsedSeconds,
                    mutationSessionID: key.mutationSessionID,
                    isSessionStreaming: key.isSessionStreaming,
                    debugMode: key.debugMode
                )
                .equatable()
            )
        }
    }

    // MARK: - Button Logic

    /// Whether to show the bottom button at all.
    private var shouldShowScrollToBottomButton: Bool {
        !isNearBottom
    }

    @ViewBuilder
    private func sessionSwitchOverlay(for sessionID: UUID) -> some View {
        let sessionName = viewModel.sessions.first(where: { $0.id == sessionID })?.name ?? "chat"
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Opening \"\(sessionName)\"…")
                    .font(.headline)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        }
        .transition(.opacity)
    }

    // MARK: - Actions

    private func pinOverrideSession(_ sessionID: UUID) {
        guard pinnedOverrideSessionID != sessionID else { return }
        releasePinnedOverrideSession()
        viewModel.pinSession(sessionID)
        pinnedOverrideSessionID = sessionID
    }

    private func releasePinnedOverrideSession() {
        guard let pinnedOverrideSessionID else { return }
        viewModel.unpinSession(pinnedOverrideSessionID)
        self.pinnedOverrideSessionID = nil
    }

    /// Scrolls to the bottom of the AppKit transcript.
    private func scrollToBottom(_ didChange: Bool, _ animate: Bool = true) {
        let delay = didChange ? 0 : 0.12
        scrollWorkGate.schedule(after: delay) {
            scrollToBottomAnimated = animate
            scrollToBottomToken &+= 1
        }
    }

    /// Handles taps on the bottom button, scrolling to bottom and enabling auto-scroll.
    private func handleBottomButtonTap() {
        scrollToBottom(true)
        setAutoScrollEnabled(true)
    }

    private func setAutoScrollEnabled(_ newValue: Bool) {
        autoScrollEnabled = newValue && isRenderedSessionStreaming
    }
}
