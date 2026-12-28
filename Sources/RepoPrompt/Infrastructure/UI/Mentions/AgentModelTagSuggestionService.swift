import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime

/// Shared scored suggestion wrapper used to rank and merge model mentions with workspace file mentions.
struct ScoredMentionSuggestion {
    let suggestion: MentionSuggestion
    let score: Int32
    let tieBreakerOrder: Int
}

/// Centralized, easy-to-adjust configuration for `@` model mentions and model/file blending.
///
/// Adjust source toggles, scoring tiers, or compact/expanded blending caps here without
/// touching the search loop or UI wiring.
struct AgentModelTagPolicy: Equatable {
    typealias ScoringWeights = ModelMentionSearch.ScoringWeights

    /// Include connected Agent Mode CLI providers (Claude Code, Codex, Grok Build, Cursor, OpenCode, etc.).
    var includeAgentModeModels: Bool = true
    /// Include available direct Oracle/API models (OpenAI, Anthropic, Gemini, OpenRouter, etc.).
    var includeOracleAPIModels: Bool = true
    /// Expand Claude effort variants (e.g. Low/Medium/High/Max) in `@` suggestions.
    var includeClaudeEffortVariants: Bool = false
    /// Include placeholder "Default" entries when a provider already advertises concrete models.
    var includePlaceholderDefaults: Bool = false
    /// When `false`, bare `@` preserves the existing selected-files picker behavior.
    var includeModelsOnEmptyQuery: Bool = false
    /// Minimum query length before model suggestions are evaluated (when `includeModelsOnEmptyQuery` is `false`).
    var minimumQueryLength: Int = 1
    /// When `true`, an exact filename match (score >= 1000) ranks ahead of model matches.
    var exactFileBeatsModel: Bool = true
    /// Minimum model score considered a strong match that should lead non-exact file matches.
    var strongModelThreshold: Int32 = 800
    /// In compact picker mode (`maxResults <= 6`), max leading models when strong files also match.
    var maxModelsBeforeFilesInCompactMode: Int = 3
    /// In expanded picker mode (`maxResults > 6`), max leading models when files also match.
    var maxModelsBeforeFilesInExpandedMode: Int = 8
    /// File score threshold considered a strong file match for compact-mode slot sharing.
    var strongFileThreshold: Int32 = 850
    var weights: ScoringWeights = .init()

    static let `default` = AgentModelTagPolicy()
}

/// Presentation and routing values captured from the live model pickers.
struct AgentModelTagCandidate: Equatable {
    enum Source: Equatable {
        case agentProvider(AgentProviderKind)
        case oracleAPI(AIProviderType)

        var isAgentProvider: Bool {
            if case .agentProvider = self { return true }
            return false
        }
    }

    let compoundID: String
    let displayName: String
    let providerDisplayName: String
    let providerID: String
    let modelRaw: String
    let iconSystemName: String
    let source: Source
    let isProviderDefault: Bool
    let isActiveProvider: Bool
    let catalogOrder: Int

    init(
        compoundID: String,
        displayName: String,
        providerDisplayName: String,
        providerID: String,
        modelRaw: String,
        iconSystemName: String,
        source: Source,
        isProviderDefault: Bool = false,
        isActiveProvider: Bool = false,
        catalogOrder: Int = 0
    ) {
        self.compoundID = compoundID
        self.displayName = displayName
        self.providerDisplayName = providerDisplayName
        self.providerID = providerID
        self.modelRaw = modelRaw
        self.iconSystemName = iconSystemName
        self.source = source
        self.isProviderDefault = isProviderDefault
        self.isActiveProvider = isActiveProvider
        self.catalogOrder = catalogOrder
    }

    var searchInput: ModelMentionSearch.Input {
        .init(
            compoundID: compoundID, displayName: displayName, providerDisplayName: providerDisplayName,
            providerID: providerID, modelRaw: modelRaw, isAgentProvider: source.isAgentProvider,
            isProviderDefault: isProviderDefault, isActiveProvider: isActiveProvider, catalogOrder: catalogOrder
        )
    }

    func makeSuggestion() -> MentionSuggestion {
        MentionSuggestion(
            displayName: displayName,
            relativePath: compoundID,
            kind: .model,
            subtitle: providerDisplayName,
            commitDisplayText: compoundID,
            iconSystemName: iconSystemName
        )
    }
}

