import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptFileSystem
import SwiftUI

func performAgentToolCardExpansionStateUpdateWithoutAnimation(_ update: () -> Void) {
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction) {
        update()
    }
}

extension EnvironmentValues {
    @Entry var agentToolCardAutoExpandEnabled: Bool = true

    @Entry var agentLiveBashExecutionByItemID: [UUID: AgentModeViewModel.BashLiveExecutionState] = [:]

    @Entry var agentRecentAssistantItemIDs: Set<UUID> = []

    @Entry var agentMessageRuntimeFooterByItemID: [UUID: AgentMessageRuntimeFooter] = [:]

    @Entry var agentApprovalVisible: Bool = false
}

enum AgentToolCardRenderedBashPhase: String, Equatable {
    case live
    case completed
}

enum AgentToolCardRenderMode: String, Equatable {
    case diffPreview
    case toolSpecificNoDiff
    case markdownFallback
}

struct AgentToolCardRenderState: Equatable {
    let itemID: UUID
    let toolName: String
    let isExpanded: Bool
    let bashPhase: AgentToolCardRenderedBashPhase?
    let renderMode: AgentToolCardRenderMode?
}

#if DEBUG
    @MainActor
    enum ToolCardHeaderProbe {
        static var sink: ((Date?) -> Void)?
    }

    extension EnvironmentValues {
        @Entry var collectsAgentToolCardRenderStates = false
    }

    struct AgentToolCardRenderStatePreferenceKey: PreferenceKey {
        static var defaultValue: [UUID: AgentToolCardRenderState] = [:]

        static func reduce(value: inout [UUID: AgentToolCardRenderState], nextValue: () -> [UUID: AgentToolCardRenderState]) {
            value.merge(nextValue(), uniquingKeysWith: { _, new in new })
        }
    }
#endif

extension ToolCardContainer where Content == ToolMarkdownExpandedContent {
    init(
        iconName: String,
        iconColor: Color,
        title: String,
        detailText: String? = nil,
        subtitle: String?,
        subtitleAccessory: AnyView? = nil,
        status: ToolCardStatus,
        item: AgentChatItem,
        headerTrailingView: AnyView? = nil,
        isExpandable: Bool? = nil,
        isExpanded: Binding<Bool>
    ) {
        self.init(
            iconName: iconName,
            iconColor: iconColor,
            title: title,
            detailText: detailText,
            subtitle: subtitle,
            subtitleAccessory: subtitleAccessory,
            status: status,
            timestamp: item.timestamp,
            headerTrailingView: headerTrailingView,
            isExpandable: isExpandable ?? toolResultHasInspectableContent(item),
            isExpanded: isExpanded
        ) {
            ToolMarkdownExpandedContent(item: item)
        }
    }
}

/// Shared container providing consistent UI chrome for all tool cards
/// Supports collapsed (1-line summary) and expanded states via isExpanded binding
struct ToolCardContainer<Content: View>: View {
    let iconName: String
    let iconColor: Color
    let title: String
    let headerStatusText: String?
    let detailText: String?
    let subtitle: String?
    let subtitleAccessory: AnyView?
    let status: ToolCardStatus
    let timestamp: Date?
    let showsTimestamp: Bool
    let headerTrailingView: AnyView?
    let isExpandable: Bool
    let managesOwnExpansion: Bool
    let debugItemID: UUID?
    let debugToolName: String?
    let debugBashPhase: AgentToolCardRenderedBashPhase?
    let debugRenderMode: AgentToolCardRenderMode?
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    #if DEBUG
        @Environment(\.collectsAgentToolCardRenderStates) private var collectsRenderStates
    #endif

    init(
        iconName: String,
        iconColor: Color = .orange,
        title: String,
        headerStatusText: String? = nil,
        detailText: String? = nil,
        subtitle: String? = nil,
        subtitleAccessory: AnyView? = nil,
        status: ToolCardStatus = .neutral,
        timestamp: Date? = nil,
        showsTimestamp: Bool = true,
        headerTrailingView: AnyView? = nil,
        isExpandable: Bool = true,
        managesOwnExpansion: Bool = false,
        debugItemID: UUID? = nil,
        debugToolName: String? = nil,
        debugBashPhase: AgentToolCardRenderedBashPhase? = nil,
        debugRenderMode: AgentToolCardRenderMode? = nil,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.iconName = iconName
        self.iconColor = iconColor
        self.title = title
        self.headerStatusText = headerStatusText
        self.detailText = detailText
        self.subtitle = subtitle
        self.subtitleAccessory = subtitleAccessory
        self.status = status
        self.timestamp = timestamp
        self.showsTimestamp = showsTimestamp
        self.headerTrailingView = headerTrailingView
        self.isExpandable = isExpandable
        self.managesOwnExpansion = managesOwnExpansion
        self.debugItemID = debugItemID
        self.debugToolName = debugToolName
        self.debugBashPhase = debugBashPhase
        self.debugRenderMode = debugRenderMode
        _isExpanded = isExpanded
        self.content = content
    }

