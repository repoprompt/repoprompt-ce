import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptInstrumentation

private func acpLeaseLog(_ message: @autoclosure () -> String) {
    guard AgentRuntimeProviderService.enableDebugLogging else { return }
    print(message())
}

enum MCPBootstrapRoutingProgress: String {
    case waitingForChildConnection = "waiting_for_child_connection"
    case childConnectionObserved = "child_connection_observed"
    case waitingForRouting = "waiting_for_routing"
    case routingConfirmed = "routing_confirmed"
    case routingTimeoutBeforeConnection = "routing_timeout_before_connection"
    case routingTimeoutAfterConnection = "routing_timeout_after_connection"
}

typealias MCPBootstrapRoutingProgressReporter = @MainActor @Sendable (
    MCPBootstrapRoutingProgress
) async -> Void

actor MCPBootstrapRoutingProgressLifecycle {
    private let reporter: MCPBootstrapRoutingProgressReporter
    private var childConnectionObserved = false
    private var waitOutcomeFence: MCPRoutingWaitOutcome?
    private var authoritativeOutcome: MCPRoutingWaitOutcome?
    private var deliveryTask: Task<Void, Never>?

    init(reporter: @escaping MCPBootstrapRoutingProgressReporter) {
        self.reporter = reporter
        deliveryTask = Task {
            await reporter(.waitingForChildConnection)
        }
    }

    func recordChildConnectionObserved() {
        guard waitOutcomeFence == nil, authoritativeOutcome == nil, !childConnectionObserved else { return }
        childConnectionObserved = true
        enqueue([.childConnectionObserved, .waitingForRouting])
    }

    /// Fences late waiter callbacks without claiming authority over the lease's final outcome.
    func fenceAfterWaitOutcome(_ outcome: MCPRoutingWaitOutcome) {
        guard waitOutcomeFence == nil else { return }
        waitOutcomeFence = outcome
    }

    func finish(with outcome: MCPRoutingWaitOutcome) async {
        guard authoritativeOutcome == nil else {
            await deliveryTask?.value
            return
        }
        let fence = waitOutcomeFence
        waitOutcomeFence = fence ?? outcome
        authoritativeOutcome = outcome

        let needsObservedBackfill = !childConnectionObserved && (
            outcome == .timedOutAfterConnection
                || outcome == .routed && (
                    fence == .timedOutBeforeConnection
                        || fence == .timedOutAfterConnection
                )
        )
        if needsObservedBackfill {
            childConnectionObserved = true
            enqueue([.childConnectionObserved, .waitingForRouting])
        }

        switch outcome {
        case .routed:
            enqueue([.routingConfirmed])
        case .timedOutBeforeConnection:
            enqueue([.routingTimeoutBeforeConnection])
        case .timedOutAfterConnection:
            enqueue([.routingTimeoutAfterConnection])
        case .failed, .cancelled:
            break
        }

        await deliveryTask?.value
    }

    private func enqueue(_ phases: [MCPBootstrapRoutingProgress]) {
        let previousDelivery = deliveryTask
        let reporter = reporter
        deliveryTask = Task {
            await previousDelivery?.value
            for phase in phases {
                await reporter(phase)
            }
        }
    }
}

/// Specification describing the MCP bootstrap requirements for a single run.
/// Used by both agent-mode and headless discovery paths.
struct MCPBootstrapLeaseSpec {
    let runID: UUID
    let gateID: UUID
    let windowID: Int
    let tabID: UUID?
    let clientName: String?

    let restrictedTools: Set<String>
    let additionalTools: Set<String>?
    let oneShot: Bool
    let reason: String?
    let ttl: TimeInterval
    let purpose: MCPRunPurpose
    /// The task label kind for role-aware tool advertisement filtering.
    /// `nil` for non-role connections (discover, delegate-edit, direct MCP).
    let taskLabelKind: AgentModelCatalog.TaskLabelKind?
    /// Whether this run may see external agent control tools even when role filtering would hide them.
    let allowsAgentExternalControlTools: Bool
    /// When true, the queued policy is reserved until the MCP peer PID is a descendant
    /// of an explicitly registered expected agent process.
    let requiresExpectedAgentPID: Bool
}

/// Typed readiness failures for the MCP bootstrap path.
///
/// ``routingUnavailable`` reports that a run's routing wait ended without a confirmed MCP
/// connection (timeout or routing failure). ``provisioningUnavailable`` is reserved for
/// provisioning validation (MCP server start / config bootstrap) and carries no behavioral
/// guarantees on its own.
enum MCPBootstrapReadinessError: Error, Equatable {
    /// MCP provisioning validation (server start / config bootstrap) could not be completed for the
    /// run. Used by provisioning validation; no behavioral guarantees are attached here.
    case provisioningUnavailable
    /// The run's routing wait ended without a confirmed MCP connection — a timeout, a routing
    /// failure, or a lease that was already released or consumed (its routing signal already taken).
    case routingUnavailable
}

extension MCPBootstrapReadinessError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .provisioningUnavailable:
            "RepoPrompt MCP provisioning could not be completed: the RepoPrompt MCP server entry could not be created or updated in the Codex configuration, so the agent cannot start with RepoPrompt tools."
        case .routingUnavailable:
            "RepoPrompt MCP routing was not confirmed: the run's routing wait ended without an established MCP connection (timeout or routing failure)."
        }
    }
}

