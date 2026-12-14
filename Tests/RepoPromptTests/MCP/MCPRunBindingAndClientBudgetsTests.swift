import Foundation
import os
@testable import RepoPromptApp
import RepoPromptCodexProvider
@testable import RepoPromptMCPServer
import RepoPromptShared
import XCTest

final class MCPRunBindingAndClientBudgetsTests: XCTestCase {
    // MARK: - Pillar 1: Run-Owned Route Binding

    func testRunRouteSessionLifecyclePreservesCommittedRouteAcrossOrderlyDetachAndReplacement() {
        let runID = UUID()
        let policyID = UUID()
        let firstConnection = UUID()
        let replacementConnection = UUID()
        let unrelatedConnection = UUID()

        let session = MCPRunRouteSession(
            runID: runID,
            policyID: policyID,
            runBindingTicket: "ticket-abc"
        )
        XCTAssertEqual(session.state, .pending)
        XCTAssertFalse(session.hasCommittedRoute)
        XCTAssertNil(session.activeConnectionID)
        XCTAssertNil(session.lastCommittedConnectionID)

        XCTAssertTrue(session.recordAdmitted(connectionID: firstConnection))
        XCTAssertEqual(session.state, .admitted(connectionID: firstConnection))
        XCTAssertTrue(session.hasCommittedRoute)
        XCTAssertEqual(session.activeConnectionID, firstConnection)
        XCTAssertEqual(session.lastCommittedConnectionID, firstConnection)

        // Detaching an unrelated connection must not clear the admitted connection.
        XCTAssertFalse(session.recordDetached(connectionID: unrelatedConnection))
        XCTAssertEqual(session.state, .admitted(connectionID: firstConnection))

        // Orderly peer_eof detach keeps committed route proof intact.
        XCTAssertTrue(session.recordDetached(connectionID: firstConnection))
        XCTAssertEqual(session.state, .detached(connectionID: firstConnection))
        XCTAssertTrue(session.hasCommittedRoute)
        XCTAssertNil(session.activeConnectionID)
        XCTAssertEqual(session.lastCommittedConnectionID, firstConnection)

        // Late failure signal cannot overwrite an already-committed route.
        XCTAssertFalse(session.recordFailed(.signalled))
        XCTAssertTrue(session.hasCommittedRoute)

        // Replacement connection can re-enter `.admitted`.
        XCTAssertTrue(session.recordAdmitted(connectionID: replacementConnection))
        XCTAssertEqual(session.state, .admitted(connectionID: replacementConnection))
        XCTAssertEqual(session.activeConnectionID, replacementConnection)

        session.close()
        XCTAssertEqual(session.state, .closed)
        XCTAssertFalse(session.hasCommittedRoute)
        XCTAssertFalse(session.recordAdmitted(connectionID: UUID()))
    }

    func testRoutingWaiterOwnedRegistrationDoesNotExpireRoutedStateAfter120Seconds() async {
        let nowLock = OSAllocatedUnfairLock(initialState: Duration.zero)
        let expiryTriggered = OSAllocatedUnfairLock(initialState: 0)
        let clock = MCPRoutingWaitClock(
            now: { nowLock.withLock { $0 } },
            sleep: { duration in
                nowLock.withLock { $0 += duration }
                expiryTriggered.withLock { $0 += 1 }
            }
        )
        let waiter = MCPRoutingWaiter(clock: clock)

        let ownedRunID = UUID()
        let ownedGeneration = await waiter.registerOwned(runID: ownedRunID)
        let connectionID = UUID()
        await waiter.notifyRouted(runID: ownedRunID, generation: ownedGeneration, connectionID: connectionID)

        // Advance well beyond the legacy TTL before observing the owned result.
        nowLock.withLock { $0 += .seconds(360) }
        let ownedOutcome = await waiter.currentTerminalOutcome(runID: ownedRunID, expectedGeneration: ownedGeneration)
        let committedID = await waiter.committedConnectionID(runID: ownedRunID, expectedGeneration: ownedGeneration)
        XCTAssertEqual(ownedOutcome, .routed)
        XCTAssertEqual(committedID, connectionID)
        XCTAssertEqual(expiryTriggered.withLock { $0 }, 0, "Owned registrations must not schedule a 120s TTL expiry")

        // Explicit cleanup still removes the owned registration.
        await waiter.cleanup(runID: ownedRunID, generation: ownedGeneration)
        let afterCleanup = await waiter.currentTerminalOutcome(runID: ownedRunID, expectedGeneration: ownedGeneration)
        XCTAssertEqual(afterCleanup, .failed(.cleanedUp))

        // Legacy unowned registrations retain bounded TTL expiry.
        let legacyRunID = UUID()
        _ = await waiter.register(runID: legacyRunID)
        await waiter.notifyRouted(runID: legacyRunID)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await waiter.currentTerminalOutcome(runID: legacyRunID) != nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertGreaterThanOrEqual(expiryTriggered.withLock { $0 }, 1)
        let legacyOutcome = await waiter.currentTerminalOutcome(runID: legacyRunID)
        XCTAssertNil(legacyOutcome)
    }

