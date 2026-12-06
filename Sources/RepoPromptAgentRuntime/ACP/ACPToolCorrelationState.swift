import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package enum ACPToolObservationSource: Equatable {
    case tracker
    case provider
}

/// Runtime-owned per-tab cross-source ACP tool invocation correlation state machine and payload predicates.
///
/// Tracks tracker vs. provider invocation IDs, tracker-to-provider aliases, sparse provider placeholders,
/// and Antigravity `self_noop` qualification/accounting so duplicate tool cards are avoided without
/// coupling correlation logic to `AgentModeViewModel` or UI presentation state.
@MainActor
package final class ACPToolCorrelationState {
    private var trackerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    private var providerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    private var providerInvocationByTrackerInvocationIDByTabID: [UUID: [UUID: UUID]] = [:]
    private var providerPlaceholderInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    private var qualifiedAntigravitySelfNoopIDsByTabID: [UUID: Set<UUID>] = [:]
    private var accountedAntigravitySelfNoopRowIDsByTabID: [UUID: Set<UUID>] = [:]

    package init() {}

    package func recordTrackerInvocation(_ invocationID: UUID, tabID: UUID) {
        trackerInvocationIDsByTabID[tabID, default: []].insert(invocationID)
    }

    package func recordProviderInvocationSeen(_ invocationID: UUID, tabID: UUID) {
        providerInvocationIDsByTabID[tabID, default: []].insert(invocationID)
    }

    package func recordProviderInvocation(
        _ providerInvocationID: UUID,
        forTrackerInvocationID trackerInvocationID: UUID,
        tabID: UUID
    ) {
        var mappings = providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        mappings[trackerInvocationID] = providerInvocationID
        providerInvocationByTrackerInvocationIDByTabID[tabID] = mappings
    }

    package func providerInvocation(
        forTrackerInvocationID trackerInvocationID: UUID,
        tabID: UUID
    ) -> UUID? {
        providerInvocationByTrackerInvocationIDByTabID[tabID]?[trackerInvocationID]
    }

    package func recordProviderPlaceholderInvocationIfNeeded(
        _ invocationID: UUID?,
        argsJSON: String?,
        tabID: UUID
    ) {
        guard let invocationID, Self.isPlaceholderToolArgs(argsJSON) else { return }
        var placeholders = providerPlaceholderInvocationIDsByTabID[tabID, default: []]
        placeholders.insert(invocationID)
        providerPlaceholderInvocationIDsByTabID[tabID] = placeholders
    }

    package func removeProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) {
        guard let invocationID,
              var placeholders = providerPlaceholderInvocationIDsByTabID[tabID] else { return }
        placeholders.remove(invocationID)
        providerPlaceholderInvocationIDsByTabID[tabID] = placeholders.isEmpty ? nil : placeholders
    }

    package func isProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) -> Bool {
        guard let invocationID else { return false }
        return providerPlaceholderInvocationIDsByTabID[tabID]?.contains(invocationID) == true
    }

    package func qualifiedAntigravitySelfNoopIDs(for tabID: UUID) -> Set<UUID> {
        qualifiedAntigravitySelfNoopIDsByTabID[tabID] ?? []
    }

    package func recordQualifiedAntigravitySelfNoop(_ invocationID: UUID, tabID: UUID) {
        qualifiedAntigravitySelfNoopIDsByTabID[tabID, default: []].insert(invocationID)
    }

    /// Marks an Antigravity `self_noop` row as accounted for token usage, returning `true` only on the first call.
    @discardableResult
    package func claimAccountedAntigravitySelfNoopRow(_ rowID: UUID, tabID: UUID) -> Bool {
        accountedAntigravitySelfNoopRowIDsByTabID[tabID, default: []].insert(rowID).inserted
    }

    /// Signatures pair observations, not invocations: two identical calls from
    /// the same source must remain distinct. Aliases stay valid until run reset.
    package func canPairObservation(
        itemInvocationID: UUID?,
        source: ACPToolObservationSource,
        tabID: UUID
    ) -> Bool {
        guard let id = itemInvocationID else { return true }
        let mappings = providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        switch source {
        case .tracker:
            return providerInvocationIDsByTabID[tabID]?.contains(id) == true
                && trackerInvocationIDsByTabID[tabID]?.contains(id) != true
                && !mappings.values.contains(id)
        case .provider:
            return trackerInvocationIDsByTabID[tabID]?.contains(id) == true
                && providerInvocationIDsByTabID[tabID]?.contains(id) != true
                && mappings[id] == nil
        }
    }

    package func reset(for tabID: UUID) {
        providerInvocationByTrackerInvocationIDByTabID[tabID] = nil
        providerPlaceholderInvocationIDsByTabID[tabID] = nil
        qualifiedAntigravitySelfNoopIDsByTabID[tabID] = nil
        accountedAntigravitySelfNoopRowIDsByTabID[tabID] = nil
        trackerInvocationIDsByTabID[tabID] = nil
        providerInvocationIDsByTabID[tabID] = nil
    }

    // MARK: - Pure Payload & Tool Name Predicates

    package nonisolated static func hasNonEmptyPayload(_ payload: String?) -> Bool {
        payload?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    package nonisolated static func hasAccountableToolPayload(_ payload: String?) -> Bool {
        hasNonEmptyPayload(payload) && !isPlaceholderToolArgs(payload)
    }

    package nonisolated static func normalizedProviderToolName(
        _ name: String,
        agent: AgentProviderKind,
        serverName: String
    ) -> String {
        let tool = MCPWindowToolName.selfNoop
        // Antigravity uses single underscores on the wire; keep the server qualification for pairing.
        guard agent == .antigravity, name == "mcp_\(serverName)_\(tool)" else { return name }
        return "mcp__\(serverName)__\(tool)"
    }

    package nonisolated static func isToolSummaryOnly(_ payload: String?) -> Bool {
        guard let payload,
              let args = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return false }
        return args.count == 1 && args["toolSummary"] is String
    }

    package nonisolated static func isPlaceholderToolArgs(_ payload: String?) -> Bool {
        guard let payload = payload?.trimmingCharacters(in: .whitespacesAndNewlines), !payload.isEmpty else {
            return true
        }
        return canonicalizedJSON(payload) == "{}"
    }

    package nonisolated static func canonicalizedJSON(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard JSONSerialization.isValidJSONObject(object),
              let canonicalData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let canonical = String(data: canonicalData, encoding: .utf8)
        else {
            return raw
        }
        return canonical
    }
}
