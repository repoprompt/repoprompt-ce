import RepoPromptMCPServer
import RepoPromptSettingsCore

// MARK: - Connection Management Components

import Combine
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Logging
import MCP
import Ontology
import os
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

private let log = mcpConnectionManagerLog

actor ServerNetworkManager: MCPServerConnectionHost {
    nonisolated var connectionConfiguration: MCPServerConnectionConfiguration {
        MCPServerConnectionConfiguration(name: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Unknown", version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0") {
            (
                UserDefaults.standard.integer(forKey: "mcp.idleConnectionSeconds"),
                UserDefaults.standard.integer(forKey: "mcp.keepaliveSeconds")
            )
        }
    }

    /// 🚀 Single, app-wide instance that owns the MCP listener and all
    /// active client connections.  Use this when you need to reference the
    /// MCP listener from anywhere in the app.
    static let shared = ServerNetworkManager()

    var catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()

    func installPerfRecorder(_ recorder: any AgentModePerfRecording) {
        perfRecorder = recorder
    }

    var executionDiagnosticsSink: any MCPToolExecutionEventSink
    var phaseRecorderFactory: any MCPToolExecutionHandlerPhaseRecorderFactory

    func installCatalogDiagnosticsSink(_ sink: any AgentSessionLinkCatalogEventSink) {
        catalogDiagnosticsSink = sink
    }

    func installExecutionDiagnosticsSink(_ sink: any MCPToolExecutionEventSink) {
        executionDiagnosticsSink = sink
    }

    func installPhaseRecorderFactory(_ factory: any MCPToolExecutionHandlerPhaseRecorderFactory) {
        phaseRecorderFactory = factory
    }

    enum StartDegradedReason: String, Equatable {
        case readinessTimedOut
        case readinessWaitCancelled

        var statusDescription: String {
            switch self {
            case .readinessTimedOut:
                "bootstrap listener readiness timed out; maintenance recovery active"
            case .readinessWaitCancelled:
                "bootstrap listener readiness wait cancelled; maintenance recovery active"
            }
        }
    }

    enum StartOutcome: Equatable {
        case ready
        case degraded(StartDegradedReason)
        case superseded
    }

    enum BootstrapReadinessWaitOutcome: Equatable {
        case ready
        case timedOut
        case cancelled
        case superseded
    }

    static let repoCLIPrefix = "RepoPrompt CLI"
    nonisolated static func canonicalToolName(for name: String) -> String {
        MCPToolNameCanonicalizer.canonicalToolName(for: name)
    }

    static func validatedLiveRunID(
        candidateRunID: UUID,
        connectionID: UUID,
        connectionIDByRunID: [UUID: UUID],
        connectionIDToRunID: [UUID: UUID]
    ) -> UUID? {
        guard connectionIDToRunID[connectionID] == candidateRunID,
              connectionIDByRunID[candidateRunID] == connectionID
        else {
            return nil
        }
        return candidateRunID
    }

    #if DEBUG
        nonisolated static func test_validatedLiveRunID(
            candidateRunID: UUID,
            connectionID: UUID,
            connectionIDByRunID: [UUID: UUID],
            connectionIDToRunID: [UUID: UUID]
        ) -> UUID? {
            validatedLiveRunID(
                candidateRunID: candidateRunID,
                connectionID: connectionID,
                connectionIDByRunID: connectionIDByRunID,
                connectionIDToRunID: connectionIDToRunID
            )
        }
    #endif

    @MainActor
    static func liveRouteOwners() async -> [MCPHostRouteResources] {
        let independent = await AppDomainRuntimeComposition.shared.liveIndependentRouteOwners()
        return WindowStatesManager.shared.allWindows.map(\.mcpServer.routeResources) + independent
    }

    /// Resolve the window currently associated with a run ID.
    /// Fast path prefers actor-local caches (run routing/policy state) and only falls
    /// back to scanning live routes when no cached mapping exists.
    func windowIDForRunID(_ runID: UUID) async -> Int? {
        if let cachedWindowID = presentationWindowByRun[runID] {
            return cachedWindowID
        }
        if let policyWindowID = runPolicyStateByRunID[runID]?.windowID {
            presentationWindowByRun[runID] = policyWindowID
            return policyWindowID
        }
        let identity = await { @MainActor in
            await Self.liveRouteOwners().first { owner in
                let bindings = owner.runRouteBindings
                guard let connectionID = bindings.connectionID(forRunID: runID) else { return false }
                return owner.identity.kind != .independent
                    || bindings.hasCurrentMapping(runID: runID, connectionID: connectionID)
            }?.identity
        }()
        // A discovered independent route can be replaced without a window lifecycle event.
        if let identity, identity.kind != .independent {
            presentationWindowByRun[runID] = identity.routeID
        }
        return identity?.routeID
    }

    static func sanitizedRoutingRestrictedTools(_ names: Set<String>) -> Set<String> {
        guard !names.isEmpty else { return [] }
        return names
    }

    nonisolated static func shouldAdvertiseCanonicalBindingParams(for toolName: String) -> Bool {
        toolName == "bind_context"
    }

    /// Tools that declare context_id in their own schema and need it rehydrated after dispatch extraction.
    nonisolated static func shouldRehydrateContextID(for toolName: String) -> Bool {
        toolName == "bind_context" || toolName == "oracle_utils" || toolName == "context_builder"
    }

    nonisolated static func shouldRehydrateLegacyTabID(for toolName: String) -> Bool {
        toolName == "context_builder"
    }

    /// Tools that declare public window_id semantics and need an explicit hidden
    /// _windowID compatibility selector restored after dispatch extraction.
    nonisolated static func shouldRehydrateExplicitWindowID(for toolName: String) -> Bool {
        toolName == "bind_context"
    }

    /// bind_context manages its own window_id semantics — the dispatch layer must not
    /// auto-inject a routing window_id into its public args, because that would silently
    /// scope `op=list` to a single window instead of returning all windows.
    nonisolated static func isAppWideTool(_ toolName: String) -> Bool {
        toolName == AppSettingsMCPService.toolName
    }

    nonisolated static func shouldAutoInjectPublicWindowID(for toolName: String) -> Bool {
        toolName != "bind_context" && !isAppWideTool(toolName)
    }

    nonisolated static func shouldBypassLogicalContextPreResolution(for toolName: String) -> Bool {
        toolName == "bind_context" || isAppWideTool(toolName)
    }

    nonisolated static func shouldSkipPerCallRunScopedTabRebindFallback(
        toolName: String,
        purpose: MCPRunPurpose
    ) -> Bool {
        guard purpose == .agentModeRun else { return false }
        return toolName == "read_file" || toolName == "file_search"
    }

    nonisolated static func shouldBypassWindowRouting(for toolName: String) -> Bool {
        isAppWideTool(toolName)
    }

    nonisolated static func shouldPersistResolvedLogicalContextWindowMapping(for toolName: String) -> Bool {
        !shouldBypassWindowRouting(for: toolName)
    }

    nonisolated static func isWindowSelectionExempt(toolName: String, args: [String: Value]) -> Bool {
        if toolName == "bind_context" || isAppWideTool(toolName) {
            return true
        }
        guard toolName == "manage_workspaces" else { return false }
        let action = args["action"]?.stringValue?.lowercased()
        if action == "list" {
            return true
        }
        if action == "switch" || action == "create",
           args["open_in_new_window"]?.boolValue ?? false
        {
            return true
        }
        return false
    }

    /// Workspace-catalog actions that do not require an active workspace/tab on the target
    /// presentation window and are therefore valid against an empty chooser window (`activeWorkspaceID == nil`).
    nonisolated static func allowsEmptyChooserTargetWindow(toolName: String, args: [String: Value]) -> Bool {
        guard toolName == MCPGlobalToolName.manageWorkspaces,
              let action = args["action"]?.stringValue?.lowercased()
        else { return false }
        switch action {
        case "list", "switch", "create", "hide", "unhide", "delete":
            return true
        default:
            return false
        }
    }

    nonisolated static func multiWindowSelectionGuidance() -> String {
        "Multiple RepoPrompt windows detected. Bind your connection to a tab context to route tool calls:\n\n" +
            "**Recommended: Bind by exact workspace root paths (auto-resolves to the matching workspace/window tab context)**\n" +
            "Call `bind_context` with `{\"op\":\"bind\",\"working_dirs\":[\"/absolute/path/to/root1\",\"/absolute/path/to/root2\"]}` using the full workspace directory set.\n\n" +
            "**Alternatives:**\n" +
            "- `bind_context` with `{\"op\":\"list\"}` to see windows and context_id values\n" +
            "- `bind_context` with `{\"op\":\"bind\",\"context_id\":\"<id>\"}` to bind a specific tab context\n" +
            "- `bind_context` with `{\"op\":\"bind\",\"window_id\":<id>}` to capture and bind that window's current tab context\n" +
            "- Pass `_windowID` as a hidden parameter on any tool call to capture that window's current tab for that call only"
    }

    nonisolated static func multiWindowSelectionGuidance(
        purpose: MCPRunPurpose,
        restrictedTools: Set<String>
    ) -> String {
        if purpose == .agentModeRun {
            return agentModeRoutingFailureGuidance()
        }
        if restrictedTools.contains("bind_context") {
            return restrictedConnectionRoutingFailureGuidance()
        }
        return multiWindowSelectionGuidance()
    }

    nonisolated static func invalidWindowSelectionGuidance(
        windowID: Int,
        purpose: MCPRunPurpose,
        restrictedTools: Set<String>
    ) -> String {
        if purpose == .agentModeRun {
            return "Window \(windowID) is not available for this Agent Mode run.\n" + agentModeRoutingFailureGuidance()
        }
        if restrictedTools.contains("bind_context") {
            return "Window \(windowID) is not available for this restricted MCP connection.\n" + restrictedConnectionRoutingFailureGuidance()
        }
        return "Window \(windowID) not found or MCP tools not enabled.\n" +
            "Call `bind_context` with `{\"op\":\"list\"}` to see available windows."
    }

    nonisolated static func persistedRoutingAffinityFailureGuidance() -> String {
        "RepoPrompt retained this connection's workspace routing affinity, but no live window currently matches it. The call was rejected instead of routing to another workspace. Retry after the matching workspace/window is restored, or bind the connection explicitly with bind_context."
    }

    private nonisolated static func agentModeRoutingFailureGuidance() -> String {
        "RepoPrompt could not route this Agent Mode MCP call to the active run. " +
            "Retry the tool call once. If it fails again, tell the user the RepoPrompt connection failed and ask them to restart this Agent Mode run."
    }

    private nonisolated static func restrictedConnectionRoutingFailureGuidance() -> String {
        "RepoPrompt could not route this restricted MCP connection. " +
            "Retry once. If it fails again, tell the user the RepoPrompt connection failed and ask them to restart the MCP client or Agent Mode run."
    }

    static func describeToolList(_ names: Set<String>) -> String {
        guard !names.isEmpty else { return "-" }
        return names.sorted().joined(separator: ",")
    }

    static func describeGrantedTools(restricted: Set<String>) -> String {
        if restricted.isEmpty {
            return "all tools"
        }
        return "all except \(describeToolList(restricted))"
    }

    let bootstrapLifecycleTiming: MCPBootstrapLifecycleTiming
    let bootstrapPeerPIDResolver: (@Sendable (Int32) -> Int?)?
    private let defaultDomainHost: MCPDomainHost
    var domainHost: MCPDomainHost {
        #if DEBUG
            if let runtime = AppDomainRuntimeComposition.shared.runtimeForTesting {
                return runtime.domainHost
            }
        #endif
        return defaultDomainHost
    }

    /// The actor remains the sole writer. A synchronous reader at provider composition must see
    /// removal/Stop immediately, before their async cleanup can retract MainActor route mappings.
    final class ConnectionLifecycleState: @unchecked Sendable {
        private let lock = NSLock()
        var enabled = true
        var toolsEnabled: Bool {
            get { lock.withLock { enabled } }
            set { lock.withLock { enabled = newValue } }
        }

        var running = false
        var generation: UInt64 = 0
        private var generationsByID: [UUID: UInt64] = [:]
        private var removingIDs: Set<UUID> = []
        private var watchdogTerminalIDs: Set<UUID> = []
        private var transportTerminalIDs: Set<UUID> = []

        var isRunning: Bool {
            get { lock.withLock { running } }
            set { lock.withLock { running = newValue } }
        }

        var lifecycleGeneration: UInt64 {
            get { lock.withLock { generation } }
            set { lock.withLock { generation = newValue } }
        }

        var connectionGenerations: [UUID: UInt64] {
            get { lock.withLock { generationsByID } }
            _modify {
                lock.lock()
                defer { lock.unlock() }
                yield &generationsByID
            }
        }

        var removingConnections: Set<UUID> {
            get { lock.withLock { removingIDs } }
            _modify {
                lock.lock()
                defer { lock.unlock() }
                yield &removingIDs
            }
        }

        var watchdogTerminalConnections: Set<UUID> {
            get { lock.withLock { watchdogTerminalIDs } }
            _modify {
                lock.lock()
                defer { lock.unlock() }
                yield &watchdogTerminalIDs
            }
        }

        var transportTerminalConnections: Set<UUID> {
            get { lock.withLock { transportTerminalIDs } }
            _modify {
                lock.lock()
                defer { lock.unlock() }
                yield &transportTerminalIDs
            }
        }

        func isLive(connectionID: UUID, generation expectedGeneration: UInt64) -> Bool {
            lock.withLock {
                running && generation == expectedGeneration
                    && generationsByID[connectionID] == expectedGeneration
                    && !removingIDs.contains(connectionID)
                    && !watchdogTerminalIDs.contains(connectionID)
                    && !transportTerminalIDs.contains(connectionID)
            }
        }
    }

    nonisolated let connectionLifecycleState = ConnectionLifecycleState()
    var isRunningState: Bool {
        get { connectionLifecycleState.isRunning }
        set {
            revokeBecomeOverseerActivationProofs()
            connectionLifecycleState.isRunning = newValue
        }
    }

    var lifecycleGeneration: UInt64 {
        get { connectionLifecycleState.lifecycleGeneration }
        set {
            revokeBecomeOverseerActivationProofs()
            connectionLifecycleState.lifecycleGeneration = newValue
        }
    }

    nonisolated var toolsGloballyEnabled: Bool {
        connectionLifecycleState.toolsEnabled
    }

    var isEnabledState: Bool {
        get { toolsGloballyEnabled }
        set {
            revokeBecomeOverseerActivationProofs()
            connectionLifecycleState.toolsEnabled = newValue
        }
    }

    init(
        bootstrapLifecycleTiming: MCPBootstrapLifecycleTiming = .production,
        bootstrapPeerPIDResolver: (@Sendable (Int32) -> Int?)? = nil,
        domainHost: MCPDomainHost = AppDomainRuntimeComposition.shared.runtime.domainHost,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink = NoopAgentSessionLinkCatalogEventSink(),
        executionDiagnosticsSink: any MCPToolExecutionEventSink = NoopMCPToolExecutionEventSink(),
        phaseRecorderFactory: any MCPToolExecutionHandlerPhaseRecorderFactory = NoopMCPToolExecutionHandlerPhaseRecorderFactory()
    ) {
        self.bootstrapLifecycleTiming = bootstrapLifecycleTiming
        self.bootstrapPeerPIDResolver = bootstrapPeerPIDResolver
        defaultDomainHost = domainHost
        self.catalogDiagnosticsSink = catalogDiagnosticsSink
        self.executionDiagnosticsSink = executionDiagnosticsSink
        self.phaseRecorderFactory = phaseRecorderFactory
    }

    // Bootstrap socket server. Startup candidates remain separate until bind/listen and
    // accept-source creation succeed; only bootstrapSocketServer is externally ready.
    var bootstrapStartingSocketServer: BootstrapSocketServer?
    var bootstrapStartingSocketServerLifecycleGeneration: UInt64?
    var bootstrapSocketServer: BootstrapSocketServer?
    var bootstrapSocketServerLifecycleGeneration: UInt64?
    var bootstrapSocketTask: Task<Void, Never>?
    var maintenanceTask: Task<Void, Never>?
    var bootstrapStartInProgress: Bool = false
    var bootstrapStartLifecycleGeneration: UInt64?
    var bootstrapRestartInProgress: Bool = false
    var bootstrapRestartToken: UUID?
    var bootstrapRestartLifecycleGeneration: UInt64?
    var lastBootstrapRestartAt: TimeInterval = -.infinity
    let bootstrapRestartMinInterval: TimeInterval = 2.0
    var bootstrapStartFailures: Int = 0
    var lastBootstrapHealthCheckAt: TimeInterval = -.infinity
    let bootstrapHealthCheckInterval: TimeInterval = 5.0

    func resolvedBootstrapSocketURL() -> URL {
        #if DEBUG
            if let testBootstrapSocketURLOverride {
                return testBootstrapSocketURLOverride
            }
        #endif
        return MCPFilesystemConstants.bootstrapSocketURL()
    }

    #if DEBUG
        enum DebugBootstrapSocketURLOverrideError: Error, Equatable {
            case managerNotFullyStopped
            case overrideAlreadyInstalled
            case overrideNotInstalled
            case overrideMismatch
            case productionSocketURLRejected
        }

        enum DebugLifecycleFenceCheckpoint: Hashable {
            case listenerCandidateRegisteredBeforeStartInvocation
            case listenerStartedBeforeReadyPublication
            case listenerStopReturnedBeforeConditionalClear
            case restartTaskBeforePerform
        }

        private var testBootstrapSocketURLOverride: URL?
        private var debugLifecycleFenceCheckpointsToSuspend: Set<DebugLifecycleFenceCheckpoint> = []
        private var debugSuspendedLifecycleFenceCheckpoints: Set<DebugLifecycleFenceCheckpoint> = []
        private var debugLifecycleFenceCheckpointResumeWaiters: [DebugLifecycleFenceCheckpoint: [CheckedContinuation<Void, Never>]] = [:]
        private var debugBootstrapRestartTaskCompletionCount = 0

        func debugInstallBootstrapSocketURLOverride(_ socketURL: URL) throws {
            try debugRequireFullyStoppedForBootstrapSocketURLOverride()
            let standardizedSocketURL = socketURL.standardizedFileURL
            guard standardizedSocketURL != MCPFilesystemConstants.bootstrapSocketURL().standardizedFileURL else {
                throw DebugBootstrapSocketURLOverrideError.productionSocketURLRejected
            }
            guard testBootstrapSocketURLOverride == nil else {
                throw DebugBootstrapSocketURLOverrideError.overrideAlreadyInstalled
            }
            testBootstrapSocketURLOverride = standardizedSocketURL
        }

        func debugRestoreBootstrapSocketURLOverride(expected socketURL: URL) throws {
            try debugRequireFullyStoppedForBootstrapSocketURLOverride()
            guard let testBootstrapSocketURLOverride else {
                throw DebugBootstrapSocketURLOverrideError.overrideNotInstalled
            }
            guard testBootstrapSocketURLOverride == socketURL.standardizedFileURL else {
                throw DebugBootstrapSocketURLOverrideError.overrideMismatch
            }
            self.testBootstrapSocketURLOverride = nil
        }

        func debugResolvedBootstrapSocketURL() -> URL {
            resolvedBootstrapSocketURL()
        }

        struct DebugTransportState: Equatable, CustomStringConvertible {
            let isRunning: Bool
            let isEnabled: Bool

            var description: String {
                "running=\(isRunning),enabled=\(isEnabled)"
            }
        }

        func debugTransportState() -> DebugTransportState {
            DebugTransportState(isRunning: isRunningState, isEnabled: isEnabledState)
        }

        func debugIsEnabledForBootstrapSocketURLOverride() -> Bool {
            isEnabledState
        }

        func debugSuspendNextLifecycleFenceCheckpoint(_ checkpoint: DebugLifecycleFenceCheckpoint) {
            debugLifecycleFenceCheckpointsToSuspend.insert(checkpoint)
        }

        func debugIsLifecycleFenceCheckpointSuspended(_ checkpoint: DebugLifecycleFenceCheckpoint) -> Bool {
            debugSuspendedLifecycleFenceCheckpoints.contains(checkpoint)
        }

        func debugResumeLifecycleFenceCheckpoint(_ checkpoint: DebugLifecycleFenceCheckpoint) {
            debugLifecycleFenceCheckpointsToSuspend.remove(checkpoint)
            debugSuspendedLifecycleFenceCheckpoints.remove(checkpoint)
            let waiters = debugLifecycleFenceCheckpointResumeWaiters.removeValue(forKey: checkpoint) ?? []
            waiters.forEach { $0.resume() }
        }

        func debugResumeAllLifecycleFenceCheckpoints() {
            let checkpoints = debugLifecycleFenceCheckpointsToSuspend
                .union(debugSuspendedLifecycleFenceCheckpoints)
                .union(debugLifecycleFenceCheckpointResumeWaiters.keys)
            checkpoints.forEach { debugResumeLifecycleFenceCheckpoint($0) }
        }

        func debugLifecycleGenerationForLifecycleFenceTest() -> UInt64 {
            lifecycleGeneration
        }

        func debugBootstrapListenerLifecycleGenerationForLifecycleFenceTest() -> UInt64? {
            bootstrapSocketServerLifecycleGeneration
        }

        func debugBootstrapListenerIdentityForLifecycleFenceTest() -> ObjectIdentifier? {
            bootstrapSocketServer.map(ObjectIdentifier.init)
        }

        func debugBootstrapRestartTaskCompletionCountForLifecycleFenceTest() -> Int {
            debugBootstrapRestartTaskCompletionCount
        }

        func debugConnectionWaiterCountForLifecycleFenceTest() -> Int {
            connectionWaiters.count
        }

        func debugHasMaintenanceTaskForLifecycleFenceTest() -> Bool {
            isRunningState && maintenanceTask != nil
        }

        func debugBootstrapStartFailureCountForLifecycleFenceTest() -> Int {
            bootstrapStartFailures
        }

        func debugRunMaintenanceTickForLifecycleFenceTest() async {
            await maintenanceTick(lifecycleGeneration: lifecycleGeneration)
        }

        func debugHasCurrentBootstrapListenerForLifecycleFenceTest() -> Bool {
            guard let bootstrapSocketServer else { return false }
            return isCurrentBootstrapListener(bootstrapSocketServer, lifecycleGeneration: lifecycleGeneration)
        }

        func debugScheduleDelayedBootstrapRestartForLifecycleFenceTest(delay: TimeInterval) -> Bool {
            lastBootstrapRestartAt = -.infinity
            let tokenBeforeRestart = bootstrapRestartToken
            restartBootstrapSocketServer(
                reason: "DEBUG lifecycle fence test",
                delay: delay,
                lifecycleGeneration: lifecycleGeneration
            )
            return bootstrapRestartToken != tokenBeforeRestart
                && bootstrapRestartLifecycleGeneration == lifecycleGeneration
        }

        func debugSuspendLifecycleFenceCheckpointIfNeeded(_ checkpoint: DebugLifecycleFenceCheckpoint) async {
            guard debugLifecycleFenceCheckpointsToSuspend.remove(checkpoint) != nil else { return }
            debugSuspendedLifecycleFenceCheckpoints.insert(checkpoint)
            await withCheckedContinuation { continuation in
                debugLifecycleFenceCheckpointResumeWaiters[checkpoint, default: []].append(continuation)
            }
            debugSuspendedLifecycleFenceCheckpoints.remove(checkpoint)
        }

        func debugRecordBootstrapRestartTaskCompletion() {
            debugBootstrapRestartTaskCompletionCount += 1
        }

        private func debugRequireFullyStoppedForBootstrapSocketURLOverride() throws {
            guard !isRunningState,
                  bootstrapStartingSocketServer == nil,
                  bootstrapStartingSocketServerLifecycleGeneration == nil,
                  bootstrapSocketServer == nil,
                  bootstrapSocketServerLifecycleGeneration == nil,
                  bootstrapSocketTask == nil,
                  maintenanceTask == nil,
                  !bootstrapStartInProgress,
                  bootstrapStartLifecycleGeneration == nil,
                  !bootstrapRestartInProgress,
                  bootstrapRestartToken == nil,
                  bootstrapRestartLifecycleGeneration == nil,
                  debugLifecycleFenceCheckpointsToSuspend.isEmpty,
                  debugSuspendedLifecycleFenceCheckpoints.isEmpty,
                  debugLifecycleFenceCheckpointResumeWaiters.isEmpty,
                  connections.isEmpty,
                  connectionLifecycleGenerationByID.isEmpty,
                  connectionTasks.isEmpty,
                  pendingConnections.isEmpty,
                  bootstrapReservations.isEmpty,
                  bootstrapAdmissionClaimsBySessionToken.isEmpty,
                  transferredBootstrapSockets.isEmptyAndInactive,
                  connectionWaiters.isEmpty
            else {
                throw DebugBootstrapSocketURLOverrideError.managerNotFullyStopped
            }
        }

        struct DebugConnectionEvent {
            let seq: UInt64
            let timestamp: Date
            let event: String
            let restartID: UUID?
            let connectionID: UUID?
            let clientName: String?
            let normalizedClientID: String?
            let sessionFingerprint: String?
            let windowID: Int?
            let state: String?
            let reason: String?
            let transportIngress: MCPTransportIngressSnapshot?
        }

        struct DebugRunRoutingEvent {
            let seq: UInt64
            let timestamp: Date
            let runID: UUID
            let event: String
            let connectionID: UUID?
            let fields: [String: String]
        }

        struct DebugRetainedTransportIngress {
            let snapshot: MCPTransportIngressSnapshot
            let clientName: String?
            let sessionToken: String?
        }

        struct DebugRestartStatus {
            let restartID: UUID
            var state: String
            var lastError: String?
            var updatedAt: Date
        }

        var debugConnectionHistory: [DebugConnectionEvent] = []
        var debugConnectionHistorySeq: UInt64 = 0
        var debugRunRoutingHistory: [DebugRunRoutingEvent] = []
        var debugRunRoutingHistorySeq: UInt64 = 0
        var debugRunRoutingHistoryDroppedCount = 0
        var debugRestartStatesByID: [UUID: DebugRestartStatus] = [:]
        var debugRetainedTransportIngressByConnectionID: [UUID: DebugRetainedTransportIngress] = [:]
        var debugRetainedTransportIngressOrder: [UUID] = []
        var debugRecordedTransportTerminalConnectionIDs: Set<UUID> = []
        let debugConnectionHistoryLimit = 1000
        let debugRunRoutingHistoryLimit = 1000
        let debugRetainedTransportIngressLimit = 100
        let debugRestartStatusLimit = 50
        var debugResolvedToolOperationOverrides: [String: @Sendable () async throws -> Value] = [:]
        var debugDomainPeerIdentityByConnectionID: [UUID: DebugDomainPeerIdentity] = [:]
        var debugExecutionWatchdogAbortTargets: [UUID: any MCPServerConnection] = [:]
        var debugTerminalRecordDirectoryURLForTesting: URL?
    #endif

    var connections: [UUID: any MCPServerConnection] = [:] {
        willSet {
            revokeBecomeOverseerActivationProofs { route in
                let id = route.connectionID
                return connections[id].map { ObjectIdentifier($0 as AnyObject) }
                    != newValue[id].map { ObjectIdentifier($0 as AnyObject) }
            }
        }
    }

    var connectionsBeingRemoved: Set<UUID> {
        get { connectionLifecycleState.removingConnections }
        _modify {
            guard !becomeOverseerActivationProofs.isEmpty else {
                yield &connectionLifecycleState.removingConnections
                return
            }
            let oldValue = connectionLifecycleState.removingConnections
            var newValue = oldValue
            defer {
                revokeBecomeOverseerActivationProofs {
                    oldValue.contains($0.connectionID) != newValue.contains($0.connectionID)
                }
                connectionLifecycleState.removingConnections = newValue
            }
            yield &newValue
        }
    }

    var executionWatchdogTerminalConnections: Set<UUID> {
        get { connectionLifecycleState.watchdogTerminalConnections }
        _modify {
            guard !becomeOverseerActivationProofs.isEmpty else {
                yield &connectionLifecycleState.watchdogTerminalConnections
                return
            }
            let oldValue = connectionLifecycleState.watchdogTerminalConnections
            var newValue = oldValue
            defer {
                revokeBecomeOverseerActivationProofs {
                    oldValue.contains($0.connectionID) != newValue.contains($0.connectionID)
                }
                connectionLifecycleState.watchdogTerminalConnections = newValue
            }
            yield &newValue
        }
    }

    var transportTerminalConnections: Set<UUID> {
        get { connectionLifecycleState.transportTerminalConnections }
        _modify {
            guard !becomeOverseerActivationProofs.isEmpty else {
                yield &connectionLifecycleState.transportTerminalConnections
                return
            }
            let oldValue = connectionLifecycleState.transportTerminalConnections
            var newValue = oldValue
            defer {
                revokeBecomeOverseerActivationProofs {
                    oldValue.contains($0.connectionID) != newValue.contains($0.connectionID)
                }
                connectionLifecycleState.transportTerminalConnections = newValue
            }
            yield &newValue
        }
    }

    var toolExecutionWatchdogEnvironment = MCPToolExecutionWatchdogEnvironment.continuous()
    var connectionLifecycleGenerationByID: [UUID: UInt64] {
        get { connectionLifecycleState.connectionGenerations }
        _modify {
            guard !becomeOverseerActivationProofs.isEmpty else {
                yield &connectionLifecycleState.connectionGenerations
                return
            }
            let oldValue = connectionLifecycleState.connectionGenerations
            var newValue = oldValue
            defer {
                revokeBecomeOverseerActivationProofs {
                    oldValue[$0.connectionID] != newValue[$0.connectionID]
                }
                connectionLifecycleState.connectionGenerations = newValue
            }
            yield &newValue
        }
    }

    var bootstrapClaimedPIDByConnectionID: [UUID: Int] = [:]
    var bootstrapObservedPeerPIDByConnectionID: [UUID: Int] = [:]
    var bootstrapRunBindingTicketByConnectionID: [UUID: String] = [:]
    var agentsMapApprovedPeers: [UUID: DirectClientPeer] = [:]
    var agentsMapDirectSendService: AgentsMapDirectSendService?

    struct DirectClientPeer: Equatable {
        let identity: MCPApprovalProcessIdentity
        let clientName: String
    }

    struct AutomaticAgentAdmission {
        enum Source {
            case pendingPolicy(key: String, id: UUID)
            case pendingTicket(key: String, id: UUID, ticket: String)
            case liveToken(String)
        }

        let runID: UUID
        let authorityGeneration: UInt64
        let observedHelperPID: Int
        let source: Source
        var helperIdentity: MCPApprovalProcessIdentity?
    }

    /// One initialize handoff only; never a standing connection/name grant.
    var automaticAgentAdmissions: [UUID: AutomaticAgentAdmission] = [:]
    let terminalRecordClaimsByConnectionID = MCPDomainTerminalClaimRegistry<MCPTerminalRecord>()
    var connectionTasks: [UUID: Task<Void, Never>] = [:]
    var pendingConnections: [UUID: String] = [:]

    /// Callback for dashboard updates (connection changes, tool calls, etc.)
    private var onDashboardUpdate: (@Sendable () -> Void)?

    /// Sets the dashboard update callback. Called when connections are added/removed or tool calls complete.
    func setOnDashboardUpdate(_ handler: @escaping @Sendable () -> Void) {
        onDashboardUpdate = handler
    }

    /// Emits a dashboard update notification
    func emitDashboardUpdate() {
        connectionLog("Emitting dashboard update notification")
        onDashboardUpdate?()
    }

    static func toolErrorResult(rawJSON: Bool, message: String) -> CallTool.Result {
        guard rawJSON else { return CallTool.Result.err(message) }
        let value: Value = .object([
            "is_error": .bool(true),
            "error": .string(message)
        ])
        return CallTool.Result(content: [.text(text: ToolOutputFormatter.rawJSONString(value), annotations: nil, _meta: nil)], isError: true)
    }

    static func executionContractToolErrorResult(
        rawJSON: Bool,
        code: String,
        message: String,
        metadata: [String: Value] = [:]
    ) -> CallTool.Result {
        guard rawJSON else { return CallTool.Result.err("\(code): \(message)") }
        var object: [String: Value] = [
            "is_error": .bool(true),
            "code": .string(code),
            "error": .string(message)
        ]
        for (key, value) in metadata {
            object[key] = value
        }
        let value: Value = .object(object)
        return CallTool.Result(content: [.text(text: ToolOutputFormatter.rawJSONString(value), annotations: nil, _meta: nil)], isError: true)
    }

    final class ToolEventObserverDeliveryBarrier: @unchecked Sendable {
        private let lock = NSLock()
        private var activeDeliveryCount = 0
        private var idleContinuations: [CheckedContinuation<Void, Never>] = []

        func beginDeliveries(_ count: Int = 1) {
            guard count > 0 else { return }
            lock.lock()
            activeDeliveryCount += count
            lock.unlock()
        }

        func endDelivery() {
            lock.lock()
            precondition(activeDeliveryCount > 0)
            activeDeliveryCount -= 1
            guard activeDeliveryCount == 0 else {
                lock.unlock()
                return
            }
            let continuations = idleContinuations
            idleContinuations.removeAll(keepingCapacity: true)
            lock.unlock()
            continuations.forEach { $0.resume() }
        }

        func waitUntilIdle() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                guard activeDeliveryCount > 0 else {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                idleContinuations.append(continuation)
                lock.unlock()
            }
        }
    }

    struct ToolObserverUnregistrationState {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// Enhanced tool observer that receives args on call and result on completion.
    /// The manager acquires delivery leases for the captured batch before its first
    /// suspension so unregistration can await callbacks that have not entered yet.
    struct ToolEventObserver: @unchecked Sendable {
        let onCalled: @Sendable (_ invocationID: UUID, _ toolName: String, _ args: [String: Value]?) async -> Void
        let onCompleted: (@Sendable (_ invocationID: UUID, _ toolName: String, _ args: [String: Value]?, _ resultJSON: String, _ isError: Bool) async -> Void)?
        var onOrdinaryActivity: (@Sendable () -> Void)?
        let deliveryBarrier = ToolEventObserverDeliveryBarrier()
    }

    var toolEventObservers: [UUID: [UUID: ToolEventObserver]] = [:]
    var toolObserverUnregistrationsByRunID: [UUID: ToolObserverUnregistrationState] = [:]
    #if DEBUG
        var debugBeforeToolEventObserverDeliveryForTesting: (@Sendable () async -> Void)?
        var debugAfterLegacyCleanupWaiterCapture: (@Sendable (UUID) async -> Void)?
        var debugAnyActiveSessionLinkEndpointsForTesting: Set<DomainAgentSessionLinkEndpointIdentity>?
        var debugOutboundSessionLinkEndpointsForTesting: Set<DomainAgentSessionLinkEndpointIdentity>?
    #endif

    /// Invalidates queued internal-management admission only for this connection.
    /// Installed run renewals also carry their existing run-routing generation.
    var policyGenerationByConnectionID: [UUID: UInt64] = [:]

    /// Per-connection restriction + routing state
    var restrictedToolsByConnection: [UUID: Set<String>] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { restrictedToolsByConnection[$0.connectionID] != newValue[$0.connectionID] } }
    }

    var additionalToolsByConnection: [UUID: Set<String>] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { additionalToolsByConnection[$0.connectionID] != newValue[$0.connectionID] } }
    }

    var runPurposeByConnection: [UUID: MCPRunPurpose] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { runPurposeByConnection[$0.connectionID] != newValue[$0.connectionID] } }
    }

    var resolvedPresentationWindowByConnection: [UUID: Int] = [:]
    var preassignedConnections: Set<UUID> = [] {
        willSet { revokeBecomeOverseerActivationProofs { preassignedConnections.contains($0.connectionID) != newValue.contains($0.connectionID) } }
    }

    /// Tracks the window count at the time each connection was established.
    /// Connections established during single-window mode are auto-bound to that window
    /// and stay bound even when multi-window mode becomes active.
    var windowCountAtConnectionTime: [UUID: Int] = [:]

    /// Snapshot describing a temporary routing/restriction rule for an incoming client connection.
    /// Policies are queued via `installClientConnectionPolicy`, enforced on the next admitted connection
    /// for the matching client/window combination, and cleared automatically after either a one-shot run
    /// or an explicit `clearClientConnectionPolicy` call. `windowID` preserves routing for multi-window
    /// scenarios, while `restrictedTools` and `ttl` gate which tool APIs the connection may invoke before
    /// the policy expires. This keeps Context Builder sandboxes from leaking into shared MCP sessions yet
    /// still allows intentional overrides when necessary.
    struct ClientConnectionPolicy {
        let id: UUID
        let windowID: Int
        let restrictedTools: Set<String>
        let oneShot: Bool
        let reason: String?
        let createdAt: Date
        let ttl: TimeInterval
        /// Run-owned policies are consumed or explicitly revoked at settlement, never by age alone.
        let prunesOnlyAfterSettlement: Bool
        // Tab context for Context Builder agents
        let tabID: UUID?
        let runID: UUID?
        /// Additional tools to expose for this connection (policy-gated tools like ask_user)
        let additionalTools: Set<String>?
        /// Purpose of this run (for UI routing)
        let purpose: MCPRunPurpose
        /// Task label kind for role-aware tool advertisement filtering
        let taskLabelKind: AgentModelCatalog.TaskLabelKind?
        /// Whether role-aware advertisement should allow agent_run/agent_manage for this run
        let allowsAgentExternalControlTools: Bool
        /// When true, only an MCP peer whose verified PID descends from a registered
        /// expected agent PID may consume this queued policy.
        var requiresExpectedAgentPID: Bool
        /// One-shot policies stay queued but unavailable while route installation awaits.
        var reservationConnectionID: UUID?
        var deferredTransport: DeferredTransport?
        /// Optional one-time run-binding ticket for deterministic app-managed child binding (v3).
        var runBindingTicket: String?
        var cleanupReceipt: MCPRunRoutingCleanupReceipt?
    }

    /// Run-scoped policy state captured when the first connection for a run is admitted.
    /// Used to rehydrate later handover/reconnect connections from server-maintained run mapping.
    struct RunConnectionPolicyState: Equatable {
        let windowID: Int
        let workspaceID: UUID?
        let tabID: UUID?
        let restrictedTools: Set<String>
        let additionalTools: Set<String>?
        let purpose: MCPRunPurpose
        let taskLabelKind: AgentModelCatalog.TaskLabelKind?
        let allowsAgentExternalControlTools: Bool
        let updatedAt: Date
        /// Rehydration timestamps are not policy changes. This identity changes only
        /// when semantic policy changes, including rollback or removal/reseeding.
        var admissionRevision = UUID()
        var cleanupReceipt: MCPRunRoutingCleanupReceipt?
        /// Independent-route PIDs belong to this exact registration, not a run-wide side table.
        var expectedAgentPIDsByClient: [String: Set<pid_t>] = [:]
        /// Cleanup provenance only: a live process keeps its captured registrar across refresh.
        /// Old registrars may clear only their transferred PID, never register another one.
        var expectedAgentPIDOriginsByClient: [String: [pid_t: UUID]] = [:]

        func hasSameAdmissionPolicy(as other: Self) -> Bool {
            windowID == other.windowID && workspaceID == other.workspaceID && tabID == other.tabID
                && restrictedTools == other.restrictedTools
                && (additionalTools ?? []) == (other.additionalTools ?? [])
                && purpose == other.purpose && taskLabelKind == other.taskLabelKind
                && allowsAgentExternalControlTools == other.allowsAgentExternalControlTools
        }
    }

    /// Same-process live reconnect affinity keyed by MCP client name + capability token.
    /// The capability token identifies one `repoprompt-mcp` helper process lease. While the
    /// matching run policy remains live, that token is pinned to the run and may only reconnect
    /// to the same run. A different run must use a fresh helper/token.
    struct LiveRunAffinity {
        struct TicketOwner {
            let policyID: UUID
            let helperPID: Int
        }

        var ticketOwner: TicketOwner?
        let windowID: Int
        let runID: UUID
        let purpose: MCPRunPurpose
        let lastSeenAt: Date
    }

    enum AgentPolicyAdmissionReadiness: Equatable {
        case notRequired
        case ready
        case timedOut
    }

    enum PendingPolicyApplicationOutcome: Equatable {
        case applied(runID: UUID?)
        case fallback
        case rejected(runID: UUID?, reason: String)
    }

    struct PendingPolicyRestorePoint {
        let restrictedTools: Set<String>?
        let additionalTools: Set<String>?
        let runPurpose: MCPRunPurpose?
        let windowID: Int?
        let windowAssignment: Int?
        let runID: UUID?
        let runCleanupOwnership: MCPRunRoutingCleanupReceipt.MappingOwnership?
        let wasPreassigned: Bool
        let wasRunAdmitted: Bool
        let runPolicyState: RunConnectionPolicyState?
        let runWindowID: Int?
    }

    var pendingPoliciesByClient: [String: [ClientConnectionPolicy]] = [:]
    #if DEBUG
        var debugShouldSuspendNextPendingPolicyObservation = false
        var debugPendingPolicyObservationIsSuspended = false
        var debugPendingPolicyObservationResumeWaiters: [CheckedContinuation<Void, Never>] = []
        var debugShouldSuspendNextPendingPolicyRouteInstallation = false
        var debugPendingPolicyRouteInstallationIsSuspended = false
        var debugPendingPolicyRouteInstallationResumeWaiters: [CheckedContinuation<Void, Never>] = []
        var debugShouldSuspendNextPendingPolicyCommit = false
        var debugPendingPolicyCommitIsSuspended = false
        var debugPendingPolicyCommitResumeWaiters: [CheckedContinuation<Void, Never>] = []
        var debugShouldSuspendNextConfirmOrFence = false
        var debugConfirmOrFenceIsSuspended = false
        var debugConfirmOrFenceResumeWaiters: [CheckedContinuation<Void, Never>] = []
        var debugShouldSuspendNextConfirmOrFenceBeforeRevocation = false
        var debugConfirmOrFenceBeforeRevocationIsSuspended = false
        var debugConfirmOrFenceBeforeRevocationResumeWaiters: [CheckedContinuation<Void, Never>] = []
        var debugShouldSuspendNextRunCatalogPublicationBeforeMainActor = false
        var debugRunCatalogPublicationBeforeMainActorIsSuspended = false
        var debugRunCatalogPublicationBeforeMainActorResumeWaiters: [CheckedContinuation<Void, Never>] = []
        var debugPendingPolicyReplacementSchedules: [(existing: UUID, replacement: UUID, runID: UUID)] = []
    #endif
    var expectedAgentPIDsByClient: [String: Set<pid_t>] = [:]
    var expectedAgentPIDsByRunID: [UUID: Set<pid_t>] = [:]
    var runPolicyStateByRunID: [UUID: RunConnectionPolicyState] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { runPolicyStateByRunID[$0.runID] != newValue[$0.runID] } }
    }

    var admittedPolicyRunIDs: Set<UUID> = [] {
        willSet { revokeBecomeOverseerActivationProofs { admittedPolicyRunIDs.contains($0.runID) != newValue.contains($0.runID) } }
    }

    var presentationWindowByRun: [UUID: Int] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { presentationWindowByRun[$0.runID] != newValue[$0.runID] } }
    }

    var pendingPolicyApplicationIDByConnectionID: [UUID: UUID] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { pendingPolicyApplicationIDByConnectionID[$0.connectionID] != newValue[$0.connectionID] } }
    }

    var pendingPolicyApplicationIDByRunID: [UUID: UUID] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { pendingPolicyApplicationIDByRunID[$0.runID] != newValue[$0.runID] } }
    }

    private let runRoutingAuthorityGenerations = OSAllocatedUnfairLock(initialState: [UUID: UInt64]())
    var runRoutingAuthorityGenerationByRunID: [UUID: UInt64] {
        get { runRoutingAuthorityGenerations.withLock { $0 } }
        set {
            let oldValue = runRoutingAuthorityGenerationByRunID
            revokeBecomeOverseerActivationProofs { oldValue[$0.runID] != newValue[$0.runID] }
            runRoutingAuthorityGenerations.withLock { $0 = newValue }
        }
    }

    /// Share the actor's generation owner, not a cached projection. The callback may only claim
    /// dispatch; do not run SwiftUI or other application code under this lock.
    nonisolated func claimWorkspaceOpenDispatch(
        token: AgentSessionLinkRunCatalogRouteToken,
        claim: @Sendable () -> Bool
    ) -> Bool {
        runRoutingAuthorityGenerations.withLock { generations in
            generations[token.runID] == token.routingAuthorityGeneration && claim()
        }
    }

    var revocationFenceGenerationByRunID: [UUID: UInt64] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { revocationFenceGenerationByRunID[$0.runID] != newValue[$0.runID] } }
    }

    enum RunCatalogObservationOrigin: Equatable {
        case completeList, invalidation, syntheticDebug, retirement
    }

    var deferredTransports: [UUID: DeferredTransport] = [:]
    /// Only the original cleanup can resume its successor. Run IDs can be reused.
    var deferredCleanupWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    struct RunCatalogSocketIncarnation: Hashable {
        let connectionID: UUID
        let connectionIdentity: ObjectIdentifier
        let lifecycleGeneration: UInt64
    }

    struct RunCatalogListReceipt: Equatable {
        let socket: RunCatalogSocketIncarnation
        let runID: UUID
    }

    struct RunCatalogObservation: Equatable {
        let origin: RunCatalogObservationOrigin
        let runID: UUID
        let observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
        let connectionID: UUID?
        let routingAuthorityGeneration: UInt64?
        let connectionLifecycleGeneration: UInt64?
        let hasAgentSessionLink: Bool?
        let hasAnyActiveLink: Bool?
        let hasActiveOutboundLink: Bool?
        let expectedSurface: Data?
        let returnedSurface: Data?
        let returnedCatalog: [String: [MCP.Tool]]?
        let offerInputs: MCPRunCatalogOfferInputs?
        let offerExpiresAt: Date?
        let projectionRevision: UInt64

        var routeToken: AgentSessionLinkRunCatalogRouteToken? {
            guard let observerEndpoint,
                  let connectionID,
                  let routingAuthorityGeneration,
                  let connectionLifecycleGeneration
            else { return nil }
            return AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: observerEndpoint,
                connectionID: connectionID,
                routingAuthorityGeneration: routingAuthorityGeneration,
                connectionLifecycleGeneration: connectionLifecycleGeneration
            )
        }

        var projection: AgentSessionLinkRunCatalogProjection {
            AgentSessionLinkRunCatalogProjection(
                runID: runID,
                routeToken: routeToken,
                projectionRevision: projectionRevision,
                hasAgentSessionLink: hasAgentSessionLink,
                hasAnyActiveLink: hasAnyActiveLink,
                hasActiveOutboundLink: hasActiveOutboundLink,
                expectedSurface: expectedSurface,
                returnedSurface: returnedSurface,
                returnedCatalog: returnedCatalog,
                offerInputs: offerInputs,
                offerExpiresAt: offerExpiresAt
            )
        }
    }

    private nonisolated static let catalogAdvertisementClock = MCPCatalogAdvertisementClock()

    /// Synchronous producer hook: invalidate before a changed input can cross an actor boundary.
    /// One increment, no scans, notifications, registry, or settings mutation.
    nonisolated static func catalogAdvertisementDidChange() {
        catalogAdvertisementClock.advance()
    }

    nonisolated static var catalogAdvertisementRevision: UInt64 {
        catalogAdvertisementClock.read()
    }

    struct RunCatalogWaiter {
        let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        let minimumRevision: UInt64
        let continuation: CheckedContinuation<AgentSessionLinkRunCatalogWaitOutcome, Never>
        var timeoutTask: Task<Void, Never>?
    }

    var runCatalogObservationByRunID: [UUID: RunCatalogObservation] = [:]
    /// A run observation may be an invalidation, and a socket can move to a new run.
    var runCatalogListSuccessByConnectionID: [UUID: RunCatalogListReceipt] = [:]
    // Projection revisions order delivery; causal watermarks qualify work within one run.
    var runCatalogProjectionRevision: UInt64 = 0
    var nextRunCatalogCausalWatermark: UInt64 = 0
    var runCatalogCausalWatermarkByRunID: [UUID: UInt64] = [:]
    var runCatalogWaitersByRunID: [UUID: [UUID: RunCatalogWaiter]] = [:]

    /// Per-run "route may have changed" pulses for `awaitAuthoritativeRunCatalogRouteToken`.
    ///
    /// A pulse is only a hint to re-run the strict token query; it never carries or implies
    /// authority. The generation closes the gap between a waiter's last query and its parking: a
    /// pulse fired while the query was suspended advances it, so the waiter re-queries at once.
    var runRouteChangeGenerationByRunID: [UUID: UInt64] = [:]
    var runRouteChangeWaitersByRunID: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// 🆕 Per-connection → windowID routing map
    var presentationWindowByConnection: [UUID: Int] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { presentationWindowByConnection[$0.connectionID] != newValue[$0.connectionID] } }
    }

    var windowBindingTransactions: [UUID: (mutex: AsyncMutex, users: Int)] = [:]
    var runIDByConnectionID: [UUID: UUID] = [:] {
        willSet { revokeBecomeOverseerActivationProofs { runIDByConnectionID[$0.connectionID] != newValue[$0.connectionID] } }
    }

    var runCleanupOwnershipByConnectionID: [UUID: MCPRunRoutingCleanupReceipt.MappingOwnership] = [:]
    var displacedRunTeardownByConnectionID: [UUID: DisplacedRunTeardownReceipt] = [:]

    // Connection-lane ownership lives in RepoPromptDomainRuntime.

    // 🆕 Admission control
    var activeConnectionsByClient: [String: Set<UUID>] = [:]
    var clientIDByConnection: [UUID: String] = [:]
    let callLimiters = MCPDomainConnectionCallAdmissionRegistry()

    nonisolated let codeStructureSettlementRegistry = MCPCodeStructureSettlementRegistry()
    nonisolated let toolCardOwnershipLedger = MCPToolCardOwnershipLedger()

    /// The outer observer path owns this indexed key until its callbacks have been enqueued.
    nonisolated func hasPendingToolCardObservations(windowID: Int, runID: UUID) -> Bool {
        toolCardOwnershipLedger.hasOwners(windowID: windowID, runID: runID)
    }

    /// The registry remains the lease owner. This actor keeps only the identity
    /// of a warning projected into each window, so healthy calls do not hop to
    /// the main actor just to inspect or redraw an absent notice.
    struct CodeStructureSettlementLimitNoticeProjection {
        let generation: UInt64
    }

    private var nextCodeStructureSettlementLimitNoticeGeneration: UInt64 = 0
    var codeStructureSettlementLimitNoticeByWindowID: [Int: CodeStructureSettlementLimitNoticeProjection] = [:]

    func recordCodeStructureSettlementLimitNotice(
        windowID: Int
    ) -> CodeStructureSettlementLimitNoticeProjection {
        nextCodeStructureSettlementLimitNoticeGeneration &+= 1
        let projection = CodeStructureSettlementLimitNoticeProjection(
            generation: nextCodeStructureSettlementLimitNoticeGeneration
        )
        codeStructureSettlementLimitNoticeByWindowID[windowID] = projection
        return projection
    }

    /// Rechecks the registry immediately before UI publication. A stale busy
    /// result never leaves a warning behind after the cap has recovered.
    func presentCodeStructureSettlementLimitNotice(
        windowID: Int,
        projection: CodeStructureSettlementLimitNoticeProjection
    ) async {
        let registry = codeStructureSettlementRegistry
        let didPresent = await MainActor.run {
            guard registry.hasReleasedProviderLimitBlockage(windowID: windowID) else {
                // A newer projection may have replaced an already-visible warning
                // before this main-actor hop. Tombstone-clearing this generation
                // also dismisses that older visible projection without allowing
                // either delayed presentation to reappear.
                WindowStatesManager.shared.window(withID: windowID)?
                    .mcpServer.clearCodeStructureSettlementLimitNotice(generation: projection.generation)
                return false
            }
            WindowStatesManager.shared.window(withID: windowID)?
                .mcpServer.presentCodeStructureSettlementLimitNotice(generation: projection.generation)
            return true
        }
        guard !didPresent,
              codeStructureSettlementLimitNoticeByWindowID[windowID]?.generation == projection.generation
        else { return }
        codeStructureSettlementLimitNoticeByWindowID.removeValue(forKey: windowID)
    }

    func clearCodeStructureSettlementLimitNotice(
        windowID: Int,
        projection: CodeStructureSettlementLimitNoticeProjection
    ) async {
        await MainActor.run {
            WindowStatesManager.shared.window(withID: windowID)?
                .mcpServer.clearCodeStructureSettlementLimitNotice(generation: projection.generation)
        }
    }

    /// An admission proves the registry allowed a new provider at that instant.
    /// Recheck when this actor resumes so a newer blocker cannot lose its warning.
    /// The ordinary no-warning path returns without a UI actor hop.
    func takeCodeStructureSettlementLimitNoticeAfterSuccessfulAdmission(
        windowID: Int
    ) -> CodeStructureSettlementLimitNoticeProjection? {
        guard let projection = codeStructureSettlementLimitNoticeByWindowID[windowID],
              !codeStructureSettlementRegistry.hasReleasedProviderLimitBlockage(windowID: windowID)
        else { return nil }
        codeStructureSettlementLimitNoticeByWindowID.removeValue(forKey: windowID)
        return projection
    }

    /// A settlement clears its projection only when the registry's read-only
    /// state says the released-provider cap no longer blocks the window. The
    /// projection token fences delayed UI work; it is not an authority signal.
    func takeCodeStructureSettlementLimitNoticeAfterSettlement(
        slot: MCPCodeStructureSettlementRegistry.Slot
    ) -> CodeStructureSettlementLimitNoticeProjection? {
        guard let projection = codeStructureSettlementLimitNoticeByWindowID[slot.windowID],
              !codeStructureSettlementRegistry.hasReleasedProviderLimitBlockage(windowID: slot.windowID)
        else { return nil }
        codeStructureSettlementLimitNoticeByWindowID.removeValue(forKey: slot.windowID)
        return projection
    }

    #if DEBUG
        var debugAfterDirectAdmissionPendingPublishedForTesting: (@Sendable (UUID) async -> Void)?
        var debugAfterBootstrapPolicyReadinessForTesting: (@Sendable (String) async -> Void)?
        var debugAfterConnectionCallLimiterResolutionForTesting: (@Sendable (UUID) async -> Void)?
        var debugAfterConnectionCallPermitAcquiredForTesting: (@Sendable (UUID) async -> Void)?
        var debugAfterConnectionCallLimiterRejectionForTesting: (@Sendable (UUID) async -> Void)?
        var debugBeforeToolRequestIdentityClaimForTesting: (@Sendable (UUID, JSONRPCBridgeID) async -> Void)?
        var debugBeforeToolResultFormattingForTesting: (@Sendable (UUID, String) async -> Void)?
        var debugBeforeToolCompletionObserversForTesting: (@Sendable (UUID, String) async -> Void)?
        var debugBeforePromptExportPublicationClaimForTesting: (@Sendable (UUID, String) async -> Void)?
        var debugAfterPromptExportProviderEntryForTesting: (@Sendable (UUID, String) async -> Void)?
        var debugAfterPromptExportHostCompletionForTesting: (@Sendable (UUID, String, Duration) -> Void)?
        var debugBeforeAdmissionEvictionCloseForTesting: (@Sendable (UUID) async -> Void)?
        var debugBeforeActiveToolCancellationScanForTesting: (@Sendable (UUID, [UUID]) async -> Void)?
        struct DebugConnectionRemovalOperation {
            let token: UUID
            var waiters: [CheckedContinuation<Void, Never>] = []
        }

        var debugConnectionRemovalOperations: [UUID: DebugConnectionRemovalOperation] = [:]
        var debugAllocatedActiveToolScopeIDsForTesting: Set<UUID> = []
        var debugDuringAdmissionEvictionCloseForTesting: (@Sendable (UUID) async -> Void)?
        var debugAfterAdmissionEvictionRemovalCommittedForTesting: (@Sendable (UUID) async -> Void)?
        var debugBootstrapPredecessorStopGraceSleepForTesting: (@Sendable (Duration) async throws -> Void)?
        var debugMaxGlobalConnectionsForTesting: Int?
        var debugMaxConnectionsPerClientForTesting: Int?
        var debugPreserveOnePerClientForTesting: Bool?
        var debugPressureEvictIdleSecondsForTesting: Int?
    #endif

    /// 🆕 Routing persistence: per-connection metadata
    /// Session key (capabilityToken) for disambiguating multiple client instances
    var capabilityTokenByConnection: [UUID: String] = [:]
    /// Reverse lookup for session token → connection ID (bootstrap socket)
    var connectionIDBySessionToken: [String: UUID] = [:]
    /// Monotonic token-binding generation used to prevent replacement credit from transferring
    /// or resurrecting after a durable session token is rebound.
    var sessionTokenBindingGeneration: [String: UInt64] = [:]
    /// Persisted routing state (survives app restarts)
    var routingState: MCPRoutingState = MCPRoutingStateStore.load()
    #if DEBUG
        var debugRoutingWindowSnapshotOverride: [MCPRoutingWindowSnapshot]?
        var debugSuppressRoutingStatePersistenceForTesting = false

        struct DebugPersistedRoutingFixtureBackup {
            let routingState: MCPRoutingState
            let lastWindowByClientSession: [String: [String: Int]]
            let suppressRoutingStatePersistence: Bool
            let routingWindowSnapshotOverride: [MCPRoutingWindowSnapshot]?
        }

        var debugPersistedRoutingFixtureBackup: DebugPersistedRoutingFixtureBackup?
    #endif
    /// In-memory last window selection per (clientID, sessionKey) for quick access
    /// Outer key is clientID, inner key is sessionKey -> windowID
    var lastWindowByClientSession: [String: [String: Int]] = [:]
    /// Same-process live run reconnect affinity keyed by (clientID, sessionKey).
    var liveRunAffinityByClientSession: [String: [String: LiveRunAffinity]] = [:]
    #if DEBUG
        var debugExactRoutingSessionRestorePoints: [UUID: DebugExactRoutingSessionFixtureRestorePoint] = [:]
    #endif
    /// TTL for routing records (24 hours)
    let routingRecordTTL: TimeInterval = 24 * 60 * 60

    // MARK: - Killed Session Tracking

    /// Session tokens (capabilityTokens) that were explicitly killed from the dashboard.
    /// These sessions should not be allowed to reconnect - the CLI should exit instead of retrying.
    var killedSessionTokens: Set<String> = []

    /// Expiration time for killed session entries (1 hour - long enough for CLI to exit, not permanent)
    let killedSessionTTL: TimeInterval = 3600

    /// Tracks when each session was killed for TTL-based cleanup
    var killedSessionTimestamps: [String: Date] = [:]

    /// ClientIDs (e.g., "claude-ai") that were recently killed by user action from the dashboard.
    /// Brief cooldown to prevent immediate auto-reconnection by the host (e.g., Claude Code).
    var userKilledClientIDs: [String: Date] = [:]

    /// Cooldown period for user-killed clientIDs (5 seconds - just enough to prevent auto-reconnect race)
    let userKilledClientCooldown: TimeInterval = 5.0

    // MARK: - Identity Context & Failure Escalation

    /// Tracks how identity was derived for each connection
    struct ConnectionIdentityContext {
        enum Source {
            case unknown // nothing yet
            case filesystemMeta // from meta.json
            case handshake // from MCP initialize
        }

        var clientName: String?
        var capabilityToken: String?
        var source: Source
        var hasHandshake: Bool
        var lastUpdated: Date
        var verifiedAgentHelper: MCPApprovalProcessIdentity?
    }

    /// Identity context per connection
    var identityContextByConnection: [UUID: ConnectionIdentityContext] = [:]

    /// Identity failure escalation tracking
    var identityFailureWindowStart: Date?
    var identityFailureCount: Int = 0
    let identityFailureWindow: TimeInterval = 300 // 5 min
    let identityFailureThreshold: Int = 3 // 3 failures in 5 min triggers escalation

    /// Callback to notify higher layers (ServerController) of identity escalation
    typealias IdentityEscalationHandler = @Sendable (_ reason: String) -> Void
    private var identityEscalationHandler: IdentityEscalationHandler?

    /// Sets the identity escalation callback
    func setOnIdentityEscalation(_ handler: @escaping IdentityEscalationHandler) {
        identityEscalationHandler = handler
    }

    /// Sets a hook for dashboard updates (tool ownership, connection changes, etc.)
    func setDashboardDidChangeHook(_ hook: @escaping @Sendable () -> Void) {
        dashboardDidChangeHook = hook
    }

    /// 🆕 Connection waiter continuations (replaces polling in waitForNewConnection)
    struct ConnectionWaiter {
        let lifecycleGeneration: UInt64
        let clientName: String?
        let excludeExisting: Set<UUID>
        let continuation: CheckedContinuation<UUID?, Never>
        var timeoutTask: Task<Void, Never>?
    }

    var connectionWaiters: [UUID: ConnectionWaiter] = [:]

    /// Exact active-tool scopes per window. Every scope has an identity so overlapping
    /// connections, cancellation cleanup, and deferred completions cannot clear each other.
    struct ActiveToolScopeRecord {
        let connectionID: UUID
        let toolName: String
        let sequence: UInt64
    }

    struct ActiveToolScopeHandle {
        let windowID: Int
        let scopeID: UUID
    }

    typealias WindowToolDispatchIdentity = MCPWindowToolDispatchIdentity
    typealias ToolDispatchAuthorization = MCPToolDispatchAuthorization

    typealias ToolDispatchAdmissionError = MCPToolDispatchAdmissionError

    var activeToolScopesByWindow: [Int: [UUID: ActiveToolScopeRecord]] = [:]
    var activeToolScopeSequence: UInt64 = 0
    var dashboardDidChangeHook: (@Sendable () -> Void)?

    /// ─────────────  Connection value/stats (for admission fairness)  ─────────────
    struct ConnectionStats {
        let createdAt: Date
        var totalToolCalls: Int
        var lastToolCallAt: Date?
    }

    var connectionStats: [UUID: ConnectionStats] = [:]

    /// ─────────────  Tool call history (for dashboard display)  ─────────────
    struct ToolCallHistoryEntry {
        let timestamp: Date
        let toolName: String
        let clientName: String
        let connectionID: UUID
    }

    var recentToolCallHistory: [ToolCallHistoryEntry] = []
    let maxToolCallHistoryCount = 5
    struct ToolSchemaCacheKey: Hashable {
        let name: String
        let purpose: MCPRunPurpose
        let agentSessionLinkSurface: AgentSessionLinkToolSurface
        let routeProjection: MCPRouteToolSupport.ToolProjection?
        let offersOwnedSubagentCleanup: Bool
    }

    var toolSchemaCache: [ToolSchemaCacheKey: Value] = [:]
    /// Tracks bootstrap connections that have been accepted but not yet committed (registered).
    /// This prevents burst scenarios where multiple concurrent accepts could exceed maxGlobalConnections.
    struct BootstrapAdmissionClaim {
        let connectionID: UUID
        let lifecycleGeneration: UInt64
        var replacementCredit: BootstrapReplacementCredit?
    }

    struct BootstrapReplacementCredit {
        let sessionToken: String
        let predecessorConnectionID: UUID
        let predecessorConnectionIdentity: ObjectIdentifier
        let predecessorLifecycleGeneration: UInt64
        let tokenBindingGeneration: UInt64
    }

    struct BootstrapReservation {
        let connectionID: UUID
        let lifecycleGeneration: UInt64
        let sessionToken: String
        var createdAt: Date
        var replacementCredit: BootstrapReplacementCredit?
        var committingConnection: BootstrapSocketConnectionManager?

        var isCommitting: Bool {
            committingConnection != nil
        }
    }

    struct GlobalAdmissionLoadSnapshot {
        let registeredConnectionCount: Int
        let reservationCount: Int
        let creditedPredecessorConnectionIDs: Set<UUID>

        var replacementCreditCount: Int {
            creditedPredecessorConnectionIDs.count
        }

        var effectiveLoad: Int {
            registeredConnectionCount + reservationCount - replacementCreditCount
        }
    }

    var bootstrapAdmissionClaimsBySessionToken: [String: BootstrapAdmissionClaim] = [:]
    var bootstrapReservations: [UUID: BootstrapReservation] = [:]
    /// Synchronously visible ownership for transferred bootstrap sockets that are
    /// awaiting deferred actor registration.
    let transferredBootstrapSockets = BootstrapTransferredSocketLedger()
    /// Safety-net TTL for reservations (should be released via commit/rollback, but this catches edge cases).
    /// Use a generous value to avoid expiring legitimate reservations under load.
    let bootstrapReservationTTL: TimeInterval = 60.0

    struct WeakBecomeOverseerActivationProof {
        weak var value: MCPBecomeOverseerActivationProof?
    }

    /// Request lifetimes only, not a route/role index. Weak references never retain an invocation.
    var becomeOverseerActivationProofs: [UUID: WeakBecomeOverseerActivationProof] = [:]

    typealias ConnectionApprovalHandler = @Sendable (UUID, MCP.Client.Info) async -> Bool
    var connectionApprovalHandler: ConnectionApprovalHandler?

    private var serviceBindings: [String: Binding<Bool>] = [:]

    // Throttle kill signal cleanup (filesystem operations) to reduce overhead
    var lastKillSignalCleanupAt: Date = .distantPast
    let killSignalCleanupInterval: TimeInterval = 60.0

    /// Maximum entries in toolSchemaCache to prevent unbounded growth
    let maxToolSchemaCacheEntries = 256

    #if DEBUG
        private(set) var debugCatalogHydrationWorkCount = 0
        /// Controlled returned-catalog fixture only; no product advertisement or registration.
        var debugReturnedCatalogToolsForTesting: (@Sendable ([MCP.Tool], Bool) -> [MCP.Tool])?
        func debugSetReturnedCatalogToolsForTesting(_ shape: (@Sendable ([MCP.Tool], Bool) -> [MCP.Tool])?) {
            debugReturnedCatalogToolsForTesting = shape
        }

        var debugCatalogOfferRouteForTesting: (@Sendable (AgentSessionLinkRunCatalogRouteToken?) -> AgentSessionLinkRunCatalogRouteToken?)?

        func debugSetCatalogOfferRouteForTesting(_ transform: (@Sendable (AgentSessionLinkRunCatalogRouteToken?) -> AgentSessionLinkRunCatalogRouteToken?)?) {
            debugCatalogOfferRouteForTesting = transform
        }

        var debugAfterExpectedCatalogSurfaceForTesting: (@Sendable () async -> Void)?
        var debugBeforeCatalogResponseCommitForTesting: (@Sendable () async -> Void)?
        var debugAfterBecomeOverseerProofRegistrationForTesting: (
            @Sendable (UUID, DomainAgentSessionLinkEndpointIdentity) async -> Void
        )?

        func debugSetAfterBecomeOverseerProofRegistrationForTesting(
            _ hook: (@Sendable (UUID, DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        ) {
            debugAfterBecomeOverseerProofRegistrationForTesting = hook
        }

        func debugSetAfterLegacyCleanupWaiterCapture(_ hook: (@Sendable (UUID) async -> Void)?) {
            debugAfterLegacyCleanupWaiterCapture = hook
        }

        func debugSetAfterExpectedCatalogSurfaceForTesting(_ hook: (@Sendable () async -> Void)?) {
            debugAfterExpectedCatalogSurfaceForTesting = hook
        }
    #endif

    #if DEBUG
        func incrementDebugCatalogHydrationWorkCount() {
            debugCatalogHydrationWorkCount += 1
        }
    #endif
}
