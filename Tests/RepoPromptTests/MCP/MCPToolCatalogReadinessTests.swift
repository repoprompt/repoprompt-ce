import Darwin
import Foundation
import MCP
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared
import XCTest

@MainActor
final class MCPToolCatalogReadinessTests: XCTestCase {
    func testReadinessCoalescesLightweightScopeQueriesForOneTenAndOneHundredWaiters() async throws {
        #if DEBUG
            for waiterCount in [1, 10, 100] {
                let queryProbe = MCPReadinessScopePresenceProbe()
                let joinedCounter = MCPReadinessTestCounter()
                let readiness = MCPToolCatalogReadiness(
                    scopePresenceOperation: { requiredNames, scope in
                        await queryProbe.query(requiredNames: requiredNames, scope: scope)
                    },
                    windowStateOperation: { _ in
                        MCPToolCatalogReadiness.WindowRegistrationState(
                            toolsEnabled: true,
                            toolsRequested: true
                        )
                    },
                    checkJoinedOperation: { _ in
                        await joinedCounter.increment()
                    }
                )
                let waiters = (0 ..< waiterCount).map { _ in
                    Task { await readiness.awaitReady(windowID: 901, timeout: 5) }
                }

                do {
                    guard await queryProbe.waitUntilQueryEntered(1, timeout: .seconds(2)) else {
                        throw MCPReadinessTestTimeout(label: "first readiness scope query")
                    }
                    guard await joinedCounter.waitUntilAtLeast(waiterCount, timeout: .seconds(2)) else {
                        throw MCPReadinessTestTimeout(
                            label: "\(waiterCount) readiness callers joining the shared check"
                        )
                    }

                    let queryCountWhileBlocked = await queryProbe.queryCountValue()
                    XCTAssertEqual(
                        queryCountWhileBlocked,
                        1,
                        "\(waiterCount) concurrent waiters must share the initial application-scope query."
                    )

                    await queryProbe.releaseFirstQuery()
                    for waiter in waiters {
                        let ready = try await valueWithin(
                            waiter,
                            timeout: .seconds(2),
                            label: "coalesced readiness waiter"
                        )
                        XCTAssertTrue(ready)
                    }
                    let finalQueryCount = await queryProbe.queryCountValue()
                    XCTAssertEqual(
                        finalQueryCount,
                        2,
                        "Readiness should perform one application and one window scope-presence query regardless of waiter count."
                    )
                } catch {
                    waiters.forEach { $0.cancel() }
                    await queryProbe.releaseFirstQuery()
                    for waiter in waiters {
                        _ = try? await valueWithin(
                            waiter,
                            timeout: .seconds(2),
                            label: "coalescing cleanup"
                        )
                    }
                    let observedJoins = await joinedCounter.countValue()
                    let observedQueries = await queryProbe.queryCountValue()
                    XCTFail(
                        "Readiness coalescing setup failed for \(waiterCount) waiters: \(error); "
                            + "joined=\(observedJoins), queries=\(observedQueries)"
                    )
                }
            }
        #else
            throw XCTSkip("Readiness operation-count probes require DEBUG test seams.")
        #endif
    }

    func testReadinessCallerDeadlineDoesNotCancelSharedCheck() async throws {
        #if DEBUG
            let queryProbe = MCPReadinessScopePresenceProbe()
            let joinedCounter = MCPReadinessTestCounter()
            let readiness = MCPToolCatalogReadiness(
                scopePresenceOperation: { requiredNames, scope in
                    await queryProbe.query(requiredNames: requiredNames, scope: scope)
                },
                windowStateOperation: { _ in
                    MCPToolCatalogReadiness.WindowRegistrationState(
                        toolsEnabled: true,
                        toolsRequested: true
                    )
                },
                checkJoinedOperation: { _ in
                    await joinedCounter.increment()
                }
            )
            let longWaiters = (0 ..< 2).map { _ in
                Task { await readiness.awaitReady(windowID: 902, timeout: 5) }
            }
            let shortWaiter = Task {
                await readiness.awaitReady(windowID: 902, timeout: 0.05)
            }
            let survivingWaiter = longWaiters[1]
            let cancelledWaiter = longWaiters[0]
            var lateWaiter: Task<Bool, Never>?

            do {
                guard await queryProbe.waitUntilQueryEntered(1, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "blocked readiness scope query")
                }
                guard await joinedCounter.waitUntilAtLeast(3, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "initial readiness callers joining the shared check")
                }