    @MainActor
    func testWindowDiscoveryFollowsOnlyTheCurrentAttemptAcrossProviderRetry() async throws {
        let route = MCPHostRouteResources(identity: .legacyWindow(MCPRouteIdentityAllocator.allocateWindowID()), coordinator: nil)
        let runID = UUID()
        let lease = MCPBootstrapLease(
            spec: MCPBootstrapLeaseSpec(
                runID: runID, gateID: UUID(), windowID: route.identity.routeID, tabID: UUID(),
                clientName: "window-discovery-\(runID.uuidString)", restrictedTools: [], additionalTools: nil,
                oneShot: true, reason: "discovery retry", ttl: 60, purpose: .discoverRun, taskLabelKind: nil,
                allowsAgentExternalControlTools: false, requiresExpectedAgentPID: true
            ),
            routingOwner: route
        )
        addTeardownBlock { await lease.finishOwnedProviderRouting() }
        let acquired = await lease.acquire()
        XCTAssertTrue(acquired)
        let first = await lease.originatingRoutingCleanupReceipts()?.last
        let oldGeneration = try XCTUnwrap(first?.routingWaitGeneration)
        let observation = Task { await lease.observeDiscoveryRoute { _ in } }
        defer { observation.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await MCPRoutingWaiter.debugContinuationCount(runID: runID) == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        let observers = await MCPRoutingWaiter.debugContinuationCount(runID: runID)
        XCTAssertEqual(observers, 1)
        let replaced = await lease.reinstallPolicyForReplacementProcess()
        XCTAssertTrue(replaced)
        let next = await lease.originatingRoutingCleanupReceipts()?.last
        let current = try XCTUnwrap(next?.routingWaitGeneration)
        XCTAssertNotEqual(oldGeneration, current)
        XCTAssertNotEqual(first?.runBindingTicket, next?.runBindingTicket)
        #if DEBUG
            let lateCommit = try await lease.debugAcknowledgeCommittedRoute(XCTUnwrap(first))
            XCTAssertEqual(lateCommit, .revocationFenced)
            let pending = await lease.currentRoutingTerminalOutcome()
            XCTAssertNil(pending)
        #endif
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: oldGeneration, connectionID: UUID())
        let stale = await lease.currentRoutingTerminalOutcome()
        XCTAssertNil(stale)
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: current, connectionID: UUID())
        let outcome = await observation.value
        XCTAssertEqual(outcome, .routed)
        let confirmed = await lease.confirmDiscoveryCompletion()
        XCTAssertTrue(confirmed)

