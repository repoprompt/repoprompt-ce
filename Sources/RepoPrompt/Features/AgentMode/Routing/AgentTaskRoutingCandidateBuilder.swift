import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts

/// Builds router-owned choices from one provider-authoritative metadata snapshot.
/// Profile prose is advisory and never admits a model or effort.
@MainActor
struct AgentTaskRoutingCandidateBuilder {
    struct Candidate: Equatable {
        let opaqueKey: String
        let utilityTier: String
        let target: AgentRoutingExecutableTarget
        let descriptor: AgentTaskRoutingCandidateDescriptor
        let snapshotScope: RoutingExecutionMetadataSnapshot.Scope?
        let profileIdentity: String?
        var usagePeerClass: String?
        var usageModelAliases: Set<String> = []
        var quotaPoolID: String
        var quotaGroup: String?

        init(
            opaqueKey: String,
            utilityTier: String,
            target: AgentRoutingExecutableTarget,
            descriptor: AgentTaskRoutingCandidateDescriptor,
            snapshotScope: RoutingExecutionMetadataSnapshot.Scope? = nil,
            profileIdentity: String? = nil,
            usagePeerClass: String? = nil,
            usageModelAliases: Set<String> = [],
            quotaPoolID: String? = nil,
            quotaGroup: String? = nil
        ) {
            self.opaqueKey = opaqueKey
            self.utilityTier = utilityTier
            self.target = target
            self.descriptor = descriptor
            self.snapshotScope = snapshotScope
            self.profileIdentity = profileIdentity
            self.usagePeerClass = usagePeerClass
            self.usageModelAliases = usageModelAliases
            self.quotaPoolID = quotaPoolID ?? target.agentRaw
            self.quotaGroup = quotaGroup
        }
    }

    enum BuildError: Error, Equatable {
        case noAvailableTargets
        case insufficientCapacity
    }

    private struct ModelDefinition {
        let provider: AgentProviderKind
        let baseModelAliases: [String]
        let modelClass: String
        let preferredCodexFamily: String?
        let quotaGroup: String?
        let rubric: String

        var quotaPoolID: String {
            if let quotaGroup {
                return "\(provider.rawValue):\(quotaGroup)"
            }
            return provider.rawValue
        }

        /// Explicit substitution constraints, not a claim of identical model capabilities.
        var usagePeerClass: String? {
            switch modelClass {
            case "gpt-luna", "claude-haiku", "antigravity-hydrogen": "light"
            case "gpt-5.6-terra", "claude-sonnet", "antigravity-helium", "antigravity-claude-sonnet": "balanced"
            case "gpt-sol", "claude-opus", "antigravity-neon", "antigravity-claude-opus": "strong"
            case "gpt-6-astra", "claude-fable", "antigravity-carbon": "frontier"
            default: nil
            }
        }

        init(
            provider: AgentProviderKind,
            baseModelAliases: [String],
            modelClass: String,
            preferredCodexFamily: String? = nil,
            quotaGroup: String? = nil,
            rubric: String
        ) {
            self.provider = provider
            self.baseModelAliases = baseModelAliases
            self.modelClass = modelClass
            self.preferredCodexFamily = preferredCodexFamily
            self.quotaGroup = quotaGroup
            self.rubric = rubric
        }
    }

    struct ModelFamilyAvailability: Equatable {
        let id: String
        let displayName: String
        let provider: AgentProviderKind
        let model: RoutingExecutionModelMetadata?
        let unavailableReason: String?

        var isAvailable: Bool {
            model != nil
        }
    }

    struct RoleDefaultReference: Equatable {
        let roleLabel: String
        let provider: AgentProviderKind
        let modelRaw: String
        let isUserOverride: Bool
    }

    let opaqueKey: () -> String
    private let metadata: RoutingExecutionMetadataAdapter
    private let profiles: RoutingModelProfileResolver
    private let profileSnapshot: RoutingModelProfileSnapshot

    init(
        opaqueKey: @escaping () -> String = { UUID().uuidString.lowercased() },
        profileResolver: RoutingModelProfileResolver? = nil,
        profileSnapshot: RoutingModelProfileSnapshot? = nil,
        modelOptions: @escaping @MainActor (AgentProviderKind, AgentModelCatalog.AvailabilityContext) -> [AgentModelOption] = {
            AgentModelCatalog.options(for: $0, availability: $1)
        }
    ) {
        self.opaqueKey = opaqueKey
        metadata = RoutingExecutionMetadataAdapter(modelOptions: modelOptions)
        let snapshot = profileSnapshot ?? RoutingModelProfileSnapshot.bundled
        self.profileSnapshot = snapshot
        profiles = profileResolver ?? snapshot.resolver
    }