                let shortResult = try await valueWithin(
                    shortWaiter,
                    timeout: .seconds(2),
                    label: "short readiness caller deadline",
                    cleanup: {
                        await queryProbe.releaseFirstQuery()
                    }
                )
                XCTAssertFalse(
                    shortResult,
                    "The caller-local deadline must expire while the shared query remains held."
                )
                let queryCountAfterShortDeadline = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    queryCountAfterShortDeadline,
                    1,
                    "A timed-out caller must not start a replacement query or cancel shared work."
                )

                cancelledWaiter.cancel()
                let cancelledResult = try await valueWithin(
                    cancelledWaiter,
                    timeout: .seconds(2),
                    label: "explicit readiness caller cancellation",
                    cleanup: {
                        await queryProbe.releaseFirstQuery()
                    }
                )
                XCTAssertFalse(
                    cancelledResult,
                    "Cancelling one caller must resolve only that caller while the shared query remains held."
                )
                let queryCountAfterCancellation = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    queryCountAfterCancellation,
                    1,
                    "A cancelled caller must not cancel or replace the shared readiness query."
                )

                let lateWaiterTask = Task {
                    await readiness.awaitReady(windowID: 902, timeout: 5)
                }
                lateWaiter = lateWaiterTask
                guard await joinedCounter.waitUntilAtLeast(4, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "late readiness caller joining after the short deadline")
                }
                let queryCountAfterLateJoin = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    queryCountAfterLateJoin,
                    1,
                    "The shared check must remain registered for callers arriving after another caller times out."
                )

                await queryProbe.releaseFirstQuery()
                let survivingReady = try await valueWithin(
                    survivingWaiter,
                    timeout: .seconds(2),
                    label: "surviving readiness waiter"
                )
                XCTAssertTrue(survivingReady)
                let lateReady = try await valueWithin(
                    lateWaiterTask,
                    timeout: .seconds(2),
                    label: "late readiness waiter"
                )
                XCTAssertTrue(lateReady)
                let finalQueryCount = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    finalQueryCount,
                    2,
                    "The surviving shared check should issue exactly one application and one window query."
                )
            } catch {
                longWaiters.forEach { $0.cancel() }
                shortWaiter.cancel()
                lateWaiter?.cancel()
                await queryProbe.releaseFirstQuery()
                for waiter in longWaiters {
                    _ = try? await valueWithin(
                        waiter,
                        timeout: .seconds(2),
                        label: "caller-deadline cleanup"
                    )
                }
                _ = try? await valueWithin(
                    shortWaiter,
                    timeout: .seconds(2),
                    label: "short caller cleanup"
                )
                if let lateWaiter {
                    _ = try? await valueWithin(
                        lateWaiter,
                        timeout: .seconds(2),
                        label: "late caller cleanup"
                    )
                }
                let observedJoins = await joinedCounter.countValue()
                let observedQueries = await queryProbe.queryCountValue()
                XCTFail(
                    "Readiness caller-deadline setup failed: \(error); "
                        + "joined=\(observedJoins), queries=\(observedQueries)"
                )
            }
        #else
            throw XCTSkip("Readiness operation-count probes require DEBUG test seams.")
        #endif
    }

    func testReadinessRetiresHungGenerationBeforeAllowingLateGeneration() async throws {
        #if DEBUG
            let ownerRetirementProbe = MCPReadinessRetirementSleepProbe()
            let joinedCounter = MCPReadinessTestCounter()
            let retiredCounter = MCPReadinessTestCounter()
            let settledCounter = MCPReadinessTestCounter()
            let queryProbe = MCPReadinessScopePresenceProbe(holdSecondQuery: true)
            // The first query intentionally ignores cancellation so late physical settlement
            // remains observable; cleanup opens its gate before draining waiter tasks.
            let releaseAllFixtures: @Sendable () async -> Void = {
                await queryProbe.releaseFirstQuery()
                await queryProbe.releaseSecondQuery()
                await ownerRetirementProbe.releaseFirst()
                await ownerRetirementProbe.releaseLater()
            }
            let readiness = MCPToolCatalogReadiness(
                scopePresenceOperation: { requiredNames, scope in
                    await queryProbe.query(requiredNames: requiredNames, scope: scope)
                },
                windowStateOperation: { _ in
                    MCPToolCatalogReadiness.WindowRegistrationState(
                        toolsEnabled: true,
                        toolsRequested: true
                    )
                },
                checkJoinedOperation: { _ in
                    await joinedCounter.increment()
                },
                sharedCheckRetirementSleep: { _ in
                    await ownerRetirementProbe.wait()
                },
                checkRetiredOperation: { _ in
                    await retiredCounter.increment()
                },
                checkSettledOperation: { _ in
                    await settledCounter.increment()
                }
            )

            let firstWaiter = Task {
                await readiness.awaitReady(windowID: 903, timeout: 0.05)
            }
            let survivingFirstWaiter = Task {
                await readiness.awaitReady(windowID: 903, timeout: 5)
            }
            var lateWaiter: Task<Bool, Never>?
            var thirdWaiter: Task<Bool, Never>?

            do {
                guard await queryProbe.waitUntilQueryEntered(1, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "first held readiness query")
                }
                guard await ownerRetirementProbe.waitUntilFirstEntered(timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "first shared-check retirement owner")
                }
                guard await joinedCounter.waitUntilAtLeast(2, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "generation-one readiness callers joining the shared check")
                }

                let firstResult = try await valueWithin(
                    firstWaiter,
                    timeout: .seconds(2),
                    label: "first caller deadline",
                    cleanup: releaseAllFixtures
                )
                XCTAssertFalse(
                    firstResult,
                    "A caller timeout must return while the held shared attempt remains alive."
                )
                let queryCountAfterCallerTimeout = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    queryCountAfterCallerTimeout,
                    1,
                    "A caller timeout must not start a replacement query."
                )

                await ownerRetirementProbe.releaseFirst()
                guard await retiredCounter.waitUntilAtLeast(1, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "owner retirement of the first generation")
                }
                let survivingFirstResult = try await valueWithin(
                    survivingFirstWaiter,
                    timeout: .seconds(2),
                    label: "surviving generation-one waiter retirement",
                    cleanup: releaseAllFixtures
                )
                XCTAssertFalse(
                    survivingFirstResult,
                    "Owner retirement must release a generation-one waiter that has not reached its own deadline."
                )

                let lateWaiterTask = Task {
                    await readiness.awaitReady(windowID: 903, timeout: 5)
                }
                lateWaiter = lateWaiterTask
                guard await queryProbe.waitUntilQueryEntered(2, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "second-generation readiness query")
                }
                guard await joinedCounter.waitUntilAtLeast(3, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "late readiness caller joining the second generation")
                }

                await queryProbe.releaseFirstQuery()
                guard await settledCounter.waitUntilAtLeast(1, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "late settlement of the retired first generation")
                }
                let queryCountAfterStaleSettlement = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    queryCountAfterStaleSettlement,
                    3,
                    "The retired generation may finish late, but it must not start or remove another generation."
                )

                let thirdWaiterTask = Task {
                    await readiness.awaitReady(windowID: 903, timeout: 5)
                }
                thirdWaiter = thirdWaiterTask
                guard await joinedCounter.waitUntilAtLeast(4, timeout: .seconds(2)) else {
                    throw MCPReadinessTestTimeout(label: "third readiness caller joining the second generation")
                }
                let queryCountAfterThirdJoin = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    queryCountAfterThirdJoin,
                    3,
                    "A caller arriving while generation 2 is held must join it after generation 1 settles late."
                )

                await queryProbe.releaseSecondQuery()
                let lateResult = try await valueWithin(
                    lateWaiterTask,
                    timeout: .seconds(2),
                    label: "second-generation late waiter"
                )
                let thirdResult = try await valueWithin(
                    thirdWaiterTask,
                    timeout: .seconds(2),
                    label: "second-generation third waiter"
                )
                await ownerRetirementProbe.releaseLater()

                XCTAssertTrue(lateResult)
                XCTAssertTrue(thirdResult)
                let finalQueryCount = await queryProbe.queryCountValue()
                XCTAssertEqual(
                    finalQueryCount,
                    4,
                    "Generation 2 should perform exactly one global and one window scope query."
                )
            } catch {
                firstWaiter.cancel()
                survivingFirstWaiter.cancel()
                lateWaiter?.cancel()
                thirdWaiter?.cancel()
                await queryProbe.releaseFirstQuery()
                await queryProbe.releaseSecondQuery()
                await ownerRetirementProbe.releaseFirst()
                await ownerRetirementProbe.releaseLater()
                _ = try? await valueWithin(
                    firstWaiter,
                    timeout: .seconds(2),
                    label: "retirement cleanup first waiter"
                )
                _ = try? await valueWithin(
                    survivingFirstWaiter,
                    timeout: .seconds(2),
                    label: "retirement cleanup surviving first waiter"
                )
                if let lateWaiter {
                    _ = try? await valueWithin(
                        lateWaiter,
                        timeout: .seconds(2),
                        label: "retirement cleanup late waiter"
                    )
                }
                if let thirdWaiter {
                    _ = try? await valueWithin(
                        thirdWaiter,
                        timeout: .seconds(2),
                        label: "retirement cleanup third waiter"
                    )
                }
                let observedJoins = await joinedCounter.countValue()
                let observedRetirements = await retiredCounter.countValue()
                let observedSettlements = await settledCounter.countValue()
                let observedQueries = await queryProbe.queryCountValue()
                XCTFail(
                    "Readiness retirement setup failed: \(error); "
                        + "joined=\(observedJoins), "
                        + "retired=\(observedRetirements), "
                        + "settled=\(observedSettlements), "
                        + "queries=\(observedQueries)"
                )
            }
        #else
            throw XCTSkip("Readiness retirement probes require DEBUG test seams.")
        #endif
    }
}