/// Unified lease actor for the MCP bootstrap policy and routing lifecycle.
///
/// Policy installation remains serialized across shared MCP client types. PID-owned policies
/// release the process-global gate as soon as the unique run policy is confirmed armed, allowing
/// independent provider processes to initialize concurrently while their routing waits remain isolated.
/// Legacy policies without expected-PID ownership retain release-on-routed serialization.
///
/// ## Lifecycle
/// 1. `acquire()` — registers routing, acquires the gate, installs and arms the policy
/// 2. PID-owned policies release the gate immediately; routing state stays retained by the lease
/// 3. `releaseWhenRouted()` — waits for routing (or timeout) and cleans retained state
/// 4. `cancelAndCleanup(preservingCommittedRoute:)` — emergency cleanup on cancellation. A caller
///    whose agent-mode run outlives the cancelled attempt may keep that run's committed live route.
///
/// ## Additional operations (agent-mode specific)
/// - `releaseWithoutRoutingWait()` — releases gate immediately (when no fresh connection is expected)
/// - `releaseGateForDeferredRouting()` — releases the gate while retaining pending routing/policy state
actor MCPBootstrapLease {
    private let log = Logger(subsystem: "com.repoprompt.mcp", category: "BootstrapLease")

    nonisolated let runID: UUID
    private var spec: MCPBootstrapLeaseSpec
    private let perfRecorder: any AgentModePerfRecording
    private let mcpServerEnabler: (() async -> Bool)?
    private let policyInstaller: (MCPBootstrapLeaseSpec) async -> Void
    private let routingOwner: MCPHostRouteResources?
    private let originatingContextSource: MCPHostRouteResources.ProviderContextSource?
    private let acquisitionDeadline: ContinuousClock.Instant?
    private let processRegistrationProvider: (@MainActor @Sendable () async -> MCPRunRoutingProcessRegistration?)?
    private var routingWaitGeneration: UUID?
    private var cleanupReceipts: [MCPRunRoutingCleanupReceipt] = []
    private let expectedPIDPolicyArmer: (MCPBootstrapLeaseSpec) async -> Bool
    private let policyClearer: (MCPBootstrapLeaseSpec) async -> Void
    private let routingStateOwner: (@MainActor @Sendable () -> Bool)?
    private let routeAuthorityResolver: (MCPBootstrapLeaseSpec) async -> MCPRunRouteAuthorityDecision

    private(set) var lastAcquireWasTimeout = false
    private var hasAcquired = false
    private var hasReleased = false
    private var cleanupRequested = false
    private var ownsGate = false
    private var routingRegistered = false
    private var policyInstalled = false
    private var didSignalRoutingFailure = false
    private var didReleaseGate = false
    /// Lease-local terminal memory survives teardown of the process-global waiter state. Because a
    /// lease is permanently scoped to one immutable run and releaseRouting is one-shot, this cache
    /// cannot confer routing authority on a successor run.
    private var routingTerminalOutcome: MCPRoutingWaitOutcome?
    /// Explicit run-owned route binding state machine for the active policy generation.
    private var routeSession: MCPRunRouteSession?
    // Memoized in-flight cleanup operations backing the joinable clear/teardown (see clearPolicyOnce()).
    private var ownedAcquisitionOperation: Task<Bool, Never>?
    private var policyClearOperation: Task<Void, Never>?
    private var policyReinstallOperation: Task<Void, Never>?
    private var routingCleanupOperation: Task<Void, Never>?
    #if DEBUG
        // Test-only observability for the join probe (see debugWaitForPolicyClearJoiner()).
        private var debugPolicyClearJoinerCount = 0
        private var debugPolicyClearJoinWaiters: [CheckedContinuation<Void, Never>] = []
    #endif

    /// Creates a unified bootstrap lease.
    ///
    /// - Parameters:
    ///   - spec: The run specification (run ID, gate ID, policy parameters, etc.)
    ///   - mcpServerEnabler: Optional hook to ensure the MCP server is started before acquisition.
    ///     Agent-mode provides this; headless flows typically don't need it.
    ///   - policyInstaller: Installs the per-run connection policy. Defaults to calling
    ///     `ServerNetworkManager.shared.installClientConnectionPolicy(...)`.
    ///   - expectedPIDPolicyArmer: Confirms the intended pending policy is uniquely PID-owned.
    ///   - policyClearer: Clears the per-run connection policy on failure, timeout, or cancellation.
    ///     Defaults to calling `ServerNetworkManager.shared.revokeClientConnectionPolicy(...)`, which
    ///     also tears down the run's live routing and catalog observation through
    ///     `cleanupRunRoutingState(for:)` — not merely the pending policy queue.
    ///   - routingStateOwner: Optional attempt fence for shared run state; gate ownership is independent.
    ///   - routeAuthorityResolver: Decides whether the run's route is committed on a live connection.
    ///     Defaults to `ServerNetworkManager.shared.confirmCommittedRunRouteOrFenceRevocation(...)`.
    init(
        spec: MCPBootstrapLeaseSpec,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        mcpServerEnabler: (() async -> Bool)? = nil,
        policyInstaller: ((MCPBootstrapLeaseSpec) async -> Void)? = nil,
        expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)? = nil,
        policyClearer: ((MCPBootstrapLeaseSpec) async -> Void)? = nil,
        routingStateOwner: (@MainActor @Sendable () -> Bool)? = nil,
        routeAuthorityResolver: ((MCPBootstrapLeaseSpec) async -> MCPRunRouteAuthorityDecision)? = nil,
        routingOwner: MCPHostRouteResources? = nil,
        originatingContextSource: MCPHostRouteResources.ProviderContextSource? = nil,
        acquisitionDeadline: ContinuousClock.Instant? = nil,
        processRegistrationProvider: (@MainActor @Sendable () async -> MCPRunRoutingProcessRegistration?)? = nil
    ) {
        self.spec = spec
        runID = spec.runID
        self.perfRecorder = perfRecorder
        self.mcpServerEnabler = mcpServerEnabler
        self.policyInstaller = policyInstaller ?? Self.defaultPolicyInstaller
        self.routingOwner = routingOwner
        self.originatingContextSource = originatingContextSource
        self.acquisitionDeadline = acquisitionDeadline
        self.processRegistrationProvider = processRegistrationProvider
        self.expectedPIDPolicyArmer = expectedPIDPolicyArmer ?? Self.defaultExpectedPIDPolicyArmer
        self.policyClearer = policyClearer ?? Self.defaultPolicyClearer
        self.routingStateOwner = routingStateOwner
        self.routeAuthorityResolver = routeAuthorityResolver ?? Self.defaultRouteAuthorityResolver
    }

    /// Owned routes retain every policy installation (including a same-process retry) in this
    /// existing lease. A stale command can lose admission without losing its cleanup obligations.
    private func installPolicy(reusingProcess: Bool = true) async -> Bool {
        guard let routingOwner else {
            guard originatingContextSource == nil else { return false }
            await policyInstaller(spec)
            return true
        }
        let process = reusingProcess ? await existingProcessRegistration(on: routingOwner) : nil
        guard let generation = routingWaitGeneration,
              let receipt = await Self.installPolicy(
                  spec, routingOwner: routingOwner, originatingContextSource: originatingContextSource,
                  routingWaitGeneration: generation, reusingProcess: process
              )
        else { return false }
        cleanupReceipts.append(receipt)
        routeSession = MCPRunRouteSession(
            runID: spec.runID,
            policyID: receipt.policyID,
            runBindingTicket: receipt.runBindingTicket
        )
        routingTerminalOutcome = nil
        return true
    }

    private func existingProcessRegistration(on routingOwner: MCPHostRouteResources) async -> MCPRunRoutingProcessRegistration? {
        if let explicit = await processRegistrationProvider?() { return explicit }
        #if DEBUG
            if let fixture = await routingOwner.test_existingProcessForBootstrap { return await fixture(spec) }
        #endif
        return nil
    }

    private func armExpectedPIDPolicy() async -> Bool {
        guard let routingOwner else { return await expectedPIDPolicyArmer(spec) }
        guard let receipt = cleanupReceipts.last, let client = spec.clientName else { return false }
        let armed = await ServerNetworkManager.shared.requireExpectedAgentPIDForPendingPolicy(
            for: client, runID: spec.runID, windowID: spec.windowID, registration: receipt,
            onDeferredReservation: { await self.releaseOwnedGate(reason: "deferred_transport_reserved") }
        )
        #if DEBUG
            if armed, let onArmed = await routingOwner.test_afterExpectedPIDPolicyArmed {
                return await onArmed(spec, receipt)
            }
        #endif
        return armed
    }

    private func resolveRouteAuthority() async -> MCPRunRouteAuthorityDecision {
        guard routingOwner != nil else { return await routeAuthorityResolver(spec) }
        guard let receipt = cleanupReceipts.last else { return .revocationFenced }
        return await ServerNetworkManager.shared.confirmCommittedRunRouteOrFenceRevocation(
            runID: spec.runID, windowID: spec.windowID, tabID: spec.tabID, registration: receipt
        )
    }

    private func notifyRoutingFailure() async {
        if routingOwner != nil {
            guard let generation = routingWaitGeneration else { return }
            await MCPRoutingWaiter.notifyFailed(runID: spec.runID, generation: generation)
        } else {
            await MCPRoutingWaiter.notifyFailed(runID: spec.runID)
        }
    }

    /// Explicit run-owned route session for the active policy generation.
    func currentRouteSession() -> MCPRunRouteSession? {
        routeSession
    }

    /// Records that the run's route committed on a verified connection (including when the
    /// child socket later detached cleanly via `peer_eof` before stream teardown).
    func recordCommittedRoute(connectionID: UUID) {
        if let routeSession {
            _ = routeSession.recordAdmitted(connectionID: connectionID)
        } else {
            let session = MCPRunRouteSession(
                runID: spec.runID,
                policyID: cleanupReceipts.last?.policyID,
                runBindingTicket: cleanupReceipts.last?.runBindingTicket
            )
            _ = session.recordAdmitted(connectionID: connectionID)
            routeSession = session
        }
        if routingTerminalOutcome == nil {
            routingTerminalOutcome = .routed
        }
    }

    /// Snapshot of this lease's installed registrations for the originating provider resource.
    /// Nil is the legacy adapter; an empty owned snapshot is not a successful handoff.
    func originatingRoutingCleanupReceipts() -> [MCPRunRoutingCleanupReceipt]? {
        guard routingOwner != nil else { return nil }
        guard let current = cleanupReceipts.last, !current.isConsumed else { return [] }
        return cleanupReceipts.filter { !$0.isConsumed }
    }

    private func clearOwnedPolicies(completedDeferredTurn: Bool) async {
        for receipt in cleanupReceipts {
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt, completedDeferredTurn: completedDeferredTurn)
        }
    }

    /// Default callers own their run scope; cold resumes additionally fence replacement state.
    private func ownsRoutingState() async -> Bool {
        guard let routingStateOwner else { return true }
        return await routingStateOwner()
    }

    // MARK: - Core Lifecycle

    /// Atomically acquires the global gate, registers routing, and installs connection policy.
    /// PID-owned policies release the gate after their unique pending policy is confirmed armed.
    /// Returns `false` if cancelled, the gate could not be acquired, or PID ownership could not be armed.
    func acquire() async -> Bool {
        if originatingContextSource != nil, routingOwner?.identity.routeID != spec.windowID {
            hasReleased = true
            routingTerminalOutcome = .failed(.notRegistered)
            return false
        }
        guard routingOwner != nil else { return await performAcquire() }
        guard !hasReleased else { return false }
        let operation: Task<Bool, Never>
        if let existing = ownedAcquisitionOperation {
            operation = existing
        } else {
            operation = Task { await self.performAcquire() }
            ownedAcquisitionOperation = operation
        }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            // Acquisition belongs to the original attempt. Cancellation requests its stop,
            // while awaiting the task still joins any policy installation already in flight.
            operation.cancel()
        }
    }

    private func performAcquire() async -> Bool {
        if hasReleased {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) acquire() ignored because lease already released")
            return false
        }
        if hasAcquired {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) acquire() returning cached success")
            return true
        }

        let runID = spec.runID
        let gateID = spec.gateID
        acpLeaseLog("[ACP-Runner] lease run=\(runID) gate=\(gateID) acquire() begin client=\(spec.clientName ?? "<none>") window=\(spec.windowID) purpose=\(spec.purpose.rawValue)")

        // Ensure MCP server is started (agent-mode hook)
        if let enabler = mcpServerEnabler {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) enabling MCP server before gate acquire")
            guard await enabler() else {
                acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) MCP server enabler failed")
                await cancelAndCleanup()
                return false
            }
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) MCP server enabler completed")
            if shouldAbortAcquire {
                await cancelAndCleanup()
                return false
            }
        }

        // A deferred controller can outlive the attempt. Wait outside the global gate
        // and before replacing the previous waiter. Installation samples the controller again.
        if let routingOwner, spec.purpose == .agentModeRun,
           MCPClientIdentity.sameFamily(spec.clientName, AgentProviderKind.antigravity.mcpClientNameHint),
           let origin = await existingProcessRegistration(on: routingOwner),
           origin.receipt.routeOwner === routingOwner, origin.receipt.runID == runID
        {
            await ServerNetworkManager.shared.joinDeferredCleanup(origin.receipt)
            guard !shouldAbortAcquire else {
                await cancelAndCleanup()
                return false
            }
        }

        // Register routing state before gate acquisition
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) registering routing waiter")
        if routingOwner != nil {
            routingWaitGeneration = await MCPRoutingWaiter.registerOwned(runID: spec.runID)
        } else {
            routingWaitGeneration = await MCPRoutingWaiter.register(runID: spec.runID)
        }
        routingRegistered = true
        if shouldAbortAcquire {
            await cancelAndCleanup()
            return false
        }
        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "routing_waiter_registered",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "window_id": String(spec.windowID),
                    "tab_id": spec.tabID?.uuidString ?? "nil",
                    "gate_id": spec.gateID.uuidString
                ]
            )
        #endif
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) routing waiter registered")

        return await withTaskCancellationHandler {
            // Atomically wait + acquire the global gate.
            let gateSnapshot = await HeadlessAgentConnectionGate.snapshot()
            await recordDiagnosticEvent(
                "lease_gate_wait_started",
                fields: [
                    "active_gate_id": gateSnapshot.activeConnectionID?.uuidString ?? "nil",
                    "queue_depth": String(gateSnapshot.queueDepth)
                ]
            )
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) waiting to acquire global MCP gate")
            let gateAcquisition = await HeadlessAgentConnectionGate.acquireWithDiagnostics(spec.gateID, until: acquisitionDeadline)
            lastAcquireWasTimeout = gateAcquisition.timedOut
            if gateAcquisition.acquired {
                ownsGate = true
            }
            await recordDiagnosticEvent(
                gateAcquisition.acquired ? "lease_gate_acquired" : "lease_gate_acquire_failed",
                fields: [
                    "active_gate_id_at_start": gateAcquisition.activeConnectionIDAtStart?.uuidString ?? "nil",
                    "queue_depth_at_start": String(gateAcquisition.queueDepthAtStart),
                    "queue_depth_at_acquire": String(gateAcquisition.queueDepthAtAcquire),
                    "wait_duration_ms": String(format: "%.3f", gateAcquisition.waitDurationMS),
                    "timed_out": String(gateAcquisition.timedOut)
                ]
            )
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) global MCP gate acquired=\(gateAcquisition.acquired)")
            if !gateAcquisition.acquired || shouldAbortAcquire {
                acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) acquire() failed, was released, or task cancelled")
                await cancelAndCleanup()
                return false
            }

            // Install per-run connection policy
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) installing connection policy for client=\(spec.clientName ?? "<none>")")
            guard await installPolicy() else {
                await cancelAndCleanup()
                return false
            }
            policyInstalled = true
            if shouldAbortAcquire {
                await cancelAndCleanup()
                return false
            }
            if spec.requiresExpectedAgentPID {
                let policyArmed = await armExpectedPIDPolicy()
                await recordDiagnosticEvent(
                    "lease_expected_pid_policy_armed",
                    fields: ["armed": String(policyArmed)]
                )
                guard policyArmed else {
                    acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) expected-PID policy could not be armed")
                    await cancelAndCleanup()
                    return false
                }
                if shouldAbortAcquire {
                    await cancelAndCleanup()
                    return false
                }
            }
            #if DEBUG
                await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                    runID: spec.runID,
                    event: "lease_policy_ready",
                    fields: [
                        "client_name": spec.clientName ?? "nil",
                        "requires_expected_pid": String(spec.requiresExpectedAgentPID),
                        "window_id": String(spec.windowID),
                        "tab_id": spec.tabID?.uuidString ?? "nil"
                    ]
                )
            #endif
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) connection policy installed")
            if shouldAbortAcquire {
                acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) task cancelled or lease released after policy install")
                await cancelAndCleanup()
                return false
            }

            hasAcquired = true
            if spec.requiresExpectedAgentPID {
                // The pending policy is now uniquely run-scoped and PID-owned. Release the
                // process-global gate before spawning so independent sessions may initialize
                // concurrently; the routing waiter and policy remain owned by this lease.
                await releaseOwnedGate(reason: "expected_pid_policy_armed")
            }
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) acquire() completed")
            return true
        } onCancel: {
            acpLeaseLog("[ACP-Runner] lease run=\(runID) gate=\(gateID) acquire() cancellation handler invoked")
            Task { await self.cancelAndCleanup() }
        }
    }

    /// Re-arms this run's pending connection policy for a replacement provider process.
    ///
    /// `acquire()` installs exactly one one-shot policy, which the first provider process's MCP
    /// child consumes (or would consume) at admission. When a caller retires that process before
    /// dispatch and launches a replacement for the *same* run, the replacement's child needs its own
    /// pending policy or it is refused admission. Installation keeps the one-shot shape: the
    /// installer collapses any unreserved pending policy for this run, so at most one stays queued.
    ///
    /// Valid only between a successful `acquire()` and any release or cleanup; returns `false`
    /// otherwise, or when an expected-PID policy could not be re-armed. Full cleanup joins an
    /// in-flight installation before its final revoke, so a replacement policy cannot outlive Stop.
    func reinstallPolicyForReplacementProcess() async -> Bool {
        guard hasAcquired, !shouldAbortAcquire,
              policyReinstallOperation == nil, policyClearOperation == nil
        else { return false }
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) reinstalling connection policy for a replacement provider process")
        let previousReceipt = cleanupReceipts.last
        let operation = Task {
            defer { self.policyReinstallOperation = nil }
            if self.routingOwner != nil {
                // The old process retains its original registration, including its waiter.
                // A replacement must never borrow that generation after old-process shutdown.
                self.routingWaitGeneration = await MCPRoutingWaiter.registerOwned(runID: self.spec.runID)
            }
            guard !self.shouldAbortAcquire else { return }
            _ = await self.installPolicy(reusingProcess: false)
        }
        policyReinstallOperation = operation
        await operation.value
        guard routingOwner == nil || cleanupReceipts.last != previousReceipt else { return false }
        policyInstalled = true
        guard !shouldAbortAcquire else { return false }
        if spec.requiresExpectedAgentPID {
            let policyArmed = await armExpectedPIDPolicy()
            await recordDiagnosticEvent(
                "lease_expected_pid_policy_rearmed",
                fields: ["armed": String(policyArmed)]
            )
            guard policyArmed, !shouldAbortAcquire else { return false }
        }
        return true
    }

    /// Provider lifetime cleanup, distinct from an attempt's successful routing wait. The
    /// originating provider retains this lease before acquisition starts. Closing that lifetime
    /// prevents new acquisition, joins the original producer (and any replacement installation),
    /// then consumes only its retained registrations. A cancelled cleanup waiter does not cancel
    /// these joins or transfer cleanup to a successor with the same run ID.
    func finishOwnedProviderRouting() async {
        guard routingOwner != nil else { return }
        cleanupRequested = true
        hasReleased = true
        routeSession?.close()
        let acquisition = ownedAcquisitionOperation
        acquisition?.cancel()
        _ = await acquisition?.value
        await clearPolicyOnce()
        await cleanupRoutingOnce()
        await releaseOwnedGate(reason: "provider_disposed")
    }

    // MARK: - Release Strategies

    private enum RoutingWaitSelection {
        case absolute(timeoutMs: Int)
        case adaptive(MCPRoutingWaitPolicy)
        case indefinite
    }

    /// Legacy compatibility API. The Boolean wrapper retains one absolute deadline and
    /// deliberately ignores matching-connection observation.
    @discardableResult
    func releaseWhenRouted(
        timeoutMs: Int = 10000,
        progressReporter: MCPBootstrapRoutingProgressReporter? = nil
    ) async -> Bool {
        let outcome = await releaseRouting(
            selection: .absolute(timeoutMs: timeoutMs),
            progressReporter: progressReporter
        )
        return outcome.routed
    }

    /// Typed adaptive API retained for callers that require bounded readiness.
    func releaseWhenRouted(
        waitPolicy: MCPRoutingWaitPolicy,
        progressReporter: MCPBootstrapRoutingProgressReporter? = nil
    ) async -> MCPRoutingWaitOutcome {
        await releaseRouting(
            selection: .adaptive(waitPolicy),
            progressReporter: progressReporter
        )
    }

    /// Window discovery consumes the provider stream while waiting for a route. Keep the
    /// lease available for a provider retry until the stream and its final context settle.
    /// A replaced generation wakes as cleaned up. Only the new registration may settle it.
    func observeDiscoveryRoute(
        progressReporter: @escaping MCPBootstrapRoutingProgressReporter
    ) async -> MCPRoutingWaitOutcome {
        guard routingOwner != nil, spec.purpose == .discoverRun else {
            return await releaseWhenRoutedIndefinitely(progressReporter: progressReporter)
        }
        await releaseGateForDeferredRouting()
        while !Task.isCancelled, !cleanupRequested, let generation = routingWaitGeneration {
            let progress = MCPBootstrapRoutingProgressLifecycle(reporter: progressReporter)
            let outcome = await MCPRoutingWaiter.waitForRoutingOutcome(
                runID: spec.runID, timeoutSeconds: 0, progressLifecycle: progress, expectedGeneration: generation
            )
            await policyReinstallOperation?.value
            guard !Task.isCancelled, !cleanupRequested else { return .cancelled }
            guard generation == routingWaitGeneration else { continue }
            await progress.finish(with: outcome)
            guard generation == routingWaitGeneration else { continue }
            #if DEBUG
                await recordDiagnosticEvent("route_wait_completed", fields: ["outcome": String(describing: outcome)])
                guard generation == routingWaitGeneration else { continue }
            #endif
            return outcome
        }
        return .cancelled
    }

    /// Waits until routing commits, ownership is lost, or the caller cancels. Elapsed time is not terminal.
    func releaseWhenRoutedIndefinitely(
        progressReporter: MCPBootstrapRoutingProgressReporter? = nil
    ) async -> MCPRoutingWaitOutcome {
        await releaseRouting(
            selection: .indefinite,
            progressReporter: progressReporter
        )
    }

    /// Returns a routing terminal signal that may have arrived before the waiter task enrolled.
    func currentRoutingTerminalOutcome() async -> MCPRoutingWaitOutcome? {
        if let routingTerminalOutcome {
            return routingTerminalOutcome
        }
        if routeSession?.hasCommittedRoute == true {
            return .routed
        }
        if routingOwner != nil, routingWaitGeneration == nil { return .failed(.notRegistered) }
        return await MCPRoutingWaiter.currentTerminalOutcome(
            runID: spec.runID, expectedGeneration: routingOwner == nil ? nil : routingWaitGeneration
        )
    }

    /// A stream can outlive its first routed helper. If the provider retried,
    /// the first helper's terminal event cannot authorize a later attempt.
    func confirmDiscoveryCompletion() async -> Bool {
        guard !cleanupRequested, !Task.isCancelled, spec.purpose == .discoverRun else { return false }
        await policyReinstallOperation?.value
        guard !cleanupRequested, !Task.isCancelled, policyReinstallOperation == nil else { return false }
        guard routingOwner != nil else { return true }
        guard let current = cleanupReceipts.last, ownsCurrentRegistration(current) else { return false }
        guard cleanupReceipts.count > 1 else { return true }
        let routed = await currentRoutingTerminalOutcome()?.routed == true
        guard ownsCurrentRegistration(current) else { return false }
        if !routed {
            guard await resolveRouteAuthorityAtProviderCompletion() == .committed else { return false }
        }
        return ownsCurrentRegistration(current) && !Task.isCancelled
    }

    /// Resolves a provider-boundary race through the same route authority used by bounded waits.
    /// Re-signaling a confirmed route prevents notification lag from parking the indefinite waiter.
    func resolveRouteAuthorityAtProviderCompletion() async -> MCPRunRouteAuthorityDecision {
        guard routingOwner != nil else {
            let decision = await resolveRouteAuthority()
            if decision == .committed { await MCPRoutingWaiter.notifyRouted(runID: spec.runID) }
            return decision
        }
        guard let current = cleanupReceipts.last, ownsCurrentRegistration(current),
              await resolveRouteAuthority() == .committed else { return .revocationFenced }
        return await acknowledgeCommittedRoute(current)
    }

    private func ownsCurrentRegistration(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        !cleanupRequested && policyReinstallOperation == nil && !receipt.isConsumed
            && cleanupReceipts.last == receipt && receipt.routingWaitGeneration == routingWaitGeneration
    }

    /// The network decision belongs to the registration sampled before the actor
    /// hop. Never borrow the waiter assigned to a later installation.
    private func acknowledgeCommittedRoute(_ receipt: MCPRunRoutingCleanupReceipt) async -> MCPRunRouteAuthorityDecision {
        guard ownsCurrentRegistration(receipt), let generation = receipt.routingWaitGeneration else { return .revocationFenced }
        await MCPRoutingWaiter.notifyRouted(runID: spec.runID, generation: generation)
        return ownsCurrentRegistration(receipt) ? .committed : .revocationFenced
    }

    #if DEBUG
        func debugAcknowledgeCommittedRoute(_ receipt: MCPRunRoutingCleanupReceipt) async -> MCPRunRouteAuthorityDecision {
            await acknowledgeCommittedRoute(receipt)
        }
    #endif

    private func releaseRouting(
        selection: RoutingWaitSelection,
        progressReporter: MCPBootstrapRoutingProgressReporter?,
        beforeRoutingCleanup: (@MainActor () async -> Bool)? = nil
    ) async -> MCPRoutingWaitOutcome {
        guard !hasReleased else {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) routing release ignored because lease already released")
            return .failed(.cleanedUp)
        }
        hasReleased = true
        guard await ownsRoutingState() else {
            let outcome: MCPRoutingWaitOutcome = Task.isCancelled ? .cancelled : .failed(.signalled)
            routingTerminalOutcome = outcome
            await releaseOwnedGate(reason: "routing_superseded")
            if routingOwner != nil {
                if policyInstalled { await clearPolicyOnce() }
                if routingRegistered { await cleanupRoutingOnce() }
            }
            return outcome
        }

        let timeoutMs: Int
        let waitPolicy: MCPRoutingWaitPolicy?
        switch selection {
        case let .absolute(value):
            timeoutMs = value
            waitPolicy = nil
        case let .adaptive(policy):
            timeoutMs = 0
            waitPolicy = policy
        case .indefinite:
            timeoutMs = 0
            waitPolicy = nil
        }

        if case .indefinite = selection {
            // PID-owned policies already released the gate during acquire. This also prevents
            // legacy ownership from parking the process-global gate for an unbounded wait.
            await releaseOwnedGate(reason: "indefinite_route_wait")
        }
        let ownedGateBeforeWait = ownsGate
        let progressLifecycle = progressReporter.map {
            MCPBootstrapRoutingProgressLifecycle(reporter: $0)
        }
        if routeSession?.hasCommittedRoute == true {
            var outcome: MCPRoutingWaitOutcome = .routed
            if outcome == .routed,
               let beforeRoutingCleanup,
               await !beforeRoutingCleanup()
            {
                if Task.isCancelled {
                    outcome = .cancelled
                    await cancelAndCleanup()
                } else {
                    outcome = .failed(.signalled)
                    await failAndCleanup()
                }
            }
            routingTerminalOutcome = outcome
            await releaseOwnedGate(reason: outcome.routed ? "routing_completed" : "routing_failed")
            if !outcome.routed, policyInstalled {
                await clearPolicyOnce()
            }
            if routingRegistered {
                await cleanupRoutingOnce()
            }
            routeSession?.close()
            await progressLifecycle?.finish(with: outcome)
            return outcome
        }
        async let pendingReleaseResult = AgentRunCoordinator.shared.releaseGateWhenRouted(
            runID: spec.runID,
            gateID: spec.gateID,
            timeoutMs: timeoutMs,
            waitPolicy: waitPolicy,
            progressLifecycle: progressLifecycle,
            routingWaitGeneration: routingOwner == nil ? nil : routingWaitGeneration
        )

        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "route_wait_started",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "timeout_ms": String(timeoutMs),
                    "adaptive": String(waitPolicy != nil),
                    "gate_id": spec.gateID.uuidString
                ]
            )
        #endif

        let releaseResult = await pendingReleaseResult
        ownsGate = false
        var outcome = releaseResult.routingOutcome
        if await !ownsRoutingState() {
            outcome = Task.isCancelled ? .cancelled : .failed(.signalled)
        }

        // A committed route can cross the waiter deadline before its notification is delivered.
        // Resolve that race through the route owner's conditional revocation fence. A fenced
        // timeout is revoked below through clearPolicyOnce so concurrent cancellation still
        // joins the lease's sole idempotent cleanup operation.
        var routeAuthorityDecision: MCPRunRouteAuthorityDecision?
        switch outcome {
        case .timedOutBeforeConnection, .timedOutAfterConnection:
            routeAuthorityDecision = await resolveRouteAuthority()
            if routeAuthorityDecision == .committed {
                outcome = .routed
            }
        case .routed, .failed, .cancelled:
            break
        }

        if outcome == .routed,
           let beforeRoutingCleanup,
           await !beforeRoutingCleanup()
        {
            if Task.isCancelled {
                outcome = .cancelled
                await cancelAndCleanup()
            } else {
                outcome = .failed(.signalled)
                await failAndCleanup()
            }
        }

        // Publish the finalized result to this run's lease before any awaited diagnostics or
        // cleanup can erase MCPRoutingWaiter's process-global terminal state.
        routingTerminalOutcome = outcome

        if ownedGateBeforeWait || releaseResult.gateRelease.released {
            let gateReleaseReason = switch outcome {
            case .routed:
                "routing_completed"
            case .cancelled:
                "routing_cancelled"
            case .failed:
                "routing_failed"
            case .timedOutBeforeConnection:
                "routing_timeout_before_connection"
            case .timedOutAfterConnection:
                "routing_timeout_after_connection"
            }
            await recordGateRelease(releaseResult.gateRelease, reason: gateReleaseReason)
        }

        if !outcome.routed, policyInstalled,
           routeAuthorityDecision == nil || routeAuthorityDecision == .revocationFenced
        {
            await clearPolicyOnce()
        }
        if routingRegistered {
            await cleanupRoutingOnce()
        }
        routeSession?.close()

        await progressLifecycle?.finish(with: outcome)

        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "route_wait_completed",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "outcome": String(describing: outcome),
                    "gate_id": spec.gateID.uuidString
                ]
            )
        #endif
        return outcome
    }

    /// Fail-closed routing readiness that consumes the typed absolute-deadline core.
    func requireRouting(
        timeoutMs: Int = 10000,
        beforeRoutingCleanup: (@MainActor () async -> Bool)? = nil
    ) async throws {
        let outcome = await releaseRouting(
            selection: .absolute(timeoutMs: timeoutMs),
            progressReporter: nil,
            beforeRoutingCleanup: beforeRoutingCleanup
        )
        switch outcome {
        case .routed:
            return
        case .cancelled:
            throw CancellationError()
        case .failed, .timedOutBeforeConnection, .timedOutAfterConnection:
            throw MCPBootstrapReadinessError.routingUnavailable
        }
    }

    // MARK: - Joinable Cleanup

    /// Clears the per-run connection policy at most once and lets every caller of this helper join
    /// the same in-flight clear: such a caller never returns before a clear started on another path
    /// (e.g. a racing ``cancelAndCleanup()``) has completed. Fast-path exits that skip this helper —
    /// e.g. a repeated call on an already-released lease — are outside that barrier.
    private func clearPolicyOnce(completedDeferredTurn: Bool = false) async {
        if let existing = policyClearOperation {
            // A cancellation joining completion still revokes that exact handoff.
            if !completedDeferredTurn, routingOwner != nil {
                for receipt in cleanupReceipts {
                    await ServerNetworkManager.shared.discardDeferredTransport(receipt)
                }
            }
            #if DEBUG
                debugPolicyClearJoinerCount += 1
                for waiter in debugPolicyClearJoinWaiters {
                    waiter.resume()
                }
                debugPolicyClearJoinWaiters.removeAll()
            #endif
            await existing.value
            return
        }
        let ownsState = if routingOwner != nil { true } else { await ownsRoutingState() }
        // The ownership hop may have let another caller start the single-flight clear.
        if policyClearOperation != nil {
            await clearPolicyOnce()
            return
        }
        guard ownsState else { return }
        let reinstall = policyReinstallOperation
        let operation = Task {
            await reinstall?.value
            if self.routingOwner != nil { await self.clearOwnedPolicies(completedDeferredTurn: completedDeferredTurn) }
            else { await self.policyClearer(self.spec) }
        }
        policyClearOperation = operation
        await operation.value
    }

    /// Tears down routing state at most once; joinable under the same single-flight rule as
    /// ``clearPolicyOnce()``.
    private func cleanupRoutingOnce() async {
        if let existing = routingCleanupOperation {
            await existing.value
            return
        }
        let ownsState = if routingOwner != nil { true } else { await ownsRoutingState() }
        if let existing = routingCleanupOperation {
            await existing.value
            return
        }
        guard ownsState else { return }
        let operation = Task {
            if self.routingOwner != nil {
                if let generation = self.routingWaitGeneration {
                    await MCPRoutingWaiter.cleanup(runID: self.spec.runID, generation: generation)
                }
            } else {
                await AgentRunCoordinator.shared.cleanupRouting(runID: self.spec.runID)
            }
        }
        routingCleanupOperation = operation
        await operation.value
    }

    #if DEBUG
        /// Awaits the next caller joining an in-flight ``clearPolicyOnce()`` operation and returns the
        /// observed joiner count, so tests can deterministically prove a second caller entered the
        /// existing-operation branch while the primary clear is still parked.
        func debugWaitForPolicyClearJoiner() async -> Int {
            if debugPolicyClearJoinerCount == 0 {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    debugPolicyClearJoinWaiters.append(continuation)
                }
            }
            return debugPolicyClearJoinerCount
        }
    #endif

    /// Releases the global connection gate without waiting for a routing signal.
    /// Use this when no fresh connection is expected but we still need to free the gate.
    func releaseWithoutRoutingWait() async {
        if hasReleased {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) releaseWithoutRoutingWait() ignored because lease already released")
            return
        }
        hasReleased = true
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) releasing gate without waiting for routing")
        await releaseOwnedGate(reason: "without_routing_wait")
        await cleanupRoutingOnce()
    }

    /// Releases only the serialized bootstrap gate while retaining the pending run policy.
    /// Use this for ACP runtimes that do not open their MCP transport until the first prompt.
    func releaseGateForDeferredRouting() async {
        if hasReleased {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) releaseGateForDeferredRouting() ignored because lease already released")
            return
        }
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) deferring route wait until provider prompt")
        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "route_wait_deferred",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "gate_id": spec.gateID.uuidString
                ]
            )
        #endif
        await releaseOwnedGate(reason: "deferred_routing")
    }

    /// Cleans up deferred routing state after a prompt-deferred provider reaches a terminal state
    /// without needing to report a bootstrap failure.
    /// A retained controller can also reach this path after a failed control command.
    /// Only a completed turn may supply evidence for the next policy.
    func cleanupDeferredRouting(completedTurn: Bool) async {
        if hasReleased {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) cleanupDeferredRouting() ignored because lease already released")
            return
        }
        cleanupRequested = true
        hasReleased = true
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) cleaning up deferred routing state")
        await performDeferredRoutingCleanup(reason: "deferred_terminal", completedTurn: completedTurn)
    }

    // MARK: - Failure & Cancellation

    /// Hard failure path: signal routing failure and release gate immediately.
    func failAndRelease() async {
        if hasReleased {
            acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) failAndRelease() ignored because lease already released")
            return
        }
        guard await ownsRoutingState() else {
            await failAndCleanup()
            return
        }
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) failAndRelease() signaling routing failure")
        await notifyRoutingFailure()
        _ = await releaseWhenRouted()
    }

    /// Hard failure path variant used by headless flows.
    func failAndCleanup() async {
        cleanupRequested = true
        hasReleased = true
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) failAndCleanup() signaling failure and clearing policy")
        await performCancellationCleanup(reason: "failed", preservesCommittedAgentModeRoute: false)
    }

    /// Cancellation path: signal failure, release any gate ownership that materializes,
    /// clear installed policy, and clean up routing. Cleanup remains retryable while a
    /// queued gate acquisition is still suspended.
    ///
    /// An agent-mode lease is scoped to one turn *attempt*, but providers that keep a process alive
    /// between turns reuse the run ID, so the run's committed route and catalog observation can
    /// predate and outlive this attempt. A caller that knows its run survives the cancellation — for
    /// example an Auto-wake retracted before its provider call on a still-owned process run — passes
    /// `preservingCommittedRoute: true`. The route authority then decides, exactly as the timeout path
    /// already does (see `releaseRouting`): a route still committed on a live connection is kept, and
    /// anything else is fenced and fully revoked. The unapplied one-shot pending policy is left to be
    /// collapsed by the run's next install or pruned by its TTL, as after a successful attempt.
    ///
    /// The default revokes the run, which is correct whenever the cancellation ends the run's scope
    /// (user Stop, provider identity reset, tab or session teardown) or the caller cannot tell.
    func cancelAndCleanup(preservingCommittedRoute: Bool = false) async {
        cleanupRequested = true
        hasReleased = true
        acpLeaseLog("[ACP-Runner] lease run=\(spec.runID) gate=\(spec.gateID) cancelAndCleanup(preservingCommittedRoute: \(preservingCommittedRoute)) signaling failure and releasing gate")
        await performCancellationCleanup(
            reason: "cancelled",
            preservesCommittedAgentModeRoute: preservingCommittedRoute
        )
    }

    private var shouldAbortAcquire: Bool {
        cleanupRequested || hasReleased || Task.isCancelled
    }

    func providerInitializationStarted(provider: String) async {
        await recordDiagnosticEvent(
            "provider_initialization_started",
            fields: ["provider": provider]
        )
    }

    func providerInitializationCompleted(provider: String, outcome: String) async {
        await recordDiagnosticEvent(
            "provider_initialization_completed",
            fields: [
                "provider": provider,
                "outcome": outcome
            ]
        )
    }

    private func releaseOwnedGate(reason: String) async {
        guard ownsGate else { return }
        let result = await HeadlessAgentConnectionGate.completeIfActiveWithDiagnostics(spec.gateID)
        ownsGate = false
        didReleaseGate = didReleaseGate || result.released
        await recordGateRelease(result, reason: reason)
    }

    private func recordGateRelease(
        _ result: HeadlessAgentConnectionGate.ReleaseResult,
        reason: String
    ) async {
        await recordDiagnosticEvent(
            "lease_gate_release",
            fields: [
                "reason": reason,
                "released": String(result.released),
                "active_gate_id_before_release": result.activeConnectionIDBeforeRelease?.uuidString ?? "nil",
                "queue_depth_before_release": String(result.queueDepthBeforeRelease),
                "resumed_waiter": String(result.resumedWaiter)
            ]
        )
    }

    private func recordDiagnosticEvent(
        _ event: String,
        fields: [String: String] = [:]
    ) async {
        #if DEBUG
            var diagnosticFields: [String: String] = [
                "client_name": spec.clientName ?? "nil",
                "connection_id": "nil",
                "gate_id": spec.gateID.uuidString,
                "window_id": String(spec.windowID),
                "tab_id": spec.tabID?.uuidString ?? "nil",
                "requires_expected_pid": String(spec.requiresExpectedAgentPID)
            ]
            for (key, value) in fields {
                diagnosticFields[key] = value
            }
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: event,
                fields: diagnosticFields
            )
            perfRecorder.event(
                "mcp.routing.\(event)",
                tabID: spec.tabID,
                fields: diagnosticFields
            )
        #endif
    }

    private func performCancellationCleanup(reason: String, preservesCommittedAgentModeRoute: Bool) async {
        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "lease_cancelled",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "gate_id": spec.gateID.uuidString,
                    "reason": reason
                ]
            )
        #endif
        let retainsCleanup = if routingOwner != nil { true } else { await ownsRoutingState() }
        guard retainsCleanup else {
            await releaseOwnedGate(reason: reason)
            if let operation = policyClearOperation { await operation.value }
            if let operation = routingCleanupOperation { await operation.value }
            return
        }
        if routingRegistered, !didSignalRoutingFailure {
            didSignalRoutingFailure = true
            await notifyRoutingFailure()
        }
        await releaseOwnedGate(reason: reason)
        if policyInstalled {
            if preservesCommittedAgentModeRoute,
               await cancellationFindsCommittedAgentModeRoute()
            {
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: spec.runID,
                        event: "lease_cancelled_route_preserved",
                        fields: [
                            "client_name": spec.clientName ?? "nil",
                            "gate_id": spec.gateID.uuidString
                        ]
                    )
                #endif
            } else {
                await clearPolicyOnce()
            }
        }
        if routingRegistered {
            await cleanupRoutingOnce()
        }
        routeSession?.close()
        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "lease_cleanup_completed",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "reason": reason,
                    "owns_gate": String(ownsGate),
                    "gate_released": String(didReleaseGate),
                    "routing_cleaned": String(routingCleanupOperation != nil),
                    "policy_installed": String(policyInstalled),
                    "policy_cleared": String(policyClearOperation != nil)
                ]
            )
        #endif
    }

    /// Whether a cancelled attempt found its run's route still committed on a live connection.
    ///
    /// Only agent-mode leases qualify: their run can outlive the attempt. A clear already started on
    /// another path — including one that began while the authority was being sampled — is joined
    /// rather than second-guessed. Not read-only: when the route is not committed the resolver fences
    /// the run, and the caller must then perform the full revoke.
    private func cancellationFindsCommittedAgentModeRoute() async -> Bool {
        guard spec.purpose == .agentModeRun, policyClearOperation == nil,
              await ownsRoutingState()
        else { return false }
        let decision = await resolveRouteAuthority()
        return decision == .committed && policyClearOperation == nil
    }

    private func performDeferredRoutingCleanup(reason: String, completedTurn: Bool) async {
        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "lease_deferred_cleanup",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "gate_id": spec.gateID.uuidString,
                    "reason": reason
                ]
            )
        #endif
        await releaseOwnedGate(reason: reason)
        if policyInstalled {
            await clearPolicyOnce(completedDeferredTurn: completedTurn)
        }
        if routingRegistered {
            await cleanupRoutingOnce()
        }
        routeSession?.close()
        #if DEBUG
            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                runID: spec.runID,
                event: "lease_cleanup_completed",
                fields: [
                    "client_name": spec.clientName ?? "nil",
                    "reason": reason,
                    "owns_gate": String(ownsGate),
                    "gate_released": String(didReleaseGate),
                    "routing_cleaned": String(routingCleanupOperation != nil),
                    "policy_installed": String(policyInstalled),
                    "policy_cleared": String(policyClearOperation != nil)
                ]
            )
        #endif
    }

    // MARK: - Default Policy Hooks

    private static let defaultExpectedPIDPolicyArmer: (MCPBootstrapLeaseSpec) async -> Bool = { spec in
        guard spec.requiresExpectedAgentPID, let clientName = spec.clientName else {
            return !spec.requiresExpectedAgentPID
        }
        return await ServerNetworkManager.shared.requireExpectedAgentPIDForPendingPolicy(
            for: clientName,
            runID: spec.runID,
            windowID: spec.windowID
        )
    }

    private static let defaultPolicyInstaller: (MCPBootstrapLeaseSpec) async -> Void = { spec in
        _ = await MCPBootstrapLease.installPolicy(spec, routingOwner: nil, routingWaitGeneration: nil)
    }

    private static func installPolicy(
        _ spec: MCPBootstrapLeaseSpec, routingOwner: MCPHostRouteResources?,
        originatingContextSource: MCPHostRouteResources.ProviderContextSource? = nil, routingWaitGeneration: UUID?,
        reusingProcess: MCPRunRoutingProcessRegistration? = nil
    ) async -> MCPRunRoutingCleanupReceipt? {
        guard let clientName = spec.clientName else { return nil }
        return await ServerNetworkManager.shared.installClientConnectionPolicy(
            for: clientName,
            windowID: spec.windowID,
            restrictedTools: spec.restrictedTools,
            oneShot: spec.oneShot,
            reason: spec.reason,
            ttl: spec.ttl,
            tabID: spec.tabID,
            runID: spec.runID,
            additionalTools: spec.additionalTools,
            purpose: spec.purpose,
            taskLabelKind: spec.taskLabelKind,
            allowsAgentExternalControlTools: spec.allowsAgentExternalControlTools,
            requiresExpectedAgentPID: spec.requiresExpectedAgentPID,
            prunesOnlyAfterSettlement: spec.purpose == .discoverRun,
            routingOwner: routingOwner, originatingContextSource: originatingContextSource,
            routingWaitGeneration: routingWaitGeneration, reusingProcess: reusingProcess
        )
    }

    private static let defaultPolicyClearer: (MCPBootstrapLeaseSpec) async -> Void = { spec in
        guard let clientName = spec.clientName else { return }
        await ServerNetworkManager.shared.revokeClientConnectionPolicy(
            for: clientName,
            windowID: spec.windowID,
            runID: spec.runID
        )
    }

    private static let defaultRouteAuthorityResolver: (MCPBootstrapLeaseSpec) async -> MCPRunRouteAuthorityDecision = { spec in
        await ServerNetworkManager.shared.confirmCommittedRunRouteOrFenceRevocation(
            runID: spec.runID,
            windowID: spec.windowID,
            tabID: spec.tabID
        )
    }
}
