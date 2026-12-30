import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptProviderQuota

/// Three local policies; no Jev score, plan-size declaration, or task/token-cost inference.
enum AgentUsageBalancingPreset: String, CaseIterable, Identifiable {
    case nearLimits, evenPace, expiringQuota
    var id: String {
        rawValue
    }

    var strategy: ProviderUsageBalancePolicy.Strategy {
        switch self {
        case .nearLimits: .nearLimits
        case .evenPace: .evenPace
        case .expiringQuota: .expiringQuota
        }
    }

    var title: String {
        switch self {
        case .nearLimits: "Only near limits"
        case .evenPace: "Even pace"
        case .expiringQuota: "Use expiring quota first"
        }
    }

    var explanation: String {
        switch self {
        case .nearLimits: "Keep the starting model unless its quota pool is at least 90% used or exhausted."
        case .evenPace: "Balance across Codex, Claude, and Antigravity using both 5-hour pressure and weekly spare pace."
        case .expiringQuota: "Drain spare weekly allowance resetting within 48 hours first; otherwise balance evenly across pools."
        }
    }

    static func stored(_ raw: String?) -> Self? {
        guard let raw else { return .evenPace }
        // Preserve intent from the locally tested prototype, without requiring a plan-size input.
        switch raw {
        case "qualityFirst": return .nearLimits
        case "balanced": return .evenPace
        case "favorLargerPlan": return .expiringQuota
        default: return Self(rawValue: raw)
        }
    }
}

struct AgentUsageBalancingConfiguration: Equatable {
    var enabled = false
    var preset: AgentUsageBalancingPreset = .evenPace
    /// When enabled alongside Model Router, narrow providers before Model Router chooses
    /// whenever one quota pool is critical or clearly dominant.
    var overrideRouter = false
    var revision: UInt64 = 0

    var overridesRouter: Bool {
        enabled && overrideRouter
    }
}

/// Human-readable summary of the latest balancing outcome for tooltips and Settings diagnostics.
struct UsageBalancingDecisionSummary: Equatable {
    let moved: Bool
    let fromProviderRaw: String
    let fromModelRaw: String
    let toProviderRaw: String
    let toModelRaw: String
    let reason: String
    let decidedAt: Date
}

/// Thin app adapter: maps routing candidates onto the provider-neutral `ProviderUsageBalancer`.
@MainActor
@Observable
final class AgentUsageBalancer {
    struct Decision {
        let candidate: AgentTaskRoutingCandidateBuilder.Candidate
        let reason: String?
    }

    static let diagnosticPools: [(label: String, provider: AgentProviderKind, quotaPoolID: String, quotaGroup: String?)] = [
        ("Codex", .codexExec, AgentProviderKind.codexExec.rawValue, nil),
        ("Claude", .claudeCode, AgentProviderKind.claudeCode.rawValue, nil),
        ("Antigravity (Gemini)", .antigravity, "antigravity:gemini", "gemini"),
        ("Antigravity (3rd-party)", .antigravity, "antigravity:3p", "3p")
    ]

    @ObservationIgnored private let core = ProviderUsageBalancer()
    private(set) var revision: UInt64 = 0
    private(set) var lastDecision: UsageBalancingDecisionSummary?

    @ObservationIgnored var onRoutingActivity: (() -> Void)?

    func update(_ snapshot: ProviderQuotaSnapshot?, provider: String) {
        if core.update(snapshot, provider: provider) { revision &+= 1 }
    }

    func clear() {
        if core.clear() {
            revision &+= 1
            lastDecision = nil
        }
    }

    func recordDecision(
        from: AgentRoutingExecutableTarget,
        to: AgentRoutingExecutableTarget,
        reason: String?,
        now: Date = Date()
    ) {
        let moved = from != to && reason != nil
        lastDecision = UsageBalancingDecisionSummary(
            moved: moved,
            fromProviderRaw: from.agentRaw,
            fromModelRaw: from.modelRaw,
            toProviderRaw: to.agentRaw,
            toModelRaw: to.modelRaw,
            reason: reason ?? "kept_starting_choice",
            decidedAt: now
        )
    }

    /// Read-only live snapshot of every tracked quota pool for Settings UI and composer tooltips.
    func poolDiagnostics(
        strategy: ProviderUsageBalancePolicy.Strategy,
        now: Date = Date()
    ) -> [ProviderUsagePoolDiagnostic] {
        core.poolDiagnostics(
            pools: Self.diagnosticPools.map { ($0.provider.rawValue, $0.quotaPoolID, $0.quotaGroup) },
            strategy: strategy,
            now: now
        )
    }