#if DEBUG
    @MainActor
    final class MCPStartupCatalogTests: XCTestCase {
        private static func stallMainActorUntilFirstListCompletes(_ finished: DispatchSemaphore) -> Bool {
            finished.wait(timeout: .now() + 4) == .success
        }

        func testTicketedRestoredAntigravityFirstListCompletesWhileMainActorIsBlocked() async throws {
            try await withRestoredAgent(outbound: true) { client, bindings, session, _ in
                let sample = try XCTUnwrap(bindings.startupCatalogs.withLock { $0.values.first })
                let route = sample.route
                XCTAssertEqual(route.observerEndpoint.sessionID, session.activeAgentSessionID)
                let finished = DispatchSemaphore(value: 0)
                // Start the only list inside this synchronous MainActor slice. Capture the
                // server's evidence before allowing UI publication or any subsequent work.
                let request = Task.detached {
                    defer { finished.signal() }
                    let response = try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    let manager = ServerNetworkManager.shared
                    let receipt = await manager.runCatalogListSuccessByConnectionID[route.connectionID]
                    let projection = await manager.debugRunCatalogProjection(for: route.runID)
                    return (response, receipt, projection)
                }
                guard Self.stallMainActorUntilFirstListCompletes(finished) else {
                    request.cancel()
                    throw MCPReadinessTestTimeout(label: "first tools/list and receipt while MainActor was blocked")
                }
                let (response, receipt, observed) = try await request.value
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                let names = Set(tools.compactMap { $0["name"] as? String })
                XCTAssertTrue(names.isSuperset(of: [
                    MCPWindowToolName.readFile, MCPWindowToolName.sessionAdmin,
                    MCPWindowToolName.agentSessionLink
                ]))
                XCTAssertFalse(names.contains(MCPWindowToolName.search), "Run restrictions must still shape the first response")
                XCTAssertFalse(names.contains("workspace_context"), "The independent host is not a presentation window")
                XCTAssertNil(bindings.startupCatalogs.withLock { $0[route.connectionID] })
                let verified = await ServerNetworkManager.shared.debugIsVerifiedAntigravityListConnection(route.connectionID)
                XCTAssertTrue(verified)
                XCTAssertEqual(receipt, MCPRunCatalogListReceipt(socket: sample.socket, runID: route.runID))
                let projection = try XCTUnwrap(observed)
                XCTAssertEqual(projection.routeToken, route)
                XCTAssertTrue(projection.isReady, "This observer has a live outbound grant")
                XCTAssertEqual(try Set(XCTUnwrap(projection.returnedCatalog).keys), names)
            }
        }

        func testFirstListResamplesWhenLinkIsRevokedAfterExpectedSurface() async throws {
            try await withRestoredAgent(outbound: true) { client, bindings, _, reference in
                let grant = try XCTUnwrap(reference)
                let sample = try XCTUnwrap(bindings.startupCatalogs.withLock { $0.values.first })
                let route = sample.route
                let manager = ServerNetworkManager.shared
                let sessionID = route.observerEndpoint.sessionID
                await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                let before = await manager.debugRunCatalogProjection(for: route.runID)
                XCTAssertEqual(before?.hasActiveOutboundLink, true)
                let gate = MCPReadinessTestGate()
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting { await gate.arriveAndWait() }
                let request = Task { try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5) }
                let entered = await gate.waitUntilEntered(timeout: .seconds(3))
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                XCTAssertTrue(entered)
                let bridge = AgentSessionLinkRuntimeBridge.shared
                await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation)
                await bridge.test_settleProjections()
                await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                let revoked = await manager.debugRunCatalogProjection(for: route.runID)
                let early = await manager.runCatalogListSuccessByConnectionID[route.connectionID]
                await gate.release()
                let response = try await request.value
                XCTAssertNil(early)
                XCTAssertEqual(revoked?.routeToken, route)
                XCTAssertEqual(revoked?.hasAnyActiveLink, false)
                XCTAssertNotEqual(before?.expectedSurface, revoked?.expectedSurface)
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                let decoded = try JSONDecoder().decode([MCP.Tool].self, from: JSONSerialization.data(withJSONObject: tools))
                XCTAssertEqual(try AgentSessionLinkCatalogSurface.fingerprint(decoded), revoked?.expectedSurface)
                let success = await manager.runCatalogListSuccessByConnectionID[route.connectionID]
                XCTAssertEqual(success, .init(socket: sample.socket, runID: route.runID))
            }
        }

        func testActivatedOverseerFirstListResamplesBeforeUnlinkPublication() async throws {
            try await assertFirstListResamplesOnUnlink(atResponseCommit: false)
        }

        func testActivatedOverseerFirstListRechecksUnlinkAtResponseCommit() async throws {
            try await assertFirstListResamplesOnUnlink(atResponseCommit: true)
        }

        private func assertFirstListResamplesOnUnlink(atResponseCommit: Bool) async throws {
            try await withRestoredAgent(outbound: true, activateOverseer: true) { client, bindings, _, reference in
                let grant = try XCTUnwrap(reference)
                let sample = try XCTUnwrap(bindings.startupCatalogs.withLock { $0.values.first })
                XCTAssertNotNil(sample.roles.bootstrapState?.activation)
                let route = sample.route
                let manager = ServerNetworkManager.shared
                let gate = MCPReadinessTestGate()
                let observedOutbound = OSAllocatedUnfairLock(initialState: [Bool]())
                await manager.debugSetReturnedCatalogToolsForTesting { tools, outbound in
                    observedOutbound.withLock { $0.append(outbound) }
                    return tools
                }
                if atResponseCommit {
                    await manager.debugSetBeforeCatalogResponseCommitForTesting { await gate.arriveAndWait() }
                } else {
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting { await gate.arriveAndWait() }
                }
                let request = Task.detached { try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5) }
                let entered = await gate.waitUntilEntered(timeout: .seconds(3))
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                guard entered else {
                    await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    await gate.release()
                    request.cancel()
                    return XCTFail("Expected tools/list to reach the requested first-list checkpoint")
                }

                // Revoke at the authority while the MainActor change feed and bridge
                // reconciliation cannot publish a new watermark until the wire reply.
                let bridge = AgentSessionLinkRuntimeBridge.shared
                let bookkeeping = bridge.bookkeepingByReference
                let finished = DispatchSemaphore(value: 0)
                let unlink = Task.detached {
                    defer { finished.signal() }
                    let watermark = await manager.debugRunCatalogCausalWatermark(for: route.runID)
                    let disposition = await AgentSessionLinkRuntimeBridge.sharedLinkAuthority.revoke(
                        linkID: grant.linkID, generation: grant.generation, reason: .userRequested
                    )
                    let revokedRevision = await AgentSessionLinkRuntimeBridge.sharedLinkAuthority.observerLinkSetRevision(
                        route.observerEndpoint.sessionID
                    )
                    let current = await manager.debugRunCatalogCausalWatermark(for: route.runID)
                    XCTAssertNotNil(watermark)
                    XCTAssertEqual(current, watermark)
                    await gate.release()
                    _ = await request.result
                    return (disposition, revokedRevision)
                }
                XCTAssertTrue(Self.stallMainActorUntilFirstListCompletes(finished))
                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                let (disposition, revokedRevision) = await unlink.value
                guard case let .revoked(notice) = disposition else { return XCTFail("Expected a live outbound link") }
                await bridge.reconcile(after: [notice], capturedBookkeeping: bookkeeping)
                let response = try await request.value
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                let names = Set(tools.compactMap { $0["name"] as? String })
                XCTAssertTrue(names.contains(MCPWindowToolName.agentSessionLink))
                XCTAssertEqual(observedOutbound.withLock { $0 }, [true, false])
                let observedProjection = await manager.debugRunCatalogProjection(for: route.runID)
                let projection = try XCTUnwrap(observedProjection)
                XCTAssertEqual(projection.hasActiveOutboundLink, false)
                XCTAssertEqual(projection.hasAnyActiveLink, false)
                XCTAssertEqual(projection.offerInputs?.outboundRevision, revokedRevision)
                let success = await manager.runCatalogListSuccessByConnectionID[route.connectionID]
                XCTAssertEqual(success, .init(socket: sample.socket, runID: route.runID))
            }
        }

        func testOnlyDisplacedStartupMappingIsWithdrawnEvenAfterRestoration() async throws {
            try await withRestoredAgent(outbound: false) { _, bindings, _, _ in
                let sample = try XCTUnwrap(bindings.startupCatalogs.withLock { $0.values.first })
                let route = sample.route
                let unrelated = UUID()
                bindings.connectionIDByRunID[unrelated] = UUID()
                bindings.connectionIDByRunID.removeValue(forKey: unrelated)
                XCTAssertTrue(bindings.startupCatalogs.withLock { $0[route.connectionID] === sample })
                bindings.connectionIDByRunID[route.runID] = UUID()
                bindings.connectionIDByRunID[route.runID] = route.connectionID
                XCTAssertNil(bindings.startupCatalogs.withLock { $0[route.connectionID] })
            }
        }

        func testManagedStopWithdrawsStartupInputs() async throws {
            try await withRestoredAgent(outbound: false) { _, bindings, session, _ in
                let sample = try XCTUnwrap(bindings.startupCatalogs.withLock { $0.values.first })
                let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
                let stopID = UUID()
                XCTAssertTrue(session.stopState.claimManagedStop(id: stopID, binding: binding))
                defer { _ = session.stopState.releaseManagedStop(id: stopID, binding: binding) }
                XCTAssertNil(bindings.startupCatalogs.withLock { $0[sample.socket.connectionID] }, "A stopping session may not list its wake tool from the earlier sample")
            }
        }

        func testEndingOriginalAttemptWithdrawsStartupInputsBeforeRelist() async throws {
            try await withRestoredAgent(outbound: false) { client, bindings, session, _ in
                let sample = try XCTUnwrap(bindings.startupCatalogs.withLock { $0.values.first })
                XCTAssertTrue(session.endCurrentRunAttempt(source: "catalog withdrawal"))
                XCTAssertNil(bindings.startupCatalogs.withLock { $0[sample.socket.connectionID] })
                session.runState = .idle
                let response = try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                XCTAssertTrue(tools.contains { $0["name"] as? String == MCPWindowToolName.readFile })
            }
        }

        /// The shared fixture lists (and may retry) after its hook returns. Exit through
        /// its socket cleanup path instead; only this private completion is intercepted.
        private enum ProbeExit: Error { case completed }

        private func withRestoredAgent(
            outbound: Bool, activateOverseer: Bool = false,
            probe: @escaping @MainActor @Sendable (PersistentMCPTestSocketClient, MCPRunRouteBindings, AgentTabSession, DomainAgentSessionLinkReference?) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let manager = fixture.networkManager
                let context = fixture.contextA
                let window = context.window
                let runID = UUID()
                let clientName = "antigravity-client"
                let bridge = AgentSessionLinkRuntimeBridge.shared
                var grant: DomainAgentSessionLinkReference?
                var receipt: MCPRunRoutingCleanupReceipt?
                var runningSession: AgentTabSession?
                @MainActor
                func cleanup() async {
                    if let runningSession, runningSession.endCurrentRunAttempt(source: "startup catalog cleanup") {
                        runningSession.runState = .idle
                    }
                    if let receipt { await manager.cleanupRunRoutingState(ownedBy: receipt) }
                    if let grant { await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation) }
                    await manager.debugClearPersistedRoutingState(for: clientName)
                    await fixture.cleanup()
                }
                do {
                    var model = try XCTUnwrap(window.workspaceManager.workspace(withID: context.workspaceID))
                    let index = try XCTUnwrap(model.composeTabs.firstIndex { $0.id == context.tabID })
                    model.composeTabs[index].activeAgentSessionID = UUID()
                    let target = ComposeTabState(id: UUID(), name: "Monitored tab", activeAgentSessionID: UUID())
                    if outbound { model.composeTabs.append(target) }
                    let workspace = try await fixture.commitCanonicalAgentWorkspace(model, in: context)
                    for tab in model.composeTabs where tab.id == context.tabID || tab.id == target.id {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: workspace.id, composeTabID: tab.id,
                            name: tab.name, agentKind: AgentProviderKind.antigravity.rawValue,
                            autoEditEnabled: false, autoWakeOnOversightUpdates: false
                        ), for: workspace)
                    }
                    await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "MCPStartupCatalogTests")
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                    let vm = window.agentModeViewModel
                    let session = await vm.ensureSessionReady(tabID: context.tabID, expectedWorkspaceID: workspace.id)
                    let host = vm.runtimeHost
                    WindowStatesManager.shared.attachAgentSessionLinkBridge()
                    if outbound {
                        _ = await vm.ensureSessionReady(tabID: target.id, expectedWorkspaceID: workspace.id)
                        let observer = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: context.tabID)
                        if activateOverseer {
                            let state = try XCTUnwrap(vm.linkExecutionRuntime.agentSessionLinkBootstrapState(for: observer))
                            XCTAssertTrue(vm.agentSessionLinkActivateOverseer(for: observer, expected: state))
                        }
                        let monitored = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: target.id)
                        let outcome = await bridge.addMonitorLink(observerEndpoint: observer, targetEndpoint: monitored)
                        guard case .added = outcome else { throw MCPError.internalError("Startup grant failed: \(outcome)") }
                        grant = await AgentSessionLinkRuntimeBridge.sharedLinkAuthority.activeLinkReference(observer: observer, target: monitored)
                        _ = try XCTUnwrap(grant)
                        await bridge.test_settleProjections()
                    }
                    session.installRunID(runID)
                    _ = session.beginRunAttempt(source: "first catalog")
                    session.runState = .running
                    runningSession = session
                    receipt = await manager.installClientConnectionPolicy(
                        for: clientName, windowID: host.routeID, restrictedTools: [MCPWindowToolName.search],
                        tabID: context.tabID, runID: runID, purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true, requiresExpectedAgentPID: true,
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource
                    )
                    let ticket = try XCTUnwrap(receipt?.runBindingTicket)
                    await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: runID, registration: receipt)
                    let initialGrant = grant
                    let bindings = host.route.runRouteBindings
                    _ = try await PersistentMCPTestEndpoint.make(
                        label: "startup", networkManager: manager, clientName: clientName,
                        useProductionAgentAdmission: true, runBindingTicket: ticket,
                        beforeInitialToolList: { client in
                            try await probe(client, bindings, session, initialGrant)
                            throw ProbeExit.completed
                        }
                    )
                    XCTFail("Socket fixture skipped the first-list probe")
                } catch ProbeExit.completed {
                    // The probe completed and the fixture closed the socket.
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    }
#endif

