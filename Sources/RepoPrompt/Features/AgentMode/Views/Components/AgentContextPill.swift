import Foundation
import KeyboardShortcuts
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

// MARK: - Context Pill

/// Always-visible pill showing context usage wheel + file/token info.
struct AgentContextPill: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let promptManager: PromptViewModel
    let openContextDrawerFiles: () -> Void
    let selectionCoordinator: WorkspaceSelectionCoordinator
    let runtimeVM: AgentRuntimeSidebarViewModel
    let currentTabID: UUID?
    let activeAgentSessionID: UUID?
    let codexWindow: AgentCodexWindowProps?
    let setCodexWindow: (CodexContextWindowPreferences.Selection?, AgentCodexWindowProps) -> Void
    let worktreeBindingsProvider: @MainActor (UUID, UUID?) -> [AgentSessionWorktreeBinding]

    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    private let settings = GlobalSettingsStore.shared

    private var estimatedUsedTokens: Int? {
        runtimeVM.snapshot.displayUsedTokens
    }

    private var contextWindowTokens: Int? {
        runtimeVM.snapshot.effectiveContextWindowTokens
    }

    private var selectionSummary: AgentContextSelectionSummary {
        if let summary = runtimeVM.snapshot.selectionSummary {
            return summary
        }
        if let count = runtimeVM.snapshot.selectionFileCount {
            return .filesOnly(count)
        }
        return AgentContextExportResolver.selectionSummary(for: currentExportSourceSelection)
    }

    private var selectionDisplayText: AgentContextSelectionDisplayText {
        AgentContextFileCodemapCountSummary.selectionDisplayText(from: selectionSummary)
    }

    private var currentExportSourceSelection: StoredSelection {
        let requestedTabID = currentTabID ?? promptManager.activeComposeTabID
        let selectionSnapshot = requestedTabID.flatMap {
            selectionCoordinator.selectionSnapshot(for: $0, flushPendingUIIfActive: false)
        }
        return AgentContextExportSourceBuilder.makeSource(
            AgentContextExportSourceBuildRequest(
                requestedTabID: requestedTabID,
                activeComposeTabID: promptManager.activeComposeTabID,
                activePromptText: promptManager.promptText,
                selectionSnapshot: selectionSnapshot,
                composeTabs: promptManager.currentComposeTabs,
                explicitActiveAgentSessionID: activeAgentSessionID,
                worktreeBindingsProvider: worktreeBindingsProvider
            )
        ).selection
    }

    private var selectionTokens: Int? {
        runtimeVM.snapshot.selectionTokens
    }

    private var claudePressureNotice: String? {
        let threshold = settings.claudeWakeCompactionThresholdPercent()
        guard threshold > 0, let state = runtimeVM.snapshot.claudeWakePressure else { return nil }
        if state.episodeSpent {
            return "Claude: no further automatic compaction until context has measured headroom."
        }
        if state.pressure?.isHigh(thresholdPercent: threshold) == true {
            return "Claude context is under pressure. RepoPrompt may compact before the next Auto-wake."
        }
        return nil
    }

    private func contextUsageTooltip(detailedFileSummaryText: String) -> String {
        var lines: [String] = []

        if runtimeVM.snapshot.awaitingPostCompactionUsage {
            lines.append(runtimeVM.snapshot.displayUsageLabel)
        } else if let usedTokens = estimatedUsedTokens,
                  let contextWindowTokens,
                  contextWindowTokens > 0
        {
            let usedPercent = min(max((Double(usedTokens) / Double(contextWindowTokens)) * 100, 0), 100)
            lines.append("Context used: \(Int(usedPercent.rounded()))%")
            lines.append("\(AgentContextIndicator.formatTokens(usedTokens)) / \(AgentContextIndicator.formatTokens(contextWindowTokens)) tokens")
        } else if let usedTokens = estimatedUsedTokens {
            lines.append("Used tokens: \(AgentContextIndicator.formatTokens(usedTokens))")
            lines.append(AgentContextIndicator.unknownWindowText)
        } else {
            lines.append("Context usage unavailable")
        }

        if !runtimeVM.snapshot.awaitingPostCompactionUsage {
            lines.append("Source: \(runtimeVM.snapshot.displayUsageLabel)")
        }
        if let claudePressureNotice { lines.append(claudePressureNotice) }
        lines.append("Selected context: \(detailedFileSummaryText)")
        if let selectionTokens {
            lines.append("Selection: \(AgentContextIndicator.formatTokens(selectionTokens)) tokens")
        }

        return lines.joined(separator: "\n")
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.statusPills.context")
        #endif
        HStack(spacing: 0) {
            contextButton
            if let codexWindow {
                Rectangle()
                    .fill(Color.secondary.opacity(0.2))
                    .frame(width: 1, height: AgentPillMetrics.height() * 0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                CodexWindowMenu(
                    target: codexWindow,
                    reported: runtimeVM.snapshot.contextWindowTokens,
                    fontPreset: fontPreset,
                    select: setCodexWindow
                )
            }
        }
        .agentPillSurface(cornerRadius: AgentPillMetrics.cornerRadius(), strokeColor: Color.secondary.opacity(0.15), lineWidth: 0.5)
    }

    private var contextButton: some View {
        let displayText = selectionDisplayText
        let compactFileSummaryText = displayText.compact
        let detailedFileSummaryText = displayText.detailed

        return Button {
            openContextDrawerFiles()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)

                Text(compactFileSummaryText)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if claudePressureNotice != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .imageScale(.small)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                AgentContextIndicator(
                    contextWindowTokens: contextWindowTokens,
                    usedTokens: estimatedUsedTokens,
                    sourceLabel: runtimeVM.snapshot.displayUsageLabel,
                    awaitingPostCompactionUsage: runtimeVM.snapshot.awaitingPostCompactionUsage,
                    style: .compact,
                    showTooltip: false
                )
            }
            .padding(.horizontal, AgentPillMetrics.horizontalPadding())
            .frame(height: AgentPillMetrics.height())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(ContextUsageTooltip(summary: contextUsageTooltip(detailedFileSummaryText: detailedFileSummaryText)))
        .accessibilityLabel("Agent context: \(detailedFileSummaryText)")
        .accessibilityHint(claudePressureNotice ?? "Review and edit selected context")
    }
}

