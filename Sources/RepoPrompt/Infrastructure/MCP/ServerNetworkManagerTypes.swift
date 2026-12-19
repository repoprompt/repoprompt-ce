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
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

#if DEBUG
    enum DebugDomainPeerIdentity {
        case verified(processID: Int, fingerprint: String)
        case unverified
    }

    var mcpConnectionManagerDebugLoggingEnabled = ProcessInfo.processInfo.environment["REPOPROMPT_MCP_DEBUG"] == "1"
    var mcpRoutingDebugLoggingEnabled = false
    var mcpPolicyDebugLoggingEnabled = false

    func connectionLog(_ message: @autoclosure () -> String) {
        guard mcpConnectionManagerDebugLoggingEnabled else { return }
        print("[MCPConnectionManager] \(message())")
    }

    func mcpACPLog(_ message: @autoclosure () -> String) {
        guard AgentRuntimeProviderService.enableDebugLogging else { return }
        print(message())
    }

    func mcpRoutingLog(_ message: @autoclosure () -> String) {
        guard mcpRoutingDebugLoggingEnabled else { return }
        print("[MCPRouting] \(message())")
    }

    func mcpRoutingInternalDebugLog(_ message: @autoclosure () -> String) {
        mcpRoutingLog(message())
    }

    func mcpPolicyLog(_ message: @autoclosure () -> String) {
        guard mcpPolicyDebugLoggingEnabled else { return }
        print("[MCPPolicy] \(message())")
    }

    func mcpToolTrackingDiagnostic(_ message: @autoclosure () -> String) {
        print("[ClaudeToolTracking] \(message())")
    }
#else
    func connectionLog(_ message: @autoclosure () -> String) {}
    func mcpACPLog(_ message: @autoclosure () -> String) {}
    func mcpRoutingLog(_ message: @autoclosure () -> String) {}
    func mcpRoutingInternalDebugLog(_ message: @autoclosure () -> String) {}
    func mcpPolicyLog(_ message: @autoclosure () -> String) {}
    func mcpToolTrackingDiagnostic(_ message: @autoclosure () -> String) {}
#endif

// MARK: - MCP Run Purpose

public typealias MCPRunPurpose = RepoPromptShared.MCPRunPurpose

typealias MCPExplicitWindowRoutingHint = RepoPromptShared.MCPExplicitWindowRoutingHint

struct MCPRoutingWindowSnapshot: Equatable {
    let workspaceID: UUID?
    let instanceNumber: Int?
    let windowID: Int
}

enum MCPPersistedRoutingResolution {
    case none
    case resolved(windowID: Int)
    case unresolved
}

/// ---------------------------------------------------------------------
/// Shared constants & logger for the connection-layer (ported from iMCP)
/// ---------------------------------------------------------------------
let mcpConnectionManagerLog: Logging.Logger = {
    var logger = Logger(label: "com.repoprompt.mcp.connection")
    #if DEBUG
        logger.logLevel = .debug
    #else
        logger.logLevel = .notice
    #endif
    return logger
}()

enum MCPConnectionStopRaceOutcome {
    case stopped
    case deadlineElapsed
}