private struct MCPReadinessTestTimeout: Error, CustomStringConvertible {
    let label: String

    var description: String {
        "Timed out waiting for \(label)"
    }
}

private func valueWithin(
    _ task: Task<Bool, Never>,
    timeout: Duration,
    label: String,
    cleanup: @escaping @Sendable () async -> Void = {}
) async throws -> Bool {
    let resultBox = MCPReadinessTestResultBox()
    let observerTask = Task {
        let value = await task.value
        await resultBox.resolve(value)
    }
    let timeoutTask = Task {
        do {
            // This is only a finite watchdog; explicit gates establish all test ordering.
            try await ContinuousClock().sleep(for: timeout)
        } catch {
            return
        }
        await resultBox.timeout()
    }
    let result = await resultBox.wait()
    timeoutTask.cancel()
    _ = await timeoutTask.value

    // Timeout teardown owns the input: cancel it, then drain it and its observer.
    // The cleanup hook releases any cancellation-ignoring fixture gates before the input is drained.
    if result == nil {
        task.cancel()
        await cleanup()
    }
    _ = await task.value
    _ = await observerTask.value

    guard let result else {
        throw MCPReadinessTestTimeout(label: label)
    }
    return result
}

private actor MCPReadinessTestResultBox {
    private var resolved = false
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool?, Never>?

    func wait() async -> Bool? {
        if resolved {
            return result
        }
        return await withCheckedContinuation { continuation in
            if resolved {
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
            }
        }
    }

    func resolve(_ result: Bool) {
        guard !resolved else { return }
        resolved = true
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }

    func timeout() {
        guard !resolved else { return }
        resolved = true
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private func makeReadinessWatchdog(
    timeout: Duration,
    onTimeout: @escaping @Sendable () async -> Void
) -> Task<Void, Never> {
    Task {
        do {
            try await ContinuousClock().sleep(for: timeout)
        } catch {
            return
        }
        await onTimeout()
    }
}

private func cancelAndDrainReadinessWatchdogs(_ watchdogs: [Task<Void, Never>]) async {
    watchdogs.forEach { $0.cancel() }
    for watchdog in watchdogs {
        _ = await watchdog.value
    }
}

private actor MCPReadinessTestGate {
    private struct EntryWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let watchdog: Task<Void, Never>
    }

    private var hasEntered = false
    private var isOpen = false
    private var entryWaiters: [UUID: EntryWaiter] = [:]
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        hasEntered = true
        let enteredWaiters = Array(entryWaiters.values)
        entryWaiters.removeAll()
        await cancelAndDrainReadinessWatchdogs(enteredWaiters.map(\.watchdog))
        enteredWaiters.forEach { $0.continuation.resume(returning: true) }

        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                openWaiters.append(continuation)
            }
        }
    }

    func waitUntilEntered(timeout: Duration) async -> Bool {
        if hasEntered {
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if hasEntered || Task.isCancelled {
                    continuation.resume(returning: hasEntered)
                    return
                }
                let watchdog = makeReadinessWatchdog(timeout: timeout) { [weak self] in
                    await self?.expireEntryWaiter(waiterID)
                }
                entryWaiters[waiterID] = EntryWaiter(
                    continuation: continuation,
                    watchdog: watchdog
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelEntryWaiter(waiterID)
            }
        }
    }

    func release() {
        guard !isOpen else { return }
        isOpen = true
        let openWaiters = openWaiters
        self.openWaiters.removeAll()
        openWaiters.forEach { $0.resume() }
    }

    private func expireEntryWaiter(_ waiterID: UUID) {
        guard let waiter = entryWaiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: false)
    }

    private func cancelEntryWaiter(_ waiterID: UUID) async {
        guard let waiter = entryWaiters.removeValue(forKey: waiterID) else { return }
        waiter.watchdog.cancel()
        _ = await waiter.watchdog.value
        waiter.continuation.resume(returning: false)
    }
}