    var body: some View {
        #if DEBUG
            if collectsRenderStates {
                cardLayout.preference(key: AgentToolCardRenderStatePreferenceKey.self, value: debugRenderStatePreference)
            } else {
                cardLayout
            }
        #else
            cardLayout
        #endif
    }

    private var cardLayout: some View {
        cardBody.modifier(ToolCardChrome(status: status))
    }

    @ViewBuilder
    private var cardBody: some View {
        if isExpandable {
            // Keep the same button (including keyboard focus) when disclosure changes.
            VStack(alignment: .leading, spacing: 8) {
                if headerTrailingView == nil, subtitleAccessory == nil {
                    Button(action: toggleExpansion) {
                        headerRow
                    }
                    .buttonStyle(.plain)
                } else {
                    expandableHeaderRowWithTrailingControl
                }
                if isExpanded { ToolCardExpandedBody(makeContent: content) }
            }
        } else {
            headerRow
        }
    }

    private func toggleExpansion() {
        withAnimation(.easeInOut(duration: 0.15)) {
            isExpanded.toggle()
        }
    }

    private var expandableHeaderRowWithTrailingControl: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let subtitleAccessory {
                    HStack(spacing: 4) {
                        Button(action: toggleExpansion) {
                            headerLeadingContent
                        }
                        .buttonStyle(.plain)

                        subtitleAccessory

                        Button(action: toggleExpansion) {
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Button(action: toggleExpansion) {
                        headerLeadingContent
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }

                toolCardHeaderTrailing(headerTrailingView, showsTimestamp: showsTimestamp, timestamp: timestamp)
            }

            if let detailText {
                Button(action: toggleExpansion) {
                    headerDetailText(detailText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
    }

    var singleLineHeader: ToolCardSingleLineHeader? {
        guard subtitleAccessory == nil, headerTrailingView == nil, detailText == nil, headerStatusText?.isEmpty != false,
              status != .running, !managesOwnExpansion else { return nil }
        return ToolCardSingleLineHeader(
            iconName: iconName, iconColor: iconColor, title: title, subtitle: subtitle,
            status: status, timestamp: showsTimestamp ? timestamp : nil,
            disclosureState: isExpandable ? (isExpanded ? .expanded : .collapsed) : .none
        )
    }

    @ViewBuilder
    private var headerRow: some View {
        if let singleLineHeader {
            singleLineHeader.equatable()
        } else {
            detailedHeader
        }
    }

    private var detailedHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isExpandable {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.7))
                        .frame(width: 10)
                }
                if let subtitleAccessory {
                    HStack(spacing: 4) {
                        headerLeadingContent
                        subtitleAccessory
                        Spacer()
                    }
                } else {
                    headerLeadingContent
                    Spacer()
                }

                toolCardHeaderTrailing(headerTrailingView, showsTimestamp: showsTimestamp, timestamp: timestamp)
            }

            if let detailText {
                headerDetailText(detailText)
            }
        }
    }

    private var headerLeadingContent: some View {
        toolCardHeaderLeading(iconName: iconName, iconColor: iconColor, title: title, subtitle: subtitle) {
            if let headerStatusText, !headerStatusText.isEmpty {
                StatusBadge(text: headerStatusText, status: status)
            } else {
                StatusDot(status: status, size: 6)
            }
        }
    }

    private func headerDetailText(_ detailText: String) -> some View {
        Text(detailText)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, 17)
    }

    private var debugRenderStatePreference: [UUID: AgentToolCardRenderState] {
        guard let debugItemID,
              let debugToolName,
              !debugToolName.isEmpty
        else {
            return [:]
        }
        return [
            debugItemID: AgentToolCardRenderState(
                itemID: debugItemID,
                toolName: debugToolName,
                isExpanded: isExpanded && isExpandable,
                bashPhase: debugBashPhase,
                renderMode: debugRenderMode
            )
        ]
    }
}

