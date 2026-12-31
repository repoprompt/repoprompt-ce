import Darwin
import Foundation
import JSONSchema
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    @MainActor
    extension MCPExportWatchdogIntegrationTests {
        func testAntigravityQueuedToolsListSeesLatestCatalogAfterBroadcastAndHandlesTurnCancelAndPing() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let wasEnabled = await manager.isEnabledState
                await manager.setEnabled(true)
                var endpointsToCleanup: [PersistentMCPTestEndpoint] = []
                var runIDsToCleanup: [(runID: UUID, windowID: Int)] = []
                do {
                    let context = fixture.contextA
                    let window = context.window
                    let windowID = window.windowID
                    try await Self.activateWorkspace(for: context)

                    func makeAntigravityAgent(label: String) async throws -> (PersistentMCPTestEndpoint, UUID) {
                        let runID = UUID()
                        let installedReceipt = await manager.installClientConnectionPolicy(
                            for: "antigravity-client",
                            windowID: windowID,
                            restrictedTools: [],
                            oneShot: true,
                            reason: "Antigravity pacing integration \(label)",
                            ttl: 60,
                            tabID: context.tabID,
                            runID: runID,
                            additionalTools: [],
                            purpose: .agentModeRun,
                            allowsAgentExternalControlTools: true,
                            requiresExpectedAgentPID: true
                        )
                        let receipt = try XCTUnwrap(installedReceipt)
                        let ticket = try XCTUnwrap(receipt.runBindingTicket)
                        runIDsToCleanup.append((runID, windowID))
                        await manager.registerExpectedAgentPID(getpid(), for: "antigravity-client", runID: runID)
                        let endpoint = try await PersistentMCPTestEndpoint.make(
                            label: label,
                            networkManager: manager,
                            clientName: "antigravity-client",
                            useProductionAgentAdmission: true,
                            verifyHelper: false,
                            runBindingTicket: ticket,
                            requiredToolNames: [MCPWindowToolName.readFile]
                        )
                        endpointsToCleanup.append(endpoint)
                        return (endpoint, runID)
                    }

                    let (agent1, _) = try await makeAntigravityAgent(label: "ag-1")
                    let (agent2, runID2) = try await makeAntigravityAgent(label: "ag-2")
                    let (agent3, _) = try await makeAntigravityAgent(label: "ag-3")

                    let clock = IntegrationVirtualPacerClock()
                    let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
                    await manager.debugInstallAntigravityToolListPacerForTesting(pacer)

                    // Consume immediate slot at t=0.
                    let resp1 = try await agent1.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    let resp1Obj = try Self.responseObject(from: resp1)
                    let resp1Tools = try XCTUnwrap((resp1Obj["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                    let resp1Names = Set(resp1Tools.compactMap { $0["name"] as? String })
                    XCTAssertTrue(resp1Names.contains(MCPWindowToolName.readFile))
                    XCTAssertTrue(resp1Names.contains(MCPWindowToolName.search))

                    // Queue agent2 at t=0; verify same-socket ping succeeds concurrently while queued,
                    // and catalog mutation + broadcast arriving while queued are reflected on release.
                    let queuedAgent2 = Task {
                        try await agent2.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    let sameSocketPing = try await agent2.client.request(method: "ping", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: sameSocketPing)["result"] as? [String: Any], sameSocketPing.rawJSON)

                    // Mutate catalog and broadcast BEFORE agent2 enters listTools; on release it sees the latest catalog contents.
                    await manager.addRestrictedTools(for: agent2.connectionID, names: [MCPWindowToolName.search])
                    await manager.broadcastToolListChanged()
                    clock.advance(by: .milliseconds(100))
                    let resp2 = try await queuedAgent2.value
                    let resp2Obj = try Self.responseObject(from: resp2)
                    let resp2Tools = try XCTUnwrap((resp2Obj["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                    let resp2Names = Set(resp2Tools.compactMap { $0["name"] as? String })
                    XCTAssertTrue(resp2Names.contains(MCPWindowToolName.readFile))
                    XCTAssertFalse(resp2Names.contains(MCPWindowToolName.search), "Queued Antigravity tools/list must see post-broadcast catalog contents")
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 1)

                    // Queue agent2 and agent3 at t=100 ms, then cancel/clean up agent2's run while queued.
                    // agent2 must drop immediately without consuming the t=200 ms spacing slot, so agent3 gets t=200 ms.
                    let turnCancelledList = Task {
                        try await agent2.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    let survivorList = Task {
                        try await agent3.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 2)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    await manager.cleanupRunRoutingState(for: runID2, windowID: window.windowID)
                    let cancelledResp = try await turnCancelledList.value
                    let cancelledObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(cancelledResp.rawJSON.utf8)) as? [String: Any])
                    XCTAssertNil(cancelledObj["result"])
                    let cancelledError = try XCTUnwrap(cancelledObj["error"] as? [String: Any], cancelledResp.rawJSON)
                    XCTAssertTrue((cancelledError["message"] as? String)?.contains("Please retry") == true)
                    XCTAssertEqual(pacer.diagnostics().droppedWaiters, 1)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

                    // Advance exactly 100 ms (not 200 ms) — agent3 claims the slot without delay.
                    clock.advance(by: .milliseconds(100))
                    let survivorResp = try await survivorList.value
                    _ = try XCTUnwrap(Self.responseObject(from: survivorResp)["result"] as? [String: Any], survivorResp.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 2)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 0)

                    // Queue agent3 at t=200 ms, cancel ONLY that single queued request task via
                    // notifications/cancelled (keeping the socket open), and verify agent1 claims
                    // the freed t=300 ms slot without consuming a spacing slot.
                    let cancelledRequestID = agent3.client.nextRequestIDForTesting()
                    let singleCancelledList = Task {
                        try? await agent3.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    let singleCancelSurvivor = Task {
                        try await agent1.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 2)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    try agent3.client.sendNotification(
                        method: "notifications/cancelled",
                        params: ["requestId": cancelledRequestID, "reason": "test single request cancel"]
                    )
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    singleCancelledList.cancel()
                    _ = await singleCancelledList.value
                    XCTAssertEqual(pacer.diagnostics().cancelledWaiters, 1)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

                    // Socket remains open and responsive after single-request cancellation.
                    let postSingleCancelPing = try await agent3.client.request(method: "ping", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: postSingleCancelPing)["result"] as? [String: Any], postSingleCancelPing.rawJSON)

                    clock.advance(by: .milliseconds(100))
                    let singleCancelSurvivorResp = try await singleCancelSurvivor.value
                    _ = try XCTUnwrap(
                        Self.responseObject(from: singleCancelSurvivorResp)["result"] as? [String: Any],
                        singleCancelSurvivorResp.rawJSON
                    )
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 3)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 0)

                    // Queue agent3 again at t=300 ms, close its socket via connection stop, and verify
                    // agent1 claims the freed t=400 ms slot immediately without consuming a slot.
                    let sameSocketCancelledList = Task {
                        try? await agent3.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    let postCancelSurvivor = Task {
                        try await agent1.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 2)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    await agent3.connectionManager.stop()
                    _ = await sameSocketCancelledList.value
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)
                    XCTAssertGreaterThanOrEqual(pacer.diagnostics().cancelledWaiters + pacer.diagnostics().droppedWaiters, 3)

                    clock.advance(by: .milliseconds(100))
                    let postCancelResp = try await postCancelSurvivor.value
                    _ = try XCTUnwrap(Self.responseObject(from: postCancelResp)["result"] as? [String: Any], postCancelResp.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 4)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 0)
                } catch {
                    await manager.debugResetAntigravityToolListPacerForTesting()
                    for entry in runIDsToCleanup {
                        await manager.cleanupRunRoutingState(for: entry.runID, windowID: entry.windowID)
                    }
                    await manager.clearExpectedAgentPID(getpid(), for: "antigravity-client")
                    for endpoint in endpointsToCleanup {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await manager.setEnabled(wasEnabled)
                    await fixture.cleanup()
                    throw error
                }
                await manager.debugResetAntigravityToolListPacerForTesting()
                for entry in runIDsToCleanup {
                    await manager.cleanupRunRoutingState(for: entry.runID, windowID: entry.windowID)
                }
                await manager.clearExpectedAgentPID(getpid(), for: "antigravity-client")
                for endpoint in endpointsToCleanup {
                    await Self.cleanupEndpoint(endpoint, manager: manager)
                }
                await manager.setEnabled(wasEnabled)
                await fixture.cleanup()
            }
        }

        func testSynchronousWaiterDropOnDisconnectDisplacedMappingAndSameRunGenerationReplacement() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let wasEnabled = await manager.isEnabledState
                await manager.setEnabled(true)
                let preWaitGate = TestReleaseFence(name: "Reserved waiter before wait(for:)")
                let beforeTerminateGate = TestReleaseFence(name: "Before terminateConnection transport await")
                var endpointsToCleanup: [PersistentMCPTestEndpoint] = []
                var runIDsToCleanup: [(runID: UUID, windowID: Int)] = []
                do {
                    let context = fixture.contextA
                    let window = context.window
                    let windowID = window.windowID
                    try await Self.activateWorkspace(for: context)

                    func makeAntigravityAgent(label: String) async throws -> (PersistentMCPTestEndpoint, UUID) {
                        let runID = UUID()
                        let installedReceipt = await manager.installClientConnectionPolicy(
                            for: "antigravity-client",
                            windowID: windowID,
                            restrictedTools: [],
                            oneShot: true,
                            reason: "Synchronous drop test \(label)",
                            ttl: 60,
                            tabID: context.tabID,
                            runID: runID,
                            additionalTools: [],
                            purpose: .agentModeRun,
                            allowsAgentExternalControlTools: true,
                            requiresExpectedAgentPID: true
                        )
                        let receipt = try XCTUnwrap(installedReceipt)
                        let ticket = try XCTUnwrap(receipt.runBindingTicket)
                        runIDsToCleanup.append((runID, windowID))
                        await manager.registerExpectedAgentPID(getpid(), for: "antigravity-client", runID: runID)
                        let endpoint = try await PersistentMCPTestEndpoint.make(
                            label: label,
                            networkManager: manager,
                            clientName: "antigravity-client",
                            useProductionAgentAdmission: true,
                            verifyHelper: false,
                            runBindingTicket: ticket,
                            requiredToolNames: [MCPWindowToolName.readFile]
                        )
                        endpointsToCleanup.append(endpoint)
                        return (endpoint, runID)
                    }

                    let (anchor, anchorRunID) = try await makeAntigravityAgent(label: "sync-anchor")
                    let (disconnectTarget, _) = try await makeAntigravityAgent(label: "sync-disconnect")
                    let (displacedTarget, displacedRunID) = try await makeAntigravityAgent(label: "sync-displaced")
                    let (genReplacedTarget, genReplacedRunID) = try await makeAntigravityAgent(label: "sync-genreplaced")
                    let (survivor, _) = try await makeAntigravityAgent(label: "sync-survivor")

                    let clock = IntegrationVirtualPacerClock()
                    let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
                    await manager.debugInstallAntigravityToolListPacerForTesting(pacer)

                    // Consume immediate slot at t=0.
                    let anchorResp = try await anchor.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: anchorResp)["result"] as? [String: Any], anchorResp.rawJSON)

                    // 1. Pre-suspension disconnect: pause disconnectTarget between synchronous reserve() and wait(for:).
                    //    Terminating the connection must synchronously drop the reserved waiter BEFORE wait(for:) runs.
                    await manager.debugSetBeforeAntigravityPacerWaitForTesting { connID, _ in
                        if connID == disconnectTarget.connectionID {
                            await preWaitGate.enterAndWait()
                        }
                    }
                    let disconnectList = Task {
                        try? await disconnectTarget.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    guard await preWaitGate.waitUntilEntered() else {
                        throw CancellationError()
                    }
                    await manager.debugSetBeforeAntigravityPacerWaitForTesting(nil)

                    let survivorAfterDisconnect = Task {
                        try await survivor.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    let droppedBeforeTransportAwait = OSAllocatedUnfairLock<Int?>(initialState: nil)
                    await manager.debugSetBeforeConnectionTerminateForTesting { connID in
                        if connID == disconnectTarget.connectionID {
                            droppedBeforeTransportAwait.withLock { $0 = pacer.diagnostics().droppedWaiters }
                            await beforeTerminateGate.enterAndWait()
                        }
                    }
                    let terminateTask = Task {
                        await manager.terminateConnection(
                            disconnectTarget.connectionID,
                            reason: .userBootFromDashboard,
                            message: "test pre-suspension disconnect"
                        )
                    }
                    guard await beforeTerminateGate.waitUntilEntered() else {
                        throw CancellationError()
                    }
                    // Waiter must ALREADY be dropped synchronously BEFORE connection.terminate's transport awaits run.
                    XCTAssertEqual(droppedBeforeTransportAwait.withLock { $0 }, 1)
                    XCTAssertEqual(pacer.diagnostics().droppedWaiters, 1)
                    preWaitGate.release()
                    _ = await disconnectList.value

                    // Survivor claims the t=100 ms slot cleanly even before terminateConnection's transport awaits finish.
                    clock.advance(by: .milliseconds(100))
                    let survivorResp1 = try await survivorAfterDisconnect.value
                    _ = try XCTUnwrap(Self.responseObject(from: survivorResp1)["result"] as? [String: Any], survivorResp1.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 1)

                    await manager.debugSetBeforeConnectionTerminateForTesting(nil)
                    beforeTerminateGate.release()
                    await terminateTask.value

                    // 2. Displaced mapping (schedulePendingPolicyConnectionReplacement): drops synchronously without consuming slot.
                    let displacedList = Task {
                        try await displacedTarget.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    let survivorAfterDisplaced = Task {
                        try await survivor.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 2)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    let displacementToken = MCPRunRouteBindings.PendingPolicyToken(
                        id: UUID(),
                        connectionID: UUID(),
                        runID: displacedRunID,
                        displacedConnectionID: displacedTarget.connectionID,
                        displacedConnectionRunID: displacedRunID,
                        displacedPendingPolicyTokenID: nil,
                        previousRunID: nil,
                        previousRunPrimaryConnectionID: nil,
                        previousPendingPolicyTokenID: nil,
                        previousWindowID: nil,
                        previousCleanupOwnership: nil,
                        displacedCleanupOwnership: nil
                    )
                    await manager.schedulePendingPolicyConnectionReplacement(displacementToken, windowID: windowID)
                    let displacedResp = try await displacedList.value
                    let displacedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(displacedResp.rawJSON.utf8)) as? [String: Any])
                    XCTAssertNil(displacedObj["result"])
                    XCTAssertNotNil(displacedObj["error"])
                    XCTAssertEqual(pacer.diagnostics().droppedWaiters, 2)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

                    clock.advance(by: .milliseconds(100))
                    let survivorResp2 = try await survivorAfterDisplaced.value
                    _ = try XCTUnwrap(Self.responseObject(from: survivorResp2)["result"] as? [String: Any], survivorResp2.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 2)

                    // 3. Same-run generation replacement (installClientConnectionPolicy): drops synchronously without consuming slot.
                    let genReplacedList = Task {
                        try await genReplacedTarget.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    let survivorAfterGenReplace = Task {
                        try await survivor.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 2)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    _ = await manager.installClientConnectionPolicy(
                        for: "antigravity-client",
                        windowID: windowID,
                        restrictedTools: [],
                        oneShot: true,
                        reason: "Same-run generation replacement",
                        ttl: 60,
                        tabID: context.tabID,
                        runID: genReplacedRunID,
                        additionalTools: [],
                        purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    )
                    let genReplacedResp = try await genReplacedList.value
                    let genReplacedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(genReplacedResp.rawJSON.utf8)) as? [String: Any])
                    XCTAssertNil(genReplacedObj["result"])
                    XCTAssertNotNil(genReplacedObj["error"])
                    XCTAssertEqual(pacer.diagnostics().droppedWaiters, 3)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

                    clock.advance(by: .milliseconds(100))
                    let survivorResp3 = try await survivorAfterGenReplace.value
                    _ = try XCTUnwrap(Self.responseObject(from: survivorResp3)["result"] as? [String: Any], survivorResp3.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 3)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 0)

                    // Retiring a catalog observation for a previous socket must not consume
                    // a successor's reservation. An actual admission change must drop it.
                    let successor = Task {
                        await pacer.acquire(connectionID: UUID(), runID: anchorRunID)
                    }
                    defer { successor.cancel() }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    await manager.terminateRunCatalogObservation(runID: anchorRunID)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)
                    let nextList = Task {
                        try await survivor.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 2)
                    await manager.debugChangeAdmissionWorkspace(for: anchorRunID)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)
                    XCTAssertEqual(pacer.diagnostics().droppedWaiters, 4)
                    try await clock.waitUntilSleeperCount(atLeast: 1)
                    clock.advance(by: .milliseconds(100))
                    let response = try await nextList.value
                    _ = try XCTUnwrap(Self.responseObject(from: response)["result"] as? [String: Any], response.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 4)
                    let retired = await successor.value
                    XCTAssertEqual(retired, .dropped)
                } catch {
                    preWaitGate.release()
                    beforeTerminateGate.release()
                    await manager.debugSetBeforeConnectionTerminateForTesting(nil)
                    await manager.debugSetBeforeAntigravityPacerWaitForTesting(nil)
                    await manager.debugResetAntigravityToolListPacerForTesting()
                    for entry in runIDsToCleanup {
                        await manager.cleanupRunRoutingState(for: entry.runID, windowID: entry.windowID)
                    }
                    await manager.clearExpectedAgentPID(getpid(), for: "antigravity-client")
                    for endpoint in endpointsToCleanup {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await manager.setEnabled(wasEnabled)
                    await fixture.cleanup()
                    throw error
                }
                await manager.debugSetBeforeConnectionTerminateForTesting(nil)
                await manager.debugSetBeforeAntigravityPacerWaitForTesting(nil)
                await manager.debugResetAntigravityToolListPacerForTesting()
                for entry in runIDsToCleanup {
                    await manager.cleanupRunRoutingState(for: entry.runID, windowID: entry.windowID)
                }
                await manager.clearExpectedAgentPID(getpid(), for: "antigravity-client")
                for endpoint in endpointsToCleanup {
                    await Self.cleanupEndpoint(endpoint, manager: manager)
                }
                await manager.setEnabled(wasEnabled)
                await fixture.cleanup()
            }
        }

        func testMappedWrongPIDTicketBypassesPacingAndRealAutoApproveAllClientsPacesVerifiedAntigravity() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let wasEnabled = await manager.isEnabledState
                await manager.setEnabled(true)
                let suiteName = "antigravity-autoapprove-test-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                let controller = ServerController(
                    networkManager: manager,
                    globalRegistrationOperation: {},
                    beforeTransportActivationOperation: {},
                    installNetworkCallbacks: false,
                    approvalDefaults: defaults
                )
                await controller.setAutoApproveAllClients(true)
                var endpointsToCleanup: [PersistentMCPTestEndpoint] = []
                var runIDsToCleanup: [(runID: UUID, windowID: Int)] = []
                do {
                    let context = fixture.contextA
                    let window = context.window
                    let windowID = window.windowID
                    try await Self.activateWorkspace(for: context)

                    // 1. Ticket-admitted Antigravity run with no expected PID registered.
                    let ticketRunID = UUID()
                    let installedTicketReceipt = await manager.installClientConnectionPolicy(
                        for: "antigravity-client",
                        windowID: windowID,
                        restrictedTools: [],
                        oneShot: true,
                        reason: "Wrong-PID ticket bypass test",
                        ttl: 60,
                        tabID: context.tabID,
                        runID: ticketRunID,
                        additionalTools: [],
                        purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: false
                    )
                    let ticketReceipt = try XCTUnwrap(installedTicketReceipt)
                    let issuedTicket = try XCTUnwrap(ticketReceipt.runBindingTicket)
                    runIDsToCleanup.append((ticketRunID, windowID))
                    let wrongPIDTicketEndpoint = try await PersistentMCPTestEndpoint.make(
                        label: "wrong-pid-ticket",
                        networkManager: manager,
                        clientName: "antigravity-client",
                        useProductionAgentAdmission: true,
                        verifyHelper: false,
                        runBindingTicket: issuedTicket,
                        requiredToolNames: [MCPWindowToolName.readFile]
                    )
                    endpointsToCleanup.append(wrongPIDTicketEndpoint)
                    let verifiedBeforeMismatch = await manager.debugIsVerifiedAntigravityListConnection(wrongPIDTicketEndpoint.connectionID)
                    XCTAssertTrue(verifiedBeforeMismatch)

                    // Mutate observed peer PID so the mapped ticket owner no longer matches this socket's peer PID.
                    await manager.debugSetObservedPeerPIDForTesting(Int(getpid()) + 1, connectionID: wrongPIDTicketEndpoint.connectionID)
                    let verifiedAfterMismatch = await manager.debugIsVerifiedAntigravityListConnection(wrongPIDTicketEndpoint.connectionID)
                    XCTAssertFalse(verifiedAfterMismatch, "Mapped ticket with mismatched helper PID must bypass Antigravity pacing")

                    // 2. Real ServerController autoApproveAllClients=true (bypasses verifiedAgentHelper) + verified PID proof.
                    let autoRunID = UUID()
                    let installedAutoReceipt = await manager.installClientConnectionPolicy(
                        for: "antigravity-client",
                        windowID: windowID,
                        restrictedTools: [],
                        oneShot: true,
                        reason: "Real ServerController autoApproveAllClients PID proof",
                        ttl: 60,
                        tabID: context.tabID,
                        runID: autoRunID,
                        additionalTools: [],
                        purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    )
                    let autoReceipt = try XCTUnwrap(installedAutoReceipt)
                    _ = autoReceipt
                    runIDsToCleanup.append((autoRunID, windowID))
                    await manager.registerExpectedAgentPID(getpid(), for: "antigravity-client", runID: autoRunID)
                    let autoApproveEndpoint = try await PersistentMCPTestEndpoint.make(
                        label: "real-autoapprove-pid",
                        networkManager: manager,
                        clientName: "antigravity-client",
                        useProductionAgentAdmission: true,
                        verifyHelper: false,
                        autoApproveController: controller,
                        requiredToolNames: [MCPWindowToolName.readFile]
                    )
                    endpointsToCleanup.append(autoApproveEndpoint)

                    let autoRun2ID = UUID()
                    let installedAuto2Receipt = await manager.installClientConnectionPolicy(
                        for: "antigravity-client",
                        windowID: windowID,
                        restrictedTools: [],
                        oneShot: true,
                        reason: "Real ServerController autoApproveAllClients PID proof 2",
                        ttl: 60,
                        tabID: context.tabID,
                        runID: autoRun2ID,
                        additionalTools: [],
                        purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    )
                    let auto2Receipt = try XCTUnwrap(installedAuto2Receipt)
                    let auto2Ticket = try XCTUnwrap(auto2Receipt.runBindingTicket)
                    runIDsToCleanup.append((autoRun2ID, windowID))
                    await manager.registerExpectedAgentPID(getpid(), for: "antigravity-client", runID: autoRun2ID)
                    let autoApproveEndpoint2 = try await PersistentMCPTestEndpoint.make(
                        label: "real-autoapprove-pid-2",
                        networkManager: manager,
                        clientName: "antigravity-client",
                        useProductionAgentAdmission: true,
                        verifyHelper: false,
                        runBindingTicket: auto2Ticket,
                        autoApproveController: controller,
                        requiredToolNames: [MCPWindowToolName.readFile]
                    )
                    endpointsToCleanup.append(autoApproveEndpoint2)
                    // Clear bootstrap ticket after handshake so both real auto-approve endpoints are verified strictly via PID ancestry.
                    await manager.debugSetBootstrapRunBindingTicketForTesting(nil, connectionID: autoApproveEndpoint2.connectionID)

                    let autoVerified1 = await manager.debugIsVerifiedAntigravityListConnection(autoApproveEndpoint.connectionID)
                    let autoVerified2 = await manager.debugIsVerifiedAntigravityListConnection(autoApproveEndpoint2.connectionID)
                    XCTAssertTrue(autoVerified1, "Real autoApproveAllClients with verified PID proof must be verified")
                    XCTAssertTrue(autoVerified2, "Second real autoApproveAllClients with verified PID proof must be verified")

                    let clock = IntegrationVirtualPacerClock()
                    let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
                    await manager.debugInstallAntigravityToolListPacerForTesting(pacer)

                    // First auto-approve Antigravity consumes the immediate slot; second queues.
                    let firstAutoResp = try await autoApproveEndpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: firstAutoResp)["result"] as? [String: Any], firstAutoResp.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().immediateAdmissions, 1)

                    let queuedAuto2 = Task {
                        try await autoApproveEndpoint2.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    // Mapped wrong-PID ticket bypasses pacing completely even while the gate is occupied.
                    let wrongPIDResp = try await wrongPIDTicketEndpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: wrongPIDResp)["result"] as? [String: Any], wrongPIDResp.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 0)

                    clock.advance(by: .milliseconds(100))
                    let secondAutoResp = try await queuedAuto2.value
                    _ = try XCTUnwrap(Self.responseObject(from: secondAutoResp)["result"] as? [String: Any], secondAutoResp.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 1)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 0)
                } catch {
                    await manager.debugResetAntigravityToolListPacerForTesting()
                    for entry in runIDsToCleanup {
                        await manager.cleanupRunRoutingState(for: entry.runID, windowID: entry.windowID)
                    }
                    await manager.clearExpectedAgentPID(getpid(), for: "antigravity-client")
                    for endpoint in endpointsToCleanup {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await manager.setEnabled(wasEnabled)
                    defaults.removePersistentDomain(forName: suiteName)
                    await fixture.cleanup()
                    throw error
                }
                await manager.debugResetAntigravityToolListPacerForTesting()
                for entry in runIDsToCleanup {
                    await manager.cleanupRunRoutingState(for: entry.runID, windowID: entry.windowID)
                }
                await manager.clearExpectedAgentPID(getpid(), for: "antigravity-client")
                for endpoint in endpointsToCleanup {
                    await Self.cleanupEndpoint(endpoint, manager: manager)
                }
                await manager.setEnabled(wasEnabled)
                defaults.removePersistentDomain(forName: suiteName)
                await fixture.cleanup()
            }
        }

        func testExpiredClientEnvelopeRejectsBeforeProviderAndJournalForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let operationID = "expired-envelope-\(toolName)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    let phaseProbe = MCPPromptExportPhaseProbe()

                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { _ in
                        await phaseProbe.recordEntry()
                    }
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        MCPLifecycleDiagnostics.shared.beginCapture(connectionID: endpoint.connectionID)
                        defer { MCPLifecycleDiagnostics.shared.endCapture(connectionID: endpoint.connectionID) }
                        let response = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": operationID,
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "expires_at_unix_milliseconds": 0
                                ]
                            ]
                        )
                        let payload = try Self.toolResultObject(response)
                        XCTAssertEqual(
                            MCPLifecycleDiagnostics.shared.snapshot(connectionID: endpoint.connectionID).map(\.phase),
                            [.requestEntered, .handlerReturning]
                        )
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_admission_timeout")
                        XCTAssertEqual(payload["retryable"] as? Bool, true)
                        XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                        XCTAssertEqual(payload["cancellation_origin"] as? String, "client_deadline")
                        XCTAssertEqual(payload["settlement"] as? String, "admission_timeout")
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        let providerEntryCount = await phaseProbe.entryCount()
                        XCTAssertEqual(providerEntryCount, 0)
                        let journal = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
                        XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == operationID })

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testInvalidDirectEnvelopeRejectsBeforeProviderAndJournalForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                for invalidCase in ["malformed", "unknown"] {
                    try await MCPSharedServerTestLease.shared.withLease { lease in
                        let fixture = try await PersistentMCPTestFixture.make(
                            lease: lease,
                            domainRuntime: AppDomainRuntimeComposition.shared.runtime
                        )
                        let manager = fixture.networkManager
                        let endpoint = try fixture.endpointA()
                        let operationID = "invalid-envelope-\(invalidCase)-\(toolName)-\(UUID().uuidString)"
                        let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                        let phaseProbe = MCPPromptExportPhaseProbe()
                        let invalidEnvelope: Any = if invalidCase == "malformed" {
                            "malformed"
                        } else {
                            [
                                "kind": "future_prompt_export_v2",
                                "expires_at_unix_milliseconds": 1_800_000_000_123
                            ]
                        }

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { _ in
                            await phaseProbe.recordEntry()
                        }
                        do {
                            try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                            let response = try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true,
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: invalidEnvelope
                                ]
                            )
                            let payload = try Self.toolResultObject(response)
                            XCTAssertEqual(payload["code"] as? String, "tool_execution_invalid_envelope")
                            XCTAssertEqual(payload["retryable"] as? Bool, false)
                            XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                            XCTAssertEqual(payload["operation_id"] as? String, operationID)
                            XCTAssertEqual(payload["tool"] as? String, toolName)
                            XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                            let providerEntryCount = await phaseProbe.entryCount()
                            XCTAssertEqual(providerEntryCount, 0)
                            let journal = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
                            XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == operationID })

                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                            await manager.debugSetDomainPeerIdentityForTesting(
                                connectionID: endpoint.connectionID,
                                identity: nil
                            )
                            await fixture.cleanup()
                            try await fixture.assertCleanedUp()
                        } catch {
                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                            await manager.debugSetDomainPeerIdentityForTesting(
                                connectionID: endpoint.connectionID,
                                identity: nil
                            )
                            await fixture.cleanup()
                            throw error
                        }
                    }
                }
            }
        }

        func testPromptExportDeadlineRemainsProviderEntryBasedAcrossDelayedWatchdogInstallationForAllTimeoutModes() async throws {
            let timeoutModes: [String?] = [nil, "explicit_finite", "explicit_unbounded"]
            for toolName in ["prompt", "workspace_context"] {
                for timeoutMode in timeoutModes {
                    try await MCPSharedServerTestLease.shared.withLease { lease in
                        let fixture = try await PersistentMCPTestFixture.make(
                            lease: lease,
                            domainRuntime: AppDomainRuntimeComposition.shared.runtime
                        )
                        let manager = fixture.networkManager
                        let endpoint = try fixture.endpointA()
                        let connectionID = endpoint.connectionID
                        let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                        let clock = MCPExportWatchdogManualClock()
                        let hostGate = MCPExecutionIgnoringCancellationGate()
                        let watchdogInstallationGate = MCPExecutionIgnoringCancellationGate()
                        let providerGate = MCPExecutionIgnoringCancellationGate()
                        let recorder = MCPExecutionTraceRecorder()
                        let watchdogInstallationDelay: Duration = .seconds(7)
                        let timeoutModeLabel = timeoutMode ?? "ordinary"
                        let operationID = "provider-entry-origin-\(timeoutModeLabel)-\(toolName)-\(UUID().uuidString)"
                        let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                        var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                        var pendingError: Error?

                        @MainActor
                        func cleanup() async throws {
                            await hostGate.release()
                            await watchdogInstallationGate.release()
                            await providerGate.release()
                            if let responseTask {
                                responseTask.cancel()
                                _ = try? await responseTask.value
                            }
                            await domainHost.debugSetBeforeProviderActivationForTesting(nil)
                            await manager.debugSetAfterPromptExportProviderEntryForTesting(nil)
                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                            MCPToolExecutionTracer.setTestSink(nil)
                            await manager.debugSetDomainPeerIdentityForTesting(
                                connectionID: connectionID,
                                identity: nil
                            )
                            await manager.debugResetToolExecutionWatchdogEnvironment()
                            await fixture.cleanup()
                            try await fixture.assertCleanedUp()
                        }

                        do {
                            try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                            MCPLifecycleDiagnostics.shared.beginCapture(connectionID: connectionID)
                            defer { MCPLifecycleDiagnostics.shared.endCapture(connectionID: connectionID) }
                            await domainHost.debugSetBeforeProviderActivationForTesting {
                                hookedConnectionID,
                                hookedToolName,
                                _ in
                                guard hookedConnectionID == connectionID,
                                      hookedToolName == toolName
                                else { return }
                                await hostGate.enterAndWait()
                            }
                            await manager.debugSetAfterPromptExportProviderEntryForTesting {
                                hookedConnectionID,
                                hookedToolName in
                                guard hookedConnectionID == connectionID,
                                      hookedToolName == toolName
                                else { return }
                                await watchdogInstallationGate.enterAndWait()
                            }
                            MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                                guard phase == .beforeDurableWrite else { return }
                                await providerGate.enterAndWait()
                            }
                            MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                            await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                            var callArguments: [String: Any] = [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": operationID,
                                "_rawJSON": true
                            ]
                            if let timeoutMode {
                                callArguments[MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey] = [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": timeoutMode
                                ]
                            }
                            let activeResponseTask = Task {
                                try await endpoint.callTool(
                                    name: toolName,
                                    arguments: callArguments
                                )
                            }
                            responseTask = activeResponseTask
                            try await hostGate.waitUntilEntered(count: 1)
                            // Host admission/activation is not provider execution. This gate
                            // must retain only request entry until the binding can really start.
                            XCTAssertEqual(
                                MCPLifecycleDiagnostics.shared.snapshot(connectionID: connectionID).map(\.phase),
                                [.requestEntered]
                            )
                            let preEntrySleeperCount = await clock.sleeperCount()
                            XCTAssertEqual(preEntrySleeperCount, 0)

                            try await clock.advanceWithoutSleepers(
                                by: .seconds(MCPTimeoutPolicy.promptExportAdmissionHeadroomSeconds)
                                    - .nanoseconds(1)
                            )
                            await hostGate.release()
                            try await providerGate.waitUntilEntered(count: 1)
                            XCTAssertEqual(
                                MCPLifecycleDiagnostics.shared.snapshot(connectionID: connectionID).map(\.phase),
                                [.requestEntered, .providerEntered]
                            )
                            try await watchdogInstallationGate.waitUntilEntered(count: 1)
                            let preWatchdogSleeperCount = await clock.sleeperCount()
                            XCTAssertEqual(preWatchdogSleeperCount, 0)
                            try await clock.advanceWithoutSleepers(by: watchdogInstallationDelay)
                            await watchdogInstallationGate.release()
                            try await clock.waitForSleeperCount(1)
                            XCTAssertFalse(recorder.snapshot().contains {
                                $0.toolName == toolName && $0.phase == .deadlineExpired
                            })

                            let rebasedDeadlineSleep = MCPTimeoutPolicy.promptExportExecutionDeadline
                                - watchdogInstallationDelay
                            try await clock.advanceWithoutWakingSleepers(
                                by: rebasedDeadlineSleep - .seconds(1)
                            )
                            XCTAssertFalse(recorder.snapshot().contains {
                                $0.toolName == toolName && $0.phase == .deadlineExpired
                            })
                            try await clock.advanceNext(expected: rebasedDeadlineSleep)
                            let deadlineExpired = await Self.waitUntil {
                                recorder.snapshot().contains {
                                    $0.toolName == toolName && $0.phase == .deadlineExpired
                                }
                            }
                            XCTAssertTrue(deadlineExpired)
                            await providerGate.release()

                            let payload = try await Self.toolResultObject(activeResponseTask.value)
                            responseTask = nil
                            XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                            XCTAssertEqual(payload["settlement"] as? String, "cancellation")
                            XCTAssertEqual(payload["mutation_state"] as? String, "not_applied")
                            XCTAssertEqual(payload["retryable"] as? Bool, true)
                            XCTAssertEqual(payload["operation_id"] as? String, operationID)
                            XCTAssertEqual(payload["tool"] as? String, toolName)
                            XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                            let record = try await Self.journalRecord(operationID: operationID)
                            XCTAssertEqual(
                                record.status.rawValue,
                                DomainMutationJournalStatus.cancelledBeforeCommit.rawValue
                            )
                        } catch {
                            pendingError = error
                        }
                        do {
                            try await cleanup()
                        } catch {
                            if pendingError == nil {
                                pendingError = error
                            }
                        }
                        if let pendingError {
                            throw pendingError
                        }
                    }
                }
            }
        }

        func testPromptExportPreDeadlineCompletionWinsAfterDelayedWatchdogInstallationForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await Self.assertPromptExportDelayedWatchdogCompletion(
                    toolName: toolName,
                    completionInstant: MCPTimeoutPolicy.promptExportExecutionDeadline - .nanoseconds(1),
                    expectsTimeout: false
                )
            }
        }

        func testPromptExportPostDeadlineCompletionTimesOutAfterDelayedWatchdogInstallationForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await Self.assertPromptExportDelayedWatchdogCompletion(
                    toolName: toolName,
                    completionInstant: MCPTimeoutPolicy.promptExportExecutionDeadline + .nanoseconds(1),
                    expectsTimeout: true
                )
            }
        }

        func testExplicitTimeoutModesUseAuthoritativeHostCompletionAcrossDelayedObservationForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                for timeoutMode in ["explicit_finite", "explicit_unbounded"] {
                    for expectsTimeout in [false, true] {
                        try await Self.assertPromptExportDelayedWatchdogCompletion(
                            toolName: toolName,
                            timeoutMode: timeoutMode,
                            completionInstant: MCPTimeoutPolicy.promptExportExecutionDeadline
                                + (expectsTimeout ? .nanoseconds(1) : .nanoseconds(-1)),
                            expectsTimeout: expectsTimeout
                        )
                    }
                }
            }
        }

        func testPromptExportCancellationAfterProviderEntryRetainsWatchdogSettlementOwnershipForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let connectionID = endpoint.connectionID
                    defer { MCPLifecycleDiagnostics.shared.endCapture(connectionID: connectionID) }
                    let context = fixture.contextA
                    let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                    let clock = MCPExportWatchdogManualClock()
                    let watchdogInstallationGate = MCPExecutionIgnoringCancellationGate()
                    let providerGate = MCPExecutionIgnoringCancellationGate()
                    let cancellationProbe = MCPPromptExportPhaseProbe()
                    let observerProbe = MCPToolEventObserverProbe()
                    let recorder = MCPExecutionTraceRecorder()
                    let operationID = "provider-entry-cancellation-\(toolName)-\(UUID().uuidString)"
                    let invocationProbe = PR4CanonicalInvocationProbe()
                    let installationEntered = expectation(description: "canonical provider entry owns installation gap")
                    let physicalProviderEntered = expectation(description: "physical provider reached pre-write continuation")
                    let installationCancelled = expectation(description: "request cancelled inside installation gap")
                    let watchdogCancelled = expectation(description: "watchdog retained request cancellation")
                    let settlementPublished = expectation(description: "physical cancellation settlement published once")
                    let providerResumed = expectation(description: "cancelled physical provider resumed its continuation")
                    let siblingGate = MCPExecutionIgnoringCancellationGate()
                    let siblingParked = expectation(description: "canonical sibling remains parked during cancellation settlement")
                    var siblingEndpoint: PersistentMCPTestEndpoint?
                    var siblingTask: Task<PersistentMCPTestRPCResponse, Error>?
                    let exportURL = context.rootURL.appendingPathComponent("\(operationID).md")
                    let runID = UUID()
                    let initialHostActiveInvocationCount = await domainHost.snapshot().activeInvocationCount
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    var observerToken: UUID?
                    var pendingError: Error?

                    @MainActor
                    func cleanup() async throws {
                        await watchdogInstallationGate.release()
                        await providerGate.release()
                        if let responseTask {
                            responseTask.cancel()
                            _ = try? await responseTask.value
                        }
                        await manager.debugSetAfterPromptExportProviderEntryForTesting(nil)
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await siblingGate.release()
                        if let siblingTask {
                            siblingTask.cancel()
                            _ = try? await siblingTask.value
                        }
                        if let siblingEndpoint {
                            MCPLifecycleDiagnostics.shared.endCapture(connectionID: siblingEndpoint.connectionID)
                            await manager.clearClientConnectionPolicy(for: siblingEndpoint.clientName)
                            await Self.cleanupEndpoint(siblingEndpoint, manager: manager)
                        }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        MCPToolExecutionTracer.setTestSink(nil)
                        if let observerToken {
                            await manager.unregisterToolEventObserver(for: runID, token: observerToken)
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    }

                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        MCPLifecycleDiagnostics.shared.beginCapture(connectionID: connectionID)
                        await manager.debugSeedConnectionRunRouting(
                            connectionID: connectionID,
                            runID: runID,
                            windowID: context.window.windowID
                        )
                        observerToken = await manager.registerToolEventObserver(
                            for: runID,
                            observer: ServerNetworkManager.ToolEventObserver(
                                onCalled: { _, observedToolName, _ in
                                    guard observedToolName == toolName else { return }
                                    await observerProbe.recordCalled()
                                },
                                onCompleted: { _, observedToolName, _, _, _ in
                                    guard observedToolName == toolName else { return }
                                    await observerProbe.recordCompleted()
                                }
                            )
                        )
                        await manager.debugSetAfterPromptExportProviderEntryForTesting {
                            hookedConnectionID,
                            hookedToolName in
                            guard hookedConnectionID == connectionID,
                                  hookedToolName == toolName
                            else { return }
                            installationEntered.fulfill()
                            await watchdogInstallationGate.enterAndWait()
                            // This hook runs inline on the server handler, placing cancellation
                            // after provider entry and before watchdog construction.
                            withUnsafeCurrentTask { $0?.cancel() }
                            await cancellationProbe.recordEntry()
                            installationCancelled.fulfill()
                        }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                            guard phase == .beforeDurableWrite else { return }
                            MainActor.assertIsolated()
                            invocationProbe.capture(toolName: toolName, windowID: context.window.windowID)
                            physicalProviderEntered.fulfill()
                            await providerGate.enterAndWait()
                            invocationProbe.capture(toolName: toolName, windowID: context.window.windowID)
                            providerResumed.fulfill()
                        }
                        MCPToolExecutionTracer.setTestSink { event in
                            recorder.append(event)
                            guard event.connectionID == connectionID,
                                  event.toolName == toolName,
                                  event.cancellationOrigin == .requestCancellation
                            else { return }
                            if event.phase == .cancellationRequested { watchdogCancelled.fulfill() }
                            if event.phase == .handlerCompleted,
                               event.cancellationOutcome == MCPToolExecutionSettlement.cancellation.rawValue
                            { settlementPublished.fulfill() }
                        }
                        await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "context_id": context.tabID.uuidString,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        await fulfillment(of: [installationEntered, physicalProviderEntered], timeout: 5)
                        let preWatchdogSleeperCount = await clock.sleeperCount()
                        XCTAssertEqual(preWatchdogSleeperCount, 0)
                        XCTAssertTrue(invocationProbe.failures().isEmpty)
                        let admittedPacket = try XCTUnwrap(invocationProbe.packets().first)
                        switch admittedPacket.origin {
                        case .network: break
                        case .trustedLocal: XCTFail("Physical export must retain the admitted network packet")
                        }
                        XCTAssertEqual(admittedPacket.connectionID, connectionID)
                        XCTAssertEqual(admittedPacket.toolName, toolName)
                        XCTAssertEqual(admittedPacket.metadata.invocationID, admittedPacket.invocationID)
                        XCTAssertEqual(admittedPacket.metadata.clientName, endpoint.clientName)
                        XCTAssertEqual(admittedPacket.metadata.windowID, context.window.windowID)
                        XCTAssertEqual(admittedPacket.metadata.tabContextHint?.tabID, context.tabID)
                        XCTAssertEqual(admittedPacket.metadata.tabContextHint?.workspaceID, context.workspaceID)
                        XCTAssertEqual(admittedPacket.dispatchAuthorization?.connectionID, connectionID)
                        let sibling = try await PersistentMCPTestEndpoint.make(
                            label: "pr4-post-entry-sibling-\(toolName)", networkManager: manager
                        )
                        siblingEndpoint = sibling
                        try await Self.prepareCanonicalReadFixture(
                            fixture, endpoint: sibling, context: fixture.contextB
                        )
                        MCPLifecycleDiagnostics.shared.beginCapture(connectionID: sibling.connectionID)
                        await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, observedToolName in
                            guard connectionID == sibling.connectionID,
                                  observedToolName == MCPWindowToolName.readFile
                            else { return }
                            siblingParked.fulfill()
                            await siblingGate.enterAndWait()
                        }
                        let activeSibling = Task {
                            try await sibling.callTool(
                                name: MCPWindowToolName.readFile,
                                arguments: ["path": fixture.contextB.fileURL.path]
                            )
                        }
                        siblingTask = activeSibling
                        await fulfillment(of: [siblingParked], timeout: 5)

                        await watchdogInstallationGate.release()
                        await fulfillment(of: [installationCancelled, watchdogCancelled], timeout: 5)
                        let cancellationReachedInstallationGap = await cancellationProbe.entryCount()
                        XCTAssertEqual(cancellationReachedInstallationGap, 1)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        _ = try? await activeResponseTask.value
                        responseTask = nil
                        let cancellationCompletionCount = await observerProbe.completedCount()
                        XCTAssertEqual(cancellationCompletionCount, 1)

                        await providerGate.release()
                        await fulfillment(of: [providerResumed], timeout: 5)
                        XCTAssertTrue(invocationProbe.failures().isEmpty)
                        XCTAssertEqual(invocationProbe.packets().count, 2)
                        let resumedPacket = try XCTUnwrap(invocationProbe.packets().last)
                        Self.assertSameCanonicalPacket(admittedPacket, resumedPacket)

                        await fulfillment(of: [settlementPublished], timeout: 5)
                        let settledHostActiveCount = await domainHost.snapshot().activeInvocationCount
                        XCTAssertEqual(settledHostActiveCount, initialHostActiveInvocationCount)
                        let lifecycle = MCPLifecycleDiagnostics.shared.snapshot(connectionID: connectionID)
                        let invocation = try XCTUnwrap(lifecycle.first { $0.phase == .providerEntered }?.invocationID)
                        XCTAssertEqual(invocation, admittedPacket.invocationID)
                        let phases = lifecycle.filter { $0.invocationID == invocation }.map(\.phase)
                        XCTAssertEqual(phases.count { $0 == .requestCancellation }, 1)
                        XCTAssertEqual(phases.count { $0 == .abandonedSettlement }, 1)
                        XCTAssertTrue(phases.contains(.handlerReturning))
                        XCTAssertLessThan(try XCTUnwrap(phases.firstIndex(of: .providerEntered)), try XCTUnwrap(phases.firstIndex(of: .requestCancellation)))
                        XCTAssertLessThan(try XCTUnwrap(phases.firstIndex(of: .providerReturning)), try XCTUnwrap(phases.firstIndex(of: .abandonedSettlement)))
                        let calledCount = await observerProbe.calledCount()
                        let completedCount = await observerProbe.completedCount()
                        XCTAssertEqual(calledCount, 1)
                        XCTAssertEqual(completedCount, 1)
                        let requestCancellationEvents = recorder.snapshot().count {
                            $0.connectionID == connectionID
                                && $0.toolName == toolName
                                && $0.phase == .cancellationRequested
                                && $0.cancellationOrigin == .requestCancellation
                        }
                        let settlementEvents = recorder.snapshot().count {
                            $0.connectionID == connectionID
                                && $0.toolName == toolName
                                && $0.phase == .handlerCompleted
                                && $0.cancellationOrigin == .requestCancellation
                        }
                        XCTAssertEqual(requestCancellationEvents, 1)
                        XCTAssertEqual(settlementEvents, 1)
                        let siblingStillActive = await manager.hasInFlightCalls(for: sibling.connectionID)
                        XCTAssertTrue(siblingStillActive)
                        XCTAssertEqual(
                            MCPLifecycleDiagnostics.shared.snapshot(connectionID: sibling.connectionID).map(\.phase),
                            [.requestEntered, .providerEntered, .providerReturning]
                        )
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await siblingGate.release()
                        let siblingResponse = try await activeSibling.value
                        siblingTask = nil
                        let siblingText = try Self.toolResultText(siblingResponse)
                        XCTAssertTrue(siblingText.contains(fixture.contextB.sentinel), siblingText)
                        XCTAssertFalse(siblingText.contains(fixture.contextA.sentinel), siblingText)
                        XCTAssertEqual(
                            MCPLifecycleDiagnostics.shared.snapshot(connectionID: sibling.connectionID).map(\.phase),
                            [.requestEntered, .providerEntered, .providerReturning, .handlerReturning]
                        )
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(
                            record.status.rawValue,
                            DomainMutationJournalStatus.cancelledBeforeCommit.rawValue
                        )
                        let remainingSleepers = await clock.sleeperCount()
                        XCTAssertEqual(remainingSleepers, 0)
                    } catch {
                        pendingError = error
                    }
                    do {
                        try await cleanup()
                    } catch {
                        if pendingError == nil {
                            pendingError = error
                        }
                    }
                    if let pendingError {
                        throw pendingError
                    }
                }
            }
        }

        func testPromptExportDeadlineEqualityPreservesAppliedAuthorityForBothPublicTools() async throws {
            for toolName in ["prompt", "workspace_context"] {
                let operationID = "applied-equality-\(toolName)-\(UUID().uuidString)"
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let clock = MCPExportWatchdogManualClock()
                    let preWriteGate = MCPExecutionIgnoringCancellationGate()
                    let schedulingGate = ExecutionWatchdogSchedulingGate(blocking: .operationCompleted)
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(toolName)-\(operationID).md")
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment(
                        eventDidProduce: { await schedulingGate.eventDidProduce($0) },
                        beforeEventConsumption: { await schedulingGate.beforeEventConsumption($0) }
                    ))
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .beforeDurableWrite else { return }
                        await preWriteGate.enterAndWait()
                    }
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: toolName,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        try await clock.waitForSleeperCount(1)
                        try await preWriteGate.waitUntilEntered(count: 1)
                        try await clock.advanceWithoutWakingSleepers(
                            by: MCPTimeoutPolicy.promptExportExecutionDeadline
                        )
                        await preWriteGate.release()
                        await schedulingGate.waitUntilConsumptionPaused()
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                        await schedulingGate.waitUntilProduced(.deadlineExpired)
                        await schedulingGate.open()

                        let response = try await activeResponseTask.value
                        let payload = try Self.toolResultObject(response)
                        responseTask = nil
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                        XCTAssertEqual(payload["settlement"] as? String, "success")
                        XCTAssertEqual(payload["mutation_state"] as? String, "applied")
                        XCTAssertEqual(payload["retryable"] as? Bool, false)
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(record.toolName, toolName)
                        XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await preWriteGate.release()
                        await schedulingGate.open()
                        responseTask?.cancel()
                        if let responseTask { _ = try? await responseTask.value }
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }
    }
#endif
