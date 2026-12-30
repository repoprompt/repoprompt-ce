import Foundation
import os
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptWorkspaceContext
import XCTest

/// Headless runner adapter, driven through the real `HeadlessAgentModeRunner`.
///
/// Assertions read the `AgentMessage` that actually crossed `streamAgentMessage`, so a regression
/// that stops composing, composes at the wrong point, or mutates the wrong channel is caught at the
/// provider boundary rather than in a re-implementation of it.
@MainActor
final class AgentSessionLinkHeadlessRunnerPromptAdapterTests: XCTestCase {
    private var harnesses: [AgentSessionLinkRunnerHarness] = []

    override func tearDown() {
        harnesses.removeAll()
        super.tearDown()
    }

    private func makeHarness(
        provider: AgentSessionLinkCapturingHeadlessProvider,
        stubSystemPrompt: String = "BASE INSTRUCTIONS"
    ) -> AgentSessionLinkRunnerHarness {
        let harness = AgentSessionLinkRunnerHarness(
            stubSystemPrompt: stubSystemPrompt,
            headlessProviderFactory: { _, _ in provider }
        )
        harnesses.append(harness)
        return harness
    }

    /// Drives the real `HeadlessAgentModeRunner` directly.
    ///
    /// No shipping agent kind routes to this runner through `AgentModeRunComposition.startRun` (Codex,
    /// Claude-compatible, and ACP kinds each go elsewhere), so constructing the runner is the only way
    /// to exercise its adapter and acceptance boundary.
    private func startRun(
        _ harness: AgentSessionLinkRunnerHarness,
        session: AgentModeViewModel.TabSession,
        message: String,
        localComposerCandidate: UUID? = nil,
        providerLaunchInput: AgentProviderLaunchInput? = nil
    ) async {
        let runner = harness.makeHeadlessRunner()
        await harness.resources.fulfill(runner.prepareRun(
            tabID: session.tabID,
            session: session,
            providerLaunchInput: providerLaunchInput,
            initialUserMessage: message,
            initialMessageForRun: message,
            attachments: [],
            makeLease: { runID in harness.makeLease(runID: runID, tabID: session.tabID) },
            stopFence: .init(session: session),
            localComposerCandidate: localComposerCandidate
        ))
        await session.agentTask?.value
    }

    func testHeadlessCanonicalResourcesRemainCurrentThroughFinalProviderProof() async throws {
        for change in ["current", "resourceAdmission", "resourceProof", "stopProof"] {
            let provider = AgentSessionLinkCapturingHeadlessProvider()
            let harness = makeHarness(provider: provider)
            let session = try harness.makeBoundSession(agent: .claudeCode)
            let command = try harness.startCommand(for: session)
            var resourcesCurrent = true
            var validations = 0
            let input = try AgentProviderLaunchInput(
                origin: command, workspace: harness.workspace, bindings: [],
                resourcesAreCurrent: { resourcesCurrent }, validateResources: {
                    validations += 1
                    if change == "resourceAdmission", validations == 2 { resourcesCurrent = false }
                    return resourcesCurrent
                }
            )
            harness.beforeProviderInputProof = {
                if change == "resourceProof" { resourcesCurrent = false }
                if change == "stopProof" { session.stopState.invalidateScheduledStarts() }
            }
            await startRun(harness, session: session, message: "Exact host input", providerLaunchInput: input)
            let messages = await provider.messages
            XCTAssertEqual(messages.count, change == "current" ? 1 : 0, change)
            XCTAssertGreaterThanOrEqual(validations, 2, change)
            XCTAssertNil(session.agentTask, "Refused original input must settle its producer: \(change)")
        }
    }

    func testCompletedHeadlessProviderDisposalCleansOnlyItsOriginatingRegistration() async throws {
        for replaceRegistration in [false, true] {
            let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
            let disposal = TestReleaseFence(name: "headless original provider disposal")
            defer { disposal.release() }
            let provider = AgentSessionLinkCapturingHeadlessProvider(
                beforeStream: { runID in
                    guard let runID, let generation = await MCPRoutingWaiter.generation(runID: runID) else {
                        XCTFail("The actual runner must acquire its owned routing registration before dispatch")
                        return
                    }
                    await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
                },
                onDispose: { await disposal.enterAndWait() }
            )
            let harness = makeHarness(provider: provider)
            let session = harness.makeSession(agent: .openCode)
            let barrier = AgentRunTerminalCommitBarrier()
            let runner = HeadlessAgentModeRunner(hooks: harness.hooks, terminalCommitBarrier: barrier)
            let request = await runner.prepareRun(
                tabID: session.tabID, session: session,
                initialUserMessage: "complete original run", initialMessageForRun: "complete original run",
                attachments: [], makeLease: { runID in
                    MCPBootstrapLease(
                        spec: .agentMode(tabID: session.tabID, runID: runID, gateID: UUID(), windowID: route.identity.routeID, agent: .openCode),
                        routingOwner: route
                    )
                }
            )
            let ownership = try XCTUnwrap(session.activeRunOwnership)
            let runID = try XCTUnwrap(session.runID)
            await harness.resources.fulfill(request)
            await disposal.waitUntilEntered()
            try await AsyncTestWait.waitUntil("headless terminal publication before teardown receipt") {
                !session.terminalCommitInProgress && session.activeRunOwnership == nil
            }
            let terminalReceipt = try XCTUnwrap(barrier.captureTerminalTeardown(tabID: session.tabID, lifecycle: session.runLifecycle))
            XCTAssertTrue(terminalReceipt.ownerships.contains(ownership))
            var waiterEntered = false
            var waiterCompleted = false
            let waiter = Task { @MainActor in
                waiterEntered = true
                await terminalReceipt.waitForCompletion()
                waiterCompleted = true
            }
            try await AsyncTestWait.waitUntil("original terminal receipt waiter") { waiterEntered }
            waiter.cancel()
            XCTAssertFalse(waiterCompleted, "Cancelling a waiter cannot acknowledge the held provider disposal")
            let manager = ServerNetworkManager.shared
            let originalPolicy = await manager.debugRunPolicyState(for: runID)
            XCTAssertNotNil(originalPolicy, "Successful attempt settlement does not finish provider lifetime")
            let successor: MCPBootstrapLease?
            if replaceRegistration {
                let lease = MCPBootstrapLease(
                    spec: .agentMode(tabID: session.tabID, runID: runID, gateID: UUID(), windowID: route.identity.routeID, agent: .openCode),
                    routingOwner: route
                )
                let acquired = await lease.acquire()
                XCTAssertTrue(acquired)
                successor = lease
            } else {
                successor = nil
            }
            disposal.release()
            await session.agentTask?.value
            await waiter.value
            XCTAssertTrue(waiterCompleted)
            XCTAssertEqual(session.runState, .completed)
            let finalPolicy = await manager.debugRunPolicyState(for: runID)
            XCTAssertEqual(finalPolicy != nil, replaceRegistration)
            let messages = await provider.messages
            XCTAssertEqual(messages.count, 1)
            await successor?.finishOwnedProviderRouting()
            await route.close()
        }
    }

