import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

private struct DummyRoutingCleanupToken: ClaudeControllerRoutingCleanupToken, Equatable {
    let id: UUID
}

private actor StubNativeController: NativeAgentRuntimeControlling {
    var hasActiveSession: Bool = true
    var hasTurnInFlight: Bool = false
    private var generation: UInt64 = 1
    private var streamPair: (stream: AsyncStream<NativeAgentRuntimeEvent>, continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation)

    init(hasTurnInFlight: Bool = false) {
        self.hasTurnInFlight = hasTurnInFlight
        var continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation!
        let stream = AsyncStream<NativeAgentRuntimeEvent> { continuation = $0 }
        streamPair = (stream, continuation)
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        streamPair.stream
    }

    var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<NativeAgentRuntimeEvent>) {
        (generation, streamPair.stream)
    }

    func emit(_ event: NativeAgentRuntimeEvent) {
        streamPair.continuation.yield(event)
    }

    func finishStream() {
        streamPair.continuation.finish()
    }

    func ensureEventsStreamReady() async {}

    func resetEventsStreamForNewRun() async {
        streamPair.continuation.finish()
        generation &+= 1
        var continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation!
        let stream = AsyncStream<NativeAgentRuntimeEvent> { continuation = $0 }
        streamPair = (stream, continuation)
    }

    func startOrResume(
        existingSessionID: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: existingSessionID ?? "stub-session")
    }

    func currentSessionRef() async -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "stub-session")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {}

    func sendUserMessage(_: String) async throws -> UUID {
        UUID()
    }

    func interruptTurn(reason _: String) async -> NativeAgentRuntimeInterruptOutcome {
        .acknowledged
    }

    func shutdown() async {
        hasActiveSession = false
        streamPair.continuation.finish()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) async {}
}

