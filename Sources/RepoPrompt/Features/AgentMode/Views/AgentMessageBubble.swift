import AppKit
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import SwiftUI

extension EnvironmentValues {
    @Entry var agentWindowIsFocused: Bool = true
    @Entry var navigateToLoadedAgentSession: @MainActor (UUID) async -> Void = { _ in }
}

// MARK: - Message Footer Strip

/// An inline footer strip with timestamp and a subtle copy button.
/// Always rendered inside the bubble layout so the copy button is reliably hoverable.
///
/// Performance notes:
/// - Uses the shared message timestamp formatter so timestamp labels stay consistent.
/// - Observes FontScaleManager so footer text follows Agent Mode text size.
private struct MessageFooterStrip: View {
    #if DEBUG
        @Environment(\.agentTranscriptProbeRowID) private var probeRowID
    #endif
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let text: String
    let timestamp: Date
    let isTrailing: Bool
    var handoffConfig: AgentHandoffConfig?
    let hasHandoffButton: Bool
    /// When non-nil, shows this message's frozen/live runtime marker beside the timestamp.
    var runtimeFooter: AgentMessageRuntimeFooter?
    @Environment(\.agentWindowIsFocused) private var agentWindowIsFocused
    @State private var isHoveringCopy = false
    @State private var showCopied = false
    @State private var isHoveringHandoff = false
    @State private var showHandoffPopover = false
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var body: some View {
        HStack(spacing: 6) {
            if isTrailing { Spacer(minLength: 0) }

            if isTrailing {
                elapsedStatusView
                timestampText
                handoffButton
                copyButton
            } else {
                copyButton
                handoffButton
                timestampText
                elapsedStatusView
            }

            if !isTrailing { Spacer(minLength: 0) }
        }
        .padding(.horizontal, 4)
    }

    private var timestampText: some View {
        MessageTimestampText(date: timestamp)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            .foregroundColor(.secondary.opacity(0.7))
    }

    @ViewBuilder
    private var elapsedStatusView: some View {
        if let runtimeFooter {
            if let completedDate = runtimeFooter.completedDate {
                #if DEBUG
                    let _ = perfRecorder.increment("timeline.messageFooter.completed")
                #endif
                let elapsed = AgentRuntimeDurationFormatter.string(from: runtimeFooter.anchorDate, to: completedDate)
                Text("\(runtimeFooter.statusText) \(elapsed)")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundColor(.secondary.opacity(0.7))
                    .monospacedDigit()
            } else if agentWindowIsFocused {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    #if DEBUG
                        let _ = perfRecorder.increment("timeline.messageFooter.tick")
                    #endif
                    runtimeFooterText(runtimeFooter, now: timeline.date)
                }
                #if DEBUG
                .onAppear {
                        perfRecorder.increment("timeline.messageFooter.liveMount")
                    }
                #endif
            } else {
                #if DEBUG
                    let _ = perfRecorder.increment("timeline.messageFooter.unfocused")
                #endif
                runtimeFooterText(runtimeFooter, now: Date())
            }
        }
    }

    private func runtimeFooterText(_ runtimeFooter: AgentMessageRuntimeFooter, now: Date) -> some View {
        #if DEBUG
            AgentTranscriptTailRenderProbe.sink?(.footer(probeRowID, runtimeFooter.statusText))
        #endif
        let elapsed = AgentRuntimeDurationFormatter.string(from: runtimeFooter.anchorDate, to: now)
        return Text("\(runtimeFooter.statusText) · \(elapsed)")
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            .foregroundColor(.secondary.opacity(0.7))
            .monospacedDigit()
    }

    private var copyButton: some View {
        Button(action: copyToClipboard) {
            Image(systemName: showCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(
                    showCopied
                        ? .green
                        : (isHoveringCopy ? BubbleColors.highContrastCopyIconHover : BubbleColors.copyIconNormal)
                )
                .frame(width: 16, height: 16)
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHoveringCopy = hovering
            }
        }
        .hoverTooltip("Copy message")
    }

    @ViewBuilder
    private var handoffButton: some View {
        if let config = handoffConfig {
            Button {
                showHandoffPopover = true
            } label: {
                Image(systemName: "arrow.branch")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(
                        isHoveringHandoff ? BubbleColors.highContrastCopyIconHover : BubbleColors.copyIconNormal
                    )
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(PlainButtonStyle())
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHoveringHandoff = hovering
                }
            }
            .hoverTooltip("Handoff to new chat")
            .popover(isPresented: $showHandoffPopover, arrowEdge: .bottom) {
                AgentHandoffPopover(config: config) {
                    showHandoffPopover = false
                }
            }
        }
    }

    private func copyToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation(.easeInOut(duration: 0.15)) {
            showCopied = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.15)) {
                showCopied = false
            }
        }
    }
}

// MARK: - Lane Update Accessibility

/// Speaks when a lane update was delivered, with date context always included.
///
/// The visible timestamp may omit the date, which is fine beside a row the user can see in sequence;
/// a spoken row has no such context. Scoped to its own modifier so only lane-update rows observe the
/// timestamp environment.
private struct LaneUpdateDeliveryAccessibilityValue: ViewModifier {
    let date: Date
    @Environment(\.messageTimestampNow) private var messageTimestampNow
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        content.accessibilityValue(Text(
            verbatim: AgentLaneUpdateDisplayAttribution.RowPresentation
                .accessibilityDeliveryValue(timestamp: MessageTimestampFormatter.string(
                    from: date,
                    includeDateContext: true,
                    now: messageTimestampNow,
                    calendar: calendar,
                    locale: locale
                ))
        ))
    }
}

// MARK: - Agent Message Bubble

struct CodexManagedLoginAction: Equatable {
    /// The caller must advance revision when the callbacks change for the same owner.
    let ownerID: ObjectIdentifier
    var revision: UInt64 = 0

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ownerID == rhs.ownerID && lhs.revision == rhs.revision
    }

    let browser: (@MainActor @escaping @Sendable (URL) -> Void) async throws -> Bool
    let deviceCode: (@MainActor @escaping @Sendable (CodexManagedChatgptDeviceCode, Bool) -> Void) async throws -> Bool
}

/// Value inputs at the transcript row boundary. Actions are constructed from these values and
/// the compared owners below, rather than passing incomparable render-time closures through equality.
struct AgentTranscriptRowInputs: Equatable {
    let item: AgentChatItem
    let isMostRecentEditBubble: Bool
    let windowID: Int
    let workspaceID: UUID?
    let tabID: UUID?
    let suppressAskUserTranscriptUI: Bool
    let activeContextBuilderCallID: UUID?
    let activeContextBuilderResultID: UUID?
    let rawToolResultPayload: String?
    let rawToolResultPayloadRenderRevision: Int
    let cancelRunID: UUID?
    let runInteraction: AgentRunInteractionUISnapshot
    let runtimeFooter: AgentMessageRuntimeFooter?
    let autoExpandEnabled: Bool
    let liveBashExecution: AgentModeViewModel.BashLiveExecutionState?
    let isRecentAssistant: Bool
    let approvalVisible: Bool
}

@MainActor
struct AgentTranscriptRow: View, @MainActor Equatable {
    @Environment(\.handoffOmittedImageCount) private var omittedHandoffImageCount
    let inputs: AgentTranscriptRowInputs
    let agentModeVM: AgentModeViewModel
    let promptManager: PromptViewModel
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let codexManagedLoginAction: CodexManagedLoginAction?
    @State private var showingRetainedContent = false

    struct RetainedContent {
        let input: String?
        let output: String?
        let fallbackText: String?
        let isToolResult: Bool
        let outputUnavailable: Bool

        init(item: AgentChatItem, hydratedResult: String?) {
            let summaryOnly = toolResultIsSummaryOnly(item)
            input = item.toolArgsJSON.flatMap { $0.isEmpty ? nil : $0 }
            if let hydratedResult, !hydratedResult.isEmpty {
                output = hydratedResult
            } else if !summaryOnly, let stored = item.toolResultJSON, !stored.isEmpty {
                output = stored
            } else {
                output = nil
            }
            fallbackText = output == nil && !summaryOnly && !item.text.isEmpty ? item.text : nil
            isToolResult = item.kind == .toolResult
            outputUnavailable = summaryOnly && output == nil
        }

        var hasSections: Bool {
            input != nil || output != nil || fallbackText != nil
        }

        var source: String? {
            isToolResult ? output : input
        }

        var readableText: String {
            var sections: [String] = []
            if let input {
                sections.append("Input\n\(ToolResultMarkdownRenderer.readableStructuredPayload(input))")
            }
            if let output {
                sections.append("Output\n\(ToolResultMarkdownRenderer.readableResult(output))")
            } else if let fallbackText {
                let text = isToolResult ? ToolResultMarkdownRenderer.readableResult(fallbackText)
                    : ToolResultMarkdownRenderer.readableStructuredPayload(fallbackText)
                sections.append("\(isToolResult ? "Output" : "Text")\n\(text)")
            }
            if outputUnavailable {
                sections.append("Full output was not retained or is unavailable.")
            }
            return sections.joined(separator: "\n\n")
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs
            && lhs.agentModeVM === rhs.agentModeVM
            && lhs.promptManager === rhs.promptManager
            && lhs.contextBuilderAgentVM === rhs.contextBuilderAgentVM
            && lhs.codexManagedLoginAction == rhs.codexManagedLoginAction
    }