    func testLocalInputHeadlessAcceptanceAndRetainedTransportFailureSettleExactProducerOnce() async {
        for failures in [0, 1] {
            let provider = AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: failures)
            let harness = makeHarness(provider: provider)
            let session = harness.makeSession(agent: .openCode)
            let item = AgentChatItem.user("Local retained row", sequenceIndex: 0)
            session.appendItem(item)
            let token = session.registerLocalComposerCandidate(itemID: item.id, at: 0)
            XCTAssertNil(session.items[0].userInputOrigin)
            await startRun(harness, session: session, message: item.text, localComposerCandidate: token)
            XCTAssertEqual(session.items.first(where: { $0.id == item.id })?.userInputOrigin, .localComposer)
            XCTAssertEqual(session.localInputIndex.producedThrough, 1)
            XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
            XCTAssertFalse(session.settleLocalComposerOrigin(token, disposition: .retained))
            let captured = await provider.messages
            XCTAssertEqual(captured.count, 1)
        }
    }

    func testLocalInputRealAuthorityHeadlessTransportConsumesEvenWhenStreamCreationThrows() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
        let harness = makeHarness(provider: provider)
        let session = try harness.makeBoundSession(agent: .openCode)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: harness.host, session: session)
        harness.localInputFixture = input
        addTeardownBlock { @MainActor in await input.cleanup() }
        await input.correction("HEADLESS-AUTHORITY-CORRECTION")
        await startRun(harness, session: session, message: "existing headless task")
        let firstMessages = await provider.messages
        let first = try XCTUnwrap(firstMessages.first)
        XCTAssertTrue(first.userMessage.contains("<user_input at="))
        XCTAssertTrue(first.userMessage.contains("HEADLESS-AUTHORITY-CORRECTION"))
        XCTAssertTrue(harness.acceptedClaims.isEmpty, "stream creation threw after the handoff")
        try input.assertConsumed()
        session.runState = .idle
        await startRun(harness, session: session, message: "retry existing task")
        let retryMessages = await provider.messages
        XCTAssertEqual(retryMessages.count, 2)
        XCTAssertFalse(try XCTUnwrap(retryMessages.last).userMessage.contains("HEADLESS-AUTHORITY-CORRECTION"))
        XCTAssertEqual(harness.acceptedClaims.count, 1)
    }

    // MARK: Exactly once

    func testStreamCreationCarriesExactlyOneSupplementThenGoesQuiet() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider()
        let harness = makeHarness(provider: provider)
        harness.publishInventory(revision: 1, targetCount: 2)
        let session = harness.makeSession(agent: .openCode)

        await startRun(harness, session: session, message: "headless turn")

        let captured = await provider.messages
        let first = try XCTUnwrap(captured.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            first.userMessage,
            userContent: "headless turn"
        )
        XCTAssertEqual(harness.acceptedClaims.count, 1)

        session.runState = .idle
        await startRun(harness, session: session, message: "second turn")

        let afterSecond = await provider.messages
        XCTAssertEqual(afterSecond.count, 2)
        try MonitorSupplementAssertions.assertCarriesNoSupplement(
            XCTUnwrap(afterSecond.last).userMessage
        )
        XCTAssertEqual(harness.acceptedClaims.count, 1, "one accepted revision, one acknowledgement")
        MonitorSupplementAssertions.assertNotPersisted(in: session)
    }

    // MARK: Required lane refusal

    func testHeadlessAutoWakeWithUnavailableRequiredBatchMakesNoProviderCall() async {
        let provider = AgentSessionLinkCapturingHeadlessProvider()
        let harness = makeHarness(provider: provider)
        harness.publishInventory(revision: 1, targetCount: 1)
        harness.forcedAutoWakeID = UUID()
        harness.passiveNotices = nil
        let session = harness.makeSession(agent: .openCode)

        await startRun(harness, session: session, message: "")

        let providerMessageCount = await provider.messageCount
        XCTAssertEqual(providerMessageCount, 0)
        XCTAssertTrue(harness.acceptedClaims.isEmpty)
        XCTAssertFalse(session.items.contains(where: { $0.kind == .error }))
    }

    // MARK: Stream-creation failure

    func testStreamCreationFailureLeavesTheClaimPendingForTheNextTurn() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
        let harness = makeHarness(provider: provider)
        harness.publishInventory(revision: 1, targetCount: 1)
        let session = harness.makeSession(agent: .openCode)

        await startRun(harness, session: session, message: "failing turn")

        let afterFailure = await provider.messages
        let failed = try XCTUnwrap(afterFailure.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            failed.userMessage,
            userContent: "failing turn"
        )
        XCTAssertTrue(
            harness.acceptedClaims.isEmpty,
            "a throwing stream creation is not an acceptance signal"
        )

        // The supplement is still owed, and the retry ships a byte-equivalent fragment.
        session.runState = .idle
        await startRun(harness, session: session, message: "retry turn")

        let afterRetry = await provider.messages
        let retried = try XCTUnwrap(afterRetry.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            retried.userMessage,
            userContent: "retry turn"
        )
        XCTAssertEqual(harness.acceptedClaims.count, 1)
        XCTAssertEqual(
            harness.acceptedClaims.first?.fragment,
            fragment(of: failed.userMessage),
            "a revision-stable retry must reuse the same rendered fragment"
        )
    }

    // MARK: Composition point

    func testMembershipChangeDuringLeaseInitializationIsReflectedAtDispatch() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider()
        let harness = makeHarness(provider: provider)
        harness.publishInventory(revision: 1, targetCount: 1)
        let session = harness.makeSession(agent: .openCode)

        // Enqueued while the runner is still synchronously on MainActor building the message, so it
        // runs during the very next suspension — the lease's `providerInitializationStarted` hop.
        // Composing before that hop would ship revision 1; composing after it ships revision 2.
        harness.onHeadlessMessageBuilt = { [weak harness] in
            harness?.onHeadlessMessageBuilt = nil
            Task { @MainActor in harness?.publishInventory(revision: 2, targetCount: 5) }
        }

        await startRun(harness, session: session, message: "headless turn")

        let captured = await provider.messages
        let message = try XCTUnwrap(captured.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            message.userMessage,
            userContent: "headless turn"
        )
        XCTAssertTrue(
            message.userMessage.contains("count=\"5\""),
            "membership changed during the lease hop must reach the provider"
        )
        XCTAssertEqual(harness.acceptedClaims.first?.linkSetRevision, 2)
    }

    // MARK: Revocation

    func testLastLinkRevocationDeliversOneClosingNoticeThenSilence() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider()
        let harness = makeHarness(provider: provider)
        harness.publishInventory(revision: 1, targetCount: 1)
        let session = harness.makeSession(agent: .openCode)

        await startRun(harness, session: session, message: "linked turn")

        harness.publishInventory(revision: 2, targetCount: 0)
        session.runState = .idle
        await startRun(harness, session: session, message: "after revoke")

        let afterRevoke = await provider.messages
        let closing = try XCTUnwrap(afterRevoke.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            closing.userMessage,
            userContent: "after revoke"
        )
        XCTAssertTrue(closing.userMessage.contains("status=\"ended\""))

        session.runState = .idle
        await startRun(harness, session: session, message: "silent turn")

        let afterSilence = await provider.messages
        try MonitorSupplementAssertions.assertCarriesNoSupplement(
            XCTUnwrap(afterSilence.last).userMessage
        )
        XCTAssertEqual(harness.acceptedClaims.count, 2, "inventory once, closing notice once")
    }

    // MARK: System prompt channel

    func testClaudeCompatibleNativeSystemModeLeavesSystemPromptUntouched() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider()
        // `nativeSystemPrompt` delivery: base instructions ride the system channel.
        let harness = makeHarness(provider: provider, stubSystemPrompt: "CLAUDE BASE INSTRUCTIONS")
        harness.publishInventory(revision: 1, targetCount: 1)
        let session = harness.makeSession(agent: .openCode)

        await startRun(harness, session: session, message: "claude headless turn")

        let captured = await provider.messages
        let message = try XCTUnwrap(captured.first)
        XCTAssertEqual(message.systemPrompt, "CLAUDE BASE INSTRUCTIONS")
        XCTAssertFalse(message.systemPrompt.contains(AgentSessionLinkPrompts.envelopeTag))
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            message.userMessage,
            userContent: "claude headless turn"
        )
    }

    func testGenericHeadlessEmptySystemModeLeavesSystemPromptUntouched() async throws {
        let provider = AgentSessionLinkCapturingHeadlessProvider()
        // `userMessageXML`-with-empty-system delivery: nothing may appear in the system channel.
        let harness = makeHarness(provider: provider, stubSystemPrompt: "")
        harness.publishInventory(revision: 1, targetCount: 1)
        let session = harness.makeSession(agent: .openCode)

        await startRun(harness, session: session, message: "generic headless turn")

        let captured = await provider.messages
        let message = try XCTUnwrap(captured.first)
        XCTAssertEqual(message.systemPrompt, "")
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            message.userMessage,
            userContent: "generic headless turn"
        )
        MonitorSupplementAssertions.assertNotPersisted(in: session)
    }

    // MARK: Helpers

    private func fragment(of text: String) -> String? {
        guard let range = text.range(of: MonitorSupplementAssertions.openTag) else { return nil }
        return String(text[range.lowerBound...])
    }
}