actor MCPConnectionStopRace {
    private var outcome: MCPConnectionStopRaceOutcome?
    private var waiters: [CheckedContinuation<MCPConnectionStopRaceOutcome, Never>] = []

    func resolve(_ outcome: MCPConnectionStopRaceOutcome) {
        guard case nil = self.outcome else { return }
        self.outcome = outcome
        let waiters = waiters
        self.waiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: outcome)
        }
    }

    func wait() async -> MCPConnectionStopRaceOutcome {
        if let outcome {
            return outcome
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

// MARK: - Dashboard Models

/// Transport type for MCP connections
enum ConnectionTransport: String, Codable {
    case network
    case filesystem
}

/// Summary state for dashboard display
enum ConnectionStateSummary: String, Codable {
    case setup
    case waiting
    case ready
    case failed
    case cancelled
    case unknown
}

struct ConnectionDashboardActiveToolScope: Codable, Equatable {
    let windowID: Int
    let toolName: String
    let sequence: UInt64
}

/// Dashboard entry for a single connection
struct ConnectionDashboardEntry: Identifiable, Codable {
    let id: UUID
    let clientName: String
    let windowID: Int?
    let transport: ConnectionTransport
    let state: ConnectionStateSummary
    let createdAt: Date
    let lastToolCallAt: Date?
    let totalToolCalls: Int
    let idleSeconds: TimeInterval?
    let hasInFlightCalls: Bool
    let activeToolScope: ConnectionDashboardActiveToolScope?
    let activeToolScopes: [ConnectionDashboardActiveToolScope]
    var activeToolScopeCount: Int {
        activeToolScopes.count
    }

    var activeToolName: String? {
        activeToolScope?.toolName
    }

    var activeToolWindowID: Int? {
        activeToolScope?.windowID
    }

    /// Session key (capabilityToken) for disambiguating multiple client instances
    let sessionKey: String?
}

/// Complete dashboard snapshot from ServerNetworkManager
struct NetworkDashboardSnapshot {
    let isRunning: Bool
    let connections: [ConnectionDashboardEntry]
    let recentToolCalls: [ServerNetworkManager.ToolCallHistoryEntry]
}

/// Debug snapshot of identity context for a connection
struct IdentityContextSnapshot {
    /// How identity was derived
    enum Source: String {
        case unknown
        case filesystemMeta
        case handshake
    }

    let connectionID: UUID
    let clientName: String?
    let capabilityToken: String?
    let source: Source
    let hasHandshake: Bool
    let lastUpdated: Date
}

// The NWConnection-based MCPConnectionManager and Bonjour-based NetworkDiscoveryManager
// previously lived here. They have been fully removed so that the only remaining
// MCPServerConnection implementation is BootstrapSocketConnectionManager (in a separate file).
// No replacement code is needed; we now go directly to ServerNetworkManager.

/// Lock-protected ownership ledger for accepted bootstrap descriptors after handshake
/// ownership transfer but before actor-processed deferred registration. Full shutdown
/// invalidates one lifecycle and drains its descriptors synchronously.
final class BootstrapTransferredSocketLedger: @unchecked Sendable {
    private struct Entry {
        let lifecycleGeneration: UInt64
        let fd: Int32
    }

    private let lock = NSLock()
    private var activeLifecycleGeneration: UInt64?
    private var entriesByConnectionID: [UUID: Entry] = [:]

    func activate(lifecycleGeneration: UInt64) {
        lock.lock()
        activeLifecycleGeneration = lifecycleGeneration
        lock.unlock()
    }

    func publish(connectionID: UUID, lifecycleGeneration: UInt64, fd: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeLifecycleGeneration == lifecycleGeneration,
              entriesByConnectionID[connectionID] == nil
        else { return false }
        entriesByConnectionID[connectionID] = Entry(lifecycleGeneration: lifecycleGeneration, fd: fd)
        return true
    }

    func contains(connectionID: UUID, lifecycleGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeLifecycleGeneration == lifecycleGeneration,
              let entry = entriesByConnectionID[connectionID]
        else { return false }
        return entry.lifecycleGeneration == lifecycleGeneration
    }

    func claim(connectionID: UUID, lifecycleGeneration: UInt64) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard activeLifecycleGeneration == lifecycleGeneration,
              let entry = entriesByConnectionID[connectionID],
              entry.lifecycleGeneration == lifecycleGeneration
        else { return nil }
        entriesByConnectionID.removeValue(forKey: connectionID)
        return entry.fd
    }

    func remove(connectionID: UUID, lifecycleGeneration: UInt64) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entriesByConnectionID[connectionID],
              entry.lifecycleGeneration == lifecycleGeneration
        else { return nil }
        entriesByConnectionID.removeValue(forKey: connectionID)
        return entry.fd
    }

    func invalidateAndDrain(lifecycleGeneration: UInt64) -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        guard activeLifecycleGeneration == lifecycleGeneration else { return [] }
        activeLifecycleGeneration = nil
        let matchingEntries = entriesByConnectionID.filter { $0.value.lifecycleGeneration == lifecycleGeneration }
        for connectionID in matchingEntries.keys {
            entriesByConnectionID.removeValue(forKey: connectionID)
        }
        return matchingEntries.values.map(\.fd)
    }

    var isEmptyAndInactive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeLifecycleGeneration == nil && entriesByConnectionID.isEmpty
    }

    #if DEBUG
        var debugEntryCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return entriesByConnectionID.count
        }
    #endif
}