private actor MCPReadinessTestCounter {
    private struct Waiter {
        let minimum: Int
        let continuation: CheckedContinuation<Bool, Never>
        let watchdog: Task<Void, Never>
    }

    private var count = 0
    private var waiters: [UUID: Waiter] = [:]

    func increment() async {
        count += 1
        let readyWaiters = waiters.filter { $0.value.minimum <= count }
        readyWaiters.keys.forEach { waiters.removeValue(forKey: $0) }
        await cancelAndDrainReadinessWatchdogs(readyWaiters.values.map(\.watchdog))
        readyWaiters.values.forEach { $0.continuation.resume(returning: true) }
    }

    func countValue() -> Int {
        count
    }

    func waitUntilAtLeast(_ minimum: Int, timeout: Duration) async -> Bool {
        guard count < minimum else { return true }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if count >= minimum || Task.isCancelled {
                    continuation.resume(returning: count >= minimum)
                    return
                }
                let watchdog = makeReadinessWatchdog(timeout: timeout) { [weak self] in
                    await self?.expire(waiterID)
                }
                waiters[waiterID] = Waiter(
                    minimum: minimum,
                    continuation: continuation,
                    watchdog: watchdog
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelWaiter(waiterID)
            }
        }
    }

    private func expire(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: false)
    }

    private func cancelWaiter(_ waiterID: UUID) async {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.watchdog.cancel()
        _ = await waiter.watchdog.value
        waiter.continuation.resume(returning: false)
    }
}