    var body: some View {
        Group {
            if let batch = Self.delegationBatch(for: inputs.item) {
                AgentDelegationDecisionDisclosure(batch: batch, copy: copyContent)
                    .contextMenu {
                        Button("Copy Batch") { copyContent(batch.text) }
                    }
            } else {
                messageBubble
            }
        }
        .environment(\.agentTranscriptDisclosureScope, .init(
            store: agentModeVM.ui.transcript, workspaceID: inputs.workspaceID,
            tabID: inputs.tabID, itemID: inputs.item.id
        ))
    }

    static func delegationBatch(for item: AgentChatItem) -> AgentDelegationDecisionBatch? {
        guard item.kind == .user, let batch = item.delegationDecisionBatch, !batch.decisions.isEmpty else { return nil }
        return batch
    }

    private var messageBubble: some View {
        let cancelAction: (() -> Void)? = inputs.cancelRunID.map { runID in
            { [weak agentModeVM] in agentModeVM?.cancelActiveToolsForRun(runID: runID, reason: "tool_card_header_cancel") }
        }
        return AgentMessageBubble(
            item: inputs.item,
            isMostRecentEditBubble: inputs.isMostRecentEditBubble,
            windowID: inputs.windowID,
            currentWorkspaceID: inputs.workspaceID,
            currentTabID: inputs.tabID,
            suppressAskUserTranscriptUI: inputs.suppressAskUserTranscriptUI,
            contextBuilderContext: .init(
                tabID: inputs.tabID, contextBuilderAgentVM: contextBuilderAgentVM,
                activeContextBuilderCallItemID: inputs.activeContextBuilderCallID,
                activeContextBuilderResultItemID: inputs.activeContextBuilderResultID,
                oracleOpenContext: .init(windowID: inputs.windowID, workspaceID: inputs.workspaceID, tabID: inputs.tabID),
                showRunScopedToolCancel: inputs.cancelRunID != nil, cancelActiveToolsAction: cancelAction
            ),
            promptManager: promptManager,
            handoffConfig: inputs.runInteraction.canForkCurrentSession ? handoffConfig : nil,
            rawToolResultPayload: inputs.rawToolResultPayload,
            rawToolResultPayloadRenderRevision: inputs.rawToolResultPayloadRenderRevision,
            showRunScopedToolCancel: inputs.cancelRunID != nil,
            cancelActiveToolsAction: cancelAction,
            codexManagedLoginAction: codexManagedLoginAction,
            recentAssistantItemIDs: inputs.isRecentAssistant ? [inputs.item.id] : [],
            runtimeFooter: inputs.runtimeFooter
        )
        #if DEBUG
        .environment(\.agentTranscriptProbeRowID, inputs.item.id)
        #endif
        .environment(\.markdownFileLinkOpener, MarkdownFileLinkOpener { target in
            await promptManager.fileManager.openFileForMarkdownLink(target)
        })
        .environment(\.agentToolCardAutoExpandEnabled, inputs.autoExpandEnabled)
        .environment(\.agentLiveBashExecutionByItemID, inputs.liveBashExecution.map { [inputs.item.id: $0] } ?? [:])
        .environment(\.agentApprovalVisible, inputs.approvalVisible)
        .contextMenu {
            // The item count depends only on the row kind, which never changes for a row.
            // Streaming tool output and text only toggle enablement, so SwiftUI re-evaluating
            // this builder while AppKit measures the open menu cannot shrink the item array
            // underneath it (REPOPROMPT-DK: NSRangeException in preferredViewHeightForMenuItemAtIndex).
            if isToolRow {
                let content = retainedContent
                Button("View Retained Content…") { showingRetainedContent = true }
                    .disabled(!content.hasSections)
                Button("Copy Content") { copyContent(retainedContent.readableText) }
                    .disabled(!content.hasSections)
                Button("Copy Source") {
                    if let source = retainedContent.source { copyContent(source) }
                }
                .disabled(!content.hasSections || content.source == nil)
            } else {
                Button("Copy Text") { copyContent(inputs.item.text) }
                    .disabled(inputs.item.text.isEmpty)
            }
        }
        .sheet(isPresented: $showingRetainedContent) {
            let content = retainedContent
            let readableText = content.readableText
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Retained Tool Content").font(.headline)
                    Spacer()
                    Button("Copy Content") { copyContent(readableText) }
                    if let source = content.source {
                        Button("Copy Source") { copyContent(source) }
                    }
                    Button("Done") { showingRetainedContent = false }
                        .keyboardShortcut(.defaultAction)
                }
                ToolScrollableMarkdownTextView(text: readableText, maxHeight: 400)
            }
            .padding()
            .frame(minWidth: 620)
        }
    }

    private var isToolRow: Bool {
        inputs.item.kind == .toolCall || inputs.item.kind == .toolResult
    }

    private var retainedContent: RetainedContent {
        RetainedContent(item: inputs.item, hydratedResult: inputs.rawToolResultPayload)
    }

    private func copyContent(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    var handoffConfig: AgentHandoffConfig {
        let itemID = inputs.item.id
        return AgentHandoffConfig(
            itemID: itemID,
            defaultDestinationAgent: inputs.runInteraction.selectedAgent,
            defaultModelRaw: inputs.runInteraction.selectedModelRaw,
            defaultReasoningEffortRaw: inputs.runInteraction.selectedReasoningEffortRaw,
            availableAgentsProvider: { [weak agentModeVM] in agentModeVM?.availableAgents ?? [] },
            modelOptionsProvider: { [weak agentModeVM] agent in agentModeVM?.modelOptions(for: agent) ?? [] },
            windowID: inputs.windowID,
            buildPayloadForClipboard: { [weak agentModeVM] in await agentModeVM?.buildHandoffPayload(upToItemID: itemID) ?? "" },
            performHandoff: { [weak agentModeVM] selection in
                guard let vm = agentModeVM else { return }
                try await vm.prepareHandoffToNewTab(
                    upToItemID: itemID, destinationAgent: selection.agent,
                    destinationModelRaw: selection.modelRaw, destinationReasoningEffortRaw: selection.reasoningEffortRaw,
                    missingImagePolicy: .omitMissingImagesForHumanHandoff,
                    onImagesOmitted: { omittedHandoffImageCount.wrappedValue = $0 }
                )
            }
        )
    }
}

