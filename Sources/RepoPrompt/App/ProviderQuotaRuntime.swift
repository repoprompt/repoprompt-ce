import AppKit
import Combine
import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptProviderQuota
import RepoPromptSettingsCore
import RepoPromptSettingsUI

/// One app-owned composition root. Construction performs no provider IO. Sources retain the
/// sole account caches; Settings, the small status pill, and future advisory consumers share them.
///
/// Main-actor work here is wiring and consent only. Refresh scheduling, admission, caching,
/// projection, and the SDK display overlay all run in the provider and feed actors; app
/// activity, wake events, and turn completions are forwarded to them without touching the
/// main actor.
@MainActor
final class ProviderQuotaRuntime {
    let codex: CodexProviderQuotaService
    let claude: ProviderAccountQuotaService
    let antigravity: ProviderAccountQuotaService
    let claudeTelemetry = ClaudeRunRateLimitTelemetryService()
    let data: ProviderUsageHub
    let usageAdvisor = AgentUsageBalancer()
    private var routingObservation: ProviderUsageRoutingObservation?
    let codexUI: ProviderQuotaUIStore
    let claudeUI: ProviderQuotaUIStore
    let antigravityUI: ProviderQuotaUIStore
    let codexIndicator: ProviderQuotaIndicatorStore
    let claudeIndicator: ProviderQuotaIndicatorStore
    let antigravityIndicator: ProviderQuotaIndicatorStore
    private let claudeSource: ClaudeCLIUsageSource
    private let settingsStore: GlobalSettingsStore
    private var claudeConnectionGeneration: UInt64 = 0
    private var foregroundObservation: AnyCancellable?
    private var appActivityObservation: AnyCancellable?
    private var wakeObservation: AnyCancellable?
    private var appActivityTask: Task<Void, Never>?
    private var services: [any ProviderQuotaObserving] = []
    private var consentObservation: SettingsSubscription?
    private var consentTask: Task<Void, Never>?
    private var appliedConsent: AcquisitionConsent?
    private var managedAuthTransitionTask: Task<Void, Never>?
    private var runCompletionTask: Task<Void, Never>?
    private var telemetryDisplayBridge: ClaudeRunTelemetryDisplayBridge?

    private struct AcquisitionConsent: Equatable {
        let codex: Bool
        let claude: Bool
        let antigravity: Bool
        let claudeTelemetry: Bool
        let claudeReads: ProviderAccountQuotaService.DisplayReads
        let antigravityReads: ProviderAccountQuotaService.DisplayReads
    }

    var currentClaudeUsageProfileID: String {
        ClaudeUsageCredentialProfile.current().id
    }

