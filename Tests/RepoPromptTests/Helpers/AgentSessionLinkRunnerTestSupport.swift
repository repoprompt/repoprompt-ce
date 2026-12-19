import Darwin
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

/// Fixed-identity transport fixtures only. Authority and withdrawal tests use the issuing actor.
extension AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent {
    var fixtureWithdrawal: DomainOverseerMessageWithdrawal {
        .init(
            grant: .init(
                id: reference.linkID, generation: reference.generation, observer: observerEndpoint,
                target: sourceEndpoint, createdAt: .distantPast, capabilities: []
            ),
            fence: .init(), consent: nil, now: { .distantPast }
        )
    }
}

/// Context fixtures must use the real admitted claim, including pending-restoration claims;
/// a fabricated identity would hide precisely the routing failures these tests exercise.
@MainActor
func controlWriterIdentity(
    for session: AgentTabSession, scope: AgentSessionRuntimeStore.Scope? = nil
) throws -> AgentSessionRuntimeStore.WriterIdentity {
    let id = try XCTUnwrap(session.activeAgentSessionID)
    let resolution = scope?.resolveWriter(sessionID: id) ?? AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id)
    guard case let .unique(writer) = resolution, writer.session === session else {
        throw NSError(domain: "Control fixture requires an exact runtime writer", code: 1)
    }
    return writer.identity
}

/// Direct coordinator tests bypass the runner, so supply its real restored admission and
/// attempt setup explicitly. Invalid fixtures fail rather than gaining an unfenced send path.
@MainActor
extension CodexAgentModeCoordinator {
    @discardableResult
    func test_sendCodexNativeMessage(
        session: AgentTabSession,
        ownership: AgentRunOwnership,
        text: String,
        attachments: [AgentFileAttachment],
        fallbackContext: AgentTabSession.CodexFallbackSubmissionContext? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        attachmentReservationID: UUID? = nil,
        policyAlreadyInstalled: Bool = false,
        terminalizeRejectedSend: Bool = true,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> NativeSendOutcome {
        guard let sessionID = session.activeAgentSessionID,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID),
              writer.session === session,
              case let .success(command) = writer.admitCommand(.restored),
              let receipt = AgentSessionRuntimeStore.WriterReceipt(command)
        else {
            XCTFail("Direct Codex send requires an exact restored writer", file: file, line: line)
            return .preDispatchRejected(message: "Invalid Codex test fixture admission")
        }
        XCTAssertEqual(session.activeRunOwnership, ownership, file: file, line: line)
        return await sendCodexNativeMessage(
            session: session, writerReceipt: receipt, ownership: ownership, text: text,
            attachments: attachments, fallbackContext: fallbackContext, stopFence: stopFence,
            attachmentReservationID: attachmentReservationID, policyAlreadyInstalled: policyAlreadyInstalled,
            terminalizeRejectedSend: terminalizeRejectedSend, autoEffortSelection: autoEffortSelection,
            selfCompactDispatchID: selfCompactDispatchID
        )
    }
}

