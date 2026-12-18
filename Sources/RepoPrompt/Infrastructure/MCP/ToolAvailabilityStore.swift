import Combine
import Foundation
import Logging
import MCP // For ServerNetworkManager.broadcastToolListChanged()
import os
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

/// Shared runtime & persistence layer for per-tool enable/disable flags.
@MainActor
final class ToolAvailabilityStore: ObservableObject {
    // MARK: - Lock-backed off-main snapshot

    private nonisolated static let sharedEffectiveDisabledLock = OSAllocatedUnfairLock<Set<String>?>(initialState: nil)
    private let effectiveDisabledLock: OSAllocatedUnfairLock<Set<String>>
    private let isSharedInstance: Bool

    /// Thread-safe snapshot of `effectiveDisabledTools` for off-main MCP catalog/policy reads.
    nonisolated var effectiveDisabledToolsSnapshot: Set<String> {
        effectiveDisabledLock.withLock { $0 }
    }

    /// Thread-safe check of whether a tool is enabled, without hopping to `@MainActor`.
    nonisolated func isEnabledSnapshot(_ name: String) -> Bool {
        !effectiveDisabledToolsSnapshot.contains(name)
    }

    /// Thread-safe snapshot of `ToolAvailabilityStore.shared.effectiveDisabledTools` that
    /// never hops to `@MainActor` and works even before `shared` has initialized on MainActor.
    nonisolated static func sharedEffectiveDisabledToolsSnapshot() -> Set<String> {
        if let cached = sharedEffectiveDisabledLock.withLock({ $0 }) {
            return cached
        }
        let saved = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        return Set(saved.map { $0 == "agent_self" ? "self_compact" : $0 })
    }

    /// Thread-safe check of `ToolAvailabilityStore.shared.isEnabled(_:)`.
    nonisolated static func isSharedToolEnabledSnapshot(_ name: String) -> Bool {
        !sharedEffectiveDisabledToolsSnapshot().contains(name)
    }

    private func publishEffectiveDisabledSnapshot(_ snapshot: Set<String>) {
        effectiveDisabledLock.withLock { $0 = snapshot }
        if isSharedInstance {
            Self.sharedEffectiveDisabledLock.withLock { $0 = snapshot }
        }
    }

    // MARK: - Published state

    @Published private(set) var disabledTools: Set<String> {
        willSet {
            if disabledTools != newValue {
                publishEffectiveDisabledSnapshot(newValue.union(globallySuppressedTools))
                ServerNetworkManager.catalogAdvertisementDidChange()
            }
        }
    }

    @Published private(set) var globallySuppressedTools: Set<String> {
        willSet {
            if globallySuppressedTools != newValue {
                publishEffectiveDisabledSnapshot(disabledTools.union(newValue))
                ServerNetworkManager.catalogAdvertisementDidChange()
            }
        }
    }

    /// NOTE: allTools is intentionally not @Published to avoid large UI invalidations
    private(set) var allTools: [Tool] = [] // full metadata

    struct ToolSummary: Identifiable, Equatable {
        var id: String {
            name
        }

        let name: String
        let description: String
    }

    @Published private(set) var toolSummaries: [ToolSummary] = []

    /// Tools that should be shown in end-user MCP settings and status surfaces.
    /// Excludes policy-gated tools that are only available in discovery/agent runs.
    var advertisedTools: [Tool] {
        allTools.filter { Self.isAdvertisedToolName($0.name) && !globallySuppressedTools.contains($0.name) }
    }

    /// Tool summaries filtered to only tools visible to normal MCP clients.
    var advertisedToolSummaries: [ToolSummary] {
        toolSummaries.filter { Self.isAdvertisedToolName($0.name) && !globallySuppressedTools.contains($0.name) }
    }

    // MARK: - Singleton

