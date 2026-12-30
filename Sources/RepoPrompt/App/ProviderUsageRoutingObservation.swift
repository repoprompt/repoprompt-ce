import AppKit
import Combine
import Foundation
import RepoPromptAIContracts
import RepoPromptProviderQuota
import RepoPromptSettingsCore

/// Independent routing leases. Consent belongs to composition, never to observers.
/// Decisions read memory only; coalesced acquisition starts after routing activity.
@MainActor
final class ProviderUsageRoutingObservation {
    private let settings: GlobalSettingsStore
    private let codex: CodexProviderQuotaService
    private let claude: ProviderAccountQuotaService
    private let antigravity: ProviderAccountQuotaService?
    private let advisor: AgentUsageBalancer
    private let claudeBudget: ProviderUsageRefreshBudget
    private let antigravityBudget: ProviderUsageRefreshBudget
    private let accountID: @Sendable () async -> String?
    private let profileProvider: () -> String
    private let sharesAntigravityRuntime: () -> Bool
    private let isAppActive: () -> Bool
    private var observation: SettingsSubscription?
    private var inactivityObservation: AnyCancellable?
    private var refreshGrant: ClaudeCLIUsageGrant?
    private var codexLease: Task<Void, Never>?
    private var claudeLease: Task<Void, Never>?
    private var antigravityLease: Task<Void, Never>?
    private var claudeRefreshTask: Task<Void, Never>?
    private var claudeRefreshID: UUID?
    private var antigravityRefreshTask: Task<Void, Never>?
    private var antigravityRefreshID: UUID?
    private var profile: String?
    private var active = false
    private var claudeBackgroundPermitted = false
    private var antigravityBackgroundPermitted = false
    private var generation: UInt64 = 0