/// Direct Claude coordinator fixtures bypass runner admission. Require the same real restored
/// writer here before exercising their existing intent/configuration assertions. This helper does
/// not create a binding, restore a session, or synthesize an active run attempt. Older-attempt
/// intents intentionally remain allowed here so the production stale-intent checks are exercised.
@MainActor
extension ClaudeAgentModeCoordinator {
    private func test_hasRestoredWriter(_ session: AgentTabSession, file: StaticString, line: UInt) -> Bool {
        guard let sessionID = session.activeAgentSessionID,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID),
              writer.session === session,
              case .success = writer.admitCommand(.restored)
        else {
            XCTFail("Direct Claude operation requires an exact restored writer", file: file, line: line)
            return false
        }
        return true
    }

    func test_ensureClaudeNativeSession(
        session: AgentTabSession,
        intent: ClaudeNativeSessionIntent,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> ClaudeEnsureSessionOutcome {
        guard test_hasRestoredWriter(session, file: file, line: line) else { return .superseded }
        return await ensureClaudeNativeSession(session: session, intent: intent)
    }

    @discardableResult
    func test_sendClaudeNativeMessage(
        session: AgentTabSession,
        text: String,
        attachments: [AgentFileAttachment],
        intent: ClaudeNativeSessionIntent,
        allowsCatalogRouteControllerRecovery: Bool,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        reinstallRunRoutingPolicy: (@MainActor () async -> Bool)? = nil,
        inputAttemptChanged: (@MainActor (Bool) -> Void)? = nil,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> ClaudeNativeSendOutcome {
        guard test_hasRestoredWriter(session, file: file, line: line) else { return .superseded }
        return await sendClaudeNativeMessage(
            session: session, text: text, attachments: attachments, intent: intent,
            allowsCatalogRouteControllerRecovery: allowsCatalogRouteControllerRecovery,
            autoEffortSelection: autoEffortSelection, providerControlCommand: providerControlCommand,
            selfCompactDispatchID: selfCompactDispatchID, reinstallRunRoutingPolicy: reinstallRunRoutingPolicy,
            inputAttemptChanged: inputAttemptChanged,
            providerLaunchInput: providerLaunchInput
        )
    }
}

/// Runner-level harness for the cross-window oversight prompt supplement.
///
/// Builds the real `HeadlessAgentModeRunner` / `ACPIntegratedAgentModeRunner` (through
/// `AgentModeRunService`) with `AgentModeRunService.Hooks` whose session-link hooks are wired to a
/// **real** `AgentSessionLinkOutboundPromptClaimStore`. That is the whole point: these suites must
/// exercise the adapter call sites and their acceptance signals, not a re-implementation of them.
///
/// Deliberately avoids `MCPSharedServerTestLease`, window registration, and the view model's real
/// connection-policy installer: the lease is satisfied with a no-op installer and a granting
/// expected-PID armer, exactly as the run-service lifecycle suite does.
@MainActor
final class AgentSessionLinkRunnerHarness {
    let service: AgentModeRunService
    let resources: AgentRunProviderComposition
    let workspace: AgentRunWorkspaceInput
    var composition: AgentModeRunComposition {
        AgentModeRunComposition(execution: service, resources: resources, workspace: workspace)
    }

    let host: AgentModeViewModel
    let claimStore = AgentSessionLinkOutboundPromptClaimStore()
    let recorder: LifecycleRecorder
    /// The exact hooks the service's runners use, so a test can also build one runner directly.
    ///
    /// The headless runner is not reachable through `AgentModeRunComposition.startRun` for any shipping
    /// agent kind (Codex, Claude-compatible, and ACP kinds each route elsewhere), so its adapter can
    /// only be exercised by constructing the runner itself.
    private(set) var hooks: AgentModeRunService.Hooks!
    private let headlessProviderFactory: AgentModeViewModel.HeadlessProviderFactory

    /// Live observer inventory the claim hook reads. Mutating this mid-run is how a test simulates a
    /// monitor being added or revoked while a dispatch is suspended.
    private(set) var inventory: AgentSessionLinkPromptInventory

    var onTurnComplete: (() -> Void)?
    /// Runs after ACP message construction but before dispatch decoration. Controller preparation
    /// and stream acquisition now precede prompt entry; this hook tests the later projection window.
    var onAttachmentsConsumed: (@MainActor () -> Void)?

    /// Runs while the message is being built, i.e. the last synchronous MainActor point before the
    /// headless runner's lease `providerInitializationStarted` hop. A test uses it to enqueue a
    /// membership change that lands *during* that suspension.
    var onHeadlessMessageBuilt: (@MainActor () -> Void)?

    /// System prompt the message builder stamps, so a test can cover both Claude-compatible
    /// (`nativeSystemPrompt`) and generic (`userMessageXML`, empty system) headless shapes.
    var stubSystemPrompt: String

    private(set) var acceptedClaims: [AgentSessionLinkOutboundPromptClaim] = []
    private(set) var acceptedDispatchCount = 0
    let observerSessionID = UUID()

    /// The observer incarnation these runs dispatch as.
    ///
    /// Claims are epoch-scoped, so the harness needs one stable identity rather than a bare session
    /// UUID; mutating `allowsSupplement` here is how a test simulates an eligibility transition.
    lazy var promptEpoch = AgentSessionLinkPromptEpoch(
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

    /// Passive status batch offered to each claim, or `nil` for the membership-only default every
    /// pre-existing runner suite assumes.
    var passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?
    /// When set, provider-shaped dispatch IDs are rewritten to this wake identity exactly as the live
    /// view-model seam does. This lets adapter tests exercise required-claim refusal at the physical
    /// provider boundary without duplicating runner logic.
    var forcedAutoWakeID: UUID?
    /// Fake exact-returned support at reservation and final provider handoff.
    var routineQuietCheckIn = false
    /// Explicit opt-in for harness-backed overseer message proof and release (fail-closed by default).
    var allowsOverseerMessages = false
    private(set) var restoredDraftTexts: [String] = []
    private(set) var physicalNotAttemptedCount = 0
    private(set) var recoverUnwrittenProviderSwitchCount = 0
    var beforeProviderInputProof: (() async -> Void)?
    var providerInputReleaseOverride: (() -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext)?
    var pendingHandoffSendOutcome: ((AgentTabSession, Bool) -> Void)?
    var localInputFixture: AgentSessionLinkTransportLocalInputFixture?
    private var workspaces: [WorkspaceManagerViewModel] = []

    init(
        stubSystemPrompt: String = "BASE INSTRUCTIONS",
        headlessProviderFactory: @escaping AgentModeViewModel.HeadlessProviderFactory,
        acpProviderFactory: @escaping AgentModeViewModel.ACPProviderFactory = { _, _ in nil },
        workspacePath: String = FileManager.default.currentDirectoryPath,
        sessionLinkHost: AgentModeViewModel? = nil,
        replayTranscript: Bool = false,
        codexController: (any CodexSessionControlling)? = nil,
        claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil,
        testWindowID: Int = 1,
        testMCPServer: MCPServerViewModel? = nil,
        initialWorkspaceTabID: UUID? = nil,
        attachmentHooks: AgentModeRunService.AttachmentLifecycleHooks? = nil,
        antigravityHostIsDrained: @escaping (UUID) -> Bool = { _ in false }
    ) {
        self.stubSystemPrompt = stubSystemPrompt
        workspace = AgentRunWorkspaceInput(fallbackWorkspacePath: workspacePath)
        self.headlessProviderFactory = headlessProviderFactory
        let recorder = LifecycleRecorder()
        self.recorder = recorder
        inventory = AgentSessionLinkPromptInventory(
            observerSessionID: observerSessionID,
            linkSetRevision: 0,
            items: []
        )

        let codexController = codexController ?? LifecycleNoopCodexController(recorder: recorder)
        let policyInstaller: AgentModeViewModel.ConnectionPolicyInstaller = { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            // No MCP infrastructure in these suites: signal routing immediately so the bootstrap lease
            // resolves instead of waiting for a connection that will never arrive.
            if let runID {
                await MCPRoutingWaiter.notifyRouted(runID: runID)
            }
        }
        let serverEnabler: AgentModeViewModel.MCPServerEnabler = { true }
        let initialWorkspace = initialWorkspaceTabID.map {
            AgentSessionLinkEndpointTestSupport.makeWorkspace(tabID: $0, name: "Positive runner authority")
        }
        let host = AgentModeViewModel(
            testWindowID: testWindowID,
            testWorkspacePath: workspacePath,
            codexControllerFactory: { _, _, _, _, _, _ in codexController },
            claudeControllerFactory: claudeControllerFactory,
            headlessProviderFactory: headlessProviderFactory,
            acpProviderFactory: acpProviderFactory,
            connectionPolicyInstaller: policyInstaller,
            mcpServerEnabler: serverEnabler,
            testMCPServer: testMCPServer,
            testWorkspaceManager: initialWorkspace
        )
        self.host = host
        if let initialWorkspace { workspaces.append(initialWorkspace) }
        if let initialWorkspaceTabID { host.test_setCurrentTabIDOverride(initialWorkspaceTabID) }

        resources = AgentRunProviderComposition(
            headless: headlessProviderFactory, acp: acpProviderFactory,
            controller: { provider, request in
                try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
            }
        )
        let dependencies = AgentModeRunService.Dependencies(
            windowID: 1,
            connectionPolicyInstaller: policyInstaller,
            expectedPIDPolicyArmer: { _ in true },
            mcpServerEnabler: serverEnabler,
            codexCoordinator: host.test_codexCoordinator,
            claudeCoordinator: host.claudeCoordinator,
            shouldManageCodexTooling: false,
            providerRuntimePermissionResolver: { [bindingService = host.providerBindingService] agent, profile in
                bindingService.runtimePermission(for: agent, profile: profile)
            },
            bindPendingOracleReviewContext: { _, _ in },
            cancelMCPToolsForRun: { _, _ in },
            awaitNoActiveMCPTools: { _ in },
            activeAgentRunWaitQuery: { _ in false },
            childAgentRunWaitDrainTimeoutSeconds: 0.01
        )

        // `hooks` needs `self`, which is not fully initialized yet; build it through a box the
        // closures capture weakly.
        var harnessBox: AgentSessionLinkRunnerHarness?
        let hooks = AgentModeRunService.Hooks(
            usage: .init(
                estimateRuntimeTokens: { $0.count },
                addUserInputTokensToActiveNonCodexTurn: { _, _ in },
                startNonCodexTurnAccountingIfNeeded: { _, _, _ in },
                finalizeNonCodexTurnUsage: { _, _, _, _ in }
            ),
            attachments: attachmentHooks ?? .init(
                reserveAttachmentsForTurn: { _, _ in nil },
                markAttachmentsConsumed: { _, _ in
                    MainActor.assumeIsolated { harnessBox?.onAttachmentsConsumed?() }
                },
                stageConsumedAttachmentFilesForDeferredCleanup: { _, _ in },
                consumeDeferredAttachmentCleanup: { _, _ in },
                finalizeAttachmentsForTurn: { _, _, _ in }
            ),
            presentation: .init(
                setAgentRunActive: { _, _ in },
                requestUIRefresh: { _, _ in },
                notifyAgentTurnComplete: { _ in harnessBox?.onTurnComplete?() }
            ),
            bindingObservation: .init(
                updateBindings: { _ in },
                providerResolvedDefaultModel: { _, _, _, _ in }
            ),
            queuedWorkRecovery: .init(
                restoreDraftText: { _, text, _, _ in
                    MainActor.assumeIsolated { harnessBox?.restoredDraftTexts.append(text) }
                }
            ),
            persistence: .init(
                scheduleSave: { _ in }
            ),
            transcript: .init(
                handleHeadlessStreamResult: { result, session, runID, attemptID in
                    if replayTranscript {
                        await (sessionLinkHost ?? harnessBox?.host)?.test_handleStreamResult(result, session: session, runID: runID, runAttemptID: attemptID)
                    }
                },
                finalizeStreamingItems: {
                    session in if replayTranscript {
                        (sessionLinkHost ?? harnessBox?.host)?.streamRuntime.finalizeStreamingItems(in: session)
                    }
                },
                finalizePendingToolCalls: { _, _ in },
                finalizePendingToolCallsWithUpperBound: { _, _, _ in },
                flushPendingAssistantDelta: {
                    session in if replayTranscript {
                        (sessionLinkHost ?? harnessBox?.host)?.streamRuntime.flushPendingAssistantDelta(session)
                    }
                },
                beginClaudeProviderOutputSegment: { session in
                    if replayTranscript {
                        harnessBox?.host.streamRuntime.flushPendingAssistantDelta(session)
                        harnessBox?.host.streamRuntime.endActiveAssistantSegment(session)
                    }
                },
                clearPendingAssistantDelta: { _ in }
            ),
            providerInput: .init(
                buildHeadlessAgentMessage: { _, text, _, _ in
                    MainActor.assumeIsolated {
                        harnessBox?.onHeadlessMessageBuilt?()
                        return AgentMessage(
                            systemPrompt: harnessBox?.stubSystemPrompt ?? "",
                            userMessage: text
                        )
                    }
                },
                augmentUserMessageForProviderSend: { text, _, _, _, _, _ in .init(text: text) },
                stageResumeRecoveryHandoffIfNeeded: { _ in true },
                prependPendingHandoffIfNeeded: { text, session in
                    sessionLinkHost?.handoffRuntime.prependPendingHandoffIfNeeded(text, session: session) ?? text
                },
                recordPendingHandoffSendOutcome: { session, sent in harnessBox?.pendingHandoffSendOutcome?(session, sent) },
                claimAgentSessionLinkPrompt: { session, dispatchID in
                    MainActor.assumeIsolated {
                        if let sessionLinkHost = harnessBox?.localInputFixture?.viewModel ?? sessionLinkHost {
                            return sessionLinkHost.linkExecutionRuntime.agentSessionLinkPromptClaimOutcome(for: session, dispatchID: dispatchID)
                        }
                        guard let harnessBox else {
                            // Family-first, exactly like the production fence: a reserved-family
                            // value that does not parse must never degrade to "nothing owed".
                            return dispatchID.isAutoWakeFamily
                                ? .requiredLaneBatchUnavailable
                                : .nothingOwed
                        }
                        let effectiveDispatchID = harnessBox.forcedAutoWakeID.map {
                            AgentSessionLinkPromptDispatchID.autoWake(wakeID: $0)
                        } ?? dispatchID
                        return harnessBox.claimStore.claimOutcome(
                            dispatchID: effectiveDispatchID,
                            epoch: harnessBox.promptEpoch,
                            inventory: harnessBox.inventory,
                            passiveNotices: harnessBox.passiveNotices,
                            routineQuietMode: harnessBox.routineQuietCheckIn ? harnessBox.promptEpoch.providerContext.quietMode : nil
                        ) { request in
                            AgentSessionLinkPrompts.rendered(request)
                        }
                    }
                },
                acquireAgentSessionLinkPhysicalDispatch: { session, dispatchID in
                    sessionLinkHost?.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: dispatchID) ?? true
                },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { session, dispatchID in
                    MainActor.assumeIsolated { harnessBox?.physicalNotAttemptedCount += 1 }
                    sessionLinkHost?.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
                },
                recordAgentSessionLinkPhysicalDispatchFailure: { session, dispatchID in
                    sessionLinkHost?.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: dispatchID)
                },
                acceptAgentSessionLinkPrompt: { session, context, claim in
                    MainActor.assumeIsolated {
                        harnessBox?.acceptedDispatchCount += 1
                        (harnessBox?.localInputFixture?.viewModel ?? sessionLinkHost)?.linkExecutionRuntime.acceptAgentSessionLinkDispatch(session: session, context: context, claim: claim)
                        guard let claim else { return }
                        harnessBox?.claimStore.accept(claim)
                        harnessBox?.acceptedClaims.append(claim)
                    }
                },
                recoverUnwrittenProviderSwitch: { _, _ in
                    harnessBox?.recoverUnwrittenProviderSwitchCount += 1
                },
                proveAgentSessionLinkProviderInput: { session, claim in
                    await harnessBox?.beforeProviderInputProof?()
                    if let host = harnessBox?.localInputFixture?.viewModel ?? sessionLinkHost {
                        return await host.linkExecutionRuntime.agentSessionLinkProveProviderInput(for: session, claim: claim)
                    }
                    let allowMessages = await MainActor.run { harnessBox?.allowsOverseerMessages ?? false }
                    return await AgentSessionLinkProviderInputRelease.prove(
                        claim,
                        overseerMessageProof: { allowMessages ? $0.fixtureWithdrawal : nil }
                    ) { _ in false }
                },
                handoffAgentSessionLinkProviderInput: { session, dispatchID, claim, proof in
                    if let release = harnessBox?.providerInputReleaseOverride { return release() }
                    if let host = harnessBox?.localInputFixture?.viewModel ?? sessionLinkHost {
                        return host.linkExecutionRuntime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatchID, claim: claim, proof: proof)
                    }
                    let allowMessages = MainActor.assumeIsolated { harnessBox?.allowsOverseerMessages ?? false }
                    return AgentSessionLinkProviderInputRelease.handoff(
                        original: claim,
                        proof: proof,
                        allowsOverseerMessages: allowMessages,
                        isOverseerMessageStillAuthorized: { _ in allowMessages },
                        wakeClaimSupportsAdmission: { $0.passive != nil || $0.overseerMessage != nil || $0.routineQuietMode != nil },
                        current: {
                            guard let harnessBox else { return .nothingOwed }
                            let effectiveID = harnessBox.forcedAutoWakeID.map { AgentSessionLinkPromptDispatchID.autoWake(wakeID: $0) } ?? dispatchID
                            return harnessBox.claimStore.claimOutcome(
                                dispatchID: effectiveID, epoch: harnessBox.promptEpoch, inventory: harnessBox.inventory,
                                passiveNotices: harnessBox.passiveNotices, routineQuietMode: harnessBox.routineQuietCheckIn ? harnessBox.promptEpoch.providerContext.quietMode : nil,
                                render: AgentSessionLinkPrompts.rendered
                            )
                        },
                        isPending: { _ in true },
                        consume: { _ in false }
                    )
                }
            ),
            interactions: .init(
                cancelPendingQuestion: { _ in },
                cancelPendingApproval: { _ in },
                cancelPendingApplyEditsReview: { _, _ in },
                cancelPendingWorktreeMergeReview: { _, _ in }
            ),
            terminalSettlement: .init(
                prepareTerminalPublication: { _ in },
                makeTerminalPublicationEnvelope: { _, _, _, _, _ in nil },
                publishTerminalCommit: { _, _, _ in .accepted(successorEpoch: nil) }
            ),
            continuation: .init(
                startFollowUpRun: { _, _ in },
                startTypedACPFollowUpRun: { _, _ in },
                signalMCPInstructionDelivered: { _ in }
            )
        )
        self.hooks = hooks
        service = AgentModeRunService(
            dependencies: dependencies,
            hooks: hooks,
            toolTrackingHooks: .noOp,
            antigravityHostIsDrained: antigravityHostIsDrained
        )
        harnessBox = self
    }

    /// A factory-free runner using the same execution hooks; `resources` fulfills its requests.
    func makeHeadlessRunner() -> HeadlessAgentModeRunner {
        HeadlessAgentModeRunner(
            hooks: hooks,
            terminalCommitBarrier: AgentRunTerminalCommitBarrier()
        )
    }

    /// Bootstrap lease with every side effect stubbed out: no MCP server, no connection policy, and
    /// routing signalled immediately so `acquire()` cannot park.
    nonisolated func makeLease(runID: UUID, tabID: UUID) -> MCPBootstrapLease {
        MCPBootstrapLease(
            spec: MCPBootstrapLeaseSpec(
                runID: runID,
                gateID: UUID(),
                windowID: 1,
                tabID: tabID,
                clientName: "RepoPromptCE",
                restrictedTools: [],
                additionalTools: nil,
                oneShot: true,
                reason: "monitor-runner-test",
                ttl: 60,
                purpose: .agentModeRun,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: false,
                requiresExpectedAgentPID: false
            ),
            mcpServerEnabler: { true },
            policyInstaller: { spec in
                await MCPRoutingWaiter.notifyRouted(runID: spec.runID)
            },
            expectedPIDPolicyArmer: { _ in true },
            policyClearer: { _ in }
        )
    }

    /// Publishes an explicit observer membership inventory, like the runtime bridge does.
    func publishInventory(_ newInventory: AgentSessionLinkPromptInventory) {
        inventory = newInventory
    }

    /// Publishes a new observer membership revision, like the runtime bridge does.
    func publishInventory(revision: UInt64, targetCount: Int) {
        inventory = AgentSessionLinkPromptInventory(
            observerSessionID: observerSessionID,
            linkSetRevision: revision,
            items: (0 ..< targetCount).map { index in
                AgentSessionLinkPromptInventoryItem(
                    targetSessionID: UUID(
                        uuidString: String(format: "0000000%d-0000-0000-0000-00000000FACE", index)
                    )!,
                    displayName: "Target \(index)",
                    capabilityNames: ["poll", "read", "send_when_idle", "wait"]
                )
            }
        )
    }

    func startCommand(for session: AgentTabSession) throws -> AgentSessionRuntimeStore.Command {
        let id = try XCTUnwrap(session.activeAgentSessionID)
        let command = try XCTUnwrap(host.runtimeCommand(sessionID: id))
        XCTAssertTrue(command.writer.session === session)
        return command
    }

    func makeBoundSession(agent: AgentProviderKind, tabID suppliedTabID: UUID? = nil) throws -> AgentModeViewModel.TabSession {
        let tabID = suppliedTabID ?? UUID()
        if suppliedTabID == nil {
            workspaces.append(AgentSessionLinkEndpointTestSupport.installWorkspace(on: host, tabID: tabID, name: "Positive runner authority"))
        } else {
            XCTAssertEqual(host.workspaceManager?.activeWorkspace?.activeComposeTabID, tabID)
            XCTAssertEqual(host.managedInputEnvironment().workspaceID, host.workspaceManager?.activeWorkspaceID)
        }
        let session = host.session(for: tabID)
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(host.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        return session
    }

    func makeSession(agent: AgentProviderKind) -> AgentModeViewModel.TabSession {
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        return session
    }
}

