import RepoPromptSettingsUI
import SwiftUI

struct LicenseUpdatesSettingsView: View {
    @ObservedObject var windowState: WindowState
    @ObservedObject private var sparkleManager: SparkleUpdaterManager

    var closeAction: (() -> Void)?

    init(windowState: WindowState, closeAction: (() -> Void)? = nil) {
        self.windowState = windowState
        _sparkleManager = ObservedObject(wrappedValue: SparkleUpdaterManager.shared)
        self.closeAction = closeAction
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SettingSection(
                    title: "Software Updates",
                    description: "Manage application updates"
                ) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 8) {
                            Image(
                                systemName: sparkleManager.updateAvailable
                                    ? "arrow.down.circle.fill"
                                    : sparkleManager.appcastCheckState == .succeeded
                                    ? "checkmark.circle.fill"
                                    : "arrow.triangle.2.circlepath.circle"
                            )
                            .foregroundColor(
                                sparkleManager.updateAvailable
                                    ? .blue
                                    : sparkleManager.appcastCheckState == .succeeded ? .green : .secondary
                            )

                            Text(sparkleManager.updateStatusText)
                                .foregroundColor(sparkleManager.updateAvailable ? .blue : .secondary)

                            Spacer()

                            Button(sparkleManager.appcastCheckState == .checking ? "Checking…" : "Check for Updates") {
                                sparkleManager.checkForUpdates()
                                if !sparkleManager.isDiscoveryOnly {
                                    closeAction?()
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(!sparkleManager.canInitiateUpdateCheck)
                        }

                        if let message = sparkleManager.updateWarningMessage {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        if let recoveryURL = sparkleManager.migrationRecoveryDownloadsURL {
                            Link("Stable releases / recovery downloads", destination: recoveryURL)
                                .font(.caption)
                            Text(SparkleUpdaterManager.recoveryDownloadsCaveat)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let availableUpdate = sparkleManager.availableUpdate {
                            if sparkleManager.canInstallAvailableUpdate {
                                Button(availableUpdate.installButtonTitle) {
                                    sparkleManager.installUpdate()
                                }
                                .buttonStyle(.borderedProminent)
                            } else if sparkleManager.manualUpdateDownloadURL != nil {
                                Button(availableUpdate.manualDownloadButtonTitle) {
                                    sparkleManager.performAvailableUpdateAction()
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Picker(
                                "Update Channel",
                                selection: Binding(
                                    get: { sparkleManager.updateChannel },
                                    set: { sparkleManager.setUpdateChannel($0) }
                                )
                            ) {
                                ForEach(UpdateChannel.allCases) { channel in
                                    Text(channel.displayName).tag(channel)
                                }
                            }
                            .pickerStyle(.segmented)

                            Text(sparkleManager.updateChannel.shortDescription)
                                .font(.caption)
                                .foregroundColor(.secondary)

                            if sparkleManager.updateChannel == .tip {
                                Text("Tip builds are signed and notarized builds from the latest passing main branch. Returning to Stable takes effect with the next stable release; reinstall Stable to switch immediately.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Toggle(
                            "Automatically check for updates",
                            isOn: Binding(
                                get: { SparkleUpdaterManager.shared.automaticallyChecksForUpdates },
                                set: { SparkleUpdaterManager.shared.automaticallyChecksForUpdates = $0 }
                            )
                        )
                    }
                }

                if sparkleManager.updateChannel == .tip, let history = sparkleManager.tipHistoryStore {
                    TipBuildHistoryView(store: history, manager: sparkleManager)
                }

                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
