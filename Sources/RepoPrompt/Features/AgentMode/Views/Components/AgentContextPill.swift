import Combine
import Foundation
import KeyboardShortcuts
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

// MARK: - Context Pill

/// Always-visible pill showing context usage wheel + file/token info.
struct AgentContextPill: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @ObservedObject var promptManager: PromptViewModel
    let openContextDrawerFiles: () -> Void
    let selectionCoordinator: WorkspaceSelectionCoordinator
    @ObservedObject var runtimeVM: AgentRuntimeSidebarViewModel
    let currentTabID: UUID?
    let activeAgentSessionID: UUID?
    let worktreeBindingsProvider: @MainActor (UUID, UUID?) -> [AgentSessionWorktreeBinding]

    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    private let settings = GlobalSettingsStore.shared
    @State private var contextComposerShortcutLabel =
        GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.labels[.toggleContextComposer]
            ?? KeyboardShortcuts.getShortcut(for: .toggleContextComposer)?.description
            ?? ""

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

    private var contextComposerActionText: String {
        guard !contextComposerShortcutLabel.isEmpty else { return "Click to review and edit" }
        return "Click to review and edit · \(contextComposerShortcutLabel)"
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
        lines.append(contextComposerActionText)

        return lines.joined(separator: "\n")
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.statusPills.context")
        #endif
        let cornerRadius = AgentPillMetrics.cornerRadius()
        let displayText = selectionDisplayText
        let compactFileSummaryText = displayText.compact
        let detailedFileSummaryText = displayText.detailed

        Button {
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
                    style: .compact
                )
            }
            .padding(.horizontal, AgentPillMetrics.horizontalPadding())
            .frame(height: AgentPillMetrics.height())
            .agentPillSurface(cornerRadius: cornerRadius, strokeColor: Color.secondary.opacity(0.15), lineWidth: 0.5)
        }
        .buttonStyle(.plain)
        .hoverTooltip(contextUsageTooltip(detailedFileSummaryText: detailedFileSummaryText), .top)
        .accessibilityLabel("Agent context: \(detailedFileSummaryText)")
        .accessibilityHint(claudePressureNotice ?? "Review and edit selected context")
        .onReceive(
            GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.$labels
                .map { $0[.toggleContextComposer] ?? "" }
                .removeDuplicates()
        ) { nextLabel in
            if contextComposerShortcutLabel != nextLabel {
                contextComposerShortcutLabel = nextLabel
            }
        }
    }
}