// MARK: - Headless provider fake

/// Captures the exact `AgentMessage` that crossed `streamAgentMessage`, and can fail stream creation.
actor AgentSessionLinkCapturingHeadlessProvider: HeadlessAgentProvider {
    struct StreamCreationFailure: Error {}

    private(set) var messages: [AgentMessage] = []
    private var failuresRemaining: Int
    private let beforeStream: (@Sendable (UUID?) async -> Void)?
    private let onDispose: (@Sendable () async -> Void)?

    init(
        failuresRemaining: Int = 0,
        beforeStream: (@Sendable (UUID?) async -> Void)? = nil,
        onDispose: (@Sendable () async -> Void)? = nil
    ) {
        self.failuresRemaining = failuresRemaining
        self.beforeStream = beforeStream
        self.onDispose = onDispose
    }

    var messageCount: Int {
        messages.count
    }

    func streamAgentMessage(
        _ message: AgentMessage,
        runID: UUID?
    ) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        await beforeStream?(runID)
        messages.append(message)
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw StreamCreationFailure()
        }
        return AsyncThrowingStream { $0.finish() }
    }

    func dispose() async {
        await onDispose?()
    }
}

// MARK: - ACP provider fake

/// Records the `AgentMessage` the real `ACPAgentSessionController` passes to `buildPromptBlocks`,
/// which is exactly the message that reached `controller.prompt`.
final class AgentSessionLinkCapturingACPProvider: ACPAgentProvider, @unchecked Sendable {
    let providerID: ACPProviderID
    let commandPath: String
    var environment: [String: String] = [:]
    /// Normalizes session updates with the shipped default normalizer instead of dropping them, so
    /// `usage_update` reaches the usage estimator in view-model-level suites.
    var usesDefaultNormalizer = false
    /// Classifies `session/prompt` errors with this provider's shipped rules (for example Devin's).
    var promptErrorClassifier: (any ACPAgentProvider)?