struct CodexWindowMenuPresentation: Equatable {
    typealias Selection = CodexContextWindowPreferences.Selection

    let title: String
    let globalDefaultMenuTitle: String
    let statusText: String
    let hintText: String
    let tooltipText: String
    let isPinned: Bool

    init(selection: Selection?, global: Selection, reported: Int?, isBusy: Bool) {
        let effective = selection ?? global
        let positiveReported = reported.flatMap { $0 > 0 ? $0 : nil }
        isPinned = selection != nil
        title = Self.windowTitle(selection: selection, effective: effective, positiveReported: positiveReported)
        globalDefaultMenuTitle = "Global Default (\(global.compactLabel))"
        statusText = positiveReported.map { "Reported: \($0.formatted()) tokens" } ?? "No window reported yet"
        hintText = isBusy
            ? "Wait for the current turn to finish."
            : "Changes apply on next turn."
        tooltipText = "Configured: \(effective.label)\n\(statusText)\n\(hintText)"
    }

    static func windowTitle(
        selection: Selection?,
        effective: Selection,
        positiveReported: Int?
    ) -> String {
        let base = selection == nil ? "Default" : effective.compactLabel
        if effective == .codexDefault, let positiveReported {
            return "\(base) (\(formatCompactTokens(positiveReported)))"
        }
        return selection == nil && effective.tokens != nil ? "Default (\(effective.compactLabel))" : base
    }

    static func formatCompactTokens(_ tokens: Int) -> String {
        guard tokens > 0 else { return "0" }
        let thousands = Int((Double(tokens) / 1000).rounded())
        if thousands >= 1000 {
            let tenthsOfMillion = Int((Double(tokens) / 100_000).rounded())
            let whole = tenthsOfMillion / 10
            let fraction = tenthsOfMillion % 10
            return fraction == 0 ? "\(whole)M" : "\(whole).\(fraction)M"
        }
        if tokens >= 1000 {
            return "\(thousands)K"
        }
        return "\(tokens)"
    }
}

private struct CodexWindowMenu: View {
    typealias Selection = CodexContextWindowPreferences.Selection

    let target: AgentCodexWindowProps
    let reported: Int?
    let fontPreset: FontScalePreset
    let select: (Selection?, AgentCodexWindowProps) -> Void
    @AppStorage(CodexContextWindowPreferences.key) private var globalRaw: String?

    var body: some View {
        let global = CodexContextWindowPreferences.selection(raw: globalRaw)
        let presentation = CodexWindowMenuPresentation(
            selection: target.selection,
            global: global,
            reported: reported,
            isBusy: target.isBusy
        )

        Menu {
            Text(presentation.statusText)
            Divider()
            Picker("Context window", selection: Binding(
                get: { target.selection },
                set: { select($0, target) }
            )) {
                Text(presentation.globalDefaultMenuTitle).tag(Selection?.none)
                Divider()
                Section("This Chat") {
                    ForEach(Selection.allCases, id: \.self) { selection in
                        Text(selection.compactLabel).tag(Optional(selection))
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Text(presentation.hintText)
                .disabled(true)
        } label: {
            HStack(spacing: 4) {
                Text(presentation.title)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.down")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
            }
            .foregroundStyle(presentation.isPinned ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .opacity(target.isBusy ? 0.5 : 1)
            .padding(.horizontal, AgentPillMetrics.horizontalPadding())
            .frame(height: AgentPillMetrics.height())
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(target.isBusy)
        .accessibilityLabel("Codex context window")
        .accessibilityValue("\(presentation.title). \(presentation.statusText)")
        .accessibilityHint(presentation.hintText)
        .hoverTooltip(presentation.tooltipText, .top)
    }
}

/// A keyboard remap should update the hint without rebuilding the selection summary.
private struct ContextUsageTooltip: ViewModifier {
    let summary: String
    private let display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    func body(content: Content) -> some View {
        let label = display.labels[.toggleContextComposer] ?? ""
        let action = label.isEmpty ? "Click to review and edit" : "Click to review and edit · \(label)"
        content.hoverTooltip("\(summary)\n\(action)", .top)
    }
}
