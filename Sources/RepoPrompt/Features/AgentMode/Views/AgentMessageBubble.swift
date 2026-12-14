import AppKit
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import SwiftUI

@MainActor
struct AgentMessageBubble: View {
    let item: AgentChatItem
    let isMostRecentEditBubble: Bool
    let windowID: Int
    let currentWorkspaceID: UUID?
    let currentTabID: UUID?
    let isReadOnly: Bool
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
        runtimeFooter: AgentMessageRuntimeFooter? = nil,
        isReadOnly: Bool = false
    ) {
        self.item = item
        self.isMostRecentEditBubble = isMostRecentEditBubble
        self.windowID = windowID
        self.currentWorkspaceID = currentWorkspaceID
        self.currentTabID = currentTabID
        self.isReadOnly = isReadOnly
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
            } else if isReadOnly {
                toolCallBubble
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
            } else if isReadOnly {
                toolResultBubble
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
                    if item.codexGoalMode != nil || item.workflow != nil || item.hasNonLocalProvenance {
                        HStack(spacing: 6) {
                            if let attribution = item.crossSessionAttribution {
                                AgentCrossSessionAttributionBadge(attribution: attribution, fontPreset: fontPreset)
                            }
                            if let metadata = item.externalInputMetadata {
                                externalClientBadge(metadata)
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
                    if let context = item.externalInputMetadata?.context, !context.isEmpty {
                        externalClientContext(context)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                            .foregroundColor(.secondary)
                    }
                    MarkdownTextView(
                        text: displayText,
                        isMarkdown: true,
                        allowInteraction: true,
                        bareURLLinkificationPolicy: .httpHTTPSOnly
                    )
                    .equatable()
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(BubbleColors.lightBlue)
                .cornerRadius(20)

                MessageFooterStrip(text: displayText, timestamp: item.timestamp, isTrailing: true, handoffConfig: handoffConfig, hasHandoffButton: handoffConfig != nil)
            }
        }
    }

    private func externalClientBadge(_ metadata: AgentExternalInputMetadata) -> some View {
        let label = metadata.clientLabel.map { "From \($0)" } ?? "Local client"
        let tooltip = "Delivered by an external local client (caller unverified)."
        return HStack(spacing: 4) {
            Image(systemName: "arrow.up.right.square")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            Text(verbatim: label)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundColor(.teal)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.teal.opacity(0.15))
        .clipShape(Capsule())
        .hoverTooltip(tooltip)
        .accessibilityHint(Text(tooltip))
    }

    @ViewBuilder
    private func externalClientContext(_ context: String) -> some View {
        if context.count <= 100, !context.contains(where: \.isNewline) {
            HStack(spacing: 6) {
                Rectangle().fill(Color.teal.opacity(0.5)).frame(width: 2, height: 14)
                Text(verbatim: context)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            DisclosureGroup {
                Text(verbatim: context)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(6)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
            } label: {
                Text(verbatim: "Context  " + String(context.prefix(100)).components(separatedBy: .newlines).joined(separator: " "))
                    .lineLimit(1)
                    .truncationMode(.tail)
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