    private let lock = NSLock()
    private var captured: [AgentMessage] = []
    private var supportChecks = 0
    private let supportOperation: (@Sendable () async throws -> ACPSupportResult)?

    var supportCallCount: Int {
        lock.withLock { supportChecks }
    }

    init(providerID: ACPProviderID, commandPath: String, environment: [String: String] = [:], supportOperation: (@Sendable () async throws -> ACPSupportResult)? = nil) {
        self.supportOperation = supportOperation
        self.providerID = providerID
        self.commandPath = commandPath
        self.environment = environment
    }

    var promptedMessages: [AgentMessage] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    var supportsParameterizedModelPicker: Bool {
        providerID == .devin
    }

    func modelParameterKind(for input: ACPModelParameterClassificationInput) -> ACPModelParameterKind? {
        providerID == .devin && input.category == "thought_level" ? .thinking : nil
    }

    func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        lock.withLock { supportChecks += 1 }
        if let supportOperation { return try await supportOperation() }
        return .supported
    }

    func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        ACPLaunchConfiguration(
            providerID: providerID,
            command: commandPath,
            arguments: [],
            environment: environment,
            workingDirectory: request.workspacePath,
            additionalPathHints: [],
            enableDebugLogging: false
        )
    }

    func makeSessionConfiguration(
        for request: ACPRunRequest,
        mcpServer _: RepoPromptMCPServerConfiguration
    ) throws -> ACPSessionConfiguration {
        ACPSessionConfiguration(
            mode: environment["ACP_FAIL_LOAD"] == "1" || environment["ACP_LOAD"] == "1"
                ? request.resumeSessionID.map { .load(existingSessionID: $0) } ?? .new : .new,
            workingDirectory: request.workspacePath ?? FileManager.default.temporaryDirectory.path,
            mcpServers: []
        )
    }

    func buildPromptBlocks(
        for message: AgentMessage,
        request: ACPRunRequest
    ) throws -> [[String: Any]] {
        lock.lock()
        captured.append(message)
        lock.unlock()
        let padding = String(repeating: "x", count: Int(environment["ACP_TEST_PROMPT_PADDING"] ?? "") ?? 0)
        guard environment["ACP_TEST_ANTIGRAVITY_PROMPT"] == "1" else {
            return [["type": "text", "text": padding + message.userMessage]]
        }
        let antigravity = AntigravityACPAgentProvider(
            executablePath: commandPath, harnessPath: nil, installedRuntime: { nil },
            prepareSessionHome: { FileManager.default.temporaryDirectory },
            toolNames: .init(isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil }, isRepoPromptToolNameWithServerPrefix: { _ in false })
        )
        return try antigravity.buildPromptBlocks(for: message, request: request).map { block in
            guard let text = block["text"] as? String else { return block }
            return block.merging(["text": padding + text]) { _, padded in padded }
        }
    }

    func normalizeSessionUpdate(
        _ payload: [String: Any],
        sessionID _: String
    ) -> [NormalizedAgentRuntimeEvent] {
        usesDefaultNormalizer
            ? ACPDefaultSessionUpdateNormalizer.normalize(payload, providerID: providerID)
            : []
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }

    func sessionPreservingPromptFailure(forResponseError error: [String: Any]) -> ACPSessionPreservingPromptFailure? {
        promptErrorClassifier?.sessionPreservingPromptFailure(forResponseError: error)
    }
}

