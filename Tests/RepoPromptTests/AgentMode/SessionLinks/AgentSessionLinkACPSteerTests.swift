import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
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
        tags: [AgentTaggedFileAttachment] = []
    ) -> ([AgentModeViewModel.TabSession.ACPSteeringInstruction], AgentSessionLinkManagedSteerSink) {
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local provider text", interruptedPromptProviderText: nil,
            attachments: [], taggedFileAttachments: tags, draftText: localDraft,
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
            providerText: envelope, interruptedPromptProviderText: nil,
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
            providerText: providerText ?? "provider: " + draft, interruptedPromptProviderText: nil,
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
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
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
            providerText: "local provider direction", interruptedPromptProviderText: nil,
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

    func testMixedLocalAndManagedBatchSettlesManagedOnly() async throws {
        let fixture = try await makeFixture()
        let local = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "local direction", interruptedPromptProviderText: nil,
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
        let (batch, sink) = mixedSteeringBatch(fixture, tags: [tag])
        let session = fixture.session
        fixture.viewModel.test_requeueDequeuedACPSteeringAfterStop(
            batch, session: session, stopFence: AgentRunStartStopFence(session: session)
        )
        XCTAssertEqual(sink.outcome, .delivered(.queuedFollowUp))
        let queued = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertTrue(queued.providerText.contains("managed scheduled direction"))
        XCTAssertFalse(queued.providerText.contains("local provider text"))
        XCTAssertNil(queued.localDraftText)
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
            providerText: "local provider text", interruptedPromptProviderText: nil,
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
            providerText: envelope, interruptedPromptProviderText: nil,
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
            providerText: "local provider text", interruptedPromptProviderText: nil,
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
            providerText: envelope, interruptedPromptProviderText: nil,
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
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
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
        let fixture = try await makeFixture()
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let originalFence = AgentRunStartStopFence(session: fixture.session)
        let batch = (1 ... 3).map { index in
            AgentModeViewModel.TabSession.ACPSteeringInstruction(
                id: UUID(), targetRunID: fixture.session.runID,
                targetRunAttemptID: fixture.session.activeRunAttemptID,
                providerText: "pre-Stop payload \(index)", interruptedPromptProviderText: nil,
                attachments: [], taggedFileAttachments: [], draftText: "typed draft \(index)",
                optimisticUserItemID: nil, createdAt: Date()
            )
        }
        fixture.session.pendingACPSteeringInstructions.append(contentsOf: batch)
        let firstFinished = AgentSessionLinkStopSignal<Void>()
        let secondFinished = AgentSessionLinkStopSignal<Void>()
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
            if finishes == 2 { secondFinished.finish(()) }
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

        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session, supportsFollowUp: true)
        await secondFinished.value()
        XCTAssertNil(fixture.session.scheduledACPFollowUp)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertEqual(fixture.session.pendingInstructions.map(\.providerText), ["pre-Stop payload 3"])
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), "typed draft 2")
        let snapshot = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: fixture.session, endpointMatchesGrant: true, isClosing: false
        )
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .pendingStart)

        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(), linkID: UUID(), linkGeneration: 1,
            observerEndpoint: Self.observer, observerDisplayName: "Overseer"
        )
        let stop = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate, request: stopRequest,
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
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
            providerText: "second pre-Stop provider payload", interruptedPromptProviderText: nil,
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
            liveness: { Self.liveness }, queueHasCommittedDrain: { false },
            withdrawInbound: { true }, commitAuthorization: { .committed }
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
            providerText: "successor direction", interruptedPromptProviderText: nil,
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
            providerText: "local direction", interruptedPromptProviderText: nil,
            attachments: [], taggedFileAttachments: [tag], draftText: "local direction",
            optimisticUserItemID: nil, createdAt: Date()
        )
        let message = request("managed direction")
        let sink = AgentSessionLinkManagedSteerSink()
        let managed = AgentModeViewModel.TabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID,
            targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "managed direction", interruptedPromptProviderText: nil,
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
            providerText: envelope, interruptedPromptProviderText: nil,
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
            providerText: "second provider text", interruptedPromptProviderText: nil,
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
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let catalog = fixture.viewModel.test_providerSwitchSkillCatalog
        catalog.markDirty()
        catalog.test_beforePublish = {
            entered.finish(())
            await release.value()
        }
        defer { release.finish(())
            catalog.test_beforePublish = nil
        }
        fixture.session.pendingHandoff = .init(payload: "<forked_session>Retained ACP continuity</forked_session>", createdAt: Date())
        fixture.session.pendingACPSteeringInstructions = [localSteeringInstruction(
            fixture, draft: "local discovery draft", providerText: "/fixture-skill local discovery draft"
        )]
        fixture.session.pendingNonCodexUserInputTokenQueue = [11]
        let service = fixture.viewModel.test_initializeRunService()
        let accepted = await service.submitQueuedACPSteeringIfSupported(session: fixture.session)
        XCTAssertTrue(accepted)
        let flush = try XCTUnwrap(fixture.session.acpSteeringFlushTask)
        await entered.value()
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
        let fixture = try await makeFixture()
        let first = request("First overseer direction & keep <>\"' literal")
        let firstOutcome = await steer(fixture, request: first)
        guard case let .delivered(firstDelivery) = firstOutcome else {
            return XCTFail("Expected first managed steer delivery: \(firstOutcome)")
        }
        XCTAssertEqual(firstDelivery.deliveryState, .providerPromptWritten)
        let firstEnvelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: first.observerSessionID, sourceName: first.observerDisplayName,
            linkID: first.linkID, linkGeneration: first.linkGeneration,
            message: first.message, framing: .management
        )
        let firstRow = try XCTUnwrap(
            fixture.session.items.first(where: { $0.id == firstDelivery.targetItemID })
        )
        XCTAssertEqual(firstRow.text, first.message)
        XCTAssertEqual(firstRow.dispatchedProviderText, firstEnvelope)

        // The second managed steer interrupts the still-running turn. The serialized ACP
        // flush re-dispatches the interrupted prompt inside <interrupted_user_messages>;
        // the replayed bytes must be the exact provider envelope, framing included.
        let second = request("Second overseer direction")
        let secondOutcome = await steer(fixture, request: second)
        guard case let .delivered(secondDelivery) = secondOutcome else {
            return XCTFail("Expected second managed steer delivery: \(secondOutcome)")
        }
        XCTAssertEqual(secondDelivery.deliveryState, .providerPromptWritten)
        let secondEnvelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: second.observerSessionID, sourceName: second.observerDisplayName,
            linkID: second.linkID, linkGeneration: second.linkGeneration,
            message: second.message, framing: .management
        )
        let sent = try XCTUnwrap(fixture.provider.promptedMessages.last?.userMessage)
        XCTAssertTrue(sent.contains("<interrupted_user_messages>"))
        XCTAssertTrue(sent.contains(firstEnvelope))
        XCTAssertTrue(sent.contains("delegation=\"user_delegated_management\""))
        XCTAssertTrue(sent.contains("source_session_id=\"\(first.observerSessionID.uuidString)\""))
        XCTAssertTrue(sent.contains("<steering_messages>"))
        XCTAssertTrue(sent.contains(secondEnvelope))
        let secondRow = try XCTUnwrap(
            fixture.session.items.first(where: { $0.id == secondDelivery.targetItemID })
        )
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
        let frame = AgentModeViewModel.externalClientMessageFrame(message, context: metadata.context)
        XCTAssertEqual(AgentModeViewModel.externalClientMessageFrame(message, context: ""), AgentModeViewModel.externalClientMessageFrame(message, context: nil))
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
        let exact = AgentModeViewModel.externalClientMessageFrame("raw input", context: metadata.context)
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

    func testDirectSendActiveACPRejectionAfterTransportWriteReportsSentReceipt() async throws {
        let fixture = try await makeFixture(failPromptsContaining: "REFUSE_DIRECT_SEND", holdPrompts: true)
        let gate = try XCTUnwrap(fixture.promptGate)
        defer { gate.release() }
        let model = fixture.viewModel
        let session = fixture.session
        let resident = try XCTUnwrap(model.mcpResidentTarget(sessionID: fixture.candidate.domainEndpoint.sessionID, requiringLoadedState: true))
        let writer = try XCTUnwrap(model.agentsMapResidentWriter(resident))
        let endpoint = resident.endpoint
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        let requestID = UUID()
        let metadata = AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Launcher", context: "ref")
        let reply = await model.agentsMapSubmitResidentTask(
            resident, incarnation: incarnation, requestID: requestID,
            text: "REFUSE_DIRECT_SEND", writer: writer, externalInputMetadata: metadata,
            windowIsCurrent: { true }
        )
        guard case let .receipt(replyID, status, accepted, persisted, dispatched, itemID, target, reason) = reply else {
            return XCTFail("Expected receipt, got \(reply)")
        }
        XCTAssertEqual(replyID, requestID)
        XCTAssertEqual(status, .sent)
        XCTAssertTrue(accepted)
        XCTAssertFalse(persisted)
        XCTAssertTrue(dispatched)
        XCTAssertEqual(target, incarnation)
        XCTAssertNil(reason)
        try await gate.waitUntilEntered()
        let flush = try XCTUnwrap(session.acpSteeringFlushTask)
        gate.release()
        await flush.value
        XCTAssertTrue(session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        let row = try XCTUnwrap(session.items.last { $0.kind == .user })
        XCTAssertEqual(itemID, row.id.uuidString)
        XCTAssertEqual(row.text, "REFUSE_DIRECT_SEND")
        XCTAssertEqual(row.externalInputMetadata, metadata)
        XCTAssertEqual(
            row.dispatchedProviderText,
            AgentModeViewModel.externalClientMessageFrame("REFUSE_DIRECT_SEND", context: metadata.context)
        )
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
}
