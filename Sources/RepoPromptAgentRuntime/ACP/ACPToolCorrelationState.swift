import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package enum ACPToolObservationSource: Equatable {
    case tracker
    case provider
}

/// Runtime-owned per-tab cross-source ACP tool invocation correlation state machine and payload predicates.
///
/// Tracks tracker vs. provider invocation IDs, tracker-to-provider aliases, and sparse provider
/// placeholders so duplicate tool cards are avoided without coupling correlation logic to
/// `AgentModeViewModel` or UI presentation state.
package final class ACPToolCorrelationState: Sendable {
    private struct State {
        var trackerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
        var providerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
        var providerInvocationByTrackerInvocationIDByTabID: [UUID: [UUID: UUID]] = [:]
        var providerPlaceholderInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    package func recordTrackerInvocation(_ invocationID: UUID, tabID: UUID) {
        state.withLock { _ = $0.trackerInvocationIDsByTabID[tabID, default: []].insert(invocationID) }
    }

    package func recordProviderInvocationSeen(_ invocationID: UUID, tabID: UUID) {
        state.withLock { _ = $0.providerInvocationIDsByTabID[tabID, default: []].insert(invocationID) }
    }

    package func recordProviderInvocation(
        _ providerInvocationID: UUID,
        forTrackerInvocationID trackerInvocationID: UUID,
        tabID: UUID
    ) {
        state.withLock { state in
            var mappings = state.providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
            mappings[trackerInvocationID] = providerInvocationID
            state.providerInvocationByTrackerInvocationIDByTabID[tabID] = mappings
        }
    }

    package func providerInvocation(
        forTrackerInvocationID trackerInvocationID: UUID,
        tabID: UUID
    ) -> UUID? {
        state.withLock { $0.providerInvocationByTrackerInvocationIDByTabID[tabID]?[trackerInvocationID] }
    }

    package func recordProviderPlaceholderInvocationIfNeeded(
        _ invocationID: UUID?,
        argsJSON: String?,
        tabID: UUID
    ) {
        guard let invocationID, Self.isPlaceholderToolArgs(argsJSON) else { return }
        state.withLock { state in
            var placeholders = state.providerPlaceholderInvocationIDsByTabID[tabID, default: []]
            placeholders.insert(invocationID)
            state.providerPlaceholderInvocationIDsByTabID[tabID] = placeholders
        }
    }

    package func removeProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) {
        guard let invocationID else { return }
        state.withLock { state in
            guard var placeholders = state.providerPlaceholderInvocationIDsByTabID[tabID] else { return }
            placeholders.remove(invocationID)
            state.providerPlaceholderInvocationIDsByTabID[tabID] = placeholders.isEmpty ? nil : placeholders
        }
    }

    package func isProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) -> Bool {
        guard let invocationID else { return false }
        return state.withLock { $0.providerPlaceholderInvocationIDsByTabID[tabID]?.contains(invocationID) == true }
    }

    /// Signatures pair observations, not invocations: two identical calls from
    /// the same source must remain distinct. Aliases stay valid until run reset.
    package func canPairObservation(
        itemInvocationID: UUID?,
        source: ACPToolObservationSource,
        tabID: UUID
    ) -> Bool {
        guard let id = itemInvocationID else { return true }
        return state.withLock { state in
            let mappings = state.providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
            switch source {
            case .tracker:
                return state.providerInvocationIDsByTabID[tabID]?.contains(id) == true
                    && state.trackerInvocationIDsByTabID[tabID]?.contains(id) != true
                    && !mappings.values.contains(id)
            case .provider:
                return state.trackerInvocationIDsByTabID[tabID]?.contains(id) == true
                    && state.providerInvocationIDsByTabID[tabID]?.contains(id) != true
                    && mappings[id] == nil
            }
        }
    }

    package func reset(for tabID: UUID) {
        state.withLock { state in
            state.providerInvocationByTrackerInvocationIDByTabID[tabID] = nil
            state.providerPlaceholderInvocationIDsByTabID[tabID] = nil
            state.trackerInvocationIDsByTabID[tabID] = nil
            state.providerInvocationIDsByTabID[tabID] = nil
        }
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
        agent _: AgentProviderKind,
        serverName _: String
    ) -> String {
        name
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