final class ClaudeCoordinatorRuntimeTests: XCTestCase {
    func testOverflowRecoveryPolicyBoundaries() {
        XCTAssertFalse(ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: nil, window: 1_000_000))
        XCTAssertFalse(ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: 0, window: 1_000_000))
        XCTAssertFalse(ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: 899_999, window: 1_000_000))
        XCTAssertTrue(ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: 900_000, window: 1_000_000))
        XCTAssertTrue(ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: 977_902, window: 1_000_000))

        XCTAssertFalse(ClaudeOverflowRecoveryPolicy.hasHeadroom(postTokens: 12329, window: nil))
        XCTAssertFalse(ClaudeOverflowRecoveryPolicy.hasHeadroom(postTokens: 0, window: 1_000_000))
        XCTAssertFalse(ClaudeOverflowRecoveryPolicy.hasHeadroom(postTokens: 800_001, window: 1_000_000))
        XCTAssertTrue(ClaudeOverflowRecoveryPolicy.hasHeadroom(postTokens: 800_000, window: 1_000_000))
        XCTAssertTrue(ClaudeOverflowRecoveryPolicy.hasHeadroom(postTokens: 12329, window: 1_000_000))
    }

    func testTurnSizeFailurePresentationMappingsAndMessages() {
        let inputReported = ClaudeTurnSizeFailure(
            kind: .inputContextRejected,
            source: .apiError,
            inputTokens: 210_000,
            limitTokens: 200_000,
            conversationID: "conv-1"
        )
        XCTAssertEqual(inputReported.failureReason, .contextExhausted)
        let reportedMessage = inputReported.terminalMessage(
            vouchedContextCount: 150_000,
            vouchedContextWindow: 200_000,
            pausesAutoWake: true
        )
        XCTAssertTrue(reportedMessage.contains("210,000"))
        XCTAssertTrue(reportedMessage.contains("200,000"))
        XCTAssertTrue(reportedMessage.contains("Auto-wake is paused for this conversation."))

        let inputVouchedFallback = ClaudeTurnSizeFailure(
            kind: .inputContextRejected,
            source: .localCLIRejection,
            conversationID: "conv-1"
        )
        let vouchedMessage = inputVouchedFallback.terminalMessage(
            vouchedContextCount: 185_000,
            vouchedContextWindow: 200_000,
            pausesAutoWake: false
        )
        XCTAssertTrue(vouchedMessage.contains("Last known context usage: 185,000 of 200,000 tokens."))
        XCTAssertFalse(vouchedMessage.contains("Auto-wake is paused"))

        XCTAssertEqual(
            ClaudeTurnSizeFailure(kind: .generationContextLimit, source: .resultStopReason, conversationID: nil).failureReason,
            .contextExhausted
        )
        XCTAssertEqual(
            ClaudeTurnSizeFailure(kind: .outputLimit, source: .resultStopReason, conversationID: nil).failureReason,
            .outputLimitReached
        )
        XCTAssertEqual(
            ClaudeTurnSizeFailure(kind: .requestTooLarge, source: .apiError, conversationID: nil).failureReason,
            .requestTooLarge
        )
        XCTAssertEqual(
            ClaudeTurnSizeFailure(kind: .unknownSizeLimit, source: .apiError, conversationID: nil).failureReason,
            .requestTooLarge
        )
    }

    func testControllerLaunchPolicyResolution() {
        var evaluatedBash = false
        var evaluatedStrict = false
        let safe = ClaudeControllerLaunchPolicy.resolve(
            permissionMode: "default",
            isSafeDefaults: true,
            bashToolEnabled: {
                evaluatedBash = true
                return true
            },
            mcpStrictModeEnabled: {
                evaluatedStrict = true
                return false
            }
        )
        XCTAssertEqual(
            safe,
            ClaudeControllerLaunchPolicy(
                permissionMode: "default",
                allowNativeBashTool: false,
                mcpStrictMode: true
            )
        )
        XCTAssertFalse(evaluatedBash)
        XCTAssertFalse(evaluatedStrict)

        let configured = ClaudeControllerLaunchPolicy.resolve(
            permissionMode: "bypassPermissions",
            isSafeDefaults: false,
            bashToolEnabled: { true },
            mcpStrictModeEnabled: { false }
        )
        XCTAssertEqual(
            configured,
            ClaudeControllerLaunchPolicy(
                permissionMode: "bypassPermissions",
                allowNativeBashTool: true,
                mcpStrictMode: false
            )
        )
    }

    func testCoordinatorPolicyRetryModelAndEffortRules() {
        XCTAssertTrue(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: NativeAgentRuntimeControllerError.processNotRunning,
                existingSessionID: "sess-1"
            )
        )
        XCTAssertTrue(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: NativeAgentRuntimeControllerError.controlRequestTimedOut(requestID: "req-1"),
                existingSessionID: "sess-1"
            )
        )
        XCTAssertFalse(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: NativeAgentRuntimeControllerError.liveModelSwitchRequiresRestart,
                existingSessionID: "sess-1"
            )
        )
        XCTAssertFalse(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: NativeAgentRuntimeControllerError.configurationNotCurrent,
                existingSessionID: "sess-1"
            )
        )
        XCTAssertFalse(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: NativeAgentRuntimeControllerError.cancelledBeforeWrite,
                existingSessionID: "sess-1"
            )
        )
        XCTAssertFalse(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: NativeAgentRuntimeControllerError.processNotRunning,
                existingSessionID: "   "
            )
        )
        XCTAssertFalse(
            ClaudeCoordinatorPolicy.shouldRetryFreshStartWithoutResume(
                after: CancellationError(),
                existingSessionID: "sess-1"
            )
        )

        XCTAssertNil(ClaudeCoordinatorPolicy.effectiveClaudeModel(selectedModelRaw: "   "))
        XCTAssertNil(ClaudeCoordinatorPolicy.effectiveClaudeModel(selectedModelRaw: "default"))
        XCTAssertEqual(
            ClaudeCoordinatorPolicy.effectiveClaudeModel(selectedModelRaw: " claude-sonnet-4-6 "),
            "claude-sonnet-4-6"
        )

        XCTAssertTrue(ClaudeCoordinatorPolicy.isRouteVerificationFailure("failed [route:unavailable]"))
        XCTAssertFalse(ClaudeCoordinatorPolicy.isRouteVerificationFailure("ordinary failure"))
        XCTAssertEqual(
            ClaudeCoordinatorPolicy.mcpInitializationFailureMessage(sessionID: nil),
            "RepoPrompt MCP failed to initialize for Claude (session unknown)."
        )

        let supported: [ClaudeCodeEffortLevel] = [.low, .medium, .high]
        XCTAssertNil(
            ClaudeCoordinatorPolicy.validatedMCPPinnedEffort(
                pinnedEffortRaw: "high",
                isMCPOriginated: false,
                supportedEfforts: supported
            )
        )
        XCTAssertEqual(
            ClaudeCoordinatorPolicy.validatedMCPPinnedEffort(
                pinnedEffortRaw: "high",
                isMCPOriginated: true,
                supportedEfforts: supported
            ),
            .high
        )
        XCTAssertEqual(
            ClaudeCoordinatorPolicy.resolvedMCPPinnedEffort(
                pinnedEffortRaw: nil,
                explicitModelEffortRaw: "medium",
                isMCPOriginated: false,
                supportedEfforts: supported,
                stored: .low
            ),
            .medium
        )
        XCTAssertEqual(
            ClaudeCoordinatorPolicy.resolvedMCPPinnedEffort(
                pinnedEffortRaw: "unsupported",
                explicitModelEffortRaw: nil,
                isMCPOriginated: true,
                supportedEfforts: supported,
                stored: .low
            ),
            .low
        )
    }

    @MainActor
    func testControllerEventListenerHandoffReserveCloseAndInputPause() async {
        let listener = ClaudeControllerEventListener(isCurrent: { true })
        let token = DummyRoutingCleanupToken(id: UUID())
        listener.routingCleanup = token
        XCTAssertEqual((listener.routingCleanup as? DummyRoutingCleanupToken), token)

        var noticedProviderTurns: [UUID] = []
        var idleErrors: [String] = []
        var busyTransitions = 0
        listener.onProviderTurn = { noticedProviderTurns.append($0) }
        listener.onIdleEvent = { event in
            if case let .error(message) = event { idleErrors.append(message) }
        }
        listener.onBusyChanged = { busyTransitions += 1 }

        listener.receive(.error("idle-boom"))
        XCTAssertEqual(idleErrors, ["idle-boom"])
        XCTAssertFalse(listener.isBusy)

        let turnID = UUID()
        listener.receive(.providerTurnStarted(turnID: turnID))
        listener.receive(.error("buffered-during-handoff"))
        XCTAssertEqual(noticedProviderTurns, [turnID])
        XCTAssertEqual(listener.pendingProviderTurnID, turnID)
        XCTAssertTrue(listener.isBusy)
        XCTAssertEqual(busyTransitions, 1)

        guard let subscription = listener.reserve() else {
            return XCTFail("Expected subscription reservation to succeed")
        }
        XCTAssertNil(listener.reserve(), "Second concurrent reservation must fail")
        XCTAssertNil(listener.pendingProviderTurnID)

        let first = await subscription.next()
        guard case let .native(.providerTurnStarted(receivedTurnID)) = first else {
            return XCTFail("Expected providerTurnStarted first")
        }
        XCTAssertEqual(receivedTurnID, turnID)

        let second = await subscription.next()
        guard case let .native(.error(bufferedError)) = second else {
            return XCTFail("Expected buffered error second")
        }
        XCTAssertEqual(bufferedError, "buffered-during-handoff")

        // Input handoff pauses delivery and allows pending approval cancellation.
        subscription.beginInputHandoff()
        let approval = AgentApprovalRequest(
            requestID: .claudeControl("perm-1"),
            method: "can_use_tool",
            kind: .commandExecution,
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: "item-1",
            command: "echo hi"
        )
        subscription.append(.native(.approvalRequest(approval)))
        XCTAssertEqual(listener.pendingApprovalIDs, ["perm-1"])
        subscription.cancelPendingApproval("perm-1")
        XCTAssertEqual(listener.pendingApprovalIDs, [])
        subscription.endInputHandoff()

        let cancelled = await subscription.next()
        guard case let .native(.approvalCancelled(requestID)) = cancelled else {
            return XCTFail("Expected approvalCancelled after cancelPendingApproval")
        }
        XCTAssertEqual(requestID, "perm-1")

        // Closing with returningTail routes unread native events back and gates terminal publication.
        let followUpTurnID = UUID()
        subscription.append(.native(.providerTurnStarted(turnID: followUpTurnID)))
        subscription.append(.settlementRecheck)
        listener.close(subscription, returningTail: true)
        XCTAssertEqual(listener.pendingProviderTurnID, followUpTurnID)

        var publicationCompleted = false
        let waiterTask = Task { @MainActor in
            await listener.awaitTerminalPublication()
            publicationCompleted = true
        }
        await Task.yield()
        XCTAssertFalse(publicationCompleted)
        listener.terminalPublished(for: subscription)
        await waiterTask.value
        XCTAssertTrue(publicationCompleted)

        listener.retire()
        XCTAssertFalse(listener.isBusy)
        XCTAssertNil(listener.pendingProviderTurnID)
    }

    @MainActor
    func testControllerEventListenerStreamInstallAndEnd() async {
        let controller = StubNativeController()
        let listener = ClaudeControllerEventListener(isCurrent: { true })
        let streamEnded = expectation(description: "onStreamEnd called")
        var endedInstallation: UUID?
        listener.onStreamEnd = { installation in
            endedInstallation = installation
            streamEnded.fulfill()
        }

        let handle = await controller.eventStreamHandle
        listener.install(controller: controller, handle: handle)
        XCTAssertTrue(listener.matches(controller: controller, handle: handle))
        let witness = listener.installationWitness

        // Re-installing the exact same controller & generation is a no-op.
        listener.install(controller: controller, handle: handle)
        XCTAssertEqual(listener.installationWitness, witness)

        await controller.finishStream()
        await fulfillment(of: [streamEnded], timeout: 2.0)
        XCTAssertEqual(endedInstallation, witness)
    }

    @MainActor
    func testControllerEventListenerReceiveBatchChecksCurrentOnceAndPublishesBusyOnce() {
        var current = true
        var isCurrentChecks = 0
        var busyTransitions = 0
        let listener = ClaudeControllerEventListener {
            isCurrentChecks += 1
            return current
        }
        listener.onBusyChanged = { busyTransitions += 1 }

        guard let subscription = listener.reserve() else {
            return XCTFail("Expected subscription reservation to succeed")
        }

        let turnID = UUID()
        let firstBatchAccepted = listener.receiveBatch([
            .providerTurnStarted(turnID: turnID),
            .approvalCancelled(requestID: "req-1"),
            .approvalCancelled(requestID: "req-2"),
            .approvalCancelled(requestID: "req-3")
        ])
        XCTAssertTrue(firstBatchAccepted)
        XCTAssertEqual(isCurrentChecks, 1, "Subscribed batch must check isCurrent once per batch, not per event")
        XCTAssertEqual(busyTransitions, 1, "Subscribed batch must publish busy transitions once per batch")
        XCTAssertTrue(listener.isBusy)

        let secondBatchAccepted = listener.receiveBatch([
            .approvalCancelled(requestID: "req-4"),
            .turnCompleted(turnID: turnID, status: .completed)
        ])
        XCTAssertTrue(secondBatchAccepted)
        XCTAssertEqual(isCurrentChecks, 2)
        XCTAssertEqual(busyTransitions, 2)
        XCTAssertFalse(listener.isBusy)

        // When no longer current, receiveBatch rejects the batch without delivering.
        current = false
        XCTAssertFalse(listener.receiveBatch([.approvalCancelled(requestID: "ignored")]))
        XCTAssertEqual(isCurrentChecks, 3)

        let delivered = subscription.close().map { event -> String in
            switch event {
            case let .native(.providerTurnStarted(id)) where id == turnID: "started"
            case let .native(.approvalCancelled(id)): id
            case let .native(.turnCompleted(id, .completed)) where id == turnID: "completed"
            default: "unexpected"
            }
        }
        XCTAssertEqual(delivered, ["started", "req-1", "req-2", "req-3", "req-4", "completed"])
    }

    @MainActor
    func testControllerEventBatchStopsWhenIdleCallbackInvalidatesOwnerOrInstallation() {
        var idleCurrent = true
        var receivedIdleErrors: [String] = []
        let idleListener = ClaudeControllerEventListener { idleCurrent }
        idleListener.onIdleEvent = { event in
            if case let .error(message) = event {
                receivedIdleErrors.append(message)
                idleCurrent = false
            }
        }
        XCTAssertFalse(idleListener.receiveBatch([.error("first"), .error("second")]))
        XCTAssertEqual(receivedIdleErrors, ["first"])

        let retired = ClaudeControllerEventListener { true }
        var deliveries = 0
        retired.onIdleEvent = { [weak retired] _ in
            deliveries += 1
            retired?.retire()
        }
        XCTAssertFalse(retired.receiveBatch([.error("withdraw"), .error("stale")]))
        XCTAssertEqual(deliveries, 1)

        var ownsTurn = true
        let superseded = ClaudeControllerEventListener { ownsTurn }
        superseded.onProviderTurn = { _ in ownsTurn = false }
        superseded.onBusyChanged = { XCTFail("Stale listener published busy state") }
        XCTAssertFalse(superseded.receiveBatch([.providerTurnStarted(turnID: UUID())]))
    }

    @MainActor
    func testDiscardedTabRejectsLateClaudeTransferWithoutBlockingItsReplacement() async {
        let tabID = UUID()
        let lifecycle = ClaudeControllerLifecycleState()
        let discarded = lifecycle.currentClaudeRuntimeEpoch(for: tabID)
        lifecycle.discardTabState(for: tabID)
        let replacement = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        replacement.selectedAgent = .claudeCode
        replacement.providerSessionID = "replacement"
        let current = lifecycle.currentClaudeRuntimeEpoch(for: tabID)
        var saves = 0

        lifecycle.beginResumeTransfer(for: tabID, contextEpoch: discarded) {
            NativeAgentRuntimeSessionRef(sessionID: "old-controller")
        }
        await lifecycle.awaitPendingResumeTransfer(for: replacement) { saves += 1 }
        XCTAssertEqual(replacement.providerSessionID, "replacement")
        XCTAssertEqual(saves, 0)
        XCTAssertFalse(lifecycle.hasPendingResumeTransfer(for: tabID))

        lifecycle.beginResumeTransfer(for: tabID, contextEpoch: current) {
            NativeAgentRuntimeSessionRef(sessionID: "new-controller")
        }
        await lifecycle.awaitPendingResumeTransfer(for: replacement) { saves += 1 }
        XCTAssertEqual(replacement.providerSessionID, "new-controller")
        XCTAssertEqual(saves, 1)
    }

    @MainActor
    func testNativeSessionIntentAndLifecycleStateEpochFencing() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.selectedAgent = .claudeCode
        let runID = UUID()
        let ownership = session.beginRunAttempt(source: "claude-test")
        session.installRunID(runID)

        let runIntent = ClaudeNativeSessionIntent.runAttempt(ownership: ownership, runID: runID)
        XCTAssertEqual(runIntent.runID, runID)
        XCTAssertTrue(runIntent.allowsFreshStartRecovery)
        XCTAssertTrue(session.matchesClaudeNativeSessionIntent(runIntent))

        session.installRunID(UUID())
        XCTAssertFalse(session.matchesClaudeNativeSessionIntent(runIntent))

        session.endCurrentRunAttempt(source: "claude-test")
        session.installRunID(runID)
        session.providerSessionID = "claude-conv-1"
        let token = session.persistentBindingTransitionToken()
        let reconnectIntent = ClaudeNativeSessionIntent.reconnect(
            runID: runID,
            providerSessionID: "claude-conv-1",
            currency: token
        )
        XCTAssertFalse(reconnectIntent.allowsFreshStartRecovery)
        XCTAssertTrue(session.matchesClaudeNativeSessionIntent(reconnectIntent))
        let generation = session.beginPersistentBindingTransition()
        session.finishPersistentBindingTransition(generation: generation)
        XCTAssertFalse(session.bindingTransitionInProgress)
        XCTAssertNotEqual(session.persistentBindingTransitionToken(), token)
        XCTAssertFalse(session.matchesClaudeNativeSessionIntent(reconnectIntent))

        // Direct nonisolated value-level evaluation without MainActor protocol indirection.
        XCTAssertTrue(reconnectIntent.isCurrent(
            activeRunOwnership: nil,
            runID: runID,
            providerSessionID: "claude-conv-1",
            bindingTransitionToken: token,
            matchesCurrentRunAttempt: { _, _ in false }
        ))
        XCTAssertFalse(reconnectIntent.isCurrent(
            activeRunOwnership: ownership,
            runID: runID,
            providerSessionID: "claude-conv-1",
            bindingTransitionToken: token,
            matchesCurrentRunAttempt: { _, _ in true }
        ))

        // Lifecycle state: session ID capture and epoch rotation fencing.
        let lifecycle = ClaudeControllerLifecycleState()
        let controller = StubNativeController(hasTurnInFlight: true)
        session.claudeController = controller
        XCTAssertTrue(lifecycle.sessionOwnsClaudeController(controller, for: session))
        let inFlight = await lifecycle.hasTurnInFlight(for: session)
        XCTAssertTrue(inFlight)

        var saveCount = 0
        let epoch1 = lifecycle.currentClaudeRuntimeEpoch(for: session.tabID)
        _ = lifecycle.beginResumeTransfer(for: session.tabID, contextEpoch: epoch1) {
            NativeAgentRuntimeSessionRef(sessionID: "  claude-conv-2  ")
        }
        XCTAssertTrue(lifecycle.hasPendingResumeTransfer(for: session.tabID))
        await lifecycle.awaitPendingResumeTransfer(for: session) { saveCount += 1 }
        XCTAssertFalse(lifecycle.hasPendingResumeTransfer(for: session.tabID))
        XCTAssertEqual(session.providerSessionID, "claude-conv-2")
        XCTAssertNotNil(session.providerCleanupHandle)
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(saveCount, 1)

        // Rotating the runtime epoch before awaiting prevents stale writeback without wedging.
        let epoch2 = lifecycle.currentClaudeRuntimeEpoch(for: session.tabID)
        _ = lifecycle.beginResumeTransfer(for: session.tabID, contextEpoch: epoch2) {
            NativeAgentRuntimeSessionRef(sessionID: "stale-conv-id")
        }
        lifecycle.rotateClaudeRuntimeEpoch(for: session.tabID)
        await lifecycle.awaitPendingResumeTransfer(for: session) { saveCount += 1 }
        XCTAssertFalse(lifecycle.hasPendingResumeTransfer(for: session.tabID))
        XCTAssertEqual(session.providerSessionID, "claude-conv-2")
        XCTAssertEqual(saveCount, 1)

        // Retirement generation fencing.
        let gen = lifecycle.beginControllerRetirement(for: session.tabID)
        XCTAssertTrue(lifecycle.isCurrentControllerRetirement(gen, for: session.tabID))
        lifecycle.invalidateControllerRetirement(for: session.tabID)
        XCTAssertFalse(lifecycle.isCurrentControllerRetirement(gen, for: session.tabID))
        XCTAssertFalse(lifecycle.completeControllerRetirement(gen, for: session.tabID))

        // Synchronous owner methods for tracked turn retirement and transient reset.
        let retiredProtected = UUID()
        let keptProtected = UUID()
        let retiredExpected = UUID()
        session.claudeExpectedTurnIDs = [retiredProtected, retiredExpected]
        session.claudeSupersedingProtectedTurnIDs = [retiredProtected, keptProtected]
        session.pendingSupersedingTurnCompletions = 2
        session.retireClaudeTrackedTurnIDs([retiredProtected, retiredExpected])
        XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
        XCTAssertEqual(session.claudeSupersedingProtectedTurnIDs, [keptProtected])
        XCTAssertEqual(session.pendingSupersedingTurnCompletions, 1)

        _ = session.setRunningStatus("Thinking…", source: .reasoning)
        session.resetClaudeRuntimeTransientState()
        XCTAssertEqual(session.pendingSupersedingTurnCompletions, 0)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty)
        XCTAssertNil(session.runningStatusText)
    }
}
