import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Live-view-model regressions for the cross-session send transaction.
///
/// The reducer, envelope, and bridge suites cover the transaction's *inputs*; this suite covers the
/// ordering and non-consumption guarantees that only exist once a real `AgentModeViewModel`, a real
/// composer claim, and real persistence are in play. Everything here uses a non-Codex agent on
/// purpose: the Codex path reports its own send outcome, while Claude/ACP/headless historically
/// reported success and pre-start failure identically.
@MainActor
final class AgentSessionLinkSendTransactionLiveTests: XCTestCase {
    // MARK: - Configuration-only model transaction

    private func advertiseModel(_ raw: String = "test-native:high", agent: AgentProviderKind = .claudeCode) -> String {
        AgentModelCatalogRuntime.shared.record([
            AgentModelOption(
                rawValue: raw,
                displayName: "Test model",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        ], for: agent, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: agent))
        return AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: raw).rawValue
    }

    private func setModel(
        _ fixture: Fixture, modelID: String,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = {
            .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
        },
        fence: @MainActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkModelOutcome {
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSetModel(
            to: fixture.candidate, modelID: modelID, liveness: liveness,
            availability: { .init() }, reauthorize: fence
        )
    }

    func testRoleModelSelectionUsesRealTransactionAndCannotChangeProviderOrReviveLease() async throws {
        for crossProvider in [false, true] {
            for revoked in [false, true] {
                let fixture = try makeFixture()
                defer { fixture.session.saveDebounceTask?.cancel() }
                let agent: AgentProviderKind = crossProvider ? .codexExec : .claudeCode
                _ = advertiseModel("test-native:high", agent: agent)
                defer { AgentModelCatalogRuntime.shared.invalidate(agent) }
                let before = fixture.session.selectedModelRaw
                let generation = fixture.session.saveRequestGeneration
                let result = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSetModel(
                    to: fixture.candidate, modelID: "explore",
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    availability: { .init() },
                    roleSelectionProvider: { _, _ in .init(agent: agent, modelRaw: "test-native:high") },
                    reauthorize: { revoked ? .managementRevoked : .committed }
                )
                if crossProvider {
                    guard case let .refused(_, message, _) = result else { return XCTFail("Cross-provider role must refuse") }
                    XCTAssertTrue(message.contains("same-agent"))
                } else if revoked {
                    guard case .blocked(.managementRevoked) = result else { return XCTFail("Original revoked lease must refuse") }
                } else {
                    guard case let .accepted(receipt) = result else { return XCTFail("Role must use real model commit") }
                    XCTAssertEqual(receipt.modelID, "claudeCode:test-native:high")
                    continue
                }
                XCTAssertEqual(fixture.session.selectedModelRaw, before)
                XCTAssertEqual(fixture.session.saveRequestGeneration, generation)
                XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            }
        }
    }

    func testModelRefusalOffersOnlyBoundedAdvertisedSameAgentAlternatives() async throws {
        let fixture = try makeFixture()
        let catalog = AgentModelCatalogRuntime.shared
        defer { catalog.invalidate(.claudeCode) }
        let options = (0 ..< 20).map { index in
            AgentModelOption(
                rawValue: "alternative-\(index)",
                displayName: "Alternative",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        }
        catalog.record(options, for: .claudeCode, generation: catalog.productionGeneration(for: .claudeCode))
        let before = fixture.session.selectedModelRaw
        let outcome = await setModel(fixture, modelID: "claudeCode:not-advertised")
        guard case let .refused(code, _, alternatives) = outcome else { return XCTFail("Expected catalog refusal") }
        XCTAssertEqual(code, "model_not_advertised")
        XCTAssertEqual(alternatives.count, 8)
        for id in alternatives {
            XCTAssertTrue(id.hasPrefix("claudeCode:"))
            XCTAssertNoThrow(try catalog.selection(id, availability: .init()))
        }
        XCTAssertEqual(fixture.session.selectedModelRaw, before)
    }

    func testSetModelChangesOnlyNextTurnConfigurationAndPreservesStagedHandoff() async throws {
        let fixture = try makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let modelID = advertiseModel()
        fixture.session.pendingHandoff = AgentModeViewModel.PendingHandoffState(
            payload: "staged handoff", createdAt: Date(timeIntervalSince1970: 10), sourceItemID: UUID(),
            defersProviderLockUntilSend: true, isStagedForSend: true
        )
        fixture.session.acpModelParameterSelections = [.init(
            providerID: .openCode, baseModelRaw: "vendor/old", kind: .thinking,
            configID: "effort", valueRaw: "high"
        )]
        fixture.session.codexConversationID = "preserved-thread"
        fixture.session.providerSessionID = "preserved-native"
        fixture.session.draftText = "local draft"
        let handoff = fixture.session.pendingHandoff
        let pins = fixture.session.acpModelParameterSelections
        let binding = fixture.session.persistentSessionBindingIdentity
        let saveGeneration = fixture.session.saveRequestGeneration
        let globals = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        guard case let .accepted(receipt) = await setModel(fixture, modelID: modelID) else {
            return XCTFail("Expected configuration acceptance")
        }
        XCTAssertTrue(receipt.changed)
        XCTAssertEqual(receipt.modelID, modelID)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, "high")
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, fixture.session.selectedModelRaw)
        XCTAssertEqual(fixture.viewModel.ui.composer.props.selectedModelRaw, fixture.session.selectedModelRaw)
        XCTAssertEqual(fixture.viewModel.ui.composer.props.selectedReasoningEffortDisplayName, "High")
        XCTAssertFalse(fixture.viewModel.isRestoringState)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertEqual(fixture.session.acpModelParameterSelections, pins)
        XCTAssertEqual(fixture.session.persistentSessionBindingIdentity, binding)
        XCTAssertEqual(fixture.session.codexConversationID, "preserved-thread")
        XCTAssertEqual(fixture.session.providerSessionID, "preserved-native")
        XCTAssertEqual(fixture.session.draftText, "local draft")
        XCTAssertEqual(UserDefaults.standard.dictionaryRepresentation() as NSDictionary, globals)
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertNil(fixture.session.runID)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration + 1)
        XCTAssertFalse(fixture.events.contains(.save), "Only schedule persistence; never flush inside set_model")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        guard case let .accepted(noop) = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected no-op") }
        XCTAssertFalse(noop.changed)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration + 1)
    }

    func testModelTabIndexTracksNestedEditsReplacementAmbiguityAndActiveWorkspace() throws {
        let fixture = try makeFixture()
        let manager = fixture.manager
        let workspaceID = fixture.candidate.workspaceID
        let tabID = fixture.candidate.tabID
        let original = try XCTUnwrap(manager.activeWorkspace)
        XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.activeAgentSessionID, fixture.candidate.sessionID)
        manager.workspaces[0].composeTabs.insert(ComposeTabState(id: UUID(), name: "Before"), at: 0)
        XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.activeAgentSessionID, fixture.candidate.sessionID)
        manager.workspaces[0].composeTabs.removeLast()
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
        manager.workspaces = [original]
        manager.workspaces[0].composeTabs.append(original.composeTabs[0])
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "Duplicate tabs are not last-wins")
        manager.workspaces = [original, original]
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "Duplicate workspaces are not last-wins")
        manager.workspaces = [original]
        XCTAssertNotNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
        manager.activeWorkspace = nil
        XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "An indexed inactive workspace is not a live model endpoint")
        manager.activeWorkspace = original
        XCTAssertNotNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
    }

    func testModelCandidatesUseConfigurationFreeProviderLabels() throws {
        let fixture = try makeFixture()
        for agent: AgentProviderKind in [.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
            fixture.session.selectedAgent = agent
            let candidate = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkModelCandidate(for: fixture.candidate.domainEndpoint))
            XCTAssertEqual(candidate.providerDisplayName, agent.rawValue, "Model admission must not load a compatible backend's configured display name")
            XCTAssertNil(candidate.locationLabel)
            XCTAssertEqual(candidate.domainEndpoint, fixture.candidate.domainEndpoint)
        }
    }

    func testSetModelRejectsCrossAgentBeforeColdCatalogueAdmission() async throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .codexExec
        AgentModelCatalogRuntime.shared.invalidate(.devin)
        let originalModel = fixture.session.selectedModelRaw
        let originalEffort = fixture.session.selectedReasoningEffortRaw
        let saveGeneration = fixture.session.saveRequestGeneration
        var fenceCount = 0
        let result = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSetModel(
            to: fixture.candidate, modelID: "devin:default",
            liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
            availability: { .init(devinAvailable: true) },
            reauthorize: {
                fenceCount += 1
                return .committed
            }
        )
        guard case let .refused(_, message, _) = result else { return XCTFail("Expected same-agent refusal") }
        XCTAssertTrue(message.contains("set_model cannot change agent kind (current: codexExec)"))
        XCTAssertTrue(message.contains("Usable same-agent model_ids:"))
        XCTAssertTrue(message.contains("roles_only: false"))
        XCTAssertEqual(fenceCount, 0)
        XCTAssertEqual(fixture.session.selectedModelRaw, originalModel)
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, originalEffort)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSetModelRejectsRuntimeBindingReplacementDuringFinalFence() async throws {
        let fixture = try makeFixture()
        let original = fixture.session.selectedModelRaw
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: modelID, fence: {
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            ))
            return .committed
        })
        guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Replaced binding must lose final fence") }
        XCTAssertEqual(fixture.session.selectedModelRaw, original)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSetModelUsesWriterWithoutPresentationAndDoesNotElectFromSidebar() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let runtime = fixture.viewModel.linkExecutionRuntime
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        let presentation = command.writer.scope.presentation
        let attachment = presentation.attach(fixture.session, presenter: TestAgentSessionPresenter())
        presentation.detach(attachment)
        let projectedModel = fixture.viewModel.selectedModelRaw
        let modelID = advertiseModel()
        let result = await setModel(fixture, modelID: modelID, fence: {
            // The sidebar is only a projection; the supplied liveness proof and runtime binding
            // remain current. It must not replace the exact writer's command admission.
            fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
            return .committed
        })
        guard case .accepted = result else { return XCTFail("Detached writer must commit configuration") }
        XCTAssertTrue(command.isCurrent)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, projectedModel, "Detached presentation is not required for the commit")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testProgrammaticComposerClaimIgnoresLocalWorkspaceSwitchAndSidebarProjection() throws {
        let fixture = try makeFixture()
        defer {
            fixture.viewModel.test_setWorkspaceSwitchInFlight(false)
            fixture.session.saveDebounceTask?.cancel()
        }
        let runtime = fixture.viewModel.linkExecutionRuntime
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        fixture.session.draftText = "untouched local draft"
        let generation = fixture.session.draftMutationGeneration
        fixture.viewModel.test_setWorkspaceSwitchInFlight(true)
        fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
        XCTAssertTrue(command.isCurrent)
        XCTAssertNil(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        let target = try XCTUnwrap(runtime.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        let claim = try XCTUnwrap(runtime.claimComposerSubmitAttempt(attempt))
        XCTAssertTrue(runtime.composerSubmitClaimIsCurrent(claim))
        XCTAssertEqual(fixture.session.draftText, "untouched local draft")
        XCTAssertEqual(fixture.session.draftMutationGeneration, generation)
        XCTAssertTrue(runtime.releaseComposerSubmitClaim(claim))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testTerminalMaterializationUsesWriterWhileSidebarMismatchStillRefusesPresentation() async throws {
        let fixture = try makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        let command = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(fixture.candidate))
        XCTAssertTrue(fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session))
        fixture.session.appendItem(.user("terminal request", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.session.appendItem(.assistant("terminal answer", sequenceIndex: fixture.session.nextSequenceIndex))
        let pending = fixture.session.derivedTranscriptRefreshTask
        fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
        XCTAssertTrue(command.isCurrent)
        XCTAssertFalse(fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session))

        command.writer.scope.observation.prepareTerminalPublication(for: fixture.session)
        XCTAssertNil(fixture.session.derivedTranscriptRefreshTask)
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: fixture.session)
        XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(
            for: fixture.session, projectionProtection: protection
        ))
        XCTAssertFalse(fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session))
        await pending?.value
    }

    func testSetModelRejectsRetirementDuringReauthorizationWithoutPartialCommit() async throws {
        let fixture = try makeFixture()
        let command = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(fixture.candidate))
        let beforeModel = fixture.session.selectedModelRaw
        let beforeEffort = fixture.session.selectedReasoningEffortRaw
        let beforeSave = fixture.session.saveRequestGeneration
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: modelID, fence: {
            command.writer.scope.beginRetirement()
            return .committed
        })
        guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Retirement must refuse new configuration") }
        XCTAssertTrue(command.writer.isCurrent)
        XCTAssertFalse(command.isCurrent)
        XCTAssertEqual(fixture.session.selectedModelRaw, beforeModel)
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, beforeEffort)
        XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testDelegatedEffortRequiresLeaseAndExactWriterAtCommit() throws {
        for boundary in ["current", "revoked", "rebound"] {
            let fixture = try makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            let runtime = fixture.viewModel.linkExecutionRuntime
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let beforeEffort = fixture.session.selectedReasoningEffortRaw
            let beforeClaudeEffort = fixture.session.selectedClaudeEffortRaw
            let beforeSave = fixture.session.saveRequestGeneration
            let effort = try XCTUnwrap(AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: fixture.session.selectedModelRaw, agentKind: fixture.session.selectedAgent
            ).map(\.rawValue).first { $0 != beforeClaudeEffort })
            let result = runtime.delegationSetReasoningEffort(command: command, effort: effort) {
                if boundary == "rebound" {
                    XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                        sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
                    ))
                }
                return boundary != "revoked"
            }
            if boundary == "current" {
                guard case .applied(changed: true, _) = result else { return XCTFail("Exact writer should accept effort") }
                XCTAssertEqual(fixture.session.selectedClaudeEffortRaw, effort)
                XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, effort)
                XCTAssertEqual(fixture.viewModel.selectedReasoningEffortRaw, effort)
                XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave + 1)
            } else {
                guard case .blocked = result else { return XCTFail("\(boundary) must refuse effort") }
                XCTAssertEqual(fixture.session.selectedClaudeEffortRaw, beforeClaudeEffort)
                XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, beforeEffort)
                XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave)
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelNoopStillRefusesBusyAndPostFenceReadinessLoss() async throws {
        let blockers: [(String, (AgentModeViewModel.TabSession) -> Void)] = [
            ("run", { $0.runState = .running }),
            ("follow-up", { $0.mcpFollowUpRunPending = true }),
            ("location", { $0.isChangingExecutionLocation = true })
        ]
        for (label, block) in blockers {
            for duringFence in [false, true] {
                let fixture = try makeFixture()
                let modelID = advertiseModel()
                fixture.session.selectedModelRaw = "test-native:high"
                fixture.session.selectedReasoningEffortRaw = "high"
                if !duringFence { block(fixture.session) }
                var fences = 0
                let result = await setModel(fixture, modelID: modelID, fence: {
                    fences += 1
                    if duringFence { block(fixture.session) }
                    return .committed
                })
                guard case .blocked(.targetNotIdle) = result else { return XCTFail("\(label): expected idle refusal") }
                XCTAssertEqual(fences, duringFence ? 1 : 0, label)
                XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
                XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
                fixture.session.runState = .idle
                fixture.session.mcpFollowUpRunPending = false
                fixture.session.isChangingExecutionLocation = false
            }
        }
        AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
    }

    func testSetModelRechecksCatalogueAndExactLivenessAfterFinalFence() async throws {
        for removeCatalogue in [false, true] {
            let fixture = try makeFixture()
            let before = fixture.session.selectedModelRaw
            let modelID = advertiseModel()
            var live = true
            let result = await setModel(fixture, modelID: modelID, liveness: {
                .init(observerEndpointIsLive: live, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }) {
                if removeCatalogue { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                else { live = false }
                return .committed
            }
            if removeCatalogue {
                guard case .refused = result else { return XCTFail("Missing catalogue must fail closed") }
            } else {
                guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Stale endpoint must fail closed") }
            }
            XCTAssertEqual(fixture.session.selectedModelRaw, before)
            XCTAssertFalse(fixture.events.contains(.save))
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelBackgroundSelectionDoesNotFocusOrOverwriteActiveBindings() async throws {
        let fixture = try makeFixture()
        let modelID = advertiseModel()
        defer { fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let otherTab = UUID()
        fixture.viewModel.test_setCurrentTabIDOverride(otherTab)
        let oldModel = fixture.viewModel.selectedModelRaw
        guard case .accepted = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected acceptance") }
        XCTAssertEqual(fixture.viewModel.currentTabID, otherTab)
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, oldModel)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
    }

    func testSetModelLosesToComposerClaimDuringFinalHop() async throws {
        let fixture = try makeFixture()
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let before = fixture.session.selectedModelRaw
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "local")
        let result = await setModel(fixture, modelID: modelID, fence: {
            guard case .claimed = fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                XCTFail("Fixture must acquire real composer claim")
                return .linkRevoked
            }
            return .committed
        })
        guard case .blocked(.targetNotIdle) = result else { return XCTFail("A concurrent ordinary send must win") }
        XCTAssertEqual(fixture.session.selectedModelRaw, before)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertFalse(fixture.events.contains(.save))
    }

    // MARK: - Fixture

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let events: LiveSendEventLog
        let driftHook: LiveSendDriftHook
        let codexEvents: LifecycleRecorder
    }

    /// Lets a test land a lifecycle change inside the delivery flush.
    ///
    /// The flush is the transaction's last await before provider dispatch, so it is exactly where a
    /// close, in-place rebind, or workspace switch can slip between the durable commit and the turn
    /// start.
    @MainActor
    final class LiveSendDriftHook {
        var duringDeliveryFlush: (() -> Void)?
    }

    private var retainedViewModels: [AgentModeViewModel] = []

    override func tearDown() {
        retainedViewModels.removeAll()
        super.tearDown()
    }

    private func makeFixture(
        saverBehavior: LiveSendEventLog.SaverBehavior = .succeed,
        acpProvider: AgentSessionLinkCapturingACPProvider? = nil,
        claudeSendFailure: NativeAgentRuntimeControllerError? = nil,
        claudeSupportsPhysicalSend: Bool = false
    ) throws -> Fixture {
        let events = LiveSendEventLog()
        let codexEvents = LifecycleRecorder()
        let driftHook = LiveSendDriftHook()
        let tabID = UUID()
        let fileManager = WorkspaceFilesViewModel()
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { acpProvider != nil }
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Cross-session send",
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)],
            activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace

        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                events.record(.providerControllerCreated)
                return LifecycleNoopCodexController(recorder: codexEvents)
            },
            claudeControllerFactory: { _, _, _, _ in
                events.record(.providerControllerCreated)
                return LiveSendStubNativeController(
                    supportsPhysicalSend: claudeSupportsPhysicalSend, sendFailure: claudeSendFailure,
                    onSendEntry: { events.record(.providerSendEntered) }, onSend: { events.record(.providerMessageSent) }
                )
            },
            acpProviderFactory: { _, _ in acpProvider },
            acpControllerFactory: { [weak self] provider, request in
                events.record(.providerControllerCreated)
                let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
                // A completed turn keeps its process alive for reuse. Register before any assertion can exit.
                self?.addTeardownBlock { await controller.shutdown() }
                return controller
            },
            // No real MCP policy work: the transaction only needs the runner to reach its provider
            // handoff, and a real installer would do network/process work in the background.
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: acpProvider == nil ? nil : prompt
        )
        retainedViewModels.append(viewModel)
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { agentSession, _, _ in
            let saveIndex = events.recordSave(items: agentSession.toLiveItems())
            // Runs *inside* the delivery flush, which is the only await between the durable commit
            // and provider dispatch. It is where a close, rebind, or workspace switch actually lands.
            if saveIndex == 0 { driftHook.duringDeliveryFlush?() }
            switch saverBehavior {
            case .succeed:
                break
            case .fail:
                throw LiveSendEventLog.SaveFailure()
            case .failFirst:
                if saveIndex == 0 { throw LiveSendEventLog.SaveFailure() }
            }
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString).json")
        }

        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        // This transaction starts from an existing restored session, not an unfinished allocation.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? session : nil,
            "The restored fixture must admit operations before exercising transaction gates"
        )
        let candidate = try XCTUnwrap(
            viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Build API",
                isWindowClosing: false
            ),
            "expected a live oversight endpoint candidate"
        )

        return Fixture(
            viewModel: viewModel,
            manager: manager,
            workspaceID: workspace.id,
            tabID: tabID,
            sessionID: sessionID,
            session: session,
            candidate: candidate,
            events: events,
            driftHook: driftHook,
            codexEvents: codexEvents
        )
    }

    /// A synthetic observer incarnation. The observer normally lives in another window, so these
    /// suites never need it to be locally resolvable — only stable and exact.
    private static let observerEndpoint = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2,
        workspaceID: UUID(),
        tabID: UUID(),
        sessionID: UUID(),
        persistentBindingGeneration: UUID(),
        bindingTransitionGeneration: 1
    )

    /// Both endpoints live and the target window open: the ordinary case.
    private static let liveLiveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true,
        targetEndpointIsLive: true,
        targetWindowIsClosing: false
    )

    private func makeRequest(
        message: String = "Please rerun the failing test.",
        workflow: AgentWorkflowDefinition? = nil
    ) -> AgentSessionLinkSendRequest {
        AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning",
            message: message,
            workflow: workflow
        )
    }

    private func send(
        _ fixture: Fixture,
        request: AgentSessionLinkSendRequest? = nil,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = { liveLiveness },
        commit: @escaping @MainActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkSendTransactionOutcome {
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformSend(
            to: fixture.candidate,
            request: request ?? makeRequest(),
            liveness: liveness,
            commitAuthorization: commit
        )
    }

    // MARK: - Durable acceptance and start reporting

    func testAgentsMapIdleVisualClaudeDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualCodexDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .codexExec, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualClaudeFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualCodexFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .codexExec, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualAntigravityDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualAntigravityFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualAntigravityLateFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .closeAfterPromptProof)
    }

    func testAgentsMapIdleVisualSecondaryRootChangeDuringInputPreparation() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .changeRootAfterAugmentation)
    }

    func testAgentsMapIdleVisualClaudeDefiniteNoWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .claudeDefiniteNoWrite)
    }

    func testAgentsMapIdleVisualClaudeUnconfirmedWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .claudeUnconfirmedWrite)
    }

    func testAgentsMapIdleVisualAntigravityFastPostWriteFailureStillDispatches() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpFastPostWriteFailure)
    }

    func testAgentsMapIdleVisualAntigravityPartialWriteReportsOutcomeUnknown() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpPartialWrite)
    }

    func testAgentsMapIdleVisualAntigravityPreWriteTransportFailureReportsDispatchFailed() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpPreWriteTransportFailure)
    }

    func testAgentsMapIdleVisualAntigravityDispatchesOnPromptWriteWhileTurnHeld() async throws {
        for metadata in [
            AgentExternalInputMetadata(origin: .agentsMap, clientLabel: "Agents Map"),
            AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>")
        ] {
            try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .heldACPTurn, metadata: metadata)
        }
    }

    func testAgentsMapIdleVisualAntigravityReusedSessionDispatchesOnPromptWriteWhileTurnHeld() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let log = directory.appendingPathComponent("rpc.jsonl")
        let gate = try AgentSessionLinkACPResponseGate(directory: directory)
        defer { gate.release() }
        let gatesJSON = try XCTUnwrap(String(
            data: JSONSerialization.data(withJSONObject: ["Second long turn": gate.path]),
            encoding: .utf8
        ))
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .antigravity,
            commandPath: script.path,
            environment: [
                "ACP_RPC_LOG": log.path,
                "ACP_HOLD_METHOD": "session/prompt",
                "ACP_RESPONSE_GATES_JSON": gatesJSON
            ]
        )
        let fixture = try makeFixture(acpProvider: provider, claudeSupportsPhysicalSend: false)
        fixture.session.selectedAgent = .antigravity
        let model = fixture.viewModel
        model.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }, expectedPIDPolicyArmer: { _ in true })
        let resident = try XCTUnwrap(model.mcpResidentTarget(sessionID: fixture.sessionID, requiringLoadedState: true))
        let writer = try XCTUnwrap(model.agentsMapResidentWriter(resident))
        let endpoint = resident.endpoint
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        let firstID = UUID()
        let firstReply = await model.agentsMapSubmitResidentTask(
            resident, incarnation: incarnation, requestID: firstID, text: "First quick turn",
            writer: writer, windowIsCurrent: { true }
        )
        guard case let .receipt(_, firstStatus, true, true, true, _, _, nil) = firstReply else {
            return XCTFail("Expected first turn to dispatch cleanly, got \(firstReply)")
        }
        XCTAssertEqual(firstStatus, .sent)
        // Run ownership clears before terminal publication finishes. A second send is still busy during that gap.
        try await AsyncTestWait.waitUntil("First Antigravity turn completed and released run ownership", timeout: 4) {
            fixture.session.runState == .completed
                && fixture.session.activeRunOwnership == nil
                && fixture.session.agentTask == nil
                && !fixture.session.terminalCommitInProgress
        }
        let reusedController = try XCTUnwrap(fixture.session.acpController)

        let secondID = UUID()
        let secondReply = try await awaitHeldACPDirectSend(gate: gate, session: fixture.session) {
            await model.agentsMapSubmitResidentTask(
                resident, incarnation: incarnation, requestID: secondID, text: "Second long turn",
                writer: writer, windowIsCurrent: { true }
            )
        }
        guard case let .receipt(id, status, accepted, persisted, dispatched, itemID, target, reason) = secondReply else {
            return XCTFail("Expected second receipt")
        }
        XCTAssertEqual(id, secondID)
        XCTAssertEqual(status, .sent)
        XCTAssertTrue(accepted)
        XCTAssertTrue(persisted)
        XCTAssertTrue(dispatched)
        XCTAssertEqual(target, incarnation)
        XCTAssertNil(reason)
        XCTAssertEqual(itemID, fixture.session.items.last { $0.kind == .user }?.id.uuidString)
        XCTAssertTrue(fixture.session.acpController === reusedController, "Turn 2 should reuse the live ACP controller")
        try await AsyncTestWait.waitUntil("Second Antigravity turn completed", timeout: 4) {
            fixture.session.runState == .completed
                && fixture.session.activeRunOwnership == nil
                && fixture.session.agentTask == nil
                && !fixture.session.terminalCommitInProgress
        }
    }

    private func awaitHeldACPDirectSend(
        gate: AgentSessionLinkACPResponseGate,
        session: AgentTabSession,
        submit: @escaping @MainActor () async -> AgentsMapDirectSend.Response
    ) async throws -> AgentsMapDirectSend.Response {
        var settledReply: AgentsMapDirectSend.Response?
        let submission = Task { @MainActor in
            settledReply = await submit()
        }
        defer {
            gate.release()
            submission.cancel()
        }
        try await gate.waitUntilEntered()
        try await AsyncTestWait.waitUntil("ACP direct send settled while session/prompt was held", timeout: 4) {
            settledReply != nil
        }
        XCTAssertTrue(session.runState.isActive, "ACP direct send must settle while session/prompt is still held open")
        return try XCTUnwrap(settledReply)
    }

    func testExternalClientIdleVisualDispatchAcrossProviders() async throws {
        for agent in [AgentProviderKind.claudeCode, .codexExec, .antigravity] {
            try await assertAgentsMapIdleDispatch(agent: agent, scenario: .dispatch, metadata: .init(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>"))
        }
    }

    private enum VisualDispatchScenario {
        case dispatch, closeDuringConstruction, closeAfterPromptProof, changeRootAfterAugmentation
        case claudeDefiniteNoWrite, claudeUnconfirmedWrite
        case acpFastPostWriteFailure, acpPartialWrite, acpPreWriteTransportFailure, heldACPTurn

        var expectedDispatch: Bool {
            self == .dispatch || self == .heldACPTurn || self == .acpFastPostWriteFailure
        }

        var expectedWrite: Bool {
            expectedDispatch || self == .claudeUnconfirmedWrite
        }

        var expectedAmbiguous: Bool {
            self == .claudeUnconfirmedWrite || self == .acpPartialWrite
        }

        var expectedReason: AgentsMapDirectSend.Reason? {
            if expectedDispatch { return nil }
            if expectedAmbiguous { return .init(.outcomeUnknown, acceptanceUnknown: true) }
            return .init(.dispatchFailed)
        }
    }

    private func assertAgentsMapIdleDispatch(
        agent: AgentProviderKind,
        scenario: VisualDispatchScenario,
        metadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map")
    ) async throws {
        let provider: AgentSessionLinkCapturingACPProvider?
        var rpcLog: URL?
        var gate: AgentSessionLinkACPResponseGate?
        if agent == .antigravity {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
            let script = try AgentSessionLinkACPServerScript.write(to: directory)
            let log = directory.appendingPathComponent("rpc.jsonl")
            rpcLog = log
            var environment = ["ACP_RPC_LOG": log.path]
            if scenario == .acpFastPostWriteFailure { environment["ACP_FAIL_METHOD"] = "session/prompt" }
            if scenario == .acpPartialWrite { environment["ACP_DROP_PROMPT_AFTER_PARTIAL_READ"] = "1" }
            if scenario == .acpPreWriteTransportFailure {
                environment["ACP_ADVERTISE_DEFAULT_MODE"] = "1"
                environment["ACP_CLOSE_STDIN_ON_NEW"] = "1"
            }
            if scenario == .heldACPTurn {
                let responseGate = try AgentSessionLinkACPResponseGate(directory: directory)
                gate = responseGate
                environment["ACP_HOLD_METHOD"] = "session/prompt"
                environment["ACP_RESPONSE_GATE"] = responseGate.path
            }
            provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: environment)
        } else { provider = nil }
        defer { gate?.release() }
        let claudeFailure: NativeAgentRuntimeControllerError? = switch scenario {
        case .claudeDefiniteNoWrite: .configurationNotCurrent
        case .claudeUnconfirmedWrite: .inputWriteFailed("injected ambiguous write")
        default: nil
        }
        let fixture = try makeFixture(acpProvider: provider, claudeSendFailure: claudeFailure, claudeSupportsPhysicalSend: agent == .claudeCode)
        fixture.session.selectedAgent = agent
        if scenario == .acpPreWriteTransportFailure {
            fixture.session.permissionProfile = .providerOverride(.antigravity(.default))
        }
        let model = fixture.viewModel
        // The real run service still owns startup and dispatch. Supply the fake MCP transport's
        // routing acknowledgement and PID-policy arming, not an override of run acceptance.
        model.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }, expectedPIDPolicyArmer: { _ in true })
        let resident = try XCTUnwrap(model.mcpResidentTarget(sessionID: fixture.sessionID, requiringLoadedState: true))
        let writer = try XCTUnwrap(model.agentsMapResidentWriter(resident))
        let endpoint = resident.endpoint
        if agent == .claudeCode {
            let connectionID = UUID()
            model.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
                guard windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
                return .init(
                    runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                )
            }
            model.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
                token.connectionID == connectionID && tabID == endpoint.tabID
            }
        }
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        var windowCurrent = true
        var driftReached = false
        if scenario == .closeAfterPromptProof {
            model.runService.testAtACPStartupBoundary = { boundary in
                if boundary == .providerInputProved {
                    driftReached = true
                    windowCurrent = false
                }
            }
        }
        if scenario == .changeRootAfterAugmentation {
            let primary = FileManager.default.currentDirectoryPath
            let secondary = try XCTUnwrap(rpcLog?.deletingLastPathComponent().path)
            let index = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            fixture.manager.workspaces[index].repoPaths = [primary, secondary]
            XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [primary, secondary])
            model.test_afterProviderInputAugmentation = {
                driftReached = true
                fixture.manager.workspaces[index].repoPaths = [primary]
                XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [primary])
                XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.workspaceID)
                XCTAssertTrue(writer.isCurrent)
            }
        }
        defer {
            model.runService.testAtACPStartupBoundary = nil
            model.test_afterProviderInputAugmentation = nil
        }
        let requestID = UUID()
        let text = scenario == .acpPartialWrite ? String(repeating: "x", count: 256 * 1024) : "Run the test"
        let submitDirect: @MainActor () async -> AgentsMapDirectSend.Response = {
            await model.agentsMapSubmitResidentTask(
                resident, incarnation: incarnation, requestID: requestID, text: text, writer: writer, externalInputMetadata: metadata,
                windowIsCurrent: {
                    windowCurrent && (scenario != .closeDuringConstruction || !fixture.events.contains(.providerControllerCreated))
                }
            )
        }
        let reply: AgentsMapDirectSend.Response = if let gate {
            try await awaitHeldACPDirectSend(gate: gate, session: fixture.session, submit: submitDirect)
        } else {
            await submitDirect()
        }
        guard case let .receipt(id, status, accepted, persisted, dispatched, itemID, target, reason) = reply else {
            return XCTFail("Expected receipt")
        }
        XCTAssertEqual(id, requestID)
        XCTAssertEqual(status, scenario.expectedDispatch ? .sent : .error, "\(fixture.session.items.filter { $0.kind == .error }.map(\.text))")
        XCTAssertTrue(accepted)
        XCTAssertTrue(persisted)
        XCTAssertEqual(dispatched, scenario.expectedDispatch)
        XCTAssertEqual(target, incarnation)
        XCTAssertEqual(reason, scenario.expectedReason)
        let row = try XCTUnwrap(fixture.session.items.last { $0.kind == .user })
        XCTAssertEqual(itemID, row.id.uuidString)
        XCTAssertEqual(row.text, text)
        XCTAssertEqual(row.externalInputMetadata, metadata)
        XCTAssertNil(row.userInputOrigin)
        if scenario.expectedDispatch {
            XCTAssertTrue(row.dispatchedProviderText?.contains(AgentSessionMCPRuntime.externalClientMessageFrame(text, context: metadata.context)) == true)
        }
        XCTAssertEqual(fixture.events.contains(.providerControllerCreated), scenario != .changeRootAfterAugmentation)
        if scenario == .closeAfterPromptProof || scenario == .changeRootAfterAugmentation { XCTAssertTrue(driftReached) }
        XCTAssertTrue(fixture.events.saveHappenedBeforeProviderStart())
        if scenario.expectedWrite, gate == nil, rpcLog != nil {
            try await AsyncTestWait.waitUntil("Scripted ACP prompt reached its terminal state", timeout: 4) {
                fixture.session.agentTask == nil && !fixture.session.runState.isActive
            }
            XCTAssertEqual(fixture.session.runState, scenario == .acpFastPostWriteFailure ? .failed : .completed)
        }
        let sends: Int
        if let rpcLog {
            let trace = (try? String(contentsOf: rpcLog, encoding: .utf8)) ?? ""
            let requestMethods: [String] = trace.split(separator: "\n").compactMap { line in
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      object["direction"] as? String == "request", let request = object["payload"] as? [String: Any] else { return nil }
                return request["method"] as? String
            }
            if scenario == .acpPreWriteTransportFailure {
                XCTAssertTrue(requestMethods.contains("session/new"), "Bootstrap should finish before the zero-byte EPIPE on session/prompt")
                XCTAssertFalse(requestMethods.contains("session/set_config_option"))
            }
            sends = requestMethods.count { $0 == "session/prompt" }
        } else if agent == .codexExec {
            sends = fixture.codexEvents.events.count(where: { $0 == "codex:send" })
        } else {
            sends = fixture.events.count(.providerMessageSent)
        }
        XCTAssertEqual(sends, scenario.expectedWrite ? 1 : 0)
        if agent == .claudeCode {
            XCTAssertEqual(fixture.events.contains(.providerSendEntered), scenario != .closeDuringConstruction)
        }
        await model.runService.cancelRun(tabID: fixture.tabID, session: fixture.session, completion: .terminalTeardownCompleted)
    }

    func testDirectManagedHostPersistenceBoundarySurvivesRollback() async throws {
        let f = try makeFixture(saverBehavior: .failFirst)
        _ = f.session.beginRunAttempt(source: "direct-host-terminal-window")
        let target = try XCTUnwrap(f.viewModel.makeComposerSubmitTarget(tabID: f.tabID, session: f.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        guard case let .claimed(claim) = f.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
            return XCTFail("Expected direct-host claim")
        }
        // Same persistence/start seam used by managed-host submissions, without fabricated link authority.
        let outcome = await f.viewModel.linkExecutionRuntime.persistAndStartNoncomposerTurn(
            session: f.session, tabID: f.tabID, workspaceID: f.workspaceID, claim: claim,
            displayText: "programmatic task", providerMessage: "programmatic task", workflow: nil,
            attribution: nil, stopFence: AgentRunStartStopFence(session: f.session), dispatchIsCurrent: { true }
        )
        guard case .blocked = outcome else { return XCTFail("Expected persistence rollback") }
        XCTAssertFalse(f.session.items.contains { $0.kind == .user })
        XCTAssertFalse(f.events.contains(.providerControllerCreated))
    }

    func testSavedInstructionReportsWhyItsProviderStartWasWithheld() async throws {
        struct CarrierMoved: LocalizedError {
            var errorDescription: String? {
                "The originating carrier moved."
            }
        }
        let cases: [(revalidate: @MainActor () async throws -> Void, isCurrent: Bool, expected: AgentPersistedStartRefusal)] = [
            ({ throw CarrierMoved() }, true, .admissionRevoked("The originating carrier moved.")),
            ({ throw CancellationError() }, true, .requestCancelled),
            ({}, false, .targetChanged)
        ]
        for (revalidate, isCurrent, expected) in cases {
            let f = try makeFixture()
            f.session.runState = .failed
            let target = try XCTUnwrap(f.viewModel.makeComposerSubmitTarget(tabID: f.tabID, session: f.session))
            let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
            guard case let .claimed(claim) = f.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                return XCTFail("Expected a claim")
            }
            let outcome = await f.viewModel.linkExecutionRuntime.persistAndStartNoncomposerTurn(
                session: f.session, tabID: f.tabID, workspaceID: f.workspaceID, claim: claim,
                displayText: "task", providerMessage: "task", workflow: nil, attribution: nil,
                stopFence: AgentRunStartStopFence(session: f.session),
                revalidateBeforeDispatch: revalidate, dispatchIsCurrent: { isCurrent }
            )
            guard case let .delivered(delivery) = outcome else { return XCTFail("Expected a saved row, got \(outcome)") }
            XCTAssertEqual(delivery.deliveryState, .persisted)
            XCTAssertEqual(delivery.startRefusal, expected)
            XCTAssertEqual(f.session.runState, .failed)
            XCTAssertFalse(delivery.confirmsRunAttempt(sessionState: f.session.runState))
            XCTAssertNil(f.session.activeComposerSubmitAttempt)
            XCTAssertFalse(f.events.contains(.providerControllerCreated))
            if case let .admissionRevoked(reason) = expected {
                XCTAssertEqual(
                    delivery.notStartedMessage(subject: "The instruction"),
                    "The instruction was saved, but the originating run did not start: \(reason)"
                )
            }
        }
    }

    func testReadOnlySubscriptionRefusesLinkedSendBeforeTranscriptMutation() async throws {
        for changesDuringAuthorization in [false, true] {
            let fixture = try makeFixture()
            if !changesDuringAuthorization { fixture.session.subscriptionAccountBinding = .detached }
            var authorizationCount = 0
            let outcome = await send(fixture, commit: {
                authorizationCount += 1
                if changesDuringAuthorization { fixture.session.subscriptionAccountBinding = .detached }
                return .committed
            })
            XCTAssertEqual(outcome, .blocked(.targetSubscriptionReadOnly))
            XCTAssertEqual(authorizationCount, changesDuringAuthorization ? 1 : 0)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertFalse(fixture.events.contains(.save))
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testDeliversAttributedRowDurablyBeforeProviderStart() async throws {
        let fixture = try makeFixture()
        let request = makeRequest()

        let outcome = await send(fixture, request: request)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        XCTAssertTrue(delivery.confirmsRunAttempt(sessionState: fixture.session.runState))

        let userRows = fixture.session.items.filter { $0.kind == .user }
        XCTAssertEqual(userRows.count, 1)
        let row = try XCTUnwrap(userRows.first)
        XCTAssertEqual(row.id, delivery.targetItemID)
        XCTAssertEqual(row.text, request.message, "The row stores the raw message, not the envelope.")
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.linkID, request.linkID)
        XCTAssertEqual(row.crossSessionAttribution?.sourceName, "Planning")
        XCTAssertEqual(row.dispatchedProviderText, AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: request.observerSessionID, sourceName: request.observerDisplayName,
            linkID: request.linkID, linkGeneration: request.linkGeneration,
            message: request.message, framing: .coordination
        ))

        // Persistence is the delivery linearization point: the durable payload already contained the
        // attributed row, and it committed before the provider controller was ever created.
        XCTAssertTrue(
            fixture.events.savedItemsContainAttributedRow(id: row.id),
            "The attributed row must be inside the durable payload, not saved afterwards"
        )
        XCTAssertTrue(
            fixture.events.saveHappenedBeforeProviderStart(),
            "Provider start must never precede durable persistence"
        )
    }

    /// Delivery needs no proof about the caller's own turn, and the row it commits is still
    /// structurally attributed to the exact granted observer.
    ///
    /// The user's direct grant is the delegation, so the same request that would once have been
    /// refused as "not started by your own user" now commits — while attribution, which is what stops
    /// an observer from speaking as the target's user, is unchanged.
    func testDeliveryNeedsNoLocalTurnProofAndStaysStructurallyAttributed() async throws {
        let fixture = try makeFixture()
        let request = AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning",
            message: "ping back",
            workflow: nil
        )

        let outcome = await send(fixture, request: request)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a durable delivery, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(row.text, "ping back")
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.linkID, request.linkID)
        XCTAssertTrue(fixture.events.savedItemsContainAttributedRow(id: row.id))
    }

    /// Regression for the non-Codex reporting gap: `AgentModeRunComposition.startRun` returns `nil` for
    /// both success and pre-start failure on Claude/ACP/headless, so an unresolvable execution
    /// workspace used to be reported to the observer as `run_started`.
    func testNonCodexPreProviderStartFailureReportsRunStartFailed() async throws {
        let fixture = try makeFixture()
        fixture.session.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: UUID().uuidString,
                repositoryID: "repo",
                repoKey: "repo",
                logicalRootPath: FileManager.default.currentDirectoryPath,
                worktreeID: "missing",
                worktreeRootPath: "/var/empty/repoprompt-missing-worktree-\(UUID().uuidString)",
                source: "test"
            )
        ]

        let outcome = await send(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(
            delivery.deliveryState,
            .runStartFailed,
            "A non-Codex run rejected before provider startup must not be reported as started"
        )
        XCTAssertTrue(delivery.confirmsRunAttempt(sessionState: .failed))
        XCTAssertFalse(delivery.confirmsRunAttempt(sessionState: .idle))
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "No provider should have been created"
        )
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.kind == .user }),
            1,
            "The durably accepted row is preserved after a start failure"
        )
    }

    // MARK: - Non-consumption of next-local-composer state

    func testLeavesWorkflowInterviewAndPendingHandoffUntouched() async throws {
        let fixture = try makeFixture()
        let workflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Review",
            iconName: "checkmark",
            template: "<workflow>{{input}}</workflow>"
        )
        fixture.session.selectedWorkflow = workflow
        fixture.viewModel.selectedWorkflow = workflow
        fixture.viewModel.interviewFirst = true
        fixture.session.pendingHandoff = AgentModeViewModel.PendingHandoffState(
            payload: "<forked_session>prior context</forked_session>",
            createdAt: Date(timeIntervalSince1970: 10),
            sourceItemID: UUID(),
            defersProviderLockUntilSend: true,
            isStagedForSend: false
        )
        let handoffBefore = fixture.session.pendingHandoff

        // A leading slash would be a skill invocation in a local composer send.
        let request = makeRequest(message: "/deploy staging now")
        let outcome = await send(fixture, request: request)

        guard case .delivered = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }

        XCTAssertEqual(
            fixture.session.selectedWorkflow,
            workflow,
            "A cross-session send must not consume the target's staged Workflow"
        )
        XCTAssertTrue(
            fixture.viewModel.interviewFirst,
            "A cross-session send must not consume the target's Interview toggle"
        )
        XCTAssertEqual(
            fixture.session.pendingHandoff,
            handoffBefore,
            "The staged handoff belongs to the target's next local send: not prepended, not staged, not cleared"
        )
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        XCTAssertTrue(fixture.session.pendingHandoff.defersProviderLockUntilSend)

        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(
            row.text,
            "/deploy staging now",
            "The row is the raw message: no workflow wrapper, no interview block, no slash expansion"
        )
        XCTAssertNil(row.workflow, "A cross-session row must not be badged with the target's workflow")
    }

    /// A per-message workflow is applied to the provider payload and to nothing else.
    ///
    /// The target's composer selection is not saved-and-restored around the send — it is never read
    /// or written at all, which is what makes preservation structural rather than a cleanup step a
    /// failure path could skip.
    func testPerMessageWorkflowWrapsTheEnvelopeWithoutBecomingComposerState() async throws {
        let fixture = try makeFixture()
        let targetOwnWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Target choice",
            iconName: "checkmark",
            template: "TARGET-TEMPLATE $ARGUMENTS"
        )
        fixture.session.selectedWorkflow = targetOwnWorkflow
        fixture.viewModel.selectedWorkflow = targetOwnWorkflow

        let override = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Sender choice",
            iconName: "wand.and.stars",
            template: "OVERRIDE-PREFIX\n$ARGUMENTS\nOVERRIDE-SUFFIX"
        )
        let request = makeRequest(message: "Please rerun the failing test.", workflow: override)

        let outcome = await send(fixture, request: request)

        guard case .delivered = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(
            fixture.session.selectedWorkflow,
            targetOwnWorkflow,
            "A one-shot workflow must not replace what the target's own user selected"
        )
        XCTAssertEqual(fixture.viewModel.selectedWorkflow, targetOwnWorkflow)

        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(row.text, request.message, "The row still stores the raw message")
        XCTAssertFalse(
            row.text.contains("OVERRIDE-PREFIX"),
            "The workflow belongs to the provider payload, not to the stored transcript text"
        )
        XCTAssertEqual(
            row.workflow,
            override,
            "The attributed row is badged with the workflow this turn actually ran under"
        )
    }

    // MARK: - Races and refusals

    func testWorkflowWithdrawalBeforeRowAndDuringSave() async throws {
        let tools = ToolAvailabilityStore.shared
        let wasEnabled = tools.isEnabled("git")
        await tools.toggle("git", enabled: true)
        addTeardownBlock { await tools.toggle("git", enabled: wasEnabled) }
        for duringSave in [false, true] {
            let fixture = try makeFixture()
            await tools.toggle("git", enabled: true)
            let request = makeRequest(workflow: AgentWorkflow.review.definition)
            if duringSave {
                let persistence = fixture.viewModel.runtimeHost.scope.persistence
                let saver = persistence.saver
                persistence.saver = { payload, workspace, count in
                    let url = try await saver(payload, workspace, count)
                    await tools.toggle("git", enabled: false)
                    return url
                }
            }
            let result = await send(fixture, request: request, commit: {
                if !duringSave { await tools.toggle("git", enabled: false) }
                return .committed
            })
            if duringSave {
                guard case let .delivered(delivery) = result else { return XCTFail("Expected a durable receipt, got \(result)") }
                XCTAssertEqual(delivery.deliveryState, .persisted)
                XCTAssertTrue(fixture.events.savedItemsContainAttributedRow(id: delivery.targetItemID))
            } else {
                XCTAssertEqual(result, .blocked(.workflowUnavailable))
                XCTAssertTrue(fixture.session.items.isEmpty)
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        }
    }

    func testLosingTheLocalComposerClaimRefusesWithoutMutating() async throws {
        let fixture = try makeFixture()
        let target = try XCTUnwrap(
            fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session)
        )
        let localAttempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: "local user text"
        )
        guard case .claimed = fixture.viewModel.claimComposerSubmitAttempt(
            localAttempt,
            requireActiveTabOwnership: false
        ) else {
            return XCTFail("Expected the local submit to win the claim")
        }

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.targetNotIdle))
        XCTAssertTrue(fixture.session.items.isEmpty, "A lost claim must mutate nothing")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testPersistenceFailureRollsBackTheStagedRowAndStartsNoRun() async throws {
        // The delivery flush fails and the compensating rollback flush succeeds, so the durable copy
        // provably does not contain the row and the key is safe to retry.
        let fixture = try makeFixture(saverBehavior: .failFirst)

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceFailed))
        XCTAssertTrue(
            fixture.session.items.isEmpty,
            "A failed durable commit must roll the staged row back out of the transcript"
        )
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "Persistence failure must start no provider turn"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim must be released")
    }

    /// Regression: an unconfirmable rollback must not report a plain retryable persistence failure.
    ///
    /// The failed delivery flush may already have written the row. If the compensating flush also
    /// fails, the durable state is unknown, and reporting `persistence_failed` would release the
    /// idempotency key for a retry that could produce a second copy of the same logical message.
    func testUnconfirmableRollbackReportsAnIndeterminateOutcomeRatherThanARetryableFailure()
        async throws
    {
        let fixture = try makeFixture(saverBehavior: .fail)

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        XCTAssertFalse(
            AgentSessionLinkSendFailure.persistenceIndeterminate.isRetryable,
            "An indeterminate durable outcome must never be advertised as retryable"
        )
        XCTAssertTrue(
            AgentSessionLinkSendFailure.persistenceIndeterminate.isDeliveryIndeterminate
        )
        XCTAssertTrue(
            fixture.session.items.isEmpty,
            "The in-memory rollback still runs even when it cannot be durably confirmed"
        )
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testStopDuringImmediateDeliveryFlushPreventsDispatch() async throws {
        let fixture = try makeFixture()
        fixture.driftHook.duringDeliveryFlush = {
            fixture.session.stopState.invalidateScheduledStarts()
        }
        let outcome = await send(fixture)
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("expected durable-only delivery, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testInternalCancellationFencesDeferredStartsWithoutRevokingLocalQueuedInput() throws {
        let fixture = try makeFixture()
        let fence = AgentRunStartStopFence(session: fixture.session)
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .internalLifecycle
        )
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .executionLocationChange, origin: .explicitStop
        )
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .runtimeShutdown, origin: .internalLifecycle
        )
        XCTAssertFalse(fence.permitsStart(of: fixture.session))
        XCTAssertTrue(fence.permitsQueuedDelivery(to: fixture.session))
        fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .explicitStop
        )
        XCTAssertFalse(fence.permitsQueuedDelivery(to: fixture.session))
    }

    func testManagedStopRejectsImmediateSendBeforeAuthorization() async throws {
        let fixture = try makeFixture()
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let stopID = UUID()
        XCTAssertTrue(fixture.session.stopState.claimManagedStop(id: stopID, binding: binding))
        defer { XCTAssertTrue(fixture.session.stopState.releaseManagedStop(id: stopID, binding: binding)) }
        let outcome = await send(fixture, commit: {
            XCTFail("An in-flight Stop must prevent delivery authorization")
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.targetStopped))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testEndpointDriftAfterTheCommitFenceAbortsBeforeMutating() async throws {
        let fixture = try makeFixture()

        let outcome = await send(fixture, commit: { [fixture] in
            // Rebind the runtime writer, not merely its sidebar projection, while the fence waits.
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            ))
            return .committed
        })

        XCTAssertEqual(outcome, .blocked(.endpointPostSession))
        XCTAssertTrue(fixture.session.items.isEmpty, "A drifted endpoint must never receive the row")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    /// Regression: the delivery flush awaits, so the admitted target must be re-proven after it.
    ///
    /// `startAgentRun(tabID:)` acts on whatever occupies the tab *now*. An in-place rebind during the
    /// flush left the previously admitted facts unchecked, so the observer's turn could be dispatched
    /// against a replacement binding the grant never covered. Writer loss also prevents a qualified
    /// save acknowledgement or compensating mutation of the successor: report uncertainty, retain
    /// the staged row and withhold provider start.
    func testWriterDriftDuringTheDeliveryFlushRetainsTheRowWithoutAcknowledgingOrStarting() async throws {
        let fixture = try makeFixture()
        fixture.driftHook.duringDeliveryFlush = { [fixture] in
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            ))
        }

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.kind == .user }))
        XCTAssertNotNil(row.crossSessionAttribution, "Writer loss must not compensate against the replacement binding")
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "No provider turn may start against a binding that replaced the admitted one"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim must be released")
        XCTAssertNil(
            row.dispatchedProviderText,
            "An unacknowledged row must never be handed to the provider"
        )
    }

    func testDeliveryQueuedBehindSaveKeepsItsOriginalWriter() async throws {
        for drift in ["reacquired", "replacement", "retiring"] {
            let fixture = try makeFixture()
            let runtime = fixture.viewModel.linkExecutionRuntime
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let scope = command.writer.scope
            let persistence = scope.persistence
            let staged = expectation(description: "attributed row staged before required-save queue wait")
            var observedRow = false
            let attachment = scope.presentation.attach(fixture.session, presenter: TestAgentSessionPresenter(
                binding: { session in
                    if !observedRow, session.items.contains(where: { $0.crossSessionAttribution != nil }) {
                        observedRow = true
                        staged.fulfill()
                    }
                }
            ))
            XCTAssertTrue(persistence.queue.begin(sessionID: fixture.sessionID))
            var ownsQueueSlot = true
            var successor: AgentTabSession?
            let delivery = Task { await self.send(fixture) }
            defer {
                if ownsQueueSlot { _ = persistence.queue.finish(sessionID: fixture.sessionID) }
                delivery.cancel()
                fixture.session.saveDebounceTask?.cancel()
                successor?.saveDebounceTask?.cancel()
                scope.presentation.detach(attachment)
            }
            await fulfillment(of: [staged], timeout: 3)
            XCTAssertFalse(fixture.events.contains(.save))
            switch drift {
            case "reacquired":
                scope.replaceSessions([:])
                scope.replaceSessions([fixture.tabID: fixture.session])
            case "replacement":
                let next = scope.makeSession(tabID: fixture.tabID)
                try next.installPersistentSessionBinding(XCTUnwrap(fixture.session.persistentSessionBindingIdentity))
                next.recordRestorationAuthoritative(.persistedPayloadApplied)
                next.isDirty = false
                successor = next
                scope.replaceSessions([fixture.tabID: next])
            default:
                scope.beginRetirement()
            }
            XCTAssertFalse(command.isCurrent)
            XCTAssertEqual(command.writer.isCurrent, drift == "retiring")
            _ = persistence.queue.finish(sessionID: fixture.sessionID)
            ownsQueueSlot = false
            let outcome = await delivery.value
            if drift == "retiring" {
                guard case let .delivered(receipt) = outcome else { return XCTFail("An original retiring writer retains its final-write capability") }
                XCTAssertEqual(receipt.deliveryState, .persisted)
                XCTAssertEqual(fixture.events.count(.save), 1)
            } else {
                XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
                XCTAssertFalse(fixture.events.contains(.save), "The waiting send must not persist through a replacement claim")
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertNotNil(fixture.session.items.first(where: { $0.crossSessionAttribution != nil }))
            if let successor {
                XCTAssertTrue(successor.items.isEmpty)
                XCTAssertFalse(successor.isDirty)
            }
        }
    }

    // MARK: - Host-backed liveness across the committed send

    /// Regression: an observer rebind/close between the commit fence and the transcript append must
    /// not produce a durable row or a provider dispatch.
    ///
    /// The request used to carry only the observer's session UUID and the transaction only ever
    /// revalidated the *target*, so nothing could notice the granted observer incarnation vanishing
    /// across the commit's suspension.
    func testObserverEndpointLossAfterTheCommitFenceDeliversNothing() async throws {
        let fixture = try makeFixture()
        var observerIsLive = true

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: observerIsLive,
                    targetEndpointIsLive: true,
                    targetWindowIsClosing: false
                )
            },
            commit: {
                // The observer rebinds or closes while the authority commit is in flight.
                observerIsLive = false
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostObserver))
        XCTAssertTrue(fixture.session.items.isEmpty, "no row may exist for a vanished observer")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testEndpointSubreasonDistinguishesWindowRoutingFromProbeTeardown() {
        let closingWindow = AgentSessionLinkSendLiveness(
            observerEndpointIsLive: true,
            targetEndpointIsLive: false,
            targetWindowIsClosing: true
        )
        XCTAssertEqual(AgentSessionLinkSendFailure.invalidated(closingWindow), .endpointWindow)
        XCTAssertEqual(
            AgentSessionLinkSendFailure.invalidated(closingWindow, postCommit: true),
            .endpointPostWindow
        )
        XCTAssertEqual(AgentSessionLinkSendFailure.invalidated(.unavailable), .endpointProbeHost)
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointHost.subreason, "host")
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointProbeHost.subreason, "probe_host")
    }

    func testUnavailableHostProbeAfterCommitDeliversNothing() async throws {
        let fixture = try makeFixture()
        var hostAvailable = true

        let outcome = await send(
            fixture,
            liveness: { hostAvailable ? Self.liveLiveness : .unavailable },
            commit: {
                hostAvailable = false
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointProbeHost))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testClaimLostDuringCommitReportsClaimWithoutDelivering() async throws {
        let fixture = try makeFixture()
        let outcome = await send(fixture, commit: { [fixture] in
            fixture.session.activeComposerSubmitAttempt = nil
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.endpointClaim))
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointClaim.wireResult, "endpoint_invalidated")
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointClaim.subreason, "claim")
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    /// Regression: the target *window* entering its closing state must block before the append.
    ///
    /// The transaction runs on the target's view model, which cannot see its own window's teardown
    /// flag; it used to assert `isClosing: false` unconditionally.
    func testTargetWindowClosingAfterTheCommitFenceDeliversNothing() async throws {
        let fixture = try makeFixture()
        var windowIsClosing = false

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: true,
                    targetEndpointIsLive: !windowIsClosing,
                    targetWindowIsClosing: windowIsClosing
                )
            },
            commit: {
                windowIsClosing = true
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostWindow))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    /// A window already closing at admission is refused with no mutation at all.
    func testTargetWindowAlreadyClosingRefusesBeforeTheCommitFence() async throws {
        let fixture = try makeFixture()
        var commitCalls = 0

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: true,
                    targetEndpointIsLive: false,
                    targetWindowIsClosing: true
                )
            },
            commit: {
                commitCalls += 1
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointWindow))
        XCTAssertEqual(commitCalls, 0, "a closing target window must not even consume the commit fence")
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
    }

    /// Regression: after the persistence await, endpoint/window liveness still gates provider start.
    ///
    /// The row is already durably the target's, so drift retains the delivery and withholds only the
    /// turn — rolling back here would contradict the linearization point.
    func testEndpointLossDuringTheDeliveryFlushRetainsTheRowButStartsNoProvider() async throws {
        let fixture = try makeFixture()
        var observerIsLive = true
        fixture.driftHook.duringDeliveryFlush = { observerIsLive = false }

        let outcome = await send(fixture, liveness: {
            AgentSessionLinkSendLiveness(
                observerEndpointIsLive: observerIsLive,
                targetEndpointIsLive: true,
                targetWindowIsClosing: false
            )
        })

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected the durable delivery to be retained, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "no provider turn may start once an endpoint of the grant is gone"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    /// The exact granted observer incarnation travels with the request, not just its session UUID.
    func testRequestCarriesTheExactObserverIncarnation() async throws {
        let fixture = try makeFixture()
        let request = makeRequest()

        XCTAssertEqual(request.observerEndpoint, Self.observerEndpoint)
        XCTAssertEqual(
            request.observerSessionID,
            Self.observerEndpoint.sessionID,
            "attribution stays session-scoped while the fences get the full identity"
        )

        let outcome = await send(fixture, request: request)
        guard case .delivered = outcome else { return XCTFail("expected delivery, got \(outcome)") }
        let attributed = try XCTUnwrap(fixture.session.items.first)
        XCTAssertEqual(
            attributed.crossSessionAttribution?.sourceSessionID,
            Self.observerEndpoint.sessionID
        )
    }

    func testRevocationAtTheCommitFenceLeavesTheTargetUntouched() async throws {
        let fixture = try makeFixture()

        let outcome = await send(fixture, commit: { .linkRevoked })

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }
}

