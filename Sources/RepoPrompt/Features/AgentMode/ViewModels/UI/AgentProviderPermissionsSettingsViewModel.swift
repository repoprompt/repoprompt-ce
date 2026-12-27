//
//  AgentProviderPermissionsSettingsViewModel.swift
//  RepoPrompt
//
//  Focused view model for direct/top-level CLI provider permission controls.
//

import Combine
import Foundation
import Observation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts

@MainActor
@Observable
final class AgentProviderPermissionsSettingsViewModel {
    /// Bumps on provider-native mutations or external secure-store changes so SwiftUI
    /// re-reads preference helpers, summaries, and controls snapshots.
    private(set) var revision: Int = 0

    /// Summaries built off the main thread; secure-store reads can block on Keychain IPC.
    private var loadedSummaries: (key: SummariesKey, values: [AgentPermissionCapabilitySummary])?
    @ObservationIgnored private var latestSummariesRequest = 0

    /// Restart identity for the view's refresh task.
    struct SummariesKey: Equatable {
        let revision: Int
        let availability: AgentModelCatalog.AvailabilityContext
    }

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let bindingService: AgentModeProviderBindingService?
    @ObservationIgnored let securePermissions: AgentPermissionSecureStore?
    @ObservationIgnored let diagnostics: AgentPermissionStorageDiagnosticsViewModel

    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []

    /// Fired after each provider-native mutation. Production wiring calls
    /// `AgentModeViewModel.providerPreferenceDidChange(_:)` so active sessions refresh.
    @ObservationIgnored var onProviderPreferenceChanged: ((AgentProviderBindingID) -> Void)?
    /// Specialised hook for Claude effort-level changes. When provided, setting the
    /// effort level delegates end-to-end to this closure so active Claude sessions pick
    /// up the new effort via the existing AgentModeViewModel scheduling path.
    @ObservationIgnored var onClaudeEffortLevelChanged: ((ClaudeCodeEffortLevel) -> Void)?
    @ObservationIgnored var claudeEffortLevelProvider: (() -> ClaudeCodeEffortLevel?)?