    func capture(
        allowedProviders: Set<AgentProviderKind>,
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general
    ) -> RoutingExecutionMetadataSnapshot {
        metadata.capture(allowedProviders: allowedProviders, availability: availability, surface: surface)
    }

    func build(
        allowedProviders: Set<AgentProviderKind>,
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general,
        roleDefaults: [RoleDefaultReference] = [],
        maximumChoices: Int = FiniteChoiceDecisionValidator.maximumChoices,
        enforceChoiceLimit: Bool = true
    ) throws -> [Candidate] {
        try build(
            snapshot: capture(allowedProviders: allowedProviders, availability: availability, surface: surface),
            roleDefaults: roleDefaults,
            maximumChoices: maximumChoices,
            enforceChoiceLimit: enforceChoiceLimit
        )
    }

    func build(
        snapshot: RoutingExecutionMetadataSnapshot,
        roleDefaults: [RoleDefaultReference] = [],
        maximumChoices: Int = FiniteChoiceDecisionValidator.maximumChoices,
        usagePeerClasses: Set<String>? = nil,
        enforceChoiceLimit: Bool = true
    ) throws -> [Candidate] {
        // Class filtering happens before capacity truncation so excluded tiers never consume slots.
        let allSelected = Self.executableModels(in: snapshot).filter { definition, _ in
            usagePeerClasses.map { classes in definition.usagePeerClass.map(classes.contains) == true } ?? true
        }
        guard !allSelected.isEmpty else { throw BuildError.noAvailableTargets }
        let selected: [(ModelDefinition, RoutingExecutionModelMetadata)]
        if enforceChoiceLimit {
            let capacity = min(maximumChoices, FiniteChoiceDecisionValidator.maximumChoices)
            guard capacity > 0, allSelected.count == 1 || capacity >= 2 else {
                throw BuildError.insufficientCapacity
            }
            selected = Array(allSelected.prefix(capacity))
        } else {
            selected = allSelected
        }
        return selected.map { definition, model in
            let target = model.baseTarget
            let profile = profiles.resolve(model, catalogRevision: snapshot.scope.catalogRevision)
            let key = opaqueKey()
            let tier = definition.preferredCodexFamily == nil ? definition.modelClass : model.baseModelRaw
            let references = roleDefaults.filter { reference in
                reference.provider == model.provider
                    && model.advertisedOptionRawValues.contains {
                        $0 == reference.modelRaw
                    }
            }
            return Candidate(
                opaqueKey: key,
                utilityTier: tier,
                target: target,
                descriptor: .init(
                    opaqueKey: key,
                    roleLabels: [tier],
                    targetDescription: Self.modelDescription(model, profile: profile, snapshotDate: profiles.snapshotDate, roleDefaults: references),
                    rubricVersion: profiles.rubricVersion,
                    rubric: definition.rubric
                ),
                snapshotScope: snapshot.scope,
                profileIdentity: profileSnapshot.identity,
                usagePeerClass: definition.usagePeerClass,
                usageModelAliases: Set([model.baseModelRaw] + (model.provider == .claudeCode ? definition.baseModelAliases.filter { ["opus", "sonnet", "haiku", "fable"].contains($0) } : [])),
                quotaPoolID: definition.quotaPoolID,
                quotaGroup: definition.quotaGroup
            )
        }
    }

    func buildEfforts(
        for model: Candidate,
        availability: AgentModelCatalog.AvailabilityContext,
        allowPaidFast: Bool = false,
        maximumChoices: Int = FiniteChoiceDecisionValidator.maximumChoices
    ) throws -> [Candidate] {
        guard let scope = model.snapshotScope else { throw BuildError.noAvailableTargets }
        return try buildEfforts(
            for: model,
            snapshot: capture(
                allowedProviders: scope.allowedProviders,
                availability: availability,
                surface: scope.surface
            ),
            allowPaidFast: allowPaidFast,
            maximumChoices: maximumChoices
        )
    }