// MARK: - Event log

/// Ordered record of the two side effects whose relative order is the transaction's contract.
final class LiveSendEventLog: @unchecked Sendable {
    enum Event: Equatable {
        case save
        case providerControllerCreated
        case providerSendEntered
        case providerMessageSent
    }

    enum SaverBehavior {
        case succeed
        case fail
        /// Fails the delivery flush and then lets the compensating rollback flush succeed.
        case failFirst
    }

    struct SaveFailure: Error {}

    private let lock = NSLock()
    private var events: [Event] = []
    private var saveCount = 0
    private var savedItemIDs: Set<UUID> = []
    private var savedAttributedItemIDs: Set<UUID> = []

    func record(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    /// - Returns: the zero-based index of this save, so a behavior can fail only the first one.
    @discardableResult
    func recordSave(items: [AgentChatItem]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = saveCount
        saveCount += 1
        events.append(.save)
        for item in items {
            savedItemIDs.insert(item.id)
            if item.crossSessionAttribution != nil {
                savedAttributedItemIDs.insert(item.id)
            }
        }
        return index
    }

    func count(_ event: Event) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count(where: { $0 == event })
    }

    func contains(_ event: Event) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return events.contains(event)
    }

    func savedItemsContainAttributedRow(id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return savedAttributedItemIDs.contains(id)
    }

    /// True when a save was recorded and no provider was created before it.
    func saveHappenedBeforeProviderStart() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let saveIndex = events.firstIndex(of: .save) else { return false }
        guard let providerIndex = events.firstIndex(of: .providerControllerCreated) else { return true }
        return saveIndex < providerIndex
    }
}

