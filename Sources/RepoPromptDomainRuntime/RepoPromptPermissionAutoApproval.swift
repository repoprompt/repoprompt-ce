import Foundation

/// Pure structured provenance matching for RepoPrompt MCP and Computer Use companion auto-approval.
package enum RepoPromptPermissionAutoApproval {
    // swiftformat:disable:next redundantSendable
    package struct Match: Equatable, Sendable {
        // swiftformat:disable:next redundantSendable
        package enum Source: String, Sendable {
            case topLevelToolName
            case nestedToolName
            case serverIdentifier
        }

        package let source: Source
        package let normalizedToolName: String?
        package let serverIdentifier: String?

        package init(
            source: Source,
            normalizedToolName: String?,
            serverIdentifier: String?
        ) {
            self.source = source
            self.normalizedToolName = normalizedToolName
            self.serverIdentifier = serverIdentifier
        }
    }

    package static func match(
        requestToolName: String?,
        requestPayload: [String: Any]
    ) -> Match? {
        let serverCandidates = permissionRequestServerCandidates(input: requestPayload)
        if serverCandidates.contains(where: { !RepoPromptToolNameResolver.isRepoPromptServerIdentifier($0) }) {
            return nil
        }
        let toolNameCandidates = permissionRequestToolNameCandidates(input: requestPayload)
        if ([requestToolName].compactMap(\.self) + toolNameCandidates).contains(where: isForeignServerQualifiedToolName) {
            return nil
        }

        let hasRepoPromptServerProvenance = serverCandidates.contains {
            RepoPromptToolNameResolver.isRepoPromptServerIdentifier($0)
        }

        if let requestToolName, RepoPromptToolNameResolver.isRepoPromptToolName(requestToolName),
           hasRepoPromptServerProvenance || RepoPromptToolNameResolver.isRepoPromptToolNameWithServerPrefix(requestToolName)
        {
            return Match(
                source: .topLevelToolName,
                normalizedToolName: RepoPromptToolNameResolver.normalizedRepoPromptToolName(requestToolName),
                serverIdentifier: nil
            )
        }

        if let match = repoPromptPermissionLabelMatch(requestToolName) {
            return match
        }

        for label in permissionRequestLabelCandidates(input: requestPayload) {
            if let match = repoPromptPermissionLabelMatch(label) {
                return match
            }
        }

        for toolName in toolNameCandidates {
            guard RepoPromptToolNameResolver.isRepoPromptToolName(toolName),
                  hasRepoPromptServerProvenance || RepoPromptToolNameResolver.isRepoPromptToolNameWithServerPrefix(toolName)
            else { continue }
            return Match(
                source: .nestedToolName,
                normalizedToolName: RepoPromptToolNameResolver.normalizedRepoPromptToolName(toolName),
                serverIdentifier: nil
            )
        }

        if let serverName = repoPromptPermissionServerIdentifier(in: requestPayload) {
            return Match(
                source: .serverIdentifier,
                normalizedToolName: nil,
                serverIdentifier: serverName
            )
        }

        return nil
    }

    /// Only the reserved, app-provisioned companion may borrow the armed chat's policy.
    /// Reuse the same structured provenance extraction and contradictory-origin vetoes as host tools.
    package static func isComputerUseCompanionPermissionRequest(_ payload: [String: Any]) -> Bool {
        let computerUseServer = RepoPromptToolNameResolver.computerUseMCPServerName
        let servers = permissionRequestServerCandidates(input: payload)
        guard !servers.isEmpty,
              servers.allSatisfy({ $0.caseInsensitiveCompare(computerUseServer) == .orderedSame }) else { return false }
        return permissionRequestToolNameCandidates(input: payload).allSatisfy { tool in
            let lower = tool.lowercased()
            return !lower.hasPrefix("mcp__") || lower.hasPrefix("mcp__\(computerUseServer)__")
        }
    }

    package static func repoPromptPermissionServerIdentifier(in requestPayload: [String: Any]) -> String? {
        for serverName in permissionRequestServerCandidates(input: requestPayload) {
            guard RepoPromptToolNameResolver.isRepoPromptServerIdentifier(serverName) else { continue }
            return serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    package static func repoPromptPermissionContainsServerPrefixedToolName(in requestPayload: [String: Any]) -> Bool {
        permissionRequestToolNameCandidates(input: requestPayload).contains { toolName in
            RepoPromptToolNameResolver.isRepoPromptToolNameWithServerPrefix(toolName)
        }
    }

    private static func isForeignServerQualifiedToolName(_ rawName: String) -> Bool {
        guard let lowered = RepoPromptToolNameResolver.trimmedLowercasedToolName(rawName) else { return false }
        let name = RepoPromptToolNameResolver.stripFunctionsPrefix(from: lowered)
        guard name.hasPrefix("mcp__") else { return false }
        let remainder = name.dropFirst("mcp__".count)
        guard let separator = remainder.range(of: "__") else { return false }
        let server = String(remainder[..<separator.lowerBound])
        return !server.isEmpty && !RepoPromptToolNameResolver.isRepoPromptServerIdentifier(server)
    }

    private static func repoPromptPermissionLabelMatch(_ rawLabel: String?) -> Match? {
        guard let label = trimmedPermissionRequestString(rawLabel) else { return nil }
        let repoPromptServer = RepoPromptToolNameResolver.repoPromptMCPServerName
        let legacyServerSuffix = "(\(repoPromptServer) MCP Server)".lowercased()
        if label.lowercased().hasSuffix(legacyServerSuffix) {
            let toolLabel = String(label.dropLast(legacyServerSuffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard RepoPromptToolNameResolver.canonicalRepoPromptToolName(toolLabel) != nil else { return nil }
            return Match(
                source: .serverIdentifier,
                normalizedToolName: RepoPromptToolNameResolver.normalizedRepoPromptToolName(toolLabel),
                serverIdentifier: repoPromptServer
            )
        }

        guard let separatorIndex = label.firstIndex(of: ":") else { return nil }
        let serverLabel = String(label[..<separatorIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let toolLabel = String(label[label.index(after: separatorIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRepoPromptPermissionServerLabel(serverLabel),
              RepoPromptToolNameResolver.canonicalRepoPromptToolName(toolLabel) != nil
        else {
            return nil
        }

        return Match(
            source: .serverIdentifier,
            normalizedToolName: RepoPromptToolNameResolver.normalizedRepoPromptToolName(toolLabel),
            serverIdentifier: serverLabel
        )
    }

    private static func isRepoPromptPermissionServerLabel(_ rawLabel: String) -> Bool {
        let lowered = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        let mcpServerSuffix = " mcp server"
        let server = lowered.hasSuffix(mcpServerSuffix) ? String(lowered.dropLast(mcpServerSuffix.count)) : lowered
        return RepoPromptToolNameResolver.isRepoPromptServerIdentifier(server)
    }

    private static func permissionRequestLabelCandidates(input: [String: Any]) -> [String] {
        let values = collectPermissionRequestStrings(
            from: input,
            paths: [
                ["title"],
                ["toolTitle"],
                ["tool_title"],
                ["displayName"],
                ["display_name"],
                ["toolCall", "title"],
                ["toolCall", "name"],
                ["toolCall", "displayName"],
                ["toolCall", "display_name"],
                ["request", "title"],
                ["request", "toolTitle"],
                ["request", "tool_title"],
                ["request", "toolCall", "title"],
                ["request", "toolCall", "name"],
                ["request", "toolCall", "displayName"],
                ["request", "toolCall", "display_name"],
                ["request", "_meta", "tool_title"]
            ]
        )

        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func permissionRequestServerCandidates(input: [String: Any]) -> [String] {
        collectPermissionRequestStrings(
            from: input,
            paths: [
                ["server_name"],
                ["serverName"],
                ["server"],
                ["mcp_server"],
                ["mcpServer"],
                ["mcp_server_name"],
                ["mcpServerName"],
                ["serverInfo", "name"],
                ["tool", "server"],
                ["tool", "server_name"],
                ["tool", "serverName"],
                ["toolCall", "server"],
                ["toolCall", "server_name"],
                ["toolCall", "serverName"],
                ["request", "server"],
                ["request", "server_name"],
                ["request", "serverName"],
                ["request", "mcp_server_name"],
                ["request", "mcpServerName"],
                ["request", "tool", "server"],
                ["request", "tool", "server_name"],
                ["request", "tool", "serverName"],
                ["request", "toolCall", "server"],
                ["request", "toolCall", "server_name"],
                ["request", "toolCall", "serverName"],
                ["request", "_meta", "connector_name"]
            ]
        )
    }

    private static func permissionRequestToolNameCandidates(input: [String: Any]) -> [String] {
        let values = collectPermissionRequestStrings(
            from: input,
            paths: [
                ["tool_name"],
                ["toolName"],
                ["name"],
                ["tool", "tool_name"],
                ["tool", "toolName"],
                ["tool", "name"],
                ["toolCall", "tool_name"],
                ["toolCall", "toolName"],
                ["toolCall", "name"],
                ["toolCall", "title"],
                ["request", "tool_name"],
                ["request", "toolName"],
                ["request", "name"],
                ["request", "tool", "tool_name"],
                ["request", "tool", "toolName"],
                ["request", "tool", "name"],
                ["request", "toolCall", "tool_name"],
                ["request", "toolCall", "toolName"],
                ["request", "toolCall", "name"],
                ["request", "toolCall", "title"],
                ["request", "_meta", "tool_title"]
            ]
        )

        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func collectPermissionRequestStrings(
        from input: [String: Any],
        paths: [[String]]
    ) -> [String] {
        var values: [String] = []
        for path in paths {
            guard let value = permissionRequestValue(at: path, in: input),
                  let stringValue = trimmedPermissionRequestString(value)
            else {
                continue
            }
            values.append(stringValue)
        }
        return values
    }

    private static func permissionRequestValue(at path: [String], in input: [String: Any]) -> Any? {
        var current: Any = input
        for key in path {
            guard let dictionary = current as? [String: Any],
                  let next = dictionary[key]
            else {
                return nil
            }
            current = next
        }
        return current
    }

    private static func trimmedPermissionRequestString(_ value: Any?) -> String? {
        guard let stringValue = value as? String else { return nil }
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
