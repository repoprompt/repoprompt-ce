import AppKit
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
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
struct MessageFooterStrip: View {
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
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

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
struct LaneUpdateDeliveryAccessibilityValue: ViewModifier {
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

/// Narrow handoff defaults projected into transcript rows so streaming `runningStatusText`,
/// `runState`, and pending-interaction changes on `AgentRunInteractionUISnapshot` never break
/// row `.equatable()` caching.
struct AgentRowHandoffDefaults: Equatable {
    let defaultDestinationAgent: AgentProviderKind
    let defaultModelRaw: String
    let defaultReasoningEffortRaw: String?

    init?(from runInteraction: AgentRunInteractionUISnapshot) {
        guard runInteraction.canForkCurrentSession else { return nil }
        defaultDestinationAgent = runInteraction.selectedAgent
        defaultModelRaw = runInteraction.selectedModelRaw
        defaultReasoningEffortRaw = runInteraction.selectedReasoningEffortRaw
    }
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
    let handoffDefaults: AgentRowHandoffDefaults?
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
            tabID: inputs.tabID, itemID: inputs.item.id,
            isTool: inputs.item.kind == .toolCall || inputs.item.kind == .toolResult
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
            handoffConfig: !isToolRow ? handoffConfig : nil,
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

    var handoffConfig: AgentHandoffConfig? {
        guard let defaults = inputs.handoffDefaults else { return nil }
        let itemID = inputs.item.id
        return AgentHandoffConfig(
            itemID: itemID,
            defaultDestinationAgent: defaults.defaultDestinationAgent,
            defaultModelRaw: defaults.defaultModelRaw,
            defaultReasoningEffortRaw: defaults.defaultReasoningEffortRaw,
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
struct AgentCrossSessionAttributionBadge: View {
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

// A bubble view for displaying agent chat items (user, assistant, tool calls, etc.)

struct AgentAssistantChunkRowInputs: Equatable {
    let itemID: UUID
    let tabID: UUID?
    let windowID: Int
    let chunk: AgentTranscriptRenderEntries.AssistantChunk
    let isStreamingTail: Bool
    let footerCopyText: String
    let footerTimestamp: Date?
    let footerRuntimeFooter: AgentMessageRuntimeFooter?
    let footerHandoffDefaults: AgentRowHandoffDefaults?
}

/// Top-level `LazyVStack` leaf for one append-stable chunk of a long assistant message.
/// Frozen chunks omit `item.text` and live streaming flags from their inputs so they stay
/// `Equatable`-unchanged across every subsequent delta while offscreen chunks remain culled.
@MainActor
struct AgentAssistantChunkRow: View, @MainActor Equatable {
    @Environment(\.handoffOmittedImageCount) private var omittedHandoffImageCount
    let inputs: AgentAssistantChunkRowInputs
    let agentModeVM: AgentModeViewModel
    let promptManager: PromptViewModel

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs
            && lhs.agentModeVM === rhs.agentModeVM
            && lhs.promptManager === rhs.promptManager
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                MarkdownTextView(
                    text: inputs.chunk.slice.text,
                    isMarkdown: true,
                    allowInteraction: true,
                    bareURLLinkificationPolicy: .httpHTTPSOnly,
                    suppressBareLinksTouchingEndBoundary: inputs.isStreamingTail,
                    preservesTrailingParagraphBreak: !inputs.chunk.isLastChunk,
                    renderCadence: inputs.isStreamingTail ? .streamingCoalesced : .immediate,
                    allowsStreamingSegmentation: false
                )
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)

                if inputs.chunk.isLastChunk, let footerTimestamp = inputs.footerTimestamp {
                    let config = footerHandoffConfig
                    MessageFooterStrip(
                        text: inputs.footerCopyText,
                        timestamp: footerTimestamp,
                        isTrailing: false,
                        handoffConfig: config,
                        hasHandoffButton: config != nil,
                        runtimeFooter: inputs.footerRuntimeFooter
                    )
                }
            }

            Spacer(minLength: 60)
        }
        #if DEBUG
        .environment(\.agentTranscriptProbeRowID, inputs.itemID)
        #endif
        .environment(\.markdownFileLinkOpener, MarkdownFileLinkOpener { target in
            await promptManager.fileManager.openFileForMarkdownLink(target)
        })
        .contextMenu {
            Button("Copy Text") {
                let text: String = if inputs.chunk.isLastChunk {
                    inputs.footerCopyText
                } else if let tabID = inputs.tabID,
                          let full = agentModeVM.sessions[tabID]?.items.first(where: { $0.id == inputs.itemID })?.text
                {
                    full
                } else {
                    inputs.chunk.slice.text
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            .disabled(inputs.chunk.slice.text.isEmpty && inputs.footerCopyText.isEmpty)
        }
    }

    private var footerHandoffConfig: AgentHandoffConfig? {
        guard let defaults = inputs.footerHandoffDefaults else {
            return nil
        }
        let itemID = inputs.itemID
        return AgentHandoffConfig(
            itemID: itemID,
            defaultDestinationAgent: defaults.defaultDestinationAgent,
            defaultModelRaw: defaults.defaultModelRaw,
            defaultReasoningEffortRaw: defaults.defaultReasoningEffortRaw,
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