/// ACP runner adapter, driven through the real `ACPIntegratedAgentModeRunner` and a real
/// `ACPAgentSessionController` talking to a scripted ACP server over stdio.
///
/// Capture happens in the provider's `buildPromptBlocks`, which the controller invokes inside
/// `prompt`, so every assertion reads the message that actually reached `controller.prompt`.
@MainActor
final class AgentSessionLinkACPRunnerPromptAdapterTests: XCTestCase {
    private var harnesses: [AgentSessionLinkRunnerHarness] = []
    private var temporaryURLs: [URL] = []

    override func tearDown() {
        harnesses.removeAll()
        for url in temporaryURLs {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryURLs.removeAll()
        super.tearDown()
    }

    private struct Fixture {
        let harness: AgentSessionLinkRunnerHarness
        let provider: AgentSessionLinkCapturingACPProvider
        let session: AgentModeViewModel.TabSession
        let request: ACPRunRequest
        let workspacePath: String
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionLinkACPRunner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryURLs.append(url)
        return url
    }

    private func makeFixture(
        agentKind: AgentProviderKind = .openCode,
        providerID: ACPProviderID = .openCode,
        failPromptsContaining: String? = nil
    ) throws -> Fixture {
        let workspace = try makeTemporaryDirectory()
        let scriptURL = try AgentSessionLinkACPServerScript.write(to: workspace)
        var environment: [String: String] = [:]
        if let failPromptsContaining {
            environment["ACP_FAIL_PROMPTS_CONTAINING"] = failPromptsContaining
        }
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: providerID,
            commandPath: scriptURL.path,
            environment: environment
        )
        let harness = AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            acpProviderFactory: { _, _ in provider },
            workspacePath: workspace.path
        )
        harnesses.append(harness)
        let session = try harness.makeBoundSession(agent: agentKind)
        let request = ACPRunRequest(
            agentKind: agentKind,
            modelString: nil,
            workspacePath: workspace.path,
            resumeSessionID: nil,
            attachments: [],
            taskLabelKind: nil
        )
        return Fixture(
            harness: harness,
            provider: provider,
            session: session,
            request: request,
            workspacePath: workspace.path
        )
    }

    private func enqueueOverseerMessage(in fixture: Fixture) {
        let observerEndpoint = fixture.harness.promptEpoch.endpoint
        let targetEndpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        fixture.harness.publishInventory(AgentSessionLinkPromptInventory(
            observerSessionID: observerEndpoint.sessionID,
            linkSetRevision: 1,
            items: [.init(
                targetSessionID: targetEndpoint.sessionID,
                displayName: "Worker",
                capabilityNames: ["poll", "read", "send_when_idle", "wait"],
                reference: ref
            )]
        ))
        var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observerEndpoint)
        reducer.enable(
            samples: [.init(reference: ref, targetEndpoint: targetEndpoint, targetSessionID: targetEndpoint.sessionID, displayName: "Worker", status: .idle, idleForSend: true)],
            linkSetRevision: 1
        )
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(
                reference: ref, sourceEndpoint: targetEndpoint, linkSetRevision: 1,
                body: String(repeating: "m", count: 16000)
            ),
            .accepted
        )
        fixture.harness.passiveNotices = reducer.snapshot
        fixture.harness.allowsOverseerMessages = true
    }

    func testLocalWriterRevokedDuringProofReleasesInterruptedPredecessor() async throws {
        let fixture = try makeFixture()
        let scheduler = try AgentSessionLinkACPPromptScheduler(directory: URL(fileURLWithPath: fixture.workspacePath))
        fixture.provider.environment = ["ACP_DEFER_PROMPTS": "1", "ACP_CONTROL_FIFO": scheduler.fifoPath]
        let session = fixture.session
        let origin = try fixture.harness.startCommand(for: session)
        await fixture.harness.composition.startRun(
            tabID: session.tabID, session: session, origin: origin,
            initialUserMessage: "original", initialMessageForRun: "original", attachments: []
        )
        let controller = try XCTUnwrap(session.acpController)
        addTeardownBlock { await controller.shutdown() }
        _ = try await scheduler.waitForPrompt(1)
        var live = true
        fixture.harness.beforeProviderInputProof = { live = false }
        session.pendingACPSteeringInstructions = [.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "replacement", attachments: [], taggedFileAttachments: [], draftText: "local input",
            optimisticUserItemID: nil, createdAt: Date(),
            runtimeInputAdmission: .init(isCurrent: { live }, ownsCleanup: { true })
        )]
        let queued = await fixture.harness.service.submitQueuedACPSteeringIfSupported(session: session)
        XCTAssertTrue(queued)
        try await scheduler.waitForCancel()
        try await AsyncTestWait.waitUntil("interrupted run releases its terminal after proof refusal") {
            !session.runState.isActive && session.acpSteeringFlushTask == nil
        }
        XCTAssertFalse(live)
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertFalse(scheduler.hasPrompt(2))
        XCTAssertEqual(fixture.harness.restoredDraftTexts, ["local input"])
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    func testCancelledACPConsumerDiscardsBufferedApprovalAndCompletionWhileWriterRemainsCurrent() async throws {
        let fixture = try makeFixture()
        let session = fixture.session
        let runID = UUID()
        session.installRunID(runID)
        let attempt = session.beginRunAttempt(source: "test.acp.cancelledIngress")
        session.runState = .running
        let warmup = TestReleaseFence(name: "ACP consumer occupied")
        let projection = TestReleaseFence(name: "first result of buffered ACP batch")
        defer { warmup.release()
            projection.release()
        }
        var first = true
        fixture.harness.beforeStreamProjection = {
            if first {
                first = false
                await warmup.enterAndWait()
            } else {
                await projection.enterAndWait()
            }
        }
        let runner = ACPIntegratedAgentModeRunner(
            hooks: fixture.harness.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(), toolTrackingHooks: .noOp
        )
        // Keep the consumer in its warm-up hook until the pull *after* the
        // terminal event. The next batch then necessarily contains all three.
        let position = OSAllocatedUnfairLock(initialState: 0)
        let events = AsyncStream<NormalizedAgentRuntimeEvent>(unfolding: {
            let index = position.withLock { value in
                value += 1
                return value
            }
            switch index {
            case 1: return .stream(.init(type: "content", text: "warmup"))
            case 2:
                await warmup.waitUntilEntered()
                return .stream(.init(type: "content", text: "first"))
            case 3:
                return .approvalRequested(.init(
                    requestID: .acp("pending"), method: "session/request_permission", kind: .commandExecution,
                    threadID: "thread", turnID: "turn", itemID: "next"
                ))
            case 4: return .terminal(state: .completed, errorText: nil)
            default:
                warmup.release()
                return nil
            }
        })
        let consumer = Task { @MainActor in
            await runner.consumeEvents(events, session: session, runID: runID, runAttemptID: attempt.attemptID)
        }
        await projection.waitUntilEntered()
        consumer.cancel()
        projection.release()
        let outcome = await consumer.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.runState, .running)
        XCTAssertTrue(session.isCurrentRunAttemptForCurrentBinding(attempt))
    }

    func testAntigravityActiveSteeringRejectsOversizeMessageBeforeWriteAndRetainsNotice() async throws {
        let fixture = try makeFixture(agentKind: .antigravity, providerID: .antigravity)
        let log = URL(fileURLWithPath: fixture.workspacePath).appendingPathComponent("prompts.jsonl")
        fixture.provider.environment = ["ACP_OVERLAP_FIRST_PROMPT": "hold", "ACP_PROMPT_LOG": log.path]
        let session = fixture.session
        let origin = try fixture.harness.startCommand(for: session)
        await fixture.harness.composition.startRun(
            tabID: session.tabID, session: session, origin: origin,
            initialUserMessage: "first", initialMessageForRun: "first", attachments: []
        )
        let controller = try XCTUnwrap(session.acpController)
        addTeardownBlock { await controller.shutdown() }
        let run = try XCTUnwrap(session.agentTask)
        func promptCount() throws -> Int {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count
        }
        try await AsyncTestWait.waitUntil("First steering prompt reached the provider", timeout: 15) {
            (try? String(contentsOf: log, encoding: .utf8).contains("first")) == true
        }
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let note = "parked continuation after oversized steering"
        let owner = try AgentSelfCompactOwner(
            windowID: 1, workspaceID: XCTUnwrap(fixture.harness.host.workspaceManager?.activeWorkspaceID),
            tabID: session.tabID, sessionID: binding.sessionID, persistentBindingGeneration: binding.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID)
        )
        var state = AgentSelfCompactState()
        _ = state.reserve(
            note: note, idempotencyKey: "acp-budget", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner
        )
        state.active?.phase = .parked
        session.selfCompactState = state
        let noteID = try XCTUnwrap(state.parkedNote?.dispatchID)
        enqueueOverseerMessage(in: fixture)
        let receipts = fixture.harness.acceptedClaims.count
        let attempts = fixture.harness.physicalNotAttemptedCount
        let tooBig = String(repeating: "u", count: AgentProviderHandover.antigravityMaximumPromptBytes - 8000)
        var budgetRefused = false
        let sent = await fixture.harness.service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: tooBig, attachments: [], targetRunID: session.runID,
            targetRunAttemptID: session.activeRunAttemptID, targetController: controller,
            onBudgetRefusal: { budgetRefused = true }
        )
        XCTAssertFalse(sent)
        XCTAssertTrue(budgetRefused)
        XCTAssertEqual(fixture.harness.physicalNotAttemptedCount, attempts + 1)
        XCTAssertEqual(fixture.harness.acceptedClaims.count, receipts)
        XCTAssertEqual(fixture.provider.promptedMessages.count, 2, "The controller measured both serialized prompts")
        XCTAssertEqual(try promptCount(), 1, "No oversized prompt reached the provider")
        XCTAssertEqual(session.selfCompactState.parkedNote?.dispatchID, noteID)

        // The queue must restore exactly the original local input and leave the notice available.
        let original = AgentTaggedFileAttachment(relativePath: "Original.swift", displayName: "Original.swift")
        let newer = AgentTaggedFileAttachment(relativePath: "New.swift", displayName: "New.swift")
        session.pendingTaggedFileAttachments = [newer]
        session.pendingACPSteeringInstructions = [.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: tooBig, attachments: [], taggedFileAttachments: [original], draftText: "oversized draft",
            optimisticUserItemID: nil, createdAt: Date()
        )]
        session.pendingNonCodexUserInputTokenQueue = [23]
        let queued = await fixture.harness.service.submitQueuedACPSteeringIfSupported(session: session)
        XCTAssertTrue(queued)
        await session.acpSteeringFlushTask?.value
        XCTAssertEqual(fixture.harness.restoredDraftTexts, ["oversized draft"])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [original, newer])
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertEqual(fixture.harness.physicalNotAttemptedCount, attempts + 2)
        XCTAssertEqual(fixture.harness.acceptedClaims.count, receipts)
        XCTAssertEqual(try promptCount(), 1)
        XCTAssertEqual(session.selfCompactState.parkedNote?.dispatchID, noteID)

        let retry = await fixture.harness.service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: "shorter", attachments: [], targetRunID: session.runID,
            targetRunAttemptID: session.activeRunAttemptID, targetController: controller
        )
        XCTAssertTrue(retry)
        guard retry else { return }
        await run.value
        XCTAssertEqual(try promptCount(), 2)
        XCTAssertTrue(try XCTUnwrap(fixture.provider.promptedMessages.last).userMessage.contains(String(repeating: "m", count: 16000)))
        XCTAssertEqual(try XCTUnwrap(fixture.provider.promptedMessages.last).userMessage.components(separatedBy: note).count, 2)
        XCTAssertNil(session.selfCompactState.parkedNote)
        XCTAssertEqual(fixture.harness.acceptedClaims.count, receipts + 1)
        XCTAssertNotNil(fixture.harness.acceptedClaims.last?.overseerMessage)
    }

    func testAntigravityOrdinarySendOverBudgetWithOverseerMessageFailsWithoutHandoverRecoveryOrReceipt() async throws {
        let fixture = try makeFixture(agentKind: .antigravity, providerID: .antigravity)
        enqueueOverseerMessage(in: fixture)

        // Exceeds Antigravity's 192,000-byte ceiling on an ordinary send (no provider switch staged).
        let hugeUserMessage = String(repeating: "u", count: AgentProviderHandover.antigravityMaximumPromptBytes)
        await startRun(fixture, message: hugeUserMessage)

        XCTAssertEqual(fixture.session.runState, .failed)
        let errorText = try XCTUnwrap(fixture.session.items.last(where: { $0.kind == .error })?.text)
        XCTAssertFalse(errorText.lowercased().contains("handover"), "ordinary over-budget prompt must not report handover failure: \(errorText)")
        XCTAssertTrue(errorText.contains("\(AgentProviderHandover.antigravityMaximumPromptBytes)"), errorText)
        XCTAssertEqual(fixture.harness.recoverUnwrittenProviderSwitchCount, 0, "ordinary send without provider switch must not enter provider-switch recovery")
        XCTAssertNil(fixture.session.providerSessionID, "over-budget fresh Antigravity prompt must clear newly installed provider session identity")
        XCTAssertTrue(fixture.harness.acceptedClaims.isEmpty, "pending overseer message must stay unreceipted on definite-not-written failure")
        XCTAssertEqual(fixture.harness.physicalNotAttemptedCount, 1)

        // A subsequent within-budget send still receives the unreceipted overseer message.
        fixture.session.runState = .idle
        await startRun(fixture, message: "short retry")
        let delivered = try XCTUnwrap(fixture.provider.promptedMessages.last)
        XCTAssertTrue(delivered.userMessage.contains("<message>"))
        XCTAssertTrue(delivered.userMessage.contains(String(repeating: "m", count: 16000)))
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 1)
        XCTAssertNotNil(fixture.harness.acceptedClaims.first?.overseerMessage)
    }

    private func startRun(_ fixture: Fixture, message: String, localComposerCandidate: UUID? = nil) async {
        guard let origin = try? fixture.harness.startCommand(for: fixture.session) else { XCTFail("Missing restored writer")
            return
        }
        _ = await fixture.harness.composition.startRun(
            tabID: fixture.session.tabID,
            session: fixture.session,
            origin: origin,
            initialUserMessage: message,
            initialMessageForRun: message,
            attachments: [],
            localComposerCandidate: localComposerCandidate
        )
        await fixture.session.agentTask?.value
    }

    func testLocalInputACPFreshAndReusedAcceptanceOrRetainedFailureCloseProducer() async throws {
        for fails in [false, true] {
            let fixture = try makeFixture(failPromptsContaining: fails ? "Retained ACP row" : nil)
            let session = fixture.session
            let item = AgentChatItem.user("Retained ACP row", sequenceIndex: 0)
            session.appendItem(item)
            let token = session.registerLocalComposerCandidate(itemID: item.id, at: 0)
            await startRun(fixture, message: item.text, localComposerCandidate: token)
            XCTAssertEqual(session.items.first(where: { $0.id == item.id })?.userInputOrigin, .localComposer)
            XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
            XCTAssertEqual(session.localInputIndex.producedThrough, 1)
            let next = AgentChatItem.user("Accepted reused ACP row", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(next)
            let nextToken = session.registerLocalComposerCandidate(itemID: next.id, at: session.items.count - 1)
            session.runState = .idle
            await startRun(fixture, message: next.text, localComposerCandidate: nextToken)
            XCTAssertEqual(session.items.first(where: { $0.id == next.id })?.userInputOrigin, .localComposer)
            XCTAssertEqual(session.localInputIndex.producedThrough, 2)
            XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
        }
    }

    func testLocalInputRealAuthorityACPFreshReuseAndActiveSteeringPhysicalPrompts() async throws {
        let fixture = try makeFixture()
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.harness.host, session: fixture.session)
        fixture.harness.localInputFixture = input
        addTeardownBlock { @MainActor in await input.cleanup() }
        await input.correction("ACP-FRESH-CORRECTION")
        await startRun(fixture, message: "existing ACP task")
        XCTAssertTrue(try XCTUnwrap(fixture.provider.promptedMessages.last).userMessage.contains("ACP-FRESH-CORRECTION"))
        try input.assertConsumed()
        let controller = try XCTUnwrap(fixture.session.acpController)
        await input.correction("ACP-REUSE-CORRECTION")
        fixture.session.runState = .idle
        await startRun(fixture, message: "existing reused task")
        XCTAssertTrue(fixture.session.acpController === controller, "must exercise reuse, not another fresh controller")
        XCTAssertTrue(try XCTUnwrap(fixture.provider.promptedMessages.last).userMessage.contains("ACP-REUSE-CORRECTION"))
        try input.assertConsumed()
        await input.correction("ACP-STEER-CORRECTION")
        let preparedForSteer = await controller.prepareForNextTurn()
        XCTAssertTrue(preparedForSteer)
        fixture.session.runState = .running
        _ = AgentModeProcessRunIdentity.ensureProcessRunID(for: fixture.session)
        fixture.session.beginRunAttempt(source: "test.localInput.acp.steer")
        let sent = await fixture.harness.service.test_submitACPActivePrompt(
            session: fixture.session,
            messageForRun: "existing active steering",
            runRequest: fixture.request,
            controller: controller
        )
        XCTAssertTrue(sent)
        let prompts = fixture.provider.promptedMessages
        XCTAssertEqual(prompts.count, 3)
        XCTAssertTrue(try XCTUnwrap(prompts.last).userMessage.contains("ACP-STEER-CORRECTION"))
        XCTAssertTrue(prompts.allSatisfy { $0.userMessage.contains("<user_input at=") })
        try input.assertConsumed()
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    // MARK: Required lane refusal

    func testACPAutoWakeWithUnavailableRequiredBatchMakesNoProviderCall() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 1)
        fixture.harness.forcedAutoWakeID = UUID()
        fixture.harness.passiveNotices = nil

        await startRun(fixture, message: "")

        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertTrue(fixture.harness.acceptedClaims.isEmpty)
        XCTAssertFalse(fixture.session.items.contains(where: { $0.kind == .error }))
    }

    // MARK: Initial, reuse, follow-up

    func testInitialPromptCarriesExactlyOneSupplement() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 2)

        await startRun(fixture, message: "acp initial")

        let prompted = fixture.provider.promptedMessages
        let first = try XCTUnwrap(prompted.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            first.userMessage,
            userContent: "acp initial"
        )
        XCTAssertFalse(
            first.systemPrompt.contains(AgentSessionLinkPrompts.envelopeTag),
            "resumed ACP sessions omit systemPrompt, so the supplement must ride the user channel"
        )
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 1)
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testNonThrowingPromptReturnConsumesTheRevisionExactlyOnce() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 1)

        await startRun(fixture, message: "acp initial")
        fixture.session.runState = .idle
        await startRun(fixture, message: "acp follow-up")

        let prompted = fixture.provider.promptedMessages
        XCTAssertEqual(prompted.count, 2)
        try MonitorSupplementAssertions.assertCarriesNoSupplement(
            XCTUnwrap(prompted.last).userMessage
        )
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 1)
    }

    func testReusedSessionFollowUpDeliversTheNewMembershipRevision() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 1)
        await startRun(fixture, message: "acp initial")

        fixture.harness.publishInventory(revision: 2, targetCount: 3)
        fixture.session.runState = .idle
        await startRun(fixture, message: "acp follow-up")

        let prompted = fixture.provider.promptedMessages
        let followUp = try XCTUnwrap(prompted.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            followUp.userMessage,
            userContent: "acp follow-up"
        )
        XCTAssertTrue(followUp.userMessage.contains("count=\"3\""))
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 2)
    }

    // MARK: Composition point

    func testMembershipChangeAfterMessageConstructionIsReflectedAtDispatch() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 1)
        await startRun(fixture, message: "acp initial")
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 1)

        // Fires after message construction, now downstream of controller preparation. Composing
        // next to the builder would ship revision 1 (already acknowledged, so: nothing at all);
        // composition must still observe this later synchronous projection's revision 2.
        fixture.harness.onAttachmentsConsumed = { [weak harness = fixture.harness] in
            harness?.publishInventory(revision: 2, targetCount: 4)
            harness?.onAttachmentsConsumed = nil
        }
        fixture.session.runState = .idle
        await startRun(fixture, message: "acp reused turn")

        let prompted = fixture.provider.promptedMessages
        let reused = try XCTUnwrap(prompted.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            reused.userMessage,
            userContent: "acp reused turn"
        )
        XCTAssertTrue(
            reused.userMessage.contains("count=\"4\""),
            "membership added after message construction must reach the provider"
        )
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 2)
    }

    // MARK: Revocation

    func testLastLinkRevocationDeliversOneClosingNoticeThenSilence() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 1)
        await startRun(fixture, message: "acp linked")

        fixture.harness.publishInventory(revision: 2, targetCount: 0)
        fixture.session.runState = .idle
        await startRun(fixture, message: "acp after revoke")

        let prompted = fixture.provider.promptedMessages
        let closing = try XCTUnwrap(prompted.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            closing.userMessage,
            userContent: "acp after revoke"
        )
        XCTAssertTrue(closing.userMessage.contains("status=\"ended\""))

        fixture.session.runState = .idle
        await startRun(fixture, message: "acp silent turn")

        try MonitorSupplementAssertions.assertCarriesNoSupplement(
            XCTUnwrap(fixture.provider.promptedMessages.last).userMessage
        )
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 2)
    }

    // MARK: Active steering

    func testActiveSteeringPromptCarriesExactlyOneSupplement() async throws {
        let fixture = try makeFixture()
        fixture.harness.publishInventory(revision: 1, targetCount: 1)
        await startRun(fixture, message: "acp initial")

        // Steering owes a fresh supplement only when membership moved.
        fixture.harness.publishInventory(revision: 2, targetCount: 2)
        let controller = try XCTUnwrap(fixture.session.acpController)
        let preparedForSteer = await controller.prepareForNextTurn()
        XCTAssertTrue(preparedForSteer)
        fixture.session.runState = .running
        // Run identity is installed through the process-identity owner; `ensureProcessRunID` is the
        // reuse-or-create operation that replaced direct `runID` assignment.
        _ = AgentModeProcessRunIdentity.ensureProcessRunID(for: fixture.session)
        fixture.session.beginRunAttempt(source: "test.acp.steer")

        let sent = await fixture.harness.service.test_submitACPActivePrompt(
            session: fixture.session,
            messageForRun: "acp steering",
            runRequest: fixture.request,
            controller: controller
        )
        XCTAssertTrue(sent, "the scripted server accepts the steering prompt")

        let prompted = fixture.provider.promptedMessages
        let steered = try XCTUnwrap(prompted.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            steered.userMessage,
            userContent: "acp steering"
        )
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 2)
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testActiveSteeringDropsParkedNoteWhenCompetingTabBindsDuringInterrupt() async throws {
        let fixture = try makeFixture()
        await startRun(fixture, message: "acp initial")
        let session = fixture.session
        let controller = try XCTUnwrap(session.acpController)
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        // Fresh startup now requires a real restored writer. Reinstall that scoped binding
        // explicitly to retain this test's separate pre-restoration admission assertion.
        session.installPersistentSessionBinding(binding)
        XCTAssertNotNil(session.operationAdmissionFailureMessage, "Installing the fixture binding does not restore it")
        // The interrupt race begins with an already restored session that can accept steering.
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? true : nil,
            "Steering must be admitted before waiting for the interrupt gate"
        )
        session.runState = .running
        let runID = AgentModeProcessRunIdentity.ensureProcessRunID(for: session)
        let attempt = session.beginRunAttempt(source: "test.acp.steer.late-writer")
        let owner = AgentSelfCompactOwner(
            windowID: 1, workspaceID: UUID(), tabID: session.tabID, sessionID: binding.sessionID,
            persistentBindingGeneration: binding.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            runID: runID, runAttemptID: attempt.attemptID
        )
        XCTAssertTrue(owner.matchesLocalBinding(session))
        let note = "private parked continuation"
        var state = AgentSelfCompactState()
        _ = state.reserve(note: note, idempotencyKey: "acp-steer-late-writer", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner)
        state.active?.phase = .parked
        session.selfCompactState = state
        let dispatchID = try AgentSelfCompactionDispatchID(
            requestID: XCTUnwrap(state.active?.id), stage: .note
        )
        let host = fixture.harness.host
        let isCurrent: AgentDispatchCondition = {
            owner.matchesLocalBinding(session)
                && !host.sessions.values.contains {
                    $0 !== session && $0.activeAgentSessionID == owner.sessionID
                }
        }
        session.selfCompactDispatchIsCurrent = isCurrent
        session.selfCompactNativeCompletion = AgentSelfCompactNativeCompletionCoordinator(
            host: SessionSelfCompactNativeCompletionTestHost(
                session: session,
                isCurrentOwner: { _ in isCurrent() },
                dispatchNote: { _, _ in
                    XCTFail("No second note dispatch")
                    return false
                }
            )
        )
        defer {
            session.selfCompactNativeCompletion = nil
            session.selfCompactDispatchIsCurrent = nil
        }

        let before = fixture.provider.promptedMessages.count
        let preparedForSteer = await controller.prepareForNextTurn()
        XCTAssertTrue(preparedForSteer)
        await controller.test_holdNextSteeringInterrupt()
        let steering = Task {
            await fixture.harness.service.test_submitACPActivePrompt(
                session: session, messageForRun: "acp steering", runRequest: fixture.request,
                controller: controller
            )
        }
        await controller.test_waitForSteeringInterruptEntry()
        let competingTabID = UUID()
        let competing = host.session(for: competingTabID)
        competing.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(
            tabID: competingTabID, sessionID: binding.sessionID
        ))
        XCTAssertFalse(isCurrent())
        await controller.test_releaseSteeringInterrupt()

        let sent = await steering.value
        XCTAssertTrue(sent, "The ordinary steering input may still send")
        XCTAssertEqual(fixture.provider.promptedMessages.count, before + 1)
        let steered = try XCTUnwrap(fixture.provider.promptedMessages.last)
        XCTAssertTrue(steered.userMessage.contains("acp steering"))
        XCTAssertFalse(steered.userMessage.contains(note))
        XCTAssertFalse(steered.userMessage.contains(AgentSelfCompactNoteEnvelope.frame(note)))
        XCTAssertFalse(steered.systemPrompt.contains(note))
        XCTAssertNil(session.selfCompactState.active)
        XCTAssertEqual(session.selfCompactState.latest?.requestID, dispatchID.requestID)
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .notSent)
        XCTAssertFalse(session.selfCompactState.blocksOverseerDelivery)
        XCTAssertFalse(session.selfCompactState.blocksAutomaticWake)
    }

    func testFailedSteerRequeuedAsFollowUpDeliversExactlyOneFragment() async throws {
        // The scripted server rejects any prompt carrying this marker, so the steering attempt fails
        // while the later follow-up (different text) succeeds.
        let fixture = try makeFixture(failPromptsContaining: "acp steering")
        fixture.harness.publishInventory(revision: 1, targetCount: 1)
        await startRun(fixture, message: "acp initial")
        XCTAssertEqual(fixture.harness.acceptedClaims.count, 1)

        fixture.harness.publishInventory(revision: 2, targetCount: 2)
        let controller = try XCTUnwrap(fixture.session.acpController)
        let preparedForSteer = await controller.prepareForNextTurn()
        XCTAssertTrue(preparedForSteer)
        fixture.session.runState = .running
        fixture.session.beginRunAttempt(source: "test.acp.failed-steer")

        let sent = await fixture.harness.service.test_submitACPActivePrompt(
            session: fixture.session,
            messageForRun: "acp steering",
            runRequest: fixture.request,
            controller: controller
        )
        XCTAssertFalse(sent, "the rejected steer must report failure so the batch requeues")
        XCTAssertEqual(
            fixture.provider.promptedMessages.count,
            2,
            "the rejected steer must actually reach the scripted server rather than short-circuiting before write"
        )
        XCTAssertTrue(
            try XCTUnwrap(fixture.provider.promptedMessages.last).userMessage.contains("acp steering")
        )
        XCTAssertEqual(
            fixture.harness.acceptedClaims.count,
            1,
            "a failed steer is not an acceptance signal"
        )

        // Requeued as an ordinary follow-up turn.
        fixture.session.runState = .idle
        await startRun(fixture, message: "acp requeued follow-up")

        let prompted = fixture.provider.promptedMessages
        let followUp = try XCTUnwrap(prompted.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            followUp.userMessage,
            userContent: "acp requeued follow-up"
        )
        XCTAssertEqual(
            fixture.harness.acceptedClaims.count,
            2,
            "revision 2 is delivered exactly once across the failed steer and its requeue"
        )
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }
}