private struct ToolCardChrome: ViewModifier {
    let status: ToolCardStatus
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        HStack {
            content
                .padding(10)
                .background(status.cardBackgroundColor(colorScheme: colorScheme))
                .cornerRadius(12)
                .contentShape(Rectangle())
            Spacer(minLength: 40)
        }
    }
}

/// A retained result has no payload to disclose. Keep it free of the item,
/// binding, button and expanded content, with the same chrome as a full result.
struct ToolCardSummaryRow: View, Equatable {
    let header: ToolCardSingleLineHeader

    var body: some View {
        header.modifier(ToolCardChrome(status: header.status))
    }
}

/// Keep the payload-sized Content value out of the collapsed row's view
/// type. Only a disclosed row constructs the Markdown or tool-specific view.
private struct ToolCardExpandedBody<Content: View>: View {
    let makeContent: () -> Content

    var body: some View {
        makeContent()
    }
}

/// The common transcript header has no disclosure state, action closures or
/// payload. A lazy stack can compare it independently of the expandable body.
/// Timestamp preferences and day changes still propagate through the environment.
struct ToolCardSingleLineHeader: View, Equatable {
    enum DisclosureState: Equatable {
        case none
        case collapsed
        case expanded
    }

    let iconName: String
    let iconColor: Color
    let title: String
    let subtitle: String?
    let status: ToolCardStatus
    let timestamp: Date?
    var disclosureState: DisclosureState = .none