    func buildEfforts(
        for model: Candidate,
        snapshot: RoutingExecutionMetadataSnapshot,
        allowPaidFast: Bool = false,
        maximumChoices: Int = FiniteChoiceDecisionValidator.maximumChoices
    ) throws -> [Candidate] {
        guard model.snapshotScope == snapshot.scope,
              model.profileIdentity == profileSnapshot.identity,
              let selected = snapshot.model(for: model.target)
        else { throw BuildError.noAvailableTargets }
        // A Fast tier remains an exact provider-advertised target. Never synthesize it from
        // a model name, and expose it only after the explicit paid-tier opt-in.
        let fastVariants = allowPaidFast && selected.provider == .codexExec
            ? snapshot.models.filter {
                $0.provider == .codexExec && Self.isPaidFast($0.baseTarget)
                    && CodexModelSpecifier(raw: $0.baseModelRaw).baseModel == selected.baseModelRaw
            } : []
        let baseTargets = [selected.baseTarget] + selected.efforts.compactMap(\.executableTarget)
        var seen: Set<AgentRoutingExecutableTarget> = []
        let ordinaryTargets = baseTargets.filter { !Self.isPaidFast($0) && seen.insert($0).inserted }
        let capacity = min(maximumChoices, FiniteChoiceDecisionValidator.maximumChoices)
        guard capacity > 0, ordinaryTargets.count <= capacity else { throw BuildError.insufficientCapacity }
        let optionalFastTargets = allowPaidFast
            ? baseTargets.filter(Self.isPaidFast)
            + fastVariants.flatMap { [$0.baseTarget] + $0.efforts.compactMap(\.executableTarget) }
            : []
        let fastTargets = optionalFastTargets.filter { seen.insert($0).inserted }
        let targets = ordinaryTargets + (ordinaryTargets.count + fastTargets.count <= capacity ? fastTargets : [])
        let candidates = targets.map { target -> Candidate in
            let key = opaqueKey()
            let effort = target.reasoningEffortRaw
                ?? selected.efforts.first(where: { $0.executableTarget == target })?.id.rawValue
                ?? "provider-default"
            return Candidate(
                opaqueKey: key,
                utilityTier: effort,
                target: target,
                descriptor: .init(
                    opaqueKey: key,
                    roleLabels: ["effort:\(effort)"],
                    targetDescription: "Already selected model: \(selected.displayName). \(profiles.effortDescription(raw: effort == "provider-default" ? nil : effort).value)",
                    rubricVersion: profiles.rubricVersion,
                    rubric: "Choose this effort only if it supplies the reasoning depth the task needs. Prefer the lowest effort with a clear reliability margin; raise effort when ambiguity, review depth, risk, or long-horizon reasoning warrants it."
                ),
                snapshotScope: snapshot.scope,
                profileIdentity: profileSnapshot.identity,
                usagePeerClass: model.usagePeerClass,
                usageModelAliases: model.usageModelAliases,
                quotaPoolID: model.quotaPoolID,
                quotaGroup: model.quotaGroup
            )
        }
        guard !candidates.isEmpty else { throw BuildError.noAvailableTargets }
        return candidates
    }

