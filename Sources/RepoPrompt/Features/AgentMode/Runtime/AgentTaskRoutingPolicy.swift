import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Exact settings and availability inputs for the existing model/effort decision policy.
/// Presentation and independent Agent hosts can both use it without a selected tab.
@MainActor
struct AgentTaskRoutingPolicy {
    let modelRouterSettingsStore: GlobalSettingsStore
    let modelRouterRuntime: AgentTaskRouterRuntime?
    let availability: @MainActor () -> AgentModelCatalog.AvailabilityContext
    let workspaceID: @MainActor () -> UUID?

    private var modelRouterAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        availability()
    }

    enum GlobalModelRoutingError: LocalizedError {
        case unavailable
        case noTargets
        case failed
        case cancelled
        case stale

        var errorDescription: String? {
            switch self {
            case .unavailable: "Model Router is enabled but its routing service is unavailable."
            case .noTargets: "Model Router has no available targets for this session type."
            case .failed: "Model Router could not choose a target."
            case .cancelled: "Model routing was cancelled."
            case .stale: "The Model Router policy changed while the request was in progress."
            }
        }
    }

    struct StagedTaskRoutingResult {
        let candidates: [AgentTaskRoutingCandidateBuilder.Candidate]
        let outcome: DecisionOutcome
        var judgmentRequested = false
        var effortFallback = false
        var usageBalancingReason: String?

        /// A discarded choice must never be reported as an applied target.
        var fallbackAudit: AgentAutomationTurnAudit.Feature {
            .init(
                configured: true,
                eligible: true,
                judgmentRequested: judgmentRequested,
                decision: .fallback,
                fallbackApplied: true
            )
        }

        func selectedAudit(for target: AgentRoutingExecutableTarget) -> AgentAutomationTurnAudit.Feature {
            .init(
                configured: true,
                eligible: true,
                judgmentRequested: judgmentRequested,
                decision: .selected,
                chosenModelRaw: target.modelRaw,
                chosenEffortRaw: target.reasoningEffortRaw,
                fallbackApplied: effortFallback,
                usageBalancingReason: usageBalancingReason,
                usageBalancingProviderRaw: usageBalancingReason == nil ? nil : target.agentRaw
            )
        }
    }

    struct SubagentRoutingDecision: Equatable {
        let target: AgentRoutingExecutableTarget
        /// True only when Model Router itself selected the target/effort; false when standalone
        /// Usage Balancing swapped a peer (so Auto Effort remains eligible to choose effort).
        let routedByModelRouter: Bool
        let usageBalancingReason: String?
    }

    func routeSubagentDecisionIfEnabled(
        task: String,
        surface: AgentModelCatalog.AgentSelectionSurface,
        baseline: AgentRoutingExecutableTarget? = nil,
        allowUsageBalance: Bool = true
    ) async throws -> SubagentRoutingDecision? {
        let configuration = modelRouterSettingsStore.modelRouterConfiguration()
        let fallback = { [self] () -> SubagentRoutingDecision? in
            guard allowUsageBalance, let baseline,
                  let decision = localUsageDecision(basedOn: baseline, scope: .subagent, surface: surface)
            else { return nil }
            return SubagentRoutingDecision(
                target: decision.candidate.target,
                routedByModelRouter: false,
                usageBalancingReason: decision.reason
            )
        }
        guard configuration.enabled else { return fallback() }
        guard let runtime = modelRouterRuntime,
              configuration.validity == .valid,
              let backendID = configuration.selectedBackendID,
              runtime.isBackendReady(backendID)
        else { return fallback() }
        let result = await routeModelThenEffort(
            requestID: UUID(),
            text: task,
            scope: .subagent,
            surface: surface,
            providers: AgentTaskRoutingCandidateBuilder.providers(
                for: .subagent, configuration: configuration, availability: modelRouterAvailabilityContext, surface: surface
            ),
            configuration: configuration,
            backendID: backendID,
            runtime: runtime,
            allowUsageBalance: allowUsageBalance
        )
        guard modelRouterConfigurationIsCurrent(configuration, backendID: backendID) else {
            throw GlobalModelRoutingError.stale
        }
        switch result.outcome {
        case let .selected(opaqueKey, _):
            guard let selected = result.candidates.only(where: { $0.opaqueKey == opaqueKey }),
                  routingCandidateIsCurrent(selected),
                  result.usageBalancingReason == nil
                  || modelRouterSettingsStore.usageBalancingConfiguration() == configuration.usageBalancing
            else { return nil }
            return SubagentRoutingDecision(
                target: selected.target,
                routedByModelRouter: true,
                usageBalancingReason: result.usageBalancingReason
            )
        case .cancelled:
            throw GlobalModelRoutingError.cancelled
        case .abstained, .failed:
            return fallback()
        }
    }

    func routeSubagentTargetIfEnabled(
        task: String,
        surface: AgentModelCatalog.AgentSelectionSurface,
        baseline: AgentRoutingExecutableTarget? = nil,
        allowUsageBalance: Bool = true
    ) async throws -> AgentRoutingExecutableTarget? {
        try await routeSubagentDecisionIfEnabled(
            task: task,
            surface: surface,
            baseline: baseline,
            allowUsageBalance: allowUsageBalance
        )?.target
    }

    /// Model-stage picks below this service-reported confidence fall back locally.
    static let minimumModelRouteConfidence = 0.4

    func routeModelThenEffort(
        requestID: UUID,
        text: String,
        scope: AgentTaskRoutingScope,
        surface: AgentModelCatalog.AgentSelectionSurface,
        providers: Set<AgentProviderKind>,
        configuration: AgentTaskRouterConfiguration,
        backendID: DecisionServiceID,
        runtime: AgentTaskRouterRuntime,
        allowUsageBalance: Bool = true,
        capturedSnapshot: RoutingExecutionMetadataSnapshot? = nil,
        capturedRoleDefaults: [AgentTaskRoutingCandidateBuilder.RoleDefaultReference]? = nil,
        balanceObserver: ((AgentTaskRoutingCandidateBuilder.Candidate, [AgentTaskRoutingCandidateBuilder.Candidate], AgentRoutingExecutableTarget) -> Void)? = nil
    ) async -> StagedTaskRoutingResult {
        let builder = AgentTaskRoutingCandidateBuilder()
        let snapshot = capturedSnapshot ?? builder.capture(
            allowedProviders: providers,
            availability: modelRouterAvailabilityContext,
            surface: surface
        )
        guard let registration = await runtime.registry.registration(for: backendID),
              let builtModels = try? builder.build(
                  snapshot: snapshot,
                  roleDefaults: capturedRoleDefaults ?? agentModelRoleDefaultReferences(),
                  maximumChoices: registration.capabilities.finiteChoice.maximumChoices,
                  usagePeerClasses: scope == .primarySession ? AgentTaskRoutingCandidateBuilder.primarySessionUsagePeerClasses : nil
              ), !builtModels.isEmpty
        else {
            return StagedTaskRoutingResult(
                candidates: [],
                outcome: .failed(category: .invalidRequest, retryable: false, evidence: nil)
            )
        }

        var models = builtModels
        var unbalancedModel: AgentTaskRoutingCandidateBuilder.Candidate?
        var usageBalancingReason: String?
        // Critical usage narrows the provider pools outright: blocked/near-limit pools are
        // excluded and a dominant pool is prioritized, skipping the decision service when one model remains.
        let usageOverride = allowUsageBalance ? runtime.usageBalancer?.routerOverride(candidates: builtModels, configuration: configuration, scope: scope) : nil
        if let usageOverride {
            models = usageOverride.candidates
            usageBalancingReason = usageOverride.reason
        }
        let firstModel = models[0]
        var selectedModel: AgentTaskRoutingCandidateBuilder.Candidate
        var modelEvidence: DecisionEvidence?
        var judgmentRequested = false
        if models.count == 1 {
            selectedModel = firstModel
        } else {
            guard let modelRequest = try? ModelRouterDecisionPolicy().build(
                requestID: requestID,
                task: text,
                scope: scope,
                stage: .model,
                directive: configuration.customInstructions,
                candidates: models,
                capabilities: registration.capabilities
            ) else {
                return StagedTaskRoutingResult(
                    candidates: models,
                    outcome: .failed(category: .invalidRequest, retryable: false, evidence: nil)
                )
            }
            judgmentRequested = true
            let modelOutcome = await runtime.coordinator.decide(
                serviceID: backendID, request: modelRequest, consumerRevision: configuration.revision
            )
            guard case let .selected(modelKey, evidence) = modelOutcome,
                  let match = models.only(where: { $0.opaqueKey == modelKey })
            else { return StagedTaskRoutingResult(candidates: models, outcome: modelOutcome, judgmentRequested: true) }
            // A low-confidence advisory pick is not trusted; keep the local selection instead.
            if let confidence = evidence?.confidence, confidence < Self.minimumModelRouteConfidence {
                return StagedTaskRoutingResult(
                    candidates: models,
                    outcome: .abstained(reasonCode: "low_confidence", evidence: evidence),
                    judgmentRequested: true
                )
            }
            selectedModel = match
            unbalancedModel = match
            modelEvidence = evidence
            if usageOverride == nil, allowUsageBalance, configuration.usageBalancing.enabled, !Task.isCancelled,
               modelRouterConfigurationIsCurrent(configuration, backendID: backendID), let advisor = runtime.usageBalancer
            {
                let decision = advisor.choose(selected: match, candidates: models, evidence: evidence, configuration: configuration)
                selectedModel = decision.candidate
                usageBalancingReason = decision.reason
                advisor.recordDecision(from: match.target, to: decision.candidate.target, reason: decision.reason)
            }
        }
        if let usageOverride {
            runtime.usageBalancer?.recordDecision(
                from: builtModels[0].target,
                to: selectedModel.target,
                reason: usageOverride.reason
            )
        }

        // Pass the full pre-narrowed candidate universe so speculative replay can detect
        // override changes across previously excluded pools.
        balanceObserver?(unbalancedModel ?? selectedModel, builtModels, selectedModel.target)
        guard !Task.isCancelled else {
            return StagedTaskRoutingResult(candidates: models, outcome: .cancelled, judgmentRequested: judgmentRequested)
        }
        let modelFallback = StagedTaskRoutingResult(
            candidates: models,
            outcome: .selected(opaqueKey: selectedModel.opaqueKey, evidence: modelEvidence),
            judgmentRequested: judgmentRequested,
            effortFallback: true,
            usageBalancingReason: usageBalancingReason
        )
        guard let efforts = try? builder.buildEfforts(
            for: selectedModel,
            snapshot: snapshot,
            allowPaidFast: configuration.allowPaidFastRouting,
            maximumChoices: registration.capabilities.finiteChoice.maximumChoices
        ), let firstEffort = efforts.first else {
            return modelFallback
        }
        guard efforts.count > 1 else {
            return StagedTaskRoutingResult(
                candidates: efforts,
                outcome: .selected(opaqueKey: firstEffort.opaqueKey, evidence: nil),
                judgmentRequested: judgmentRequested,
                usageBalancingReason: usageBalancingReason
            )
        }
        guard let effortRequest = try? ModelRouterDecisionPolicy().build(
            requestID: requestID,
            task: text,
            scope: scope,
            stage: .effort,
            directive: configuration.customInstructions,
            candidates: efforts,
            capabilities: registration.capabilities
        ) else {
            return modelFallback
        }
        judgmentRequested = true
        let effortOutcome = await runtime.coordinator.decide(
            serviceID: backendID, request: effortRequest, consumerRevision: configuration.revision
        )
        switch effortOutcome {
        case let .selected(key, _):
            guard let target = efforts.only(where: { $0.opaqueKey == key })?.target,
                  configuration.allowPaidFastRouting || !AgentTaskRoutingCandidateBuilder.isPaidFast(target) else { return modelFallback }
            return StagedTaskRoutingResult(candidates: efforts, outcome: effortOutcome, judgmentRequested: true, usageBalancingReason: usageBalancingReason)
        case .cancelled:
            return StagedTaskRoutingResult(candidates: models, outcome: .cancelled, judgmentRequested: judgmentRequested)
        case .abstained, .failed:
            return StagedTaskRoutingResult(
                candidates: modelFallback.candidates,
                outcome: modelFallback.outcome,
                judgmentRequested: true,
                effortFallback: true,
                usageBalancingReason: usageBalancingReason
            )
        }
    }

    func modelRouterConfigurationIsCurrent(
        _ configuration: AgentTaskRouterConfiguration,
        backendID: DecisionServiceID
    ) -> Bool {
        let current = modelRouterSettingsStore.modelRouterConfiguration()
        return current.enabled
            && current.revision == configuration.revision
            && current.selectedBackendID == backendID
    }

    func agentModelRoleDefaultReferences() -> [AgentTaskRoutingCandidateBuilder.RoleDefaultReference] {
        MCPAgentRoleDefaultsService.resolutions(
            availability: modelRouterAvailabilityContext,
            workspaceID: workspaceID()
        ).map { resolution in
            AgentTaskRoutingCandidateBuilder.RoleDefaultReference(
                roleLabel: resolution.roleLabel,
                provider: resolution.effective.agent,
                modelRaw: resolution.effective.modelRaw,
                isUserOverride: resolution.hasStoredOverride
            )
        }
    }

    func routingCandidateIsCurrent(_ candidate: AgentTaskRoutingCandidateBuilder.Candidate) -> Bool {
        guard let scope = candidate.snapshotScope,
              candidate.profileIdentity == RoutingModelProfileSnapshot.bundled.identity
        else { return false }
        let current = AgentTaskRoutingCandidateBuilder().capture(
            allowedProviders: scope.allowedProviders,
            availability: modelRouterAvailabilityContext,
            surface: scope.surface
        )
        return current.scope == scope && current.contains(candidate.target)
    }

    /// Standalone usage balancing: starts from the user's or role's model and shifts to a healthier
    /// comparable peer on another quota pool (Codex, Claude, Antigravity Gemini, Antigravity 3P)
    /// without requiring Model Router or any external decision service.
    func localUsageDecision(
        basedOn target: AgentRoutingExecutableTarget,
        scope: AgentTaskRoutingScope,
        surface: AgentModelCatalog.AgentSelectionSurface
    ) -> AgentUsageBalancer.Decision? {
        let configuration = modelRouterSettingsStore.modelRouterConfiguration()
        guard configuration.usageBalancing.enabled, let advisor = modelRouterRuntime?.usageBalancer else { return nil }
        let availability = scope == .subagent
            ? modelRouterAvailabilityContext.filteredForRecommendationProviders(modelRouterSettingsStore.globalRecommendationProviderFilter())
            : modelRouterAvailabilityContext
        let allowed = AgentTaskRoutingCandidateBuilder.providers(
            for: scope,
            configuration: configuration,
            availability: availability,
            surface: surface
        )
        let builder = AgentTaskRoutingCandidateBuilder()
        guard let input = builder.usageCandidates(basedOn: target, allowedProviders: allowed, availability: availability, surface: surface) else {
            return nil
        }
        let startingProvider = AgentProviderKind(rawValue: target.agentRaw)
        let startingEffort = startingProvider.flatMap { AgentTaskRoutingCandidateBuilder.effortRaw(target, provider: $0) }
        let startingPoolID = input.selected.quotaPoolID

        // Critical usage override (when enabled): allows shifting off an unknown or limited starting
        // pool onto a single dominant healthy pool while preserving effort and NEVER mutating a
        // model that is already in that winning pool (or an unmapped specialized model).
        if configuration.usageBalancing.overridesRouter,
           let models = try? builder.build(
               allowedProviders: allowed,
               availability: availability,
               surface: surface,
               enforceChoiceLimit: false
           ),
           let forced = advisor.routerOverride(candidates: models, configuration: configuration, scope: scope, selected: input.selected)
        {
            let winningPools = Set(forced.candidates.map(\.quotaPoolID))
            if winningPools.count == 1 {
                // Already on the single dominant pool: keep the user's exact model untouched.
                if winningPools.contains(startingPoolID) {
                    advisor.recordDecision(from: target, to: target, reason: nil)
                    return nil
                }
                // Eliminate candidates that cannot honor explicit effort before choosing a tier.
                let matches = forced.candidates.compactMap {
                    builder.matchingEffortCandidate(for: $0, requestedEffort: startingEffort, availability: availability)
                }
                if let effortMatched = matches.first(where: { $0.usagePeerClass == input.selected.usagePeerClass })
                    ?? matches.first(where: { $0.usagePeerClass == "strong" })
                    ?? matches.first
                {
                    advisor.recordDecision(from: target, to: effortMatched.target, reason: forced.reason)
                    return AgentUsageBalancer.Decision(candidate: effortMatched, reason: forced.reason)
                }
            }
        }

        let decision = advisor.choose(selected: input.selected, candidates: input.candidates, evidence: nil, configuration: configuration)
        advisor.recordDecision(from: target, to: decision.candidate.target, reason: decision.reason)
        return decision.reason == nil ? nil : decision
    }
}

private extension Collection {
    func only(where predicate: (Element) throws -> Bool) rethrows -> Element? {
        var match: Element?
        for element in self where try predicate(element) {
            guard match == nil else { return nil }
            match = element
        }
        return match
    }
}