@MainActor
private struct AgentDelegationDecisionDisclosure: View {
    let batch: AgentDelegationDecisionBatch
    let copy: (String) -> Void
    @AgentTranscriptDisclosure("AgentDelegationDecisionDisclosure") private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(batch.decisions.indices, id: \.self) { index in
                    let decision = batch.decisions[index]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(outcomeLabel(decision.outcome)).fontWeight(.medium)
                            Spacer()
                            Button("Copy Decision") { copy(decision.text) }
                        }
                        if let target = decision.targetSessionID {
                            Text("Target: \(target.uuidString)").font(.caption.monospaced()).textSelection(.enabled)
                        }
                        Text(decision.text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Button("Copy Batch") { copy(batch.text) }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Label("Delegation decisions", systemImage: "checkmark.shield")
                Text(summary).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: String {
        guard let first = batch.decisions.first else { return "0" }
        let mixed = batch.decisions.contains { $0.outcome != first.outcome }
        return "\(batch.decisions.count) · \(mixed ? "Mixed outcomes" : outcomeLabel(first.outcome))"
    }

    private func outcomeLabel(_ outcome: String) -> String {
        outcome.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

/// Reads the navigation callback only for attributed rows. Keeping this dynamic environment
/// dependency at its consumer lets unchanged transcript bubbles remain behind row equality.
@MainActor
private struct AgentCrossSessionAttributionBadge: View {
    let attribution: AgentCrossSessionAttribution
    let fontPreset: FontScalePreset
    @Environment(\.navigateToLoadedAgentSession) private var navigateToLoadedAgentSession
    @State private var isOpeningAttributionSource = false

    /// Marks a user row that another Agent session delivered through a user-granted oversight link.
    ///
    /// The name is the sender's name captured at delivery time, never re-resolved, so the badge stays
    /// truthful after that session is renamed or closed. The full source UUID lives in the tooltip and
    /// accessibility text rather than the label, which would otherwise dominate the bubble.
    var body: some View {
        let name = attribution.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (name?.isEmpty == false)
            ? name!
            : AgentMonitorSessionIDFormatter.short(attribution.sourceSessionID)
        let label = "From \(displayName)"
        let detail = "Sent by overseeing session \(attribution.sourceSessionID.uuidString) through an oversight link."

        Button {
            guard !isOpeningAttributionSource else { return }
            isOpeningAttributionSource = true
            Task {
                defer { isOpeningAttributionSource = false }
                await navigateToLoadedAgentSession(attribution.sourceSessionID)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "eye.fill")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                Text(label)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(.purple)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.purple.opacity(0.15))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            (hovering ? NSCursor.pointingHand : NSCursor.arrow).set()
        }
        .onDisappear { NSCursor.arrow.set() }
        .hoverTooltip(detail)
        .accessibilityLabel(Text(label))
        .accessibilityHint(Text(detail))
    }
}

/// A bubble view for displaying agent chat items (user, assistant, tool calls, etc.)
@MainActor
struct AgentMessageBubble: View {
    let item: AgentChatItem
    let isMostRecentEditBubble: Bool
    let windowID: Int
    let currentWorkspaceID: UUID?
    let currentTabID: UUID?
    let suppressAskUserTranscriptUI: Bool
    let contextBuilderContext: ContextBuilderCardContext?
    let promptManager: PromptViewModel?
    var handoffConfig: AgentHandoffConfig?
    let rawToolResultPayload: String?
    let rawToolResultPayloadRenderRevision: Int
    let showRunScopedToolCancel: Bool
    let cancelActiveToolsAction: (() -> Void)?
    let codexManagedLoginAction: CodexManagedLoginAction?
    @Environment(\.colorScheme) private var colorScheme
    private let recentAssistantItemIDs: Set<UUID>
    private let runtimeFooter: AgentMessageRuntimeFooter?
    @ObservedObject private var fontScale = FontScaleManager.shared
    @State private var activeCodexManagedLoginFlow: CodexManagedLoginFlow?
    @State private var codexManagedLoginOperationID: UUID?
    @State private var codexManagedLoginFeedback: String?
    @State private var codexManagedLoginCompleted = false
    @State private var codexManagedDeviceCode: CodexManagedChatgptDeviceCode?
    @State private var didCopyCodexManagedDeviceCode = false
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    init(
        item: AgentChatItem,
        isMostRecentEditBubble: Bool = false,
        windowID: Int,
        currentWorkspaceID: UUID? = nil,
        currentTabID: UUID? = nil,
        suppressAskUserTranscriptUI: Bool = false,
        contextBuilderContext: ContextBuilderCardContext? = nil,
        promptManager: PromptViewModel? = nil,
        handoffConfig: AgentHandoffConfig? = nil,
        rawToolResultPayload: String? = nil,
        rawToolResultPayloadRenderRevision: Int = 0,
        showRunScopedToolCancel: Bool = false,
        cancelActiveToolsAction: (() -> Void)? = nil,
        codexManagedLoginAction: CodexManagedLoginAction? = nil,
        recentAssistantItemIDs: Set<UUID> = [],
        runtimeFooter: AgentMessageRuntimeFooter? = nil
    ) {
        self.item = item
        self.isMostRecentEditBubble = isMostRecentEditBubble
        self.windowID = windowID
        self.currentWorkspaceID = currentWorkspaceID
        self.currentTabID = currentTabID
        self.suppressAskUserTranscriptUI = suppressAskUserTranscriptUI
        self.contextBuilderContext = contextBuilderContext
        self.promptManager = promptManager
        self.handoffConfig = handoffConfig
        self.rawToolResultPayload = rawToolResultPayload
        self.rawToolResultPayloadRenderRevision = rawToolResultPayloadRenderRevision
        self.showRunScopedToolCancel = showRunScopedToolCancel
        self.cancelActiveToolsAction = cancelActiveToolsAction
        self.codexManagedLoginAction = codexManagedLoginAction
        self.recentAssistantItemIDs = recentAssistantItemIDs
        self.runtimeFooter = runtimeFooter
    }

    private var normalizedToolName: String? {
        normalizedToolCardName(item.toolName)?.lowercased()
    }

    private var renderingItem: AgentChatItem {
        guard item.kind == .toolResult,
              let rawToolResultPayload,
              !rawToolResultPayload.isEmpty
        else {
            return item
        }
        var updated = item
        updated.toolResultJSON = rawToolResultPayload
        updated.text = rawToolResultPayload
        return updated
    }

    var body: some View {
        #if DEBUG
            let _ = AgentTranscriptTailRenderProbe.sink?(.body(item.id, item.text))
        #endif
        let renderItem = renderingItem
        switch renderItem.kind {
        case .user:
            userBubble
        case .assistant:
            assistantBubble
        case .assistantInline:
            assistantBubble
        case .toolCall:
            if isHiddenAgentTool(item.toolName) {
                EmptyView()
            } else if isAskUserTool(item.toolName) {
                if suppressAskUserTranscriptUI {
                    EmptyView()
                } else {
                    askUserQuestionPendingView
                }
            } else if normalizedToolName == "context_builder", let contextBuilderContext {
                ContextBuilderCallCard(item: item, context: contextBuilderContext)
            } else {
                ToolCardRouter.callView(
                    for: item,
                    oracleOpenContext: .init(
                        windowID: windowID,
                        workspaceID: currentWorkspaceID,
                        tabID: currentTabID
                    ),
                    contextBuilder: contextBuilderContext,
                    showRunScopedToolCancel: showRunScopedToolCancel,
                    cancelActiveToolsAction: cancelActiveToolsAction
                )
            }
        case .toolResult:
            if isHiddenAgentTool(renderItem.toolName) {
                EmptyView()
            } else if isAskUserTool(renderItem.toolName) {
                askUserQuestionExchangeView(for: renderItem)
            } else if normalizedToolName == "context_builder", let contextBuilderContext {
                ContextBuilderResultCard(item: renderItem, context: contextBuilderContext)
                    .id(rawToolResultPayloadRenderRevision)
            } else {
                ToolCardRouter.resultView(
                    for: renderItem,
                    isMostRecentEditBubble: isMostRecentEditBubble,
                    oracleOpenContext: .init(
                        windowID: windowID,
                        workspaceID: currentWorkspaceID,
                        tabID: currentTabID
                    ),
                    contextBuilder: contextBuilderContext,
                    promptManager: promptManager
                )
                .id(rawToolResultPayloadRenderRevision)
            }
        case .system:
            systemBubble
        case .error:
            errorBubble
        case .thinking:
            thinkingBubble
        }
    }

    // MARK: - User Bubble

    private var userBubble: some View {
        let displayText = AgentModeViewModel.mcpResidentTaskDisplayText(
            item.text, origin: item.userInputOrigin, attribution: item.crossSessionAttribution
        )
        return HStack {
            Spacer(minLength: 60)

            VStack(alignment: .trailing, spacing: 6) {
                if !item.attachments.isEmpty {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        // Tagged files render once, as the badge inside the bubble below.
                        AgentAttachmentsStrip(
                            attachments: item.attachments,
                            taggedFileAttachments: [],
                            disabled: true,
                            allowsRemoval: false
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    if item.codexGoalMode != nil || item.workflow != nil || item.crossSessionAttribution != nil {
                        HStack(spacing: 6) {
                            if let attribution = item.crossSessionAttribution {
                                AgentCrossSessionAttributionBadge(attribution: attribution, fontPreset: fontPreset)
                            }
                            if let codexGoalMode = item.codexGoalMode {
                                codexGoalModeBadge(codexGoalMode, hasWorkflow: item.workflow != nil)
                            }
                            if let workflow = item.workflow {
                                workflowBadge(workflow)
                            }
                        }
                    }
                    if !item.taggedFileAttachments.isEmpty {
                        TaggedFilesBadge(attachments: item.taggedFileAttachments)
                    }
                    MarkdownTextView(
                        text: displayText,
                        isMarkdown: true,
                        allowInteraction: true,
                        bareURLLinkificationPolicy: .httpHTTPSOnly
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(BubbleColors.lightBlue)
                .cornerRadius(20)

                MessageFooterStrip(text: displayText, timestamp: item.timestamp, isTrailing: true, handoffConfig: handoffConfig, hasHandoffButton: handoffConfig != nil)
            }
        }
    }

    private func codexGoalModeBadge(_ metadata: AgentCodexGoalModeMetadata, hasWorkflow: Bool) -> some View {
        let labelText: String = switch metadata.action {
        case .setObjective:
            hasWorkflow ? "/goal context" : "/goal"
        case .show:
            "/goal show"
        case .pause:
            "/goal pause"
        case .resume:
            "/goal resume"
        case .clear:
            "/goal clear"
        }
        let tooltip = switch metadata.action {
        case .setObjective where hasWorkflow:
            "This message set a Codex goal. The selected workflow was applied as goal context, not as a separate user turn."
        case .setObjective:
            "This message set a Codex goal."
        case .show, .pause, .resume, .clear:
            "Codex goal control command."
        }

        return HStack(spacing: 4) {
            Image(systemName: "target")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            Text(labelText)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
        }
        .foregroundColor(.green)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.green.opacity(0.15))
        .clipShape(Capsule())
        .hoverTooltip(tooltip)
        .accessibilityLabel(Text(labelText))
        .accessibilityHint(Text(tooltip))
    }

    private func workflowBadge(_ workflow: AgentWorkflowDefinition) -> some View {
        HStack(spacing: 4) {
            Image(systemName: workflow.iconName)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            Text(workflow.displayName)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
        }
        .foregroundColor(workflow.accentColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(workflow.accentColor.opacity(0.15))
        .clipShape(Capsule())
    }

    // MARK: - Assistant Bubble (inline style, no bubble)

    private var assistantBubble: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                assistantContent
                    .frame(maxWidth: .infinity, alignment: .leading)

                MessageFooterStrip(
                    text: item.text,
                    timestamp: item.timestamp,
                    isTrailing: false,
                    handoffConfig: handoffConfig,
                    hasHandoffButton: handoffConfig != nil,
                    runtimeFooter: runtimeFooter
                )
            }

            Spacer(minLength: 60)
        }
    }

    @ViewBuilder
    private var assistantContent: some View {
        if shouldShowCollapsedAssistantView {
            CollapsibleAssistantTranscriptContent(
                text: item.text,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            )
        } else {
            MarkdownTextView(
                text: item.text,
                isMarkdown: true,
                allowInteraction: true,
                bareURLLinkificationPolicy: .httpHTTPSOnly,
                suppressBareLinksTouchingEndBoundary: item.isStreaming,
                renderCadence: item.isStreaming ? .streamingCoalesced : .immediate
            )
        }
    }

    private var shouldShowCollapsedAssistantView: Bool {
        guard item.kind == .assistant || item.kind == .assistantInline else { return false }
        guard !item.isStreaming else { return false }
        guard !recentAssistantItemIDs.contains(item.id) else { return false }
        guard item.attachments.isEmpty, item.taggedFileAttachments.isEmpty, item.workflow == nil else { return false }
        let lineLimit = 10
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let boundedLineCount = AgentAssistantLineDerivation.lineCount(upTo: lineLimit, in: item.text)
        let needsCollapse = !boundedLineCount.isExact || boundedLineCount.count > lineLimit
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .assistantCollapseCheck,
                startMS: diagnosticsStartMS,
                text: item.text,
                lineCount: boundedLineCount.count,
                previewLineCount: lineLimit,
                needsCollapse: needsCollapse,
                expanded: false,
                didSplitFullArray: false,
                fields: [
                    "isStreaming": String(item.isStreaming),
                    "lineCountIsExact": String(boundedLineCount.isExact)
                ]
            )
        #endif
        return needsCollapse
    }

    // MARK: - Tool Call Bubble

    private var toolCallBubble: some View {
        let presentation = toolCallBubblePresentation(toolName: item.toolName, args: item.toolArgsJSON)
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 8) {
                    // Header with tool icon and name
                    HStack(spacing: 6) {
                        Image(systemName: presentation.iconName)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                            .foregroundColor(.orange)

                        Text(presentation.title)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                            .foregroundColor(.primary)

                        // Show key argument inline for common tools
                        if let summary = presentation.summary {
                            Text(summary)
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()

                        MessageTimestampText(date: item.timestamp)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                            .foregroundColor(.secondary)
                    }

                    // Arguments (if present and not already summarized inline)
                    if let args = item.toolArgsJSON, !args.isEmpty, shouldShowFullArgs(toolName: item.toolName) {
                        AgentTranscriptCodePreview(
                            content: formatJSON(args),
                            language: "json",
                            previewLineCount: 5
                        )
                    }
                }
                .padding(10)
                .background(BubbleColors.toolCallBackground(colorScheme: colorScheme))
                .cornerRadius(12)
            }

            Spacer(minLength: 40)
        }
    }

    // MARK: - Tool Result Bubble

    private var toolResultBubble: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 8) {
                    // Header with tool-specific icon
                    HStack(spacing: 6) {
                        Image(systemName: toolResultIconName(for: item.toolName))
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                            .foregroundColor(.green)

                        Text(toolResultDisplayName(for: item.toolName))
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                            .foregroundColor(.secondary)

                        // Show result summary if available
                        if let summary = toolResultSummary(toolName: item.toolName, result: item.toolResultJSON) {
                            Text(summary)
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                                .foregroundColor(.secondary.opacity(0.8))
                                .lineLimit(1)
                        }

                        Spacer()

                        MessageTimestampText(date: item.timestamp)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                            .foregroundColor(.secondary)
                    }

                    // Result content with appropriate rendering
                    if let result = item.toolResultJSON, !result.isEmpty {
                        ToolResultContentView(
                            content: result,
                            toolName: item.toolName,
                            previewLineCount: previewLineCount(for: item.toolName)
                        )
                    } else if !item.text.isEmpty {
                        Text(item.text)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .background(BubbleColors.toolResultBackground(colorScheme: colorScheme))
                .cornerRadius(12)
            }

            Spacer(minLength: 40)
        }
    }

    // MARK: - Ask User Question Views

    /// Pending question (tool_call state) - shows structured questions while waiting for response
    private var askUserQuestionPendingView: some View {
        let summary = parseAskUserQuestionSummaryRobust(args: item.toolArgsJSON, result: nil)
        return askUserQuestionBubble {
            VStack(alignment: .leading, spacing: 6) {
                questionTitle(summary.displayTitle)

                if let context = summary.contextLine {
                    questionContext(context)
                }

                askUserQuestionList(summary.questions)

                HStack(spacing: 4) {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 12, height: 12)
                    Text("Waiting for response...")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    /// Completed question exchange (tool_result state) - shows Q&A grouped together
    private func askUserQuestionExchangeView(for item: AgentChatItem) -> some View {
        let summary = parseAskUserQuestionSummaryRobust(args: item.toolArgsJSON, result: item.toolResultJSON)
        return askUserQuestionBubble {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        questionTitle(summary.displayTitle)
                        if let status = summary.statusText {
                            Text(status)
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.12))
                                .cornerRadius(6)
                        }
                    }
                    if let context = summary.contextLine {
                        questionContext(context)
                    }
                }

                AskUserQuestionResultView(summary: summary)
            }
        }
    }

    private func questionTitle(_ title: String) -> some View {
        Text(title)
            .font(fontPreset.standardFont)
            .foregroundColor(.primary)
            .textSelection(.enabled)
    }

    private func questionContext(_ context: String) -> some View {
        Text(context)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
            .foregroundColor(.secondary)
            .lineLimit(2)
            .textSelection(.enabled)
    }

    private func askUserQuestionBubble(@ViewBuilder content: () -> some View) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 14))
                        .foregroundColor(.blue)
                    content()
                }
                timestampView
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.blue.opacity(0.08))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.blue.opacity(0.2), lineWidth: 1)
            )
            Spacer(minLength: 40)
        }
    }

    private func askUserQuestionList(_ questions: [AskUserQuestionSummary.Question]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(questions.prefix(3).enumerated()), id: \.element.id) { index, question in
                HStack(alignment: .top, spacing: 5) {
                    Text(questions.count == 1 ? "Q" : "Q\(index + 1)")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .bold))
                        .foregroundColor(.secondary)
                        .frame(width: questions.count == 1 ? 14 : 22, alignment: .leading)
                    Text(question.question)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            if questions.count > 3 {
                Text("+ \(questions.count - 3) more")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - System Bubble

    private var systemBubble: some View {
        HStack {
            if let summaryLines = legacyTranscriptSummaryLines {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(summaryLines.primary)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 6) {
                        Text(summaryLines.secondary)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(
                    minHeight: AgentTranscriptCollapsedCardMetrics.collapsedHeight,
                    maxHeight: AgentTranscriptCollapsedCardMetrics.collapsedHeight,
                    alignment: .leading
                )
                .background(systemBubbleBackground)
                .overlay(systemBubbleOutline)
            } else if let laneUpdate = laneUpdatePresentation {
                laneUpdateRow(laneUpdate)
            } else {
                HStack(spacing: 6) {
                    if let attribution = item.crossSessionAttribution {
                        AgentCrossSessionAttributionBadge(attribution: attribution, fontPreset: fontPreset)
                    }
                    Text(verbatim: item.text)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)

                    Spacer()

                    MessageTimestampText(date: item.timestamp)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundColor(.secondary.opacity(0.7))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(systemBubbleBackground)
                .overlay(systemBubbleOutline)
            }
        }
    }

    private var systemBubbleBackground: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(BubbleColors.toolResultBackground(colorScheme: colorScheme))
    }

    private var systemBubbleOutline: some View {
        RoundedRectangle(cornerRadius: 16)
            .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
    }

    // MARK: - Lane Update Row

    /// The structured row for an accepted lane-update item, or `nil` for every other system row.
    ///
    /// Keyed off the exact canonical marker plus independently validated metadata: a legacy row, a
    /// malformed blob, and an overflow-only batch keep the system styling but show only the generic
    /// body rather than a partially formatted lane list. Every string is rendered with
    /// `Text(verbatim:)` because lane labels are target-derived and must never reach Markdown parsing.
    private var laneUpdatePresentation: AgentLaneUpdateDisplayAttribution.RowPresentation? {
        AgentLaneUpdateDisplayAttribution.rowPresentation(for: item)
    }

    /// Body-size lane lines under a fixed RepoPrompt header, so which overseen session did what is
    /// scannable at the user's chosen font scale instead of buried in one small sentence.
    private func laneUpdateRow(
        _ presentation: AgentLaneUpdateDisplayAttribution.RowPresentation
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: fontPreset.scaledMetric(8 as CGFloat)) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                .foregroundColor(.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: fontPreset.scaledMetric(3 as CGFloat)) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: AgentLaneUpdateDisplayAttribution.RowPresentation.title)
                        .font(fontPreset.standardFontSemibold)
                        .foregroundColor(.primary)
                    Spacer(minLength: 8)
                    MessageTimestampText(date: item.timestamp)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundColor(.secondary.opacity(0.7))
                }

                Text(verbatim: presentation.summary)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(Array(presentation.lanes.enumerated()), id: \.offset) { _, lane in
                    laneUpdateLaneLine(lane)
                }

                if let additional = presentation.additionalLanesText {
                    Text(verbatim: additional)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .medium))
                        .foregroundColor(.secondary)
                }

                if let overflowNote = presentation.overflowNote {
                    Text(verbatim: overflowNote)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(BubbleColors.toolResultBackground(colorScheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.accentColor.opacity(0.3), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: presentation.accessibilityLabel))
        .modifier(LaneUpdateDeliveryAccessibilityValue(date: item.timestamp))
    }

    /// `“Label” — status`: the label in primary semibold, RepoPrompt's observation in secondary, so
    /// the two can never be mistaken for one string even when a label contains a dash.
    private func laneUpdateLaneLine(
        _ lane: AgentLaneUpdateDisplayAttribution.RowPresentation.Lane
    ) -> some View {
        var line = Text(verbatim: lane.quotedLabel)
            .font(fontPreset.standardFontSemibold)
            .foregroundColor(.primary)
        if let statusChange = lane.statusChange {
            line = line + Text(verbatim: " \u{2014} \(statusChange.to.currentStatePhrase)")
                .font(fontPreset.standardFont)
                .foregroundColor(.secondary)
        }
        return line
            .fixedSize(horizontal: false, vertical: true)
            .hoverTooltip(lane.statusChange?.changeDescription)
    }

    // MARK: - Error Bubble

    private var legacyTranscriptSummaryLines: (primary: String, secondary: String)? {
        let rawParts = item.text
            .components(separatedBy: " • ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard rawParts.count >= 2 else { return nil }
        let joined = item.text.lowercased()
        guard joined.contains("tool called")
            || joined.contains("tools called")
            || joined.contains("hidden tool call")
            || joined.contains("hidden tool calls")
        else {
            return nil
        }
        let firstLineCount = rawParts.count >= 4 ? 2 : 1
        let primary = rawParts.prefix(firstLineCount).joined(separator: " • ")
        let secondary = rawParts.dropFirst(firstLineCount).joined(separator: " • ")
        guard !secondary.isEmpty else { return nil }
        return (primary, secondary)
    }

    private var errorBubble: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                            .foregroundColor(BubbleColors.errorRed)

                        Text(item.text)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
                            .foregroundColor(.primary)
                    }

                    if shouldShowCodexManagedLoginAction {
                        VStack(alignment: .leading, spacing: 6) {
                            if !codexManagedLoginCompleted {
                                HStack(spacing: 12) {
                                    Button(action: startCodexManagedChatgptLogin) {
                                        HStack(spacing: 6) {
                                            if activeCodexManagedLoginFlow == .browser {
                                                ProgressView()
                                                    .controlSize(.small)
                                            }
                                            Text(CodexManagedAuthRecoveryClassifier.loginActionTitle)
                                        }
                                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundColor(.primary)
                                    .disabled(activeCodexManagedLoginFlow == .browser)

                                    Button(action: startCodexManagedChatgptDeviceCodeLogin) {
                                        Text(CodexManagedAuthRecoveryClassifier.deviceCodeActionTitle)
                                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundColor(.secondary)
                                    .disabled(activeCodexManagedLoginFlow == .deviceCode)
                                }
                            }

                            if let code = codexManagedDeviceCode {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Enter this one-time code on the verification page:")
                                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                                        .foregroundColor(.secondary)
                                    HStack(spacing: 8) {
                                        Text(code.userCode)
                                            .font(.system(size: 16, weight: .semibold, design: .monospaced))
                                            .textSelection(.enabled)
                                        Button(didCopyCodexManagedDeviceCode ? "Copied" : "Copy code") {
                                            copyCodexManagedDeviceCode(code.userCode)
                                        }
                                        .buttonStyle(.plain)
                                        Button("Open verification page") {
                                            NSWorkspace.shared.open(code.verificationURL)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(8)
                                .background(Color.secondary.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }

                            if let feedback = codexManagedLoginFeedback {
                                Text(feedback)
                                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                                    .foregroundColor(codexManagedLoginCompleted ? .secondary : BubbleColors.errorRed)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(BubbleColors.errorBackground(colorScheme: colorScheme))
                .cornerRadius(12)

                MessageFooterStrip(
                    text: item.text,
                    timestamp: item.timestamp,
                    isTrailing: false,
                    hasHandoffButton: false
                )
            }

            Spacer(minLength: 60)
        }
    }

    // MARK: - Thinking Bubble

    private var thinkingBubble: some View {
        HStack(spacing: 0) {
            // Thin left accent bar
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.secondary.opacity(0.25))
                .frame(width: 3)
                .padding(.vertical, 4)

            MarkdownTextView(
                text: item.text,
                isMarkdown: true,
                allowInteraction: true,
                forceTextColor: .secondary.opacity(0.85),
                bareURLLinkificationPolicy: .httpHTTPSOnly
            )
            .padding(.vertical, 6)
            .padding(.leading, 10)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Prevent the HStack from stretching vertically to fill available space.
        // The RoundedRectangle accent bar (a Shape) is vertically greedy and will
        // expand when the parent offers more height than the text content needs
        // (e.g. when the transcript frame has minHeight: viewportHeight).
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(BubbleColors.thinkingBubbleBackground(colorScheme: colorScheme))
        )
        .padding(.trailing, 60)
    }

    // MARK: - Tool Name Helpers

    /// Check if tool name is a RepoPrompt ask-user variant.
    private func isAskUserTool(_ name: String?) -> Bool {
        MCPIntegrationHelper.isRepoPromptAskUserToolName(name)
    }

    /// Hide internal coordination tools from transcript cards.
    private func isHiddenAgentTool(_ name: String?) -> Bool {
        AgentToolTrackingSupport.shouldHideToolFromTranscript(name)
    }

    // MARK: - Helper Views

    private var timestampView: some View {
        MessageTimestampText(date: item.timestamp)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            .foregroundColor(.secondary.opacity(0.7))
            .padding(.horizontal, 4)
    }

    private var shouldShowCodexManagedLoginAction: Bool {
        item.kind == .error && CodexManagedAuthRecoveryClassifier.preservesAsUserFacingGuidance(item.text)
    }

    private func startCodexManagedChatgptLogin() {
        guard activeCodexManagedLoginFlow != .browser else { return }
        let operationID = UUID()
        codexManagedLoginOperationID = operationID
        activeCodexManagedLoginFlow = .browser
        codexManagedLoginFeedback = nil
        codexManagedLoginCompleted = false
        clearCodexManagedDeviceCode()

        Task { @MainActor in
            defer {
                if codexManagedLoginOperationID == operationID {
                    activeCodexManagedLoginFlow = nil
                    codexManagedLoginOperationID = nil
                    clearCodexManagedDeviceCode()
                }
            }
            do {
                guard let codexManagedLoginAction else {
                    codexManagedLoginFeedback = "Codex login is unavailable in this view. Open CLI Providers to sign in."
                    return
                }
                let authenticated = try await codexManagedLoginAction.browser { url in
                    guard codexManagedLoginOperationID == operationID else { return }
                    NSWorkspace.shared.open(url)
                }
                guard codexManagedLoginOperationID == operationID else { return }
                guard authenticated else {
                    codexManagedLoginFeedback = "Codex login did not complete. Retry the login or open CLI Providers."
                    return
                }
                codexManagedLoginCompleted = true
                codexManagedLoginFeedback = "Login complete. Send your next message to reconnect Codex."
            } catch {
                guard codexManagedLoginOperationID == operationID else { return }
                codexManagedLoginFeedback = error.localizedDescription
            }
        }
    }

    private func startCodexManagedChatgptDeviceCodeLogin() {
        guard activeCodexManagedLoginFlow != .deviceCode else { return }
        let operationID = UUID()
        codexManagedLoginOperationID = operationID
        activeCodexManagedLoginFlow = .deviceCode
        codexManagedLoginFeedback = "Requesting a one-time device code…"
        codexManagedLoginCompleted = false
        clearCodexManagedDeviceCode()

        Task { @MainActor in
            defer {
                if codexManagedLoginOperationID == operationID {
                    activeCodexManagedLoginFlow = nil
                    codexManagedLoginOperationID = nil
                    clearCodexManagedDeviceCode()
                }
            }
            do {
                guard let codexManagedLoginAction else {
                    codexManagedLoginFeedback = "Codex login is unavailable in this view. Open CLI Providers to sign in."
                    return
                }
                let authenticated = try await codexManagedLoginAction.deviceCode { code, shouldOpenVerificationURL in
                    guard codexManagedLoginOperationID == operationID else { return }
                    codexManagedDeviceCode = code
                    codexManagedLoginFeedback = "Enter the code above; RepoPrompt CE will keep checking this separate Codex sign-in."
                    if shouldOpenVerificationURL {
                        NSWorkspace.shared.open(code.verificationURL)
                    }
                }
                guard codexManagedLoginOperationID == operationID else { return }
                guard authenticated else {
                    codexManagedLoginFeedback = "Codex device-code login did not complete. Request a new code or open CLI Providers."
                    return
                }
                codexManagedLoginCompleted = true
                codexManagedLoginFeedback = "Login complete. Send your next message to reconnect Codex."
            } catch {
                guard codexManagedLoginOperationID == operationID else { return }
                codexManagedLoginFeedback = error.localizedDescription
            }
        }
    }

    private func clearCodexManagedDeviceCode() {
        codexManagedDeviceCode = nil
        didCopyCodexManagedDeviceCode = false
    }

    private func copyCodexManagedDeviceCode(_ code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        didCopyCodexManagedDeviceCode = true
    }

    private func formatJSON(_ jsonString: String) -> String {
        ToolJSON.prettyPrinted(jsonString)
    }

    // MARK: - Tool Display Helpers

    private struct ToolCallBubblePresentation {
        let iconName: String
        let title: String
        let summary: String?
    }

    private func toolCallBubblePresentation(toolName: String?, args: String?) -> ToolCallBubblePresentation {
        let normalized = normalizedToolCardName(toolName) ?? toolName
        let argsObject = parseJSONObject(args)
        let webPresentation = AgentWebToolActionPresentation.classify(AgentWebToolActionInput(
            rawToolName: toolName,
            normalizedToolName: normalized,
            argsObject: argsObject,
            resultObject: nil
        ))
        return ToolCallBubblePresentation(
            iconName: toolIconName(forNormalizedToolName: normalized),
            title: webPresentation?.title ?? toolDisplayName(forNormalizedToolName: normalized),
            summary: webPresentation?.subtitle ?? toolArgsSummary(normalizedToolName: normalized, argsObject: argsObject)
        )
    }

    /// Get appropriate icon for tool call
    private func toolIconName(forNormalizedToolName normalized: String?) -> String {
        switch normalized {
        case "ask_user_question", "ask_user": "questionmark.circle"
        case "read_file": "doc.text"
        case "apply_edits": "pencil"
        case "file_actions": "doc.badge.plus"
        case "file_search": "magnifyingglass.circle"
        case "search", "web_read": "globe"
        case "get_file_tree": "folder"
        case "get_code_structure": "list.bullet.indent"
        case "manage_selection": "checkmark.circle"
        case "workspace_context": "square.stack.3d.up"
        case "ask_oracle", "oracle_send": "brain"
        case "oracle_utils": "brain.head.profile"
        case "chat_send": "bubble.left.and.bubble.right"
        case "context_builder": "sparkles"
        default: "gearshape.fill"
        }
    }

    /// Get human-readable display name for tool
    private func toolDisplayName(forNormalizedToolName normalized: String?) -> String {
        switch normalized {
        case "ask_user_question", "ask_user": "User Question"
        case "read_file": "Read File"
        case "apply_edits": "Edit File"
        case "file_actions": "File Action"
        case "file_search": "Search"
        case "search": "Web Search"
        case "web_read": "Read Web Page"
        case "get_file_tree": "File Tree"
        case "get_code_structure": "Code Structure"
        case "manage_selection": "Selection"
        case "workspace_context": "Context"
        case "ask_oracle", "oracle_send": "Oracle"
        case "oracle_utils": "Oracle Utils"
        case "chat_send": "Chat"
        case "context_builder": "Context Builder"
        case let name?: name
        default: "Tool Call"
        }
    }

    /// Extract key argument for inline display
    private func toolArgsSummary(normalizedToolName: String?, argsObject json: [String: Any]?) -> String? {
        guard let json else { return nil }

        switch normalizedToolName {
        case "ask_user_question", "ask_user":
            if let question = json["question"] as? String {
                return compactSingleLine(question, maxLength: 80)
            }
        case "read_file":
            if let path = json["path"] as? String {
                return shortenPath(path)
            }
        case "apply_edits":
            if let path = json["path"] as? String {
                return shortenPath(path)
            }
        case "file_search":
            if let pattern = json["pattern"] as? String {
                return "\"\(pattern)\""
            }
        case "get_file_tree":
            if let path = json["path"] as? String {
                return shortenPath(path)
            }
        case "manage_selection":
            if let op = json["op"] as? String {
                return op
            }
        case "ask_oracle":
            if let mode = json["mode"] as? String, !mode.isEmpty {
                return mode
            }
            if let message = json["message"] as? String, !message.isEmpty {
                return compactSingleLine(message, maxLength: 80)
            }
        default:
            break
        }
        return nil
    }

    /// Whether to show full args block (hide for simple tools with inline summary)
    private func shouldShowFullArgs(toolName: String?) -> Bool {
        switch toolName {
        case "ask_user_question", "ask_user":
            false
        case "read_file", "get_file_tree":
            false // Path shown inline
        case "manage_selection":
            true // Show full args to see paths
        default:
            true
        }
    }

    /// Shorten a file path for display
    private func shortenPath(_ path: String) -> String {
        let components = path.split(separator: "/")
        if components.count <= 2 {
            return path
        }
        // Show last 2 components
        return "..." + components.suffix(2).joined(separator: "/")
    }

    // MARK: - Tool Result Display Helpers

    /// Get icon for tool result
    private func toolResultIconName(for toolName: String?) -> String {
        switch toolName {
        case "ask_user_question", "ask_user": "questionmark.circle.fill"
        case "read_file": "doc.text.fill"
        case "apply_edits": "checkmark.circle.fill"
        case "file_search": "magnifyingglass"
        case "get_file_tree": "folder.fill"
        case "get_code_structure": "list.bullet.indent"
        case "ask_oracle", "oracle_send", "chat_send": "sparkles"
        default: "arrow.turn.down.right"
        }
    }

    /// Get display name for tool result
    private func toolResultDisplayName(for toolName: String?) -> String {
        switch toolName {
        case "ask_user_question", "ask_user": "User Question"
        case "read_file": "File Content"
        case "apply_edits": "Edit Result"
        case "file_search": "Search Results"
        case "get_file_tree": "File Tree"
        case "get_code_structure": "Code Structure"
        case "manage_selection": "Selection Updated"
        case "ask_oracle", "oracle_send": "Oracle Response"
        case "oracle_utils": "Oracle Result"
        case "chat_send": "Chat Response"
        case let name?: "\(name) Result"
        default: "Result"
        }
    }

    /// Extract summary from tool result for header display
    private func toolResultSummary(toolName: String?, result: String?) -> String? {
        guard let result else { return nil }

        switch toolName {
        case "ask_user_question", "ask_user":
            if let resultObject = parseJSONObject(result) {
                let skipped = resultObject["skipped"] as? Bool ?? false
                let timedOut = resultObject["timed_out"] as? Bool ?? false
                let response = resultObject["response"] as? String
                let structuredAnswers = resultObject["answers"] as? [String: Any]
                if skipped {
                    return "Skipped"
                }
                if timedOut {
                    return "Timed out"
                }
                if response?.isEmpty == false || structuredAnswers?.isEmpty == false {
                    return "Answered"
                }
            }
        case "read_file":
            let lines = result.components(separatedBy: "\n").count
            return "\(lines) lines"
        case "file_search":
            // Look for match count in result
            if result.contains("matches") || result.contains("match") {
                if let range = result.range(of: #"(\d+)\s*(match|result)"#, options: .regularExpression) {
                    return String(result[range])
                }
            }
        case "apply_edits":
            if result.contains("✅") || result.lowercased().contains("success") {
                return "Success"
            } else if result.contains("❌") || result.lowercased().contains("failed") {
                return "Failed"
            }
        default:
            break
        }
        return nil
    }

    /// Get preview line count based on tool type
    private func previewLineCount(for toolName: String?) -> Int {
        switch toolName {
        case "ask_user_question", "ask_user": 5
        case "apply_edits": 20 // Show more for diffs
        case "read_file": 15
        case "file_search": 15
        case "get_file_tree": 25
        case "get_code_structure": 20
        default: 10
        }
    }
}

// MARK: - Ask User Question Summary

struct AskUserQuestionSummary {
    struct Question: Identifiable {
        let id: String
        let header: String?
        let question: String
        let answer: String?
        let skipped: Bool
    }

    let title: String?
    let context: String?
    let questions: [Question]
    let skipped: Bool
    let timedOut: Bool
    let isHistoricalScalar: Bool
    /// True for transcripts saved before ask_user exchanges were persisted: only a status summary
    /// survived, so there are no questions or answers to show.
    var detailsUnavailable = false

    var displayTitle: String {
        if detailsUnavailable {
            return "Question"
        }
        if let title, !title.isEmpty {
            return questions.count > 1 ? "\(title) (\(questions.count) questions)" : title
        }
        return questions.count == 1 ? "Question" : "Clarifying questions (\(questions.count) questions)"
    }

    var contextLine: String? {
        guard let context, !context.isEmpty else { return nil }
        return context
    }

    var statusText: String? {
        if skipped { return "Skipped" }
        if timedOut { return "Timed out" }
        return nil
    }
}

private struct AskUserQuestionArgs: Decodable {
    struct Question: Decodable {
        let id: String?
        let header: String?
        let question: String
    }

    let title: String?
    let context: String?
    let questions: [Question]?
    let question: String?
}

private struct AskUserQuestionResult: Decodable {
    struct Answer: Decodable {
        let answers: [String]?
        let selectedOptions: [String]?
        let customResponse: String?
        let skipped: Bool?

        private enum CodingKeys: String, CodingKey {
            case answers
            case selectedOptions = "selected_options"
            case customResponse = "custom_response"
            case skipped
        }
    }

    let answers: [String: Answer]?
    let response: String?
    let skipped: Bool?
    let timedOut: Bool?

    var hasResponseFields: Bool {
        answers != nil || response != nil || skipped != nil || timedOut != nil
    }

    private enum CodingKeys: String, CodingKey {
        case answers
        case response
        case skipped
        case timedOut = "timed_out"
    }
}

/// Render structured ask_user replies and retained scalar transcripts.
func parseAskUserQuestionSummaryRobust(args: String?, result: String?) -> AskUserQuestionSummary {
    let resultString = result?.trimmingCharacters(in: .whitespacesAndNewlines)
    let argsDTO = askUserQuestionArgs(args: args, result: resultString)
    let resultDTO = decodeAskUserQuestionResult(resultString)
    let structuredQuestions = argsDTO?.questions ?? []
    let isStructured = !structuredQuestions.isEmpty
    let timedOut = resultDTO?.timedOut ?? false
    let skipped = resultDTO?.skipped ?? false

    if isStructured {
        let questions = structuredQuestions.enumerated().map { index, question -> AskUserQuestionSummary.Question in
            let fallbackID = "question_\(index + 1)"
            let id = normalizedNonEmpty(question.id) ?? fallbackID
            let answer = resultDTO?.answers?[id]
            let questionSkipped = answer?.skipped ?? skipped
            return AskUserQuestionSummary.Question(
                id: id,
                header: normalizedNonEmpty(question.header),
                question: question.question,
                answer: questionSkipped ? "Skipped" : displayAnswer(from: answer, timedOut: timedOut),
                skipped: questionSkipped
            )
        }
        return AskUserQuestionSummary(
            title: normalizedNonEmpty(argsDTO?.title),
            context: normalizedNonEmpty(argsDTO?.context),
            questions: questions.isEmpty ? [fallbackQuestion()] : questions,
            skipped: skipped,
            timedOut: timedOut,
            isHistoricalScalar: false
        )
    }

    if argsDTO?.question == nil, isSummaryOnlyAskUserResult(resultString) {
        return AskUserQuestionSummary(
            title: nil,
            context: nil,
            questions: [],
            skipped: skipped,
            timedOut: timedOut,
            isHistoricalScalar: false,
            detailsUnavailable: true
        )
    }

    let question = normalizedNonEmpty(argsDTO?.question) ?? "Question"
    let response: String? = {
        if let resultDTO {
            return normalizedNonEmpty(resultDTO.response)
        }
        return normalizedNonEmpty(resultString)
    }()
    let scalarQuestion = AskUserQuestionSummary.Question(
        id: "question",
        header: nil,
        question: question,
        answer: scalarDisplayAnswer(response: response, skipped: skipped, timedOut: timedOut),
        skipped: skipped
    )
    return AskUserQuestionSummary(
        title: nil,
        context: nil,
        questions: [scalarQuestion],
        skipped: skipped,
        timedOut: timedOut,
        isHistoricalScalar: true
    )
}

/// Saved transcripts drop tool args; their persisted result carries the title and questions instead.
private func askUserQuestionArgs(args: String?, result: String?) -> AskUserQuestionArgs? {
    let fromArgs = ToolJSON.decodeResult(AskUserQuestionArgs.self, from: args)
    if fromArgs?.question != nil || fromArgs?.questions?.isEmpty == false {
        return fromArgs
    }
    let fromResult = ToolJSON.decodeResult(AskUserQuestionArgs.self, from: result)
    return fromResult?.questions?.isEmpty == false ? fromResult : fromArgs
}

/// A bare persisted status summary (`summary_only` with no reply fields) has nothing to render as Q&A.
private func isSummaryOnlyAskUserResult(_ result: String?) -> Bool {
    guard let object = parseJSONObject(result) else { return false }
    return object["summary_only"] as? Bool == true
        && object["answers"] == nil
        && object["response"] == nil
        && object["questions"] == nil
}

private func decodeAskUserQuestionResult(_ result: String?) -> AskUserQuestionResult? {
    let direct = ToolJSON.decodeResult(AskUserQuestionResult.self, from: result)
    if direct?.hasResponseFields == true {
        return direct
    }
    // The MCP formatter encloses JSON in a text block. Claude can supply that block's text
    // directly, while Codex can supply it inside a CallTool result envelope.
    let text = ToolJSON.preferredStructuredResultJSON(from: result, requireEnvelope: true) ?? result
    let openingFence = "```json\n"
    let closingFence = "\n```"
    guard let text, text.hasPrefix(openingFence), text.hasSuffix(closingFence) else { return direct }
    let json = String(text.dropFirst(openingFence.count).dropLast(closingFence.count))
    let unfenced = ToolJSON.decodeResult(AskUserQuestionResult.self, from: json)
    return unfenced?.hasResponseFields == true ? unfenced : direct
}

private func normalizedNonEmpty(_ value: String?) -> String? {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
}

private func fallbackQuestion() -> AskUserQuestionSummary.Question {
    AskUserQuestionSummary.Question(
        id: "question",
        header: nil,
        question: "Question",
        answer: nil,
        skipped: false
    )
}

private func displayAnswer(from answer: AskUserQuestionResult.Answer?, timedOut: Bool) -> String? {
    guard let answer else { return timedOut ? "No response (timed out)" : nil }
    if answer.skipped == true {
        return "Skipped"
    }
    let explicitAnswers = answer.answers?.compactMap(normalizedNonEmpty) ?? []
    if !explicitAnswers.isEmpty {
        return explicitAnswers.joined(separator: ", ")
    }
    var parts = answer.selectedOptions?.compactMap(normalizedNonEmpty) ?? []
    if let custom = normalizedNonEmpty(answer.customResponse) {
        parts.append(custom)
    }
    if !parts.isEmpty {
        return parts.joined(separator: ", ")
    }
    return timedOut ? "No response (timed out)" : "No response"
}

private func scalarDisplayAnswer(response: String?, skipped: Bool, timedOut: Bool) -> String {
    if skipped { return "Skipped" }
    if timedOut { return response ?? "Timed out" }
    return response ?? "No response"
}

/// Parse JSON object from a raw JSON string (no markdown handling).
private func parseJSONObject(_ jsonString: String?) -> [String: Any]? {
    guard let data = ToolJSON.data(from: jsonString),
          let obj = try? JSONSerialization.jsonObject(with: data),
          let dict = obj as? [String: Any]
    else { return nil }
    return dict
}

private func compactSingleLine(_ text: String, maxLength: Int) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
    if singleLine.count <= maxLength {
        return singleLine
    }
    let endIndex = singleLine.index(singleLine.startIndex, offsetBy: maxLength)
    return String(singleLine[..<endIndex]) + "..."
}

enum AgentAssistantLineDerivation {
    struct PreviewSummary: Equatable {
        let lineCount: Int
        let previewText: String
        let displayedLineCount: Int
        let remainingLineCount: Int
        let needsCollapse: Bool
    }

    static func lineCount(upTo limit: Int, in text: String) -> (count: Int, isExact: Bool) {
        var count = 1
        guard limit >= count else {
            return (count, false)
        }

        let newlineScalars = CharacterSet.newlines
        for scalar in text.unicodeScalars where newlineScalars.contains(scalar) {
            count += 1
            if count > limit {
                return (count, false)
            }
        }
        return (count, true)
    }

    static func previewSummary(for text: String, previewLineCount: Int) -> PreviewSummary {
        let normalizedPreviewLineCount = max(0, previewLineCount)
        let lines = text.components(separatedBy: .newlines)
        return PreviewSummary(
            lineCount: lines.count,
            previewText: lines.prefix(normalizedPreviewLineCount).joined(separator: "\n"),
            displayedLineCount: min(lines.count, normalizedPreviewLineCount),
            remainingLineCount: max(0, lines.count - normalizedPreviewLineCount),
            needsCollapse: lines.count > normalizedPreviewLineCount
        )
    }
}

private struct CollapsibleAssistantTranscriptContent: View {
    let text: String
    var bareURLLinkificationPolicy: BareURLLinkificationPolicy = .disabled
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @AgentTranscriptDisclosure("CollapsibleAssistantTranscriptContent") private var isExpanded = false
    private let previewLineCount = 10

    private var collapsedPreviewMaxHeight: CGFloat {
        let font = fontPreset.nsFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return max(lineHeight, 1) * CGFloat(previewLineCount)
    }

    private var lineSummary: AgentAssistantLineDerivation.PreviewSummary {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let summary = AgentAssistantLineDerivation.previewSummary(
            for: text,
            previewLineCount: previewLineCount
        )
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .assistantPreview,
                startMS: diagnosticsStartMS,
                text: text,
                lineCount: summary.lineCount,
                previewLineCount: previewLineCount,
                displayedLineCount: isExpanded ? summary.lineCount : summary.displayedLineCount,
                remainingLineCount: summary.remainingLineCount,
                needsCollapse: summary.needsCollapse,
                expanded: isExpanded,
                didSplitFullArray: false
            )
        #endif
        return summary
    }

    var body: some View {
        let summary = lineSummary
        VStack(alignment: .leading, spacing: 6) {
            if isExpanded || !summary.needsCollapse {
                MarkdownTextView(
                    text: text,
                    isMarkdown: true,
                    allowInteraction: true,
                    bareURLLinkificationPolicy: bareURLLinkificationPolicy
                )
            } else if bareURLLinkificationPolicy.isEnabled, BareURLLinkifier.containsHTTPHTTPSURLSignal(in: summary.previewText) {
                MarkdownTextView(
                    text: summary.previewText,
                    isMarkdown: true,
                    allowInteraction: true,
                    bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                    suppressBareLinksTouchingEndBoundary: true
                )
                .frame(maxHeight: collapsedPreviewMaxHeight, alignment: .top)
                .clipped()
            } else {
                Text(summary.previewText)
                    .font(fontPreset.standardFont)
                    .foregroundColor(.primary)
                    .lineLimit(previewLineCount)
                    .textSelection(.enabled)
            }

            if summary.needsCollapse {
                Button {
                    if isExpanded {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            $isExpanded.wrappedValue = false
                        }
                    } else {
                        $isExpanded.wrappedValue = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                        Text(isExpanded ? "Show less" : "Show \(summary.remainingLineCount) more lines")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct AskUserQuestionResultView: View {
    let summary: AskUserQuestionSummary
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if summary.detailsUnavailable {
                Text("The questions and answers were not saved with this transcript.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            ForEach(Array(summary.questions.enumerated()), id: \.element.id) { index, question in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top, spacing: 6) {
                        Text(summary.questions.count == 1 ? "Q" : "Q\(index + 1)")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: summary.questions.count == 1 ? 14 : 22, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            if let header = question.header {
                                Text(header)
                                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                                    .foregroundColor(.primary)
                            }
                            Text(question.question)
                                .font(fontPreset.standardFont)
                                .foregroundColor(.primary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                    }

                    HStack(alignment: .top, spacing: 6) {
                        Text("A")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: summary.questions.count == 1 ? 14 : 22, alignment: .leading)
                        Text(question.answer ?? "No response")
                            .font(fontPreset.standardFont)
                            .foregroundColor(question.skipped || summary.timedOut ? .secondary : .primary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

// MARK: - Shared Components

// CollapsibleUserMessage is now in Common/CollapsibleUserMessage.swift

private struct AgentTranscriptCodePreview: View {
    let content: String
    let language: String?
    let previewLineCount: Int
    var allowInteraction = true
    @AgentTranscriptDisclosure("CodePreview") private var isExpanded = false

    var body: some View {
        CollapsibleCodeBlock(
            content: content,
            language: language,
            previewLineCount: previewLineCount,
            allowInteraction: allowInteraction,
            expansion: $isExpanded
        )
    }
}

// MARK: - Tool Result Content View

/// Renders tool result content with markdown support and collapsible preview
struct ToolResultContentView: View {
    let content: String
    let toolName: String?
    let previewLineCount: Int

    @AgentTranscriptDisclosure("ToolResultContentView") private var isExpanded = false
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    init(content: String, toolName: String? = nil, previewLineCount: Int = 10) {
        self.content = content
        self.toolName = toolName
        self.previewLineCount = previewLineCount
    }

    private var lines: [String] {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let derivedLines = content.components(separatedBy: "\n")
        #if DEBUG
            let diagnosticsIsDiff = diagnosticsStartMS == nil ? nil : isDiffContent
            let diagnosticsIsJSON = diagnosticsStartMS == nil ? nil : isJSONContent
            AgentTextDerivationPerfDiagnostics.record(
                source: .toolResultPreview,
                startMS: diagnosticsStartMS,
                text: content,
                lineCount: derivedLines.count,
                previewLineCount: previewLineCount,
                displayedLineCount: isExpanded ? derivedLines.count : min(derivedLines.count, previewLineCount),
                remainingLineCount: max(0, derivedLines.count - previewLineCount),
                needsCollapse: derivedLines.count > previewLineCount,
                expanded: isExpanded,
                toolName: toolName,
                isDiff: diagnosticsIsDiff,
                isJSON: diagnosticsIsJSON,
                didSplitFullArray: true
            )
        #endif
        return derivedLines
    }

    private var needsCollapse: Bool {
        lines.count > previewLineCount
    }

    private var displayContent: String {
        if isExpanded || !needsCollapse {
            return content
        }
        return lines.prefix(previewLineCount).joined(separator: "\n")
    }

    private var remainingLineCount: Int {
        max(0, lines.count - previewLineCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Render based on content type
            if isDiffContent {
                // Render diffs with syntax highlighting
                DiffContentView(content: displayContent)
            } else if isJSONContent {
                // Render JSON with formatting
                AgentTranscriptCodePreview(
                    content: prettyPrintJSON(displayContent),
                    language: "json",
                    previewLineCount: previewLineCount
                )
            } else {
                CodeBlock(content: displayContent, allowTextInteraction: true)
            }

            if needsCollapse, !isDiffContent, !isJSONContent {
                messageExpansionButton(isExpanded: $isExpanded, remainingLineCount: remainingLineCount, fontPreset: fontPreset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Pretty print JSON if possible
    private func prettyPrintJSON(_ jsonString: String) -> String {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let output: String
        let didPrettyPrint: Bool
        if let data = jsonString.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data),
           let prettyData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
           let prettyString = String(data: prettyData, encoding: .utf8)
        {
            output = prettyString
            didPrettyPrint = true
        } else {
            output = jsonString
            didPrettyPrint = false
        }
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .toolResultJSONPrettyPrint,
                startMS: diagnosticsStartMS,
                text: jsonString,
                toolName: toolName,
                isJSON: true,
                fields: ["prettyPrinted": String(didPrettyPrint)]
            )
        #endif
        return output
    }

    private var looksLikeMarkdown: Bool {
        false
    }

    /// Check if content looks like a diff
    private var isDiffContent: Bool {
        let diffIndicators = [
            "--- a/",
            "+++ b/",
            "@@ ",
            "Unified Diff",
            "### Unified Diff"
        ]
        return diffIndicators.contains { content.contains($0) }
    }

    /// Check if content is JSON
    private var isJSONContent: Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
            (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
    }
}

@MainActor
private func messageExpansionButton(
    isExpanded: Binding<Bool>,
    remainingLineCount: @autoclosure () -> Int,
    fontPreset: FontScalePreset
) -> some View {
    Button(action: {
        withAnimation(.easeInOut(duration: 0.2)) {
            isExpanded.wrappedValue.toggle()
        }
    }) {
        HStack(spacing: 4) {
            Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
            Text(isExpanded.wrappedValue ? "Show less" : "Show \(remainingLineCount()) more lines")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
    .buttonStyle(PlainButtonStyle())
}

// MARK: - Diff Content View

/// Renders diff content with proper syntax highlighting for additions/deletions
private struct DiffContentView: View {
    let content: String
    @AgentTranscriptDisclosure("DiffContentView") private var isExpanded = false
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private let previewLineCount = 20

    private var lines: [String] {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let derivedLines = content.components(separatedBy: "\n")
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .diffPreview,
                startMS: diagnosticsStartMS,
                text: content,
                lineCount: derivedLines.count,
                previewLineCount: previewLineCount,
                displayedLineCount: isExpanded ? derivedLines.count : min(derivedLines.count, previewLineCount),
                remainingLineCount: max(0, derivedLines.count - previewLineCount),
                needsCollapse: derivedLines.count > previewLineCount,
                expanded: isExpanded,
                isDiff: true,
                didSplitFullArray: true
            )
        #endif
        return derivedLines
    }

    private var needsCollapse: Bool {
        lines.count > previewLineCount
    }

    private var displayLines: [String] {
        if isExpanded || !needsCollapse {
            return lines
        }
        return Array(lines.prefix(previewLineCount))
    }

    private var remainingLineCount: Int {
        max(0, lines.count - previewLineCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(displayLines.enumerated()), id: \.offset) { _, line in
                        diffLine(line)
                    }
                }
            }
            .semanticTextDirection(.dedicatedLeftToRight)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, design: .monospaced))
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .cornerRadius(6)

            if needsCollapse {
                messageExpansionButton(isExpanded: $isExpanded, remainingLineCount: remainingLineCount, fontPreset: fontPreset)
            }
        }
    }

    private func diffLine(_ line: String) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let foreground: Color
        let background: Color
        let weight: Font.Weight
        if trimmed.hasPrefix("+") && !trimmed.hasPrefix("+++") {
            foreground = .green
            background = .green.opacity(0.1)
            weight = .regular
        } else if trimmed.hasPrefix("-") && !trimmed.hasPrefix("---") {
            foreground = .red
            background = .red.opacity(0.1)
            weight = .regular
        } else if trimmed.hasPrefix("@@") {
            foreground = .cyan
            background = .cyan.opacity(0.1)
            weight = .regular
        } else if trimmed.hasPrefix("---") || trimmed.hasPrefix("+++") {
            foreground = .secondary
            background = .clear
            weight = .medium
        } else {
            foreground = .primary.opacity(0.8)
            background = .clear
            weight = .regular
        }

        // SwiftUI's layout direction anchors the row, but its Text still resolves the
        // first strong character. Give the diff marker its own column.
        let hasMarker = line.first.map { "+- ".contains($0) } ?? false
        return HStack(spacing: 0) {
            if hasMarker {
                Text(verbatim: String(line.prefix(1)))
            }
            Text(verbatim: String(line.dropFirst(hasMarker ? 1 : 0)))
        }
        .fontWeight(weight)
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: line))
    }
}

// MARK: - Tagged Files Badge

/// Compact badge showing attached file name(s) in a user message bubble.
/// Shows the file name for a single file, or "+N files attached" for multiple.
private struct TaggedFilesBadge: View {
    let attachments: [AgentTaggedFileAttachment]
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "paperclip")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
            Text(label)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.1))
        .clipShape(Capsule())
    }

    private var label: String {
        switch attachments.count {
        case 1:
            attachments[0].displayName
        default:
            "+\(attachments.count) files attached"
        }
    }
}

// MARK: - Preview

#if DEBUG
    struct AgentMessageBubble_Previews: PreviewProvider {
        static var previews: some View {
            ScrollView {
                VStack(spacing: 12) {
                    AgentMessageBubble(item: .user("Hello, can you help me with my code?"), windowID: 0)

                    AgentMessageBubble(item: .assistant("Of course! I'd be happy to help. What would you like to work on?"), windowID: 0)

                    AgentMessageBubble(item: .toolCall(name: "read_file", argsJSON: "{\"path\": \"/src/main.swift\"}"), windowID: 0)

                    AgentMessageBubble(item: .toolResult(name: "read_file", resultJSON: "import Foundation\n\nfunc main() {\n    print(\"Hello\")\n}"), windowID: 0)

                    AgentMessageBubble(item: .system("Agent started"), windowID: 0)

                    AgentMessageBubble(item: .error("Failed to read file: Permission denied"), windowID: 0)

                    AgentMessageBubble(item: .thinking("Analyzing the codebase..."), windowID: 0)
                }
                .padding()
            }
            .frame(width: 500, height: 600)
        }
    }
#endif
