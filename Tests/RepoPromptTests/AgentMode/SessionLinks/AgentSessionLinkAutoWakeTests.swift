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
final class AgentSessionLinkAutoWakeTests: XCTestCase {
    var retained: [AgentModeViewModel] = []

    override func tearDown() {
        for viewModel in retained {
            for session in viewModel.sessions.values {
                session.oversight.retireSnoozeState()
                session.oversight.retirePeriodicScheduling()
                session.oversight.pendingAutoWake?.task?.cancel()
            }
        }
        retained.removeAll()
        super.tearDown()
    }

    func installVerifiedParkedNote(_ fixture: Fixture) throws -> AgentSelfCompactionDispatchID {
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let owner = try AgentSelfCompactOwner(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID,
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            runID: XCTUnwrap(fixture.session.runID), runAttemptID: UUID()
        )
        var state = AgentSelfCompactState()
        _ = state.reserve(note: "continue safely", idempotencyKey: "parked-wake", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner)
        state.active?.compactTurnSucceeded = true
        state.active?.phase = .parked
        fixture.session.selfCompactState = state
        fixture.session.selfCompactVerifiedWakeRequestID = state.active?.id
        return try AgentSelfCompactionDispatchID(requestID: XCTUnwrap(state.active?.id), stage: .note)
    }

    typealias AttentionReason = AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest.Reason