    init(
        settings: GlobalSettingsStore,
        codex: CodexProviderQuotaService,
        claude: ProviderAccountQuotaService,
        antigravity: ProviderAccountQuotaService? = nil,
        advisor: AgentUsageBalancer,
        accountID: @escaping @Sendable () async -> String?,
        profileProvider: @escaping () -> String = { ClaudeUsageCredentialProfile.current().id },
        sharesAntigravityRuntime: @escaping () -> Bool = { AntigravityCLIUsageSource.sharesRuntimeWithAgentMode() },
        isAppActive: @escaping () -> Bool = { NSApplication.shared.isActive },
        budgetURL: URL? = nil,
        antigravityBudgetURL: URL? = nil
    ) {
        self.settings = settings
        self.codex = codex
        self.claude = claude
        self.antigravity = antigravity
        self.advisor = advisor
        self.accountID = accountID
        self.profileProvider = profileProvider
        self.sharesAntigravityRuntime = sharesAntigravityRuntime
        self.isAppActive = isAppActive
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RepoPrompt CE/UsageRefreshBudget", isDirectory: true)
        claudeBudget = ProviderUsageRefreshBudget(url: budgetURL ?? directory.appendingPathComponent("claude.json"))
        antigravityBudget = ProviderUsageRefreshBudget(url: antigravityBudgetURL ?? directory.appendingPathComponent("antigravity.json"))
        observation = settings.observeChanges { [weak self] _ in
            RunLoop.main.perform { MainActor.assumeIsolated { self?.reconcile() } }
        }
        advisor.onRoutingActivity = { [weak self] in self?.routingActivity() }
        inactivityObservation = NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.stopRefresh() }
        reconcile()
    }

    deinit {
        codexLease?.cancel()
        claudeLease?.cancel()
        antigravityLease?.cancel()
        claudeRefreshTask?.cancel()
        antigravityRefreshTask?.cancel()
    }

    var hasObserverDemand: Bool {
        codexLease != nil || claudeLease != nil || antigravityLease != nil
    }

    private func stopRefresh() {
        generation &+= 1
        claudeRefreshTask?.cancel()
        claudeRefreshTask = nil
        if let id = claudeRefreshID {
            Task { [claude] in await claude.cancelAdvisoryRefresh(requestID: id) }
        }
        claudeRefreshID = nil
        antigravityRefreshTask?.cancel()
        antigravityRefreshTask = nil
        if let id = antigravityRefreshID, let antigravity {
            Task { [antigravity] in await antigravity.cancelAdvisoryRefresh(requestID: id) }
        }
        antigravityRefreshID = nil
    }

    private func reconcile() {
        let requested = settings.usageBalancingConfiguration().enabled
        let currentProfile = profileProvider()
        let sourceGrant = settings.claudeCLIUsageGrant()
        let claudeAllowed = requested && sourceGrant?.isReady == true && sourceGrant?.applies(toProfileID: currentProfile) == true
        let grant = settings.scalarPreferences.agentMode?.claudeBalancingRefreshGrant
        let claudePermitted = claudeAllowed && grant?.applies(toProfileID: currentProfile) == true
        let agyAllowed = requested && antigravity != nil && settings.antigravityUsageQuotaEnabled() && sharesAntigravityRuntime()
        let agyPermitted = agyAllowed && settings.antigravityBalancingRefreshEnabled()
        if active != requested
            || profile != (claudeAllowed ? currentProfile : nil)
            || refreshGrant != grant
            || claudeBackgroundPermitted != claudePermitted
            || antigravityBackgroundPermitted != agyPermitted
        {
            stopRefresh()
        }
        active = requested
        refreshGrant = grant
        claudeBackgroundPermitted = claudePermitted
        antigravityBackgroundPermitted = agyPermitted
        reconcileCodexLease(allowed: requested && settings.codexUsageQuotaEnabled())
        reconcileClaudeLease(allowed: claudeAllowed, currentProfile: currentProfile)
        reconcileAntigravityLease(allowed: agyAllowed)
    }

    private func reconcileCodexLease(allowed: Bool) {
        guard allowed else {
            codexLease?.cancel()
            codexLease = nil
            advisor.update(nil, provider: AgentProviderKind.codexExec.rawValue)
            return
        }
        guard codexLease == nil else { return }
        codexLease = Task { [weak self, codex, accountID] in
            for await status in await codex.subscribe() {
                guard !Task.isCancelled, let self else { return }
                // A new transport may coalesce the sign-out event into a loading event.
                // Check the service again after suspension before publishing an anonymous reading.
                guard let value = Self.snapshot(status) else {
                    advisor.update(nil, provider: AgentProviderKind.codexExec.rawValue)
                    continue
                }
                let currentID = await accountID()
                let latest = await codex.latestSnapshot()
                guard !Task.isCancelled, active, settings.codexUsageQuotaEnabled() else { continue }
                // The Codex quota service owns its non-agent app-server transport and already
                // discards snapshots on sign-out or account switches. Requiring a non-nil managed
                // `accountID` caused startup races and permanent drops when `account/read` omitted
                // `accountId`. Fail closed only when both sides report conflicting non-nil IDs.
                let attributed: Bool = if latest == value, value.accountKey.lineage == .codexFirstParty {
                    if let snapshotID = value.accountKey.opaqueAccountID, let currentID {
                        snapshotID.utf8.elementsEqual(currentID.utf8)
                    } else {
                        true
                    }
                } else {
                    false
                }
                advisor.update(attributed ? value : nil, provider: AgentProviderKind.codexExec.rawValue)
            }
        }
    }

    private func reconcileClaudeLease(allowed: Bool, currentProfile: String) {
        guard allowed else {
            profile = nil
            claudeLease?.cancel()
            claudeLease = nil
            advisor.update(nil, provider: AgentProviderKind.claudeCode.rawValue)
            return
        }
        if profile != currentProfile {
            claudeLease?.cancel()
            claudeLease = nil
            advisor.update(nil, provider: AgentProviderKind.claudeCode.rawValue)
        }
        profile = currentProfile
        guard claudeLease == nil else { return }
        claudeLease = Task { [weak self, claude] in
            for await status in await claude.subscribe() {
                guard !Task.isCancelled, let self else { return }
                if case .loading = status { continue }
                let value = Self.snapshot(status)
                let grant = settings.claudeCLIUsageGrant()
                guard active, profile == currentProfile, grant?.isReady == true,
                      grant?.applies(toProfileID: currentProfile) == true, profileProvider() == currentProfile else { continue }
                let attributed = value?.source == .claudeCLIUsage && value?.accountKey.credentialProfileID == currentProfile
                advisor.update(attributed ? value : nil, provider: AgentProviderKind.claudeCode.rawValue)
            }
        }
    }

    private func reconcileAntigravityLease(allowed: Bool) {
        guard allowed, let antigravity else {
            antigravityLease?.cancel()
            antigravityLease = nil
            advisor.update(nil, provider: AgentProviderKind.antigravity.rawValue)
            return
        }
        guard antigravityLease == nil else { return }
        antigravityLease = Task { [weak self, antigravity] in
            for await status in await antigravity.subscribe() {
                guard !Task.isCancelled, let self else { return }
                if case .loading = status { continue }
                let value = Self.snapshot(status)
                guard !Task.isCancelled, active, settings.antigravityUsageQuotaEnabled(),
                      sharesAntigravityRuntime()
                else {
                    advisor.update(nil, provider: AgentProviderKind.antigravity.rawValue)
                    continue
                }
                let attributed = value?.source == .providerRead(.antigravity)
                advisor.update(attributed ? value : nil, provider: AgentProviderKind.antigravity.rawValue)
            }
        }
    }

    private func routingActivity() {
        reconcile() // Fail closed on an external profile or runtime switch, without provider IO.
        guard active, isAppActive() else { return }
        if codexLease != nil { Task { [codex] in await codex.refreshForAdvisory() } }
        scheduleClaudeAdvisoryRefreshIfPermitted()
        scheduleAntigravityAdvisoryRefreshIfPermitted()
    }

    private func scheduleClaudeAdvisoryRefreshIfPermitted() {
        guard claudeBackgroundPermitted, claudeRefreshTask == nil, let profile else { return }
        let expected = generation
        let id = UUID()
        claudeRefreshID = id
        claudeRefreshTask = Task { [weak self, claude, claudeBudget] in
            let cached = await claude.latestSnapshot()
            guard !Task.isCancelled, let self, generation == expected, claudeBackgroundPermitted else { return }
            if let cached,
               cached.accountKey.credentialProfileID == profile,
               Date().timeIntervalSince(cached.observedAt) < 1800
            {
                claudeRefreshTask = nil
                claudeRefreshID = nil
                return
            }
            await claude.refreshForAdvisory(requestID: id) {
                guard !Task.isCancelled else { return false }
                return await claudeBudget.reserve(profile: profile, minimumGap: 1800, dailyLimit: 12)
            }
            if generation == expected {
                claudeRefreshTask = nil
                claudeRefreshID = nil
            }
        }
    }

    private func scheduleAntigravityAdvisoryRefreshIfPermitted() {
        guard antigravityBackgroundPermitted, antigravityRefreshTask == nil, let antigravity else { return }
        let expected = generation
        let id = UUID()
        antigravityRefreshID = id
        antigravityRefreshTask = Task { [weak self, antigravity, antigravityBudget] in
            let cached = await antigravity.latestSnapshot()
            guard !Task.isCancelled, let self, generation == expected, antigravityBackgroundPermitted else { return }
            if let cached, Date().timeIntervalSince(cached.observedAt) < 1800 {
                antigravityRefreshTask = nil
                antigravityRefreshID = nil
                return
            }
            await antigravity.refreshForAdvisory(requestID: id) {
                guard !Task.isCancelled else { return false }
                return await antigravityBudget.reserve(profile: "antigravity-cli", minimumGap: 1800, dailyLimit: 12)
            }
            if generation == expected {
                antigravityRefreshTask = nil
                antigravityRefreshID = nil
            }
        }
    }

    private static func snapshot(_ status: ProviderQuotaStatus) -> ProviderQuotaSnapshot? {
        switch status {
        case let .loaded(value): value
        case let .failed(_, previous): previous
        default: nil
        }
    }
}