private actor MCPReadinessScopePresenceProbe {
    private let holdSecondQuery: Bool
    private let firstQueryGate = MCPReadinessTestGate()
    private let secondQueryGate = MCPReadinessTestGate()
    private var queryCount = 0

    init(holdSecondQuery: Bool = false) {
        self.holdSecondQuery = holdSecondQuery
    }

    func query(
        requiredNames _: [String],
        scope _: MCPDomainToolRegistrationScope
    ) async -> MCPDomainToolScopePresence {
        queryCount += 1
        let queryNumber = queryCount
        if queryNumber == 1 {
            await firstQueryGate.arriveAndWait()
        } else if queryNumber == 2, holdSecondQuery {
            await secondQueryGate.arriveAndWait()
        }
        return MCPDomainToolScopePresence(revision: 1, isComplete: true)
    }

    func queryCountValue() -> Int {
        queryCount
    }

    func waitUntilQueryEntered(_ queryNumber: Int, timeout: Duration) async -> Bool {
        switch queryNumber {
        case 1:
            await firstQueryGate.waitUntilEntered(timeout: timeout)
        case 2:
            await secondQueryGate.waitUntilEntered(timeout: timeout)
        default:
            false
        }
    }

    func releaseFirstQuery() async {
        await firstQueryGate.release()
    }

    func releaseSecondQuery() async {
        await secondQueryGate.release()
    }
}

