import Combine
import Foundation
import MCP
import Observation
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
@testable import RepoPromptDomainRuntime
import RepoPromptInstrumentation
@testable import RepoPromptMCPServer
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
extension AgentSessionLinkAutoWakeTests {
    func testAlternateRequestStyleCannotResendWithdrawnMessageOnlyWake() async throws {
        for withdraw in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.selectedAgent = .codexExec
            session.runState = .idle
            try publishInventory(fixture, revision: 1, targetCount: 1)
            let runtime = fixture.viewModel.linkExecutionRuntime
            let observer = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            let source = Self.laneTargetEndpoint(0)
            let ref = Self.laneReference(0)
            let fence = DomainAgentSessionLinkRevocationFence()
            let grant = DomainAgentSessionLinkGrant(id: ref.linkID, generation: ref.generation, observer: observer, target: source, createdAt: .distantPast, capabilities: [.poll])
            runtime.test_agentSessionLinkOverseerMessageProof = { _ in
                .init(grant: grant, fence: fence, consent: nil, now: { .distantPast })
            }
            let message = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
                occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 1),
                sourceEndpoint: source, observerEndpoint: observer, queuedAt: .distantPast, body: "private wake"
            )
            runtime.agentSessionLinkPublishPassiveStatusNotices(Self.laneSnapshot(
                observerEndpoint: observer, targetIndices: [], laneIndices: [0], overseerMessages: [message]
            ), to: observer)
            let claim = try reservePendingWake(fixture)
            XCTAssertEqual(session.oversight.pendingAutoWake?.requiredOverseerMessageOccurrence, message.occurrence)
            let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim)
            XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: claim.dispatchID))
            let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: claim.dispatchID, claim: claim, proof: proof)
            XCTAssertFalse(released.mustAbortDispatch)
            XCTAssertEqual(released.claim?.overseerMessage?.occurrence, message.occurrence)

            let writes = OSAllocatedUnfairLock(initialState: [String]())
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: UUID(), tabID: fixture.tabID, windowID: 1, workspacePaths: .uniform(nil),
                options: .agentModeDefault(approvalPolicyProvider: { .onRequest }, sandboxModeProvider: { .readOnly }, approvalReviewerProvider: { .user }),
                requestExecutor: { method, params, _ in
                    XCTAssertEqual(method, "turn/start")
                    let input = try XCTUnwrap(params?["input"] as? [[String: Any]])
                    let text = try XCTUnwrap(input.first?["text"] as? String)
                    let first = writes.withLock {
                        $0.append(text)
                        return $0.count == 1
                    }
                    if first {
                        if withdraw { fence.revoke() }
                        throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown variant on-request"])
                    }
                    return ["turn": ["id": "accepted"]]
                }
            )
            controller.test_installThreadState(threadID: "synthetic")
            let endpoint: any CodexSessionControlling = controller
            let receipt = try? await endpoint.startUserTurnWithPreparedPermissions(
                text: released.text(""), attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil, isolation: #isolation
            ) {
                let retry = try runtime.agentSessionLinkRetryPendingBaseline(
                    for: session, dispatchID: claim.dispatchID, claim: XCTUnwrap(released.claim), proof: proof
                )
                return AgentSessionLinkPromptComposer.decorated("", with: retry)
            }
            let attempts = writes.withLock { $0 }
            XCTAssertEqual(attempts.first?.contains("private wake"), true)
            XCTAssertEqual(attempts.count, withdraw ? 1 : 2)
            XCTAssertEqual(receipt?.provisionalSubmissionID, withdraw ? nil : "accepted")
            if !withdraw { XCTAssertEqual(attempts.last, attempts.first) }
        }
    }

    func testIdleWakeSwitchReservesOneLateMessageAtAntigravityCarrierLimit() async throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let session = fixture.session
        session.selectedAgent = .antigravity
        session.selectedModelRaw = "model-a"
        session.providerSessionID = "existing-thread"
        let snapshot = try publishWakeWithStatusAndMessage(fixture)
        session.runState = .idle
        let wake = try XCTUnwrap(session.oversight.pendingAutoWake)
        let claim = try reservePendingWake(fixture)
        defer { runtime.cancelAgentSessionLinkAutoWake(for: snapshot.observerEndpoint, reason: .eligibilityLost) }
        let message = try XCTUnwrap(claim.overseerMessage)
        let instructions = runtime.providerSwitchInstructionStrings(session)
        XCTAssertTrue(instructions.last?.contains("Still owed") == true)
        // The final instruction slot is replaced by late reserves, not charged to the prefix.
        let limit = AgentProviderHandover.antigravityCarrierAllowance(composedInput: "", instructions: instructions)
            - message.renderedBytes - "\n\n".utf8.count
        let source = try AgentProviderHandover.Source(provider: "source", model: "source-model")
        func history(_ count: Int) throws -> String {
            let request = AgentChatItem.user(String(repeating: "x", count: count), sequenceIndex: 0)
            let turn = AgentTranscriptTurn(
                request: .init(from: request), responseSpans: [], conclusionActivityID: nil,
                terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp
            )
            let projection = try AgentProviderHandover.project(AgentTranscript(turns: [turn]))
            return AgentProviderHandover.render(AgentProviderHandover.history(projection, source: source, historyReference: nil))
        }
        let overhead = try history(1).utf8.count - 1
        guard limit > overhead else { return XCTFail("Expected space for retained history") }
        for extra in [0, 1] {
            let payload = try history(limit - overhead + extra)
            XCTAssertEqual(payload.utf8.count, limit + extra)
            session.pendingHandoff = .init(payload: payload, createdAt: Date(), providerSwitchDelivery: .ready)
            let result = await runtime.providerSwitchSendAdmission(
                session: session, input: "", skipsAugmentation: true, supplementalInput: claim.fragment, autoWakeID: wake.wakeID
            )
            if extra == 0 {
                let preparation = try XCTUnwrap(try result.get())
                XCTAssertTrue(preparation.initialThreadInput.isEmpty)
                XCTAssertEqual(preparation.pendingOverseerMessageBytes, message.renderedBytes)
            } else {
                guard case .failure(.providerHandoverDoesNotFit) = result else {
                    return XCTFail("Expected the physical carrier ceiling to reject one extra byte")
                }
            }
        }
        // Only continuation wakes pass an already decorated input. An active session cannot
        // carry a new ready handover, even when its payload would exceed the byte limit.
        session.runState = .waitingForUser
        let continuation = await runtime.providerSwitchSendAdmission(
            session: session, input: claim.fragment, skipsAugmentation: true,
            inputAlreadyIncludesSupplement: true, autoWakeID: wake.wakeID
        )
        guard case .failure(.targetNotIdle) = continuation else { return XCTFail("Expected the active-run fence before budgeting") }
    }

    func testMessageStrippedAtRawHeadlessHandoffIsNotSuppressedAfterFailure() async throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let snapshot = try publishWakeWithStatusAndMessage(fixture)
        let endpoint = snapshot.observerEndpoint
        let message = try XCTUnwrap(snapshot.overseerMessages.first)
        let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(wake.requiredOverseerMessageOccurrence)
        wake.task?.cancel()
        XCTAssertNotNil(runtime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: wake.wakeID, endpoint: endpoint))
        let rawID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let claim = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: rawID))
        XCTAssertEqual(claim.dispatchID, .autoWake(wakeID: wake.wakeID))
        XCTAssertEqual(claim.overseerMessage?.occurrence, message.occurrence)
        runtime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        let proof = await runtime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.attemptedFingerprint?.overseerMessageOccurrences, [])

        // Lose message eligibility after successful proof; status still admits the dispatch.
        fixture.session.codexComputerUseArmingRequestID = UUID()
        let released = runtime.agentSessionLinkHandoffProviderInput(for: fixture.session, dispatchID: rawID, claim: claim, proof: proof)
        XCTAssertFalse(released.mustAbortDispatch)
        let releasedClaim = try XCTUnwrap(released.claim)
        XCTAssertNil(releasedClaim.overseerMessage)
        XCTAssertEqual(releasedClaim.passive?.receipt.deliveredStatuses.count, 1)
        runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: rawID)

        XCTAssertFalse(fixture.session.oversight.suppressedOverseerMessageOccurrences.contains(message.occurrence))
        fixture.session.codexComputerUseArmingRequestID = nil
        fixture.session.oversight.autoWakeOnUpdates = false
        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        let retry = fixture.session.oversight.pendingAutoWake
        retry?.task?.cancel()
        XCTAssertEqual(retry?.requiredOverseerMessageOccurrence, message.occurrence)
    }

    func testOverlappingSteerCannotEraseReleasedWakeMessageOnFailure() async throws {
        for keepAuthority in [true, false] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            let runtime = fixture.viewModel.linkExecutionRuntime
            let snapshot = try publishWakeWithStatusAndMessage(fixture)
            let message = try XCTUnwrap(snapshot.overseerMessages.first)
            let claim = try reservePendingWake(fixture)
            let runAttemptID = UUID()
            let prompt = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: runAttemptID)
            let batchID = UUID()
            let steer = AgentSessionLinkPromptDispatchID.acpActiveSteering(batchID: batchID)
            XCTAssertEqual(steer, .acpActiveSteering(batchID: batchID))
            XCTAssertNotEqual(steer, .acpActiveSteering(batchID: UUID()))

            // Keep the first transport unsettled while a second handoff shares its wake identity.
            runtime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
            let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim)
            XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: prompt))
            let first = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: prompt, claim: claim, proof: proof)
            XCTAssertEqual(first.claim?.overseerMessage?.occurrence, message.occurrence)
            XCTAssertEqual(session.oversight.pendingAutoWake?.attemptedFingerprint?.overseerMessageOccurrences, [message.occurrence])

            if !keepAuthority { runtime.test_agentSessionLinkOverseerMessageProof = { _ in nil } }
            let next = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: session, dispatchID: steer))
            XCTAssertEqual(next.dispatchID, claim.dispatchID)
            let denied = await runtime.agentSessionLinkProveProviderInput(for: session, claim: next)
            XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: steer))
            let second = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: steer, claim: next, proof: denied)
            XCTAssertFalse(second.mustAbortDispatch)
            XCTAssertNil(second.claim?.overseerMessage)
            XCTAssertEqual(second.claim?.passive?.receipt.deliveredStatuses.count, 1)
            XCTAssertEqual(session.oversight.pendingAutoWake?.attemptedFingerprint?.overseerMessageOccurrences, [message.occurrence])
            XCTAssertFalse(second.fragment?.contains(message.body) == true)
            if keepAuthority {
                let retry = try runtime.agentSessionLinkRetryPendingBaseline(for: session, dispatchID: prompt, claim: claim, proof: proof)
                XCTAssertEqual(retry?.overseerMessage?.occurrence, message.occurrence)
            }
            runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: steer)
            XCTAssertEqual(session.oversight.overseerMessageOwners[message.occurrence], prompt)
            runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: prompt)
            XCTAssertNil(session.oversight.overseerMessageOwners[message.occurrence])
            XCTAssertTrue(session.oversight.suppressedOverseerMessageOccurrences.contains(message.occurrence))
            runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: snapshot.observerEndpoint)
            XCTAssertNil(session.oversight.pendingAutoWake)
        }
    }

    func testMessageRequiredWakeWithHitchhikingStatusFailsClosedViaProductionAdmissionDecision() async throws {
        let fixture = try makeFixture()
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let sampleAttention = Self.attentionRequest(0)
        let ref = sampleAttention.reference
        let targetEp = sampleAttention.targetEndpoint
        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: endpoint.sessionID,
            linkSetRevision: 1,
            items: [.init(targetSessionID: targetEp.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: ref)]
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        fixture.session.runState = .running

        var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
        reducer.setAutoWakeLanes([
            .init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, isEffectivelySelected: false)
        ])
        reducer.enable(
            samples: [.init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, displayName: "Worker", status: .running, idleForSend: false)],
            linkSetRevision: 1
        )
        // Hitchhiking routine status change (routine Auto-wake is OFF, so this status alone cannot admit a wake)
        reducer.reconcile(
            samples: [.init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, displayName: "Worker", status: .idle, idleForSend: true)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(reference: ref, sourceEndpoint: targetEp, linkSetRevision: 1, body: "Required message with hitchhiker"),
            .accepted
        )
        let snap = reducer.snapshot
        let requiredMessage = try XCTUnwrap(snap.overseerMessages.first)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snap, to: endpoint)

        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredOverseerMessageOccurrence, requiredMessage.occurrence)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNotNil(claim.strippingOverseerMessage?.passive, "claim must carry a hitchhiking status row")

        fixture.viewModel.linkExecutionRuntime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        let proof = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)

        // While eligible, production admission supports both fresh handoff and accepted replay.
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkWakeClaimSupportsAdmission(claim, for: fixture.session))
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkWakeClaimSupportsAdmission(claim, for: fixture.session, isAcceptedReplay: true))

        // Arm Computer Use -> production handoff and accepted replay must both fail closed despite hitchhiking status.
        fixture.session.codexComputerUseArmingRequestID = UUID()
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkWakeClaimSupportsAdmission(claim, for: fixture.session))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkWakeClaimSupportsAdmission(claim, for: fixture.session, isAcceptedReplay: true))
        let freshReleased = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffProviderInput(
            for: fixture.session,
            dispatchID: claim.dispatchID,
            claim: claim,
            proof: proof
        )
        XCTAssertTrue(freshReleased.mustAbortDispatch, "production fresh handoff must abort message-required wake with only hitchhiking status")
        XCTAssertNil(freshReleased.fragment)

        // Disarm Computer Use and genuinely accept/settle the wake before testing accepted replay.
        fixture.session.codexComputerUseArmingRequestID = nil
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(
            session: fixture.session,
            context: AgentSessionLinkDispatchContext(session: fixture.session, dispatchID: claim.dispatchID),
            claim: claim
        )
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "accepted wake must settle pendingAutoWake before replay")
        XCTAssertTrue(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkCanReuseAcceptedPromptClaim(
                claim, for: fixture.session, dispatchID: claim.dispatchID
            )
        )

        // Re-arm Computer Use so accepted replay must strip the overseer message and evaluate the remaining passive batch.
        fixture.session.codexComputerUseArmingRequestID = UUID()

        // Case A: master Auto-wake OFF, lane unselected -> hitchhiking status cannot admit settled replay.
        let unselectedReplay = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffAcceptedReplay(
            for: fixture.session,
            claim: claim,
            proof: proof,
            requiresLaneBatch: true
        )
        XCTAssertTrue(unselectedReplay.mustAbortDispatch, "settled replay must abort when stripped wake leaves only unselected hitchhiking status")
        XCTAssertNil(unselectedReplay.fragment)

        // Case B: master Auto-wake ON, lane snoozed -> must still fail closed.
        fixture.session.oversight.autoWakeOnUpdates = true
        let snoozeSetResult = fixture.viewModel.linkExecutionRuntime.agentSessionLinkMutateAutoWakeSnooze(
            endpoint: endpoint,
            targetSessionID: targetEp.sessionID,
            expectedReference: ref,
            command: .set(durationSeconds: 600),
            origin: .user
        )
        XCTAssertNoThrow(try snoozeSetResult.get(), "setting active snooze must succeed before testing snoozed replay")
        reducer.setAutoWakeLanes([
            .init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, isEffectivelySelected: true)
        ])
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
        let snoozedReplay = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffAcceptedReplay(
            for: fixture.session,
            claim: claim,
            proof: proof,
            requiresLaneBatch: true
        )
        XCTAssertTrue(snoozedReplay.mustAbortDispatch, "settled replay must fail closed for a snoozed lane even when master Auto-wake is on")
        XCTAssertNil(snoozedReplay.fragment)

        // Case C: master Auto-wake OFF, lane individually selected and unsnoozed -> stripped replay keeps admitted status row.
        fixture.session.oversight.autoWakeOnUpdates = false
        let snoozeClearResult = fixture.viewModel.linkExecutionRuntime.agentSessionLinkMutateAutoWakeSnooze(
            endpoint: endpoint,
            targetSessionID: targetEp.sessionID,
            expectedReference: ref,
            command: .clear,
            origin: .user
        )
        XCTAssertNoThrow(try snoozeClearResult.get(), "clearing snooze must succeed")
        fixture.session.oversight.autoWakeTargetSessionIDs = [targetEp.sessionID]
        reducer.setAutoWakeLanes([
            .init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, isEffectivelySelected: true)
        ])
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
        fixture.session.oversight.pendingAutoWake?.task?.cancel()
        fixture.session.oversight.pendingAutoWake = nil
        let selectedReplay = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffAcceptedReplay(
            for: fixture.session,
            claim: claim,
            proof: proof,
            requiresLaneBatch: true
        )
        XCTAssertFalse(selectedReplay.mustAbortDispatch, "settled replay must admit an individually selected lane even when master Auto-wake is off")
        XCTAssertFalse(selectedReplay.fragment?.contains("Required message with hitchhiker") == true)
        XCTAssertTrue(selectedReplay.fragment?.contains("<change ") == true)
        XCTAssertNil(selectedReplay.claim?.overseerMessage)
        fixture.session.codexComputerUseArmingRequestID = nil
    }

    func testRoutinePendingRetryDisregardsOnlyItsOwnDispatchInterval() async throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let fixture = try makeFixture(fenceProviderLaunch: true)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let session = fixture.session
        try publishInventory(fixture, revision: 1)
        session.oversight.autoWakeOnUpdates = true
        session.oversight.routineWakeIntervalEnabled = true
        session.oversight.routineWakeIntervalSeconds = 300
        session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let claim = try reservePendingWake(fixture)
        XCTAssertNil(claim.overseerMessage)
        let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: claim.dispatchID))
        let first = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: claim.dispatchID, claim: claim, proof: proof)
        let sent = try XCTUnwrap(first.claim)
        let stamp = try XCTUnwrap(session.oversight.lastOversightWakeDispatch)
        settings.setAutomaticWakesPaused(true, commit: false)
        let retry = try runtime.agentSessionLinkRetryPendingBaseline(for: session, dispatchID: claim.dispatchID, claim: sent, proof: proof)
        XCTAssertEqual(retry?.fragment, sent.fragment)
        XCTAssertEqual(session.oversight.lastOversightWakeDispatch, stamp)
        session.oversight.lastOversightWakeDispatch = .init(
            observerEndpoint: stamp.observerEndpoint, instant: stamp.instant.advanced(by: .seconds(1))
        )
        XCTAssertThrowsError(try runtime.agentSessionLinkRetryPendingBaseline(
            for: session, dispatchID: claim.dispatchID, claim: sent, proof: proof
        ))
        runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: claim.dispatchID)
    }

    func testStrippingRequiredMessageCannotPromoteAnAlreadyDeferredStatus() async throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let session = fixture.session
        let clock = installSnoozeClock(fixture)
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)
        let snapshot = try publishWakeWithStatusAndMessage(fixture)
        let claim = try reservePendingWake(fixture)
        XCTAssertNotNil(session.oversight.pendingAutoWake?.requiredOverseerMessageOccurrence)
        XCTAssertEqual(claim.passive?.receipt.deliveredStatuses.count, 1)
        XCTAssertEqual(claim.overseerMessage?.occurrence, snapshot.overseerMessages.first?.occurrence)
        runtime.test_agentSessionLinkOverseerMessageProof = { _ in nil }
        let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: claim.dispatchID))
        let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: claim.dispatchID, claim: claim, proof: proof)
        XCTAssertTrue(released.mustAbortDispatch)
        XCTAssertNil(released.fragment)
        runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: claim.dispatchID)
    }

    func testSettledStrippedReplayIgnoresOwnIntervalStampOnRecovery() async throws {
        let fixture = try makeFixture()
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let sampleAttention = Self.attentionRequest(0)
        let ref = sampleAttention.reference
        let targetEp = sampleAttention.targetEndpoint
        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: endpoint.sessionID,
            linkSetRevision: 1,
            items: [.init(targetSessionID: targetEp.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: ref)]
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.oversight.autoWakeTargetSessionIDs = [targetEp.sessionID]
        fixture.session.oversight.routineWakeIntervalEnabled = true
        fixture.session.oversight.routineWakeIntervalSeconds = 300
        fixture.session.runState = .running

        var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
        reducer.setAutoWakeLanes([
            .init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, isEffectivelySelected: true)
        ])
        reducer.enable(
            samples: [.init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, displayName: "Worker", status: .running, idleForSend: false)],
            linkSetRevision: 1
        )
        reducer.reconcile(
            samples: [.init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, displayName: "Worker", status: .idle, idleForSend: true)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(reference: ref, sourceEndpoint: targetEp, linkSetRevision: 1, body: "Interval-limited message"),
            .accepted
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)

        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        var preparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        // Cross real physical acquisition (which stamps lastOversightWakeDispatch) and apply receipt.
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        XCTAssertNotNil(fixture.session.oversight.lastOversightWakeDispatch)
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(
            session: fixture.session,
            context: AgentSessionLinkDispatchContext(session: fixture.session, dispatchID: claim.dispatchID),
            claim: claim
        )
        let receipt = try XCTUnwrap(claim.passive?.receipt)
        reducer.apply(receipt)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)

        fixture.viewModel.linkExecutionRuntime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        let proof = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)

        // Arm Computer Use -> stripped replay must survive despite the wake's own interval stamp.
        fixture.session.codexComputerUseArmingRequestID = UUID()
        let replay = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffAcceptedReplay(
            for: fixture.session,
            claim: claim,
            proof: proof,
            requiresLaneBatch: true
        )
        XCTAssertFalse(replay.mustAbortDispatch, "settled stripped replay must not be blocked by the original wake's own interval stamp")
        XCTAssertFalse(replay.fragment?.contains("Interval-limited message") == true)
        XCTAssertTrue(replay.fragment?.contains("<change ") == true)
        XCTAssertNil(replay.claim?.overseerMessage)

        fixture.session.codexComputerUseArmingRequestID = nil
    }

    func testSettledStrippedReplayAdmitsOverflowOnlyClaimAfterReceiptApplied() async throws {
        let fixture = try makeFixture()
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let sampleAttention = Self.attentionRequest(0)
        let ref = sampleAttention.reference
        let targetEp = sampleAttention.targetEndpoint
        let lanes: [AgentSessionLinkPassiveStatusNotices.AutoWakeLane] = [
            .init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, isEffectivelySelected: true)
        ]
        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: endpoint.sessionID,
            linkSetRevision: 1,
            items: [.init(targetSessionID: targetEp.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: ref)]
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        fixture.session.runState = .running

        let message = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 1),
            sourceEndpoint: targetEp,
            observerEndpoint: endpoint,
            queuedAt: Date(timeIntervalSince1970: 1_700_000_010),
            body: "Overflow-paired message"
        )
        let preReceiptSnap = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 1,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [message],
            unacknowledgedOverflowCount: 1,
            overflowProduced: 1,
            autoWakeLanes: lanes
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(preReceiptSnap, to: endpoint)

        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(claim.passive?.includesUnattributedOverflow, true)

        var preparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        // Cross real physical acquisition and accept/settle the wake, then publish the post-receipt snapshot (0 unacknowledged overflow).
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(
            session: fixture.session,
            context: AgentSessionLinkDispatchContext(session: fixture.session, dispatchID: claim.dispatchID),
            claim: claim
        )
        let postReceiptSnap = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 2,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 1,
            autoWakeLanes: lanes
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(postReceiptSnap, to: endpoint)

        fixture.viewModel.linkExecutionRuntime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        let proof = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)

        // Arm Computer Use -> stripped replay must still admit the accepted overflow-only claim even though unacknowledgedOverflowCount is now 0.
        fixture.session.codexComputerUseArmingRequestID = UUID()
        let replay = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffAcceptedReplay(
            for: fixture.session,
            claim: claim,
            proof: proof,
            requiresLaneBatch: true
        )
        XCTAssertFalse(replay.mustAbortDispatch, "settled stripped overflow-only replay must use immutable claim overflow evidence after receipt application")
        XCTAssertFalse(replay.fragment?.contains("Overflow-paired message") == true)
        XCTAssertNotNil(replay.fragment)
        XCTAssertNil(replay.claim?.overseerMessage)
        fixture.session.codexComputerUseArmingRequestID = nil
    }

    func testSettledStrippedReplayRejectsIneligibleCoverageOnlyStatusHitchhiker() async throws {
        let fixture = try makeFixture()
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let sampleAttention = Self.attentionRequest(0)
        let ref = sampleAttention.reference
        let targetEp = sampleAttention.targetEndpoint
        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: endpoint.sessionID,
            linkSetRevision: 1,
            items: [.init(targetSessionID: targetEp.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: ref)]
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.oversight.autoWakeTargetSessionIDs = [targetEp.sessionID]
        fixture.session.runState = .running

        let lanes: [AgentSessionLinkPassiveStatusNotices.AutoWakeLane] = [
            .init(reference: ref, targetEndpoint: targetEp, targetSessionID: targetEp.sessionID, isEffectivelySelected: true)
        ]
        // Coverage-only status row (idle -> idle, no unpaid ordinaryThrough): rendered in the batch
        // alongside the overseer message, but never routine-wake eligible.
        let ineligibleEntry = AgentSessionLinkPassiveStatusNotices.PendingEntry(
            reference: ref,
            targetEndpoint: targetEp,
            targetSessionID: targetEp.sessionID,
            displayName: "Worker",
            fromStatus: .idle,
            toStatus: .idle,
            idleForSend: true,
            changeSequence: 1,
            edgeSequence: 1
        )
        XCTAssertFalse(ineligibleEntry.isRoutineWakeEligible)
        let message = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 1),
            sourceEndpoint: targetEp,
            observerEndpoint: endpoint,
            queuedAt: Date(timeIntervalSince1970: 1_700_000_010),
            body: "Message with ineligible status"
        )
        let preReceiptSnap = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 1,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [ineligibleEntry],
            attentionRequests: [],
            overseerMessages: [message],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: lanes
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(preReceiptSnap, to: endpoint)

        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNotNil(claim.strippingOverseerMessage?.passive, "claim must carry the coverage-only status row")

        var preparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(
            session: fixture.session,
            context: AgentSessionLinkDispatchContext(session: fixture.session, dispatchID: claim.dispatchID),
            claim: claim
        )
        let postReceiptSnap = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 2,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: lanes
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(postReceiptSnap, to: endpoint)

        fixture.viewModel.linkExecutionRuntime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        let proof = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)

        // Arm Computer Use -> stripped replay must fail closed because idle -> running is never routine-wake eligible even on a selected lane.
        fixture.session.codexComputerUseArmingRequestID = UUID()
        let replay = fixture.viewModel.linkExecutionRuntime.agentSessionLinkHandoffAcceptedReplay(
            for: fixture.session,
            claim: claim,
            proof: proof,
            requiresLaneBatch: true
        )
        XCTAssertTrue(replay.mustAbortDispatch, "settled stripped replay must reject a coverage-only ineligible status row even on an individually selected lane")
        XCTAssertNil(replay.fragment)
        fixture.session.codexComputerUseArmingRequestID = nil
    }

    func testNeedsUserAcquisitionRejectsPublishedRetirementButNotUnpublishedResolution() throws {
        for retired in [false, true] {
            let fixture = try makeFixture()
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = false
            fixture.session.runState = .running
            let attention = Self.attentionRequest(0, reason: .needsUser)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0], selectedTargetIndices: [], attentionRequests: [attention])
            let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            reserved.task?.cancel()
            let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: reserved.wakeID)))
            XCTAssertEqual(claim.passive?.receipt.deliveredAttentionOccurrences, [attention.occurrence])
            var preparing = reserved
            preparing.phase = .preparingDispatch
            preparing.task = nil
            fixture.session.oversight.pendingAutoWake = preparing
            if retired {
                try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, targetIndices: [], laneIndices: [0], selectedTargetIndices: [], attentionRequests: [])
            }
            // Without a new publication, acquisition deliberately uses the frozen observed-at notice.
            let acquired = fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID)
            XCTAssertEqual(acquired, !retired)
            if acquired { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID) }
        }
    }

    func testPurposefulAttentionSelectionBypassStillRequiresExactLaneGeneration() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertAttentionRequiresExactGeneration(reason)
        }
    }

    func testPostClaimUnlinkRefusesAttentionAndOldOccurrenceCannotReplayThroughRelinkedGeneration() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.runState = .running
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            selectedTargetIndices: [],
            attentionRequests: [attention]
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredAttentionOccurrence, attention.occurrence)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(
            try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences,
            [attention.occurrence]
        )

        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        // Unlink generation 1 while its exact attention-backed claim is already reserved. Preparation
        // must become a transport tombstone rather than trusting the immutable claim's stale grant.
        try publishLane(
            fixture,
            linkSetRevision: 2,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [1],
            selectedTargetIndices: []
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // A relinked generation is a different authority. Even if a later projection still carries
        // the retired occurrence, releasing the tombstone must not replay it through generation 2.
        try publishLane(
            fixture,
            linkSetRevision: 3,
            queueRevision: 3,
            targetIndices: [],
            laneIndices: [0],
            selectedTargetIndices: [],
            referenceGeneration: 2,
            attentionRequests: [attention]
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
        XCTAssertNil(fixture.viewModel.agentSessionLinkPromptClaimStore.pendingClaim(
            dispatchID: claim.dispatchID,
            observerSessionID: fixture.sessionID
        ))
    }

    func testBudgetOmissionOfRequiredAttentionBasisIsADefiniteNoCall() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertRequiredAttentionBudgetOmission(reason)
        }
    }

    func testAttentionDrivenWakeRequiresItsReservedOccurrenceAtPhysicalAcquisition() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let first = Self.attentionRequest(0, sequence: 1)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [first]
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(
            try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences,
            [first.occurrence]
        )

        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        let successor = Self.attentionRequest(0, sequence: 2)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [successor]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        let replayed = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "refusing the stale basis must replay the successor occurrence"
        )
        XCTAssertNotEqual(replayed.wakeID, reserved.wakeID)
        XCTAssertEqual(replayed.requiredAttentionOccurrence, successor.occurrence)
        XCTAssertEqual(replayed.wakeFingerprint?.attentionOccurrences, [successor.occurrence])
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
    }

    func testOwedReevaluationIsDrainedByNotAttemptedSettlement() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10
        )
        let absorbedFingerprint = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake
        ).wakeFingerprint
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)

        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        )
        let replayed = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "a definite no-call settlement must replay the absorbed publication"
        )
        XCTAssertNotEqual(replayed.wakeID, reserved.wakeID)
        XCTAssertEqual(replayed.wakeFingerprint, absorbedFingerprint)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
    }

    func testUnreadyCatalogDoesNotDelayOrDuplicateOwedWake() async throws {
        let fixture = try makeFixture(catalogReady: false)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        try await AsyncTestWait.waitUntil("the owed wake without a tool-list refresh") {
            await MainActor.run {
                fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
            }
        }
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)

        let projection = try publishCatalogProjection(fixture, revision: 1, hasAgentSessionLink: true)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        // Discovery catching up must not reserve a second wake for the same pending batch.
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishRunCatalogProjection(
            projection,
            to: reserved.observerEndpoint
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: reserved.observerEndpoint,
            reason: .settingDisabled
        )
    }

    func testColdRestoredObserverSchedulesPurposefulAttentionWithoutPriorRunCatalog() throws {
        let fixture = try makeFixture(catalogReady: false)
        let priorRunID = try XCTUnwrap(fixture.session.runID)
        XCTAssertTrue(fixture.session.clearRunID(ifCurrent: priorRunID))
        try publishInventory(fixture, revision: 1)
        XCTAssertEqual(fixture.session.runState, .idle)

        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [attention]
        )

        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "a cold-restored observer must be able to bootstrap the run that creates its catalog"
        )
        reserved.task?.cancel()
        XCTAssertNil(fixture.session.runID)
        XCTAssertEqual(reserved.requiredAttentionOccurrence, attention.occurrence)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(
            try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences,
            [attention.occurrence]
        )
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: reserved.observerEndpoint,
            reason: .settingDisabled
        )
    }

    func testColdRestoredRoutineWakeStillRequiresSelection() throws {
        let fixture = try makeFixture(catalogReady: false)
        let priorRunID = try XCTUnwrap(fixture.session.runID)
        XCTAssertTrue(fixture.session.clearRunID(ifCurrent: priorRunID))
        try publishInventory(fixture, revision: 1)
        XCTAssertEqual(fixture.session.runState, .idle)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "cold restoration must not broaden routine Auto-wake admission"
        )

        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10
        )
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "a selected routine update must bootstrap a cold-restored observer"
        )
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(try XCTUnwrap(claim.passive).receipt.deliveredStatuses.count, 1)
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: reserved.observerEndpoint,
            reason: .settingDisabled
        )
    }

    func testParkedAttentionWakePreparesAfterExecutionLocationCancellation() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.runState = .running
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 1,
            targetIndices: [], laneIndices: [0], attentionRequests: [attention]
        )
        try await AsyncTestWait.waitUntil("the attention wake to park behind the active run") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement }
        }
        let parked = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        // Exercise the production preparation seam without launching a provider after settlement.
        parked.task?.cancel()
        let reservationFence = AgentRunStartStopFence(session: fixture.session)
        fixture.session.isChangingExecutionLocation = true
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .executionLocationChange, origin: .internalLifecycle
        )
        fixture.session.runState = .idle
        let runID = try XCTUnwrap(fixture.session.runID)
        XCTAssertTrue(fixture.session.clearRunID(ifCurrent: runID))
        fixture.session.isChangingExecutionLocation = false

        XCTAssertFalse(reservationFence.permitsStart(of: fixture.session))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, parked.wakeID)
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID), parked.observerEndpoint)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .autoWake(wakeID: parked.wakeID)
        ))
        XCTAssertEqual(try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences, [attention.occurrence])
        let options = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(
            wakeID: parked.wakeID, endpoint: parked.observerEndpoint
        ))
        let dispatchFence = try XCTUnwrap(options.stopFence)
        XCTAssertEqual(options.laneUpdateWakeID, parked.wakeID)
        XCTAssertTrue(dispatchFence.permitsStart(of: fixture.session))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .preparingDispatch)

        // A cancellation after preparation must still invalidate the producer, never re-stamp it.
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .executionLocationChange, origin: .internalLifecycle
        )
        XCTAssertFalse(dispatchFence.permitsStart(of: fixture.session))
        XCTAssertNil(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(
            wakeID: parked.wakeID, endpoint: parked.observerEndpoint
        ))
    }

    func testExplicitStopCannotPrepareAParkedAttentionWake() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.runState = .running
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 1,
            targetIndices: [], laneIndices: [0], attentionRequests: [Self.attentionRequest(0)]
        )
        try await AsyncTestWait.waitUntil("the attention wake to park before Stop") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement }
        }
        let parked = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .explicitStop
        )
        fixture.session.runState = .idle
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(
            wakeID: parked.wakeID, endpoint: parked.observerEndpoint
        ))
    }

    func testPreparationFinalizerReleasesStoppedUnacquiredWakeWhileRunRemainsActive() async throws {
        for reacquire in [false, true] {
            let fixture = try makeFixture()
            let origin = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID))
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            fixture.session.runState = .running
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            attempt.task?.cancel()
            attempt.phase = .preparingDispatch
            attempt.physicalOutcome = .notAttempted
            fixture.session.oversight.pendingAutoWake = attempt
            if reacquire {
                let scope = origin.writer.scope
                var members = scope.sessions
                members.removeValue(forKey: fixture.tabID)
                scope.replaceSessions(members)
                members[fixture.tabID] = fixture.session
                scope.replaceSessions(members)
                XCTAssertFalse(origin.isCurrent)
                XCTAssertTrue(try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID)).isCurrent)
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
            }
            // Characterize the existing Stop-retraction/finalizer subpath without invoking
            // an old physical-dispatch hook. This does not exercise runner cancelRun or prove
            // its wiring: neither of these wake operations resolves writer authority.
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session)
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
            await fixture.viewModel.linkExecutionRuntime.agentSessionLinkAwaitPhysicalDispatchSettlement(wakeID: attempt.wakeID, endpoint: attempt.observerEndpoint)
            XCTAssertTrue(fixture.session.runState.isActive)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, attempt.wakeFingerprint)
        }
    }

    func testUserStopRetractsOnlyPreDispatchAutoWakePhases() throws {
        for phase: AgentSessionLinkAutoWakeAttempt.Phase in [
            .scheduled, .awaitingSettlement, .preparingDispatch,
            .cancelledBeforeDispatch, .dispatching
        ] {
            let fixture = try makeFixture()
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            fixture.session.runState = .running
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            var reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            reserved.task?.cancel()
            reserved.phase = phase
            fixture.session.oversight.pendingAutoWake = reserved

            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session)
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, reserved.wakeFingerprint)
            switch phase {
            case .scheduled, .awaitingSettlement:
                XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            case .preparingDispatch, .cancelledBeforeDispatch:
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session)
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
            case .dispatching:
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
            }
        }
    }

    func testObserverAdmitsOneWakeForCancelledTargetStatusEdge() throws {
        // This fixture is the observer side of Stop: the target's accepted cancelled publication
        // appears here as one running -> idle status edge, not as a target-side wake retraction.
        let observer = try makeFixture()
        try publishInventory(observer, revision: 1)
        observer.session.oversight.autoWakeOnUpdates = true
        observer.session.runState = .running
        XCTAssertNil(observer.session.oversight.suppressedWakeFingerprint)
        try publishLane(
            observer, linkSetRevision: 1, queueRevision: 0,
            targetIndices: [], laneIndices: [0]
        )
        XCTAssertNil(observer.session.oversight.pendingAutoWake)
        try publishLane(observer, linkSetRevision: 1, queueRevision: 1)
        let first = try XCTUnwrap(observer.session.oversight.pendingAutoWake)
        first.task?.cancel()
        try publishLane(observer, linkSetRevision: 1, queueRevision: 1)
        XCTAssertEqual(observer.session.oversight.pendingAutoWake?.wakeID, first.wakeID)
        XCTAssertEqual(observer.session.oversight.pendingAutoWake?.wakeFingerprint, first.wakeFingerprint)
        observer.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: first.observerEndpoint, reason: .settingDisabled
        )
    }

    func testBusyWakeAwaitsOneCancellableObservationSubscription() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        for _ in 0 ..< 10 {
            await Task.yield()
        }

        let parked = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(parked.phase, .awaitingSettlement)
        XCTAssertNotNil(parked.task, "busy reevaluation must own the awaited readiness subscription")
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: parked.observerEndpoint,
            reason: .settingDisabled
        )
        XCTAssertTrue(parked.task?.isCancelled == true)
    }

    func testQueueSideCompetitionCannotEraseDispatchingWakeIdentity() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        fixture.session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: reserved.wakeID,
            observerEndpoint: reserved.observerEndpoint,
            queueEpoch: reserved.queueEpoch,
            queueRevision: reserved.queueRevision,
            wakeFingerprint: reserved.wakeFingerprint,
            admissionBasis: reserved.admissionBasis,
            attemptedFingerprint: reserved.wakeFingerprint,
            physicalOutcome: .ambiguous,
            phase: .dispatching,
            task: nil
        )

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, targetIndices: [])

        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        )
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(
            fixture.session.oversight.suppressedWakeFingerprint,
            reserved.wakeFingerprint
        )
    }

    /// The pipeline the product ruling exists to allow: wake, accept, new edge, wake again — with no
    /// local user turn anywhere in between.
    ///
    /// Each accepted wake used to leave the observer on a non-local origin that only a fresh human
    /// utterance could clear, so a delegated multi-stage pipeline stalled at the *second* Auto-wake
    /// even though the user had already granted and selected the lane. Admission is now decided by
    /// selection, snooze, and whether a genuinely new edge exists.
    func testRepeatedAutonomousWakesAdmitWithoutAnyInterveningLocalUserTurn() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true

        var queueRevision: UInt64 = 0
        var edgeOffset: UInt64 = 0
        var acceptedWakeIDs: [UUID] = []
        for wakeNumber in 1 ... 3 {
            queueRevision += 1
            edgeOffset += 10
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: queueRevision,
                edgeSequenceOffset: edgeOffset
            )
            let attempt = try XCTUnwrap(
                fixture.session.oversight.pendingAutoWake,
                "wake \(wakeNumber) must be admitted by its own new edge"
            )

            // Accepted exactly as a provider would, through the claim that carries its identity.
            let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
                for: fixture.session,
                dispatchID: .autoWake(wakeID: attempt.wakeID)
            ))
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
            acceptedWakeIDs.append(attempt.wakeID)
            XCTAssertNil(
                fixture.session.oversight.pendingAutoWake,
                "wake \(wakeNumber) must settle on acceptance"
            )
        }

        XCTAssertEqual(Set(acceptedWakeIDs).count, 3, "each wake has its own identity")
        for wakeID in acceptedWakeIDs {
            XCTAssertEqual(
                fixture.session.items.count(where: { $0.id == wakeID }),
                1,
                "each accepted wake leaves exactly one visible provenance row"
            )
        }
    }

    /// Two independently granted, independently selected directions each keep waking on their own
    /// new routine status edges — and routine selection is what stops one of them.
    ///
    /// This is the accepted product consequence of the deletion, pinned rather than papered over.
    /// Neither grant implies the other; the user created both. The transport deliberately encodes no
    /// reciprocal detector, cycle counter, or cooldown. Per-lane snooze and Auto-wake deselection stop
    /// this routine status churn; exact purposeful attention may bypass both, while unlink remains the
    /// hard control for that signal. This test exercises only the routine-status half.
    func testReciprocalRoutineStatusEdgesStopWhenOneDirectionIsDeselected() throws {
        let observerA = try makeFixture()
        let observerB = try makeFixture()
        for fixture in [observerA, observerB] {
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
        }

        // Round 1: each direction's own new edge admits its own wake.
        try publishLane(observerA, linkSetRevision: 1, queueRevision: 1, edgeSequenceOffset: 10)
        try publishLane(observerB, linkSetRevision: 1, queueRevision: 1, edgeSequenceOffset: 10)
        let wakeA1 = try XCTUnwrap(observerA.session.oversight.pendingAutoWake).wakeID
        let wakeB1 = try XCTUnwrap(observerB.session.oversight.pendingAutoWake).wakeID
        try acceptWake(observerA, wakeID: wakeA1)
        try acceptWake(observerB, wakeID: wakeB1)

        // Round 2: each accepted wake is itself a lifecycle change the *other* side observes, and
        // that genuinely new edge admits again. No local user turn happened anywhere.
        try publishLane(observerA, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 20)
        try publishLane(observerB, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 20)
        let wakeA2 = try XCTUnwrap(
            observerA.session.oversight.pendingAutoWake,
            "reciprocal churn is an accepted consequence, not something the transport damps"
        ).wakeID
        XCTAssertNotEqual(wakeA2, wakeA1)
        XCTAssertNotNil(observerB.session.oversight.pendingAutoWake)
        try acceptWake(observerA, wakeID: wakeA2)
        let wakeB2 = try XCTUnwrap(observerB.session.oversight.pendingAutoWake).wakeID
        try acceptWake(observerB, wakeID: wakeB2)

        // The user applies a control to one direction only.
        let endpointA = try AgentSessionLinkEndpointTestSupport.endpoint(
            observerA.viewModel,
            tabID: observerA.tabID
        )
        XCTAssertTrue(observerA.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(
            false,
            for: endpointA
        ))
        observerA.session.oversight.autoWakeTargetSessionIDs = []

        try publishLane(
            observerA,
            linkSetRevision: 1,
            queueRevision: 3,
            edgeSequenceOffset: 30,
            selectedTargetIndices: []
        )
        try publishLane(observerB, linkSetRevision: 1, queueRevision: 3, edgeSequenceOffset: 30)

        XCTAssertNil(
            observerA.session.oversight.pendingAutoWake,
            "deselecting Auto-wake must stop later admission for that direction"
        )
        XCTAssertNotNil(
            observerB.session.oversight.pendingAutoWake,
            "a control on one direction must not silence the other"
        )
    }

    /// Master off plus an unselected lane is the combination that must stay silent, and selecting
    /// that same lane is what makes its next update wake-eligible.
    func testMasterOffLeavesAnUnselectedLaneSilentUntilThatLaneIsSelected() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "an unselected lane must not reserve a turn while the master switch is off"
        )

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10,
            selectedTargetIndices: [0]
        )
        XCTAssertNotNil(
            fixture.session.oversight.pendingAutoWake,
            "a granular selection is sufficient on its own"
        )
    }

    /// Overflow is a whole-queue count, never attributed to the lane that produced it.
    ///
    /// Regression: "some lane is selected" was enough for overflow to reserve a wake, so dropped
    /// edges belonging to an excluded target started an autonomous turn — the selected lane's only
    /// contribution being that it existed.
    func testOverflowFromAnUnselectedLaneCannotWakeMerelyBecauseAnotherLaneIsSelected() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)

        // No entries at all, so the unattributed overflow is the only thing that could trigger a
        // wake — and one of the two live lanes is excluded from Auto-wake.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            overflow: 2,
            selectedTargetIndices: [0]
        )

        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "overflow that may have come from an excluded lane must not reserve a turn"
        )
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "refusing to wake is not discarding the queue: the overflow stays owed to a natural turn"
        )
    }

    /// The conservative rule is not "overflow never wakes": once every live lane is selected, the
    /// dropped edges provably belong to lanes the user opted in to.
    ///
    /// Scheduling and the acceptance fence must apply the identical predicate, so an attempt admitted
    /// under "every lane selected" stops qualifying the moment one of them is excluded.
    func testOverflowWakesOnlyWhenEveryLiveLaneIsSelectedAndTheFenceAppliesTheSameRule() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            overflow: 2,
            selectedTargetIndices: [0, 1]
        )
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "overflow across a fully selected lane set is wake-eligible"
        )

        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        fixture.session.oversight.autoWakeTargetSessionIDs = [Self.targetID(0)]

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        // Master-on satisfies the rule by construction, so the whole-observer case keeps waking on
        // overflow alone even while the granular set is a strict subset.
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0, 1],
            overflow: 2,
            selectedTargetIndices: [0]
        )
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)
    }

    /// Selection is live session state; the lane flag in a published snapshot is only the projection
    /// of it that publication froze, and the two disagree for exactly as long as a refresh takes.
    ///
    /// Regression: the acceptance fence read that projection, so a lane the user deselected while a
    /// wake was already preparing could still cross the provider transport boundary and start a turn
    /// nobody asked for.
    func testDeselectingALaneRefusesItsWakeAtTheAcceptanceFenceBeforeAnyRepublication() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [0])
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        // Deselected with no republication: the snapshot the fence used to consult still reports the
        // lane as selected, so only a live read can refuse this.
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?
                .autoWakeLanes.map(\.isEffectivelySelected),
            [true],
            "precondition: the published projection has not caught up with the deselection"
        )

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(
            fixture.session.oversight.suppressedWakeFingerprint,
            "a refusal before the transport boundary suppresses nothing"
        )
    }

    /// The same live selection is what makes the mutation itself retract an attempt, rather than
    /// leaving a deselected lane's wake alive until something else happens to re-evaluate it.
    func testDeselectingALaneRetractsAScheduledWakeSynchronously() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [0])
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)

        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeTargetSessionIDs([], for: endpoint))

        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "deselecting stops scheduling; it does not discard the queue"
        )
    }

    /// Once selection retracts a preparing attempt, later selection writes cannot release its transport
    /// tombstone. Only a path that proves the provider call did not occur may retire that identity.
    func testRepeatedSelectionChangesDoNotClearPreDispatchTombstone() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [0],
            laneIndices: [0],
            selectedTargetIndices: []
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(false, for: endpoint))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeTargetSessionIDs(
            [Self.targetID(0)],
            for: endpoint
        ))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeTargetSessionIDs([], for: endpoint))
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.wakeID,
            reserved.wakeID,
            "repeated selection loss must not clear the dispatch-ID fence"
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "the refused physical boundary safely releases the tombstone"
        )
    }

    /// Selecting a lane makes its *next* update wake-eligible and changes nothing retroactively.
    ///
    /// Selection is read live rather than from the lane's frozen projection, so a freshly selected
    /// lane does not have to wait for an authoritative republication to become eligible — and an
    /// already-published edge that predates the selection does not manufacture a turn either.
    func testSelectingALaneMakesItsNextUpdateEligibleWithoutRetroactiveWake() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)

        // The lane is live and unselected, with no queued edge yet.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            selectedTargetIndices: []
        )
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeTargetSessionIDs(
            [Self.targetID(0)],
            for: endpoint
        ))
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "selecting a lane must not retroactively wake on state that already existed"
        )

        // The lane's next genuine edge is eligible under the new selection.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10,
            selectedTargetIndices: [0]
        )
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)
    }

    /// This cancellation test owns wake scheduling; positive exact-Read/frontier and physical
    /// waiting-resume coverage uses the shared real-authority fixture in the adapter suite.
    func testLocalInputCancelledWaitingAutoWakeDuringReadProofDoesNotResumeOrConsume() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let gate = TestReleaseFence(name: "waiting Auto-wake optional Read cancellation")
        fixture.viewModel.test_agentSessionLinkLocalInputDecoration = { baseline in
            .init(fragment: baseline.fragment + "\n<user_input>must not escape</user_input>", markupDeltaBytes: 43, requirements: [])
        }
        fixture.viewModel.test_agentSessionLinkLocalInputReadProof = { _ in
            await gate.enterAndWait()
            return false
        }
        let waiting = Task { @MainActor in try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID) }
        defer { gate.release()
            let continuation = fixture.session.instructionContinuation
            fixture.session.instructionWait = nil

            continuation?.resume(throwing: CancellationError())
            waiting.cancel()
        }
        try await AsyncTestWait.waitUntil("waiting continuation installed before wake") {
            await MainActor.run { fixture.session.instructionContinuation != nil }
        }
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let entered = await gate.waitUntilEntered()
        guard entered else { return XCTFail("waiting Auto-wake never entered optional Read proof") }
        let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let task = try XCTUnwrap(wake.task)
        let snapshot = fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
        task.cancel()
        gate.release()
        await task.value
        XCTAssertNotNil(fixture.session.instructionContinuation)
        XCTAssertFalse(fixture.session.items.contains { $0.id == wake.wakeID && $0.kind == .system })
        XCTAssertNil(fixture.session.oversight.pendingAutoWake?.attemptedFingerprint)
        XCTAssertNotEqual(fixture.session.oversight.pendingAutoWake?.physicalOutcome, .accepted)
        XCTAssertEqual(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID], snapshot)
        fixture.session.oversight.autoWakeOnUpdates = false
        let continuation = fixture.session.instructionContinuation
        fixture.session.instructionWait = nil

        continuation?.resume(throwing: CancellationError())
        _ = try? await waiting.value
    }

    func testWaitingAutoWakeProofCannotCancelSuccessorWakeOrConsumeReplacementWait() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let gate = TestReleaseFence(name: "old waiting wake proof")
        fixture.viewModel.test_agentSessionLinkLocalInputDecoration = { baseline in
            .init(fragment: baseline.fragment + "\n<user_input>old wake</user_input>", markupDeltaBytes: 33, requirements: [])
        }
        fixture.viewModel.test_agentSessionLinkLocalInputReadProof = { _ in await gate.enterAndWait()
            return false
        }
        let first = Task { try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID) }
        defer {
            gate.release()
            fixture.session.oversight.pendingAutoWake?.task?.cancel()
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: fixture.session)
            first.cancel()
        }
        try await AsyncTestWait.waitUntil("first instruction wait before wake") { fixture.session.instructionWait != nil }
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let entered = await gate.waitUntilEntered()
        guard entered else { return XCTFail("Old wake must reach its proof boundary") }
        let old = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let oldTask = try XCTUnwrap(old.task)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let command = try XCTUnwrap(runtime.instructionCommand(for: fixture.session))
        try runtime.replacePriorInstructionWait(command: command)
        do { _ = try await first.value
            XCTFail("Replacement settles the first wait")
        } catch { XCTAssertTrue(error is CancellationError) }
        let nextID = UUID()
        let second = Task { try await runtime.waitForInstruction(command: command, waitID: nextID, prompt: "Replacement", timeoutSeconds: nil) }
        defer {
            gate.release()
            fixture.session.oversight.autoWakeOnUpdates = false
            fixture.session.oversight.pendingAutoWake?.task?.cancel()
            fixture.session.oversight.pendingAutoWake = nil
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: fixture.session)
            second.cancel()
        }
        try await AsyncTestWait.waitUntil("replacement instruction wait") { fixture.session.instructionWaitID == nextID }
        let successorID = UUID()
        fixture.session.oversight.pendingAutoWake = .init(
            wakeID: successorID, observerEndpoint: old.observerEndpoint,
            queueEpoch: old.queueEpoch, queueRevision: old.queueRevision, wakeFingerprint: old.wakeFingerprint,
            admissionBasis: old.admissionBasis, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .scheduled, task: nil
        )
        let notices = fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
        gate.release()
        await oldTask.value
        XCTAssertEqual(fixture.session.instructionWaitID, nextID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, successorID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .scheduled)
        XCTAssertEqual(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID], notices)
        XCTAssertFalse(fixture.session.items.contains { $0.id == old.wakeID && $0.kind == .system })
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: fixture.session)
        _ = try? await second.value
    }

    /// Drives the real waiting-instruction continuation from suspension through lane acceptance.
    /// The returned origin, user-activity timestamp, and transcript authorship are the observable
    /// contract that distinguishes this from an ordinary user answer.
    func testWaitingAutoWakeDuringCarryingSwitchKeepsDistinctDispatchOwners() async throws {
        let fixture = try makeFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        try publishInventory(fixture, revision: 1)
        let request = AgentChatItem.user("retained history", sequenceIndex: 0)
        let turn = AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
        let projection = try AgentProviderHandover.project(AgentTranscript(turns: [turn]))
        let source = try AgentProviderHandover.Source(provider: "source", model: "source-model")
        let payload = AgentProviderHandover.render(AgentProviderHandover.history(projection, source: source, historyReference: nil))
        session.pendingHandoff = .init(payload: payload, createdAt: Date(), providerSwitchDelivery: .ready)
        vm.test_setAgentSessionSaver { _, _, _ in FileManager.default.temporaryDirectory.appendingPathComponent("wake-switch-\(UUID()).json") }
        guard case let .success(.some(preparation)) = await vm.linkExecutionRuntime.providerSwitchSendAdmission(session: session, input: "new task") else {
            return XCTFail("A fitting handover must admit before its carrying run")
        }
        let messages = await vm.linkExecutionRuntime.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
        XCTAssertNotNil(messages)
        session.beginRunAttempt(source: "test.switch.waitingAutoWake")
        let carryingID = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: UUID())
        XCTAssertTrue(vm.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: carryingID))
        let carryingProof = try XCTUnwrap(session.pendingHandoff.providerSwitchDispatch)
        XCTAssertEqual(carryingProof.dispatchID, carryingID)
        session.runState = .running
        session.oversight.autoWakeOnUpdates = true
        let userRowsBefore = session.items.count(where: { $0.kind == .user })
        let waiting = Task { @MainActor in
            try await vm.waitForNextUserInstruction(tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 30)
        }
        try await AsyncTestWait.waitUntil("the carrying run's instruction continuation") {
            await MainActor.run { session.instructionContinuation != nil }
        }
        defer {
            session.instructionTimeoutTask?.cancel()
            session.instructionContinuation?.resume(throwing: CancellationError())
            session.instructionWait = nil
            waiting.cancel()
        }
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let wake = try XCTUnwrap(session.oversight.pendingAutoWake)
        XCTAssertNotEqual(AgentSessionLinkPromptDispatchID.autoWake(wakeID: wake.wakeID), carryingID)
        do {
            try await AsyncTestWait.waitUntil("the lane update to resume the carrying run") {
                await MainActor.run { session.instructionContinuation == nil }
            }
        } catch {
            XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch, carryingProof)
            XCTAssertEqual(session.oversight.pendingAutoWake?.wakeID, wake.wakeID)
            XCTAssertNotNil(vm.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: .autoWake(wakeID: wake.wakeID), observerSessionID: fixture.sessionID))
            return XCTFail("A distinct wake remains claimed without resuming the carrying run")
        }
        await wake.task?.value
        XCTAssertNil(session.oversight.pendingAutoWake, "The continuation's own wake must settle")
        XCTAssertNil(vm.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: .autoWake(wakeID: wake.wakeID), observerSessionID: fixture.sessionID), "The accepted continuation must release its own prompt claim")
        XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch, carryingProof, "A lane continuation must neither rebind nor accept the carrying handover")
        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
        XCTAssertEqual(session.pendingHandoff.payload, payload)
        guard session.instructionContinuation == nil else {
            return XCTFail("The lane update must resume the existing continuation, not strand an owed wake")
        }
        let response = try await waiting.value
        XCTAssertEqual(response.origin, .laneUpdateAutoWake(wakeID: wake.wakeID))
        XCTAssertEqual(session.items.count(where: { $0.id == wake.wakeID && $0.kind == .system }), 1)
        XCTAssertEqual(session.items.count(where: { $0.kind == .user }), userRowsBefore)
        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.reason == "providerSwitch" && $0.recoveryDiagnostic?.outcome == "sent" })
    }

    func testWaitingContinuationPreservesSystemOriginWithoutUserAttribution() async throws {
        let fixture = try makeFixture()
        // This assertion also covers Claude's non-Codex token accounting; the generic fixture uses
        // OpenCode only to keep unrelated exact-catalog readiness out of admission tests.
        fixture.session.selectedAgent = .claudeCode
        #if DEBUG
            let projection = try publishCatalogProjection(
                fixture,
                revision: 2,
                hasAgentSessionLink: true
            )
            let routeToken = try XCTUnwrap(projection.routeToken)
            fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in
                routeToken
            }
            fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
                candidate == routeToken && tabID == fixture.tabID
            }
        #endif
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let priorUserActivity = Date(timeIntervalSince1970: 123)
        fixture.session.lastUserMessageAt = priorUserActivity
        fixture.session.activeNonCodexTurnTokenAccumulator = .init()
        let userRowsBefore = fixture.session.items.count(where: { $0.kind == .user })

        let waiting = Task { @MainActor in
            try await fixture.viewModel.waitForNextUserInstruction(
                tabID: fixture.tabID,
                prompt: "What next?",
                timeoutSeconds: 5
            )
        }
        for _ in 0 ..< 20 where fixture.session.instructionContinuation == nil {
            await Task.yield()
        }
        XCTAssertNotNil(fixture.session.instructionContinuation)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let response = try await waiting.value
        guard case let .laneUpdateAutoWake(wakeID) = response.origin else {
            return XCTFail("expected the waiting continuation to preserve lane-update origin")
        }

        XCTAssertEqual(fixture.session.lastUserMessageAt, priorUserActivity)
        XCTAssertEqual(fixture.session.items.count(where: { $0.kind == .user }), userRowsBefore)
        XCTAssertEqual(fixture.session.items.count(where: { $0.id == wakeID && $0.kind == .system }), 1)
        XCTAssertNil(fixture.session.instructionContinuation)
        XCTAssertEqual(fixture.session.runState, .running)
        XCTAssertEqual(
            fixture.session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens,
            0
        )
        XCTAssertGreaterThan(
            fixture.session.activeNonCodexTurnTokenAccumulator?.estimatedToolInputTokens ?? 0,
            0,
            "system-origin continuation text still consumes provider context"
        )
    }

    /// Purposeful attention must survive Codex's exact-catalog readiness suspension, reserve the
    /// same immutable claim as the idle route, and cross the shared physical-acquisition fence before
    /// the existing waiting continuation resumes.
    func testCodexWaitingContinuationCarriesPurposefulAttentionThroughReadinessClaimAndAcquisition() async throws {
        #if DEBUG
            let fixture = try makeFixture()
            fixture.session.selectedAgent = .codexExec
            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            fixture.session.codexController = controller
            defer {
                fixture.session.instructionTimeoutTask?.cancel()
                fixture.session.instructionWait?.timeoutTask = nil
                fixture.session.instructionContinuation?.resume(throwing: CancellationError())
                fixture.session.instructionWait = nil

                fixture.session.waitingPrompt = nil
                withExtendedLifetime(controller) {}
            }

            let authorityGate = AutoWakeCatalogAuthorityGate()
            fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in
                await authorityGate.requirement()
            }
            let projection = try publishCatalogProjection(
                fixture,
                revision: 2,
                hasAgentSessionLink: true
            )
            let routeToken = try XCTUnwrap(projection.routeToken)
            fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = {
                requestedRunID,
                requestedWindowID,
                requestedTabID in
                guard requestedRunID == routeToken.runID,
                      requestedWindowID == routeToken.observerEndpoint.windowID,
                      requestedTabID == routeToken.observerEndpoint.tabID
                else { return nil }
                return routeToken
            }
            fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
                candidate == routeToken && tabID == fixture.tabID
            }
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            let userRowsBefore = fixture.session.items.count(where: { $0.kind == .user })

            let waiting = Task { @MainActor in
                try await fixture.viewModel.waitForNextUserInstruction(
                    tabID: fixture.tabID,
                    prompt: "What next?",
                    timeoutSeconds: 10
                )
            }
            try await AsyncTestWait.waitUntil("the Codex continuation to install") {
                await MainActor.run { fixture.session.instructionContinuation != nil }
            }

            let attention = Self.attentionRequest(0)
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: 1,
                targetIndices: [],
                laneIndices: [0],
                attentionRequests: [attention]
            )
            await authorityGate.waitUntilEntered()
            XCTAssertEqual(
                fixture.session.oversight.pendingAutoWake?.requiredAttentionOccurrence,
                attention.occurrence
            )
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(
                false,
                for: routeToken.observerEndpoint
            ))
            XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)
            XCTAssertTrue(fixture.session.oversight.autoWakeTargetSessionIDs.isEmpty)
            XCTAssertEqual(
                fixture.session.oversight.pendingAutoWake?.requiredAttentionOccurrence,
                attention.occurrence,
                "routine deselection during readiness suspension must retain exact purposeful attention"
            )
            XCTAssertNotNil(
                fixture.session.instructionContinuation,
                "readiness must settle before attention claim selection and acquisition"
            )
            await authorityGate.open()

            let response = try await waiting.value
            guard case let .laneUpdateAutoWake(wakeID) = response.origin else {
                return XCTFail("expected purposeful attention to resume with lane-update origin")
            }
            let providerText = try XCTUnwrap(response.text)
            XCTAssertTrue(providerText.contains(
                "<attention_request session_id=\"\(attention.targetSessionID.uuidString)\""
            ))
            XCTAssertEqual(fixture.session.items.count(where: { $0.kind == .user }), userRowsBefore)
            XCTAssertEqual(
                fixture.session.items.count(where: { $0.id == wakeID && $0.kind == .system }),
                1
            )
            XCTAssertNil(fixture.session.instructionContinuation)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testCodexWaitingAutoWakeReadinessSupersessionSettlesAttemptWithoutDispatch() async throws {
        #if DEBUG
            let fixture = try makeFixture()
            fixture.session.selectedAgent = .codexExec
            let authorityGate = AutoWakeCatalogAuthorityGate()
            fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in
                await authorityGate.requirement()
            }
            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            fixture.session.codexController = controller
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true

            let waiting = Task { @MainActor in
                try await fixture.viewModel.waitForNextUserInstruction(
                    tabID: fixture.tabID,
                    timeoutSeconds: 10
                )
            }
            try await AsyncTestWait.waitUntil("the auto-wake continuation to install") {
                await MainActor.run { fixture.session.instructionContinuation != nil }
            }
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
                fixture.viewModel,
                tabID: fixture.tabID
            )
            fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { routeToken, tabID in
                routeToken.runID == runID
                    && routeToken.observerEndpoint == endpoint
                    && tabID == fixture.tabID
            }
            let itemCount = fixture.session.items.count

            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            await authorityGate.waitUntilEntered()
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            let unready = await ServerNetworkManager.shared.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)
            await authorityGate.open()
            try await AsyncTestWait.waitUntil("the auto-wake catalog waiter to register") {
                await ServerNetworkManager.shared.debugHasRunCatalogState(for: runID)
            }
            await ServerNetworkManager.shared.cleanupRunRoutingState(
                for: runID,
                windowID: endpoint.windowID
            )

            try await AsyncTestWait.waitUntil("the superseded auto-wake attempt to settle") {
                await MainActor.run { fixture.session.oversight.pendingAutoWake == nil }
            }
            XCTAssertNotNil(fixture.session.instructionContinuation)
            XCTAssertEqual(fixture.session.items.count, itemCount)
            XCTAssertFalse(
                fixture.session.items.contains { $0.id == attempt.wakeID },
                "no provider-accepted auto-wake row may be written"
            )
            // Tear the wait down the way the production path does. Resuming the continuation without
            // also cancelling the timeout task leaves a 10-second timer armed against a continuation
            // that has already been consumed, and it fires long after this test ends — crashing
            // whichever unrelated test happens to be running with a checked-continuation misuse.
            fixture.session.instructionTimeoutTask?.cancel()
            fixture.session.instructionWait?.timeoutTask = nil
            fixture.session.instructionContinuation?.resume(throwing: CancellationError())
            fixture.session.instructionWait = nil

            fixture.session.waitingPrompt = nil
            _ = try? await waiting.value
            withExtendedLifetime(controller) {}
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    /// Natural delivery that clears the queue cancels the reservation, with no provider call and no
    /// transcript row.
    func testNaturalDeliveryCancelsAPendingWakeWithoutAProvenanceRow() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)

        let itemsBefore = fixture.session.items.count
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, targetIndices: [])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(fixture.session.items.count, itemsBefore, "a cancelled wake writes no row")
    }

    /// Turning the setting off releases an unaccepted reservation but never clears the lane queue:
    /// the content stays owed to a natural future turn.
    func testTurningTheSettingOffReleasesTheReservationAndLeavesTheQueueOwed() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)

        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        XCTAssertTrue(
            fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(false, for: endpoint)
        )
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "turning off scheduling is not discarding the queue"
        )
    }

    /// Off/on is failure recovery: it clears suppression without inventing an admission basis.
    func testExplicitOffOnCycleClearsFailureSuppressionWithoutInventingAdmission() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let fingerprint = Self.laneSnapshot(
            observerEndpoint: endpoint,
            queueRevision: 1
        ).wakeEligibilityFingerprint
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        fixture.session.oversight.suppressWake(fingerprint, producerWakeID: UUID())

        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(false, for: endpoint))

        // Master off with no per-lane selection: nothing is selected, so nothing may admit.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "an unselected lane may not admit a wake"
        )

        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(true, for: endpoint))
        XCTAssertNil(
            fixture.session.oversight.suppressedWakeFingerprint,
            "an explicit off/on cycle clears a failed attempt's suppression"
        )
    }

    /// Accepting a wake's claim settles the attempt, writes exactly one row, and is idempotent.
    ///
    /// Acceptance is keyed on the claim's own dispatch identity, so this is the same path every
    /// provider family reaches through its existing physical-acceptance signal.
    func testAcceptedWakeSettlesTheAttemptAndWritesExactlyOneSystemRowIdempotently() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let wakeID = try XCTUnwrap(fixture.session.oversight.pendingAutoWake).wakeID

        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: wakeID)
        ))
        XCTAssertNotNil(claim.passive, "a wake claim always carries the batch it exists for")

        let itemsBefore = fixture.session.items.count
        let nextSequenceIndex = fixture.session.nextSequenceIndex
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)

        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        let appended = fixture.session.items.suffix(from: itemsBefore)
        XCTAssertEqual(appended.count, 1)
        XCTAssertEqual(appended.first?.id, wakeID)
        XCTAssertEqual(appended.first?.kind, .system)
        XCTAssertEqual(appended.first?.sequenceIndex, nextSequenceIndex)
        XCTAssertFalse(
            fixture.session.items.contains { $0.kind == .user && $0.id == wakeID },
            "a wake never impersonates the user"
        )

        // Duplicate acceptance callbacks are idempotent by wake ID.
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
        XCTAssertEqual(fixture.session.items.count(where: { $0.id == wakeID }), 1)
    }

    /// A late or duplicate acceptance stays truthful without reclaiming anything.
    ///
    /// The user submitted after this wake crossed its physical boundary, so the wake genuinely did
    /// run and its provenance row is recorded — exactly once, keyed by wake ID. There is no origin
    /// state left for a late callback to overwrite, and replaying the same claim adds nothing.
    func testLateAndDuplicateAcceptanceRecordProvenanceExactlyOnce() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        fixture.session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: reserved.wakeID,
            observerEndpoint: reserved.observerEndpoint,
            queueEpoch: reserved.queueEpoch,
            queueRevision: reserved.queueRevision,
            wakeFingerprint: reserved.wakeFingerprint,
            admissionBasis: reserved.admissionBasis,
            attemptedFingerprint: reserved.wakeFingerprint,
            physicalOutcome: .ambiguous,
            phase: .dispatching,
            task: nil
        )
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))

        // The local user wins the submission gate after the wake was already dispatching.
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: reserved.observerEndpoint,
            reason: .localUserWon
        )

        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.id == reserved.wakeID }),
            1,
            "a late acceptance still records the turn that really happened, exactly once"
        )

        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.id == reserved.wakeID }),
            1,
            "replaying the same claim adds nothing"
        )
    }

    func testAmbiguousFailureSuppressesOnlyThePhysicallyAttemptedFingerprint() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var dispatching = reserved
        dispatching.phase = .dispatching
        dispatching.attemptedFingerprint = reserved.wakeFingerprint
        dispatching.physicalOutcome = .ambiguous
        fixture.session.oversight.pendingAutoWake = dispatching

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [1],
            edgeSequenceOffset: 10
        )
        let newerFingerprint = try XCTUnwrap(fixture.session.oversight.pendingAutoWake).wakeFingerprint
        XCTAssertNotEqual(newerFingerprint, reserved.wakeFingerprint)

        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        )
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, reserved.wakeFingerprint)
        XCTAssertNotEqual(fixture.session.oversight.suppressedWakeFingerprint, newerFingerprint)
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "ambiguous delivery must leave the lane receipt unacknowledged"
        )
    }

    func testEmptiedQueueDoesNotClearAStandingTombstoneAndAttentionReplaysOnRelease() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, targetIndices: [])
        let tombstone = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(tombstone.phase, .cancelledBeforeDispatch)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 3, targetIndices: [])
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.wakeID,
            tombstone.wakeID,
            "a second empty publication must not clear the dispatch-ID fence"
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        let replacementEpoch = try XCTUnwrap(UUID(
            uuidString: "0000000F-0000-0000-0000-000000005502"
        ))
        let attention = Self.attentionRequest(0, queueEpoch: replacementEpoch)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            queueEpoch: replacementEpoch,
            attentionRequests: [attention]
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, tombstone.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        let replayed = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "releasing the tombstone must drain attention absorbed while it stood"
        )
        XCTAssertNotEqual(replayed.wakeID, reserved.wakeID)
        XCTAssertEqual(replayed.requiredAttentionOccurrence, attention.occurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
    }
}