    init(
        defaults: UserDefaults = .standard,
        bindingService: AgentModeProviderBindingService? = nil,
        securePermissions: AgentPermissionSecureStore? = nil,
        diagnostics: AgentPermissionStorageDiagnosticsViewModel? = nil,
        notificationCenter: NotificationCenter = .default,
        onProviderPreferenceChanged: ((AgentProviderBindingID) -> Void)? = nil,
        claudeEffortLevelProvider: (() -> ClaudeCodeEffortLevel?)? = nil,
        onClaudeEffortLevelChanged: ((ClaudeCodeEffortLevel) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.bindingService = bindingService
        let resolvedSecure: AgentPermissionSecureStore? = if let securePermissions {
            securePermissions
        } else if let fromBinding = bindingService?.preferences.securePermissions {
            fromBinding
        } else if defaults === UserDefaults.standard {
            AgentPermissionSecureStore.shared
        } else {
            nil
        }
        self.securePermissions = resolvedSecure
        self.diagnostics = diagnostics ?? AgentPermissionStorageDiagnosticsViewModel(
            securePermissions: resolvedSecure,
            notificationCenter: notificationCenter
        )
        self.notificationCenter = notificationCenter
        self.onProviderPreferenceChanged = onProviderPreferenceChanged
        self.onClaudeEffortLevelChanged = onClaudeEffortLevelChanged
        self.claudeEffortLevelProvider = claudeEffortLevelProvider
        subscribeToSecureStoreChanges()
    }

    var storageDiagnostics: [AgentPermissionStorageDiagnostic] {
        diagnostics.storageDiagnostics
    }

    var isSecurePermissionStorageDegraded: Bool {
        diagnostics.isSecurePermissionStorageDegraded
    }

    /// Provider-native controls snapshot for editable direct-agent settings rows.
    /// Returns `nil` when the VM was constructed without a binding service (preview /
    /// unit-test fallback contexts).
    func controlsBinding(for providerID: AgentProviderBindingID) -> AgentProviderControlsBinding? {
        guard let bindingService else { return nil }
        _ = revision // ensure SwiftUI redraws when this VM publishes changes
        return bindingService.topLevelSettingsControlsBinding(
            providerID: providerID,
            claudeEffortLevel: providerID == .claude ? claudeEffortLevelProvider?() : nil
        )
    }

    func summariesKey(availability: AgentModelCatalog.AvailabilityContext) -> SummariesKey {
        SummariesKey(revision: revision, availability: availability)
    }

    /// SwiftUI may evaluate the rows before the replacement task starts. Do not
    /// offer controls for a disconnected provider or show an obsolete permission warning.
    func cachedSummaries(availability: AgentModelCatalog.AvailabilityContext) -> [AgentPermissionCapabilitySummary]? {
        guard let loadedSummaries, loadedSummaries.key == summariesKey(availability: availability) else { return nil }
        return loadedSummaries.values
    }

    /// Always rebuilds: summaries also read `UserDefaults` values that other surfaces edit
    /// without bumping `revision`, so a matching key does not prove the cache is current.
    func refreshSummaries(availability: AgentModelCatalog.AvailabilityContext) async {
        guard !Task.isCancelled else { return }
        latestSummariesRequest &+= 1
        let request = latestSummariesRequest
        let key = summariesKey(availability: availability)

        // `UserDefaults` is documented as thread-safe but is not marked `Sendable`.
        nonisolated(unsafe) let defaults = defaults
        let summaries: [AgentPermissionCapabilitySummary] = if let securePermissions {
            await securePermissions.readOffMain { store in
                AgentPermissionCapabilitySummaryBuilder(
                    defaults: defaults,
                    securePermissions: store
                ).summaries(profile: .userConfigured, availability: availability)
            }
        } else {
            AgentPermissionCapabilitySummaryBuilder(
                defaults: defaults,
                securePermissions: nil
            ).summaries(profile: .userConfigured, availability: availability)
        }

        // `readOffMain` runs to completion even when the view's task is cancelled, so only
        // the newest request may publish, and never values read before a later mutation.
        guard !Task.isCancelled, request == latestSummariesRequest, revision == key.revision else { return }
        loadedSummaries = (key, summaries)
    }

    func setPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        if let bindingService {
            bindingService.setPermissionLevel(id)
        } else {
            AgentProviderPreferenceSnapshotStore.writePermissionLevel(id, defaults: defaults, securePermissions: securePermissions)
        }
        finalizeProviderMutation(for: id.providerID)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        if let bindingService {
            bindingService.applyCodexToolSettingMutation(mutation)
        } else {
            AgentProviderPreferenceSnapshotStore.writeCodexToolSettingMutation(mutation, defaults: defaults, securePermissions: securePermissions)
        }
        finalizeProviderMutation(for: .codex)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        if let bindingService {
            bindingService.applyClaudeToolSettingMutation(mutation)
        } else {
            AgentProviderPreferenceSnapshotStore.writeClaudeToolSettingMutation(mutation, defaults: defaults, securePermissions: securePermissions)
        }
        finalizeProviderMutation(for: .claude)
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        if let onClaudeEffortLevelChanged {
            onClaudeEffortLevelChanged(level)
            diagnostics.refresh()
            revision &+= 1
            return
        }
        if let bindingService {
            bindingService.setClaudeEffortLevel(level)
        } else {
            ClaudeAgentToolPreferences.setEffortLevel(level, defaults: defaults)
        }
        finalizeProviderMutation(for: .claude)
    }

    private func finalizeProviderMutation(for providerID: AgentProviderBindingID) {
        diagnostics.refresh()
        // Whether healthy or degraded, re-publish so views re-read the effective secure
        // values. When a secure write failed, helpers fail closed to safe/previous values.
        revision &+= 1
        onProviderPreferenceChanged?(providerID)
    }

    private func subscribeToSecureStoreChanges() {
        notificationCenter.publisher(for: .agentPermissionSecureStoreDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleSecureStoreDidChange()
            }
            .store(in: &cancellables)
    }

    private func handleSecureStoreDidChange() {
        diagnostics.refresh()
        revision &+= 1
    }
}
