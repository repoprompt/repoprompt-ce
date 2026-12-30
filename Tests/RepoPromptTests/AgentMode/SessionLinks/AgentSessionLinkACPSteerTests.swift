import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

@MainActor
final class AgentSessionLinkACPSteerTests: XCTestCase {
    private struct Fixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let controller: ACPAgentSessionController
        let provider: AgentSessionLinkCapturingACPProvider
        let directory: URL
        let promptGate: AgentSessionLinkACPResponseGate?
    }

    private var fixtures: [Fixture] = []

    override func tearDown() async throws {
        for fixture in fixtures {
            await fixture.controller.shutdown()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        fixtures.removeAll()
        try await super.tearDown()
    }

    private func makeFixture(failPromptsContaining: String? = nil, holdPrompts: Bool = false, closeStdinOnNew: Bool = false) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManagedACPSteer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        var environment: [String: String] = [:]
        if closeStdinOnNew { environment["ACP_CLOSE_STDIN_ON_NEW"] = "1" }
        let promptGate = holdPrompts ? try AgentSessionLinkACPResponseGate(directory: directory) : nil
        if let promptGate {
            environment["ACP_HOLD_METHOD"] = "session/prompt"
            environment["ACP_RESPONSE_GATE"] = promptGate.path
        }
        if let failPromptsContaining {
            environment["ACP_FAIL_PROMPTS_CONTAINING"] = failPromptsContaining
        }
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode, commandPath: script.path, environment: environment
        )
        let request = ACPRunRequest(
            agentKind: .openCode, modelString: nil, workspacePath: directory.path,
            resumeSessionID: nil, attachments: [], taskLabelKind: nil
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
        _ = try await controller.bootstrap()

        let tabID = UUID()
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys, loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        await prompt.awaitInitialModelRefreshCompletion()
        api.isOpenCodeConnected = true // The fixture's real ACP process has already bootstrapped.
        let manager = WorkspaceManagerViewModel(
            fileManager: files, promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "ACP steer target", repoPaths: [], ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)], activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: directory.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: prompt,
            testWorkspaceManager: manager
        )
        viewModel.test_initializeRunService(
            mcpServerEnabler: { true },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            expectedPIDPolicyArmer: { _ in true }
        )
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            directory.appendingPathComponent("\(UUID().uuidString).json")
        }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .openCode
        session.hasLoadedPersistedState = true
        // Steering starts from an existing restored session with a live run, not an unfinished allocation.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? session : nil,
            "The restored fixture must admit operations before waiting on provider gates"
        )
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "ACP steer target", isWindowClosing: false
        ))
        session.providerSessionID = "monitor-acp-session"
        session.acpController = controller
        session.runState = .running
        session.installRunID(UUID())
        let ownership = session.beginRunAttempt(source: "managed-acp-steer-test")
        session.acpSteeringAttemptLedger = AgentACPSteeringAttemptLedger(
            ownership: ownership,
            initiallyReady: true
        )
        session.acpWorkspaceAdmission = .init(
            input: .init(fallbackWorkspacePath: directory.path), ownership: ownership,
            session: session
        )
        let fixture = Fixture(
            viewModel: viewModel, manager: manager, session: session, candidate: candidate,
            controller: controller, provider: provider, directory: directory, promptGate: promptGate
        )
        fixtures.append(fixture)
        return fixture
    }

    private static let observer = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
        persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
    )

    private static let liveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false
    )

    private func request(_ text: String) -> AgentSessionLinkSendRequest {
        AgentSessionLinkSendRequest(
            linkID: UUID(), linkGeneration: 1, observerEndpoint: Self.observer,
            observerDisplayName: "Overseer", message: text, workflow: nil
        )
    }

    private func steer(_ fixture: Fixture, request: AgentSessionLinkSendRequest) async
        -> AgentSessionLinkSendTransactionOutcome
    {
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSteer(
            to: fixture.candidate, request: request,
            liveness: { Self.liveness }, commitAuthorization: { .committed }
        )
    }

    private func mixedSteeringBatch(
        _ fixture: Fixture,
        localDraft: String = "typed local draft",
        tags: [AgentTaggedFileAttachment] = [],
        localRowID: UUID? = nil
    ) -> ([AgentModeViewModel.TabSession.ACPSteeringInstruction], AgentSessionLinkManagedSteerSink) {
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text",
            attachments: [], taggedFileAttachments: tags, draftText: localDraft,
            optimisticUserItemID: localRowID, createdAt: Date()
        )
        let message = request("managed scheduled direction")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        return ([local, managed], sink)
    }

    private func localSteeringInstruction(_ fixture: Fixture, draft: String, providerText: String? = nil) -> AgentModeViewModel.TabSession.ACPSteeringInstruction {
        let row = AgentChatItem.user(draft, sequenceIndex: fixture.session.nextSequenceIndex)
        fixture.session.appendItem(row)
        return .init(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: providerText ?? "provider: " + draft,
            attachments: [], taggedFileAttachments: [], draftText: draft,
            optimisticUserItemID: row.id, createdAt: Date()
        )
    }

    private func stopBeforeScheduledACPStart(_ fixture: Fixture) async throws {
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness },
            commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
    }

    func testParkedNoteRefusalAfterAcquisitionDoesNotSuppressUnsentWakeMessage() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let service = fixture.viewModel.test_initializeRunService()
        let runtime = fixture.viewModel.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: session.tabID)
        let peer = Self.observer
        let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        runtime.agentSessionLinkPublishPromptInventory(.init(
            observerSessionID: endpoint.sessionID, linkSetRevision: 1,
            items: [.init(targetSessionID: peer.sessionID, displayName: "Worker", capabilityNames: ["poll"], reference: reference)]
        ), to: endpoint)
        var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
        reducer.setAutoWakeLanes([.init(reference: reference, targetEndpoint: peer, targetSessionID: peer.sessionID, isEffectivelySelected: false)])
        reducer.enable(samples: [.init(
            reference: reference, targetEndpoint: peer, targetSessionID: peer.sessionID, displayName: "Worker", status: .idle
        )], linkSetRevision: 1)
        XCTAssertEqual(reducer.enqueueOverseerMessage(
            reference: reference, sourceEndpoint: peer, linkSetRevision: 1, body: "Still awaiting handoff"
        ), .accepted)
        let snapshot = reducer.snapshot
        let message = try XCTUnwrap(snapshot.overseerMessages.first)
        let owner = try AgentSelfCompactOwner(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID)
        )
        var state = AgentSelfCompactState()
        _ = state.reserve(note: "continue safely", idempotencyKey: "parked-wake", maximumNoteUTF8Bytes: 1024, owner: owner)
        state.active?.compactTurnSucceeded = true
        state.active?.phase = .parked
        session.selfCompactState = state
        session.selfCompactVerifiedWakeRequestID = try XCTUnwrap(state.active?.id)

        // Let the real ACP carry pass preparation, then refuse it at the final note-owner check.
        var refused = false
        session.selfCompactNoteOwnerIsCurrent = { [weak session] in
            guard session?.oversight.pendingAutoWake?.phase == .dispatching else { return true }
            refused = true
            return false
        }
        defer { session.selfCompactNoteOwnerIsCurrent = nil }
        runtime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        let wake = try XCTUnwrap(session.oversight.pendingAutoWake)
        wake.task?.cancel()
        XCTAssertNotNil(runtime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: wake.wakeID, endpoint: endpoint))
        let sent = await service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: "Wake", attachments: [],
            targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            targetController: fixture.controller
        )
        XCTAssertTrue(refused)
        XCTAssertFalse(sent)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(session.oversight.suppressedWakeFingerprint?.overseerMessageOccurrences, [])
        XCTAssertFalse(session.oversight.suppressedOverseerMessageOccurrences.contains(message.occurrence))
        runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        XCTAssertEqual(session.oversight.pendingAutoWake?.requiredOverseerMessageOccurrence, message.occurrence)
        runtime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
    }

    func testActiveACPRefusesMissingOrPreviousAttemptWorkspaceWithoutProviderWrite() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let service = fixture.viewModel.test_initializeRunService()
        let admitted = try XCTUnwrap(session.acpWorkspaceAdmission)
        let before = fixture.provider.promptedMessages.count
        session.acpWorkspaceAdmission = nil
        let missing = await service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: "must not reach provider", attachments: [],
            targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            targetController: fixture.controller
        )
        XCTAssertFalse(missing)
        XCTAssertEqual(fixture.provider.promptedMessages.count, before)
        session.acpWorkspaceAdmission = admitted
        session.beginRunAttempt(source: "successor must admit its own workspace")
        let successor = session.activeRunOwnership
        let stale = await service.submitActiveACPPromptIfSupported(
            session: session, messageForRun: "must not reuse old workspace", attachments: [],
            targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            targetController: fixture.controller
        )
        XCTAssertFalse(stale)
        XCTAssertEqual(session.activeRunOwnership, successor)
        XCTAssertEqual(session.runState, .running, "Refusal must not terminalize the successor")
        XCTAssertEqual(fixture.provider.promptedMessages.count, before)
    }

    func testManagedResourceRevocationDuringAugmentationDoesNotDemoteTheLocalSibling() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let service = fixture.viewModel.test_initializeRunService()
        fixture.viewModel.storeDraftText(for: session.tabID, "private composer")
        var resourcesAreCurrent = true
        let (originalBatch, sink) = mixedSteeringBatch(fixture)
        var batch = originalBatch
        batch[1].runtimeInputAdmission = .init(isCurrent: { resourcesAreCurrent }, ownsCleanup: { true })
        session.pendingACPSteeringInstructions = batch
        session.pendingNonCodexUserInputTokenQueue = [11, 17]
        fixture.viewModel.test_afterProviderInputAugmentation = { resourcesAreCurrent = false }
        defer { fixture.viewModel.test_afterProviderInputAugmentation = nil }

        let accepted = await service.submitQueuedACPSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await session.acpSteeringFlushTask?.value
        let outcome = await sink.awaitOutcome(timeoutSeconds: 1)

        guard case .notAccepted = outcome else { return XCTFail("The stale managed entry was not withdrawn: \(outcome)") }
        XCTAssertEqual(fixture.provider.promptedMessages.count, 1)
        XCTAssertTrue(fixture.provider.promptedMessages[0].userMessage.contains("local provider text"))
        XCTAssertFalse(fixture.provider.promptedMessages[0].userMessage.contains("managed scheduled direction"))
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.isEmpty, "A stale managed sibling must not turn healthy local steering into a follow-up")
        XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: session.tabID), "private composer")
    }

    func testMissingWorkspaceAdmissionRequeuesMixedBatchWithoutLosingReceiptOrLocalDraft() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let owner = session.activeRunOwnership
        let before = fixture.provider.promptedMessages.count
        session.acpWorkspaceAdmission = nil
        session.pendingACPSteeringInstructions.append(.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "local provider direction",
            attachments: [], taggedFileAttachments: [], draftText: "local draft",
            optimisticUserItemID: nil, createdAt: Date()
        ))
        let outcome = await steer(fixture, request: request("managed direction"))
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected queued receipt: \(outcome)") }
        await session.acpSteeringFlushTask?.value
        XCTAssertEqual(delivery.deliveryState, .queuedFollowUp)
        XCTAssertEqual(fixture.provider.promptedMessages.count, before)
        XCTAssertEqual(session.activeRunOwnership, owner)
        XCTAssertEqual(session.runState, .running)
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.contains { $0.providerText.contains("managed direction") })
        XCTAssertTrue(session.pendingInstructions.contains { $0.providerText.contains("local provider direction") && $0.localDraftText == "local draft" })
    }

    func testRunningACPManagedSteerDeliversFramedPrompt() async throws {
        let fixture = try await makeFixture()
        let message = request("Keep the parser fix & skip the rest.")
        let outcome = await steer(fixture, request: message)
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected delivery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .providerPromptWritten)
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        XCTAssertTrue(fixture.provider.promptedMessages.last?.userMessage.contains(envelope) == true)
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.id == delivery.targetItemID }))
        XCTAssertEqual(row.text, message.message)
        XCTAssertEqual(row.dispatchedProviderText, envelope)
        XCTAssertEqual(row.crossSessionAttribution, message.attribution)
    }

    func testOpenCodeSteerWithBrokenPipeRequeuesAndRetainsPendingHandoff() async throws {
        let fixture = try await makeFixture(closeStdinOnNew: true)
        let handoff = "<forked_session>Retained OpenCode continuity</forked_session>"
        fixture.session.pendingHandoff = .init(payload: handoff, createdAt: Date())
        let message = request("Follow up after the pipe failure")

        let outcome = await steer(fixture, request: message)

        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected follow-up recovery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .queuedFollowUp)
        XCTAssertEqual(fixture.session.pendingInstructions.count(where: { $0.providerText.contains(message.message) }), 1)
        XCTAssertTrue(fixture.provider.promptedMessages.last?.userMessage.contains(handoff) == true)
        XCTAssertEqual(fixture.session.pendingHandoff.payload, handoff)
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
    }

    func testWrittenACPPromptReceiptSurvivesProviderErrorWithoutReplay() async throws {
        let fixture = try await makeFixture(failPromptsContaining: "REFUSE_THIS_STEER")
        let message = request("REFUSE_THIS_STEER")
        let outcome = await steer(fixture, request: message)
        guard case let .delivered(receipt) = outcome else { return XCTFail("Expected the physical write receipt") }
        XCTAssertEqual(receipt.deliveryState, .providerPromptWritten)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.items.contains { $0.text == message.message })
    }

    func testPromptResponseKeepsNextSteerPendingUntilTerminalConsumption() async throws {
        // This fixture leaves the controller's event stream unconsumed. Join the
        // response task first so the app still shows a running attempt in both cases.
        for failed in [true, false] {
            let fixture = try await makeFixture(failPromptsContaining: failed ? "Written B" : nil)
            let session = fixture.session
            let service = fixture.viewModel.runService
            let ownership = try XCTUnwrap(session.activeRunOwnership)
            let outcome = await steer(fixture, request: request("Written B"))
            guard case let .delivered(receipt) = outcome else { return XCTFail("Missing B write receipt") }
            XCTAssertEqual(receipt.deliveryState, .providerPromptWritten)
            await session.acpSteeringFlushTask?.value
            XCTAssertEqual(session.runState, .running)
            let ledger = try XCTUnwrap(session.acpSteeringAttemptLedger)
            XCTAssertFalse(ledger.isReady)
            XCTAssertNil(ledger.inFlight)

            let (batch, sink) = mixedSteeringBatch(fixture)
            let next = try XCTUnwrap(batch.last)
            let nextID = try XCTUnwrap(next.managed?.attributedItemID)
            session.pendingACPSteeringInstructions = [next]
            session.pendingNonCodexUserInputTokenQueue = [7]
            let retained = await service.submitQueuedACPSteeringIfSupported(session: session)
            XCTAssertTrue(retained)
            XCTAssertNil(session.acpSteeringFlushTask, "No new prompt can race the terminal event")
            XCTAssertNil(sink.outcome)
            XCTAssertTrue(session.pendingInstructions.isEmpty)

            service.settleACPSteeringForTerminal(
                session: session, ownership: ownership, controller: fixture.controller,
                terminalState: failed ? .failed : .completed
            )
            XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
            XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            XCTAssertTrue(session.items.contains { $0.id == receipt.targetItemID })
            XCTAssertEqual(fixture.provider.promptedMessages.count, 1)
            if failed {
                guard case .notAccepted = sink.outcome else { return XCTFail("Failed turn must withdraw the next steer") }
                XCTAssertFalse(session.items.contains { $0.id == nextID })
                XCTAssertTrue(session.pendingInstructions.isEmpty)
            } else {
                XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
                XCTAssertEqual(session.pendingInstructions.map(\.providerText), [next.providerText])
            }
        }
    }

    func testMixedLocalAndManagedBatchSettlesManagedOnly() async throws {
        let fixture = try await makeFixture()
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local direction",
            attachments: [], taggedFileAttachments: [], draftText: "local direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        fixture.session.pendingACPSteeringInstructions.append(local)
        let outcome = await steer(fixture, request: request("managed direction"))
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected delivery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .providerPromptWritten)
        let sent = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(sent.contains("local direction"))
        XCTAssertTrue(sent.contains("managed direction"))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
    }

    func testStaleRunRequeuesManagedSteerExactlyOnce() async throws {
        let fixture = try await makeFixture()
        let message = request("direction for the original run")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let sink = AgentSessionLinkManagedSteerSink()
        XCTAssertTrue(fixture.viewModel.submitAgentSessionLinkManagedSteer(
            tabID: fixture.session.tabID,
            session: fixture.session,
            displayText: message.message,
            turn: AgentSessionLinkManagedTurn(
                candidate: fixture.candidate, providerText: envelope,
                attribution: message.attribution, sink: sink
            ),
            route: .acpQueued
        ))
        fixture.session.installRunID(UUID())
        let settled = await sink.awaitOutcome(timeoutSeconds: 2)
        XCTAssertEqual(settled, .delivered(.queuedFollowUp))
        sink.resolve(.notAccepted(message: "late duplicate"))
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertEqual(fixture.session.pendingInstructions.first?.providerText, envelope)
    }

    func testACPTextFollowUpCannotConsumeOrReplayUnsentLocalTags() async throws {
        let fixture = try await makeFixture()
        let tag = AgentTaggedFileAttachment(relativePath: "Keep.swift", displayName: "Keep.swift")
        let session = fixture.session
        let row = AgentChatItem.user("typed local draft", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let (batch, sink) = mixedSteeringBatch(fixture, tags: [tag], localRowID: row.id)
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            batch, session: session, stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        let queued = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertTrue(queued.providerText.contains("managed scheduled direction"))
        XCTAssertFalse(queued.providerText.contains("local provider text"))
        XCTAssertNil(queued.localDraftText)
        XCTAssertTrue(queued.followUpTags.isEmpty)
        XCTAssertTrue(queued.followUpAttachments.isEmpty)
        XCTAssertFalse(session.items.contains { $0.id == row.id })
        let managedID = try XCTUnwrap(batch.last?.managed?.attributedItemID)
        XCTAssertTrue(session.items.contains { $0.id == managedID })
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: session.tabID), "typed local draft")
        await fixture.viewModel.cancelAgentRun(tabID: session.tabID)
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: session.tabID), "typed local draft")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    func testActiveRunStopRestoresOnlyTypedLocalACPFollowUpDraft() async throws {
        let fixture = try await makeFixture()
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text",
            attachments: [], taggedFileAttachments: [], draftText: "local draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed direction")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            [local, managed], session: fixture.session,
            stopFence: AgentRunStartStopFence(session: fixture.session)
        )
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        let queued = try XCTUnwrap(fixture.session.pendingInstructions.first)
        XCTAssertTrue(queued.providerText.contains("local provider text"))
        XCTAssertTrue(queued.providerText.contains(envelope))
        XCTAssertEqual(queued.localDraftText, "local draft")

        XCTAssertEqual(fixture.session.runState, .running)
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID)
        let restored = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertEqual(restored, "local draft")
        XCTAssertFalse(restored.contains("managed direction"))
        XCTAssertFalse(restored.contains("local provider text"))
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testCompletedACPFallbackStopRestoresOnlyScheduledLocalDraft() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        XCTAssertTrue(fixture.session.acpController === fixture.controller)

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text",
            attachments: [], taggedFileAttachments: [], draftText: "typed local draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed scheduled direction")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            [local, managed], session: fixture.session,
            stopFence: AgentRunStartStopFence(session: fixture.session)
        )
        await entered.value()
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertNotNil(fixture.session.scheduledACPFollowUp)
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness },
            commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        release.finish(())
        await finished.value()
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains(message.message))
        XCTAssertFalse(draft.contains(envelope))
    }

    func testWindowCloseJoinsGatedFollowUpWithoutLaunchingAfterRetirement() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        let (batch, sink) = mixedSteeringBatch(fixture)
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            batch, session: fixture.session, stopFence: .init(session: fixture.session)
        )
        await entered.value()
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        let closing = AgentSessionLinkStopSignal<Void>()
        var closed = false
        let close = Task {
            closing.finish(())
            await fixture.viewModel.prepareForWindowClose()
            closed = true
        }
        // prepareForWindowClose fences its private scope before its first suspension.
        // This same-actor signal precedes the call without an intervening await.
        await closing.value()
        XCTAssertFalse(closed)
        release.finish(())
        await finished.value()
        await close.value
        XCTAssertTrue(closed)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains("managed scheduled direction"))
    }

    func testTerminalBarrierFollowUpStopRestoresTypedLocalDraft() async throws {
        let fixture = try await makeFixture()
        let (batch, sink) = mixedSteeringBatch(fixture)
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            batch, session: fixture.session,
            stopFence: AgentRunStartStopFence(session: fixture.session)
        )
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertEqual(fixture.session.pendingInstructions.first?.localDraftText, "typed local draft")

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }

        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session, supportsFollowUp: true)
        await entered.value()
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertNotNil(fixture.session.scheduledACPFollowUp)
        try await stopBeforeScheduledACPStart(fixture)
        release.finish(())
        await finished.value()

        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains("local provider text"))
        XCTAssertFalse(draft.contains("managed scheduled direction"))
    }

    func testViewModelCompletedFallbackStopRestoresTypedLocalDraft() async throws {
        let fixture = try await makeFixture()
        let (batch, sink) = mixedSteeringBatch(fixture)
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)

        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let finished = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            entered.finish(())
            await release.value()
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }

        let stopFence = AgentRunStartStopFence(session: fixture.session)
        for instruction in batch {
            fixture.viewModel.test_settleRejectedACPSteeringSubmission(
                id: instruction.id, session: fixture.session, stopFence: stopFence
            )
        }
        await entered.value()
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertEqual(fixture.session.scheduledACPFollowUp?.queuedInstructions.count, 1)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        try await stopBeforeScheduledACPStart(fixture)
        release.finish(())
        await finished.value()

        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertEqual(fixture.session.runState, .completed)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("typed local draft"))
        XCTAssertFalse(draft.contains("local provider text"))
        XCTAssertFalse(draft.contains("managed scheduled direction"))
    }

    func testFailedSuccessorStartLeavesRemainingSiblingWithdrawableByStop() async throws {
        let fixture = try await makeFixture(holdPrompts: true)
        let gate = try XCTUnwrap(fixture.promptGate)
        defer { gate.release(consumers: 2) }
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let originalFence = AgentRunStartStopFence(session: fixture.session)
        let batch = (1 ... 3).map { index in
            AgentModeViewModel.TabSession.ACPSteeringInstruction(
                id: UUID(), targetRunID: fixture.session.runID,
                targetRunAttemptID: fixture.session.activeRunAttemptID,
                providerText: "pre-Stop payload \(index)",
                attachments: [], taggedFileAttachments: [], draftText: "typed draft \(index)",
                optimisticUserItemID: nil, createdAt: Date()
            )
        }
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)
        let firstFinished = AgentSessionLinkStopSignal<Void>()
        var starts = 0
        var finishes = 0
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            starts += 1
            if starts == 2 {
                // B reaches the real provider-availability check and fails before a prompt.
                fixture.session.selectedAgent = .cursor
            }
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = {
            finishes += 1
            if finishes == 1 { firstFinished.finish(()) }
        }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        for instruction in batch {
            fixture.viewModel.test_settleRejectedACPSteeringSubmission(
                id: instruction.id, session: fixture.session, stopFence: originalFence
            )
        }
        XCTAssertEqual(fixture.session.scheduledACPFollowUp?.queuedInstructions.count, 2)
        await firstFinished.value()
        XCTAssertTrue(fixture.session.runState.isActive, "A must own a running turn before handoff")
        XCTAssertEqual(fixture.session.pendingInstructions.map(\.providerText), [
            "pre-Stop payload 2", "pre-Stop payload 3"
        ])
        XCTAssertTrue(fixture.session.pendingInstructions.allSatisfy { $0.stopFence == originalFence })

        // Active startup does not establish that A was sent. Observe the first wire
        // write before releasing A and the later post-Stop prompt.
        try await gate.waitUntilEntered()
        gate.release(consumers: 2)
        try await AsyncTestWait.waitUntil("the second scheduled start completed") { finishes >= 2 }
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertEqual(fixture.session.pendingInstructions.map(\.providerText), ["pre-Stop payload 3"])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "typed draft 2")
        let snapshot = AgentSessionLinkDeliveryReadiness.snapshot(
            session: fixture.session, endpointMatchesGrant: true, isClosing: false
        )
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .pendingStart)

        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness },
            commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        let recovered = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertEqual(recovered.components(separatedBy: "\n"), ["typed draft 3", "typed draft 2"])

        fixture.session.selectedAgent = .openCode
        await fixture.viewModel.startAgentRun(tabID: fixture.session.tabID, initialMessage: "fresh run after Stop")
        await fixture.session.agentTask?.value
        let prompted = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(prompted.contains("fresh run after Stop"))
        XCTAssertFalse(prompted.contains("pre-Stop payload 2"))
        XCTAssertFalse(prompted.contains("pre-Stop payload 3"))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), recovered)
    }

    func testFailedScheduledACPStartWithdrawsAllFallbacksBeforeStop() async throws {
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let terminalRevision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        let (mixed, sink) = mixedSteeringBatch(fixture, localDraft: "first typed draft")
        let secondLocal = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "second pre-Stop provider payload",
            attachments: [], taggedFileAttachments: [], draftText: "second typed draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let batch = mixed + [secondLocal]
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)

        let finished = AgentSessionLinkStopSignal<Void>()
        fixture.viewModel.test_beforeScheduledACPFollowUpStart = {
            // Cursor is deterministically unavailable in this fixture. Reject before any ACP call,
            // after all three typed fallbacks have been handed to the scheduled-start owner.
            fixture.session.selectedAgent = .cursor
        }
        fixture.viewModel.test_didFinishScheduledACPFollowUpStart = { finished.finish(()) }
        defer {
            fixture.viewModel.test_beforeScheduledACPFollowUpStart = nil
            fixture.viewModel.test_didFinishScheduledACPFollowUpStart = nil
        }
        let stopFence = AgentRunStartStopFence(session: fixture.session)
        for instruction in batch {
            fixture.viewModel.test_settleRejectedACPSteeringSubmission(
                id: instruction.id, session: fixture.session, stopFence: stopFence
            )
        }
        XCTAssertEqual(fixture.session.scheduledACPFollowUp?.queuedInstructions.count, 2)
        XCTAssertTrue(fixture.session.mcpFollowUpRunPending)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        await finished.value()

        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, terminalRevision)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        let recovered = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertEqual(recovered, "first typed draft\nsecond typed draft")
        XCTAssertFalse(recovered.contains("managed scheduled direction"))

        // Stop now sees a settled, non-running target. A later fresh run must not rediscover
        // the pre-Stop managed envelope or either local provider payload in a handoff queue.
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness },
            commitAuthorization: { .committed }
        )
        guard case let .settled(receipt) = stop else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), recovered)
        fixture.session.selectedAgent = .openCode
        await fixture.viewModel.startAgentRun(tabID: fixture.session.tabID, initialMessage: "fresh run after Stop")
        await fixture.session.agentTask?.value
        XCTAssertEqual(fixture.provider.promptedMessages.count, 1)
        let prompted = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(prompted.contains("fresh run after Stop"))
        XCTAssertFalse(prompted.contains("local provider text"))
        XCTAssertFalse(prompted.contains("second pre-Stop provider payload"))
        XCTAssertFalse(prompted.contains("managed scheduled direction"))
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testOldFlushResumingAfterStopCannotClearSuccessorSteering() async throws {
        let fixture = try await makeFixture()
        let oldRunID = try XCTUnwrap(fixture.session.runID)
        let oldAttemptID = try XCTUnwrap(fixture.session.activeRunAttemptID)
        let oldFence = AgentRunStartStopFence(session: fixture.session)
        // The old flush is held at MCP-idle wait while Stop invalidates its fence. A newly
        // accepted run queues its own steer before that old waiter resumes.
        fixture.session.stopState.invalidateScheduledStarts()
        let successor = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: UUID(), targetRunAttemptID: UUID(),
            providerText: "successor direction",
            attachments: [], taggedFileAttachments: [], draftText: "successor direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        fixture.session.pendingACPSteeringInstructions = [successor]
        fixture.viewModel.test_resumeStaleACPFlush(
            session: fixture.session, runID: oldRunID,
            runAttemptID: oldAttemptID, stopFence: oldFence
        )
        XCTAssertEqual(fixture.session.pendingACPSteeringInstructions.map(\.id), [successor.id])
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testStoppedFlushRestoresOnlyDequeuedLocalACPDraft() async throws {
        let fixture = try await makeFixture()
        let oldFence = AgentRunStartStopFence(session: fixture.session)
        let tag = AgentTaggedFileAttachment(relativePath: "Local.swift", displayName: "Local.swift")
        let newer = AgentTaggedFileAttachment(relativePath: "New.swift", displayName: "New.swift")
        fixture.session.pendingTaggedFileAttachments = [newer]
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local direction",
            attachments: [], taggedFileAttachments: [tag], draftText: "local direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed direction")
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "managed direction",
            attachments: [], taggedFileAttachments: [.init(relativePath: "Managed.swift", displayName: "Managed.swift")], draftText: "",
            optimisticUserItemID: nil, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: UUID(),
                candidate: fixture.candidate, attribution: message.attribution
            )
        )
        fixture.session.stopState.invalidateScheduledStarts()
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            [local, managed], session: fixture.session, stopFence: oldFence
        )
        guard case .notAccepted = sink.outcome else { return XCTFail("managed steer must be refused") }
        let draft = fixture.viewModel.draftRuntime.text(for: fixture.session.tabID)
        XCTAssertTrue(draft.contains("local direction"))
        XCTAssertFalse(draft.contains("managed direction"))
        XCTAssertEqual(fixture.session.pendingTaggedFileAttachments, [tag, newer])
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testReacquiredACPWriterDoesNotInheritQueuedLocalFiles() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let vm = fixture.viewModel
        let command = try XCTUnwrap(vm.runtimeCommand(sessionID: XCTUnwrap(session.activeAgentSessionID)))
        let scope = command.writer.scope
        let service = try XCTUnwrap(scope.execution)
        let tag = AgentTaggedFileAttachment(relativePath: "Earlier.swift", displayName: "Earlier.swift")
        let row = AgentChatItem.user("earlier", taggedFileAttachments: [tag], sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        session.isMCPInstructionDispatchInProgress = true
        defer { session.isMCPInstructionDispatchInProgress = false }
        XCTAssertTrue(vm.linkExecutionRuntime.submitActiveProviderSteering(
            .acpPrompt, session: session, wrappedText: row.text, attachmentsToSend: [], taggedFilesToSend: [tag],
            trimmedText: row.text, userItem: row, originatingCommand: command
        ))
        let pending = try XCTUnwrap(session.pendingACPSteeringInstructions.first)
        let admission = try XCTUnwrap(pending.runtimeInputAdmission)
        XCTAssertTrue(admission.isCurrent())
        var members = scope.sessions
        members.removeValue(forKey: session.tabID)
        scope.replaceSessions(members)
        members[session.tabID] = session
        scope.replaceSessions(members)
        XCTAssertFalse(admission.ownsCleanup())
        session.draftText = "new writer"
        service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.draftText, "new writer")
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testAugmentationSuspensionCannotMutateReboundACPQueueOrComposer() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_afterProviderInputAugmentation = {
            entered.finish(())
            await release.value()
        }
        fixture.session.pendingNonCodexUserInputTokenQueue = [111]
        let message = request("stale managed direction")
        let steering = Task { await self.steer(fixture, request: message) }
        await entered.value()
        fixture.session.stopState.invalidateScheduledStarts()
        fixture.session.installPersistentSessionBinding(
            AgentPersistentSessionBindingIdentity(tabID: fixture.session.tabID, sessionID: UUID())
        )
        fixture.session.pendingNonCodexUserInputTokenQueue = [222]
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "replacement draft")
        release.finish(())
        let outcome = await steering.value
        guard case .blocked = outcome else { return XCTFail("stale steer must not be delivered") }
        XCTAssertEqual(fixture.session.pendingNonCodexUserInputTokenQueue, [222])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "replacement draft")
        XCTAssertTrue(
            fixture.session.items.contains(where: { $0.text == message.message }),
            "a stale flush must not remove a row from the rebound session"
        )
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        fixture.viewModel.test_afterProviderInputAugmentation = nil
    }

    func testCancelWipesManagedQueueWithoutRestoringItsDraft() async throws {
        let fixture = try await makeFixture()
        let message = request("managed queue entry")
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: message.observerSessionID, sourceName: message.observerDisplayName,
            linkID: message.linkID, linkGeneration: message.linkGeneration,
            message: message.message, framing: .management
        )
        let row = AgentChatItem.user(
            message.message, sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: message.attribution, dispatchedProviderText: envelope
        )
        fixture.session.appendItem(row)
        let sink = AgentSessionLinkManagedSteerSink()
        sink.noteAppended(itemID: row.id)
        fixture.session.pendingACPSteeringInstructions.append(.init(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: envelope,
            attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: row.id, createdAt: Date(),
            managed: .init(
                sink: sink, attributedItemID: row.id,
                candidate: fixture.candidate, attribution: message.attribution
            )
        ))
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID)
        guard case .notAccepted = sink.outcome else { return XCTFail("Queue wipe left a managed sink pending") }
        XCTAssertFalse(fixture.session.items.contains(where: { $0.id == row.id }))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
    }

    func testComposerAcceptanceAdvancesGenerationButManagedInputDoesNot() async throws {
        let fixture = try await makeFixture()
        let endpoint = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.session.tabID))
        let bridge = AgentSessionLinkRuntimeBridge.shared
        // This suite builds a synthetic window. Publish its live endpoint to the shared bridge
        // so ordinary stale-endpoint sweeps cannot retire the generation during provider awaits.
        let host = LiveWindowEndpointHost()
        host.register(fixture.viewModel, windowID: 1)
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        let before = bridge.captureWaitInput(for: endpoint)
        fixture.viewModel.test_beforeACPToolIdleWait = {
            XCTAssertGreaterThan(bridge.captureWaitInput(for: endpoint).generation, before.generation)
        }
        defer { fixture.viewModel.test_beforeACPToolIdleWait = nil }
        // Another MCP dispatch can be awaiting its acknowledgement; this is still local input.
        fixture.session.isMCPInstructionDispatchInProgress = true
        let submitted = fixture.viewModel.submitUserTurn(text: "accepted local input", tabID: fixture.session.tabID)
        fixture.session.isMCPInstructionDispatchInProgress = false
        guard case .submitted = submitted else { return XCTFail("Expected accepted composer input") }
        let after = bridge.captureWaitInput(for: endpoint)
        XCTAssertEqual(after.generation, before.generation + 1)
        let outcome = await steer(fixture, request: request("managed input"))
        guard case .delivered = outcome else { return XCTFail("Expected delivered managed input") }
        XCTAssertEqual(bridge.captureWaitInput(for: endpoint), after)
    }

    func testDeferredMCPInputDoesNotBecomeLocalAfterItsDispatchScopeEnds() async throws {
        let fixture = try await makeFixture()
        let endpoint = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.session.tabID))
        let bridge = AgentSessionLinkRuntimeBridge.shared
        // This suite builds a synthetic window. Publish its live endpoint to the shared bridge
        // so ordinary stale-endpoint sweeps cannot retire the generation during provider awaits.
        let host = LiveWindowEndpointHost()
        host.register(fixture.viewModel, windowID: 1)
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        let before = bridge.captureWaitInput(for: endpoint)
        try await fixture.viewModel.submitUserTurnAfterHydration(
            tabID: fixture.session.tabID,
            originalWriter: XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: XCTUnwrap(fixture.session.activeAgentSessionID))).writer,
            trimmedText: "deferred MCP input", attachmentsToSend: [], taggedFilesToSend: [],
            activeWorkflow: nil, stopFence: AgentRunStartStopFence(session: fixture.session),
            isLocalComposerInput: false
        )
        XCTAssertTrue(fixture.session.items.contains { $0.text == "deferred MCP input" })
        XCTAssertEqual(bridge.captureWaitInput(for: endpoint), before)
    }

    func testInputAcceptedDuringReleaseBarrierMustAlsoFinishBeforeDrain() async throws {
        let fixture = try await makeFixture()
        let first = AgentSessionLinkStopSignal<Void>()
        let second = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { first.finish(())
            second.finish(())
        }
        let firstTask = Task { await first.value() }
        fixture.session.observerWaitRelease = (fixture.session.runID, fixture.session.activeRunAttemptID, firstTask)
        var drained = false
        let drain = Task { @MainActor in
            try await fixture.session.awaitObserverWaitRelease(
                runID: fixture.session.runID!,
                runAttemptID: fixture.session.activeRunAttemptID
            )
            drained = true
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        let secondTask = Task { await second.value() }
        fixture.session.observerWaitRelease = (fixture.session.runID, fixture.session.activeRunAttemptID, secondTask)
        first.finish(())
        await firstTask.value
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(drained, "A newer accepted input still owns a pending barrier")
        second.finish(())
        try await drain.value
        XCTAssertTrue(drained)
    }

    func testAcceptedInputReleaseFinishesBeforeACPToolIdleDrain() async throws {
        let fixture = try await makeFixture()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        var releaseFinished = false
        let forwarding = Task { @MainActor in
            await release.value()
            releaseFinished = true
        }
        fixture.session.observerWaitRelease = (
            fixture.session.runID, fixture.session.activeRunAttemptID, forwarding
        )
        fixture.viewModel.test_beforeACPToolIdleWait = {
            XCTAssertTrue(releaseFinished, "Host idle drain must follow the accepted-input release barrier")
        }
        defer { fixture.viewModel.test_beforeACPToolIdleWait = nil }
        let steering = Task { await self.steer(fixture, request: self.request("ordered steer")) }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(releaseFinished)
        release.finish(())
        let outcome = await steering.value
        guard case .delivered = outcome else { return XCTFail("Expected accepted steering, got \(outcome)") }
    }

    func testUserStopRestoresQueuedLocalACPTextOnceInOrder() async throws {
        let fixture = try await makeFixture()
        let entered = expectation(description: "ACP flush waiting for tool idle")
        let withdrawn = expectation(description: "Stop withdrew queued work")
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeACPToolIdleWait = {
            entered.fulfill()
            await release.value()
        }
        fixture.viewModel.runService.testBeforeCancellationCommit = { _ in withdrawn.fulfill() }
        defer {
            fixture.viewModel.test_beforeACPToolIdleWait = nil
            fixture.viewModel.runService.testBeforeCancellationCommit = nil
        }
        let first = localSteeringInstruction(fixture, draft: "first local draft")
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "still typing")
        let second = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "second provider text",
            attachments: [], taggedFileAttachments: [], draftText: "second local draft",
            optimisticUserItemID: nil, createdAt: Date()
        )
        fixture.session.pendingACPSteeringInstructions = [first, second]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11, 22]
        let steering = Task { await self.steer(fixture, request: self.request("withdraw managed direction")) }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(fixture.session.pendingACPSteeringInstructions.count, 3)
        let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID) }
        await fulfillment(of: [withdrawn], timeout: 5)
        release.finish(())
        await stop.value
        fixture.viewModel.runService.testBeforeCancellationCommit = nil
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "first local draft\nsecond local draft\nstill typing")
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "first local draft\nsecond local draft\nstill typing")
    }

    func testUserStopRestoresDequeuedLocalACPTextWithoutManagedEnvelope() async throws {
        let fixture = try await makeFixture()
        let entered = expectation(description: "ACP batch dequeued for augmentation")
        let withdrawn = expectation(description: "Stop withdrew queued work")
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_afterProviderInputAugmentation = {
            entered.fulfill()
            await release.value()
        }
        fixture.viewModel.runService.testBeforeCancellationCommit = { _ in withdrawn.fulfill() }
        defer {
            fixture.viewModel.test_afterProviderInputAugmentation = nil
            fixture.viewModel.runService.testBeforeCancellationCommit = nil
        }
        let local = localSteeringInstruction(fixture, draft: "typed local draft")
        fixture.session.pendingACPSteeringInstructions = [local]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let steering = Task { await self.steer(fixture, request: self.request("withdraw dequeued managed direction")) }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID) }
        await fulfillment(of: [withdrawn], timeout: 5)
        release.finish(())
        await stop.value
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "typed local draft")
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testUserStopDoesNotReplayACPBatchWrittenBeforeTurnCompletion() async throws {
        let fixture = try await makeFixture(holdPrompts: true)
        let local = localSteeringInstruction(fixture, draft: "already handed to provider")
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "still typing")
        fixture.session.pendingACPSteeringInstructions = [local]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let message = request("in-flight managed direction")
        let receiptReady = expectation(description: "transport receipt before provider completion")
        let steering = Task {
            let outcome = await self.steer(fixture, request: message)
            receiptReady.fulfill()
            return outcome
        }
        try await XCTUnwrap(fixture.promptGate).waitUntilEntered()
        await fulfillment(of: [receiptReady], timeout: 3)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let managedRow = try XCTUnwrap(fixture.session.items.first { $0.text == message.message })
        await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID, completion: .terminalTeardownCompleted)
        let outcome = await steering.value
        guard case let .delivered(receipt) = outcome else { return XCTFail("Expected the physical write receipt") }
        XCTAssertEqual(receipt.deliveryState, .providerPromptWritten)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "still typing")
        XCTAssertTrue(fixture.session.items.contains { $0.id == local.optimisticUserItemID })
        XCTAssertTrue(fixture.session.items.contains { $0.id == managedRow.id })
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
    }

    func testACPControllerTeardownWithdrawsManagedSteerBeforeDequeue() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_beforeACPToolIdleWait = {
            entered.finish(())
            await release.value()
        }
        defer { fixture.viewModel.test_beforeACPToolIdleWait = nil }

        let message = request("queued before shutdown")
        let steering = Task { await self.steer(fixture, request: message) }
        await entered.value()
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.text == message.message }))
        XCTAssertNotNil(row.dispatchedProviderText)
        XCTAssertEqual(fixture.session.pendingACPSteeringInstructions.count, 1)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)

        await fixture.session.teardownACPControllerIfPresent()
        release.finish(())
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertFalse(fixture.session.items.contains(where: { $0.id == row.id }))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testControllerTeardownWithdrawsDequeuedManagedBatchDuringAugmentation() async throws {
        let fixture = try await makeFixture()
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { release.finish(()) }
        fixture.viewModel.test_afterProviderInputAugmentation = {
            entered.finish(())
            await release.value()
        }
        defer { fixture.viewModel.test_afterProviderInputAugmentation = nil }
        let message = request("managed direction during teardown")
        let steering = Task { await self.steer(fixture, request: message) }
        await entered.value()
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        let optimisticRow = try XCTUnwrap(fixture.session.items.first(where: { $0.text == message.message }))
        await fixture.session.teardownACPControllerIfPresent()
        release.finish(())
        let outcome = await steering.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        XCTAssertFalse(fixture.session.items.contains(where: { $0.id == optimisticRow.id }))
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
    }

    func testACPDiscoveryCannotStageHandoffAfterControllerTeardown() async throws {
        let fixture = try await makeFixture()
        let entered = expectation(description: "ACP steering reached skill discovery")
        let steeringDiscovery = BoxedTaskLocal(false)
        let release = AgentSessionLinkStopSignal<Void>()
        let catalog = fixture.viewModel.test_providerSwitchSkillCatalog
        catalog.markDirty()
        catalog.test_beforePublish = {
            // The fixture also starts a catalog refresh. Hold both publications so
            // startup cannot clear the dirty flag, but only the flush can trigger teardown.
            if steeringDiscovery.get() { entered.fulfill() }
            await release.value()
        }
        defer {
            release.finish(())
            catalog.test_beforePublish = nil
        }
        fixture.session.pendingHandoff = .init(payload: "<forked_session>Retained ACP continuity</forked_session>", createdAt: Date())
        fixture.session.pendingACPSteeringInstructions = [localSteeringInstruction(
            fixture, draft: "local discovery draft", providerText: "/fixture-skill local discovery draft"
        )]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let service = fixture.viewModel.test_initializeRunService()
        let accepted = await steeringDiscovery.withValue(true) {
            await service.submitQueuedACPSteeringIfSupported(session: fixture.session)
        }
        XCTAssertTrue(accepted)
        let flush = try XCTUnwrap(fixture.session.acpSteeringFlushTask)
        await fulfillment(of: [entered], timeout: 30)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        await fixture.session.teardownACPControllerIfPresent()
        release.finish(())
        await flush.value
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        XCTAssertTrue(fixture.session.pendingHandoff.hasPayload)
        XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "local discovery draft")
    }

    func testInterruptedAttributedReplayUsesExactStoredProviderBytes() async throws {
        let fixture = try await makeFixture()
        let attribution = request("x").attribution
        let exact = "  <cross_session_message delegation=\"user_delegated_management\">\n\u{00E9}&amp;\n</cross_session_message>  "
        let prior = AgentChatItem.user(
            "raw overseer words", sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: attribution, dispatchedProviderText: exact
        )
        fixture.session.appendItem(prior)
        let next = AgentChatItem.user("new steer", sequenceIndex: fixture.session.nextSequenceIndex)
        XCTAssertEqual(
            AgentSessionLinkExecutionRuntime.interruptedACPProviderText(for: fixture.session, before: next), exact
        )
        let restored = AgentChatItemPersist(from: prior).toItem()
        XCTAssertEqual(restored.dispatchedProviderText, exact)
    }

    func testInterruptedManagedSteerRedispatchReplaysFullProviderEnvelope() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session

        // First managed message starts turn A via the real send transaction so A is genuinely
        // dispatched on wire with its full management envelope.
        var first = request("First overseer direction & keep <>\"' literal")
        first.framing = .management
        let firstOutcome = await vm.linkExecutionRuntime.agentSessionLinkPerformSend(
            to: fixture.candidate, request: first,
            liveness: { Self.liveness }, commitAuthorization: { .committed }
        )
        guard case let .delivered(firstDelivery) = firstOutcome else {
            return XCTFail("Expected first managed send delivery: \(firstOutcome)")
        }
        XCTAssertEqual(firstDelivery.deliveryState, .runStarted)
        let promptFirst = try await fixture.scheduler.waitForPrompt(1)
        let firstEnvelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: first.observerSessionID, sourceName: first.observerDisplayName,
            linkID: first.linkID, linkGeneration: first.linkGeneration,
            message: first.message, framing: .management
        )
        XCTAssertTrue(promptFirst.text.contains(firstEnvelope))
        let firstRow = try XCTUnwrap(
            session.items.first(where: { $0.id == firstDelivery.targetItemID })
        )
        XCTAssertEqual(firstRow.text, first.message)
        XCTAssertEqual(firstRow.dispatchedProviderText, firstEnvelope)

        // Second managed steer interrupts the genuinely dispatched first managed turn A.
        // The replayed bytes must be the exact provider envelope, framing included.
        let second = request("Second overseer direction")
        let secondTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate, request: second,
                liveness: { Self.liveness }, commitAuthorization: { .committed }
            )
        }
        let promptSecond = try await fixture.scheduler.waitForPrompt(2)
        let secondEnvelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: second.observerSessionID, sourceName: second.observerDisplayName,
            linkID: second.linkID, linkGeneration: second.linkGeneration,
            message: second.message, framing: .management
        )
        XCTAssertTrue(promptSecond.text.contains("<interrupted_user_messages>"))
        XCTAssertTrue(promptSecond.text.contains(firstEnvelope))
        XCTAssertTrue(promptSecond.text.contains("delegation=\"user_delegated_management\""))
        XCTAssertTrue(promptSecond.text.contains("source_session_id=\"\(first.observerSessionID.uuidString)\""))
        XCTAssertTrue(promptSecond.text.contains("<steering_messages>"))
        XCTAssertTrue(promptSecond.text.contains(secondEnvelope))

        fixture.scheduler.complete(2, stopReason: "end_turn")
        let secondOutcome = await secondTask.value
        guard case let .delivered(secondDelivery) = secondOutcome else {
            return XCTFail("Expected second managed steer delivery: \(secondOutcome)")
        }
        XCTAssertEqual(secondDelivery.deliveryState, .providerPromptWritten)
        let secondRow = try XCTUnwrap(
            session.items.first(where: { $0.id == secondDelivery.targetItemID })
        )
        XCTAssertEqual(secondRow.text, second.message)
        XCTAssertEqual(secondRow.dispatchedProviderText, secondEnvelope)
        XCTAssertEqual(secondRow.crossSessionAttribution, second.attribution)
    }

    func testLegacyAttributedReplayDropsAndLocalReplayRemains() async throws {
        let fixture = try await makeFixture()
        let attribution = request("x").attribution
        fixture.session.appendItem(.user(
            "legacy overseer words", sequenceIndex: fixture.session.nextSequenceIndex,
            crossSessionAttribution: attribution
        ))
        let next = AgentChatItem.user("new steer", sequenceIndex: fixture.session.nextSequenceIndex)
        XCTAssertNil(AgentSessionLinkExecutionRuntime.interruptedACPProviderText(for: fixture.session, before: next))
        fixture.session.appendItem(.user("local message", sequenceIndex: fixture.session.nextSequenceIndex))
        let afterLocal = AgentChatItem.user("another steer", sequenceIndex: fixture.session.nextSequenceIndex)
        XCTAssertNotNil(AgentSessionLinkExecutionRuntime.interruptedACPProviderText(for: fixture.session, before: afterLocal))
    }

    func testExternalSteeringWaiterReceivesFramedInputNotDisplayText() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let endpoint = fixture.candidate.domainEndpoint
        let command = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(endpoint: endpoint))
        let registration = await AgentRunSessionStore.register(sessionID: endpoint.sessionID)
        addTeardownBlock { @MainActor in
            session.mcpControlContext = nil
            await AgentRunSessionStore.cleanup(registration: registration)
        }
        let activationID = UUID()
        guard case let .accepted(epoch) = await AgentRunSessionStore.beginEpoch(registration: registration, activationID: activationID, expectedCurrentEpoch: nil, transitionKind: .initial) else {
            return XCTFail("Expected initial waiter epoch")
        }
        session.mcpControlContext = .init(sessionID: endpoint.sessionID, activationID: activationID, writerIdentity: command.writer.identity, registration: registration, currentEpoch: epoch, preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil, interactionTransport: .mcp(sessionID: endpoint.sessionID, originatingConnectionID: nil), suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: nil, autoEditOverride: nil)
        let cursor = AgentRunSessionStore.WaitCursor(registration: registration, epoch: epoch)
        let waiter = Task { await AgentRunSessionStore.waitUntilInteresting(cursor: cursor, timeoutSeconds: 5) }
        defer { waiter.cancel() }
        try await AsyncTestWait.waitUntil("MCP waiter parked") {
            await AgentRunSessionStore.shared.test_waiterCount(registration: registration) == 1
        }
        let message = "a < b"
        let metadata = AgentExternalInputMetadata(origin: .externalClient, context: "reference & data")
        let frame = AgentSessionMCPRuntime.externalClientMessageFrame(message, context: metadata.context)
        XCTAssertEqual(AgentSessionMCPRuntime.externalClientMessageFrame(message, context: ""), AgentSessionMCPRuntime.externalClientMessageFrame(message, context: nil))
        XCTAssertEqual(frame, """
        <client_message source="local_client" verified="false">
        <context>
        reference &amp; data
        </context>
        <message>
        a &lt; b
        </message>
        </client_message>
        """)
        let sink = AgentSessionLinkManagedSteerSink()
        let turn = AgentNoncomposerTurn(endpoint: endpoint, providerText: frame, externalInputMetadata: metadata, sink: sink)
        XCTAssertTrue(fixture.viewModel.submitNoncomposerSteer(tabID: session.tabID, session: session, displayText: message, turn: turn, route: .acpQueued))
        guard case let .noteworthySnapshot(wake) = await waiter.value else {
            return XCTFail("Expected a steering wake")
        }
        XCTAssertEqual(wake.reason, .steeringRequested)
        XCTAssertEqual(wake.steeringMessage, frame)
        XCTAssertEqual(session.items.last { $0.kind == .user }?.text, message)
        _ = await sink.awaitOutcome(timeoutSeconds: 5)
    }

    func testExternalInterruptedReplayUsesExactProviderTextOrDrops() async throws {
        let fixture = try await makeFixture()
        let metadata = AgentExternalInputMetadata(origin: .externalClient, context: "<reference>")
        let exact = AgentSessionMCPRuntime.externalClientMessageFrame("raw input", context: metadata.context)
        for prepared in [nil, exact] as [String?] {
            fixture.session.appendItem(.user(
                "raw input",
                sequenceIndex: fixture.session.nextSequenceIndex,
                externalInputMetadata: metadata,
                dispatchedProviderText: prepared
            ))
            let next = AgentChatItem.user("next", sequenceIndex: fixture.session.nextSequenceIndex)
            XCTAssertEqual(AgentSessionLinkExecutionRuntime.interruptedACPProviderText(for: fixture.session, before: next), prepared)
        }
    }

    private func queueDirectSend(
        _ text: String, in fixture: RealFixture, expectBusy: Bool = false,
        metadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map"),
        windowIsCurrent: @escaping @MainActor () -> Bool = { true }
    ) async throws {
        let model = fixture.viewModel
        let resident = try XCTUnwrap(model.mcpResidentTarget(
            sessionID: fixture.candidate.domainEndpoint.sessionID, requiringLoadedState: true
        ))
        let writer = try XCTUnwrap(model.agentsMapResidentWriter(resident))
        let endpoint = resident.endpoint
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        let id = UUID()
        let reply = await model.agentsMapSubmitResidentTask(
            resident, incarnation: incarnation, requestID: id, text: text, writer: writer,
            externalInputMetadata: metadata, windowIsCurrent: windowIsCurrent
        )
        if expectBusy {
            XCTAssertEqual(reply, .receipt(
                id: id, status: .busy, accepted: false, persisted: false, dispatched: false,
                transcriptItemID: nil, target: nil, reason: .init(.notSendable)
            ))
            return
        }
        XCTAssertEqual(reply, .receipt(
            id: id, status: .queued, accepted: true, persisted: false, dispatched: false,
            transcriptItemID: nil, target: incarnation, reason: nil
        ))
    }

    func testSingleBusyAntigravityDirectSendKeepsActiveTranscriptIntact() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let originalAttempt = try XCTUnwrap(session.activeRunAttemptID)
        try await queueDirectSend("Choice A", in: fixture)
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original"])
        fixture.scheduler.complete(1, stopReason: "end_turn")
        let next = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(next.text.contains("Choice A"))
        XCTAssertNotEqual(session.activeRunAttemptID, originalAttempt)
        let row = try XCTUnwrap(session.items.last { $0.kind == .user })
        XCTAssertEqual(row.text, "Choice A")
        XCTAssertEqual(row.externalInputMetadata, .init(origin: .agentsMap, clientLabel: "Agents Map"))
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Direct turn completed", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
    }

    func testBusyAntigravityDirectSendsStartDistinctIdleTurnsInOrder() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original request", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let original = session.items.filter { $0.kind == .user }.map(\.id)
        let external = AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Launcher", context: "reference")
        try await queueDirectSend("Operator presence A", in: fixture)
        try await queueDirectSend("Idle wake A", in: fixture, metadata: external)
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.id), original)
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))

        fixture.scheduler.complete(1, stopReason: "end_turn")
        let second = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(second.text.contains("Operator presence A"))
        XCTAssertFalse(second.text.contains("Idle wake A"))
        XCTAssertEqual(session.items.last { $0.kind == .user }?.externalInputMetadata?.origin, .agentsMap)
        XCTAssertEqual(session.items.count(where: { $0.kind == .user }), original.count + 1)
        fixture.scheduler.complete(2, stopReason: "end_turn")
        let third = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(third.text.contains(AgentSessionMCPRuntime.externalClientMessageFrame("Idle wake A", context: "reference")))
        XCTAssertEqual(session.items.last { $0.kind == .user }?.externalInputMetadata, external)
        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Direct sends settled", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original request", "Operator presence A", "Idle wake A"])
        XCTAssertEqual(readRPCMethods(from: fixture.rpcLogURL).count(where: { $0 == "session/prompt" }), 3)
    }

    func testDirectSendResumesWhenReservedLocalFollowUpDoesNotStart() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        try await queueDirectSend("After reservation", in: fixture)
        let settled = session.onTerminalCommitSettled
        session.onTerminalCommitSettled = { target in
            target.onTerminalCommitSettled = settled
            target.mcpFollowUpRunPending = true
            settled?(target)
        }
        fixture.scheduler.complete(1, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Local reservation", timeout: 4) {
            session.mcpFollowUpRunPending && session.runState == .completed
        }
        XCTAssertTrue(session.hasPendingDirectSends)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))
        session.mcpFollowUpRunPending = false
        let next = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(next.text.contains("After reservation"))
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Reserved send settled", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
    }

    func testQueuedDirectSendWithdrawnWhenWindowCloses() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        var open = true
        try await queueDirectSend("Do not send", in: fixture) { open }
        open = false
        fixture.scheduler.complete(1, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Closed target withdrawn", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))
        XCTAssertFalse(session.items.contains { $0.text == "Do not send" })
    }

    func testProtectedPromptAtSettlementBlocksQueuedDirectSend() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        try await queueDirectSend("Blocked", in: fixture)
        let settled = session.onTerminalCommitSettled
        defer {
            session.onTerminalCommitSettled = settled
            session.pendingAskUser = nil
        }
        session.onTerminalCommitSettled = { target in
            settled?(target)
            target.pendingAskUser = AgentAskUserPendingState(interaction: AgentAskUserInteraction(
                id: UUID(), questions: [AgentAskUserQuestion(id: "q1", question: "Proceed?", options: [])]
            ))
        }
        fixture.scheduler.complete(1, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Protected target withdrawn", timeout: 4) {
            session.pendingAskUser != nil && !session.hasPendingDirectSends
        }
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))
        XCTAssertFalse(session.items.contains { $0.text == "Blocked" })
    }

    func testDirectSendJoinsFIFOWhileFirstTurnIsPersisting() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        let release = AgentSessionLinkStopSignal<Void>()
        defer { release.finish(()) }
        var saving = false
        let directory = fixture.directory
        fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
            if !saving, saved.toLiveItems().contains(where: { $0.text == "First answer" }) {
                saving = true
                await release.value()
            }
            return directory.appendingPathComponent("\(UUID().uuidString).json")
        }
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        try await queueDirectSend("First answer", in: fixture)
        fixture.scheduler.complete(1, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("First answer saving", timeout: 4) { saving }
        XCTAssertTrue(session.isComposerSubmissionInFlight)
        XCTAssertTrue(fixture.viewModel.runtimeSessionStore.messageDelivery.hasPending(for: ObjectIdentifier(session)))
        try await queueDirectSend("Second answer", in: fixture)
        XCTAssertFalse(session.items.contains { $0.text == "Second answer" })
        release.finish(())
        for (ordinal, text) in [(2, "First answer"), (3, "Second answer")] {
            let prompt = try await fixture.scheduler.waitForPrompt(ordinal)
            XCTAssertTrue(prompt.text.contains(text))
            fixture.scheduler.complete(ordinal, stopReason: "end_turn")
        }
        try await AsyncTestWait.waitUntil("Both answers settled", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original", "First answer", "Second answer"])
    }

    func testBusyDirectSendOverflowPreservesAllEightQueuedTurns() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let messages = (1 ... 8).map { "Answer \($0)" }
        for message in messages {
            try await queueDirectSend(message, in: fixture)
        }
        try await queueDirectSend("Overflow", in: fixture, expectBusy: true)
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original"])
        fixture.scheduler.complete(1, stopReason: "end_turn")
        for (index, message) in messages.enumerated() {
            let prompt = try await fixture.scheduler.waitForPrompt(index + 2)
            XCTAssertTrue(prompt.text.contains(message))
            fixture.scheduler.complete(index + 2, stopReason: "end_turn")
        }
        try await AsyncTestWait.waitUntil("Queue drained", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original"] + messages)
    }

    private func reserveDirectTurn(in fixture: RealFixture) throws {
        let model = fixture.viewModel
        let target = try XCTUnwrap(model.mcpResidentTarget(
            sessionID: fixture.candidate.domainEndpoint.sessionID, requiringLoadedState: true
        ))
        let command = try XCTUnwrap(model.agentsMapResidentWriter(target))
        XCTAssertTrue(fixture.session.enqueueDirectSend(
            "Direct", metadata: .init(origin: .agentsMap, clientLabel: "Agents Map"),
            endpoint: target.endpoint, command: command, routeIsCurrent: { true }
        ))
    }

    func testAutoWakeYieldsToPendingDirectSendUntilDrainFinishes() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        let runtime = fixture.viewModel.linkExecutionRuntime
        XCTAssertNotNil(runtime.agentSessionLinkAutoWakeRoute(session))
        XCTAssertTrue(AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(session))
        XCTAssertTrue(runtime.agentSessionLinkPeriodicPreparationIsUnblocked(session))
        try reserveDirectTurn(in: fixture)
        XCTAssertNil(runtime.agentSessionLinkAutoWakeRoute(session))
        XCTAssertFalse(AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(session))
        XCTAssertFalse(runtime.agentSessionLinkPeriodicPreparationIsUnblocked(session))
        try await AsyncTestWait.waitUntil("Direct send owns the active turn") { session.runState.isActive }
        XCTAssertNil(runtime.agentSessionLinkAutoWakeRoute(session))
        let prompt = try await fixture.scheduler.waitForPrompt(1)
        XCTAssertTrue(prompt.text.contains("Direct"))
        fixture.scheduler.complete(1, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Pending direct send released", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends && runtime.agentSessionLinkAutoWakeRoute(session) != nil
        }
        XCTAssertTrue(AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(session))
    }

    func testDirectSendWaitsForTransportOwningWakeAndResumesOnRelease() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: UUID(), observerEndpoint: fixture.candidate.domainEndpoint, queueEpoch: nil, queueRevision: 0,
            wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .dispatching, task: nil
        )
        XCTAssertTrue(session.oversight.pendingAutoWakeOwnsTransportBoundary)
        try reserveDirectTurn(in: fixture)
        let scope = fixture.viewModel.runtimeSessionStore
        XCTAssertTrue(session.hasPendingDirectSends)
        XCTAssertFalse(scope.messageDelivery.hasPending(for: ObjectIdentifier(session)))
        session.oversight.pendingAutoWake = nil
        XCTAssertTrue(scope.messageDelivery.hasPending(for: ObjectIdentifier(session)))
        _ = try await fixture.scheduler.waitForPrompt(1)
        fixture.scheduler.complete(1, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Direct send finished", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
    }

    func testManagedStopWithdrawsQueueOnlyDirectSendBeforeSubmission() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        let scope = fixture.viewModel.runtimeSessionStore
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        try reserveDirectTurn(in: fixture)
        let snapshot = AgentSessionLinkDeliveryReadiness.snapshot(session: session, endpointMatchesGrant: true, isClosing: false)
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .pendingStart)
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.pendingStart))
        let admission = AgentRunCancellationAdmission(
            scope: .pendingStart, session: session, binding: binding, expectedOwnership: nil, expectedRunID: nil,
            cancellationGeneration: session.stopState.cancellationGeneration, pendingStartFence: AgentRunStartStopFence(session: session),
            validateAndClaim: { true }
        )
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.withdrawPendingStartForSessionLink(session: session, admission: admission))
        await scope.messageDelivery.drain(for: ObjectIdentifier(session))
        XCTAssertFalse(session.hasPendingDirectSends)
        XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text == "Direct" })
        XCTAssertFalse(session.runState.isActive)
    }

    func testInstructionWaitRefusesNewDirectSendAndPriorQueueResumes() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        try await queueDirectSend("First", in: fixture)
        let wait = Task { @MainActor in
            try await withCheckedThrowingContinuation {
                installInstructionWaitForTest(session: session, runtime: fixture.viewModel.linkExecutionRuntime, continuation: $0)
                session.runState = .waitingForUser
            }
        }
        defer {
            if let continuation = session.instructionContinuation {
                session.instructionWait = nil
                continuation.resume(throwing: CancellationError())
            }
        }
        try await AsyncTestWait.waitUntil("Instruction wait") { session.instructionContinuation != nil }
        try await queueDirectSend("Second", in: fixture, expectBusy: true)
        let continuation = try XCTUnwrap(session.instructionContinuation)
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original"])
        session.instructionWait = nil
        continuation.resume(throwing: CancellationError())
        _ = await wait.result
        session.runState = .running
        fixture.scheduler.complete(1, stopReason: "end_turn")
        let next = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(next.text.contains("First"))
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Earlier answer drained", timeout: 4) {
            session.runState == .completed && !session.hasPendingDirectSends
        }
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Original", "First"])
    }

    func testStopWithdrawsQueuedDirectSend() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let session = fixture.session
        fixture.viewModel.submitUserTurn(text: "Original", tabID: session.tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        try await queueDirectSend("Withdraw", in: fixture)
        XCTAssertTrue(session.hasPendingDirectSends)
        await fixture.viewModel.cancelAgentRun(tabID: session.tabID)
        XCTAssertFalse(session.hasPendingDirectSends)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))
        XCTAssertFalse(session.items.contains { $0.text == "Withdraw" })
    }

    func testExistingRoutesAndUnavailableStateStayUnchanged() async throws {
        let fixture = try await makeFixture()
        XCTAssertEqual(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session), .acpQueued)
        fixture.session.acpController = nil
        XCTAssertNil(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session))
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkSteerAdmission(for: fixture.session, liveness: Self.liveness),
            .blocked(.steerUnavailable)
        )
        fixture.session.selectedAgent = .claudeCode
        XCTAssertEqual(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session), .claudeInterrupt)
        fixture.session.selectedAgent = .codexExec
        XCTAssertEqual(fixture.viewModel.agentSessionLinkManagedSteerRoute(for: fixture.session), .codex)
    }

    /// Defect #2 (#1877): Both canonical local ACP steering and MCP `mcpDispatchInstruction`
    /// queued ACP steering must remain pinned to originating Host A's `scope`/`execution`/`mcp`
    /// across a presenter workspace switch A -> B without touching Workspace B.
    func testCanonicalHostACPSteeringAndMCPDispatchSurvivePresenterWorkspaceSwitch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalACPSteerSwitch-\(UUID().uuidString)", isDirectory: true)
        let repoA = directory.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = directory.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode, commandPath: script.path, environment: [:]
        )
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: ACPRunRequest(
                agentKind: .openCode, modelString: nil, workspacePath: repoA.path,
                resumeSessionID: nil, attachments: [], taskLabelKind: nil
            ),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()
        addTeardownBlock { await controller.shutdown() }

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-acp-steer-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("ACP steer test must not launch headless provider") },
            acp: { _, _ in provider },
            controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isOpenCodeConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }

        let sessionID = UUID()
        let tabA = ComposeTabState(name: "ACP Host A", activeAgentSessionID: sessionID)
        let tabB = ComposeTabState(name: "ACP Host B")
        var workspaceA = WorkspaceModel(
            name: "ACP Workspace A", repoPaths: [repoA.path],
            customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
        )
        workspaceA.composeTabs = [tabA]
        workspaceA.activeComposeTabID = tabA.id
        let savedA = AgentSession(
            id: sessionID, workspaceID: workspaceA.id, composeTabID: tabA.id,
            name: tabA.name,
            items: [AgentChatItemPersist(from: .user("Initial prompt", sequenceIndex: 0))],
            agentKind: AgentProviderKind.openCode.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(savedA, for: workspaceA)
        var workspaceB = WorkspaceModel(
            name: "ACP Workspace B", repoPaths: [repoB.path],
            customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
        )
        workspaceB.composeTabs = [tabB]
        workspaceB.activeComposeTabID = tabB.id

        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        _ = try await authority.create(
            workspaceA, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceA)
        )
        _ = try await authority.create(
            workspaceB, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceB)
        )
        try await AsyncTestWait.waitUntil("project ACP workspaces A and B") {
            window.workspaceManager.workspace(withID: workspaceA.id) != nil
                && window.workspaceManager.workspace(withID: workspaceB.id) != nil
        }

        let switchedA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "acpSteerA", silent: true)
        XCTAssertTrue(switchedA.didSwitch)
        let agent = window.agentModeViewModel
        let adoptedA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedA)
        // Flush any one-time workspace-load git-data maintenance before capturing the pre-switch lease.
        let warmupB = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "acpWarmupB", silent: true)
        XCTAssertTrue(warmupB.didSwitch)
        let adoptedWarmupB = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedWarmupB)
        let warmupBackA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "acpWarmupBackA", silent: true)
        XCTAssertTrue(warmupBackA.didSwitch)
        let adoptedWarmupA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedWarmupA)
        let hostA = agent.runtimeHost
        addTeardownBlock { @MainActor in
            if !hostA.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([hostA.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select ACP tab A") { agent.currentTabID == tabA.id }
        let sessionA = await agent.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
        sessionA.selectedAgent = .openCode
        sessionA.acpController = controller
        sessionA.installRunID(UUID())
        let ownership = sessionA.beginRunAttempt(source: "canonical-acp-steer-switch-test")
        sessionA.acpSteeringAttemptLedger = .init(ownership: ownership, initiallyReady: true)
        sessionA.acpWorkspaceAdmission = .init(
            input: .init(fallbackWorkspacePath: repoA.path),
            ownership: ownership,
            session: sessionA
        )
        sessionA.runState = .running
        defer {
            sessionA.runState = .idle
            _ = sessionA.endRunAttempt(ifCurrent: ownership, source: "canonical-acp-steer-switch-test")
        }
        _ = try await agent.mcpActivateControlContext(
            forTabID: tabA.id, sessionID: sessionID, originatingConnectionID: nil
        )

        // Pause inside Host A's ACP steering flush during input augmentation, switch presenter A -> B,
        // and verify MCP queued ACP steering completes through Host A's pinned scope/execution/mcp.
        var didEnterAugmentation = false
        let releaseAugmentation = AgentSessionLinkStopSignal<Void>()
        let hostAInputRuntime = agent.providerInputRuntime
        hostAInputRuntime.test_afterProviderInputAugmentation = {
            didEnterAugmentation = true
            await releaseAugmentation.value()
        }
        defer {
            releaseAugmentation.finish(())
            hostAInputRuntime.test_afterProviderInputAugmentation = nil
        }

        let commandABeforeB = try hostA.scope.admit(session: sessionA, expectedWorkspaceID: workspaceA.id)
        let inputBeforeB = try await hostA.captureCanonicalInput(session: sessionA, command: commandABeforeB)
        XCTAssertTrue(inputBeforeB.workspace.isCurrent())

        let delivery = try await agent.mcpDispatchInstruction(
            sessionID: sessionID,
            text: "MCP ACP steer across A->B switch",
            allowStartingRun: false
        )
        XCTAssertEqual(delivery, .queuedACPInterrupt)
        try await AsyncTestWait.waitUntil("ACP steering flush entered augmentation on Host A") {
            didEnterAugmentation
        }

        let switchedB = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "acpSteerB", silent: true)
        XCTAssertTrue(switchedB.didSwitch)
        let adoptedB = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB)
        XCTAssertFalse(agent.runtimeHost === hostA)
        let sessionB = await agent.ensureSessionReady(tabID: tabB.id, expectedWorkspaceID: workspaceB.id)

        let commandAAfterB = try hostA.scope.admit(session: sessionA, expectedWorkspaceID: workspaceA.id)
        let resourcesCurrentAfterB = hostA.canonicalInputEnvironment(for: sessionA).resourcesAreCurrent()
        let validatedAfterB = await hostA.canonicalInputEnvironment(for: sessionA).validateResources(commandAAfterB)
        let preSwitchCurrent = inputBeforeB.workspace.isCurrent()
        let preSwitchValidated = await inputBeforeB.workspace.validate()
        XCTAssertTrue(resourcesCurrentAfterB, "Host A canonicalInputEnvironment.resourcesAreCurrent must remain true after A->B switch")
        XCTAssertTrue(validatedAfterB, "Host A canonicalInputEnvironment.validateResources must remain true after A->B switch")
        XCTAssertTrue(preSwitchCurrent, "Pre-switch captured workspace must remain isCurrent after A->B switch")
        XCTAssertTrue(preSwitchValidated, "Pre-switch captured workspace must remain validate()==true after A->B switch")
        XCTAssertNotNil(sessionA.acpSteeringFlushTask, "Host A ACP steering flush task must still be running after A->B switch")
        XCTAssertFalse(sessionA.acpSteeringFlushTask?.isCancelled == true, "Host A ACP steering flush task must not be cancelled by A->B switch")

        releaseAugmentation.finish(())
        if let flushTask = sessionA.acpSteeringFlushTask {
            await flushTask.value
        }
        XCTAssertTrue(
            provider.promptedMessages.contains { $0.userMessage.contains("MCP ACP steer across A->B switch") },
            "prompted=\(provider.promptedMessages.map(\.userMessage)) pendingACP=\(sessionA.pendingACPSteeringInstructions.count) followUps=\(sessionA.pendingInstructions.count) runState=\(sessionA.runState) sameController=\(sessionA.acpController === controller) activationCurrent=\(hostA.workspaceActivation?.isCurrent == true) items=\(sessionA.items.map { "\($0.kind.rawValue):\($0.text.prefix(40))" })"
        )
        XCTAssertTrue(sessionB.items.isEmpty, "Workspace B must remain completely untouched")
    }

    // MARK: - Consecutive steering and rollover

    private struct RealFixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let controller: ACPAgentSessionController
        let provider: AgentSessionLinkCapturingACPProvider
        let scheduler: AgentSessionLinkACPPromptScheduler
        let directory: URL
        let rpcLogURL: URL
        let promptLogURL: URL
    }

    private func makeRealFixture(
        providerID: ACPProviderID = .openCode,
        extraEnv: [String: String] = [:],
        diagnosticSink: ACPAgentSessionController.DiagnosticSink? = nil
    ) async throws -> RealFixture {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RealACPSteer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let scheduler = try AgentSessionLinkACPPromptScheduler(directory: directory)
        let rpcLogURL = directory.appendingPathComponent("rpc.jsonl")
        let promptLogURL = directory.appendingPathComponent("prompts.jsonl")

        var environment: [String: String] = [
            "ACP_DEFER_PROMPTS": "1",
            "ACP_CONTROL_FIFO": scheduler.fifoPath,
            "ACP_RPC_LOG": rpcLogURL.path,
            "ACP_PROMPT_LOG": promptLogURL.path
        ]
        if providerID == .antigravity {
            environment["ACP_TEST_ANTIGRAVITY_PROMPT"] = "1"
        }
        for (key, value) in extraEnv {
            environment[key] = value
        }

        let agentKind: AgentProviderKind = switch providerID {
        case .antigravity: .antigravity
        case .openCode: .openCode
        case .cursor: .cursor
        case .devin: .devin
        case .grokBuild: .grokBuild
        }
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: providerID, commandPath: script.path, environment: environment
        )
        provider.usesDefaultNormalizer = true
        // The scripted launch and the reused controller must agree on the granted mode.
        // Reuse correctly refuses to upgrade a process launched without auto-edit.
        let request = ACPRunRequest(
            agentKind: agentKind, modelString: nil, workspacePath: directory.path,
            resumeSessionID: nil, attachments: [], taskLabelKind: nil,
            sessionModeID: providerID == .antigravity ? "auto_edit" : nil
        )
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()

        let tabID = UUID()
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true }
        )
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        await prompt.awaitInitialModelRefreshCompletion()
        api.isOpenCodeConnected = true
        let manager = WorkspaceManagerViewModel(
            fileManager: files, promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Real ACP steer target", repoPaths: [directory.path], ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)], activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: directory.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: prompt,
            testWorkspaceManager: manager
        )
        viewModel.test_initializeRunService(
            mcpServerEnabler: { true },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            expectedPIDPolicyArmer: { _ in true }
        )
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            directory.appendingPathComponent("\(UUID().uuidString).json")
        }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = agentKind
        session.selectedModelRaw = "model-a"
        session.hasLoadedPersistedState = true
        if providerID == .antigravity {
            session.permissionProfile = .providerOverride(.antigravity(.autoEdit))
        }
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "Real ACP steer target", isWindowClosing: false
        ))
        // Pre-attach the bootstrapped controller and process runID so the real runner reuses
        // this scripted ACP process without spawning an external CLI binary.
        session.providerSessionID = "monitor-acp-session"
        session.acpController = controller
        session.installRunID(UUID())

        let cleanupFixture = Fixture(
            viewModel: viewModel, manager: manager, session: session, candidate: candidate,
            controller: controller, provider: provider, directory: directory, promptGate: nil
        )
        fixtures.append(cleanupFixture)
        return RealFixture(
            viewModel: viewModel, manager: manager, session: session, candidate: candidate,
            controller: controller, provider: provider, scheduler: scheduler,
            directory: directory, rpcLogURL: rpcLogURL, promptLogURL: promptLogURL
        )
    }

    private func readRPCMethods(from url: URL) -> [String] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["direction"] as? String == "request",
                  let payload = obj["payload"] as? [String: Any],
                  let method = payload["method"] as? String else { return nil }
            return method
        }
    }

    func testRefusalAfterInterruptReleasesHeldTerminal() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A initial", tabID: tabID)
        let promptA = try await fixture.scheduler.waitForPrompt(1)
        XCTAssertTrue(promptA.text.contains("Prompt A initial"))

        // Inject a staged provider-switch handoff without proof while B waits at the idle gate,
        // so after session/cancel settles A, B is refused at physical dispatch proof/acquire.
        vm.test_beforeACPToolIdleWait = {
            session.pendingHandoff.providerSwitchDelivery = .sending
            session.pendingHandoff.isStagedForSend = true
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Steer B refused after cancel", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)

        // F1: Without controller-owned publication deferral, the early count mask swallowed A's
        // cancelled terminal and B's refusal leaves the run stuck in .running forever.
        try await AsyncTestWait.waitUntil("run to settle to terminal after B refusal", timeout: 4.0) {
            !session.runState.isActive
        }
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2), "Refused B must never be written to wire")
    }

    func testNaturalCompletionDuringIdleWaitThenRefusalCompletesRun() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A natural", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        let idleEntered = expectation(description: "idle gate entered")
        var releaseIdle: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            idleEntered.fulfill()
            await withCheckedContinuation { releaseIdle = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Steer B during natural completion", tabID: tabID)
        await fulfillment(of: [idleEntered], timeout: 3.0)

        // Complete A naturally while B is paused at the idle gate.
        fixture.scheduler.complete(1, stopReason: "end_turn")

        // F1/F4: With the early count mask, A's natural terminal was swallowed and the run
        // never transitions to .completed while idle gate is held.
        try await AsyncTestWait.waitUntil("A natural completion reaches terminal", timeout: 4.0) {
            !session.runState.isActive || fixture.scheduler.hasPrompt(2)
        }
        releaseIdle?.resume()

        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptB.text.contains("Steer B during natural completion"))
        XCTAssertFalse(
            promptB.text.contains("<interrupted_user_messages>"),
            "Naturally completed A must not be framed as interrupted"
        )
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("follow-up B settles to completed", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testConsecutiveComposerSteersRolloverWhileBOutstanding() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        try await AsyncTestWait.waitUntil("Antigravity prompt 1 or failure", timeout: 3.0) {
            fixture.scheduler.hasPrompt(1) || session.runState == .failed
        }
        if session.runState == .failed {
            let errorText = session.items.last(where: { $0.kind == .error })?.text ?? "unknown"
            XCTFail("Antigravity prompt A failed before wire: \(errorText)")
            return
        }
        let promptA = try await fixture.scheduler.waitForPrompt(1)
        XCTAssertTrue(promptA.text.contains("Antigravity Prompt A"))
        let originalRunID = try XCTUnwrap(session.runID)
        let attemptA = try XCTUnwrap(session.activeRunAttemptID)

        // B overlaps A without cancelling.
        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptB.text.contains("Antigravity Steer B"))

        // C arrives while B is still outstanding.
        vm.submitUserTurn(text: "Antigravity Follow-up C", tabID: tabID)

        // Complete A late (superseded), then complete B.
        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")

        // C must roll over cleanly into a new attempt on the same process.
        let promptC = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptC.text.contains("Antigravity Follow-up C"))
        XCTAssertEqual(session.runID, originalRunID, "Rollover must reuse healthy process runID")
        XCTAssertNotEqual(session.activeRunAttemptID, attemptA, "Rollover must start a distinct attempt")

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C completes cleanly", timeout: 4.0) {
            session.runState == .completed
        }

        let methods = readRPCMethods(from: fixture.rpcLogURL)
        XCTAssertFalse(methods.contains("session/cancel"), "Antigravity must never send session/cancel")
    }

    func testWithdrawnManagedPredecessorNeverFramedIntoSuccessor() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Real Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Pause flush before dequeue so managed B is appended as an optimistic user row,
        // then withdrawn/revoked before C is submitted.
        let gateEntered = expectation(description: "idle wait entered")
        var releaseGate: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            gateEntered.fulfill()
            await withCheckedContinuation { releaseGate = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        let managedB = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Withdrawn Managed B"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        await fulfillment(of: [gateEntered], timeout: 3.0)

        // Submit local C while B is still pending in queue (never written to wire).
        vm.submitUserTurn(text: "Local Steer C", tabID: tabID)

        // Revoke/withdraw B before releasing the flush.
        if let managedBInstruction = session.pendingACPSteeringInstructions.first(where: { $0.managed != nil }) {
            vm.runService.withdrawQueuedManagedACPSteering(
                id: managedBInstruction.id,
                session: session,
                stopFence: AgentRunStartStopFence(session: session)
            )
        }
        releaseGate?.resume()

        let managedOutcome = await managedB.value
        if case .delivered = managedOutcome {
            XCTFail("Withdrawn managed B must not report delivered")
        }

        let promptC = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptC.text.contains("Local Steer C"))
        XCTAssertTrue(promptC.text.contains("Real Prompt A"), "A was actually interrupted and should be framed")
        XCTAssertFalse(
            promptC.text.contains("Withdrawn Managed B"),
            "F2: Withdrawn B must never be framed into successor C"
        )

        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testProviderErrorAfterWritingBWithdrawsQueuedCWithoutReplayingB() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Managed B is written to wire and held.
        let managedB = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Uncertain Managed B"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptB.text.contains("Uncertain Managed B"))

        // Managed C arrives while B is outstanding.
        let managedC = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Pending Managed C"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C is queued while B is outstanding", timeout: 3.0) {
            session.pendingACPSteeringInstructions.contains {
                $0.targetRunAttemptID == session.activeRunAttemptID && $0.providerText.contains("Pending Managed C")
            }
        }
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        // B fails on transport (uncertain write B + failed terminal).
        fixture.scheduler.fail(2, message: "transport failure during B")

        let outcomeB = await managedB.value
        let outcomeC = await managedC.value
        guard case let .delivered(deliveryB) = outcomeB else {
            return XCTFail("The write receipt must survive a later provider error: \(outcomeB)")
        }
        XCTAssertEqual(deliveryB.deliveryState, .providerPromptWritten)
        if case .blocked(.steerNotAccepted) = outcomeC {
            // Expected: C was never written and failed terminal must withdraw C cleanly without waiting 30s.
        } else {
            XCTFail("Expected C to be withdrawn (.blocked(.steerNotAccepted)) on B failure, got \(outcomeC)")
        }
        try await AsyncTestWait.waitUntil("B failure is published", timeout: 4.0) {
            session.runState == .failed
        }
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertFalse(session.items.contains { $0.text == "Pending Managed C" })
        XCTAssertEqual(session.items.count(where: { $0.id == deliveryB.targetItemID }), 1)
        XCTAssertFalse(fixture.scheduler.hasPrompt(3), "C must not auto-launch after failure and B must never replay")
    }

    func testConsecutiveComposerSteersCoalesceBeforeWrite() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        let idleEntered = expectation(description: "idle gate entered")
        var releaseIdle: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            idleEntered.fulfill()
            await withCheckedContinuation { releaseIdle = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Coalesced Steer B", tabID: tabID)
        await fulfillment(of: [idleEntered], timeout: 3.0)
        vm.submitUserTurn(text: "Coalesced Steer C", tabID: tabID)
        releaseIdle?.resume()

        let promptBC = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(promptBC.text.contains("Coalesced Steer B"))
        XCTAssertTrue(promptBC.text.contains("Coalesced Steer C"))
        XCTAssertFalse(promptBC.text.contains("<interrupted_user_messages>"))
        XCTAssertFalse(fixture.scheduler.hasPrompt(3))

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("coalesced B+C completes", timeout: 4.0) {
            session.runState == .completed
        }
        XCTAssertFalse(readRPCMethods(from: fixture.rpcLogURL).contains("session/cancel"))
    }

    func testIdenticalDeliberateSteersNotDeduplicatedByText() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "continue", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "continue", tabID: tabID)
        let promptB = try await fixture.scheduler.waitForPrompt(2)
        XCTAssertTrue(
            promptB.text.contains("<interrupted_user_messages>"),
            "Identical deliberate text must still frame interrupted A by distinct source identity"
        )
        XCTAssertTrue(promptB.text.contains("<steering_messages>"))

        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("identical steer completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testReplacementApprovalDoesNotWaitForPromptResponse() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A before approval", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Steer B requesting approval", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        // While B's prompt RPC response is held, B issues a session/request_permission.
        // Because replacement commit happens synchronously at frame write (no consumer suspension),
        // the approval must surface and settle without deadlocking.
        fixture.scheduler.requestPermission(2, requestID: 9001, title: "Run build check")
        try await AsyncTestWait.waitUntil("approval presented while B response held", timeout: 4.0) {
            session.pendingApproval != nil && session.runState == .waitingForApproval
        }
        let approval = try XCTUnwrap(session.pendingApproval)
        guard case let .acp(approvalID) = approval.requestID else {
            return XCTFail("Expected ACP approval request ID, got \(approval.requestID)")
        }
        await fixture.controller.respondToPermissionRequest(id: approvalID, decision: .accept)
        try await fixture.scheduler.waitForPermissionResponse(9001)

        fixture.scheduler.complete(2, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("B completes after approval", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testManagedCRetainedAcrossLongBResponse() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let originalRunID = try XCTUnwrap(session.runID)
        let attemptA = try XCTUnwrap(session.activeRunAttemptID)

        // Managed B is written and held.
        let managedB = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Long running B"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        _ = try await fixture.scheduler.waitForPrompt(2)

        // Managed C arrives while B is still outstanding.
        let managedC = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Managed C rollover"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C queued during B", timeout: 3.0) {
            session.pendingACPSteeringInstructions.contains {
                $0.targetRunAttemptID == attemptA && $0.providerText.contains("Managed C rollover")
            }
        }
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        // Complete A and B cleanly; C must roll over onto the same healthy process with a new attempt.
        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        let promptC = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptC.text.contains("Managed C rollover"))
        XCTAssertEqual(session.runID, originalRunID)
        XCTAssertNotEqual(session.activeRunAttemptID, attemptA)

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C completes", timeout: 4.0) {
            session.runState == .completed
        }
        let outcomeB = await managedB.value
        let outcomeC = await managedC.value
        guard case let .delivered(deliveryB) = outcomeB else {
            return XCTFail("Expected B delivered, got \(outcomeB)")
        }
        XCTAssertEqual(deliveryB.deliveryState, .providerPromptWritten)
        guard case let .delivered(deliveryC) = outcomeC else {
            return XCTFail("Expected C delivered as queuedFollowUp, got \(outcomeC)")
        }
        XCTAssertEqual(deliveryC.deliveryState, .queuedFollowUp)
    }

    func testCompletedACPAttemptCarriesLocalTagAndOptimisticRowIntoTypedFollowUp() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let ownership = try XCTUnwrap(session.activeRunOwnership)
        let tag = AgentTaggedFileAttachment(relativePath: "Local.swift", displayName: "Local.swift")
        let row = AgentChatItem.user("local draft", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        session.pendingACPSteeringInstructions = [.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: ownership.attemptID,
            providerText: "local provider text", attachments: [], taggedFileAttachments: [tag],
            draftText: row.text, optimisticUserItemID: row.id, createdAt: Date()
        )]
        fixture.viewModel.runService.settleACPSteeringForTerminal(
            session: session, ownership: ownership, controller: fixture.controller, terminalState: .completed
        )
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertEqual(session.pendingInstructions.count, 1)
        let queued = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertFalse(queued.canDeliverThroughInstructionWait)
        XCTAssertEqual(queued.followUpTags, [tag])
        XCTAssertEqual(queued.localDraftText, row.text)
        XCTAssertEqual(queued.localACPSegments.first?.optimisticUserItemID, row.id)
        XCTAssertEqual(session.items.count(where: { $0.id == row.id }), 1)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(session.draftText.isEmpty)
    }

    func testFailedRolloverCannotReachInstructionWaitOrDuplicateLocalDraftOnStop() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let service = fixture.viewModel.runService
        let ownership = try XCTUnwrap(session.activeRunOwnership)
        let (mixed, _) = mixedSteeringBatch(fixture)
        let tag = AgentTaggedFileAttachment(relativePath: "file.swift", displayName: "file.swift")
        let local = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: ownership.attemptID,
            providerText: "provider payload", attachments: [], taggedFileAttachments: [tag],
            draftText: "editable", optimisticUserItemID: nil, createdAt: Date()
        )
        let managed = try XCTUnwrap(mixed.last)
        let rowID = try XCTUnwrap(managed.managed?.attributedItemID)
        let instruction = AgentRunPendingInstruction(
            providerText: "provider payload\n\n" + managed.providerText, localDraftText: "editable",
            stopFence: AgentRunStartStopFence(session: session), acpManagedContext: .init(segments: [local, managed])
        )
        session.pendingInstructions = [instruction, .providerOnly("ordinary")]
        XCTAssertEqual(session.pendingInstructions.first(where: \.canDeliverThroughInstructionWait)?.providerText, "ordinary")
        XCTAssertEqual(instruction.followUpTags, [tag])
        service.settleACPSteeringForTerminal(
            session: session, ownership: ownership, controller: fixture.controller, terminalState: .failed
        )
        XCTAssertEqual(session.pendingInstructions, [.providerOnly("ordinary")])
        XCTAssertFalse(session.items.contains { $0.id == rowID })
        XCTAssertEqual(session.draftText, "editable")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.draftText, "editable")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
    }

    #if DEBUG
        func testQueuedComposerRecoversOnlyBeforeTheFirstACPWrite() async throws {
            for cancelBeforeWrite in [true, false] {
                let fixture = try await makeRealFixture(providerID: .antigravity, diagnosticSink: { event in
                    guard cancelBeforeWrite, case let .outboundJSON(line) = event,
                          line.contains("pending local work"),
                          let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          frame["method"] as? String == "session/prompt"
                    else { return }
                    // The event consumer is running and the bytes have not reached the pipe.
                    withUnsafeCurrentTask { $0?.cancel() }
                })
                let vm = fixture.viewModel
                let session = fixture.session
                let tabID = session.tabID
                vm.submitUserTurn(text: "First prompt", tabID: tabID)
                _ = try await fixture.scheduler.waitForPrompt(1)
                let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
                let note = "parked continuation after cancellation"
                let owner = try AgentSelfCompactOwner(
                    windowID: 1, workspaceID: XCTUnwrap(binding.workspaceID),
                    tabID: session.tabID, sessionID: binding.sessionID, persistentBindingGeneration: binding.generation,
                    bindingTransitionGeneration: session.bindingTransitionGeneration,
                    runID: XCTUnwrap(session.runID), runAttemptID: XCTUnwrap(session.activeRunAttemptID)
                )
                var state = AgentSelfCompactState()
                _ = state.reserve(
                    note: note, idempotencyKey: "acp-queue", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner
                )
                state.active?.phase = .parked
                session.selfCompactState = state
                let noteID = try XCTUnwrap(state.parkedNote?.dispatchID)
                let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let url = root.appendingPathComponent("\(UUID()).txt")
                try Data("attached".utf8).write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let file = AgentFileAttachment(source: .localFile(path: url.path), title: url.lastPathComponent, kind: .text)
                session.pendingFileAttachments = [file]
                XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "pending local work"), .queued)
                let turn = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn)
                XCTAssertEqual(turn.attachments, [file])
                XCTAssertTrue(session.pendingFileAttachments.isEmpty)
                XCTAssertFalse(session.items.contains { $0.id == turn.id })

                fixture.scheduler.complete(1, stopReason: "end_turn")
                if cancelBeforeWrite {
                    try await AsyncTestWait.waitUntil("cancelled composer successor restored", timeout: 5) {
                        session.draftText == "pending local work"
                    }
                } else {
                    let prompt = try await fixture.scheduler.waitForPrompt(2)
                    XCTAssertTrue(prompt.text.contains("pending local work"))
                    XCTAssertTrue(prompt.text.contains(url.lastPathComponent))
                    XCTAssertTrue(prompt.text.contains(note))
                }
                await vm.cancelAgentRun(tabID: tabID, completion: .terminalTeardownCompleted)
                XCTAssertEqual(fixture.scheduler.hasPrompt(2), !cancelBeforeWrite)
                if cancelBeforeWrite {
                    XCTAssertEqual(session.selfCompactState.parkedNote?.dispatchID, noteID)
                }
                XCTAssertEqual(session.pendingFileAttachments, cancelBeforeWrite ? [file] : [])
                if cancelBeforeWrite {
                    XCTAssertEqual(try Data(contentsOf: url), Data("attached".utf8))
                }
                XCTAssertEqual(session.items.first { $0.id == turn.id }?.attachments.map(\.id), cancelBeforeWrite ? nil : [file.id])
                XCTAssertEqual(session.draftText, cancelBeforeWrite ? "pending local work" : "")
                XCTAssertTrue(session.pendingInstructions.isEmpty)
                XCTAssertFalse(session.mcpFollowUpRunPending)
            }
        }

        func testRevokedLocalSegmentIsNotRestoredAgainWhenSurvivorFailsStartup() async throws {
            let fixture = try await makeFixture()
            let session = fixture.session
            let scope = fixture.viewModel.runtimeSessionStore
            var expired = localSteeringInstruction(fixture, draft: "expired")
            expired.runtimeInputAdmission = .init(isCurrent: { false }, ownsCleanup: { true })
            let healthy = localSteeringInstruction(fixture, draft: "still live")
            let instruction = AgentRunPendingInstruction(
                providerText: "mixed", localDraftText: "mixed",
                stopFence: AgentRunStartStopFence(session: session), acpManagedContext: .init(segments: [expired, healthy])
            )
            var launches = 0
            scope.continuation.scheduleTypedACPFollowUp(
                session: session, instruction: instruction,
                launch: .init { _, current, outcome in
                    launches += 1
                    XCTAssertEqual(current.providerText, healthy.providerText)
                    XCTAssertEqual(session.scheduledACPFollowUp?.instruction.restorableDraftText, "still live")
                    outcome.recordStartFailure(message: "refused")
                }
            )
            await scope.continuation.drainPendingStarts(for: session)
            XCTAssertEqual(launches, 1)
            XCTAssertEqual(session.draftText.split(separator: "\n").sorted(), ["expired", "still live"])
            XCTAssertNil(session.scheduledACPFollowUp)
        }

        func testLocalSteersRevokedTogetherRestoreDraftsAndTagsInOrder() async throws {
            for viaCallback in [true, false] {
                let fixture = try await makeFixture()
                let vm = fixture.viewModel
                let session = fixture.session
                let tags = ["A.swift", "B.swift"].map { AgentTaggedFileAttachment(relativePath: $0, displayName: $0) }
                var valid = true
                let instructions = tags.map { tag in
                    AgentTabSession.ACPSteeringInstruction(
                        id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
                        providerText: "wrapped", attachments: [], taggedFileAttachments: [tag], draftText: tag.relativePath,
                        optimisticUserItemID: nil, createdAt: Date(),
                        skipsSlashExpansion: tag.relativePath == "B.swift",
                        runtimeInputAdmission: .init(isCurrent: { valid }, ownsCleanup: { true })
                    )
                }
                session.pendingNonCodexUserInputTokenQueue = [13, 17]
                if viaCallback {
                    for instruction in instructions {
                        XCTAssertTrue(vm.linkExecutionRuntime.enqueueACPSteering(
                            instruction, session: session, owner: vm.runtimeSessionStore, service: vm.runService, admitted: { valid }
                        ))
                    }
                    valid = false
                } else {
                    session.pendingACPSteeringInstructions = instructions
                    valid = false
                    let queued = await vm.runService.submitQueuedACPSteeringIfSupported(session: session)
                    XCTAssertTrue(queued)
                }
                try await AsyncTestWait.waitUntil("local inputs are recovered") { session.pendingACPSteeringInstructions.isEmpty }
                await session.acpSteeringFlushTask?.value
                XCTAssertEqual(session.pendingTaggedFileAttachments, tags)
                XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
                XCTAssertEqual(session.draftText, "A.swift\nB.swift")
                XCTAssertTrue(fixture.provider.promptedMessages.isEmpty)
            }
        }

        func testParkedRolloverCannotAdoptReacquiredWriter() async throws {
            let fixture = try await makeFixture()
            let session = fixture.session
            let scope = fixture.viewModel.runtimeSessionStore
            let (segments, _) = mixedSteeringBatch(fixture)
            let instruction = AgentRunPendingInstruction(
                providerText: "stale payload", localDraftText: "old draft",
                stopFence: AgentRunStartStopFence(session: session), acpManagedContext: .init(segments: segments)
            )
            let rows = session.items
            let membership = try XCTUnwrap(scope.membership(of: session))
            let members = scope.sessions
            scope.continuation.test_beforeScheduledACPFollowUpStart = {
                scope.continuation.test_beforeScheduledACPFollowUpStart = nil
                scope.replaceSessions(members.filter { $0.key != session.tabID })
                scope.replaceSessions(members)
                session.draftText = "new owner's text"
            }
            defer { scope.continuation.test_beforeScheduledACPFollowUpStart = nil }
            scope.continuation.scheduleTypedACPFollowUp(
                session: session, instruction: instruction,
                launch: .init { _, _, _ in XCTFail("The same object acquired a new writer claim") }
            )
            await scope.continuation.drainPendingStarts(for: session)
            XCTAssertFalse(membership.isCurrent)
            XCTAssertEqual(session.items, rows)
            XCTAssertEqual(session.draftText, "new owner's text")
            XCTAssertNil(session.scheduledACPFollowUp)
            XCTAssertFalse(session.mcpFollowUpRunPending)
        }

        func testRolloverRevokedAtPromptProofRecoversLocalSiblingAfterTaskHandoff() async throws {
            let fixture = try await makeRealFixture(providerID: .antigravity)
            let vm = fixture.viewModel
            let session = fixture.session
            let tabID = session.tabID

            vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
            _ = try await fixture.scheduler.waitForPrompt(1)
            vm.submitUserTurn(text: "Replacement B", tabID: tabID)
            _ = try await fixture.scheduler.waitForPrompt(2)
            vm.submitUserTurn(text: "Local sibling C", tabID: tabID)
            try await AsyncTestWait.waitUntil("local input is queued", timeout: 3) {
                session.pendingACPSteeringInstructions.count == 1
            }
            var live = true
            let managed = Task {
                await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                    to: fixture.candidate, request: self.request("Managed sibling D"),
                    liveness: {
                        AgentSessionLinkSendLiveness(observerEndpointIsLive: live, targetEndpointIsLive: true, targetWindowIsClosing: false)
                    },
                    commitAuthorization: { .committed }
                )
            }
            try await AsyncTestWait.waitUntil("both siblings queued", timeout: 3) {
                session.pendingACPSteeringInstructions.count == 2
            }
            vm.runService.testAtACPStartupBoundary = { point in
                if case .providerInputProved = point { live = false }
            }
            defer { vm.runService.testAtACPStartupBoundary = nil }
            fixture.scheduler.complete(1, stopReason: "end_turn")
            fixture.scheduler.complete(2, stopReason: "end_turn")
            try await AsyncTestWait.waitUntil("the unwritten sibling returns to the editor", timeout: 5) {
                !live && session.draftText == "Local sibling C"
            }
            XCTAssertFalse(fixture.scheduler.hasPrompt(3))
            XCTAssertFalse(session.items.contains { $0.text == "Managed sibling D" })
            XCTAssertTrue(session.pendingInstructions.isEmpty)
            XCTAssertNil(session.scheduledACPFollowUp)
            _ = await managed.value
        }
    #endif

    func testRevokingOneManagedRolloverSiblingPreservesHealthySiblings() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Hold B on wire so C1 (managed, later revoked) and C2 (managed, stays live) roll over together.
        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        var c1Live = true
        let c1Task = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Revoked Managed C1"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: c1Live,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C1 queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }
        let c2Task = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Healthy Managed C2"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C1 and C2 both queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 2
        }

        // Pause scheduled follow-up launch right before execution so we can revoke C1 after
        // both C1 and C2 have already rolled over into the coalesced continuation instruction.
        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Revoke ONLY C1 before releasing the scheduled follow-up launch.
        c1Live = false
        releaseFollowUp?.resume()

        // P2 #2: C2 must still be dispatched on wire without C1, and C1's attributed row must be withdrawn.
        let promptC2 = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptC2.text.contains("Healthy Managed C2"), "Healthy sibling C2 must survive C1 revocation")
        XCTAssertFalse(promptC2.text.contains("Revoked Managed C1"), "Revoked sibling C1 must not be sent")
        XCTAssertFalse(session.items.contains { $0.text == "Revoked Managed C1" }, "Revoked C1 row must be withdrawn")
        XCTAssertTrue(session.items.contains { $0.text == "Healthy Managed C2" }, "Healthy C2 row must remain")

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("C2 completes", timeout: 4.0) {
            session.runState == .completed
        }
        _ = await c1Task.value
        _ = await c2Task.value
    }

    func testStopWithdrawsManagedEntriesOwnedByScheduledACPFollowUp() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        let managedC = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Scheduled Managed C"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("C queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }

        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Explicit Stop while C is owned by `session.scheduledACPFollowUp`.
        await vm.cancelAgentRun(tabID: tabID)
        releaseFollowUp?.resume()
        _ = await managedC.value

        // P2 #3: Stop must withdraw the scheduled managed row and leave no scheduled follow-up or wire prompt 3.
        XCTAssertFalse(
            session.items.contains { $0.text == "Scheduled Managed C" },
            "P2 #3: Stop must withdraw managed row owned by scheduledACPFollowUp"
        )
        XCTAssertNil(session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.scheduler.hasPrompt(3))
    }

    func testRefusalAfterActualCancelRestoresLocalAndWithdrawsManagedWithoutStranding() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Prompt A to be cancelled", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        // Stage an unproved provider-switch handoff during idle wait so B cancels A,
        // then is refused at physical dispatch acquire before writing B.
        vm.test_beforeACPToolIdleWait = {
            session.pendingHandoff.providerSwitchDelivery = .sending
            session.pendingHandoff.isStagedForSend = true
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        vm.submitUserTurn(text: "Local replacement B refused after cancel", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)

        try await AsyncTestWait.waitUntil("run settles to cancelled", timeout: 4.0) {
            session.runState == .cancelled
        }

        // P2 #4: Local replacement B must be restored to composer draft, NOT stranded in pendingInstructions!
        XCTAssertTrue(
            session.pendingInstructions.isEmpty,
            "P2 #4: Refused post-cancel replacement must not be stranded in pendingInstructions"
        )
        XCTAssertTrue(
            vm.draftRuntime.text(for: tabID).contains("Local replacement B refused after cancel"),
            "P2 #4: Refused post-cancel local replacement must be restored to composer draft"
        )
        XCTAssertFalse(fixture.scheduler.hasPrompt(2))
    }

    func testFullyRevokedManagedScheduledHeadAdvancesToHealthyNextInstruction() async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        var headLive = true
        let headTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Fully Revoked Head"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: headLive,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("Head queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }

        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Append a healthy second instruction behind the scheduled managed head, then revoke the head.
        let healthyInstruction = AgentRunPendingInstruction(
            providerText: "Healthy FIFO Successor",
            localDraftText: "Healthy FIFO Successor",
            stopFence: AgentRunStartStopFence(session: session)
        )
        vm.runtimeSessionStore.continuation.scheduleTypedACPFollowUp(
            session: session,
            instruction: healthyInstruction,
            launch: nil
        )
        headLive = false
        releaseFollowUp?.resume()

        // A2: Revoking the entire head must withdraw the head and advance cleanly to the healthy FIFO successor.
        let promptSuccessor = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptSuccessor.text.contains("Healthy FIFO Successor"), "Healthy FIFO successor must launch when revoked head is skipped")
        XCTAssertFalse(promptSuccessor.text.contains("Fully Revoked Head"), "Revoked head must not be sent")
        XCTAssertFalse(session.items.contains { $0.text == "Fully Revoked Head" }, "Revoked head row must be withdrawn")

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Successor completes", timeout: 4.0) {
            session.runState == .completed
        }
        _ = await headTask.value
    }

    func testTypedRolloverPreservesManagedProvenanceForSubsequentInterrupt() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "OpenCode Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let attempt1 = try XCTUnwrap(session.activeRunAttemptID)

        // Hold active steering before MCP idle wait so Prompt A deterministically completes naturally
        // and Managed C rolls over into a successor typed ACP run attempt (not active steering).
        let steeringHeld = expectation(description: "active steering held before idle wait")
        var releaseSteering: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            vm.test_beforeACPToolIdleWait = nil
            steeringHeld.fulfill()
            await withCheckedContinuation { releaseSteering = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        var managedLive = true
        let managedTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Rolled-over Managed C"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: managedLive,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        await fulfillment(of: [steeringHeld], timeout: 4.0)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2), "Managed C must not active-steer Prompt A")

        // Complete prompt 1 naturally and wait until Managed C launches in a successor typed ACP
        // attempt BEFORE releasing the paused attempt-1 steering gate so active cancellation can
        // never race ahead of prompt 1's completion.
        fixture.scheduler.complete(1, stopReason: "end_turn")
        let prompt2 = try await fixture.scheduler.waitForPrompt(2)
        let attempt2 = try XCTUnwrap(session.activeRunAttemptID)
        XCTAssertNotEqual(attempt2, attempt1, "A4: Managed C must launch in a successor run attempt via typed rollover")
        releaseSteering?.resume()
        XCTAssertTrue(prompt2.text.contains("Rolled-over Managed C"))
        let outcomeC = await managedTask.value
        guard case let .delivered(deliveryC) = outcomeC else {
            return XCTFail("Expected Managed C delivered, got \(outcomeC)")
        }
        XCTAssertEqual(deliveryC.deliveryState, .queuedFollowUp)

        // Revoke the managed link BEFORE interrupting prompt 2 with local steer D.
        // B1: Prompt 2's ledger must have preserved Managed C's managed provenance so revoking its
        // link excludes Managed C from D's <interrupted_user_messages> replay!
        managedLive = false
        vm.submitUserTurn(text: "Local Steer D", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)
        let prompt3 = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(prompt3.text.contains("Local Steer D"))
        XCTAssertFalse(
            prompt3.text.contains("Rolled-over Managed C"),
            "B1: Typed rollover must preserve managed provenance so revoked managed turn is not replayed"
        )
        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("D completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testTypedRolloverPreservesLiveManagedProvenanceForSubsequentInterrupt() async throws {
        let fixture = try await makeRealFixture(providerID: .openCode)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "OpenCode Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)
        let attempt1 = try XCTUnwrap(session.activeRunAttemptID)

        let steeringHeld = expectation(description: "active steering held before idle wait")
        var releaseSteering: CheckedContinuation<Void, Never>?
        vm.test_beforeACPToolIdleWait = {
            vm.test_beforeACPToolIdleWait = nil
            steeringHeld.fulfill()
            await withCheckedContinuation { releaseSteering = $0 }
        }
        defer { vm.test_beforeACPToolIdleWait = nil }

        let managedTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Live Rolled-over Managed C"),
                liveness: { Self.liveness },
                commitAuthorization: { .committed }
            )
        }
        await fulfillment(of: [steeringHeld], timeout: 4.0)
        XCTAssertFalse(fixture.scheduler.hasPrompt(2), "Managed C must not active-steer Prompt A")

        fixture.scheduler.complete(1, stopReason: "end_turn")
        let prompt2 = try await fixture.scheduler.waitForPrompt(2)
        let attempt2 = try XCTUnwrap(session.activeRunAttemptID)
        XCTAssertNotEqual(attempt2, attempt1, "Managed C must launch in a successor run attempt via typed rollover")
        releaseSteering?.resume()
        XCTAssertTrue(prompt2.text.contains("Live Rolled-over Managed C"))
        let outcomeC = await managedTask.value
        guard case let .delivered(deliveryC) = outcomeC else {
            return XCTFail("Expected Managed C delivered, got \(outcomeC)")
        }
        XCTAssertEqual(deliveryC.deliveryState, .queuedFollowUp)

        // Positive control: when the rolled-over managed link remains live, interrupting prompt 2
        // with local steer D MUST replay Managed C in <interrupted_user_messages>.
        vm.submitUserTurn(text: "Local Steer D", tabID: tabID)
        try await fixture.scheduler.waitForCancel(1)
        let prompt3 = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(prompt3.text.contains("Local Steer D"))
        XCTAssertTrue(
            prompt3.text.contains("Live Rolled-over Managed C"),
            "Live rolled-over managed turn provenance must be replayed on subsequent interrupt"
        )
        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("D completes", timeout: 4.0) {
            session.runState == .completed
        }
    }

    func testTokenQueueRemainsAlignedOnRejectedACPSteeringSettlement() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        session.runState = .running
        let s1 = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "Steer 1", attachments: [], taggedFileAttachments: [],
            draftText: "Steer 1", optimisticUserItemID: nil, createdAt: Date()
        )
        let s2 = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: "Steer 2", attachments: [], taggedFileAttachments: [],
            draftText: "Steer 2", optimisticUserItemID: nil, createdAt: Date()
        )
        session.pendingACPSteeringInstructions = [s1, s2]
        session.pendingNonCodexUserInputTokenQueue = [11, 22]

        fixture.viewModel.runService.settleRejectedACPSteeringSubmission(
            id: s1.id, session: session, stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(session.pendingACPSteeringInstructions.map(\.id), [s2.id])
        XCTAssertEqual(
            session.pendingNonCodexUserInputTokenQueue, [22],
            "B7/B11: settleRejectedACPSteeringSubmission must remove aligned token queue entry"
        )
    }

    func testScheduledStopWithdrawalMarksSessionDirtyBeforeScheduleSave() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let tabID = session.tabID
        let attribution = request("Scheduled Managed Row").attribution
        let row = AgentChatItem.user(
            "Scheduled Managed Row",
            sequenceIndex: 1,
            crossSessionAttribution: attribution
        )
        session.appendItem(row)
        session.isDirty = false

        let managed = AgentTabSession.ACPSteeringManagedContext(
            sink: AgentSessionLinkManagedSteerSink(),
            attributedItemID: row.id,
            endpoint: fixture.candidate.domainEndpoint,
            attribution: attribution,
            liveness: { Self.liveness }
        )
        let instruction = AgentRunPendingInstruction(
            providerText: "Scheduled Managed Row",
            localDraftText: nil,
            stopFence: AgentRunStartStopFence(session: session),
            acpManagedContext: .init(
                segments: [.init(
                    id: UUID(), targetRunID: nil, targetRunAttemptID: nil, providerText: "Scheduled Managed Row",
                    attachments: [], taggedFileAttachments: [],
                    draftText: "", optimisticUserItemID: row.id, createdAt: Date(), managed: managed
                )]
            )
        )
        session.scheduledACPFollowUp = .init(
            id: UUID(), instruction: instruction, stopFence: AgentRunStartStopFence(session: session)
        )

        final class DirtySaveScheduleRecorder: AgentModePerfRecording, @unchecked Sendable {
            private let fallback = NoopAgentModePerfRecorder()
            let expectedTabID: UUID
            var dirtyValuesOnScheduleSave: [String] = []
            init(expectedTabID: UUID) {
                self.expectedTabID = expectedTabID
            }

            var isEnabled: Bool {
                true
            }

            func timestampMSIfEnabled() -> Double? {
                1
            }

            func timestampMS() -> Double {
                fallback.timestampMS()
            }

            func elapsedMS(since startMS: Double) -> Double {
                fallback.elapsedMS(since: startMS)
            }

            func formatMS(_ value: Double) -> String {
                fallback.formatMS(value)
            }

            func formatElapsedMS(since startMS: Double) -> String {
                fallback.formatElapsedMS(since: startMS)
            }

            func shortID(_ id: UUID?) -> String {
                fallback.shortID(id)
            }

            func counterKey(_ base: String, source: String?) -> String {
                fallback.counterKey(base, source: source)
            }

            func increment(_: String, tabID _: UUID?, by _: Int) {}
            func event(_ name: String, tabID: UUID?, fields: [String: String]) {
                if name == "save.schedule", tabID == expectedTabID, let dirty = fields["dirty"] {
                    dirtyValuesOnScheduleSave.append(dirty)
                }
            }

            func durationEvent(_: String, startMS _: Double?, tabID _: UUID?, fields _: [String: String]) {}
            func recordStoreUpdate(_: String, published _: Bool, details _: [String: String]) {}
            func recordConversationReplay(_: AgentPerfConversationReplayEvent, startMS _: Double?) {}
            func beginSidebarDelete(_: AgentPerfSidebarDeleteBeginContext) -> UUID {
                UUID()
            }

            func markSidebarDeleteVisibleRemoved(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func markSidebarDeleteAgentCleanupComplete(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func markSidebarDeleteFullCleanupComplete(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func cancelSidebarDeleteTracking(tabID _: UUID, source _: String, fields _: [String: String]) {}
            func recordSessionSnapshot(tabID _: UUID, fields _: [String: AgentPerfSnapshotValue]) {}
            func recordCodexLifecyclePhase(_: AgentPerfCodexLifecyclePhase, outcome _: AgentPerfCodexLifecycleOutcome, startMS _: Double?, tabID _: UUID, transportGeneration _: UInt64?) {}
        }
        let recorder = DirtySaveScheduleRecorder(expectedTabID: tabID)
        let previousRecorder = fixture.viewModel.runtimeSessionStore.persistence.perfRecorder
        fixture.viewModel.runtimeSessionStore.persistence.perfRecorder = recorder
        defer { fixture.viewModel.runtimeSessionStore.persistence.perfRecorder = previousRecorder }

        fixture.viewModel.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        XCTAssertFalse(recorder.dirtyValuesOnScheduleSave.isEmpty, "Expected scheduleSave to be called on managed row removal")
        XCTAssertTrue(
            recorder.dirtyValuesOnScheduleSave.allSatisfy { $0 == "true" },
            "B8: session.isDirty must be true BEFORE every scheduleSave during scheduled Stop withdrawal; got \(recorder.dirtyValuesOnScheduleSave)"
        )
    }

    func testFullyRevokedManagedScheduledHeadAdvancesToCanonicalPendingInstruction() async throws {
        for isComposer in [false, true] {
            try await checkRevokedHeadSuccessor(isComposer: isComposer)
        }
    }

    private func checkRevokedHeadSuccessor(isComposer: Bool) async throws {
        let fixture = try await makeRealFixture(providerID: .antigravity)
        let vm = fixture.viewModel
        let session = fixture.session
        let tabID = session.tabID

        vm.submitUserTurn(text: "Antigravity Prompt A", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(1)

        vm.submitUserTurn(text: "Antigravity Steer B", tabID: tabID)
        _ = try await fixture.scheduler.waitForPrompt(2)

        var headLive = true
        let headTask = Task {
            await vm.linkExecutionRuntime.agentSessionLinkPerformSteer(
                to: fixture.candidate,
                request: self.request("Revoked Scheduled Head"),
                liveness: {
                    AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: headLive,
                        targetEndpointIsLive: true,
                        targetWindowIsClosing: false
                    )
                },
                commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("Head queued", timeout: 3.0) {
            session.pendingACPSteeringInstructions.count == 1
        }

        let followUpEntered = expectation(description: "scheduled follow-up entered")
        var releaseFollowUp: CheckedContinuation<Void, Never>?
        vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = {
            vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil
            followUpEntered.fulfill()
            await withCheckedContinuation { releaseFollowUp = $0 }
        }
        defer { vm.runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = nil }

        fixture.scheduler.complete(1, stopReason: "end_turn")
        fixture.scheduler.complete(2, stopReason: "end_turn")
        await fulfillment(of: [followUpEntered], timeout: 4.0)

        // Place a healthy successor in canonical `session.pendingInstructions` (NOT `scheduled.queuedInstructions`),
        // then revoke the scheduled head so zero segments survive.
        let turn = AgentQueuedComposerTurn(
            displayText: "Canonical Pending Successor", tags: [], workflow: nil,
            workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
        let canonicalSuccessor = AgentRunPendingInstruction(
            providerText: turn.displayText, localDraftText: turn.displayText, stopFence: AgentRunStartStopFence(session: session),
            queuedTurn: isComposer ? turn : nil
        )
        session.pendingInstructions.append(canonicalSuccessor)
        headLive = false
        releaseFollowUp?.resume()

        // A1: Revoked scheduled head must advance cleanly to the canonical `session.pendingInstructions` successor.
        let promptSuccessor = try await fixture.scheduler.waitForPrompt(3)
        XCTAssertTrue(promptSuccessor.text.contains("Canonical Pending Successor"), "Canonical pending successor must not be stranded")
        XCTAssertFalse(promptSuccessor.text.contains("Revoked Scheduled Head"))
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.items.contains { $0.id == turn.id }, isComposer)

        fixture.scheduler.complete(3, stopReason: "end_turn")
        try await AsyncTestWait.waitUntil("Canonical successor completes", timeout: 4.0) {
            session.runState == .completed
        }
        _ = await headTask.value
    }

    func testFailBeforeProviderStartupSettlesQueuedACPSteeringAndClosesLedger() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let tabID = session.tabID
        let ownership = try XCTUnwrap(session.activeRunOwnership)
        let ledger = try XCTUnwrap(session.acpSteeringAttemptLedger)
        let controller = try XCTUnwrap(session.acpController)

        // Force workspace resolution to throw inside `submitActiveACPPromptIfSupported` -> `failBeforeProviderStartup`.
        session.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: UUID().uuidString,
                repositoryID: "repo",
                repoKey: "repo",
                logicalRootPath: fixture.directory.path,
                worktreeID: "missing",
                worktreeRootPath: "/var/empty/repoprompt-missing-worktree-\(UUID().uuidString)",
                source: "test"
            )
        ]
        let queuedLocal = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: ownership.attemptID,
            providerText: "Local steer stranded on startup failure",
            attachments: [], taggedFileAttachments: [],
            draftText: "Local steer stranded on startup failure",
            optimisticUserItemID: nil, createdAt: Date()
        )
        session.pendingACPSteeringInstructions = [queuedLocal]

        let sent = await fixture.viewModel.runService.submitActiveACPPromptIfSupported(
            session: session,
            messageForRun: "Trigger workspace error",
            attachments: [],
            targetRunID: session.runID,
            targetRunAttemptID: ownership.attemptID,
            targetController: controller
        )
        XCTAssertFalse(sent)
        XCTAssertEqual(session.runState, .failed)
        XCTAssertTrue(ledger.isClosed, "A2: failBeforeProviderStartup must close ACP steering attempt ledger")
        XCTAssertNil(session.acpSteeringAttemptLedger)
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty, "A2: failBeforeProviderStartup must settle queued ACP steering")
        XCTAssertTrue(
            fixture.viewModel.draftRuntime.text(for: tabID).contains("Local steer stranded on startup failure"),
            "A2: failBeforeProviderStartup must restore local queued steering draft"
        )
    }

    func testMultiGroupACPSteeringRolloverPreservesIntraBatchFIFOOrder() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let runID = try XCTUnwrap(session.runID)
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let stopFence = AgentRunStartStopFence(session: session)
        session.pendingInstructions = ["Existing follow-up"]

        // Two distinct groups (different `skipsSlashExpansion`) rolled over in one batch must
        // preserve FIFO order ahead of existing follow-ups.
        let firstSteer = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: runID, targetRunAttemptID: attemptID,
            providerText: "Rollover 1", attachments: [], taggedFileAttachments: [],
            draftText: "Rollover 1", optimisticUserItemID: nil, createdAt: Date(),
            skipsSlashExpansion: false
        )
        let secondSteer = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: runID, targetRunAttemptID: attemptID,
            providerText: "Rollover 2", attachments: [], taggedFileAttachments: [],
            draftText: "Rollover 2", optimisticUserItemID: nil, createdAt: Date(),
            skipsSlashExpansion: true
        )
        session.pendingACPSteeringInstructions = [firstSteer, secondSteer]

        fixture.viewModel.test_resumeStaleACPFlush(
            session: session, runID: runID, runAttemptID: attemptID, stopFence: stopFence
        )

        XCTAssertEqual(
            session.pendingInstructions.map(\.providerText),
            ["Rollover 1", "Rollover 2", "Existing follow-up"],
            "Multi-group ACP steering rollover must preserve intra-batch FIFO order ahead of existing follow-ups"
        )
        XCTAssertEqual(session.pendingInstructions.map(\.skipsSlashExpansion), [false, true, false])
    }
}