typealias MCPConnectionCallLane = MCPDomainConnectionCallLane
typealias MCPConnectionCallLimiters = MCPDomainConnectionCallLimiters
typealias MCPConnectionCallLimiterWatchdogDiagnostics = MCPDomainConnectionCallLimiterWatchdogDiagnostics
#if DEBUG
    typealias MCPConnectionCallLimiterDebugSnapshot = MCPDomainConnectionCallLimiterDebugSnapshot
#endif
typealias AsyncLimiter = MCPDomainAsyncLimiter

/// Inputs that can change a returned advertisement, independently of route renewal.
/// Stored only with the existing observation; never a reconstructed or expected catalog.
struct MCPRunCatalogOfferInputs: Equatable {
    let advertisementRevision: UInt64
    let registryID: UUID
    let registryRevision: UInt64
    let selfNoopRegistration: MCPDomainToolRegistrationHandle?
    let outboundRevision: UInt64
    let inboundRevision: UInt64
    let policyRevision: UUID?
    let connectionPolicyRevision: UInt64
    let connectionIdentity: ObjectIdentifier?
    let clientIdentifier: String?

    func matchesExceptRegistryAndLinks(_ other: Self) -> Bool {
        advertisementRevision == other.advertisementRevision && registryID == other.registryID
            && selfNoopRegistration != nil && selfNoopRegistration == other.selfNoopRegistration
            && policyRevision == other.policyRevision && connectionPolicyRevision == other.connectionPolicyRevision
            && connectionIdentity == other.connectionIdentity && clientIdentifier == other.clientIdentifier
    }
}

final class MCPCatalogAdvertisementClock: @unchecked Sendable {
    private let lock = NSLock()
    private var revision: UInt64 = 0

    func read() -> UInt64 {
        lock.withLock { revision }
    }

    func advance() {
        lock.withLock { revision &+= 1 }
    }
}

enum MCPRunRouteAuthorityDecision: Equatable {
    case committed
    case revocationFenced
}

/// Tracks how identity was derived for each connection.
struct MCPConnectionIdentityContext {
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

/// Connection waiter continuations (replaces polling in waitForNewConnection).
struct MCPConnectionWaiter {
    let lifecycleGeneration: UInt64
    let clientName: String?
    let excludeExisting: Set<UUID>
    let continuation: CheckedContinuation<UUID?, Never>
    var timeoutTask: Task<Void, Never>?
}

/// Exact active-tool scopes per window. Every scope has an identity so overlapping
/// connections, cancellation cleanup, and deferred completions cannot clear each other.
struct MCPActiveToolScopeRecord {
    let connectionID: UUID
    let toolName: String
    let sequence: UInt64
}

struct MCPActiveToolScopeHandle {
    let windowID: Int
    let scopeID: UUID
}

/// Connection value/stats (for admission fairness).
struct MCPConnectionStats {
    let createdAt: Date
    var totalToolCalls: Int
    var lastToolCallAt: Date?
}

/// Tool call history (for dashboard display).
struct MCPToolCallHistoryEntry {
    let timestamp: Date
    let toolName: String
    let clientName: String
    let connectionID: UUID
}

/// Tracks bootstrap connections that have been accepted but not yet committed (registered).
/// This prevents burst scenarios where multiple concurrent accepts could exceed maxGlobalConnections.
struct MCPBootstrapAdmissionClaim {
    let connectionID: UUID
    let lifecycleGeneration: UInt64
    var replacementCredit: MCPBootstrapReplacementCredit?
}

struct MCPBootstrapReplacementCredit {
    let sessionToken: String
    let predecessorConnectionID: UUID
    let predecessorConnectionIdentity: ObjectIdentifier
    let predecessorLifecycleGeneration: UInt64
    let tokenBindingGeneration: UInt64
}

struct MCPBootstrapReservation {
    let connectionID: UUID
    let lifecycleGeneration: UInt64
    let sessionToken: String
    var createdAt: Date
    var replacementCredit: MCPBootstrapReplacementCredit?
    var committingConnection: BootstrapSocketConnectionManager?

    var isCommitting: Bool {
        committingConnection != nil
    }
}

struct MCPGlobalAdmissionLoadSnapshot {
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

/// Monotonic timing and sleep dependencies for bootstrap readiness and restart policy.
/// Production uses system uptime; focused lifecycle tests inject deterministic time.
struct MCPBootstrapLifecycleTiming {
    let readinessTimeout: TimeInterval
    let monotonicNow: @Sendable () -> TimeInterval
    let readinessSleep: @Sendable (TimeInterval) async throws -> Void
    let restartSleep: @Sendable (TimeInterval) async throws -> Void