/// Builds a pure in-memory snapshot of taggable models without triggering CLI/network/disk probes.
@MainActor
enum AgentModelTagSnapshotBuilder {
    static func buildCandidates(
        availableAgents: [AgentProviderKind],
        selectedAgent: AgentProviderKind?,
        modelOptions: (_ agent: AgentProviderKind, _ includeClaudeEffortVariants: Bool) -> [AgentModelOption],
        oracleModels: [AIModel],
        isOracleModelAvailable: (AIModel) -> Bool,
        policy: AgentModelTagPolicy = .default
    ) -> [AgentModelTagCandidate] {
        var candidates: [AgentModelTagCandidate] = []
        var seenCompoundIDs = Set<String>()
        var order = 0

        if policy.includeAgentModeModels {
            for agent in availableAgents {
                let rawOptions = modelOptions(agent, policy.includeClaudeEffortVariants)
                let concreteOptions = rawOptions.filter { !$0.isPlaceholderDefault }
                let options: [AgentModelOption] = if policy.includePlaceholderDefaults || concreteOptions.isEmpty {
                    rawOptions
                } else {
                    concreteOptions
                }

                let providerID = agent.rawValue
                let providerDisplayName = agent.displayName
                let iconName = agent.iconName
                let isActive = selectedAgent == agent

                for option in options {
                    let trimmedModel = option.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedModel.isEmpty, trimmedModel == option.rawValue else { continue }
                    let compoundID = AgentModelSelectionID(agentRaw: providerID, modelRaw: trimmedModel).rawValue
                    guard ModelMentionToken.isRepresentable(compoundID), seenCompoundIDs.insert(compoundID).inserted else { continue }

                    candidates.append(
                        AgentModelTagCandidate(
                            compoundID: compoundID,
                            displayName: option.displayName,
                            providerDisplayName: providerDisplayName,
                            providerID: providerID,
                            modelRaw: trimmedModel,
                            iconSystemName: iconName,
                            source: .agentProvider(agent),
                            isProviderDefault: option.isDefault,
                            isActiveProvider: isActive,
                            catalogOrder: order
                        )
                    )
                    order += 1
                }
            }
        }

        if policy.includeOracleAPIModels {
            for model in oracleModels {
                guard !Self.isCLIAgentProvider(model.providerType) else { continue }
                guard isOracleModelAvailable(model) else { continue }
                let trimmedRaw = model.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedRaw.isEmpty, trimmedRaw == model.rawValue, trimmedRaw != "unknown_model" else { continue }

                let providerID = Self.oracleProviderID(for: model)
                let compoundID = "\(providerID):\(trimmedRaw)"
                guard ModelMentionToken.isRepresentable(compoundID), seenCompoundIDs.insert(compoundID).inserted else { continue }

                let providerDisplayName = Self.oracleProviderDisplayName(for: model)
                candidates.append(
                    AgentModelTagCandidate(
                        compoundID: compoundID,
                        displayName: model.displayName,
                        providerDisplayName: providerDisplayName,
                        providerID: providerID,
                        modelRaw: trimmedRaw,
                        iconSystemName: Self.oracleProviderIconName(for: model.providerType),
                        source: .oracleAPI(model.providerType),
                        isProviderDefault: false,
                        isActiveProvider: false,
                        catalogOrder: order
                    )
                )
                order += 1
            }
        }

        return candidates
    }

    static func isCLIAgentProvider(_ providerType: AIProviderType) -> Bool {
        switch providerType {
        case .claudeCode, .codex, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            true
        case .anthropic, .openAI, .ollama, .azure, .openRouter, .gemini, .deepseek, .customProvider, .fireworks, .grok, .groq, .zAI:
            false
        }
    }

    static func oracleProviderID(for model: AIModel) -> String {
        switch model.providerType {
        case .anthropic: "anthropic"
        case .openAI: "openAI"
        case .ollama: "ollama"
        case .azure: "azure"
        case .openRouter: "openRouter"
        case .gemini: "gemini"
        case .deepseek: "deepseek"
        case .customProvider: "customProvider"
        case .fireworks: "fireworks"
        case .grok: "grok"
        case .groq: "groq"
        case .zAI: "zAI"
        case .claudeCode: "claudeCode"
        case .codex: "codex"
        case .openCode: "openCode"
        case .cursor: "cursor"
        case .grokBuild: "grokBuild"
        case .antigravity: "antigravity"
        case .devin: "devin"
        }
    }

    static func oracleProviderDisplayName(for model: AIModel) -> String {
        if case let .customProvider(_, provider, _) = model {
            let trimmed = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return AIProviderType.displayName(for: model.providerType)
    }

    static func oracleProviderIconName(for providerType: AIProviderType) -> String {
        switch providerType {
        case .ollama:
            "desktopcomputer"
        case .openRouter, .azure, .customProvider:
            "globe"
        default:
            "sparkles"
        }
    }
}

/// Fast, session-cached `@` model suggestion service.
///
/// The candidate snapshot is captured once per active `@` session and reused across
/// all subsequent keystrokes until `invalidateCache()` is called (when the overlay
/// dismisses or commits). Scoring operates strictly on pre-lowercased in-memory fields.
@MainActor
final class AgentModelTagSuggestionService {
    private var candidatesProvider: (() -> [AgentModelTagCandidate])?
    private var policy: AgentModelTagPolicy
    private var cachedSessionCandidates: [AgentModelTagCandidate]?
    private var search: ModelMentionSearch?
    private var generation: UInt64 = 0