    func assertFailedAttentionRemainsOwed(_ reason: AttentionReason) throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let attention = Self.attentionRequest(0, reason: reason)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [attention]
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: claim.dispatchID
        )

        XCTAssertEqual(
            fixture.session.oversight.suppressedWakeFingerprint?.attentionOccurrences,
            [attention.occurrence]
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [attention]
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "the same failed attention occurrence must not loop automatically"
        )
        let naturalClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .claudeNativeSend(UUID())
        ))
        XCTAssertEqual(
            try XCTUnwrap(naturalClaim.passive).receipt.deliveredAttentionOccurrences,
            [attention.occurrence],
            "failure suppression never discards natural-turn delivery"
        )
    }

    func assertAttentionBypassesOnlyExactSnooze(_ reason: AttentionReason) throws {
        let bypass = try makeFixture()
        installSnoozeClock(bypass)
        try publishInventory(bypass, revision: 1)
        bypass.session.oversight.autoWakeOnUpdates = true
        bypass.session.runState = .running
        let bypassEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            bypass.viewModel,
            tabID: bypass.tabID
        )
        try publishLane(
            bypass,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        for laneIndex in [0, 1] {
            _ = try requireSnoozeSuccess(mutateSnooze(
                bypass,
                endpoint: bypassEndpoint,
                laneIndex: laneIndex,
                command: .set(durationSeconds: 600)
            ))
        }

        let attention = Self.attentionRequest(0, reason: reason)
        try publishLane(
            bypass,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [1],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1],
            attentionRequests: [attention]
        )
        let attentionDriven = try XCTUnwrap(
            bypass.session.oversight.pendingAutoWake,
            "purposeful attention may bypass its exact lane's snooze"
        )
        attentionDriven.task?.cancel()
        XCTAssertEqual(attentionDriven.requiredAttentionOccurrence, attention.occurrence)
        XCTAssertEqual(bypass.session.oversight.autoWakeSnoozes.count, 2)

        bypass.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: bypassEndpoint,
            reason: .settingDisabled
        )
        try publishLane(
            bypass,
            linkSetRevision: 1,
            queueRevision: 3,
            targetIndices: [1],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        XCTAssertNil(
            bypass.session.oversight.pendingAutoWake,
            "attention for lane zero must not broadly unsnooze routine status on lane one"
        )
    }

    func publishWakeWithStatusAndMessage(_ fixture: Fixture) throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let runtime = fixture.viewModel.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let peer = Self.attentionRequest(0)
        let message = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: peer.reference, messageSequence: 1),
            sourceEndpoint: peer.targetEndpoint, observerEndpoint: endpoint,
            queuedAt: Date(timeIntervalSince1970: 0), body: "Still owed"
        )
        let snapshot = Self.laneSnapshot(observerEndpoint: endpoint, overseerMessages: [message])
        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        return snapshot
    }

    func assertAttentionSelectionBypassThroughAcquisition(_ reason: AttentionReason) throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let attention = Self.attentionRequest(0, reason: reason)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [attention]
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredAttentionOccurrence, attention.occurrence)

        // Master and per-lane routine selection are now both off, with no republication. The real
        // master mutator must route through the shared live fence, retain the exact attention attempt,
        // and let physical acquisition apply the same exception rather than trusting the stale
        // routine-selection projection.
        XCTAssertTrue(fixture.session.oversight.autoWakeTargetSessionIDs.isEmpty)
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(
            false,
            for: endpoint
        ))
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)
        XCTAssertTrue(fixture.session.oversight.autoWakeTargetSessionIDs.isEmpty)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)

        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        var preparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: claim.dispatchID
        )
    }

    func assertAttentionRequiresExactGeneration(_ reason: AttentionReason) throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.runState = .running
        let staleAttention = Self.attentionRequest(0, reason: reason)

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            selectedTargetIndices: [],
            referenceGeneration: 2,
            attentionRequests: [staleAttention]
        )

        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "ignoring routine selection must not ignore the generation-qualified lane authority"
        )
    }

    func assertRequiredAttentionBudgetOmission(_ reason: AttentionReason) throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0]
        )
        _ = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 600)
        ))
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(
            false,
            for: endpoint
        ))
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)
        XCTAssertTrue(fixture.session.oversight.autoWakeTargetSessionIDs.isEmpty)

        let attention = Self.attentionRequest(0, reason: reason)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [0],
            laneIndices: [0],
            attentionRequests: [attention]
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredAttentionOccurrence, attention.occurrence)
        let context = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptContext(
            for: fixture.session
        ))
        let claim = try XCTUnwrap(fixture.viewModel.agentSessionLinkPromptClaimStore.claim(
            dispatchID: .autoWake(wakeID: reserved.wakeID),
            epoch: context.epoch,
            inventory: context.inventory,
            passiveNotices: context.passiveNotices,
            render: { request in
                let renderedStatuses = request.passiveNotices?.entries ?? []
                return AgentSessionLinkPromptRenderResult(
                    fragment: "[lane-update omitted by budget]",
                    passiveBatch: .init(
                        entries: renderedStatuses,
                        attentionRequests: [],
                        overflowProducedThrough: request.passiveNotices?.overflowProduced ?? 0,
                        includesUnattributedOverflow: false
                    )
                )
            }
        ))
        XCTAssertTrue(try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences.isEmpty)
        XCTAssertEqual(try XCTUnwrap(claim.passive).receipt.deliveredStatuses.count, 1)

        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
    }

    /// Accepts one wake through the real claim path, exactly as a provider's acceptance signal does.
    func acceptWake(_ fixture: Fixture, wakeID: UUID) throws {
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: wakeID)
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "an accepted wake settles")
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.id == wakeID }),
            1,
            "each accepted wake leaves exactly one visible provenance row"
        )
    }

    func assertAttentionBypassesRoutineInterval(_ reason: AttentionReason) throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)
        let attention = Self.attentionRequest(0, reason: reason)

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            attentionRequests: [attention]
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(reserved.admissionBasis, .purposefulAttention(attention.occurrence))
        XCTAssertTrue(
            fixture.session.oversight.routineWakeIntervalEnabled,
            "the bypass changes no preference"
        )
        XCTAssertEqual(fixture.session.oversight.routineWakeIntervalSeconds, 300)

        clock.advanceWithoutFiring(seconds: 120)
        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: reserved.wakeID))
        XCTAssertEqual(
            fixture.session.oversight.lastOversightWakeDispatch?.instant,
            clock.instant,
            "an attention wake restarts the routine interval from its own dispatch"
        )
    }

    // MARK: - Routine wake interval helpers

    /// Turns the limit on with a stamp that makes it currently deferring.
    func enableRoutineInterval(
        _ fixture: Fixture,
        clock: AgentSessionLinkAutoWakeSnoozeTestClock,
        seconds: Int
    ) throws {
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        fixture.session.oversight.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: endpoint,
            instant: clock.instant
        )
        fixture.session.oversight.routineWakeIntervalEnabled = true
        fixture.session.oversight.routineWakeIntervalSeconds = seconds
    }

    /// Drives a reserved attempt through the real claim and physical-acquisition seam.
    @discardableResult
    func driveToPhysicalDispatch(_ fixture: Fixture, wakeID: UUID) throws -> Bool {
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: wakeID)
        ))
        var preparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        preparing.task?.cancel()
        preparing.task = nil
        preparing.phase = .preparingDispatch
        fixture.session.oversight.pendingAutoWake = preparing
        return fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        )
    }

    // MARK: - Snooze helpers

    @discardableResult
    func installSnoozeClock(_ fixture: Fixture) -> AgentSessionLinkAutoWakeSnoozeTestClock {
        let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
        fixture.session.oversight.snoozeClock = clock.clock
        return clock
    }

    func mutateSnooze(
        _ fixture: Fixture,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        laneIndex: Int = 0,
        referenceGeneration: UInt64 = 1,
        command: AgentSessionLinkAutoWakeSnoozeCommand,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin = .user
    ) -> Result<AgentSessionLinkAutoWakeSnoozeMutationOutcome, AgentSessionLinkAutoWakeSnoozeFailure> {
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkMutateAutoWakeSnooze(
            endpoint: endpoint,
            targetSessionID: Self.targetID(laneIndex),
            expectedReference: Self.laneReference(laneIndex, generation: referenceGeneration),
            command: command,
            origin: origin
        )
    }

    func requireSnoozeSuccess<Value>(
        _ result: Result<Value, AgentSessionLinkAutoWakeSnoozeFailure>
    ) throws -> Value {
        switch result {
        case let .success(value):
            return value
        case let .failure(failure):
            XCTFail("unexpected snooze failure: \(failure.rawValue)")
            throw failure
        }
    }

    func snoozeFailure(
        _ result: Result<some Any, AgentSessionLinkAutoWakeSnoozeFailure>
    ) -> AgentSessionLinkAutoWakeSnoozeFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    /// Lets cancelled deadline tasks finish unwinding before their bookkeeping is asserted.
    func settleSnoozeTasks() async {
        for _ in 0 ..< 20 {
            await Task.yield()
        }
    }

    func runUnlinkedKeepAlive(afterStoppedReply: Bool) async throws {
        // Startup can reload connection flags. Use the test runner's isolated defaults, never
        // a real CLI connection or the user's defaults, and restore the fixture flag on exit.
        let defaults = UserDefaults.standard
        let previousConnection = defaults.object(forKey: "ClaudeCodeConnected")
        defaults.set(true, forKey: "ClaudeCodeConnected")
        defer { defaults.set(previousConnection, forKey: "ClaudeCodeConnected") }
        let tabID = UUID()
        let controller = MonitorFakeNativeController()
        await controller.setImmediateReplyDuringSend(!afterStoppedReply)
        addTeardownBlock { await controller.shutdown() }
        let manager = AgentSessionLinkEndpointTestSupport.makeWorkspace(tabID: tabID, name: "Unlinked Keep-alive")
        let viewModel = AgentModeViewModel(
            testWindowID: 41,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Unexpected Codex startup") },
            claudeControllerFactory: { _, _, _, _ in controller },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: manager.promptViewModel,
            testWorkspaceManager: manager
        )
        viewModel.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        retained.append(viewModel)
        defer { withExtendedLifetime(manager) {} }
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: true))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        if afterStoppedReply {
            session.selfCompactState = .init(latest: .malformedRecovery(at: Date(timeIntervalSince1970: 1)))
            session.appendItem(.user("Carry on", sequenceIndex: session.nextSequenceIndex))
            session.appendItem(.assistant("Stopped here", sequenceIndex: session.nextSequenceIndex))
            session.runState = .cancelled
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
            XCTAssertEqual(session.transcript.turns.last?.terminalState, .cancelled)
        }
        let runtime = viewModel.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        viewModel.agentSessionLinkPeriodicObserverIsLive = { $0 == endpoint }
        XCTAssertNotNil(runtime.admit(endpoint: endpoint))
        XCTAssertTrue(AgentModelCatalog.isAgentAvailable(.claudeCode, availability: viewModel.agentAvailabilityContext))
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.agentSessionLinkPeriodicWakeSessionIsIdle(session))
        let clock = installSnoozeClock(.init(viewModel: viewModel, session: session, sessionID: sessionID, tabID: tabID, workspaceManager: manager, nativeController: controller))
        XCTAssertTrue(viewModel.agentSessionLinkSetPeriodicIdleWake(.intervalSeconds(600), for: endpoint))
        XCTAssertTrue(viewModel.agentSessionLinkSetPeriodicIdleWake(.enabled(true), for: endpoint))
        let deadline = try XCTUnwrap(session.oversight.periodicDeadline, "A restored chat does not need outbound links or a catalog to arm Keep-alive")
        let token = try XCTUnwrap(session.oversight.periodicDeadlineToken)
        clock.advanceWithoutFiring(seconds: 600)
        runtime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: deadline)
        let reservation = try XCTUnwrap(session.oversight.pendingAutoWake)
        XCTAssertTrue(reservation.isPeriodic)
        let task = try XCTUnwrap(reservation.task)
        await task.value
        let sends = await controller.sentMessages
        XCTAssertEqual(sends, [AgentSessionLinkExecutionRuntime.periodicWakeMessage])
        XCTAssertNil(session.oversight.lastOversightWakeDispatch)
        if afterStoppedReply {
            await controller.completeLastTurn(text: "Periodic reply")
            try await AsyncTestWait.waitUntil("The periodic turn settled through the native runner", timeout: 25) {
                !session.runState.isActive && !session.terminalCommitInProgress && session.agentTask == nil
            }
            XCTAssertEqual(session.runState, .completed)
            XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text.contains("Periodic reply") })
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
            XCTAssertEqual(session.transcript.turns.count, 1)
            XCTAssertTrue(session.selfCompactState.hasUnresolvedSettlement(in: session.transcript))
        }
    }

    func periodicFixture() throws -> (Fixture, AgentSessionLinkAutoWakeSnoozeTestClock, DomainAgentSessionLinkEndpointIdentity) {
        let fixture = try makeFixture()
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in true }
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        fixture.session.oversight.periodicIdleWakeEnabled = true
        fixture.session.oversight.periodicIdleWakeAllowsStandalone = true
        fixture.session.oversight.periodicIdleWakeIntervalSeconds = 600
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        return (fixture, clock, endpoint)
    }

    @discardableResult
    func reservePeriodic(
        _ fixture: Fixture,
        clock: AgentSessionLinkAutoWakeSnoozeTestClock,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) throws -> UUID {
        let token = try XCTUnwrap(fixture.session.oversight.periodicDeadlineToken)
        let deadline = try XCTUnwrap(fixture.session.oversight.periodicDeadline)
        clock.advanceWithoutFiring(seconds: 600)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: deadline)
        let attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        attempt.task?.cancel() // This suite drives the real physical seam without launching a provider.
        fixture.session.oversight.pendingAutoWake?.task = nil
        return attempt.wakeID
    }

    func makePeriodicACPHarness(
        _ fixture: Fixture, holdMethod: String, factoryGate: AutoWakeCatalogAuthorityGate? = nil, failLoad: Bool = false
    ) throws -> (AgentSessionLinkRunnerHarness, AgentSessionLinkCapturingACPProvider, AgentSessionLinkACPResponseGate, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PeriodicACP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let gate = try AgentSessionLinkACPResponseGate(directory: directory)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .openCode, commandPath: script.path, environment: [
            "ACP_HOLD_METHOD": holdMethod, "ACP_RESPONSE_GATE": gate.path, "ACP_FAIL_LOAD": failLoad ? "1" : ""
        ])
        let harness = AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            acpProviderFactory: { _, _ in
                _ = await factoryGate?.requirement()
                return provider
            },
            workspacePath: directory.path, sessionLinkHost: fixture.viewModel
        )
        harness.onHeadlessMessageBuilt = { [weak self] in
            // Fresh ACP startup owns a new process run; publish its exact ready catalog as the host would.
            _ = try? self?.publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true)
        }
        return (harness, provider, gate, directory)
    }

    /// Hold the real composer claim across real run-service/ACP startup, then use the production
    /// periodic finalizer. Only the app-host preparation is bypassed; no producer handle is injected.
    func startPeriodicACP(
        _ fixture: Fixture, harness: AgentSessionLinkRunnerHarness, wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) throws -> Task<Void, Never> {
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session))
        let submission = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        guard case let .claimed(claim) = fixture.viewModel.claimComposerSubmitAttempt(submission, requireActiveTabOwnership: false) else {
            throw NSError(domain: "PeriodicACP", code: 1)
        }
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        fixture.session.oversight.pendingAutoWake?.periodicComposerAttemptID = submission.id
        let origin = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: XCTUnwrap(fixture.session.activeAgentSessionID)))
        return Task { @MainActor in
            _ = await harness.composition.startRun(
                tabID: fixture.tabID, session: fixture.session, origin: origin,
                initialUserMessage: AgentSessionLinkExecutionRuntime.periodicWakeMessage,
                initialMessageForRun: AgentSessionLinkExecutionRuntime.periodicWakeMessage, attachments: []
            )
            if fixture.session.oversight.pendingAutoWake?.wakeID == wakeID {
                fixture.session.oversight.pendingAutoWake?.periodicStartReturned = true
            }
            fixture.viewModel.releaseComposerSubmitClaim(claim)
            await fixture.viewModel.linkExecutionRuntime.agentSessionLinkAwaitPhysicalDispatchSettlement(wakeID: wakeID, endpoint: endpoint)
        }
    }

    // MARK: - Fixture

    struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let sessionID: UUID
        let tabID: UUID
        /// Retained: the view model holds its workspace manager weakly.
        let workspaceManager: WorkspaceManagerViewModel
        let nativeController: MonitorFakeNativeController
    }

    func makeFixture(catalogReady: Bool = true, fenceProviderLaunch: Bool = false, windowID: Int = 1, codexController: MonitorFakeCodexController? = nil) throws -> Fixture {
        let tabID = UUID()
        let nativeController = MonitorFakeNativeController()
        let viewModel = AgentModeViewModel(
            testWindowID: windowID,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                if let codexController { return codexController }
                return LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            claudeControllerFactory: { _, _, _, _ in
                if fenceProviderLaunch { XCTFail("This fixture must not initialize a Claude provider") }
                return nativeController
            },
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            acpProviderFactory: { _, _ in
                AgentSessionLinkCapturingACPProvider(providerID: .openCode, commandPath: "/usr/bin/false")
            },
            acpControllerFactory: { provider, request in
                if fenceProviderLaunch {
                    XCTFail("Parked-note wake fixtures must not launch even a fake ACP process")
                    throw CancellationError()
                }
                return try ACPAgentSessionController(provider: provider, runRequest: request)
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retained.append(viewModel)
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Oversee auto-wake seam"
        )
        let session = viewModel.session(for: tabID)
        // This suite owns provider-neutral admission and settlement. Exact Claude/Codex catalog
        // readiness has dedicated adapter coverage and would add an unrelated async gate here.
        session.selectedAgent = .openCode
        // Most tests establish their own explicit policy. Keep the shared fixture off so changing
        // the product's fresh-session default cannot silently change their preconditions.
        session.oversight.autoWakeOnUpdates = false
        session.oversight.routineWakeIntervalEnabled = false
        session.hasLoadedPersistedState = true
        session.installRunID(UUID())
        // Wake admission begins with a restored session, not an unfinished fresh creation.
        // Keep the proof attached to this binding; competing-writer fixtures remain unready.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertNil(session.operationAdmissionFailureMessage)
        let fixture = Fixture(
            viewModel: viewModel,
            session: session,
            sessionID: sessionID,
            tabID: tabID,
            workspaceManager: workspaceManager,
            nativeController: nativeController
        )
        if catalogReady {
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
            let runID = try XCTUnwrap(session.runID)
            viewModel.linkExecutionRuntime.agentSessionLinkPublishRunCatalogProjection(
                AgentSessionLinkRunCatalogProjection(
                    runID: runID,
                    routeToken: AgentSessionLinkRunCatalogRouteToken(
                        runID: runID,
                        observerEndpoint: endpoint,
                        connectionID: UUID(),
                        routingAuthorityGeneration: 1,
                        connectionLifecycleGeneration: 1
                    ),
                    projectionRevision: 1,
                    hasAgentSessionLink: true,
                    hasAnyActiveLink: true
                ),
                to: endpoint
            )
        }
        return fixture
    }

    func publishInventory(
        _ fixture: Fixture,
        revision: UInt64,
        targetCount: Int = 2
    ) throws {
        try fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(
            Self.inventory(
                observerSessionID: fixture.sessionID,
                revision: revision,
                targetCount: targetCount
            ),
            to: AgentSessionLinkEndpointTestSupport.endpoint(
                fixture.viewModel,
                tabID: fixture.tabID
            )
        )
    }

    @discardableResult
    func publishCatalogProjection(
        _ fixture: Fixture,
        revision: UInt64,
        hasAgentSessionLink: Bool
    ) throws -> AgentSessionLinkRunCatalogProjection {
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let runID = try XCTUnwrap(fixture.session.runID)
        let projection = AgentSessionLinkRunCatalogProjection(
            runID: runID,
            routeToken: AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            ),
            projectionRevision: revision,
            hasAgentSessionLink: hasAgentSessionLink,
            hasAnyActiveLink: true
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishRunCatalogProjection(projection, to: endpoint)
        return projection
    }

    func publishLane(
        _ fixture: Fixture,
        linkSetRevision: UInt64,
        queueRevision: UInt64,
        targetIndices: [Int] = [0],
        laneIndices: [Int]? = nil,
        edgeSequenceOffset: UInt64 = 0,
        metadataSequenceOffset: UInt64 = 0,
        overflow: UInt64 = 0,
        selectedTargetIndices: Set<Int>? = nil,
        referenceGeneration: UInt64 = 1,
        queueEpoch: UUID = laneQueueEpoch,
        latestVisibleAssistantPreview: String = "Done.",
        attentionRequests: [AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest] = []
    ) throws {
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        if let selectedTargetIndices {
            // Routine selection is live session state; the lane flag is only the projection of it
            // that this publication froze. Writing both keeps status/overflow fixtures from
            // advertising a selection the coordinator's live fence would (correctly) refuse.
            fixture.session.oversight.autoWakeTargetSessionIDs = Set(
                selectedTargetIndices.map(Self.targetID)
            )
        }
        let effectiveSelectedIndices = Set((laneIndices ?? targetIndices).filter {
            fixture.session.oversight.autoWakeOnUpdates
                || fixture.session.oversight.autoWakeTargetSessionIDs.contains(Self.targetID($0))
        })
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(
            Self.laneSnapshot(
                observerEndpoint: endpoint,
                linkSetRevision: linkSetRevision,
                queueRevision: queueRevision,
                targetIndices: targetIndices,
                laneIndices: laneIndices,
                edgeSequenceOffset: edgeSequenceOffset,
                metadataSequenceOffset: metadataSequenceOffset,
                overflow: overflow,
                selectedTargetIndices: effectiveSelectedIndices,
                referenceGeneration: referenceGeneration,
                queueEpoch: queueEpoch,
                latestVisibleAssistantPreview: latestVisibleAssistantPreview,
                attentionRequests: attentionRequests
            ),
            to: endpoint
        )
    }

    // MARK: - Values

    static func targetID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "0000000%d-0000-0000-0000-000000005501", index))!
    }

    static func inventory(
        observerSessionID: UUID,
        revision: UInt64,
        targetCount: Int = 2
    ) -> AgentSessionLinkPromptInventory {
        AgentSessionLinkPromptInventory(
            observerSessionID: observerSessionID,
            linkSetRevision: revision,
            items: (0 ..< targetCount).map { index in
                AgentSessionLinkPromptInventoryItem(
                    targetSessionID: targetID(index),
                    displayName: index == 0 ? "Build API" : "Review API",
                    capabilityNames: ["poll", "read", "send_when_idle", "wait"],
                    reference: laneReference(index)
                )
            }
        )
    }

    static func epoch(observerSessionID: UUID) -> AgentSessionLinkPromptEpoch {
        AgentSessionLinkPromptEpoch(
            endpoint: DomainAgentSessionLinkEndpointIdentity(
                windowID: 1,
                workspaceID: UUID(),
                tabID: UUID(),
                sessionID: observerSessionID,
                persistentBindingGeneration: UUID(),
                bindingTransitionGeneration: 1
            ),
            allowsSupplement: true
        )
    }

    static func laneReference(
        _ index: Int,
        generation: UInt64 = 1
    ) -> DomainAgentSessionLinkReference {
        DomainAgentSessionLinkReference(
            linkID: UUID(uuidString: String(format: "0000000F-0000-0000-0000-%012d", index + 1))!,
            generation: generation
        )
    }

    static func laneTargetEndpoint(_ index: Int) -> DomainAgentSessionLinkEndpointIdentity {
        DomainAgentSessionLinkEndpointIdentity(
            windowID: 2,
            workspaceID: UUID(
                uuidString: String(format: "1000000%d-0000-0000-0000-000000005501", index)
            )!,
            tabID: UUID(
                uuidString: String(format: "2000000%d-0000-0000-0000-000000005501", index)
            )!,
            sessionID: targetID(index),
            persistentBindingGeneration: UUID(
                uuidString: String(format: "3000000%d-0000-0000-0000-000000005501", index)
            )!,
            bindingTransitionGeneration: 1
        )
    }

    static let laneQueueEpoch = UUID(
        uuidString: "0000000F-0000-0000-0000-000000005501"
    )!

    static func attentionRequest(
        _ index: Int,
        sequence: UInt64 = 1,
        queueEpoch: UUID = laneQueueEpoch,
        reason: AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest.Reason = .requestedAttention
    ) -> AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest {
        AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest(
            occurrence: .init(
                queueEpoch: queueEpoch,
                reference: laneReference(index),
                attentionSequence: sequence
            ),
            targetEndpoint: laneTargetEndpoint(index),
            targetSessionID: targetID(index),
            requestedAt: Date(timeIntervalSince1970: TimeInterval(sequence)),
            status: .idle,
            reason: reason
        )
    }

    /// `laneIndices` defaults to the entry set, but is separable so a test can reproduce the
    /// activation publication: lanes exist and carry a target epoch while no status edge has been
    /// queued for them yet.
    static func laneSnapshot(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        linkSetRevision: UInt64 = 1,
        queueRevision: UInt64 = 1,
        targetIndices: [Int] = [0],
        laneIndices: [Int]? = nil,
        edgeSequenceOffset: UInt64 = 0,
        metadataSequenceOffset: UInt64 = 0,
        overflow: UInt64 = 0,
        selectedTargetIndices: Set<Int>? = nil,
        referenceGeneration: UInt64 = 1,
        queueEpoch: UUID = laneQueueEpoch,
        latestVisibleAssistantPreview: String = "Done.",
        attentionRequests: [AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest] = [],
        overseerMessages: [AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage] = []
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot {
        let entries = targetIndices.map { index in
            AgentSessionLinkPassiveStatusNotices.PendingEntry(
                reference: laneReference(index, generation: referenceGeneration),
                targetEndpoint: laneTargetEndpoint(index),
                targetSessionID: targetID(index),
                displayName: "Build API",
                fromStatus: .running,
                toStatus: .idle,
                observedAt: Date(timeIntervalSince1970: 0),
                idleForSend: true,
                latestVisibleAssistantPreview: latestVisibleAssistantPreview,
                changeSequence: UInt64(index + 1) + edgeSequenceOffset + metadataSequenceOffset,
                edgeSequence: UInt64(index + 1) + edgeSequenceOffset
            )
        }
        return AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: observerEndpoint,
            queueEpoch: queueEpoch,
            queueRevision: queueRevision,
            linkSetRevision: linkSetRevision,
            isEnabled: true,
            isDeliverable: true,
            entries: entries,
            attentionRequests: attentionRequests,
            overseerMessages: overseerMessages,
            unacknowledgedOverflowCount: overflow,
            overflowProduced: overflow,
            autoWakeLanes: (laneIndices ?? targetIndices).map { index in
                AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                    reference: laneReference(index, generation: referenceGeneration),
                    targetEndpoint: laneTargetEndpoint(index),
                    targetSessionID: targetID(index),
                    isEffectivelySelected: selectedTargetIndices?.contains(index) ?? true
                )
            }
        )
    }

    func testClaudeSizeHoldBlocksChangedStatusAttentionAndWakeNowUntilConversationChanges() throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .claudeCode
        fixture.session.providerSessionID = "overfull"
        let failure = ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .localCLIRejection, conversationID: "overfull")
        fixture.session.oversight.claudeContextAutoWakeHold = .init(provider: .claudeCode, failure: failure, conversationID: "overfull")
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, laneIndices: [0], attentionRequests: [Self.attentionRequest(0)])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        let runtime = fixture.viewModel.linkExecutionRuntime
        XCTAssertEqual(runtime.agentSessionLinkRequestManualWakeNow(for: endpoint), .refused(.claudeSizeFailure))
        fixture.session.providerSessionID = nil // Controller retirement is not proof of recovery.
        XCTAssertEqual(runtime.agentSessionLinkRequestManualWakeNow(for: endpoint), .refused(.claudeSizeFailure))
        fixture.session.providerSessionID = "fresh"
        XCTAssertEqual(runtime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled, "The held conversation did not consume pending updates")
    }

    func testClearingChatReleasesTheClaudeSizeHold() throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .claudeCode
        fixture.session.providerSessionID = "overfull"
        let failure = ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .localCLIRejection, conversationID: "overfull")
        fixture.session.oversight.claudeContextAutoWakeHold = .init(provider: .claudeCode, failure: failure, conversationID: "overfull")

        fixture.viewModel.clearChat(tabID: fixture.tabID)

        XCTAssertNil(fixture.session.providerSessionID)
        XCTAssertNil(fixture.session.oversight.claudeContextAutoWakeHold)
        XCTAssertFalse(fixture.session.claudeContextBlocksAutoWake)
    }

    func testClaudeSizeHoldFencesPreparedPeriodicWakeAtPhysicalAcquisition() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let dispatchID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        attempt.periodicProducerDispatchID = dispatchID
        attempt.phase = .preparingDispatch
        fixture.session.oversight.pendingAutoWake = attempt
        fixture.session.selectedAgent = .claudeCode
        fixture.session.providerSessionID = "overfull"
        fixture.session.oversight.claudeContextAutoWakeHold = .init(
            provider: .claudeCode,
            failure: .init(kind: .generationContextLimit, source: .resultStopReason, conversationID: "overfull"),
            conversationID: "overfull"
        )
        let runtime = fixture.viewModel.linkExecutionRuntime
        XCTAssertFalse(runtime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
        XCTAssertFalse(runtime.agentSessionLinkAcquireAutoWakePhysicalDispatch(for: fixture.session, dispatchID: dispatchID))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
    }

    func testScheduledWakeDuringWorktreeCommitAdmissionCannotDispatchOrChangeBinding() async throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        try publishInventory(fixture, revision: 1)
        fixture.session.runState = .idle
        fixture.session.oversight.autoWakeOnUpdates = true
        let original = AgentSessionWorktreeBinding(
            id: "primary", repositoryID: "repo", repoKey: "repo", logicalRootPath: "/tmp/wake-logical",
            logicalRootName: "Project", worktreeID: "wt", worktreeRootPath: "/tmp/wake-physical", source: "test"
        )
        fixture.session.worktreeBindings = [original]
        var wake: AgentSessionLinkAutoWakeAttempt?
        do {
            _ = try await fixture.viewModel.transitionWorktreeBindings(
                [], forSessionID: fixture.sessionID, intent: .externalManagement,
                beforeCommit: {
                    XCTAssertTrue(fixture.session.isChangingExecutionLocation)
                    try self.publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
                    wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                    XCTAssertEqual(wake?.phase, .scheduled)
                    XCTAssertEqual(wake?.physicalOutcome, .notAttempted)
                    wake?.task?.cancel()
                }
            )
            XCTFail("A competing wake reservation must fail closed, not migrate its provider turn")
        } catch {
            XCTAssertNotNil(wake, "The test must reach the deterministic reservation boundary")
            XCTAssertTrue(error.localizedDescription.contains("queued work"))
            XCTAssertEqual(fixture.session.worktreeBindings, [original])
            XCTAssertFalse(fixture.session.isChangingExecutionLocation)
            XCTAssertEqual(wake?.physicalOutcome, .notAttempted)
        }
    }

    func testRepeatedCancellationKeepsRawProviderDispatchFenced() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        attempt.phase = .preparingDispatch
        fixture.session.oversight.pendingAutoWake = attempt
        let dispatchID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let gate = AutoWakeCatalogAuthorityGate()
        let itemCount = fixture.session.items.count
        let producer = Task { @MainActor in
            _ = await gate.requirement()
            let decorated = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText(
                "", session: fixture.session, dispatchID: dispatchID
            )
            let acquired = fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
                for: fixture.session, dispatchID: dispatchID
            )
            return !decorated.mustAbortDispatch && acquired
        }
        await gate.waitUntilEntered()
        for reason: AgentSessionLinkAutoWakeCancellationReason in [.localUserWon, .localUserWon, .endpointInvalidated] {
            fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: attempt.observerEndpoint, reason: reason)
        }
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkEffectiveDispatchID(
            for: fixture.session, dispatchID: dispatchID
        ).autoWakeID, attempt.wakeID)
        await gate.open()
        let wouldCallTransport = await producer.value
        XCTAssertFalse(wouldCallTransport)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(fixture.session.items.count, itemCount)
        XCTAssertNotNil(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID])
    }

    func testSelfCompactFencesFirstAcquisitionButNotAnAcquiredWake() throws {
        for basis in ["routine", "attention", "manual"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            fixture.session.runState = .running
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            var wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            wake.task?.cancel()
            if basis == "attention" {
                wake.admissionBasis = .purposefulAttention(Self.attentionRequest(0).occurrence)
            } else if basis == "manual" {
                wake.admissionBasis = .manual
            }
            wake.phase = .preparingDispatch
            fixture.session.oversight.pendingAutoWake = wake
            _ = try installVerifiedParkedNote(fixture)
            fixture.session.selfCompactState.active?.phase = .awaitingCompactTurn
            fixture.session.selfCompactVerifiedWakeRequestID = nil
            // Codex success can arrive before the terminal: it must not open the gate.
            fixture.session.selfCompactState.active?.compactTurnSucceeded = true
            let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wake.wakeID)
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquireAutoWakePhysicalDispatch(
                for: fixture.session, dispatchID: dispatchID
            ), basis)
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
            XCTAssertEqual(fixture.session.oversight.autoWakeReevaluationOwed, basis != "manual")
            wake.phase = .dispatching
            wake.physicalOutcome = .ambiguous
            fixture.session.oversight.pendingAutoWake = wake
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquireAutoWakePhysicalDispatch(
                for: fixture.session, dispatchID: dispatchID
            ), "already acquired: \(basis)")
        }
    }

    func testHeldWakeAbandonsRealClaimAndReevaluatesAfterNoCall() throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        wake.task?.cancel()
        fixture.session.runState = .idle
        let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wake.wakeID)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: dispatchID))
        XCTAssertNotNil(claim.passive)
        XCTAssertNotNil(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: wake.wakeID, endpoint: wake.observerEndpoint))
        _ = try installVerifiedParkedNote(fixture)
        fixture.session.selfCompactVerifiedWakeRequestID = nil
        fixture.session.selfCompactState.active?.phase = .compactDispatchPending
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquireAutoWakePhysicalDispatch(for: fixture.session, dispatchID: dispatchID))
        XCTAssertNil(fixture.viewModel.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: dispatchID, observerSessionID: fixture.sessionID))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: dispatchID)
        let replacement = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotEqual(replacement.wakeID, wake.wakeID)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNotNil(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID])
    }

    func testOnlyNonTransportOwningWakeCanYieldToAcceptedSelfCompact() throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        var wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        wake.task?.cancel()
        for phase: AgentSessionLinkAutoWakeAttempt.Phase in [.scheduled, .awaitingSettlement] {
            wake.phase = phase
            fixture.session.oversight.pendingAutoWake = wake
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSelfCompactCanIgnoreParkedWake(fixture.session))
        }
        for phase: AgentSessionLinkAutoWakeAttempt.Phase in [.preparingDispatch, .cancelledBeforeDispatch, .dispatching] {
            wake.phase = phase
            fixture.session.oversight.pendingAutoWake = wake
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSelfCompactCanIgnoreParkedWake(fixture.session))
        }
    }

    func testOnlyCorrelatedTerminalVerifiesWakeAfterEarlyCodexSuccess() throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        let noteID = try installVerifiedParkedNote(fixture)
        let session = fixture.session
        session.selfCompactVerifiedWakeRequestID = nil
        session.selfCompactState.active?.phase = .awaitingCompactTurn
        session.selfCompactState.active?.admittedSupport = .codex
        session.selfCompactState.active?.compactTurnSucceeded = true
        let runID = try XCTUnwrap(session.runID)
        let attemptID = UUID()
        let completion = AgentSelfCompactNativeCompletionCoordinator(
            host: SessionSelfCompactNativeCompletionTestHost(session: session)
        )
        defer { completion.cancelRuntimeWork() }
        XCTAssertTrue(completion.bindCompact(.init(requestID: noteID.requestID, stage: .compact), runID: runID, runAttemptID: attemptID))
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSelfCompactHoldsWakeAcquisition(session))
        // Check the pre-terminal park, then exercise the alternate terminal-first path from
        // the same bound state. A teardown-park without an unverified flag cannot confirm late.
        let bound = session.selfCompactState
        var parked = bound
        XCTAssertTrue(parked.releaseForRuntimeTeardown())
        session.selfCompactState = parked
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSelfCompactHoldsWakeAcquisition(session))
        session.selfCompactState = bound
        let revision = AgentRunTerminalCommitRevision(
            commitID: UUID(), ownership: .init(attemptID: attemptID, binding: .init(tabID: fixture.tabID, persistentSessionID: fixture.sessionID)),
            terminalState: .completed, failureReason: nil, expectedRunID: runID,
            sourceItemsRevision: 0, assistantDeltaFlushGeneration: 0, providerDrainGeneration: 0,
            mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
        )
        completion.compactTurnSettled(revision: revision, publication: .accepted(successorEpoch: nil), teardownSettled: { true })
        XCTAssertEqual(session.selfCompactVerifiedWakeRequestID, noteID.requestID)
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSelfCompactHoldsWakeAcquisition(session))
    }

    func testUnverifiedParkedSuccessDoesNotSpinWakeReplay() async throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        _ = try installVerifiedParkedNote(fixture)
        fixture.session.selfCompactVerifiedWakeRequestID = nil
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSelfCompactBlocksNotificationWake(fixture.session))
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        try await AsyncTestWait.waitUntil("unverified wake stays parked") {
            fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
        }
        let wakeID = try XCTUnwrap(fixture.session.oversight.pendingAutoWake?.wakeID)
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(fixture.session.items.count(where: { $0.id == wakeID }), 0)
    }

    func testHeldAttentionWakesAndCarriesVerifiedParkedNote() async throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        try publishInventory(fixture, revision: 1)
        let waiting = Task { @MainActor in
            try await fixture.viewModel.waitForNextUserInstruction(
                tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5
            )
        }
        try await AsyncTestWait.waitUntil("instruction continuation installed") {
            fixture.session.instructionContinuation != nil
        }
        let noteID = try installVerifiedParkedNote(fixture)
        fixture.session.selfCompactState.active?.phase = .awaitingCompactTurn
        fixture.session.selfCompactState.active?.compactTurnSucceeded = nil
        fixture.session.selfCompactVerifiedWakeRequestID = nil
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [Self.attentionRequest(0)]
        )
        try await AsyncTestWait.waitUntil("attention parked during compact") {
            fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
        }
        XCTAssertNotNil(fixture.session.instructionContinuation)
        fixture.session.selfCompactState.active?.compactTurnSucceeded = true
        fixture.session.selfCompactVerifiedWakeRequestID = noteID.requestID
        fixture.session.selfCompactState.active?.phase = .parked
        let response = try await waiting.value
        XCTAssertTrue(try XCTUnwrap(response.text).hasPrefix(AgentSelfCompactNoteEnvelope.frame("continue safely")))
        XCTAssertEqual(fixture.session.selfCompactState.latest?.requestID, noteID.requestID)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.noteDelivery, .prepended)
    }

    func testPeriodicFirstAcquisitionIsBlockedDuringSelfCompact() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        var wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let dispatchID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        wake.periodicProducerDispatchID = dispatchID
        wake.phase = .preparingDispatch
        fixture.session.oversight.pendingAutoWake = wake
        _ = try installVerifiedParkedNote(fixture)
        fixture.session.selfCompactState.active?.phase = .compactDispatchPending
        fixture.session.selfCompactState.active?.compactTurnSucceeded = nil
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquireAutoWakePhysicalDispatch(
            for: fixture.session, dispatchID: dispatchID
        ))
        wake.phase = .dispatching
        wake.physicalOutcome = .ambiguous
        fixture.session.oversight.pendingAutoWake = wake
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquireAutoWakePhysicalDispatch(
            for: fixture.session, dispatchID: dispatchID
        ))
    }

    func testWakeNowRemainsOneShotDuringSelfCompact() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        _ = try installVerifiedParkedNote(fixture)
        fixture.session.selfCompactState.active?.phase = .compactDispatchPending
        fixture.session.selfCompactState.active?.compactTurnSucceeded = nil
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .refused(.sessionBusy))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testRoutineAndAttentionWakeCarryVerifiedParkedNoteBeforeUpdatesOnce() async throws {
        for basis in ["routine", "attention", "manual"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = basis == "routine"
            let waiting = Task { @MainActor in
                try await fixture.viewModel.waitForNextUserInstruction(
                    tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5
                )
            }
            try await AsyncTestWait.waitUntil("instruction continuation installed") {
                fixture.session.instructionContinuation != nil
            }
            let noteID = try installVerifiedParkedNote(fixture)
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSelfCompactBlocksNotificationWake(fixture.session))
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicPreparationIsUnblocked(fixture.session))
            let attention = Self.attentionRequest(0)
            try publishLane(
                fixture, linkSetRevision: 1, queueRevision: 1,
                targetIndices: basis == "attention" ? [] : [0], laneIndices: [0],
                attentionRequests: basis == "attention" ? [attention] : []
            )
            if basis == "manual" {
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
                XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
            }
            let response = try await waiting.value
            guard case let .laneUpdateAutoWake(wakeID) = response.origin else {
                return XCTFail("expected an event-driven wake")
            }
            let text = try XCTUnwrap(response.text)
            XCTAssertTrue(text.hasPrefix(AgentSelfCompactNoteEnvelope.frame("continue safely") + "\n\n"))
            XCTAssertTrue(text.contains("<repoprompt_session_oversight_status_changes"))
            XCTAssertEqual(text.components(separatedBy: "<note>").count - 1, 1)
            XCTAssertEqual(fixture.session.selfCompactState.latest?.requestID, noteID.requestID)
            XCTAssertEqual(fixture.session.selfCompactState.latest?.noteDelivery, .prepended)
            XCTAssertEqual(fixture.session.selfCompactState.latest?.completionVerified, true)
            XCTAssertNil(fixture.session.selfCompactState.active)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(fixture.session.items.count(where: { $0.id == wakeID }), 1)
            let next = AgentSelfCompactParkedPrefix.prepare("next", session: fixture.session, scheduleSave: {})
            XCTAssertEqual(next.text, "next")
            XCTAssertNil(next.dispatchID)
        }
    }

    func testClaudeLeasePreparationCannotReplayOrSettleThroughAReplacementWriter() async throws {
        @MainActor final class LeaseCounters {
            var release: CheckedContinuation<Bool, Never>?
            var enabler = 0
            var installs = 0
            var clears = 0
        }
        for variant in ["entryReacquire", "entryRetire", "acquiredReacquire", "acquiredRetire", "failedReacquire", "failedRetire", "currentFailure", "stopSuccessor", "entryReacquireNote", "entryRetireNote"] {
            let drift = variant.hasSuffix("Note") ? String(variant.dropLast(4)) : variant
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.selectedAgent = .claudeCode
            session.claudeController = fixture.nativeController
            let stopService = fixture.viewModel.test_initializeRunService()
            let origin = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID))
            let scope = origin.writer.scope
            let harness = AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                sessionLinkHost: fixture.viewModel
            )
            var handoffResults: [Bool] = []
            harness.pendingHandoffSendOutcome = { _, sent in handoffResults.append(sent) }
            let runner = ClaudeIntegratedAgentModeRunner(
                claudeCoordinator: fixture.viewModel.test_claudeCoordinator, hooks: harness.hooks,
                terminalCommitBarrier: AgentRunTerminalCommitBarrier()
            )
            let events = try XCTUnwrap(fixture.viewModel.test_claudeCoordinator.reserveEvents(for: session))
            var replayed = 0
            events.listener.onIdleEvent = { _ in replayed += 1 }
            events.subscription.append(.native(.error("buffered startup event")))
            let counters = LeaseCounters()
            let gateID = UUID()
            let noteID = variant.hasSuffix("Note") ? try installVerifiedParkedNote(fixture) : nil
            if noteID != nil { session.selfCompactState.active?.phase = .dispatchingNote }
            let previousTerminal = session.lastTerminalCommitRevision
            @MainActor func driftWriter() {
                if drift.hasSuffix("Reacquire") {
                    var members = scope.sessions
                    members.removeValue(forKey: session.tabID)
                    scope.replaceSessions(members)
                    members[session.tabID] = session
                    scope.replaceSessions(members)
                    XCTAssertFalse(origin.isCurrent, drift)
                    XCTAssertTrue(events.listener.isCurrent(), "The listener alone cannot detect membership ABA")
                } else if drift.hasSuffix("Retire") {
                    scope.beginRetirement()
                }
            }
            runner.testAtClaudeStartupBoundary = { boundary in
                if boundary == .taskEntry, drift.hasPrefix("entry") { driftWriter() }
            }
            await runner.startRun(
                tabID: fixture.tabID, session: session, origin: origin,
                initialUserMessage: "held Claude startup", initialMessageForRun: "held Claude startup",
                attachments: [], makeLease: { runID in
                    MCPBootstrapLease(
                        spec: .agentMode(tabID: fixture.tabID, runID: runID, gateID: gateID, windowID: 1, agent: .claudeCode),
                        mcpServerEnabler: {
                            counters.enabler += 1
                            return await withCheckedContinuation { counters.release = $0 }
                        },
                        policyInstaller: { spec in
                            await MainActor.run { counters.installs += 1 }
                            await MCPRoutingWaiter.notifyRouted(runID: spec.runID)
                        },
                        expectedPIDPolicyArmer: { _ in true },
                        policyClearer: { _ in await MainActor.run { counters.clears += 1 } }
                    )
                }, selfCompactDispatchID: noteID, preparedEvents: events
            )
            let task = try XCTUnwrap(session.agentTask)
            let original = try XCTUnwrap(session.activeRunOwnership)
            var successor: AgentRunOwnership?
            if !drift.hasPrefix("entry") {
                try await AsyncTestWait.waitUntil("Claude lease is held before policy installation") { counters.release != nil }
                if drift == "stopSuccessor" {
                    await stopService.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                    XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, original)
                    successor = session.beginRunAttempt(source: "successor after Stop")
                    session.runState = .running
                } else {
                    driftWriter()
                }
                counters.release?.resume(returning: drift.hasPrefix("acquired") || drift == "stopSuccessor")
                counters.release = nil
            }
            await task.value
            let sent = await fixture.nativeController.sentCount
            let gate = await HeadlessAgentConnectionGate.snapshot()
            XCTAssertNotEqual(gate.activeConnectionID, gateID, variant)
            XCTAssertEqual(sent, 0, drift)
            XCTAssertTrue(events.subscription.isClosed, drift)
            XCTAssertNil(events.listener.subscription, drift)
            XCTAssertEqual(counters.enabler, drift.hasPrefix("entry") ? 0 : 1, variant)
            if drift.hasSuffix("Reacquire") || drift == "stopSuccessor" {
                XCTAssertEqual(replayed, 0, drift)
                XCTAssertTrue(handoffResults.isEmpty, drift)
                XCTAssertEqual(session.activeRunOwnership, successor ?? original, drift)
                if successor == nil {
                    XCTAssertEqual(session.lastTerminalCommitRevision, previousTerminal, variant)
                    if noteID != nil { XCTAssertEqual(session.selfCompactState.active?.phase, .dispatchingNote, variant) }
                    XCTAssertEqual(session.agentTask, task, drift)
                }
                if drift == "acquiredReacquire" {
                    XCTAssertEqual(counters.installs, 1)
                    XCTAssertEqual(counters.clears, 0, "Only the installed attempt's current owner may revoke policy")
                }
            } else {
                XCTAssertEqual(replayed, 1, drift)
                XCTAssertEqual(handoffResults, noteID == nil ? [false] : [], variant)
                XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, original, drift)
                XCTAssertEqual(session.runState, .cancelled, drift)
                XCTAssertTrue(session.claudeController === fixture.nativeController, "Pre-send settlement preserves the warm controller")
                if noteID != nil { XCTAssertEqual(session.selfCompactState.active?.phase, .parked, variant) }
                XCTAssertNil(session.activeRunOwnership, drift)
                XCTAssertNil(session.agentTask, drift)
            }
            await stopService.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            XCTAssertNil(session.activeRunOwnership, drift)
            XCTAssertNil(session.agentTask, drift)
            if drift.hasSuffix("Reacquire") || drift == "stopSuccessor" {
                XCTAssertNil(session.claudeController, drift)
            } else {
                XCTAssertTrue(session.claudeController === fixture.nativeController, drift)
            }
            if drift == "acquiredReacquire" { XCTAssertEqual(counters.clears, 1, drift) }
        }
    }

    func testClaudePostTrackingPreparationKeepsItsWriterBeforeCoordinatorEntry() async throws {
        @MainActor final class LeaseCounters {
            var installs = 0
            var clears = 0
            var routeChecks = 0
        }
        for variant in ["trackedReacquire", "trackedRetire", "initReacquire", "initRetire", "initRetireNote", "none"] {
            let fixture = try makeFixture(catalogReady: false)
            let session = fixture.session
            session.selectedAgent = .claudeCode
            session.claudeController = fixture.nativeController
            await fixture.nativeController.setImmediateReplyDuringSend(true)
            let stopService = fixture.viewModel.test_initializeRunService()
            let origin = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID))
            let scope = origin.writer.scope
            let harness = AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                sessionLinkHost: fixture.viewModel
            )
            var handoffs: [Bool] = []
            harness.pendingHandoffSendOutcome = { _, sent in handoffs.append(sent) }
            let terminalBarrier = AgentRunTerminalCommitBarrier()
            let runner = ClaudeIntegratedAgentModeRunner(
                claudeCoordinator: fixture.viewModel.test_claudeCoordinator, hooks: harness.hooks,
                terminalCommitBarrier: terminalBarrier
            )
            let events = try XCTUnwrap(fixture.viewModel.test_claudeCoordinator.reserveEvents(for: session))
            var replayed = 0
            events.listener.onIdleEvent = { _ in replayed += 1 }
            if variant != "none" { events.subscription.append(.native(.error("buffered pre-coordinator event"))) }
            let noteID = variant.hasSuffix("Note") ? try installVerifiedParkedNote(fixture) : nil
            if noteID != nil { session.selfCompactState.active?.phase = .dispatchingNote }
            let previousTerminal = session.lastTerminalCommitRevision
            let counters = LeaseCounters()
            let teardownQuery = TestReleaseFence(name: "\(variant) original terminal route query")
            defer { teardownQuery.release() }
            let gateID = UUID()
            var boundaries: [ClaudeIntegratedAgentModeRunner.StartupBoundary] = []
            runner.testAtClaudeStartupBoundary = { boundary in
                boundaries.append(boundary)
                let target: ClaudeIntegratedAgentModeRunner.StartupBoundary = variant.hasPrefix("tracked") ? .toolTrackingCompleted : .providerInitializationStarted
                guard variant != "none", boundary == target else { return }
                if variant.hasSuffix("Reacquire") {
                    var members = scope.sessions
                    members.removeValue(forKey: session.tabID)
                    scope.replaceSessions(members)
                    members[session.tabID] = session
                    scope.replaceSessions(members)
                    XCTAssertFalse(origin.isCurrent, variant)
                    XCTAssertTrue(events.listener.isCurrent(), variant)
                } else {
                    scope.beginRetirement()
                }
            }
            await runner.startRun(
                tabID: fixture.tabID, session: session, origin: origin,
                initialUserMessage: "Claude boundary", initialMessageForRun: "Claude boundary", attachments: [],
                makeLease: { runID in
                    MCPBootstrapLease(
                        spec: .agentMode(tabID: fixture.tabID, runID: runID, gateID: gateID, windowID: 1, agent: .claudeCode),
                        mcpServerEnabler: { true },
                        policyInstaller: { spec in
                            await MainActor.run { counters.installs += 1 }
                            await MCPRoutingWaiter.notifyRouted(runID: spec.runID)
                        }, expectedPIDPolicyArmer: { _ in true },
                        policyClearer: { _ in await MainActor.run { counters.clears += 1 } },
                        routeAuthorityResolver: { _ in
                            if variant.contains("Retire") { await teardownQuery.enterAndWait() }
                            await MainActor.run { counters.routeChecks += 1 }
                            return .committed
                        }
                    )
                }, selfCompactDispatchID: noteID, preparedEvents: events
            )
            let task = try XCTUnwrap(session.agentTask)
            let original = try XCTUnwrap(session.activeRunOwnership)
            await task.value
            if variant.contains("Retire") {
                await teardownQuery.waitUntilEntered()
                XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, original, variant)
                XCTAssertEqual(counters.routeChecks, 0, "\(variant): publication is not original teardown completion")
                let joinEntered = AsyncStream<Void>.makeStream()
                var joined = false
                let originalTeardown = Task { @MainActor in
                    joinEntered.continuation.yield(())
                    joinEntered.continuation.finish()
                    await terminalBarrier.awaitTerminalTeardown(for: original, lifecycle: session.runLifecycle)
                    joined = true
                }
                var entry = joinEntered.stream.makeAsyncIterator()
                _ = await entry.next()
                XCTAssertFalse(joined, "\(variant): the exact original join must wait for its gated resolver")
                teardownQuery.release()
                await originalTeardown.value
                XCTAssertTrue(joined, variant)
            }
            let sent = await fixture.nativeController.sentCount
            XCTAssertEqual(sent, variant == "none" ? 1 : 0, variant)
            XCTAssertEqual(
                boundaries,
                variant.hasPrefix("tracked")
                    ? [.taskEntry, .toolTrackingCompleted]
                    : [.taskEntry, .toolTrackingCompleted, .providerInitializationStarted],
                variant
            )
            XCTAssertTrue(events.subscription.isClosed, variant)
            let gate = await HeadlessAgentConnectionGate.snapshot()
            XCTAssertNotEqual(gate.activeConnectionID, gateID, variant)
            XCTAssertEqual(counters.installs, 1, variant)
            if variant.hasSuffix("Reacquire") {
                XCTAssertEqual(replayed, 0, variant)
                XCTAssertTrue(handoffs.isEmpty, variant)
                XCTAssertEqual(session.lastTerminalCommitRevision, previousTerminal, variant)
                XCTAssertEqual(session.activeRunOwnership, original, variant)
                XCTAssertEqual(session.agentTask, task, variant)
                XCTAssertEqual(counters.clears, 0, variant)
                XCTAssertTrue(session.claudeController === fixture.nativeController, variant)
                await stopService.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                XCTAssertEqual(counters.clears, 1, variant)
                XCTAssertNil(session.claudeController, variant)
            } else {
                XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, original, variant)
                XCTAssertEqual(session.runState, variant == "none" ? .completed : .cancelled, variant)
                XCTAssertEqual(handoffs, variant == "none" ? [true] : (noteID == nil ? [false] : []), variant)
                XCTAssertEqual(replayed, variant == "none" ? 0 : 1, variant)
                if noteID != nil { XCTAssertEqual(session.selfCompactState.active?.phase, .parked, variant) }
                if variant != "none" {
                    XCTAssertTrue(session.claudeController === fixture.nativeController, variant)
                    XCTAssertEqual(counters.clears, 0, "\(variant): The original cancellation preserves its committed warm route")
                    XCTAssertEqual(counters.routeChecks, 1, "\(variant): The refusal must not enter post-coordinator lease cancellation a second time")
                }
            }
            XCTAssertNil(session.activeRunOwnership, variant)
            XCTAssertNil(session.agentTask, variant)
        }
    }

    func testClaudeVerifiedCompactPreSendExitReparksAndPendingWakeCarriesNote() async throws {
        for exit in ["entryStop", "leaseFailure", "leaseCancellation"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.selectedAgent = .claudeCode
            session.claudeController = fixture.nativeController
            let harness = AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, sessionLinkHost: fixture.viewModel
            )
            let runner = ClaudeIntegratedAgentModeRunner(
                claudeCoordinator: fixture.viewModel.test_claudeCoordinator, hooks: harness.hooks,
                terminalCommitBarrier: AgentRunTerminalCommitBarrier()
            )
            let noteID = try installVerifiedParkedNote(fixture)
            session.selfCompactState.active?.phase = .dispatchingCompact
            session.selfCompactState.active?.compactTurnSucceeded = nil
            session.selfCompactState.active?.admittedSupport = .claudeCode
            let compactRunID = try XCTUnwrap(session.runID)
            let compactAttemptID = UUID()
            let origin = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID))
            let leaseGate = TestReleaseFence(name: "dedicated Claude note bootstrap")
            defer { leaseGate.release() }
            let completion = AgentSelfCompactNativeCompletionCoordinator(
                host: SessionSelfCompactNativeCompletionTestHost(
                    session: session,
                    dispatchNote: { requestID, admissible in
                        guard admissible() else { return false }
                        session.selfCompactState.active?.phase = .dispatchingNote
                        let fence = AgentRunStartStopFence(session: session)
                        if exit == "entryStop" { session.stopState.invalidateScheduledStarts() }
                        await runner.startRun(
                            tabID: fixture.tabID, session: session, origin: origin,
                            initialUserMessage: "", initialMessageForRun: AgentSelfCompactNoteEnvelope.frame("continue safely"),
                            attachments: [], makeLease: { runID in
                                MCPBootstrapLease(
                                    spec: .agentMode(tabID: fixture.tabID, runID: runID, gateID: UUID(), windowID: 1, agent: .claudeCode),
                                    mcpServerEnabler: { await leaseGate.enterAndWait()
                                        return exit == "leaseCancellation"
                                    },
                                    policyInstaller: { spec in await MCPRoutingWaiter.notifyRouted(runID: spec.runID) },
                                    policyClearer: { _ in }
                                )
                            },
                            selfCompactDispatchID: .init(requestID: requestID, stage: .note), stopFence: fence
                        )
                        return true
                    }
                )
            )
            session.selfCompactNativeCompletion = completion
            defer { session.selfCompactNativeCompletion = nil }
            XCTAssertTrue(completion.bindCompact(
                .init(requestID: noteID.requestID, stage: .compact), runID: compactRunID, runAttemptID: compactAttemptID
            ))
            var publishedParked = false
            let observation = session.observeMonitorReadinessChanges {
                MainActor.assumeIsolated {
                    if session.selfCompactState.active?.phase == .parked { publishedParked = true }
                }
            }
            defer { observation.cancel() }
            // Keep the wake behind an independent gate until the instruction carrier is installed.
            session.isChangingExecutionLocation = true
            session.oversight.autoWakeOnUpdates = true
            try publishInventory(fixture, revision: 1)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            try await AsyncTestWait.waitUntil("pending lane edge awaits readiness") {
                session.oversight.pendingAutoWake?.phase == .awaitingSettlement
            }
            completion.compactTurnSettled(
                revision: AgentRunTerminalCommitRevision(
                    commitID: UUID(), ownership: .init(attemptID: compactAttemptID, binding: .init(tabID: fixture.tabID, persistentSessionID: fixture.sessionID)),
                    terminalState: .completed, failureReason: nil, expectedRunID: compactRunID,
                    sourceItemsRevision: 0, assistantDeltaFlushGeneration: 0, providerDrainGeneration: 0,
                    mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
                ),
                publication: .accepted(successorEpoch: nil), teardownSettled: { true }
            )
            if exit != "entryStop" {
                guard await leaseGate.waitUntilEntered(timeout: 3, failOnTimeout: false) else {
                    XCTFail("Dedicated note never entered the lease gate: \(exit)")
                    continue
                }
                let task = try XCTUnwrap(session.agentTask)
                if exit == "leaseCancellation" { task.cancel() }
                leaseGate.release()
                await task.value
            }
            try await AsyncTestWait.waitUntil("verified unattempted note reparks and publishes readiness") {
                session.selfCompactState.active?.phase == .parked && publishedParked
            }
            XCTAssertEqual(session.selfCompactState.active?.id, noteID.requestID)
            XCTAssertEqual(session.selfCompactState.active?.compactTurnSucceeded, true)
            XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, false)
            let sentCount = await fixture.nativeController.sentCount
            XCTAssertEqual(sentCount, 0)
            let waiting = Task { @MainActor in
                try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5)
            }
            try await AsyncTestWait.waitUntil("instruction carrier installed") { session.instructionContinuation != nil }
            session.isChangingExecutionLocation = false
            let response = try await waiting.value
            guard case .laneUpdateAutoWake = response.origin else { return XCTFail("Expected the pending edge to wake") }
            let text = try XCTUnwrap(response.text)
            XCTAssertTrue(text.hasPrefix(AgentSelfCompactNoteEnvelope.frame("continue safely") + "\n\n"))
            XCTAssertTrue(text.contains("<repoprompt_session_oversight_status_changes"))
            XCTAssertEqual(text.components(separatedBy: "<note>").count - 1, 1)
            XCTAssertEqual(session.selfCompactState.latest?.requestID, noteID.requestID)
            XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .prepended)
            XCTAssertEqual(session.selfCompactState.latest?.completionVerified, true)
            XCTAssertNil(session.selfCompactState.active)
            XCTAssertNil(session.oversight.pendingAutoWake)
        }
    }

    func testClaudeCompactBindRefusalNeverReachesProviderTransport() async throws {
        for refusal in ["staleDispatch", "bindRejected", "missingCoordinator"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.selectedAgent = .claudeCode
            session.claudeController = fixture.nativeController
            let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
            let runner = ClaudeIntegratedAgentModeRunner(
                claudeCoordinator: fixture.viewModel.test_claudeCoordinator, hooks: harness.hooks,
                terminalCommitBarrier: AgentRunTerminalCommitBarrier()
            )
            let noteID = try installVerifiedParkedNote(fixture)
            session.selfCompactState.active?.phase = .dispatchingCompact
            session.selfCompactState.active?.compactTurnSucceeded = nil
            session.selfCompactState.active?.admittedSupport = .claudeCode
            session.selfCompactDispatchIsCurrent = { refusal != "staleDispatch" }
            let completion = AgentSelfCompactNativeCompletionCoordinator(
                host: SessionSelfCompactNativeCompletionTestHost(
                    session: session,
                    dispatchNote: { _, _ in
                        XCTFail("No note may dispatch")
                        return false
                    }
                )
            )
            session.selfCompactNativeCompletion = refusal == "missingCoordinator" ? nil : completion
            defer { session.selfCompactNativeCompletion = nil }
            let dispatchID = AgentSelfCompactionDispatchID(requestID: refusal == "bindRejected" ? UUID() : noteID.requestID, stage: .compact)
            try await runner.startRun(
                tabID: fixture.tabID, session: session,
                origin: XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID)),
                initialUserMessage: "", initialMessageForRun: "/compact",
                attachments: [], makeLease: { harness.makeLease(runID: $0, tabID: fixture.tabID) },
                providerControlCommand: .compact(
                    expectedBinding: XCTUnwrap(session.persistentSessionBindingIdentity),
                    expectedProviderConversation: "monitor-native-session", selfCompactDispatchID: dispatchID
                ),
                selfCompactDispatchID: dispatchID
            )
            // Drain any task created by a broken runner so the zero-transport oracle is meaningful.
            if let task = session.agentTask {
                XCTFail("Bind refusal installed a transport task: \(refusal)")
                task.cancel()
                await task.value
            }
            let sentCount = await fixture.nativeController.sentCount
            XCTAssertEqual(sentCount, 0, refusal)
            XCTAssertEqual(session.runState, .failed, refusal)
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertNil(session.selfCompactState.active?.compactRunAttemptID)
        }
    }

    func testCodexDedicatedNoteEarlyExitReparksWithoutProviderTransport() async throws {
        for exit in ["entryStop", "mcpFailure", "stopAfterMCP", "coordinatorRefusal"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.selectedAgent = .codexExec
            let noteID = try installVerifiedParkedNote(fixture)
            session.selfCompactState.active?.phase = .dispatchingNote
            let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
            let fence = AgentRunStartStopFence(session: session)
            if exit == "entryStop" { session.stopState.invalidateScheduledStarts() }
            var mcpCalls = 0
            let runner = CodexIntegratedAgentModeRunner(
                mcpServerEnabler: {
                    mcpCalls += 1
                    if exit == "stopAfterMCP" { session.stopState.invalidateScheduledStarts() }
                    return exit != "mcpFailure"
                },
                codexCoordinator: fixture.viewModel.test_codexCoordinator, hooks: harness.hooks
            )
            let outcome = try await runner.startRun(
                tabID: fixture.tabID, session: session, origin: XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID)),
                initialMessageForRun: exit == "coordinatorRefusal" ? "not the required note envelope" : AgentSelfCompactNoteEnvelope.frame("continue safely"),
                attachments: [], fallbackContext: nil, selfCompactDispatchID: noteID, stopFence: fence
            )
            XCTAssertFalse(outcome.didSend)
            if exit == "coordinatorRefusal" {
                guard case let .preDispatchRejected(message) = outcome else { return XCTFail("Expected actual coordinator refusal") }
                XCTAssertEqual(message, "Continuation note admission changed before Codex dispatch.")
            }
            if exit == "stopAfterMCP" { XCTAssertNotNil(session.activeRunOwnership, "Stop still owns terminal settlement") }
            XCTAssertEqual(mcpCalls, exit == "entryStop" ? 0 : 1)
            XCTAssertNil(session.codexController)
            XCTAssertEqual(session.selfCompactState.active?.id, noteID.requestID)
            XCTAssertEqual(session.selfCompactState.active?.phase, .parked)
            XCTAssertEqual(session.selfCompactState.active?.compactTurnSucceeded, true)
            XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, false)
        }
    }

    func testCodexMCPPreparationKeepsItsWriterAttemptTaskAndReservation() async throws {
        for drift in ["none", "reacquire", "retire", "successor", "taskReplacement", "stop", "reacquireNote", "successorNote", "stopNote", "retireExisting"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.selectedAgent = .codexExec
            let origin = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.sessionID))
            let scope = origin.writer.scope
            let noteID = drift.hasSuffix("Note") ? try installVerifiedParkedNote(fixture) : nil
            if noteID != nil { session.selfCompactState.active?.phase = .dispatchingNote }
            let attachment = AgentFileAttachment(source: .localFile(path: "/nonexistent-codex-startup-preservation.png"))
            let harness = AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in
                    XCTFail("MCP refusal must not construct a provider")
                    return AgentSessionLinkCapturingHeadlessProvider()
                }, attachmentHooks: scope.attachments.makeRunHooks()
            )
            var handoffResults: [Bool] = []
            harness.pendingHandoffSendOutcome = { _, sent in handoffResults.append(sent) }
            // Signal entry directly. Stop cancels the send task, but the test must keep the
            // original preparation suspended until the new ownership state is in place.
            let enteredMCP = AgentSessionLinkStopSignal<Bool>()
            let releaseMCP = AgentSessionLinkStopSignal<Bool>()
            let runner = CodexIntegratedAgentModeRunner(
                mcpServerEnabler: {
                    enteredMCP.finish(true)
                    return await releaseMCP.value()
                },
                codexCoordinator: fixture.viewModel.test_codexCoordinator, hooks: harness.hooks
            )
            // Only an admitted serial submission may send files on an existing attempt.
            var fallback: AgentTabSession.CodexFallbackSubmissionContext?
            if drift == "retireExisting" {
                _ = session.beginRunAttempt(source: "existing")
                let ticket = session.codexDispatchSerialGate.issueTicket()
                let admitted = await session.codexDispatchSerialGate.awaitTurn(ticket)
                XCTAssertTrue(admitted)
                fallback = .init(
                    queueID: UUID(), providerText: "preserve startup", attachments: [attachment], taggedFileAttachments: [],
                    draftText: "preserve startup", optimisticUserItemID: nil, origin: .manual, dispatchTicket: ticket
                )
            }
            defer { if let ticket = fallback?.dispatchTicket { session.codexDispatchSerialGate.finish(ticket) } }
            let task = Task {
                defer { enteredMCP.finish(false) }
                return await runner.startRun(
                    tabID: fixture.tabID, session: session, origin: origin,
                    initialMessageForRun: "preserve startup", attachments: [attachment], fallbackContext: fallback,
                    selfCompactDispatchID: noteID
                )
            }
            defer {
                task.cancel()
                releaseMCP.finish(false)
            }
            guard await enteredMCP.value() else { return XCTFail("Codex returned before MCP preparation: \(drift)") }
            let originalOwnership = try XCTUnwrap(session.activeRunOwnership)
            let originalTask = try XCTUnwrap(session.agentTask)
            let originalReservation = session.attachmentTurnState
            guard case .reserved = originalReservation else { return XCTFail("Expected a real reservation") }
            var replacementTask: Task<Void, Never>?
            var replacementOwnership: AgentRunOwnership?
            if drift.hasPrefix("reacquire") {
                var members = scope.sessions
                members.removeValue(forKey: session.tabID)
                scope.replaceSessions(members)
                members[session.tabID] = session
                scope.replaceSessions(members)
                XCTAssertFalse(origin.isCurrent)
            } else if drift.hasPrefix("retire") {
                scope.beginRetirement()
            } else if drift.hasPrefix("successor") {
                replacementOwnership = session.beginRunAttempt(source: "successor")
                replacementTask = Task {}
                session.agentTask = replacementTask
            } else if drift == "taskReplacement" {
                replacementTask = Task {}
                session.agentTask = replacementTask
            } else if drift.hasPrefix("stop") {
                await harness.service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, originalOwnership)
            }
            let dirty = session.isDirty
            releaseMCP.finish(drift.hasPrefix("reacquire") || drift.hasPrefix("successor") || drift.hasPrefix("stop"))
            let outcome = await task.value
            XCTAssertFalse(outcome.didSend, drift)
            XCTAssertNil(session.codexController, drift)
            let stale = drift.hasPrefix("reacquire") || drift.hasPrefix("successor") || drift.hasPrefix("stop")
            if stale {
                if drift.hasPrefix("stop") {
                    guard case .cancelled = outcome else { return XCTFail("Expected original Stop cancellation") }
                    if noteID != nil { XCTAssertEqual(session.selfCompactState.active?.phase, .parked, drift) }
                } else {
                    guard case .stale = outcome else { return XCTFail("Expected stale origin: \(drift)") }
                }
                XCTAssertTrue(handoffResults.isEmpty, drift)
                if !drift.hasPrefix("stop") {
                    XCTAssertEqual(session.attachmentTurnState, originalReservation, drift)
                    XCTAssertEqual(session.isDirty, dirty, drift)
                    XCTAssertEqual(session.activeRunOwnership, replacementOwnership ?? originalOwnership, drift)
                    XCTAssertEqual(session.agentTask, replacementTask ?? originalTask, drift)
                    if noteID != nil { XCTAssertEqual(session.selfCompactState.active?.phase, .dispatchingNote, drift) }
                }
            } else {
                if drift == "retireExisting" {
                    // The admitted file submission stopped before delivery. The composer
                    // needs that distinction to recover the attachments safely.
                    guard case .preDispatchRejected = outcome else { return XCTFail("Expected rejection before file dispatch") }
                } else if drift == "retire" {
                    guard case .cancelled = outcome else { return XCTFail("Expected suspended cancellation") }
                } else {
                    guard case .failed = outcome else { return XCTFail("Expected original MCP failure") }
                }
                XCTAssertEqual(handoffResults, [false], drift)
                XCTAssertEqual(session.attachmentTurnState, .idle, drift)
                XCTAssertTrue(session.pendingFileAttachments.contains { $0.id == attachment.id }, drift)
                if drift == "retireExisting" {
                    XCTAssertEqual(session.activeRunOwnership, originalOwnership, drift)
                } else {
                    XCTAssertNil(session.activeRunOwnership, drift)
                }
                XCTAssertEqual(session.agentTask, replacementTask, drift)
            }
            // The old task cannot reclaim its resources through a reacquired writer. The current
            // owner's real Stop remains responsible for the retained reservation and task slot.
            await harness.service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            XCTAssertEqual(session.attachmentTurnState, .idle, drift)
            XCTAssertNil(session.agentTask, drift)
            XCTAssertTrue(session.pendingFileAttachments.contains { $0.id == attachment.id }, drift)
            await originalTask.value
            await replacementTask?.value
        }
    }

    func testNotificationWakeRetainsUnverifiedAttemptedAndOwnerlessCompactGates() throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        _ = try installVerifiedParkedNote(fixture)
        let verified = fixture.session.selfCompactState
        for phase in AgentSelfCompactAttempt.Phase.allCases where phase != .parked {
            var state = verified
            state.active?.phase = phase
            fixture.session.selfCompactState = state
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSelfCompactBlocksNotificationWake(fixture.session), phase.rawValue)
        }
        for invalid in 0 ..< 4 {
            var state = verified
            switch invalid {
            case 0: state.active?.acpCompletionUnverified = true
            case 1: state.active?.compactTurnSucceeded = nil
            case 2: state.active?.noteDispatchStarted = true
            default: state.active = AgentSelfCompactAttempt(idempotencyKey: "ownerless", note: "note", phase: .parked)
            }
            fixture.session.selfCompactState = state
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSelfCompactBlocksNotificationWake(fixture.session))
        }
    }

    func testWakeEvaluationSettlesStaleParkedNoteWithoutSend() throws {
        for loss in ["localGeneration", "windowIncarnation", "competingWriter", "currentOwner", "attemptedForeign"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            _ = try installVerifiedParkedNote(fixture)
            let original = try XCTUnwrap(fixture.session.selfCompactState.active)
            let currentOwner = try XCTUnwrap(original.owner)
            let owner = AgentSelfCompactOwner(
                windowID: loss == "windowIncarnation" || loss == "attemptedForeign" ? currentOwner.windowID + 1 : currentOwner.windowID,
                workspaceID: currentOwner.workspaceID, tabID: currentOwner.tabID,
                sessionID: currentOwner.sessionID,
                persistentBindingGeneration: loss == "localGeneration" ? UUID() : currentOwner.persistentBindingGeneration,
                bindingTransitionGeneration: currentOwner.bindingTransitionGeneration,
                runID: currentOwner.runID, runAttemptID: currentOwner.runAttemptID
            )
            var attempt = AgentSelfCompactAttempt(idempotencyKey: "owner-loss", note: original.note, owner: owner, phase: .parked)
            attempt.compactTurnSucceeded = true
            attempt.noteDispatchStarted = loss == "attemptedForeign"
            fixture.session.selfCompactState = AgentSelfCompactState(active: attempt)
            fixture.session.selfCompactVerifiedWakeRequestID = attempt.id
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            let competingWriter = loss == "competingWriter" ? fixture.viewModel.session(for: UUID()) : nil
            // Deliberately bypass normal binding admission to exercise corrupted competing claims.
            competingWriter?.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
            defer { competingWriter?.testInstallPersistentSessionBinding(sessionID: nil) }
            XCTAssertEqual(owner.matchesLocalBinding(fixture.session), loss != "localGeneration", loss)
            XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSelfCompactBlocksNotificationWake(fixture.session), loss != "currentOwner", loss)
            if loss == "competingWriter" {
                XCTAssertNil(fixture.viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(
                    Self.inventory(observerSessionID: fixture.sessionID, revision: .max, targetCount: 1), to: endpoint
                )
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
                XCTAssertEqual(fixture.session.selfCompactState.active, attempt, "No writer may mutate a conflicted session")
                XCTAssertNil(fixture.session.selfCompactState.latest)
                XCTAssertNil(fixture.session.oversight.pendingAutoWake)
                // Inventory is a retained authority projection, not writer admission. Even a newer
                // cached publication cannot mutate the conflicted session or schedule provider input.
                XCTAssertEqual(fixture.viewModel.agentSessionLinkPromptInventoryBySessionID[fixture.sessionID]?.inventory.linkSetRevision, .max)
                continue
            }
            try publishInventory(fixture, revision: 1)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            if loss == "currentOwner" || loss == "attemptedForeign" {
                XCTAssertEqual(fixture.session.selfCompactState.active, attempt, loss)
                XCTAssertNil(fixture.session.selfCompactState.latest, loss)
            } else {
                XCTAssertNil(fixture.session.selfCompactState.active, loss)
                XCTAssertEqual(fixture.session.selfCompactState.latest?.requestID, attempt.id, loss)
                XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .cancelled, loss)
                XCTAssertEqual(fixture.session.selfCompactState.latest?.noteDelivery, .notSent, loss)
                let settled = fixture.session.selfCompactState
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
                XCTAssertEqual(fixture.session.selfCompactState, settled, "Repeated evaluation must be inert")
            }
            XCTAssertNil(fixture.session.oversight.pendingAutoWake, loss)
            XCTAssertNotNil(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID], loss)
        }
    }

    // MARK: - Dispatch identity

    /// The wake ID survives a round trip through the opaque dispatch ID.
    ///
    /// This is what makes acceptance decidable from the claim alone: the provider hands back a claim,
    /// and the wake it settles is read out of that claim rather than out of whatever the session
    /// happens to hold at the time.
    func testAutoWakeDispatchIDRoundTripsItsWakeAndNothingElseClaimsToBeOne() {
        let wakeID = UUID()
        XCTAssertEqual(
            AgentSessionLinkPromptDispatchID.autoWake(wakeID: wakeID).autoWakeID,
            wakeID
        )
        XCTAssertNotEqual(
            AgentSessionLinkPromptDispatchID.autoWake(wakeID: wakeID),
            AgentSessionLinkPromptDispatchID.autoWake(wakeID: UUID())
        )
        for ordinary: AgentSessionLinkPromptDispatchID in [
            .claudeNativeSend(wakeID),
            .codexNativeSend(wakeID),
            .codexFallback(queueID: wakeID),
            .headlessRun(runID: wakeID),
            .acpPromptTurn(runAttemptID: wakeID),
            .acpActiveSteering(batchID: wakeID),
            .waitingContinuation(waitID: wakeID)
        ] {
            XCTAssertNil(
                ordinary.autoWakeID,
                "an ordinary provider dispatch must never be mistaken for a wake"
            )
        }
        XCTAssertNil(AgentSessionLinkPromptDispatchID(rawValue: "lane.autowake:nope").autoWakeID)

        // The historical two-component form named a fence that no longer exists. It must read as
        // *malformed reserved family*, never as an ordinary dispatch: the physical seam classifies by
        // family first precisely so a stale identity cannot slip through the ordinary pass-through.
        let legacy = AgentSessionLinkPromptDispatchID(rawValue: "lane.autowake:\(wakeID.uuidString):3")
        XCTAssertNil(legacy.autoWakeID)
        XCTAssertTrue(legacy.isAutoWakeFamily)
    }

    /// A wake's claim is refused outright unless the lane batch it exists to deliver is present.
    ///
    /// The requirement is a property of the dispatch identity, not a caller-supplied flag, so it
    /// cannot be forgotten by one provider family and honoured by another. An ordinary dispatch in
    /// the same state is still allowed to carry membership alone.
    func testAWakeClaimRequiresTheLaneBatchWhileAnOrdinaryDispatchDoesNot() {
        let observerSessionID = UUID()
        let epoch = Self.epoch(observerSessionID: observerSessionID)
        let inventory = Self.inventory(observerSessionID: observerSessionID, revision: 1)

        let store = AgentSessionLinkOutboundPromptClaimStore()
        let ordinary = store.claim(
            dispatchID: .claudeNativeSend(UUID()),
            epoch: epoch,
            inventory: inventory,
            passiveNotices: nil,
            render: AgentSessionLinkPrompts.rendered
        )
        XCTAssertNotNil(ordinary, "membership alone is a perfectly good ordinary dispatch")
        XCTAssertNil(ordinary?.passive)

        let wakeStore = AgentSessionLinkOutboundPromptClaimStore()
        XCTAssertNil(
            wakeStore.claim(
                dispatchID: .autoWake(wakeID: UUID()),
                epoch: epoch,
                inventory: inventory,
                passiveNotices: nil,
                render: AgentSessionLinkPrompts.rendered
            ),
            "a wake must not start a turn carrying membership alone"
        )
    }

    // MARK: - Guidance revision

    /// A context that accepted either parallel revision-11 branch is re-owed revision 12 in full.
    /// Merely rendering or abandoning revision 12 does not advance the acknowledgement; only physical
    /// acceptance earns the reminder, and a rebuilt context owes the full block again.
    func testRevisionTwelveReOwesCombinedGuidanceAndReminderIsAcceptanceGated() throws {
        let observerSessionID = UUID()
        let epoch = Self.epoch(observerSessionID: observerSessionID)
        let inventory = Self.inventory(observerSessionID: observerSessionID, revision: 1)
        let store = AgentSessionLinkOutboundPromptClaimStore()

        let first = try XCTUnwrap(store.claim(
            dispatchID: .claudeNativeSend(UUID()),
            epoch: epoch,
            inventory: inventory,
            passiveNotices: Self.laneSnapshot(observerEndpoint: epoch.endpoint, queueRevision: 1),
            render: AgentSessionLinkPrompts.rendered
        ))
        XCTAssertEqual(first.laneGuidanceMode, .full)

        // Seed the only state an upgrade has that a fresh context cannot produce: this exact epoch
        // physically accepted the prior guidance revision. The memberwise copy preserves all claim
        // authority; only the revision the provider is treated as having seen is historical.
        let passive = try XCTUnwrap(first.passive)
        let priorRevisionClaim = AgentSessionLinkOutboundPromptClaim(
            observerSessionID: first.observerSessionID,
            dispatchID: first.dispatchID,
            epochToken: first.epochToken,
            membership: first.membership,
            passiveQueue: first.passiveQueue,
            passive: AgentSessionLinkOutboundPromptClaim.PassiveStatusComponent(
                observerEndpoint: passive.observerEndpoint,
                receipt: passive.receipt,
                includesUnattributedOverflow: passive.includesUnattributedOverflow,
                guidanceRevision: 11,
                displayAttribution: passive.displayAttribution
            ),
            laneGuidanceMode: first.laneGuidanceMode,
            inventoryGuidanceRevision: 6,
            fragment: first.fragment
        )
        store.accept(priorRevisionClaim)
        XCTAssertEqual(
            store.test_lastAcceptedLaneGuidanceRevision(observerSessionID: observerSessionID),
            11
        )

        let reOwed = try XCTUnwrap(store.claim(
            dispatchID: .claudeNativeSend(UUID()),
            epoch: epoch,
            inventory: inventory,
            passiveNotices: Self.laneSnapshot(observerEndpoint: epoch.endpoint, queueRevision: 2),
            render: AgentSessionLinkPrompts.rendered
        ))
        XCTAssertEqual(reOwed.laneGuidanceMode, .full)
        XCTAssertTrue(reOwed.fragment.contains("Guidance revision 19 supersedes"))
        XCTAssertEqual(reOwed.inventoryGuidanceRevision, AgentSessionLinkPrompts.currentInventoryGuidanceRevision)
        XCTAssertTrue(reOwed.fragment.contains("`compact`"))
        XCTAssertTrue(reOwed.fragment.contains("`stop`"))
        XCTAssertTrue(reOwed.fragment.contains("`create_lane`"))
        XCTAssertTrue(reOwed.fragment.contains("`retire_lane`"))
        // The rule revision 10 restates: a context taught it may only observe — and that may have
        // refused its own user on that basis — is told outright what replaced it.
        XCTAssertTrue(reOwed.fragment.contains("including anything said earlier in this conversation"))
        XCTAssertTrue(reOwed.fragment.contains("by RepoPrompt or by you"))
        XCTAssertTrue(reOwed.fragment.contains("being unable to steer it"))
        XCTAssertTrue(reOwed.fragment.contains("direct it with `steer`"))
        XCTAssertTrue(reOwed.fragment.contains("attributed attention request"))
        XCTAssertTrue(reOwed.fragment.contains("master Auto-wake"))
        XCTAssertTrue(reOwed.fragment.contains("lane&apos;s own toggle"))
        XCTAssertTrue(reOwed.fragment.contains("exact lane&apos;s status Auto-wake snooze"))
        XCTAssertTrue(reOwed.fragment.contains("status and overflow"))
        XCTAssertTrue(reOwed.fragment.contains("selection and snooze"))
        XCTAssertTrue(reOwed.fragment.contains("without changing any of them"))
        XCTAssertTrue(reOwed.fragment.contains("Unlink, revocation, exact authority, readiness"))
        XCTAssertFalse(reOwed.fragment.contains("It cannot select a lane"))
        XCTAssertTrue(reOwed.fragment.contains("idle_for_send` describes readiness at `observed_at`"))

        // Rendering is not acceptance: an abandoned batch leaves the wording still owed.
        store.abandon(reOwed)
        let retried = try XCTUnwrap(store.claim(
            dispatchID: .claudeNativeSend(UUID()),
            epoch: epoch,
            inventory: inventory,
            passiveNotices: Self.laneSnapshot(observerEndpoint: epoch.endpoint, queueRevision: 3),
            render: AgentSessionLinkPrompts.rendered
        ))
        XCTAssertEqual(retried.laneGuidanceMode, .full)

        store.accept(retried)
        XCTAssertEqual(
            store.test_lastAcceptedLaneGuidanceRevision(observerSessionID: observerSessionID),
            AgentSessionLinkPrompts.currentLaneGuidanceRevision
        )

        let later = try XCTUnwrap(store.claim(
            dispatchID: .claudeNativeSend(UUID()),
            epoch: epoch,
            inventory: inventory,
            passiveNotices: Self.laneSnapshot(observerEndpoint: epoch.endpoint, queueRevision: 4),
            render: AgentSessionLinkPrompts.rendered
        ))
        XCTAssertEqual(later.laneGuidanceMode, .reminder)
        XCTAssertTrue(later.fragment.contains("Lane update, attention, or overseer message:"))
        XCTAssertTrue(later.fragment.contains("still-applicable standing instruction"))
        XCTAssertTrue(later.fragment.contains("attention/messages supply no task"))
        XCTAssertTrue(later.fragment.contains("Never invent work"))
        XCTAssertTrue(later.fragment.contains("bypass a prompt (answer or steer only where `manage` is granted)"))
        XCTAssertTrue(later.fragment.contains("Surface ambiguity or surprises"))
        XCTAssertFalse(later.fragment.contains("idle_for_send` describes readiness at `observed_at`"))

        // A rebuilt provider conversation never saw the wording, so it is owed in full again.
        store.invalidateAcknowledgedContext(observerSessionID: observerSessionID)
        XCTAssertNil(
            store.test_lastAcceptedLaneGuidanceRevision(observerSessionID: observerSessionID)
        )
        let rebuilt = try XCTUnwrap(store.claim(
            dispatchID: .claudeNativeSend(UUID()),
            epoch: epoch,
            inventory: inventory,
            passiveNotices: Self.laneSnapshot(observerEndpoint: epoch.endpoint, queueRevision: 5),
            render: AgentSessionLinkPrompts.rendered
        ))
        XCTAssertEqual(rebuilt.laneGuidanceMode, .full)
    }

    // MARK: - Readiness

    /// A reserved wake makes the observer busy for every other observer's `send`.
    ///
    /// Without this the wake and an inbound delivery race for the same terminal boundary, and the
    /// loser is silently dropped.
    func testAReservedWakeMakesTheObserverUnsendable() {
        var snapshot = AgentSessionLinkDeliveryReadiness.Snapshot.ready
        XCTAssertEqual(AgentSessionLinkDeliveryReadiness.evaluate(snapshot: snapshot), .ready)
        snapshot.pendingOversightAutoWake = true
        XCTAssertEqual(
            AgentSessionLinkDeliveryReadiness.evaluate(snapshot: snapshot).blockReason,
            .targetNotIdle
        )
    }

    // MARK: - Provenance

    /// The visible row is keyed by the wake, stamped at physical acceptance, and says nothing about
    /// which sessions changed.
    func testLaneUpdateSystemRowIsKeyedByWakeAndCarriesNoTargetDetail() {
        let wakeID = UUID()
        let acceptedAt = Date(timeIntervalSince1970: 1234)
        let row = AgentChatItem.laneUpdateAutoWake(wakeID: wakeID, acceptedAt: acceptedAt)
        XCTAssertEqual(row.id, wakeID, "duplicate acceptance callbacks dedupe by identity")
        XCTAssertEqual(row.timestamp, acceptedAt)
        XCTAssertEqual(row.kind, .system, "RepoPrompt started this turn and must not claim authorship")
        XCTAssertTrue(row.text.hasPrefix("[lane-update]"))
        for forbidden in [wakeID.uuidString, "preview", "session_id", "/Users/"] {
            XCTAssertFalse(row.text.contains(forbidden))
        }
    }

    // MARK: - Coordinator

    /// Enabling is what arms the wake, and the reservation is visible where readiness is computed.
    ///
    /// Driven through `agentSessionLinkPublishPassiveStatusNotices` — the same endpoint-addressed
    /// hook the bridge publishes through — so this exercises the real scheduling gate rather than a
    /// test-only entry point.
    func testDeliverableContentReservesExactlyOneWakeOnlyWhenTheSettingIsOn() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)

        // Setting off: content is collected and delivered naturally, but nothing is reserved.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(reserved.queueRevision, 2)

        // A newer revision raises the high-water mark of the one attempt rather than starting a
        // second: an observer reserves at most one automatic follow-up.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 3)
        let absorbed = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(absorbed.wakeID, reserved.wakeID)
        XCTAssertEqual(absorbed.queueRevision, 3)
    }

    func testPostCompositionAttentionIsNotRecordedAsAttemptedAndIsNotSuppressed() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertTrue(try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences.isEmpty)

        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            attentionRequests: [attention]
        )

        let absorbed = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(absorbed.wakeID, reserved.wakeID)
        XCTAssertEqual(absorbed.wakeFingerprint?.attentionOccurrences, [attention.occurrence])
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        let dispatching = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(
            try XCTUnwrap(dispatching.attemptedFingerprint).attentionOccurrences.isEmpty,
            "only attention present in the immutable rendered claim may count as attempted"
        )

        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: claim.dispatchID
        )

        XCTAssertTrue(
            try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
                .attentionOccurrences.isEmpty,
            "post-composition attention may not be failure-suppressed"
        )
        let replayed = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "ambiguous settlement must drain the one owed reevaluation"
        )
        XCTAssertNotEqual(replayed.wakeID, reserved.wakeID)
        XCTAssertEqual(replayed.wakeFingerprint?.attentionOccurrences, [attention.occurrence])
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
    }

    func testMetadataRefreshDoesNotInvalidateRenderedStatusAcquisitionBasis() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(try XCTUnwrap(claim.passive).receipt.deliveredStatuses.first?.changeSequence, 1)

        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            metadataSequenceOffset: 10,
            latestVisibleAssistantPreview: "Fresher metadata."
        )
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.wakeFingerprint,
            reserved.wakeFingerprint,
            "presentation-only refresh must not change the status occurrence fingerprint"
        )

        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
    }

    func testCrowdedAutoWakeClaimCarriesItsRequiredFirstAttentionOccurrence() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.runState = .running
        let required = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [0, 1],
            latestVisibleAssistantPreview: String(repeating: "<&🙂", count: 8000),
            attentionRequests: [required]
        )

        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredAttentionOccurrence, required.occurrence)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))

        XCTAssertLessThanOrEqual(
            claim.fragment.utf8.count,
            AgentSessionLinkPrompts.maximumRenderedBytes
        )
        XCTAssertEqual(
            try XCTUnwrap(claim.passive).receipt.deliveredAttentionOccurrences.first,
            required.occurrence
        )
    }

    /// Acceptance of a budgeted subset republishes the reduced authoritative queue immediately. The
    /// remaining rows must therefore reserve their own wake without waiting for another target edge.
    func testAcceptedPartialBatchReceiptRepublicationReservesSuccessorWakeWithoutAnotherEdge() throws {
        let fixture = try makeFixture()
        let targetIndices = Array(0 ..< 9)
        try publishInventory(fixture, revision: 1, targetCount: targetIndices.count)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let queueEpoch = UUID()
        let richText = String(repeating: "<&é🙂\"'", count: 180)
        let waitingOn = try XCTUnwrap(DomainAgentSessionWaitingOn(
            summary: richText,
            declaredAt: Date(timeIntervalSince1970: 50)
        ))
        func samples(_ status: AgentSessionLinkPassiveStatusNotices.Status) ->
            [AgentSessionLinkPassiveStatusNotices.Sample]
        {
            targetIndices.map { index in
                AgentSessionLinkPassiveStatusNotices.Sample(
                    reference: Self.laneReference(index),
                    targetEndpoint: Self.laneTargetEndpoint(index),
                    targetSessionID: Self.targetID(index),
                    displayName: richText,
                    status: status,
                    idleForSend: status == .idle,
                    waitingOn: waitingOn,
                    latestVisibleAssistantPreview: richText
                )
            }
        }

        var notices = AgentSessionLinkPassiveStatusNotices(
            observerEndpoint: endpoint,
            queueEpoch: queueEpoch
        )
        notices.enable(samples: samples(.running), linkSetRevision: 1)
        notices.setAutoWakeLanes(targetIndices.map { index in
            AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                reference: Self.laneReference(index),
                targetEndpoint: Self.laneTargetEndpoint(index),
                targetSessionID: Self.targetID(index),
                isEffectivelySelected: true
            )
        })
        for index in targetIndices {
            XCTAssertEqual(
                notices.requestAttention(
                    reference: Self.laneReference(index),
                    targetEndpoint: Self.laneTargetEndpoint(index),
                    targetSessionID: Self.targetID(index),
                    linkSetRevision: 1,
                    requestedAt: Date(timeIntervalSince1970: TimeInterval(index + 1))
                ),
                .accepted
            )
        }
        notices.reconcile(
            samples: samples(.idle),
            linkSetRevision: 1,
            deliverable: true,
            observedAt: Date(timeIntervalSince1970: 100)
        )
        let offeredCount = notices.snapshot.entries.count + notices.snapshot.attentionRequests.count
        XCTAssertEqual(offeredCount, targetIndices.count * 2)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(
            notices.snapshot,
            to: endpoint
        )

        let firstAttempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        firstAttempt.task?.cancel()
        let firstClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: firstAttempt.wakeID)
        ))
        let firstReceipt = try XCTUnwrap(firstClaim.passive).receipt
        let firstDeliveredCount = firstReceipt.deliveredStatuses.count
            + firstReceipt.deliveredAttentionOccurrences.count
        XCTAssertGreaterThan(firstDeliveredCount, 0)
        XCTAssertLessThan(firstDeliveredCount, offeredCount, "the rich queue must be budgeted")

        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(firstClaim)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        // `publishLane` fixtures intentionally inject already-reduced snapshots, so mirror only the
        // runtime bridge's synchronous receipt body here: apply the accepted exact-subset receipt and
        // republish that reducer's resulting snapshot. This is receipt settlement, not a new target
        // activity publication.
        notices.apply(firstReceipt)
        let remaining = notices.snapshot
        XCTAssertEqual(
            remaining.entries.count + remaining.attentionRequests.count,
            offeredCount - firstDeliveredCount
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(remaining, to: endpoint)

        let successor = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "receipt republication must re-admit the deferred rows without another target edge"
        )
        successor.task?.cancel()
        XCTAssertNotEqual(successor.wakeID, firstAttempt.wakeID)
        XCTAssertEqual(successor.queueRevision, remaining.queueRevision)
        let successorClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: successor.wakeID)
        ))
        let successorReceipt = try XCTUnwrap(successorClaim.passive).receipt
        XCTAssertTrue(Set(firstReceipt.deliveredAttentionOccurrences).isDisjoint(
            with: successorReceipt.deliveredAttentionOccurrences
        ))
        XCTAssertTrue(Set(firstReceipt.deliveredStatuses).isDisjoint(
            with: successorReceipt.deliveredStatuses
        ))
    }

    func testSuppressedStatusCannotSaveAttentionThatEscapedSuppressionButWasOmitted() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let failedStatus = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        failedStatus.task?.cancel()
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: failedStatus.observerEndpoint,
            reason: .settingDisabled
        )
        fixture.session.oversight.suppressWake(failedStatus.wakeFingerprint, producerWakeID: UUID())

        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            attentionRequests: [attention]
        )
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "exact purposeful attention may re-arm an otherwise suppressed status shape"
        )
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredAttentionOccurrence, attention.occurrence)

        let context = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptContext(
            for: fixture.session
        ))
        let claim = try XCTUnwrap(fixture.viewModel.agentSessionLinkPromptClaimStore.claim(
            dispatchID: .autoWake(wakeID: reserved.wakeID),
            epoch: context.epoch,
            inventory: context.inventory,
            passiveNotices: context.passiveNotices,
            render: { request in
                AgentSessionLinkPromptRenderResult(
                    fragment: "[attention omitted]",
                    passiveBatch: .init(
                        entries: request.passiveNotices?.entries ?? [],
                        attentionRequests: [],
                        overflowProducedThrough: request.passiveNotices?.overflowProduced ?? 0,
                        includesUnattributedOverflow: false
                    )
                )
            }
        ))
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(
            fixture.session.oversight.suppressedWakeFingerprint,
            failedStatus.wakeFingerprint
        )
    }

    func testPurposefulAttentionIgnoresRoutineSelectionWhenRearmingSuppressedStatus() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.runState = .running
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [0],
            laneIndices: [0, 1],
            selectedTargetIndices: [0]
        )
        let failedStatus = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        failedStatus.task?.cancel()
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: failedStatus.observerEndpoint,
            reason: .settingDisabled
        )
        fixture.session.oversight.suppressWake(failedStatus.wakeFingerprint, producerWakeID: UUID())

        let attention = Self.attentionRequest(1)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [0],
            laneIndices: [0, 1],
            selectedTargetIndices: [0],
            attentionRequests: [attention]
        )

        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "purposeful attention must bypass lane-one's routine deselection"
        )
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredAttentionOccurrence, attention.occurrence)
    }

    func testRenderedAttentionThatFailedIsSuppressedAndRemainsOwedForNaturalTurn() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertFailedAttentionRemainsOwed(reason)
        }
    }

    func testSettlingUnrelatedStatusDoesNotRearmFailedAttention() throws {
        typealias Notices = AgentSessionLinkPassiveStatusNotices
        let fixture = try makeFixture(fenceProviderLaunch: true)
        let runtime = fixture.viewModel.linkExecutionRuntime
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        var notices = Notices(observerEndpoint: endpoint, queueEpoch: Self.laneQueueEpoch)
        func sample(_ index: Int, _ status: Notices.Status) -> Notices.Sample {
            .init(
                reference: Self.laneReference(index), targetEndpoint: Self.laneTargetEndpoint(index),
                targetSessionID: Self.targetID(index), displayName: "Lane \(index)", status: status,
                idleForSend: status == .idle
            )
        }
        notices.enable(samples: [sample(0, .idle), sample(1, .running)], linkSetRevision: 1)
        notices.setAutoWakeLanes((0 ..< 2).map { index in
            .init(
                reference: Self.laneReference(index), targetEndpoint: Self.laneTargetEndpoint(index),
                targetSessionID: Self.targetID(index), isEffectivelySelected: true
            )
        })
        notices.reconcile(samples: [sample(0, .idle), sample(1, .idle)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(notices.requestAttention(
            reference: Self.laneReference(0), targetEndpoint: Self.laneTargetEndpoint(0),
            targetSessionID: Self.targetID(0), linkSetRevision: 1
        ), .accepted)
        let initial = notices.snapshot
        let attention = try XCTUnwrap(initial.attentionRequests.first)
        XCTAssertEqual(initial.entries.map(\.reference), [Self.laneReference(1)])
        runtime.agentSessionLinkPublishPassiveStatusNotices(initial, to: endpoint)

        var wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        wake.task?.cancel()
        let context = try XCTUnwrap(runtime.agentSessionLinkPromptContext(for: fixture.session))
        let failedClaim = try XCTUnwrap(fixture.viewModel.agentSessionLinkPromptClaimStore.claim(
            dispatchID: .autoWake(wakeID: wake.wakeID),
            epoch: context.epoch,
            inventory: context.inventory,
            passiveNotices: context.passiveNotices,
            render: { _ in
                AgentSessionLinkPromptRenderResult(
                    fragment: "[attention only]",
                    passiveBatch: .init(
                        entries: [], attentionRequests: [attention],
                        overflowProducedThrough: 0, includesUnattributedOverflow: false
                    )
                )
            }
        ))
        wake.phase = .preparingDispatch
        wake.task = nil
        fixture.session.oversight.pendingAutoWake = wake
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: failedClaim.dispatchID))
        runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: failedClaim.dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        let failed = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
        XCTAssertEqual(failed.edges.map(\.reference), [Self.laneReference(1)])
        XCTAssertEqual(failed.attentionOccurrences, [attention.occurrence])

        // A natural turn accepted only the status row. Apply its partial receipt to the real reducer
        // and publish the result, as the bridge does on acceptance.
        notices.apply(.init(snapshot: initial, deliveredAttentionRequests: []))
        XCTAssertTrue(notices.snapshot.entries.isEmpty)
        XCTAssertEqual(notices.snapshot.attentionRequests.map(\.occurrence), [attention.occurrence])
        runtime.agentSessionLinkPublishPassiveStatusNotices(notices.snapshot, to: endpoint)
        defer { fixture.session.oversight.pendingAutoWake?.task?.cancel() }
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failed)
    }

    func testNewAttentionRearmsFailedAttentionAndIsTheExactRequiredBasis() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let failedAttention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            attentionRequests: [failedAttention]
        )
        let failed = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        failed.task?.cancel()
        let failedClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: failed.wakeID)
        ))
        var failedPreparing = failed
        failedPreparing.phase = .preparingDispatch
        failedPreparing.task = nil
        fixture.session.oversight.pendingAutoWake = failedPreparing
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: failedClaim.dispatchID
        ))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: failedClaim.dispatchID
        )

        let successor = Self.attentionRequest(1)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0, 1],
            attentionRequests: [failedAttention, successor]
        )
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "a new exact occurrence may re-arm an older failed occurrence"
        )
        reserved.task?.cancel()
        XCTAssertEqual(
            reserved.requiredAttentionOccurrence,
            successor.occurrence,
            "the newly admitting occurrence, not the older pending failure, owns the bypass"
        )

        let context = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptContext(
            for: fixture.session
        ))
        let incompleteClaim = try XCTUnwrap(
            fixture.viewModel.agentSessionLinkPromptClaimStore.claim(
                dispatchID: .autoWake(wakeID: reserved.wakeID),
                epoch: context.epoch,
                inventory: context.inventory,
                passiveNotices: context.passiveNotices,
                render: { _ in
                    AgentSessionLinkPromptRenderResult(
                        fragment: "[only the failed occurrence fit]",
                        passiveBatch: .init(
                            entries: [],
                            attentionRequests: [failedAttention],
                            overflowProducedThrough: 0,
                            includesUnattributedOverflow: false
                        )
                    )
                }
            )
        )
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: incompleteClaim.dispatchID
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testNewPurposefulAttentionIgnoresRoutineSelectionWhenRearmingOlderFailure() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let failedAttention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            attentionRequests: [failedAttention]
        )
        let failed = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        failed.task?.cancel()
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: failed.observerEndpoint,
            reason: .settingDisabled
        )
        fixture.session.oversight.suppressWake(failed.wakeFingerprint, producerWakeID: UUID())

        fixture.session.oversight.autoWakeOnUpdates = false
        let successor = Self.attentionRequest(1)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0],
            attentionRequests: [failedAttention, successor]
        )

        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "a new purposeful occurrence may re-arm an older failure despite routine deselection"
        )
        reserved.task?.cancel()
        XCTAssertEqual(
            reserved.requiredAttentionOccurrence,
            successor.occurrence,
            "the newly admitting exact occurrence owns the routine-policy bypass"
        )
    }

    func testAttentionSuppressionDoesNotChangeTheMutableStatusAcquisitionRace() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let failedStatus = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        failedStatus.task?.cancel()
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: failedStatus.observerEndpoint,
            reason: .settingDisabled
        )
        fixture.session.oversight.suppressWake(failedStatus.wakeFingerprint, producerWakeID: UUID())

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertNil(reserved.requiredAttentionOccurrence)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 3)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
    }

    func testPurposefulAttentionBypassesOnlyItsExactLaneSnooze() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertAttentionBypassesOnlyExactSnooze(reason)
        }
    }

    func testPurposefulAttentionIgnoresRoutineSelectionThroughPhysicalAcquisition() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertAttentionSelectionBypassThroughAcquisition(reason)
        }
    }

    func testPurposefulOverseerMessageBypassesRoutineSelectionAndObeysComputerUseAndExactFence() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let sampleAttention = Self.attentionRequest(0)
        let ref = sampleAttention.reference
        let targetEp = sampleAttention.targetEndpoint
        let message1 = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 1),
            sourceEndpoint: targetEp,
            observerEndpoint: endpoint,
            queuedAt: Date(timeIntervalSince1970: 1_700_000_000),
            body: "Ready for review"
        )
        let lanes = [
            AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                reference: ref,
                targetEndpoint: targetEp,
                targetSessionID: targetEp.sessionID,
                isEffectivelySelected: false
            )
        ]
        let snap1 = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 1,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [message1],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: lanes
        )

        // Master Auto-wake OFF and lane unselected: admit the exact purposeful message.
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snap1, to: endpoint)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        XCTAssertEqual(reserved.requiredOverseerMessageOccurrence, message1.occurrence)

        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(claim.overseerMessage?.occurrence, message1.occurrence)
        XCTAssertTrue(claim.fragment.contains("Ready for review"))

        var preparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        // 3. Computer Use armed before physical acquisition -> refuses acquisition and clears wake
        fixture.session.codexComputerUseArmingRequestID = UUID()
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        fixture.session.codexComputerUseArmingRequestID = nil

        // 4. Newer unrendered message (occurrence 2) never justifies an active older claim (occurrence 1)
        let snap1Retry = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 2,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [message1],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: lanes
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snap1Retry, to: endpoint)
        let fenceReserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        fenceReserved.task?.cancel()
        XCTAssertEqual(fenceReserved.requiredOverseerMessageOccurrence, message1.occurrence)
        let fenceClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: fenceReserved.wakeID)
        ))
        var fencePreparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        fencePreparing.phase = .preparingDispatch
        fencePreparing.task = nil
        fixture.session.oversight.pendingAutoWake = fencePreparing

        let message2 = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 2),
            sourceEndpoint: targetEp,
            observerEndpoint: endpoint,
            queuedAt: Date(timeIntervalSince1970: 1_700_000_020),
            body: "Newer message"
        )
        let snap2 = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: Self.laneQueueEpoch,
            queueRevision: 3,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [message2],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: lanes
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snap2, to: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, fenceReserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
        let originalWakeID = fenceReserved.wakeID
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: fenceClaim.dispatchID
        ), "newer unrendered message must never justify older claim")

        // 5. Refusing the stale claim drains the owed reevaluation for snap2 and admits a fresh wake for occurrence 2
        let reReserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reReserved.task?.cancel()
        XCTAssertNotEqual(reReserved.wakeID, originalWakeID, "drained reevaluation must reserve a distinct wake identity")
        XCTAssertEqual(reReserved.requiredOverseerMessageOccurrence, message2.occurrence)
        let reClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reReserved.wakeID)
        ))
        XCTAssertEqual(reClaim.dispatchID, .autoWake(wakeID: reReserved.wakeID))
        XCTAssertEqual(reClaim.overseerMessage?.occurrence, message2.occurrence)
        XCTAssertTrue(reClaim.fragment.contains("Newer message"))
        var rePreparing = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        rePreparing.phase = .preparingDispatch
        rePreparing.task = nil
        fixture.session.oversight.pendingAutoWake = rePreparing
        let runtime = fixture.viewModel.linkExecutionRuntime
        runtime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        let proof = await runtime.agentSessionLinkProveProviderInput(for: fixture.session, claim: reClaim)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: reClaim.dispatchID))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.attemptedFingerprint?.overseerMessageOccurrences, [])
        let released = runtime.agentSessionLinkHandoffProviderInput(
            for: fixture.session, dispatchID: reClaim.dispatchID, claim: reClaim, proof: proof
        )
        XCTAssertEqual(released.claim?.overseerMessage?.occurrence, message2.occurrence)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reReserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.attemptedFingerprint?.overseerMessageOccurrences, [message2.occurrence])
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
            for: fixture.session,
            dispatchID: reClaim.dispatchID
        )
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint?.overseerMessageOccurrences, [message2.occurrence])
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snap2, to: endpoint)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "the same failed occurrence must not re-arm")
    }

    func testTwoFailedOverseerMessagesCannotRearmEachOther() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.runState = .running
        let runtime = fixture.viewModel.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let peers = [Self.attentionRequest(0), Self.attentionRequest(1)]
        let messages = peers.enumerated().map { index, peer in
            AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
                occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: peer.reference, messageSequence: UInt64(index + 1)),
                sourceEndpoint: peer.targetEndpoint, observerEndpoint: endpoint,
                queuedAt: Date(timeIntervalSince1970: TimeInterval(index)), body: "Message \(index)"
            )
        }
        let lanes = peers.map { peer in
            AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                reference: peer.reference, targetEndpoint: peer.targetEndpoint,
                targetSessionID: peer.targetSessionID, isEffectivelySelected: false
            )
        }
        func publish(_ revision: UInt64, pending: [AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage]) {
            runtime.agentSessionLinkPublishPassiveStatusNotices(.init(
                observerEndpoint: endpoint, queueEpoch: Self.laneQueueEpoch, queueRevision: revision,
                linkSetRevision: 1, isEnabled: true, isDeliverable: true,
                entries: [], attentionRequests: [], overseerMessages: pending,
                unacknowledgedOverflowCount: 0, overflowProduced: 0, autoWakeLanes: lanes
            ), to: endpoint)
        }
        runtime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        func failAfterHandoff(_ message: AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage) async throws {
            let attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            if !attempt.isManual { XCTAssertEqual(attempt.requiredOverseerMessageOccurrence, message.occurrence) }
            let claim = try reservePendingWake(fixture)
            let proof = await runtime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)
            XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
            let released = runtime.agentSessionLinkHandoffProviderInput(
                for: fixture.session, dispatchID: claim.dispatchID, claim: claim, proof: proof
            )
            XCTAssertFalse(released.mustAbortDispatch)
            XCTAssertEqual(released.claim?.overseerMessage?.occurrence, message.occurrence)
            runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        }
        for (index, message) in messages.enumerated() {
            publish(UInt64(index + 1), pending: messages)
            try await failAfterHandoff(message)
        }
        publish(3, pending: messages)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "Neither still-pending failed occurrence may re-arm")
        fixture.session.runState = .idle
        XCTAssertEqual(runtime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        XCTAssertTrue(try XCTUnwrap(fixture.session.oversight.pendingAutoWake).isManual)
        try await failAfterHandoff(messages[0])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(fixture.session.oversight.suppressedOverseerMessageOccurrences, Set(messages.map(\.occurrence)))

        // Re-enabling routine wakes clears only the structural failure, not pending message failures.
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(true, for: endpoint))
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
        publish(4, pending: messages)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        publish(5, pending: [messages[1]])
        XCTAssertEqual(fixture.session.oversight.suppressedOverseerMessageOccurrences, [messages[1].occurrence])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testOverseerMessageReleaseRechecksRevocationDuringReadBeforeInventoryRefresh() async throws {
        for revoke in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            let session = fixture.session
            session.runState = .running
            let runtime = fixture.viewModel.linkExecutionRuntime
            let observer = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            let source = Self.laneTargetEndpoint(0)
            let authority = DomainAgentSessionLinkAuthority(identity: .init(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: .distantPast
            ))
            let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
            let observation = DomainAgentSessionObservationSnapshot(
                sessionID: source.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true, pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: .distantPast
            )
            guard case let .reserved(reservation, _) = await authority.reserveLink(
                observer: observer, target: source, capabilities: [.poll, .read]
            ), case let .activated(activation) = await authority.activateLink(
                reservation: reservation, initialSnapshot: observation, sourcePublicationSequence: 1
            ) else { return XCTFail("Expected an exact link without Manage") }
            let ref = DomainAgentSessionLinkReference(linkID: activation.grant.id, generation: activation.grant.generation)
            let inventory = AgentSessionLinkPromptInventory(
                observerSessionID: observer.sessionID, linkSetRevision: 1,
                items: [.init(targetSessionID: source.sessionID, displayName: "Worker", capabilityNames: ["poll", "read"], reference: ref)]
            )
            runtime.agentSessionLinkPublishPromptInventory(inventory, to: observer)
            var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer)
            func sample(_ status: AgentSessionLinkPassiveStatusNotices.Status) -> AgentSessionLinkPassiveStatusNotices.Sample {
                .init(reference: ref, targetEndpoint: source, targetSessionID: source.sessionID, displayName: "Worker", status: status)
            }
            notices.enable(samples: [sample(.running)], linkSetRevision: 1)
            var index = AgentSessionLinkRetainedLocalInputIndex()
            notices.reconcileLocalInputSources([.init(reference: ref, target: source, snapshot: index.snapshot)])
            index.settle(.user("Local correction", sequenceIndex: 1, userInputOrigin: .localComposer), at: 1)
            notices.reconcile(samples: [sample(.idle)], linkSetRevision: 1, deliverable: true)
            let offer = try XCTUnwrap(notices.localInputOffer(for: .init(reference: ref, target: source, snapshot: index.snapshot)))
            XCTAssertEqual(notices.enqueueOverseerMessage(
                reference: ref, sourceEndpoint: source, linkSetRevision: 1, body: "Exact private update"
            ), .accepted)
            runtime.agentSessionLinkPublishPassiveStatusNotices(notices.snapshot, to: observer)
            runtime.test_agentSessionLinkLocalInputDecoration = { AgentSessionLinkPrompts.decorateLocalInputs($0, offers: [offer]) }
            runtime.test_agentSessionLinkOverseerMessageProof = { message in
                await bridge.proveOverseerMessageLinkActive(
                    observer: message.observerEndpoint, reference: message.reference, source: message.sourceEndpoint
                )
            }
            let gate = TestReleaseFence(name: "Outstanding Read after exact overseer proof")
            runtime.test_agentSessionLinkLocalInputReadProof = { _ in
                await gate.enterAndWait()
                let readable = await authority.validateReadDisclosures([.init(observer: observer, target: source, reference: ref)])
                XCTAssertEqual(readable, !revoke)
                return readable
            }
            let id = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
            let claim = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: session, dispatchID: id))
            XCTAssertTrue(claim.managedMetadataRequirements.isEmpty)
            XCTAssertNotNil(claim.localInput)
            let message = try XCTUnwrap(claim.overseerMessage)
            XCTAssertEqual(message.reference, ref)
            XCTAssertEqual(message.sourceEndpoint, source)
            XCTAssertEqual(message.observerEndpoint, observer)
            XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: id))
            let proving = Task { @MainActor in await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim) }
            defer {
                gate.release()
                proving.cancel()
            }
            guard await gate.waitUntilEntered() else { return XCTFail("Read proof never suspended") }
            if revoke {
                guard case .revoked = await authority.revoke(linkID: ref.linkID, generation: ref.generation, reason: .userRequested)
                else { return XCTFail("Expected revocation before projection reconciliation") }
            }
            gate.release()
            let proof = await proving.value
            XCTAssertEqual(runtime.agentSessionLinkEffectivePromptInventory(for: session), inventory)
            let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: id, claim: claim, proof: proof)
            XCTAssertFalse(released.mustAbortDispatch)
            XCTAssertEqual(released.fragment?.contains("Exact private update"), !revoke)
            XCTAssertEqual(released.claim?.overseerMessage, revoke ? nil : message)
            XCTAssertEqual(released.claim?.passive?.receipt.deliveredOverseerMessageOccurrences, revoke ? [] : [message.occurrence])
            guard !revoke else { continue }

            // Moving the grant lookup after Read is insufficient: an accepted replay can also
            // lose its grant after proof, without any visible change in the local inventory.
            let accepted = try XCTUnwrap(released.claim).baselineOnly
            runtime.agentSessionLinkPromptClaimStore.accept(accepted)
            let replayProof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: accepted)
            func replay() -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext {
                runtime.agentSessionLinkHandoffAcceptedReplay(
                    for: session, claim: accepted, proof: replayProof, requiresLaneBatch: false
                )
            }
            XCTAssertEqual(replay().claim?.overseerMessage, message)
            guard case .revoked = await authority.revoke(linkID: ref.linkID, generation: ref.generation, reason: .userRequested)
            else { return XCTFail("Expected revocation after replay proof") }
            let withdrawn = replay()
            XCTAssertFalse(withdrawn.mustAbortDispatch)
            XCTAssertNil(withdrawn.claim?.overseerMessage)
            XCTAssertEqual(withdrawn.fragment?.contains("Exact private update"), false)
            XCTAssertEqual(withdrawn.claim?.passive?.receipt.deliveredOverseerMessageOccurrences, [])
        }
    }
}
