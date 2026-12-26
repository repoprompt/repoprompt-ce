import Foundation
import RepoPromptAIContracts
import RepoPromptDesignSystem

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
    struct ScoringWeights: Equatable {
        var exactMatch: Int32 = 1020
        var providerColonModelStrong: Int32 = 990
        var compoundIDPrefix: Int32 = 980
        var providerColonAll: Int32 = 960
        var providerColonModelLoose: Int32 = 950
        var exactDisplayWord: Int32 = 940
        var namePrefix: Int32 = 910
        var displayWordPrefix: Int32 = 900
        var compactPrefix: Int32 = 890
        var compactSubstring: Int32 = 860
        var providerPrefix: Int32 = 840
        var displayTokenShorthand: Int32 = 810
        var substring: Int32 = 760
        var combinedTokenShorthand: Int32 = 700

        /// Small tie-breaker bonuses (kept small so match quality remains primary).
        var agentProviderBonus: Int32 = 20
        var activeProviderBonus: Int32 = 12
        var providerDefaultBonus: Int32 = 8

        /// Softens 1-character queries (e.g. `@c`) so files and models stay balanced.
        var singleCharacterPenalty: Int32 = 80
    }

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

/// Precomputed, immutable model entry for zero-allocation keystroke matching.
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

    // Pre-normalized search fields
    let compoundIDLower: String
    let displayNameLower: String
    let providerDisplayNameLower: String
    let providerIDLower: String
    let modelRawLower: String
    let compactDisplayLower: String
    let compactCompoundLower: String
    let displayTokensLower: [String]
    let providerTokensLower: [String]
    let combinedTokensLower: [String]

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

        let compoundLower = compoundID.lowercased()
        let displayLower = displayName.lowercased()
        let providerDisplayLower = providerDisplayName.lowercased()
        let providerLower = providerID.lowercased()
        let rawLower = modelRaw.lowercased()
        let displayTokens = Self.tokenize(displayLower)
        let providerTokens = Self.tokenize(providerDisplayLower)

        compoundIDLower = compoundLower
        displayNameLower = displayLower
        providerDisplayNameLower = providerDisplayLower
        providerIDLower = providerLower
        modelRawLower = rawLower
        compactDisplayLower = Self.compact(displayLower)
        compactCompoundLower = Self.compact(compoundLower)
        displayTokensLower = displayTokens
        providerTokensLower = providerTokens
        combinedTokensLower = providerTokens + displayTokens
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

    nonisolated static func compact(_ lowercased: String) -> String {
        var result = String()
        result.reserveCapacity(lowercased.count)
        for scalar in lowercased.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    nonisolated static func tokenize(_ lowercased: String) -> [String] {
        var tokens: [String] = []
        var current = String()
        for scalar in lowercased.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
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
                    guard !trimmedModel.isEmpty else { continue }
                    let compoundID = AgentModelSelectionID(agentRaw: providerID, modelRaw: trimmedModel).rawValue
                    let key = compoundID.lowercased()
                    guard seenCompoundIDs.insert(key).inserted else { continue }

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
                guard !trimmedRaw.isEmpty, trimmedRaw != "unknown_model" else { continue }

                let providerID = Self.oracleProviderID(for: model)
                let compoundID = "\(providerID):\(trimmedRaw)"
                let key = compoundID.lowercased()
                guard seenCompoundIDs.insert(key).inserted else { continue }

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

    init(
        candidatesProvider: (() -> [AgentModelTagCandidate])? = nil,
        policy: AgentModelTagPolicy = .default
    ) {
        self.candidatesProvider = candidatesProvider
        self.policy = policy
    }

    func updateCandidatesProvider(_ provider: (() -> [AgentModelTagCandidate])?) {
        candidatesProvider = provider
    }

    func updatePolicy(_ policy: AgentModelTagPolicy) {
        guard self.policy != policy else { return }
        self.policy = policy
        cachedSessionCandidates = nil
    }

    func invalidateCache() {
        cachedSessionCandidates = nil
    }

    func scoredSuggestions(for rawQuery: String, limit: Int) -> [ScoredMentionSuggestion] {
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

        let queryLower = trimmed.lowercased()
        let queryCompact = AgentModelTagCandidate.compact(queryLower)
        let colonSplit = Self.splitProviderColonQuery(queryLower)

        var matches: [(candidate: AgentModelTagCandidate, score: Int32)] = []
        matches.reserveCapacity(min(candidates.count, limit * 2))

        for candidate in candidates {
            let score = Self.score(
                candidate: candidate,
                queryLower: queryLower,
                queryCompact: queryCompact,
                colonSplit: colonSplit,
                policy: policy
            )
            if score > 0 {
                matches.append((candidate, score))
            }
        }

        guard !matches.isEmpty else { return [] }

        matches.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.candidate.catalogOrder != rhs.candidate.catalogOrder {
                return lhs.candidate.catalogOrder < rhs.candidate.catalogOrder
            }
            if lhs.candidate.displayName.count != rhs.candidate.displayName.count {
                return lhs.candidate.displayName.count < rhs.candidate.displayName.count
            }
            return lhs.candidate.compoundIDLower < rhs.candidate.compoundIDLower
        }

        return matches.prefix(limit).map { entry in
            ScoredMentionSuggestion(
                suggestion: entry.candidate.makeSuggestion(),
                score: entry.score,
                tieBreakerOrder: entry.candidate.catalogOrder
            )
        }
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

    // MARK: - Scoring

    private struct ColonQuery {
        let providerPart: String
        let providerCompact: String
        let modelPart: String
        let modelCompact: String
    }

    private static func splitProviderColonQuery(_ queryLower: String) -> ColonQuery? {
        guard let colonIndex = queryLower.firstIndex(of: ":") else { return nil }
        let providerPart = String(queryLower[..<colonIndex])
        guard !providerPart.isEmpty else { return nil }
        let modelPart = String(queryLower[queryLower.index(after: colonIndex)...])
        return ColonQuery(
            providerPart: providerPart,
            providerCompact: AgentModelTagCandidate.compact(providerPart),
            modelPart: modelPart,
            modelCompact: AgentModelTagCandidate.compact(modelPart)
        )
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

    static func score(
        candidate: AgentModelTagCandidate,
        queryLower: String,
        queryCompact: String,
        policy: AgentModelTagPolicy = .default
    ) -> Int32 {
        score(
            candidate: candidate,
            queryLower: queryLower,
            queryCompact: queryCompact,
            colonSplit: splitProviderColonQuery(queryLower),
            policy: policy
        )
    }

    private static func score(
        candidate: AgentModelTagCandidate,
        queryLower: String,
        queryCompact: String,
        colonSplit: ColonQuery?,
        policy: AgentModelTagPolicy
    ) -> Int32 {
        let w = policy.weights
        var baseScore: Int32 = 0

        if candidate.compoundIDLower == queryLower
            || candidate.modelRawLower == queryLower
            || candidate.displayNameLower == queryLower
        {
            baseScore = w.exactMatch
        } else if let colonSplit {
            guard matchesProvider(candidate: candidate, query: colonSplit.providerPart, compact: colonSplit.providerCompact) else {
                return 0
            }
            if colonSplit.modelPart.isEmpty {
                baseScore = w.providerColonAll
            } else if candidate.compoundIDLower.hasPrefix(queryLower) {
                baseScore = w.compoundIDPrefix
            } else if candidate.modelRawLower.hasPrefix(colonSplit.modelPart)
                || candidate.displayNameLower.hasPrefix(colonSplit.modelPart)
                || candidate.displayTokensLower.contains(where: { $0.hasPrefix(colonSplit.modelPart) })
                || (!colonSplit.modelCompact.isEmpty && candidate.compactDisplayLower.hasPrefix(colonSplit.modelCompact))
            {
                baseScore = w.providerColonModelStrong
            } else if candidate.modelRawLower.contains(colonSplit.modelPart)
                || candidate.displayNameLower.contains(colonSplit.modelPart)
                || (!colonSplit.modelCompact.isEmpty && candidate.compactDisplayLower.contains(colonSplit.modelCompact))
                || matchesTokenBoundaryShorthand(query: colonSplit.modelCompact, tokens: candidate.displayTokensLower)
            {
                baseScore = w.providerColonModelLoose
            } else {
                return 0
            }
        } else if candidate.displayTokensLower.contains(queryLower) {
            baseScore = w.exactDisplayWord
        } else if candidate.displayNameLower.hasPrefix(queryLower) || candidate.modelRawLower.hasPrefix(queryLower) {
            baseScore = w.namePrefix
        } else if candidate.displayTokensLower.contains(where: { $0.hasPrefix(queryLower) }) {
            baseScore = w.displayWordPrefix
        } else if !queryCompact.isEmpty, candidate.compactDisplayLower.hasPrefix(queryCompact) {
            baseScore = w.compactPrefix
        } else if queryCompact.count >= 2, candidate.compactDisplayLower.contains(queryCompact) {
            baseScore = w.compactSubstring
        } else if matchesProvider(candidate: candidate, query: queryLower, compact: queryCompact) {
            baseScore = w.providerPrefix
        } else if queryCompact.count >= 2,
                  !looksLikeFilenameExtensionQuery(queryLower),
                  matchesTokenBoundaryShorthand(query: queryCompact, tokens: candidate.displayTokensLower)
        {
            baseScore = w.displayTokenShorthand
        } else if candidate.displayNameLower.contains(queryLower) || candidate.modelRawLower.contains(queryLower) {
            baseScore = w.substring
        } else if queryCompact.count >= 2,
                  !looksLikeFilenameExtensionQuery(queryLower),
                  matchesTokenBoundaryShorthand(query: queryCompact, tokens: candidate.combinedTokensLower)
        {
            baseScore = w.combinedTokenShorthand
        } else {
            return 0
        }

        var total = baseScore
        if queryLower.count == 1 {
            total -= w.singleCharacterPenalty
        }
        if candidate.source.isAgentProvider {
            total += w.agentProviderBonus
        }
        if candidate.isActiveProvider {
            total += w.activeProviderBonus
        }
        if candidate.isProviderDefault {
            total += w.providerDefaultBonus
        }
        return max(total, 1)
    }

    private static func matchesProvider(
        candidate: AgentModelTagCandidate,
        query: String,
        compact: String
    ) -> Bool {
        if candidate.providerIDLower.hasPrefix(query)
            || candidate.providerDisplayNameLower.hasPrefix(query)
            || candidate.providerTokensLower.contains(where: { $0.hasPrefix(query) })
        {
            return true
        }
        if compact.count >= 2 {
            let compactProvider = AgentModelTagCandidate.compact(candidate.providerDisplayNameLower)
            if compactProvider.hasPrefix(compact) {
                return true
            }
            if matchesTokenBoundaryShorthand(query: compact, tokens: candidate.providerTokensLower) {
                return true
            }
        }
        return false
    }

    /// Disciplined shorthand matcher: every jump across tokens must land on character 0 of a later token.
    /// Matches `@co` -> `["claude", "opus"]`, `@g54` -> `["gpt", "5", "4"]`, `@op46` -> `["claude", "opus", "4", "6"]`,
    /// while refusing scattered mid-word noise like `@push` against `Claude Opus`.
    static func matchesTokenBoundaryShorthand(query: String, tokens: [String]) -> Bool {
        guard !query.isEmpty, !tokens.isEmpty else { return false }
        let queryChars = Array(query)
        let tokenChars = tokens.map(Array.init)
        let queryCount = queryChars.count

        // Quick first-character check: query[0] must start at least one token.
        for startTokenIndex in 0 ..< tokenChars.count {
            guard tokenChars[startTokenIndex].first == queryChars[0] else { continue }
            if matchFrom(
                queryIndex: 1,
                tokenIndex: startTokenIndex,
                charIndex: 1,
                queryChars: queryChars,
                queryCount: queryCount,
                tokenChars: tokenChars
            ) {
                return true
            }
        }
        return false
    }

    private static func matchFrom(
        queryIndex: Int,
        tokenIndex: Int,
        charIndex: Int,
        queryChars: [Character],
        queryCount: Int,
        tokenChars: [[Character]]
    ) -> Bool {
        if queryIndex == queryCount {
            return true
        }
        let target = queryChars[queryIndex]

        // Option 1: continue sequentially inside the current token.
        if charIndex < tokenChars[tokenIndex].count, tokenChars[tokenIndex][charIndex] == target {
            if matchFrom(
                queryIndex: queryIndex + 1,
                tokenIndex: tokenIndex,
                charIndex: charIndex + 1,
                queryChars: queryChars,
                queryCount: queryCount,
                tokenChars: tokenChars
            ) {
                return true
            }
        }

        // Option 2: jump to the start (index 0) of any subsequent token.
        var nextToken = tokenIndex + 1
        while nextToken < tokenChars.count {
            if tokenChars[nextToken].first == target {
                if matchFrom(
                    queryIndex: queryIndex + 1,
                    tokenIndex: nextToken,
                    charIndex: 1,
                    queryChars: queryChars,
                    queryCount: queryCount,
                    tokenChars: tokenChars
                ) {
                    return true
                }
            }
            nextToken += 1
        }
        return false
    }

    private static func looksLikeFilenameExtensionQuery(_ queryLower: String) -> Bool {
        guard let dotIndex = queryLower.lastIndex(of: ".") else { return false }
        let ext = queryLower[queryLower.index(after: dotIndex)...]
        guard !ext.isEmpty, ext.count <= 8 else { return false }
        return ext.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) }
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

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Explicit `provider:model` syntax is unambiguously targeting a model.
        if trimmed.contains(":") {
            let combined = models.map(\.suggestion) + files.map(\.suggestion)
            return Array(combined.prefix(maxResults))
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

/// Recognizes and resolves `@<provider>:<model>` mentions on the message send path.
enum AgentModelMentionResolver {
    struct ResolvedModelMention: Equatable {
        let token: String
        let providerDisplayName: String
        let modelDisplayName: String
        let agentRunModelID: String?
        let askOracleModelID: String?
    }

    private static let oracleProviderIDsLower: Set<String> = [
        "openai",
        "anthropic",
        "gemini",
        "openrouter",
        "deepseek",
        "fireworks",
        "grok",
        "groq",
        "zai",
        "azure",
        "ollama",
        "customprovider"
    ]

    private static let agentProviderByLowerID: [String: AgentProviderKind] = Dictionary(
        uniqueKeysWithValues: AgentProviderKind.allCases.map { ($0.rawValue.lowercased(), $0) }
    )

    private static let knownProviderPrefixesLower: Set<String> = Set(agentProviderByLowerID.keys)
        .union(oracleProviderIDsLower)

    private static let terminatingScalars = CharacterSet.whitespacesAndNewlines
    private static let trailingPunctuationWithoutBracket = CharacterSet(charactersIn: ").,;:!?}")

    /// Fast O(1) check used by `extractTaggedPaths` so `@provider:model` tags are never treated as workspace file paths.
    nonisolated static func isKnownModelTagToken(_ rawToken: String) -> Bool {
        guard let colonIndex = rawToken.firstIndex(of: ":") else { return false }
        let prefix = rawToken[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffix = rawToken[rawToken.index(after: colonIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !suffix.isEmpty else { return false }
        return knownProviderPrefixesLower.contains(prefix)
    }

    /// Extracts raw `@provider:model` tokens from `text` while preserving bracketed suffixes such as `[1m]`.
    nonisolated static func extractModelTagTokens(from text: String) -> [String] {
        guard text.contains("@"), text.contains(":") else { return [] }
        let scalars = Array(text.unicodeScalars)
        var ordered: [String] = []
        var seen = Set<String>()
        var index = 0

        while index < scalars.count {
            guard scalars[index] == "@" else {
                index += 1
                continue
            }
            if index > 0, !terminatingScalars.contains(scalars[index - 1]) {
                index += 1
                continue
            }

            var cursor = index + 1
            var tokenScalars: [UnicodeScalar] = []
            while cursor < scalars.count, !terminatingScalars.contains(scalars[cursor]) {
                tokenScalars.append(scalars[cursor])
                cursor += 1
            }

            var token = String(String.UnicodeScalarView(tokenScalars))
            token = trimTrailingPunctuationPreservingBalancedBrackets(token)

            if isKnownModelTagToken(token) {
                let key = token.lowercased()
                if seen.insert(key).inserted {
                    ordered.append(token)
                }
            }
            index = cursor
        }

        return ordered
    }

    @MainActor
    static func resolveMentions(
        in text: String,
        availability: AgentModelCatalog.AvailabilityContext = .current
    ) -> [ResolvedModelMention] {
        let tokens = extractModelTagTokens(from: text)
        guard !tokens.isEmpty else { return [] }

        var resolved: [ResolvedModelMention] = []
        resolved.reserveCapacity(tokens.count)

        for token in tokens {
            guard let colonIndex = token.firstIndex(of: ":") else { continue }
            let prefixRaw = String(token[..<colonIndex])
            let modelRaw = String(token[token.index(after: colonIndex)...])
            let prefixLower = prefixRaw.lowercased()

            if let agent = agentProviderByLowerID[prefixLower] {
                let canonicalID = AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: modelRaw).rawValue
                let displayName = AgentModelCatalog.displayName(
                    for: modelRaw,
                    agentKind: agent,
                    availability: availability
                )
                resolved.append(
                    ResolvedModelMention(
                        token: token,
                        providerDisplayName: agent.displayName,
                        modelDisplayName: displayName,
                        agentRunModelID: canonicalID,
                        askOracleModelID: nil
                    )
                )
            } else if oracleProviderIDsLower.contains(prefixLower),
                      let aiModel = AIModel.fromModelName(modelRaw)
            {
                resolved.append(
                    ResolvedModelMention(
                        token: token,
                        providerDisplayName: AgentModelTagSnapshotBuilder.oracleProviderDisplayName(for: aiModel),
                        modelDisplayName: aiModel.displayName,
                        agentRunModelID: nil,
                        askOracleModelID: aiModel.rawValue
                    )
                )
            }
        }

        return resolved
    }

    @MainActor
    static func taggedModelMetadataBlock(
        for text: String,
        availability: AgentModelCatalog.AvailabilityContext = .current
    ) -> String? {
        guard text.contains("@"), text.contains(":"), !text.contains("<tagged_models>") else {
            return nil
        }
        let mentions = resolveMentions(in: text, availability: availability)
        guard !mentions.isEmpty else { return nil }

        let lines = mentions.map { mention -> String in
            var parts = [
                "@\(mention.token)",
                "provider: \(mention.providerDisplayName)",
                "model: \(mention.modelDisplayName)"
            ]
            if let agentRunModelID = mention.agentRunModelID {
                parts.append("agent_run model_id: \(agentRunModelID)")
            }
            if let askOracleModelID = mention.askOracleModelID {
                parts.append("ask_oracle model: \(askOracleModelID)")
            }
            return "- " + parts.joined(separator: " | ")
        }
        return "<tagged_models>\n" + lines.joined(separator: "\n") + "\n</tagged_models>"
    }

    @MainActor
    static func appendTaggedModelMetadataIfNeeded(
        to text: String,
        availability: AgentModelCatalog.AvailabilityContext = .current
    ) -> String {
        guard let block = taggedModelMetadataBlock(for: text, availability: availability) else {
            return text
        }
        return text + "\n\n" + block
    }

    private nonisolated static func trimTrailingPunctuationPreservingBalancedBrackets(_ value: String) -> String {
        var result = value
        while let last = result.unicodeScalars.last {
            if trailingPunctuationWithoutBracket.contains(last) {
                result.unicodeScalars.removeLast()
            } else if last == "]", !result.contains("[") {
                result.unicodeScalars.removeLast()
            } else {
                break
            }
        }
        return result
    }
}