// MARK: - Fake ACP server

/// A pipe gate holds an actual JSON-RPC response without timing sleeps or blocking the test actor.
final class AgentSessionLinkACPResponseGate {
    let path: String
    private let handle: FileHandle
    private var released = false

    init(directory: URL, name: String = "response-gate") throws {
        path = directory.appendingPathComponent(name).path
        guard mkfifo(path, 0o600) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
    }

    func waitUntilEntered() async throws {
        let marker = path + ".entered"
        try await AsyncTestWait.waitUntil("scripted ACP response to reach its gate") {
            FileManager.default.fileExists(atPath: marker)
        }
    }

    func release(consumers: Int = 1) {
        guard !released else { return }
        released = true
        try? handle.write(contentsOf: Data(repeating: 1, count: consumers))
    }

    deinit {
        if !released {
            try? handle.write(contentsOf: Data([1]))
        }
        try? handle.close()
    }
}

/// Deterministic nonblocking controller for `ACP_DEFER_PROMPTS=1` scripted ACP sessions.
/// Each received `session/prompt` writes a JSON marker file (`<fifo>.prompt-<n>`) and stays
/// outstanding until the test sends `complete`, `error`, or `session/cancel`.
final class AgentSessionLinkACPPromptScheduler {
    struct RecordedPrompt {
        let ordinal: Int
        let requestID: Int
        let sessionID: String
        let text: String
    }

    let fifoPath: String
    private let handle: FileHandle

    init(directory: URL, name: String = "acp-control-fifo") throws {
        fifoPath = directory.appendingPathComponent(name).path
        guard mkfifo(fifoPath, 0o600) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        handle = try FileHandle(forUpdating: URL(fileURLWithPath: fifoPath))
    }