    static let production = MCPBootstrapLifecycleTiming(
        readinessTimeout: 5.0,
        monotonicNow: { ProcessInfo.processInfo.systemUptime },
        readinessSleep: { delay in
            try await Task.sleep(for: .seconds(delay))
        },
        restartSleep: { delay in
            try await Task.sleep(for: .seconds(delay))
        }
    )
}

// Manages all MCP connections using the bootstrap UNIX-domain socket.
// TCP/Bonjour transport has been removed.

#if DEBUG
    extension MCPDomainConnectionCallLimiters {
        func withPermit<T: Sendable>(
            lane: MCPConnectionCallLane,
            toolName: String? = nil,
            lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
            ownerResource: String? = nil,
            ownerWindowID: Int? = nil,
            ownerRunID: String? = nil,
            admissionDeadline: MCPDomainAdmissionDeadline? = nil,
            _ operation: @Sendable () async throws -> T
        ) async throws -> T {
            let queuedSnapshot = await diagnosticsSnapshot(for: lane)
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPToolCall.permitQueued,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    toolName: toolName, outcome: "queued",
                    activeCount: queuedSnapshot.activePermitCount,
                    admissionClass: lane.rawValue,
                    queueDepth: queuedSnapshot.waiterCount + (queuedSnapshot.permits == 0 ? 1 : 0),
                    windowID: ownerWindowID, runID: ownerRunID, ownerResource: ownerResource,
                    permitActive: false, publicationPending: false, terminalBarrier: false
                )
            )
            do {
                let result = try await withPermit(
                    lane: lane,
                    admissionDeadline: admissionDeadline
                ) {
                    let acquiredSnapshot = await self.diagnosticsSnapshot(for: lane)
                    EditFlowPerf.lifecycleEvent(
                        EditFlowPerf.Lifecycle.MCPToolCall.permitAcquired,
                        correlation: lifecycleCorrelation,
                        EditFlowPerf.Dimensions(
                            toolName: toolName, outcome: "acquired",
                            activeCount: acquiredSnapshot.activePermitCount,
                            admissionClass: lane.rawValue,
                            queueDepth: acquiredSnapshot.waiterCount,
                            windowID: ownerWindowID, runID: ownerRunID, ownerResource: ownerResource,
                            permitActive: true, publicationPending: false, terminalBarrier: false
                        )
                    )
                    return try await operation()
                }
                let releasedSnapshot = await diagnosticsSnapshot(for: lane)
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.MCPToolCall.permitReleased, correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(
                        toolName: toolName, outcome: "completed", activeCount: releasedSnapshot.activePermitCount,
                        admissionClass: lane.rawValue, queueDepth: releasedSnapshot.waiterCount,
                        windowID: ownerWindowID, runID: ownerRunID, ownerResource: ownerResource,
                        permitActive: false, publicationPending: true, terminalBarrier: false
                    )
                )
                return result
            } catch {
                let releasedSnapshot = await diagnosticsSnapshot(for: lane)
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.MCPToolCall.permitReleased, correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(
                        toolName: toolName, outcome: error is CancellationError ? "cancelled" : "failed",
                        activeCount: releasedSnapshot.activePermitCount, admissionClass: lane.rawValue,
                        queueDepth: releasedSnapshot.waiterCount, windowID: ownerWindowID, runID: ownerRunID,
                        ownerResource: ownerResource, permitActive: false, publicationPending: true, terminalBarrier: false
                    )
                )
                throw error
            }
        }
    }
#else
    extension MCPDomainConnectionCallLimiters {
        func withPermit<T: Sendable>(
            lane: MCPConnectionCallLane,
            toolName _: String? = nil,
            lifecycleCorrelation _: EditFlowPerf.LifecycleCorrelation? = nil,
            ownerResource _: String? = nil,
            ownerWindowID _: Int? = nil,
            ownerRunID _: String? = nil,
            admissionDeadline: MCPDomainAdmissionDeadline? = nil,
            _ operation: @Sendable () async throws -> T
        ) async throws -> T {
            try await withPermit(
                lane: lane,
                admissionDeadline: admissionDeadline,
                operation
            )
        }
    }
#endif
