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
        func testPromptExportWatchdogPreservesPreAndPostCommitTruth() async throws {
            for (toolName, postCommit) in ["prompt", "workspace_context"].flatMap({ toolName in
                [false, true].map { (toolName, $0) }
            }) {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let clock = MCPExportWatchdogManualClock()
                    let phaseGate = MCPExecutionIgnoringCancellationGate()
                    let label = "\(toolName)-\(postCommit ? "post-commit" : "pre-commit")"
                    let operationID = "\(label)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == (postCommit ? .afterDurableWrite : .beforeDurableWrite) else { return }
                        await phaseGate.enterAndWait()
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
                        try await phaseGate.waitUntilEntered(count: 1)
                        XCTAssertEqual(FileManager.default.fileExists(atPath: exportURL.path), postCommit)
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                        await phaseGate.release()

                        let response = try await activeResponseTask.value
                        let payload = try Self.toolResultObject(response)
                        responseTask = nil
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                        XCTAssertEqual(payload["settlement"] as? String, postCommit ? "error" : "cancellation")
                        XCTAssertEqual(
                            payload["mutation_state"] as? String,
                            postCommit ? "indeterminate_after_commit" : "not_applied"
                        )
                        XCTAssertEqual(payload["retryable"] as? Bool, !postCommit)
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                        XCTAssertEqual(FileManager.default.fileExists(atPath: exportURL.path), postCommit)
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(
                            record.status.rawValue,
                            postCommit
                                ? DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                                : DomainMutationJournalStatus.cancelledBeforeCommit.rawValue
                        )

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await phaseGate.release()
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

        func testPromptExportCleanupUnresponsiveRetainsEventualJournalTruth() async throws {
            for toolName in ["prompt", "workspace_context"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let clock = MCPExportWatchdogManualClock()
                    let afterWriteGate = MCPExecutionIgnoringCancellationGate()
                    let operationID = "cleanup-unresponsive-\(toolName)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .afterDurableWrite else { return }
                        await afterWriteGate.enterAndWait()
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
                        try await afterWriteGate.waitUntilEntered(count: 1)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                        try await clock.waitForSleeperCount(1)
                        try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)
                        let terminalResponse = try await activeResponseTask.value
                        responseTask = nil
                        let terminalError = try Self.watchdogTerminalError(from: terminalResponse)
                        XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                        let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                        XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                        XCTAssertEqual(terminalData["tool_name"] as? String, toolName)
                        XCTAssertFalse((terminalData["handler_phase"] as? String ?? "").isEmpty)
                        XCTAssertNotNil((terminalData["invocation_id"] as? String).flatMap(UUID.init(uuidString:)))
                        let isTerminal = await manager.debugIsExecutionWatchdogTerminal(
                            connectionID: endpoint.connectionID
                        )
                        XCTAssertTrue(isTerminal)

                        await afterWriteGate.release()
                        let settled = await Self.waitUntil {
                            guard let record = try? await Self.journalRecord(operationID: operationID) else { return false }
                            return record.status.rawValue == DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                        }
                        XCTAssertTrue(settled)
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(
                            record.status.rawValue,
                            DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                        )
                        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                    } catch {
                        await afterWriteGate.release()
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

        func testWatchdogForceDisconnectWritesTerminalJSONRPCErrorsForEveryPipelinedRequest() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let endpoint = try fixture.endpointA()
                let lifecycleSettled = expectation(description: "force-disconnected provider settled")
                defer { MCPLifecycleDiagnostics.shared.endCapture(connectionID: endpoint.connectionID) }
                let clock = MCPExportWatchdogManualClock()
                let providerGate = MCPExecutionIgnoringCancellationGate()
                var firstTask: Task<PersistentMCPTestRPCResponse, Error>?
                var secondTask: Task<PersistentMCPTestRPCResponse, Error>?

                await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.prompt) {
                    await providerGate.enterAndWait()
                    return .object(["ok": .bool(true)])
                }
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: endpoint.connectionID) { event in
                        if event.phase == .forceDisconnectedSettlement { lifecycleSettled.fulfill() }
                    }
                    let firstRequestID = endpoint.client.nextRequestIDForTesting()
                    let activeFirstTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "export", "_rawJSON": true]
                        )
                    }
                    firstTask = activeFirstTask
                    try await providerGate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeper(
                        expected: MCPTimeoutPolicy.promptExportExecutionDeadline
                    )
                    let initialIngress = await endpoint.connectionManager.transportIngressSnapshot()
                    let initialAcceptedFrameCount = try XCTUnwrap(initialIngress?.acceptedFrameCount)

                    let secondRequestID = endpoint.client.nextRequestIDForTesting()
                    let activeSecondTask = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "export", "_rawJSON": true]
                        )
                    }
                    secondTask = activeSecondTask
                    let secondFrameAccepted = await Self.waitUntil {
                        guard let ingress = await endpoint.connectionManager.transportIngressSnapshot() else {
                            return false
                        }
                        return ingress.acceptedFrameCount >= initialAcceptedFrameCount + 1
                    }
                    XCTAssertTrue(secondFrameAccepted)
                    let bothCallsAdmitted = await Self.waitUntil {
                        await manager.debugExecutionWatchdogAdmittedCallCount(connectionID: endpoint.connectionID) >= 2
                    }
                    XCTAssertTrue(bothCallsAdmitted)

                    try await clock.advanceNext(expected: MCPTimeoutPolicy.promptExportExecutionDeadline)
                    try await clock.waitForSleeper(
                        expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace
                    )
                    try await clock.advanceSleeper(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)

                    let firstResponse = try await activeFirstTask.value
                    firstTask = nil
                    let secondResponse = try await activeSecondTask.value
                    secondTask = nil
                    XCTAssertEqual(
                        Set([firstResponse.id, secondResponse.id]),
                        Set([firstRequestID, secondRequestID])
                    )
                    for response in [firstResponse, secondResponse] {
                        let terminalError = try Self.watchdogTerminalError(from: response)
                        XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                        let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                        XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                        XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                        XCTAssertFalse((terminalData["handler_phase"] as? String ?? "").isEmpty)
                        XCTAssertNotNil((terminalData["invocation_id"] as? String).flatMap(UUID.init(uuidString:)))
                    }
                    let isTerminal = await manager.debugIsExecutionWatchdogTerminal(
                        connectionID: endpoint.connectionID
                    )
                    XCTAssertTrue(isTerminal)

                    do {
                        _ = try await endpoint.client.request(method: "tools/list", params: [:])
                        XCTFail("watchdog-terminal socket unexpectedly accepted a request")
                    } catch PersistentMCPTestSocketClient.ClientError.closed {
                        // The two terminal errors were delivered before the connection closed.
                    }

                    let beforeRelease = MCPLifecycleDiagnostics.shared.snapshot(connectionID: endpoint.connectionID)
                    let invocation = try XCTUnwrap(beforeRelease.first { $0.phase == .providerEntered }?.invocationID)
                    let phases = beforeRelease.filter { $0.invocationID == invocation }.map(\.phase)
                    XCTAssertTrue(phases.contains(.deadlineCancellation))
                    XCTAssertTrue(phases.contains(.cleanupGraceExpired))
                    XCTAssertTrue(phases.contains(.watchdogAbort))
                    XCTAssertFalse(phases.contains(.providerReturning))
                    await providerGate.release()
                    await fulfillment(of: [lifecycleSettled], timeout: 5)
                    let settled = MCPLifecycleDiagnostics.shared.snapshot(connectionID: endpoint.connectionID)
                        .filter { $0.invocationID == invocation }.map(\.phase)
                    XCTAssertLessThan(try XCTUnwrap(settled.firstIndex(of: .watchdogAbort)), try XCTUnwrap(settled.firstIndex(of: .providerReturning)))
                    XCTAssertLessThan(try XCTUnwrap(settled.firstIndex(of: .providerReturning)), try XCTUnwrap(settled.firstIndex(of: .forceDisconnectedSettlement)))
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.prompt,
                        operation: nil
                    )
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await providerGate.release()
                    firstTask?.cancel()
                    secondTask?.cancel()
                    if let firstTask { _ = try? await firstTask.value }
                    if let secondTask { _ = try? await secondTask.value }
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.prompt,
                        operation: nil
                    )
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

        /// A window-exclusive call queued behind a stalled holder gives up at the pre-write wait
        /// budget, both in the connection lane (same connection) and on the window lease (sibling
        /// connection bound to the same window). Neither starts; the holder keeps its lease.
        func testQueuedWindowMutationsTimeOutBehindStalledHolderWithoutStartingOrDisturbingIt() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let endpoint = try fixture.endpointA()
                let clock = MCPExportWatchdogManualClock()
                let holderGate = MCPExecutionIgnoringCancellationGate()
                let providerEntries = MCPProviderEntryCounter()
                var sibling: PersistentMCPTestEndpoint?
                var pending: [Task<PersistentMCPTestRPCResponse, Error>] = []
                let arguments: [String: Any] = [
                    "path": fixture.contextA.fileURL.path,
                    "search": "queued-mutation-probe",
                    "replace": "unused",
                    "_rawJSON": true
                ]

                func cleanUp() async {
                    await holderGate.release()
                    for task in pending {
                        task.cancel()
                        _ = try? await task.value
                    }
                    await manager.debugSetResolvedToolOperationOverride(
                        toolName: MCPWindowToolName.applyEdits,
                        operation: nil
                    )
                    for connectionID in [endpoint.connectionID] + [sibling?.connectionID].compactMap(\.self) {
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: connectionID, identity: nil)
                    }
                    if let sibling { await Self.cleanupEndpoint(sibling, manager: manager) }
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await fixture.cleanup()
                }

                await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.applyEdits) {
                    if providerEntries.increment() == 1 {
                        await holderGate.enterAndWait()
                    }
                    return .object(["status": .string("success")])
                }
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let createdSibling = try await PersistentMCPTestEndpoint.make(
                        label: "window-lease-follower",
                        networkManager: manager,
                        requiredToolNames: [MCPWindowToolName.applyEdits, "bind_context"]
                    )
                    sibling = createdSibling
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: createdSibling)

                    let holder = Task { try await endpoint.callTool(name: MCPWindowToolName.applyEdits, arguments: arguments) }
                    pending.append(holder)
                    try await holderGate.waitUntilEntered(count: 1)

                    // Same connection: queues in the connection lane behind the holder.
                    let laneFollower = Task {
                        try await endpoint.callTool(name: MCPWindowToolName.applyEdits, arguments: arguments)
                    }
                    pending.append(laneFollower)
                    try await clock.waitForSleeperCount(1)
                    // Sibling connection, same window: passes its own lane, queues on the window lease.
                    let leaseFollower = Task {
                        try await createdSibling.callTool(name: MCPWindowToolName.applyEdits, arguments: arguments)
                    }
                    pending.append(leaseFollower)
                    let domainHost = AppDomainRuntimeComposition.shared.runtime.domainHost
                    let leaseWaiterQueued = await Self.waitUntil {
                        await domainHost.snapshot().resourceAdmissionWaiterCount == 1
                    }
                    XCTAssertTrue(leaseWaiterQueued)
                    try await clock.waitForSleeperCount(2)
                    try await clock.advanceSleeper(expected: MCPTimeoutPolicy.mutationPreWriteWaitBudget)
                    try await clock.advanceSleeper(expected: MCPTimeoutPolicy.mutationPreWriteWaitBudget)

                    for follower in [laneFollower, leaseFollower] {
                        let object = try await Self.toolResultObject(follower.value)
                        XCTAssertEqual(object["code"] as? String, "tool_execution_admission_timeout")
                        XCTAssertEqual(object["error"] as? String, MCPMutationRetryableFailure.admissionTimeout().errorMessage)
                        XCTAssertEqual(object["retryable"] as? Bool, true)
                        XCTAssertEqual((object["retry_after_ms"] as? NSNumber)?.intValue, 1000)
                        XCTAssertEqual(object["mutation_state"] as? String, "not_applied")
                        XCTAssertEqual(object["settlement"] as? String, "admission_timeout")
                        XCTAssertEqual((object["edits_applied"] as? NSNumber)?.intValue, 0)
                        XCTAssertEqual(object["tool"] as? String, MCPWindowToolName.applyEdits)
                    }
                    XCTAssertEqual(providerEntries.value, 1, "queued calls never reach the provider")

                    await holderGate.release()
                    let holderText = try await Self.toolResultText(holder.value)
                    XCTAssertFalse(holderText.contains("admission_timeout"), holderText)

                    let next = try await createdSibling.callTool(name: MCPWindowToolName.applyEdits, arguments: arguments)
                    XCTAssertFalse(try Self.toolResultText(next).contains("admission_timeout"))
                    XCTAssertEqual(providerEntries.value, 2, "the window lease is free again once the holder settles")

                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.applyEdits) {
                        throw WorkspaceSeededAuthorityWaitTimeout()
                    }
                    let freshnessResponse = try await createdSibling.callTool(
                        name: MCPWindowToolName.applyEdits,
                        arguments: arguments
                    )
                    let freshness = try Self.toolResultObject(freshnessResponse)
                    XCTAssertEqual(freshness["code"] as? String, "workspace_freshness_timeout")
                    XCTAssertEqual(freshness["settlement"] as? String, "workspace_freshness_timeout")
                    XCTAssertEqual(freshness["mutation_state"] as? String, "not_applied")
                    XCTAssertEqual(freshness["retryable"] as? Bool, true)
                    XCTAssertEqual((freshness["edits_applied"] as? NSNumber)?.intValue, 0)
                    XCTAssertEqual(freshness["suggestion"] as? String, MCPMutationRetryableFailure.workspaceFreshnessUnavailable().suggestion)

                    pending.removeAll()
                    await cleanUp()
                    try await fixture.assertCleanedUp()
                } catch {
                    await cleanUp()
                    throw error
                }
            }
        }

        /// The reported outage: a selection change stalled before its body, and the watchdog severed
        /// the connection, so every later call on it failed with "Transport closed".
        func testCallStalledBeforeItsBodyFailsAloneAndItsConnectionStaysUsable() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                let manager = fixture.networkManager
                let host = AppDomainRuntimeComposition.shared.runtime.domainHost
                var endpoint: PersistentMCPTestEndpoint?
                func cleanUp() async {
                    await host.debugSetBeforeProviderActivationForTesting(nil)
                    await gate.release()
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    if let endpoint { await Self.cleanupEndpoint(endpoint, manager: manager) }
                    await fixture.cleanup()
                }
                do {
                    let connected = try await PersistentMCPTestEndpoint.make(
                        label: "stalled-before-body", networkManager: manager,
                        clientName: "stalled-before-body-\(UUID().uuidString)",
                        requiredToolNames: [MCPWindowToolName.manageSelection]
                    )
                    endpoint = connected
                    try await fixture.registerDomainWorkspace(fixture.contextA)
                    try await Self.activateWorkspace(for: fixture.contextA)
                    _ = try await connected.callTool(
                        name: "bind_context", arguments: ["op": "bind", "context_id": fixture.contextA.tabID.uuidString]
                    )
                    let fileName = fixture.contextA.fileURL.lastPathComponent
                    @Sendable func selection(_ arguments: [String: Any]) async throws -> String {
                        try await Self.toolResultText(connected.callTool(name: MCPWindowToolName.manageSelection, arguments: arguments))
                    }
                    let selected = try await selection(["op": "set", "paths": [fixture.contextA.fileURL.path], "view": "files"])
                    XCTAssertTrue(selected.contains(fileName), selected)

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    await host.debugSetBeforeProviderActivationForTesting { _, tool, _ in
                        if tool == MCPWindowToolName.manageSelection { await gate.enterAndWait() }
                    }
                    let stalled = Task { try await selection(["op": "clear"]) }
                    try await gate.waitUntilEntered(count: 1)
                    await host.debugSetBeforeProviderActivationForTesting(nil)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace)

                    let failure = try await stalled.value
                    XCTAssertTrue(failure.contains("tool_execution_not_started"), failure)
                    XCTAssertTrue(failure.contains("withdrawn before making any change"), failure)
                    let isTerminal = await manager.debugIsExecutionWatchdogTerminal(connectionID: connected.connectionID)
                    XCTAssertFalse(isTerminal)
                    let whileUnwinding = try await selection(["op": "get", "view": "files"])
                    XCTAssertTrue(whileUnwinding.contains(fileName), whileUnwinding)

                    await gate.release()
                    let didSettle = await Self.waitUntil { MCPWithdrawnCallLedger.shared.unsettledCount(connected.connectionID) == 0 }
                    XCTAssertTrue(didSettle)
                    let afterRelease = try await selection(["op": "get", "view": "files"])
                    XCTAssertTrue(afterRelease.contains(fileName), "The withdrawn clear must never apply: \(afterRelease)")
                    await cleanUp()
                    try await fixture.assertCleanedUp()
                } catch {
                    await cleanUp()
                    throw error
                }
            }
        }

        func testRealManageSelectionDrainTimeoutSettlesDuringGraceAndKeepsQueuedCallUsable() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                let recorder = MCPExecutionTraceRecorder()
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                var endpoint: PersistentMCPTestEndpoint?
                var manageTask: Task<PersistentMCPTestRPCResponse, Error>?
                var queuedReadTask: Task<PersistentMCPTestRPCResponse, Error>?

                MCPToolExecutionTracer.setTestSink { recorder.append($0) }
                server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                    await gate.enterAndWait()
                }
                do {
                    let clientName = "real-manage-selection-watchdog-\(UUID().uuidString)"
                    let runID = UUID()
                    await manager.installClientConnectionPolicy(
                        for: clientName,
                        windowID: fixture.contextA.window.windowID,
                        restrictedTools: [],
                        tabID: fixture.contextA.tabID,
                        runID: runID,
                        additionalTools: [],
                        purpose: .agentModeRun
                    )
                    let createdEndpoint = try await PersistentMCPTestEndpoint.make(
                        label: "real-manage-selection-watchdog",
                        networkManager: manager,
                        clientName: clientName,
                        requiredToolNames: [
                            MCPWindowToolName.readFile,
                            MCPWindowToolName.manageSelection
                        ]
                    )
                    endpoint = createdEndpoint
                    try await fixture.registerDomainWorkspace(fixture.contextA)
                    try await Self.activateWorkspace(for: fixture.contextA)
                    let bindResponse = try await createdEndpoint.callTool(
                        name: "bind_context",
                        arguments: ["op": "bind", "context_id": fixture.contextA.tabID.uuidString]
                    )
                    XCTAssertFalse(bindResponse.rawJSON.contains("\"isError\":true"), bindResponse.rawJSON)
                    let authority = try XCTUnwrap(
                        server.runRouteBindings.tabContextByConnectionID[createdEndpoint.connectionID]?.frozenFileToolAuthority
                    )
                    try server.bindTabForConnection(
                        route: server.routeResources,
                        connectionID: createdEndpoint.connectionID,
                        clientName: clientName,
                        tabID: fixture.contextA.tabID,
                        workspaceID: fixture.contextA.workspaceID,
                        windowID: fixture.contextA.window.windowID,
                        runID: runID,
                        frozenFileToolAuthority: authority
                    )
                    await manager.setRunPurpose(.agentModeRun, for: createdEndpoint.connectionID)
                    await manager.debugSeedConnectionRunRouting(
                        connectionID: createdEndpoint.connectionID,
                        runID: runID,
                        purpose: .agentModeRun,
                        windowID: fixture.contextA.window.windowID
                    )
                    let registration = try await AppDomainRuntimeComposition.shared.runtime
                        .routingCoordinator.currentRegistration(connectionID: createdEndpoint.connectionID)
                    let routingOutcome = await AppDomainRuntimeComposition.shared.runtime.routingCoordinator.bind(
                        connection: registration,
                        binding: .runScoped(
                            runID: runID,
                            context: .init(
                                workspaceID: fixture.contextA.workspaceID,
                                contextID: fixture.contextA.tabID
                            )
                        ),
                        operationID: UUID()
                    )
                    XCTAssertTrue(
                        routingOutcome.disposition == .applied || routingOutcome.disposition == .unchanged,
                        routingOutcome.diagnostic ?? "Domain run routing was not established"
                    )
                    let readTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    try await gate.waitUntilEntered(count: 1)
                    _ = try await readTask.value

                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    let activeManageTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.manageSelection,
                            arguments: ["op": "get"]
                        )
                    }
                    manageTask = activeManageTask
                    try await clock.waitForSleeperCount(1)
                    let waiterRegistered = await Self.waitUntil {
                        server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWaiterCount == 1
                    }
                    XCTAssertTrue(waiterRegistered)

                    let activeQueuedReadTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    queuedReadTask = activeQueuedReadTask
                    let queuedReadResponse = try await activeQueuedReadTask.value
                    queuedReadTask = nil
                    let queuedReadText = try Self.toolResultText(queuedReadResponse)
                    XCTAssertTrue(queuedReadText.contains(fixture.contextA.sentinel), queuedReadText)

                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    let timeoutResponse = try await activeManageTask.value
                    manageTask = nil
                    let timeoutText = try Self.toolResultText(timeoutResponse)
                    XCTAssertEqual(timeoutText.components(separatedBy: "tool_execution_timeout").count - 1, 1, timeoutText)
                    XCTAssertEqual(server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWaiterCount, 0)
                    XCTAssertEqual(server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWorkerCount, 1)

                    let isTerminal = await manager.debugIsExecutionWatchdogTerminal(connectionID: createdEndpoint.connectionID)
                    XCTAssertFalse(isTerminal)
                    let events = recorder.snapshot().filter {
                        $0.connectionID == createdEndpoint.connectionID
                            && $0.toolName == MCPWindowToolName.manageSelection
                    }
                    XCTAssertTrue(events.contains { $0.phase == .deadlineExpired })
                    XCTAssertFalse(events.contains { $0.phase == .cleanupGraceExpired })
                    XCTAssertFalse(events.contains { $0.phase == .connectionForceDisconnectRequested })

                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    _ = try await createdEndpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "get"]
                    )
                    _ = try await createdEndpoint.client.request(method: "tools/list", params: [:])

                    MCPToolExecutionTracer.setTestSink(nil)
                    await Self.cleanupEndpoint(createdEndpoint, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    manageTask?.cancel()
                    queuedReadTask?.cancel()
                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    if let manageTask { _ = try? await manageTask.value }
                    if let queuedReadTask { _ = try? await queuedReadTask.value }
                    if let endpoint { await Self.cleanupEndpoint(endpoint, manager: manager) }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testReadAutoSelectionThenImmediateManageSelectionAddAndGetPreservesCanonicalOwnership() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let gate = MCPExecutionIgnoringCancellationGate()
                let server = fixture.contextA.window.mcpServer
                let store = fixture.contextA.window.workspaceFileContextStore
                let manager = fixture.networkManager
                let secondRelativePath = "Sources/ImmediateOwnership.swift"
                let secondURL = fixture.contextA.rootURL.appendingPathComponent(secondRelativePath)
                var endpoint: PersistentMCPTestEndpoint?
                _ = try await store.createFile(
                    rootID: fixture.contextA.rootID,
                    relativePath: secondRelativePath,
                    content: SwiftFixtureSource.emptyStruct("ImmediateOwnership")
                )
                server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                    await gate.enterAndWait()
                }
                do {
                    let clientName = "selection-ownership-\(UUID().uuidString)"
                    let runID = UUID()
                    await manager.installClientConnectionPolicy(
                        for: clientName,
                        windowID: fixture.contextA.window.windowID,
                        restrictedTools: [],
                        tabID: fixture.contextA.tabID,
                        runID: runID,
                        additionalTools: [],
                        purpose: .agentModeRun
                    )
                    let createdEndpoint = try await PersistentMCPTestEndpoint.make(
                        label: "selection-ownership",
                        networkManager: manager,
                        clientName: clientName,
                        requiredToolNames: [
                            MCPWindowToolName.readFile,
                            MCPWindowToolName.manageSelection
                        ]
                    )
                    endpoint = createdEndpoint
                    try await fixture.registerDomainWorkspace(fixture.contextA)
                    try await Self.activateWorkspace(for: fixture.contextA)
                    let bindResponse = try await createdEndpoint.callTool(
                        name: "bind_context",
                        arguments: ["op": "bind", "context_id": fixture.contextA.tabID.uuidString]
                    )
                    XCTAssertFalse(bindResponse.rawJSON.contains("\"isError\":true"), bindResponse.rawJSON)
                    await manager.setRunPurpose(.agentModeRun, for: createdEndpoint.connectionID)
                    await manager.debugSeedConnectionRunRouting(
                        connectionID: createdEndpoint.connectionID,
                        runID: runID,
                        purpose: .agentModeRun,
                        windowID: fixture.contextA.window.windowID
                    )
                    let registration = try await AppDomainRuntimeComposition.shared.runtime
                        .routingCoordinator.currentRegistration(connectionID: createdEndpoint.connectionID)
                    let routingOutcome = await AppDomainRuntimeComposition.shared.runtime.routingCoordinator.bind(
                        connection: registration,
                        binding: .runScoped(
                            runID: runID,
                            context: .init(
                                workspaceID: fixture.contextA.workspaceID,
                                contextID: fixture.contextA.tabID
                            )
                        ),
                        operationID: UUID()
                    )
                    XCTAssertTrue(
                        routingOutcome.disposition == .applied || routingOutcome.disposition == .unchanged,
                        routingOutcome.diagnostic ?? "Domain run routing was not established"
                    )
                    let clearResponse = try await createdEndpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "clear"]
                    )
                    XCTAssertFalse(clearResponse.rawJSON.contains("\"isError\":true"), clearResponse.rawJSON)
                    let readTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    try await gate.waitUntilEntered(count: 1)
                    let readResponse = try await readTask.value
                    XCTAssertFalse(readResponse.rawJSON.contains("\"isError\":true"), readResponse.rawJSON)

                    let addTask = Task {
                        try await createdEndpoint.callTool(
                            name: MCPWindowToolName.manageSelection,
                            arguments: [
                                "op": "add",
                                "paths": [secondURL.path],
                                "view": "files"
                            ]
                        )
                    }
                    let waiterRegistered = await Self.waitUntil {
                        server.readFileAutoSelectionDiagnosticsSnapshot().canonicalWaiterCount == 1
                    }
                    XCTAssertTrue(waiterRegistered)
                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    let addResponse = try await addTask.value
                    XCTAssertFalse(addResponse.rawJSON.contains("\"isError\":true"), addResponse.rawJSON)

                    let getResponse = try await createdEndpoint.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: [
                            "op": "get",
                            "view": "files"
                        ]
                    )
                    let getText = try Self.toolResultText(getResponse)
                    XCTAssertTrue(getText.contains(fixture.contextA.fileURL.lastPathComponent), getText)
                    XCTAssertTrue(getText.contains(secondURL.lastPathComponent), getText)

                    let canonical = try XCTUnwrap(
                        server.runRouteBindings.tabContextByConnectionID[createdEndpoint.connectionID]?.selection
                    )
                    XCTAssertEqual(
                        Set(canonical.selectedPaths),
                        Set([fixture.contextA.fileURL.path, secondURL.path])
                    )
                    let mirrored = try XCTUnwrap(
                        fixture.contextA.window.workspaceManager.composeTab(with: fixture.contextA.tabID)?.selection
                    )
                    XCTAssertEqual(Set(mirrored.selectedPaths), Set(canonical.selectedPaths))

                    await Self.cleanupEndpoint(createdEndpoint, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await gate.release()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    if let endpoint { await Self.cleanupEndpoint(endpoint, manager: manager) }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testPromptExportPhaseAndDeliveryTracesShareCanonicalIdentity() async throws {
            #if DEBUG
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let manager = fixture.networkManager
                    let endpoint = try fixture.endpointA()
                    let traceDefaults = UserDefaults.standard
                    let traceKey = "enableMCPResponseDeliveryTrace"
                    let priorTraceValue = traceDefaults.object(forKey: traceKey)
                    let clock = MCPExportWatchdogManualClock()
                    let cases = [
                        (requestedName: "prompt", wireName: MCPWindowToolName.prompt),
                        (requestedName: "workspace_context", wireName: MCPWindowToolName.workspaceContext)
                    ]
                    var formattingGate: MCPExecutionIgnoringCancellationGate?
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    traceDefaults.set(true, forKey: traceKey)
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                    do {
                        for testCase in cases {
                            let executionRecorder = MCPExecutionTraceRecorder()
                            let pathSentinel = "export-trace-content-sentinel-\(testCase.requestedName)"
                            let requestID = endpoint.client.nextRequestIDForTesting()
                            let activeFormattingGate = MCPExecutionIgnoringCancellationGate()
                            formattingGate = activeFormattingGate
                            MCPResponseDeliveryTracer.resetDebugEvents()
                            MCPToolExecutionTracer.setTestSink { executionRecorder.append($0) }
                            await manager.debugSetResolvedToolOperationOverride(toolName: testCase.wireName) {
                                .object(["ok": .bool(true)])
                            }
                            await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, toolName in
                                guard connectionID == endpoint.connectionID,
                                      toolName == testCase.wireName
                                else { return }
                                await activeFormattingGate.enterAndWait()
                            }

                            let activeResponseTask = Task {
                                try await endpoint.callTool(
                                    name: testCase.wireName,
                                    arguments: [
                                        "op": "export",
                                        "path": fixture.contextA.rootURL.appendingPathComponent(pathSentinel).path,
                                        "operation_id": "export-trace-correlation-\(UUID().uuidString)",
                                        "_rawJSON": true
                                    ]
                                )
                            }
                            responseTask = activeResponseTask
                            try await activeFormattingGate.waitUntilEntered(count: 1)
                            let responseDeliveryDeadline = try XCTUnwrap(
                                MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                    connectionID: endpoint.connectionID.uuidString,
                                    connectionGeneration: 1,
                                    requestID: .number(Int64(requestID))
                                ),
                                testCase.requestedName
                            )
                            XCTAssertEqual(
                                responseDeliveryDeadline.instant,
                                .seconds(MCPTimeoutPolicy.promptExportTotalEnvelopeSeconds),
                                testCase.requestedName
                            )
                            XCTAssertFalse(responseDeliveryDeadline.hasExpired, testCase.requestedName)
                            await activeFormattingGate.release()
                            _ = try await activeResponseTask.value
                            // Receiving bytes does not join server-side send bookkeeping.
                            // This actor hop waits for deadline retirement and delivery tracing.
                            _ = await endpoint.connectionManager.responseDeliverySnapshot()
                            responseTask = nil
                            formattingGate = nil
                            await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                            XCTAssertNil(
                                MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                    connectionID: endpoint.connectionID.uuidString,
                                    connectionGeneration: 1,
                                    requestID: .number(Int64(requestID))
                                ),
                                testCase.requestedName
                            )

                            let executionEvents = executionRecorder.snapshot().filter {
                                $0.toolName == testCase.wireName
                            }
                            let provider = try XCTUnwrap(
                                executionEvents.first { $0.phase == .handlerCompleted },
                                testCase.requestedName
                            )
                            let requestIdentity = try XCTUnwrap(provider.requestIdentity, testCase.requestedName)
                            XCTAssertEqual(
                                requestIdentity.appInvocationID.flatMap(UUID.init(uuidString:)),
                                provider.invocationID,
                                testCase.requestedName
                            )
                            XCTAssertEqual(requestIdentity.jsonRPCRequestID, .number(Int64(requestID)))
                            XCTAssertNotNil(requestIdentity.connectionID, testCase.requestedName)

                            let phaseEvents = executionEvents.filter { $0.phase == .handlerPhaseTransition }
                            XCTAssertEqual(
                                phaseEvents.map { $0.handlerPhase?.phase },
                                [
                                    .promptExportFormatting,
                                    .promptExportFormatting,
                                    .promptExportPublication,
                                    .promptExportPublication
                                ],
                                testCase.requestedName
                            )
                            XCTAssertEqual(
                                phaseEvents.map { $0.handlerPhase?.transition },
                                [.started, .completed, .started, .completed],
                                testCase.requestedName
                            )
                            XCTAssertTrue(phaseEvents.allSatisfy {
                                $0.invocationID == provider.invocationID
                                    && $0.requestIdentity == requestIdentity
                                    && $0.toolName == testCase.wireName
                            }, testCase.requestedName)
                            XCTAssertFalse(phaseEvents.contains {
                                $0.description.contains(pathSentinel)
                            }, testCase.requestedName)

                            let deliveryEvents = MCPResponseDeliveryTracer.debugEventSnapshot()
                            for phase in [
                                "handler_result_ready",
                                "sdk_encode_completed",
                                "transport_write_started",
                                "transport_write_completed"
                            ] {
                                let phaseEvents = deliveryEvents.filter { $0.phase == phase }
                                let event = try XCTUnwrap(deliveryEvents.first {
                                    $0.phase == phase
                                        && $0.requestIdentity?.jsonRPCRequestID == requestIdentity.jsonRPCRequestID
                                        && $0.requestIdentity?.connectionID == requestIdentity.connectionID
                                        && $0.requestIdentity?.requestOrdinal == requestIdentity.requestOrdinal
                                }, "\(testCase.requestedName): \(phase); candidates=\(phaseEvents)")
                                XCTAssertEqual(
                                    event.requestIdentity?.appInvocationID.flatMap(UUID.init(uuidString:)),
                                    provider.invocationID,
                                    testCase.requestedName
                                )
                                if phase == "handler_result_ready" {
                                    XCTAssertEqual(event.tool, testCase.wireName, testCase.requestedName)
                                }
                            }

                            MCPToolExecutionTracer.setTestSink(nil)
                            MCPResponseDeliveryTracer.resetDebugEvents()
                            await manager.debugSetResolvedToolOperationOverride(
                                toolName: testCase.wireName,
                                operation: nil
                            )
                        }

                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        if let priorTraceValue {
                            traceDefaults.set(priorTraceValue, forKey: traceKey)
                        } else {
                            traceDefaults.removeObject(forKey: traceKey)
                        }
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await formattingGate?.release()
                        responseTask?.cancel()
                        if let responseTask { _ = try? await responseTask.value }
                        MCPToolExecutionTracer.setTestSink(nil)
                        MCPResponseDeliveryTracer.resetDebugEvents()
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        for canonicalName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                            await manager.debugSetResolvedToolOperationOverride(
                                toolName: canonicalName,
                                operation: nil
                            )
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        if let priorTraceValue {
                            traceDefaults.set(priorTraceValue, forKey: traceKey)
                        } else {
                            traceDefaults.removeObject(forKey: traceKey)
                        }
                        await fixture.cleanup()
                        throw error
                    }
                }
            #else
                throw XCTSkip("Correlated tracer capture requires a DEBUG build")
            #endif
        }

        func testEarlyProtectedExportFailuresRetainDerivedOperationIDAsNotApplied() async throws {
            let runtime = AppDomainRuntimeComposition.shared.runtime
            let bindingInvoked = ProtectedMutationBindingInvocationProbe()
            let binding = MCPDomainToolBinding(
                definition: MCPDomainToolDefinition(
                    name: "prompt",
                    description: "test",
                    inputSchema: .object([:])
                )
            ) { _ in
                bindingInvoked.recordInvocation()
                return .object(["ok": .bool(true)])
            }
            let protectedBinding = runtime.protectedMutationProvider.protectedBinding(binding)
            let principal = DomainClientPrincipal(
                principalID: UUID(),
                stableKey: "test:early-export",
                displayName: "Early export test",
                kind: .appProxy,
                assurance: .verifiedProcess,
                processID: Int32(getpid()),
                runID: nil,
                provider: nil,
                verifiedIdentityFingerprint: "test:early-export"
            )

            for failure in ["authorization", "cancellation"] {
                let operationID = "early-\(failure)-\(UUID().uuidString)"
                let settlementProbe = ProtectedMutationSettlementProbe()
                let context = DomainToolInvocationSecurityContext(
                    principal: principal,
                    connectionID: UUID(),
                    connectionGeneration: 1,
                    invocationID: UUID(),
                    runtimeID: failure == "authorization" ? UUID() : runtime.identity.runtimeID,
                    runtimeGeneration: runtime.identity.lifecycleGeneration,
                    ephemeralGrantedToolNames: ["prompt"]
                )
                let task = Task {
                    try await MCPDomainProtectedMutationSettlementContext.$observer.withValue(
                        { settlementProbe.record($0) }
                    ) {
                        try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                            try await protectedBinding([
                                "op": .string("export"),
                                "operation_id": .string(operationID)
                            ])
                        }
                    }
                }
                if failure == "cancellation" {
                    task.cancel()
                }
                do {
                    _ = try await task.value
                    XCTFail("Expected early \(failure) failure")
                } catch is DomainMutationPolicyError where failure == "authorization" {
                    // Expected.
                } catch is CancellationError where failure == "cancellation" {
                    // Expected.
                }

                let settlement = try XCTUnwrap(settlementProbe.snapshot().last)
                XCTAssertEqual(settlement.operationID, operationID)
                XCTAssertEqual(settlement.state, .notApplied)
                let journal = try await runtime.mutationJournal.snapshot()
                XCTAssertFalse(journal.recordSnapshots.contains { $0.operationID == operationID })
            }
            XCTAssertFalse(bindingInvoked.wasInvoked)
        }

        func testPostCommitCancellationReturnsIndeterminateProtectedMutationMetadata() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let operationID = "post-commit-cancellation-\(UUID().uuidString)"
                let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                do {
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .afterDurableWrite else { return }
                        withUnsafeCurrentTask { task in
                            task?.cancel()
                        }
                    }
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: .verified(
                            processID: Int(getpid()),
                            fingerprint: "test:verified:post-commit-cancellation"
                        )
                    )
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let response = try await endpoint.callTool(
                        name: "workspace_context",
                        arguments: [
                            "op": "export",
                            "path": exportURL.path,
                            "operation_id": operationID,
                            "_rawJSON": true
                        ]
                    )
                    let payload = try Self.toolResultObject(response)
                    XCTAssertEqual(
                        payload["code"] as? String,
                        "protected_mutation_indeterminate_after_commit"
                    )
                    XCTAssertEqual(payload["settlement"] as? String, "error")
                    XCTAssertEqual(payload["mutation_state"] as? String, "indeterminate_after_commit")
                    XCTAssertEqual(payload["retryable"] as? Bool, false)
                    XCTAssertEqual(payload["operation_id"] as? String, operationID)
                    XCTAssertEqual(payload["tool"] as? String, "workspace_context")
                    XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(
                        record.status.rawValue,
                        DomainMutationJournalStatus.indeterminateAfterCommit.rawValue
                    )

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

        func testPreWriteCancellationNeverWritesAndLeavesConnectionUsable() async throws {
            for toolName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("prewrite-\(toolName).txt")
                    let afterWrite = ExportPhaseSignal()
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                            if phase == .beforeDurableWrite {
                                withUnsafeCurrentTask { $0?.cancel() }
                            } else if phase == .afterDurableWrite {
                                await afterWrite.mark()
                            }
                        }
                        let response = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": "prewrite-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let payload = try Self.toolResultObject(response)
                        XCTAssertEqual(payload["is_error"] as? Bool, true)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
                        let didWrite = await afterWrite.isMarked()
                        XCTAssertFalse(didWrite)
                        let probe = try await endpoint.callTool(name: MCPWindowToolName.prompt, arguments: ["op": "get"])
                        XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testLargeExportsPublishDeterministicPhaseOrderAndLeaveConnectionUsable() async throws {
            for toolName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let marker = "RPCE_LARGE_EXPORT_\(toolName)"
                    let content = marker + "\n" + String(repeating: "0123456789abcdef\n", count: 32000)
                    let phases = ExportHandlerPhaseRecorder()
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("large-\(toolName).txt")
                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let set = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "set", "text": content]
                        )
                        XCTAssertFalse(set.rawJSON.contains("\"isError\":true"), set.rawJSON)
                        MCPToolExecutionHandlerPhaseContext.setTestSink { phases.append($0) }
                        let response = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": exportURL.path,
                                "operation_id": "large-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let payload = try Self.toolResultObject(response)
                        XCTAssertNotEqual(payload["is_error"] as? Bool, true)
                        let exported = try String(contentsOf: exportURL, encoding: .utf8)
                        XCTAssertTrue(exported.contains(marker))
                        XCTAssertGreaterThanOrEqual(exported.lengthOfBytes(using: .utf8), 500_000)
                        XCTAssertEqual(phases.trace(), Self.expectedExportPhaseTrace)
                        let probe = try await endpoint.callTool(name: MCPWindowToolName.prompt, arguments: ["op": "get"])
                        XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                        MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        func testPipelinedSameToolDeadlinesFollowExactRequestIdentityWhenAdmissionReverses() async throws {
            let testCases = [
                (requestedName: MCPWindowToolName.prompt, canonicalName: MCPWindowToolName.prompt),
                (requestedName: "discover_prompt", canonicalName: MCPWindowToolName.prompt),
                (requestedName: MCPWindowToolName.workspaceContext, canonicalName: MCPWindowToolName.workspaceContext),
                (requestedName: "discover_workspace_context", canonicalName: MCPWindowToolName.workspaceContext)
            ]
            try await MCPSharedServerTestLease.shared.withLease { lease in
                for testCase in testCases {
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let firstAdmissionGate = MCPExecutionIgnoringCancellationGate()
                    let secondFormattingGate = MCPExecutionIgnoringCancellationGate()
                    let firstFormattingGate = MCPExecutionIgnoringCancellationGate()
                    let formattingProbe = MCPPromptExportPhaseProbe()
                    var firstTask: Task<PersistentMCPTestRPCResponse, Error>?
                    var secondTask: Task<PersistentMCPTestRPCResponse, Error>?

                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let firstRequestID = endpoint.client.nextRequestIDForTesting()
                        let secondRequestID = firstRequestID + 1
                        let wallNowMilliseconds = Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting { connectionID, requestID in
                            guard connectionID == endpoint.connectionID,
                                  requestID == .number(Int64(firstRequestID))
                            else { return }
                            await firstAdmissionGate.enterAndWait()
                        }
                        await manager.debugSetResolvedToolOperationOverride(toolName: testCase.canonicalName) {
                            .object(["ok": .bool(true)])
                        }
                        await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, toolName in
                            guard connectionID == endpoint.connectionID,
                                  toolName == testCase.canonicalName
                            else { return }
                            switch await formattingProbe.recordEntryAndReturnCount() {
                            case 1:
                                await secondFormattingGate.enterAndWait()
                            case 2:
                                await firstFormattingGate.enterAndWait()
                            default:
                                XCTFail("Unexpected additional formatting entry")
                            }
                        }
                        let activeFirstTask = Task {
                            try await endpoint.callTool(
                                name: testCase.requestedName,
                                arguments: [
                                    "op": "export",
                                    "_rawJSON": true,
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                        "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                        "expires_at_unix_milliseconds": wallNowMilliseconds + 300_000
                                    ]
                                ]
                            )
                        }
                        firstTask = activeFirstTask
                        try await firstAdmissionGate.waitUntilEntered(count: 1)

                        let activeSecondTask = Task {
                            try await endpoint.callTool(
                                name: testCase.requestedName,
                                arguments: [
                                    "op": "export",
                                    "_rawJSON": true,
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                        "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                        "expires_at_unix_milliseconds": wallNowMilliseconds + 290_000
                                    ]
                                ]
                            )
                        }
                        secondTask = activeSecondTask
                        try await secondFormattingGate.waitUntilEntered(count: 1)

                        XCTAssertNil(
                            MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                connectionID: endpoint.connectionID.uuidString,
                                connectionGeneration: 1,
                                requestID: .number(Int64(firstRequestID))
                            )
                        )
                        let secondDeadline = try XCTUnwrap(
                            MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                connectionID: endpoint.connectionID.uuidString,
                                connectionGeneration: 1,
                                requestID: .number(Int64(secondRequestID))
                            )
                        )
                        await secondFormattingGate.release()
                        let secondResponse = try await activeSecondTask.value
                        // Join the non-suspending transport send turn before inspecting its
                        // deadline; client receipt alone does not establish that ordering.
                        _ = await endpoint.connectionManager.responseDeliverySnapshot()
                        XCTAssertEqual(secondResponse.id, secondRequestID, testCase.requestedName)
                        let secondResponseObject = try Self.responseObject(from: secondResponse)
                        let secondResponseResult = try XCTUnwrap(secondResponseObject["result"] as? [String: Any])
                        XCTAssertNotEqual(secondResponseResult["isError"] as? Bool, true, secondResponse.rawJSON)
                        secondTask = nil
                        XCTAssertNil(
                            MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                connectionID: endpoint.connectionID.uuidString,
                                connectionGeneration: 1,
                                requestID: .number(Int64(secondRequestID))
                            ),
                            testCase.requestedName
                        )

                        await firstAdmissionGate.release()
                        try await firstFormattingGate.waitUntilEntered(count: 1)
                        let firstDeadline = try XCTUnwrap(
                            MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                connectionID: endpoint.connectionID.uuidString,
                                connectionGeneration: 1,
                                requestID: .number(Int64(firstRequestID))
                            )
                        )
                        XCTAssertGreaterThan(firstDeadline.instant, secondDeadline.instant)
                        XCTAssertNil(
                            MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                connectionID: endpoint.connectionID.uuidString,
                                connectionGeneration: 1,
                                requestID: .number(Int64(secondRequestID))
                            )
                        )

                        await firstFormattingGate.release()
                        let firstResponse = try await activeFirstTask.value
                        _ = await endpoint.connectionManager.responseDeliverySnapshot()
                        XCTAssertEqual(firstResponse.id, firstRequestID, testCase.requestedName)
                        let firstResponseObject = try Self.responseObject(from: firstResponse)
                        let firstResponseResult = try XCTUnwrap(firstResponseObject["result"] as? [String: Any])
                        XCTAssertNotEqual(firstResponseResult["isError"] as? Bool, true, firstResponse.rawJSON)
                        firstTask = nil
                        XCTAssertNil(
                            MCPExportResponseDeliveryDeadlineRegistry.shared.deadlineForTesting(
                                connectionID: endpoint.connectionID.uuidString,
                                connectionGeneration: 1,
                                requestID: .number(Int64(firstRequestID))
                            ),
                            testCase.requestedName
                        )
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await manager.debugSetResolvedToolOperationOverride(
                            toolName: testCase.canonicalName,
                            operation: nil
                        )
                        let followupRequestID = endpoint.client.nextRequestIDForTesting()
                        let followupResponse = try await endpoint.callTool(
                            name: testCase.requestedName,
                            arguments: testCase.canonicalName == MCPWindowToolName.prompt
                                ? ["op": "get"]
                                : ["op": "snapshot", "include": ["prompt"]]
                        )
                        XCTAssertEqual(followupResponse.id, followupRequestID, testCase.requestedName)
                        let followupResponseObject = try Self.responseObject(from: followupResponse)
                        let followupResponseResult = try XCTUnwrap(followupResponseObject["result"] as? [String: Any])
                        XCTAssertNotEqual(followupResponseResult["isError"] as? Bool, true, followupResponse.rawJSON)
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        await firstAdmissionGate.release()
                        await secondFormattingGate.release()
                        await firstFormattingGate.release()
                        firstTask?.cancel()
                        secondTask?.cancel()
                        if let firstTask { _ = try? await firstTask.value }
                        if let secondTask { _ = try? await secondTask.value }
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await manager.debugSetResolvedToolOperationOverride(
                            toolName: testCase.canonicalName,
                            operation: nil
                        )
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
#endif
