import Foundation
import RepoPromptCodexProvider
import RepoPromptSettingsCore
import RepoPromptSettingsUI

/// Provider quota UI stores and display/consent runtime hooks consumed by `Features/Settings`.
@MainActor
protocol SettingsProviderQuotaRuntimeHost: AnyObject {
    var codexQuotaUI: ProviderQuotaUIStore { get }
    var claudeQuotaUI: ProviderQuotaUIStore { get }
    var antigravityQuotaUI: ProviderQuotaUIStore { get }

    func invalidateClaudeQuota() async
    func applyAcquisitionConsent()
    func applyCodexUsageEnabled(_ enabled: Bool)
    func applyUsageDisplayEnabled(_ enabled: Bool)
    func applyAntigravityUsageEnabled(_ enabled: Bool)
}

/// Claude usage connection and setup lifecycle consumed by `Features/Settings`.
@MainActor
protocol SettingsProviderClaudeUsageRuntimeHost: AnyObject {
    var currentClaudeUsageProfileID: String { get }

    func connectClaudeUsage(startReading: Bool)
    func disconnectClaudeUsage()
    func prepareClaudeUsageSetup() async throws -> URL
    func completeClaudeUsageSetup() async throws
}

@MainActor
protocol SettingsRemoteGatewayHost: AnyObject {
    var remoteGatewayController: RemoteGatewayController { get }
    func configureRemoteGateway()
}

@MainActor
protocol SettingsManagedAuthHost: AnyObject {
    func stopCodexSessionsAndSignOut() async -> CodexManagedAuthLogoutResult
}

/// App composition installs one host. Each Settings surface can access only its role.
@MainActor
enum SettingsProviderRuntimeAccess {
    private static var host: (any SettingsProviderQuotaRuntimeHost & SettingsProviderClaudeUsageRuntimeHost & SettingsRemoteGatewayHost & SettingsManagedAuthHost)?

    static func install(_ host: some SettingsProviderQuotaRuntimeHost & SettingsProviderClaudeUsageRuntimeHost & SettingsRemoteGatewayHost & SettingsManagedAuthHost) {
        self.host = host
    }

    static var quota: (any SettingsProviderQuotaRuntimeHost)? {
        host
    }

    static var claudeUsage: (any SettingsProviderClaudeUsageRuntimeHost)? {
        host
    }

    static var gateway: (any SettingsRemoteGatewayHost)? {
        host
    }

    static var managedAuth: (any SettingsManagedAuthHost)? {
        host
    }
}

/// Settings writes to the master switch must reach the one runtime shared by every window.
/// Swappable so MCP/settings tests can assert transitions without a runtime.
@MainActor
enum UsageLimitsDisplayRuntimeBridge {
    static var applyEnabled: (Bool) -> Void = { enabled in
        SettingsProviderRuntimeAccess.quota?.applyUsageDisplayEnabled(enabled)
    }
}

@MainActor
enum CodexUsageQuotaRuntimeBridge {
    static var applyEnabled: (Bool) -> Void = { enabled in
        SettingsProviderRuntimeAccess.quota?.applyCodexUsageEnabled(enabled)
    }
}

@MainActor
enum ClaudeUsageQuotaRuntimeBridge {
    /// The diagnostics toggle was already persisted; recording is the combined policy
    /// (diagnostics OR connected usage display), so turning diagnostics off never stops the
    /// display's own telemetry.
    static var applyEnabled: (Bool) -> Void = { _ in
        SettingsProviderRuntimeAccess.quota?.applyAcquisitionConsent()
    }
}