    init(
        candidatesProvider: (() -> [AgentModelTagCandidate])? = nil,
        policy: AgentModelTagPolicy = .default
    ) {
        self.candidatesProvider = candidatesProvider
        self.policy = policy
    }

    func updateCandidatesProvider(_ provider: (() -> [AgentModelTagCandidate])?) {
        if (provider == nil) != (candidatesProvider == nil) { invalidateCache() }
        candidatesProvider = provider
    }

    func updatePolicy(_ policy: AgentModelTagPolicy) {
        guard self.policy != policy else { return }
        self.policy = policy
        invalidateCache()
    }

    func invalidateCache() {
        generation &+= 1
        search = nil
        cachedSessionCandidates = nil
    }

    func scoredSuggestions(for rawQuery: String, limit: Int) async -> [ScoredMentionSuggestion] {
        guard limit > 0 else { return [] }
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            guard policy.includeModelsOnEmptyQuery else { return [] }
            let candidates = activeCandidates()
            return candidates.prefix(limit).map { candidate in
                ScoredMentionSuggestion(
                    suggestion: candidate.makeSuggestion(),
                    score: Self.emptyQueryScore(for: candidate, policy: policy),
                    tieBreakerOrder: candidate.catalogOrder
                )
            }
        }

        guard trimmed.count >= policy.minimumQueryLength else { return [] }
        let candidates = activeCandidates()
        guard !candidates.isEmpty else { return [] }

        let request = generation
        if search == nil {
            let index = await ModelMentionSearch.prepare(candidates.map(\.searchInput))
            guard request == generation, !Task.isCancelled else { return [] }
            search = index
        }
        guard let search else { return [] }
        let matches = await search.ranked(for: trimmed, limit: limit, weights: policy.weights)
        guard request == generation, !Task.isCancelled else { return [] }
        return matches.map { entry in
            let candidate = candidates[entry.index]
            return ScoredMentionSuggestion(
                suggestion: candidate.makeSuggestion(),
                score: entry.score,
                tieBreakerOrder: candidate.catalogOrder
            )
        }
    }

    /// Revalidate at the point of insertion even if provider availability changed
    /// without a text edit while the picker was showing.
    func canCommit(_ suggestion: MentionSuggestion) -> Bool {
        guard suggestion.kind == .model else { return true }
        return candidatesProvider?().contains { $0.compoundID == suggestion.relativePath } == true
    }

    private func activeCandidates() -> [AgentModelTagCandidate] {
        if let cachedSessionCandidates {
            return cachedSessionCandidates
        }
        guard let candidatesProvider else { return [] }
        let snapshot = candidatesProvider()
        cachedSessionCandidates = snapshot
        return snapshot
    }

    private static func emptyQueryScore(
        for candidate: AgentModelTagCandidate,
        policy: AgentModelTagPolicy
    ) -> Int32 {
        var score: Int32 = 500
        if candidate.source.isAgentProvider { score += policy.weights.agentProviderBonus }
        if candidate.isActiveProvider { score += policy.weights.activeProviderBonus }
        if candidate.isProviderDefault { score += policy.weights.providerDefaultBonus }
        return score
    }
}

