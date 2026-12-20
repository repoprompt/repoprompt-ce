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
    final class MCPExportWatchdogIntegrationTests: XCTestCase {
        func testW2ProductionTerminalObservationHooksPreserveTheResponseAndMailboxCut() async throws {
            for claude in [true, false] {
                for mutation in ["none", "premature", "outer"] {
                    try await proveW0TerminalCut(claude: claude, mutation: mutation, productionCut: true)
                }
            }
        }

        func testW0ClaudeNormalTerminalRevalidatesExactResponseMailboxAndOwnershipCut() async throws {
            for mutation in ["none", "premature", "veto", "drain", "owner", "active", "outer", "reentry"] {
                try await proveW0TerminalCut(claude: true, mutation: mutation)
            }
        }

        func testW0ClaudeMissingMismatchedAndOrphanNativeAssociationsRemainOrdinary() async throws {
            for mutation in ["missing-key", "mismatch", "orphan"] {
                try await proveW0TerminalCut(claude: true, mutation: mutation)
            }
        }

        func testW0CodexNormalTerminalRevalidatesHostResponseMailboxAndOwnershipCut() async throws {
            for mutation in ["none", "host-first", "duplicate-representation", "successor", "premature", "veto", "drain", "owner", "run", "active", "outer", "reentry"] {
                try await proveW0TerminalCut(claude: false, mutation: mutation)
            }
        }

        func testW0CodexTrailingProtocolMetadataPreservesDeclarationEligibilityButUnknownNotificationVetoes() async throws {
            for mutation in ["trailing-metadata", "trailing-unknown"] {
                try await proveW0TerminalCut(claude: false, mutation: mutation)
            }
        }

        func testW0PinnedCodexMissingMismatchedDuplicateAndForeignWitnessesStayOrdinary() async throws {
            for mutation in ["missing-key", "malformed-key", "mismatch", "wrong-thread", "native-wrong-thread", "wrong-turn", "orphan", "duplicate-dispatch", "overlap", "heuristic-veto", "unknown-status", "malformed-start", "malformed-result", "native-error", "noncandidate"] {
                try await proveW0TerminalCut(claude: false, mutation: mutation)
            }
        }

        /// The fake provider awaits the REAL socket response before its native result/terminal.
        /// Negative premature completion deliberately breaks that fence. Membership is injected;
        /// the ordinary read_file declaration is not registered/certified as self_noop.
        private func proveW0TerminalCut(claude: Bool, mutation: String, productionCut: Bool = false) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                let harness = AgentSessionLinkRunnerHarness(
                    headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                    testWindowID: productionCut ? fixture.contextA.window.windowID : 1,
                    testMCPServer: productionCut ? server : nil
                )
                let session = harness.makeSession(agent: claude ? .claudeCode : .codexExec)
                session.testInstallPersistentSessionBinding(sessionID: UUID())
                let runID = UUID()
                var currentTurnID = "w0-terminal"
                session.installRunID(runID)
                session.runState = .running
                var owner = session.beginRunAttempt(source: "W0-terminal-cut")
                let decoder = CodexNativeSessionController(
                    client: CodexAppServerClient(),
                    runID: runID,
                    tabID: session.tabID,
                    windowID: -1,
                    workspacePaths: .uniform(nil)
                )
                if !claude {
                    session.codexController = decoder
                    await decoder.test_installThreadState(threadID: "w0-thread", authoritativeTurnID: currentTurnID, routingTurnID: currentTurnID)
                    session.codexConversationID = "w0-thread"
                    session.codexPendingTurnKind = .user
                    await harness.host.test_codexCoordinator.test_handleCodexNativeEvent(.turnStarted(turnID: currentTurnID), session: session)
                    XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnID, currentTurnID)
                }
                var wakeID = UUID()
                session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                let originEndpoint = DomainAgentSessionLinkEndpointIdentity(
                    windowID: fixture.contextA.window.windowID,
                    workspaceID: fixture.contextA.workspaceID,
                    tabID: owner.binding.tabID,
                    sessionID: owner.binding.persistentSessionID!,
                    persistentBindingGeneration: owner.binding.persistentBindingGeneration,
                    bindingTransitionGeneration: owner.binding.bindingTransitionGeneration
                )
                var origin = AgentSelfMCPCallOrigin(endpoint: originEndpoint, runID: runID, runAttemptID: owner.attemptID)
                let handler = harness.host.test_claudeCoordinator.testToolTrackingHandler(for: session)
                let codex = harness.host.test_codexCoordinator
                let mailbox = TestReleaseFence(name: "W0 terminal mailbox \(claude) \(mutation)")
                let outer = TestReleaseFence(name: "W0 terminal outer observer")
                let sibling = TestReleaseFence(name: "W0 terminal sibling active")
                let lateOuter = TestReleaseFence(name: "W0 second outer observer")
                let flushEntered: XCTestExpectation? = productionCut ? nil : expectation(description: "terminal entered observation flush")
                var context: ToolInvocationContext?
                var responseReturned = false
                var sealEligibility: [Bool] = []
                var terminalTask: Task<Void, Never>?
                var requestTask: Task<PersistentMCPTestRPCResponse, Error>?
                var siblingTask: Task<PersistentMCPTestRPCResponse, Error>?
                var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
                var nativeObserverTask: Task<Void, Never>?
                var nativeDelivery: XCTestExpectation?
                var nativeLocalIDs: [UUID] = []
                var originalNativeEvents: [CodexNativeSessionController.Event] = []
                let terminalDelivery = AsyncStream<Void>.makeStream()
                let raw = claude ? "toolu_unmodified_native_string" : "call_original_non_UUID_native_string"
                session.test_codexQuietDeclarationMembership = { $0.callID == raw && mutation != "noncandidate" }
                session.test_quietDeclarationMembership = { stream in
                    stream.claudeToolUseID == raw && stream.toolName == "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__read_file"
                }
                @MainActor
                func native(result: Bool, callID: String? = nil, turnOverride: String? = nil, duplicate: Bool = false) async throws {
                    if !claude {
                        let callID = callID ?? raw
                        let thread = mutation == "native-wrong-thread" ? "foreign-thread" : "w0-thread"
                        let turn = turnOverride ?? (mutation == "wrong-turn" ? "foreign-turn" : currentTurnID)
                        if thread != "w0-thread" || turn != currentTurnID {
                            await decoder.test_installThreadState(threadID: thread, authoritativeTurnID: turn, routingTurnID: turn)
                        }
                        let previousSequence = session.runLifecycle.liveness?.lastAcceptedSequence ?? 0
                        let wasCurrent = session.isCurrentRunAttemptForCurrentBinding(owner, expectedRunID: runID)
                        let previousEventCount = nativeLocalIDs.count
                        let delivered = duplicate ? nil : expectation(description: "original native MCP item delivered")
                        nativeDelivery = delivered
                        await decoder.test_handleNotification(method: result ? "item/completed" : "item/started", params: [
                            "threadId": .string(thread), "turnId": .string(turn),
                            "item": .object([
                                "type": .string("mcpToolCall"),
                                "id": .string(callID),
                                "server": .string(MCPIntegrationHelper.repoPromptMCPServerName),
                                "tool": .string("read_file"),
                                "arguments": mutation == "malformed-start" ? .array([]) : .object(["path": .string(fixture.contextA.fileURL.path)]),
                                "status": .string(mutation == "unknown-status" ? "future-status" : (result ? (mutation == "native-error" ? "failed" : "completed") : "inProgress")),
                                "result": result ? (mutation == "malformed-result" ? .object([:]) : .object(["content": .array([.object(["type": .string("text"), "text": .string("contents")])])])) : .null
                            ])
                        ])
                        if let delivered { await fulfillment(of: [delivered], timeout: 5) }
                        nativeDelivery = nil
                        if thread != "w0-thread" || turn != currentTurnID {
                            await decoder.test_installThreadState(threadID: "w0-thread", authoritativeTurnID: currentTurnID, routingTurnID: currentTurnID)
                        } else if duplicate {
                            XCTAssertEqual(nativeLocalIDs.count, previousEventCount, "The normal canonical decoder deduplicates own representations, not handler entries")
                        } else if wasCurrent {
                            XCTAssertGreaterThan(session.runLifecycle.liveness?.lastAcceptedSequence ?? 0, previousSequence, "Membership does not bypass normal accepted tool liveness")
                        }
                        return
                    }
                    let block: [String: Any] = result
                        ? ["type": "tool_result", "tool_use_id": raw, "content": [["type": "text", "text": "contents"]]]
                        : ["type": "tool_use", "id": raw, "name": "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__read_file", "input": ["path": fixture.contextA.fileURL.path]]
                    let data = try JSONSerialization.data(withJSONObject: ["type": result ? "user" : "assistant", "message": ["content": [block]]])
                    for stream in translator.parseNDJSONLine(data) {
                        await harness.host.test_handleStreamResult(stream, session: session, runID: runID, runAttemptID: owner.attemptID)
                    }
                }
                @MainActor
                func flush() async {
                    if claude { await handler.waitForPendingEventDeliveries() }
                    else { await codex.testFlushCodexToolTracking(for: session) }
                }
                @MainActor
                func startTerminal() -> Task<Void, Never> {
                    Task {
                        if claude {
                            let turnID = UUID()
                            session.claudeExpectedTurnIDs.insert(turnID)
                            let runner = ClaudeIntegratedAgentModeRunner(
                                claudeCoordinator: harness.host.test_claudeCoordinator,
                                hooks: harness.hooks,
                                terminalCommitBarrier: AgentRunTerminalCommitBarrier()
                            )
                            let stream = AsyncStream<NativeAgentRuntimeEvent> { continuation in
                                continuation.yield(.turnCompleted(turnID: turnID, status: .completed))
                                continuation.finish()
                            }
                            _ = await runner.testConsumeAndFinalizeQuietEvents(stream, session: session, runID: runID, owner: owner)
                        } else {
                            await decoder.test_handleNotification(method: "turn/completed", params: [
                                "threadId": .string("w0-thread"), "turn": .object(["id": .string(currentTurnID), "status": .string("completed")])
                            ])
                            for await _ in terminalDelivery.stream {
                                break
                            }
                        }
                    }
                }
                @MainActor
                func cleanup() async throws {
                    outer.release()
                    mailbox.release()
                    sibling.release()
                    lateOuter.release()
                    if let requestTask { _ = try? await requestTask.value }
                    if let siblingTask { _ = try? await siblingTask.value }
                    if let terminalTask { await terminalTask.value }
                    await decoder.shutdown()
                    if let nativeObserverTask { await nativeObserverTask.value }
                    terminalDelivery.continuation.finish()
                    session.test_flushQuietToolObservations = nil
                    session.test_quietToolObservationsAreComplete = { true }
                    session.test_observeQuietSealEligibility = nil
                    server.setBeforeDomainReadContextResolutionForTesting(nil)
                    await manager.debugSetBeforeToolCompletionObserversForTesting(nil)
                    if claude { await handler.stopTracking(for: session) } else { await codex.testStopCodexToolTracking(for: session) }
                    await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }
                do {
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: endpoint, context: fixture.contextA)
                    await manager.debugSeedConnectionRunRouting(connectionID: endpoint.connectionID, runID: runID, windowID: fixture.contextA.window.windowID)
                    if claude { await handler.startTracking(runID: runID, session: session, clientNameHint: nil) }
                    else {
                        await codex.testStartCodexToolTracking(for: session, runID: runID)
                        let events = decoder.events
                        nativeObserverTask = Task {
                            for await event in events {
                                await codex.test_handleCodexNativeEvent(event, session: session, sourceController: decoder)
                                switch event {
                                case let .toolCall(_, localID, _, identity), let .toolResult(_, localID, _, _, _, identity):
                                    XCTAssertNotNil(identity)
                                    XCTAssertNotNil(localID)
                                    if let localID { nativeLocalIDs.append(localID) }
                                    originalNativeEvents.append(event)
                                    nativeDelivery?.fulfill()
                                case .turnCompleted: terminalDelivery.continuation.yield(())
                                default: break
                                }
                            }
                        }
                    }
                    server.setBeforeDomainReadContextResolutionForTesting { packet in
                        if context != nil {
                            if mutation == "duplicate-dispatch" {
                                XCTAssertFalse(session.quietLedger.enterDeclarationBody(owner: owner, hostInvocationID: packet.invocationID))
                            } else { await sibling.enterAndWait() }
                            return
                        }
                        context = packet
                        // Injected handler entry, before domain validation/resolution. No real self_noop.
                        XCTAssertTrue(session.quietLedger.enterDeclarationBody(owner: owner, hostInvocationID: packet.invocationID))
                        await flush()
                        let accepted = session.quietLedger.acceptDeclarationBody(
                            owner: owner,
                            hostInvocationID: packet.invocationID,
                            wakeID: wakeID,
                            origin: origin,
                            currentEndpoint: originEndpoint,
                            currentRunID: session.runID
                        )
                        XCTAssertEqual(accepted, !["missing-key", "malformed-key", "wrong-thread", "heuristic-veto", "unknown-status", "malformed-start", "noncandidate"].contains(mutation) && (claude || mutation != "mismatch"), "\(claude ? "Claude" : "Codex") \(mutation)")
                        if mutation == "reentry" { XCTAssertFalse(session.quietLedger.enterDeclarationBody(owner: owner, hostInvocationID: packet.invocationID)) }
                    }
                    await manager.debugSetBeforeToolCompletionObserversForTesting { id, name in
                        if id == endpoint.connectionID, name == "read_file" { await outer.enterAndWait() }
                    }
                    if !["orphan", "host-first"].contains(mutation) { try await native(result: false) }
                    if mutation == "duplicate-representation" { try await native(result: false, duplicate: true) }
                    if mutation == "heuristic-veto" {
                        codex.testSimulateRepoPromptToolCall(invocationID: nil, toolName: "read_file", args: [:], session: session)
                    }
                    let requestMeta: [String: Any] = claude
                        ? (mutation == "missing-key" ? [:] : ["claudecode/toolUseId": mutation == "mismatch" ? "different-native-string" : raw])
                        : (mutation == "missing-key" ? [:] : [
                            "callId": mutation == "malformed-key" ? 7 : (mutation == "mismatch" ? "different-call" : raw),
                            "threadId": mutation == "wrong-thread" ? "foreign-thread" : "w0-thread",
                            "itemId": "originating-item-is-NOT-the-call-id", "sessionId": "fixture-session", "windowId": "fixture-window"
                        ])
                    requestTask = Task {
                        let response = try await endpoint.client.request(method: "tools/call", params: [
                            "name": "read_file", "arguments": ["path": fixture.contextA.fileURL.path],
                            "_meta": requestMeta
                        ])
                        responseReturned = true
                        return response
                    }
                    guard await outer.waitUntilEntered() else { throw CancellationError() }
                    await flush()
                    if mutation == "host-first" { try await native(result: false) }
                    let hostID = try XCTUnwrap(context?.invocationID)
                    XCTAssertTrue(nativeLocalIDs.allSatisfy { $0 != hostID }, "A native UUID/hash is never set equal to the real socket-generated host UUID")
                    if !claude { XCTAssertEqual(context?.codexCallID, mutation == "missing-key" || mutation == "malformed-key" ? nil : (mutation == "mismatch" ? "different-call" : raw)) }
                    XCTAssertFalse(server.hasActiveToolExecutions(runID: runID))
                    XCTAssertTrue(manager.debugHasPendingToolCardObservations(windowID: fixture.contextA.window.windowID, runID: runID))
                    XCTAssertFalse(responseReturned)
                    session.test_observeQuietSealEligibility = { sealEligibility.append($0) }
                    if !productionCut {
                        session.test_flushQuietToolObservations = {
                            flushEntered?.fulfill()
                            // Native terminal alone, no-active, or an idle FIFO is insufficient.
                            guard !server.hasActiveToolExecutions(runID: runID),
                                  !manager.debugHasPendingToolCardObservations(windowID: fixture.contextA.window.windowID, runID: runID),
                                  claude ? handler.hasExactNativeResult(hostInvocationID: hostID, owner: owner, session: session)
                                  : session.quietLedger.codexAssociationHasNativeResult(owner: owner, hostID: hostID, runID: session.runID, threadID: session.codexConversationID)
                            else { return false }
                            await flush()
                            return true
                        }
                        session.test_quietToolObservationsAreComplete = {
                            let ids = session.items.filter { $0.kind == .toolCall || $0.kind == .toolResult }.compactMap(\.toolInvocationID)
                            let identityComplete = claude
                                ? handler.hasCompleteExactAssociation(hostInvocationID: hostID, owner: owner, session: session)
                                : session.quietLedger.codexAssociationIsComplete(owner: owner, hostID: hostID, runID: session.runID, threadID: session.codexConversationID)
                            return identityComplete && !server.hasActiveToolExecutions(runID: runID)
                                && !manager.debugHasPendingToolCardObservations(windowID: fixture.contextA.window.windowID, runID: runID)
                                && session.quietLedger.declarationMaySeal(owner: owner, canonicalInvocations: ids)
                        }
                    }
                    if mutation == "premature" {
                        terminalTask = startTerminal()
                        await terminalTask?.value
                        if let flushEntered { await fulfillment(of: [flushEntered], timeout: 5) }
                        XCTAssertEqual(sealEligibility, [false], "Successful native terminal cannot cover an outer observer not yet returned")
                        let settledFacts = session.quietLedger.facts
                        outer.release()
                        _ = try await requestTask?.value
                        try await native(result: true)
                        await flush()
                        XCTAssertEqual(session.quietLedger.facts, settledFacts, "Late exact evidence cannot mutate a completed seal")
                    } else {
                        if claude { handler.enqueueEventDeliveryBarrierForTesting { await mailbox.enterAndWait() } }
                        else { codex.testEnqueueCodexToolTrackingBarrier(for: session) { await mailbox.enterAndWait() } }
                        guard await mailbox.waitUntilEntered() else { throw CancellationError() }
                        outer.release()
                        let response = try await XCTUnwrap(requestTask).value
                        XCTAssertTrue(try Self.toolResultText(response).contains(fixture.contextA.sentinel))
                        XCTAssertTrue(responseReturned)
                        if mutation == "overlap" { try await native(result: false, callID: "another-call-with-identical-arguments") }
                        if mutation == "duplicate-dispatch" {
                            _ = try await endpoint.client.request(method: "tools/call", params: ["name": "read_file", "arguments": ["path": fixture.contextA.fileURL.path], "_meta": requestMeta])
                        }
                        try await native(result: true)
                        if mutation == "duplicate-representation" { try await native(result: true, duplicate: true) }
                        if !claude, ["none", "host-first", "successor", "duplicate-representation"].contains(mutation) {
                            XCTAssertEqual(nativeLocalIDs.count, 2)
                            XCTAssertEqual(nativeLocalIDs.first, nativeLocalIDs.last, "Started/completed are normal representations, not two dispatches")
                            XCTAssertEqual(session.quietLedger.declarationBodyEntryCardinality(owner: owner), 1)
                        }
                        if mutation == "reentry" { XCTAssertEqual(session.quietLedger.declarationBodyEntryCardinality(owner: owner), 2) }
                        if mutation == "trailing-metadata" {
                            // Both outside-output variants trail the exact body/result and are
                            // consumed by the real decoder/coordinator before normal terminal.
                            await decoder.test_handleNotification(method: "turn/moderationMetadata", params: [
                                "threadId": .string("w0-thread"), "turnId": .string(currentTurnID), "metadata": .null
                            ])
                            await decoder.test_handleNotification(method: "thread/settings/updated", params: CodexProtocolMetadataTestFixtures.settings(threadID: "w0-thread"))
                        } else if mutation == "trailing-unknown" {
                            await decoder.test_handleNotification(method: "thread/futureMetadata/updated", params: ["threadId": .string("w0-thread"), "metadata": .object([:])])
                        }
                        terminalTask = startTerminal()
                        if let flushEntered { await fulfillment(of: [flushEntered], timeout: 5) }
                        else {
                            try await AsyncTestWait.waitUntil("production terminal awaits its existing mailbox before phase acquisition") {
                                (claude ? handler.pendingEventDeliveryWaiterCountForTesting : codex.testCodexToolTrackingWaiterCount(for: session)) > 0
                            }
                        }
                        if !["missing-key", "malformed-key", "mismatch", "wrong-thread", "native-wrong-thread", "wrong-turn", "orphan", "overlap", "unknown-status", "native-error"].contains(mutation) {
                            XCTAssertTrue(sealEligibility.isEmpty, "Returned response only enqueues completion; terminal must await FIFO")
                        }
                        if mutation == "veto" { session.quietLedger.noteOccurrence(owner: owner) }
                        if mutation == "drain" { session.bumpProviderTerminalDrainGeneration() }
                        if mutation == "run" { session.installRunID(UUID()) }
                        if mutation == "owner" { _ = session.endRunAttempt(ifCurrent: owner, source: "W0 stale terminal")
                            let successor = session.beginRunAttempt(source: "W0 successor")
                            session.quietLedger.markRoutineWake(owner: successor, wakeID: UUID())
                        }
                        if mutation == "active" || mutation == "outer" {
                            if mutation == "outer" {
                                await manager.debugSetBeforeToolCompletionObserversForTesting { _, _ in await lateOuter.enterAndWait() }
                            }
                            siblingTask = Task { try await endpoint.callTool(name: "read_file", arguments: ["path": fixture.contextA.fileURL.path]) }
                            guard await sibling.waitUntilEntered() else { throw CancellationError() }
                            if mutation == "outer" {
                                sibling.release()
                                guard await lateOuter.waitUntilEntered() else { throw CancellationError() }
                                XCTAssertFalse(server.hasActiveToolExecutions(runID: runID))
                                XCTAssertTrue(manager.debugHasPendingToolCardObservations(windowID: fixture.contextA.window.windowID, runID: runID))
                            }
                        }
                        mailbox.release()
                        await terminalTask?.value
                        if mutation == "owner" || mutation == "drain" || mutation == "run" {
                            XCTAssertTrue(sealEligibility.isEmpty, "SECOND ownership/provider-drain guard must abort rather than seal")
                            XCTAssertNil(session.lastTerminalCommitRevision)
                            if mutation == "owner" {
                                let successor = try XCTUnwrap(session.activeRunOwnership)
                                XCTAssertNotNil(session.quietLedger.candidateStartKey(owner: successor), "Queued old-attempt completion cannot poison the fresh successor")
                            }
                        } else {
                            XCTAssertEqual(sealEligibility, [mutation == "none" || mutation == "host-first" || mutation == "successor" || mutation == "duplicate-representation" || mutation == "trailing-metadata"], "\(claude ? "Claude" : "Codex") \(mutation)")
                            XCTAssertNotNil(session.lastTerminalCommitRevision, "Actual runner successful terminal used the normal barrier")
                        }
                        if mutation == "reentry" {
                            XCTAssertEqual(session.items.count(where: { $0.toolInvocationID == hostID }), 1)
                        }
                    }
                    if mutation == "successor" {
                        let previousOwner = owner
                        currentTurnID = "w0-successor"
                        session.installRunID(runID)
                        session.runState = .running
                        owner = session.beginRunAttempt(source: "W0 Codex same-run successor")
                        wakeID = UUID()
                        origin = AgentSelfMCPCallOrigin(endpoint: originEndpoint, runID: runID, runAttemptID: owner.attemptID)
                        session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                        session.codexPendingTurnKind = .user
                        await decoder.test_installThreadState(threadID: "w0-thread", authoritativeTurnID: currentTurnID, routingTurnID: currentTurnID)
                        await decoder.test_handleNotification(method: "turn/started", params: ["threadId": .string("w0-thread"), "turn": .object(["id": .string(currentTurnID)])])
                        await codex.testStartCodexToolTracking(for: session, runID: runID)
                        context = nil
                        let stale = try XCTUnwrap(originalNativeEvents.first)
                        await codex.test_handleCodexNativeEvent(stale, session: session, sourceController: decoder)
                        XCTAssertNotNil(session.quietLedger.candidateStartKey(owner: owner), "Stale native origin cannot poison or qualify a successor")
                        try await native(result: false)
                        _ = try await endpoint.client.request(method: "tools/call", params: ["name": "read_file", "arguments": ["path": fixture.contextA.fileURL.path], "_meta": requestMeta])
                        await flush()
                        try await native(result: true)
                        let successorH = try XCTUnwrap(context?.invocationID)
                        XCTAssertNotEqual(successorH, hostID)
                        XCTAssertTrue(session.quietLedger.codexAssociationIsComplete(owner: owner, hostID: successorH, runID: runID, threadID: "w0-thread"))
                        XCTAssertFalse(session.quietLedger.codexAssociationIsComplete(owner: previousOwner, hostID: successorH, runID: runID, threadID: "w0-thread"))
                        XCTAssertNotNil(session.quietLedger.candidateStartKey(owner: owner))
                    }
                    try await cleanup()
                } catch { try? await cleanup()
                    throw error
                }
            }
        }

        /// Fixture metadata follows Helm's static client evidence. This does NOT verify that a
        /// live client emits the key or that it equals the native stream ID.
        func testW0CandidateClaudeNativeStringJoinsRealHostContextInBothOrdersAndDuplicateDispatchVetoes() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
                let session = harness.makeSession(agent: .claudeCode)
                let runID = UUID()
                session.installRunID(runID)
                session.runState = .running
                var owner = session.beginRunAttempt(source: "W0-candidate-native-metadata")
                session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
                let handler = harness.host.test_claudeCoordinator.testToolTrackingHandler(for: session)
                var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
                var contexts: [ToolInvocationContext] = []
                let name = "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__read_file"
                let path = fixture.contextA.fileURL.path
                session.test_quietDeclarationMembership = { $0.claudeToolUseID == "toolu_before" || $0.claudeToolUseID == "toolu_after" }
                @MainActor
                func native(_ raw: String, result: Bool = false) async throws -> UUID {
                    let block: [String: Any] = result
                        ? ["type": "tool_result", "tool_use_id": raw, "content": [["type": "text", "text": "contents"]]]
                        : ["type": "tool_use", "id": raw, "name": name, "input": ["path": path]]
                    let line = try JSONSerialization.data(withJSONObject: ["type": result ? "user" : "assistant", "message": ["content": [block]]])
                    let stream = try XCTUnwrap(translator.parseNDJSONLine(line).first { $0.type == (result ? "tool_result" : "tool_call") })
                    XCTAssertEqual(stream.claudeToolUseID, raw)
                    await harness.host.test_handleStreamResult(stream, session: session, runID: runID, runAttemptID: owner.attemptID)
                    return try XCTUnwrap(stream.toolInvocationID)
                }
                @MainActor
                func cleanup() async throws {
                    server.setBeforeDomainReadContextResolutionForTesting(nil)
                    await handler.stopTracking(for: session)
                    await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }
                do {
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: endpoint, context: fixture.contextA)
                    await manager.debugSeedConnectionRunRouting(connectionID: endpoint.connectionID, runID: runID, windowID: fixture.contextA.window.windowID)
                    await handler.startTracking(runID: runID, session: session, clientNameHint: nil)
                    // The production runner registers tracking before sendClaudeNativeMessage resets the turn.
                    handler.resetTurnState(for: session)
                    server.setBeforeDomainReadContextResolutionForTesting { contexts.append($0) }
                    var hostIDs: [UUID] = []
                    for (index, raw) in ["toolu_before", "toolu_after"].enumerated() {
                        let providerID = index == 0 ? try await native(raw) : nil
                        let response = try await endpoint.client.request(method: "tools/call", params: [
                            "name": "read_file", "arguments": ["path": path], "_meta": ["claudecode/toolUseId": raw]
                        ])
                        XCTAssertNotEqual(try Self.responseObject(from: response)["result"].flatMap { $0 as? [String: Any] }?["isError"] as? Bool, true)
                        await handler.waitForPendingEventDeliveries()
                        let context = try XCTUnwrap(contexts.last)
                        XCTAssertEqual(context.claudeToolUseID, raw)
                        XCTAssertEqual(context.metadata.invocationID, context.invocationID)
                        let nativeID: UUID = if let providerID { providerID } else { try await native(raw) }
                        XCTAssertNotEqual(nativeID, context.invocationID, "No crafted equal UUID; only the raw native string joins the two paths")
                        _ = try await native(raw, result: true)
                        XCTAssertTrue(handler.hasCompleteExactAssociation(hostInvocationID: context.invocationID, owner: owner, session: session))
                        hostIDs.append(context.invocationID)
                    }
                    XCTAssertNotEqual(hostIDs[0], hostIDs[1])
                    XCTAssertEqual(session.items.count, 2, "Identical name/arguments do not collapse distinct exact native strings")
                    XCTAssertEqual(Set(session.items.compactMap(\.toolInvocationID)), Set(hostIDs))
                    XCTAssertNotNil(session.quietLedger.candidateStartKey(owner: owner), "Correlation-only injected candidate; no production quiet certification")
                    let duplicate = try await endpoint.client.request(method: "tools/call", params: [
                        "name": "read_file", "arguments": ["path": path], "_meta": ["claudecode/toolUseId": "toolu_before"]
                    ])
                    XCTAssertTrue(try Self.toolResultText(duplicate).contains(fixture.contextA.sentinel))
                    await handler.waitForPendingEventDeliveries()
                    XCTAssertNil(session.quietLedger.candidateStartKey(owner: owner))
                    XCTAssertFalse(handler.hasCompleteExactAssociation(hostInvocationID: hostIDs[0], owner: owner, session: session))
                    let previousOwner = owner
                    XCTAssertTrue(session.endRunAttempt(ifCurrent: owner, source: "W0 exact successor"))
                    owner = session.beginRunAttempt(source: "W0 exact successor")
                    session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
                    handler.resetTurnState(for: session)
                    // Same process/run, same raw native string; only a fresh attempt may join.
                    await handler.startTracking(runID: runID, session: session, clientNameHint: nil)
                    _ = try await native("toolu_before")
                    _ = try await endpoint.client.request(method: "tools/call", params: [
                        "name": "read_file", "arguments": ["path": path], "_meta": ["claudecode/toolUseId": "toolu_before"]
                    ])
                    await handler.waitForPendingEventDeliveries()
                    _ = try await native("toolu_before", result: true)
                    let successorID = try XCTUnwrap(contexts.last?.invocationID)
                    XCTAssertFalse(hostIDs.contains(successorID))
                    XCTAssertTrue(handler.hasCompleteExactAssociation(hostInvocationID: successorID, owner: owner, session: session))
                    XCTAssertFalse(handler.hasCompleteExactAssociation(hostInvocationID: successorID, owner: previousOwner, session: session))
                    XCTAssertNotNil(session.quietLedger.candidateStartKey(owner: owner))
                    try await cleanup()
                } catch { try? await cleanup()
                    throw error
                }
            }
        }

        func testW0MissingMalformedAndUnrelatedMetadataDoNotChangeOtherClientExecutionOrResults() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                var captured: [ToolInvocationContext] = []
                do {
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: endpoint, context: fixture.contextA)
                    server.setBeforeDomainReadContextResolutionForTesting { captured.append($0) }
                    var outputs: [String] = []
                    for meta: [String: Any] in [[:], ["claudecode/toolUseId": 7], ["claudecode/toolUseId": " "], ["unrelated": "opaque"], ["claudecode/toolUseId": "opaque-other-client"], ["callId": 7, "threadId": []], ["callId": "opaque-other-client", "threadId": "opaque-thread"]] {
                        let response = try await endpoint.client.request(method: "tools/call", params: [
                            "name": "read_file", "arguments": ["path": fixture.contextA.fileURL.path], "_meta": meta
                        ])
                        let object = try Self.responseObject(from: response)
                        let result = try XCTUnwrap(object["result"] as? [String: Any])
                        XCTAssertNotEqual(result["isError"] as? Bool, true)
                        try outputs.append(Self.toolResultText(response))
                    }
                    XCTAssertEqual(captured.count, 7)
                    XCTAssertTrue(captured.prefix(4).allSatisfy { $0.claudeToolUseID == nil })
                    XCTAssertEqual(captured[4].claudeToolUseID, "opaque-other-client")
                    XCTAssertTrue(captured.prefix(6).allSatisfy { $0.codexCallID == nil })
                    XCTAssertEqual(captured.last?.codexCallID, "opaque-other-client")
                    XCTAssertEqual(Set(outputs).count, 1, "Missing/malformed candidate metadata is not admission or result policy")
                    XCTAssertTrue(outputs[0].contains(fixture.contextA.sentinel))
                    server.setBeforeDomainReadContextResolutionForTesting(nil)
                    await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    server.setBeforeDomainReadContextResolutionForTesting(nil)
                    await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A cancelled connection lookup belongs to its registration, not a reused run ID.
        func testCancelledConnectionWaiterCannotUnregisterSameRunSuccessorObserver() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let tracker = AgentToolTracker()
                let gate = TestReleaseFence(name: "predecessor connection lookup")
                let runID = UUID()
                var calls: [UUID] = []
                var completions: [UUID] = []
                var waiter: Task<Void, Never>?
                @MainActor
                func cleanup() async throws {
                    gate.release()
                    waiter?.cancel()
                    await waiter?.value
                    await tracker.stop()
                    await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }
                do {
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: endpoint, context: fixture.contextA)
                    await manager.debugSeedConnectionRunRouting(connectionID: endpoint.connectionID, runID: runID, windowID: fixture.contextA.window.windowID)
                    let predecessorToken = await tracker.registerEnhancedObserver(runID: runID, onCalled: { _, _, _ in }, onCompleted: { _, _, _, _, _ in })
                    await tracker.setBeforeConnectionLookupForTesting { await gate.enterAndWait() }
                    let predecessor = Task { await tracker.waitForConnectionAfterRegistration(runID: runID, observerToken: predecessorToken, clientNameHint: nil) }
                    waiter = predecessor
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    await tracker.stop(ifTracking: runID)
                    await tracker.registerEnhancedObserver(runID: runID, onCalled: { invocation, _, _ in
                        await MainActor.run { calls.append(invocation) }
                    }, onCompleted: { invocation, _, _, _, _ in
                        await MainActor.run { completions.append(invocation) }
                    })
                    // Reproduce the controller's same-run attempt replacement: the old cancelled
                    // lookup settles only after the new observer has been registered.
                    predecessor.cancel()
                    await predecessor.value
                    waiter = nil
                    let response = try await endpoint.callTool(name: "read_file", arguments: ["path": fixture.contextA.fileURL.path])
                    XCTAssertTrue(try Self.toolResultText(response).contains(fixture.contextA.sentinel))
                    XCTAssertEqual(calls.count, 1, "Predecessor cancellation must not remove the successor observer")
                    XCTAssertEqual(completions, calls)
                    try await cleanup()
                } catch {
                    try? await cleanup()
                    throw error
                }
            }
        }

        /// W0(a): exercises the real network handler, wrapper active set, context UUID, observer
        /// delivery and tracker FIFO. No self_noop registration or provider process is involved.
        func testW0WrapperCleanupAndMailboxIdleDoNotFenceFutureObserverAndResponseDoesNotDrainMailbox() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                let tracker = AgentToolTrackingController()
                let bodyGate = TestReleaseFence(name: "W0 body entered")
                let outerGate = TestReleaseFence(name: "W0 wrapper cleaned, outer observer suspended")
                let mailboxGate = TestReleaseFence(name: "W0 pending callback")
                let runID = UUID()
                var contextID: UUID?
                var calledIDs: [UUID] = []
                var completedIDs: [UUID] = []
                var bodyEntries = 0
                var responseReturned = false
                var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                var flushTask: Task<Void, Never>?
                var flushReturned = false
                @MainActor
                func cleanup() async throws {
                    bodyGate.release()
                    outerGate.release()
                    mailboxGate.release()
                    responseTask?.cancel()
                    if let responseTask { _ = try? await responseTask.value }
                    if let flushTask { await flushTask.value }
                    server.setBeforeDomainReadContextResolutionForTesting(nil)
                    await manager.debugSetBeforeToolCompletionObserversForTesting(nil)
                    await tracker.stopTracking()
                    await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }
                do {
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: endpoint, context: fixture.contextA)
                    await manager.debugSeedConnectionRunRouting(connectionID: endpoint.connectionID, runID: runID, windowID: fixture.contextA.window.windowID)
                    await tracker.startTracking(runID: runID, clientNameHint: nil, onCalled: { invocation, _, _ in
                        calledIDs.append(invocation)
                    }, onCompleted: { invocation, _, _, _, _ in
                        completedIDs.append(invocation)
                    })
                    server.setBeforeDomainReadContextResolutionForTesting { packet in
                        bodyEntries += 1
                        contextID = packet.invocationID
                        XCTAssertEqual(packet.metadata.invocationID, packet.invocationID)
                        await bodyGate.enterAndWait()
                    }
                    await manager.debugSetBeforeToolCompletionObserversForTesting { connectionID, toolName in
                        guard connectionID == endpoint.connectionID, toolName == MCPWindowToolName.readFile else { return }
                        await outerGate.enterAndWait()
                    }
                    let task = Task {
                        let response = try await endpoint.callTool(name: MCPWindowToolName.readFile, arguments: ["path": fixture.contextA.fileURL.path])
                        responseReturned = true
                        return response
                    }
                    responseTask = task
                    guard await bodyGate.waitUntilEntered() else { throw CancellationError() }
                    XCTAssertTrue(server.hasActiveToolExecutions(runID: runID))
                    await tracker.waitForPendingEventDeliveries()
                    XCTAssertEqual(calledIDs, try [XCTUnwrap(contextID)], "Host context, not JSON-RPC request ID, is the observer authority")
                    XCTAssertEqual(bodyEntries, 1)
                    bodyGate.release()
                    guard await outerGate.waitUntilEntered() else { throw CancellationError() }
                    XCTAssertFalse(server.hasActiveToolExecutions(runID: runID), "Wrapper cleanup really precedes the outer observer")
                    await tracker.waitForPendingEventDeliveries()
                    XCTAssertTrue(completedIDs.isEmpty, "An idle FIFO cannot cover a future observer callback")
                    XCTAssertFalse(responseReturned, "Normal network response cannot overtake its completion observer")

                    tracker.enqueueEventDeliveryBarrierForTesting { await mailboxGate.enterAndWait() }
                    guard await mailboxGate.waitUntilEntered() else { throw CancellationError() }
                    outerGate.release()
                    _ = try await task.value
                    responseTask = nil
                    XCTAssertTrue(responseReturned)
                    XCTAssertTrue(completedIDs.isEmpty, "Returning MCP result proves enqueue, not MainActor delivery")
                    let flushStarted = expectation(description: "W0 flush started")
                    let waiting = Task {
                        flushStarted.fulfill()
                        await tracker.waitForPendingEventDeliveries()
                        flushReturned = true
                    }
                    flushTask = waiting
                    await fulfillment(of: [flushStarted], timeout: 5)
                    XCTAssertFalse(flushReturned)
                    mailboxGate.release()
                    await waiting.value
                    flushTask = nil
                    XCTAssertTrue(flushReturned)
                    XCTAssertEqual(completedIDs, calledIDs)
                    XCTAssertFalse(server.hasActiveToolExecutions(runID: runID))
                    XCTAssertEqual(bodyEntries, 1)
                    try await cleanup()
                } catch {
                    try? await cleanup()
                    throw error
                }
            }
        }

        func testLifecycleDiagnosticsNormalReturnIdleEOFAndImmediateReconnect() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let lifecycleRemoved = expectation(description: "exact connection removal completed")
                defer { MCPLifecycleDiagnostics.shared.endCapture(connectionID: endpoint.connectionID) }
                var replacement: PersistentMCPTestEndpoint?
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: endpoint.connectionID) { event in
                        if event.phase == .removalFinished { lifecycleRemoved.fulfill() }
                    }
                    _ = try await endpoint.callTool(name: MCPWindowToolName.readFile, arguments: ["path": fixture.contextA.fileURL.path])
                    let normal = MCPLifecycleDiagnostics.shared.snapshot(connectionID: endpoint.connectionID)
                    XCTAssertEqual(normal.map(\.phase), [.requestEntered, .providerEntered, .providerReturning, .handlerReturning])
                    let invocation = try XCTUnwrap(normal.first?.invocationID)
                    XCTAssertTrue(normal.allSatisfy { $0.invocationID == invocation })
                    endpoint.client.close()
                    let fresh = try await PersistentMCPTestEndpoint.make(label: "lifecycle-reconnect", networkManager: manager)
                    replacement = fresh
                    XCTAssertNotEqual(fresh.connectionID, endpoint.connectionID)
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: fresh)
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: fresh.connectionID)
                    defer { MCPLifecycleDiagnostics.shared.endCapture(connectionID: fresh.connectionID) }
                    _ = try await fresh.callTool(name: MCPWindowToolName.readFile, arguments: ["path": fixture.contextA.fileURL.path])
                    await fulfillment(of: [lifecycleRemoved], timeout: 5)
                    let old = MCPLifecycleDiagnostics.shared.snapshot(connectionID: endpoint.connectionID)
                    XCTAssertEqual(old.filter { $0.invocationID == nil }.map(\.phase), [.removalStarted, .ownedToolsCancelled, .connectionStopped, .removalFinished])
                    let new = MCPLifecycleDiagnostics.shared.snapshot(connectionID: fresh.connectionID)
                    XCTAssertEqual(new.map(\.phase), [.requestEntered, .providerEntered, .providerReturning, .handlerReturning])
                    XCTAssertFalse(new.contains { $0.invocationID == invocation })
                    XCTAssertTrue(zip(old, old.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
                    for event in old + new {
                        XCTAssertEqual(
                            Set(event.data.keys),
                            event.invocationID == nil
                                ? Set(["schema", "connection_id", "phase", "sequence"])
                                : Set(["schema", "connection_id", "invocation_id", "phase", "sequence"])
                        )
                    }
                    await Self.cleanupEndpoint(fresh, manager: manager)
                    replacement = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    if let replacement { await Self.cleanupEndpoint(replacement, manager: manager) }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testCanonicalNetworkContextSurvivesMainActorContinuationAndInverseCompletion() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let endpointA = try fixture.endpointA()
                let gateA = MCPExecutionIgnoringCancellationGate()
                let gateB = MCPExecutionIgnoringCancellationGate()
                let enteredA = expectation(description: "A reached canonical MainActor resolver")
                let enteredB = expectation(description: "B reached canonical MainActor resolver")
                let probeA = PR4CanonicalInvocationProbe()
                let probeB = PR4CanonicalInvocationProbe()
                var endpointB: PersistentMCPTestEndpoint?
                var taskA: Task<PersistentMCPTestRPCResponse, Error>?
                var taskB: Task<PersistentMCPTestRPCResponse, Error>?
                var pendingError: Error?

                @MainActor
                func cleanup() async throws {
                    fixture.contextA.window.mcpServer.setBeforeDomainReadContextResolutionForTesting(nil)
                    fixture.contextB.window.mcpServer.setBeforeDomainReadContextResolutionForTesting(nil)
                    await gateA.release()
                    await gateB.release()
                    taskA?.cancel()
                    taskB?.cancel()
                    if let taskA { _ = try? await taskA.value }
                    if let taskB { _ = try? await taskB.value }
                    MCPLifecycleDiagnostics.shared.endCapture(connectionID: endpointA.connectionID)
                    if let endpointB {
                        MCPLifecycleDiagnostics.shared.endCapture(connectionID: endpointB.connectionID)
                        await manager.clearClientConnectionPolicy(for: endpointB.clientName)
                        await Self.cleanupEndpoint(endpointB, manager: manager)
                    }
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }

                do {
                    let sibling = try await PersistentMCPTestEndpoint.make(
                        label: "pr4-context-inverse-b", networkManager: manager
                    )
                    endpointB = sibling
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: endpointA, context: fixture.contextA)
                    try await Self.prepareCanonicalReadFixture(fixture, endpoint: sibling, context: fixture.contextB)
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: endpointA.connectionID)
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: sibling.connectionID)
                    let authorityA = try XCTUnwrap(
                        fixture.contextA.window.mcpServer.runRouteBindings.tabContextByConnectionID[endpointA.connectionID]?.frozenFileToolAuthority
                    )
                    let authorityB = try XCTUnwrap(
                        fixture.contextB.window.mcpServer.runRouteBindings.tabContextByConnectionID[sibling.connectionID]?.frozenFileToolAuthority
                    )
                    let rootsA = await fixture.contextA.window.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                    let rootsB = await fixture.contextB.window.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                    XCTAssertEqual(authorityA.canonicalRoots, Set(rootsA))
                    XCTAssertEqual(authorityB.canonicalRoots, Set(rootsB))
                    XCTAssertFalse(authorityA.canonicalRoots.isEmpty)
                    XCTAssertFalse(authorityB.canonicalRoots.isEmpty)
                    XCTAssertTrue(authorityA.canonicalRoots.isDisjoint(with: authorityB.canonicalRoots))
                    fixture.contextA.window.mcpServer.setBeforeDomainReadContextResolutionForTesting { packet in
                        // Resolver entry follows manager -> DomainHost -> materialized
                        // binding -> runTool start gate/context restoration. Unlike the
                        // worktree-cache hook, it also reaches frozen-authority reads.
                        MainActor.assertIsolated()
                        Self.assertCanonicalPacket(packet, endpoint: endpointA, context: fixture.contextA)
                        probeA.capture(toolName: MCPWindowToolName.readFile, windowID: fixture.contextA.window.windowID)
                        await Self.assertCanonicalReadAuthority(authorityA, packet: packet, context: fixture.contextA)
                        enteredA.fulfill()
                        await gateA.enterAndWait()
                        probeA.capture(toolName: MCPWindowToolName.readFile, windowID: fixture.contextA.window.windowID)
                        if let resumed = probeA.packets().last { Self.assertSameCanonicalPacket(packet, resumed) }
                        await Self.assertCanonicalReadAuthority(authorityA, packet: packet, context: fixture.contextA)
                    }
                    fixture.contextB.window.mcpServer.setBeforeDomainReadContextResolutionForTesting { packet in
                        MainActor.assertIsolated()
                        Self.assertCanonicalPacket(packet, endpoint: sibling, context: fixture.contextB)
                        probeB.capture(toolName: MCPWindowToolName.readFile, windowID: fixture.contextB.window.windowID)
                        await Self.assertCanonicalReadAuthority(authorityB, packet: packet, context: fixture.contextB)
                        enteredB.fulfill()
                        await gateB.enterAndWait()
                        probeB.capture(toolName: MCPWindowToolName.readFile, windowID: fixture.contextB.window.windowID)
                        if let resumed = probeB.packets().last { Self.assertSameCanonicalPacket(packet, resumed) }
                        await Self.assertCanonicalReadAuthority(authorityB, packet: packet, context: fixture.contextB)
                    }
                    let activeA = Task {
                        try await endpointA.callTool(name: MCPWindowToolName.readFile, arguments: [
                            "path": fixture.contextA.fileURL.path,
                            "context_id": fixture.contextA.tabID.uuidString
                        ])
                    }
                    taskA = activeA
                    await fulfillment(of: [enteredA], timeout: 5)
                    let activeB = Task {
                        try await sibling.callTool(name: MCPWindowToolName.readFile, arguments: [
                            "path": fixture.contextB.fileURL.path,
                            "context_id": fixture.contextB.tabID.uuidString
                        ])
                    }
                    taskB = activeB
                    await fulfillment(of: [enteredB], timeout: 5)
                    XCTAssertTrue(probeA.failures().isEmpty)
                    XCTAssertTrue(probeB.failures().isEmpty)
                    let beforeA = try XCTUnwrap(probeA.packets().first)
                    let beforeB = try XCTUnwrap(probeB.packets().first)
                    Self.assertCanonicalPacket(beforeA, endpoint: endpointA, context: fixture.contextA)
                    Self.assertCanonicalPacket(beforeB, endpoint: sibling, context: fixture.contextB)
                    XCTAssertNotEqual(beforeA.invocationID, beforeB.invocationID)
                    XCTAssertNotEqual(beforeA.dispatchAuthorization?.connectionIdentity, beforeB.dispatchAuthorization?.connectionIdentity)

                    // Resume a checked continuation in the opposite order to request
                    // entry. B must settle while A still owns its original context.
                    await gateB.release()
                    let responseB = try await activeB.value
                    taskB = nil
                    let textB = try Self.toolResultText(responseB)
                    XCTAssertTrue(textB.contains(fixture.contextB.sentinel), textB)
                    XCTAssertFalse(textB.contains(fixture.contextA.sentinel), textB)
                    let aStillActive = await manager.hasInFlightCalls(for: endpointA.connectionID)
                    XCTAssertTrue(aStillActive)
                    XCTAssertEqual(probeA.packets().count, 1)
                    XCTAssertEqual(beforeB.requestID, .number(Int64(responseB.id)))
                    XCTAssertEqual(
                        MCPLifecycleDiagnostics.shared.snapshot(connectionID: sibling.connectionID).map(\.phase),
                        [.requestEntered, .providerEntered, .providerReturning, .handlerReturning]
                    )
                    await gateA.release()
                    let responseA = try await activeA.value
                    taskA = nil
                    let textA = try Self.toolResultText(responseA)
                    XCTAssertTrue(textA.contains(fixture.contextA.sentinel), textA)
                    XCTAssertFalse(textA.contains(fixture.contextB.sentinel), textA)
                    XCTAssertEqual(beforeA.requestID, .number(Int64(responseA.id)))
                    for (probe, endpoint, context) in [
                        (probeA, endpointA, fixture.contextA), (probeB, sibling, fixture.contextB)
                    ] {
                        XCTAssertTrue(probe.failures().isEmpty)
                        let packets = probe.packets()
                        XCTAssertEqual(packets.count, 2)
                        let before = try XCTUnwrap(packets.first)
                        let after = try XCTUnwrap(packets.last)
                        Self.assertCanonicalPacket(after, endpoint: endpoint, context: context)
                        Self.assertSameCanonicalPacket(before, after)
                        let lifecycle = MCPLifecycleDiagnostics.shared.snapshot(connectionID: endpoint.connectionID)
                        XCTAssertEqual(Set(lifecycle.map(\.invocationID)), [before.invocationID])
                        XCTAssertEqual(lifecycle.map(\.phase), [.requestEntered, .providerEntered, .providerReturning, .handlerReturning])
                    }
                } catch {
                    pendingError = error
                }
                do { try await cleanup() } catch {
                    if pendingError == nil { pendingError = error }
                }
                if let pendingError { throw pendingError }
            }
        }

        private static func assertCanonicalReadAuthority(
            _ expected: MCPFrozenFileToolAuthority,
            packet: ToolInvocationContext,
            context: PersistentMCPTestContext,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            do {
                let connectionID = try XCTUnwrap(packet.connectionID, file: file, line: line)
                let bound = try XCTUnwrap(
                    context.window.mcpServer.runRouteBindings.tabContextByConnectionID[connectionID]?.frozenFileToolAuthority,
                    file: file, line: line
                )
                XCTAssertTrue(bound.hasSameRoutingAuthority(as: expected), file: file, line: line)
                // Exercise the existing frozen-authority consumer with the captured
                // packet metadata; no cache-miss path or synthetic local scope.
                let consumed = try await context.window.mcpServer.requiredFileToolLookupContext(route: context.window.mcpServer.routeResources, from: packet.metadata)
                XCTAssertTrue(consumed.hasSameRoutingAuthority(as: expected), file: file, line: line)
                XCTAssertEqual(consumed.rootCatalogSnapshot, expected.rootCatalogSnapshot, file: file, line: line)
                XCTAssertEqual(consumed.canonicalRoots, expected.canonicalRoots, file: file, line: line)
                XCTAssertEqual(consumed.sourceIdentity, expected.sourceIdentity, file: file, line: line)
            } catch {
                XCTFail("Canonical read lost its bound frozen authority: \(error)", file: file, line: line)
            }
        }

        private static func assertCanonicalPacket(
            _ packet: ToolInvocationContext,
            endpoint: PersistentMCPTestEndpoint,
            context: PersistentMCPTestContext,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            switch packet.origin {
            case .network: break
            case .trustedLocal: XCTFail("Canonical socket dispatch must never manufacture trusted-local authority", file: file, line: line)
            }
            XCTAssertEqual(packet.toolName, MCPWindowToolName.readFile, file: file, line: line)
            XCTAssertEqual(packet.connectionID, endpoint.connectionID, file: file, line: line)
            XCTAssertEqual(packet.metadata.clientName, endpoint.clientName, file: file, line: line)
            XCTAssertEqual(packet.metadata.runPurpose, .unknown, file: file, line: line)
            XCTAssertEqual(packet.metadata.windowID, context.window.windowID, file: file, line: line)
            XCTAssertEqual(packet.metadata.invocationID, packet.invocationID, file: file, line: line)
            XCTAssertEqual(packet.metadata.requestID, packet.requestID, file: file, line: line)
            XCTAssertNotNil(packet.requestID, file: file, line: line)
            XCTAssertEqual(packet.metadata.tabContextHint, MCPTabContextHint(
                tabID: context.tabID, workspaceID: context.workspaceID, windowID: context.window.windowID
            ), file: file, line: line)
            XCTAssertEqual(packet.dispatchAuthorization?.connectionID, endpoint.connectionID, file: file, line: line)
            XCTAssertEqual(packet.dispatchAuthorization?.windowIdentity?.windowID, context.window.windowID, file: file, line: line)
            XCTAssertEqual(packet.dispatchAuthorization?.windowIdentity?.windowStateIdentity, ObjectIdentifier(context.window), file: file, line: line)
            XCTAssertEqual(packet.dispatchAuthorization?.windowIdentity?.serverViewModelIdentity, ObjectIdentifier(context.window.mcpServer), file: file, line: line)
        }

        private static func assertSameCanonicalPacket(
            _ before: ToolInvocationContext,
            _ after: ToolInvocationContext,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertEqual(before.invocationID, after.invocationID, file: file, line: line)
            XCTAssertEqual(before.requestID, after.requestID, file: file, line: line)
            XCTAssertEqual(before.toolName, after.toolName, file: file, line: line)
            XCTAssertEqual(before.metadata.connectionID, after.metadata.connectionID, file: file, line: line)
            XCTAssertEqual(before.metadata.clientName, after.metadata.clientName, file: file, line: line)
            XCTAssertEqual(before.metadata.windowID, after.metadata.windowID, file: file, line: line)
            XCTAssertEqual(before.metadata.runPurpose, after.metadata.runPurpose, file: file, line: line)
            XCTAssertEqual(before.metadata.invocationID, after.metadata.invocationID, file: file, line: line)
            XCTAssertEqual(before.metadata.requestID, after.metadata.requestID, file: file, line: line)
            XCTAssertEqual(before.metadata.tabContextHint, after.metadata.tabContextHint, file: file, line: line)
            XCTAssertEqual(before.metadata.explicitWindowRoutingHint, after.metadata.explicitWindowRoutingHint, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.connectionID, after.dispatchAuthorization?.connectionID, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.connectionIdentity, after.dispatchAuthorization?.connectionIdentity, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.windowIdentity?.windowID, after.dispatchAuthorization?.windowIdentity?.windowID, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.windowIdentity?.windowStateIdentity, after.dispatchAuthorization?.windowIdentity?.windowStateIdentity, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.windowIdentity?.serverViewModelIdentity, after.dispatchAuthorization?.windowIdentity?.serverViewModelIdentity, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.lifecycleGeneration, after.dispatchAuthorization?.lifecycleGeneration, file: file, line: line)
            XCTAssertEqual(before.dispatchAuthorization?.windowIdentity?.catalogRegistrationHandle, after.dispatchAuthorization?.windowIdentity?.catalogRegistrationHandle, file: file, line: line)
        }

        func testCancellationBeforeCanonicalProviderEntryPreservesParkedSiblingAndConnection() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let endpoint = try fixture.endpointA()
                let admissionGate = MCPExecutionIgnoringCancellationGate()
                let siblingGate = MCPExecutionIgnoringCancellationGate()
                let admitted = expectation(description: "cancelled request owns its admission permit")
                let siblingParked = expectation(description: "canonical sibling read reached formatting")
                var siblingEndpoint: PersistentMCPTestEndpoint?
                var cancelledTask: Task<PersistentMCPTestRPCResponse, Error>?
                var siblingTask: Task<PersistentMCPTestRPCResponse, Error>?
                var pendingError: Error?

                @MainActor
                func cleanup() async throws {
                    await manager.debugSetAfterConnectionCallPermitAcquiredForTesting(nil)
                    await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                    await admissionGate.release()
                    await siblingGate.release()
                    if let cancelledTask {
                        cancelledTask.cancel()
                        _ = try? await cancelledTask.value
                    }
                    if let siblingTask {
                        siblingTask.cancel()
                        _ = try? await siblingTask.value
                    }
                    MCPLifecycleDiagnostics.shared.endCapture(connectionID: endpoint.connectionID)
                    if let siblingEndpoint {
                        MCPLifecycleDiagnostics.shared.endCapture(connectionID: siblingEndpoint.connectionID)
                        await manager.clearClientConnectionPolicy(for: siblingEndpoint.clientName)
                        await Self.cleanupEndpoint(siblingEndpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }

                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let sibling = try await PersistentMCPTestEndpoint.make(
                        label: "pr4-pre-entry-sibling",
                        networkManager: manager
                    )
                    siblingEndpoint = sibling
                    try await Self.prepareCanonicalReadFixture(
                        fixture, endpoint: sibling, context: fixture.contextB
                    )
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: endpoint.connectionID)
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: sibling.connectionID)
                    await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, toolName in
                        guard connectionID == sibling.connectionID,
                              toolName == MCPWindowToolName.readFile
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
                    let siblingPhasesBeforeCancellation = MCPLifecycleDiagnostics.shared
                        .snapshot(connectionID: sibling.connectionID).map(\.phase)
                    XCTAssertEqual(siblingPhasesBeforeCancellation, [.requestEntered, .providerEntered, .providerReturning])
                    await manager.debugSetAfterConnectionCallPermitAcquiredForTesting { connectionID in
                        guard connectionID == endpoint.connectionID else { return }
                        admitted.fulfill()
                        await admissionGate.enterAndWait()
                        // Cancel the real request owner after permit acquisition but before
                        // canonical host/provider entry, not merely the test client's waiter.
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    let activeCancelled = Task {
                        try await endpoint.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path, "_rawJSON": true]
                        )
                    }
                    cancelledTask = activeCancelled
                    await fulfillment(of: [admitted], timeout: 5)
                    await admissionGate.release()
                    let cancelledResponse = try await activeCancelled.value
                    cancelledTask = nil
                    let payload = try Self.toolResultObject(cancelledResponse)
                    XCTAssertEqual(payload["code"] as? String, "tool_execution_connection_terminal")
                    let cancelledPhases = MCPLifecycleDiagnostics.shared
                        .snapshot(connectionID: endpoint.connectionID).map(\.phase)
                    XCTAssertEqual(cancelledPhases, [.requestEntered, .handlerReturning])
                    let siblingStillActive = await manager.hasInFlightCalls(for: sibling.connectionID)
                    XCTAssertTrue(siblingStillActive)
                    XCTAssertEqual(
                        MCPLifecycleDiagnostics.shared.snapshot(connectionID: sibling.connectionID).map(\.phase),
                        siblingPhasesBeforeCancellation
                    )

                    await manager.debugSetAfterConnectionCallPermitAcquiredForTesting(nil)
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
                    let followUp = try await endpoint.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": fixture.contextA.fileURL.path]
                    )
                    let followUpText = try Self.toolResultText(followUp)
                    XCTAssertTrue(followUpText.contains(fixture.contextA.sentinel), followUpText)
                    XCTAssertFalse(followUpText.contains(fixture.contextB.sentinel), followUpText)
                } catch {
                    pendingError = error
                }
                do { try await cleanup() } catch {
                    if pendingError == nil { pendingError = error }
                }
                if let pendingError { throw pendingError }
            }
        }

        func testQueuedSessionAdminScopeRequestsUseExactPolicyAdmission() async throws {
            for change in QueuedSessionAdminPolicyChange.scopeRequestCases {
                try await assertQueuedSessionAdminPolicy(change, rename: false)
            }
        }

        func testQueuedSessionAdminRenamePreservesPolicyAndScopeAuthority() async throws {
            for change in [QueuedSessionAdminPolicyChange.unchanged, .restricted, .scopeRevoked, .policyChangedAfterProvider] {
                try await assertQueuedSessionAdminPolicy(change, rename: true)
            }
        }

        private enum QueuedSessionAdminPolicyChange: String {
            case unchanged, rehydrated, restricted, explore, restrictionABA, seededPolicyChange, unrelated, removed, scopeRevoked, policyChangedAfterProvider

            static let scopeRequestCases: [Self] = [
                .unchanged, .rehydrated, .restricted, .explore, .restrictionABA, .seededPolicyChange, .unrelated, .removed
            ]

            var rejectsPolicy: Bool {
                self == .restricted || self == .explore || self == .restrictionABA || self == .seededPolicyChange
            }
        }

        @MainActor
        private struct QueuedSessionAdminAgent {
            let context: PersistentMCPTestContext
            let endpoint: PersistentMCPTestEndpoint
            let host: AgentSessionRuntimeHost
            let runID: UUID
            let sessionID: UUID
            let originalName: String
        }

        private func assertQueuedSessionAdminPolicy(
            _ change: QueuedSessionAdminPolicyChange,
            rename: Bool
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
                let gate = MCPQueuedPolicyAdmissionGate()
                var agents: [QueuedSessionAdminAgent] = []
                var pendingCall: Task<PersistentMCPTestRPCResponse, Error>?
                var removalTask: Task<Void, Never>?
                var failure: Error?

                @MainActor
                func cleanup() async throws {
                    await manager.debugSetAfterConnectionCallPermitAcquiredForTesting(nil)
                    await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                    await gate.release()
                    pendingCall?.cancel()
                    if let pendingCall { _ = try? await pendingCall.value }
                    await removalTask?.value
                    for agent in agents {
                        MCPLifecycleDiagnostics.shared.endCapture(connectionID: agent.endpoint.connectionID)
                        for request in scopes.pendingRequests(forTab: agent.context.tabID, sessionID: agent.sessionID) {
                            _ = scopes.withdrawRequest(id: request.id, requesterSessionID: agent.sessionID)
                        }
                        scopes.revokeAll(involving: agent.sessionID)
                        await manager.clearClientConnectionPolicy(
                            for: agent.endpoint.clientName, windowID: agent.host.routeID, runID: agent.runID
                        )
                        await Self.cleanupEndpoint(agent.endpoint, manager: manager)
                        await manager.cleanupRunRoutingState(for: agent.runID, windowID: agent.host.routeID)
                    }
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                }

                do {
                    let a = try await Self.prepareQueuedSessionAdminAgent(fixture, context: fixture.contextA)
                    agents.append(a)
                    let b = try await Self.prepareQueuedSessionAdminAgent(fixture, context: fixture.contextB)
                    agents.append(b)
                    XCTAssertTrue(scopes.pendingRequests(forTab: a.context.tabID, sessionID: a.sessionID).isEmpty)
                    XCTAssertFalse(scopes.hasLiveScope(grantedTo: a.sessionID))
                    var scopeID: UUID?
                    if rename {
                        // Cross the real service for the request, then the real card's explicit
                        // presentation check for approval. The test never invents an authority lease.
                        let requested = try await Self.toolResultObject(a.endpoint.callTool(
                            name: MCPWindowToolName.sessionAdmin,
                            arguments: Self.queuedScopeRequestArguments(a, key: "approval-\(UUID())")
                        ))
                        XCTAssertEqual(requested["result"] as? String, "pending_user_approval")
                        let requestID = try XCTUnwrap((requested["request_id"] as? String).flatMap(UUID.init(uuidString:)))
                        let grant = try scopes.approve(
                            requestID: requestID, presentedWindowID: a.context.window.windowID,
                            presentedTabID: a.context.tabID, presentedSessionID: a.sessionID,
                            capabilities: [.observe, .organize]
                        ).get()
                        scopeID = grant.id
                    }
                    var arguments = Self.queuedScopeRequestArguments(a, key: "queued-\(UUID())")
                    if rename {
                        arguments = try [
                            "op": "rename", "session_id": a.sessionID.uuidString,
                            "scope_id": XCTUnwrap(scopeID).uuidString,
                            "name": "Renamed by admitted policy", "idempotency_key": "rename-\(UUID())",
                            "_rawJSON": true
                        ]
                    }
                    let callArguments = arguments
                    let entered = expectation(description: "\(change.rawValue) reached its exact policy-change boundary")
                    let removalStarted = change == .removed
                        ? expectation(description: "Exact connection removal crossed its terminal fence") : nil
                    MCPLifecycleDiagnostics.shared.beginCapture(connectionID: a.endpoint.connectionID) { event in
                        if event.phase == .removalStarted { removalStarted?.fulfill() }
                    }
                    if change == .policyChangedAfterProvider {
                        await manager.debugSetBeforeToolResultFormattingForTesting { connectionID, toolName in
                            guard connectionID == a.endpoint.connectionID, toolName == MCPWindowToolName.sessionAdmin else { return }
                            await gate.hold { entered.fulfill() }
                        }
                    } else {
                        await manager.debugSetAfterConnectionCallPermitAcquiredForTesting { connectionID in
                            guard connectionID == a.endpoint.connectionID else { return }
                            await gate.hold { entered.fulfill() }
                        }
                    }
                    let call = Task {
                        try await a.endpoint.callTool(name: MCPWindowToolName.sessionAdmin, arguments: callArguments)
                    }
                    pendingCall = call
                    await fulfillment(of: [entered], timeout: 5)
                    // Fail before changing policy if the intended queue boundary was not reached.
                    let held = await gate.isHolding
                    XCTAssertTrue(held, change.rawValue)
                    guard held else { throw MCPQueuedPolicyFixtureError.admissionNotReached }
                    XCTAssertEqual(
                        MCPLifecycleDiagnostics.shared.snapshot(connectionID: a.endpoint.connectionID)
                            .contains { $0.phase == .providerEntered },
                        change == .policyChangedAfterProvider,
                        change.rawValue
                    )

                    if change == .policyChangedAfterProvider {
                        XCTAssertEqual(a.context.window.workspaceManager.activeWorkspace?.composeTabs.first {
                            $0.id == a.context.tabID
                        }?.name, "Renamed by admitted policy", "The receipt control changes policy only after the real effect")
                    }
                    switch change {
                    case .unchanged:
                        break
                    case .rehydrated:
                        let restored = await manager.rehydrateRunTabContextForConnectionIfPossible(a.endpoint.connectionID)
                        XCTAssertTrue(restored, "The positive control must execute the real cached policy rehydration path")
                    case .restricted, .restrictionABA, .policyChangedAfterProvider:
                        await Self.renewQueuedSessionAdminPolicy(a, restricted: true)
                        let withdrawn = await manager.debugRunPolicyState(for: a.runID)
                        XCTAssertTrue(try XCTUnwrap(withdrawn).restrictedTools.contains(MCPWindowToolName.sessionAdmin))
                        if change == .restrictionABA {
                            await Self.renewQueuedSessionAdminPolicy(a)
                            let restored = await manager.debugRunPolicyState(for: a.runID)
                            XCTAssertFalse(try XCTUnwrap(restored).restrictedTools.contains(MCPWindowToolName.sessionAdmin))
                        }
                    case .explore:
                        await Self.renewQueuedSessionAdminPolicy(a, explore: true)
                        let current = await manager.debugEffectivePolicyState(for: a.endpoint.connectionID)
                        XCTAssertEqual(current.taskLabelKind, .explore)
                    case .seededPolicyChange:
                        let sampled = await manager.debugRunPolicyState(for: a.runID)
                        let cached = try XCTUnwrap(sampled)
                        // Existing seed owner defaults allowsAgentExternalControlTools to false.
                        // This changes semantic run policy without reinstalling or advancing the
                        // run routing generation; all visible routing and tool sets stay the same.
                        await manager.debugSeedRunPolicyState(
                            runID: a.runID, windowID: cached.windowID, workspaceID: cached.workspaceID,
                            tabID: a.context.tabID, restrictedTools: cached.restrictedTools,
                            additionalTools: cached.additionalTools, purpose: cached.purpose
                        )
                    case .unrelated:
                        await Self.renewQueuedSessionAdminPolicy(b, restricted: true)
                        let changedB = await manager.debugRunPolicyState(for: b.runID)
                        let unchangedA = await manager.debugRunPolicyState(for: a.runID)
                        XCTAssertTrue(try XCTUnwrap(changedB).restrictedTools.contains(MCPWindowToolName.sessionAdmin))
                        XCTAssertFalse(try XCTUnwrap(unchangedA).restrictedTools.contains(MCPWindowToolName.sessionAdmin))
                    case .removed:
                        removalTask = Task { await manager.debugRemoveConnection(a.endpoint.connectionID) }
                        try await fulfillment(of: [XCTUnwrap(removalStarted)], timeout: 5)
                    case .scopeRevoked:
                        try scopes.revoke(scopeID: XCTUnwrap(scopeID))
                        XCTAssertFalse(scopes.hasLiveScope(grantedTo: a.sessionID))
                    }
                    if change != .removed {
                        XCTAssertEqual(a.host.route.runRouteBindings.connectionIDByRunID[a.runID], a.endpoint.connectionID)
                        let current = await manager.debugRunPolicyState(for: a.runID)
                        XCTAssertEqual(try XCTUnwrap(current).purpose, .agentModeRun)
                    }
                    await gate.release()
                    if change == .removed {
                        // Removal closes the actual socket. It need not deliver a tool result.
                        do {
                            let response = try await call.value
                            let object = try Self.toolResultObject(response)
                            XCTAssertEqual(object["code"] as? String, "tool_execution_connection_terminal")
                        } catch PersistentMCPTestSocketClient.ClientError.closed {
                            // Exact connection teardown is the expected alternative.
                        }
                    } else {
                        let response = try await call.value
                        if change.rejectsPolicy {
                            let object = try Self.toolResultObject(response)
                            XCTAssertEqual(object["code"] as? String, "tool_execution_policy_changed", change.rawValue)
                        } else if change == .scopeRevoked {
                            // Revocation remains a domain denial even though MCP policy is unchanged.
                            let object = try Self.toolResultObject(response)
                            XCTAssertEqual(object["result"] as? String, "denied", response.rawJSON)
                            XCTAssertEqual(object["code"] as? String, "scope_revoked", response.rawJSON)
                        } else {
                            let object = try Self.toolResultObject(response)
                            XCTAssertEqual(object["result"] as? String, rename ? "applied" : "pending_user_approval", change.rawValue)
                            if rename {
                                XCTAssertEqual(object["changed_count"] as? Int, 1)
                            } else {
                                let requestID = try XCTUnwrap((object["request_id"] as? String).flatMap(UUID.init(uuidString:)))
                                XCTAssertEqual(scopes.pendingRequests(forTab: a.context.tabID, sessionID: a.sessionID).map(\.id), [requestID])
                            }
                        }
                    }
                    pendingCall = nil
                    let enteredProvider = MCPLifecycleDiagnostics.shared.snapshot(connectionID: a.endpoint.connectionID)
                        .filter { $0.phase == .providerEntered }
                    XCTAssertEqual(enteredProvider.count, change.rejectsPolicy || change == .removed ? 0 : 1, change.rawValue)
                    if rename {
                        let tab = try XCTUnwrap(a.context.window.workspaceManager.activeWorkspace?.composeTabs.first { $0.id == a.context.tabID })
                        XCTAssertEqual(tab.name, change == .unchanged || change == .policyChangedAfterProvider ? "Renamed by admitted policy" : a.originalName, change.rawValue)
                        XCTAssertEqual(tab.activeAgentSessionID, a.sessionID)
                    } else {
                        XCTAssertFalse(scopes.hasLiveScope(grantedTo: a.sessionID), "Discovery never approves a scope")
                        if change.rejectsPolicy || change == .removed {
                            XCTAssertTrue(scopes.pendingRequests(forTab: a.context.tabID, sessionID: a.sessionID).isEmpty, change.rawValue)
                        }
                    }
                    await manager.debugSetAfterConnectionCallPermitAcquiredForTesting(nil)
                    await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                    if rename, change == .unchanged || change == .policyChangedAfterProvider {
                        // This next read tests the unchanged route after the rename, not a
                        // read racing the rename's working-document and durable publications.
                        let workspaceManager = a.context.window.workspaceManager
                        await workspaceManager.debugDrainScheduledSaves()
                        await workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: a.context.workspaceID)
                    }
                    if change != .removed {
                        let read = try await a.endpoint.callTool(
                            name: MCPWindowToolName.readFile, arguments: ["path": a.context.fileURL.path]
                        )
                        XCTAssertTrue(
                            try Self.toolResultText(read).contains(a.context.sentinel),
                            "\(change.rawValue): policy changes must preserve this connection's allowed reads: \(read.rawJSON)"
                        )
                        XCTAssertEqual(a.host.route.runRouteBindings.connectionIDByRunID[a.runID], a.endpoint.connectionID)
                    }
                } catch {
                    failure = error
                }
                do { try await cleanup() } catch {
                    if failure == nil { failure = error }
                }
                if let failure { throw failure }
            }
        }

        private static func queuedScopeRequestArguments(_ agent: QueuedSessionAdminAgent, key: String) -> [String: Any] {
            [
                "op": "request_scope", "kind": "workspace", "workspace": agent.context.workspaceID.uuidString,
                "capabilities": ["observe", "organize"], "idempotency_key": key, "_rawJSON": true
            ]
        }

        private static func renewQueuedSessionAdminPolicy(
            _ agent: QueuedSessionAdminAgent, restricted: Bool = false, explore: Bool = false
        ) async {
            // Change the production policy revision without replacing the admitted provider
            // connection. Connection replacement is tested separately by the removal case.
            await ServerNetworkManager.shared.debugSeedRunPolicyState(
                runID: agent.runID, windowID: agent.host.routeID, workspaceID: agent.context.workspaceID,
                tabID: agent.context.tabID, restrictedTools: restricted ? [MCPWindowToolName.sessionAdmin] : [],
                additionalTools: [], purpose: .agentModeRun, taskLabelKind: explore ? .explore : nil,
                allowsAgentExternalControlTools: true
            )
        }

        private static func prepareQueuedSessionAdminAgent(
            _ fixture: PersistentMCPTestFixture, context: PersistentMCPTestContext
        ) async throws -> QueuedSessionAdminAgent {
            let window = context.window
            var configuredWorkspace = try XCTUnwrap(window.workspaceManager.workspace(withID: context.workspaceID))
            let tabIndex = try XCTUnwrap(configuredWorkspace.composeTabs.firstIndex { $0.id == context.tabID })
            let sessionID = UUID()
            configuredWorkspace.composeTabs[tabIndex].activeAgentSessionID = sessionID
            let name = configuredWorkspace.composeTabs[tabIndex].name
            let workspace = try await fixture.commitCanonicalAgentWorkspace(configuredWorkspace, in: context)
            _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: sessionID, workspaceID: workspace.id, composeTabID: context.tabID,
                name: name, agentKind: AgentProviderKind.claudeCode.rawValue, autoEditEnabled: false,
                autoWakeOnOversightUpdates: false
            ), for: workspace)
            try await activateWorkspace(for: context)
            let vm = window.agentModeViewModel
            let session = await vm.ensureSessionReady(tabID: context.tabID, expectedWorkspaceID: workspace.id)
            let host = vm.runtimeHost
            _ = try XCTUnwrap(host.workspaceActivation)
            XCTAssertEqual(session.activeAgentSessionID, sessionID)
            XCTAssertTrue(session.permitsBoundOperationAndSave)
            XCTAssertEqual(vm.mcpSpawnParentSessionID(sourceTabID: context.tabID), sessionID)
            let runID = UUID()
            session.installRunID(runID)
            _ = session.beginRunAttempt(source: "queued policy fixture")
            session.runState = .running
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let clientName = "queued-policy-\(UUID())"
            let receipt = await fixture.networkManager.installClientConnectionPolicy(
                for: clientName, windowID: host.routeID, restrictedTools: [],
                reason: "Queued session administration fixture", ttl: 60,
                tabID: context.tabID, runID: runID, additionalTools: [], purpose: .agentModeRun,
                allowsAgentExternalControlTools: true,
                routingOwner: host.route, originatingContextSource: host.originatingContextSource
            )
            _ = try XCTUnwrap(receipt)
            let endpoint = try await PersistentMCPTestEndpoint.make(
                label: "queued-policy", networkManager: fixture.networkManager, clientName: clientName,
                requiredToolNames: [MCPWindowToolName.sessionAdmin, MCPWindowToolName.readFile]
            )
            XCTAssertEqual(host.route.runRouteBindings.connectionIDByRunID[runID], endpoint.connectionID)
            let resolved = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: context.tabID)
            XCTAssertEqual(resolved.sessionID, sessionID)
            // Scope admission needs owner-valid placement, not the sidebar's UI restore join.
            let placementReady = await waitUntil {
                OpenWindowsDelegationProvenanceSource().placement(for: sessionID)?.workspaceID == context.workspaceID
            }
            XCTAssertTrue(placementReady, "Restored fixture placement must be published by the real workspace index")
            return QueuedSessionAdminAgent(context: context, endpoint: endpoint, host: host, runID: runID, sessionID: sessionID, originalName: name)
        }

        func testAntigravityWarmLinkJoinsOnlyOriginatingCleanup() async throws {
            try await exerciseWarmLease(overlap: true)
        }

        func testAntigravityWarmLinkReleasesGlobalGateBeforePolicyCommit() async throws {
            try await exerciseWarmLease(overlap: false)
        }

        func testAntigravityWarmLinkCancellationOverridesInFlightCompletion() async throws {
            try await exerciseWarmLease(overlap: false, cancelDuringClear: true)
        }

        private func exerciseWarmLease(overlap: Bool, cancelDuringClear: Bool = false) async throws {
            try await withReadyRunCatalogAgent(antigravityVerification: true) { manager, agent, receipt, first in
                let owner = agent.host.route
                let session = try XCTUnwrap(agent.host.scope.sessions[agent.context.tabID])
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "warm lease origin"))
                let hold = MCPExecutionIgnoringCancellationGate()
                let joined = MCPProviderEntryCounter()
                let finished = MCPProviderEntryCounter()
                defer {
                    owner.test_beforeConsumeRoutingCleanup = nil
                    owner.test_onDeferredCleanupJoin = nil
                }
                if overlap {
                    owner.test_beforeConsumeRoutingCleanup = { candidate in
                        if candidate == receipt { await hold.enterAndWait() }
                    }
                    owner.test_onDeferredCleanupJoin = { _ = joined.increment() }
                }
                let cleanup = Task { await manager.cleanupRunRoutingState(ownedBy: receipt, completedDeferredTurn: true) }
                if overlap {
                    let paused = await Self.waitUntil { await hold.enteredCount() == 1 }
                    guard paused else {
                        await hold.release()
                        await cleanup.value
                        return XCTFail("Origin did not reach route cleanup")
                    }
                } else {
                    await cleanup.value
                    if !cancelDuringClear { await manager.debugSuspendNextPendingPolicyCommit() }
                }
                _ = session.beginRunAttempt(source: "warm lease successor")
                session.runState = .running
                let gateID = UUID()
                let lease = MCPBootstrapLease(
                    spec: .init(
                        runID: agent.runID, gateID: gateID, windowID: agent.host.routeID,
                        tabID: agent.context.tabID, clientName: agent.endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: owner, originatingContextSource: agent.host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: receipt, pid: getpid()) }
                )
                let acquire = Task {
                    defer { _ = finished.increment() }
                    return await lease.acquire()
                }
                if overlap {
                    let reached = await Self.waitUntil { joined.value > 0 || finished.value > 0 }
                    XCTAssertTrue(reached)
                    XCTAssertEqual(finished.value, 0, "The successor bypassed origin cleanup")
                    await hold.release()
                    await cleanup.value
                } else if !cancelDuringClear {
                    let paused = await Self.waitUntil { await manager.debugIsPendingPolicyCommitSuspended() }
                    XCTAssertTrue(paused)
                    let independent = UUID()
                    let other = await HeadlessAgentConnectionGate.shared.acquireWithDiagnostics(independent, deadline: .milliseconds(250))
                    XCTAssertTrue(other.acquired, "A suspended policy held the global gate")
                    if other.acquired { _ = await HeadlessAgentConnectionGate.completeIfActiveWithDiagnostics(independent) }
                    await manager.debugResumePendingPolicyCommit()
                }
                let acquired = await acquire.value
                let route = await manager.authoritativeRunCatalogRouteToken(for: agent.runID)
                XCTAssertTrue(acquired)
                XCTAssertEqual(route?.hasSameClientIncarnation(as: first), true)
                if cancelDuringClear {
                    owner.test_beforeConsumeRoutingCleanup = { _ in await hold.enterAndWait() }
                    let completing = Task { await lease.cleanupDeferredRouting(completedTurn: true) }
                    let entered = await Self.waitUntil { await hold.enteredCount() == 1 }
                    let captured = await manager.deferredTransports[agent.runID] != nil
                    XCTAssertTrue(entered && captured)
                    let cancelling = Task { await lease.cancelAndCleanup() }
                    let revoked = await Self.waitUntil { await manager.deferredTransports[agent.runID] == nil }
                    await hold.release()
                    await completing.value
                    await cancelling.value
                    XCTAssertTrue(revoked)
                    let remaining = await manager.deferredTransports[agent.runID] != nil
                    XCTAssertFalse(remaining)
                } else {
                    await lease.cancelAndCleanup()
                }
            }
        }

        func testAntigravityWarmLinkUsesFreshPolicyOnOriginalSocket() async throws {
            try await checkWarmLink(.verified)
        }

        func testAntigravityWarmLinkDoesNotReuseCompletedTurnTicket() async throws {
            try await checkWarmLink(.verified, ticketOnOriginalSocket: true)
        }

        func testAntigravityWarmLinkRejectsUnverifiedHelper() async throws {
            try await checkWarmLink(.unverified)
        }

        func testAntigravityWarmLinkRejectsChangedProcess() async throws {
            try await checkWarmLink(.changedProcess)
        }

        func testAntigravityWarmLinkRejectsRetiredController() async throws {
            try await checkWarmLink(.retired)
        }

        func testAntigravityWarmLinkRejectsRevokedPIDAtCommit() async throws {
            try await checkWarmLink(.revokedPID)
        }

        func testAntigravityWarmLinkRejectsChangedRole() async throws {
            try await checkWarmLink(.changedRole)
        }

        func testAntigravityWarmLinkRejectsReplacementWriterAtSameEndpoint() async throws {
            try await checkWarmLink(.changedWriter)
        }

        func testAntigravityWarmLinkRejectsFailedTurn() async throws {
            try await checkWarmLink(.failedTurn)
        }

        func testAntigravityWarmLinkTabCleanupFencesSuspendedCapture() async throws {
            try await checkTabCleanupDuringCapture(closeOrigin: true)
        }

        func testAntigravityWarmLinkOtherTabAndWindowPreserveSuspendedCapture() async throws {
            try await checkTabCleanupDuringCapture(closeOrigin: false)
        }

        private func checkTabCleanupDuringCapture(closeOrigin: Bool) async throws {
            try await withReadyRunCatalogAgent(antigravityVerification: true) { manager, agent, receipt, first in
                let owner = agent.host.route
                let endpoint = first.observerEndpoint
                let session = try XCTUnwrap(agent.host.scope.sessions[endpoint.tabID])
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "tab cleanup during capture"))
                let hold = MCPExecutionIgnoringCancellationGate()
                owner.test_beforeDeferredTransportPublication = { candidate in
                    if candidate == receipt { await hold.enterAndWait() }
                }
                defer { owner.test_beforeDeferredTransportPublication = nil }
                let cleanup = Task { await manager.cleanupRunRoutingState(ownedBy: receipt, completedDeferredTurn: true) }
                let paused = await Self.waitUntil { await hold.enteredCount() == 1 }
                guard paused else {
                    await hold.release()
                    await cleanup.value
                    return XCTFail("Origin did not capture a verified transport")
                }
                if closeOrigin {
                    await manager.cleanupRunRoutingState(forTabID: endpoint.tabID, windowID: endpoint.windowID)
                } else {
                    await manager.cleanupRunRoutingState(forTabID: UUID(), windowID: endpoint.windowID)
                    await manager.cleanupRunRoutingState(forTabID: endpoint.tabID, windowID: endpoint.windowID &+ 1)
                }
                await hold.release()
                await cleanup.value
                let policyID = await manager.deferredTransports[agent.runID]?.policyID
                XCTAssertEqual(policyID, closeOrigin ? nil : receipt.policyID)
                XCTAssertTrue(receipt.isConsumed)
                XCTAssertNil(owner.runRouteBindings.connectionID(forRunID: agent.runID))
            }
        }

        func testAntigravityWarmLinkTabCleanupDropsCompletedEvidence() async throws {
            try await checkWarmLink(.closedTab)
        }

        private enum WarmLinkCase { case closedTab, verified, unverified, changedProcess, retired, revokedPID, changedRole, changedWriter, failedTurn }

        private func replacingWriter(_ source: @escaping MCPHostRouteResources.ProviderContextSource) -> MCPHostRouteResources.ProviderContextSource {
            { run, tab in
                guard let resolve = source(run, tab) else { return nil }
                return {
                    guard let context = await resolve(), case let .captured(writer) = context.snapshot.modelWriterAtBinding else { return nil }
                    var snapshot = context.snapshot
                    snapshot.modelWriterAtBinding = .captured(.init(
                        scopeID: writer.scopeID, incarnationID: UUID(), workspaceID: writer.workspaceID, restoration: writer.restoration
                    ))
                    return .init(snapshot: snapshot, isCurrent: context.isCurrent, validateCarrier: context.validateCarrier)
                }
            }
        }

        private func checkWarmLink(_ scenario: WarmLinkCase, ticketOnOriginalSocket: Bool = false) async throws {
            try await withReadyRunCatalogAgent(antigravityVerification: scenario != .unverified) { manager, agent, receipt, first in
                let socket = agent.endpoint
                let owner = agent.host.route
                let run = agent.runID
                func callLink() async throws -> String {
                    try await socket.callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "list"]).rawJSON
                }
                // The fixture advertises the tool but grants no link. Only the routed caller reaches consent checking.
                let denial = "requires an active outbound oversight link"
                for _ in 0 ..< 2 {
                    let result = try await callLink()
                    XCTAssertTrue(result.contains(denial), result)
                }
                if ticketOnOriginalSocket {
                    let ticket = try XCTUnwrap(receipt.runBindingTicket)
                    await manager.debugSetBootstrapRunBindingTicketForTesting(ticket, connectionID: socket.connectionID)
                }
                let session = try XCTUnwrap(agent.host.scope.sessions[agent.context.tabID])
                session.runState = scenario == .failedTurn ? .failed : .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "deferred MCP turn ended"))
                await manager.cleanupRunRoutingState(ownedBy: receipt, completedDeferredTurn: scenario != .failedTurn)
                let gap = await manager.authoritativeRunCatalogRouteToken(for: run)
                XCTAssertNil(gap)
                XCTAssertNil(owner.runRouteBindings.connectionID(forRunID: run))
                let idleRun = await manager.debugCachedRunID(for: socket.connectionID)
                XCTAssertNil(idleRun)
                XCTAssertNil(owner.runRouteBindings.tabContextByConnectionID[socket.connectionID])
                if scenario == .retired { await manager.cleanupRunRoutingState(ownedBy: receipt) }
                if scenario == .closedTab { await manager.cleanupRunRoutingState(forTabID: agent.context.tabID, windowID: agent.host.routeID) }
                let idle = try await callLink()
                XCTAssertFalse(idle.contains(denial), idle)
                _ = session.beginRunAttempt(source: "deferred MCP continuation")
                session.runState = .running
                let installed = await manager.installClientConnectionPolicy(
                    for: socket.clientName, windowID: agent.host.routeID, restrictedTools: [],
                    tabID: agent.context.tabID, runID: run, additionalTools: [], purpose: .agentModeRun,
                    allowsAgentExternalControlTools: scenario != .changedRole, requiresExpectedAgentPID: true,
                    routingOwner: owner, originatingContextSource: scenario == .changedWriter
                        ? replacingWriter(agent.host.originatingContextSource) : agent.host.originatingContextSource,
                    reusingProcess: .init(receipt: receipt, pid: scenario == .changedProcess ? 1 : getpid())
                )
                let next = try XCTUnwrap(installed)
                do {
                    if scenario == .revokedPID { await manager.debugSuspendNextPendingPolicyCommit() }
                    let arming = Task {
                        await manager.requireExpectedAgentPIDForPendingPolicy(
                            for: socket.clientName, runID: run, windowID: agent.host.routeID, registration: next
                        )
                    }
                    if scenario == .revokedPID {
                        let suspended = await Self.waitUntil { await manager.debugIsPendingPolicyCommitSuspended() }
                        XCTAssertTrue(suspended)
                        await manager.clearExpectedAgentPID(getpid(), for: socket.clientName, runID: run, registration: next)
                        await manager.debugResumePendingPolicyCommit()
                    }
                    let armed = await arming.value
                    if scenario == .changedWriter || scenario == .revokedPID { XCTAssertFalse(armed) }
                    let expected = scenario == .verified
                    for _ in 0 ..< 3 {
                        let result = try await callLink()
                        XCTAssertEqual(result.contains(denial), expected, result)
                    }
                    let current = await manager.authoritativeRunCatalogRouteToken(for: run)
                    if expected {
                        XCTAssertTrue(armed)
                        XCTAssertTrue(try XCTUnwrap(current).hasSameClientIncarnation(as: first))
                        XCTAssertGreaterThan(next.routingAuthorityGeneration, first.routingAuthorityGeneration)
                        if ticketOnOriginalSocket {
                            let previous = try XCTUnwrap(receipt.runBindingTicket)
                            XCTAssertNotEqual(try XCTUnwrap(next.runBindingTicket), previous)
                            let acceptsOldTicket = await manager.ticketReconnectPolicy(
                                for: socket.clientName, connectionID: socket.connectionID, ticket: previous
                            ) != nil
                            XCTAssertFalse(acceptsOldTicket)
                        }
                    } else {
                        XCTAssertNil(current)
                        XCTAssertNil(owner.runRouteBindings.connectionID(forRunID: run))
                    }
                } catch {
                    await manager.cleanupRunRoutingState(ownedBy: next)
                    throw error
                }
                await manager.cleanupRunRoutingState(ownedBy: next)
            }
        }

        private func withReadyRunCatalogAgent(
            antigravityVerification: Bool? = nil,
            prepareInitialList: (@MainActor @Sendable (ServerNetworkManager, UUID, PersistentMCPTestSocketClient) async throws -> Void)? = nil,
            _ body: (ServerNetworkManager, QueuedSessionAdminAgent, MCPRunRoutingCleanupReceipt, AgentSessionLinkRunCatalogRouteToken) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let wasEnabled = await manager.isEnabledState
                await manager.setEnabled(true)
                var preparedAgent: QueuedSessionAdminAgent?
                var preparedReceipt: MCPRunRoutingCleanupReceipt?
                do {
                    let context = fixture.contextA
                    let window = context.window
                    var configuredWorkspace = try XCTUnwrap(window.workspaceManager.workspace(withID: context.workspaceID))
                    let tabIndex = try XCTUnwrap(configuredWorkspace.composeTabs.firstIndex { $0.id == context.tabID })
                    let sessionID = UUID()
                    configuredWorkspace.composeTabs[tabIndex].activeAgentSessionID = sessionID
                    let name = configuredWorkspace.composeTabs[tabIndex].name
                    let workspace = try await fixture.commitCanonicalAgentWorkspace(configuredWorkspace, in: context)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: context.tabID,
                        name: name, agentKind: (antigravityVerification == nil ? AgentProviderKind.claudeCode : .antigravity).rawValue, autoEditEnabled: false,
                        autoWakeOnOversightUpdates: false
                    ), for: workspace)
                    try await Self.activateWorkspace(for: context)
                    let vm = window.agentModeViewModel
                    let session = await vm.ensureSessionReady(tabID: context.tabID, expectedWorkspaceID: workspace.id)
                    let host = vm.runtimeHost
                    let runID = UUID()
                    session.installRunID(runID)
                    _ = session.beginRunAttempt(source: "run catalog lifecycle fixture")
                    session.runState = .running
                    WindowStatesManager.shared.attachAgentSessionLinkBridge()
                    let clientName = antigravityVerification == nil ? "catalog-lifecycle-\(UUID())" : "antigravity-client"
                    let installedReceipt = await manager.installClientConnectionPolicy(
                        for: clientName, windowID: host.routeID, restrictedTools: [],
                        reason: "Run catalog lifecycle fixture", ttl: 60,
                        tabID: context.tabID, runID: runID, additionalTools: [], purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true, requiresExpectedAgentPID: antigravityVerification != nil,
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource
                    )
                    let receipt = try XCTUnwrap(installedReceipt)
                    preparedReceipt = receipt
                    if antigravityVerification != nil {
                        await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: runID, registration: receipt)
                    }
                    let beforeInitialToolList: (@Sendable (PersistentMCPTestSocketClient) async throws -> Void)?
                    var requiredToolNames: Set<String> = [MCPWindowToolName.sessionAdmin, MCPWindowToolName.readFile]
                    if let prepareInitialList {
                        beforeInitialToolList = { try await prepareInitialList(manager, runID, $0) }
                        requiredToolNames.insert(MCPWindowToolName.agentSessionLink)
                    } else {
                        beforeInitialToolList = nil
                    }
                    let endpoint = try await PersistentMCPTestEndpoint.make(
                        label: "catalog-lifecycle", networkManager: manager, clientName: clientName,
                        useProductionAgentAdmission: antigravityVerification != nil, verifyHelper: antigravityVerification == true,
                        requiredToolNames: requiredToolNames, beforeInitialToolList: beforeInitialToolList
                    )
                    let agent = QueuedSessionAdminAgent(
                        context: context, endpoint: endpoint, host: host,
                        runID: runID, sessionID: sessionID, originalName: name
                    )
                    preparedAgent = agent
                    let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let route = try XCTUnwrap(resolvedRoute)
                    if prepareInitialList == nil {
                        await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                            anyActive: [route.observerEndpoint],
                            outbound: [route.observerEndpoint]
                        )
                        let readyResponse = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                        _ = try XCTUnwrap(Self.responseObject(from: readyResponse)["result"] as? [String: Any], readyResponse.rawJSON)
                    }
                    let initial = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertTrue(try XCTUnwrap(initial).isReady)
                    try await body(manager, agent, receipt, route)
                } catch {
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                    await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: nil, outbound: nil)
                    if let preparedReceipt { await manager.cleanupRunRoutingState(ownedBy: preparedReceipt) }
                    if let preparedAgent {
                        await Self.cleanupEndpoint(preparedAgent.endpoint, manager: manager)
                    }
                    await manager.setEnabled(wasEnabled)
                    await fixture.cleanup()
                    throw error
                }
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: nil, outbound: nil)
                if let preparedReceipt { await manager.cleanupRunRoutingState(ownedBy: preparedReceipt) }
                if let preparedAgent {
                    await Self.cleanupEndpoint(preparedAgent.endpoint, manager: manager)
                }
                await manager.setEnabled(wasEnabled)
                await fixture.cleanup()
            }
        }

        func testCatalogResetSettlesWaitersAndRunIDReusePublishesLaterRevision() async throws {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let run = UUID()
            let endpoint = DomainAgentSessionLinkEndpointIdentity(
                windowID: Int.max, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let original = AgentSessionLinkRunCatalogRouteToken(
                runID: run, observerEndpoint: endpoint, connectionID: UUID(),
                routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
            )
            let before = await manager.debugPublishRunCatalogObservation(routeToken: original, hasAgentSessionLink: nil)
            let waiter = Task {
                await manager.awaitRunCatalogReadiness(runID: run, observerEndpoint: endpoint, expectedRouteToken: original, timeout: 30)
            }
            do {
                try await AsyncTestWait.waitUntil("pre-reset catalog waiter is registered") {
                    await manager.debugRunCatalogWaiterCount(for: run) == 1
                }
                await manager.stop()
                let count = await manager.debugRunCatalogWaiterCount(for: run)
                XCTAssertEqual(count, 0)
                let outcome = await waiter.value
                guard case .superseded = outcome else {
                    XCTFail("Expected reset to supersede existing waiter, got \(outcome)")
                    throw CancellationError()
                }
                let stateAfterReset = await manager.debugHasRunCatalogState(for: run)
                XCTAssertFalse(stateAfterReset)
                let next = AgentSessionLinkRunCatalogRouteToken(
                    runID: run, observerEndpoint: endpoint, connectionID: UUID(),
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 2
                )
                let reused = await manager.debugPublishRunCatalogObservation(routeToken: next, hasAgentSessionLink: true)
                XCTAssertGreaterThan(reused.projectionRevision, before.projectionRevision + 1)
                XCTAssertEqual(reused.routeToken, next)
                XCTAssertTrue(reused.isReady)
            } catch {
                waiter.cancel()
                _ = await waiter.value
                await manager.stop()
                throw error
            }
            await manager.stop()
        }

        func testCatalogRetirementSettlesWaiterBeforeMirrorPublication() async throws {
            try await withReadyRunCatalogAgent { manager, agent, receipt, route in
                await manager.setEnabled(false)
                let before = await manager.debugRunCatalogProjection(for: agent.runID)
                let waiter = Task {
                    await manager.awaitRunCatalogReadiness(
                        runID: agent.runID, observerEndpoint: route.observerEndpoint,
                        expectedRouteToken: route, timeout: 30
                    )
                }
                var retirement: Task<Void, Never>?
                do {
                    try await AsyncTestWait.waitUntil("catalog waiter is registered") {
                        await manager.debugRunCatalogWaiterCount(for: agent.runID) == 1
                    }
                    await manager.debugSuspendNextRunCatalogPublicationBeforeMainActor()
                    let task = Task {
                        await manager.cleanupRunRoutingState(ownedBy: receipt)
                    }
                    retirement = task
                    try await AsyncTestWait.waitUntil("catalog retirement before MainActor delivery") {
                        await manager.debugIsRunCatalogPublicationBeforeMainActorSuspended()
                    }
                    let count = await manager.debugRunCatalogWaiterCount(for: agent.runID)
                    XCTAssertEqual(count, 0, "Retirement must settle its waiter cohort before crossing actors")
                    let retiring = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertGreaterThan(try XCTUnwrap(retiring).projectionRevision, try XCTUnwrap(before).projectionRevision)
                    XCTAssertFalse(try XCTUnwrap(retiring).isReady)
                    if count == 0 {
                        let outcome = await waiter.value
                        guard case .superseded = outcome else {
                            XCTFail("Expected superseded waiter, got \(outcome)")
                            throw CancellationError()
                        }
                    } else {
                        waiter.cancel()
                    }
                    await manager.setEnabled(true)
                    await manager.setEnabled(false)
                    let afterDisable = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertEqual(afterDisable, retiring, "Disabling MCP must not replace a retiring observation")
                    await manager.debugResumeRunCatalogPublicationBeforeMainActor()
                    await task.value
                    let hasState = await manager.debugHasRunCatalogState(for: agent.runID)
                    XCTAssertFalse(hasState)
                } catch {
                    waiter.cancel()
                    await manager.debugResumeRunCatalogPublicationBeforeMainActor()
                    await retirement?.value
                    _ = await waiter.value
                    throw error
                }
                _ = await waiter.value
            }
        }

        func testRefusedRequestVetoesQuietOnlyForTheCurrentObserverOnAWarmConnection() async throws {
            try await withReadyRunCatalogAgent { manager, agent, _, _ in
                let counts = OSAllocatedUnfairLock(initialState: [0, 0])
                for turn in 0 ... 1 {
                    let token = await manager.registerToolEventObserver(for: agent.runID, observer: .init(
                        onCalled: { _, _, _ in },
                        onCompleted: nil,
                        onOrdinaryActivity: { counts.withLock { $0[turn] += 1 } }
                    ))
                    _ = try await agent.endpoint.callTool(name: "unknown_quiet_probe", arguments: [:])
                    await manager.unregisterToolEventObserver(for: agent.runID, token: token)
                    XCTAssertEqual(counts.withLock { $0 }, [1, turn])
                }
            }
        }

        func testFencedNoncompactListRequiresRetryUntilCatalogCommit() async throws {
            try await withReadyRunCatalogAgent { manager, agent, _, _ in
                await manager.setEnabled(false)
                await manager.setEnabled(true)
                let withdrawn = await manager.debugRunCatalogProjection(for: agent.runID)
                XCTAssertFalse(try XCTUnwrap(withdrawn).isReady)
                let gate = TestReleaseFence(name: "Noncompact list awaiting completion")
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting { await gate.enterAndWait() }
                let held = Task { try await agent.endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 10) }
                do {
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    await manager.broadcastToolListChanged()
                    gate.release()
                    let response = try await held.value
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.rawJSON.utf8)) as? [String: Any])
                    XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
                    XCTAssertNil(object["result"])
                    let error = try XCTUnwrap(object["error"] as? [String: Any], response.rawJSON)
                    XCTAssertTrue((error["message"] as? String)?.contains("Please retry") == true)
                    let retained = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertEqual(retained, withdrawn)
                    let fresh = try await agent.endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: fresh)["result"] as? [String: Any], fresh.rawJSON)
                    let ready = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertTrue(try XCTUnwrap(ready).isReady)
                } catch {
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    gate.release()
                    _ = try? await held.value
                    throw error
                }
            }
        }

        func testSlowFirstCatalogListResamplesInvalidatedResponse() async throws {
            try await checkFirstCatalogList(.fresh)
        }

        func testSlowFirstCatalogListRejectsTwoInvalidatedResponses() async throws {
            try await checkFirstCatalogList(.invalidatedAgain)
        }

        func testSlowFirstCatalogListRejectsExpiredResampleBeforeCommit() async throws {
            try await checkFirstCatalogList(.expired)
        }

        func testSlowFirstCatalogListDoesNotResampleAcrossAdmissionReplacement() async throws {
            try await checkFirstCatalogList(.replacedAdmission)
        }

        func testSlowFirstCatalogListRejectsAdmissionReplacementDuringResample() async throws {
            try await checkFirstCatalogList(.replacedDuringResample)
        }

        func testImmediateFirstCatalogListRetryRejectsExpiredResponseBeforeCommit() async throws {
            try await checkFirstCatalogList(.expired, firstDelay: .zero)
        }

        func testImmediateFirstCatalogListRetryRejectsReplacementDuringResample() async throws {
            try await checkFirstCatalogList(.replacedDuringResample, firstDelay: .zero)
        }

        private enum FirstListScenario {
            case fresh, invalidatedAgain, expired, replacedAdmission, replacedDuringResample
        }

        private func checkFirstCatalogList(_ scenario: FirstListScenario, firstDelay: Duration = .milliseconds(450)) async throws {
            let stagedSamples = OSAllocatedUnfairLock(initialState: 0)
            try await withReadyRunCatalogAgent(prepareInitialList: { manager, runID, client in
                let liveRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                let route = try XCTUnwrap(liveRoute)
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                    anyActive: [route.observerEndpoint], outbound: [route.observerEndpoint]
                )
                await manager.notifyToolListChangedForAgentSession(route.observerEndpoint.sessionID, forceRelist: true)
                let before = await manager.debugRunCatalogProjection(for: runID)
                await manager.debugSetBeforeCatalogResponseCommitForTesting {
                    stagedSamples.withLock { $0 += 1 }
                    // Only slow samples cross the settling window here. Two seconds
                    // from this fence always exceeds the original readiness deadline.
                    let clock = ContinuousClock()
                    let start = clock.now
                    if firstDelay > .zero {
                        try? await clock.sleep(until: start.advanced(by: firstDelay))
                    }
                    @Sendable func replaceAdmission() async {
                        // Restore identical policy on the same socket with a new admission revision.
                        guard let original = await manager.runPolicyStateByRunID[runID] else { return XCTFail("Missing run policy") }
                        await manager.debugSeedRunPolicyState(
                            runID: runID, windowID: original.windowID, workspaceID: original.workspaceID,
                            tabID: original.tabID, restrictedTools: original.restrictedTools, additionalTools: original.additionalTools,
                            purpose: original.purpose, allowsAgentExternalControlTools: !original.allowsAgentExternalControlTools,
                            updatedAt: original.updatedAt.addingTimeInterval(1)
                        )
                        await manager.setRunPolicyState(original, for: runID)
                        let restored = await manager.runPolicyStateByRunID[runID]
                        XCTAssertNotEqual(restored?.admissionRevision, original.admissionRevision)
                    }
                    await manager.debugSetBeforeCatalogResponseCommitForTesting {
                        stagedSamples.withLock { $0 += 1 }
                        switch scenario {
                        case .invalidatedAgain:
                            await manager.advanceRunCatalogCausalWatermark(for: runID)
                        case .expired:
                            try? await clock.sleep(until: start.advanced(by: .seconds(2)))
                        case .replacedDuringResample:
                            await replaceAdmission()
                        case .fresh, .replacedAdmission:
                            break
                        }
                    }
                    if scenario == .replacedAdmission {
                        await replaceAdmission()
                    } else {
                        await manager.advanceRunCatalogCausalWatermark(for: runID)
                    }
                }
                if scenario != .fresh {
                    let response = try await client.request(method: "tools/list", params: [:])
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.rawJSON.utf8)) as? [String: Any])
                    XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
                    XCTAssertNil(object["result"])
                    let error = try XCTUnwrap(object["error"] as? [String: Any])
                    XCTAssertTrue((error["message"] as? String)?.contains("Tool catalog not ready. Please retry.") == true)
                    await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                    XCTAssertEqual(stagedSamples.withLock { $0 }, scenario == .replacedAdmission ? 1 : 2)
                    let rejected = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(rejected, before)
                    // The fixture's normal list now verifies recovery on a separate request.
                }
            }) { manager, agent, _, route in
                XCTAssertEqual(stagedSamples.withLock { $0 }, scenario == .replacedAdmission ? 1 : 2)
                let latest = await manager.debugRunCatalogProjection(for: agent.runID)
                XCTAssertEqual(latest?.routeToken, route)
                XCTAssertEqual(latest?.returnedCatalog?[MCPWindowToolName.agentSessionLink]?.count, 1)
            }
        }

        func testFirstCatalogListResamplesAfterPreexistingInvalidation() async throws {
            let invalidatedInitialSamples = OSAllocatedUnfairLock(initialState: 0)
            try await withReadyRunCatalogAgent(prepareInitialList: { manager, runID, _ in
                let liveRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                let route = try XCTUnwrap(liveRoute)
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                    anyActive: [route.observerEndpoint],
                    outbound: [route.observerEndpoint]
                )
                await manager.notifyToolListChangedForAgentSession(route.observerEndpoint.sessionID, forceRelist: true)
                let seeded = await manager.debugRunCatalogProjection(for: runID)
                let invalidation = try XCTUnwrap(seeded)
                XCTAssertEqual(invalidation.routeToken, route)
                XCTAssertNil(invalidation.returnedSurface)
                XCTAssertFalse(invalidation.isReady)

                await manager.debugSetBeforeCatalogResponseCommitForTesting {
                    let beforeCommit = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(beforeCommit?.routeToken, route)
                    XCTAssertNil(beforeCommit?.returnedSurface)
                    // Separate scope and link changes can overtake successive samples.
                    await manager.debugSetBeforeCatalogResponseCommitForTesting {
                        await manager.advanceRunCatalogCausalWatermark(for: runID)
                        invalidatedInitialSamples.withLock { $0 += 1 }
                    }
                    await manager.advanceRunCatalogCausalWatermark(for: runID)
                    invalidatedInitialSamples.withLock { $0 += 1 }
                }
            }) { manager, agent, _, route in
                XCTAssertEqual(invalidatedInitialSamples.withLock { $0 }, 2)
                let latest = await manager.debugRunCatalogProjection(for: agent.runID)
                let firstResponse = try XCTUnwrap(latest)
                XCTAssertEqual(firstResponse.routeToken, route)
                XCTAssertEqual(route.connectionID, agent.endpoint.connectionID)
                XCTAssertEqual(firstResponse.returnedCatalog?[MCPWindowToolName.agentSessionLink]?.count, 1)
            }
        }

        func testCatalogResponseCommitBoundaryRejectsStaleMutationBeforeReturn() async throws {
            try await withReadyRunCatalogAgent { manager, agent, _, _ in
                await manager.setEnabled(false)
                await manager.setEnabled(true)
                let withdrawn = await manager.debugRunCatalogProjection(for: agent.runID)
                XCTAssertFalse(try XCTUnwrap(withdrawn).isReady)
                let gate = TestReleaseFence(name: "List staged before response commit")
                await manager.debugSetBeforeCatalogResponseCommitForTesting { await gate.enterAndWait() }
                let held = Task { try await agent.endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 10) }
                do {
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                    // Observation must not be committed before the response boundary runs.
                    let beforeCommit = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertEqual(beforeCommit, withdrawn)
                    await manager.broadcastToolListChanged()
                    gate.release()
                    let response = try await held.value
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.rawJSON.utf8)) as? [String: Any])
                    XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
                    XCTAssertNil(object["result"])
                    let error = try XCTUnwrap(object["error"] as? [String: Any], response.rawJSON)
                    XCTAssertTrue((error["message"] as? String)?.contains("Please retry") == true)
                    let afterReject = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertEqual(afterReject, withdrawn)
                } catch {
                    await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                    gate.release()
                    _ = try? await held.value
                    throw error
                }
            }
        }

        func testCatalogResponseRejectsAdvertisementChangeBeforeStaging() async throws {
            try await withReadyRunCatalogAgent { manager, agent, _, _ in
                let before = await manager.debugRunCatalogProjection(for: agent.runID)
                let gate = TestReleaseFence(name: "Catalog response shaped before a settings revision")
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting { await gate.enterAndWait() }
                let held = Task { try await agent.endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 10) }
                do {
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    // Settings invalidate synchronously before a coalesced relist can advance the run watermark.
                    ServerNetworkManager.catalogAdvertisementDidChange()
                    gate.release()
                    let response = try await held.value
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.rawJSON.utf8)) as? [String: Any])
                    XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
                    XCTAssertNil(object["result"])
                    let error = try XCTUnwrap(object["error"] as? [String: Any], response.rawJSON)
                    XCTAssertTrue((error["message"] as? String)?.contains("Please retry") == true)
                    let after = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertEqual(after, before)
                } catch {
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    gate.release()
                    _ = try? await held.value
                    throw error
                }
            }
        }

        func testUnrelatedRunCatalogPublicationDoesNotInvalidateHeldList() async throws {
            try await withReadyRunCatalogAgent { manager, agent, _, route in
                let beforeRaw = await manager.debugRunCatalogProjection(for: agent.runID)
                let before = try XCTUnwrap(beforeRaw)
                let gate = TestReleaseFence(name: "Held list during unrelated run publication")
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting { await gate.enterAndWait() }
                let held = Task { try await agent.endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 10) }
                do {
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    let otherRun = UUID()
                    let otherToken = AgentSessionLinkRunCatalogRouteToken(
                        runID: otherRun,
                        observerEndpoint: route.observerEndpoint,
                        connectionID: UUID(),
                        routingAuthorityGeneration: 1,
                        connectionLifecycleGeneration: 1
                    )
                    _ = await manager.debugPublishRunCatalogObservation(routeToken: otherToken, hasAgentSessionLink: true)
                    gate.release()
                    let response = try await held.value
                    _ = try XCTUnwrap(Self.responseObject(from: response)["result"] as? [String: Any], response.rawJSON)
                    let afterRaw = await manager.debugRunCatalogProjection(for: agent.runID)
                    let after = try XCTUnwrap(afterRaw)
                    XCTAssertTrue(after.isReady)
                    XCTAssertGreaterThan(after.projectionRevision, before.projectionRevision)
                    XCTAssertNotNil(after.offerInputs, "Unrelated run publications must not invalidate this run's causal watermark")
                    await manager.terminateRunCatalogObservation(runID: otherRun)
                } catch {
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    gate.release()
                    _ = try? await held.value
                    throw error
                }
            }
        }

        private final class IntegrationVirtualPacerClock: Sendable {
            private struct Sleeper {
                let id: UUID
                let wakeAt: Duration
                let continuation: CheckedContinuation<Void, Error>
            }

            private struct State {
                var now: Duration = .zero
                var sleepers: [Sleeper] = []
                var registering = Set<UUID>()
                var cancelledBeforeRegister = Set<UUID>()
            }

            private let state = OSAllocatedUnfairLock(initialState: State())

            var pacerClock: MCPToolListAdmissionPacer.Clock {
                MCPToolListAdmissionPacer.Clock(
                    now: { self.currentTime() },
                    sleep: { try await self.wait(for: $0) }
                )
            }

            func currentTime() -> Duration {
                state.withLock { $0.now }
            }

            func waitUntilSleeperCount(atLeast target: Int) async throws {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while state.withLock({ $0.sleepers.count }) < target {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else {
                        let count = state.withLock { $0.sleepers.count }
                        throw PacerWaitTimeout(expected: target, actual: count)
                    }
                    await Task.yield()
                }
            }

            func wait(for duration: Duration) async throws {
                try Task.checkCancellation()
                let id = UUID()
                _ = state.withLock { $0.registering.insert(id) }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        let cancelled = state.withLock { state -> Bool in
                            state.registering.remove(id)
                            if state.cancelledBeforeRegister.remove(id) != nil {
                                return true
                            }
                            state.sleepers.append(
                                Sleeper(id: id, wakeAt: state.now + duration, continuation: continuation)
                            )
                            return false
                        }
                        if cancelled {
                            continuation.resume(throwing: CancellationError())
                        }
                    }
                } onCancel: {
                    let removed = state.withLock { state -> Sleeper? in
                        if state.registering.contains(id) {
                            state.cancelledBeforeRegister.insert(id)
                            return nil
                        }
                        guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                            return nil
                        }
                        return state.sleepers.remove(at: index)
                    }
                    removed?.continuation.resume(throwing: CancellationError())
                }
            }

            func advance(by delta: Duration) {
                let due = state.withLock { state -> [Sleeper] in
                    state.now += delta
                    let now = state.now
                    var woken: [Sleeper] = []
                    var pending: [Sleeper] = []
                    for sleeper in state.sleepers {
                        if sleeper.wakeAt <= now {
                            woken.append(sleeper)
                        } else {
                            pending.append(sleeper)
                        }
                    }
                    state.sleepers = pending
                    return woken
                }
                for sleeper in due {
                    sleeper.continuation.resume()
                }
            }
        }

        private struct PacerWaitTimeout: Error {
            let expected: Int
            let actual: Int
        }

        private func waitUntilPacerQueued(
            _ pacer: MCPToolListAdmissionPacer,
            equals expectedCount: Int
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while pacer.diagnostics().queuedWaiterCount != expectedCount {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    throw PacerWaitTimeout(expected: expectedCount, actual: pacer.diagnostics().queuedWaiterCount)
                }
                await Task.yield()
            }
        }

        private func waitForDeliveries(_ manager: ServerNetworkManager, connectionID: UUID? = nil) async throws {
            try await AsyncTestWait.waitUntil("Tool list notifications delivered", timeout: 5) {
                await !(manager.debugHasToolListChangedDeliveriesForTesting(connectionID: connectionID))
            }
        }

        func testScopedBroadcastLeavesUnrelatedWindowWatermarkAndNotificationsUntouchedWhileNotifyingUnboundClients() async throws {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let connAID = UUID()
            let connBID = UUID()
            let connUnboundID = UUID()
            let connRunWindowOverrideID = UUID()
            let connA = TestMCPServerConnection()
            let connB = TestMCPServerConnection()
            let connUnbound = TestMCPServerConnection()
            let connRunWindowOverride = TestMCPServerConnection()
            let runA = UUID()
            let runB = UUID()
            let runOverride = UUID()

            await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: connAID, connection: connA, pendingClientID: "codex-mcp-client")
            await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: connBID, connection: connB, pendingClientID: "claude-code")
            await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: connUnboundID, connection: connUnbound, pendingClientID: "cursor")
            await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: connRunWindowOverrideID, connection: connRunWindowOverride, pendingClientID: "antigravity-client")

            _ = await manager.installClientConnectionPolicy(
                for: "codex-mcp-client", windowID: 101, restrictedTools: [],
                runID: runA, purpose: .agentModeRun
            )
            _ = await manager.installClientConnectionPolicy(
                for: "claude-code", windowID: 102, restrictedTools: [],
                runID: runB, purpose: .agentModeRun
            )
            _ = await manager.installClientConnectionPolicy(
                for: "antigravity-client", windowID: 102, restrictedTools: [],
                runID: runOverride, purpose: .agentModeRun
            )
            await manager.setConnectionRunID(runA, for: connAID)
            await manager.debugSetConnectionWindowForTesting(connectionID: connAID, windowID: 101)
            await manager.setConnectionRunID(runB, for: connBID)
            await manager.debugSetConnectionWindowForTesting(connectionID: connBID, windowID: 102)
            // Run window (102) must take precedence over stale presentation window (101).
            await manager.setConnectionRunID(runOverride, for: connRunWindowOverrideID)
            await manager.debugSetConnectionWindowForTesting(connectionID: connRunWindowOverrideID, windowID: 101)

            let initialWatermarkA = await manager.debugInitializeRunCatalogCausalWatermark(for: runA)
            let initialWatermarkB = await manager.debugInitializeRunCatalogCausalWatermark(for: runB)
            let initialWatermarkOverride = await manager.debugInitializeRunCatalogCausalWatermark(for: runOverride)

            await manager.broadcastToolListChanged(affectedWindowIDs: [102])
            try await waitForDeliveries(manager)

            let watermarkAAfterScoped = await manager.debugRunCatalogCausalWatermark(for: runA)
            let watermarkBAfterScoped = await manager.debugRunCatalogCausalWatermark(for: runB)
            let watermarkOverrideAfterScoped = await manager.debugRunCatalogCausalWatermark(for: runOverride)
            XCTAssertEqual(watermarkAAfterScoped, initialWatermarkA)
            XCTAssertGreaterThan(try XCTUnwrap(watermarkBAfterScoped), initialWatermarkB)
            XCTAssertGreaterThan(try XCTUnwrap(watermarkOverrideAfterScoped), initialWatermarkOverride)

            let countA = await connA.notificationCount()
            let countB = await connB.notificationCount()
            let countUnbound = await connUnbound.notificationCount()
            let countOverride = await connRunWindowOverride.notificationCount()
            XCTAssertEqual(countA, 0)
            XCTAssertEqual(countB, 1)
            XCTAssertEqual(countUnbound, 1)
            XCTAssertEqual(countOverride, 1)

            // Global broadcast advances all watermarks and notifies every live client.
            await manager.broadcastToolListChanged()
            try await waitForDeliveries(manager)

            let watermarkAAfterGlobal = await manager.debugRunCatalogCausalWatermark(for: runA)
            let countAAfterGlobal = await connA.notificationCount()
            let countBAfterGlobal = await connB.notificationCount()
            let countUnboundAfterGlobal = await connUnbound.notificationCount()
            XCTAssertGreaterThan(try XCTUnwrap(watermarkAAfterGlobal), initialWatermarkA)
            XCTAssertEqual(countAAfterGlobal, 1)
            XCTAssertEqual(countBAfterGlobal, 2)
            XCTAssertEqual(countUnboundAfterGlobal, 2)

            await manager.stop()
        }

        func testToolListChangedCoalescesUnsentOrdinaryNotificationsSchedulesOneDuringSendFollowUpAndPreservesForcedRelists() async throws {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let connID = UUID()
            let connection = TestMCPServerConnection()
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connID,
                connection: connection,
                pendingClientID: "codex-mcp-client"
            )

            // 1. Pre-send merge: multiple ordinary notifications before delivery coalesce into one send.
            await manager.debugBatchBroadcastToolListChangedForTesting(count: 4)
            try await waitForDeliveries(manager, connectionID: connID)
            let countAfterPreSendBatch = await connection.notificationCount()
            XCTAssertEqual(countAfterPreSendBatch, 1)

            // 2. During-send invalidations schedule exactly one follow-up after the in-flight send finishes.
            let sendGate = TestReleaseFence(name: "In-flight tool list changed send")
            defer { sendGate.release() }
            await manager.debugSetBeforeToolListChangedSendForTesting { _ in
                await sendGate.enterAndWait()
            }
            await manager.broadcastToolListChanged()
            guard await sendGate.waitUntilEntered() else {
                XCTFail("Expected first tool list changed send to enter gate")
                await manager.stop()
                return
            }
            await manager.debugSetBeforeToolListChangedSendForTesting(nil)
            await manager.debugBatchBroadcastToolListChangedForTesting(count: 3)
            sendGate.release()
            try await waitForDeliveries(manager, connectionID: connID)
            let countAfterDuringSendFollowUp = await connection.notificationCount()
            XCTAssertEqual(countAfterDuringSendFollowUp, 3)

            // 3. Forced relists are preserved and never coalesced away with ordinary notifications.
            let forcedGate = TestReleaseFence(name: "Initial delivery")
            let followUpGate = TestReleaseFence(name: "Forced relist delivery")
            defer {
                forcedGate.release()
                followUpGate.release()
            }
            await manager.debugSetBeforeToolListChangedSendForTesting { _ in
                await forcedGate.enterAndWait()
            }
            let initialComplete = OSAllocatedUnfairLock(initialState: false)
            let initial = Task {
                await manager.notifyToolListChanged(connectionID: connID)
                initialComplete.withLock { $0 = true }
            }
            guard await forcedGate.waitUntilEntered() else { throw CancellationError() }
            await manager.debugSetBeforeToolListChangedSendForTesting { _ in
                await followUpGate.enterAndWait()
            }
            let forcedTask1 = Task { await manager.notifyToolListChanged(connectionID: connID, force: true) }
            let forcedTask2 = Task { await manager.notifyToolListChanged(connectionID: connID, force: true) }
            try await AsyncTestWait.waitUntil("Both forced notifications pending", timeout: 5) {
                await manager.debugToolListChangedPendingForcedCount(for: connID) == 2
            }
            forcedGate.release()
            guard await followUpGate.waitUntilEntered() else { throw CancellationError() }
            try await AsyncTestWait.waitUntil("First caller completes before later sends", timeout: 5) {
                initialComplete.withLock { $0 }
            }
            await manager.debugSetBeforeToolListChangedSendForTesting(nil)
            followUpGate.release()
            try await waitForDeliveries(manager, connectionID: connID)
            await initial.value
            await forcedTask1.value
            await forcedTask2.value
            let countAfterForced = await connection.notificationCount()
            XCTAssertEqual(countAfterForced, 6)

            await manager.stop()
        }

        func testScopedBroadcastForUnrelatedWindowDoesNotRejectHeldCatalogCommit() async throws {
            try await withReadyRunCatalogAgent { manager, agent, _, _ in
                await manager.setEnabled(false)
                await manager.setEnabled(true)
                let withdrawn = await manager.debugRunCatalogProjection(for: agent.runID)
                XCTAssertFalse(try XCTUnwrap(withdrawn).isReady)
                let gate = TestReleaseFence(name: "List staged before unrelated window broadcast")
                await manager.debugSetBeforeCatalogResponseCommitForTesting { await gate.enterAndWait() }
                let held = Task { try await agent.endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 10) }
                do {
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                    await manager.broadcastToolListChanged(affectedWindowIDs: [agent.host.routeID + 999])
                    gate.release()
                    let response = try await held.value
                    _ = try XCTUnwrap(Self.responseObject(from: response)["result"] as? [String: Any], response.rawJSON)
                    let afterCommit = await manager.debugRunCatalogProjection(for: agent.runID)
                    XCTAssertTrue(try XCTUnwrap(afterCommit).isReady)
                } catch {
                    await manager.debugSetBeforeCatalogResponseCommitForTesting(nil)
                    gate.release()
                    _ = try? await held.value
                    throw error
                }
            }
        }

        func testAntigravityIdentityVerificationAndExternalClientPacingBypass() async throws {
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
                    try await Self.activateWorkspace(for: context)

                    // External clients (Codex, Claude, Cursor, external agy, and spoofed antigravity with bogus ticket)
                    // must NOT be treated as verified Antigravity runs and must bypass pacing while still receiving notifications.
                    let externalNames = ["codex-mcp-client", "claude-code", "cursor", "antigravity-client"]
                    var externalEndpoints: [PersistentMCPTestEndpoint] = []
                    for (idx, name) in externalNames.enumerated() {
                        let endpoint = try await PersistentMCPTestEndpoint.make(
                            label: "external-\(idx)",
                            networkManager: manager,
                            clientName: name,
                            useProductionAgentAdmission: false,
                            runBindingTicket: idx == 3 ? "spoofed-invalid-ticket-\(UUID().uuidString)" : nil,
                            requiredToolNames: [MCPWindowToolName.readFile]
                        )
                        endpointsToCleanup.append(endpoint)
                        externalEndpoints.append(endpoint)
                    }

                    // Auto-approve Antigravity run #1: verified via PID ancestry (verifyHelper: false simulates autoApproveAllClients).
                    let pidRunID = UUID()
                    let installedPIDReceipt = await manager.installClientConnectionPolicy(
                        for: "antigravity-client",
                        windowID: window.windowID,
                        restrictedTools: [],
                        oneShot: true,
                        reason: "Auto-approve Antigravity PID proof",
                        ttl: 60,
                        tabID: context.tabID,
                        runID: pidRunID,
                        additionalTools: [],
                        purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    )
                    _ = try XCTUnwrap(installedPIDReceipt)
                    runIDsToCleanup.append((pidRunID, window.windowID))
                    await manager.registerExpectedAgentPID(getpid(), for: "antigravity-client", runID: pidRunID)
                    let pidAntigravity = try await PersistentMCPTestEndpoint.make(
                        label: "antigravity-autoapprove-pid",
                        networkManager: manager,
                        clientName: "antigravity-client",
                        useProductionAgentAdmission: true,
                        verifyHelper: false,
                        requiredToolNames: [MCPWindowToolName.readFile]
                    )
                    endpointsToCleanup.append(pidAntigravity)

                    // Auto-approve Antigravity run #2: verified via exact validated ticket ownership (NO expected PID registered).
                    let ticketRunID = UUID()
                    let installedTicketReceipt = await manager.installClientConnectionPolicy(
                        for: "antigravity-client",
                        windowID: window.windowID,
                        restrictedTools: [],
                        oneShot: true,
                        reason: "Auto-approve Antigravity ticket proof",
                        ttl: 60,
                        tabID: context.tabID,
                        runID: ticketRunID,
                        additionalTools: [],
                        purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: false
                    )
                    let ticketReceipt = try XCTUnwrap(installedTicketReceipt)
                    runIDsToCleanup.append((ticketRunID, window.windowID))
                    let issuedTicket = try XCTUnwrap(ticketReceipt.runBindingTicket)
                    let ticketAntigravity = try await PersistentMCPTestEndpoint.make(
                        label: "antigravity-autoapprove-ticket",
                        networkManager: manager,
                        clientName: "antigravity-client",
                        useProductionAgentAdmission: true,
                        verifyHelper: false,
                        runBindingTicket: issuedTicket,
                        requiredToolNames: [MCPWindowToolName.readFile]
                    )
                    endpointsToCleanup.append(ticketAntigravity)

                    for external in externalEndpoints {
                        let isVerified = await manager.debugIsVerifiedAntigravityListConnection(external.connectionID)
                        XCTAssertFalse(isVerified, "External client \(external.clientName) must bypass Antigravity pacing")
                    }
                    let pidVerified = await manager.debugIsVerifiedAntigravityListConnection(pidAntigravity.connectionID)
                    let ticketVerified = await manager.debugIsVerifiedAntigravityListConnection(ticketAntigravity.connectionID)
                    XCTAssertTrue(pidVerified, "Auto-approve Antigravity with PID ancestry proof must be verified")
                    XCTAssertTrue(ticketVerified, "Auto-approve Antigravity with validated ticket ownership must be verified")

                    do {
                        try await manager.debugResolveDuringPolicyApplication(connectionID: pidAntigravity.connectionID, runID: pidRunID)
                        XCTFail("A verified but uncommitted route must refuse admission")
                    } catch let MCPError.internalError(detail) {
                        XCTAssertEqual(detail, "Policy pending")
                    }

                    // Install virtual-clock pacer and prove external clients bypass it while both Antigravity runs are paced.
                    let clock = IntegrationVirtualPacerClock()
                    let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
                    await manager.debugInstallAntigravityToolListPacerForTesting(pacer)

                    // External clients still receive global notifications and bypass pacing completely.
                    let expectedIDs = Set(externalEndpoints.map(\.connectionID))
                    let notifiedIDs = OSAllocatedUnfairLock(initialState: Set<UUID>())
                    for external in externalEndpoints {
                        let id = external.connectionID
                        external.client.observeNotifications { data in
                            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               object["method"] as? String == "notifications/tools/list_changed"
                            {
                                _ = notifiedIDs.withLock { $0.insert(id) }
                            }
                        }
                    }
                    await manager.broadcastToolListChanged()
                    try await waitForDeliveries(manager)
                    try await AsyncTestWait.waitUntil("Each external client received a list change", timeout: 5) {
                        notifiedIDs.withLock { $0 == expectedIDs }
                    }

                    for external in externalEndpoints {
                        let response = try await external.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                        _ = try XCTUnwrap(Self.responseObject(from: response)["result"] as? [String: Any], response.rawJSON)
                    }
                    XCTAssertEqual(pacer.diagnostics().immediateAdmissions, 0)
                    XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 0)

                    // First verified Antigravity tools/list is immediate; second queues until virtual clock advances 100 ms.
                    let firstList = try await pidAntigravity.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: firstList)["result"] as? [String: Any], firstList.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().immediateAdmissions, 1)

                    let queuedTicketList = Task {
                        try await ticketAntigravity.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    try await waitUntilPacerQueued(pacer, equals: 1)
                    try await clock.waitUntilSleeperCount(atLeast: 1)

                    // External client still bypasses pacing immediately while Antigravity is queued!
                    let bypassList = try await externalEndpoints[0].client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    _ = try XCTUnwrap(Self.responseObject(from: bypassList)["result"] as? [String: Any], bypassList.rawJSON)
                    XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

                    clock.advance(by: .milliseconds(100))
                    let secondList = try await queuedTicketList.value
                    _ = try XCTUnwrap(Self.responseObject(from: secondList)["result"] as? [String: Any], secondList.rawJSON)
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

        func testOuterDeadlineSuppressesFormattingAndObserverPublication() async throws {
            for boundary in ["formatting", "observer"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let connectionID = endpoint.connectionID
                    let manager = fixture.networkManager
                    let clock = MCPExportWatchdogManualClock()
                    let observerProbe = MCPToolEventObserverProbe()
                    let runID = UUID()
                    let operationID = "delivery-authority-\(boundary)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var observerToken: UUID?
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    var pendingError: Error?

                    @MainActor
                    func cleanup() async throws {
                        if let responseTask {
                            responseTask.cancel()
                            _ = try? await responseTask.value
                        }
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await manager.debugSetBeforeToolCompletionObserversForTesting(nil)
                        await manager.debugSetResolvedToolOperationOverride(
                            toolName: MCPWindowToolName.prompt,
                            operation: nil
                        )
                        if let observerToken {
                            await manager.unregisterToolEventObserver(for: runID, token: observerToken)
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    }

                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        await manager.debugSeedConnectionRunRouting(
                            connectionID: endpoint.connectionID,
                            runID: runID,
                            windowID: fixture.contextA.window.windowID
                        )
                        observerToken = await manager.registerToolEventObserver(
                            for: runID,
                            observer: ServerNetworkManager.ToolEventObserver(
                                onCalled: { _, observedToolName, _ in
                                    guard observedToolName == MCPWindowToolName.prompt else { return }
                                    await observerProbe.recordCalled()
                                },
                                onCompleted: { _, observedToolName, _, _, _ in
                                    guard observedToolName == MCPWindowToolName.prompt else { return }
                                    await observerProbe.recordCompleted()
                                }
                            )
                        )
                        await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.prompt) {
                            .object(["ok": .bool(true)])
                        }
                        let expireDeliveryAuthority: @Sendable (UUID, String) async -> Void = {
                            hookedConnectionID,
                            hookedToolName in
                            guard hookedConnectionID == connectionID,
                                  hookedToolName == MCPWindowToolName.prompt
                            else { return }
                            try? await clock.advanceWithoutSleepers(
                                by: .seconds(MCPTimeoutPolicy.promptExportTotalEnvelopeSeconds)
                            )
                        }
                        if boundary == "formatting" {
                            await manager.debugSetBeforeToolResultFormattingForTesting(expireDeliveryAuthority)
                        } else {
                            await manager.debugSetBeforeToolCompletionObserversForTesting(expireDeliveryAuthority)
                        }
                        await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: MCPWindowToolName.prompt,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        await Self.assertSocketClosed(activeResponseTask, request: boundary)
                        responseTask = nil
                        let calledCount = await observerProbe.calledCount()
                        let completedCount = await observerProbe.completedCount()
                        XCTAssertEqual(calledCount, 1, boundary)
                        XCTAssertEqual(completedCount, 0, boundary)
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

        func testServerBoundaryPreservesExportEnvelopeCompatibilityModes() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let exportCases: [(label: String, arguments: [String: Any])] = [
                        (
                            "malformed-wrapper",
                            [
                                "args": [
                                    "op": "export",
                                    "path": fixture.contextA.rootURL.appendingPathComponent("malformed-wrapper.md").path,
                                    "operation_id": "malformed-wrapper-\(UUID().uuidString)",
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: "malformed"
                                ],
                                "_rawJSON": true
                            ]
                        ),
                        (
                            "explicit-finite",
                            [
                                "op": "export",
                                "path": fixture.contextA.rootURL.appendingPathComponent("explicit-finite.md").path,
                                "operation_id": "explicit-finite-\(UUID().uuidString)",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": "explicit_finite"
                                ]
                            ]
                        ),
                        (
                            "explicit-unbounded",
                            [
                                "op": "export",
                                "path": fixture.contextA.rootURL.appendingPathComponent("explicit-unbounded.md").path,
                                "operation_id": "explicit-unbounded-\(UUID().uuidString)",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": "explicit_unbounded"
                                ]
                            ]
                        )
                    ]

                    for exportCase in exportCases {
                        let response = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: exportCase.arguments
                        )
                        XCTAssertFalse(
                            response.rawJSON.contains("\"isError\":true"),
                            "\(exportCase.label): \(response.rawJSON)"
                        )
                        let payloadArguments = exportCase.arguments["args"] as? [String: Any]
                            ?? exportCase.arguments
                        let path = try XCTUnwrap(payloadArguments["path"] as? String)
                        let operationID = try XCTUnwrap(payloadArguments["operation_id"] as? String)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)
                    }

                    let nonExport = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: [
                            "op": "get",
                            MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: "malformed"
                        ]
                    )
                    XCTAssertFalse(nonExport.rawJSON.contains("\"isError\":true"), nonExport.rawJSON)
                    let probe = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "get"]
                    )
                    XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testUnixSocketRejectsExplicitNullIDAndPreservesEmptyStringIDForWatchdog() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let stringRequestID = ""
            let pingRequestID = 79
            let accepted = MCPExecutionOneShotSignal<Void>()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            try await transport.connect()

            let requestFrame = Data(
                "[{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}},{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\(pingRequestID),\"method\":\"ping\",\"params\":{}}]\n".utf8
            )
            let written = requestFrame.withUnsafeBytes { bytes in
                Darwin.write(peerFD, bytes.baseAddress, bytes.count)
            }
            XCTAssertEqual(written, requestFrame.count)
            await accepted.wait()

            let inbound = await transport.receive()
            var inboundIterator = inbound.makeAsyncIterator()
            let receivedFrame = try await inboundIterator.next()
            let forwardedFrame = try XCTUnwrap(receivedFrame)
            let forwardedBatch = try XCTUnwrap(
                JSONSerialization.jsonObject(with: forwardedFrame) as? [[String: Any]]
            )
            XCTAssertEqual(forwardedBatch.count, 3)
            XCTAssertFalse(forwardedBatch.contains { $0["id"] is NSNull })
            XCTAssertTrue(forwardedBatch.contains {
                $0["id"] as? String == stringRequestID && $0["method"] as? String == "tools/call"
            })
            XCTAssertTrue(forwardedBatch.contains {
                ($0["id"] as? NSNumber)?.intValue == pingRequestID && $0["method"] as? String == "ping"
            })
            XCTAssertTrue(forwardedBatch.contains {
                $0["id"] == nil && $0["method"] as? String == "notifications/initialized"
            })

            let invalidRequestObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Self.readJSONLines(from: peerFD, expectedCount: 1)[0]) as? [String: Any]
            )
            XCTAssertTrue(invalidRequestObject["id"] is NSNull)
            let invalidRequestError = try XCTUnwrap(invalidRequestObject["error"] as? [String: Any])
            XCTAssertEqual((invalidRequestError["code"] as? NSNumber)?.intValue, -32600)
            XCTAssertEqual(invalidRequestError["message"] as? String, "Invalid Request")

            let invocationID = UUID()
            let terminateControlFrame = try XCTUnwrap(
                RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                    reason: .toolExecutionWatchdog,
                    message: MCPExecutionWatchdogTerminalContext.message
                ).encodedJSONLine()
            )
            MCPResponseDeliveryTracer.resetDebugEvents()
            let terminalCount = await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                reason: "tool_execution_watchdog",
                toolName: MCPWindowToolName.prompt,
                handlerPhase: "provider_execution",
                invocationID: invocationID
            ), trailingControlFrame: terminateControlFrame)
            XCTAssertEqual(terminalCount, 2)

            let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 3)
            let terminalObjects = try terminalFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            XCTAssertEqual(terminalObjects[0]["id"] as? String, stringRequestID)
            XCTAssertEqual((terminalObjects[1]["id"] as? NSNumber)?.intValue, pingRequestID)
            for terminalFrame in terminalObjects.prefix(2) {
                let terminalError = try XCTUnwrap(terminalFrame["error"] as? [String: Any])
                XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                XCTAssertEqual(terminalData["handler_phase"] as? String, "provider_execution")
                XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)
            }
            XCTAssertEqual(terminalObjects[2]["method"] as? String, RepoPromptControlMethod.terminate)
            let terminateParams = try XCTUnwrap(terminalObjects[2]["params"] as? [String: Any])
            XCTAssertEqual(terminateParams["reason"] as? String, TerminationReason.toolExecutionWatchdog.rawValue)

            let deliveredSnapshot = await transport.responseDeliverySnapshot()
            XCTAssertEqual(deliveredSnapshot.pendingRequestCount, 0)
            try await transport.send(Data(
                "[{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"result\":{\"content\":[]}},{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\(pingRequestID),\"result\":{}},{\"jsonrpc\":\"2.0\",\"id\":900,\"result\":{\"kept\":true}}]\n".utf8
            ))
            let lateResponseSnapshot = await transport.responseDeliverySnapshot()
            XCTAssertEqual(lateResponseSnapshot, deliveredSnapshot)
            let retainedFrame = try Self.readJSONLines(from: peerFD, expectedCount: 1)[0]
            let retainedBatch = try XCTUnwrap(
                JSONSerialization.jsonObject(with: retainedFrame) as? [[String: Any]]
            )
            XCTAssertEqual(retainedBatch.count, 2)
            XCTAssertEqual(retainedBatch[0]["method"] as? String, "notifications/progress")
            XCTAssertEqual((retainedBatch[1]["id"] as? NSNumber)?.intValue, 900)

            try await transport.send(Data(
                "{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"result\":{\"content\":[]}}\n".utf8
            ))
            XCTAssertTrue(MCPResponseDeliveryTracer.debugEventSnapshot().contains {
                $0.phase == "watchdog_late_response_suppressed" && $0.id == .string(stringRequestID)
            })

            await transport.disconnect()
            MCPResponseDeliveryTracer.resetDebugEvents()
        }

        func testUnixSocketWatchdogSealsWhileOrdinaryResponseWriteIsBackpressured() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let ordinaryWriteWouldBlock = MCPExecutionOneShotSignal<Void>()
            let ordinaryWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let releaseOrdinaryWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetOrdinaryWriteWouldBlockForTesting {
                ordinaryWriteWouldBlock.signal(())
                let result = releaseOrdinaryWriter.wait(timeout: .now() + 10)
                ordinaryWriterWasReleased.signal(result == .success)
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
            }
            try await transport.connect()

            var ordinaryResponseTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "[{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"ping\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\"77\",\"method\":\"ping\",\"params\":{}}]\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let fillerByteCount = try Self.fillSocketSendBuffer(fd: transportFD)
                XCTAssertGreaterThan(fillerByteCount, 0)

                let activeOrdinaryResponseTask = Task {
                    try await transport.send(Data(
                        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{}}\n".utf8
                    ))
                }
                ordinaryResponseTask = activeOrdinaryResponseTask
                await ordinaryWriteWouldBlock.wait()

                let invocationID = UUID()
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: invocationID
                    ))
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()

                try Self.drainBytes(count: fillerByteCount, from: peerFD)
                releaseOrdinaryWriter.signal()
                let ordinaryWriterReleased = await ordinaryWriterWasReleased.wait()
                XCTAssertTrue(ordinaryWriterReleased)
                try await activeOrdinaryResponseTask.value
                ordinaryResponseTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                XCTAssertEqual(deliveredTerminalCount, 2)
                terminalTask = nil

                let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 2)
                let terminalObjects = try terminalFrames.map {
                    try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
                }
                XCTAssertEqual((terminalObjects[0]["id"] as? NSNumber)?.intValue, 77)
                XCTAssertEqual(terminalObjects[1]["id"] as? String, "77")
                for terminalObject in terminalObjects {
                    let terminalError = try XCTUnwrap(terminalObject["error"] as? [String: Any])
                    XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                    let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                    XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                    XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                    XCTAssertEqual(terminalData["handler_phase"] as? String, "provider_execution")
                    XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)
                }
                let deliveredSnapshot = await transport.responseDeliverySnapshot()
                XCTAssertEqual(deliveredSnapshot.pendingRequestCount, 0)
                let closeSnapshot = await transport.closeSnapshot()
                XCTAssertNil(closeSnapshot)

                await transport.debugSetOrdinaryWriteWouldBlockForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releaseOrdinaryWriter.signal()
                ordinaryResponseTask?.cancel()
                if let ordinaryResponseTask { _ = try? await ordinaryResponseTask.value }
                terminalTask?.cancel()
                if let terminalTask { _ = await terminalTask.value }
                await transport.debugSetOrdinaryWriteWouldBlockForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketWatchdogPreemptsQueuedUnrelatedFrameUntilTerminalDeliveryCompletes() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let watchdogSealHookWasReleased = MCPExecutionOneShotSignal<Bool>()
            let unrelatedWriterEntered = MCPExecutionOneShotSignal<Void>()
            let unrelatedWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let releaseWatchdogAfterSeal = DispatchSemaphore(value: 0)
            let releaseUnrelatedWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
                let result = releaseWatchdogAfterSeal.wait(timeout: .now() + 10)
                watchdogSealHookWasReleased.signal(result == .success)
            }
            await transport.debugSetBeforeOrdinaryWriteForTesting {
                unrelatedWriterEntered.signal(())
                let result = releaseUnrelatedWriter.wait(timeout: .now() + 10)
                unrelatedWriterWasReleased.signal(result == .success)
            }
            try await transport.connect()

            var unrelatedTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "{\"jsonrpc\":\"2.0\",\"id\":83,\"method\":\"ping\",\"params\":{}}\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let fillerByteCount = try Self.fillSocketSendBuffer(fd: transportFD)
                XCTAssertGreaterThan(fillerByteCount, 0)

                let terminateControlFrame = try XCTUnwrap(
                    RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                        reason: .toolExecutionWatchdog,
                        message: MCPExecutionWatchdogTerminalContext.message
                    ).encodedJSONLine()
                )
                let invocationID = UUID()
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: invocationID
                    ), trailingControlFrame: terminateControlFrame)
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()

                let activeUnrelatedTask = Task {
                    try await transport.send(Data(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"queued\":true}}\n".utf8
                    ))
                }
                unrelatedTask = activeUnrelatedTask
                await unrelatedWriterEntered.wait()

                // The unrelated post-seal send owns the actor while the watchdog is
                // released to queue its terminal writer behind it.
                releaseWatchdogAfterSeal.signal()
                let watchdogHookReleased = await watchdogSealHookWasReleased.wait()
                XCTAssertTrue(watchdogHookReleased)
                try Self.drainBytes(count: fillerByteCount, from: peerFD)
                releaseUnrelatedWriter.signal()
                let unrelatedHookReleased = await unrelatedWriterWasReleased.wait()
                XCTAssertTrue(unrelatedHookReleased)

                try await activeUnrelatedTask.value
                unrelatedTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                terminalTask = nil
                XCTAssertEqual(deliveredTerminalCount, 1)

                let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 2)
                let terminalErrorObject = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: terminalFrames[0]) as? [String: Any]
                )
                XCTAssertEqual((terminalErrorObject["id"] as? NSNumber)?.intValue, 83)
                let terminalError = try XCTUnwrap(terminalErrorObject["error"] as? [String: Any])
                XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)

                let controlObject = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: terminalFrames[1]) as? [String: Any]
                )
                XCTAssertEqual(controlObject["method"] as? String, RepoPromptControlMethod.terminate)
                XCTAssertFalse(terminalFrames.contains { frame in
                    String(decoding: frame, as: UTF8.self).contains("notifications/progress")
                })
                let closeSnapshot = await transport.closeSnapshot()
                XCTAssertNil(closeSnapshot)

                await transport.debugSetBeforeOrdinaryWriteForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releaseWatchdogAfterSeal.signal()
                releaseUnrelatedWriter.signal()
                unrelatedTask?.cancel()
                if let unrelatedTask {
                    _ = try? await unrelatedTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetBeforeOrdinaryWriteForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketWatchdogFailsClosedAfterPartialOrdinaryFrameWithoutAppendingTerminalBytes() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let writeMadeProgress = MCPExecutionOneShotSignal<Int>()
            let partialWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let releasePartialWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                writeMadeProgress.signal(bytesWritten)
                let result = releasePartialWriter.wait(timeout: .now() + 10)
                partialWriterWasReleased.signal(result == .success)
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
            }
            try await transport.connect()

            var ordinaryTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "{\"jsonrpc\":\"2.0\",\"id\":89,\"method\":\"ping\",\"params\":{}}\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let padding = String(repeating: "x", count: 1024 * 1024)
                let ordinaryJSON = "{\"jsonrpc\":\"2.0\",\"id\":89,\"result\":{\"padding\":\"\(padding)\"}}\n"
                let ordinaryFrame = Data(ordinaryJSON.utf8)
                let activeOrdinaryTask = Task {
                    try await transport.send(ordinaryFrame)
                }
                ordinaryTask = activeOrdinaryTask
                let progressedByteCount = await writeMadeProgress.wait()
                XCTAssertGreaterThan(progressedByteCount, 0)
                guard progressedByteCount < ordinaryFrame.count else {
                    throw NSError(
                        domain: "MCPExportWatchdogIntegrationTests",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Expected a partial first write, wrote \(progressedByteCount)/\(ordinaryFrame.count) bytes."]
                    )
                }

                let terminateControlFrame = try XCTUnwrap(
                    RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                        reason: .toolExecutionWatchdog,
                        message: MCPExecutionWatchdogTerminalContext.message
                    ).encodedJSONLine()
                )
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: UUID()
                    ), trailingControlFrame: terminateControlFrame)
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()
                releasePartialWriter.signal()
                let partialWriterReleased = await partialWriterWasReleased.wait()
                XCTAssertTrue(partialWriterReleased)

                do {
                    try await activeOrdinaryTask.value
                    XCTFail("Expected sealing after partial progress to fail the transport closed")
                } catch {
                    XCTAssertTrue(String(describing: error).contains("partial socket frame"), String(describing: error))
                }
                ordinaryTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                XCTAssertEqual(deliveredTerminalCount, 0)
                terminalTask = nil

                let transportCloseSnapshot = await transport.closeSnapshot()
                let closeSnapshot = try XCTUnwrap(transportCloseSnapshot)
                XCTAssertEqual(closeSnapshot.cause, .writeFailure)
                XCTAssertTrue(closeSnapshot.errorDescription?.contains("partial socket frame") == true)

                let wireBytes = try Self.readBytesUntilEOF(from: peerFD)
                XCTAssertEqual(wireBytes.count, progressedByteCount)
                XCTAssertEqual(wireBytes, Data(ordinaryFrame.prefix(progressedByteCount)))
                XCTAssertNil(wireBytes.range(of: Data("\"code\":-32000".utf8)))
                XCTAssertNil(wireBytes.range(of: Data(RepoPromptControlMethod.terminate.utf8)))

                await transport.debugSetAfterWriteProgressForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releasePartialWriter.signal()
                ordinaryTask?.cancel()
                if let ordinaryTask {
                    _ = try? await ordinaryTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetAfterWriteProgressForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketPublishesDistinctCorrelationIdentityBeforeImmediateDispatch() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let rawConnectionID = UUID()
            let correlationConnectionID = "correlation-\(UUID().uuidString)"
            XCTAssertNotEqual(rawConnectionID.uuidString, correlationConnectionID)
            let beforeOffer = MCPExecutionOneShotSignal<Void>()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: rawConnectionID,
                correlationConnectionID: correlationConnectionID,
                connectionGeneration: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                beforeOffer.signal(())
            }
            try await transport.connect()
            let receiveTask = Task {
                var iterator = await transport.receive().makeAsyncIterator()
                return try await iterator.next()
            }
            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":79,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}}\n".utf8
            )
            let written = requestFrame.withUnsafeBytes { bytes in
                Darwin.write(peerFD, bytes.baseAddress, bytes.count)
            }
            XCTAssertEqual(written, requestFrame.count)
            await beforeOffer.wait()

            let identity = try XCTUnwrap(
                MCPRequestTimelineRegistry.shared.claimToolRequest(
                    connectionID: rawConnectionID.uuidString,
                    originalToolName: MCPWindowToolName.prompt
                )
            )
            XCTAssertEqual(identity.connectionID, correlationConnectionID)
            XCTAssertNotEqual(identity.connectionID, rawConnectionID.uuidString)
            XCTAssertEqual(identity.jsonRPCRequestID, .number(79))
            _ = try await receiveTask.value
            await transport.disconnect()
        }

        func testUnixSocketResponseDeliveryDeadlineStopsProgressingWriteAtAbsoluteDeadline() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let connectionID = UUID()
            let clock = MCPResponseDeliveryManualClock()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: connectionID,
                connectionGeneration: 1,
                writeStallTimeout: 60,
                writePollIntervalMilliseconds: 1
            )
            try await transport.connect()
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                clock.recordProgress(bytesWritten: bytesWritten, advancingTo: .seconds(10))
            }

            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"export\"}}}\n".utf8
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.recordAcceptedClientFrame(
                requestFrame,
                connectionID: connectionID.uuidString,
                connectionGeneration: 1
            )
            let token = try XCTUnwrap(
                MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                    connectionID: connectionID.uuidString,
                    connectionGeneration: 1,
                    requestID: .number(77)
                )
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                .init(instant: .seconds(10), now: { clock.value() }),
                for: token
            )
            let payload = String(repeating: "x", count: 8 * 1024 * 1024)
            let response = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\(payload)\"}]}}".utf8
            )

            do {
                try await transport.send(response)
                XCTFail("Expected the absolute response-delivery deadline to close the transport")
            } catch {
                XCTAssertTrue(String(describing: error).contains("absolute deadline"), String(describing: error))
            }
            XCTAssertGreaterThan(clock.progressBytes(), 0)
            let closeCause = await transport.closeSnapshot()?.cause
            XCTAssertEqual(closeCause, .writeFailure)
            await transport.disconnect()
        }

        func testUnixSocketResponseDeliveryDeadlineRejectsFinalChunkAtExactExpiry() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let connectionID = UUID()
            let clock = MCPResponseDeliveryManualClock()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: connectionID,
                connectionGeneration: 1
            )
            try await transport.connect()

            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":78,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"export\"}}}\n".utf8
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.recordAcceptedClientFrame(
                requestFrame,
                connectionID: connectionID.uuidString,
                connectionGeneration: 1
            )
            let token = try XCTUnwrap(
                MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                    connectionID: connectionID.uuidString,
                    connectionGeneration: 1,
                    requestID: .number(78)
                )
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                .init(instant: .seconds(10), now: { clock.value() }),
                for: token
            )
            let response = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":78,\"result\":{\"content\":[]}}".utf8
            )
            let framedByteCount = response.count + 1
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                clock.recordProgress(bytesWritten: bytesWritten, advancingTo: .zero)
                if clock.progressBytes() == framedByteCount {
                    clock.advance(to: .seconds(10))
                }
            }

            do {
                try await transport.send(response)
                XCTFail("Expected exact-expiry final chunk to fail delivery")
            } catch {
                XCTAssertTrue(String(describing: error).contains("absolute deadline"), String(describing: error))
            }
            XCTAssertEqual(clock.progressBytes(), framedByteCount)
            let closeCause = await transport.closeSnapshot()?.cause
            XCTAssertEqual(closeCause, .writeFailure)
            await transport.disconnect()
        }

        func testSocketTransportRejectsMalformedToolArgumentsAndAnnotatesOmittedArguments() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let recorder = MCPExecutionTraceRecorder()
                MCPToolExecutionTracer.setTestSink { recorder.append($0) }

                do {
                    for toolName in ["prompt", "workspace_context"] {
                        for malformedArguments: Any in ["get", ["op", "get"]] {
                            let response = try await endpoint.client.request(
                                method: "tools/call",
                                params: [
                                    "name": toolName,
                                    "arguments": malformedArguments
                                ]
                            )
                            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
                            let object = try XCTUnwrap(
                                JSONSerialization.jsonObject(with: data) as? [String: Any]
                            )
                            let error = try XCTUnwrap(object["error"] as? [String: Any])
                            XCTAssertEqual((error["code"] as? NSNumber)?.intValue, -32603, toolName)
                            XCTAssertNil(object["result"], toolName)
                        }
                        XCTAssertFalse(recorder.snapshot().contains {
                            $0.toolName == toolName && $0.phase == .started
                        }, toolName)

                        // Omitted arguments still need an injected transport identity so dispatch can
                        // correlate the SDK-decoded request with its originating socket frame.
                        let requestID = endpoint.client.nextRequestIDForTesting()
                        let identityClaim = MCPExecutionOneShotSignal<JSONRPCBridgeID>()
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting { connectionID, requestID in
                            guard connectionID == endpoint.connectionID else { return }
                            identityClaim.signal(requestID)
                        }
                        let response = try await endpoint.client.request(
                            method: "tools/call",
                            params: ["name": toolName]
                        )
                        let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
                        let object = try XCTUnwrap(
                            JSONSerialization.jsonObject(with: data) as? [String: Any]
                        )
                        XCTAssertNotNil(object["result"], toolName)
                        XCTAssertNil(object["error"], toolName)
                        let claimedRequestID = await identityClaim.wait()
                        XCTAssertEqual(
                            claimedRequestID,
                            .number(Int64(requestID)),
                            toolName
                        )
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    }

                    MCPToolExecutionTracer.setTestSink(nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testRelativePromptExportReportsResolvedMultiRootDestination() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let context = fixture.contextA
                let window = context.window
                let owner = fixture.rootURL.appendingPathComponent("ExportRoot", isDirectory: true)
                do {
                    let previousDisplay = window.promptManager.filePathDisplayOption
                    defer { window.promptManager.filePathDisplayOption = previousDisplay }
                    let endpoint = try fixture.endpointA()
                    try FileManager.default.createDirectory(at: owner.appendingPathComponent("reports"), withIntermediateDirectories: true)
                    try "*.ignored.md\n".write(to: owner.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
                    try "seed".write(to: owner.appendingPathComponent("reports/seed.txt"), atomically: true, encoding: .utf8)
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths.append(owner.path)
                    window.workspaceManager.workspaces[index].composeTabs[0].promptText = Self.exportReadbackPrompt
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let roots = await window.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                    let root = try XCTUnwrap(roots.first { $0.standardizedFullPath == owner.standardizedFileURL.path })
                    XCTAssertEqual(roots.count, 2)
                    let loadedService = await window.workspaceFileContextStore.fileSystemServiceForTesting(rootID: root.id)
                    let service = try XCTUnwrap(loadedService)

                    for display in [FilePathDisplay.full, .relative] {
                        window.promptManager.filePathDisplayOption = display
                        for (toolName, isIgnored) in [(MCPWindowToolName.prompt, false), (MCPWindowToolName.workspaceContext, true)] {
                            let suffix = isIgnored ? ".ignored.md" : ".md"
                            let relativePath = "reports/\(display.rawValue)\(suffix)"
                            let target = owner.appendingPathComponent(relativePath)
                            let expected = display == .full ? target.standardizedFileURL.path : "\(root.name)/\(relativePath)"
                            try await Self.assertExportReadback(
                                endpoint, tool: toolName, input: relativePath, target: target, expectedPath: expected
                            )
                            let eligibility = await service.catalogRegularFileEligibility(relativePath: relativePath)
                            XCTAssertEqual(eligibility, isIgnored ? .ineligible(.ignored) : .eligible)
                        }
                    }
                } catch {
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        func testRelativePromptExportFallsBackWhenLiteralPathShadowsRootAlias() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let context = fixture.contextA
                let window = context.window
                let owner = fixture.rootURL.appendingPathComponent("App")
                let peer = context.rootURL
                do {
                    let previousDisplay = window.promptManager.filePathDisplayOption
                    defer { window.promptManager.filePathDisplayOption = previousDisplay }
                    let fm = FileManager.default
                    for directory in ["reports", "App/reports/dir_collision.md"] {
                        try fm.createDirectory(at: owner.appendingPathComponent(directory), withIntermediateDirectories: true)
                    }
                    try fm.createDirectory(at: peer.appendingPathComponent("App/App"), withIntermediateDirectories: true)
                    try "seed".write(to: owner.appendingPathComponent("reports/seed.txt"), atomically: true, encoding: .utf8)
                    try "seed".write(to: owner.appendingPathComponent("App/seed.txt"), atomically: true, encoding: .utf8)
                    try "/App/reports/export.md\n".write(to: owner.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
                    try "WRONG_SAME_ROOT".write(to: owner.appendingPathComponent("App/reports/export.md"), atomically: true, encoding: .utf8)
                    try fm.createSymbolicLink(atPath: owner.appendingPathComponent("App/reports/link.md").path, withDestinationPath: "missing")
                    try "WRONG_PEER_ROOT".write(to: peer.appendingPathComponent("App/App/out.md"), atomically: true, encoding: .utf8)

                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths.append(owner.path)
                    window.workspaceManager.workspaces[index].composeTabs[0].promptText = Self.exportReadbackPrompt
                    let endpoint = try fixture.endpointA()
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    window.promptManager.filePathDisplayOption = .relative
                    for (tool, input) in [
                        (MCPWindowToolName.prompt, "reports/export.md"),
                        (MCPWindowToolName.workspaceContext, "reports/dir_collision.md"),
                        (MCPWindowToolName.workspaceContext, "reports/link.md"),
                        (MCPWindowToolName.prompt, "App/out.md")
                    ] {
                        let target = owner.appendingPathComponent(input)
                        try await Self.assertExportReadback(
                            endpoint, tool: tool, input: input, target: target, expectedPath: target.standardizedFileURL.path
                        )
                    }
                } catch {
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        func testPromptExportWaitsForTheRootChosenByAnAliasAcrossNestedRoots() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let context = fixture.contextA
                let window = context.window
                let parent = fixture.rootURL.appendingPathComponent("ExportParent")
                let nested = parent.appendingPathComponent("Nested")
                let target = nested.appendingPathComponent("receipt.md")
                let ingress = MCPPromptExportPhaseProbe()
                do {
                    let previousDisplay = window.promptManager.filePathDisplayOption
                    defer { window.promptManager.filePathDisplayOption = previousDisplay }
                    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths.append(contentsOf: [parent.path, nested.path])
                    window.workspaceManager.workspaces[index].composeTabs[0].promptText = Self.exportReadbackPrompt
                    let endpoint = try fixture.endpointA()
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let store = window.workspaceFileContextStore
                    let roots = await store.rootRefs(scope: .visibleWorkspace)
                    let parentRoot = try XCTUnwrap(roots.first { $0.standardizedFullPath == parent.standardizedFileURL.path })
                    XCTAssertTrue(roots.contains { $0.standardizedFullPath == nested.standardizedFileURL.path })
                    let parentID = parentRoot.id
                    window.promptManager.filePathDisplayOption = .full
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .afterDurableWrite else { return }
                        await store.setAppliedIngressDidCaptureWatermarksHandler { watermarks in
                            XCTAssertEqual(Set(watermarks.keys), [parentID])
                            await ingress.recordEntry()
                        }
                    }
                    defer { MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil) }
                    let response = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "export", "path": "\(parentRoot.name)/Nested/receipt.md", "_rawJSON": true]
                    )
                    let exported = try XCTUnwrap(Self.toolResultObject(response)["export"] as? [String: Any], response.rawJSON)
                    XCTAssertEqual(exported["path"] as? String, target.standardizedFileURL.path)
                    let ingressCount = await ingress.entryCount()
                    XCTAssertEqual(ingressCount, 1)
                    XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains(Self.exportReadbackPrompt))
                    await store.setAppliedIngressDidCaptureWatermarksHandler(nil)
                } catch {
                    await window.workspaceFileContextStore.setAppliedIngressDidCaptureWatermarksHandler(nil)
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        private static let exportReadbackPrompt = "Verify the exported prompt can be read using its receipt path."

        private static func assertExportReadback(
            _ endpoint: PersistentMCPTestEndpoint, tool: String, input: String, target: URL, expectedPath: String
        ) async throws {
            let response = try await endpoint.callTool(name: tool, arguments: ["op": "export", "path": input, "_rawJSON": true])
            let exported = try XCTUnwrap(toolResultObject(response)["export"] as? [String: Any], response.rawJSON)
            let path = try XCTUnwrap(exported["path"] as? String)
            XCTAssertEqual(path, expectedPath)
            let content = try String(contentsOf: target, encoding: .utf8)
            XCTAssertTrue(content.contains(exportReadbackPrompt), content)
            let read = try await endpoint.callTool(name: "read_file", arguments: ["path": path, "_rawJSON": true])
            XCTAssertEqual(try toolResultObject(read)["content"] as? String, content, read.rawJSON)
        }

        func testExportFailsClosedForStaleBoundRootAndDetachedCollidingRootViaPublicProviders() async throws {
            for toolName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let window = fixture.contextA.window
                    let registry = try XCTUnwrap(window.workspaceRuntimeRegistry)
                    let holder = await registry.acquire(workspaceID: fixture.contextA.workspaceID, viewportID: .headless(UUID()))
                    let store = holder.runtime.fileContextStore
                    let collidingBaseName = fixture.contextA.rootURL.lastPathComponent
                    let collidingRootB = fixture.rootURL
                        .appendingPathComponent("visible-collision", isDirectory: true)
                        .appendingPathComponent(collidingBaseName, isDirectory: true)
                    let detachedExportURL = fixture.contextA.rootURL.appendingPathComponent("stale-detached-\(toolName).md")
                    let visibleExportURL = collidingRootB.appendingPathComponent("visible-export-\(toolName).md")
                    var retention: WorkspaceFileContextStore.RootRetention?
                    do {
                        try FileManager.default.createDirectory(at: collidingRootB, withIntermediateDirectories: true)
                        try "visible b\n".write(
                            to: collidingRootB.appendingPathComponent("VisibleB.txt"),
                            atomically: true,
                            encoding: .utf8
                        )
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let setResponse = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "set", "text": "RPCE_PUBLIC_EXPORT_\(toolName)"]
                        )
                        XCTAssertFalse(setResponse.rawJSON.contains("\"isError\":true"), setResponse.rawJSON)

                        XCTAssertTrue(window.workspaceFileContextStore === store)
                        let rootID = try await fixture.contextA.activePrimaryRootID()
                        retention = try await store.retainRoots(ids: [rootID])

                        let tabB = UUID()
                        var workspaceB = WorkspaceModel(
                            name: "Visible Colliding B",
                            repoPaths: [collidingRootB.path]
                        )
                        workspaceB.isEphemeral = true
                        workspaceB.composeTabs = [
                            ComposeTabState(id: tabB, name: "Visible Colliding B", promptText: "RPCE_VISIBLE_EXPORT_\(toolName)")
                        ]
                        workspaceB.activeComposeTabID = tabB
                        window.workspaceManager.workspaces.append(workspaceB)

                        let client = DomainWorkspaceAuthorityClient(
                            store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                            windowID: window.windowID
                        )
                        _ = try await client.registerForRead(
                            workspaceB,
                            fileURL: collidingRootB.appendingPathComponent("fixture-b.repoprompt-workspace")
                        )
                        let switched = await window.workspaceManager.switchWorkspace(
                            to: workspaceB,
                            saveState: false,
                            reason: "detach-a-while-retained-export-test"
                        )
                        XCTAssertTrue(switched.didSwitch)
                        XCTAssertFalse(window.workspaceFileContextStore === store)
                        XCTAssertTrue(try XCTUnwrap(retention).rootLifetimesAreCurrent)
                        window.promptManager.loadComposeTabsFromWorkspace(workspaceB, syncPromptText: true)

                        // 1. Endpoint still explicitly bound to detached Workspace A (stale frozenFileToolAuthority)
                        // must fail closed without writing stripped content into detached retained root A.
                        let staleResponse = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": detachedExportURL.path,
                                "operation_id": "stale-bound-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let stalePayload = try Self.toolResultObject(staleResponse)
                        XCTAssertEqual(stalePayload["is_error"] as? Bool, true, staleResponse.rawJSON)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: detachedExportURL.path))

                        // 2. Rebind to visible Workspace B (same root basename as retained-detached root A):
                        // export targeting detached A must still fail, while export targeting B succeeds
                        // with non-colliding display path.
                        let rebindResponse = try await endpoint.callTool(
                            name: "bind_context",
                            arguments: ["op": "bind", "context_id": tabB.uuidString]
                        )
                        let rebindText = try Self.toolResultText(rebindResponse)
                        XCTAssertFalse(rebindText.contains("Error:"), rebindText)
                        await window.mcpServer.routeResources.settleRoutingPublications()
                        window.promptManager.filePathDisplayOption = .relative

                        let detachedTargetResponse = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": detachedExportURL.path,
                                "operation_id": "detached-target-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let detachedTargetPayload = try Self.toolResultObject(detachedTargetResponse)
                        XCTAssertEqual(detachedTargetPayload["is_error"] as? Bool, true, detachedTargetResponse.rawJSON)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: detachedExportURL.path))

                        let visibleTargetResponse = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": visibleExportURL.path,
                                "operation_id": "visible-target-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let visibleTargetPayload = try Self.toolResultObject(visibleTargetResponse)
                        XCTAssertNotEqual(visibleTargetPayload["is_error"] as? Bool, true, visibleTargetResponse.rawJSON)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: visibleExportURL.path))
                        let visibleWritten = try String(contentsOf: visibleExportURL, encoding: .utf8)
                        XCTAssertTrue(visibleWritten.contains("RPCE_VISIBLE_EXPORT_\(toolName)"), visibleWritten)
                        let visibleResultText = try Self.toolResultText(visibleTargetResponse)
                        XCTAssertTrue(visibleResultText.contains("visible-export-\(toolName).md"), visibleResultText)
                        XCTAssertFalse(visibleResultText.contains("\(collidingBaseName)/visible-export-\(toolName).md"), visibleResultText)

                        if let retention {
                            await store.releaseRootRetention(retention)
                        }
                        await registry.release(viewportID: holder.viewportID)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        if let retention {
                            await store.releaseRootRetention(retention)
                        }
                        await registry.release(viewportID: holder.viewportID)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }

        private static let expectedExportPhaseTrace = [
            "prompt_export.selection_drain:started",
            "prompt_export.selection_drain:completed",
            "prompt_export.preset_resolution:started",
            "prompt_export.preset_resolution:completed",
            "prompt_export.content_assembly:started",
            "prompt_export.content_assembly:completed",
            "prompt_export.metadata_assembly:started",
            "prompt_export.metadata_assembly:completed",
            "prompt_export.destination_authorization:started",
            "prompt_export.destination_authorization:completed",
            "prompt_export.durable_write:started",
            "prompt_export.durable_write:completed",
            "prompt_export.ingress_wait:started",
            "prompt_export.ingress_wait:completed",
            "prompt_export.reply_assembly:started",
            "prompt_export.reply_assembly:completed",
            "prompt_export.formatting:started",
            "prompt_export.formatting:completed",
            "prompt_export.publication:started",
            "prompt_export.publication:completed"
        ]

        private static func prepareCanonicalReadFixture(
            _ fixture: PersistentMCPTestFixture,
            endpoint: PersistentMCPTestEndpoint,
            context: PersistentMCPTestContext
        ) async throws {
            try await fixture.registerDomainWorkspace(context)
            await fixture.networkManager.debugSetDomainPeerIdentityForTesting(
                connectionID: endpoint.connectionID,
                identity: .verified(
                    processID: Int(getpid()),
                    fingerprint: "test:verified:pr4-canonical-read"
                )
            )
            try await activateWorkspace(for: context)
            let bind = try await endpoint.callTool(
                name: "bind_context",
                arguments: ["op": "bind", "context_id": context.tabID.uuidString]
            )
            let object = try responseObject(from: bind)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            XCTAssertNotEqual(result["isError"] as? Bool, true)
            await context.window.mcpServer.routeResources.settleRoutingPublications()
        }

        private static func prepareProtectedExportFixture(
            _ fixture: PersistentMCPTestFixture,
            endpoint: PersistentMCPTestEndpoint
        ) async throws {
            let context = fixture.contextA
            let workspace = try XCTUnwrap(
                context.window.workspaceManager.workspaces.first { $0.id == context.workspaceID }
            )
            let client = DomainWorkspaceAuthorityClient(
                store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                windowID: context.window.windowID
            )
            _ = try await client.registerForRead(
                workspace,
                fileURL: context.rootURL.appendingPathComponent("fixture.repoprompt-workspace")
            )
            await fixture.networkManager.debugSetDomainPeerIdentityForTesting(
                connectionID: endpoint.connectionID,
                identity: .verified(
                    processID: Int(getpid()),
                    fingerprint: "test:verified:prompt-export-watchdog"
                )
            )
            try await activateWorkspace(for: context)
            let bindResponse = try await endpoint.callTool(
                name: "bind_context",
                arguments: ["op": "bind", "context_id": context.tabID.uuidString]
            )
            let bindText = try toolResultText(bindResponse)
            XCTAssertFalse(bindText.contains("Error:"), bindText)
            await context.window.mcpServer.routeResources.settleRoutingPublications()
        }

        private static func assertPromptExportDelayedWatchdogCompletion(
            toolName: String,
            timeoutMode: String? = nil,
            completionInstant: Duration,
            expectsTimeout: Bool
        ) async throws {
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
                let watchdogInstallationGate = MCPExecutionIgnoringCancellationGate()
                let providerGate = MCPExecutionIgnoringCancellationGate()
                let watchdogInstallationEntered = MCPExecutionOneShotSignal<Void>()
                let providerEntered = MCPExecutionOneShotSignal<Void>()
                let hostCompleted = MCPExecutionOneShotSignal<Duration>()
                let scenario = expectsTimeout ? "post-deadline" : "pre-deadline"
                let timeoutModeLabel = timeoutMode ?? "ordinary"
                let operationID = "delayed-watchdog-\(timeoutModeLabel)-\(scenario)-\(toolName)-\(UUID().uuidString)"
                let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                let initialHostActiveInvocationCount = await domainHost.snapshot().activeInvocationCount
                var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                var pendingError: Error?

                @MainActor
                func cleanup() async throws {
                    await providerGate.release()
                    await watchdogInstallationGate.release()
                    if let responseTask {
                        responseTask.cancel()
                        _ = try? await responseTask.value
                    }
                    await manager.debugSetAfterPromptExportProviderEntryForTesting(nil)
                    await manager.debugSetAfterPromptExportHostCompletionForTesting(nil)
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil)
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
                    await manager.debugSetAfterPromptExportProviderEntryForTesting {
                        hookedConnectionID,
                        hookedToolName in
                        guard hookedConnectionID == connectionID,
                              hookedToolName == toolName
                        else { return }
                        watchdogInstallationEntered.signal(())
                        await watchdogInstallationGate.enterAndWait()
                    }
                    await manager.debugSetAfterPromptExportHostCompletionForTesting {
                        hookedConnectionID,
                        hookedToolName,
                        instant in
                        guard hookedConnectionID == connectionID,
                              hookedToolName == toolName
                        else { return }
                        hostCompleted.signal(instant)
                    }
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .beforeDurableWrite else { return }
                        providerEntered.signal(())
                        await providerGate.enterAndWait()
                    }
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
                    await watchdogInstallationEntered.wait()
                    await providerEntered.wait()
                    let preCompletionSleeperCount = await clock.sleeperCount()
                    XCTAssertEqual(preCompletionSleeperCount, 0)

                    try await clock.advanceWithoutSleepers(by: completionInstant)
                    await providerGate.release()
                    let recordedCompletionInstant = await hostCompleted.wait()
                    XCTAssertEqual(recordedCompletionInstant, completionInstant)

                    let watchdogInstallationInstant = MCPTimeoutPolicy.promptExportExecutionDeadline
                        + .nanoseconds(1)
                    if completionInstant < watchdogInstallationInstant {
                        try await clock.advanceWithoutSleepers(
                            by: watchdogInstallationInstant - completionInstant
                        )
                    }
                    XCTAssertEqual(clock.currentTime(), watchdogInstallationInstant)
                    await watchdogInstallationGate.release()

                    let response = try await activeResponseTask.value
                    responseTask = nil
                    if expectsTimeout {
                        let payload = try Self.toolResultObject(response)
                        XCTAssertEqual(payload["code"] as? String, "tool_execution_timeout")
                        XCTAssertEqual(payload["settlement"] as? String, "success")
                        XCTAssertEqual(payload["mutation_state"] as? String, "applied")
                        XCTAssertEqual(payload["retryable"] as? Bool, false)
                        XCTAssertEqual(payload["operation_id"] as? String, operationID)
                        XCTAssertEqual(payload["tool"] as? String, toolName)
                    } else {
                        XCTAssertFalse(response.rawJSON.contains("\"isError\":true"), response.rawJSON)
                        XCTAssertFalse(response.rawJSON.contains("tool_execution_timeout"), response.rawJSON)
                    }
                    XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
                    let record = try await Self.journalRecord(operationID: operationID)
                    XCTAssertEqual(record.toolName, toolName)
                    XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)
                    let hostActiveInvocationCount = await domainHost.snapshot().activeInvocationCount
                    XCTAssertEqual(hostActiveInvocationCount, initialHostActiveInvocationCount)
                    let finalSleeperCount = await clock.sleeperCount()
                    XCTAssertEqual(finalSleeperCount, 0)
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

        private static func journalRecord(operationID: String) async throws -> DomainMutationJournalRecord {
            let snapshot = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
            return try XCTUnwrap(
                snapshot.recordSnapshots.last { $0.operationID == operationID },
                "Missing mutation journal record for \(operationID)"
            )
        }

        private static func activateWorkspace(for context: PersistentMCPTestContext) async throws {
            let workspace = try XCTUnwrap(
                context.window.workspaceManager.workspaces.first { $0.id == context.workspaceID }
            )
            await context.window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "MCPToolExecutionWatchdogIntegrationTests"
            )
            context.window.promptManager.loadComposeTabsFromWorkspace(
                workspace,
                syncPromptText: true
            )
        }

        private static func waitUntil(
            timeout: Duration = .seconds(10),
            condition: () async -> Bool
        ) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while clock.now < deadline {
                if await condition() {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return await condition()
        }

        private static func cleanupEndpoint(
            _ endpoint: PersistentMCPTestEndpoint,
            manager: ServerNetworkManager
        ) async {
            endpoint.client.close()
            await endpoint.connectionManager.stop()
            await manager.debugRemoveConnection(endpoint.connectionID)
            await manager.debugClearPersistedRoutingState(for: endpoint.clientName)
        }

        private static func toolResultText(_ response: PersistentMCPTestRPCResponse) throws -> String {
            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            return content.compactMap { $0["text"] as? String }.joined()
        }

        private static func toolResultObject(_ response: PersistentMCPTestRPCResponse) throws -> [String: Any] {
            let text = try toolResultText(response)
            let data = try XCTUnwrap(text.data(using: .utf8))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        private static func assertSocketClosed(
            _ task: Task<PersistentMCPTestRPCResponse, Error>,
            request: String = "request"
        ) async {
            do {
                _ = try await task.value
                XCTFail("Expected socket closure for \(request)")
            } catch PersistentMCPTestSocketClient.ClientError.closed {
                // Expected.
            } catch {
                XCTFail("Expected socket closure for \(request), got \(error)")
            }
        }

        private static func watchdogTerminalError(
            from response: PersistentMCPTestRPCResponse
        ) throws -> [String: Any] {
            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
            return try XCTUnwrap(object["error"] as? [String: Any])
        }

        private static func fillSocketSendBuffer(fd: Int32) throws -> Int {
            let filler = [UInt8](repeating: UInt8(ascii: "x"), count: 4 * 1024)
            var totalWritten = 0
            while true {
                let written = filler.withUnsafeBytes { bytes in
                    Darwin.write(fd, bytes.baseAddress, bytes.count)
                }
                if written > 0 {
                    totalWritten += written
                    continue
                }
                if written < 0, errno == EINTR {
                    continue
                }
                if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    return totalWritten
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        private static func drainBytes(count: Int, from fd: Int32) throws {
            var remaining = count
            var buffer = [UInt8](repeating: 0, count: 4 * 1024)
            while remaining > 0 {
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, min(bytes.count, remaining))
                }
                if byteCount < 0, errno == EINTR {
                    continue
                }
                guard byteCount > 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                remaining -= byteCount
            }
        }

        private static func readBytesUntilEOF(from fd: Int32) throws -> Data {
            var received = Data()
            for _ in 0 ..< 10 {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                let pollResult = Darwin.poll(&descriptor, 1, 100)
                if pollResult < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard pollResult > 0 else { continue }

                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, bytes.count)
                }
                if byteCount < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if byteCount == 0 {
                    return received
                }
                received.append(contentsOf: buffer.prefix(byteCount))
            }
            throw NSError(
                domain: "MCPExportWatchdogIntegrationTests",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Expected socket EOF after fail-closed partial write."]
            )
        }

        private static func readJSONLines(from fd: Int32, expectedCount: Int) throws -> [Data] {
            var pending = Data()
            var frames: [Data] = []
            for _ in 0 ..< 10 where frames.count < expectedCount {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pollResult = Darwin.poll(&descriptor, 1, 100)
                if pollResult < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard pollResult > 0 else { continue }

                var buffer = [UInt8](repeating: 0, count: 4 * 1024)
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, bytes.count)
                }
                if byteCount < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard byteCount > 0 else { break }
                pending.append(contentsOf: buffer.prefix(byteCount))
                while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                    frames.append(Data(pending[..<newline]))
                    pending.removeSubrange(...newline)
                }
            }
            guard frames.count == expectedCount else {
                throw NSError(
                    domain: "MCPExportWatchdogIntegrationTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Expected \(expectedCount) JSON line(s), received \(frames.count)."]
                )
            }
            return frames
        }

        nonisolated static func responseObject(from response: PersistentMCPTestRPCResponse) throws -> [String: Any] {
            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id)
            XCTAssertNil(object["error"])
            return object
        }
    }

    private final class MCPResponseDeliveryManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: Duration = .zero
        private var writtenByteCount = 0

        func value() -> Duration {
            lock.withLock { now }
        }

        func recordProgress(bytesWritten: Int, advancingTo instant: Duration) {
            lock.withLock {
                writtenByteCount += bytesWritten
                now = max(now, instant)
            }
        }

        func progressBytes() -> Int {
            lock.withLock { writtenByteCount }
        }

        func advance(to instant: Duration) {
            lock.withLock { now = max(now, instant) }
        }
    }

    private final class PR4CanonicalInvocationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var capturedPackets: [ToolInvocationContext] = []
        private var capturedFailures: [MCPInvocationContextFailure] = []

        func capture(toolName: String, windowID: Int) {
            do {
                let packet = try MCPInvocationContextBridge.require(toolName: toolName, expectedWindowID: windowID)
                lock.withLock { capturedPackets.append(packet) }
            } catch {
                if let failure = error as? MCPInvocationContextFailure {
                    lock.withLock { capturedFailures.append(failure) }
                } else {
                    XCTFail("Unexpected invocation capture error: \(error)")
                }
            }
        }

        func packets() -> [ToolInvocationContext] {
            lock.withLock { capturedPackets }
        }

        func failures() -> [MCPInvocationContextFailure] {
            lock.withLock { capturedFailures }
        }
    }

    private final class MCPExecutionTraceRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [MCPToolExecutionTraceEvent] = []

        func append(_ event: MCPToolExecutionTraceEvent) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }

        func snapshot() -> [MCPToolExecutionTraceEvent] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    private actor MCPPromptExportPhaseProbe {
        private var count = 0

        func recordEntry() {
            count += 1
        }

        func entryCount() -> Int {
            count
        }

        func recordEntryAndReturnCount() -> Int {
            count += 1
            return count
        }
    }

    private final class MCPExecutionOneShotSignal<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value?
        private var waiter: CheckedContinuation<Value, Never>?

        func signal(_ value: Value) {
            lock.lock()
            precondition(self.value == nil, "Execution signal fired more than once")
            self.value = value
            let waiter = waiter
            self.waiter = nil
            lock.unlock()
            waiter?.resume(returning: value)
        }

        func wait() async -> Value {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let value {
                    lock.unlock()
                    continuation.resume(returning: value)
                    return
                }
                precondition(waiter == nil, "Execution signal has multiple waiters")
                waiter = continuation
                lock.unlock()
            }
        }
    }

    private actor MCPToolEventObserverProbe {
        private var called = 0
        private var completed = 0

        func recordCalled() {
            called += 1
        }

        func recordCompleted() {
            completed += 1
        }

        func calledCount() -> Int {
            called
        }

        func completedCount() -> Int {
            completed
        }
    }

    /// The entered signal is emitted only after the release continuation exists.
    /// This deliberately has no polling or sleeps; the caller owns its XCTest deadline.
    private actor MCPQueuedPolicyAdmissionGate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false

        var isHolding: Bool {
            waiter != nil
        }

        func hold(onRegistered: @Sendable () -> Void) async {
            guard !released else { return }
            await withCheckedContinuation { continuation in
                waiter = continuation
                onRegistered()
            }
        }

        func release() {
            released = true
            let registered = waiter
            waiter = nil
            registered?.resume()
        }
    }

    private enum MCPQueuedPolicyFixtureError: Error {
        case admissionNotReached
    }

    final class MCPProviderEntryCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }

        var value: Int {
            lock.withLock { count }
        }
    }

    actor MCPExecutionIgnoringCancellationGate {
        private static let synchronizationTimeout: Duration = .seconds(10)

        private var count = 0
        private var released = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            count += 1
            guard !released else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func waitUntilEntered(
            count expected: Int,
            timeout: Duration = synchronizationTimeout
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while count < expected {
                try Task.checkCancellation()
                guard clock.now < deadline else {
                    throw MCPExecutionWatchdogIntegrationFixtureError.gateDidNotEnter(
                        expected: expected,
                        actual: count
                    )
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func enteredCount() -> Int {
            count
        }

        func release() {
            released = true
            releaseWaiters.forEach { $0.resume() }
            releaseWaiters.removeAll()
        }
    }

    private enum MCPExecutionWatchdogIntegrationFixtureError: Error {
        case cooperativeGateCancellationNotObserved
        case cooperativeGateDidNotEnter
        case gateDidNotEnter(expected: Int, actual: Int)
    }

    actor ExecutionWatchdogSchedulingGate {
        private let blockedPoint: MCPToolExecutionWatchdogSchedulingPoint
        private var isOpen = false
        private var producedPoints: [MCPToolExecutionWatchdogSchedulingPoint] = []
        private var productionWaiters: [(
            MCPToolExecutionWatchdogSchedulingPoint,
            CheckedContinuation<Void, Never>
        )] = []
        private var consumptionPauseWaiters: [CheckedContinuation<Void, Never>] = []
        private var blockedContinuations: [CheckedContinuation<Void, Never>] = []

        init(blocking blockedPoint: MCPToolExecutionWatchdogSchedulingPoint) {
            self.blockedPoint = blockedPoint
        }

        func eventDidProduce(_ point: MCPToolExecutionWatchdogSchedulingPoint) {
            producedPoints.append(point)
            let ready = productionWaiters.filter { $0.0 == point }
            productionWaiters.removeAll { $0.0 == point }
            ready.forEach { $0.1.resume() }
        }

        func waitUntilProduced(_ point: MCPToolExecutionWatchdogSchedulingPoint) async {
            if producedPoints.contains(point) { return }
            await withCheckedContinuation { continuation in
                productionWaiters.append((point, continuation))
            }
        }

        func beforeEventConsumption(_ point: MCPToolExecutionWatchdogSchedulingPoint) async {
            guard point == blockedPoint, !isOpen else { return }
            let waiters = consumptionPauseWaiters
            consumptionPauseWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                blockedContinuations.append(continuation)
            }
        }

        func waitUntilConsumptionPaused() async {
            if !blockedContinuations.isEmpty { return }
            await withCheckedContinuation { continuation in
                consumptionPauseWaiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let continuations = blockedContinuations
            blockedContinuations.removeAll()
            continuations.forEach { $0.resume() }
        }

        func pendingTaskCount() -> Int {
            blockedContinuations.count + productionWaiters.count + consumptionPauseWaiters.count
        }
    }

    private final class ProtectedMutationSettlementProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var settlements: [DomainProtectedMutationSettlement] = []

        func record(_ settlement: DomainProtectedMutationSettlement) {
            lock.lock()
            settlements.append(settlement)
            lock.unlock()
        }

        func snapshot() -> [DomainProtectedMutationSettlement] {
            lock.lock()
            defer { lock.unlock() }
            return settlements
        }
    }

    private final class ProtectedMutationBindingInvocationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var invoked = false

        var wasInvoked: Bool {
            lock.lock()
            defer { lock.unlock() }
            return invoked
        }

        func recordInvocation() {
            lock.lock()
            invoked = true
            lock.unlock()
        }
    }

    private actor ExportPhaseSignal {
        private var marked = false
        func mark() {
            marked = true
        }

        func isMarked() -> Bool {
            marked
        }
    }

    private final class ExportHandlerPhaseRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [MCPToolExecutionHandlerPhaseSnapshot] = []
        func append(_ snapshot: MCPToolExecutionHandlerPhaseSnapshot) {
            lock.withLock { snapshots.append(snapshot) }
        }

        func trace() -> [String] {
            lock.withLock { snapshots.map { "\($0.phase.rawValue):\($0.transition.rawValue)" } }
        }
    }

    actor MCPSharedServerTestLease {
        struct Ownership {}
        static let shared = MCPSharedServerTestLease()
        private var occupied = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        /// Runs live policy fixtures against their own listener when a desktop debug app is open.
        func withIsolatedBootstrapSocket<T>(_ operation: (Ownership) async throws -> T) async throws -> T {
            try await withLease { owner in
                let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
                    .appendingPathComponent("rpce-test-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                )
                defer { try? FileManager.default.removeItem(at: directory) }
                let socket = directory.appendingPathComponent("mcp.sock")
                let manager = ServerNetworkManager.shared
                await manager.stop()
                try await manager.debugInstallBootstrapSocketURLOverride(socket)

                let result: Result<T, Error>
                do { result = try await .success(operation(owner)) } catch { result = .failure(error) }

                await manager.stop()
                try await manager.debugRestoreBootstrapSocketURLOverride(expected: socket)
                return try result.get()
            }
        }

        func withLease<T>(_ operation: (Ownership) async throws -> T) async throws -> T {
            if occupied { await withCheckedContinuation { waiters.append($0) } }
            occupied = true
            let baseline = await ServerNetworkManager.shared.debugTransportState()
            defer {
                if let next = waiters.first { waiters.removeFirst()
                    next.resume()
                } else { occupied = false }
            }
            let result: Result<T, Error>
            do { result = try await .success(operation(Ownership())) } catch { result = .failure(error) }
            let manager = ServerNetworkManager.shared
            let observed = await manager.debugTransportState()
            if baseline.isRunning {
                if !observed.isRunning { await manager.start() }
                await manager.setEnabled(baseline.isEnabled)
            } else {
                if observed.isRunning { await manager.stop() }
                await manager.setEnabled(baseline.isEnabled)
            }
            return try result.get()
        }
    }

    @MainActor
    final class PersistentMCPTestFixture {
        let networkManager = ServerNetworkManager.shared
        let rootURL: URL
        let contextA: PersistentMCPTestContext
        let contextB: PersistentMCPTestContext
        private let storage: WorkspaceFixtureStorage
        private var primaryPersistentMCPTestEndpoint: PersistentMCPTestEndpoint?
        private var canonicalAgentWorkspaces: [UUID: (authority: DomainWorkspaceAuthorityClient, directory: URL)] = [:]
        private var cleanedUp = false

        private init(
            rootURL: URL,
            contextA: PersistentMCPTestContext,
            contextB: PersistentMCPTestContext,
            storage: WorkspaceFixtureStorage
        ) {
            self.storage = storage
            self.rootURL = rootURL
            self.contextA = contextA
            self.contextB = contextB
        }

        static func make(
            lease: MCPSharedServerTestLease.Ownership,
            domainRuntime: MCPDomainRuntime? = nil
        ) async throws -> PersistentMCPTestFixture {
            _ = lease
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            await ServerNetworkManager.shared.installExecutionDiagnosticsSink(AppMCPToolExecutionEventSink())
            await ServerNetworkManager.shared.installPhaseRecorderFactory(AppMCPToolExecutionHandlerPhaseRecorderFactory())

            let rootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("PersistentMCPDistinctConnectionConcurrencyTests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let windowA = if let domainRuntime {
                WindowState(domainRuntime: domainRuntime)
            } else {
                WindowState()
            }
            let windowB = if let domainRuntime {
                WindowState(domainRuntime: domainRuntime)
            } else {
                WindowState()
            }
            WindowStatesManager.shared.registerWindowState(windowA)
            WindowStatesManager.shared.registerWindowState(windowB)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            await windowA.workspaceManager.awaitInitialized()
            await windowB.workspaceManager.awaitInitialized()

            let storage = WorkspaceFixtureStorage(root: rootURL)
            var contextA: PersistentMCPTestContext?
            var contextB: PersistentMCPTestContext?
            var constructedFixture: PersistentMCPTestFixture?
            do {
                contextA = try await makeContext(
                    rootURL: rootURL.appendingPathComponent("context-a", isDirectory: true),
                    fileName: "DistinctConnectionA.swift",
                    sentinel: "let distinctMCPConnectionSentinelA = \"sentinel-a\"",
                    tabID: UUID(),
                    window: windowA,
                    storage: storage,
                    label: "A"
                )
                contextB = try await makeContext(
                    rootURL: rootURL.appendingPathComponent("context-b", isDirectory: true),
                    fileName: "DistinctConnectionB.swift",
                    sentinel: "let distinctMCPConnectionSentinelB = \"sentinel-b\"",
                    tabID: UUID(),
                    window: windowB,
                    storage: storage,
                    label: "B"
                )
                try await ensureRequiredCatalogAndEnableTransport(
                    contexts: [XCTUnwrap(contextA), XCTUnwrap(contextB)]
                )
                let fixture = try PersistentMCPTestFixture(
                    rootURL: rootURL,
                    contextA: XCTUnwrap(contextA),
                    contextB: XCTUnwrap(contextB),
                    storage: storage
                )
                constructedFixture = fixture
                fixture.primaryPersistentMCPTestEndpoint = try await PersistentMCPTestEndpoint.make(
                    label: "a",
                    networkManager: fixture.networkManager
                )
                return fixture
            } catch {
                if let constructedFixture {
                    await constructedFixture.cleanup()
                } else {
                    // Even a partially constructed context can already own startup/save work.
                    await windowB.tearDown()
                    await windowA.tearDown()
                    if let contextB { await cleanupContext(contextB) }
                    if let contextA { await cleanupContext(contextA) }
                    WindowStatesManager.shared.unregisterWindowState(windowB)
                    WindowStatesManager.shared.unregisterWindowState(windowA)
                    await storage.remove()
                    try? FileManager.default.removeItem(at: rootURL)
                }
                throw error
            }
        }

        func endpointA() throws -> PersistentMCPTestEndpoint {
            try XCTUnwrap(primaryPersistentMCPTestEndpoint)
        }

        func cleanup() async {
            guard !cleanedUp else { return }
            cleanedUp = true
            for endpoint in [primaryPersistentMCPTestEndpoint].compactMap(\.self) {
                endpoint.client.close()
                await endpoint.connectionManager.stop()
                await networkManager.debugRemoveConnection(endpoint.connectionID)
                await networkManager.clearClientConnectionPolicy(for: endpoint.clientName)
                await networkManager.debugClearPersistedRoutingState(for: endpoint.clientName)
                contextA.window.mcpServer.removeTabContext(
                    route: contextA.window.mcpServer.routeResources,
                    forConnectionID: endpoint.connectionID,
                    clientName: endpoint.clientName,
                    windowID: nil,
                    runID: nil
                )
                contextB.window.mcpServer.removeTabContext(
                    route: contextB.window.mcpServer.routeResources,
                    forConnectionID: endpoint.connectionID,
                    clientName: endpoint.clientName,
                    windowID: nil,
                    runID: nil
                )
            }
            for context in [contextB, contextA] where canonicalAgentWorkspaces[context.workspaceID] != nil {
                await context.window.agentModeViewModel.test_retireAndCancelFixture()
            }
            await contextB.window.tearDown()
            await contextA.window.tearDown()
            for (id, fixture) in canonicalAgentWorkspaces {
                await AgentSessionDataService.shared.test_drainWorkspaceSidecarIO(
                    forAgentSessionsFolder: fixture.directory.appendingPathComponent("AgentSessions", isDirectory: true)
                )
                await ChatDataService.test_drainFileSaveQueue()
                let outcome = await fixture.authority.delete(workspaceID: id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                XCTAssertEqual(outcome.disposition, .applied)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.path))
            }
            canonicalAgentWorkspaces.removeAll()
            await contextA.window.mcpServer.shutdownListener()
            await AppDomainRuntimeComposition.shared.unregister(contextB.catalogService)
            await AppDomainRuntimeComposition.shared.unregister(contextA.catalogService)
            await contextB.initialFileStore.unloadRoot(id: contextB.rootID)
            await contextA.initialFileStore.unloadRoot(id: contextA.rootID)
            contextB.window.workspaceManager.workspaces.removeAll { $0.id == contextB.workspaceID }
            contextA.window.workspaceManager.workspaces.removeAll { $0.id == contextA.workspaceID }
            WindowStatesManager.shared.unregisterWindowState(contextB.window)
            WindowStatesManager.shared.unregisterWindowState(contextA.window)
            await storage.remove()
            try? FileManager.default.removeItem(at: rootURL)
        }

        func assertCleanedUp() async throws {
            for endpoint in try [endpointA()] {
                let hasInFlightCalls = await networkManager.hasInFlightCalls(for: endpoint.connectionID)
                let selectedWindow = await networkManager.selectedWindow(for: endpoint.connectionID)
                XCTAssertFalse(hasInFlightCalls)
                XCTAssertNil(selectedWindow)
                let policy = await networkManager.debugConnectionPolicyState(for: endpoint.connectionID)
                XCTAssertTrue(policy.restrictedTools.isEmpty)
                XCTAssertTrue(policy.additionalTools.isEmpty)
                XCTAssertEqual(policy.purpose, .unknown)
                XCTAssertNil(policy.windowID)
                let pendingPolicies = await networkManager.debugPendingPolicySnapshot(for: endpoint.clientName)
                XCTAssertTrue(pendingPolicies.isEmpty)
                XCTAssertEqual(contextA.window.mcpServer.connectionBindingSnapshot(route: contextA.window.mcpServer.routeResources, forConnection: endpoint.connectionID).bindingKind, .unbound)
                XCTAssertEqual(contextB.window.mcpServer.connectionBindingSnapshot(route: contextB.window.mcpServer.routeResources, forConnection: endpoint.connectionID).bindingKind, .unbound)
                do {
                    _ = try await endpoint.client.request(method: "tools/list", params: [:])
                    XCTFail("closed socket unexpectedly accepted a request")
                } catch PersistentMCPTestSocketClient.ClientError.closed {
                    // Expected.
                } catch {
                    XCTFail("closed socket failed with unexpected error: \(error)")
                }
            }
        }

        private static func makeContext(
            rootURL: URL,
            fileName: String,
            sentinel: String,
            tabID: UUID,
            window: WindowState,
            storage: WorkspaceFixtureStorage,
            label: String
        ) async throws -> PersistentMCPTestContext {
            let sourceDirectory = rootURL.appendingPathComponent("Sources", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            let fileURL = sourceDirectory.appendingPathComponent(fileName)
            try "\(sentinel)\n".write(to: fileURL, atomically: true, encoding: .utf8)
            var configuredWorkspace = WorkspaceModel(
                name: "Distinct MCP Connection \(label)",
                repoPaths: [rootURL.path]
            )
            configuredWorkspace.isEphemeral = true
            configuredWorkspace = storage.isolate(configuredWorkspace)
            configuredWorkspace.composeTabs = [
                ComposeTabState(id: tabID, name: "Distinct MCP Connection \(label)")
            ]
            configuredWorkspace.activeComposeTabID = tabID
            window.workspaceManager.workspaces.append(configuredWorkspace)
            let rootRecord = try await WorkspaceRootLoadTestSupport.loadRootMatchingCurrentFileSystemSettings(
                in: window,
                path: rootURL.path
            )
            let exactHit = await WorkspaceReadableFileService(store: window.workspaceFileContextStore)
                .resolveExactAbsoluteWorkspaceCatalogHit(fileURL.path, rootScope: .visibleWorkspace)
            guard exactHit?.standardizedFullPath == fileURL.path else {
                throw ClientFixtureError.exactAbsoluteCatalogMiss
            }
            let catalogService = window.mcpServer.windowMCPToolCatalogService
            try await AppDomainRuntimeComposition.shared.register(catalogService)
            return PersistentMCPTestContext(
                rootURL: rootURL,
                fileURL: fileURL,
                rootID: rootRecord.id,
                window: window,
                workspaceID: configuredWorkspace.id,
                tabID: tabID,
                sentinel: sentinel,
                catalogService: catalogService
            )
        }

        private static func ensureRequiredCatalogAndEnableTransport(
            contexts: [PersistentMCPTestContext]
        ) async throws {
            let snapshot = await AppDomainRuntimeComposition.shared.catalogSnapshot()
            let globalsReady = MCPGlobalToolName.orderedToolNames.allSatisfy { toolName in
                snapshot.activeScopesByToolName[toolName]?.contains(.application) == true
            }
            let windowsReady = contexts.allSatisfy { context in
                let scope = MCPDomainToolRegistrationScope.window(id: context.window.windowID)
                return MCPAppToolGroup.orderedToolNames.allSatisfy { toolName in
                    snapshot.activeScopesByToolName[toolName]?.contains(scope) == true
                }
            }
            guard globalsReady, windowsReady else {
                throw ClientFixtureError.routingServiceUnavailable
            }

            // Direct socketpair requests require advertisement even after an earlier
            // fixture performed full shutdown. The enclosing shared-server lease records
            // and restores the inherited transport state; this fixture never owns global
            // registration handles.
            await ServerNetworkManager.shared.setEnabled(true)
        }

        /// The Agent transport tests create real workspace carriers, not routing-only overlays.
        func commitCanonicalAgentWorkspace(
            _ candidate: WorkspaceModel, in context: PersistentMCPTestContext
        ) async throws -> WorkspaceModel {
            precondition(candidate.id == context.workspaceID && canonicalAgentWorkspaces[candidate.id] == nil)
            var workspace = candidate
            workspace.isEphemeral = false
            workspace.customStoragePath = nil
            let sandbox = try WorkspaceTestProcessSandbox.validate()
            let runtime = AppDomainRuntimeComposition.shared.runtime
            let root = runtime.configuration.workspaceStorageDirectory
            let window = context.window
            // Durable admission requires the document and its sidecars to share the registered directory.
            let fileURL = window.workspaceManager.workspaceFileURL(for: workspace, baseRoot: root)
            let directory = fileURL.deletingLastPathComponent()
            let agentRoot = await AgentSessionDataService.shared.test_workspaceRootURL()
            let sidecars = window.workspaceManager.workspaceDirectory(for: workspace, baseRoot: agentRoot)
            guard directory.resolvingSymlinksInPath().path.hasPrefix(sandbox.path + "/"),
                  sidecars.standardizedFileURL.path == directory.standardizedFileURL.path,
                  !FileManager.default.fileExists(atPath: directory.path)
            else { throw MCPError.internalError("Agent fixture requires a fresh, sandboxed authority directory shared with its sidecars.") }
            let authority = DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore, windowID: window.windowID, metadataPathPolicy: runtime.configuration.metadataPathPolicy
            )
            let committed = try await authority.create(workspace, fileURL: fileURL)
            guard committed.disposition == .applied else {
                throw MCPError.internalError("Agent fixture workspace commit refused: \(committed.diagnostic ?? committed.disposition.rawValue)")
            }
            canonicalAgentWorkspaces[workspace.id] = (authority, directory)
            window.workspaceManager.workspaces.removeAll { $0.id == workspace.id && $0.isEphemeral }
            let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await projection.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            return try XCTUnwrap(window.workspaceManager.workspace(withID: workspace.id))
        }

        func registerDomainWorkspace(_ context: PersistentMCPTestContext) async throws {
            let workspace = try XCTUnwrap(
                context.window.workspaceManager.workspaces.first { $0.id == context.workspaceID }
            )
            try await registerDomainWorkspace(
                workspace,
                rootURL: context.rootURL,
                windowID: context.window.windowID
            )
        }

        func registerDomainWorkspace(
            _ workspace: WorkspaceModel,
            rootURL: URL,
            windowID: Int
        ) async throws {
            let client = DomainWorkspaceAuthorityClient(
                store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                windowID: windowID
            )
            _ = try await client.registerForRead(
                workspace,
                fileURL: rootURL.appendingPathComponent("fixture.repoprompt-workspace")
            )
        }

        private static func cleanupContext(_ context: PersistentMCPTestContext) async {
            await AppDomainRuntimeComposition.shared.unregister(context.catalogService)
            await context.initialFileStore.unloadRoot(id: context.rootID)
            context.window.workspaceManager.workspaces.removeAll { $0.id == context.workspaceID }
            try? FileManager.default.removeItem(at: context.rootURL)
        }
    }

    @MainActor
    final class PersistentMCPTestContext {
        let rootURL: URL
        let fileURL: URL
        let initialFileStore: WorkspaceFileContextStore
        let rootID: UUID
        let window: WindowState
        let workspaceID: UUID
        let tabID: UUID
        let sentinel: String
        let catalogService: MCPAppToolCatalogRegistration

        func activePrimaryRootID() async throws -> UUID {
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspaceID)
            let root = await window.workspaceFileContextStore.exactRootRef(path: rootURL.path, kind: .primaryWorkspace)
            return try XCTUnwrap(root).id
        }

        init(
            rootURL: URL,
            fileURL: URL,
            rootID: UUID,
            window: WindowState,
            workspaceID: UUID,
            tabID: UUID,
            sentinel: String,
            catalogService: MCPAppToolCatalogRegistration
        ) {
            self.rootURL = rootURL
            self.fileURL = fileURL
            initialFileStore = window.workspaceFileContextStore
            self.rootID = rootID
            self.window = window
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.sentinel = sentinel
            self.catalogService = catalogService
        }
    }

    final class PersistentMCPTestEndpoint: @unchecked Sendable {
        let connectionID: UUID
        let clientName: String
        let client: PersistentMCPTestSocketClient
        let connectionManager: BootstrapSocketConnectionManager

        private init(
            connectionID: UUID,
            clientName: String,
            client: PersistentMCPTestSocketClient,
            connectionManager: BootstrapSocketConnectionManager
        ) {
            self.connectionID = connectionID
            self.clientName = clientName
            self.client = client
            self.connectionManager = connectionManager
        }

        static func make(
            label: String,
            networkManager: ServerNetworkManager,
            clientName overrideClientName: String? = nil,
            useProductionAgentAdmission: Bool = false,
            verifyHelper: Bool = false,
            sessionToken overrideSessionToken: String? = nil,
            runBindingTicket: String? = nil,
            autoApproveController: ServerController? = nil,
            requiredToolNames: Set<String> = [
                MCPWindowToolName.readFile,
                MCPWindowToolName.search,
                "bind_context"
            ],
            retryCatalogDiscoveryForRunID: UUID? = nil,
            beforeInitialToolList: (@Sendable (PersistentMCPTestSocketClient) async throws -> Void)? = nil
        ) async throws -> PersistentMCPTestEndpoint {
            let connectionID = UUID()
            let sessionToken = overrideSessionToken ?? "persistent-mcp-distinct-\(label)-\(UUID().uuidString)"
            let clientName = overrideClientName ?? "persistent-mcp-distinct-\(label)-\(UUID().uuidString)"
            if !useProductionAgentAdmission { await networkManager.debugClearPersistedRoutingState(for: clientName) }
            var socketFDs = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &socketFDs) == 0 else {
                throw PersistentMCPTestSocketClient.ClientError.posix(operation: "socketpair", code: errno)
            }
            var noSigPipe: Int32 = 1
            guard Darwin.setsockopt(
                socketFDs[0],
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout.size(ofValue: noSigPipe))
            ) == 0 else {
                let code = errno
                Darwin.close(socketFDs[0])
                Darwin.close(socketFDs[1])
                throw PersistentMCPTestSocketClient.ClientError.posix(operation: "setsockopt(SO_NOSIGPIPE)", code: code)
            }
            let client = PersistentMCPTestSocketClient(fd: socketFDs[0])
            let manager = try BootstrapSocketConnectionManager(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: Int(getpid()),
                observedKernelPeerPID: Int(getpid()),
                clientName: clientName,
                purpose: .unknown,
                codeMapsDisabled: false,
                connectedFD: socketFDs[1],
                parentManager: networkManager
            )
            let endpoint = PersistentMCPTestEndpoint(
                connectionID: connectionID,
                clientName: clientName,
                client: client,
                connectionManager: manager
            )
            await networkManager.debugRegisterConnectionForSocketFixture(
                connectionID: connectionID,
                connection: manager,
                clientName: clientName,
                sessionToken: sessionToken,
                bootstrapPeerPID: Int(getpid())
            )
            if let runBindingTicket {
                await networkManager.debugSetBootstrapRunBindingTicketForTesting(
                    runBindingTicket,
                    connectionID: connectionID
                )
            }
            let catalogChanges = AsyncStream<Void>.makeStream()
            defer { catalogChanges.continuation.finish() }
            if useProductionAgentAdmission {
                client.observeNotifications { data in
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       object["method"] as? String == "notifications/tools/list_changed"
                    {
                        catalogChanges.continuation.yield(())
                    }
                }
            }
            let startTask = Task {
                try await manager.start { clientInfo in
                    guard clientInfo.name == clientName else { return false }
                    if let autoApproveController {
                        guard await autoApproveController.test_authorizeConnection(
                            connectionID: connectionID,
                            clientName: clientInfo.name
                        ) else { return false }
                    }
                    if useProductionAgentAdmission {
                        if verifyHelper {
                            guard await networkManager.authorizeAutomaticAppManagedAgentAdmission(
                                connectionID: connectionID, clientName: clientName, verifiedBundledHelperPID: Int(getpid())
                            ) else { return false }
                        }
                        // Substitute only the human socket approval. Readiness, lifecycle,
                        // run-policy admission and route installation are production-owned.
                        return await networkManager.debugCompleteApprovedAgentInitialization(
                            clientName: clientName, connectionID: connectionID,
                            sessionToken: sessionToken, clientPid: Int(getpid())
                        )
                    }
                    _ = await networkManager.debugApplyPendingPolicy(
                        clientName: clientName,
                        connectionID: connectionID,
                        clientPid: Int(getpid()),
                        bootstrapClientName: clientInfo.name
                    )
                    return true
                }
            }
            do {
                let initialize = try await client.request(
                    method: "initialize",
                    params: [
                        "protocolVersion": "2025-11-25",
                        "capabilities": [:],
                        "clientInfo": [
                            "name": clientName,
                            "version": "persistent-mcp-distinct-connection-concurrency-test"
                        ]
                    ]
                )
                _ = try MCPExportWatchdogIntegrationTests.responseObject(from: initialize)
                try await startTask.value
                try client.sendNotification(method: "notifications/initialized", params: [:])
                try await beforeInitialToolList?(client)
                let initialNames = try await endpoint.requestToolNames(
                    ordinal: 1, trigger: .initial, retryRunID: retryCatalogDiscoveryForRunID, networkManager: networkManager
                )
                let missing = requiredToolNames.subtracting(initialNames ?? [])
                if initialNames == nil || !missing.isEmpty {
                    guard useProductionAgentAdmission else {
                        throw ClientFixtureError.requiredToolsMissing(missing.sorted())
                    }
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            var notifications = catalogChanges.stream.makeAsyncIterator()
                            var ordinal = 1
                            var names = initialNames
                            var didRetry = false
                            while true {
                                let trigger: CatalogListTrigger
                                if names == nil, !didRetry {
                                    // The resumed peer may honor one explicit retry from the server.
                                    didRetry = true
                                    trigger = .protocolRetry
                                } else {
                                    guard await notifications.next() != nil else {
                                        throw ClientFixtureError.requiredToolsMissing(missing.sorted())
                                    }
                                    trigger = .listChanged
                                }
                                ordinal += 1
                                names = try await endpoint.requestToolNames(
                                    ordinal: ordinal, trigger: trigger,
                                    retryRunID: retryCatalogDiscoveryForRunID, networkManager: networkManager
                                )
                                if let names, requiredToolNames.isSubset(of: names) { return }
                            }
                        }
                        group.addTask {
                            try await Task.sleep(for: .seconds(10))
                            throw ClientFixtureError.requiredToolsMissing(missing.sorted())
                        }
                        defer { group.cancelAll() }
                        _ = try await group.next()
                    }
                }
                return endpoint
            } catch {
                startTask.cancel()
                client.close()
                await manager.stop()
                await networkManager.debugRemoveConnection(connectionID)
                if !useProductionAgentAdmission { await networkManager.debugClearPersistedRoutingState(for: clientName) }
                _ = try? await startTask.value
                throw error
            }
        }

        func callTool(
            name: String,
            arguments: [String: Any],
            timeoutSeconds: Int = 10
        ) async throws -> PersistentMCPTestRPCResponse {
            try await client.request(
                method: "tools/call",
                params: [
                    "name": name,
                    "arguments": arguments
                ],
                timeoutSeconds: timeoutSeconds
            )
        }

        private enum CatalogListTrigger: String {
            case initial
            case listChanged
            case protocolRetry
        }

        private func requestToolNames(
            ordinal: Int,
            trigger: CatalogListTrigger,
            retryRunID: UUID?,
            networkManager: ServerNetworkManager
        ) async throws -> Set<String>? {
            let response = try await client.request(method: "tools/list", params: [:])
            guard let retryRunID else { return try Set(Self.toolNames(from: response)) }

            let decoded = try JSONDecoder().decode(MCP.Response<ListTools>.self, from: Data(response.rawJSON.utf8))
            guard decoded.id == .number(response.id) else { throw PersistentMCPTestSocketClient.ClientError.invalidResponse }
            switch decoded.result {
            case let .success(result):
                return Set(result.tools.map(\.name))
            case let .failure(.internalError(detail)) where detail == "Tool catalog not ready. Please retry.":
                let mappedRunID = await networkManager.debugCachedRunID(for: connectionID)
                let route = await networkManager.cachedModelRunRoute(connectionID: connectionID)
                print(
                    "MCP catalog retry requested ordinal=\(ordinal) trigger=\(trigger.rawValue) rpcID=\(response.id)"
                        + " connection=\(connectionID) expectedRun=\(retryRunID) mappedRun=\(mappedRunID?.uuidString ?? "nil")"
                        + " window=\(route.map { String($0.windowID) } ?? "nil") routingGeneration=\(route.map { String($0.routingAuthorityGeneration) } ?? "nil")"
                        + " lifecycleGeneration=\(route.map { String($0.connectionLifecycleGeneration) } ?? "nil")"
                )
                guard mappedRunID == retryRunID, route.map({ $0.runID == retryRunID }) ?? true else {
                    throw ClientFixtureError.catalogRouteChanged(connectionID: connectionID, expectedRunID: retryRunID, mappedRunID: mappedRunID)
                }
                return nil
            case let .failure(error):
                throw error
            }
        }

        private static func toolNames(from response: PersistentMCPTestRPCResponse) throws -> [String] {
            let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
            return tools.compactMap { $0["name"] as? String }
        }
    }

    struct PersistentMCPTestRPCResponse {
        let id: Int
        let rawJSON: String
    }

    final class PersistentMCPTestSocketClient: @unchecked Sendable {
        enum ClientError: Error {
            case closed
            case duplicateRequestID(Int)
            case invalidResponse
            case posix(operation: String, code: Int32)
            case timedOut(Int)
            case unexpectedResponseID(Int)
        }

        private let writeQueue = DispatchQueue(label: "PersistentMCPDistinctConnectionConcurrencyTests.write")
        private let readQueue = DispatchQueue(label: "PersistentMCPDistinctConnectionConcurrencyTests.read")
        private let stateLock = NSLock()
        private var fd: Int32
        private var nextRequestID = 1
        private struct InterceptingResponse {
            let continuation: CheckedContinuation<String, Error>
            var task: Task<Void, Never>?
        }

        private var pending: [Int: CheckedContinuation<String, Error>] = [:]
        private var timeoutTasks: [Int: Task<Void, Never>] = [:]
        private var responseInterceptors: [Int: @Sendable (String) async throws -> String] = [:]
        private var interceptingResponses: [Int: InterceptingResponse] = [:]
        private var isClosed = false
        private var notificationObserver: (@Sendable (Data) -> Void)?

        func observeNotifications(_ observer: @escaping @Sendable (Data) -> Void) {
            withStateLock { notificationObserver = observer }
        }

        init(fd: Int32) {
            self.fd = fd
            readQueue.async { [weak self] in
                self?.readerLoop()
            }
        }

        deinit {
            close()
        }

        func close() {
            close(with: ClientError.closed)
        }

        func nextRequestIDForTesting() -> Int {
            withStateLock { nextRequestID }
        }

        func installResponseInterceptor(
            for requestID: Int,
            interceptor: @escaping @Sendable (String) async throws -> String
        ) {
            withStateLock {
                responseInterceptors[requestID] = interceptor
            }
        }

        func sendNotification(method: String, params: [String: Any]) throws {
            try sendJSON([
                "jsonrpc": "2.0",
                "method": method,
                "params": params
            ])
        }

        func request(method: String, params: [String: Any], timeoutSeconds: Int = 10) async throws -> PersistentMCPTestRPCResponse {
            let id = allocateRequestID()
            let rawJSON = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    var registered = false
                    do {
                        let timeoutTask = Task { [weak self] in
                            do {
                                try await Task.sleep(for: .seconds(timeoutSeconds))
                                guard !Task.isCancelled else { return }
                                self?.failRequest(id: id, error: ClientError.timedOut(id))
                            } catch is CancellationError {
                                return
                            } catch {
                                return
                            }
                        }
                        do {
                            try register(continuation, timeoutTask: timeoutTask, for: id)
                            registered = true
                            try Task.checkCancellation()
                            try sendJSON([
                                "jsonrpc": "2.0",
                                "id": id,
                                "method": method,
                                "params": params
                            ])
                        } catch {
                            timeoutTask.cancel()
                            throw error
                        }
                    } catch {
                        if registered {
                            // Once registered, only the pending map owns the resume; if
                            // failPending finds nothing, close() already resumed it.
                            failPending(id: id, error: error)
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                self.failRequest(id: id, error: CancellationError())
            }
            return PersistentMCPTestRPCResponse(id: id, rawJSON: rawJSON)
        }

        private func allocateRequestID() -> Int {
            withStateLock {
                defer { nextRequestID += 1 }
                return nextRequestID
            }
        }

        private func register(
            _ continuation: CheckedContinuation<String, Error>,
            timeoutTask: Task<Void, Never>,
            for id: Int
        ) throws {
            try withStateLock {
                guard !isClosed, fd >= 0 else { throw ClientError.closed }
                guard pending[id] == nil else { throw ClientError.duplicateRequestID(id) }
                pending[id] = continuation
                timeoutTasks[id] = timeoutTask
            }
        }

        private func sendJSON(_ object: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            line.append(0x0A)
            try writeQueue.sync {
                var written = 0
                while written < line.count {
                    let activeFD = withStateLock { isClosed ? -1 : fd }
                    guard activeFD >= 0 else { throw ClientError.closed }
                    let result = line.withUnsafeBytes { bytes in
                        Darwin.write(activeFD, bytes.baseAddress?.advanced(by: written), line.count - written)
                    }
                    if result > 0 {
                        written += result
                        continue
                    }
                    if result < 0, errno == EINTR { continue }
                    throw ClientError.posix(operation: "write", code: errno)
                }
            }
        }

        private func readerLoop() {
            var buffer = MCPNewlineFrameBuffer()
            while true {
                let activeFD = withStateLock { isClosed ? -1 : fd }
                guard activeFD >= 0 else { return }
                var descriptor = pollfd(fd: activeFD, events: Int16(POLLIN), revents: 0)
                let pollResult = Darwin.poll(&descriptor, 1, 100)
                if pollResult == 0 {
                    if withStateLock({ isClosed }) { return }
                    continue
                }
                if pollResult < 0 {
                    if errno == EINTR { continue }
                    if withStateLock({ isClosed }) { return }
                    close(with: ClientError.posix(operation: "poll", code: errno))
                    return
                }
                if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0,
                   descriptor.revents & Int16(POLLIN) == 0
                {
                    close(with: ClientError.closed)
                    return
                }
                if withStateLock({ isClosed }) { return }
                var bytes = [UInt8](repeating: 0, count: 4096)
                let readCount = bytes.withUnsafeMutableBytes { storage in
                    Darwin.read(activeFD, storage.baseAddress, storage.count)
                }
                if readCount > 0 {
                    buffer.append(contentsOf: bytes.prefix(readCount))
                    while let line = buffer.nextFrame() {
                        guard handle(line) else { return }
                    }
                    continue
                }
                if readCount == 0 {
                    close(with: ClientError.closed)
                    return
                }
                if errno == EINTR { continue }
                if withStateLock({ isClosed }) { return }
                close(with: ClientError.posix(operation: "read", code: errno))
                return
            }
        }

        private func handle(_ line: Data) -> Bool {
            do {
                let object = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                guard let object else { throw ClientError.invalidResponse }
                if let rawID = object["id"] {
                    guard let id = (rawID as? NSNumber)?.intValue else { throw ClientError.invalidResponse }
                    let pendingResponse = takePendingResponse(id: id)
                    guard let continuation = pendingResponse.continuation else {
                        throw ClientError.unexpectedResponseID(id)
                    }
                    guard let rawJSON = String(data: line, encoding: .utf8) else { throw ClientError.invalidResponse }
                    guard let interceptor = pendingResponse.interceptor else {
                        continuation.resume(returning: rawJSON)
                        return true
                    }
                    guard pendingResponse.isIntercepting else {
                        continuation.resume(throwing: ClientError.closed)
                        return false
                    }
                    let task = Task { [weak self] in
                        do {
                            let intercepted = try await interceptor(rawJSON)
                            _ = self?.completeIntercepting(id: id, returning: intercepted)
                        } catch {
                            if self?.failIntercepting(id: id, error: error) == true {
                                self?.close(with: error)
                            }
                        }
                    }
                    installInterceptingTask(id: id, task: task)
                    return true
                }
                guard object["method"] as? String != nil else {
                    throw ClientError.invalidResponse
                }
                let observer = withStateLock { notificationObserver }
                observer?(line)
                return true
            } catch {
                close(with: error)
                return false
            }
        }

        private func takePending(id: Int) -> CheckedContinuation<String, Error>? {
            let snapshot = withStateLock {
                let continuation = pending.removeValue(forKey: id)
                responseInterceptors.removeValue(forKey: id)
                let timeoutTask = continuation == nil ? nil : timeoutTasks.removeValue(forKey: id)
                return (continuation, timeoutTask)
            }
            snapshot.1?.cancel()
            return snapshot.0
        }

        private func installInterceptingTask(id: Int, task: Task<Void, Never>) {
            let shouldCancelTask = withStateLock {
                guard var response = interceptingResponses[id] else { return true }
                response.task = task
                interceptingResponses[id] = response
                return false
            }
            if shouldCancelTask { task.cancel() }
        }

        private func takeIntercepting(
            id: Int,
            cancelInterceptorTask: Bool
        ) -> InterceptingResponse? {
            let snapshot = withStateLock {
                let response = interceptingResponses.removeValue(forKey: id)
                let timeoutTask = response == nil ? nil : timeoutTasks.removeValue(forKey: id)
                let interceptorTask = cancelInterceptorTask ? response?.task : nil
                return (response, timeoutTask, interceptorTask)
            }
            snapshot.1?.cancel()
            snapshot.2?.cancel()
            return snapshot.0
        }

        private func takePendingResponse(
            id: Int
        ) -> (
            continuation: CheckedContinuation<String, Error>?,
            interceptor: (@Sendable (String) async throws -> String)?,
            isIntercepting: Bool
        ) {
            let snapshot = withStateLock {
                let continuation = pending.removeValue(forKey: id)
                let interceptor = responseInterceptors.removeValue(forKey: id)
                let isIntercepting = continuation != nil && interceptor != nil && !isClosed
                if isIntercepting, let continuation {
                    interceptingResponses[id] = InterceptingResponse(continuation: continuation)
                }
                let timeoutTask = isIntercepting ? nil : timeoutTasks.removeValue(forKey: id)
                return (continuation, interceptor, isIntercepting, timeoutTask)
            }
            snapshot.3?.cancel()
            return (snapshot.0, snapshot.1, snapshot.2)
        }

        @discardableResult
        private func failPending(id: Int, error: Error) -> Bool {
            guard let continuation = takePending(id: id) else { return false }
            continuation.resume(throwing: error)
            return true
        }

        @discardableResult
        private func completeIntercepting(id: Int, returning rawJSON: String) -> Bool {
            guard let response = takeIntercepting(id: id, cancelInterceptorTask: false) else { return false }
            response.continuation.resume(returning: rawJSON)
            return true
        }

        @discardableResult
        private func failIntercepting(id: Int, error: Error) -> Bool {
            guard let response = takeIntercepting(id: id, cancelInterceptorTask: true) else { return false }
            response.continuation.resume(throwing: error)
            return true
        }

        @discardableResult
        private func failRequest(id: Int, error: Error) -> Bool {
            if failPending(id: id, error: error) { return true }
            return failIntercepting(id: id, error: error)
        }

        private func close(with error: Error) {
            let snapshot: (
                activeFD: Int32,
                pendingContinuations: [CheckedContinuation<String, Error>],
                interceptingContinuations: [CheckedContinuation<String, Error>],
                tasks: [Task<Void, Never>]
            ) = withStateLock {
                guard !isClosed else { return (-1, [], [], []) }
                isClosed = true
                let activeFD = fd
                fd = -1
                let pendingContinuations = Array(pending.values)
                let intercepting = Array(interceptingResponses.values)
                let interceptorTasks = intercepting.compactMap { response -> Task<Void, Never>? in
                    response.task
                }
                let tasks = Array(timeoutTasks.values) + interceptorTasks
                pending.removeAll()
                timeoutTasks.removeAll()
                responseInterceptors.removeAll()
                interceptingResponses.removeAll()
                let interceptingContinuations = intercepting.map { response -> CheckedContinuation<String, Error> in
                    response.continuation
                }
                return (activeFD, pendingContinuations, interceptingContinuations, tasks)
            }
            if snapshot.activeFD >= 0 { Darwin.close(snapshot.activeFD) }
            snapshot.tasks.forEach { $0.cancel() }
            for continuation in snapshot.pendingContinuations + snapshot.interceptingContinuations {
                continuation.resume(throwing: error)
            }
        }

        private func withStateLock<T>(_ operation: () throws -> T) rethrows -> T {
            stateLock.lock()
            defer { stateLock.unlock() }
            return try operation()
        }
    }

    private enum ClientFixtureError: Error {
        case catalogRouteChanged(connectionID: UUID, expectedRunID: UUID, mappedRunID: UUID?)
        case exactAbsoluteCatalogMiss
        case requiredToolsMissing([String])
        case routingServiceUnavailable
    }

    private extension ServerNetworkManager {
        func debugInstallAntigravityToolListPacerForTesting(_ pacer: MCPToolListAdmissionPacer) {
            antigravityToolListPacer.dropAllWaiters()
            antigravityToolListPacer = pacer
        }

        func debugResetAntigravityToolListPacerForTesting() {
            antigravityToolListPacer.dropAllWaiters()
            antigravityToolListPacer = MCPToolListAdmissionPacer()
        }

        func debugAntigravityToolListPacerDiagnostics() -> MCPToolListAdmissionPacer.Diagnostics {
            antigravityToolListPacer.diagnostics()
        }

        func debugIsVerifiedAntigravityListConnection(_ connectionID: UUID) -> Bool {
            guard let incarnation = runCatalogSocketIncarnation(for: connectionID) else { return false }
            return (try? MCPAntigravityListAdmissionToken.resolve(incarnation, on: self, notReady: "Not ready")) != nil
        }

        func debugResolveDuringPolicyApplication(connectionID: UUID, runID: UUID) throws {
            guard let socket = runCatalogSocketIncarnation(for: connectionID) else { return }
            let prior = pendingPolicyApplicationIDByRunID.updateValue(UUID(), forKey: runID)
            defer { pendingPolicyApplicationIDByRunID[runID] = prior }
            _ = try MCPAntigravityListAdmissionToken.resolve(socket, on: self, notReady: "Policy pending")
        }

        func debugChangeAdmissionWorkspace(for runID: UUID) {
            guard let state = runPolicyStateByRunID[runID] else { return }
            seedRunPolicyState(
                runID: runID,
                windowID: state.windowID,
                workspaceID: UUID(),
                tabID: state.tabID,
                restrictedTools: state.restrictedTools,
                additionalTools: state.additionalTools,
                purpose: state.purpose,
                taskLabelKind: state.taskLabelKind,
                allowsAgentExternalControlTools: state.allowsAgentExternalControlTools,
                updatedAt: state.updatedAt.addingTimeInterval(1),
                cleanupReceipt: state.cleanupReceipt
            )
        }

        func debugRunCatalogCausalWatermark(for runID: UUID) -> UInt64? {
            runCatalogCausalWatermarkByRunID[runID]
        }

        @discardableResult
        func debugInitializeRunCatalogCausalWatermark(for runID: UUID) -> UInt64 {
            currentOrInitializeRunCatalogCausalWatermark(for: runID)
        }

        func debugSetBeforeToolListChangedSendForTesting(_ hook: (@Sendable (UUID) async -> Void)?) {
            toolListDebugHooks.beforeToolListChangedSend = hook
        }

        func debugSetBeforeAntigravityPacerWaitForTesting(_ hook: (@Sendable (UUID, UUID) async -> Void)?) {
            toolListDebugHooks.beforeAntigravityPacerWait = hook
        }

        func debugSetBeforeConnectionTerminateForTesting(_ hook: (@Sendable (UUID) async -> Void)?) {
            toolListDebugHooks.beforeConnectionTerminate = hook
        }

        func debugBatchBroadcastToolListChangedForTesting(
            count: Int,
            affectedWindowIDs: Set<Int>? = nil
        ) async {
            for _ in 0 ..< max(0, count) {
                await broadcastToolListChanged(affectedWindowIDs: affectedWindowIDs)
            }
        }

        func debugToolListChangedPendingForcedCount(for connectionID: UUID) -> Int {
            toolListChangedDeliveries.pendingForcedCount(for: connectionID)
        }

        func debugHasToolListChangedDeliveriesForTesting(connectionID: UUID?) -> Bool {
            toolListChangedDeliveries.hasDeliveries(for: connectionID)
        }
    }

#endif
