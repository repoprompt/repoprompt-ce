import RepoPromptDesignSystem
import SwiftUI

private enum UpdateAvailableToolbarSnapshot: Equatable {
    case hidden
    case available(notice: AvailableUpdateNotice, canPerformAction: Bool, manualDownload: Bool)
}

/// Compact toolbar affordance for a known available app update.
@MainActor
struct UpdateAvailableToolbarPill: View {
    let sparkleManager: SparkleUpdaterManager

    private var snapshot: UpdateAvailableToolbarSnapshot {
        guard let availableUpdate = sparkleManager.availableUpdate else { return .hidden }
        let manualDownload = sparkleManager.updateInstallationBlockedMessage != nil
        let canPerformAction = manualDownload
            ? SparkleUpdaterManager.updateChannel(forAppcastItemURL: availableUpdate.downloadURL) == availableUpdate.channel
            : sparkleManager.canCheckForUpdates
        return .available(
            notice: availableUpdate,
            canPerformAction: canPerformAction,
            manualDownload: manualDownload
        )
    }

    var body: some View {
        switch snapshot {
        case .hidden:
            EmptyView()
        case let .available(notice, canPerformAction, manualDownload):
            Button {
                sparkleManager.performAvailableUpdateAction()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.circle.fill")
                        .imageScale(.small)
                    Text(notice.toolbarLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minWidth: 76)
                .foregroundStyle(.white)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.accentColor)
                )
            }
            .buttonStyle(.plain)
            .padding(.trailing, 8)
            .disabled(!canPerformAction)
            .hoverTooltip(
                canPerformAction
                    ? manualDownload ? "Open the trusted-channel update download in your browser" : notice.availableTooltip
                    : notice.notReadyTooltip,
                .bottom
            )
            .accessibilityLabel(notice.accessibilityLabel)
            .accessibilityHint(
                canPerformAction
                    ? manualDownload ? "Opens the trusted-channel update download in your browser." : notice.accessibilityHint
                    : "The update action is not available yet."
            )
        }
    }
}