/// Blends scored model mentions and file mentions according to `AgentModelTagPolicy`.
enum AgentMentionMerger {
    static func merge(
        models: [ScoredMentionSuggestion],
        files: [ScoredMentionSuggestion],
        query: String,
        maxResults: Int,
        policy: AgentModelTagPolicy = .default
    ) -> [MentionSuggestion] {
        guard maxResults > 0 else { return [] }
        if models.isEmpty {
            return Array(files.prefix(maxResults).map(\.suggestion))
        }
        if files.isEmpty {
            return Array(models.prefix(maxResults).map(\.suggestion))
        }

        let isCompact = maxResults <= 6
        let topModelScore = models[0].score
        let topFileScore = files[0].score

        // If files have an exact match (score >= 1000) and policy prefers exact files first,
        // lead with exact file matches, then strong models, then remaining files/models.
        var result: [MentionSuggestion] = []
        result.reserveCapacity(min(maxResults, models.count + files.count))

        var remainingModels = models[...]
        var remainingFiles = files[...]

        if policy.exactFileBeatsModel, topFileScore >= 1000 {
            while let first = remainingFiles.first, first.score >= 1000, result.count < maxResults {
                result.append(first.suggestion)
                remainingFiles = remainingFiles.dropFirst()
            }
        }

        let hasStrongModel = topModelScore >= policy.strongModelThreshold
        let hasStrongFile = (remainingFiles.first?.score ?? 0) >= policy.strongFileThreshold

        if hasStrongModel {
            let leadingModelCap: Int = if isCompact {
                hasStrongFile ? policy.maxModelsBeforeFilesInCompactMode : maxResults
            } else {
                policy.maxModelsBeforeFilesInExpandedMode
            }
            let takeCount = min(leadingModelCap, max(0, maxResults - result.count), remainingModels.count)
            for item in remainingModels.prefix(takeCount) {
                result.append(item.suggestion)
            }
            remainingModels = remainingModels.dropFirst(takeCount)

            // Append matching files next so both models and files are visible together.
            let fileTake = min(max(0, maxResults - result.count), remainingFiles.count)
            for item in remainingFiles.prefix(fileTake) {
                result.append(item.suggestion)
            }
            remainingFiles = remainingFiles.dropFirst(fileTake)

            // Fill any remaining capacity with overflow models.
            let overflowModels = min(max(0, maxResults - result.count), remainingModels.count)
            for item in remainingModels.prefix(overflowModels) {
                result.append(item.suggestion)
            }
        } else {
            // Weak model match (e.g. shorthand only): keep strong files first, then models.
            let fileTake = min(max(0, maxResults - result.count), remainingFiles.count)
            for item in remainingFiles.prefix(fileTake) {
                result.append(item.suggestion)
            }
            let modelTake = min(max(0, maxResults - result.count), remainingModels.count)
            for item in remainingModels.prefix(modelTake) {
                result.append(item.suggestion)
            }
        }

        return result
    }
}

/// Resolve only text authored in the composer. Provider input may already contain
/// skill bodies, file bytes, workflow text, handoffs or other people's messages.
struct AgentModelMentions {
    let providerText: String
    let metadata: String?
    var hasModels: Bool {
        metadata != nil
    }

    @MainActor
    init(
        draft: String,
        files: [AgentTaggedFileAttachment],
        catalog: () -> [AgentModelTagCandidate]
    ) {
        let tokens = ModelMentionToken.candidates(in: draft)
        guard !tokens.isEmpty else {
            providerText = draft
            metadata = nil
            return
        }

        // Older drafts can contain an unescaped explicit file. When the user
        // selected both rows, only the escaped occurrence is the attachment.
        var explicitFiles = Set(files.flatMap { [$0.relativePath, $0.displayName] })
        if !explicitFiles.isEmpty, draft.contains("\\:") {
            let escaped = Set(draft.split(whereSeparator: \.isWhitespace))
            explicitFiles = explicitFiles.filter { name in
                let file = "@" + AgentUserTurnPreparationPolicy.escapePathForAtCommand(name)
                return !escaped.contains(file[...])
            }
        }
        let keys = Set(tokens.map(\.id)).subtracting(explicitFiles)
        let eligible = keys.isEmpty ? [] : catalog().filter { keys.contains($0.compoundID) }
        let entries = Dictionary(grouping: eligible, by: \.compoundID)
        var seen = Set<String>()
        var details: [String] = []
        var rendered = ""
        var start = draft.startIndex
        for token in tokens {
            guard let matches = entries[token.id], matches.count == 1, let candidate = matches.first else { continue }
            // Quote model references only in the provider copy. The later file
            // pass cannot mistake them for path requests, even after a skill
            // interpolates its arguments. Keep draft and transcript verbatim.
            rendered += draft[start ..< token.range.lowerBound]
            rendered += "`@\(token.id)`"
            start = token.range.upperBound
            if seen.insert(token.id).inserted {
                details.append(Self.line(candidate))
            }
        }
        rendered += draft[start...]
        providerText = rendered
        metadata = details.isEmpty ? nil : "<tagged_models>\n" + details.joined(separator: "\n") + "\n</tagged_models>"
    }

    func appendingMetadata(to text: String) -> String {
        guard let metadata else { return text }
        return text + "\n\n" + metadata
    }

    private static func line(_ candidate: AgentModelTagCandidate) -> String {
        func label(_ value: String) -> String {
            value.components(separatedBy: CharacterSet(charactersIn: "<>|@").union(.controlCharacters).union(.newlines))
                .joined(separator: " ")
        }
        let invocation = switch candidate.source {
        case .agentProvider: "agent_run model_id: \(candidate.compoundID)"
        case .oracleAPI: "ask_oracle model: \(candidate.modelRaw)"
        }
        return "- `@\(candidate.compoundID)` | provider: \(label(candidate.providerDisplayName)) | model: \(label(candidate.displayName)) | \(invocation)"
    }
}