    func waitForPrompt(_ ordinal: Int) async throws -> RecordedPrompt {
        let marker = "\(fifoPath).prompt-\(ordinal)"
        try await AsyncTestWait.waitUntil("scripted ACP prompt \(ordinal) to arrive") {
            FileManager.default.fileExists(atPath: marker)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: marker))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let requestID = object["requestId"] as? Int ?? 0
        let sessionID = object["sessionId"] as? String ?? ""
        let blocks = object["prompt"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return RecordedPrompt(ordinal: ordinal, requestID: requestID, sessionID: sessionID, text: text)
    }

    func hasPrompt(_ ordinal: Int) -> Bool {
        FileManager.default.fileExists(atPath: "\(fifoPath).prompt-\(ordinal)")
    }

    func waitForCancel(_ ordinal: Int = 1) async throws {
        let marker = "\(fifoPath).cancel-\(ordinal)"
        try await AsyncTestWait.waitUntil("scripted ACP session/cancel \(ordinal) to arrive") {
            FileManager.default.fileExists(atPath: marker)
        }
    }

    func waitForPermissionResponse(_ requestID: Int) async throws {
        let marker = "\(fifoPath).permission-response-\(requestID)"
        try await AsyncTestWait.waitUntil("scripted ACP permission response \(requestID)") {
            FileManager.default.fileExists(atPath: marker)
        }
    }

    func send(_ command: String) {
        if let data = (command + "\n").data(using: .utf8) {
            try? handle.write(contentsOf: data)
        }
    }

    func complete(_ ordinal: Int, stopReason: String = "end_turn") {
        send("complete \(ordinal) \(stopReason)")
    }

    func fail(_ ordinal: Int, message: String = "prompt failed") {
        send("error \(ordinal) \(message)")
    }

    func emitChunk(_ ordinal: Int, text: String) {
        send("chunk \(ordinal) \(text)")
    }

    func requestPermission(_ ordinal: Int, requestID: Int = 9001, title: String = "Approve tool") {
        send("permission \(ordinal) \(requestID) \(title)")
    }

    func exitNow() {
        send("exit_now")
    }

    deinit {
        try? handle.close()
    }
}