// MARK: - Provider stubs

/// Minimal native runtime stub. The transaction only needs the Claude runner to reach its provider
/// handoff; nothing here should touch a process, a socket, or the filesystem.
private actor LiveSendStubNativeController: NativeAgentRuntimeControlling {
    private var configuration = SessionLinkNativeConfigurationFixture()
    private let stream: AsyncStream<NativeAgentRuntimeEvent>

    private let onSend: @Sendable () -> Void
    private let onSendEntry: @Sendable () -> Void
    private let sendFailure: NativeAgentRuntimeControllerError?
    private let supportsPhysicalSend: Bool
    private let continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation
    private var active = false

    init(
        supportsPhysicalSend: Bool = false, sendFailure: NativeAgentRuntimeControllerError? = nil,
        onSendEntry: @escaping @Sendable () -> Void = {}, onSend: @escaping @Sendable () -> Void = {}
    ) {
        self.supportsPhysicalSend = supportsPhysicalSend
        self.sendFailure = sendFailure
        self.onSendEntry = onSendEntry
        self.onSend = onSend
        (stream, continuation) = AsyncStream.makeStream()
        if !supportsPhysicalSend { continuation.finish() }
    }

    var hasActiveSession: Bool {
        active
    }

    var hasTurnInFlight: Bool {
        false
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        stream
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}

    func startOrResume(
        existingSessionID _: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        configuration.replaceProcess()
        active = supportsPhysicalSend
        return NativeAgentRuntimeSessionRef(sessionID: "live-send-stub")
    }

    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "live-send-stub")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        _ = configuration.apply()
    }

    func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
        configuration.apply()
    }

    func sendUserMessage(_: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        onSendEntry()
        try configuration.validate(proof)
        if case .configurationNotCurrent? = sendFailure { throw NativeAgentRuntimeControllerError.configurationNotCurrent }
        onSend()
        if let sendFailure { throw sendFailure }
        return UUID()
    }

    func sendUserMessage(_: String) async throws -> UUID {
        onSend()
        return UUID()
    }

    func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }

    func shutdown() {
        active = false
        continuation.finish()
        configuration.replaceProcess()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
}