        // A retry can still replace the provider after the waiter finishes.
        let replacedAgain = await lease.reinstallPolicyForReplacementProcess()
        XCTAssertTrue(replacedAgain)
        let inherited = await lease.confirmDiscoveryCompletion()
        XCTAssertFalse(inherited, "An unrouted replacement cannot inherit the earlier provider's success")
        await lease.finishOwnedProviderRouting()
        let afterCleanup = await MCPRoutingWaiter.generation(runID: runID)
        XCTAssertNil(afterCleanup)
    }

    func testDiscoverRunRetryCollapsesStalePendingPolicyAndArmsExpectedPID() async throws {
        let manager = ServerNetworkManager.shared
        let runID = UUID()
        let tabID = UUID()
        let windowID = 987_651
        let clientName = "discover-retry-collapse-\(UUID().uuidString)"
        addTeardownBlock {
            await manager.revokeClientConnectionPolicy(for: clientName, windowID: windowID, runID: runID)
        }

        let firstReceipt = await manager.installClientConnectionPolicy(
            for: clientName,
            windowID: windowID,
            restrictedTools: [],
            oneShot: true,
            reason: "discover-attempt-1",
            ttl: 60,
            tabID: tabID,
            runID: runID,
            purpose: .discoverRun,
            requiresExpectedAgentPID: true,
            prunesOnlyAfterSettlement: true
        )
        let first = try XCTUnwrap(firstReceipt)
        XCTAssertNotNil(first.runBindingTicket)

        // Attempt 2 replaces the unconsumed one-shot `.discoverRun` policy for the same runID.
        let secondReceipt = await manager.installClientConnectionPolicy(
            for: clientName,
            windowID: windowID,
            restrictedTools: [],
            oneShot: true,
            reason: "discover-attempt-2",
            ttl: 60,
            tabID: tabID,
            runID: runID,
            purpose: .discoverRun,
            requiresExpectedAgentPID: true,
            prunesOnlyAfterSettlement: true
        )
        let second = try XCTUnwrap(secondReceipt)
        XCTAssertNotNil(second.runBindingTicket)
        XCTAssertNotEqual(first.runBindingTicket, second.runBindingTicket)

        let pending = await manager.debugPendingPolicySnapshot(for: clientName)
        XCTAssertEqual(pending.count, 1, "Unconsumed .discoverRun policy must collapse on same-run retry")
        XCTAssertEqual(pending.first?.runID, runID)

        let armed = await manager.requireExpectedAgentPIDForPendingPolicy(
            for: clientName,
            runID: runID,
            windowID: windowID
        )
        XCTAssertTrue(armed, "requireExpectedAgentPIDForPendingPolicy must succeed with matchedCount == 1 after retry collapse")
    }

    func testRunBindingTicketMatchesDeterministicallyAndFailsClosedWhenInvalid() async throws {
        let manager = ServerNetworkManager.shared
        let runID = UUID()
        let windowID = 987_652
        let clientName = "ticket-binding-client-\(UUID().uuidString)"
        let validConnectionID = UUID()
        let invalidTicketConnectionID = UUID()
        addTeardownBlock {
            await manager.debugSetBootstrapRunBindingTicketForTesting(nil, connectionID: validConnectionID)
            await manager.debugSetBootstrapRunBindingTicketForTesting(nil, connectionID: invalidTicketConnectionID)
            await manager.revokeClientConnectionPolicy(for: clientName, windowID: windowID, runID: runID)
        }

        // Install a PID-gated policy WITHOUT registering any expected PID — the v3 ticket alone must bind it.
        let receipt = await manager.installClientConnectionPolicy(
            for: clientName,
            windowID: windowID,
            restrictedTools: ["edit_file"],
            oneShot: true,
            reason: "discover-ticket-test",
            ttl: 60,
            tabID: nil,
            runID: runID,
            purpose: .discoverRun,
            requiresExpectedAgentPID: true,
            prunesOnlyAfterSettlement: true
        )
        let ticket = try XCTUnwrap(receipt?.runBindingTicket)

        // An unknown ticket must fail closed immediately and never fall through to `.fallback`.
        await manager.debugSetBootstrapRunBindingTicketForTesting(
            "bogus-unknown-ticket",
            connectionID: invalidTicketConnectionID,
            pendingClientName: clientName
        )
        let invalidOutcome = await manager.applyPendingPolicyIfAvailable(
            clientName: clientName,
            connectionID: invalidTicketConnectionID,
            clientPid: nil,
            pidGateTimeout: 0.05,
            requireRunRouting: false
        )
        XCTAssertEqual(invalidOutcome, .rejected(runID: nil, reason: "invalid_run_binding_ticket"))

        await manager.debugSetBootstrapRunBindingTicketForTesting(ticket, connectionID: invalidTicketConnectionID)
        let wrongProvider = await manager.applyPendingPolicyIfAvailable(
            clientName: "another-provider", connectionID: invalidTicketConnectionID,
            requireRunRouting: false
        )
        XCTAssertEqual(wrongProvider, .rejected(runID: nil, reason: "invalid_run_binding_ticket"))

        // The exact issued ticket consumes the policy deterministically without PID ancestry.
        await manager.debugSetBootstrapRunBindingTicketForTesting(
            ticket,
            connectionID: validConnectionID,
            pendingClientName: clientName
        )
        let validOutcome = await manager.applyPendingPolicyIfAvailable(
            clientName: clientName,
            connectionID: validConnectionID,
            clientPid: nil,
            pidGateTimeout: 0.05,
            requireRunRouting: false
        )
        XCTAssertEqual(validOutcome, .applied(runID: runID))

        // Reusing the consumed one-shot ticket must fail closed.
        let replayConnectionID = UUID()
        await manager.debugSetBootstrapRunBindingTicketForTesting(
            ticket,
            connectionID: replayConnectionID,
            pendingClientName: clientName
        )
        let replayOutcome = await manager.applyPendingPolicyIfAvailable(
            clientName: clientName,
            connectionID: replayConnectionID,
            clientPid: nil,
            pidGateTimeout: 0.05,
            requireRunRouting: false
        )
        await manager.debugSetBootstrapRunBindingTicketForTesting(nil, connectionID: replayConnectionID)
        XCTAssertEqual(replayOutcome, .rejected(runID: nil, reason: "invalid_run_binding_ticket"))
    }

    func testBootstrapInstructionsFollowTheTicketWhenSameClientHelpersArriveInReverseOrder() async throws {
        let manager = ServerNetworkManager.shared
        let client = "parallel-purpose-\(UUID().uuidString)"
        let window = 987_655
        let discoverID = UUID()
        let agentID = UUID()
        addTeardownBlock {
            for id in [discoverID, agentID] {
                await manager.revokeClientConnectionPolicy(for: client, windowID: window, runID: id)
            }
            await manager.debugClearPersistedRoutingState(for: client)
        }
        func install(_ id: UUID, purpose: MCPRunPurpose) async throws -> String {
            let receipt = await manager.installClientConnectionPolicy(
                for: client, windowID: window, restrictedTools: ["edit_file"], oneShot: true,
                runID: id, purpose: purpose, requiresExpectedAgentPID: true, prunesOnlyAfterSettlement: true
            )
            return try XCTUnwrap(receipt?.runBindingTicket)
        }
        let discover = try await install(discoverID, purpose: .discoverRun)
        let agent = try await install(agentID, purpose: .agentModeRun)
        for (ticket, expected) in [(agent, MCPRunPurpose.agentModeRun), (discover, .discoverRun), (UUID().uuidString, .unknown)] {
            let purpose = await manager.purposeForNewBootstrapConnection(
                clientName: client, sessionToken: UUID().uuidString,
                runBindingTicket: ticket, observedKernelPeerPID: Int(getpid())
            )
            XCTAssertEqual(purpose, expected)
        }
        let pending = await manager.debugPendingPolicySnapshot(for: client)
        XCTAssertEqual(pending.map(\.runID), [discoverID, agentID])
    }

    func testTicketReconnectRequiresTheOriginalLiveHelperAndCurrentRegistration() async throws {
        let manager = ServerNetworkManager.shared
        let runID = UUID()
        let windowID = 987_654
        let client = "ticket-reconnect-\(runID.uuidString)"
        let token = UUID().uuidString
        let helperPID = Int(getpid())
        addTeardownBlock {
            await manager.revokeClientConnectionPolicy(for: client, windowID: windowID, runID: runID)
            await manager.debugClearPersistedRoutingState(for: client)
        }

        func install() async throws -> String {
            let receipt = await manager.installClientConnectionPolicy(
                for: client, windowID: windowID, restrictedTools: ["edit_file"], oneShot: true,
                runID: runID, purpose: .discoverRun, requiresExpectedAgentPID: true, prunesOnlyAfterSettlement: true
            )
            return try XCTUnwrap(receipt?.runBindingTicket)
        }
        let ticket = try await install()
        func connect(_ session: String, pid: Int) async -> ServerNetworkManager.PendingPolicyApplicationOutcome {
            let id = UUID()
            await manager.debugBindSessionTokenForAdmissionTesting(session, to: id)
            await manager.debugSetObservedPeerPIDForTesting(pid, connectionID: id)
            await manager.debugSetBootstrapRunBindingTicketForTesting(ticket, connectionID: id, pendingClientName: client)
            let outcome = await manager.applyPendingPolicyIfAvailable(
                clientName: client, connectionID: id, clientPid: pid, requireRunRouting: false
            )
            await manager.debugUnbindSessionTokenForAdmissionTesting(session, from: id)
            await manager.debugSetObservedPeerPIDForTesting(nil, connectionID: id)
            await manager.debugSetBootstrapRunBindingTicketForTesting(nil, connectionID: id)
            await manager.debugRemoveConnection(id)
            return outcome
        }

        let initial = await connect(token, pid: helperPID)
        XCTAssertEqual(initial, .applied(runID: runID))
        let ownerPurpose = await manager.purposeForNewBootstrapConnection(
            clientName: client, sessionToken: token, runBindingTicket: ticket, observedKernelPeerPID: helperPID
        )
        XCTAssertEqual(ownerPurpose, .discoverRun)
        let foreignPurpose = await manager.purposeForNewBootstrapConnection(
            clientName: client, sessionToken: token, runBindingTicket: ticket, observedKernelPeerPID: helperPID + 1
        )
        XCTAssertEqual(foreignPurpose, .unknown)
        let differentProcess = await connect(token, pid: helperPID + 1)
        XCTAssertEqual(differentProcess, .rejected(runID: nil, reason: "invalid_run_binding_ticket"))
        let differentToken = await connect(UUID().uuidString, pid: helperPID)
        XCTAssertEqual(differentToken, .rejected(runID: nil, reason: "invalid_run_binding_ticket"))
        let reconnect = await connect(token, pid: helperPID)
        XCTAssertEqual(reconnect, .applied(runID: runID))
        let replacement = try await install()
        XCTAssertNotEqual(ticket, replacement)
        let stale = await connect(token, pid: helperPID)
        XCTAssertEqual(stale, .rejected(runID: nil, reason: "invalid_run_binding_ticket"))
        let pending = await manager.debugPendingPolicySnapshot(for: client)
        XCTAssertEqual(pending.map(\.runID), [runID])
    }

    func testUnroutedDiscoverRunChildFailsClosedInsteadOfFallback() async {
        let manager = ServerNetworkManager.shared
        let runID = UUID()
        let windowID = 987_653
        let clientName = "unrouted-discover-child-\(UUID().uuidString)"
        let connectionID = UUID()
        let selfPID = getpid()
        addTeardownBlock {
            await manager.clearExpectedAgentPID(selfPID, for: clientName, runID: runID)
            await manager.revokeClientConnectionPolicy(for: clientName, windowID: windowID, runID: runID)
        }

        // Seed a live `.discoverRun` state + expected PID with NO pending policy remaining.
        await manager.seedRunPolicyState(
            runID: runID,
            windowID: windowID,
            workspaceID: nil,
            tabID: nil,
            restrictedTools: [],
            additionalTools: nil,
            purpose: .discoverRun,
            updatedAt: Date()
        )
        await manager.registerExpectedAgentPID(selfPID, for: clientName, runID: runID)

        let outcome = await manager.applyPendingPolicyIfAvailable(
            clientName: clientName,
            connectionID: connectionID,
            clientPid: Int(selfPID),
            pidGateTimeout: 0.05,
            requireRunRouting: false
        )
        XCTAssertEqual(outcome, .rejected(runID: runID, reason: "unrouted_discovery_child"))
    }

    func testCodexLaunchForwardsOnlyTheVariableNameAndUsesTheAttemptTicket() {
        let callbacks: CodexExecPIDCallbacks = (started: { _ in }, terminated: { _ in })
        let key = MCPBootstrapProtocol.runBindingTicketEnvironmentKey
        let first = CodexExecAttemptLaunchBinding.discovery(pidCallbacks: callbacks, runBindingTicket: "first-attempt")
        let second = CodexExecAttemptLaunchBinding.discovery(pidCallbacks: callbacks, runBindingTicket: "replacement-attempt")
        XCTAssertEqual(first.additionalEnvironment, [key: "first-attempt"])
        XCTAssertEqual(second.additionalEnvironment, [key: "replacement-attempt"])
        XCTAssertEqual(first.additionalArguments, second.additionalArguments)
        XCTAssertTrue(first.additionalArguments.contains { $0.contains(".env_vars=") && $0.contains(key) })
        XCTAssertFalse(first.additionalArguments.contains { $0.contains("first-attempt") })
        let plain = CodexExecAttemptLaunchBinding.discovery(pidCallbacks: callbacks, runBindingTicket: nil)
        XCTAssertTrue(plain.additionalEnvironment.isEmpty)
        XCTAssertTrue(plain.additionalArguments.isEmpty)
    }

    func testBootstrapProtocolV2AndV3CompatibilityAndTicketDecoding() throws {
        XCTAssertFalse(MCPBootstrapProtocol.supports(1))
        XCTAssertTrue(MCPBootstrapProtocol.supports(2))
        XCTAssertTrue(MCPBootstrapProtocol.supports(3))
        XCTAssertFalse(MCPBootstrapProtocol.supports(4))

        // Legacy v2 payload without `runBindingTicket` decodes cleanly.
        let legacyJSON = #"{"type":"connect","sessionToken":"tok","clientPid":123,"clientName":"codex","protocolVersion":2}"#
        let decodedLegacy = try JSONDecoder().decode(MCPBootstrapRequest.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.protocolVersion, 2)
        XCTAssertNil(decodedLegacy.runBindingTicket)
        XCTAssertTrue(decodedLegacy.hasValidRunBinding)
        for (version, rawTicket) in [(2, "ticket-123"), (3, "   "), (3, "broken\nticket"), (3, nil)] {
            var payload: [String: Any] = ["type": "connect", "sessionToken": "tok", "clientPid": 123, "protocolVersion": version]
            payload["runBindingTicket"] = rawTicket
            let wire = try JSONSerialization.data(withJSONObject: payload)
            let invalid = try JSONDecoder().decode(MCPBootstrapRequest.self, from: wire)
            XCTAssertFalse(invalid.hasValidRunBinding)
        }

        // v3 payload round-trips `runBindingTicket` and rejects whitespace/control-char tickets.
        let v3Request = MCPBootstrapRequest(
            sessionToken: "tok",
            clientPid: 456,
            clientName: "codex",
            protocolVersion: MCPBootstrapProtocol.runBindingTicketVersion,
            runBindingTicket: "  ticket-123  "
        )
        let encoded = try JSONEncoder().encode(v3Request)
        let decodedV3 = try JSONDecoder().decode(MCPBootstrapRequest.self, from: encoded)
        XCTAssertTrue(decodedV3.hasValidRunBinding)
        XCTAssertEqual(decodedV3.protocolVersion, 3)
        XCTAssertEqual(decodedV3.runBindingTicket, "ticket-123")
        XCTAssertNil(MCPBootstrapProtocol.sanitizedRunBindingTicket("bad\nticket"))
        XCTAssertNil(MCPBootstrapProtocol.sanitizedRunBindingTicket("   "))
    }

    // MARK: - Pillar 4: Client-Aware End-to-End Tool Budgets

    func testToolCallBudgetCapsAntigravityAndAnchorsIngressElapsedTime() {
        XCTAssertEqual(
            MCPTimeoutPolicy.clientHardAbortSeconds(forCanonicalClientFamily: "antigravity-client"),
            TimeInterval(MCPTimeoutPolicy.antigravityToolCallAbortSeconds)
        )
        XCTAssertNil(MCPTimeoutPolicy.clientHardAbortSeconds(forCanonicalClientFamily: "codex-mcp-client"))
        XCTAssertNil(MCPTimeoutPolicy.clientHardAbortSeconds(forCanonicalClientFamily: nil))

        let clock = ContinuousClock()
        let ingress = clock.now
        let antigravityBudget = MCPToolCallBudget(
            ingressInstant: ingress,
            clientHardAbortSeconds: 180,
            responseDeliveryMarginSeconds: 30
        )

        // Safe deadline is ingress + 150s.
        XCTAssertEqual(antigravityBudget.safeCompletionDeadline, ingress.advanced(by: .seconds(150)))
        XCTAssertEqual(antigravityBudget.discoveryDeadline, ingress.advanced(by: .seconds(145)))
        XCTAssertNil(MCPToolCallBudget(clientHardAbortSeconds: nil).discoveryDeadline)

        // Requesting 300s wait after 10s of setup is capped to ingress + 150s with cappedByClientBudget == true.
        let after10s = ingress.advanced(by: .seconds(10))
        let cappedWait = antigravityBudget.effectiveWaitDeadline(
            requestedWaitSeconds: 300,
            anchorToIngress: true,
            now: after10s
        )
        XCTAssertTrue(cappedWait.cappedByClientBudget)
        XCTAssertEqual(cappedWait.deadline, ingress.advanced(by: .seconds(150)))

        // Requesting 120s wait anchored to ingress after 15s setup finishes at ingress + 120s (not +135s).
        let after15s = ingress.advanced(by: .seconds(15))
        let anchoredWait = antigravityBudget.effectiveWaitDeadline(
            requestedWaitSeconds: 120,
            anchorToIngress: true,
            now: after15s
        )
        XCTAssertFalse(anchoredWait.cappedByClientBudget)
        XCTAssertEqual(anchoredWait.deadline, ingress.advanced(by: .seconds(120)))

        // Non-exclusive admission budget clamps to remaining safe window when tighter than 30s.
        let after140s = ingress.advanced(by: .seconds(140))
        XCTAssertEqual(
            antigravityBudget.remainingAdmissionDuration(defaultBudget: .seconds(30), now: after140s),
            .seconds(10)
        )
        XCTAssertEqual(
            antigravityBudget.remainingAdmissionDuration(defaultBudget: .seconds(30), now: after10s),
            .seconds(30)
        )
    }

    func testExhaustedBudgetDoesNotGrantMoreTimeOrTrapOnExtremeTimeouts() {
        let ingress = ContinuousClock.now
        let spent = MCPToolCallBudget(ingressInstant: ingress, clientHardAbortSeconds: 10)
        XCTAssertEqual(spent.safeCompletionDeadline, ingress)
        XCTAssertEqual(spent.discoveryDeadline, ingress)
        XCTAssertEqual(spent.remainingAdmissionDuration(now: ingress), .zero)
        let capped = spent.effectiveWaitDeadline(
            requestedWaitSeconds: .greatestFiniteMagnitude, anchorToIngress: true, now: ingress
        )
        XCTAssertTrue(capped.cappedByClientBudget)
        XCTAssertEqual(capped.deadline, ingress)
        let unlimited = MCPToolCallBudget(ingressInstant: ingress, clientHardAbortSeconds: nil)
        let huge = unlimited.effectiveWaitDeadline(
            requestedWaitSeconds: .greatestFiniteMagnitude, anchorToIngress: true, now: ingress
        )
        XCTAssertGreaterThan(huge.deadline, ingress)
        let tiny = unlimited.effectiveWaitDeadline(requestedWaitSeconds: 0.0005, anchorToIngress: true, now: ingress)
        let submillisecond = ingress.duration(to: tiny.deadline)
        XCTAssertGreaterThan(submillisecond, .zero)
        XCTAssertLessThan(submillisecond, .milliseconds(1))
    }

    func testHeartbeatBoundedDrainGraceDoesNotHangOnStalledProgressSend() async throws {
        actor StallGate {
            private var entered = false
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            private var stallContinuation: CheckedContinuation<Void, Never>?

            func stall() async {
                entered = true
                waiters.forEach { $0.resume() }
                waiters.removeAll()
                guard !released else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if released {
                        continuation.resume()
                    } else {
                        stallContinuation = continuation
                    }
                }
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { waiters.append($0) }
            }

            func release() {
                released = true
                stallContinuation?.resume()
                stallContinuation = nil
            }
        }

        let gate = StallGate()
        let start = ContinuousClock().now
        let value = try await MCPToolHeartbeat.run(
            interval: .milliseconds(5),
            drainGrace: .milliseconds(50),
            heartbeat: { await gate.stall() }
        ) {
            await gate.waitUntilEntered()
            return "settled_promptly"
        }
        let elapsed = start.duration(to: ContinuousClock().now)
        await gate.release()
        XCTAssertEqual(value, "settled_promptly")
        XCTAssertLessThan(elapsed, .seconds(2), "Bounded drain grace must prevent stalled heartbeats from wedging tool return")
    }

    func testContextBuilderBudgetHandoffFollowUpHintGuidesAskOracleContinuation() {
        let preOracleHint = ContextBuilderExecutionService.budgetHandoffFollowUpHint(
            modeLabel: "plan",
            modeName: "plan",
            discoveryBudgetReached: false
        )
        XCTAssertTrue(preOracleHint.contains("committed its selection"))
        XCTAssertTrue(preOracleHint.contains("ask_oracle(mode: \"plan\", new_chat: true)"))

        let partialDiscoveryHint = ContextBuilderExecutionService.budgetHandoffFollowUpHint(
            modeLabel: "review",
            modeName: "review",
            discoveryBudgetReached: true
        )
        XCTAssertTrue(partialDiscoveryHint.contains("committed the selection gathered so far"))
        XCTAssertTrue(partialDiscoveryHint.contains("ask_oracle(mode: \"review\", new_chat: true)"))
    }
}