enum AgentSessionLinkACPServerScript {
    /// Minimal ACP server. `ACP_FAIL_PROMPTS_CONTAINING` makes `session/prompt` return an error when
    /// the prompt text contains that marker, which is how a test forces a failed steer.
    ///
    /// Synthetic slash-command fixtures, modelled on the ACP spec's shapes (no provider-recorded
    /// traffic exists yet, so these are live-unverified):
    /// - `ACP_ADVERTISE_COMMANDS` (comma list): an `available_commands_update` right after
    ///   `session/new`; `__malformed__` sends a non-list `availableCommands`.
    /// - `ACP_ADVERTISE_BEFORE_NEW_RESPONSE` (`1`): delivers the bootstrap advertisement before
    ///   the `session/new` response, while the controller's session identity is still unopened.
    /// - `ACP_CLOSE_STDIN_ON_NEW` (`1`): close the pipe before replying to `session/new`.
    /// - `ACP_DROP_PROMPT_AFTER_PARTIAL_READ` (`1`): read unbuffered stdin and close fd 0 after
    ///   receiving a partial (>= 16 KiB) newline-free frame, triggering a mid-write `EPIPE`.
    /// - `ACP_ADVERTISE_AFTER_PROMPT` (comma list, may be empty): a replacement list during each prompt.
    /// - `ACP_PROMPT_LOG` (path): each `session/prompt` `prompt` array, one JSON line per prompt.
    /// - `ACP_REPLY_TO_QUIET_TOKEN` (`1`): reply with the token only when the prompt invites it.
    /// - `ACP_RPC_LOG` (path): actual JSON-RPC requests and successful responses.
    /// - `ACP_FAIL_METHOD`: rejects the named RPC after any response gate has released.
    /// - `ACP_DEVIN_FIXTURE` (`1`): advertises SWE-2 with medium/high/max thinking choices.
    /// - `ACP_ADVERTISE_DEFAULT_MODE` (`1`): advertises the provider's native Default mode and starts in it.
    /// - `ACP_USAGE_UPDATE_ON_PROMPT` (`used,size`): a `usage_update` during each prompt.
    /// - `ACP_ASSISTANT_TEXT_ON_PROMPT`: emits one assistant text delta on a successful prompt.
    /// - `ACP_FOREIGN_ADVERTISE_AFTER_PROMPT` (comma list): a list for another session during each prompt.
    /// - `ACP_UNMATCHED_RESPONSE_ON_PROMPT`: a response with an unknown id during each prompt (a protocol
    ///   violation that fails the controller).
    /// - `ACP_ADVERTISE_ON_CANCEL` (comma list): a list for the cancelled session on each `session/cancel`.
    /// - `ACP_LOAD` (`1`): open the request's `resumeSessionID` with a successful `session/load`, which
    ///   also advertises `ACP_ADVERTISE_COMMANDS`.
    /// - `ACP_PROMPT_ERROR` (JSON-RPC error object): returned instead of a result for a process's
    ///   `ACP_PROMPT_ERROR_AT`-th `session/prompt` (default the first), once per script directory,
    ///   after its prompt is logged.
    /// - `ACP_OVERLAP_FIRST_PROMPT` (`hold` or `reject`): keep the first prompt in flight without
    ///   blocking reads. `reject` replies with an error for it when the second prompt arrives.
    static func write(to directory: URL) throws -> URL {
        let scriptURL = directory.appendingPathComponent("monitor_acp_server.py")
        let script = #"""
        #!/usr/bin/env python3
        import json
        import os
        import select
        import sys

        fail_marker = os.environ.get("ACP_FAIL_PROMPTS_CONTAINING")
        prompt_log = os.environ.get("ACP_PROMPT_LOG")
        devin_fixture = os.environ.get("ACP_DEVIN_FIXTURE") == "1"
        defer_prompts = os.environ.get("ACP_DEFER_PROMPTS") == "1"
        control_fifo = os.environ.get("ACP_CONTROL_FIFO")
        current_model = "swe-2-high" if devin_fixture else "model-a"
        current_thinking = "high"
        default_mode = os.environ.get("ACP_ADVERTISE_DEFAULT_MODE") == "1"
        current_mode = "default" if default_mode else "ask"
        prompt_count = 0
        overlap_first = os.environ.get("ACP_OVERLAP_FIRST_PROMPT")
        first_prompt_id = None
        prompt_ordinal = 0
        cancel_ordinal = 0
        pending_prompts = {}

        def trace(direction, payload):
            path = os.environ.get("ACP_RPC_LOG")
            if path:
                with open(path, "a") as log:
                    log.write(json.dumps({"direction": direction, "payload": payload}) + "\n")

        def config_options():
            # The controller refuses to run against a runtime that does not advertise a modern
            # session-mode select, so both selects are required here.
            options = [
                {
                    "id": "model",
                    "name": "Model",
                    "category": "model",
                    "type": "select",
                    "currentValue": current_model,
                    "options": [{"value": "swe-2-high", "name": "SWE-2"}] if devin_fixture else [{"value": "model-a", "name": "Model A"}]
                },
                {
                    "id": "mode",
                    "name": "Session Mode",
                    "category": "mode",
                    "type": "select",
                    "currentValue": current_mode,
                    "options": [
                        {"value": "ask", "name": "Ask"},
                        {"value": "repoprompt_acp", "name": "RepoPrompt"},
                        {"value": "repoprompt_acp_full_access", "name": "RepoPrompt Full Access"},
                        {"value": "auto_edit", "name": "Auto Edit"}
                    ] + ([{"value": "default", "name": "Default"}] if default_mode else [])
                }
            ]
            if devin_fixture:
                options.append({
                    "id": "thought_level", "name": "Thinking", "category": "thought_level",
                    "type": "select", "currentValue": current_thinking,
                    "options": [{"value": value, "name": value} for value in ["medium", "high", "max"]]
                })
            return options

        def notify_update(session_id, update):
            print(json.dumps({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {"sessionId": session_id, "update": update}
            }), flush=True)

        def advertise(session_id, raw):
            if raw == "__malformed__":
                commands = "not-a-list"
            else:
                commands = [
                    {"name": name, "description": name + " command", "input": None}
                    for name in raw.split(",") if name
                ]
            notify_update(session_id, {
                "sessionUpdate": "available_commands_update",
                "availableCommands": commands
            })

        def respond(request_id, result=None):
            response = {"jsonrpc": "2.0", "id": request_id, "result": result or {}}
            trace("response", response)
            print(json.dumps(response), flush=True)

        def respond_error(request_id, message):
            print(json.dumps({
                "jsonrpc": "2.0",
                "id": request_id,
                "error": {"code": -32000, "message": message}
            }), flush=True)

        def write_marker(path, payload):
            tmp = path + ".tmp"
            with open(tmp, "w") as handle:
                handle.write(json.dumps(payload))
            os.replace(tmp, path)

        def handle_control_line(raw_line):
            parts = raw_line.strip().split(" ", 2)
            if not parts or not parts[0]:
                return
            cmd = parts[0]
            if cmd == "exit_now":
                os._exit(0)
            if len(parts) < 2:
                return
            ordinal = int(parts[1])
            entry = pending_prompts.get(ordinal)
            if not entry:
                return
            req_id, sess_id, _params = entry
            if cmd == "complete":
                stop_reason = parts[2] if len(parts) > 2 else "end_turn"
                pending_prompts.pop(ordinal, None)
                respond(req_id, {
                    "stopReason": stop_reason,
                    "usage": {"inputTokens": 1, "outputTokens": 1}
                })
            elif cmd == "error":
                msg = parts[2] if len(parts) > 2 else "prompt failed"
                pending_prompts.pop(ordinal, None)
                respond_error(req_id, msg)
            elif cmd == "chunk":
                text = parts[2] if len(parts) > 2 else ""
                notify_update(sess_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": text}
                })
            elif cmd == "permission":
                rest = parts[2] if len(parts) > 2 else "9001 Approve tool"
                perm_parts = rest.split(" ", 1)
                perm_id = int(perm_parts[0])
                title = perm_parts[1] if len(perm_parts) > 1 else "Approve tool"
                print(json.dumps({
                    "jsonrpc": "2.0",
                    "id": perm_id,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": sess_id,
                        "toolCall": {
                            "toolCallId": f"perm-{perm_id}",
                            "title": title,
                            "kind": "execute",
                            "rawInput": {"command": "echo ok"}
                        },
                        "options": [
                            {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                            {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
                        ]
                    }
                }), flush=True)

        def handle_rpc_line(line):
            global current_model, current_thinking, current_mode, prompt_ordinal, cancel_ordinal, prompt_count, first_prompt_id
            try:
                request = json.loads(line)
            except Exception:
                return
            trace("request", request)
            if "method" not in request and "id" in request:
                if control_fifo:
                    write_marker(f"{control_fifo}.permission-response-{request.get('id')}", request)
                return
            method = request.get("method")
            params = request.get("params") or {}
            if method == os.environ.get("ACP_HOLD_METHOD"):
                gate_path = os.environ.get("ACP_RESPONSE_GATE")
                gates_by_prompt = json.loads(os.environ.get("ACP_RESPONSE_GATES_JSON", "{}"))
                for marker, alternative_gate in gates_by_prompt.items():
                    if marker in json.dumps(params.get("prompt") or []):
                        gate_path = alternative_gate
                        break
                if gate_path:
                    with open(gate_path + ".entered", "w"):
                        pass
                    with open(gate_path, "rb", buffering=0) as gate:
                        gate.read(1)
            if method == os.environ.get("ACP_FAIL_METHOD"):
                respond_error(request.get("id"), "injected startup failure")
                return
            if method == "initialize":
                capabilities = {"loadSession": True}
                if os.environ.get("ACP_TEST_IMAGE_INPUT") == "1":
                    capabilities["promptCapabilities"] = {"image": True}
                respond(request.get("id"), {"agentCapabilities": capabilities, "authMethods": []})
            elif method == "session/load" and os.environ.get("ACP_FAIL_LOAD"):
                respond_error(request.get("id"), "session not found: invalid params")
            elif method == "session/load":
                respond(request.get("id"), {"configOptions": config_options()})
                if os.environ.get("ACP_ADVERTISE_COMMANDS") is not None:
                    advertise(params.get("sessionId"), os.environ["ACP_ADVERTISE_COMMANDS"])
            elif method == "session/new":
                advertises_before = os.environ.get("ACP_ADVERTISE_BEFORE_NEW_RESPONSE") == "1"
                if advertises_before and os.environ.get("ACP_ADVERTISE_COMMANDS") is not None:
                    advertise("monitor-acp-session", os.environ["ACP_ADVERTISE_COMMANDS"])
                close_stdin = os.environ.get("ACP_CLOSE_STDIN_ON_NEW") == "1"
                if close_stdin:
                    os.close(0)
                respond(request.get("id"), {
                    "sessionId": "monitor-acp-session",
                    "configOptions": config_options()
                })
                if close_stdin:
                    # Keep stdout open until the test tears down the process.
                    import threading
                    threading.Event().wait()
                if not advertises_before and os.environ.get("ACP_ADVERTISE_COMMANDS") is not None:
                    advertise("monitor-acp-session", os.environ["ACP_ADVERTISE_COMMANDS"])
            elif method == "session/cancel":
                if os.environ.get("ACP_ADVERTISE_ON_CANCEL") is not None:
                    advertise(params.get("sessionId"), os.environ["ACP_ADVERTISE_ON_CANCEL"])
                if defer_prompts:
                    cancel_ordinal += 1
                    if control_fifo:
                        write_marker(f"{control_fifo}.cancel-{cancel_ordinal}", {"ordinal": cancel_ordinal, "params": params})
                    if os.environ.get("ACP_HOLD_CANCEL_RESPONSE") != "1" and pending_prompts:
                        oldest = min(pending_prompts.keys())
                        req_id, _sess_id, _p = pending_prompts.pop(oldest)
                        respond(req_id, {"stopReason": "cancelled"})
            elif method == "session/set_config_option":
                if params.get("configId") == "model":
                    current_model = params.get("value")
                elif params.get("configId") == "mode":
                    current_mode = params.get("value")
                elif params.get("configId") == "thought_level":
                    current_thinking = params.get("value")
                respond(request.get("id"), {"configOptions": config_options()})
            elif method == "session/prompt":
                if prompt_log:
                    with open(prompt_log, "a") as log:
                        log.write(json.dumps(params.get("prompt")) + "\n")
                prompt_count += 1
                if overlap_first and prompt_count == 1:
                    first_prompt_id = request.get("id")
                    return
                if overlap_first == "reject" and prompt_count == 2:
                    respond_error(first_prompt_id, "original prompt rejected")
                error_sent = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prompt-error-sent")
                if (os.environ.get("ACP_PROMPT_ERROR") and not os.path.exists(error_sent)
                        and prompt_count == int(os.environ.get("ACP_PROMPT_ERROR_AT", "1"))):
                    open(error_sent, "w").close()
                    print(json.dumps({
                        "jsonrpc": "2.0",
                        "id": request.get("id"),
                        "error": json.loads(os.environ["ACP_PROMPT_ERROR"])
                    }), flush=True)
                    return
                if os.environ.get("ACP_UNMATCHED_RESPONSE_ON_PROMPT"):
                    respond(987654, {})
                if os.environ.get("ACP_ADVERTISE_AFTER_PROMPT") is not None:
                    advertise(params.get("sessionId"), os.environ["ACP_ADVERTISE_AFTER_PROMPT"])
                if os.environ.get("ACP_FOREIGN_ADVERTISE_AFTER_PROMPT") is not None:
                    advertise("foreign-session", os.environ["ACP_FOREIGN_ADVERTISE_AFTER_PROMPT"])
                if os.environ.get("ACP_USAGE_UPDATE_ON_PROMPT"):
                    used, size = os.environ["ACP_USAGE_UPDATE_ON_PROMPT"].split(",")
                    notify_update(params.get("sessionId"), {
                        "sessionUpdate": "usage_update",
                        "used": int(used),
                        "size": int(size)
                    })
                text = json.dumps(params)
                if os.environ.get("ACP_REPLY_TO_QUIET_TOKEN") == "1":
                    reply = "[rp:noop]" if "reply with exactly [rp:noop]" in text else "Ordinary check-in"
                    notify_update(params.get("sessionId"), {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}})
                if defer_prompts:
                    prompt_ordinal += 1
                    pending_prompts[prompt_ordinal] = (request.get("id"), params.get("sessionId"), params)
                    if control_fifo:
                        write_marker(f"{control_fifo}.prompt-{prompt_ordinal}", {
                            "ordinal": prompt_ordinal,
                            "requestId": request.get("id"),
                            "sessionId": params.get("sessionId"),
                            "prompt": params.get("prompt")
                        })
                    return
                if fail_marker and fail_marker in text:
                    respond_error(request.get("id"), "prompt rejected")
                else:
                    if os.environ.get("ACP_ASSISTANT_TEXT_ON_PROMPT"):
                        notify_update(params.get("sessionId"), {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": os.environ["ACP_ASSISTANT_TEXT_ON_PROMPT"]}
                        })
                    respond(request.get("id"), {
                        "stopReason": "end_turn",
                        "usage": {"inputTokens": 1, "outputTokens": 1}
                    })
            else:
                respond(request.get("id"), {})