    /// Evaluates pool narrowing when quota pressure warrants excluding limited pools or
    /// concentrating work onto a single dominant pool. Respects the active strategy:
    /// - `.nearLimits` only excludes blocked/near-limit pools.
    /// - `.evenPace` / `.expiringQuota` also allow single-pool dominance when `overridesRouter` is on.
    func routerOverride(
        candidates: [AgentTaskRoutingCandidateBuilder.Candidate],
        configuration: AgentTaskRouterConfiguration,
        scope: AgentTaskRoutingScope,
        selected: AgentTaskRoutingCandidateBuilder.Candidate? = nil,
        now: Date = Date()
    ) -> (candidates: [AgentTaskRoutingCandidateBuilder.Candidate], reason: String)? {
        let settings = configuration.usageBalancing
        guard settings.overridesRouter else { return nil }
        guard let forced = core.usageOverride(
            options: candidates.map(Self.option),
            strategy: settings.preset.strategy,
            allowDominanceOverride: true,
            selected: selected.map(Self.option),
            now: now,
            onRoutingActivity: onRoutingActivity ?? {}
        ) else { return nil }
        let usable = forced.indices.map { candidates[$0] }
        // Narrowing the pool must not lower the main session's tier: a narrowed list must
        // keep strong/frontier models for primary sessions rather than downgrading to light/balanced.
        let floored = scope == .primarySession
            ? usable.filter { Self.mainSessionPeerClasses.contains($0.usagePeerClass ?? "") }
            : usable
        return floored.isEmpty ? nil : (floored, Self.overrideReason(forced.reason))
    }

    /// Tiers a usage override may choose for a primary session.
    static let mainSessionPeerClasses: Set<String> = ["strong", "frontier"]

    func choose(
        selected: AgentTaskRoutingCandidateBuilder.Candidate,
        candidates: [AgentTaskRoutingCandidateBuilder.Candidate],
        evidence _: DecisionEvidence?,
        configuration: AgentTaskRouterConfiguration,
        now: Date = Date()
    ) -> Decision {
        let settings = configuration.usageBalancing
        guard settings.enabled else { return Decision(candidate: selected, reason: nil) }
        var effectiveCandidates = candidates
        if settings.overridesRouter,
           let forced = core.usageOverride(
               options: candidates.map(Self.option),
               strategy: settings.preset.strategy,
               allowDominanceOverride: true,
               selected: Self.option(selected),
               now: now,
               onRoutingActivity: onRoutingActivity ?? {}
           )
        {
            let usable = forced.indices.map { candidates[$0] }
            let winningPools = Set(usable.map(\.quotaPoolID))
            if winningPools.count == 1 {
                if usable.contains(selected) { return Decision(candidate: selected, reason: nil) }
                if let peer = usable.first(where: { $0.usagePeerClass == selected.usagePeerClass }) {
                    return Decision(candidate: peer, reason: Self.overrideReason(forced.reason))
                }
            } else if !usable.isEmpty {
                // 3+ pool limit exclusion retained multiple healthy pools: rank across them
                // instead of early-returning or picking static catalog order.
                effectiveCandidates = usable.contains(selected) ? usable : [selected] + usable
            }
        }
        guard let index = core.preferredPeerIndex(
            selected: Self.option(selected),
            options: effectiveCandidates.map(Self.option),
            strategy: settings.preset.strategy,
            now: now,
            onRoutingActivity: onRoutingActivity ?? {}
        ) else { return Decision(candidate: selected, reason: nil) }
        return Decision(candidate: effectiveCandidates[index], reason: "usage_balance_\(settings.preset.rawValue)")
    }

    static func humanReadableReason(_ reason: String) -> String {
        switch reason {
        case "usage_override_limit": "other quota pool near or at limit"
        case "usage_override_expiring": "expiring weekly quota prioritized"
        case "usage_override_lopsided": "much more spare weekly quota available"
        case "usage_balance_nearLimits": "starting quota pool near or at limit"
        case "usage_balance_evenPace": "better 5h/weekly quota headroom"
        case "usage_balance_expiringQuota": "expiring weekly quota prioritized"
        default: reason.replacingOccurrences(of: "_", with: " ")
        }
    }

    private static func overrideReason(_ reason: ProviderUsageBalancePolicy.OverrideReason) -> String {
        "usage_override_\(reason.rawValue)"
    }

    private static func option(_ candidate: AgentTaskRoutingCandidateBuilder.Candidate) -> ProviderUsageModelOption {
        ProviderUsageModelOption(
            provider: candidate.target.agentRaw,
            peerClass: candidate.usagePeerClass,
            modelAliases: candidate.usageModelAliases.union([candidate.target.modelRaw]),
            isPaidFast: AgentTaskRoutingCandidateBuilder.isPaidFast(candidate.target),
            quotaPoolID: candidate.quotaPoolID,
            quotaGroup: candidate.quotaGroup
        )
    }
}
