import Foundation
import RepoPromptCodexProvider
import RepoPromptSettingsCore

/// Narrow app-runtime surface consumed by `Features/Settings` without depending on `App/WindowStateManager`.
@MainActor
protocol SettingsProviderRuntimeHost: AnyObject {
    var codexQuotaUI: ProviderQuotaUIStore { get }
    var claudeQuotaUI: ProviderQuotaUIStore { get }
    var antigravityQuotaUI: ProviderQuotaUIStore { get }
    var currentClaudeUsageProfileID: String { get }
    var remoteGatewayController: RemoteGatewayController { get }

    func invalidateClaudeQuota() async
    func stopCodexSessionsAndSignOut() async -> CodexManagedAuthLogoutResult
    func applyAcquisitionConsent()
    func applyCodexUsageEnabled(_ enabled: Bool)
    func applyUsageDisplayEnabled(_ enabled: Bool)
    func applyAntigravityUsageEnabled(_ enabled: Bool)
    func connectClaudeUsage(startReading: Bool)
    func disconnectClaudeUsage()
    func prepareClaudeUsageSetup() async throws -> URL
    func completeClaudeUsageSetup() async throws
    func configureRemoteGateway()
}

@MainActor
enum SettingsProviderRuntimeAccess {
    /// Installed by app composition (`WindowStatesManager`) so Settings views and view models
    /// can access quota and sign-out runtime operations without importing `App/`.
    static var currentProvider: (@MainActor () -> any SettingsProviderRuntimeHost)?

    static var current: (any SettingsProviderRuntimeHost)? {
        currentProvider?()
    }
}

/// Settings writes to the master switch must reach the one runtime shared by every window.
/// Swappable so MCP/settings tests can assert transitions without a runtime.
@MainActor
enum UsageLimitsDisplayRuntimeBridge {
    static var applyEnabled: (Bool) -> Void = { enabled in
        SettingsProviderRuntimeAccess.current?.applyUsageDisplayEnabled(enabled)
    }
}

@MainActor
enum CodexUsageQuotaRuntimeBridge {
    static var applyEnabled: (Bool) -> Void = { enabled in
        SettingsProviderRuntimeAccess.current?.applyCodexUsageEnabled(enabled)
    }
}

@MainActor
enum ClaudeUsageQuotaRuntimeBridge {
    /// The diagnostics toggle was already persisted; recording is the combined policy
    /// (diagnostics OR connected usage display), so turning diagnostics off never stops the
    /// display's own telemetry.
    static var applyEnabled: (Bool) -> Void = { _ in
        SettingsProviderRuntimeAccess.current?.applyAcquisitionConsent()
    }
}