    /// Maps an effort string onto the best advertised effort target for `model` using the
    /// canonical effort ladder (clamping only among actually advertised efforts, never silently
    /// downgrading to a provider default when no efforts are advertised).
    func matchingEffortCandidate(
        for model: Candidate,
        requestedEffort: String?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> Candidate? {
        guard let requestedEffort else { return model }
        guard let efforts = try? buildEfforts(for: model, availability: availability),
              let peerProvider = AgentProviderKind(rawValue: model.target.agentRaw)
        else { return nil }
        let effortCandidates = efforts.compactMap { candidate -> (effort: String, candidate: Candidate)? in
            guard let raw = Self.effortRaw(candidate.target, provider: peerProvider) else { return nil }
            return (raw, candidate)
        }
        guard let matchedEffort = AgentEffortLadder.nearestMatch(
            to: requestedEffort,
            among: effortCandidates.map(\.effort)
        ),
            let match = effortCandidates.first(where: { $0.effort == matchedEffort })?.candidate
        else { return nil }
        return Candidate(
            opaqueKey: model.opaqueKey,
            utilityTier: model.utilityTier,
            target: match.target,
            descriptor: model.descriptor,
            snapshotScope: match.snapshotScope,
            profileIdentity: match.profileIdentity,
            usagePeerClass: model.usagePeerClass,
            usageModelAliases: model.usageModelAliases,
            quotaPoolID: model.quotaPoolID,
            quotaGroup: model.quotaGroup
        )
    }

    func usageCandidates(
        basedOn target: AgentRoutingExecutableTarget,
        allowedProviders: Set<AgentProviderKind>,
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface
    ) -> (selected: Candidate, candidates: [Candidate])? {
        guard target.modelParameters.isEmpty, !Self.isPaidFast(target),
              let provider = AgentProviderKind(rawValue: target.agentRaw),
              let base = Self.baseModelRaw(target.modelRaw, provider: provider),
              let models = try? build(
                  allowedProviders: allowedProviders,
                  availability: availability,
                  surface: surface,
                  enforceChoiceLimit: false
              ),
              let classification = Self.classifyUsageTarget(baseModel: base, provider: provider, builtModels: models)
        else { return nil }

        let selectedKey = opaqueKey()
        let selected = Candidate(
            opaqueKey: selectedKey,
            utilityTier: classification.utilityTier,
            target: target,
            descriptor: .init(opaqueKey: selectedKey, roleLabels: [], targetDescription: "Local starting choice", rubricVersion: "local", rubric: ""),
            snapshotScope: models.first?.snapshotScope,
            profileIdentity: profileSnapshot.identity,
            usagePeerClass: classification.peerClass,
            usageModelAliases: classification.modelAliases,
            quotaPoolID: classification.quotaPoolID,
            quotaGroup: classification.quotaGroup
        )
        let effort = Self.effortRaw(target, provider: provider)
        // Cross-pool peer matching: compare against all comparable models on DIFFERENT quota pools
        // (supporting Codex <-> Claude <-> Antigravity Gemini <-> Antigravity 3P).
        let peers = models.filter {
            $0.usagePeerClass == classification.peerClass && $0.quotaPoolID != classification.quotaPoolID
        }.compactMap { model -> Candidate? in
            matchingEffortCandidate(for: model, requestedEffort: effort, availability: availability)
        }
        return (selected, [selected] + peers)
    }

    static func isPaidFast(_ target: AgentRoutingExecutableTarget) -> Bool {
        (target.agentRaw == AgentProviderKind.codexExec.rawValue && CodexModelSpecifier(raw: target.modelRaw).serviceTier != nil)
            || target.modelParameters.contains { $0.configID == "fast" && $0.valueRaw == "true" }
    }

    /// Capability floor for user-created primary sessions. Light and balanced classes (Luna, Haiku,
    /// Terra, Sonnet, Helium, Hydrogen) are never offered to the primary-session Model Router.
    static let primarySessionUsagePeerClasses: Set<String> = ["strong", "frontier"]

    static func effortRaw(_ target: AgentRoutingExecutableTarget, provider: AgentProviderKind) -> String? {
        switch provider {
        case .codexExec: target.reasoningEffortRaw ?? CodexModelSpecifier(raw: target.modelRaw).reasoningEffort?.rawValue
        case .claudeCode: target.reasoningEffortRaw ?? ClaudeModelSpecifier(raw: target.modelRaw).effortLevel?.rawValue
        case .antigravity: target.reasoningEffortRaw ?? AntigravityModelSpecifier(raw: target.modelRaw).effortRaw
        default: nil
        }
    }

    func hasAvailableTarget(
        allowedProviders: Set<AgentProviderKind>,
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general
    ) -> Bool {
        for provider in Self.curatedProviders where allowedProviders.contains(provider)
            && surface.allows(provider)
            && AgentModelCatalog.isAgentAvailable(provider, availability: availability)
        {
            let snapshot = capture(allowedProviders: [provider], availability: availability, surface: surface)
            if !Self.executableModels(in: snapshot).isEmpty { return true }
        }
        return false
    }

    /// Single-pass availability probe for status pills: checks the configured preferred provider
    /// first without eagerly enumerating model options for all other providers.
    func hasAvailableTarget(
        for scope: AgentTaskRoutingScope,
        configuration: AgentTaskRouterConfiguration,
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general
    ) -> Bool {
        let preferred = scope == .primarySession ? configuration.primaryProvider : configuration.subagentProvider
        if let preferred,
           Self.curatedProviders.contains(preferred),
           surface.allows(preferred),
           AgentModelCatalog.isAgentAvailable(preferred, availability: availability)
        {
            let snapshot = capture(allowedProviders: [preferred], availability: availability, surface: surface)
            if !Self.executableModels(in: snapshot).isEmpty {
                return true
            }
            if !AgentModelCatalog.options(for: preferred, availability: availability)
                .filter({ !$0.isPlaceholderDefault }).isEmpty
            {
                // Preferred provider is available (so `providers(for:)` narrows to `[preferred]`),
                // yet produced no executable routing targets.
                return false
            }
        }
        for provider in Self.curatedProviders where provider != preferred
            && surface.allows(provider)
            && AgentModelCatalog.isAgentAvailable(provider, availability: availability)
        {
            let snapshot = capture(allowedProviders: [provider], availability: availability, surface: surface)
            if !Self.executableModels(in: snapshot).isEmpty { return true }
        }
        return false
    }

    /// Saved scope intent narrows the executable frontier only while that provider is available.
    static func providers(
        for scope: AgentTaskRoutingScope,
        configuration: AgentTaskRouterConfiguration,
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general
    ) -> Set<AgentProviderKind> {
        let available = availableProviders(availability: availability, surface: surface)
        let preferred = scope == .primarySession ? configuration.primaryProvider : configuration.subagentProvider
        if let preferred, available.contains(preferred) { return [preferred] }
        return available
    }

    static func availableProviders(
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general,
        modelOptions: @escaping @MainActor (AgentProviderKind, AgentModelCatalog.AvailabilityContext) -> [AgentModelOption] = {
            AgentModelCatalog.options(for: $0, availability: $1)
        }
    ) -> Set<AgentProviderKind> {
        Set(curatedProviders.filter { provider in
            guard surface.allows(provider), AgentModelCatalog.isAgentAvailable(provider, availability: availability) else {
                return false
            }
            return !modelOptions(provider, availability).filter { !$0.isPlaceholderDefault }.isEmpty
        })
    }

    func modelFamilyAvailability(
        availability: AgentModelCatalog.AvailabilityContext,
        surface: AgentModelCatalog.AgentSelectionSurface = .general
    ) -> [ModelFamilyAvailability] {
        let snapshot = capture(
            allowedProviders: Set(Self.curatedProviders),
            availability: availability,
            surface: surface
        )
        return Self.familyDisplayOrderedDefinitions.compactMap { definition in
            // Avoid cluttering Settings with unavailable Antigravity tags when Antigravity isn't connected.
            if definition.provider == .antigravity, !availability.antigravityAvailable {
                return nil
            }
            let displayName = Self.familyDisplayName(for: definition)
            let providerAvailable = surface.allows(definition.provider)
                && AgentModelCatalog.isAgentAvailable(definition.provider, availability: availability)
            let model = providerAvailable
                ? Self.resolveModel(definition, from: snapshot.models.filter { $0.provider == definition.provider })
                : nil
            let reason: String? = if model != nil {
                nil
            } else if !providerAvailable {
                "\(definition.provider.displayName) not connected."
            } else {
                "\(definition.provider.displayName) does not advertise a supported \(displayName) model."
            }
            return .init(
                id: "\(definition.provider.rawValue):\(definition.modelClass)",
                displayName: displayName,
                provider: definition.provider,
                model: model,
                unavailableReason: reason
            )
        }
    }

    /// Strongest-first within each provider so that position bias in a finite-choice judge and
    /// any capacity truncation favor capable models. Main-session flagships lead.
    private static let modelDefinitions: [ModelDefinition] = [
        .init(
            provider: .codexExec,
            baseModelAliases: ["gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-sol", "gpt-5.6-sol", "gpt-5.6"],
            modelClass: "gpt-sol",
            preferredCodexFamily: "sol",
            rubric: "Sol is OpenAI's current flagship for complex coding and agentic work. Strong default for substantive primary work; its base capability avoids missed findings and retries."
        ),
        .init(
            provider: .codexExec,
            baseModelAliases: ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-astra"],
            modelClass: "gpt-6-astra",
            preferredCodexFamily: "astra",
            rubric: "Astra is OpenAI's most capable premium tier. Choose it for the hardest, highest-risk, or longest-horizon work where its extra capability justifies premium price."
        ),
        .init(
            provider: .codexExec,
            baseModelAliases: ["gpt-6.1-terra", "gpt-5.6-terra"],
            modelClass: "gpt-5.6-terra",
            preferredCodexFamily: "terra",
            rubric: "Terra is a previous-generation balanced tier, weaker than current flagships. Choose it only for clearly bounded, routine work; it is not cheaper than Sol."
        ),
        .init(
            provider: .codexExec,
            baseModelAliases: ["gpt-6-luna", "gpt-5.6-luna"],
            modelClass: "gpt-luna",
            preferredCodexFamily: "luna",
            rubric: "Luna is a light, high-volume tier meant for exploration and simple lookups. Not suitable for implementation, review, debugging, or multi-step agentic work. A short prompt does not make a task simple."
        ),
        .init(
            provider: .claudeCode,
            // The first advertised alias is the family's routed default. Opus 5.6 is last so it is
            // recognized when selected explicitly without displacing that default.
            baseModelAliases: ["claude-opus-5-5", "opus", "claude-opus-5", "claude-opus-5-6"],
            modelClass: "claude-opus",
            rubric: "Opus is Anthropic's recommended flagship for long-running agentic coding and knowledge work. Strong default for substantive primary work; its base capability avoids missed findings and retries."
        ),
        .init(
            provider: .claudeCode,
            baseModelAliases: ["claude-fable-5-2", "fable", "claude-fable-5-1", "claude-fable-5"],
            modelClass: "claude-fable",
            rubric: "Fable is Anthropic's most capable premium tier. Choose it for the hardest, highest-risk, or longest-horizon work where its extra capability justifies premium price."
        ),
        .init(
            provider: .claudeCode,
            baseModelAliases: ["claude-sonnet-5-5", "claude-sonnet-5", "sonnet", "claude-sonnet-5-6"],
            modelClass: "claude-sonnet",
            rubric: "Sonnet is a balanced tier below the flagships. Choose it only for clearly bounded, routine work with a clear reliability margin."
        ),
        .init(
            provider: .claudeCode,
            baseModelAliases: ["claude-haiku-4-5-20251001", "claude-haiku-4-5", "haiku", "claude-haiku-5-5"],
            modelClass: "claude-haiku",
            rubric: "Haiku is a light, fast tier meant for exploration and simple lookups. Not suitable for implementation, review, debugging, or multi-step agentic work. A short prompt does not make a task simple."
        ),
        .init(
            provider: .antigravity,
            baseModelAliases: ["gemini-4-neon"],
            modelClass: "antigravity-neon",
            quotaGroup: "gemini",
            rubric: "Gemini Neon is Google Antigravity's flagship Gemini reasoning tier for complex coding, review, and agentic work."
        ),
        .init(
            provider: .antigravity,
            baseModelAliases: ["gemini-4-carbon"],
            modelClass: "antigravity-carbon",
            quotaGroup: "gemini",
            rubric: "Gemini Carbon is Google Antigravity's frontier Gemini tier for the hardest, highest-risk, or longest-horizon work."
        ),
        .init(
            provider: .antigravity,
            baseModelAliases: ["gemini-helium"],
            modelClass: "antigravity-helium",
            quotaGroup: "gemini",
            rubric: "Gemini Helium is Google Antigravity's fast, high-efficiency balanced tier for bounded coding and parallel execution."
        ),
        .init(
            provider: .antigravity,
            baseModelAliases: ["gemini-4-hydrogen"],
            modelClass: "antigravity-hydrogen",
            quotaGroup: "gemini",
            rubric: "Gemini Hydrogen is Google Antigravity's lightweight tier for exploration and simple lookups."
        ),
        .init(
            provider: .antigravity,
            baseModelAliases: ["claude-opus-5-5", "claude-opus-5-6"],
            modelClass: "antigravity-claude-opus",
            quotaGroup: "3p",
            rubric: "Claude Opus on Antigravity is a flagship model billed against Antigravity's third-party quota pool."
        ),
        .init(
            provider: .antigravity,
            baseModelAliases: ["claude-sonnet-5-5", "claude-sonnet-5-6"],
            modelClass: "antigravity-claude-sonnet",
            quotaGroup: "3p",
            rubric: "Claude Sonnet on Antigravity is a balanced model billed against Antigravity's third-party quota pool."
        )
    ]

    /// Settings list families lightest-first; router candidate order is independent of this.
    private static let familyDisplayOrder = [
        "gpt-luna", "gpt-5.6-terra", "gpt-sol", "gpt-6-astra",
        "claude-haiku", "claude-sonnet", "claude-opus", "claude-fable",
        "antigravity-hydrogen", "antigravity-helium", "antigravity-neon", "antigravity-carbon",
        "antigravity-claude-sonnet", "antigravity-claude-opus"
    ]

    private static var familyDisplayOrderedDefinitions: [ModelDefinition] {
        modelDefinitions.sorted {
            (familyDisplayOrder.firstIndex(of: $0.modelClass) ?? .max) < (familyDisplayOrder.firstIndex(of: $1.modelClass) ?? .max)
        }
    }

    static let curatedProviders: [AgentProviderKind] = [.codexExec, .claudeCode, .antigravity]

    private static func familyDisplayName(for definition: ModelDefinition) -> String {
        switch definition.modelClass {
        case "antigravity-claude-opus": "Opus (3P)"
        case "antigravity-claude-sonnet": "Sonnet (3P)"
        default:
            definition.modelClass.split(separator: "-").last.map(String.init)?.capitalized
                ?? definition.modelClass.capitalized
        }
    }

    private struct UsageClassification {
        let utilityTier: String
        let peerClass: String
        let modelAliases: Set<String>
        let quotaPoolID: String
        let quotaGroup: String?
    }

    /// Classifies any starting model (including newer versions like `gpt-6.3-astra`, `gpt-6.1-terra`,
    /// `opus[1m]`, `claude-sonnet-5-6`, or discovered Antigravity models) into its peer class and quota pool.
    private static func classifyUsageTarget(
        baseModel: String,
        provider: AgentProviderKind,
        builtModels: [Candidate]
    ) -> UsageClassification? {
        let normalizedBase = normalizeFamilyBase(baseModel, provider: provider)
        if let definition = modelDefinitions.first(where: { definition in
            definition.provider == provider && (
                definition.baseModelAliases.contains(where: { $0.caseInsensitiveCompare(normalizedBase) == .orderedSame })
                    || builtModels.contains {
                        $0.target.agentRaw == provider.rawValue
                            && $0.target.modelRaw.caseInsensitiveCompare(baseModel) == .orderedSame
                            && $0.usagePeerClass == definition.usagePeerClass
                            && $0.quotaGroup == definition.quotaGroup
                    }
            )
        }), let peerClass = definition.usagePeerClass {
            let aliases = Set([baseModel, normalizedBase] + (provider == .claudeCode ? definition.baseModelAliases.filter { ["opus", "sonnet", "haiku", "fable"].contains($0) } : []))
            return UsageClassification(
                utilityTier: definition.modelClass,
                peerClass: peerClass,
                modelAliases: aliases,
                quotaPoolID: definition.quotaPoolID,
                quotaGroup: definition.quotaGroup
            )
        }

        let lowered = normalizedBase.lowercased()
        switch provider {
        case .codexExec:
            func isFamily(_ family: String) -> Bool {
                AgentModelCatalog.codexVersionComponents(baseModel: lowered, family: family) != nil
            }
            if isFamily("astra") {
                return .init(utilityTier: "gpt-6-astra", peerClass: "frontier", modelAliases: [baseModel], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            if isFamily("sol") || lowered == "gpt-5.4" {
                return .init(utilityTier: "gpt-sol", peerClass: "strong", modelAliases: [baseModel], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            if isFamily("terra") {
                return .init(utilityTier: "gpt-5.6-terra", peerClass: "balanced", modelAliases: [baseModel], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            if isFamily("luna") || isFamily("mini") {
                return .init(utilityTier: "gpt-luna", peerClass: "light", modelAliases: [baseModel], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            return nil

        case .claudeCode:
            guard let family = ModelCatalogSemantics.claudeFamily(of: lowered) else { return nil }
            if family == "fable" || family == "mythos" {
                return .init(utilityTier: "claude-fable", peerClass: "frontier", modelAliases: [baseModel, "fable"], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            if family == "opus" {
                return .init(utilityTier: "claude-opus", peerClass: "strong", modelAliases: [baseModel, "opus"], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            if family == "sonnet" {
                return .init(utilityTier: "claude-sonnet", peerClass: "balanced", modelAliases: [baseModel, "sonnet"], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            if family == "haiku" {
                return .init(utilityTier: "claude-haiku", peerClass: "light", modelAliases: [baseModel, "haiku"], quotaPoolID: provider.rawValue, quotaGroup: nil)
            }
            return nil

        case .antigravity:
            let spec = AntigravityModelSpecifier(raw: baseModel)
            guard let peerClass = spec.usagePeerClass, let poolID = spec.quotaPoolID else { return nil }
            return .init(
                utilityTier: "antigravity-\(peerClass)",
                peerClass: peerClass,
                modelAliases: [baseModel],
                quotaPoolID: poolID,
                quotaGroup: spec.quotaGroup
            )

        default:
            return nil
        }
    }

    private static func normalizeFamilyBase(_ base: String, provider: AgentProviderKind) -> String {
        guard provider == .claudeCode else { return base }
        if base.lowercased().hasSuffix("[1m]") {
            return String(base.dropLast(4))
        }
        return base
    }

    private static func executableModels(
        in snapshot: RoutingExecutionMetadataSnapshot
    ) -> [(ModelDefinition, RoutingExecutionModelMetadata)] {
        modelDefinitions.compactMap { definition in
            let provider = definition.provider
            guard snapshot.scope.allowedProviders.contains(provider),
                  snapshot.scope.surface.allows(provider),
                  AgentModelCatalog.isAgentAvailable(provider, availability: snapshot.scope.availability),
                  let model = resolveModel(
                      definition,
                      from: snapshot.models.filter { $0.provider == provider }
                  )
            else { return nil }
            return (definition, model)
        }
    }

    private static func resolveModel(
        _ definition: ModelDefinition,
        from models: [RoutingExecutionModelMetadata]
    ) -> RoutingExecutionModelMetadata? {
        let providerModels = models.filter { model in
            guard model.provider == definition.provider else { return false }
            if definition.provider == .antigravity {
                return true
            }
            return baseModelRaw(model.baseModelRaw, provider: definition.provider) == model.baseModelRaw
        }
        if let family = definition.preferredCodexFamily {
            let options = providerModels.map { model in
                AgentModelOption(
                    rawValue: model.baseModelRaw,
                    displayName: model.displayName,
                    description: nil,
                    isPlaceholderDefault: false,
                    isProviderDefault: model.isProviderDefault
                )
            }
            if let preferred = AgentModelCatalog.preferredCodexFamilyOption(family, from: options),
               let model = providerModels.first(where: { $0.baseModelRaw == preferred.rawValue })
            { return model }
        }
        if let exact = definition.baseModelAliases.lazy.compactMap({ alias in
            providerModels.first { model in
                model.baseModelRaw.caseInsensitiveCompare(alias) == .orderedSame
            }
        }).first {
            return exact
        }
        // Prefix fallback for dynamically discovered Antigravity versions (e.g. future gemini-4.5-neon).
        if definition.provider == .antigravity, let targetPeer = definition.usagePeerClass {
            return providerModels.first { model in
                let spec = AntigravityModelSpecifier(raw: model.baseModelRaw)
                return spec.usagePeerClass == targetPeer && spec.quotaGroup == definition.quotaGroup
            }
        }
        return nil
    }

    static func baseModelRaw(_ raw: String, provider: AgentProviderKind) -> String? {
        switch provider {
        case .codexExec: CodexModelSpecifier(raw: raw).baseModel
        case .claudeCode: ClaudeModelSpecifier(raw: raw).baseModel
        case .antigravity: AntigravityModelSpecifier(raw: raw).baseModel
        default: nil
        }
    }

    private static func modelDescription(
        _ model: RoutingExecutionModelMetadata,
        profile: ResolvedRoutingProfile,
        snapshotDate: String,
        roleDefaults: [RoleDefaultReference]
    ) -> String {
        let references = if roleDefaults.isEmpty {
            ""
        } else {
            " Agent Models references: \(roleDefaultLabels(roleDefaults)). These are context about the user's established setup, not constraints or automatic choices."
        }
        return "Provider: \(model.provider.displayName); base model: \(model.displayName). \(profile.description(snapshotDate: snapshotDate))\(references)"
    }

    private static func roleDefaultLabels(_ references: [RoleDefaultReference]) -> String {
        references.map { reference in
            let source = reference.isUserOverride ? "user-set" : "recommended"
            return "\(reference.roleLabel) (\(source))"
        }.joined(separator: ", ")
    }
}
