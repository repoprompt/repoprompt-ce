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
    @ObservedObject var viewModel: OracleViewModel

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

    /// Used to force-refresh the ScrollView.
    @State private var refreshToken = UUID()

    /// If < macOS 15.0, we never allow autoScrollEnabled to be true.
    private var supportsAutoScroll: Bool {
        if #available(macOS 15.0, *) {
            return true
        }
        return false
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
        guard let sessionIDOverride else { return viewModel.messages }
        return viewModel.messagesSnapshot(for: sessionIDOverride)
    }

    private var isRenderedSessionStreaming: Bool {
        viewModel.isSessionStreaming(renderedSessionID)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                versionedScrollableContent(proxy: proxy)

                // --------------------------------------------------------------------------
                // Bottom-right overlay: refresh button + play/pause/scroll button stacked
                // --------------------------------------------------------------------------
                VStack(spacing: 12) {
                    // Scroll to bottom button
                    if showsScrollControls, shouldShowScrollToBottomButton {
                        Button(action: {
                            handleBottomButtonTap(proxy: proxy)
                        }) {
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
                    // Scroll to the bottom immediately with no animation
                    scrollToBottom(proxy, true, false)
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
                scrollToBottom(proxy, true, false)
            }

            // Whenever the message list changes, if auto-scroll is enabled, scroll down.
            .onChange(of: renderedMessages) { _, _ in
                if autoScrollEnabled || didChatChange {
                    scrollToBottom(proxy, didChatChange, !didChatChange) // no animation on restore
                    didChatChange = false
                }
            }

            // When AI response starts => refresh & optionally scroll down,
            // When AI finishes => disable auto-scroll.
            .onChange(of: isRenderedSessionStreaming) { _, isInProgress in
                if isInProgress {
                    setAutoScrollEnabled(true)
                    scrollToBottom(proxy, false)
                } else {
                    setAutoScrollEnabled(false)
                }
            }

            // If the session changes, we reset layout, re-enable auto-scroll (if allowed), and scroll down.
            .onChange(of: renderedSessionID) { _, _ in
                guard sessionIDOverride == nil else { return }
                scrollWorkGate.cancel()
                didChatChange = true
                refreshToken = UUID() // force view refresh
                if isRenderedSessionStreaming {
                    setAutoScrollEnabled(true)
                }
            }
        }
    }

    // MARK: - Versioned Scrollable Content

    /// Uses `.onScrollPhaseChange` on macOS 15+ to detect manual scrolling.
    @ViewBuilder
    private func versionedScrollableContent(proxy: ScrollViewProxy) -> some View {
        if #available(macOS 15.0, *) {
            ScrollView {
                messageListContent
            }
            .id(refreshToken)
            .transaction { txn in
                if didChatChange { txn.disablesAnimations = true }
            }
            .onScrollGeometryChange(for: ChatTranscriptNearBottomZone.self) { geometry in
                ChatTranscriptNearBottomZone.classify(
                    contentHeight: geometry.contentSize.height,
                    visibleMaxY: geometry.visibleRect.maxY
                )
            } action: { _, zone in
                let next = zone.updatedNearBottom(current: isNearBottom)
                if next != isNearBottom {
                    isNearBottom = next
                }
            }
            .onScrollPhaseChange { _, newPhase in
                if newPhase == .interacting {
                    // Manual scrolling takes precedence over a queued follow request.
                    scrollWorkGate.cancel()
                    didChatChange = false
                    setAutoScrollEnabled(false)
                }
            }
        } else {
            // For older macOS, we just present the scroll view without auto-scroll functionality.
            ScrollView {
                messageListContent
            }
            .id(refreshToken)
            .transaction { txn in
                if didChatChange { txn.disablesAnimations = true }
            }
        }
    }

    /// The core message list, shared by both macOS 15+ and older code paths.
    private var messageListContent: some View {
        messagesStack()
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func messagesStack() -> some View {
        // Lazy so only visible rows are materialized; an eager VStack built the entire
        // transcript every scroll frame, which dominated main-thread layout/CA work.
        // Read the rendered messages and latest id once so both stay coherent.
        let messages = renderedMessages
        let latestMessageID = messages.last?.id
        let owner = actionPolicy.mutationSessionID(
            rendered: renderedSessionID,
            current: viewModel.sessionSwitchInProgressID == nil ? viewModel.currentSessionID : nil
        )
        let isSessionStreaming = owner != nil && isRenderedSessionStreaming
        let debugMode = viewModel.debugMode
        return VStack(alignment: .leading, spacing: 20) {
            LazyVStack(alignment: .leading, spacing: 20) {
                topSentinel
                ForEach(messages) { message in
                    MessageBubble(
                        message: message,
                        viewModel: viewModel,
                        isLatestMessage: message.id == latestMessageID,
                        actionPolicy: actionPolicy,
                        oracleElapsedSeconds: oracleResult?.completedElapsedSeconds(for: message),
                        mutationSessionID: owner,
                        isSessionStreaming: message.isUser && isSessionStreaming,
                        debugMode: !message.isUser && debugMode
                    )
                    .equatable()
                    .id(message.id)
                }
            }
            bottomTarget
            versionedBottomSentinel
        }
    }

    private var topSentinel: some View {
        Color.clear.frame(height: 1).id("topSentinel")
    }

    private var bottomTarget: some View {
        Color.clear
            .frame(height: max(1, bottomOcclusion))
            .id("bottomTarget")
    }

    // MARK: - Versioned Bottom Sentinel

    /// Bottom scroll target. On macOS 15+, proximity is tracked via `.onScrollGeometryChange`
    /// with hysteresis on the ScrollView rather than `.onScrollVisibilityChange`.
    @ViewBuilder
    private var versionedBottomSentinel: some View {
        if #available(macOS 15.0, *) {
            Color.clear
                .frame(height: 1)
                .id("bottomSentinel")
        } else {
            Color.clear
                .frame(height: 1)
                .id("bottomSentinel")
                .onAppear {
                    isNearBottom = true
                }
                .onDisappear {
                    isNearBottom = false
                }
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

    /// Scrolls to the "bottomTarget" with an animation.
    private func scrollToBottom(_ proxy: ScrollViewProxy, _ didChange: Bool, _ animate: Bool = true) {
        let delay = didChange ? 0 : 0.2

        // Schedule the scroll call with a short delay.
        if animate {
            scrollWorkGate.schedule(after: delay) {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottomSentinel", anchor: .bottom)
                }
            }
        } else {
            scrollWorkGate.schedule(after: delay) {
                proxy.scrollTo("bottomSentinel", anchor: .bottom)
            }
        }
    }

    /// Handles taps on the bottom button, scrolling to bottom and enabling auto-scroll.
    private func handleBottomButtonTap(proxy: ScrollViewProxy) {
        scrollToBottom(proxy, true)
        setAutoScrollEnabled(true)
    }

    /// Prevents `autoScrollEnabled` from being set to `true` on older macOS versions.
    private func setAutoScrollEnabled(_ newValue: Bool) {
        if supportsAutoScroll {
            autoScrollEnabled = newValue && isRenderedSessionStreaming
        } else {
            autoScrollEnabled = false
        }
    }
}