        if defer_prompts and control_fifo:
            stdin_fd = sys.stdin.fileno()
            control_fd = os.open(control_fifo, os.O_RDWR | os.O_NONBLOCK)
            os.set_blocking(stdin_fd, False)
            stdin_buf = b""
            control_buf = b""
            while True:
                readable, _, _ = select.select([stdin_fd, control_fd], [], [])
                if stdin_fd in readable:
                    try:
                        chunk = os.read(stdin_fd, 65536)
                    except BlockingIOError:
                        chunk = b""
                    if not chunk:
                        break
                    stdin_buf += chunk
                    while b"\n" in stdin_buf:
                        raw, stdin_buf = stdin_buf.split(b"\n", 1)
                        handle_rpc_line(raw.decode("utf-8", errors="replace"))
                if control_fd in readable:
                    try:
                        chunk = os.read(control_fd, 65536)
                    except BlockingIOError:
                        chunk = b""
                    if chunk:
                        control_buf += chunk
                        while b"\n" in control_buf:
                            raw, control_buf = control_buf.split(b"\n", 1)
                            handle_control_line(raw.decode("utf-8", errors="replace"))
        elif os.environ.get("ACP_DROP_PROMPT_AFTER_PARTIAL_READ") == "1":
            import threading
            stdin_fd = sys.stdin.fileno()
            stdin_buf = b""
            while True:
                chunk = os.read(stdin_fd, 16384)
                if not chunk:
                    break
                stdin_buf += chunk
                while b"\n" in stdin_buf:
                    raw, stdin_buf = stdin_buf.split(b"\n", 1)
                    handle_rpc_line(raw.decode("utf-8", errors="replace"))
                if len(stdin_buf) >= 16384:
                    os.close(stdin_fd)
                    threading.Event().wait()
        else:
            for line in sys.stdin:
                handle_rpc_line(line)
        """#
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )
        return scriptURL
    }
}