// MARK: - Retained local input projection and shared release

/// Full stored-value serialization: ordered arrays retain order; sets/dictionaries sort their
/// canonical JSON children. This observes every field, not a selected revision/edge subset.
func agentSessionLinkEvidenceBytes(_ value: Any) throws -> Data {
    func tree(_ value: Any) throws -> Any {
        if let value = value as? UUID { return ["UUID": value.uuidString] }
        if let value = value as? Date { return ["Date": value.timeIntervalSince1970] }
        let mirror = Mirror(reflecting: value)
        if mirror.children.isEmpty { return ["type": String(reflecting: type(of: value)), "value": String(reflecting: value)] }
        var children = try mirror.children.map { child in
            try ["label": child.label ?? "", "value": tree(child.value)] as [String: Any]
        }
        if mirror.displayStyle == .set || mirror.displayStyle == .dictionary {
            let encoded = try children.map { child in try (child, JSONSerialization.data(withJSONObject: child, options: [.sortedKeys])) }
            children = encoded.sorted { $0.1.lexicographicallyPrecedes($1.1) }.map(\.0)
        }
        return ["type": String(reflecting: type(of: value)), "children": children]
    }
    return try JSONSerialization.data(withJSONObject: tree(value), options: [.sortedKeys])
}

extension AgentSessionLinkRetainedLocalInputIndex.Seed {
    /// Eager reference for seed parity and fixtures that isolate installation from collection.
    mutating func append(_ item: AgentChatItem) {
        typealias Index = AgentSessionLinkRetainedLocalInputIndex
        guard let content = Index.Content.project(item) else { return }
        if trackedIDs.contains(item.id) {
            trackedRows[item.id] = content
        }
        totalCount += 1
        rows.append(Row(itemID: item.id, timestamp: item.timestamp, content: content))
        if rows.count > Index.capacity {
            rows.removeFirst()
        }
    }
}

/// Fake-only checks of retained provenance, isolated disclosure and the final release boundary.
final class AgentSessionLinkLocalInputTokenBudgetTests: XCTestCase {
    func testLocalInputGuidanceFitsApprovedRepositoryEstimatorBudget() {
        let escaped = AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkPrompts.localInputGuidance)
        XCTAssertEqual(TokenCalculationService.estimateTokens(for: escaped), 49)
        XCTAssertEqual(TokenCalculationService.estimateTokens(for: escaped + "\n"), 50, "inserted newline also fits the approved ceiling")
    }
}
