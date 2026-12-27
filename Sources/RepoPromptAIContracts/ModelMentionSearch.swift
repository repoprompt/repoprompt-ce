import Foundation

/// Case-insensitive model search over a value snapshot. Indices refer to the caller's
/// original catalog, so ranking needs no provider handles, settings or UI objects.
package struct ModelMentionSearch {
    package struct ScoringWeights: Equatable {
        package var exactMatch: Int32 = 1020
        package var providerColonModelStrong: Int32 = 990
        package var compoundIDPrefix: Int32 = 980
        package var providerColonAll: Int32 = 960
        package var providerColonModelLoose: Int32 = 950
        package var exactDisplayWord: Int32 = 940
        package var namePrefix: Int32 = 910
        package var displayWordPrefix: Int32 = 900
        package var compactPrefix: Int32 = 890
        package var compactSubstring: Int32 = 860
        package var providerPrefix: Int32 = 840
        package var displayTokenShorthand: Int32 = 810
        package var substring: Int32 = 760
        package var combinedTokenShorthand: Int32 = 700

        /// Small tie-breaker bonuses (kept small so match quality remains primary).
        package var agentProviderBonus: Int32 = 20
        package var activeProviderBonus: Int32 = 12
        package var providerDefaultBonus: Int32 = 8

        /// Softens 1-character queries (e.g. `@c`) so files and models stay balanced.
        package var singleCharacterPenalty: Int32 = 80

        package init() {}
    }

    package struct Input {
        let compoundID: String
        let displayName: String
        let providerDisplayName: String
        let providerID: String
        let modelRaw: String
        let isAgentProvider: Bool
        let isProviderDefault: Bool
        let isActiveProvider: Bool
        let catalogOrder: Int

        package init(
            compoundID: String, displayName: String, providerDisplayName: String,
            providerID: String, modelRaw: String, isAgentProvider: Bool,
            isProviderDefault: Bool, isActiveProvider: Bool, catalogOrder: Int
        ) {
            self.compoundID = compoundID
            self.displayName = displayName
            self.providerDisplayName = providerDisplayName
            self.providerID = providerID
            self.modelRaw = modelRaw
            self.isAgentProvider = isAgentProvider
            self.isProviderDefault = isProviderDefault
            self.isActiveProvider = isActiveProvider
            self.catalogOrder = catalogOrder
        }
    }

    private struct Entry {
        let isAgentProvider: Bool
        let isProviderDefault: Bool
        let isActiveProvider: Bool
        let catalogOrder: Int
        let displayLength: Int
        let compactProviderLower: String

        // Pre-normalized search fields
        let compoundIDLower: String
        let displayNameLower: String
        let providerDisplayNameLower: String
        let providerIDLower: String
        let modelRawLower: String
        let compactDisplayLower: String
        let displayTokensLower: [String]
        let providerTokensLower: [String]
        let combinedTokensLower: [String]

        init(_ input: Input) {
            let compoundID = input.compoundID
            let displayName = input.displayName
            let providerDisplayName = input.providerDisplayName
            let providerID = input.providerID
            let modelRaw = input.modelRaw
            isAgentProvider = input.isAgentProvider
            isProviderDefault = input.isProviderDefault
            isActiveProvider = input.isActiveProvider
            catalogOrder = input.catalogOrder
            displayLength = displayName.count
            compactProviderLower = ModelMentionSearch.compact(providerDisplayName.lowercased())
            let compoundLower = compoundID.lowercased()
            let displayLower = displayName.lowercased()
            let providerDisplayLower = providerDisplayName.lowercased()
            let providerLower = providerID.lowercased()
            let rawLower = modelRaw.lowercased()
            let displayTokens = ModelMentionSearch.tokenize(displayLower)
            let providerTokens = ModelMentionSearch.tokenize(providerDisplayLower)

            compoundIDLower = compoundLower
            displayNameLower = displayLower
            providerDisplayNameLower = providerDisplayLower
            providerIDLower = providerLower
            modelRawLower = rawLower
            compactDisplayLower = ModelMentionSearch.compact(displayLower)
            displayTokensLower = displayTokens
            providerTokensLower = providerTokens
            combinedTokensLower = providerTokens + displayTokens
        }
    }

    private let entries: [Entry]

    @concurrent
    package static func prepare(_ inputs: [Input]) async -> Self {
        var entries: [Entry] = []
        entries.reserveCapacity(inputs.count)
        for input in inputs {
            if Task.isCancelled { break }
            entries.append(Entry(input))
        }
        return Self(entries: entries)
    }

    @concurrent
    package func ranked(
        for query: String, limit: Int, weights: ScoringWeights = .init()
    ) async -> [(index: Int, score: Int32)] {
        guard limit > 0, !query.isEmpty, !Task.isCancelled else { return [] }
        let lower = query.lowercased()
        let compact = Self.compact(lower)
        let colon = Self.splitProviderColonQuery(lower)
        var matches: [(index: Int, score: Int32)] = []
        for (index, entry) in entries.enumerated() {
            guard !Task.isCancelled else { return [] }
            let score = Self.score(candidate: entry, queryLower: lower, queryCompact: compact, colonSplit: colon, weights: weights)
            if score > 0 { matches.append((index, score)) }
        }
        matches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let left = entries[lhs.index]
            let right = entries[rhs.index]
            if left.catalogOrder != right.catalogOrder { return left.catalogOrder < right.catalogOrder }
            if left.displayLength != right.displayLength { return left.displayLength < right.displayLength }
            return left.compoundIDLower < right.compoundIDLower
        }
        return Array(matches.prefix(limit))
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
            providerCompact: Self.compact(providerPart),
            modelPart: modelPart,
            modelCompact: Self.compact(modelPart)
        )
    }

    private static func score(
        candidate: Entry,
        queryLower: String,
        queryCompact: String,
        colonSplit: ColonQuery?,
        weights w: ScoringWeights
    ) -> Int32 {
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
        if candidate.isAgentProvider {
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
        candidate: Entry,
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
            if candidate.compactProviderLower.hasPrefix(compact) {
                return true
            }
            if matchesTokenBoundaryShorthand(query: compact, tokens: candidate.providerTokensLower) {
                return true
            }
        }
        return false
    }

    /// A jump may only start at the beginning of a later token. Keep every
    /// reachable prefix length, including shorter matches that allow a later jump.
    /// Walking lengths backwards prevents consuming a token more than once.
    package static func matchesTokenBoundaryShorthand(query: String, tokens: [String]) -> Bool {
        guard !query.isEmpty, !tokens.isEmpty else { return false }
        let chars = Array(query)
        guard chars.count <= tokens.reduce(0, { $0 + $1.count }) else { return false }
        var reached = Array(repeating: false, count: chars.count)
        reached[0] = true
        var furthest = 0
        for token in tokens {
            guard !Task.isCancelled else { return false }
            for start in stride(from: furthest, through: 0, by: -1) where reached[start] {
                var offset = start
                for character in token {
                    guard character == chars[offset] else { break }
                    offset += 1
                    if offset == chars.count { return true }
                    reached[offset] = true
                    furthest = max(furthest, offset)
                }
            }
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