private actor MCPReadinessRetirementSleepProbe {
    private let firstGate = MCPReadinessTestGate()
    private let laterGate = MCPReadinessTestGate()
    private var invocationCount = 0

    func wait() async {
        invocationCount += 1
        if invocationCount == 1 {
            await firstGate.arriveAndWait()
        } else {
            await laterGate.arriveAndWait()
        }
    }

    func waitUntilFirstEntered(timeout: Duration) async -> Bool {
        await firstGate.waitUntilEntered(timeout: timeout)
    }

    func releaseFirst() async {
        await firstGate.release()
    }

    func releaseLater() async {
        await laterGate.release()
    }
}

@MainActor
final class MCPInfrastructureStoreObservationTests: XCTestCase {
    func testToolAvailabilityStoreTracksPropertiesIndependentlyAndSignalsGlobalMCPEnabledChange() throws {
        let suiteName = "ToolAvailabilityObservationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ToolAvailabilityStore(defaults: defaults)
        let disabledChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.disabledTools
        } onChange: {
            disabledChanged.withLock { $0 += 1 }
        }

        store.noteGlobalMCPEnabledChanged()
        XCTAssertEqual(disabledChanged.withLock { $0 }, 0, "Global availability is independent of per-tool selections")

        let workflowAvailabilityChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = AgentWorkflowAvailability.current(AgentWorkflow.review.definition)
        } onChange: {
            workflowAvailabilityChanged.withLock { $0 += 1 }
        }

        ToolAvailabilityStore.shared.noteGlobalMCPEnabledChanged()
        XCTAssertEqual(workflowAvailabilityChanged.withLock { $0 }, 1)

        #if DEBUG
            let changes = OSAllocatedUnfairLock(initialState: [Bool]())
            let token = store.addEffectiveDisabledToolsWillChangeObserver(emitInitial: false) { proposed in
                changes.withLock { $0.append(proposed.contains("custom_beta")) }
            }
            store.debugDisableAndReenableWithoutPersistenceForTesting("custom_beta")
            XCTAssertTrue(store.isEnabled("custom_beta"))
            XCTAssertEqual(disabledChanged.withLock { $0 }, 1)
            XCTAssertEqual(changes.withLock { $0 }, [true, false], "Both proposals must be visible before the next actor turn")

            store.removeEffectiveDisabledToolsWillChangeObserver(token)
            store.debugDisableAndReenableWithoutPersistenceForTesting("custom_beta")
            XCTAssertEqual(changes.withLock { $0 }, [true, false], "Removed observers must not receive further changes")
        #endif
    }

    func testModelPresetsManagerTracksPresetsIndependentlyFromPersistenceError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelPresetsObservationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileStore = PresetFileStore(
            workflowFileURL: dir.appendingPathComponent("workflowPresets.json"),
            modelFileURL: dir.appendingPathComponent("modelPresets.json")
        )
        let manager = ModelPresetsManager(presetFileStore: fileStore)

        let presetsChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = manager.presets
        } onChange: {
            presetsChanged.withLock { $0 += 1 }
        }

        manager.reportCreationError(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]))
        manager.clearPersistenceError()
        XCTAssertEqual(
            presetsChanged.withLock { $0 },
            0,
            "Persistence error updates must not invalidate presets observers"
        )

        let preset = try ModelPreset(name: "TestPreset", modelStrings: ["claude-sonnet-4-5"])
        XCTAssertTrue(manager.addPreset(preset))
        XCTAssertEqual(presetsChanged.withLock { $0 }, 1)
    }

    func testWorkspaceApprovalManagerTracksOverlayVisibilityIndependentlyFromSettings() {
        let manager = WorkspaceApprovalManager.shared
        let previousVisibility = manager.isApprovalOverlayVisible
        defer { manager.isApprovalOverlayVisible = previousVisibility }

        let settingsChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = manager.settings
        } onChange: {
            settingsChanged.withLock { $0 += 1 }
        }
        let overlayChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = manager.isApprovalOverlayVisible
        } onChange: {
            overlayChanged.withLock { $0 += 1 }
        }

        manager.isApprovalOverlayVisible = !previousVisibility
        XCTAssertEqual(settingsChanged.withLock { $0 }, 0, "Presenting an overlay must not invalidate approval settings")
        XCTAssertEqual(overlayChanged.withLock { $0 }, 1)
    }
}