    init(
        codexClientFactory: @escaping @Sendable () -> any CodexQuotaAppServerClient = {
            CodexQuotaAppServerAdapter(client: CodexProviderHelpers.makeOwnedNonAgentAppServerClient())
        },
        accountIDProvider: @escaping @Sendable () async -> String? = {
            await CodexManagedAuthRecoveryService.shared.managedAccountSnapshot()?.accountID
        },
        managedAuthTransitions: @escaping @Sendable () async -> AsyncStream<CodexManagedAuthTransition> = {
            await CodexManagedAuthRecoveryService.shared.authTransitions()
        },
        settingsStore: GlobalSettingsStore = .shared,
        activationCoordinator: AppActivationCoordinator? = nil,
        claudeSourceFactory: (
            @escaping @Sendable () async -> String?,
            @escaping @Sendable () async -> String?
        ) -> ClaudeCLIUsageSource = { readConsent, setupConsent in
            ClaudeCLIUsageSource(consentProvider: readConsent, setupConsentProvider: setupConsent)
        }
    ) {
        self.settingsStore = settingsStore
        // Consent can enable observation before detached lifecycle commands run.
        let initiallyActive = activationCoordinator == nil || NSApp?.isActive == true
        let codex = CodexProviderQuotaService(
            clientFactory: codexClientFactory, accountIDProvider: accountIDProvider, appActive: initiallyActive
        )
        let source = claudeSourceFactory({
            let grant = await settingsStore.claudeCLIUsageGrant()
            return grant?.isReady == true && grant?.applies(toProfileID: ClaudeUsageCredentialProfile.current().id) == true ? grant?.credentialProfileID : nil
        }, {
            let grant = await settingsStore.claudeCLIUsageGrant()
            return grant?.applies(toProfileID: ClaudeUsageCredentialProfile.current().id) == true ? grant?.credentialProfileID : nil
        })
        claudeSource = source
        let claude = ProviderAccountQuotaService(
            policy: .claudeCLI,
            appActive: initiallyActive,
            cachedRead: { await source.cachedSnapshot() },
            read: { context in try await source.read(context) }
        )
        self.codex = codex
        self.claude = claude
        // Display reads use the Antigravity usage toggle; router advisory reads additionally
        // require separate balancing-refresh consent and CLI runtime parity with Agent Mode.
        let antigravity = ProviderAccountQuotaService(policy: .antigravityCLI, appActive: initiallyActive) { context in
            guard await settingsStore.antigravityUsageQuotaEnabled() else {
                throw ProviderQuotaReadError.needsConsent
            }
            if !context.userInitiated, !context.isAdvisory,
               await settingsStore.antigravityUsageAutomaticRefresh() == false
            {
                throw ProviderQuotaReadError.needsConsent
            }
            let advisoryAllowed: Bool
            if context.isAdvisory {
                let balancingEnabled = await settingsStore.usageBalancingConfiguration().enabled
                let refreshConsented = await settingsStore.antigravityBalancingRefreshEnabled()
                advisoryAllowed = balancingEnabled && refreshConsented && AntigravityCLIUsageSource.sharesRuntimeWithAgentMode()
                guard advisoryAllowed else { throw ProviderQuotaReadError.needsConsent }
            } else {
                advisoryAllowed = false
            }
            let snapshot = try await AntigravityCLIUsageSource.read(context, allowAdvisoryRead: advisoryAllowed)
            guard await settingsStore.antigravityUsageQuotaEnabled() else {
                throw ProviderQuotaReadError.needsConsent
            }
            if context.isAdvisory {
                let stillBalancing = await settingsStore.usageBalancingConfiguration().enabled
                let stillConsented = await settingsStore.antigravityBalancingRefreshEnabled()
                guard stillBalancing, stillConsented, AntigravityCLIUsageSource.sharesRuntimeWithAgentMode() else {
                    throw ProviderQuotaReadError.needsConsent
                }
            }
            return snapshot
        }
        self.antigravity = antigravity
        data = ProviderUsageHub(sources: [.codex: codex, .claude: claude, .antigravity: antigravity])
        codexUI = ProviderQuotaUIStore(
            service: codex,
            settingsProvider: { settingsStore.codexUsageQuotaEnabled() },
            presentationProvider: { settingsStore.usageLimitsDisplayEnabled() }
        )
        claudeUI = ProviderQuotaUIStore(
            service: claude,
            settingsProvider: {
                let grant = settingsStore.claudeCLIUsageGrant()
                return grant?.isReady == true && grant?.applies(toProfileID: ClaudeUsageCredentialProfile.current().id) == true
            },
            presentationProvider: { settingsStore.usageLimitsDisplayEnabled() }
        )
        codexIndicator = ProviderQuotaIndicatorStore(store: codexUI)
        claudeIndicator = ProviderQuotaIndicatorStore(store: claudeUI)
        antigravityUI = ProviderQuotaUIStore(
            service: antigravity,
            settingsProvider: { settingsStore.antigravityUsageQuotaEnabled() },
            presentationProvider: { settingsStore.usageLimitsDisplayEnabled() },
            detailBucketIDs: AntigravityUsageGroup.allCases.map(\.bucketID)
        )
        antigravityIndicator = ProviderQuotaIndicatorStore(store: antigravityUI)
        consentObservation = settingsStore.observeChanges { [weak self] _ in
            RunLoop.main.perform { MainActor.assumeIsolated { self?.applyAcquisitionConsent() } }
        }
        applyAcquisitionConsent()
        routingObservation = ProviderUsageRoutingObservation(
            settings: settingsStore,
            codex: codex,
            claude: claude,
            antigravity: antigravity,
            advisor: usageAdvisor,
            accountID: accountIDProvider
        )
        // The managed-auth authority, not each sign-in surface, reports credential transitions
        // in one ordered stream. The Codex usage process caches credentials at start, so an
        // established transition replaces it; a sign-out fences out earlier generations. The
        // service itself gates restarts on enabled + observed.
        // Long-lived stream consumers hold providers weakly, so a released runtime (tests)
        // leaves nothing alive behind it.
        managedAuthTransitionTask = Task.detached(priority: .utility) { [weak codex] in
            for await transition in await managedAuthTransitions() {
                guard let codex else { return }
                switch transition {
                case let .established(accountID, generation):
                    await codex.handleManagedAuthenticationEstablished(accountID: accountID, authGeneration: generation)
                case let .signOutStarted(generation):
                    await codex.handleSignOutOrAccountChange(authGeneration: generation)
                }
            }
        }
        // App-level activity + post-presentation foreground hooks: services idle completely
        // while the app is out of focus, and resume / catch up post-presentation on activation
        // (via `AppActivationCoordinator`) or on system wake.
        services = [codex, claude, antigravity]
        if let activationCoordinator {
            appActivityObservation = NotificationCenter.default
                .publisher(for: NSApplication.didResignActiveNotification)
                .sink { [weak self] _ in self?.applyAppActive(false) }
            foregroundObservation = activationCoordinator.registerPostPresentationHandler { [weak self] in
                self?.applyAppActive(true)
            }
        }
        wakeObservation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, NSApp?.isActive == true else { return }
                triggerForegroundRefresh()
            }
        // A finished first-party Claude run is when Claude usage actually moved, and its SDK
        // events rarely carry a percentage. Ask for one activity-admitted CLI read.
        runCompletionTask = Task.detached(priority: .utility) { [weak claude, weak claudeTelemetry] in
            guard let completions = await claudeTelemetry?.runCompletions() else { return }
            for await _ in completions {
                guard let claude else { return }
                await claude.refresh(.activity)
            }
        }
        // Passive SDK `rate_limit_event` telemetry refreshes the *displayed* Claude snapshot
        // during runs without another CLI launch. Display-only and off the main actor: the
        // overlay is merged in the display feed, never into `claude`, routing, or balancing,
        // and the merge refuses a run whose Claude profile differs from the displayed one.
        telemetryDisplayBridge = ClaudeRunTelemetryDisplayBridge(telemetry: claudeTelemetry, feed: claudeUI.feed)
    }

    /// Dispatches a non-blocking `.activity` trigger to the owning provider's background actor
    /// when an Agent Mode turn completes. Each provider's own consent, display-demand, and
    /// cooldown policy decides whether a read is spent.
    func recordTurnCompleted(for agent: AgentProviderKind) {
        guard let target = ProviderQuotaSettingsTarget(agent: agent) else { return }
        let service: any ProviderQuotaObserving = switch target {
        case .codex: codex
        case .claude: claude
        case .antigravity: antigravity
        }
        Task.detached(priority: .utility) {
            await service.refresh(.activity)
        }
    }

    /// Source authorization has one truth: persisted consent and completed setup. Routing
    /// leases only subscribe; they cannot override a UI setup/disconnect transition.
    /// Run telemetry recording follows the same settings (diagnostics toggle OR connected
    /// usage display), applied in this one ordered task so toggles cannot reorder.
    func applyAcquisitionConsent() {
        let profileID = currentClaudeUsageProfileID
        let grant = settingsStore.claudeCLIUsageGrant()
        let displayEnabled = settingsStore.usageLimitsDisplayEnabled()
        claudeUI.setDisplayOverlayAllowed(settingsStore.claudeUsageDisplayConsented(profileID: profileID))
        let consent = AcquisitionConsent(
            codex: settingsStore.codexUsageQuotaEnabled(),
            claude: grant?.isReady == true && grant?.applies(toProfileID: profileID) == true,
            antigravity: settingsStore.antigravityUsageQuotaEnabled(),
            claudeTelemetry: settingsStore.claudeRunTelemetryRecordingEnabled(profileID: profileID),
            claudeReads: grant?.automaticRefresh.map { $0 ? .automatic : .manualOnly } ?? .once,
            antigravityReads: settingsStore.antigravityUsageAutomaticRefresh() ? .automatic : .manualOnly
        )
        codexUI.setPresentationEnabled(displayEnabled)
        claudeUI.setPresentationEnabled(displayEnabled)
        antigravityUI.setPresentationEnabled(displayEnabled)
        codexUI.setEnabled(consent.codex)
        claudeUI.setEnabled(consent.claude)
        antigravityUI.setEnabled(consent.antigravity)
        guard consent != appliedConsent else { return }
        appliedConsent = consent
        let previous = consentTask
        consentTask = Task.detached(priority: .utility) { [codex, claude, antigravity, claudeTelemetry] in
            await previous?.value
            await codex.setEnabled(consent.codex)
            await claude.setEnabled(consent.claude, displayReads: consent.claudeReads)
            await antigravity.setEnabled(consent.antigravity, displayReads: consent.antigravityReads)
            await claudeTelemetry.setEnabled(consent.claudeTelemetry)
        }
    }

    func applyUsageDisplayEnabled(_ enabled: Bool) {
        if !enabled {
            claudeConnectionGeneration &+= 1
        }
        codexUI.setPresentationEnabled(enabled)
        claudeUI.setPresentationEnabled(enabled)
        antigravityUI.setPresentationEnabled(enabled)
        applyAcquisitionConsent()
    }

    func applyAntigravityUsageEnabled(_ enabled: Bool) {
        // Only the Settings connection confirmation grants on-screen automatic reads.
        settingsStore.setAntigravityUsageQuotaEnabled(enabled, automaticRefresh: enabled)
        if !enabled {
            settingsStore.setAntigravityBalancingRefreshEnabled(false)
        }
        antigravityUI.setEnabled(enabled)
        applyAcquisitionConsent()
    }

    func applyCodexUsageEnabled(_ enabled: Bool) {
        codexUI.setEnabled(enabled)
        applyAcquisitionConsent()
    }

    /// Activity changes apply in order (a quick resign/activate pair must not land reversed).
    /// Services never block this chain on a read; a foreground read runs on its own.
    private func applyAppActive(_ active: Bool) {
        let previous = appActivityTask
        appActivityTask = Task.detached(priority: .utility) { [services] in
            await previous?.value
            for service in services {
                await service.setAppActive(active)
            }
        }
    }

    private func triggerForegroundRefresh() {
        let services = services
        Task.detached(priority: .utility) {
            for service in services {
                await service.refresh(.foreground)
            }
        }
    }

    /// Only called after the UI's explicit CLI usage disclosure. A prior passive
    /// SDK setting is deliberately not migrated into this profile-scoped consent record.
    func connectClaudeUsage(startReading: Bool = true) {
        claudeConnectionGeneration &+= 1
        let profileID = currentClaudeUsageProfileID
        settingsStore.setClaudeAccountUsageGrant(nil)
        settingsStore.setClaudeCLIUsageGrant(ClaudeCLIUsageGrant(
            credentialProfileID: profileID, grantedAt: Date(), setupCompleted: startReading, automaticRefresh: true
        ))
        applyAcquisitionConsent()
    }

    /// An explicit setup-completion transition, not a bypass of ordinary Refresh throttling.
    func completeClaudeUsageSetup() async throws {
        claudeConnectionGeneration &+= 1
        let generation = claudeConnectionGeneration
        let profileID = currentClaudeUsageProfileID
        guard var grant = settingsStore.claudeCLIUsageGrant(), grant.applies(toProfileID: profileID) else { throw ProviderQuotaReadError.needsConsent }
        let alreadyConnected = grant.isReady
        grant.setupCompleted = true
        settingsStore.setClaudeCLIUsageGrant(grant)
        // Apply the now-ready grant in order before reading, instead of racing the settings sink.
        applyAcquisitionConsent()
        await consentTask?.value
        // Enabling already resets admission. A second reset races the initial display
        // read and can launch the CLI twice. Only a re-check needs to clear old failures.
        if alreadyConnected, generation == claudeConnectionGeneration {
            await claude.invalidate()
        }
        guard generation == claudeConnectionGeneration,
              settingsStore.claudeCLIUsageGrant()?.applies(toProfileID: profileID) == true else { throw ProviderQuotaReadError.needsConsent }
        claudeUI.setEnabled(true)
        // The explicit setup check is a user action; the read itself never blocks the caller.
        Task.detached(priority: .userInitiated) { [claude] in
            await claude.refresh(.manual)
        }
    }

    func prepareClaudeUsageSetup() async throws -> URL {
        let generation = claudeConnectionGeneration
        let url = try await claudeSource.prepareSetup()
        guard generation == claudeConnectionGeneration,
              settingsStore.claudeCLIUsageGrant()?.applies(toProfileID: currentClaudeUsageProfileID) == true else { throw ProviderQuotaReadError.needsConsent }
        return url
    }

    func disconnectClaudeUsage() {
        claudeConnectionGeneration &+= 1
        let generation = claudeConnectionGeneration
        settingsStore.setClaudeAccountUsageGrant(nil)
        settingsStore.setClaudeCLIUsageGrant(nil)
        settingsStore.setClaudeBalancingRefreshGrant(nil)
        claudeUI.setEnabled(false)
        Task { [weak self, claudeSource] in
            guard let self, claudeConnectionGeneration == generation else { return }
            await claudeSource.clearCache()
        }
    }
}