    static let shared = ToolAvailabilityStore(isSharedInstance: true)
    private var cancellables = Set<AnyCancellable>()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, isSharedInstance: Bool = false) {
        self.defaults = defaults
        self.isSharedInstance = isSharedInstance
        let saved = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
        let initialDisabled = Set(saved.map { $0 == "agent_self" ? "self_compact" : $0 })
        let initialSuppressed = Self.suppressedToolNames(
            codeMapsGloballyDisabled: GlobalSettingsStore.shared.globalCodeMapsDisabled()
        )
        let initialEffective = initialDisabled.union(initialSuppressed)
        effectiveDisabledLock = OSAllocatedUnfairLock(initialState: initialEffective)
        disabledTools = initialDisabled
        globallySuppressedTools = initialSuppressed
        if isSharedInstance {
            Self.sharedEffectiveDisabledLock.withLock { $0 = initialEffective }
        }
        if disabledTools != saved {
            save()
        }

        GlobalSettingsStore.shared.$codeMapsGloballyDisabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] disabled in
                Task { @MainActor in
                    self?.setGloballySuppressedTools(Self.suppressedToolNames(codeMapsGloballyDisabled: disabled))
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Broadcast Debounce

    private var broadcastWorkItem: DispatchWorkItem?
    private let broadcastWorkGate = WorkItemGate()
    private func scheduleBroadcast() {
        broadcastWorkItem?.cancel()
        broadcastWorkGate.cancel()
        broadcastWorkItem = broadcastWorkGate.schedule(on: DispatchQueue.global(qos: .utility), after: 0.2) {
            Task.detached(priority: .utility) {
                await ServerNetworkManager.shared.broadcastToolListChanged()
            }
        }
    }

    // MARK: - Public API

    /// Effective disabled set, combining persisted user toggles with transient global suppressions.
    var effectiveDisabledTools: Set<String> {
        disabledTools.union(globallySuppressedTools)
    }

    /// Returns `true` when the tool is *enabled* (not in the effective disabled set).
    func isEnabled(_ name: String) -> Bool {
        !effectiveDisabledTools.contains(name)
    }

    func globalSuppressionReason(for name: String) -> String? {
        guard globallySuppressedTools.contains(name) else { return nil }
        if name == "get_code_structure" {
            return "Code Maps are globally disabled in Advanced Settings."
        }
        return "This tool is temporarily unavailable due to global settings."
    }

    /// Toggle tool availability and persist change.
    func toggle(_ name: String, enabled: Bool) async {
        if enabled {
            disabledTools.remove(name)
        } else {
            disabledTools.insert(name)
        }
        save()

        // Notify all connected clients without blocking the main actor
        scheduleBroadcast()
    }

    #if DEBUG
        /// Exercise the synchronous published withdrawal path without persistence or debounce work.
        /// Only an enabled tool may be temporarily withdrawn; the final store value is unchanged.
        func debugDisableAndReenableWithoutPersistenceForTesting(_ name: String) {
            precondition(isEnabled(name))
            disabledTools.insert(name)
            disabledTools.remove(name)
        }
    #endif

    /// Registers newly discovered `Tool`s so the UI can present them.
    func registerTools(_ tools: [Tool]) {
        // Evaluate default enable flags BEFORE appending to `allTools`
        applyDefaultFlags(for: tools)

        var changed = false
        for tool in tools {
            if !allTools.contains(where: { $0.name == tool.name }) {
                allTools.append(tool)
                changed = true
            }
            if !toolSummaries.contains(where: { $0.name == tool.name }) {
                toolSummaries.append(ToolSummary(name: tool.name, description: tool.description))
                changed = true
            }
        }

        if changed {
            allTools.sort { lhs, rhs in
                let lhsKey = lhs.name.lowercased()
                let rhsKey = rhs.name.lowercased()
                if lhsKey != rhsKey {
                    return lhsKey < rhsKey
                }
                return lhs.name < rhs.name
            }
            toolSummaries.sort { lhs, rhs in
                let lhsKey = lhs.name.lowercased()
                let rhsKey = rhs.name.lowercased()
                if lhsKey != rhsKey {
                    return lhsKey < rhsKey
                }
                return lhs.name < rhs.name
            }
            scheduleBroadcast()
        }
    }

    /// Removes tools that are no longer available
    func unregisterTools(_ toolNames: [String]) {
        guard !toolNames.isEmpty else { return }

        var changed = false
        let originalAllCount = allTools.count
        if originalAllCount > 0 {
            allTools.removeAll { toolNames.contains($0.name) }
            changed = changed || allTools.count != originalAllCount
        }

        let originalSummaryCount = toolSummaries.count
        if originalSummaryCount > 0 {
            toolSummaries.removeAll { toolNames.contains($0.name) }
            changed = changed || toolSummaries.count != originalSummaryCount
        }

        for name in toolNames {
            if disabledTools.remove(name) != nil {
                changed = true
            }
        }

        if changed {
            save()
            scheduleBroadcast()
        }
    }

    // MARK: - Helpers

    private func applyDefaultFlags(for tools: [Tool]) {
        var changed = false
        for t in tools {
            if !t.isEnabledByDefault, !disabledTools.contains(t.name) {
                disabledTools.insert(t.name) // first-time default OFF
                changed = true
            }
        }
        if changed {
            save()
        } // only persist when needed
    }

    private func save() {
        defaults.set(Array(disabledTools), forKey: Self.defaultsKey)
    }

    private nonisolated static let defaultsKey = "mcp.disabledTools"

    nonisolated static func suppressedToolNames(codeMapsGloballyDisabled _: Bool) -> Set<String> {
        []
    }

    private func setGloballySuppressedTools(_ names: Set<String>) {
        guard globallySuppressedTools != names else { return }
        globallySuppressedTools = names
        scheduleBroadcast()
    }

    private static func isAdvertisedToolName(_ name: String) -> Bool {
        !MCPPolicyGatedTools.names.contains(name)
    }
}
