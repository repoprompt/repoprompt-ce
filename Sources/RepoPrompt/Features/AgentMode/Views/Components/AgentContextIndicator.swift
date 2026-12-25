import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

struct AgentContextIndicator: View {
    enum Style {
        case compact
        case labeled
    }

    let contextWindowTokens: Int?
    let usedTokens: Int?
    let sourceLabel: String?
    let awaitingPostCompactionUsage: Bool
    let style: Style
    let showTooltip: Bool
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    init(contextUsage: AgentContextUsage?, style: Style = .compact, showTooltip: Bool = true) {
        contextWindowTokens = contextUsage?.modelContextWindow
        let last = contextUsage?.lastTotalTokens ?? 0
        let total = contextUsage?.totalTotalTokens ?? 0
        let used = last > 0 ? last : total
        usedTokens = used > 0 ? used : nil
        sourceLabel = nil
        awaitingPostCompactionUsage = contextUsage?.awaitingPostCompactionUsage == true
        self.style = style
        self.showTooltip = showTooltip
    }

    init(
        contextWindowTokens: Int?,
        usedTokens: Int?,
        sourceLabel: String? = nil,
        awaitingPostCompactionUsage: Bool = false,
        style: Style = .compact,
        showTooltip: Bool = true
    ) {
        self.contextWindowTokens = contextWindowTokens
        self.usedTokens = usedTokens
        self.sourceLabel = sourceLabel
        self.awaitingPostCompactionUsage = awaitingPostCompactionUsage
        self.style = style
        self.showTooltip = showTooltip
    }

    private var contextUsedPercent: Double? {
        guard let contextWindowTokens, contextWindowTokens > 0, let usedTokens else {
            return nil
        }
        return min(max((Double(usedTokens) / Double(contextWindowTokens)) * 100, 0), 100)
    }

    private var warningColor: Color {
        guard let used = contextUsedPercent else { return .secondary }
        if used > 90 { return .red }
        if used > 75 { return .orange }
        return .secondary
    }

    static let unknownWindowText = "Context window unknown until the provider reports it"

    private var tooltipText: String {
        if awaitingPostCompactionUsage { return "Awaiting post-compaction usage" }
        guard let used = contextUsedPercent else {
            if let usedTokens {
                return "Used tokens: \(Self.formatTokens(usedTokens))\n\(Self.unknownWindowText)"
            }
            return "Context usage unavailable"
        }

        var text = "Context used: \(Int(used.rounded()))%"
        if let usedTokens, let contextWindowTokens {
            text += "\n\(Self.formatTokens(usedTokens)) / \(Self.formatTokens(contextWindowTokens)) tokens"
        }
        return text
    }

    static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1000 {
            return String(format: "%.1fK", Double(count) / 1000)
        }
        return "\(count)"
    }

    var body: some View {
        if usedTokens != nil || contextWindowTokens != nil || awaitingPostCompactionUsage {
            switch style {
            case .compact:
                let content = HStack(spacing: 4) {
                    contextRing(size: 18, lineWidth: 2.5)
                    if awaitingPostCompactionUsage {
                        Text("Pending")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                if showTooltip {
                    content.hoverTooltip(tooltipText, .top)
                } else {
                    content
                }
            case .labeled:
                HStack(spacing: 8) {
                    contextRing(size: 24, lineWidth: 3)
                    VStack(alignment: .leading, spacing: 2) {
                        if let usedTokens, let contextWindowTokens {
                            Text("\(Self.formatTokens(usedTokens)) / \(Self.formatTokens(contextWindowTokens))")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                        } else if let usedTokens {
                            Text("\(Self.formatTokens(usedTokens)) used")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                        } else if let contextWindowTokens {
                            Text("\(Self.formatTokens(contextWindowTokens)) window")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                        }

                        Text(sourceLabel ?? "Context usage")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func contextRing(size: CGFloat, lineWidth: CGFloat) -> some View {
        let used = contextUsedPercent ?? 0
        let progress = min(max(used / 100, 0), 1)
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.2), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(
                    warningColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
            Text(contextUsedPercent == nil ? "?" : "\(Int(used.rounded()))")
                .font(fontPreset.swiftUIFont(sizeAtNormal: size * 0.36, weight: .medium))
                .foregroundStyle(warningColor)
        }
        .frame(width: size, height: size)
    }
}