    var body: some View {
        #if DEBUG
            let _ = ToolCardHeaderProbe.sink?(timestamp)
        #endif
        HStack(spacing: 6) {
            if disclosureState != .none {
                Image(systemName: disclosureState == .expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary.opacity(0.7))
                    .frame(width: 10)
            }
            toolCardHeaderLabels(iconName: iconName, iconColor: iconColor, title: title, subtitle: subtitle) {
                StatusDot(status: status, size: 6)
            }
            Spacer()
            if let timestamp { toolCardTimestamp(timestamp) }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Static Tool Card Container (Non-Expandable)

/// Container for tool cards that don't need expansion (e.g., tool calls in progress)
struct StaticToolCardContainer<Content: View>: View {
    enum HeaderInteraction {
        case none
        case tap(() -> Void)
        case subtitleAccessory(AnyView)
    }

    let iconName: String
    let iconColor: Color
    let title: String
    let subtitle: String?
    let status: ToolCardStatus
    let timestamp: Date?
    let showsTimestamp: Bool
    let headerTrailingView: AnyView?
    private let headerInteraction: HeaderInteraction
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme

    init(
        iconName: String,
        iconColor: Color = .orange,
        title: String,
        subtitle: String? = nil,
        status: ToolCardStatus = .neutral,
        timestamp: Date? = nil,
        showsTimestamp: Bool = true,
        headerTrailingView: AnyView? = nil,
        headerInteraction: HeaderInteraction = .none,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.iconName = iconName
        self.iconColor = iconColor
        self.title = title
        self.subtitle = subtitle
        self.status = status
        self.timestamp = timestamp
        self.showsTimestamp = showsTimestamp
        self.headerTrailingView = headerTrailingView
        self.headerInteraction = headerInteraction
        self.content = content
    }

    var body: some View {
        switch headerInteraction {
        case let .tap(onTap) where headerTrailingView == nil:
            Button(action: onTap) {
                cardBody
            }
            .buttonStyle(.plain)
        case let .tap(onTap):
            cardBodyWithLeadingTap(onTap)
        case .none, .subtitleAccessory:
            cardBody
        }
    }

    private var cardBody: some View {
        HStack {
            cardContent {
                standardHeaderRow
            }

            Spacer(minLength: 40)
        }
    }

    private func cardBodyWithLeadingTap(_ onTap: @escaping () -> Void) -> some View {
        HStack {
            cardContent {
                standardHeaderRow(tappableLeadingAction: onTap)
            }

            Spacer(minLength: 40)
        }
    }

    private func cardContent(@ViewBuilder header: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header()
            content()
        }
        .padding(10)
        .background(status.cardBackgroundColor(colorScheme: colorScheme))
        .cornerRadius(12)
        .contentShape(Rectangle())
    }

    private var standardHeaderRow: some View {
        standardHeaderRow(tappableLeadingAction: nil)
    }

    private func standardHeaderRow(tappableLeadingAction: (() -> Void)?) -> some View {
        HStack(spacing: 6) {
            if let tappableLeadingAction {
                HStack(spacing: 6) {
                    headerLeadingContent
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: tappableLeadingAction)
            } else if case let .subtitleAccessory(subtitleAccessory) = headerInteraction {
                HStack(spacing: 4) {
                    headerLeadingContent
                    subtitleAccessory
                    Spacer()
                }
            } else {
                headerLeadingContent
                Spacer()
            }

            toolCardHeaderTrailing(headerTrailingView, showsTimestamp: showsTimestamp, timestamp: timestamp)
        }
    }

    private var headerLeadingContent: some View {
        toolCardHeaderLeading(iconName: iconName, iconColor: iconColor, title: title, subtitle: subtitle) {
            StatusDot(status: status, size: 6)
        }
    }
}

@MainActor
@ViewBuilder
private func toolCardHeaderTrailing(_ custom: AnyView?, showsTimestamp: Bool, timestamp: Date?) -> some View {
    if let custom {
        custom
    } else if showsTimestamp, let timestamp {
        toolCardTimestamp(timestamp)
    }
}

@MainActor
private func toolCardTimestamp(_ timestamp: Date) -> some View {
    MessageTimestampText(date: timestamp)
        .font(.system(size: 10))
        .foregroundColor(.secondary.opacity(0.7))
}

@MainActor
private func toolCardHeaderLeading(
    iconName: String,
    iconColor: Color,
    title: String,
    subtitle: String?,
    @ViewBuilder status: () -> some View
) -> some View {
    HStack(spacing: 6) {
        toolCardHeaderLabels(iconName: iconName, iconColor: iconColor, title: title, subtitle: subtitle, status: status)
    }
}

@MainActor
@ViewBuilder
private func toolCardHeaderLabels(
    iconName: String,
    iconColor: Color,
    title: String,
    subtitle: String?,
    @ViewBuilder status: () -> some View
) -> some View {
    Image(systemName: iconName)
        .font(.system(size: 11))
        .foregroundColor(iconColor)
    Text(title)
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(.primary)
        .lineLimit(1)
    status()
    if let subtitle {
        Text(subtitle)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

private extension ToolCardStatus {
    @MainActor
    func cardBackgroundColor(colorScheme: ColorScheme) -> Color {
        switch self {
        case .running:
            BubbleColors.toolCallBackground(colorScheme: colorScheme)
        case .failure:
            BubbleColors.errorBackground(colorScheme: colorScheme)
        default:
            BubbleColors.toolResultBackground(colorScheme: colorScheme)
        }
    }
}

// MARK: - Tool Card Cancel Button

/// Plain cancel button for the far-right header slot of running RepoPrompt MCP tool cards.
struct ToolCardCancelButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Cancel")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }
}

// MARK: - Tool Icon Helpers

/// Get appropriate SF Symbol icon for a tool
func toolIcon(for toolName: String?) -> String {
    RepoPromptAgentRuntime.toolIcon(for: toolName)
}

/// Get human-readable display name for a tool
func toolDisplayName(for toolName: String?) -> String {
    RepoPromptAgentRuntime.toolDisplayName(for: toolName)
}

// MARK: - Path Helpers

/// Shorten a file path for display (show last 2 components)
func shortenPath(_ path: String) -> String {
    let components = path.split(separator: "/")
    if components.count <= 2 {
        return path
    }
    return "…/" + components.suffix(2).joined(separator: "/")
}

/// Extract just the filename from a path
func fileName(from path: String) -> String {
    (path as NSString).lastPathComponent
}

// MARK: - Preview

#if DEBUG
    struct ToolCardContainer_Previews: PreviewProvider {
        static var previews: some View {
            VStack(spacing: 12) {
                PreviewExpandableCard()

                StaticToolCardContainer(
                    iconName: "folder",
                    iconColor: .orange,
                    title: "File Tree",
                    subtitle: "5 roots",
                    status: .success,
                    timestamp: Date()
                ) {
                    EmptyView()
                }

                StaticToolCardContainer(
                    iconName: "magnifyingglass.circle",
                    iconColor: .orange,
                    title: "Search",
                    subtitle: "\"TODO\"",
                    status: .warning,
                    timestamp: Date()
                ) {
                    StatusBadge(text: "Partial", status: .warning)
                }
            }
            .padding()
            .frame(width: 400)
        }
    }

    private struct PreviewExpandableCard: View {
        @State private var isExpanded = false

        var body: some View {
            ToolCardContainer(
                iconName: "doc.text",
                title: "Read File",
                subtitle: "main.swift \u{2022} Lines 1-50 of 200",
                status: .success,
                timestamp: Date(),
                isExpanded: $isExpanded
            ) {
                Text("File content would go here...")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
    }
#endif
