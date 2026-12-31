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

actor AutoWakeCatalogAuthorityGate {
    private var entered = false
    private var isOpen = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Bool, Never>] = []

    func requirement() async -> Bool {
        if !entered {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        if isOpen {
            return true
        }
        return await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered {
            return
        }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        waiters.forEach { $0.resume(returning: true) }
    }
}

@MainActor
final class AgentSessionLinkExecutionRuntimeTests: XCTestCase {
    func exerciseRepromptThroughTranscriptRefresh(stopBeforeDispatch: Bool) async throws {
        let controller = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder())
        let (host, fixture, _, _, _, _, _) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true,
            codexController: controller
        )
        let session = fixture.session
        session.selectedAgent = .codexExec
        let scope = host.scope
        let submissions = scope.submissions
        let command = try scope.admit(session: session)
        let target = try XCTUnwrap(submissions.programmaticTarget(command))
        let draft = "Original draft"
        let brief = "Approved rewritten brief"
        let message = "Provider instructions followed by the approved rewritten brief"
        session.draftText = draft
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: draft
        )
        guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
            return XCTFail("Expected the local input claim")
        }
        XCTAssertTrue(submissions.clearSubmittedDraft(claim))
        var didRefresh = false
        var deliveryWasOwnedAtRefresh = false
        let presentation = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
            binding: { observed in
                deliveryWasOwnedAtRefresh = scope.messageDelivery.hasPending(for: ObjectIdentifier(observed))
                didRefresh = scope.observation.catchUpDerivedTranscriptIfNeeded(for: observed, reason: .liveMutation)
                    || didRefresh
            }
        ))
        defer { scope.presentation.detach(presentation) }

        let row = AgentChatItem.user(brief, dispatchedProviderText: message)
        let admission = submissions.acceptCanonicalInput(.init(
            row: row, message: message, providerTaggedFiles: [],
            restorationDraftText: draft, followUpDraftText: draft, steeringDraftText: draft,
            workflow: nil, workflowMutationGeneration: nil, autoEffortSelection: nil,
            routerAudit: nil, autoEffortAudit: nil, repromptAudit: nil, steeringMessage: message,
            skipsSlashExpansion: true, registersLocalComposerOrigin: true, consumesPreparedAttachments: false,
            stopFence: nil, providerSwitchPreparation: nil
        ), claim: claim, host: host)
        if stopBeforeDispatch {
            session.stopState.invalidateScheduledStarts()
        }
        submissions.release(claim)
        await fixture.scope.messageDelivery.drain(for: ObjectIdentifier(session))

        if case let .refused(error) = admission { XCTFail(error) }
        XCTAssertTrue(didRefresh)
        XCTAssertTrue(deliveryWasOwnedAtRefresh)
        let userRows = session.items.filter { $0.kind == .user }
        if stopBeforeDispatch {
            XCTAssertTrue(controller.startedTurns.isEmpty)
            XCTAssertTrue(userRows.isEmpty)
            XCTAssertEqual(session.draftText, draft)
        } else {
            XCTAssertEqual(controller.startedTurns.count, 1)
            XCTAssertTrue(controller.startedTurns.first?.contains(message) == true)
            XCTAssertEqual(userRows.map(\.id), [row.id])
            XCTAssertTrue(session.draftText.isEmpty)
        }
        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" })
    }

    func assertCanonicalActiveCodexInput(stopDuringMismatch: Bool) async throws {
        let controller = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder())
        let (host, fixture, _, _, _, _, _) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true,
            codexController: controller
        )
        let session = fixture.session
        session.selectedAgent = .codexExec
        let command = try host.scope.admit(session: session)
        let started = await host.startCanonicalRequest(
            command: command, message: "First test message", options: .default, outcome: nil
        )
        XCTAssertEqual(started, .sent)
        guard started == .sent else { return }
        controller.markActiveTurn(id: "turn-1")
        await host.codexCoordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: session, sourceController: controller)
        XCTAssertTrue(session.runState.isActive)
        XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnID, "turn-1")
        let ticket = session.codexDispatchSerialGate.issueTicket()
        let entered = await session.codexDispatchSerialGate.awaitTurn(ticket)
        XCTAssertTrue(entered)

        let submissions = host.scope.submissions
        let target = try XCTUnwrap(submissions.programmaticTarget(command))
        let message = "Second test message"
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: message
        )
        guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
            session.codexDispatchSerialGate.finish(ticket)
            return XCTFail("Expected the local input claim")
        }
        let row = AgentChatItem.user(message, sequenceIndex: session.nextSequenceIndex)
        let admission = submissions.acceptCanonicalInput(.init(
            row: row, message: message, providerTaggedFiles: [],
            restorationDraftText: message, followUpDraftText: message, steeringDraftText: message,
            workflow: nil, workflowMutationGeneration: nil, autoEffortSelection: nil,
            routerAudit: nil, autoEffortAudit: nil, repromptAudit: nil, steeringMessage: message,
            skipsSlashExpansion: false, registersLocalComposerOrigin: true, consumesPreparedAttachments: false,
            stopFence: nil, providerSwitchPreparation: nil
        ), claim: claim, host: host)
        submissions.release(claim)
        XCTAssertNil(session.composerStartCancellation, "Another input must be admissible while the provider queue is held")
        var attemptedTurns: [String] = []
        if stopDuringMismatch {
            controller.steerHandler = { @MainActor _, expected in
                attemptedTurns.append(expected)
                // A newer edit prevents automatic rollback. The diagnostic must still distinguish
                // a refused steer from an unconfirmed write.
                session.draftText = "Later unsent draft typing"
                session.stopState.invalidateScheduledStarts()
                throw CodexTurnSteerError.expectedTurnMismatch(
                    expectedTurnID: expected, actualTurnID: "turn-2",
                    failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
                )
            }
        }
        defer { controller.steerHandler = nil }
        session.codexDispatchSerialGate.finish(ticket)
        guard case .queued = admission else { return XCTFail("Expected the admitted input producer") }
        await fixture.scope.messageDelivery.drain(for: ObjectIdentifier(session))

        XCTAssertEqual(controller.startedTurns.count, 1)
        if stopDuringMismatch {
            XCTAssertEqual(attemptedTurns, ["turn-1"])
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
            XCTAssertEqual(session.items.compactMap(\.recoveryDiagnostic).filter { $0.reason == "agentInput" }.map(\.outcome), ["notDispatched"])
            XCTAssertEqual(session.items.filter { $0.id == row.id }.map(\.text), [message])
            XCTAssertEqual(session.draftText, "Later unsent draft typing")
            return
        }
        XCTAssertEqual(controller.steeredTurns.count, 1)
        XCTAssertTrue(controller.steeredTurns.first?.contains(message) == true)
        XCTAssertEqual(session.items.count(where: { $0.id == row.id }), 1)
    }

    enum VisibleHeldTool: Equatable {
        case question, fileEdit, fileAction, oracle

        static let uneditedSource = "func visibleHostWitness() -> Int { 42 }\n"
        static let editedSource = "func visibleHostWitness() -> Int { 43 }\n"
    }

    enum DetachedShutdown {
        case workspaceDeletion, workspaceDeletionDuringSwitch, quit, sessionDeletion
    }

    enum FirstSaveAction: Equatable {
        case send, repromptRefresh, inactiveDraft, pin, switchTabs, stop
    }

    static let newChatReply = "Reply in the new chat."

    enum VisibleSubmission: Equatable {
        case composer, composerWithHiddenRow, remoteFollowUp, composerWhileSwitchingTabs
        case oversightProjection, oversightWhileSwitchingTabs, oversightWorkspaceSwitch, delegationDecisionResume
        case firstMessage(FirstSaveAction)

        var createsSession: Bool {
            if case .firstMessage = self { return true }
            return false
        }

        var switchesDuringStartup: Bool {
            self == .composerWhileSwitchingTabs || self == .oversightWhileSwitchingTabs
        }
    }

    func assertCanonicalCodexComputerUse(restored: Bool, bindWhenArming: Bool = false, hostInstalled: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CanonicalComputerUse-\(UUID())")
        let root = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-computer-use-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = GlobalSettingsStore.shared
        let previousAutoStart = settings.mcpAutoStart()
        settings.setMCPAutoStart(false, commit: false)
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer {
            CodexComputerUseWorkflow.setEnabledForTesting(nil)
            settings.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providers = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("No provider launch expected") },
            acp: { _, _ in preconditionFailure("No provider launch expected") },
            controller: { _, _ in preconditionFailure("No provider launch expected") }
        )
        let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providers, transport: transport)
        let agent = window.agentModeViewModel
        let bootstrap = agent.runtimeHost
        var tab = ComposeTabState()
        let sibling = ComposeTabState()
        let savedID = restored ? UUID() : nil
        tab.activeAgentSessionID = savedID
        var workspace = WorkspaceModel(name: "Canonical Codex", repoPaths: [root.path], customStoragePath: directory.appendingPathComponent("sessions"))
        workspace.composeTabs = [tab, sibling]
        workspace.activeComposeTabID = hostInstalled ? sibling.id : tab.id
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let creation = try await authority.create(
            workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(creation.disposition, .applied)
        if let savedID {
            _ = try await AgentSessionDataService.shared.saveAgentSession(.init(
                id: savedID, workspaceID: workspace.id, composeTabID: tab.id, name: "Saved Codex tab",
                items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Saved transcript"))],
                agentKind: AgentProviderKind.codexExec.rawValue
            ), for: workspace)
        }
        try await activateVisibleLifetimeWorkspace(workspace, in: window)
        let host = agent.runtimeHost
        addVisibleLifetimeHostCleanup(host)
        XCTAssertFalse(host === bootstrap)
        XCTAssertEqual(host.route.identity.kind, .independent)
        window.apiSettingsViewModel.isCodexConnected = true
        let session: AgentTabSession
        if hostInstalled {
            try await AsyncTestWait.waitUntil("select sibling before host publication") { agent.currentTabID == sibling.id }
            XCTAssertNil(host.scope.sessions[tab.id])
            // Match AgentHostSessionCreation's direct installation without a window mutation.
            session = host.scope.makeSession(tabID: tab.id)
            session.beginPersistentBindingTransition()
            try session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: XCTUnwrap(savedID), workspaceID: workspace.id))
            session.createdByOverseerSessionID = UUID()
            session.selectedAgent = .codexExec
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            var sessions = host.scope.sessions
            sessions[tab.id] = session
            host.scope.replaceSessions(sessions)
            XCTAssertTrue(agent.computerUseComposerProps(session: session).isVisible)
            XCTAssertTrue(agent.session(for: tab.id, createIfNeeded: false) === session)
            XCTAssertNil(host.scope.presentation.admissionAttachment(for: session))
            XCTAssertEqual(host.codexCoordinator.computerUseAdmissionMessage(session: session), CodexComputerUseWorkflow.ineligibleMessage)
            agent.isAgentModeActive = true
            await window.promptManager.switchComposeTab(tab.id, focusIntent: .userInitiated)
            try await AsyncTestWait.waitUntil("attach the selected host-installed lane") {
                agent.currentTabID == tab.id && host.scope.presentation.admissionAttachment(for: session) != nil
            }
            XCTAssertTrue(agent.sessions[tab.id] === session)
            let retiring = try host.scope.store.makeLaneArchiveAdmission([
                .init(workspaceID: workspace.id, tabID: tab.id, sessionID: XCTUnwrap(savedID))
            ])
            XCTAssertTrue(retiring.acquire())
            defer { retiring.release() }
            XCTAssertNotNil(host.scope.presentation.currentAttachment(for: session))
            XCTAssertNil(host.scope.presentation.admissionAttachment(for: session))
            XCTAssertEqual(host.codexCoordinator.computerUseAdmissionMessage(session: session), CodexComputerUseWorkflow.ineligibleMessage)
        } else if restored {
            try await AsyncTestWait.waitUntil("select the saved Codex tab") { agent.currentTabID == tab.id }
            session = try XCTUnwrap(agent.session(for: tab.id, createIfNeeded: true))
            let loaded = await agent.ensureSessionReady(tabID: tab.id)
            XCTAssertTrue(loaded === session)
            XCTAssertTrue(session.items.contains { $0.text == "Saved transcript" })
        } else if bindWhenArming {
            try await AsyncTestWait.waitUntil("select the unbound canonical tab") { agent.currentTabID == tab.id }
            session = try XCTUnwrap(agent.session(for: tab.id, createIfNeeded: true))
            session.selectedAgent = .codexExec
            XCTAssertNil(session.activeAgentSessionID)
        } else {
            let created = await agent.createAndActivateSessionTab()
            let createdTabID = try XCTUnwrap(created)
            try await AsyncTestWait.waitUntil("select the newly saved tab") { agent.currentTabID == createdTabID }
            session = try XCTUnwrap(agent.sessions[createdTabID])
            session.selectedAgent = .codexExec
        }
        let initialSessionID = session.activeAgentSessionID
        XCTAssertTrue(agent.runtimeHost === host)
        let presentation = host.scope.presentation
        let originalAttachment = try XCTUnwrap(presentation.currentAttachment(for: session))
        let coordinator = host.codexCoordinator
        let passingProbes = CodexAgentModeCoordinator.TestComputerUseProbes(preflight: { nil }, companionReady: true, reservedEntryExists: false)
        coordinator.test_computerUseProbes = passingProbes
        XCTAssertTrue(presentation.hasPresenter(for: session))
        XCTAssertTrue(agent.computerUseComposerProps(session: session).isVisible)
        XCTAssertNil(coordinator.nativeSlashCommandAvailabilityMessage(
            .computerUse, argumentsText: "", session: session, deferComputerUseRuntimeCheckUntilArming: true
        ))
        if restored {
            try await assertCanonicalCodexArmingRejectsStaleOrigin(session: session, sibling: sibling.id, window: window)
            coordinator.test_computerUseProbes = passingProbes
        }
        let message = await agent.armComputerUseForLocalUser(session: session)
        XCTAssertNil(message)
        let activation = try XCTUnwrap(session.pendingCodexComputerUseActivation)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.codexComputerUseArmingRequestID)
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        if let initialSessionID { XCTAssertEqual(sessionID, initialSessionID) }
        if let savedID { XCTAssertEqual(sessionID, savedID) }
        XCTAssertEqual(presentation.currentAttachment(for: session), originalAttachment)

        await window.promptManager.switchComposeTab(sibling.id, focusIntent: .userInitiated)
        try await AsyncTestWait.waitUntil("select sibling without detaching the Codex tab") { agent.currentTabID == sibling.id }
        let admitted = await coordinator.test_computerUseForNextTurn(session: session)
        XCTAssertTrue(admitted)
        XCTAssertEqual(session.pendingCodexComputerUseActivation, activation)
        session.parentSessionID = UUID()
        XCTAssertEqual(coordinator.nativeSlashCommandAvailabilityMessage(.computerUse, session: session), CodexComputerUseWorkflow.ineligibleMessage)
        session.parentSessionID = nil
        if restored {
            await coordinator.revokeCodexComputerUse(session: session, reason: "test")
            await window.promptManager.switchComposeTab(session.tabID, focusIntent: .userInitiated)
            try await AsyncTestWait.waitUntil("return to the original Codex tab") { agent.currentTabID == session.tabID }
            try await assertCanonicalCodexArmingRejectsStaleOrigin(session: session, sibling: sibling.id, window: window, reattach: true)
        } else {
            try presentation.detach(XCTUnwrap(presentation.currentAttachment(for: session)))
            let admittedAfterDetach = await coordinator.test_computerUseForNextTurn(session: session)
            XCTAssertFalse(admittedAfterDetach)
            XCTAssertNil(session.pendingCodexComputerUseActivation)
        }
    }

    func assertCanonicalCodexArmingRejectsStaleOrigin(
        session: AgentTabSession, sibling: UUID, window: WindowState, reattach: Bool = false
    ) async throws {
        let agent = window.agentModeViewModel
        let coordinator = agent.runtimeHost.codexCoordinator
        let gate = AgentSessionLinkStopSignal<Void>()
        var probes = 0
        coordinator.test_computerUseProbes = .init(preflight: {
            probes += 1
            if probes == 2 { await gate.value() }
            return nil
        }, companionReady: true, reservedEntryExists: false)
        let arming = Task { await agent.armComputerUseForLocalUser(session: session) }
        defer { gate.finish(())
            arming.cancel()
        }
        try await AsyncTestWait.waitUntil("reach the coordinator's final preflight", timeout: 3) { probes == 2 }
        let presentation = agent.runtimeHost.scope.presentation
        var replacement: AgentSessionPresentationRuntime.Attachment?
        defer { if let replacement { presentation.detach(replacement) } }
        if reattach {
            let original = try XCTUnwrap(presentation.currentAttachment(for: session))
            replacement = presentation.attachCurrent(
                session, presenter: TestAgentSessionPresenter(),
                isDestinationCurrent: { [weak agent, weak session] in
                    guard let agent, let session else { return false }
                    return agent.sessions[session.tabID] === session
                }, seed: { _ in }
            )
            XCTAssertNotNil(replacement)
            XCTAssertNotEqual(replacement, original)
        } else {
            await window.promptManager.switchComposeTab(sibling, focusIntent: .userInitiated)
            try await AsyncTestWait.waitUntil("replace arming focus with sibling") { agent.currentTabID == sibling }
            await window.promptManager.switchComposeTab(session.tabID, focusIntent: .userInitiated)
            try await AsyncTestWait.waitUntil("return focus before the old arming completes") { agent.currentTabID == session.tabID }
        }
        XCTAssertTrue(presentation.hasPresenter(for: session))
        gate.finish(())
        let refused = await arming.value
        XCTAssertEqual(refused, CodexComputerUseWorkflow.ineligibleMessage)
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertNil(agent.sessions[sibling]?.pendingCodexComputerUseActivation)
    }

    func runVisibleLifetimeWitness(
        switchWorkspace: Bool, failFinalSave: Bool = false, leaveOtherWindowOpen: Bool = false,
        explicitStop: Bool = false, detachedShutdown: DetachedShutdown? = nil,
        revokeLinkStartedRun: Bool = false, revokeDuringLinkSave: Bool = false, heldTool: VisibleHeldTool? = nil,
        submission: VisibleSubmission = .composer, withOutboundLink: Bool = false
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VisibleAgentLifetime-\(UUID())")
        let gitFixture = heldTool == .fileEdit ? try ReviewGitRepositoryFixture(name: "VisibleHost", parentDirectory: directory) : nil
        defer { gitFixture?.cleanup() }
        let root: URL
        let otherRoot: URL?
        if let gitFixture {
            root = try gitFixture.makeRepository(named: "original-root", files: ["Witness.swift": VisibleHeldTool.uneditedSource])
            let originalWorktree = directory.appendingPathComponent("original-worktree", isDirectory: true)
            _ = try gitFixture.runGit(["worktree", "add", "-b", "original-host-only", originalWorktree.path], at: root)
            otherRoot = try gitFixture.makeRepository(named: "other-root", files: ["Witness.swift": VisibleHeldTool.uneditedSource])
        } else {
            root = directory.appendingPathComponent("original-root")
            if heldTool == .fileAction {
                let other = directory.appendingPathComponent("other-root")
                try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                otherRoot = other
            } else { otherRoot = nil }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "visible-agent-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let gate = try AgentSessionLinkACPResponseGate(directory: directory)
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .openCode, commandPath: script.path, environment: [
            "ACP_HOLD_METHOD": "session/prompt", "ACP_RESPONSE_GATE": gate.path
        ])
        let backgroundReply = "Completed while another chat is selected."
        if submission.switchesDuringStartup {
            provider.environment["ACP_ASSISTANT_TEXT_ON_PROMPT"] = backgroundReply
            provider.usesDefaultNormalizer = true
        } else if submission == .firstMessage(.repromptRefresh) {
            provider.environment["ACP_ASSISTANT_TEXT_ON_PROMPT"] = Self.newChatReply
            provider.usesDefaultNormalizer = true
        }
        defer { gate.release() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("The fixture only launches ACP") }, acp: { _, _ in provider },
            controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
        )
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }

        let sessionID = UUID()
        var tab = ComposeTabState()
        tab.activeAgentSessionID = submission.createsSession ? nil : sessionID
        var workspace = WorkspaceModel(name: "Original", repoPaths: [root.path], customStoragePath: directory.appendingPathComponent("first"))
        var siblingTab = ComposeTabState()
        let needsObserver = revokeLinkStartedRun || withOutboundLink
            || [.oversightProjection, .oversightWhileSwitchingTabs, .oversightWorkspaceSwitch].contains(submission)
        if needsObserver { siblingTab.activeAgentSessionID = UUID() }
        workspace.composeTabs = detachedShutdown == .sessionDeletion || needsObserver || submission.switchesDuringStartup || submission == .firstMessage(.switchTabs)
            ? [tab, siblingTab] : [tab]
        workspace.activeComposeTabID = tab.id
        let second = WorkspaceModel(name: "Other", repoPaths: otherRoot.map { [$0.path] } ?? [], customStoragePath: directory.appendingPathComponent("second"))
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        for workspace in [workspace, second] {
            let result = try await authority.create(
                workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
            )
            XCTAssertEqual(result.disposition, .applied)
        }
        let oracle = heldTool == .oracle ? ControlledHostOracleTransport() : nil
        let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport, oracle: oracle)
        if oracle != nil { window.apiSettingsViewModel.isOpenAIKeyValid = true }
        try await activateVisibleLifetimeWorkspace(workspace, in: window)
        let agent = window.agentModeViewModel
        let host = agent.runtimeHost
        let activation = try XCTUnwrap(host.workspaceActivation)
        addVisibleLifetimeHostCleanup(host)
        let rootLease = try XCTUnwrap(activation.catalogFileLease)
        XCTAssertEqual(host.route.identity.kind, .independent)
        XCTAssertNotEqual(host.routeID, window.windowID)
        XCTAssertEqual(rootLease.snapshot.document.metadata.repoPaths, [root.path])
        XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)
        let registered = await transport.dashboardSnapshot()
        XCTAssertFalse(registered.isRunning, "Registering a canonical host must not start the transport")
        if case let .firstMessage(action) = submission {
            try await assertFirstMessageDelivery(
                window: window, workspace: workspace, sourceTabID: tab.id, siblingTabID: siblingTab.id,
                host: host, provider: provider, responseGate: gate, action: action
            )
            return
        }

        let session = host.scope.makeSession(tabID: tab.id)
        session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: sessionID, workspaceID: workspace.id))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.selectedAgent = .openCode
        session.oversight.autoWakeOnUpdates = false
        agent.test_installLiveSession(session)
        let command = try host.scope.admit(session: session)
        let outboundLink: (AgentSessionLinkRuntimeBridge, DomainAgentSessionLinkEndpointIdentity)?
        if withOutboundLink {
            let siblingID = try XCTUnwrap(siblingTab.activeAgentSessionID)
            let sibling = host.scope.makeSession(tabID: siblingTab.id)
            sibling.installPersistentSessionBinding(.init(tabID: siblingTab.id, sessionID: siblingID, workspaceID: workspace.id))
            sibling.recordRestorationAuthoritative(.persistedPayloadApplied)
            sibling.hasLoadedPersistedState = true
            agent.test_installLiveSession(sibling)
            let executor = try XCTUnwrap(host.scope.linkExecution)
            let endpoint = try XCTUnwrap(executor.agentSessionLinkObserverEndpoint(tabID: tab.id))
            let authority = DomainAgentSessionLinkAuthority(identity: .init(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: WindowStatesManager.shared.sessionLinkHost, toolAdvertisementInvalidator: { _ in })
            var notifiedTargetIDs: [UUID] = []
            let notification = NotificationCenter.default.publisher(
                for: .agentSessionLinkOverseerProjectionDidChange, object: agent
            ).sink { _ in
                notifiedTargetIDs = agent.monitorPillPropsByEndpoint[endpoint]?.outbound.map(\.targetSessionID) ?? []
            }
            let result = await bridge.addMonitorLink(observerSessionID: sessionID, rawTargetSessionID: siblingID.uuidString)
            guard case .added = result else { return XCTFail("Expected an outbound link, got \(result)") }
            await bridge.test_settleProjections()
            withExtendedLifetime(notification) {
                XCTAssertEqual(notifiedTargetIDs, [siblingID], "The presenter notification must observe the updated cache")
            }
            XCTAssertEqual(agent.monitorPillPropsByEndpoint[endpoint]?.outbound.map(\.targetSessionID), [siblingID])
            let hud = AgentNavigationHUDSnapshotBuilder.currentWindowSnapshot(windowState: window)
            let hudItem = try XCTUnwrap(hud.items.first { $0.tabID == tab.id })
            XCTAssertEqual(hudItem.windowID, window.windowID)
            XCTAssertEqual(hudItem.overseenSessionCount, 1, "Role lookup must use the independent host route")
            executor.test_agentSessionLinkHasActiveOutboundLink = { await bridge.hasActiveOutboundLink(observerEndpoint: $0) }
            outboundLink = (bridge, endpoint)
            do {
                _ = try await agent.mcpPreflightResidentActivation(sessionID: sessionID)
                XCTFail("An actual MCP activation must still refuse to adopt the overseer")
            } catch {
                XCTAssertTrue(String(describing: error).contains("MCP activation would revoke its oversight links"))
            }
        } else {
            outboundLink = nil
        }
        let rootIDs = try XCTUnwrap(activation.catalogFileLease).roots.map(\.id)
        XCTAssertEqual(rootIDs.count, 1)
        var resources = try await host.captureStartupResources(for: command)
        let failedSaveDestination: URL?
        if failFinalSave {
            session.isDirty = true
            try await host.scope.persistence.flushSaveRequired(writer: command.writer).get()
            let seed = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            failedSaveDestination = try XCTUnwrap(seed?.fileURL)
        } else {
            failedSaveDestination = nil
        }
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("present the original composer") {
            guard agent.currentTabID == tab.id, agent.sessions[tab.id] === session else { return false }
            presentedTarget = AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        XCTAssertEqual(target.expectedWriterIdentity, command.identity)
        if submission == .delegationDecisionResume {
            XCTAssertNotEqual(
                agent.runtimeHost.routeID, window.windowID,
                "Canonical visible host must exercise a route ID distinct from the physical window ID"
            )
            let batch = AgentDelegationDecisionBatch(decisions: [
                .init(outcome: "granted", targetSessionID: siblingTab.activeAgentSessionID, text: "Approval granted for oversight link.")
            ])
            let outcome = await agent.submitDelegationDecision(
                batch, tabID: tab.id, expectedSessionID: sessionID, stopFence: .init(session: session)
            )
            XCTAssertEqual(outcome, .submitted)
            try await AsyncTestWait.waitUntil("delegation decision launches the canonical ACP attempt") {
                session.agentTask != nil && session.runID != nil && session.acpController != nil
            }
            let resumeTask = try XCTUnwrap(session.agentTask)
            _ = try await routeScriptedHostProvider(session)
            try await gate.waitUntilEntered()
            XCTAssertEqual(provider.promptedMessages.count, 1)
            XCTAssertTrue(provider.promptedMessages[0].userMessage.contains("Approval granted for oversight link."))
            XCTAssertFalse(session.items.contains { $0.kind == .error && $0.text.contains("after five retries") })
            gate.release()
            await resumeTask.value
            XCTAssertEqual(session.runState, .completed)

            // Closing the physical presentation window must still fence a later decision start.
            window.beginClose()
            let closedBatch = AgentDelegationDecisionBatch(decisions: [
                .init(outcome: "granted", targetSessionID: siblingTab.activeAgentSessionID, text: "After window close.")
            ])
            let closedOutcome = await agent.submitDelegationDecision(
                closedBatch, tabID: tab.id, expectedSessionID: sessionID, stopFence: .init(session: session)
            )
            if case .submitted = closedOutcome {
                XCTFail("Closing physical window must not dispatch a delegation decision")
            }
            XCTAssertEqual(provider.promptedMessages.count, 1)
            return
        }
        if submission == .oversightWorkspaceSwitch {
            try await assertOversightRestoredAfterWorkspaceSwitch(
                window: window, workspace: workspace, otherWorkspace: second,
                observerTab: siblingTab, target: session, directory: directory
            )
            XCTAssertTrue(provider.promptedMessages.isEmpty)
            return
        }
        if submission == .oversightProjection {
            let observerID = try XCTUnwrap(siblingTab.activeAgentSessionID)
            let (bridge, observer) = try await addVisibleLink(
                agent: agent, observerTab: siblingTab, workspace: workspace, targetSessionID: sessionID
            )
            XCTAssertEqual(observer.windowID, host.routeID)
            XCTAssertNotEqual(observer.windowID, window.windowID)
            await bridge.test_settleProjections()
            let observed = agent.currentMonitorPillProps(tabID: tab.id)
            let overseer = agent.currentMonitorPillProps(tabID: siblingTab.id)
            XCTAssertEqual(overseer.outbound.map(\.targetSessionID), [sessionID])
            XCTAssertEqual(observed.inbound.map(\.observerSessionID), [observerID])
            XCTAssertTrue(agent.agentSessionLinkIsOverseer(tabID: siblingTab.id))
            let roles = agent.agentSessionLinkOversightRoles(expectedSessionIDs: [tab.id: sessionID, siblingTab.id: observerID])
            XCTAssertEqual(roles[tab.id]?.isOverseen, true)
            XCTAssertEqual(roles[siblingTab.id]?.overseeingCount, 1)
            XCTAssertTrue(agent.sidebarLiveOverseerRelations().contains(.init(overseerSessionID: observerID, overseenSessionID: sessionID)))
            let enableOutcome = await bridge.setAutoWakeOnOversightUpdates(true, observerEndpoint: observer)
            XCTAssertEqual(enableOutcome, .changed(enabled: true, activeLinkCount: 1))
            XCTAssertTrue(agent.currentMonitorPillProps(tabID: siblingTab.id).autoWakeOnUpdatesEnabled)
            XCTAssertTrue(bridge.setRoutineWakeInterval(enabled: true, seconds: 300, observerEndpoint: observer))
            XCTAssertTrue(agent.currentMonitorPillProps(tabID: siblingTab.id).routineWakeIntervalEnabled)
            let poll = try await bridge.authorizeTarget(
                operation: .monitorPoll, observerEndpoint: observer, targetSessionID: sessionID
            ).get()
            let reference = DomainAgentSessionLinkReference(linkID: poll.lease.linkID, generation: poll.lease.linkGeneration)
            let snooze = await bridge.autoWakeSnoozeProjection(
                observerEndpoint: observer, targetSessionID: sessionID,
                expectedReference: reference
            )
            XCTAssertNil(try snooze.get())
            let snoozeSet = await bridge.mutateAutoWakeSnooze(
                observerEndpoint: observer, targetSessionID: sessionID,
                expectedReference: reference, command: .set(durationSeconds: 300), origin: .user
            )
            XCTAssertNoThrow(try snoozeSet.get())
            let disableOutcome = await bridge.setAutoWakeOnOversightUpdates(false, observerEndpoint: observer)
            XCTAssertEqual(disableOutcome, .changed(enabled: false, activeLinkCount: 1))
            XCTAssertFalse(agent.currentMonitorPillProps(tabID: siblingTab.id).autoWakeOnUpdatesEnabled)

            // A transiently unhydrated canonical session must not leak a physical-window alias.
            let observerSession = try XCTUnwrap(host.scope.sessions[siblingTab.id])
            observerSession.hasLoadedPersistedState = false
            let transition = observerSession.beginPersistentBindingTransition()
            let leakedPhysicalAlias = WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCandidates().contains {
                $0.sessionID == observerID && $0.windowID == window.windowID
            }
            XCTAssertFalse(leakedPhysicalAlias, "Unhydrated canonical session must not leak a physical window alias")
            observerSession.finishPersistentBindingTransition(generation: transition)
            observerSession.recordRestorationAuthoritative(.persistedPayloadApplied)
            observerSession.hasLoadedPersistedState = true
            return
        }
        let prompt = "Retain the originating provider"
        let linkSaveGate = AutoWakeCatalogAuthorityGate()
        let originalSaver = host.scope.persistence.saver
        var linkSaveEntered = false
        if revokeDuringLinkSave {
            host.scope.persistence.saver = { payload, workspace, count in
                linkSaveEntered = true
                _ = await linkSaveGate.requirement()
                return try await originalSaver(payload, workspace, count)
            }
        }
        defer {
            if revokeDuringLinkSave {
                Task { await linkSaveGate.open() }
                host.scope.persistence.saver = originalSaver
            }
        }
        let linkedSend = revokeLinkStartedRun || submission == .oversightWhileSwitchingTabs ? try await startThroughVisibleLink(
            agent: agent, observerTab: siblingTab, workspace: workspace, targetSessionID: sessionID, message: prompt
        ) : nil
        if revokeDuringLinkSave, let revocation = linkedSend {
            try await AsyncTestWait.waitUntil("hold the accepted link row at its first save") { linkSaveEntered }
            await revocation.bridge.revokeLink(linkID: revocation.reference.linkID, generation: revocation.reference.generation)
            await linkSaveGate.open()
            let delivery = await revocation.delivery.value
            guard case let .receipt(receipt) = delivery else { return XCTFail("Expected durable link delivery, got \(delivery)") }
            XCTAssertEqual(receipt.deliveryState, .persisted)
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertTrue(provider.promptedMessages.isEmpty)
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            XCTAssertEqual(saved?.transcript?.turns.compactMap { $0.request?.text }, [prompt])
            return
        }
        var remoteSubmission: Task<RemoteCommandResponse, Error>?
        var hiddenRowID: UUID?
        defer { remoteSubmission?.cancel() }
        if linkedSend == nil {
            switch submission {
            case .composer, .composerWhileSwitchingTabs:
                let submitted = await agent.submitUserTurnCreatingSessionIfNeeded(text: prompt, target: target)
                guard submitted == .submitted else { return XCTFail("Composer did not accept the run: \(submitted)") }
            case .composerWithHiddenRow:
                let attempt = AgentComposerSubmitAttempt(
                    id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: prompt
                )
                guard case let .claimed(claim) = agent.claimComposerSubmitAttempt(attempt) else {
                    return XCTFail("Expected the visible composer claim")
                }
                let hidden = AgentChatItem.toolCall(name: "set_status", argsJSON: "{}")
                session.setItemsSilently([hidden], reason: .testOverride)
                let result = agent.submitUserTurn(
                    text: prompt, tabID: tab.id, composerOrigin: .localComposer, providerSwitchClaim: claim
                )
                agent.releaseComposerSubmitClaim(claim)
                guard result == .submitted else { return XCTFail("Expected dispatch during transcript reconciliation: \(result)") }
                hiddenRowID = hidden.id
            case .remoteFollowUp:
                let service = WindowRemoteAgentControlService(windowStatesManager: .shared)
                remoteSubmission = Task {
                    try await service.execute(.init(
                        operation: .followUp, workspaceID: workspace.id.uuidString,
                        sessionID: sessionID, message: prompt
                    ), authorizeDispatch: {})
                }
            case .firstMessage, .oversightProjection, .oversightWhileSwitchingTabs, .oversightWorkspaceSwitch, .delegationDecisionResume:
                return XCTFail("First messages must enter through the unlinked composer")
            }
        }
        try await AsyncTestWait.waitUntil("launch the originating ACP attempt") {
            session.agentTask != nil && session.runID != nil && session.acpController != nil
        }
        let task = try XCTUnwrap(session.agentTask)
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)
        if submission.switchesDuringStartup {
            await window.promptManager.switchComposeTab(siblingTab.id)
            let save = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync()
            XCTAssertTrue(save.acceptedForLifecycleAdmission)
            let canonical = await authority.canonicalWorkspaceSnapshot(workspace.id)
            XCTAssertEqual(canonical?.document.metadata.activeContextID, siblingTab.id)
            XCTAssertEqual(agent.currentTabID, siblingTab.id)
        }
        let routingReceipt = try await routeScriptedHostProvider(session)
        try await gate.waitUntilEntered()
        if submission == .composerWithHiddenRow {
            // Startup mutates the save token. Reconcile the exact writer with the provider
            // holding the accepted message, before it can produce its first reply.
            let hiddenID = try XCTUnwrap(hiddenRowID)
            try await host.scope.persistence.flushSaveRequired(writer: command.writer).get()
            XCTAssertFalse(session.items.contains { $0.id == hiddenID })
            XCTAssertTrue(session.items.contains { $0.kind == .user && $0.text == prompt })
        }
        if submission != .composer {
            if let remoteSubmission {
                let response = try await remoteSubmission.value
                XCTAssertTrue(response.accepted)
                XCTAssertEqual(response.sessionID, sessionID)
                XCTAssertNil(session.mcpControlContext)
                XCTAssertFalse(session.isMCPOriginated)
                XCTAssertEqual(try host.scope.admit(session: session).identity, command.identity)
                if let (bridge, endpoint) = outboundLink {
                    let linkIsActive = await bridge.hasActiveOutboundLink(observerEndpoint: endpoint)
                    XCTAssertTrue(linkIsActive, "A Remote follow-up must preserve the outbound oversight link")
                }
            }
            XCTAssertEqual(provider.promptedMessages.count, 1)
            XCTAssertTrue(provider.promptedMessages[0].userMessage.contains(prompt))
            XCTAssertEqual(session.items.count(where: { $0.kind == .user && $0.text.contains(prompt) }), 1)
            gate.release()
            await task.value
            if submission.switchesDuringStartup {
                XCTAssertEqual(agent.currentTabID, siblingTab.id)
                XCTAssertEqual(session.runState, .completed)
                XCTAssertEqual(try host.scope.admit(session: session).identity, command.identity)
                try await host.scope.persistence.flushSaveRequired(writer: command.writer).get()
                let persisted = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
                XCTAssertTrue(persisted?.toLiveItems().contains { $0.kind == .assistant && $0.text == backgroundReply } == true)
                if let linkedSend {
                    let delivery = await linkedSend.delivery.value
                    guard case let .receipt(receipt) = delivery else { return XCTFail("Oversight send did not produce a receipt") }
                    XCTAssertEqual(receipt.targetSessionID, sessionID)
                    XCTAssertEqual(receipt.deliveryState, .runStarted)
                }
            }
            return
        }
        let started = await transport.dashboardSnapshot()
        XCTAssertTrue(started.isRunning, "The originating provider demand starts transport with Auto Start off")
        XCTAssertFalse(GlobalSettingsStore.shared.mcpAutoStart())
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let completeHeldTool: (@MainActor () async throws -> Void)? = if let heldTool {
            try await holdVisibleTool(
                heldTool, runtime: runtime, host: host, session: session, workspaceID: workspace.id,
                root: root, otherRoot: otherRoot, receipt: routingReceipt, oracle: oracle
            )
        } else {
            nil
        }

        func finishHeldTool() async throws {
            try await completeHeldTool?()
            guard heldTool == .fileAction else { return }

            // Creating the file changes this tab's selection. The original run still owns
            // its roots, but a new launch must no longer accept the pre-create input.
            XCTAssertFalse(resources.isCurrent)
            let refreshed = try await host.captureStartupResources(for: command)
            XCTAssertEqual(refreshed.context, resources.context)
            XCTAssertEqual(refreshed.origin.identity, command.identity)
            let input = try await refreshed.initialThreadInput(for: session)
            XCTAssertTrue(try XCTUnwrap(input).selection.selectedPaths.contains(root.appendingPathComponent("scaffold.md").path))
            resources = refreshed
        }

        func assertOriginalAttempt() throws {
            XCTAssertEqual(try host.scope.admit(session: session).identity, command.identity)
            XCTAssertFalse(host.scope.isRetiring)
            XCTAssertTrue(session.acpController === controller)
            XCTAssertEqual(session.runID, runID)
            XCTAssertEqual(session.activeRunAttemptID, attemptID)
            XCTAssertTrue(host.workspaceActivation === activation)
            XCTAssertTrue(activation.catalogFileLease === rootLease)
            XCTAssertTrue(rootLease.rootsAreCurrent)
            XCTAssertTrue(resources.isCurrent)
            XCTAssertFalse(host.route.isClosing)
            XCTAssertEqual(provider.promptedMessages.count, 1)
        }

        if explicitStop {
            // A delayed presenter discard, even with this run ID, has no independent cleanup
            // receipt. It must not precede the originating provider's explicit Stop authority.
            await agent.cleanupMCPRunRoutingForDiscardedSession(
                boundSessionID: sessionID, liveSession: session, explicitRunID: runID, reason: "late presenter discard"
            )
            XCTAssertFalse(routingReceipt.isConsumed)
            try assertOriginalAttempt()
            let stopFence = AgentRunStartStopFence(session: session)
            let target = agent.makeRunCancelTarget(tabID: tab.id, session: session)
            let stop = Task { await agent.cancelAgentRun(target: target) }
            try await AsyncTestWait.waitUntil("explicit Stop fences the exact accepted turn") { !stopFence.permitsStart(of: session) }
            gate.release()
            let didStop = await stop.value
            XCTAssertTrue(didStop)
            await task.value
            XCTAssertEqual(session.runState, .cancelled)
            XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
            XCTAssertEqual(try host.scope.admit(session: session).identity, command.identity)
            XCTAssertFalse(host.scope.isRetiring)
            XCTAssertFalse(host.route.isClosing)
            XCTAssertEqual(provider.promptedMessages.count, 1)
            return
        }

        if detachedShutdown == .workspaceDeletionDuringSwitch {
            let suspension = TestReleaseFence(name: "hold prepared B before presentation adoption")
            agent.test_afterPreparingWorkspaceHost = { owner in
                if owner.workspaceID == second.id { await suspension.enterAndWait() }
            }
            defer {
                suspension.release()
                agent.test_afterPreparingWorkspaceHost = nil
            }
            let switching = Task { try await activateVisibleLifetimeWorkspace(second, in: window) }
            addTeardownBlock { _ = await switching.result }
            guard await suspension.waitUntilEntered() else { return XCTFail("Switch did not prepare B") }
            XCTAssertTrue(agent.runtimeHost === host)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, second.id)
            let provenance = OpenWindowsDelegationProvenanceSource(windows: { [window] })
            XCTAssertEqual(provenance.resolutionState(for: sessionID), .unique)
            XCTAssertEqual(provenance.placement(for: sessionID)?.workspaceID, workspace.id)
            try assertOriginalAttempt()
            try await assertExplicitDetachedShutdown(
                .workspaceDeletion, host: host, session: session, attemptID: attemptID, workspaceID: workspace.id,
                releaseProvider: { gate.release() }
            )
            suspension.release()
            try await switching.value
            XCTAssertFalse(agent.runtimeHost === host)
            XCTAssertEqual(agent.runtimeHost.workspaceActivation?.key.owner.workspaceID, second.id)
            XCTAssertFalse(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host })
            XCTAssertEqual(provider.promptedMessages.count, 1)
            return
        }

        let otherWindow: WindowState?
        if leaveOtherWindowOpen {
            let other = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
            try await activateVisibleLifetimeWorkspace(second, in: other)
            otherWindow = other
        } else {
            otherWindow = nil
        }
        let incoming: WindowState
        if switchWorkspace {
            try await activateVisibleLifetimeWorkspace(second, in: window)
            XCTAssertFalse(agent.runtimeHost === host)
            XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
            addVisibleLifetimeHostCleanup(agent.runtimeHost)
            try assertOriginalAttempt()
            if let otherRoot {
                let visible = await window.workspaceFilesViewModel.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                XCTAssertEqual(visible.map(\.standardizedFullPath), [otherRoot.standardizedFileURL.path])
            }
            try await finishHeldTool()
            if otherRoot != nil {
                let retained = await window.workspaceRuntimeRegistry?.runtime(for: workspace.id)
                XCTAssertTrue(retained?.fileContextStore === rootLease.resources.files, "The running Agent still holds the original workspace runtime")
            }
            let adopted = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                XCTAssertNil(agent.observedSession(for: session.tabID))
            } onChange: {
                adopted.withLock { $0 = true }
            }
            try await activateVisibleLifetimeWorkspace(workspace, in: window)
            XCTAssertTrue(adopted.withLock { $0 }, "Returning to a retained host must refresh an empty lookup.")
            XCTAssertTrue(agent.observedSession(for: session.tabID) === session)
            if otherRoot != nil {
                let visible = await window.workspaceFilesViewModel.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                XCTAssertEqual(visible.map(\.id), rootIDs)
            }
            try await assertSupersededVisibleAdoption(workspace, other: second, in: window, retains: host)
            incoming = window
        } else if let otherWindow {
            WindowStatesManager.shared.unregisterWindowState(window)
            await window.tearDown()
            XCTAssertTrue(WindowStatesManager.shared.allWindows.contains { $0 === otherWindow })
            XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
            try assertOriginalAttempt()
            try await activateVisibleLifetimeWorkspace(workspace, in: otherWindow)
            incoming = otherWindow
        } else {
            WindowStatesManager.shared.unregisterWindowState(window)
            await window.tearDown()
            XCTAssertTrue(WindowStatesManager.shared.allWindows.isEmpty)
            XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
            XCTAssertFalse(AppDelegate.shouldTerminateAfterLastWindowClosed(isBackgrounded: false))
            try assertOriginalAttempt()
            try await finishHeldTool()
            if let revocation = linkedSend {
                let fence = AgentRunStartStopFence(session: session)
                let revoke = Task { await revocation.bridge.revokeLink(linkID: revocation.reference.linkID, generation: revocation.reference.generation) }
                try await AsyncTestWait.waitUntil("revocation fences the exact link-started attempt") { !fence.permitsStart(of: session) }
                gate.release()
                await revoke.value
                await task.value
                await host.scope.messageDelivery.drain(for: ObjectIdentifier(session))
                XCTAssertEqual(session.runState, .cancelled)
                XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
                XCTAssertTrue(command.writer.ownsPersistentClaim)
                XCTAssertNil(session.linkStartedAttempt)
                XCTAssertFalse(host.scope.isRetiring)
                XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)
                XCTAssertEqual(provider.promptedMessages.count, 1)
                return
            }
            if detachedShutdown == .sessionDeletion {
                let sibling = host.scope.makeSession(tabID: siblingTab.id)
                sibling.installPersistentSessionBinding(.init(tabID: siblingTab.id, sessionID: UUID(), workspaceID: workspace.id))
                sibling.recordRestorationAuthoritative(.persistedPayloadApplied)
                sibling.hasLoadedPersistedState = true
                var installed = host.scope.sessions
                installed[sibling.tabID] = sibling
                host.scope.replaceSessions(installed)
                let siblingWriter = try host.scope.admit(session: sibling).identity
                // A completed drain removes itself from the registry. Capture this writer's
                // drain after provider cancellation and before its terminal commit.
                let execution = try XCTUnwrap(host.scope.execution)
                let previous = execution.testBeforeCancellationCommit
                var capturedDrain: AgentSessionHostDrainRuntime?
                execution.testBeforeCancellationCommit = { current in
                    if current === session {
                        capturedDrain = host.scope.sessionRemovalDrains[ObjectIdentifier(current)]
                        gate.release()
                    }
                    await previous?(current)
                }
                defer { execution.testBeforeCancellationCommit = previous }
                try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
                let drain = try XCTUnwrap(capturedDrain)
                XCTAssertEqual(drain.sessionRemoval, .deletion)
                let acknowledgement = await drain.wait(until: ContinuousClock.now.advanced(by: .seconds(2)))
                XCTAssertEqual(acknowledgement, .released)
                XCTAssertEqual(session.runState, .cancelled)
                XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
                XCTAssertFalse(command.writer.ownsPersistentClaim)
                XCTAssertTrue(host.scope.sessionRemovalDrains.isEmpty)
                XCTAssertFalse(host.scope.isRetiring)
                XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)
                XCTAssertTrue(rootLease.rootsAreCurrent)
                XCTAssertEqual(try host.scope.admit(session: sibling).identity, siblingWriter)
                let deleted = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
                XCTAssertNil(deleted)
                XCTAssertEqual(provider.promptedMessages.count, 1)
                return
            }
            if let detachedShutdown {
                try await assertExplicitDetachedShutdown(
                    detachedShutdown, host: host, session: session, attemptID: attemptID, workspaceID: workspace.id,
                    releaseProvider: { gate.release() }
                )
                XCTAssertEqual(provider.promptedMessages.count, 1)
                return
            }
            if let failedSaveDestination {
                try await assertVisibleSaveRecovery(
                    destination: failedSaveDestination, host: host, session: session, workspace: workspace,
                    runtime: runtime, providerResources: providerResources, transport: transport, prompt: prompt,
                    releaseProvider: { gate.release() }
                )
                XCTAssertEqual(provider.promptedMessages.count, 1)
                return
            }

            let saveGate = AutoWakeCatalogAuthorityGate()
            let originalSaver = host.scope.persistence.saver
            var terminalSaveEntered = false
            host.scope.persistence.saver = { payload, workspace, count in
                if !session.runState.isActive, session.lastTerminalCommitRevision != nil {
                    terminalSaveEntered = true
                    _ = await saveGate.requirement()
                }
                return try await originalSaver(payload, workspace, count)
            }
            defer {
                Task { await saveGate.open() }
                host.scope.persistence.saver = originalSaver
            }
            gate.release()
            try await AsyncTestWait.waitUntil("hold the terminal save with no window") { terminalSaveEntered }
            XCTAssertFalse(session.runState.isActive)
            XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
            XCTAssertTrue(host.scope.saveQueue.inFlightSessionIDs.contains(sessionID))
            XCTAssertFalse(AppDelegate.shouldTerminateAfterLastWindowClosed(isBackgrounded: false))
            XCTAssertTrue(resources.isCurrent)
            await saveGate.open()
            await task.value
            try await AsyncTestWait.waitUntil("automatically save before reopening") {
                !session.isDirty && !host.scope.saveQueue.inFlightSessionIDs.contains(sessionID)
            }
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            XCTAssertEqual(try XCTUnwrap(saved?.transcript).turns.compactMap { $0.request?.text }, [prompt])

            incoming = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
            await incoming.workspaceManager.awaitInitialized()
            try await activateVisibleLifetimeWorkspace(workspace, in: incoming)
        }
        let routed = await incoming.navigateAgentDeepLinkTab(tab.id, sessionID: sessionID, workspaceID: workspace.id)
        XCTAssertEqual(routed, .routed)
        XCTAssertTrue(incoming.agentModeViewModel.runtimeHost === host)
        XCTAssertTrue(incoming.agentModeViewModel.sessions[tab.id] === session)
        if switchWorkspace || leaveOtherWindowOpen {
            XCTAssertTrue(incoming.agentModeViewModel.tabsWithActiveAgentRun.contains(tab.id))
            try assertOriginalAttempt()
            if switchWorkspace {
                try await assertSwitchDuringFinalSave(host: host, session: session, in: incoming, to: second, releaseProvider: { gate.release() })
            } else {
                gate.release()
            }
            await task.value
        } else {
            XCTAssertFalse(incoming.agentModeViewModel.tabsWithActiveAgentRun.contains(tab.id))
            XCTAssertEqual(try host.scope.admit(session: session).identity, command.identity)
        }
        XCTAssertFalse(session.runState.isActive)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
        XCTAssertEqual(provider.promptedMessages.count, 1)
        try await host.scope.persistence.flushSaveRequired(for: tab.id, workspaceID: workspace.id).get()
        let record = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
        XCTAssertEqual(record?.id, sessionID)
        XCTAssertEqual(try XCTUnwrap(record?.transcript).turns.compactMap { $0.request?.text }, [prompt])
    }

    func holdVisibleTool(
        _ heldTool: VisibleHeldTool, runtime: MCPDomainRuntime, host: AgentSessionRuntimeHost, session: AgentTabSession,
        workspaceID: UUID, root: URL, otherRoot: URL?, receipt: MCPRunRoutingCleanupReceipt, oracle: ControlledHostOracleTransport?
    ) async throws -> @MainActor () async throws -> Void {
        let connectionID = UUID()
        let installation = await host.route.installPendingPolicy(receipt, connectionID: connectionID, clientName: nil, tabID: session.tabID)
        let token = try XCTUnwrap(installation?.token)
        let isCurrent = await host.route.canCommitPendingPolicy(receipt, token: token)
        XCTAssertTrue(isCurrent)
        let registration = try await runtime.routingCoordinator.currentRegistration(connectionID: connectionID)
        await ServerNetworkManager.shared.debugSeedConnectionRunRouting(
            connectionID: connectionID, runID: receipt.runID, purpose: .agentModeRun,
            windowID: host.routeID, registration: receipt
        )
        let principalID = UUID()
        func invoke(_ tool: String, _ args: [String: Value]) async throws -> Value {
            let resolution = try await runtime.domainHost.resolve(toolName: tool, scope: .window(id: host.routeID))
            let invocationID = UUID()
            let security = DomainToolInvocationSecurityContext(
                principal: .init(
                    principalID: principalID, stableKey: "visible-tool-witness", displayName: "Scripted provider",
                    kind: .runScoped, assurance: .hostLaunchToken, processID: nil, runID: receipt.runID,
                    provider: "openCode", verifiedIdentityFingerprint: nil
                ),
                connectionID: connectionID, connectionGeneration: registration.generation, invocationID: invocationID,
                runtimeID: runtime.identity.runtimeID, runtimeGeneration: runtime.identity.lifecycleGeneration,
                workspaceID: workspaceID, authorizedCanonicalRoots: [root.path], ephemeralGrantedToolNames: [tool]
            )
            let context = ToolInvocationContext.trustedLocal(toolName: tool, metadata: .init(connectionID: connectionID, clientName: nil, windowID: host.routeID))
            var invocationResult: Value?
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                invocationResult = try await MCPInvocationContextBridge.withInvocation(context) {
                    try await runtime.domainHost.invoke(.init(
                        invocationID: invocationID, connectionID: connectionID, resolution: resolution, arguments: args, securityContext: security
                    ))
                }
            }
            return try XCTUnwrap(invocationResult)
        }

        if let oracle {
            let task = Task { @MainActor in try await invoke("ask_oracle", [
                "message": .string("Hold Oracle across workspace switch"),
                "model": .string(AIModel.gpt54Mini.rawValue),
                "additional_oracles": .array([])
            ]) }
            addTeardownBlock { task.cancel() }
            try await AsyncTestWait.waitUntil("visible Oracle is streaming") { await oracle.isWaitingForSwitch }
            return {
                XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
                await oracle.finishSwitch()
                let result = try await task.value
                XCTAssertEqual(result.objectValue?["response"], .string("Workspace A"))
                let history = try await invoke("oracle_chat_log", ["chat_id": XCTUnwrap(result.objectValue?["chat_id"])])
                XCTAssertEqual(history.objectValue?["context_id"], .string(session.tabID.uuidString))
                XCTAssertEqual(history.objectValue?["messages"]?.arrayValue?.last?.objectValue?["text"], .string("Workspace A"))
            }
        }
        if heldTool == .fileAction {
            let lease = try XCTUnwrap(host.workspaceActivation?.catalogFileLease)
            let rootID = try XCTUnwrap(lease.roots.first?.id)
            let loaded = await lease.resources.files.fileSystemServiceForTesting(rootID: rootID)
            let service = try XCTUnwrap(loaded)
            let gate = AutoWakeCatalogAuthorityGate()
            let entered = expectation(description: "file action admitted on the original root")
            await service.setMutationIOWillBeginHandlerForTesting { operation in
                guard operation == .create else { return }
                entered.fulfill()
                _ = await gate.requirement()
            }
            let path = root.appendingPathComponent("scaffold.md").path
            let task = Task { try await invoke("file_actions", ["action": .string("create"), "path": .string(path), "content": .string("workspace A")]) }
            addTeardownBlock {
                await gate.open()
                await service.setMutationIOWillBeginHandlerForTesting(nil)
                _ = await task.result
            }
            await fulfillment(of: [entered], timeout: 10)
            return {
                XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
                await gate.open()
                let result = try await task.value
                XCTAssertEqual(result.objectValue?["mutation_state"], .string("applied"))
                XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "workspace A")
                let other = try XCTUnwrap(otherRoot).appendingPathComponent("scaffold.md")
                XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
                let selected = try await invoke("manage_selection", ["op": .string("get"), "path_display": .string("full")])
                XCTAssertTrue(try XCTUnwrap(selected.objectValue?["files"]?.arrayValue).contains { $0.objectValue?["path"] == .string(path) })
            }
        }
        if heldTool == .fileEdit {
            return try await holdVisibleFileEdit(host: host, session: session, root: root, otherRoot: otherRoot, invoke: invoke)
        }
        let executor = try XCTUnwrap(host.scope.linkExecution)
        let endpoint = try XCTUnwrap(executor.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let windows = WindowStatesManager.shared.sessionLinkHost
        let candidate = try XCTUnwrap(windows.agentSessionLinkCandidate(for: endpoint, includeLocation: false))
        var earlyResult: Result<Value, Error>?
        let question = Task<Value, Error> { @MainActor in
            do {
                let response = try await invoke("ask_user", ["question": .string("Continue the originating turn?"), "timeout_seconds": .int(30)])
                earlyResult = .success(response)
                return response
            } catch {
                earlyResult = .failure(error)
                throw error
            }
        }
        addTeardownBlock { question.cancel() }
        try await AsyncTestWait.waitUntil("hold the exact visible-host question") {
            earlyResult != nil || windows.agentSessionLinkPendingInteraction(for: candidate).interaction != nil
        }
        if let earlyResult { XCTFail("Question finished before suspension: \(earlyResult)") }
        let interaction = try XCTUnwrap(windows.agentSessionLinkPendingInteraction(for: candidate).interaction)
        return {
            XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
            XCTAssertEqual(windows.agentSessionLinkPendingInteraction(for: candidate).interaction?.id, interaction.id)
            let expectedAnswer = "Use the original retained workspace"
            let payload = try AgentRunMCPToolService.parseResponsePayload(args: ["answers": .object(["response": .string(expectedAnswer)])])
            let wrong = await windows.agentSessionLinkRespondToPendingInteraction(
                for: candidate, request: .init(interactionID: UUID(), payload: payload), authorize: { true }
            )
            XCTAssertEqual(wrong, .interactionMismatch(currentInteractionID: interaction.id))
            let answer = await windows.agentSessionLinkRespondToPendingInteraction(
                for: candidate, request: .init(interactionID: interaction.id, payload: payload), authorize: { true }
            )
            XCTAssertEqual(answer, .submitted(kind: .question, decision: "answered"))
            let response = try await question.value
            XCTAssertEqual(response.objectValue?["response"]?.stringValue, expectedAnswer)
        }
    }

    func holdVisibleFileEdit(
        host: AgentSessionRuntimeHost, session: AgentTabSession, root: URL, otherRoot: URL?,
        invoke: @escaping @MainActor (String, [String: Value]) async throws -> Value
    ) async throws -> @MainActor () async throws -> Void {
        let file = root.appendingPathComponent("Witness.swift")
        let otherFile = try XCTUnwrap(otherRoot).appendingPathComponent("Witness.swift")
        let interactions = try XCTUnwrap(host.scope.installedInteractions)
        let command = try host.scope.admit(session: session)
        let approvalScope = ApplyEditsApprovalScope(windowID: host.routeID, tabID: session.tabID)
        await interactions.approvalStore.setAutoEditEnabled(false, for: approvalScope, updateGlobalDefault: false)
        let operationID = "visible-host-edit-witness"
        var earlyResult: Result<Value, Error>?
        let edit = Task<Value, Error> { @MainActor in
            do {
                let response = try await invoke("apply_edits", [
                    "path": .string(file.path), "search": .string("{ 42 }"), "replace": .string("{ 43 }"),
                    "operation_id": .string(operationID)
                ])
                earlyResult = .success(response)
                return response
            } catch {
                earlyResult = .failure(error)
                throw error
            }
        }
        addTeardownBlock { edit.cancel() }
        try await AsyncTestWait.waitUntil("hold the exact visible-host protected edit") {
            earlyResult != nil || session.pendingApplyEditsReview != nil
        }
        if let earlyResult { XCTFail("Protected edit finished before suspension: \(earlyResult)") }
        let review = try XCTUnwrap(session.pendingApplyEditsReview)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), VisibleHeldTool.uneditedSource)
        return {
            XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
            XCTAssertTrue(command.isCurrent)
            XCTAssertEqual(session.pendingApplyEditsReview?.id, review.id)
            let stale = await interactions.submitApplyEditsReviewDecision(command: command, reviewID: UUID(), decision: .accept)
            XCTAssertFalse(stale)
            XCTAssertEqual(session.pendingApplyEditsReview?.id, review.id)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), VisibleHeldTool.uneditedSource)

            let accepted = await interactions.submitApplyEditsReviewDecision(command: command, reviewID: review.id, decision: .accept)
            guard accepted else { return XCTFail("The originating command must accept its pending review") }
            try await AsyncTestWait.waitUntil("settle the approved originating edit") { earlyResult != nil }
            let result: Value
            do {
                result = try await edit.value
            } catch {
                let didWrite = (try? String(contentsOf: file, encoding: .utf8)) == VisibleHeldTool.editedSource
                XCTFail("Originating edit invocation failed after approval (didWrite: \(didWrite)): \(error)")
                throw error
            }
            XCTAssertEqual(result.objectValue?["edits_applied"]?.intValue, 1, "\(result)")
            XCTAssertEqual(result.objectValue?["operation_id"]?.stringValue, operationID)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), VisibleHeldTool.editedSource)
            XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), VisibleHeldTool.uneditedSource)
            do {
                let diff = try await invoke("git", ["op": .string("diff"), "detail": .string("patches")])
                XCTAssertTrue(String(describing: diff).contains("+func visibleHostWitness() -> Int { 43 }"), "\(diff)")
                let worktrees = try await invoke("manage_worktree", ["op": .string("list")])
                let branches = worktrees.objectValue?["worktrees"]?.arrayValue?.compactMap { $0.objectValue?["branch"]?.stringValue }
                XCTAssertEqual(Set(branches ?? []), ["main", "original-host-only"])
                XCTAssertFalse(String(describing: worktrees).contains(otherFile.deletingLastPathComponent().path), "\(worktrees)")
            } catch {
                XCTFail("Git failed on the retained originating root: \(error)")
                throw error
            }
        }
    }

    func startThroughVisibleLink(
        agent: AgentModeViewModel, observerTab: ComposeTabState, workspace: WorkspaceModel, targetSessionID: UUID, message: String
    ) async throws -> (
        bridge: AgentSessionLinkRuntimeBridge, reference: DomainAgentSessionLinkReference,
        delivery: Task<AgentSessionLinkRuntimeBridge.SendOutcome, Never>
    ) {
        let (bridge, endpoint) = try await addVisibleLink(
            agent: agent, observerTab: observerTab, workspace: workspace, targetSessionID: targetSessionID
        )
        let authorization = await bridge.authorizeTarget(operation: .monitorSend, observerEndpoint: endpoint, targetSessionID: targetSessionID)
        let target = try authorization.get()
        let delivery = Task { await bridge.send(target: target, message: message, idempotencyKey: UUID().uuidString, workflowReference: nil) }
        addTeardownBlock { _ = await delivery.value }
        return (bridge, .init(linkID: target.lease.linkID, generation: target.lease.linkGeneration), delivery)
    }

    func addVisibleLink(
        agent: AgentModeViewModel, observerTab: ComposeTabState, workspace: WorkspaceModel, targetSessionID: UUID,
        intentStore: AgentSessionOversightIntentStore? = nil
    ) async throws -> (AgentSessionLinkRuntimeBridge, DomainAgentSessionLinkEndpointIdentity) {
        let host = agent.runtimeHost
        let observer = host.scope.makeSession(tabID: observerTab.id)
        let observerID = try XCTUnwrap(observerTab.activeAgentSessionID)
        observer.installPersistentSessionBinding(.init(tabID: observerTab.id, sessionID: observerID, workspaceID: workspace.id))
        observer.recordRestorationAuthoritative(.persistedPayloadApplied)
        observer.hasLoadedPersistedState = true
        observer.oversight.autoWakeOnUpdates = false
        agent.test_installLiveSession(observer)
        let executor = try XCTUnwrap(host.scope.linkExecution)
        let endpoint = try XCTUnwrap(executor.agentSessionLinkObserverEndpoint(tabID: observer.tabID))
        let authority = DomainAgentSessionLinkAuthority(identity: .init(
            runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
        ))
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: WindowStatesManager.shared.sessionLinkHost, toolAdvertisementInvalidator: { _ in })
        if let intentStore { await bridge.bootstrapIntentStore(intentStore) }
        let candidates = WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCandidates(forSessionIDs: [observerID, targetSessionID], includeLocation: false)
        XCTAssertEqual(candidates[observerID]?.map(\.domainEndpoint), [endpoint])
        XCTAssertEqual(candidates[targetSessionID]?.map(\.windowID), [host.routeID])
        let added = await bridge.addMonitorLink(observerSessionID: observerID, rawTargetSessionID: targetSessionID.uuidString)
        guard case .added = added else {
            XCTFail("Expected a live visible-host grant, got \(added)")
            throw CancellationError()
        }
        return (bridge, endpoint)
    }

    func assertOversightRestoredAfterWorkspaceSwitch(
        window: WindowState, workspace: WorkspaceModel, otherWorkspace: WorkspaceModel,
        observerTab: ComposeTabState, target: AgentTabSession, directory: URL
    ) async throws {
        let agent = window.agentModeViewModel
        let host = agent.runtimeHost
        let targetID = try XCTUnwrap(target.activeAgentSessionID)
        let store = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent("Backups"), mode: .enabled
        )
        let (bridge, observer) = try await addVisibleLink(
            agent: agent, observerTab: observerTab, workspace: workspace, targetSessionID: targetID, intentStore: store
        )
        let pair = AgentSessionOversightIntent(observerSessionID: observer.sessionID, targetSessionID: targetID)
        let savedToken = await store.token(for: pair)
        let originalToken = try XCTUnwrap(savedToken)
        let originalInventory = await bridge.authority.links(forObserverEndpoint: observer)
        XCTAssertEqual(originalInventory.items.map(\.targetSessionID), [targetID])
        let originalLink = try XCTUnwrap(originalInventory.items.first)
        let originalReference = DomainAgentSessionLinkReference(linkID: originalLink.linkID, generation: originalLink.generation)
        XCTAssertEqual(observer.windowID, host.routeID)
        XCTAssertNotEqual(observer.windowID, window.windowID)

        agent.test_workspaceSwitchOversightBridge = bridge
        defer { agent.test_workspaceSwitchOversightBridge = nil }
        try await activateVisibleLifetimeWorkspace(otherWorkspace, in: window)
        addVisibleLifetimeHostCleanup(agent.runtimeHost)
        XCTAssertFalse(host.scope.presentation.hasPresenter(for: target))
        XCTAssertTrue(host.scope.sessions[target.tabID] === target)
        let parkedGrant = await bridge.authority.activeGrant(for: originalReference)
        let parkedToken = await store.token(for: pair)
        XCTAssertNil(parkedGrant)
        XCTAssertEqual(parkedToken, originalToken)

        try await activateVisibleLifetimeWorkspace(workspace, in: window)
        XCTAssertTrue(agent.runtimeHost === host)
        try await AsyncTestWait.waitUntil("present and publish discovery for the returned workspace") {
            let discovery = agent.agentSessionLinkDiscoveryState
            return discovery.isComplete && discovery.epoch.workspaceID == workspace.id && host.scope.presentation.hasPresenter(for: target)
        }
        // This isolated bridge has no app launch restore queue. Its discovery still comes from the real window.
        bridge.noteTopologyMayHaveChanged()
        bridge.launchCoordinatorIfNeeded().updateTopologyState(.completeAllEntriesConsumed)
        await bridge.test_settleLaunchReconciliation()
        let restored = await bridge.authority.links(forObserverEndpoint: observer)
        XCTAssertEqual(restored.items.map(\.targetSessionID), [targetID])
        let replacement = try XCTUnwrap(restored.items.first)
        XCTAssertNotEqual(DomainAgentSessionLinkReference(linkID: replacement.linkID, generation: replacement.generation), originalReference)
    }

    func assertExplicitDetachedShutdown(
        _ shutdown: DetachedShutdown, host: AgentSessionRuntimeHost, session: AgentTabSession,
        attemptID: UUID, workspaceID: UUID, releaseProvider: () -> Void
    ) async throws {
        let fence = AgentRunStartStopFence(session: session)
        switch shutdown {
        case .sessionDeletion:
            return XCTFail("Single-session deletion must use the session data service.")
        case .workspaceDeletion, .workspaceDeletionDuringSwitch:
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            let refused = await AgentSessionRuntimeHost.drainRetainedHostsForWorkspaceDeletion(workspaceID: workspaceID, until: deadline) { false }
            XCTAssertFalse(refused)
            XCTAssertTrue(fence.permitsStart(of: session), "A revoked deletion admission cannot cancel this attempt")
            let token = WorkspaceDeletionCancellationToken(workspaceID: workspaceID)
            let operation = Task {
                await AgentSessionRuntimeHost.drainRetainedHostsForWorkspaceDeletion(workspaceID: workspaceID, until: deadline) { token.isActive }
            }
            try await AsyncTestWait.waitUntil("confirmed deletion fences the detached attempt") { !fence.permitsStart(of: session) }
            releaseProvider()
            let deletedHostDrained = await operation.value
            XCTAssertTrue(deletedHostDrained)
        case .quit:
            let gate = AutoWakeCatalogAuthorityGate()
            let saver = host.scope.persistence.saver
            var saveEntered = false
            host.scope.persistence.saver = { payload, workspace, count in
                saveEntered = true
                _ = await gate.requirement()
                return try await saver(payload, workspace, count)
            }
            defer {
                Task { await gate.open() }
                host.scope.persistence.saver = saver
            }
            let drain = host.beginFinalShutdown()
            XCTAssertFalse(fence.permitsStart(of: session))
            let quit = Task { await AgentSessionHostDrainRuntime.shutdown([drain]) }
            releaseProvider()
            try await AsyncTestWait.waitUntil("Quit owes a suspended final save") { saveEntered }
            let bounded = await quit.value
            XCTAssertEqual(bounded, [.timedOut])
            XCTAssertFalse(host.scope.hasReleasedWriterClaims)
            XCTAssertFalse(host.route.isClosing)
            XCTAssertTrue(AppDelegate.hasUnsettledAgentExecution())
            await gate.open()
            let settled = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(settled, .released)
        }
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertTrue(host.route.isClosing)
    }

    func assertSwitchDuringFinalSave(
        host: AgentSessionRuntimeHost, session: AgentTabSession, in window: WindowState, to workspace: WorkspaceModel,
        releaseProvider: () -> Void
    ) async throws {
        let gate = AutoWakeCatalogAuthorityGate()
        let saver = host.scope.persistence.saver
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        var entered = false
        host.scope.persistence.saver = { payload, workspace, count in
            if !session.runState.isActive, session.lastTerminalCommitRevision != nil {
                entered = true
                _ = await gate.requirement()
            }
            return try await saver(payload, workspace, count)
        }
        defer {
            Task { await gate.open() }
            host.scope.persistence.saver = saver
        }
        releaseProvider()
        try await AsyncTestWait.waitUntil("hold A's final save before switching") { entered }
        try await activateVisibleLifetimeWorkspace(workspace, in: window)
        XCTAssertFalse(window.agentModeViewModel.runtimeHost === host)
        XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
        XCTAssertTrue(host.scope.saveQueue.inFlightSessionIDs.contains(sessionID))
        XCTAssertFalse(host.scope.isRetiring)
        XCTAssertFalse(host.route.isClosing)
        await gate.open()
        try await AsyncTestWait.waitUntil("settle A's exact final save while B is visible") {
            !session.isDirty && !host.scope.saveQueue.inFlightSessionIDs.contains(sessionID)
        }
        XCTAssertEqual(window.agentModeViewModel.runtimeHost.workspaceActivation?.key.owner.workspaceID, workspace.id)
    }

    func assertFirstMessageDelivery(
        window: WindowState, workspace: WorkspaceModel, sourceTabID: UUID, siblingTabID: UUID, host: AgentSessionRuntimeHost,
        provider: AgentSessionLinkCapturingACPProvider, responseGate: AgentSessionLinkACPResponseGate,
        action: FirstSaveAction
    ) async throws {
        let agent = window.agentModeViewModel
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let openedNewChat = action == .repromptRefresh || action == .inactiveDraft
        if openedNewChat { await agent.openNewAgentComposer() }
        let editorTabID = try XCTUnwrap(agent.currentTabID)
        if openedNewChat { XCTAssertNotEqual(editorTabID, sourceTabID) }
        let source = await agent.ensureSessionReady(tabID: editorTabID)
        source.selectedAgent = .openCode
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("present the unlinked composer") {
            guard agent.currentTabID == editorTabID else { return false }
            presentedTarget = AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        XCTAssertEqual(target.route, .createAgentSessionFromSourceTab)
        let prompt = "Run this first message once"
        if action == .repromptRefresh {
            try await prepareNewChatReprompt(agent: agent, workspace: workspace, target: target, approved: prompt)
        } else if action == .inactiveDraft {
            agent.storeDraftText(for: editorTabID, prompt)
            await window.promptManager.switchComposeTab(sourceTabID)
            XCTAssertEqual(agent.currentTabID, sourceTabID)
            XCTAssertTrue(source.isUnsentForegroundComposer)
        }
        var selectionHistory: [UUID?] = []
        let selections = window.promptManager.activeComposeTabIDChanges.sink { selectionHistory.append($0) }
        defer { selections.cancel() }
        let saveGate = AutoWakeCatalogAuthorityGate()
        let originalSaver = host.scope.persistence.saver
        var saving = false
        host.scope.persistence.saver = { payload, workspace, count in
            saving = true
            _ = await saveGate.requirement()
            return try await originalSaver(payload, workspace, count)
        }
        defer {
            Task { await saveGate.open() }
            host.scope.persistence.saver = originalSaver
        }
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: prompt)
        let send: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>
        if action == .inactiveDraft {
            guard case let .accepted(task) = agent.enqueuePresentedComposerInput(
                attempt, text: prompt, active: false, presentationStore: agent.ui.composer
            ) else { return XCTFail("The background editor lost its draft") }
            send = task
        } else {
            guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
                return XCTFail("The visible composer did not claim its input")
            }
            if openedNewChat {
                XCTAssertEqual(agent.repromptAudits[claim.attempt.id]?.outcome, .approved)
            }
            send = Task { await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim) }
        }
        let cancellation = try XCTUnwrap(source.composerStartCancellation)
        try await AsyncTestWait.waitUntil("hold the destination's first save") { saving }
        let destinationTabID = openedNewChat ? editorTabID : try XCTUnwrap(agent.currentTabID)
        XCTAssertNotEqual(destinationTabID, sourceTabID)
        let destination = try XCTUnwrap(host.scope.sessions[destinationTabID])
        let sessionID = try XCTUnwrap(destination.activeAgentSessionID)
        guard case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID) else {
            return XCTFail("The prepared session did not acquire a writer")
        }
        switch action {
        case .send:
            break
        case .inactiveDraft:
            XCTAssertTrue(destination === source)
            XCTAssertEqual(cancellation.sourceWriterIdentity, writer.identity)
            agent.withdrawUnpublishedComposerSubmissionsForPresentationLoss()
            XCTAssertFalse(cancellation.isWithdrawn)
            XCTAssertEqual(agent.currentTabID, sourceTabID)
        case .repromptRefresh:
            XCTAssertEqual(destinationTabID, editorTabID)
            let authority = try XCTUnwrap(host.workspaceActivation?.authority)
            let canonical = await authority.canonicalWorkspaceSnapshot(workspace.id)
            XCTAssertEqual(canonical?.document.metadata.activeContextID, sourceTabID)
            try await AsyncTestWait.waitUntil("the window accepts the new carrier from workspace authority") {
                window.workspaceManager.modelRoutingTab(workspaceID: workspace.id, tabID: destinationTabID)?.activeAgentSessionID == sessionID
            }
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, destinationTabID)
            XCTAssertEqual(agent.currentTabID, destinationTabID)
        case .pin:
            window.promptManager.setComposeTabPinned(true, for: destinationTabID)
            XCTAssertEqual(window.workspaceManager.composeTab(with: destinationTabID)?.isPinned, true)
        case .switchTabs:
            await window.promptManager.switchComposeTab(siblingTabID)
            let save = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync()
            XCTAssertTrue(save.acceptedForLifecycleAdmission)
            XCTAssertEqual(agent.currentTabID, siblingTabID)
        case .stop:
            let target = try XCTUnwrap(agent.makeRunCancelTarget(tabID: destinationTabID, session: destination))
            let stop = Task { await agent.cancelAgentRun(target: target) }
            try await AsyncTestWait.waitUntil("an explicit Stop withdraws the pending writer") { cancellation.isWithdrawn }
            await saveGate.open()
            let result = await send.value
            let didStop = await stop.value
            XCTAssertTrue(didStop)
            guard case .blocked = result else { return XCTFail("The withdrawn message was accepted") }
            XCTAssertEqual(host.scope.drafts.text(for: sourceTabID), prompt)
            XCTAssertTrue(provider.promptedMessages.isEmpty)
            XCTAssertNil(destination.activeRunAttemptID)
            return
        }
        XCTAssertTrue(writer.isCurrent)
        await saveGate.open()
        let submission = await send.value
        guard submission == .submitted else { return XCTFail("The new session did not accept the input: \(submission)") }
        try await AsyncTestWait.waitUntil("start the newly saved session") { destination.acpController != nil }
        _ = try await routeScriptedHostProvider(destination)
        try await responseGate.waitUntilEntered()
        XCTAssertEqual(provider.promptedMessages.count, 1)
        XCTAssertTrue(provider.promptedMessages[0].userMessage.contains(prompt))
        XCTAssertEqual(destination.items.count(where: { $0.kind == .user }), 1)
        responseGate.release()
        await destination.agentTask?.value
        try await host.scope.persistence.flushSaveRequired(writer: writer).get()
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
        XCTAssertEqual(saved?.transcript?.turns.compactMap { $0.request?.text }, [prompt])
        if action == .inactiveDraft {
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, sourceTabID)
            XCTAssertEqual(agent.currentTabID, sourceTabID)
            XCTAssertTrue(selectionHistory.allSatisfy { $0 == sourceTabID })
        } else if openedNewChat {
            XCTAssertTrue(saved?.toLiveItems().contains { $0.kind == .assistant && $0.text == Self.newChatReply } == true)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, destinationTabID)
            XCTAssertEqual(agent.currentTabID, destinationTabID)
            XCTAssertTrue(selectionHistory.allSatisfy { $0 == destinationTabID })
        }
    }

    func prepareNewChatReprompt(
        agent: AgentModeViewModel, workspace: WorkspaceModel, target: AgentComposerSubmitTarget, approved: String
    ) async throws {
        let suite = "FirstSendReprompt-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let url = try XCTUnwrap(workspace.customStoragePath).appendingPathComponent("reprompt-settings.json")
        let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: url))
        let previous = agent.modelRouterSettingsStore
        addTeardownBlock { @MainActor in
            agent.modelRouterSettingsStore = previous
            defaults.removePersistentDomain(forName: suite)
        }
        var profile = settings.globalAgentModelsProfile()
        profile.agentRepromptModelRaw = AIModel.gpt61SolLow.rawValue
        settings.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
        agent.modelRouterSettingsStore = settings
        agent.repromptEnabled = true
        agent.repromptAvailability = { $0 == .gpt61SolLow }
        agent.repromptService = .init(transport: { _, _, publish in try await publish(approved) })
        let draft = "Run my first message in this chat"
        agent.storeDraftText(for: target.tabID, draft)
        XCTAssertTrue(agent.prepareRepromptForComposerSend(target: target, text: draft))
        try await AsyncTestWait.waitUntil("the new chat has a prepared rewrite") {
            agent.repromptOperation?.phase == .completed
        }
        XCTAssertFalse(agent.prepareRepromptForComposerSend(target: target, text: approved))
    }

    func assertSupersededVisibleAdoption(
        _ workspace: WorkspaceModel, other: WorkspaceModel, in window: WindowState, retains host: AgentSessionRuntimeHost
    ) async throws {
        let agent = window.agentModeViewModel
        let prepare = try XCTUnwrap(agent.canonicalWorkspaceHostPreparation)
        let gate = AutoWakeCatalogAuthorityGate()
        var staleCandidate: AgentSessionRuntimeHost?
        agent.canonicalWorkspaceHostPreparation = { candidate, owner, activations in
            let prepared = try await prepare(candidate, owner, activations)
            if candidate.id == other.id {
                staleCandidate = prepared
                _ = await gate.requirement()
            }
            return prepared
        }
        defer {
            agent.canonicalWorkspaceHostPreparation = prepare
            Task { await gate.open() }
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(to: other, reason: "supersededAgentActivationWitness", silent: true)
        XCTAssertTrue(switched.didSwitch)
        try await AsyncTestWait.waitUntil("hold the obsolete composed host") { staleCandidate != nil }
        let otherTabID = try XCTUnwrap(other.activeComposeTabID)
        var readinessStarted = false
        var readinessFinished = false
        let readiness = Task { @MainActor in
            readinessStarted = true
            defer { readinessFinished = true }
            return await agent.ensureSessionReady(tabID: otherTabID, expectedWorkspaceID: other.id)
        }
        defer { readiness.cancel() }
        try await AsyncTestWait.waitUntil("start the exact B readiness request") { readinessStarted }
        XCTAssertFalse(readinessFinished, "An emitted workspace selection is not a ready host")
        XCTAssertNil(host.scope.sessions[otherTabID], "The unsettled B request must not create a writer in A")

        var cancelledJoinStarted = false
        let cancelledJoin = Task { @MainActor in
            cancelledJoinStarted = true
            return await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
        }
        try await AsyncTestWait.waitUntil("start the independently cancellable B join") { cancelledJoinStarted }
        cancelledJoin.cancel()
        let cancelledWasReady = await cancelledJoin.value
        XCTAssertFalse(cancelledWasReady)
        XCTAssertFalse(readinessFinished, "Cancelling one join must not cancel the producer or other joiners")

        try await activateVisibleLifetimeWorkspace(workspace, in: window)
        let staleReadiness = await readiness.value
        XCTAssertEqual(staleReadiness.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)
        XCTAssertNil(host.scope.sessions[otherTabID], "A superseded readiness request must not write into the reattached host")
        XCTAssertTrue(agent.runtimeHost === host)
        await gate.open()
        let stale = try XCTUnwrap(staleCandidate)
        try await AsyncTestWait.waitUntil("release the superseded candidate's exact lease") {
            stale.scope.hasReleasedWriterClaims && stale.route.isClosing
        }
        XCTAssertTrue(agent.runtimeHost === host)
        XCTAssertFalse(host.scope.isRetiring)
    }

    func assertVisibleSaveRecovery(
        destination: URL, host: AgentSessionRuntimeHost, session: AgentTabSession, workspace: WorkspaceModel,
        runtime: MCPDomainRuntime, providerResources: AgentRunProviderComposition, transport: MCPService, prompt: String,
        releaseProvider: () -> Void
    ) async throws {
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        let manager = WindowStatesManager.shared
        let originalWriter = try host.scope.admit(session: session).writer
        let originalRun = try XCTUnwrap(session.runID)
        let originalAttempt = try XCTUnwrap(session.activeRunAttemptID)
        let oldStop = AgentRunCancelTarget(
            tabID: session.tabID, expectedRunID: originalRun, expectedActiveAgentSessionID: sessionID,
            expectedRunAttemptID: originalAttempt, expectedPendingUserInputReceipt: nil
        )
        let saved = host.scope.persistence.saver
        let recoveryGate = AutoWakeCatalogAuthorityGate()
        var writes = 0
        host.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            if writes == 2 { _ = await recoveryGate.requirement() }
            return try await saved(payload, workspace, count)
        }
        defer {
            Task { await recoveryGate.open() }
            host.scope.persistence.saver = saved
            try? FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        releaseProvider()
        try await AsyncTestWait.waitUntil("retain the first failed final write") {
            if case .retained? = host.scope.retainedDrain?.outcome { return true }
            return false
        }
        let drain = try XCTUnwrap(host.scope.retainedDrain)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(drain.sessionOutcomes[session.tabID]?.sessionID, sessionID)
        XCTAssertTrue(host.scope.sessions[session.tabID] === session)
        XCTAssertFalse(host.route.isClosing)
        XCTAssertFalse(AppDelegate.shouldTerminateAfterLastWindowClosed(isBackgrounded: false))

        let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
        try await activateVisibleLifetimeWorkspace(workspace, in: window, expectsHost: false)
        var visited: [Int] = []
        var staleIntent: UUID?
        for index in [1, 2] {
            let intent = try XCTUnwrap(manager.sessionLinkHost.beginRuntimeVisitIntent(sessionID))
            if index == 1 { staleIntent = intent }
            let result = await window.navigateAgentDeepLinkTab(
                session.tabID, sessionID: sessionID, workspaceID: workspace.id, existingVisitIntent: intent
            ) { visited.append(index) }
            XCTAssertEqual(result, .blockedByActiveDifferentSession)
        }
        XCTAssertEqual(writes, 1, "Neither passive inventory nor a visit retries storage")
        XCTAssertTrue(visited.isEmpty)
        try FileManager.default.removeItem(at: destination)
        let warningID = AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString
        let recovery = Task { await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: warningID) }
        try await AsyncTestWait.waitUntil("explicit recovery enters the real writer") { writes == 2 }
        let cancelled = Task { await drain.wait(until: .now.advanced(by: .seconds(5))) }
        cancelled.cancel()
        let cancelledOutcome = await cancelled.value
        XCTAssertEqual(cancelledOutcome, .cancelled)
        XCTAssertFalse(host.scope.hasReleasedWriterClaims)
        await recoveryGate.open()
        await recovery.value
        let released = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(released, .released)
        try await AsyncTestWait.waitUntil("resume only the latest concrete visit") { !visited.isEmpty }
        XCTAssertEqual(visited, [2])
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertTrue(host.route.isClosing)
        let successor = try XCTUnwrap(window.agentModeViewModel.sessions[session.tabID])
        XCTAssertFalse(successor === session)
        XCTAssertEqual(successor.activeAgentSessionID, sessionID)
        let successorHost = window.agentModeViewModel.runtimeHost
        let successorWriter = try successorHost.scope.admit(session: successor).writer
        let successorRevision = successor.sourceItemsRevision
        XCTAssertNotEqual(successorWriter.identity, originalWriter.identity)
        XCTAssertFalse(originalWriter.ownsPersistentClaim)

        await host.scope.stream.handleStreamResult(
            AIStreamResult(type: "final_content", text: "late predecessor output"),
            session: session, runID: originalRun, runAttemptID: originalAttempt
        )
        let stopped = await window.agentModeViewModel.cancelAgentRun(target: oldStop)
        XCTAssertFalse(stopped)
        let staleVisit = try await window.navigateAgentDeepLinkTab(
            session.tabID, sessionID: sessionID, workspaceID: workspace.id, existingVisitIntent: XCTUnwrap(staleIntent)
        ) { XCTFail("A stale visit must not publish after a same-ID replacement") }
        XCTAssertEqual(staleVisit, .blockedByActiveDifferentSession)
        XCTAssertEqual(successor.sourceItemsRevision, successorRevision)
        XCTAssertTrue(successorWriter.isCurrent)
        XCTAssertTrue(window.agentModeViewModel.sessions[session.tabID] === successor)
        let stored = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
        XCTAssertEqual(try XCTUnwrap(stored?.transcript).turns.compactMap { $0.request?.text }, [prompt])
    }

    func activateVisibleLifetimeWorkspace(
        _ workspace: WorkspaceModel, in window: WindowState, expectsHost: Bool = true
    ) async throws {
        let manager = window.workspaceManager
        try await AsyncTestWait.waitUntil("project the canonical workspace") { manager.workspace(withID: workspace.id) != nil }
        let result = await manager.requestWorkspaceSwitch(to: workspace, reason: "visibleAgentLifetimeWitness", silent: true)
        guard result.didSwitch else {
            XCTFail("Production workspace switch did not complete: \(result)")
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let isReady = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertEqual(isReady, expectsHost, "Wait for the exact production adoption result")
        if expectsHost {
            XCTAssertEqual(window.agentModeViewModel.runtimeHost.workspaceActivation?.key.owner.workspaceID, workspace.id)
        } else {
            XCTAssertTrue(window.agentModeViewModel.isAwaitingWorkspaceAdoption)
        }
    }

    func makeVisibleLifetimeWindow(
        runtime: MCPDomainRuntime, providerResources: AgentRunProviderComposition, transport: MCPService, oracle: ControlledHostOracleTransport? = nil
    ) -> WindowState {
        let window = WindowState(
            domainRuntime: runtime,
            visibleAgentProviderResources: providerResources,
            mcpTransport: transport,
            aiQueriesServiceFactory: oracle.map { probe in { keys in AIQueriesService(keyManager: keys, sendPromptOverride: { await probe.send($0, model: $1) }) } }
        )
        window.apiSettingsViewModel.isOpenCodeConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let host = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if host.workspaceActivation != nil, !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        return window
    }

    func addVisibleLifetimeHostCleanup(_ host: AgentSessionRuntimeHost) {
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
    }

    /// The scripted ACP process does not connect an MCP client. Signal only the registration
    /// actually retained by its original controller; never notify an unqualified run ID or elect
    /// a replacement waiter. Startup, policy installation and provider dispatch remain real.
    @discardableResult
    func routeScriptedHostProvider(_ session: AgentTabSession) async throws -> MCPRunRoutingCleanupReceipt {
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)
        let controllerHost = await controller.hostForRoutingHandoff(expectedRunID: runID)
        let appHost = try XCTUnwrap(controllerHost as? ACPAgentSessionAppHost)
        var captured: MCPRunRoutingCleanupReceipt?
        try await AsyncTestWait.waitUntil("original ACP controller routing receipt") {
            captured = appHost.test_originatingRoutingCleanupReceipt()
            return captured != nil
        }
        let receipt = try XCTUnwrap(captured)
        XCTAssertEqual(receipt.runID, runID)
        XCTAssertFalse(receipt.isConsumed)
        let generation = try XCTUnwrap(receipt.routingWaitGeneration)
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
        return receipt
    }

    /// The existing value-only fixture, canonical leases and real ACP runner/controller. Only
    /// the external provider is scripted; startup is never intercepted or delegated to a VM.
    func hostStartupFixture(
        canonicalWorkspace: Bool = false, boundCanonicalCarrier: Bool = false, canonicalInput: Bool = false,
        selectedFile: URL? = nil, installsExecution: Bool = true, agent: AgentProviderKind = .openCode,
        registersProviderRoute: Bool = false, codexController: MonitorFakeCodexController? = nil,
        makeResponseGate: ((URL) throws -> AgentSessionLinkACPResponseGate)? = nil,
        commandWillExecute: (@Sendable (DomainWorkspaceCommandEnvelope) async -> Void)? = nil
    ) async throws -> (
        AgentSessionRuntimeHost, Fixture, AgentSessionHostStartupResources,
        AgentSessionLinkCapturingACPProvider, AgentWorkspaceSessionIndexStore, @MainActor () async throws -> Void,
        DomainWorkspaceAuthorityClient
    ) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HostStartup-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let domain = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "startup-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"), temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await domain.start()
        addTeardownBlock { _ = await domain.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let gate = try makeResponseGate?(directory)
        let provider = try AgentSessionLinkCapturingACPProvider(
            providerID: XCTUnwrap(agent.acpProviderID), commandPath: script.path,
            environment: gate.map { ["ACP_HOLD_METHOD": "session/prompt", "ACP_RESPONSE_GATE": $0.path] } ?? [:]
        )
        let routeIdentity = MCPRouteIdentityAllocator.allocateHost()
        let route = if registersProviderRoute {
            MCPHostRouteResources(identity: routeIdentity, coordinator: domain.routingCoordinator, runtime: domain)
        } else {
            MCPHostRouteResources(identity: routeIdentity, coordinator: nil)
        }
        let policy: AgentRunExecutionContracts.ConnectionPolicyInstaller = { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }
        let codex = CodexAgentModeCoordinator(
            windowID: route.identity.routeID, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { _, _, _, _, _, _, _, _, _ in
                guard let codexController else { preconditionFailure("ACP must not construct Codex") }
                return codexController
            },
            connectionPolicyInstaller: policy, shouldManageCodexTooling: false, codexHookApprovalSettings: GlobalSettingsStore.shared
        )
        let host = AgentSessionRuntimeHost(
            route: route, codexCoordinator: codex,
            claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in directory.path }),
            providerResources: .init(headless: { _, _ in preconditionFailure("ACP must not construct headless provider") }, acp: { _, _ in provider }, controller: {
                try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true)
            }), runRoutingCleaner: { _, _, _ in }, runToolCanceller: { _, _ in 0 }
        )
        var workspace = WorkspaceModel(name: "Host startup", repoPaths: [], customStoragePath: directory.appendingPathComponent("saved"))
        let sessionID = UUID()
        var tab = ComposeTabState()
        tab.activeAgentSessionID = boundCanonicalCarrier ? sessionID : nil
        tab.promptText = "Exact canonical prompt"
        if let selectedFile {
            workspace.repoPaths = [selectedFile.deletingLastPathComponent().path]
            tab.selection = .init(selectedPaths: [selectedFile.path])
        }
        var unrelated = ComposeTabState()
        unrelated.promptText = "Unrelated tab prompt"
        workspace.composeTabs = [unrelated, tab]
        let documentURL = try CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        var authority = DomainWorkspaceAuthorityClient(store: domain.workspaceStore, windowID: host.routeID)
        if canonicalWorkspace {
            let created = try await authority.create(workspace, fileURL: documentURL)
            XCTAssertTrue(created.disposition == .applied || created.disposition == .unchanged || created.disposition == .deduplicated)
        } else {
            // A read registration supplies routing only. Session saves also check the document owner on disk.
            let bytes = try JSONEncoder().encode(workspace)
            try FileManager.default.createDirectory(at: documentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: documentURL, options: .atomic)
            let document = try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: documentURL)
            _ = await domain.workspaceStore.registerReadDocument(document)
        }
        let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        var rootIDs: [UUID] = []
        if let rootPath = workspace.repoPaths.first {
            let root = try await files.loadRoot(path: rootPath)
            rootIDs.append(root.id)
            addTeardownBlock { await files.unloadRoot(id: root.id) }
        }
        let lease = try await AgentHostWorkspaceResources(files: files, contexts: domain.contextStore).acquire(
            context: .init(workspaceID: workspace.id, contextID: tab.id), rootIDs: rootIDs
        )
        let keys = KeyManager()
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { agent == .antigravity }
        )
        settings.isOpenCodeConnected = true
        if codexController != nil { settings.isCodexConnected = true }
        let settingsLease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: settings))
        addTeardownBlock { await lease.release()
            await MainActor.run { settingsLease.release() }
        }
        let activations = AgentWorkspaceSessionIndexStore()
        activations.receiveWorkspaceSwitchNotification(workspace)
        if canonicalWorkspace {
            authority.commandWillExecuteForTesting = commandWillExecute
            let activation = try AgentSessionHostWorkspaceActivation(
                windowID: host.routeID, authority: authority, activations: activations,
                resources: .init(files: files, contexts: domain.contextStore), settings: settingsLease
            )
            try await host.installWorkspaceActivation(
                activation, attachmentWorkspaceDirectory: directory, suppressesAttachmentPersistence: false
            )
            try await activation.retainHostFileResources(rootIDs: rootIDs)
        }
        if canonicalInput {
            XCTAssertTrue(host.scope.sessions.isEmpty)
            try host.installCanonicalLinkExecution(
                skillCatalog: AgentSkillCatalog(), perfRecorder: NoopAgentModePerfRecorder(),
                diagnostics: NoopAgentSessionLinkCatalogEventSink()
            )
        }
        let f = try fixture(workspace: workspace, suppliedScope: host.scope, tabID: tab.id, routeID: host.routeID, sessionID: sessionID)
        let resources = try AgentSessionHostStartupResources(scope: host.scope, session: f.session, lease: lease, settings: settingsLease, activations: activations)
        host.scope.persistence.composition = AgentSessionStorageInputs(
            workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in "Host startup" }, isSuppressed: { false }, attachmentWorkspaceDirectory: { directory }
        ).persistenceComposition(scope: host.scope, canonicalStorage: .init(workspaceID: workspace.id, contexts: domain.contextStore))
        let approvalStore = ApplyEditsApprovalStore()
        _ = host.scope.interactions(routeID: host.routeID, approvalStore: approvalStore)
        let execution = host.makeExecution(
            dependencies: .init(
                windowID: host.routeID, connectionPolicyInstaller: policy, expectedPIDPolicyArmer: { _ in true }, mcpServerEnabler: { true },
                codexCoordinator: codex, claudeCoordinator: host.claudeCoordinator, shouldManageCodexTooling: false,
                providerRuntimePermissionResolver: { [binding = host.providerBindingService] in binding.runtimePermission(for: $0, profile: $1) },
                bindPendingOracleReviewContext: { _, _ in }, cancelMCPToolsForRun: { _, _ in }, awaitNoActiveMCPTools: { _ in },
                activeAgentRunWaitQuery: { _ in false }, childAgentRunWaitDrainTimeoutSeconds: 0.01
            ),
            inputEnvironmentForSession: { _ in .init(
                workspaceID: workspace.id, resourcesAreCurrent: { resources.isCurrent }, settings: .shared, tools: route.toolExecutionRuntime,
                validateResources: { _ in await resources.validate() },
                captureProviderLaunchInput: { try await resources.captureProviderLaunchInput(for: $0) }
            ) }, sessionTitle: { _ in "Host startup" },
            prepareLaunch: { nil }, perfRecorder: NoopAgentModePerfRecorder()
        )
        if installsExecution { host.scope.installExecution(execution) }
        if codexController != nil {
            host.installCodexRuntime(
                codex, routeID: route.identity.routeID, approvalStore: approvalStore,
                links: f.runtime, mcpServerEnabler: { true }, modelRouterSettingsStore: .shared
            )
        }
        addTeardownBlock { @MainActor in
            await f.session.codexController?.shutdown()
            await f.session.agentTask?.value
            await f.session.acpController?.shutdown()
            await host.scope.persistence.flushSave(for: f.session.tabID)
            await route.close()
        }
        let canonicalAuthority = authority
        return (host, f, resources, provider, activations, {
            var replacement = workspace
            replacement.composeTabs[1].promptText = "Changed after resource capture"
            if canonicalWorkspace {
                let updated = try await canonicalAuthority.replaceWorking(
                    replacement, fileURL: documentURL, expectedWorkspaceRevision: nil
                )
                XCTAssertEqual(updated.disposition, .applied)
            } else {
                let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(replacement), fileURL: documentURL)
                _ = await domain.workspaceStore.registerReadDocument(document)
            }
        }, authority)
    }

    struct Fixture {
        let scope: AgentSessionRuntimeStore.Scope
        let session: AgentTabSession
        let runtime: AgentSessionLinkExecutionRuntime
        let endpoint: DomainAgentSessionLinkEndpointIdentity
    }

    /// Exact value-only placement for these runtime tests. A start witness is supplied only by
    /// tests exercising dispatch; none delegates through a window, workspace VM or agent VM.
    func fixture(
        isAvailable: @escaping @MainActor () -> Bool = { true },
        initialThreadInput: @escaping @MainActor (AgentTabSession) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput? = { _ in nil },
        onEndpointRead: @escaping @MainActor () -> Void = {},
        workspace: WorkspaceModel? = nil,
        suppliedScope: AgentSessionRuntimeStore.Scope? = nil, tabID: UUID = UUID(), routeID: Int = 401, sessionID: UUID = UUID(),
        start: (@MainActor (AgentTabSession, String, AgentRunStartOutcomeRecorder?) async -> Void)? = nil
    ) throws -> Fixture {
        let scope = suppliedScope ?? AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: tabID)
        let workspaceID = workspace?.id ?? UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.installRunID(UUID())
        session.selectedAgent = .openCode
        session.oversight.autoWakeOnUpdates = false
        session.oversight.routineWakeIntervalEnabled = false
        scope.replaceSessions([session.tabID: session])
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: routeID, workspaceID: workspaceID, tabID: session.tabID, sessionID: sessionID,
            persistentBindingGeneration: binding.generation, bindingTransitionGeneration: session.bindingTransitionGeneration
        )
        let runtime = scope.linkExecution ?? scope.makeLinkExecution(
            routeID: endpoint.windowID,
            commands: TestLinkExecutionCommands(
                scope: scope,
                workspaceID: workspaceID,
                isAvailable: isAvailable,
                initialThreadInput: { session, _ in try await initialThreadInput(session) },
                start: { command, text, _, _, outcome, _ in
                    XCTAssertTrue(command.isCurrent)
                    if let start { await start(command.writer.session, text, outcome) }
                    else { XCTFail("This fixture must never launch a provider") }
                    return nil
                }
            ),
            diagnostics: NoopAgentSessionLinkCatalogEventSink()
        )
        runtime.test_endpointRead = onEndpointRead
        if let workspace {
            scope.persistence.composition = TestPersistenceComposition(
                workspace: { workspace },
                workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: "Runtime send",
                creationIsCurrent: { $0.session.creationHandleIsCurrent($0) },
                admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
            )
        }
        return Fixture(scope: scope, session: session, runtime: runtime, endpoint: endpoint)
    }

    func candidate(_ f: Fixture) -> AgentSessionLinkEndpointCandidate {
        .init(
            windowID: f.endpoint.windowID,
            workspaceID: f.endpoint.workspaceID,
            tabID: f.endpoint.tabID,
            sessionID: f.endpoint.sessionID,
            persistentBindingGeneration: f.endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: f.endpoint.bindingTransitionGeneration,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Runtime send",
            providerDisplayName: nil,
            locationLabel: nil,
            restorationReadiness: f.session.qualifiedRestorationReadiness
        )
    }

    func request(_ f: Fixture) -> AgentSessionLinkSendRequest {
        .init(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: f.endpoint,
            observerDisplayName: "Sender",
            message: "An attributed durable instruction",
            workflow: nil
        )
    }

    func linkedWakeDraftFixture() throws -> Fixture {
        let f = try fixture()
        f.runtime.agentSessionLinkPublishPromptInventory(
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1, targetCount: 1), to: f.endpoint
        )
        f.session.oversight.autoWakeOnUpdates = true
        addTeardownBlock { @MainActor in
            let task = f.session.oversight.pendingAutoWake?.task
            task?.cancel()
            await task?.value
            f.runtime.test_beforeRoutineIdleFollowUpStart = nil
        }
        return f
    }

    func testProviderInputBuildsHistoryAndStagesOnlyCurrentHandoffWithoutPresentation() async throws {
        let f = try fixture()
        let input = AgentSessionProviderInputRuntime(skillCatalog: AgentSkillCatalog())
        f.session.setItemsSilently([
            AgentChatItem(kind: .user, text: "Original question", sequenceIndex: 0),
            AgentChatItem(kind: .assistant, text: "Original response", sequenceIndex: 1)
        ], reason: .persistedSessionHydration)
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: f.session)
        let history = input.buildHeadlessAgentMessage(
            session: f.session, initialMessageForRun: "Next turn", attachments: [], links: f.runtime
        )
        XCTAssertFalse(history.systemPrompt.isEmpty)
        XCTAssertTrue(history.userMessage.contains("<previous_conversation>"), history.userMessage)
        XCTAssertTrue(history.userMessage.contains("Original response"), history.userMessage)
        XCTAssertTrue(history.userMessage.contains("<current_instruction>\nNext turn"), history.userMessage)

        f.session.pendingHandoff = .init(payload: "<forked_session>Continuity</forked_session>", createdAt: Date())
        let refused = await input.finishUserMessage(
            "Next turn", attachments: [], taggedFileAttachments: [], agent: f.session.selectedAgent,
            context: nil, session: f.session, handoff: f.scope.handoff,
            ignoresPendingHandoff: false, isCurrent: { false }
        )
        XCTAssertEqual(refused, "Next turn")
        XCTAssertFalse(f.session.pendingHandoff.isStagedForSend)
        let staged = await input.finishUserMessage(
            "Next turn", attachments: [], taggedFileAttachments: [], agent: f.session.selectedAgent,
            context: nil, session: f.session, handoff: f.scope.handoff,
            ignoresPendingHandoff: false, isCurrent: { true }
        )
        XCTAssertTrue(staged.contains("<forked_session>Continuity</forked_session>"), staged)
        XCTAssertTrue(f.session.pendingHandoff.isStagedForSend)
        let replay = input.buildHeadlessAgentMessage(session: f.session, initialMessageForRun: staged, attachments: [], links: f.runtime)
        XCTAssertEqual(replay.userMessage, staged, "A staged handoff must not also replay the local history")
        XCTAssertFalse(replay.systemPrompt.isEmpty)

        f.session.pendingHandoff.isStagedForSend = false
        let successor = AgentTabSession(tabID: f.session.tabID)
        f.scope.replaceSessions([successor.tabID: successor])
        let stale = await input.finishUserMessage(
            "Next turn", attachments: [], taggedFileAttachments: [], agent: f.session.selectedAgent,
            context: nil, session: f.session, handoff: f.scope.handoff,
            ignoresPendingHandoff: false, isCurrent: { true }
        )
        XCTAssertEqual(stale, "Next turn")
        XCTAssertFalse(f.session.pendingHandoff.isStagedForSend)
        XCTAssertFalse(successor.pendingHandoff.hasPayload)
    }

    func testComposerStopDuringRuntimePreparationRestoresOnceAndPreventsPrologue() async throws {
        let f = try fixture()
        guard case let .unique(writer) = f.scope.resolveWriter(sessionID: f.endpoint.sessionID),
              case let .success(command) = writer.admitCommand(),
              let target = f.scope.submissions.programmaticTarget(command) else { return XCTFail("Expected exact writer") }
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "unsent")
        guard case let .claimed(claim) = f.scope.submissions.claim(attempt, command: command) else { return XCTFail("Expected claim") }
        claim.cancellation.oweDraftRestoration("unsent")
        f.session.draftText = "new typing"
        let item = AgentChatItem.user("unsent", sequenceIndex: f.session.nextSequenceIndex)
        f.session.appendItem(item)
        claim.cancellation.recordOptimisticInput(item.id, on: f.session)
        let gate = AutoWakeCatalogAuthorityGate()
        let environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { f.endpoint.workspaceID },
            prepareSession: { _ in _ = await gate.requirement() },
            availabilityFailure: { _ in XCTFail("Stop must refuse before availability")
                return "Refused"
            },
            bindSession: { _ in XCTFail("Stop must not bind")
                return nil
            },
            providerSwitchRefusal: { _ in XCTFail("Stop must not switch providers")
                return "Refused"
            },
            input: AgentSessionProviderInputRuntime(skillCatalog: AgentSkillCatalog()),
            workspacePaths: { XCTFail("Stop must not augment")
                return []
            },
            inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
            composition: { preconditionFailure("Stop must not construct a provider execution") }
        )
        let coordinator = ClaudeAgentModeCoordinator(windowID: 401, workspacePathProvider: { _ in nil })
        let stopFence = try XCTUnwrap(claim.cancellation.pendingStartFence(for: f.session))
        claim.cancellation.retainProducer()
        let starting = Task {
            defer { claim.cancellation.releaseProducer() }
            _ = await f.scope.startup.start(
                session: f.session, initialMessage: "unsent", directStartOptions: .init(stopFence: stopFence),
                claudeCoordinator: coordinator, links: f.runtime, environment: environment
            )
        }
        f.scope.submissions.release(claim)
        await gate.waitUntilEntered()
        XCTAssertTrue(claim.cancellation.withdraw(on: f.session))
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertEqual(f.session.draftText, "unsent\nnew typing")
        XCTAssertFalse(f.session.items.contains { $0.id == item.id })
        await gate.open()
        await starting.value
        XCTAssertTrue(claim.cancellation.isFinalized)
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertNil(f.session.activeRunAttemptID)
        XCTAssertNil(f.session.lastTerminalCommitRevision)
        XCTAssertEqual(f.session.draftText, "unsent\nnew typing")
    }

    func testStartupRetainsExactScopeAndRefusesChangesAcrossPreparationWithoutPresentation() async throws {
        for change in ["entryRefusal", "entryWorkspace", "stop", "replacement", "binding", "retirement", "reacquired", "workspace"] {
            var f: Fixture? = try fixture()
            let session = try XCTUnwrap(f).session
            let startup = try XCTUnwrap(f).scope.startup
            let links = try XCTUnwrap(f).runtime
            try XCTUnwrap(f).scope.mcp.test_afterEpochBegan = { XCTFail("Changed preparation must not publish a new epoch") }
            weak let owner = try XCTUnwrap(f).scope
            var workspaceID = try XCTUnwrap(f).endpoint.workspaceID
            if change == "entryWorkspace" { workspaceID = UUID() }
            let gate = AutoWakeCatalogAuthorityGate()
            let outcome = AgentRunStartOutcomeRecorder()
            let item = AgentChatItem.user("Retained original input", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(item)
            let candidateFence = AgentRunStartStopFence(session: session)
            let candidate = session.registerLocalComposerCandidate(itemID: item.id, at: session.items.count - 1)
            try XCTUnwrap(f).scope.persistence.test_afterConfiguredCreationAcknowledgement = { _ in
                XCTFail("Changed preparation must not acknowledge creation")
            }
            let environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { workspaceID },
                prepareSession: { _ in _ = await gate.requirement() },
                availabilityFailure: { _ in XCTFail("Changed preparation must not reach provider availability")
                    return "Refused"
                },
                bindSession: { _ in XCTFail("Changed preparation must not bind or allocate a session")
                    return nil
                },
                providerSwitchRefusal: { _ in "Provider switch pending" },
                input: AgentSessionProviderInputRuntime(skillCatalog: AgentSkillCatalog()),
                workspacePaths: { XCTFail("Changed preparation must not augment input")
                    return []
                },
                inputWorkspace: { _ in XCTFail("Changed preparation must not capture input resources")
                    return nil
                },
                initialThreadInput: { _ in XCTFail("Changed preparation must not build initial context")
                    return nil
                },
                composition: { preconditionFailure("Changed preparation must not construct execution") }
            )
            let coordinator = ClaudeAgentModeCoordinator(windowID: 401, workspacePathProvider: { _ in nil })
            let task = Task {
                await startup.start(
                    session: session, initialMessage: "Do not dispatch stale work",
                    directStartOptions: .init(localComposerCandidate: candidate), startOutcome: outcome,
                    claudeCoordinator: coordinator, links: links, environment: environment
                )
            }
            if change == "entryRefusal" || change == "entryWorkspace" {
                if change == "entryRefusal" { owner?.beginRetirement() }
                _ = await task.value
                f = nil
                XCTAssertFalse(session.hasLocalComposerCandidate(itemID: item.id, fence: candidateFence))
                XCTAssertEqual(session.items.last?.userInputOrigin, .localComposer)
                XCTAssertFalse(outcome.outcome.didStart)
                XCTAssertNil(owner)
                continue
            }
            await gate.waitUntilEntered()
            switch change {
            case "stop": session.stopState.invalidateScheduledStarts()
            case "replacement": owner?.replaceSessions([session.tabID: AgentTabSession(tabID: session.tabID)])
            case "binding":
                try session.installPersistentSessionBinding(.init(
                    tabID: session.tabID, sessionID: XCTUnwrap(session.activeAgentSessionID), workspaceID: workspaceID
                ))
            case "retirement": owner?.beginRetirement()
            case "workspace": workspaceID = UUID()
            default:
                let binding = session.currentRestorationBindingToken
                owner?.replaceSessions([:])
                owner?.replaceSessions([session.tabID: session])
                XCTAssertEqual(session.currentRestorationBindingToken, binding, "Claim reacquisition alone invalidates preparation")
            }
            f = nil
            XCTAssertNotNil(owner, "An in-flight preparation owns its scope, not a presentation")
            await gate.open()
            _ = await task.value
            XCTAssertFalse(outcome.outcome.didStart, change)
            XCTAssertFalse(session.hasLocalComposerCandidate(itemID: item.id, fence: candidateFence), change)
            XCTAssertNil(session.activeRunOwnership, change)
            XCTAssertNil(owner, "Refused preparation must release its scope: \(change)")
        }
    }

    func testBoundStartupKeepsWriterAcrossAuthoritativeRestoration() async throws {
        let f = try fixture()
        let session = f.session
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        XCTAssertFalse(session.permitsBoundOperationAndSave)
        guard case let .unique(writer) = f.scope.resolveWriter(sessionID: f.endpoint.sessionID) else {
            return XCTFail("A bound writer exists before hydration")
        }
        var preparations = 0
        var starts = 0
        f.scope.persistence.test_afterConfiguredCreationAcknowledgement = { _ in XCTFail("Existing writer is not a creation") }
        session.pendingHandoff = .init(payload: "<forked_session>Admitted continuity</forked_session>", createdAt: Date())
        let outcome = AgentRunStartOutcomeRecorder()
        var environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { f.endpoint.workspaceID },
            prepareSession: { exact in
                preparations += 1
                exact.recordRestorationAuthoritative(.persistedPayloadApplied)
                XCTAssertTrue(writer.isCurrent, "Hydration keeps the admitted incarnation")
            },
            availabilityFailure: { _ in nil },
            bindSession: { .init(sessionID: $0.activeAgentSessionID!, creation: nil) },
            providerSwitchRefusal: { _ in "Unexpected switch" },
            input: AgentSessionProviderInputRuntime(skillCatalog: AgentSkillCatalog()),
            workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
            composition: { preconditionFailure("The test intercepts provider dispatch") }
        )
        environment.test_startOverride = { _, user, initial in
            starts += 1
            XCTAssertTrue(user.contains("<forked_session>Admitted continuity</forked_session>"))
            XCTAssertEqual(initial, user)
            return true
        }
        _ = await f.scope.startup.start(
            session: session, initialMessage: "Hydrated input", startOutcome: outcome,
            claudeCoordinator: .init(windowID: 401, workspacePathProvider: { _ in nil }),
            links: f.runtime, environment: environment
        )
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(outcome.outcome.didStart)
        XCTAssertTrue(writer.isCurrent)
        XCTAssertTrue(session.pendingHandoff.isStagedForSend)
    }

    func testStartupDoesNotAcknowledgeAReboundAttemptAfterInputSuspension() async throws {
        for change in ["binding", "reacquired", "workspace", "retirement", "stop"] {
            let f = try fixture()
            let session = f.session
            let gate = AutoWakeCatalogAuthorityGate()
            let outcome = AgentRunStartOutcomeRecorder()
            var preparations = 0
            var workspaceCaptures = 0
            var workspaceID = f.endpoint.workspaceID
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("RuntimeStartInput-\(UUID().uuidString)")
            let skill = root.appendingPathComponent(".agents/skills/writer-proof")
            try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try "Use the admitted writer".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            let catalog = AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home"))
            catalog.test_beforePublish = { _ = await gate.requirement() }
            session.pendingHandoff = .init(payload: "<forked_session>Retained continuity</forked_session>", createdAt: Date())
            XCTAssertNil(session.mcpControlContext, "This ordinary start has no MCP epoch to prepare")
            f.scope.mcp.test_afterEpochBegan = { XCTFail("An ordinary start must not create an MCP epoch") }
            f.scope.persistence.test_afterConfiguredCreationAcknowledgement = { _ in
                XCTFail("Already persisted identity must not claim new creation")
            }
            let originalCommand = try f.scope.admit(session: session)
            let environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { workspaceID },
                prepareSession: { _ in preparations += 1 },
                availabilityFailure: { _ in nil },
                bindSession: { .init(sessionID: $0.activeAgentSessionID!, creation: nil) },
                providerSwitchRefusal: { _ in "Provider switch pending" },
                input: AgentSessionProviderInputRuntime(skillCatalog: catalog),
                workspacePaths: { [root.path] },
                inputWorkspace: { capturedSession in
                    workspaceCaptures += 1
                    XCTAssertTrue(capturedSession === originalCommand.writer.session)
                    XCTAssertTrue(originalCommand.isCurrent, "Capture requires the original admitted writer")
                    return nil
                },
                initialThreadInput: { _ in XCTFail("Stale augmentation cannot proceed to initial-message preparation")
                    return nil
                },
                composition: { preconditionFailure("A rebound attempt must not construct execution") }
            )
            let coordinator = ClaudeAgentModeCoordinator(windowID: 401, workspacePathProvider: { _ in nil })
            let task = Task {
                await f.scope.startup.start(
                    session: session, initialMessage: "/writer-proof Stale augmented input", startOutcome: outcome,
                    claudeCoordinator: coordinator, links: f.runtime, environment: environment
                )
            }
            await gate.waitUntilEntered()
            XCTAssertEqual(preparations, 2)
            XCTAssertEqual(workspaceCaptures, 1, "Canonical paths are captured before skill discovery")
            XCTAssertNil(session.mcpControlContext, "Passing epoch preparation must not create control for an ordinary start")
            switch change {
            case "reacquired":
                let binding = session.currentRestorationBindingToken
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([session.tabID: session])
                XCTAssertEqual(session.currentRestorationBindingToken, binding)
            case "workspace": workspaceID = UUID()
            case "retirement": f.scope.beginRetirement()
            case "stop": session.stopState.invalidateScheduledStarts()
            default:
                try session.installPersistentSessionBinding(.init(
                    tabID: session.tabID, sessionID: XCTUnwrap(session.activeAgentSessionID), workspaceID: f.endpoint.workspaceID
                ))
            }
            session.mcpFollowUpRunPending = true
            await gate.open()
            _ = await task.value
            XCTAssertEqual(workspaceCaptures, 1, "Stale discovery must not recapture successor resources")
            XCTAssertFalse(outcome.outcome.didStart)
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertTrue(session.items.isEmpty)
            XCTAssertEqual(session.mcpFollowUpRunPending, change == "binding" || change == "reacquired", "Only the originating writer may clear its pending marker")
            XCTAssertFalse(session.pendingHandoff.isStagedForSend, "Suspended input cannot mutate handoff after \(change)")
            XCTAssertTrue(session.pendingHandoff.hasPayload)
            XCTAssertNil(catalog.resolve(name: "writer-proof"), "Stale discovery must not publish the catalog")
            catalog.test_beforePublish = nil
            await catalog.refresh(workspacePaths: [root.path], agentKind: session.selectedAgent)
            XCTAssertNotNil(catalog.resolve(name: "writer-proof"), "The refused scan had a real discoverable skill")
        }
    }

    func testFollowUpProducerRetainsScopeAndJoinsBeforeWriterReleaseWithoutPresentation() async throws {
        var f: Fixture? = try fixture()
        let session = try XCTUnwrap(f).session
        let continuation = try XCTUnwrap(f).scope.continuation
        weak let owner = try XCTUnwrap(f).scope
        let gate = AutoWakeCatalogAuthorityGate()
        continuation.test_beforeScheduledACPFollowUpStart = { _ = await gate.requirement() }
        var launches = 0
        let launch = AgentSessionRunContinuationRuntime.Launch { _, _, _ in launches += 1 }
        continuation.scheduleTypedACPFollowUp(
            session: session, instruction: .init(providerText: "provider text", localDraftText: "first local draft"), launch: launch
        )
        await gate.waitUntilEntered()
        continuation.scheduleTypedACPFollowUp(session: session, instruction: .providerOnly("managed text"), launch: launch)
        continuation.scheduleTypedACPFollowUp(
            session: session, instruction: .init(providerText: "more provider text", localDraftText: "second local draft"), launch: launch
        )
        XCTAssertEqual(session.scheduledACPFollowUp?.queuedInstructions.count, 2)
        owner?.beginRetirement()
        session.isDirty = false
        XCTAssertEqual(owner?.releaseWriterClaimsAfterDrain(), false, "Pending producers are not a released writer")
        let entered = expectation(description: "drain entered")
        var drained = false
        let drain = Task {
            entered.fulfill()
            await continuation.drainPendingStarts()
            drained = true
        }
        await fulfillment(of: [entered], timeout: 2)
        drain.cancel()
        f = nil
        XCTAssertNotNil(owner)
        XCTAssertFalse(drained, "Cancelling the waiter cannot acknowledge an unjoined producer")
        await gate.open()
        await drain.value
        XCTAssertEqual(launches, 0)
        XCTAssertFalse(continuation.hasPendingStarts)
        XCTAssertNil(session.scheduledACPFollowUp)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertEqual(session.draftText, "first local draft\nsecond local draft")
        XCTAssertFalse(session.draftText.contains("managed"))
        XCTAssertNil(owner)
    }

    func testFollowUpRefusesRecycledOrReboundOwnerBeforeLaunch() async throws {
        for change in ["replacement", "binding", "stop"] {
            let f = try fixture()
            let session = f.session
            let runtime = f.scope.continuation
            let gate = AutoWakeCatalogAuthorityGate()
            runtime.test_beforeScheduledACPFollowUpStart = { _ = await gate.requirement() }
            var launches = 0
            runtime.scheduleTypedACPFollowUp(
                session: session, instruction: .init(providerText: "provider-only rendering", localDraftText: "original draft"),
                launch: .init { _, _, _ in launches += 1 }
            )
            await gate.waitUntilEntered()
            let replacement = AgentTabSession(tabID: session.tabID)
            replacement.draftText = "successor draft"
            switch change {
            case "replacement": f.scope.replaceSessions([session.tabID: replacement])
            case "binding": session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
            default: session.stopState.invalidateScheduledStarts()
            }
            await gate.open()
            await runtime.drainPendingStarts()
            XCTAssertEqual(launches, 0, change)
            XCTAssertEqual(replacement.draftText, "successor draft")
            XCTAssertNil(session.scheduledACPFollowUp)
            XCTAssertEqual(session.draftText, change == "stop" ? "original draft" : "", change)
        }
    }

    func testAcceptedFollowUpTransfersOriginalTypedStopFencesWithoutPresentation() async throws {
        for firstRemainsActive in [true, false] {
            let f = try fixture()
            let runtime = f.scope.continuation
            let gate = AutoWakeCatalogAuthorityGate()
            runtime.test_beforeScheduledACPFollowUpStart = { _ = await gate.requirement() }
            var launched: [AgentRunPendingInstruction] = []
            runtime.scheduleTypedACPFollowUp(session: f.session, instruction: .providerOnly("first"), launch: .init { session, instruction, recorder in
                launched.append(instruction)
                session.runState = firstRemainsActive || launched.count > 1 ? .running : .completed
                recorder.recordAccepted()
            })
            await gate.waitUntilEntered()
            let fence = AgentRunStartStopFence(session: f.session)
            runtime.scheduleTypedACPFollowUp(
                session: f.session,
                instruction: .init(providerText: "next provider text", localDraftText: "next draft", stopFence: fence, skipsSlashExpansion: true),
                launch: nil
            )
            await gate.open()
            await runtime.drainPendingStarts()
            XCTAssertEqual(launched.count, firstRemainsActive ? 1 : 2)
            let queued = try XCTUnwrap(firstRemainsActive ? f.session.pendingInstructions.first : launched.last)
            XCTAssertEqual(queued.providerText, "next provider text")
            XCTAssertEqual(queued.localDraftText, "next draft")
            XCTAssertTrue(queued.skipsSlashExpansion)
            XCTAssertTrue(try XCTUnwrap(queued.stopFence).permitsStart(of: f.session))
            f.session.stopState.invalidateScheduledStarts()
            XCTAssertFalse(try XCTUnwrap(queued.stopFence).permitsStart(of: f.session))
            XCTAssertEqual(f.session.draftText, "")
        }
    }

    func testFollowUpHooksRecoverAbsentCompositionAndRetainClaudeAdoptionWork() async throws {
        let f = try fixture()
        let runtime = f.scope.continuation
        let unavailable = runtime.makeRunHooks(prepareLaunch: { nil })
        unavailable.startTypedACPFollowUpRun(f.session, .init(providerText: "private rendering", localDraftText: "local recovery"))
        await runtime.drainPendingStarts()
        XCTAssertEqual(f.session.draftText, "local recovery")
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertNil(f.session.scheduledACPFollowUp)

        f.session.selectedAgent = .claudeCode
        let ownership = f.session.beginRunAttempt(source: "test.followup.adoption")
        f.session.claudeTerminalAnchor = (ownership, .exact(UUID()))
        f.session.pendingInstructions = [.providerOnly("later")]
        var launches = 0
        let hooks = runtime.makeRunHooks(prepareLaunch: {
            .init { _, _, recorder in
                launches += 1
                recorder.recordStartFailure(message: nil)
            }
        })
        hooks.startFollowUpRun(f.session, .providerOnly("still owed"))
        await runtime.drainPendingStarts()
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(f.session.pendingInstructions.map(\.providerText), ["still owed", "later"])
        XCTAssertNotNil(f.session.pendingInstructions.first?.stopFence)

        f.session.mcpFollowUpRunPending = true
        hooks.startFollowUpRun(f.session, .providerOnly("cancelled before task admission"))
        f.session.stopState.invalidateScheduledStarts()
        await runtime.drainPendingStarts()
        XCTAssertEqual(launches, 1, "The fence must be captured before enqueueing the Task")
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertEqual(f.session.pendingInstructions.map(\.providerText), ["still owed", "later"])
    }

    func testInstructionWaitReplacementRejectsOldReceiptAndStaleInstallation() async throws {
        let f = try fixture()
        let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
        let firstID = UUID(), secondID = UUID()
        let first = Task { try await f.runtime.waitForInstruction(command: command, waitID: firstID, prompt: "First", timeoutSeconds: nil) }
        try await AsyncTestWait.waitUntil("first runtime instruction wait") { f.session.instructionWaitID == firstID }
        try f.runtime.replacePriorInstructionWait(command: command)
        do { _ = try await first.value
            XCTFail("Replacement must settle the original waiter")
        } catch { XCTAssertTrue(error is CancellationError) }
        let second = Task { try await f.runtime.waitForInstruction(command: command, waitID: secondID, prompt: "Second", timeoutSeconds: nil) }
        try await AsyncTestWait.waitUntil("second runtime instruction wait") { f.session.instructionWaitID == secondID }
        await f.runtime.expireInstructionWait(session: f.session, waitID: firstID, timeout: 1)
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: firstID, providerText: "Old", claim: nil, origin: .user))
        XCTAssertEqual(f.session.instructionWaitID, secondID)
        XCTAssertTrue(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: secondID, providerText: "Current", claim: nil, origin: .user))
        let delivered = try await second.value
        XCTAssertEqual(delivered.text, "Current")
        XCTAssertFalse(delivered.timedOut)
        f.scope.replaceSessions([:])
        f.scope.replaceSessions([f.session.tabID: f.session])
        let rows = f.session.items.count
        do {
            _ = try await f.runtime.waitForInstruction(command: command, waitID: UUID(), prompt: "Stale", timeoutSeconds: nil)
            XCTFail("Stale command cannot install a wait")
        } catch { XCTAssertTrue(error is MCPError) }
        XCTAssertNil(f.session.instructionWait)
        XCTAssertEqual(f.session.items.count, rows)
    }

    func testInstructionWaitOriginSurvivesLossWithoutConsumingOrMutatingSuccessors() async throws {
        for drift in ["detached", "reacquired", "rebound", "newRun", "conflict"] {
            let f = try fixture()
            let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
            let waitID = UUID()
            let installed = expectation(description: "instruction installed \(drift)")
            var bindings = 0
            var interactions = 0
            let attachment = f.scope.presentation.attach(f.session, presenter: TestAgentSessionPresenter(
                binding: { _ in
                    bindings += 1
                    XCTAssertNotNil(f.session.instructionWait, "Publish the receipt before waiting state")
                    if bindings == 1 { installed.fulfill() }
                },
                interaction: { _ in interactions += 1 }
            ))
            defer { f.scope.presentation.detach(attachment) }
            let waiting = Task { try await f.runtime.waitForInstruction(command: command, waitID: waitID, prompt: "Original", timeoutSeconds: nil) }
            await fulfillment(of: [installed], timeout: 3)
            switch drift {
            case "detached": f.scope.replaceSessions([:])
            case "reacquired":
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([f.session.tabID: f.session])
                let fresh = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
                XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: fresh, waitID: waitID, providerText: "Wrong claim", claim: nil, origin: .user))
            case "rebound":
                f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: UUID(), workspaceID: f.endpoint.workspaceID))
                f.session.waitingPrompt = "Successor prompt"
                f.session.runState = .waitingForApproval
            case "newRun":
                f.session.installRunID(UUID())
                _ = f.session.beginRunAttempt(source: "instruction successor")
                f.session.waitingPrompt = "Successor prompt"
                f.session.runState = .waitingForApproval
            default:
                let duplicate = AgentTabSession(tabID: UUID())
                duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
                f.scope.replaceSessions([f.session.tabID: f.session, duplicate.tabID: duplicate])
            }
            let state = f.session.runState
            let owner = f.session.activeRunOwnership
            XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Stale", claim: nil, origin: .user))
            let saveGeneration = f.session.saveRequestGeneration
            let baselineInteractions = interactions
            await f.runtime.expireInstructionWait(session: f.session, waitID: waitID, timeout: 3)
            let response = try await waiting.value
            XCTAssertTrue(response.timedOut)
            XCTAssertEqual(response.elapsedSeconds, 3)
            XCTAssertNil(f.session.instructionWait)
            XCTAssertEqual(f.session.activeRunOwnership, owner)
            XCTAssertEqual(f.session.saveRequestGeneration, saveGeneration)
            XCTAssertEqual(bindings, 1)
            XCTAssertEqual(interactions - baselineInteractions, drift == "detached" ? 0 : 1, "Only an exact-object repaint is allowed after claim or run loss")
            if drift == "rebound" || drift == "newRun" {
                XCTAssertEqual(f.session.runState, state)
                XCTAssertEqual(f.session.waitingPrompt, "Successor prompt")
            }
        }
    }

    func testHostStartupAndContinuationUseCanonicalInputsWithoutPresenter() async throws {
        let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
        let windows = WindowState.windowCounter
        let outcome = AgentRunStartOutcomeRecorder()
        let environment = try host.makeStartupEnvironment(resources: resources)
        _ = await host.scope.startup.start(
            session: f.session, initialMessage: "First host input", startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: environment
        )
        XCTAssertTrue(outcome.outcome.didStart)
        try await routeScriptedHostProvider(f.session)
        await f.session.agentTask?.value
        XCTAssertEqual(provider.promptedMessages.count, 1)
        XCTAssertTrue(provider.promptedMessages.first?.userMessage.contains("Exact canonical prompt") == true)
        XCTAssertFalse(provider.promptedMessages.first?.userMessage.contains("Unrelated tab prompt") == true)
        let launch = try host.makeStartupLaunch(resources: resources)
        let gate = AutoWakeCatalogAuthorityGate()
        resources.test_beforeValidation = { _ = await gate.requirement() }
        let followUp = Task {
            await host.scope.continuation.startFollowUp(session: f.session, instruction: .providerOnly("Next host input"), launch: launch)
        }
        await gate.waitUntilEntered()
        followUp.cancel() // Cancelling a waiter must not cancel the accepted continuation producer.
        await gate.open()
        await followUp.value
        try await routeScriptedHostProvider(f.session)
        await f.session.agentTask?.value
        XCTAssertEqual(provider.promptedMessages.count, 2)
        XCTAssertTrue(provider.promptedMessages.last?.userMessage.contains("Next host input") == true)
        XCTAssertEqual(WindowState.windowCounter, windows)

        let tools = host.route.toolExecutionRuntime
        let runID = UUID()
        let unrelatedRunID = UUID()
        let metadata = MCPServerViewModel.RequestMetadata(connectionID: nil, clientName: nil, windowID: host.routeID)
        let wait = tools.beginAgentRunWaitScope(parentRunID: runID, metadata: metadata, sessionIDs: [UUID()], timeoutSeconds: 600)
        let unrelatedWait = tools.beginAgentRunWaitScope(parentRunID: unrelatedRunID, metadata: metadata, sessionIDs: [UUID()], timeoutSeconds: 600)
        let drain = host.makeChildAgentRunWaitDrain(timeoutSeconds: 0)
        let held = await drain(runID, UUID(), "host-startup-test", nil)
        XCTAssertFalse(held, "No presenter does not prove that the retained runtime's child wait has drained")
        let completion = AgentRunWaitScopeCompletion(reason: .cancelled, result: nil, winnerSessionID: nil, pendingSessionIDs: [], errorDescription: nil)
        tools.endAgentRunWaitScope(wait.token, completion: completion)
        let drained = await drain(runID, UUID(), "host-startup-test", nil)
        XCTAssertTrue(drained)
        XCTAssertTrue(tools.hasActiveChildAgentRunWaits(runID: unrelatedRunID))
        tools.endAgentRunWaitScope(unrelatedWait.token, completion: completion)
    }

    func testCompletedTurnUnblocksProviderSwitchAfterFailedSelfCompaction() async throws {
        let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
        let session = f.session
        provider.environment["ACP_ASSISTANT_TEXT_ON_PROMPT"] = "Carrying on."
        provider.usesDefaultNormalizer = true
        session.selfCompactState = .init(latest: .malformedRecovery())
        let settled = session.selfCompactState
        XCTAssertEqual(host.scope.handoff.providerSwitchTransitionAdmission(session), .hard("pending_self_compact"))

        let prompt = "Carry on"
        let row = AgentChatItem.user(prompt, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let outcome = AgentRunStartOutcomeRecorder()
        _ = try await host.scope.startup.start(
            session: session, initialMessage: prompt, directStartOptions: .init(initialUserItemID: row.id), startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: host.makeStartupEnvironment(resources: resources)
        )
        XCTAssertTrue(outcome.outcome.didStart)
        XCTAssertEqual(host.scope.handoff.providerSwitchTransitionAdmission(session), .hard("pending_self_compact"))
        let producer = try XCTUnwrap(session.agentTask)
        try await routeScriptedHostProvider(session)
        await producer.value

        XCTAssertEqual(session.runState, .completed)
        try await AsyncTestWait.waitUntil("provider switch clears once the turn settles") {
            host.scope.handoff.providerSwitchTransitionAdmission(session) == .clear
        }
        XCTAssertEqual(session.selfCompactState, settled)
    }

    func testFailedSendKeepsWhatTheEarlierTurnProvedAboutSelfCompaction() async throws {
        let reply = "Carrying on."
        for stopsMidReply in [true, false] {
            let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
            let session = f.session
            provider.usesDefaultNormalizer = true
            // The scheduler holds the first turn open so it can be stopped after a partial reply.
            let scheduler = try AgentSessionLinkACPPromptScheduler(
                directory: URL(fileURLWithPath: provider.commandPath).deletingLastPathComponent()
            )
            defer {
                if stopsMidReply { scheduler.exitNow() }
            }
            provider.environment = stopsMidReply
                ? ["ACP_DEFER_PROMPTS": "1", "ACP_CONTROL_FIFO": scheduler.fifoPath]
                : ["ACP_ASSISTANT_TEXT_ON_PROMPT": reply]
            session.selfCompactState = .init(latest: .malformedRecovery())

            func send(_ prompt: String) async throws -> Task<Void, Never> {
                let row = AgentChatItem.user(prompt, sequenceIndex: session.nextSequenceIndex)
                session.appendItem(row)
                let outcome = AgentRunStartOutcomeRecorder()
                _ = try await host.scope.startup.start(
                    session: session, initialMessage: prompt, directStartOptions: .init(initialUserItemID: row.id), startOutcome: outcome,
                    claudeCoordinator: host.claudeCoordinator, links: f.runtime,
                    environment: host.makeStartupEnvironment(resources: resources)
                )
                XCTAssertTrue(outcome.outcome.didStart)
                let producer = try XCTUnwrap(session.agentTask)
                _ = try await routeScriptedHostProvider(session)
                return producer
            }

            let first = try await send("Carry on")
            if stopsMidReply {
                _ = try await scheduler.waitForPrompt(1)
                scheduler.emitChunk(1, text: reply)
                try await AsyncTestWait.waitUntil("partial reply arrives") {
                    session.items.contains { $0.kind == .assistant && $0.text.contains(reply) }
                }
                await host.scope.execution?.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            }
            await first.value
            XCTAssertEqual(session.runState, stopsMidReply ? .cancelled : .completed)
            XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text.contains(reply) })
            if !stopsMidReply {
                session.appendItem(.system("A host notice after the reply", sequenceIndex: session.nextSequenceIndex))
            }

            provider.environment = ["ACP_FAIL_METHOD": "session/prompt"]
            // Force the second send through a fresh process so it sees the failing environment.
            await session.acpController?.shutdown()
            session.acpController = nil
            let second = try await send("Try again")
            await second.value
            try await AsyncTestWait.waitUntil("failed send settles") {
                session.agentTask == nil && !session.terminalCommitInProgress
            }

            XCTAssertEqual(session.runState, .failed)
            XCTAssertEqual(session.transcript.turns.count, 2)
            XCTAssertEqual(session.transcript.turns.first?.terminalState, stopsMidReply ? .cancelled : .completed)
            if stopsMidReply {
                XCTAssertEqual(host.scope.handoff.providerSwitchTransitionAdmission(session), .hard("pending_self_compact"))
            } else {
                try await AsyncTestWait.waitUntil("provider switch clears once the failed send settles") {
                    host.scope.handoff.providerSwitchTransitionAdmission(session) == .clear
                }
            }
        }
    }

    func testCanonicalProviderSwitchSummarySettlesWithoutPresenter() async throws {
        let (host, fixture, _, provider, _, _, _) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
        )
        let session = fixture.session
        let reply = "Summary of the originating session."
        provider.environment["ACP_ASSISTANT_TEXT_ON_PROMPT"] = reply
        provider.usesDefaultNormalizer = true
        let command = try host.scope.admit(session: session)
        XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
        let rowID = UUID()
        let sourceModel = session.selectedModelRaw
        let handoffRevision = session.pendingHandoffRevision
        let context = AgentSessionHandoffRuntime.ProviderSwitchSummaryContext(
            interviewPreference: false, includeCleanupGuidance: false,
            computerUseArmed: false, images: [], taggedFiles: []
        )
        let result = await host.scope.handoff.generateProviderSwitchSummary(
            .init(
                rowID: rowID, destination: .codexExec, model: "destination-model",
                wordLimit: 100, stopFence: AgentRunStartStopFence(session: session), context: context
            ), command: command
        )
        guard case .started = result else { return XCTFail("The original host must start the summary") }
        let producer = try XCTUnwrap(session.agentTask)
        try await routeScriptedHostProvider(session)
        await producer.value
        guard case let .generated(text, revision)? = host.scope.handoff.providerSwitchSummary(for: session)?.outcome else {
            let receipt = host.scope.handoff.providerSwitchSummary(for: session)
            let turn = session.transcript.turns.first { $0.request?.id == rowID }
            let terminal = session.lastTerminalCommitRevision?.terminalState.rawValue ?? "missing"
            XCTFail("Expected terminal Summary. Receipt: \(receipt != nil). Provider model current: \(session.selectedModelRaw == sourceModel). Handover revision current: \(session.pendingHandoffRevision == handoffRevision). Terminal: \(terminal). Row found: \(turn != nil). Row completed: \(turn?.completedAt != nil).")
            return
        }
        XCTAssertEqual(text, reply)
        let reusable = host.scope.handoff.reusableProviderSwitchSummary(for: session, context: context)
        guard case let .generated(reusableText, _)? = reusable?.outcome else {
            return XCTFail("A later presenter must be able to read the completed Summary")
        }
        XCTAssertEqual(reusableText, reply)
        XCTAssertEqual(revision, session.sourceItemsRevision)
        XCTAssertNotEqual(session.selectedModelRaw, sourceModel, "The scripted ACP handshake must resolve the selected default model")
        XCTAssertEqual(provider.promptedMessages.count, 1)
        XCTAssertNil(session.pendingHandoff.payload)
    }

    func testDetachedSubscriptionRefusesProviderSwitchBeforePublishingSummary() async throws {
        let (host, fixture, _, provider, _, _, _) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
        )
        let session = fixture.session
        let command = try host.scope.admit(session: session)
        session.subscriptionAccountBinding = .detached
        let handoff = host.scope.handoff
        let originalItems = session.items
        let originalHandoff = session.pendingHandoff

        XCTAssertEqual(
            handoff.providerSwitchTransitionAdmission(session),
            .hard(AgentSessionSubscriptionBinding.notRunnableMessage)
        )
        XCTAssertNil(handoff.beginProviderSwitchMutation(command: command, previewID: UUID()))
        let summary = await handoff.generateProviderSwitchSummary(
            .init(
                rowID: UUID(), destination: .codexExec, model: "destination-model", wordLimit: 100,
                stopFence: AgentRunStartStopFence(session: session), context: nil
            ), command: command
        )
        guard case .refused = summary else { return XCTFail("A detached subscription must refuse Summary") }
        XCTAssertEqual(session.items, originalItems)
        XCTAssertEqual(session.pendingHandoff, originalHandoff)
        XCTAssertNil(handoff.providerSwitchSummary(for: session))
        XCTAssertTrue(provider.promptedMessages.isEmpty)
    }

    func testCanonicalAntigravityHandoverBudgetRefusalRestoresDraftAndKeepsWrittenReadyState() async throws {
        let (host, fixture, _, provider, _, _, _) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true, agent: .antigravity
        )
        let session = fixture.session
        session.selectedAgent = .antigravity
        session.selectedModelRaw = "model-a"
        let directory = URL(fileURLWithPath: provider.commandPath).deletingLastPathComponent()
        let promptLog = directory.appendingPathComponent("prompts.jsonl")
        provider.environment = [
            "ACP_PROMPT_LOG": promptLog.path, "ACP_TEST_IMAGE_INPUT": "1",
            "ACP_TEST_ANTIGRAVITY_PROMPT": "1", "ACP_TEST_PROMPT_PADDING": "192000"
        ]

        let imageURL = directory.appendingPathComponent("attachment.png")
        let image = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jOuoAAAAASUVORK5CYII="))
        try image.write(to: imageURL)
        let attachment = AgentFileAttachment(source: .localFile(path: imageURL.path))
        session.pendingFileAttachments = [attachment]

        let sourceRow = AgentChatItem.user("Source history")
        let turn = AgentTranscriptTurn(
            request: .init(from: sourceRow), responseSpans: [], conclusionActivityID: nil,
            terminalState: .completed, startedAt: sourceRow.timestamp, completedAt: sourceRow.timestamp
        )
        let projection = try AgentProviderHandover.project(AgentTranscript(turns: [turn]))
        let source = try AgentProviderHandover.Source(provider: "Source", model: "Source model")
        let carrier = AgentProviderHandover.render(AgentProviderHandover.history(projection, source: source, historyReference: nil))
        session.pendingHandoff = .init(payload: carrier, createdAt: Date(), providerSwitchDelivery: .ready)

        let persistence = host.scope.persistence
        let save = persistence.saver
        var supersededReadySave = false
        persistence.saver = { payload, workspace, count in
            let url = try await save(payload, workspace, count)
            if payload.pendingHandoffProviderSwitchDelivery == .ready, session.activeRunOwnership != nil, !supersededReadySave {
                supersededReadySave = true
                persistence.scheduleSave(for: session)
            }
            return url
        }
        defer { persistence.saver = save }

        let submissions = host.scope.submissions
        let command = try host.scope.admit(session: session)
        let target = try XCTUnwrap(submissions.programmaticTarget(command))
        let draft = "Continue with this image"
        session.draftText = draft
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: draft)
        guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
            return XCTFail("Expected the original composer claim")
        }
        defer { submissions.release(claim) }
        guard case let .success(.some(preparation)) = await fixture.runtime.providerSwitchSendAdmission(
            session: session, input: draft, attachments: [attachment]
        ) else { return XCTFail("The preview must fit before the scripted provider adds text") }
        let row = AgentChatItem.user(draft, attachments: [attachment])
        let admission = submissions.acceptCanonicalInput(.init(
            row: row, message: draft, providerTaggedFiles: [],
            restorationDraftText: draft, followUpDraftText: draft, steeringDraftText: draft,
            workflow: nil, workflowMutationGeneration: nil, autoEffortSelection: nil,
            routerAudit: nil, autoEffortAudit: nil, repromptAudit: nil, steeringMessage: nil,
            skipsSlashExpansion: true, registersLocalComposerOrigin: true, consumesPreparedAttachments: true,
            stopFence: nil, providerSwitchPreparation: preparation
        ), claim: claim, host: host)
        guard case .queued = admission else { return XCTFail("Expected the original composer input to queue") }
        XCTAssertTrue(submissions.clearSubmittedDraft(claim))
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        submissions.release(claim)
        await host.scope.messageDelivery.drain(for: ObjectIdentifier(session))
        await session.agentTask?.value

        XCTAssertEqual(provider.promptedMessages.count, 1, "The final byte check must see the constructed prompt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: promptLog.path), "An oversized prompt must never reach ACP transport")
        XCTAssertEqual(session.runState, .failed)
        XCTAssertTrue(supersededReadySave, "The completed ready write must outlive its superseded save request")
        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
        XCTAssertEqual(session.pendingHandoff.payload, carrier)
        XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
        XCTAssertEqual(session.draftText, draft)
        XCTAssertEqual(session.pendingFileAttachments.map(\.id), [attachment.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
        XCTAssertFalse(session.items.contains(where: { $0.id == row.id }))
        XCTAssertFalse(AgentSessionLinkDeliveryReadiness.providerSwitchNeedsReview(session))
    }

    func testCanonicalComposerPublicationRefusalUsesPrepublicationCleanupOnly() async throws {
        for change in ["claim", "claim-existing-draft", "membership", "draft", "workflow", "reused-row"] {
            let (host, f, _, provider, _, _, _) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
            )
            let submissions = host.scope.submissions
            let command = try host.scope.admit(session: f.session)
            let target = try XCTUnwrap(submissions.programmaticTarget(command))
            if change == "claim-existing-draft" { f.session.draftText = "Owed draft" }
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Owed draft"
            )
            guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
                return XCTFail("Expected original claim")
            }
            let stop = try XCTUnwrap(claim.cancellation.pendingStartFence(for: f.session))
            let item = AgentChatItem.user("Original row", sequenceIndex: f.session.nextSequenceIndex)
            let receipt = try XCTUnwrap(submissions.test_captureCanonicalPublication(claim: claim, host: host, session: f.session, item: item))
            let rollback = host.scope.turnTiming.recordAgentTurnUserAnchor(for: f.session, userItem: item)
            let previousObserver = f.session.onSourceItemsChanged
            f.session.onSourceItemsChanged = { session, mutation in
                session.onSourceItemsChanged = previousObserver
                previousObserver?(session, mutation)
                session.activeComposerSubmitAttempt = nil
                switch change {
                case "membership":
                    host.scope.replaceSessions([:])
                    host.scope.replaceSessions([session.tabID: session])
                case "draft": session.draftText = "Newer draft"
                case "workflow":
                    session.selectedWorkflow = .init(builtIn: .review)
                    session.userWorkflowSelectionMutationGeneration &+= 1
                case "reused-row":
                    if let index = session.items.firstIndex(where: { $0.id == item.id }) {
                        _ = session.removeItem(at: index)
                        session.appendItem(item)
                    }
                default: break
                }
            }
            f.session.appendItem(item)
            let turn = AgentSessionComposerSubmitRuntime.PreparedTurn(
                publication: receipt, message: "Original row", attachments: [], taggedFiles: [], providerTaggedFiles: [],
                userItemID: item.id, draftText: "Owed draft", workflow: nil, workflowMutationGeneration: nil,
                anchorRollback: rollback, autoEffortSelection: nil, options: .init(stopFence: stop),
                providerSwitchPreparation: nil
            )
            let submission = submissions.test_submitCanonicalTurn(turn, claim: claim, host: host)
            guard case let .refused(recovered) = submission else {
                if case let .queued(task) = submission { task.cancel()
                    _ = await task.value
                }
                submissions.release(claim)
                return XCTFail("A publication observer revoked admission: \(change)")
            }
            let originalClaimOnly = change == "claim" || change == "claim-existing-draft"
            XCTAssertEqual(recovered, originalClaimOnly, change)
            XCTAssertEqual(f.session.items.contains { $0.id == item.id }, !originalClaimOnly, change)
            XCTAssertTrue(provider.promptedMessages.isEmpty, change)
            XCTAssertFalse(f.session.runState.isActive, change)
            if originalClaimOnly { XCTAssertEqual(f.session.draftText, "Owed draft") }
            if change == "draft" { XCTAssertEqual(f.session.draftText, "Newer draft") }
            if change == "workflow" { XCTAssertEqual(f.session.selectedWorkflow, .init(builtIn: .review)) }
            let retainedDraft = f.session.draftText
            XCTAssertFalse(submissions.test_rollbackCanonicalPublication(turn, claim: claim, message: "Repeated cleanup"), change)
            XCTAssertEqual(f.session.draftText, retainedDraft, change)
            submissions.release(claim)
            XCTAssertTrue(claim.cancellation.isFinalized, change)
        }
    }

    func testCanonicalRepromptReachesCodexDuringTranscriptRefresh() async throws {
        try await exerciseRepromptThroughTranscriptRefresh(stopBeforeDispatch: false)
    }

    func testCanonicalRepromptRestoresTheDraftWhenStopFencesQueuedInput() async throws {
        try await exerciseRepromptThroughTranscriptRefresh(stopBeforeDispatch: true)
    }

    func testRefusedClaudeInputsPreserveAcceptedTurnEstimates() async throws {
        let (host, fixture, _, _, _, _, _) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true, installsExecution: false
        )
        let session = fixture.session
        session.selectedAgent = .claudeCode
        let submissions = host.scope.submissions
        @MainActor func submit(_ message: String) throws -> AgentSessionComposerSubmitRuntime.CanonicalInputAdmission {
            session.draftText = message
            let command = try host.scope.admit(session: session)
            let target = try XCTUnwrap(submissions.programmaticTarget(command))
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: message
            )
            guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
                XCTFail("Expected a composer claim")
                return .refused("No claim")
            }
            defer { submissions.release(claim) }
            XCTAssertTrue(submissions.clearSubmittedDraft(claim))
            return submissions.acceptCanonicalInput(.init(
                row: .user(message), message: message, providerTaggedFiles: [],
                restorationDraftText: message, followUpDraftText: message, steeringDraftText: message,
                workflow: nil, workflowMutationGeneration: nil, autoEffortSelection: nil,
                routerAudit: nil, autoEffortAudit: nil, repromptAudit: nil, steeringMessage: nil,
                skipsSlashExpansion: true, registersLocalComposerOrigin: true, consumesPreparedAttachments: false,
                stopFence: nil, providerSwitchPreparation: nil
            ), claim: claim, host: host)
        }

        let first = "First"
        let refused = String(repeating: "Refused steer ", count: 12)
        let stopped = String(repeating: "Stopped start ", count: 24)
        let last = String(repeating: "Accepted follow-up ", count: 36)
        session.runState = .waitingForApproval
        XCTAssertEqual(try submit(first), .queued)

        let command = try host.scope.admit(session: session)
        let links = try XCTUnwrap(host.scope.linkExecution)
        let waiting = Task {
            try await links.waitForInstruction(command: command, waitID: UUID(), prompt: nil, timeoutSeconds: nil)
        }
        defer { AgentSessionInteractionRuntime.cancelPendingInstruction(for: session) }
        try await AsyncTestWait.waitUntil("instruction wait installed") {
            await MainActor.run { session.instructionContinuation != nil }
        }
        let reply = "Continue with the current task"
        XCTAssertEqual(try submit(reply), .queued)
        await host.scope.messageDelivery.drain(for: ObjectIdentifier(session))
        XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [AgentSessionUsageRuntime.estimateRuntimeTokens(for: first)])
        guard session.instructionWait == nil else { return XCTFail("Waiting input was not delivered") }
        let response = try await waiting.value
        XCTAssertTrue(response.text?.contains(reply) == true)

        // The host accepts queued follow-ups but has no execution service for active steering.
        session.runState = .running
        XCTAssertEqual(try submit(refused), .refused(AgentSessionComposerSubmitRuntime.staleTargetMessage))
        XCTAssertEqual(session.draftText, refused)
        session.runState = .idle
        XCTAssertEqual(try submit(stopped), .queued)
        session.stopState.invalidateScheduledStarts()
        await host.scope.messageDelivery.drain(for: ObjectIdentifier(session))
        XCTAssertEqual(session.draftText, stopped)

        session.runState = .waitingForApproval
        XCTAssertEqual(try submit(last), .queued)
        XCTAssertEqual(session.pendingInstructions.map(\.providerText), [first, last])
        for message in [first, last] {
            _ = host.scope.usage.startNonCodexTurnAccountingIfNeeded(for: session, initialMessage: "")
            XCTAssertEqual(
                session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens,
                AgentSessionUsageRuntime.estimateRuntimeTokens(for: message)
            )
        }
        XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
    }

    func testCanonicalActiveCodexInputOutlivesItsComposerClaim() async throws {
        try await assertCanonicalActiveCodexInput(stopDuringMismatch: false)
    }

    func testCanonicalActiveCodexMismatchAfterStopReportsNotDispatchedAndPreservesNewDraft() async throws {
        try await assertCanonicalActiveCodexInput(stopDuringMismatch: true)
    }

    func testCanonicalComposerProducerRetainsOriginalHostAndWriterAcrossScheduling() async throws {
        for change in ["current", "presenter", "writer", "stop", "cancelled", "codex-writer", "codex-stop", "codex-owned-clear", "codex-new-draft"] {
            let (host, f, _, provider, activations, _, _) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
            )
            let codex = change.hasPrefix("codex-")
            if codex { f.session.selectedAgent = .codexExec }
            if change == "codex-owned-clear" || change == "codex-new-draft" { f.session.draftText = "Original local draft" }
            let submissions = host.scope.submissions
            let command = try host.scope.admit(session: f.session)
            let target = try XCTUnwrap(submissions.programmaticTarget(command))
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Original local draft"
            )
            guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
                return XCTFail("Expected the original composer claim: \(change)")
            }
            let item = AgentChatItem.user("Canonical local input", sequenceIndex: f.session.nextSequenceIndex)
            let publication = try XCTUnwrap(submissions.test_captureCanonicalPublication(claim: claim, host: host, session: f.session, item: item))
            let rollback = host.scope.turnTiming.recordAgentTurnUserAnchor(for: f.session, userItem: item)
            f.session.appendItem(item)
            claim.cancellation.recordOptimisticInput(item.id, on: f.session)
            let stop = try XCTUnwrap(claim.cancellation.pendingStartFence(for: f.session))
            let predecessor = codex ? f.session.codexDispatchSerialGate.issueTicket() : nil
            if let predecessor {
                let admitted = await f.session.codexDispatchSerialGate.awaitTurn(predecessor)
                XCTAssertTrue(admitted)
            }
            let submission = submissions.test_submitCanonicalTurn(
                .init(
                    publication: publication, message: "Canonical local input",
                    attachments: [],
                    taggedFiles: [],
                    providerTaggedFiles: [],
                    userItemID: item.id,
                    draftText: "Original local draft",
                    workflow: nil,
                    workflowMutationGeneration: nil,
                    anchorRollback: rollback,
                    autoEffortSelection: nil,
                    options: .init(stopFence: stop),
                    providerSwitchPreparation: nil
                ), claim: claim, host: host
            )
            guard case let .queued(producer) = submission else {
                if let predecessor { f.session.codexDispatchSerialGate.finish(predecessor) }
                submissions.release(claim)
                return XCTFail("Expected the canonical producer: \(change)")
            }
            if change == "codex-owned-clear" || change == "codex-new-draft" {
                XCTAssertTrue(submissions.clearSubmittedDraft(claim))
                XCTAssertTrue(f.session.draftText.isEmpty)
            }
            submissions.release(claim)
            // The producer is registered synchronously. These mutations happen before its first
            // actor turn; the Codex variants additionally hold the real serial dispatch gate.
            switch change {
            case "presenter": activations.receiveWorkspaceSwitchNotification(WorkspaceModel(name: "Other presenter", repoPaths: []))
            case "writer", "codex-writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
                f.session.draftText = "Successor draft"
            case "stop", "codex-stop", "codex-owned-clear": f.session.stopState.invalidateScheduledStarts()
            case "codex-new-draft":
                f.session.stopState.invalidateScheduledStarts()
                f.session.draftText = "Newer draft after owned clear"
            case "cancelled": producer.cancel()
            default: break
            }
            if let predecessor { f.session.codexDispatchSerialGate.finish(predecessor) }
            _ = await producer.value
            if change == "current" || change == "presenter" {
                try await routeScriptedHostProvider(f.session)
                await f.session.agentTask?.value
                XCTAssertEqual(provider.promptedMessages.count, 1, change)
                XCTAssertTrue(provider.promptedMessages[0].userMessage.contains("Canonical local input"), change)
            } else {
                XCTAssertTrue(provider.promptedMessages.isEmpty, change)
                XCTAssertFalse(f.session.runState.isActive, change)
                if change.contains("writer") {
                    XCTAssertEqual(f.session.draftText, "Successor draft", change)
                    XCTAssertTrue(f.session.items.contains { $0.id == item.id }, "Old cleanup must not mutate a reacquired membership")
                } else if change == "codex-new-draft" {
                    XCTAssertEqual(f.session.draftText, "Newer draft after owned clear")
                    XCTAssertTrue(f.session.items.contains { $0.id == item.id })
                    XCTAssertTrue(f.session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" })
                } else if codex {
                    XCTAssertEqual(f.session.draftText, "Original local draft")
                    XCTAssertFalse(f.session.items.contains { $0.id == item.id })
                }
            }
            XCTAssertTrue(claim.cancellation.isFinalized, change)
        }
    }

    func testCanonicalTerminalContinuationCapturesWriterBeforeQueueAndSurvivesPresenterAdvance() async throws {
        for change in ["current", "presenter", "writer", "stop"] {
            let (host, f, _, provider, activations, _, _) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
            )
            let command = try host.scope.admit(session: f.session)
            let outcome = AgentRunStartOutcomeRecorder()
            _ = await host.startCanonicalRequest(command: command, message: "First canonical input", options: .default, outcome: outcome)
            XCTAssertTrue(outcome.outcome.didStart, change)
            try await routeScriptedHostProvider(f.session)
            await f.session.agentTask?.value
            XCTAssertEqual(f.session.runState, .completed, change)
            XCTAssertEqual(provider.promptedMessages.count, 1, change)
            let gate = AutoWakeCatalogAuthorityGate()
            host.scope.continuation.test_beforeScheduledACPFollowUpStart = { _ = await gate.requirement() }
            addTeardownBlock { @MainActor in
                await gate.open()
                await host.scope.continuation.drainPendingStarts()
                host.scope.continuation.test_beforeScheduledACPFollowUpStart = nil
            }
            let instruction = AgentTabSession.ACPSteeringInstruction(
                id: UUID(), targetRunID: f.session.runID, targetRunAttemptID: f.session.activeRunAttemptID,
                providerText: "Canonical terminal follow-up",
                attachments: [], taggedFileAttachments: [], draftText: "Original follow-up draft",
                optimisticUserItemID: nil, createdAt: Date()
            )
            f.session.pendingACPSteeringInstructions.append(instruction)
            // Exercise the actually installed execution hook, not a separately supplied launcher.
            let execution = try XCTUnwrap(host.scope.execution)
            execution.settleRejectedACPSteeringSubmission(
                id: instruction.id, session: f.session, stopFence: AgentRunStartStopFence(session: f.session)
            )
            await gate.waitUntilEntered()
            switch change {
            case "presenter": activations.receiveWorkspaceSwitchNotification(WorkspaceModel(name: "Other presenter", repoPaths: []))
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
                XCTAssertFalse(command.isCurrent)
                XCTAssertTrue(try host.scope.admit(session: f.session).isCurrent)
            case "stop": f.session.stopState.invalidateScheduledStarts()
            default: break
            }
            await gate.open()
            await host.scope.continuation.drainPendingStarts()
            if change == "current" || change == "presenter" {
                try await routeScriptedHostProvider(f.session)
                await f.session.agentTask?.value
                XCTAssertEqual(provider.promptedMessages.count, 2, change)
                XCTAssertTrue(provider.promptedMessages.last?.userMessage.contains("Canonical terminal follow-up") == true, change)
            } else {
                XCTAssertEqual(provider.promptedMessages.count, 1, change)
                XCTAssertFalse(f.session.runState.isActive, change)
            }
            XCTAssertNil(f.session.scheduledACPFollowUp, change)
            XCTAssertFalse(f.session.mcpFollowUpRunPending, change)
        }
    }

    func testBoundHostKeepsAdmittedRunInputAndSaveAfterPresenterEpochAdvances() async throws {
        for sameWorkspace in [false, true] {
            let (host, f, legacyResources, provider, activations, _, authority) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
            )
            let command = try host.scope.admit(session: f.session)
            let resources = try await host.captureStartupResources(for: command)
            let activation = try XCTUnwrap(host.workspaceActivation)
            let originalKey = activation.key
            host.scope.retainExecutableHost()
            addTeardownBlock { @MainActor in
                guard !host.scope.hasReleasedWriterClaims else { return }
                if f.session.runState.isActive {
                    await host.scope.execution?.cancelRun(tabID: f.session.tabID, session: f.session, completion: .terminalTeardownCompleted)
                }
                let cleanup = host.beginRetirement()
                cleanup.attemptRecovery()
                _ = await cleanup.wait(until: .now.advanced(by: .seconds(5)))
            }
            let outcome = AgentRunStartOutcomeRecorder()
            _ = try await host.scope.startup.start(
                session: f.session, initialMessage: "Admitted before presenter switch", startOutcome: outcome,
                claudeCoordinator: host.claudeCoordinator, links: f.runtime,
                environment: host.makeStartupEnvironment(resources: resources)
            )
            XCTAssertTrue(outcome.outcome.didStart)
            let originalRunID = try XCTUnwrap(f.session.runID)
            XCTAssertNotNil(f.session.agentTask)
            let snapshotValue = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
            let snapshot = try XCTUnwrap(snapshotValue)
            let originalWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            activations.receiveWorkspaceSwitchNotification(sameWorkspace ? originalWorkspace : WorkspaceModel(name: "Other presenter", repoPaths: []))
            XCTAssertFalse(activation.isPresenterCurrent)
            XCTAssertTrue(activation.isCurrent)
            XCTAssertEqual(activation.key, originalKey)
            XCTAssertFalse(legacyResources.isCurrent, "Unbound presentation resources must retain their latest-epoch fence")
            XCTAssertTrue(command.isCurrent)
            XCTAssertTrue(host.scope.sessions[f.session.tabID] === f.session)
            XCTAssertFalse(host.scope.isRetiring)
            XCTAssertTrue(resources.isCurrent)
            let resourceValid = await resources.validate()
            XCTAssertTrue(resourceValid)
            let input = try await host.captureCanonicalInput(session: f.session, command: command)
            XCTAssertEqual(input.promptText, "Exact canonical prompt")
            try await routeScriptedHostProvider(f.session)
            await f.session.agentTask?.value
            XCTAssertEqual(provider.promptedMessages.count, 1)
            XCTAssertEqual(f.session.runID, originalRunID)
            XCTAssertTrue(provider.promptedMessages.first?.userMessage.contains("Admitted before presenter switch") == true)
            let saved = await host.scope.persistence.flushSaveRequired(writer: command.writer)
            try saved.get()
            XCTAssertFalse(f.session.isDirty, "The original host must acknowledge its real save after presentation changes")
            XCTAssertThrowsError(try activation.bind(to: host), "A retained activation cannot be rebound even to the same host")
            let drain = host.beginRetirement()
            drain.attemptRecovery()
            let settled = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(settled, .released)
            XCTAssertFalse(activation.isCurrent)
        }
    }

    func testBoundHostResourceAdmissionStillRejectsOriginalAuthorityRevocation() async throws {
        for change in ["writer", "route", "resources", "context", "deletion", "retirement"] {
            let (host, f, _, _, _, changeContext, _) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
            )
            let command = try host.scope.admit(session: f.session)
            let resources = try await host.captureStartupResources(for: command)
            let gate = AutoWakeCatalogAuthorityGate()
            resources.test_beforeValidation = { _ = await gate.requirement() }
            let validation = Task { await resources.validate() }
            addTeardownBlock { await gate.open()
                _ = await validation.value
            }
            await gate.waitUntilEntered()
            switch change {
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
            case "route": await host.route.close()
            case "resources": await host.workspaceActivation?.release()
            case "context": try await changeContext()
            case "deletion":
                let deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: command.identity.sessionID)
                addTeardownBlock { @MainActor in AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion) }
            case "retirement": host.scope.beginRetirement()
            default: XCTFail("Unrecognized revocation")
            }
            await gate.open()
            let valid = await validation.value
            XCTAssertFalse(valid, change)
        }
    }

    func testFinalHostShutdownWithdrawsOriginalStartupBeforeDrainAndReleasesAfterRequiredSave() async throws {
        let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in
            guard !host.scope.hasReleasedWriterClaims else { return }
            let drain = host.beginFinalShutdown()
            drain.attemptRecovery()
            _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
        }
        let outcome = AgentRunStartOutcomeRecorder()
        _ = try await host.scope.startup.start(
            session: f.session, initialMessage: "Withdraw before routing", startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: host.makeStartupEnvironment(resources: resources)
        )
        XCTAssertTrue(outcome.outcome.didStart)
        let originalTask = try XCTUnwrap(f.session.agentTask)
        let fence = AgentRunStartStopFence(session: f.session)
        let drain = host.beginFinalShutdown()
        XCTAssertFalse(fence.permitsStart(of: f.session), "Original startup withdrawal precedes any queued teardown")
        let withdrawnFence = AgentRunStartStopFence(session: f.session)
        XCTAssertTrue(host.beginFinalShutdown() === drain, "Repeated shutdown must join the original preparation and drain")
        XCTAssertTrue(withdrawnFence.permitsStart(of: f.session), "Repeated shutdown must not install another Stop epoch")
        XCTAssertTrue(host.scope.sessions[f.session.tabID] === f.session)
        XCTAssertFalse(host.route.isClosing)
        let results = await AgentSessionHostDrainRuntime.shutdown([drain])
        await originalTask.value
        XCTAssertEqual(results, [.released])
        XCTAssertFalse(fence.permitsStart(of: f.session))
        XCTAssertEqual(provider.promptedMessages.count, 0, "Shutdown may not release a delayed original physical prompt")
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertTrue(host.route.isClosing)
        XCTAssertFalse(f.session.isDirty)
        XCTAssertFalse(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host })
    }

    func testDuplicateTerminalCommitCannotTakeATransferredComposerTurn() async throws {
        let (host, f, _, provider, _, _, _) = try await hostStartupFixture()
        host.scope.retainExecutableHost()
        let execution = try XCTUnwrap(host.scope.execution)
        let session = f.session
        let owner = session.beginRunAttempt(source: "transferred-composer-turn")
        session.runState = .running
        let turn = AgentQueuedComposerTurn(displayText: "later", tags: [], workflow: nil, workflowGeneration: 0)
        session.pendingInstructions = [
            .init(providerText: "expanded", localDraftText: "later", stopFence: .init(session: session), queuedTurn: turn)
        ]
        var publications = 0
        host.scope.mcp.test_terminalPublicationOverride = { _, _, _ in
            publications += 1
            XCTAssertTrue(session.mcpFollowUpRunPending)
            session.mcpFollowUpRunPending = true
            return .accepted(successorEpoch: nil)
        }
        let barrier = AgentRunTerminalCommitBarrier()
        for _ in 0 ..< 2 {
            let result = await barrier.commit(.init(
                binding: execution.hooks.bindTerminalSession(session),
                ownership: owner, expectedRunID: session.runID, terminalState: .completed,
                source: "test.transferred", attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false, supportsFollowUp: true, notifyTurnComplete: false,
                providerDrainGeneration: session.providerTerminalDrainGeneration
            ))
            XCTAssertEqual(result?.successorKind, .relatedFollowUp)
            XCTAssertTrue(session.mcpFollowUpRunPending)
            XCTAssertEqual(session.pendingInstructions.first?.queuedTurn?.id, turn.id)
        }
        host.scope.mcp.test_terminalPublicationOverride = nil
        XCTAssertEqual(publications, 1)
        session.mcpFollowUpRunPending = false
        let result = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
        XCTAssertEqual(result, [.released])
        XCTAssertTrue(provider.promptedMessages.isEmpty)
    }

    func testRetirementDuringTerminalPublicationReleasesOnlyItsComposerReservation() async throws {
        for transferred in [false, true] {
            let (host, f, _, provider, _, _, _) = try await hostStartupFixture()
            host.scope.retainExecutableHost()
            let execution = try XCTUnwrap(host.scope.execution)
            let session = f.session
            _ = session.beginRunAttempt(source: "retiring-composer-turn")
            session.runState = .running
            let turn = AgentQueuedComposerTurn(displayText: "later", tags: [], workflow: nil, workflowGeneration: 0)
            session.pendingInstructions = [
                .init(providerText: "expanded", localDraftText: "later", stopFence: .init(session: session), queuedTurn: turn)
            ]
            var retiring: AgentSessionHostDrainRuntime?
            host.scope.mcp.test_terminalPublicationOverride = { _, successor, publishing in
                XCTAssertTrue(publishing === session)
                XCTAssertEqual(successor, .relatedFollowUp)
                XCTAssertTrue(session.terminalCommitInProgress)
                XCTAssertTrue(session.mcpFollowUpRunPending)
                if transferred { session.mcpFollowUpRunPending = true }
                retiring = host.beginFinalShutdown()
                XCTAssertEqual(session.mcpFollowUpRunPending, transferred)
                XCTAssertTrue(session.pendingInstructions.isEmpty)
                return .accepted(successorEpoch: nil)
            }
            await execution.test_publishNaturalCompletion(session, supportsFollowUp: true)
            host.scope.mcp.test_terminalPublicationOverride = nil
            let drain = try XCTUnwrap(retiring)
            XCTAssertEqual(session.mcpFollowUpRunPending, transferred)
            if transferred { session.mcpFollowUpRunPending = false }
            XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["later"])
            let result = await AgentSessionHostDrainRuntime.shutdown([drain])
            XCTAssertEqual(result, [.released])
            XCTAssertTrue(provider.promptedMessages.isEmpty)
        }
    }

    func testFailedRunRetiresQueuedComposerTurnsBeforeFinalSave() async throws {
        let (host, f, _, provider, _, _, _) = try await hostStartupFixture()
        host.scope.retainExecutableHost()
        let session = f.session
        session.runState = .failed
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let expected = ["first", "second"].map { AgentQueuedDraft(text: $0, tags: [tag], workflow: nil) }
        session.pendingInstructions = expected.map { draft in
            .init(
                providerText: "expanded", localDraftText: draft.text, stopFence: .init(session: session),
                queuedTurn: .init(displayText: draft.text, tags: draft.tags, workflow: nil, workflowGeneration: 0)
            )
        }
        session.isDirty = false
        let target = await host.scope.persistence.composition?.readWorkspace(withID: f.endpoint.workspaceID)
        let storage = try XCTUnwrap(target)
        let workspace = AgentSessionWorkspaceDescriptor(storage)
        let drain = host.beginFinalShutdown()
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertTrue(host.beginFinalShutdown() === drain)
        session.draftText = "unrelated editor update"
        let result = await AgentSessionHostDrainRuntime.shutdown([drain])
        XCTAssertEqual(result, [.released])
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: f.endpoint.sessionID, for: workspace)
        XCTAssertEqual(saved?.pendingComposerQueueRecovery, expected)
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertTrue(provider.promptedMessages.isEmpty)
    }

    func testAuthorizedRetirementStartsRetainedDrainBeforeWaiting() async throws {
        let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
        host.scope.retainExecutableHost()
        let outcome = AgentRunStartOutcomeRecorder()
        _ = try await host.scope.startup.start(
            session: f.session, initialMessage: "Cancel on authorized retirement", startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: host.makeStartupEnvironment(resources: resources)
        )
        XCTAssertTrue(outcome.outcome.didStart)
        let originalTask = try XCTUnwrap(f.session.agentTask)
        let fence = AgentRunStartStopFence(session: f.session)
        // Quit can fence first, before its shared-deadline driver begins observing.
        let quitDrain = host.beginFinalShutdown()
        let drain = host.beginAuthorizedRetirement()
        XCTAssertTrue(drain === quitDrain)
        XCTAssertFalse(fence.permitsStart(of: f.session))
        XCTAssertTrue(host.beginAuthorizedRetirement() === drain)
        XCTAssertTrue(AppDelegate.hasUnsettledAgentExecution(), "The drain, not the presenter, owns the pending teardown")
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        guard result == .released else { return XCTFail("Authorized retirement must complete: \(result)") }
        await originalTask.value
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertFalse(f.session.isDirty)
        XCTAssertTrue(provider.promptedMessages.isEmpty)
    }

    func testDetachedPresentationPreservesDispatchedAttemptThroughDurableCommit() async throws {
        var responseGate: AgentSessionLinkACPResponseGate?
        let (host, f, resources, provider, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, makeResponseGate: { directory in
                let gate = try AgentSessionLinkACPResponseGate(directory: directory)
                responseGate = gate
                return gate
            }
        )
        let gate = try XCTUnwrap(responseGate)
        defer { gate.release() }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in
            let drain = host.beginFinalShutdown()
            _ = await AgentSessionHostDrainRuntime.shutdown([drain])
        }
        let session = f.session
        let attachment = host.scope.presentation.attach(session, presenter: TestAgentSessionPresenter())
        let outcome = AgentRunStartOutcomeRecorder()
        let prompt = "Persist the admitted turn after detaching"
        // The direct startup runtime consumes the row published by its caller.
        let userItem = AgentChatItem.user(prompt, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(userItem)
        _ = try await host.scope.startup.start(
            session: session, initialMessage: prompt, directStartOptions: .init(initialUserItemID: userItem.id), startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: host.makeStartupEnvironment(resources: resources)
        )
        XCTAssertTrue(outcome.outcome.didStart)
        let task = try XCTUnwrap(session.agentTask)
        try await routeScriptedHostProvider(session)
        try await gate.waitUntilEntered()
        let original = try host.scope.admit(session: session)
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)

        host.scope.presentation.detach(attachment)
        XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
        XCTAssertFalse(host.scope.isRetiring)
        XCTAssertTrue(original.isCurrent)
        XCTAssertEqual(try host.scope.admit(session: session).identity, original.identity)
        XCTAssertEqual(session.runID, runID)
        XCTAssertEqual(session.activeRunAttemptID, attemptID)
        XCTAssertTrue(session.acpController === controller)
        XCTAssertTrue(resources.isCurrent)
        XCTAssertFalse(host.route.isClosing)
        XCTAssertTrue(AppDelegate.hasUnsettledAgentExecution())

        gate.release()
        await task.value
        XCTAssertFalse(session.runState.isActive)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership.attemptID, attemptID)
        XCTAssertEqual(provider.promptedMessages.count, 1)
        let canonical = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let snapshot = try XCTUnwrap(canonical)
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        try await host.scope.persistence.flushSaveRequired(for: session.tabID, workspaceID: workspace.id).get()
        let payload = try await AgentSessionDataService.shared.loadAgentSession(id: f.endpoint.sessionID, for: workspace)
        let restored = try XCTUnwrap(payload)
        XCTAssertEqual(restored.id, f.endpoint.sessionID)
        let transcript = try XCTUnwrap(restored.transcript)
        XCTAssertEqual(transcript.turns.compactMap { $0.request?.text }, [prompt])
    }

    func testOrdinaryLastWindowClosePreservesAttemptThroughDurableSaveAndVisit() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false)
    }

    func testVisibleComposerDispatchesWhenTranscriptRefreshDropsHiddenRows() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .composerWithHiddenRow)
    }

    func testWorkspaceActivationFailureSettlesAndRetriesWithoutLosingDraftOrSavedSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentActivationRetry-\(UUID())")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "activation-retry-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let transport = MCPService(controller: ServerController(), hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {})
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Retry must not start a provider") },
            acp: { _, _ in
                XCTFail("Retry must not start a provider")
                return nil
            },
            controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
        )
        let sessionID = UUID()
        let tab = ComposeTabState(activeAgentSessionID: sessionID)
        var workspace = WorkspaceModel(name: "Activation retry", repoPaths: [], customStoragePath: directory.appendingPathComponent("sessions"))
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        _ = try await authority.create(
            workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        let savedFile = try await AgentSessionDataService.shared.saveAgentSession(.init(
            id: sessionID, workspaceID: workspace.id, composeTabID: tab.id, name: "Saved conversation", itemCount: 0
        ), for: workspace)
        let savedBytes = try Data(contentsOf: savedFile)
        let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
        let agent = window.agentModeViewModel
        let prepare = try XCTUnwrap(agent.canonicalWorkspaceHostPreparation)
        var preparationAttempts = 0
        agent.canonicalWorkspaceHostPreparation = { candidate, owner, activations in
            if candidate.id == workspace.id {
                preparationAttempts += 1
                if preparationAttempts == 1 { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            }
            return try await prepare(candidate, owner, activations)
        }
        try await activateVisibleLifetimeWorkspace(workspace, in: window, expectsHost: false)
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let outgoing = agent.runtimeHost
        guard case let .workspaceActivationFailed(initialOwner) = agent.ui.transcript.snapshot.panePresentation else {
            return XCTFail("A refused workspace activation must finish restoring and offer Retry")
        }
        XCTAssertNil(agent.activeSessionLoadInProgressTabID)
        XCTAssertNil(agent.makeComposerSubmitTarget(tabID: tab.id, session: nil))
        agent.storeDraftText(for: tab.id, "Keep this draft")
        let outgoingTabIDs = Set(outgoing.scope.sessions.keys)

        var service = AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: { .init(connectionID: nil, clientName: nil, windowID: window.windowID) },
            requireTargetWindow: { window },
            resolveRequestedTabID: { _ in nil },
            resolveSpawnParentSourceTabID: { _ in nil },
            resolveSpawnParentSessionID: { _, _ in nil },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { _, _, _, _, _, _, _, _, _, _, _, _, _ in throw MCPError.internalError("Unexpected run dispatch") }
        )
        service.resolveOracleReviewLaunchSource = { _, window in
            .init(
                snapshot: .init(
                    route: .explicitWindowActiveCompose, windowID: window.windowID, workspaceID: workspace.id,
                    tabID: tab.id, selectionRevision: 0, promptText: "", selection: tab.selection,
                    sourceAgentSessionID: sessionID, routedRunID: nil
                ),
                source: .unavailable(.init(
                    delegationID: UUID(), sourceTabID: tab.id, workspaceID: workspace.id,
                    sourceAgentSessionID: sessionID, sourceAgentRunID: nil,
                    reason: .sourceCaptureFailed("Workspace activation test")
                ))
            )
        }
        let model = AgentModelCatalog.defaultModelRaw(for: .openCode, availability: agent.agentAvailabilityContext)
        for request: [String: Value] in [
            ["op": .string("start"), "model_id": .string("\(AgentProviderKind.openCode.rawValue):\(model)"), "message": .string("Start"), "detach": .bool(true)],
            ["op": .string("steer"), "session_id": .string(sessionID.uuidString), "message": .string("Continue"), "wait": .bool(false)]
        ] {
            do {
                _ = try await service.execute(args: request)
                XCTFail("Agent Run must refuse until the workspace host is ready")
            } catch {
                guard case let MCPError.invalidParams(message) = error else { return XCTFail("Unexpected error: \(error)") }
                XCTAssertEqual(message, "Agent Mode could not start for this workspace. Use Retry in Agent Mode, then run this command again.")
            }
        }
        XCTAssertTrue(agent.runtimeHost === outgoing)
        XCTAssertEqual(Set(outgoing.scope.sessions.keys), outgoingTabIDs)
        XCTAssertNil(outgoing.scope.sessions[tab.id])

        let activity = window.workspaceManager.workspaceActivityCoordinator
        let retirement = try XCTUnwrap(activity.claimLaneRetirement(workspaceID: workspace.id))
        await agent.retryWorkspaceActivation(initialOwner)
        activity.releaseLaneRetirement(workspaceID: workspace.id, claimID: retirement)
        guard case let .workspaceActivationFailed(retryOwner) = agent.ui.transcript.snapshot.panePresentation else {
            return XCTFail("A refused retry must settle and offer another Retry")
        }
        XCTAssertNotEqual(retryOwner, initialOwner)
        XCTAssertEqual(agent.draftRuntime.text(for: tab.id), "Keep this draft")
        await agent.retryWorkspaceActivation(initialOwner)
        XCTAssertEqual(preparationAttempts, 1, "An old Retry action cannot start another activation")

        var didFinishTabActivation = false
        agent.test_afterTabActivationContinuation = { tabID, _ in
            if tabID == tab.id { didFinishTabActivation = true }
        }
        defer { agent.test_afterTabActivationContinuation = nil }
        await agent.retryWorkspaceActivation(retryOwner)
        XCTAssertFalse(agent.isAwaitingWorkspaceAdoption)
        XCTAssertFalse(agent.runtimeHost === outgoing)
        try await AsyncTestWait.waitUntil("finish the recovered tab's activation") { didFinishTabActivation }
        let session = try XCTUnwrap(agent.sessions[tab.id])
        XCTAssertEqual(session.activeAgentSessionID, sessionID)
        XCTAssertTrue(session.hasLoadedPersistedState)
        XCTAssertEqual(agent.ui.composer.props.submitTarget?.tabID, tab.id)
        XCTAssertEqual(agent.draftRuntime.text(for: tab.id), "Keep this draft")
        XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: tab.id), sessionID)
        XCTAssertEqual(try Data(contentsOf: savedFile), savedBytes)
    }

    func testWorkspaceActivationRetryPreservesInactiveAndMidPreparationDraftsAndDispatchesOnceForFreshAndRestoredTabs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentActivationRetryDispatch-\(UUID())")
        let root = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: root.appendingPathComponent("note.txt"))
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "activation-retry-dispatch-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }

        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .openCode, commandPath: script.path, environment: [:])
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("The retry dispatch witness only launches ACP") },
            acp: { _, _ in provider },
            controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
        )

        let savedSessionID = UUID()
        let savedTab = ComposeTabState(name: "Saved tab", activeAgentSessionID: savedSessionID)
        let freshTab = ComposeTabState(name: "Fresh tab", activeAgentSessionID: nil)
        var workspace = WorkspaceModel(
            name: "Activation retry dispatch",
            repoPaths: [root.path],
            customStoragePath: directory.appendingPathComponent("sessions")
        )
        workspace.composeTabs = [savedTab, freshTab]
        workspace.activeComposeTabID = savedTab.id
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)
        let savedFile = try await AgentSessionDataService.shared.saveAgentSession(.init(
            id: savedSessionID, workspaceID: workspace.id, composeTabID: savedTab.id, name: "Saved conversation",
            itemCount: 0, agentKind: AgentProviderKind.openCode.rawValue, agentModel: "model-a"
        ), for: workspace)
        let savedBytes = try Data(contentsOf: savedFile)

        let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
        let agent = window.agentModeViewModel
        let prepare = try XCTUnwrap(agent.canonicalWorkspaceHostPreparation)
        let retryPrepGate = AutoWakeCatalogAuthorityGate()
        defer { Task { await retryPrepGate.open() } }
        var preparationAttempts = 0
        agent.canonicalWorkspaceHostPreparation = { candidate, owner, activations in
            if candidate.id == workspace.id {
                preparationAttempts += 1
                if preparationAttempts == 1 { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                if preparationAttempts == 2 { _ = await retryPrepGate.requirement() }
            }
            return try await prepare(candidate, owner, activations)
        }

        try await activateVisibleLifetimeWorkspace(workspace, in: window, expectsHost: false)
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let outgoing = agent.runtimeHost
        guard case let .workspaceActivationFailed(initialOwner) = agent.ui.transcript.snapshot.panePresentation else {
            return XCTFail("A refused workspace activation must settle and offer Retry")
        }
        XCTAssertNil(agent.makeComposerSubmitTarget(tabID: savedTab.id, session: nil))
        XCTAssertNil(agent.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))

        agent.storeDraftText(for: savedTab.id, "Active draft before retry")
        agent.storeDraftText(for: freshTab.id, "Inactive draft before retry")

        let retryTask = Task { @MainActor in
            await agent.retryWorkspaceActivation(initialOwner)
        }
        await retryPrepGate.waitUntilEntered()
        XCTAssertTrue(agent.isAwaitingWorkspaceAdoption)
        agent.storeDraftText(for: savedTab.id, "Active draft edited mid-preparation")
        agent.storeDraftText(for: freshTab.id, "Inactive draft edited mid-preparation")
        await retryPrepGate.open()
        await retryTask.value

        XCTAssertFalse(agent.isAwaitingWorkspaceAdoption)
        let recoveredHost = agent.runtimeHost
        XCTAssertFalse(recoveredHost === outgoing)
        addVisibleLifetimeHostCleanup(recoveredHost)

        try await AsyncTestWait.waitUntil("restore active saved tab and publish usable composer") {
            guard agent.currentTabID == savedTab.id,
                  let session = agent.sessions[savedTab.id],
                  session.hasLoadedPersistedState,
                  session.activeAgentSessionID == savedSessionID
            else { return false }
            return AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget?.tabID == savedTab.id
        }
        XCTAssertEqual(agent.draftRuntime.text(for: savedTab.id), "Active draft edited mid-preparation")
        XCTAssertEqual(agent.draftRuntime.text(for: freshTab.id), "Inactive draft edited mid-preparation")
        XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: savedTab.id), savedSessionID)
        XCTAssertEqual(try Data(contentsOf: savedFile), savedBytes)
        XCTAssertTrue(provider.promptedMessages.isEmpty)

        let savedSession = try XCTUnwrap(agent.sessions[savedTab.id])
        savedSession.selectedAgent = .openCode
        savedSession.selectedModelRaw = "model-a"
        savedSession.selectedReasoningEffortRaw = nil
        savedSession.acpModelParameterSelections = []
        savedSession.oversight.autoWakeOnUpdates = false
        let restoredSendTarget = try XCTUnwrap(AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget)
        let restoredPrompt = "Restored post-recovery send"
        let restoredSubmit = await agent.submitUserTurnCreatingSessionIfNeeded(
            text: restoredPrompt, target: restoredSendTarget
        )
        XCTAssertEqual(restoredSubmit, .submitted)
        try await AsyncTestWait.waitUntil("launch restored post-recovery ACP attempt") {
            savedSession.agentTask != nil && savedSession.runID != nil && savedSession.acpController != nil
        }
        _ = try await routeScriptedHostProvider(savedSession)
        await savedSession.agentTask?.value
        XCTAssertEqual(provider.promptedMessages.count, 1, "Restored runState=\(savedSession.runState)")
        let firstPrompt = try XCTUnwrap(provider.promptedMessages.first)
        XCTAssertTrue(firstPrompt.userMessage.contains(restoredPrompt))
        XCTAssertEqual(savedSession.activeAgentSessionID, savedSessionID)
        await window.workspaceManager.debugDrainScheduledSaves()

        await window.promptManager.switchComposeTab(freshTab.id, focusIntent: .userInitiated)
        try await AsyncTestWait.waitUntil("activate fresh tab and publish usable composer") {
            guard agent.currentTabID == freshTab.id, agent.sessions[freshTab.id] != nil else { return false }
            return AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget?.tabID == freshTab.id
        }
        XCTAssertEqual(agent.draftRuntime.text(for: freshTab.id), "Inactive draft edited mid-preparation")

        await agent.openNewAgentComposer()
        let createdTabID = try XCTUnwrap(agent.currentTabID)
        XCTAssertNotEqual(createdTabID, savedTab.id)
        XCTAssertNotEqual(createdTabID, freshTab.id)
        try await AsyncTestWait.waitUntil("publish usable composer for newly created fresh session") {
            guard agent.currentTabID == createdTabID, agent.sessions[createdTabID] != nil else { return false }
            return AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget?.tabID == createdTabID
        }
        let createdSession = try XCTUnwrap(agent.sessions[createdTabID])
        XCTAssertEqual(agent.ui.transcript.snapshot.panePresentation, .welcome)
        XCTAssertNil(createdSession.activeAgentSessionID, "Opening the editor needs no provisional Agent session")
        XCTAssertFalse(createdSession.hasSentFirstMessage)
        XCTAssertTrue(createdSession.items.isEmpty)
        createdSession.selectedAgent = .openCode
        createdSession.selectedModelRaw = "model-a"
        createdSession.selectedReasoningEffortRaw = nil
        createdSession.acpModelParameterSelections = []
        createdSession.oversight.autoWakeOnUpdates = false
        let freshSendTarget = try XCTUnwrap(AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget)
        XCTAssertEqual(freshSendTarget.tabID, createdTabID)
        XCTAssertEqual(freshSendTarget.route, .createAgentSessionFromSourceTab)
        let freshPrompt = "Fresh post-recovery send"
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: freshSendTarget, inputRevision: 0,
            noticeRevision: 0, rawDraftSnapshot: freshPrompt
        )
        let creationSaveGate = AutoWakeCatalogAuthorityGate()
        defer { Task { await creationSaveGate.open() } }
        var reachedConfiguredSave = false
        recoveredHost.scope.persistence.test_afterConfiguredCreationAcknowledgement = { _ in
            reachedConfiguredSave = true
            _ = await creationSaveGate.requirement()
        }
        var frames: [AgentTranscriptPanePresentation] = []
        let snapshots = agent.ui.transcript.observeSnapshotsForTesting { snapshot in
            if snapshot.currentTabID == createdTabID { frames.append(snapshot.panePresentation) }
        }
        guard case let .accepted(send) = agent.enqueuePresentedComposerInput(
            attempt, text: freshPrompt, active: true, presentationStore: agent.ui.composer
        ) else { return XCTFail("A newly opened composer must accept Send immediately") }
        XCTAssertNil(agent.composerSubmitDisabledReason(tabID: createdTabID, session: createdSession))
        try await AsyncTestWait.waitUntil("the first configured save commits", timeout: 10) { reachedConfiguredSave }
        XCTAssertEqual(createdSession.localConversationOrigin, .createdBinding)
        XCTAssertTrue(agent.autoWorkflowIsEligible(session: createdSession, text: freshPrompt))
        agent.syncTranscriptUIState()
        XCTAssertEqual(agent.ui.transcript.snapshot.panePresentation, .sendingFirstMessage)
        XCTAssertEqual(agent.selectedRestorationSettlement(), .settled(.fresh))
        await creationSaveGate.open()
        let freshSubmit = await send.value
        XCTAssertEqual(freshSubmit, .submitted)
        withExtendedLifetime(snapshots) {
            XCTAssertFalse(frames.contains(.restoring), "New session published \(frames)")
        }
        try await AsyncTestWait.waitUntil("launch fresh post-recovery ACP attempt") {
            createdSession.agentTask != nil && createdSession.runID != nil && createdSession.acpController != nil
        }
        _ = try await routeScriptedHostProvider(createdSession)
        await createdSession.agentTask?.value
        XCTAssertEqual(provider.promptedMessages.count, 2, "Fresh runState=\(createdSession.runState)")
        let secondPrompt = try XCTUnwrap(provider.promptedMessages.dropFirst().first)
        XCTAssertTrue(secondPrompt.userMessage.contains(freshPrompt))
        XCTAssertNotNil(createdSession.activeAgentSessionID)
        XCTAssertNotEqual(createdSession.activeAgentSessionID, savedSessionID)

        // A latent composer is still the same window and tab when the originating folder goes away.
        await agent.openNewAgentComposer()
        let disconnectedTabID = try XCTUnwrap(agent.currentTabID)
        let disconnectedSession = try XCTUnwrap(agent.sessions[disconnectedTabID])
        disconnectedSession.selectedAgent = .openCode
        disconnectedSession.selectedModelRaw = "model-a"
        let disconnectedTarget = try XCTUnwrap(AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget)
        try FileManager.default.removeItem(at: root)
        let draft = "Keep this draft when the workspace folder disappears"
        let disconnectedAttempt = AgentComposerSubmitAttempt(
            id: UUID(), target: disconnectedTarget, inputRevision: 0,
            noticeRevision: 0, rawDraftSnapshot: draft
        )
        guard case let .accepted(refusedSend) = agent.enqueuePresentedComposerInput(
            disconnectedAttempt, text: draft, active: true, presentationStore: agent.ui.composer
        ) else { return XCTFail("The runtime must settle the exact submitted draft") }
        let refusal = await refusedSend.value
        let expected = try XCTUnwrap(WorkspaceOpeningAvailability.foldersUnavailable.errorDescription)
        XCTAssertEqual(refusal, .blocked(message: expected))
        XCTAssertEqual(agent.draftRuntime.text(for: disconnectedTabID), draft)
        XCTAssertEqual(agent.currentTabID, disconnectedTabID)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
        XCTAssertNil(disconnectedSession.activeAgentSessionID)
        XCTAssertEqual(provider.promptedMessages.count, 2)
    }
}
