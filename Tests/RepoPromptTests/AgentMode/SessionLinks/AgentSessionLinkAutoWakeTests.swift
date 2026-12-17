import Combine
import Foundation
import MCP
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

private actor AutoWakeCatalogAuthorityGate {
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

/// Runtime ownership without constructing a presentation or a window-backed execution host.
@MainActor
final class AgentSessionLinkExecutionRuntimeTests: XCTestCase {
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
            let attachment = f.scope.presentation.attach(f.session, sink: .init(
                activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in },
                binding: { _ in
                    bindings += 1
                    XCTAssertNotNil(f.session.instructionWait, "Publish the receipt before waiting state")
                    if bindings == 1 { installed.fulfill() }
                }, interaction: { _ in interactions += 1 }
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
        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session))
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

    private func exerciseRepromptThroughTranscriptRefresh(stopBeforeDispatch: Bool) async throws {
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
        let presentation = scope.presentation.attach(session, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in },
            turnComplete: { _ in }, turnFailed: { _, _ in },
            binding: { observed in
                deliveryWasOwnedAtRefresh = scope.messageDelivery.hasPending(for: ObjectIdentifier(observed))
                didRefresh = scope.observation.catchUpDerivedTranscriptIfNeeded(for: observed, reason: .liveMutation)
                    || didRefresh
            }
        ))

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

    private func assertCanonicalActiveCodexInput(stopDuringMismatch: Bool) async throws {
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
        let attachment = host.scope.presentation.attach(session, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in }
        ))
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
        let snapshots = agent.ui.transcript.$snapshot.sink { snapshot in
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

    func testRemoteFollowUpReachesVisibleSessionOnIndependentHost() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .remoteFollowUp)
    }

    func testRemoteFollowUpPreservesOverseerBindingAndLink() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .remoteFollowUp, withOutboundLink: true)
    }

    func testVisibleWorkspaceRoundTripPreservesDispatchedAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true)
    }

    func testOrdinaryClosePreservesAttemptWhileAnotherWindowStaysOpen() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, leaveOtherWindowOpen: true)
    }

    func testFailedDetachedVisibleSaveWaitsForExplicitRecoveryAndLatestVisit() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, failFinalSave: true)
    }

    func testVisibleComposerFirstSendReachesTheNewSessionWriter() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.send))
    }

    func testNewChatKeepsSelectionThroughRepromptAndFirstSaveProjection() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.repromptRefresh))
    }

    func testPinningDuringFirstSaveKeepsTheFirstMessageAndWriter() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.pin))
    }

    func testSwitchingTabsDuringFirstSaveStillSendsTheFirstMessage() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.switchTabs))
    }

    func testExplicitStopDuringFirstSaveRestoresTheDraftWithoutProviderDispatch() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.stop))
    }

    func testSwitchingTabsDuringVisibleStartupSendsAndFinishesInBackground() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .composerWhileSwitchingTabs)
    }

    func testCanonicalOversightPublishesRolesAndPolicyToTheAttachedWindow() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .oversightProjection)
    }

    func testCanonicalWorkspaceSwitchParksAndRestoresSavedOversight() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, submission: .oversightWorkspaceSwitch)
    }

    func testCanonicalDelegationDecisionResumesIdleSessionAcrossSeparatedHostRoute() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .delegationDecisionResume)
    }

    func testWakePolicyRequiresTheRestoredWriterAfterRebind() throws {
        let f = try fixture()
        let transition = f.session.beginPersistentBindingTransition()
        f.session.finishPersistentBindingTransition(generation: transition)
        let current = try XCTUnwrap(f.runtime.agentSessionLinkObserverEndpoint(tabID: f.session.tabID))
        XCTAssertNotEqual(f.endpoint, current)
        XCTAssertFalse(f.runtime.setWakePolicy(.automaticUpdates(true), for: f.endpoint))
        XCTAssertFalse(f.runtime.setWakePolicy(.automaticUpdates(true), for: current))
        XCTAssertFalse(f.session.oversight.autoWakeOnUpdates)

        f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        f.session.hasLoadedPersistedState = true
        XCTAssertFalse(f.runtime.setWakePolicy(.automaticUpdates(true), for: f.endpoint))
        XCTAssertTrue(f.runtime.setWakePolicy(.automaticUpdates(true), for: current))
        XCTAssertTrue(f.session.oversight.autoWakeOnUpdates)
    }

    func testCanonicalOversightSendSurvivesSwitchAndDeliversOnce() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .oversightWhileSwitchingTabs)
    }

    func testExplicitStopStillCancelsTheVisibleHostAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, explicitStop: true)
    }

    func testConfirmedWorkspaceDeletionDrainsDetachedVisibleAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, detachedShutdown: .workspaceDeletion)
    }

    func testWorkspaceSwitchCannotReclaimOutgoingHostClaimedByDeletionDuringAdoption() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, detachedShutdown: .workspaceDeletionDuringSwitch)
    }

    func testExplicitQuitBoundsDetachedVisibleDrainWithoutDroppingRequiredSave() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, detachedShutdown: .quit)
    }

    func testCommittedSessionDeletionDrainsOnlyTheDetachedWriter() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, detachedShutdown: .sessionDeletion)
    }

    func testExplicitRevocationCancelsTheLinkStartedVisibleAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, revokeLinkStartedRun: true)
    }

    func testRevocationDuringFirstSaveKeepsDeliveredRowWithoutStartingProvider() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, revokeLinkStartedRun: true, revokeDuringLinkSave: true)
    }

    func testLastWindowCloseKeepsOriginatingAskUserPendingAndAnswerable() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .question)
    }

    func testWorkspaceSwitchKeepsOriginatingAskUserPendingAndAnswerable() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .question)
    }

    func testLastWindowCloseKeepsOriginatingProtectedFileEditGitAndWorktrees() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .fileEdit)
    }

    func testWorkspaceSwitchKeepsOriginatingProtectedFileEditGitAndWorktrees() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .fileEdit)
    }

    func testLastWindowCloseDuringFileActionKeepsOriginatingRootAndSelection() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .fileAction)
    }

    func testWorkspaceSwitchDuringFileActionKeepsOriginatingRootAndSelection() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .fileAction)
    }

    func testLastWindowCloseKeepsOriginatingOracleAndHistory() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .oracle)
    }

    func testWorkspaceSwitchKeepsOriginatingOracleAndHistory() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .oracle)
    }

    private enum VisibleHeldTool: Equatable {
        case question, fileEdit, fileAction, oracle

        static let uneditedSource = "func visibleHostWitness() -> Int { 42 }\n"
        static let editedSource = "func visibleHostWitness() -> Int { 43 }\n"
    }

    private enum DetachedShutdown {
        case workspaceDeletion, workspaceDeletionDuringSwitch, quit, sessionDeletion
    }

    private enum FirstSaveAction: Equatable {
        case send, repromptRefresh, pin, switchTabs, stop
    }

    private static let newChatReply = "Reply in the new chat."

    private enum VisibleSubmission: Equatable {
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

    func testCanonicalCodexComputerUseRecognizesPresentedTab() async throws {
        try await assertCanonicalCodexComputerUse(restored: false)
    }

    func testCanonicalCodexComputerUseRestoresAndRejectsSupersededArming() async throws {
        try await assertCanonicalCodexComputerUse(restored: true)
    }

    func testCanonicalCodexComputerUseBindsItsUnboundTab() async throws {
        try await assertCanonicalCodexComputerUse(restored: false, bindWhenArming: true)
    }

    func testCanonicalCodexComputerUseAttachesHostInstalledLaneOnlyOnLocalVisit() async throws {
        try await assertCanonicalCodexComputerUse(restored: true, hostInstalled: true)
    }

    private func assertCanonicalCodexComputerUse(restored: Bool, bindWhenArming: Bool = false, hostInstalled: Bool = false) async throws {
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

    private func assertCanonicalCodexArmingRejectsStaleOrigin(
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
                session, sink: .init(activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in }),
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

    private func runVisibleLifetimeWitness(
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
            let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: WindowStatesManager.shared, toolAdvertisementInvalidator: { _ in })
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
        let resources = try await host.captureStartupResources(for: command)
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
            let leakedPhysicalAlias = WindowStatesManager.shared.agentSessionLinkCandidates().contains {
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
                XCTAssertFalse(session.items.contains { $0.id == hidden.id })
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
            try await completeHeldTool?()
            if otherRoot != nil {
                let retained = await window.workspaceRuntimeRegistry?.runtime(for: workspace.id)
                XCTAssertTrue(retained?.fileContextStore === rootLease.resources.files, "The running Agent still holds the original workspace runtime")
            }
            try await activateVisibleLifetimeWorkspace(workspace, in: window)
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
            try await completeHeldTool?()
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
                let deletion = Task { try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace) }
                try await AsyncTestWait.waitUntil("commit deletion and capture the detached drain") {
                    host.scope.sessionRemovalDrains[ObjectIdentifier(session)] != nil
                }
                let drain = try XCTUnwrap(host.scope.sessionRemovalDrains[ObjectIdentifier(session)])
                gate.release()
                try await deletion.value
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

    private func holdVisibleTool(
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
        let windows = WindowStatesManager.shared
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

    private func holdVisibleFileEdit(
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

    private func startThroughVisibleLink(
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

    private func addVisibleLink(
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
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: WindowStatesManager.shared, toolAdvertisementInvalidator: { _ in })
        if let intentStore { await bridge.bootstrapIntentStore(intentStore) }
        let candidates = WindowStatesManager.shared.agentSessionLinkCandidates(forSessionIDs: [observerID, targetSessionID], includeLocation: false)
        XCTAssertEqual(candidates[observerID]?.map(\.domainEndpoint), [endpoint])
        XCTAssertEqual(candidates[targetSessionID]?.map(\.windowID), [host.routeID])
        let added = await bridge.addMonitorLink(observerSessionID: observerID, rawTargetSessionID: targetSessionID.uuidString)
        guard case .added = added else {
            XCTFail("Expected a live visible-host grant, got \(added)")
            throw CancellationError()
        }
        return (bridge, endpoint)
    }

    private func assertOversightRestoredAfterWorkspaceSwitch(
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

    private func assertExplicitDetachedShutdown(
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

    private func assertSwitchDuringFinalSave(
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

    private func assertFirstMessageDelivery(
        window: WindowState, workspace: WorkspaceModel, sourceTabID: UUID, siblingTabID: UUID, host: AgentSessionRuntimeHost,
        provider: AgentSessionLinkCapturingACPProvider, responseGate: AgentSessionLinkACPResponseGate,
        action: FirstSaveAction
    ) async throws {
        let agent = window.agentModeViewModel
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let openedNewChat = action == .repromptRefresh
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
        if openedNewChat {
            try await prepareNewChatReprompt(agent: agent, workspace: workspace, target: target, approved: prompt)
        }
        var selectionHistory: [UUID?] = []
        let selections = window.promptManager.$activeComposeTabID.sink { selectionHistory.append($0) }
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
        guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("The visible composer did not claim its input")
        }
        if openedNewChat {
            XCTAssertEqual(agent.repromptAudits[claim.attempt.id]?.outcome, .approved)
        }
        let send = Task { await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim) }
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
            try await AsyncTestWait.waitUntil("an explicit Stop withdraws the pending writer") { claim.cancellation.isWithdrawn }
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
        if openedNewChat {
            XCTAssertTrue(saved?.toLiveItems().contains { $0.kind == .assistant && $0.text == Self.newChatReply } == true)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, destinationTabID)
            XCTAssertEqual(agent.currentTabID, destinationTabID)
            XCTAssertTrue(selectionHistory.allSatisfy { $0 == destinationTabID })
        }
    }

    private func prepareNewChatReprompt(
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

    private func assertSupersededVisibleAdoption(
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

    private func assertVisibleSaveRecovery(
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
            let intent = try XCTUnwrap(manager.beginRuntimeVisitIntent(sessionID))
            if index == 1 { staleIntent = intent }
            let result = await window.navigateAgentDeepLinkTab(
                session.tabID, sessionID: sessionID, workspaceID: workspace.id, existingVisitIntent: intent
            ) { visited.append(index) }
            XCTAssertEqual(result, .blockedByActiveDifferentSession)
        }
        XCTAssertEqual(writes, 1, "Neither passive inventory nor a visit retries storage")
        XCTAssertTrue(visited.isEmpty)
        try FileManager.default.removeItem(at: destination)
        let warningID = WindowStatesManager.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString
        let recovery = Task { await manager.retryRetainedAgentHostDrain(warningID: warningID) }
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

    private func activateVisibleLifetimeWorkspace(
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

    private func makeVisibleLifetimeWindow(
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

    private func addVisibleLifetimeHostCleanup(_ host: AgentSessionRuntimeHost) {
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
    }

    func testDetachedRetainedHostSettlesHydrationOutOfPending() async throws {
        enum Outcome: CaseIterable {
            case missing, cancelled, cancelledBeforeRead, payload, sourceSuperseded
        }
        for outcome in Outcome.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DetachedHydration-\(UUID())")
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "detached-hydration-\(UUID())", storageDirectory: directory,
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
                headless: { _, _ in preconditionFailure("Detached load settle must not start a provider") },
                acp: { _, _ in
                    XCTFail("Detached load settle must not start a provider")
                    return nil
                },
                controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
            )
            let sessionID = UUID()
            let tab = ComposeTabState(activeAgentSessionID: sessionID)
            var originWorkspace = WorkspaceModel(name: "Origin", repoPaths: [], customStoragePath: directory.appendingPathComponent("sessions-origin"))
            originWorkspace.composeTabs = [tab]
            originWorkspace.activeComposeTabID = tab.id

            let nextTab = ComposeTabState(activeAgentSessionID: nil)
            var nextWorkspace = WorkspaceModel(name: "Next", repoPaths: [], customStoragePath: directory.appendingPathComponent("sessions-next"))
            nextWorkspace.composeTabs = [nextTab]
            nextWorkspace.activeComposeTabID = nextTab.id

            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
            _ = try await authority.create(
                originWorkspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: originWorkspace)
            )
            _ = try await authority.create(
                nextWorkspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: nextWorkspace)
            )

            let hookEntered = AsyncStream<Void>.makeStream()
            let gate = AsyncStream<Void>.makeStream()
            let dataService = AgentSessionDataService.shared
            if outcome == .payload || outcome == .sourceSuperseded {
                let saved = AgentSession(
                    id: sessionID, name: "Saved", savedAt: Date(),
                    items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Saved transcript"))]
                )
                _ = try await dataService.saveAgentSession(saved, for: originWorkspace)
            }
            let holdHydration: @Sendable () async -> Void = {
                hookEntered.continuation.yield()
                for await _ in gate.stream {
                    break
                }
            }
            let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
            let agent = window.agentModeViewModel
            if outcome == .cancelledBeforeRead {
                agent.test_beforePersistedHydrationExecution = holdHydration
            } else {
                await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
                    guard preparedSessionID == sessionID else { return }
                    await holdHydration()
                }
            }
            addTeardownBlock {
                gate.continuation.finish()
                await dataService.test_setAfterHydrationPrepareHook(nil)
            }

            try await activateVisibleLifetimeWorkspace(originWorkspace, in: window)
            let outgoing = agent.runtimeHost
            addVisibleLifetimeHostCleanup(outgoing)

            agent.setAgentModeActive(true)
            for await _ in hookEntered.stream {
                break
            }

            let detachedSession = try XCTUnwrap(outgoing.scope.sessions[tab.id])
            let loadTask = try XCTUnwrap(detachedSession.persistedLoadTask)
            if case .pending = detachedSession.qualifiedRestorationReadiness {} else {
                return XCTFail("precondition: expected pending before workspace switch, got \(detachedSession.qualifiedRestorationReadiness)")
            }

            // Switch the presenter to another workspace while leaving the origin host retained and non-retiring.
            try await activateVisibleLifetimeWorkspace(nextWorkspace, in: window)
            XCTAssertTrue(agent.runtimeHost !== outgoing)
            XCTAssertFalse(outgoing.scope.isRetiring)
            XCTAssertTrue(outgoing.scope.sessions[tab.id] === detachedSession)

            if outcome == .cancelled || outcome == .cancelledBeforeRead {
                agent.cancelPersistedLoad(for: detachedSession)
            }
            if outcome == .sourceSuperseded {
                detachedSession.appendItem(.init(kind: .user, text: "Local transcript"))
            }
            gate.continuation.finish()
            await loadTask.value
            await dataService.test_setAfterHydrationPrepareHook(nil)

            switch outcome {
            case .missing:
                XCTAssertEqual(detachedSession.qualifiedRestorationReadiness.terminalFailure, .missingPayload)
            case .cancelled, .cancelledBeforeRead, .payload:
                XCTAssertTrue(detachedSession.qualifiedRestorationReadiness.isInterrupted, "Expected interrupted for \(outcome)")
                XCTAssertFalse(detachedSession.hasLoadedPersistedState)
                XCTAssertTrue(detachedSession.items.isEmpty)
            case .sourceSuperseded:
                XCTAssertEqual(detachedSession.qualifiedRestorationReadiness.terminalFailure, .sourceRevisionSuperseded)
                XCTAssertEqual(detachedSession.items.map(\.text), ["Local transcript"])
            }
            XCTAssertNotEqual(detachedSession.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)

            if outcome == .payload {
                addVisibleLifetimeHostCleanup(agent.runtimeHost)
                try await activateVisibleLifetimeWorkspace(originWorkspace, in: window)
                XCTAssertTrue(agent.runtimeHost === outgoing)
                XCTAssertTrue(agent.sessions[tab.id] === detachedSession)
                try await AsyncTestWait.waitUntil("present the interrupted exact origin") {
                    agent.ui.transcript.snapshot.panePresentation == .unavailable(.interrupted, retry: nil)
                }
                XCTAssertTrue(detachedSession.qualifiedRestorationReadiness.isInterrupted)
                XCTAssertFalse(detachedSession.permitsBoundOperationAndSave)

                let restored = await agent.retrySessionRestoration(tabID: tab.id, expectedSession: detachedSession)
                XCTAssertTrue(restored)
                XCTAssertTrue(detachedSession.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertTrue(detachedSession.permitsBoundOperationAndSave)
                XCTAssertEqual(detachedSession.items.map(\.text), ["Saved transcript"])
            }
        }
    }

    func testHostRetirementJoinsClosedControllerBeforeReleasingResources() async throws {
        let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
        let original = try host.scope.admit(session: f.session)
        host.scope.retainExecutableHost()
        XCTAssertTrue(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host })
        XCTAssertFalse(host.scope.isRetiring, "Presentation-independent retention does not retire the host")
        XCTAssertTrue(original.isCurrent, "Retention must preserve admitted writer currency")
        let outcome = AgentRunStartOutcomeRecorder()
        _ = try await host.scope.startup.start(
            session: f.session, initialMessage: "Run before retirement", startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: host.makeStartupEnvironment(resources: resources)
        )
        XCTAssertTrue(outcome.outcome.didStart)
        try await routeScriptedHostProvider(f.session)
        await f.session.agentTask?.value
        XCTAssertEqual(provider.promptedMessages.count, 1)
        let controller = try XCTUnwrap(f.session.acpController)
        // The installed controller is legitimately closed. A transport read is not an idle
        // witness; the host must join this exact controller's positive shutdown completion.
        await controller.shutdown()
        let drain = host.beginRetirement()
        XCTAssertFalse(host.route.isClosing, "Fencing admission does not acknowledge resource release")
        drain.attemptRecovery()
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(f.session.acpController === controller, "Drain must not erase controller identity to pass its fence")
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertTrue(host.route.isClosing)
        XCTAssertFalse(f.session.isDirty, "Release requires the actual configured final save")
        XCTAssertFalse(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host }, "Only full drain/resource acknowledgement releases activation retention")
    }

    func testHostWorktreeContinuationCapturesCanonicalRequestWithoutJoiningItsProducer() async throws {
        for change in ["none", "stop", "carrier", "writer"] {
            let (host, f, _, provider, _, _, authority) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true
            )
            let launcher = try XCTUnwrap(host.scope.worktrees.terminalContinuationLauncher)
            let command = try host.scope.admit(session: f.session)
            let stop = AgentRunStartStopFence(session: f.session)
            switch change {
            case "stop": f.session.stopState.invalidateScheduledStarts()
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
            case "carrier":
                let captured = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
                let snapshot = try XCTUnwrap(captured)
                var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == f.session.tabID }))
                workspace.composeTabs[index].activeAgentSessionID = UUID()
                let result = try await authority.replaceWorkingFailClosed(
                    workspace, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
                )
                XCTAssertEqual(result.disposition, .applied)
            default: break
            }
            host.scope.worktrees.beginPendingOperation()
            let returned = expectation(description: "launcher returns before its worktree producer exits: \(change)")
            let outcome = AgentRunStartOutcomeRecorder()
            let pending = Task {
                await launcher(command, "Canonical relocation continuation", .init(stopFence: stop), outcome)
                returned.fulfill()
            }
            await fulfillment(of: [returned], timeout: 3)
            host.scope.worktrees.endPendingOperation()
            await pending.value
            if change == "none" { try await routeScriptedHostProvider(f.session) }
            await f.session.agentTask?.value
            XCTAssertEqual(outcome.outcome.didStart, change == "none", change)
            XCTAssertEqual(provider.promptedMessages.count, change == "none" ? 1 : 0, change)
            if change == "none" {
                let first = try XCTUnwrap(provider.promptedMessages.first)
                XCTAssertTrue(first.userMessage.contains("Exact canonical prompt"))
                XCTAssertFalse(first.userMessage.contains("Unrelated tab prompt"))
            }
        }
    }

    func testProviderPolicyRoutesOnlyTheCanonicalHostCarrierWithoutPresentation() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, registersProviderRoute: true
        )
        let session = f.session
        let route = host.route
        let runID = try XCTUnwrap(session.runID)
        let network = ServerNetworkManager.shared
        let clientName = "canonical-provider-route-\(UUID())"
        route.installProviderContextSource { _, _ in
            XCTFail("The bootstrap receipt must never consult the physical route's default source")
            return nil
        }
        let originatingContextSource = host.originatingContextSource
        let initialSnapshot = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let initial = try XCTUnwrap(initialSnapshot)
        var initialWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: initial.document.documentBytes)
        let firstIndex = try XCTUnwrap(initialWorkspace.composeTabs.firstIndex { $0.id == session.tabID })
        let secondIndex = try XCTUnwrap(initialWorkspace.composeTabs.firstIndex { $0.id != session.tabID })
        let secondID = UUID()
        initialWorkspace.composeTabs[firstIndex].selection = .init(selectedPaths: ["First.swift"])
        initialWorkspace.composeTabs[secondIndex].selection = .init(selectedPaths: ["Second.swift"])
        initialWorkspace.composeTabs[secondIndex].activeAgentSessionID = secondID
        let prepared = try await authority.replaceWorkingFailClosed(
            initialWorkspace, fileURL: initial.document.fileURL, expectedWorkspaceRevision: initial.revisions.workingRevision
        )
        XCTAssertEqual(prepared.disposition, .applied)
        let secondTabID = initialWorkspace.composeTabs[secondIndex].id
        let second = host.scope.makeSession(tabID: secondTabID)
        second.installPersistentSessionBinding(.init(tabID: secondTabID, sessionID: secondID, workspaceID: f.endpoint.workspaceID))
        second.hasLoadedPersistedState = true
        second.recordRestorationAuthoritative(.persistedPayloadApplied)
        let secondRunID = UUID()
        second.installRunID(secondRunID)
        second.beginRunAttempt(source: "provider.route.other")
        func worktree(_ name: String) -> AgentSessionWorktreeBinding {
            .init(
                id: name,
                repositoryID: "route-fixture",
                repoKey: "root",
                logicalRootPath: "/workspace",
                worktreeID: name,
                worktreeRootPath: "/workspace-\(name)",
                source: "test"
            )
        }
        session.worktreeBindings = [worktree("first")]
        second.worktreeBindings = [worktree("second")]
        host.scope.replaceSessions([session.tabID: session, secondTabID: second])
        let secondPolicy = await network.installClientConnectionPolicy(
            for: clientName, windowID: host.routeID, restrictedTools: [], runID: secondRunID,
            purpose: .agentModeRun, routingOwner: route, originatingContextSource: originatingContextSource
        )
        let secondReceipt = try XCTUnwrap(secondPolicy)
        addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: secondReceipt) }
        let secondConnection = UUID()
        let secondInstallation = await route.installPendingPolicy(secondReceipt, connectionID: secondConnection, clientName: clientName, tabID: nil)
        let secondToken = try XCTUnwrap(secondInstallation?.token)
        let secondCommit = await route.canCommitPendingPolicy(secondReceipt, token: secondToken)
        XCTAssertTrue(secondCommit)
        let secondContext = try XCTUnwrap(route.runRouteBindings.tabContextByConnectionID[secondConnection])
        XCTAssertEqual(secondContext.tabID, secondTabID)
        XCTAssertEqual(secondContext.activeAgentSessionID, secondID)
        XCTAssertEqual(secondContext.selection.selectedPaths, ["Second.swift"])
        XCTAssertEqual(secondContext.worktreeBindings.map(\.worktreeID), ["second"])
        func installPolicy() async -> MCPRunRoutingCleanupReceipt? {
            await network.installClientConnectionPolicy(
                for: clientName, windowID: host.routeID, restrictedTools: [],
                runID: runID, purpose: .agentModeRun, routingOwner: route,
                originatingContextSource: originatingContextSource
            )
        }
        let withoutAttempt = await installPolicy()
        XCTAssertNil(withoutAttempt, "A run identifier alone confers no provider authority")
        session.beginRunAttempt(source: "provider.route.initial")
        let originalValue = await installPolicy()
        let original = try XCTUnwrap(originalValue)
        addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: original) }

        session.beginRunAttempt(source: "provider.route.successor")
        let stale = await route.installPendingPolicy(original, connectionID: UUID(), clientName: clientName, tabID: session.tabID)
        XCTAssertNil(stale, "An older policy cannot reacquire the successor attempt under the same run ID")
        let issued = await installPolicy()
        let receipt = try XCTUnwrap(issued)
        addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: receipt) }
        let wrongConnection = UUID()
        let wrong = await route.installPendingPolicy(receipt, connectionID: wrongConnection, clientName: clientName, tabID: UUID())
        XCTAssertNil(wrong)
        XCTAssertNil(route.runRouteBindings.connectionID(forRunID: runID))

        let connection = UUID()
        let installation = await route.installPendingPolicy(receipt, connectionID: connection, clientName: clientName, tabID: nil)
        let installed = try XCTUnwrap(installation)
        XCTAssertEqual(installed.tabID, session.tabID)
        XCTAssertEqual(installed.workspaceID, f.endpoint.workspaceID)
        let bound = try XCTUnwrap(route.runRouteBindings.tabContextByConnectionID[connection])
        XCTAssertEqual(bound.routeOwnerIdentity, ObjectIdentifier(route))
        XCTAssertEqual(bound.promptText, "Exact canonical prompt")
        XCTAssertEqual(bound.activeAgentSessionID, f.endpoint.sessionID)
        XCTAssertEqual(bound.selection.selectedPaths, ["First.swift"])
        XCTAssertEqual(bound.worktreeBindings.map(\.worktreeID), ["first"])
        let canCommit = await route.canCommitPendingPolicy(receipt, token: installed.token)
        XCTAssertTrue(canCommit)
        let coordinator = try XCTUnwrap(route.coordinator)
        let routing = await coordinator.snapshot()
        let registration = try XCTUnwrap(routing.connections.first { $0.registration.connectionID == connection }?.registration)
        let routed = try await coordinator.resolveReadContext(connection: registration)
        XCTAssertEqual(routed.context, DomainContextIdentity(workspaceID: f.endpoint.workspaceID, contextID: session.tabID))
        XCTAssertEqual(routed.bindingKind, .runScoped(runID: runID))

        let staleRollback = route.rollbackPendingPolicy(original, token: installed.token, clientName: clientName)
        XCTAssertEqual(staleRollback, .supersededBySameConnection)
        await network.cleanupRunRoutingState(ownedBy: original)
        XCTAssertEqual(route.runRouteBindings.connectionID(forRunID: runID), connection)
        XCTAssertEqual(route.runRouteBindings.connectionID(forRunID: secondRunID), secondConnection)
        let otherRegistration = try XCTUnwrap(routing.connections.first { $0.registration.connectionID == secondConnection }?.registration)
        let otherContext = try await coordinator.resolveReadContext(connection: otherRegistration)
        XCTAssertEqual(otherContext.context, DomainContextIdentity(workspaceID: f.endpoint.workspaceID, contextID: secondTabID))
        XCTAssertEqual(otherContext.bindingKind, .runScoped(runID: secondRunID))

        let current = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let snapshot = try XCTUnwrap(current)
        var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let carrier = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == session.tabID }))
        workspace.composeTabs[carrier].activeAgentSessionID = UUID()
        let result = try await authority.replaceWorkingFailClosed(
            workspace, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertEqual(result.disposition, .applied)
        let canCommitAfterReplacement = await route.canCommitPendingPolicy(receipt, token: installed.token)
        XCTAssertFalse(canCommitAfterReplacement)
        XCTAssertEqual(route.rollbackPendingPolicy(receipt, token: installed.token, clientName: nil), .restored)
        XCTAssertNil(route.runRouteBindings.tabContextByConnectionID[connection])
        XCTAssertNil(route.runRouteBindings.connectionID(forRunID: runID))
        let replacement = await route.installPendingPolicy(receipt, connectionID: UUID(), clientName: clientName, tabID: session.tabID)
        XCTAssertNil(replacement)
        await network.cleanupRunRoutingState(ownedBy: receipt)
        let stillAdmitted = await route.canCommitPendingPolicy(secondReceipt, token: secondToken)
        XCTAssertTrue(stillAdmitted)
        XCTAssertEqual(route.runRouteBindings.connectionID(forRunID: secondRunID), secondConnection)
    }

    func testHostInputAndProviderStartupUseCanonicalCarrierAcrossReadOverlay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderInput-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let selected = root.appendingPathComponent("canonical.txt")
        let other = root.appendingPathComponent("overlay.txt")
        for file in [selected, other] {
            try file.lastPathComponent.write(to: file, atomically: true, encoding: .utf8)
        }
        let (host, f, _, provider, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true, selectedFile: selected
        )
        let command = try host.scope.admit(session: f.session)
        let snapshot = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let canonical = try XCTUnwrap(snapshot)
        var overlay = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
        let index = try XCTUnwrap(overlay.composeTabs.firstIndex { $0.id == f.session.tabID })
        overlay.composeTabs[index].promptText = "Transient overlay prompt"
        overlay.composeTabs[index].selection = .init(selectedPaths: [other.path])
        let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(overlay), fileURL: canonical.document.fileURL)
        _ = await authority.store.registerReadDocument(document)

        let captured = try await f.runtime.commands.initialThreadInput(f.session, command)
        let input = try XCTUnwrap(captured)
        XCTAssertEqual(input.promptText, "Exact canonical prompt")
        XCTAssertEqual(input.selection.selectedPaths, [selected.path])

        let start = AgentRunStartOutcomeRecorder()
        _ = await host.startCanonicalRequest(command: command, message: "Start", options: .init(), outcome: start)
        XCTAssertTrue(start.outcome.didStart)
        try await routeScriptedHostProvider(f.session)
        await f.session.agentTask?.value
        let message = try XCTUnwrap(provider.promptedMessages.first?.userMessage)
        XCTAssertTrue(message.contains("Exact canonical prompt"))
        XCTAssertFalse(message.contains("Transient overlay prompt"))
        XCTAssertTrue(message.contains("canonical.txt *"), message)
        XCTAssertFalse(message.contains("overlay.txt *"), message)
    }

    func testHostInputCompositionRetainsCanonicalCaptureWithoutPresenterOrWriterRenewal() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
        )
        XCTAssertTrue(host.scope.linkExecution === f.runtime)
        let command = try host.scope.admit(session: f.session)
        let firstValue = try await f.runtime.commands.initialThreadInput(f.session, command)
        let first = try XCTUnwrap(firstValue)
        XCTAssertEqual(first.promptText, "Exact canonical prompt")
        XCTAssertEqual(first.workspace.workspacePaths, [])
        let initiallyCurrent = await first.workspace.validate()
        XCTAssertTrue(initiallyCurrent)
        do {
            _ = try await f.runtime.commands.initialThreadInput(f.session, nil)
            XCTFail("Canonical input must not elect a writer for a missing command")
        } catch {}

        let beforeValue = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let before = try XCTUnwrap(beforeValue)
        var document = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
        let index = try XCTUnwrap(document.composeTabs.firstIndex { $0.id == f.session.tabID })
        document.composeTabs[index].promptText = "New canonical request"
        let changed = try await authority.replaceWorkingFailClosed(
            document, fileURL: before.document.fileURL, expectedWorkspaceRevision: before.revisions.workingRevision
        )
        XCTAssertTrue(changed.disposition == .applied || changed.disposition == .unchanged || changed.disposition == .deduplicated)
        XCTAssertTrue(command.isCurrent, "Writer currency is distinct from captured context currency")
        let oldCurrent = await first.workspace.validate()
        XCTAssertFalse(oldCurrent)
        let secondValue = try await f.runtime.commands.initialThreadInput(f.session, command)
        let second = try XCTUnwrap(secondValue)
        XCTAssertEqual(second.promptText, "New canonical request")
        let oldAfterNewRead = await first.workspace.validate()
        XCTAssertFalse(oldAfterNewRead, "Reading a successor document cannot renew the first rendered input")

        host.scope.replaceSessions([:])
        host.scope.replaceSessions([f.session.tabID: f.session])
        do {
            _ = try await f.runtime.commands.inputWorkspace(f.session, command)
            XCTFail("Same-object writer reacquisition must not replace the supplied command")
        } catch {}
        XCTAssertFalse(second.workspace.isCurrent())
        XCTAssertTrue(try host.scope.admit(session: f.session).isCurrent)
    }

    func testHostInputAcceptsOriginalCreationCommandWithoutAuthorizingStartup() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
        )
        let allocation = AgentSessionCreationClaim(workspaceID: f.endpoint.workspaceID)
        f.session.beginPersistentBindingTransition()
        f.session.installPersistentSessionBinding(.init(
            tabID: f.session.tabID, sessionID: allocation.sessionID, workspaceID: f.endpoint.workspaceID
        ))
        let creation = try XCTUnwrap(f.session.acceptFreshCreation(allocation, workspaceID: f.endpoint.workspaceID))
        let command = try host.scope.admit(session: f.session, requirement: .creation(creation))
        let snapshotValue = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let snapshot = try XCTUnwrap(snapshotValue)
        var document = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let index = try XCTUnwrap(document.composeTabs.firstIndex { $0.id == f.session.tabID })
        document.composeTabs[index].activeAgentSessionID = allocation.sessionID
        let publication = try await authority.replaceWorkingFailClosed(
            document, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertTrue(publication.disposition == .applied || publication.disposition == .unchanged || publication.disposition == .deduplicated)
        let inputValue = try await f.runtime.commands.initialThreadInput(f.session, command)
        let input = try XCTUnwrap(inputValue)
        XCTAssertEqual(input.promptText, "Exact canonical prompt")
        let valid = await input.workspace.validate()
        XCTAssertTrue(valid)
        XCTAssertFalse(f.session.permitsBoundOperationAndSave, "Carrier publication is not a required-save acknowledgement")
        XCTAssertThrowsError(try host.scope.admit(session: f.session))
        do {
            _ = try await host.captureStartupResources(for: command)
            XCTFail("Creation input capture must not manufacture restored provider-start authority")
        } catch {}
    }

    func testHostLaunchInputRetainsExactRequestAndRejectsReacquiredWriter() async throws {
        let (host, f, resources, _, _, _, _) = try await hostStartupFixture()
        let command = try host.scope.admit(session: f.session)
        let captured = try await resources.captureProviderLaunchInput(for: command)
        XCTAssertEqual(try captured.codexWorkspacePaths(for: f.session), .uniform(nil))
        XCTAssertNil(try captured.claudeWorkspacePath(for: f.session), "A canonical nil path remains nil, not a later visible workspace fallback")

        let gate = AutoWakeCatalogAuthorityGate()
        resources.test_beforeValidation = { _ = await gate.requirement() }
        let pending = Task { try await resources.captureProviderLaunchInput(for: command) }
        await gate.waitUntilEntered()
        host.scope.replaceSessions([:])
        host.scope.replaceSessions([f.session.tabID: f.session])
        await gate.open()
        do {
            _ = try await pending.value
            XCTFail("Capture must not adopt a successor writer for the same session object")
        } catch {}
        XCTAssertFalse(captured.isCurrent(for: f.session))
        XCTAssertThrowsError(try captured.codexWorkspacePaths(for: f.session))
        XCTAssertThrowsError(try captured.claudeWorkspacePath(for: f.session))
        XCTAssertTrue(try host.scope.admit(session: f.session).isCurrent, "Only a new explicit request may use the reacquired writer")
    }

    func testHostFreshCreationKeepsOriginAcrossCanonicalCarrierAndRequiredSave() async throws {
        for change in ["none", "rebase", "stop", "withdraw", "writer", "activation", "saveStop"] {
            let gate = AutoWakeCatalogAuthorityGate()
            let (host, f, _, _, activations, _, originalAuthority) = try await hostStartupFixture(
                canonicalWorkspace: true, commandWillExecute: { _ in
                    if change != "saveStop" { _ = await gate.requirement() }
                }
            )
            let session = f.session
            session.installPersistentSessionBinding(nil)
            if let runID = session.runID { session.clearRunID(ifCurrent: runID) }
            let target = AgentComposerSubmitTarget(
                tabID: session.tabID, route: .createAgentSessionFromSourceTab,
                expectedSourceTabSessionIdentity: ObjectIdentifier(session), expectedSourceAgentSessionID: nil,
                expectedPersistentBindingIdentity: nil, expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
                expectedRunState: .idle, expectedRunID: nil, expectedRunAttemptID: nil,
                expectedSubmissionToken: session.composerSubmissionToken, expectedInitialStartLocation: .local
            )
            guard case let .claimed(submission) = host.scope.submissions.claim(.init(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "new instruction"
            ), publishesPresentation: false) else { return XCTFail("Expected existing local creation claim") }
            defer { _ = host.scope.submissions.release(submission) }
            XCTAssertNotNil(session.composerStartCancellation, "Pending-start Stop precedes canonical publication")
            var writes = 0
            let originalSaver = host.scope.persistence.saver
            host.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                let saved = try await originalSaver(payload, workspace, count)
                if change == "saveStop" { _ = await gate.requirement() }
                return saved
            }
            let draft: ComposeTabState?
            if change == "rebase" {
                let captured = await originalAuthority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
                let original = try XCTUnwrap(captured)
                let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: original.document.documentBytes)
                draft = try XCTUnwrap(workspace.composeTabs.first { $0.id == session.tabID })
                session.initializeUnboundConversation(isForegroundDraft: true)
            } else {
                draft = nil
            }
            let pending = Task { try await host.prepareFreshCreation(submission: submission, draftCarrier: draft) }
            await gate.waitUntilEntered()
            let createdID = try XCTUnwrap(session.activeAgentSessionID)
            switch change {
            case "stop", "saveStop": session.stopState.invalidateScheduledStarts()
            case "withdraw":
                host.scope.submissions.captureSubmittedDraft(submission)
                XCTAssertTrue(submission.cancellation.withdraw(on: session))
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([session.tabID: session])
            case "activation": activations.receiveWorkspaceSwitchNotification(host.scope.persistence.composition?.workspace() as? WorkspaceModel)
            case "rebase":
                var peer = originalAuthority
                peer.commandWillExecuteForTesting = nil
                let captured = await peer.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
                let original = try XCTUnwrap(captured)
                var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: original.document.documentBytes)
                let unrelated = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id != session.tabID })
                workspace.composeTabs[unrelated].promptText = "Other chat saved while first Send was pending"
                let updated = try await peer.replaceWorkingFailClosed(
                    workspace, fileURL: original.document.fileURL, expectedWorkspaceRevision: original.revisions.workingRevision
                )
                XCTAssertEqual(updated.disposition, .applied)
            default: break
            }
            await gate.open()
            let shouldAdmitStart = ["none", "rebase"].contains(change)
            do {
                let prepared = try await pending.value
                let restored = prepared.command
                XCTAssertTrue(shouldAdmitStart, change)
                XCTAssertTrue(prepared.stopFence.permitsStart(of: session))
                XCTAssertTrue(restored.isCurrent)
                XCTAssertEqual(restored.writer.identity.sessionID, createdID)
                let resources = try await host.captureStartupResources(for: restored)
                XCTAssertEqual(resources.origin.identity, restored.identity)
                XCTAssertTrue(resources.isCurrent)
                _ = try host.makeStartupEnvironment(resources: resources)
            } catch {
                XCTAssertFalse(shouldAdmitStart, "Current creation must return the actual durable writer: \(error)")
            }
            let capturedSnapshot = await originalAuthority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
            let snapshot = try XCTUnwrap(capturedSnapshot)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            XCTAssertEqual(
                workspace.composeTabs.first(where: { $0.id == session.tabID })?.activeAgentSessionID,
                createdID,
                "The submitted carrier CAS is not rolled back or replayed after invalidation"
            )
            let saved = shouldAdmitStart || ["withdraw", "saveStop"].contains(change)
            XCTAssertEqual(writes, saved ? 1 : 0, change)
            XCTAssertEqual(session.permitsBoundOperationAndSave, saved, change)
            XCTAssertNil(session.activeRunOwnership, "Carrier and save receipts never launch a provider")
            if change == "withdraw" { XCTAssertEqual(session.draftText, "new instruction") }
            if change == "rebase" {
                XCTAssertEqual(
                    workspace.composeTabs.first { $0.id != session.tabID }?.promptText,
                    "Other chat saved while first Send was pending"
                )
            }
            if change == "none" {
                var displaced = workspace
                let index = try XCTUnwrap(displaced.composeTabs.firstIndex(where: { $0.id == session.tabID }))
                displaced.composeTabs[index].activeAgentSessionID = UUID()
                let changed = try await originalAuthority.replaceWorkingFailClosed(
                    displaced, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
                )
                XCTAssertTrue(changed.disposition == .applied || changed.disposition == .unchanged || changed.disposition == .deduplicated)
                do {
                    _ = try await host.captureStartupResources(for: host.scope.admit(session: session))
                    XCTFail("A current writer must not consume a successor carrier's context")
                } catch {}
                XCTAssertTrue(host.scope.submissions.release(submission))
                let drain = host.beginRetirement(adapters: .live(
                    managedInput: .messageInput(f.scope), selfCompact: .selfCompact(f.runtime), finishProvider: { _ in }
                ))
                drain.attemptRecovery()
                let outcome = await drain.wait(until: .now.advanced(by: .seconds(2)))
                XCTAssertEqual(outcome, .released)
                XCTAssertTrue(host.workspaceActivation?.isReleased == true)
                XCTAssertTrue(host.route.isClosing)
            }
        }
    }

    func testRestoredWorktreeAdmissionUsesExactCanonicalHostWithoutPresenter() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true
        )
        host.scope.worktrees.captureResources = { _ in
            XCTFail("The canonical writer must not consult a presenting worktree adapter")
            return nil
        }
        let command = try host.scope.admit(session: f.session)
        let captured = MCPWorktreeToolProvider.ExecutionAdmission(command)
        let admission = try await captured.resolve()
        XCTAssertEqual(admission.command.identity, command.identity)
        try admission.requireCurrent()

        let current = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let snapshot = try XCTUnwrap(current)
        var changed = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        var overlayWorkspace = changed
        overlayWorkspace.customStoragePath = snapshot.document.fileURL.deletingLastPathComponent()
            .appendingPathComponent("routing-only-storage")
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlayWorkspace), fileURL: snapshot.document.fileURL
        )
        _ = await authority.store.registerReadDocument(overlayDocument)
        let overlayAdmission = try await captured.resolve()
        XCTAssertEqual(overlayAdmission.resources.storageDirectory, changed.customStoragePath)
        let validatePlacement = try XCTUnwrap(admission.resources.validatePlacement)
        try await validatePlacement()

        let index = try XCTUnwrap(changed.composeTabs.firstIndex(where: { $0.id == f.session.tabID }))
        changed.composeTabs[index].promptText = "Unrelated to execution placement"
        let result = try await authority.replaceWorkingFailClosed(
            changed, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertEqual(result.disposition, .applied)
        try await validatePlacement()
        let afterPromptEdit = try await captured.resolve()
        XCTAssertEqual(afterPromptEdit.command.identity, command.identity)

        let latest = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let edited = try XCTUnwrap(latest)
        changed.composeTabs[index].activeAgentSessionID = UUID()
        do {
            try await MCPWorktreeToolProvider.commitAfterBindingAuthorization(
                validatePlacement: validatePlacement,
                revalidateAuthority: {
                    let displaced = try await authority.replaceWorkingFailClosed(
                        changed, fileURL: edited.document.fileURL, expectedWorkspaceRevision: edited.revisions.workingRevision
                    )
                    XCTAssertEqual(displaced.disposition, .applied)
                    XCTAssertTrue(command.isCurrent, "The old writer can still exist while canonical placement changes")
                },
                commit: { XCTFail("A captured worktree operation must not commit against a successor carrier") }
            )
            XCTFail("Expected placement to be refused before effects")
        } catch let refusal as DomainMutationRefusedBeforeEffects {
            guard case AgentSessionWorktreeRuntime.TransitionError.stale = refusal.underlying else {
                return XCTFail("Expected placement to be stale after authorization suspended: \(refusal.underlying)")
            }
        }
        do {
            _ = try await captured.resolve()
            XCTFail("An MCP admission captured before authorization must not follow a successor carrier")
        } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}
        XCTAssertTrue(f.session.worktreeBindings.isEmpty)
    }

    func testHostStartupRevalidatesAsyncResourceAdmissionAndContinuationStop() async throws {
        for (change, heldAdmission) in [("context", 1), ("context", 2), ("activation", 2), ("writer", 2), ("worktree", 2), ("stop", 2), ("cancel", 2), ("continuationStop", 2)] {
            let (host, f, resources, provider, activations, changeContext, _) = try await hostStartupFixture()
            let gate = AutoWakeCatalogAuthorityGate()
            var admissions = 0
            resources.test_beforeValidation = {
                admissions += 1
                if admissions == heldAdmission { _ = await gate.requirement() }
            }
            let environment = try host.makeStartupEnvironment(resources: resources)
            let launch = try host.makeStartupLaunch(resources: resources)
            let task = Task {
                if change == "continuationStop" {
                    await host.scope.continuation.startFollowUp(session: f.session, instruction: .providerOnly("Held continuation"), launch: launch)
                } else {
                    _ = await host.scope.startup.start(
                        session: f.session, initialMessage: "Held startup",
                        claudeCoordinator: host.claudeCoordinator, links: f.runtime, environment: environment
                    )
                }
            }
            await gate.waitUntilEntered()
            switch change {
            case "activation": activations.receiveWorkspaceSwitchNotification(f.scope.persistence.composition?.workspace() as? WorkspaceModel)
            case "context": try await changeContext()
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
            case "worktree":
                f.session.worktreeBindings = [.init(
                    id: "primary", repositoryID: "repo", repoKey: "repo", logicalRootPath: "/tmp/host-logical",
                    logicalRootName: "Project", worktreeID: "replacement", worktreeRootPath: "/tmp/host-replacement", source: "test"
                )]
            case "cancel": task.cancel()
            default: f.session.stopState.invalidateScheduledStarts()
            }
            await gate.open()
            await task.value
            XCTAssertEqual(admissions, heldAdmission, change)
            XCTAssertEqual(provider.supportCallCount, 0, change)
            XCTAssertTrue(provider.promptedMessages.isEmpty, change)
            XCTAssertNil(f.session.activeRunOwnership, change)
        }
    }

    /// The scripted ACP process does not connect an MCP client. Signal only the registration
    /// actually retained by its original controller; never notify an unqualified run ID or elect
    /// a replacement waiter. Startup, policy installation and provider dispatch remain real.
    @discardableResult
    private func routeScriptedHostProvider(_ session: AgentTabSession) async throws -> MCPRunRoutingCleanupReceipt {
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
    private func hostStartupFixture(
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

    private struct Fixture {
        let scope: AgentSessionRuntimeStore.Scope
        let session: AgentTabSession
        let runtime: AgentSessionLinkExecutionRuntime
        let endpoint: DomainAgentSessionLinkEndpointIdentity
    }

    /// Exact value-only placement for these runtime tests. A start witness is supplied only by
    /// tests exercising dispatch; none delegates through a window, workspace VM or agent VM.
    private func fixture(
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
        let runtime = scope.linkExecution ?? scope.makeLinkExecution(routeID: endpoint.windowID, commands: .init(
            isAvailable: isAvailable,
            modelAvailability: { .init() },
            workspaceID: { _ in workspaceID },
            input: scope.providerInput(skillCatalog: AgentSkillCatalog(), perfRecorder: NoopAgentModePerfRecorder()),
            workspacePaths: { [] }, inputWorkspace: { _, _ in nil },
            initialThreadInput: { session, _ in try await initialThreadInput(session) },
            modelDisplayName: { $0.selectedModelRaw },
            start: { command, text, _, _, outcome, _ in
                XCTAssertTrue(command.isCurrent)
                if let start { await start(command.writer.session, text, outcome) }
                else { XCTFail("This fixture must never launch a provider") }
                return nil
            }
        ), diagnostics: NoopAgentSessionLinkCatalogEventSink())
        runtime.test_endpointRead = onEndpointRead
        if let workspace {
            scope.persistence.composition = .init(
                workspace: { workspace }, workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { _ in "Runtime send" }, isSuppressed: { false }, bypassesSuppression: { false },
                isPreparedSavedHost: { true }, saveAdmission: { _ in nil },
                creationIsCurrent: { $0.session.creationHandleIsCurrent($0) },
                admitBinding: { $0.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
            )
        }
        return Fixture(scope: scope, session: session, runtime: runtime, endpoint: endpoint)
    }

    func testPausedPeriodicPreparationCannotCancelSuccessorOnLateRefusal() async throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let successorID = UUID()
        let f = try fixture(initialThreadInput: { session in
            let original = try XCTUnwrap(session.oversight.pendingAutoWake)
            settings.setAutomaticWakesPaused(true, commit: false)
            XCTAssertNil(session.oversight.pendingAutoWake)
            settings.setAutomaticWakesPaused(false, commit: false)
            session.oversight.pendingAutoWake = .init(
                wakeID: successorID, observerEndpoint: original.observerEndpoint,
                queueEpoch: nil, queueRevision: 0, wakeFingerprint: nil, admissionBasis: .manual,
                attemptedFingerprint: nil, physicalOutcome: .notAttempted, phase: .preparingDispatch, task: nil
            )
            return nil
        })
        f.session.pendingHandoff = .init(payload: "carrier", createdAt: Date(), providerSwitchDelivery: .ready)
        let original = AgentSessionLinkAutoWakeAttempt(
            wakeID: UUID(), observerEndpoint: f.endpoint, queueEpoch: nil, queueRevision: 0,
            wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .scheduled, task: nil
        )
        f.session.oversight.pendingAutoWake = original
        await f.runtime.agentSessionLinkRunPeriodicAttempt(original, session: f.session)
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.wakeID, successorID)
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
    }

    private func candidate(_ f: Fixture) -> AgentSessionLinkEndpointCandidate {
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

    private func request(_ f: Fixture) -> AgentSessionLinkSendRequest {
        .init(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: f.endpoint,
            observerDisplayName: "Sender",
            message: "An attributed durable instruction",
            workflow: nil
        )
    }

    func testWindowFreeSendPersistsBeforeStartAndRetainsDeliveryWhenStopWinsAfterWrite() async throws {
        for stopAfterWrite in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9Send-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let workspace = WorkspaceModel(name: "Runtime send", repoPaths: [], customStoragePath: root)
            var starts = 0
            let f = try fixture(workspace: workspace, start: { session, text, outcome in
                let saved = try? await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
                XCTAssertEqual(saved?.effectiveItemCount, 1, "A real durable row must precede provider dispatch")
                XCTAssertTrue(text.contains("An attributed durable instruction"))
                starts += 1
                outcome?.recordAccepted()
            })
            let session = f.session
            f.scope.persistence.saver = { payload, workspace, count in
                let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                if stopAfterWrite { session.stopState.invalidateScheduledStarts() }
                return url
            }
            let result = await f.runtime.agentSessionLinkPerformSend(to: candidate(f), request: request(f), liveness: {
                .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }, commitAuthorization: { .committed })
            guard case let .delivered(delivery) = result else { return XCTFail("Durable acceptance must survive a later dispatch refusal: \(result)") }
            XCTAssertEqual(delivery.deliveryState, stopAfterWrite ? .persisted : .runStarted)
            XCTAssertEqual(starts, stopAfterWrite ? 0 : 1)
            XCTAssertEqual(f.session.items.count, 1)
            XCTAssertEqual(f.session.items.first?.dispatchedProviderText == nil, stopAfterWrite)
            XCTAssertNil(f.session.activeComposerSubmitAttempt)
            XCTAssertNil(f.scope.persistence.presentation)
            f.session.saveDebounceTask?.cancel()
            try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: workspace.id).get()
        }
    }

    func testWindowFreeClaudeWakeCompactionReservesOnceWithoutPayingTheWake() async throws {
        for behavior in ["verified", "unverified", "stop", "automatic"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeWakeCompact-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let workspace = WorkspaceModel(name: "Claude wake maintenance", repoPaths: [], customStoragePath: root)
            let conversation = "monitor-native-session"
            var starts: [String] = []
            let f = try fixture(workspace: workspace, start: { session, text, outcome in
                starts.append(text)
                let saved = try? await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
                XCTAssertEqual(saved?.claudeWakeCompactionSpentConversation, conversation)
                XCTAssertEqual(saved?.effectiveItemCount, 0, "Maintenance must not record a user turn or a delivered lane update")
                outcome?.recordAccepted()
                outcome?.claudeWakeCompactionTask = Task { @MainActor [weak outcome] in
                    await Task.yield()
                    XCTAssertNotNil(session.activeComposerSubmitAttempt, "Start acceptance cannot release the native producer's composer claim")
                    outcome?.claudeWakeCompactionVerified = behavior == "verified"
                    session.invalidateClaudeWakeUsage()
                }
            })
            let session = f.session
            session.selectedAgent = .claudeCode
            session.providerSessionID = conversation
            session.claudeController = MonitorFakeNativeController()
            session.runState = .completed
            _ = f.scope.usage.ingestNonCodexUsageReport(
                promptTokens: nil, completionTokens: nil, contextUsedTokens: 850_000,
                modelContextWindow: 900_000, session: session
            )
            let lane = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
            f.scope.persistence.saver = { payload, workspace, count in
                let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                if behavior == "stop" { session.stopState.invalidateScheduledStarts() }
                return url
            }
            if behavior == "automatic" {
                f.runtime.agentSessionLinkPublishPromptInventory(
                    AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1, targetCount: 1),
                    to: f.endpoint
                )
                session.oversight.autoWakeOnUpdates = true
                f.runtime.agentSessionLinkPublishPassiveStatusNotices(lane, to: f.endpoint)
                let task = try XCTUnwrap(session.oversight.pendingAutoWake?.task)
                await task.value
                // The automatic producer must survive acquiring its own composer
                // claim. An unverified compact then withholds the user turn.
                let replacement = session.oversight.pendingAutoWake?.task
                replacement?.cancel()
                await replacement?.value
                XCTAssertNil(replacement)
                XCTAssertEqual(starts, ["/compact"])
                XCTAssertNil(session.activeComposerSubmitAttempt)
                session.saveDebounceTask?.cancel()
                continue
            }
            f.runtime.agentSessionLinkPublishPassiveStatusNotices(lane, to: f.endpoint)
            session.oversight.autoWakeOnUpdates = true
            let attempt = AgentSessionLinkAutoWakeAttempt(
                wakeID: UUID(), observerEndpoint: f.endpoint, queueEpoch: lane.queueEpoch,
                queueRevision: lane.queueRevision, wakeFingerprint: lane.wakeEligibilityFingerprint,
                admissionBasis: .routineStatusOrOverflow, attemptedFingerprint: nil,
                physicalOutcome: .notAttempted, phase: .scheduled, task: nil
            )
            session.oversight.pendingAutoWake = attempt
            let before = f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]
            let result = await f.runtime.agentSessionLinkPrepareClaudeWake(attempt, session: session)
            switch (behavior, result) {
            case ("verified", .recheckAfterCompaction), ("unverified", .withholdWake), ("stop", .withholdWake): break
            default: XCTFail("Unexpected maintenance disposition for \(behavior)")
            }
            XCTAssertEqual(starts, behavior == "stop" ? [] : ["/compact"])
            XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], before)
            XCTAssertEqual(session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
            XCTAssertTrue(session.items.isEmpty)
            XCTAssertNil(session.activeComposerSubmitAttempt)
            _ = f.scope.usage.ingestNonCodexUsageReport(
                promptTokens: nil, completionTokens: nil, contextUsedTokens: 890_000,
                modelContextWindow: 900_000, session: session
            )
            if case .unchanged = await f.runtime.agentSessionLinkPrepareClaudeWake(attempt, session: session) {} else {
                XCTFail("Another high reading must not mint another command")
            }
            XCTAssertEqual(starts.count, behavior == "stop" ? 0 : 1)
            session.saveDebounceTask?.cancel()
        }
    }

    func testWindowFreePartialSendWriteRequiresDurableCompensationAndRestoresAnchors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9SendRollback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceModel(name: "Runtime rollback", repoPaths: [], customStoragePath: root)
        let f = try fixture(workspace: workspace)
        var writes = 0
        f.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            if writes == 1 { throw NSError(domain: "M9AfterDisk", code: 1) }
            return url
        }
        let result = await f.runtime.agentSessionLinkPerformSend(to: candidate(f), request: request(f), liveness: {
            .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
        }, commitAuthorization: { .committed })
        guard case .blocked(.persistenceFailed) = result else { return XCTFail("A confirmed compensating write, not the first error, proves refusal: \(result)") }
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(f.session.items.isEmpty)
        XCTAssertTrue(f.session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertNil(f.session.activeComposerSubmitAttempt)
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: f.endpoint.sessionID, for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 0)
        f.session.saveDebounceTask?.cancel()
    }

    func testRetiredRuntimeKeepsAlreadyDurableRetryDeliveredAndReleasesClaim() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9RetiredSend-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceModel(name: "Retired send", repoPaths: [], customStoragePath: root)
        let f = try fixture(workspace: workspace)
        let item = AgentChatItem.user("Already accepted", sequenceIndex: 0)
        f.session.appendItem(item)
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: workspace.id).get()
        let target = try XCTUnwrap(f.runtime.makeComposerSubmitTarget(tabID: f.session.tabID, session: f.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        let claim = try XCTUnwrap(f.runtime.claimComposerSubmitAttempt(attempt))
        f.scope.beginRetirement()
        XCTAssertFalse(f.scope.releaseWriterClaimsAfterDrain(), "An admitted send claim is still owned work")
        XCTAssertTrue(f.runtime.releaseComposerSubmitClaim(claim))
        XCTAssertTrue(f.scope.releaseWriterClaimsAfterDrain())
        let result = await f.runtime.startPersistedNoncomposerTurn(
            session: f.session, tabID: f.session.tabID, claim: claim, savedItemID: item.id,
            acceptedAt: item.timestamp, providerMessage: "Already accepted", stopFence: .init(session: f.session),
            dispatchIsCurrent: { true }
        )
        guard case let .delivered(receipt) = result else { return XCTFail("An accepted row cannot become undelivered after owner retirement") }
        XCTAssertEqual(receipt.deliveryState, .persisted)
        XCTAssertEqual(receipt.targetItemID, item.id)
        XCTAssertNil(f.session.activeComposerSubmitAttempt)
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: f.endpoint.sessionID, for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 1)
    }

    func testWindowFreeTurnTimingRollbackRestoresPriorFooterAnchorAndElapsedTimer() throws {
        let f = try fixture()
        let original = AgentChatItem.user("Original", sequenceIndex: 0)
        let response = AgentChatItem(kind: .assistant, text: "Original reply", sequenceIndex: 1)
        let baseline = Date(timeIntervalSince1970: 1)
        f.session.setItemsSilently([original, response], reason: .persistedSessionHydration)
        f.session.runState = .running
        f.session.activeAgentRunStartedAt = baseline
        let anchor = AgentTabSession.AgentTurnRuntimeAnchor(userItemID: original.id, userSequenceIndex: 0, startedAt: baseline)
        f.session.pendingTurnRuntimeAnchors = [anchor]
        let optimistic = AgentChatItem.user("Not dispatched", sequenceIndex: 2)
        let rollback = f.scope.turnTiming.recordAgentTurnUserAnchor(for: f.session, userItem: optimistic)
        f.session.appendItem(optimistic)
        XCTAssertNotNil(f.session.agentMessageRuntimeFootersByItemID[response.id])
        XCTAssertEqual(f.session.activeAgentRunStartedAt, optimistic.timestamp)
        _ = f.session.removeItem(at: 2)
        f.scope.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: f.session)
        XCTAssertNil(f.session.agentMessageRuntimeFootersByItemID[response.id])
        XCTAssertEqual(f.session.pendingTurnRuntimeAnchors.map(\.userItemID), [original.id])
        XCTAssertEqual(f.session.activeAgentRunStartedAt, baseline)
    }

    func testWindowFreeSendAuthorizationRefusalOrRebindHasNoDurableEffects() async throws {
        for rebind in [false, true] {
            let workspace = WorkspaceModel(name: "Admission only", repoPaths: [])
            let f = try fixture(workspace: workspace)
            var writes = 0
            f.scope.persistence.saver = { _, _, _ in writes += 1
                throw CancellationError()
            }
            var commits = 0
            let result = await f.runtime.agentSessionLinkPerformSend(to: candidate(f), request: request(f), liveness: {
                .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }, commitAuthorization: {
                commits += 1
                if rebind {
                    f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.endpoint.sessionID, workspaceID: workspace.id))
                    return .committed
                }
                return .managementRevoked
            })
            guard case let .blocked(reason) = result else { return XCTFail("Rebind/revocation must refuse before a row: \(result)") }
            XCTAssertEqual(commits, 1)
            XCTAssertEqual(reason, rebind ? .endpointPostSession : .managementRevoked)
            XCTAssertEqual(writes, 0)
            XCTAssertTrue(f.session.items.isEmpty)
            XCTAssertTrue(f.session.pendingTurnRuntimeAnchors.isEmpty)
            XCTAssertNil(f.session.activeComposerSubmitAttempt)
        }
    }

    func testRuntimeCancellationSeparatesInternalLifecycleFromExplicitStopWithoutPresentation() async throws {
        let cases: [(DomainAgentRunCancellationIntent, AgentModeRunService.CancellationOrigin, Bool, Bool)] = [
            (.runtimeShutdown, .internalLifecycle, false, false), (.userStop, .internalLifecycle, false, false),
            (.userStop, .explicitStop, true, false), (.userStop, .explicitStop, true, true)
        ]
        for (intent, origin, withdraws, replacesObject) in cases {
            var endpointReads = 0
            let f = try fixture(onEndpointRead: { endpointReads += 1 })
            let interactions = f.scope.interactions(routeID: f.endpoint.windowID, approvalStore: ApplyEditsApprovalStore())
            let owner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: f.endpoint.workspaceID, binding: XCTUnwrap(f.session.persistentSessionBindingIdentity))
            f.session.oracleBackgroundOwner = owner
            defer { try? OracleBackgroundInvocationRegistry.shared.remove(owner) }
            f.session.mcpFollowUpRunPending = true
            let startFence = AgentRunStartStopFence(session: f.session)
            let explicitGeneration = f.session.stopState.explicitStopGeneration
            let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
            let waitID = UUID()
            let installed = expectation(description: "Runtime instruction cancellation capability")
            let waiter = Task { @MainActor in
                try await withCheckedThrowingContinuation { continuation in
                    f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                    f.session.waitingPrompt = "Continue?"
                    installed.fulfill()
                }
            }
            await fulfillment(of: [installed], timeout: 3)
            let replacement = AgentTabSession(tabID: f.session.tabID)
            try replacement.installPersistentSessionBinding(XCTUnwrap(f.session.persistentSessionBindingIdentity))
            replacement.mcpFollowUpRunPending = true
            let replacementStop = replacement.stopState.explicitStopGeneration
            if replacesObject { f.scope.replaceSessions([replacement.tabID: replacement]) }
            endpointReads = 0
            XCTAssertNil(interactions.prepareRunCancellation(session: f.session, intent: intent, origin: origin, links: f.runtime))
            if replacesObject {
                XCTAssertEqual(endpointReads, 0, "Stale Stop may not resolve a replacement's endpoint, even with equal binding values")
                XCTAssertEqual(replacement.stopState.cancellationCount, 0)
                XCTAssertEqual(replacement.stopState.explicitStopGeneration, replacementStop)
                XCTAssertTrue(replacement.mcpFollowUpRunPending)
            }
            do { _ = try await waiter.value
                XCTFail("Cancellation must settle the original instruction waiter")
            } catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertFalse(startFence.permitsStart(of: f.session))
            XCTAssertEqual(f.session.stopState.cancellationCount, 1)
            XCTAssertEqual(f.session.stopState.explicitStopGeneration != explicitGeneration, withdraws)
            XCTAssertEqual(f.session.mcpFollowUpRunPending, !withdraws)
            XCTAssertEqual(OracleBackgroundInvocationRegistry.shared.admissionIsClosed(for: owner), withdraws)
            XCTAssertNil(f.session.instructionContinuation)
            XCTAssertNil(f.session.instructionWaitID)
            XCTAssertNil(f.session.waitingPrompt)
            await f.session.oracleBackgroundDrain?.value
        }
    }

    func testRuntimeStopJoinsOracleCleanupAndRetainsOriginalScopeWithoutPresentation() async throws {
        var f: Fixture? = try fixture()
        let session = try XCTUnwrap(f?.session)
        let links = try XCTUnwrap(f?.runtime)
        let interactions = try XCTUnwrap(f?.scope).interactions(routeID: 401, approvalStore: ApplyEditsApprovalStore())
        weak let scope = f?.scope
        let owner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: XCTUnwrap(f?.endpoint.workspaceID), binding: XCTUnwrap(session.persistentSessionBindingIdentity))
        session.oracleBackgroundOwner = owner
        let registry = OracleBackgroundInvocationRegistry.shared
        let entered = expectation(description: "Oracle preparation owns an outstanding effect")
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        let request = Task {
            try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { _ in
                await withCheckedContinuation { continuation in
                    release = continuation
                    entered.fulfill()
                }
                try Task.checkCancellation()
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        interactions.prepareRunCancellation(session: session, intent: .userStop, origin: .explicitStop, links: links)
        XCTAssertTrue(registry.admissionIsClosed(for: owner))
        XCTAssertFalse(registry.isDrained(owner), "A Stop request is not a cleanup acknowledgment")
        let joining = expectation(description: "Runtime joins the original Oracle effect")
        var drainFinished = false
        let drain = Task {
            joining.fulfill()
            let result = await interactions.awaitOracleBackgroundDrain(for: session, timeout: 3)
            drainFinished = true
            return result
        }
        await fulfillment(of: [joining], timeout: 3)
        f = nil
        XCTAssertNotNil(scope)
        XCTAssertFalse(drainFinished)
        release?.resume()
        release = nil
        let drained = await drain.value
        XCTAssertTrue(drained)
        do { _ = try await request.value
            XCTFail("Stopped preparation must not publish a receipt")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(registry.isDrained(owner))
        XCTAssertNil(scope, "The joined operation releases its scope without a presenter")
        try registry.remove(owner)
    }

    func testWindowFreeInstructionResumeAccountsOriginAndAcknowledgesAfterSingleDelivery() async throws {
        for origin in [UserInstructionResponse.Origin.user, .laneUpdateAutoWake(wakeID: UUID())] {
            var available = true
            let f = try fixture(isAvailable: { available })
            f.session.selectedAgent = .claudeCode
            _ = f.scope.usage.startNonCodexTurnAccountingIfNeeded(for: f.session, initialMessage: "")
            f.runtime.agentSessionLinkPublishPromptInventory(
                AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1),
                to: f.endpoint
            )
            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
            let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
            let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
            let waitID = UUID()
            let installed = expectation(description: "Instruction continuation installed before response")
            let response = Task { @MainActor in
                try await withCheckedThrowingContinuation { continuation in
                    f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                    f.session.waitingPrompt = "Continue?"
                    f.session.runState = .waitingForUser
                    installed.fulfill()
                }
            }
            await fulfillment(of: [installed], timeout: 3)
            let baseText = "Exact provider input including the rendered supplement"
            let proof = origin == .user ? nil : await AgentSessionLinkProviderInputRelease.prove(claim, readProof: { _ in false })
            let text = proof == nil ? baseText : AgentSessionLinkPromptComposer.decorated(baseText, with: claim)
            let attachment = f.scope.presentation.attach(f.session, sink: .init(
                activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in },
                binding: { _ in
                    XCTAssertFalse(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim), "Receipt precedes optional presentation")
                    available = false
                }
            ))
            XCTAssertTrue(f.runtime.resumeWaitingInstructionContinuation(
                command: command, waitID: waitID, providerText: baseText, claim: claim, origin: origin,
                inputProof: proof, undecoratedProviderText: proof == nil ? nil : baseText
            ))
            XCTAssertFalse(available, "Presentation ran only after the delivery and receipt")
            f.scope.presentation.detach(attachment)
            available = true
            XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Duplicate", claim: claim, origin: origin))
            if f.session.instructionContinuation != nil { AgentSessionInteractionRuntime.cancelPendingInstruction(for: f.session) }
            let delivered = try await response.value
            XCTAssertEqual(delivered.text, text)
            XCTAssertEqual(delivered.origin, origin)
            XCTAssertNil(f.session.instructionWaitID)
            XCTAssertNil(f.session.waitingPrompt)
            XCTAssertEqual(f.session.runState, .running)
            let tokens = AgentSessionUsageRuntime.estimateRuntimeTokens(for: text)
            XCTAssertEqual(f.session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, origin == .user ? tokens : 0)
            XCTAssertEqual(f.session.activeNonCodexTurnTokenAccumulator?.estimatedToolInputTokens, origin == .user ? 0 : tokens)
            XCTAssertNil(f.session.lastUserMessageAt)
            XCTAssertFalse(f.session.items.contains { $0.kind == .user })
            XCTAssertNil(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: .headlessRun(runID: UUID())))
        }
    }

    func testInstructionResumeRefusesReplacementAndUnavailableOwnerWithoutConsumingContinuation() async throws {
        var available = true
        let f = try fixture(isAvailable: { available })
        let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
        let waitID = UUID()
        let installed = expectation(description: "Original wait is installed")
        let response = Task { @MainActor in
            try await withCheckedThrowingContinuation { continuation in
                f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                f.session.runState = .waitingForUser
                installed.fulfill()
            }
        }
        await fulfillment(of: [installed], timeout: 3)
        available = false
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Unavailable", claim: nil, origin: .user))
        XCTAssertNotNil(f.session.instructionContinuation)
        available = true
        let replacement = AgentTabSession(tabID: f.session.tabID)
        replacement.installPersistentSessionBinding(.init(tabID: replacement.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        f.scope.replaceSessions([replacement.tabID: replacement])
        XCTAssertFalse(f.runtime.ownsSession(f.session))
        XCTAssertTrue(f.runtime.ownsSession(replacement))
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Stale", claim: nil, origin: .user))
        XCTAssertNotNil(f.session.instructionContinuation)
        XCTAssertNil(replacement.instructionContinuation)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: f.session)
        guard case let .failure(error) = await response.result, error is CancellationError else {
            return XCTFail("Only the original cancellation owner may settle the refused continuation")
        }
        XCTAssertNil(f.session.instructionContinuation)
    }

    func testWindowFreeInstructionProofRefusalLeavesWakeClaimAndWaiterUnconsumed() async throws {
        let f = try fixture()
        f.session.selectedAgent = .claudeCode
        let inventory = AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1)
        f.runtime.agentSessionLinkPublishPromptInventory(.init(
            observerSessionID: inventory.observerSessionID, linkSetRevision: inventory.linkSetRevision,
            items: inventory.items.map {
                .init(
                    targetSessionID: $0.targetSessionID,
                    displayName: $0.displayName,
                    capabilityNames: $0.capabilityNames + ["manage"],
                    reference: $0.reference
                )
            }
        ), to: f.endpoint)
        f.session.runState = .running
        // This exercises the continuation handoff, not wake scheduling. Reserve a real wake-family
        // claim without admitting an asynchronous producer that could consume it first.
        let wakeID = UUID()
        let baseline = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        let entry = try XCTUnwrap(baseline.entries.first)
        let metadata = AgentSessionLinkPassiveStatusNotices.ManagedMetadata(.init(
            sessionID: entry.targetSessionID, displayName: entry.displayName, providerDisplayName: nil,
            status: .idle, board: .empty, idleForSend: true, pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 0)
        ))
        let managedEntry = AgentSessionLinkPassiveStatusNotices.PendingEntry(
            reference: entry.reference, targetEndpoint: entry.targetEndpoint, targetSessionID: entry.targetSessionID,
            displayName: entry.displayName, fromStatus: entry.fromStatus, toStatus: entry.toStatus,
            observedAt: entry.observedAt, idleForSend: entry.idleForSend,
            changeSequence: entry.changeSequence, edgeSequence: entry.edgeSequence, managedMetadata: metadata
        )
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(.init(
            observerEndpoint: f.endpoint, queueEpoch: baseline.queueEpoch, queueRevision: baseline.queueRevision,
            linkSetRevision: baseline.linkSetRevision, isEnabled: true, isDeliverable: true, entries: [managedEntry],
            unacknowledgedOverflowCount: 0, overflowProduced: 0, autoWakeLanes: baseline.autoWakeLanes
        ), to: f.endpoint)
        let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertNotNil(claim.passive)
        XCTAssertTrue(claim.dispatchID.isAutoWakeFamily)
        XCTAssertFalse(claim.managedMetadataRequirements.isEmpty)
        let proof = await AgentSessionLinkProviderInputRelease.prove(claim, readProof: { _ in false })
        let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
        let waitID = UUID()
        let installed = expectation(description: "Original wait before late proof refusal")
        let response = Task { @MainActor in
            try await withCheckedThrowingContinuation { continuation in
                f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                f.session.runState = .waitingForUser
                installed.fulfill()
            }
        }
        await fulfillment(of: [installed], timeout: 3)
        let notices = f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(
            command: command, waitID: waitID, providerText: "Must not send", claim: claim,
            origin: .laneUpdateAutoWake(wakeID: wakeID), inputProof: proof, undecoratedProviderText: "Undecorated"
        ))
        XCTAssertEqual(f.session.instructionWaitID, waitID)
        XCTAssertNotNil(f.session.instructionContinuation)
        XCTAssertTrue(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim))
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], notices)
        XCTAssertTrue(f.session.items.isEmpty)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: f.session)
        guard case let .failure(error) = await response.result, error is CancellationError else {
            return XCTFail("Refused handoff must leave settlement to cancellation")
        }
        f.session.oversight.pendingAutoWake = nil
    }

    func testWindowFreeInventoryHoldsAndClaimsRetainOneOwnerWithoutPresentation() throws {
        let f = try fixture()
        func inventory(_ revision: UInt64) -> AgentSessionLinkPromptInventory {
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: revision)
        }
        f.runtime.agentSessionLinkPublishPromptInventory(inventory(1), to: f.endpoint)
        let a = f.runtime.agentSessionLinkWithholdPromptInventory(for: f.endpoint)
        let b = f.runtime.agentSessionLinkWithholdPromptInventory(for: f.endpoint)
        f.runtime.agentSessionLinkReleasePromptInventoryHold(a, for: f.endpoint, publishing: inventory(3))
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: f.session))
        f.runtime.agentSessionLinkPublishPromptInventory(inventory(2), to: f.endpoint)
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: f.session))
        f.runtime.agentSessionLinkReleasePromptInventoryHold(b, for: f.endpoint, publishing: nil)
        XCTAssertEqual(f.runtime.agentSessionLinkPromptContext(for: f.session)?.inventory.linkSetRevision, 3)
        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
        XCTAssertEqual(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch), claim)
        f.runtime.acceptAgentSessionLinkPromptClaim(claim)
        XCTAssertNil(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: .headlessRun(runID: UUID())))
        f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: f.session))
        XCTAssertFalse(f.runtime.agentSessionLinkCanReuseAcceptedPromptClaim(claim, for: f.session, dispatchID: dispatch))
    }

    private func linkedWakeDraftFixture() throws -> Fixture {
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

    func testLinkedWakeDraftParksUntilClearUnlessNoticeWithdrawn() async throws {
        enum Scenario: CaseIterable { case empty, text, photo, withdrawn }
        for scenario in Scenario.allCases {
            let f = try linkedWakeDraftFixture()
            let tabID = f.session.tabID
            var starts = [UUID]()
            f.runtime.test_beforeRoutineIdleFollowUpStart = { _, wakeID in
                starts.append(wakeID)
                return false
            }
            switch scenario {
            case .empty: break
            case .text: f.scope.drafts.store(tabID: tabID, text: "Unsent")
            case .photo, .withdrawn: f.session.pendingFileAttachments = [.init(source: .localFile(path: "draft.png"))]
            }
            let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
            f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
            if scenario != .empty {
                let premature = f.session.oversight.pendingAutoWake?.task
                if let premature {
                    addTeardownBlock {
                        premature.cancel()
                        await premature.value
                    }
                }
                try await AsyncTestWait.waitUntil("attempted or deferred: \(scenario)") {
                    !starts.isEmpty || f.session.oversight.autoWakeReevaluationOwed
                }
                XCTAssertTrue(starts.isEmpty, "Wake started over \(scenario) draft")
                XCTAssertTrue(f.session.oversight.autoWakeReevaluationOwed, "\(scenario)")
                XCTAssertNil(f.session.oversight.pendingAutoWake, "A draft must not occupy the wake slot")
                XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
                guard starts.isEmpty else { continue }
                if scenario == .withdrawn {
                    f.runtime.agentSessionLinkPublishPassiveStatusNotices(
                        AgentSessionLinkAutoWakeTests.laneSnapshot(
                            observerEndpoint: f.endpoint, queueRevision: 2, targetIndices: [], laneIndices: [0]
                        ), to: f.endpoint
                    )
                }
                if scenario == .text { f.scope.drafts.store(tabID: tabID, text: "") }
                else { f.session.pendingFileAttachments.removeAll() }
            }
            if scenario == .withdrawn {
                XCTAssertTrue(starts.isEmpty)
                XCTAssertFalse(f.session.oversight.autoWakeReevaluationOwed)
            } else {
                let attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake, "No admission: \(scenario)")
                let task = try XCTUnwrap(attempt.task)
                addTeardownBlock {
                    task.cancel()
                    await task.value
                }
                try await AsyncTestWait.waitUntil("start without another publication: \(scenario)") { !starts.isEmpty }
                await task.value
                XCTAssertEqual(starts, [attempt.wakeID], "\(scenario)")
            }
            XCTAssertNil(f.session.oversight.pendingAutoWake)
            XCTAssertTrue(f.session.items.isEmpty)
        }
    }

    func testLinkedWakeDraftPollCoverageUsesLivePolicyAndExactBaseline() throws {
        let f = try linkedWakeDraftFixture()
        f.session.runState = .running
        let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint, targetIndices: [], laneIndices: [0])
        let lane = try XCTUnwrap(snapshot.autoWakeLanes.first)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        func covered() -> Bool {
            f.runtime.statusWakeLanes(for: f.endpoint, queueEpoch: snapshot.queueEpoch, queueRevision: snapshot.queueRevision)[lane.reference] == lane.targetEndpoint
        }
        XCTAssertTrue(covered(), "The poll's own run is not a blocker and a pending edge is not required")
        XCTAssertTrue(f.runtime.statusWakeLanes(for: f.endpoint, queueEpoch: UUID(), queueRevision: snapshot.queueRevision).isEmpty)
        f.session.oversight.autoWakeOnUpdates = false
        XCTAssertFalse(covered())
        f.session.oversight.autoWakeOnUpdates = true
        let key = AgentSessionLinkAutoWakeSnoozeKey(observerEndpoint: f.endpoint, reference: lane.reference)
        f.session.oversight.autoWakeSnoozes[key] = .init(key: key, deadline: .now.advanced(by: .seconds(60)), origin: .user)
        XCTAssertFalse(covered())
        XCTAssertNotNil(f.session.oversight.autoWakeSnoozes.removeValue(forKey: key))
        f.session.draftText = "unsent"
        XCTAssertFalse(covered())
        f.session.draftText = ""
        XCTAssertTrue(covered())
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertFalse(f.session.oversight.autoWakeReevaluationOwed)
        f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        XCTAssertFalse(covered())
    }

    func testLinkedWakeDraftIntakeRetainsExactPurposefulOccurrences() async throws {
        let f = try linkedWakeDraftFixture()
        let lane = try XCTUnwrap(AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint).autoWakeLanes.first)
        var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: f.endpoint)
        notices.enable(samples: [.init(
            reference: lane.reference, targetEndpoint: lane.targetEndpoint, targetSessionID: lane.targetSessionID,
            displayName: nil, status: .running
        )], linkSetRevision: 1)
        notices.setAutoWakeLanes([lane])
        XCTAssertTrue(notices.hasRunningBaseline(lane.reference, target: lane.targetEndpoint))
        XCTAssertFalse(notices.hasRunningBaseline(lane.reference, target: f.endpoint))
        XCTAssertEqual(notices.requestAttention(
            reference: lane.reference, targetEndpoint: lane.targetEndpoint, targetSessionID: lane.targetSessionID, linkSetRevision: 1
        ), .accepted)
        // Keep the producer parked after the final intake releases so its exact admission is observable.
        f.session.runState = .running
        f.runtime.test_beforeRoutineIdleFollowUpStart = { _, _ in
            XCTFail("Active observer started a second run")
            return false
        }
        let first = f.session.beginDraftAttachmentIntake()
        let second = f.session.beginDraftAttachmentIntake()
        let snapshot = notices.snapshot
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        XCTAssertTrue(f.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        first.cancel()
        f.session.pendingFileAttachments = [.init(source: .localFile(path: "draft.png"))]
        second.cancel()
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
        f.session.pendingFileAttachments.removeAll()
        try await AsyncTestWait.waitUntil("both intakes released") { !f.session.hasLinkedWakeDraft }
        let attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        await attempt.task?.value
        XCTAssertEqual(attempt.requiredAttentionOccurrence, snapshot.attentionRequests.first?.occurrence)
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
    }

    func testLinkedWakeDraftStopSuppressesOnlyDeferredUpdate() async throws {
        let f = try linkedWakeDraftFixture()
        var starts = [UUID]()
        f.runtime.test_beforeRoutineIdleFollowUpStart = { _, id in
            starts.append(id)
            return false
        }
        let first = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        f.session.draftText = "unsent"
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(first, to: f.endpoint)
        f.runtime.agentSessionLinkRetractAutoWakeForUserStop(f.session)
        f.session.draftText = ""
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertEqual(f.session.oversight.suppressedWakeFingerprint, first.wakeEligibilityFingerprint)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(
            AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint, queueRevision: 2, edgeSequenceOffset: 1), to: f.endpoint
        )
        let fresh = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("new edge after Stop") { !starts.isEmpty }
        await fresh.task?.value
        XCTAssertEqual(starts, [fresh.wakeID])
    }

    func testLinkedWakeDraftRejectedSendRetainsUpdateUntilRestoredDraftClears() async throws {
        let f = try linkedWakeDraftFixture()
        var starts = [UUID]()
        f.runtime.test_beforeRoutineIdleFollowUpStart = { _, id in
            starts.append(id)
            return false
        }
        let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        let scheduled = try XCTUnwrap(f.session.oversight.pendingAutoWake?.task)
        f.scope.drafts.store(tabID: f.session.tabID, text: "unsent")
        XCTAssertTrue(scheduled.isCancelled)
        await scheduled.value
        guard case let .unique(writer) = f.scope.resolveWriter(sessionID: f.endpoint.sessionID),
              case let .success(command) = writer.admitCommand(),
              let target = f.scope.submissions.programmaticTarget(command) else { return XCTFail("Expected exact writer") }
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "unsent")
        guard case let .claimed(claim) = f.scope.submissions.claim(attempt, command: command) else { return XCTFail("Expected claim") }
        XCTAssertTrue(f.scope.submissions.clearSubmittedDraft(claim))
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        f.scope.drafts.restore(tabID: f.session.tabID, text: "unsent", message: "Rejected", strategy: .replaceAlways)
        XCTAssertTrue(f.scope.submissions.release(claim))
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertEqual(f.session.draftText, "unsent")
        XCTAssertTrue(starts.isEmpty)
        f.scope.drafts.store(tabID: f.session.tabID, text: "")
        let retry = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("clear after rejection") { !starts.isEmpty }
        await retry.task?.value
        XCTAssertEqual(starts, [retry.wakeID])
    }

    func testLinkedWakeDraftPasteAtStartYieldsAndManualWakeRemainsAvailable() async throws {
        let f = try linkedWakeDraftFixture()
        let photo = AgentFileAttachment(source: .localFile(path: "draft.png"))
        var starts = [UUID]()
        f.runtime.test_beforeRoutineIdleFollowUpStart = { session, id in
            starts.append(id)
            if session.oversight.pendingAutoWake?.isManual == true { return false }
            session.pendingFileAttachments = [photo]
            return true // The production recheck, not the test hook, must refuse this start.
        }
        let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        let initial = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("definitive no-call after paste") {
            !starts.isEmpty && f.session.oversight.pendingAutoWake == nil
        }
        await initial.task?.value
        XCTAssertTrue(f.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(f.session.pendingFileAttachments, [photo])
        guard case .scheduled = f.runtime.agentSessionLinkRequestManualWakeNow(for: f.endpoint) else { return XCTFail("Manual wake blocked by draft") }
        let manual = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("explicit wake reaches start") { starts.count == 2 }
        await manual.task?.value
        XCTAssertEqual(starts, [initial.wakeID, manual.wakeID])
        XCTAssertEqual(f.session.pendingFileAttachments, [photo])
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
    }

    func testLinkedWakeDraftPhotoAfterPreparationFencesFirstPhysicalDispatch() async throws {
        for paste in [false, true] {
            let f = try linkedWakeDraftFixture()
            let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
            f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
            let attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
            // Take over the scheduled producer before it can run; drive the real claim and transport gate synchronously.
            attempt.task?.cancel()
            await attempt.task?.value
            let dispatch = AgentSessionLinkPromptDispatchID.autoWake(wakeID: attempt.wakeID)
            let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
            XCTAssertNotNil(claim.passive)
            _ = try XCTUnwrap(f.runtime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: attempt.wakeID, endpoint: f.endpoint))
            let photo = AgentFileAttachment(source: .localFile(path: "draft.png"))
            if paste { f.session.pendingFileAttachments = [photo] }
            let acquired = f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch)
            XCTAssertEqual(acquired, !paste, "Late photo: \(paste)")
            if paste {
                XCTAssertEqual(f.session.pendingFileAttachments, [photo])
                XCTAssertNil(f.session.oversight.lastOversightWakeDispatch)
                XCTAssertNil(f.session.oversight.suppressedWakeFingerprint)
                XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
                XCTAssertTrue(f.session.items.isEmpty)
            }
            f.runtime.abandonAgentSessionLinkPromptClaim(claim)
            f.session.oversight.pendingAutoWake = nil
        }
    }

    func testWindowFreeRepeatedStopTombstoneFencesPhysicalDispatchAndKeepsUnpaidBatch() throws {
        let f = try fixture()
        f.runtime.agentSessionLinkPublishPromptInventory(
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1), to: f.endpoint
        )
        f.session.oversight.autoWakeOnUpdates = true
        f.session.runState = .running
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(
            AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint), to: f.endpoint
        )
        var attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        attempt.phase = .preparingDispatch
        f.session.oversight.pendingAutoWake = attempt
        for reason: AgentSessionLinkAutoWakeCancellationReason in [.localUserWon, .localUserWon, .endpointInvalidated] {
            f.runtime.cancelAgentSessionLinkAutoWake(for: f.endpoint, reason: reason)
        }
        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertEqual(f.runtime.agentSessionLinkEffectiveDispatchID(for: f.session, dispatchID: dispatch).autoWakeID, attempt.wakeID)
        let decorated = f.runtime.agentSessionLinkDecoratedProviderText("", session: f.session, dispatchID: dispatch)
        let acquired = f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch)
        // Rendering may retain the unpaid claim; only the physical fence determines dispatch.
        XCTAssertFalse(!decorated.mustAbortDispatch && acquired)
        XCTAssertFalse(acquired)
        f.runtime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: f.session, dispatchID: dispatch)
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertFalse(try XCTUnwrap(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]).entries.isEmpty)
        XCTAssertTrue(f.session.items.isEmpty)
    }

    func testLosingCommandOwnerPreservesOrdinaryFallbackButCannotPartiallyConsumeWakeReceipt() throws {
        final class Owner {}
        var owner: Owner? = Owner()
        weak let weakOwner = owner
        let f = try fixture(isAvailable: { [weak owner] in owner != nil })
        f.runtime.agentSessionLinkPublishPromptInventory(
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1), to: f.endpoint
        )
        f.session.runState = .running
        f.session.oversight.autoWakeOnUpdates = true
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(
            AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint), to: f.endpoint
        )
        var attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        attempt.phase = .preparingDispatch
        f.session.oversight.pendingAutoWake = attempt
        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
        XCTAssertNotNil(claim.passive)
        let before = f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]
        owner = nil
        XCTAssertNil(weakOwner, "Runtime command closures must not retain the presentation adapter")
        XCTAssertFalse(f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch))
        f.runtime.acceptAgentSessionLinkDispatch(session: f.session, context: nil, claim: claim)
        XCTAssertTrue(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim))
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], before)
        XCTAssertTrue(f.session.items.isEmpty)
        f.session.oversight.pendingAutoWake = nil
        XCTAssertTrue(f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch), "Keep the old ordinary-run fallback until independent execution command composition replaces the legacy adapter")
        XCTAssertTrue(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim))
    }

    func testWindowFreeRouteQualificationRejectsRecycledObjectAfterAuthorityHop() async throws {
        let f = try fixture()
        f.session.selectedAgent = .codexExec
        let gate = AutoWakeCatalogAuthorityGate()
        f.runtime.test_agentSessionLinkHasActiveOutboundLink = { _ in await gate.requirement() }
        let waiting = Task { @MainActor in await f.runtime.qualifyProviderInputRoute(for: f.session) }
        await gate.waitUntilEntered()
        let successor = AgentTabSession(tabID: f.session.tabID)
        try successor.installPersistentSessionBinding(XCTUnwrap(f.session.persistentSessionBindingIdentity))
        f.scope.replaceSessions([successor.tabID: successor])
        await gate.open()
        let result = await waiting.value
        XCTAssertEqual(result, .unavailable)
        XCTAssertFalse(result.allowsDispatch)
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: successor))
    }
}

/// Orchestration, identity, and provenance for the one automatic lane-update follow-up.
///
/// Deliberately driven through the same publication hook and claim seam the runtime bridge and every
/// provider family use, rather than by calling the coordinator's internals: what has to be true is
/// that a wake reserves exactly one turn, that the reservation is visible to other observers, and
/// that the acceptance boundary is the provider's own signal.
@MainActor
final class AgentSessionLinkAutoWakeTests: XCTestCase {
    private var retained: [AgentModeViewModel] = []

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
            load: { session.selfCompactState }, store: { session.selfCompactState = $0 },
            isCurrentOwner: { _ in true }, dispatchNote: { _, _ in false }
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
                load: { session.selfCompactState }, store: { session.selfCompactState = $0 },
                isCurrentOwner: { _ in true },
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
            session.selfCompactNativeCompletion = completion
            defer { completion.cancelRuntimeWork() }
            XCTAssertTrue(completion.bindCompact(
                .init(requestID: noteID.requestID, stage: .compact), runID: compactRunID, runAttemptID: compactAttemptID
            ))
            var publishedParked = false
            let observation = session.monitorReadinessChangePublisher.sink { _ in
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
                load: { session.selfCompactState }, store: { session.selfCompactState = $0 },
                isCurrentOwner: { _ in true }, dispatchNote: { _, _ in XCTFail("No note may dispatch")
                    return false
                }
            )
            defer { completion.cancelRuntimeWork() }
            session.selfCompactNativeCompletion = refusal == "missingCoordinator" ? nil : completion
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
            var releaseMCP: CheckedContinuation<Bool, Never>?
            let runner = CodexIntegratedAgentModeRunner(
                mcpServerEnabler: { await withCheckedContinuation { releaseMCP = $0 } },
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
                await runner.startRun(
                    tabID: fixture.tabID, session: session, origin: origin,
                    initialMessageForRun: "preserve startup", attachments: [attachment], fallbackContext: fallback,
                    selfCompactDispatchID: noteID
                )
            }
            try await AsyncTestWait.waitUntil("Codex MCP preparation held") { releaseMCP != nil }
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
            releaseMCP?.resume(returning: drift.hasPrefix("reacquire") || drift.hasPrefix("successor") || drift.hasPrefix("stop"))
            releaseMCP = nil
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

    private func installVerifiedParkedNote(_ fixture: Fixture) throws -> AgentSelfCompactionDispatchID {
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
        XCTAssertTrue(reOwed.fragment.contains("Guidance revision 17 supersedes"))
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

    private typealias AttentionReason = AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest.Reason

    private func assertFailedAttentionRemainsOwed(_ reason: AttentionReason) throws {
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

    private func assertAttentionBypassesOnlyExactSnooze(_ reason: AttentionReason) throws {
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
            let claim = try reserveQuietWake(fixture)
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

    private func publishWakeWithStatusAndMessage(_ fixture: Fixture) throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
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
            let claim = try reserveQuietWake(fixture)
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
            let receipt = try? await controller.startUserTurnWithPreparedPermissions(
                text: released.text(""), attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil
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
        let claim = try reserveQuietWake(fixture)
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
            let claim = try reserveQuietWake(fixture)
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
        let claim = try reserveQuietWake(fixture)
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
        let claim = try reserveQuietWake(fixture)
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

    private func assertAttentionSelectionBypassThroughAcquisition(_ reason: AttentionReason) throws {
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

    private func assertAttentionRequiresExactGeneration(_ reason: AttentionReason) throws {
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

    private func assertRequiredAttentionBudgetOmission(_ reason: AttentionReason) throws {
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

    /// Accepts one wake through the real claim path, exactly as a provider's acceptance signal does.
    private func acceptWake(_ fixture: Fixture, wakeID: UUID) throws {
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
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let waitingClaim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertFalse(waitingClaim.routineQuietCheckIn, "a supported provider's waiting continuation is still ordinary")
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

    func testPreparingCancellationKeepsFinalizerAndSettlesWithoutConsumingLane() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let finalizer = Task { @MainActor in }
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = finalizer
        fixture.session.oversight.pendingAutoWake = preparing
        let itemCount = fixture.session.items.count

        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: reserved.observerEndpoint,
            reason: .settingDisabled
        )

        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertFalse(finalizer.isCancelled, "preparing cancellation must not cancel its only finalizer")

        let dispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: fixture.session,
            dispatchID: dispatchID
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: fixture.session,
            dispatchID: dispatchID
        )

        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(fixture.session.items.count, itemCount, "a pre-call cancellation writes no provider error or provenance row")
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "the unaccepted lane batch remains owed"
        )

        fixture.session.runState = .idle
        let readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: fixture.session,
            endpointMatchesGrant: true,
            isClosing: false
        )
        XCTAssertEqual(AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness), .ready)
    }

    /// An ordinary turn that happens to carry a lane batch is not a wake.
    ///
    /// It acknowledges the queue exactly as before, but it must not claim lane-update origin and must
    /// not write a provenance row for a turn the user started.
    func testAnOrdinaryDispatchCarryingALaneBatchIsNotTreatedAsAWake() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)

        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .claudeNativeSend(UUID())
        ))
        XCTAssertNotNil(claim.passive)
        let itemsBefore = fixture.session.items.count
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)

        XCTAssertEqual(
            fixture.session.items.count,
            itemsBefore,
            "an ordinary dispatch must not write a wake provenance row"
        )
    }

    // MARK: - Auto-wake snooze

    /// The canonical contract: a snoozed sole lane suppresses admission and nothing else, and its
    /// deadline re-drives the *retained* snapshot rather than fabricating one.
    func testSnoozedSoleLaneBlocksAdmissionUntilItsDeadlineRedrivesTheRetainedSnapshot() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        // Parked rather than dispatched: this test is about admission, not about the provider route.
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )

        // Activation publication: the lane is live and selectable, and nothing is owed yet.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        let snoozed = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(snoozed.change, .snoozed)
        XCTAssertEqual(snoozed.projection?.remainingSeconds, 600)
        XCTAssertEqual(snoozed.projection?.origin, .user)
        XCTAssertFalse(snoozed.currentDispatchAlreadyStarted)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "the only selected lane is snoozed, so nothing may admit an automatic turn"
        )
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "a snooze suppresses admission; it never discards, receipts, or baselines the queue"
        )
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
        let retainedRevision = fixture.viewModel
            .agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.queueRevision

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("the deadline to re-drive the retained snapshot") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake != nil }
        }
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty, "the due record is removed")
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken)
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.queueRevision,
            retainedRevision,
            "expiry reevaluates the accumulated snapshot; it never fabricates a status edge"
        )
    }

    /// The product promise stated directly: updates that pile up across *several* lanes while they
    /// are snoozed are all still there when the deadline re-drives, and the wake that follows carries
    /// every one of them rather than only the change that happened to arrive last.
    ///
    /// "A summary of all that was missed" means the queue's ordinary coalesced summary — one
    /// first-to-final interval per lane — which is the only thing the reducer has ever retained. It
    /// is deliberately not a replay of every intermediate transition.
    func testEveryLaneUpdateAccumulatedDuringASnoozeIsCarriedByTheWakeExpiryRedrives() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )

        // Both lanes live and selected, nothing owed yet, then both silenced.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1]
        )
        for laneIndex in [0, 1] {
            let outcome = try requireSnoozeSuccess(
                mutateSnooze(
                    fixture,
                    endpoint: endpoint,
                    laneIndex: laneIndex,
                    command: .set(durationSeconds: 600)
                )
            )
            XCTAssertEqual(outcome.change, .snoozed)
        }

        // Three successive rounds of activity while both lanes are silenced.
        for (offset, revision) in [(10, UInt64(2)), (20, 3), (30, 4)] {
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: revision,
                targetIndices: [0, 1],
                laneIndices: [0, 1],
                edgeSequenceOffset: UInt64(offset)
            )
            XCTAssertNil(
                fixture.session.oversight.pendingAutoWake,
                "every selected lane is snoozed, so none of these rounds may start a turn"
            )
        }

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("both deadlines to re-drive the accumulated snapshot") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake != nil }
        }

        let attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(
            Set(attempt.wakeFingerprint?.edges.map(\.reference) ?? []),
            Set([0, 1].map { Self.laneReference($0, generation: 1) }),
            "the wake expiry re-drove must account for every lane that changed while snoozed"
        )
        let snapshot = try XCTUnwrap(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
        )
        XCTAssertEqual(
            Set(snapshot.entries.map(\.reference)),
            Set([0, 1].map { Self.laneReference($0, generation: 1) }),
            "nothing a snooze did may have removed accumulated content from the canonical queue"
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
    }

    /// Expiry is a reevaluation promise, not a delivery promise.
    func testDeadlineCreatesNoAttemptWhenTheQueueNoLongerHasDeliverableContent() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        // A natural turn receipted it, or the interval net-reverted: the lane survives, the content
        // does not.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 3,
            targetIndices: [],
            laneIndices: [0]
        )

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("the deadline task to settle") {
            await MainActor.run { fixture.session.oversight.autoWakeSnoozes.isEmpty }
        }
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "already receipted or net-reverted content is not a still-missed message"
        )
    }

    /// The expiry race, stated directly: an elapsed record is inactive everywhere *before* the
    /// deadline task has removed it, and a read never performs the removal itself.
    func testElapsedSnoozeIsInactiveForProjectionSchedulingAndTheFinalFenceBeforeCleanup() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        // The clock passes the deadline, but the deadline task is never allowed to run.
        clock.advanceWithoutFiring(seconds: 600)
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "precondition: the record is elapsed but still present"
        )

        let projection = try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(
            endpoint: endpoint,
            targetSessionID: Self.targetID(0),
            expectedReference: Self.laneReference(0)
        ))
        XCTAssertNil(projection, "an elapsed record is not an active snooze")
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "a projection read removes nothing"
        )
        XCTAssertNotNil(
            fixture.session.oversight.snoozeTaskToken,
            "a projection read cancels and re-arms nothing"
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a projection read never re-enters the wake pipeline"
        )

        // Scheduling agrees with the read: the elapsed record cannot block the next publication.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))

        // And so does the final physical fence, which is the last gate before the transport.
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
    }

    func testClearRemovesTheExactRecordAndRedrivesEvenWhenAlreadyClear() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        let cleared = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .clear)
        )
        XCTAssertEqual(cleared.change, .cleared)
        XCTAssertNil(cleared.projection)
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken, "no deadline remains")
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "clear performs the same immediate reevaluation the deadline would have"
        )

        // Already-clear still reevaluates: the promise is one normal-pipeline pass, not a state edge.
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .settingDisabled)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        let alreadyClear = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .clear)
        )
        XCTAssertEqual(alreadyClear.change, .alreadyClear)
        XCTAssertNil(alreadyClear.projection)
        let requeued = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotEqual(requeued.wakeID, reserved.wakeID)
    }

    /// The cap is a per-operation remaining horizon, never a lifetime cap, and the origin follows the
    /// deadline rather than the caller.
    func testLongAgentSnoozeAndUserDeadlineRemainExact() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0], selectedTargetIndices: [0])
        let agent = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 18000), origin: .agent))
        XCTAssertEqual(agent.projection?.remainingSeconds, 18000)
        XCTAssertFalse(AgentSessionLinkAutoWakeSnooze.uiDurationSeconds.contains(18000))
        clock.advanceWithoutFiring(seconds: 600)
        let remaining = try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(endpoint: endpoint, targetSessionID: Self.targetID(0), expectedReference: Self.laneReference(0)))
        XCTAssertEqual(remaining?.remainingSeconds, 17400)
        let user = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 86400), origin: .user))
        XCTAssertEqual(user.projection?.remainingSeconds, 86400)
        let shorter = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 60), origin: .agent))
        XCTAssertEqual(shorter.change, .alreadySnoozed)
        XCTAssertEqual(shorter.projection?.remainingSeconds, 86400)
        XCTAssertEqual(shorter.projection?.origin, .user)
        clock.advanceWithoutFiring(seconds: 86400)
        XCTAssertNil(try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(endpoint: endpoint, targetSessionID: Self.targetID(0), expectedReference: Self.laneReference(0))))
    }

    func testEachOperationCapsTheHorizonWhileRepeatedOperationsExtendIndefinitely() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )

        XCTAssertEqual(AgentSessionLinkAutoWakeSnooze.defaultDurationSeconds, 600)
        XCTAssertEqual(AgentSessionLinkAutoWakeSnooze.minimumDurationSeconds, 60)
        XCTAssertEqual(AgentSessionLinkAutoWakeSnooze.maximumDurationSeconds, 86400)

        let first = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: AgentSessionLinkAutoWakeSnooze.defaultDurationSeconds),
            origin: .user
        ))
        XCTAssertEqual(first.change, .snoozed)
        XCTAssertEqual(first.projection?.remainingSeconds, 600)

        // A shorter operation cannot shorten a live snooze, and cannot take over its origin.
        let shorter = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 60),
            origin: .agent
        ))
        XCTAssertEqual(shorter.change, .alreadySnoozed)
        XCTAssertEqual(shorter.projection?.remainingSeconds, 600)
        XCTAssertEqual(shorter.projection?.origin, .user)

        clock.advanceWithoutFiring(seconds: 300)
        let extended = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 86400),
            origin: .agent
        ))
        XCTAssertEqual(extended.change, .extended)
        XCTAssertEqual(extended.projection?.remainingSeconds, 86400)
        XCTAssertEqual(extended.projection?.origin, .agent, "moving the deadline takes over the origin")

        clock.advanceWithoutFiring(seconds: 300)
        let againExtended = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 86400),
            origin: .user
        ))
        XCTAssertEqual(againExtended.change, .extended)
        XCTAssertEqual(
            againExtended.projection?.remainingSeconds,
            86400,
            "no single operation ever leaves more than 24 hours on the clock"
        )
        XCTAssertEqual(againExtended.projection?.origin, .user)

        // Out-of-range requests are clamped rather than silently creating an unbounded horizon.
        let clampedLow = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            laneIndex: 1,
            command: .set(durationSeconds: 5)
        ))
        XCTAssertEqual(clampedLow.projection?.remainingSeconds, 60)
        clock.advanceWithoutFiring(seconds: 60)
        let clampedHigh = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            laneIndex: 1,
            command: .set(durationSeconds: 100_000)
        ))
        XCTAssertEqual(clampedHigh.projection?.remainingSeconds, 86400)
    }

    func testSnoozeMutationRefusesAStaleGenerationWrongTargetOrRetiredObserver() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])

        XCTAssertEqual(
            snoozeFailure(mutateSnooze(
                fixture,
                endpoint: endpoint,
                referenceGeneration: 2,
                command: .set(durationSeconds: 600)
            )),
            .staleReference,
            "a relinked generation is a different lane, not the same one"
        )
        XCTAssertEqual(
            snoozeFailure(fixture.viewModel.linkExecutionRuntime.agentSessionLinkMutateAutoWakeSnooze(
                endpoint: endpoint,
                targetSessionID: Self.targetID(1),
                expectedReference: Self.laneReference(0),
                command: .set(durationSeconds: 600),
                origin: .agent
            )),
            .staleReference,
            "the named target must be the target this reference actually names"
        )
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: endpoint.windowID,
            workspaceID: endpoint.workspaceID,
            tabID: endpoint.tabID,
            sessionID: endpoint.sessionID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration &+ 1
        )
        XCTAssertEqual(
            snoozeFailure(mutateSnooze(
                fixture,
                endpoint: superseded,
                command: .set(durationSeconds: 600)
            )),
            .observerUnavailable,
            "an in-place rebind keeps the session UUID; it must not keep the policy surface"
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty, "no refusal mutated state")

        // Set requires effective selection; clear stays available after deselection.
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.oversight.autoWakeTargetSessionIDs = [Self.targetID(0)]
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        XCTAssertEqual(
            snoozeFailure(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))),
            .laneNotEffectivelySelected
        )
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "a deselected lane keeps its live snooze rather than silently losing it"
        )
        XCTAssertEqual(
            try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear)).change,
            .cleared
        )
    }

    func testUnlinkAndRelinkLeaveTheNewGenerationUnsnoozed() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        // Unlink: the reference is no longer current, so the record is pruned by the next publication.
        try publishLane(
            fixture,
            linkSetRevision: 2,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [1],
            selectedTargetIndices: [1]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken)

        // Relink under a new generation: the replacement lane starts unsnoozed, and the retired
        // generation is not readable through it.
        try publishLane(
            fixture,
            linkSetRevision: 3,
            queueRevision: 3,
            targetIndices: [],
            laneIndices: [0],
            referenceGeneration: 2
        )
        XCTAssertNil(try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(
            endpoint: endpoint,
            targetSessionID: Self.targetID(0),
            expectedReference: Self.laneReference(0, generation: 2)
        )))
        XCTAssertEqual(
            snoozeFailure(mutateSnooze(
                fixture,
                endpoint: endpoint,
                referenceGeneration: 1,
                command: .set(durationSeconds: 600)
            )),
            .staleReference
        )
    }

    func testRebindAndTeardownRetireSnoozeStateAndItsDeadlineToken() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        // A record filed under a superseded incarnation of the same session UUID.
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: endpoint.windowID,
            workspaceID: endpoint.workspaceID,
            tabID: endpoint.tabID,
            sessionID: endpoint.sessionID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration &+ 1
        )
        let supersededKey = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: superseded,
            reference: Self.laneReference(0)
        )
        fixture.session.oversight.autoWakeSnoozes[supersededKey] =
            AgentSessionLinkAutoWakeSnoozeRecord(
                key: supersededKey,
                deadline: ContinuousClock.now.advanced(by: .seconds(600)),
                origin: .agent
            )

        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPruneAutoWakeSnoozeState()
        XCTAssertNil(
            fixture.session.oversight.autoWakeSnoozes[supersededKey],
            "a replacement incarnation never inherits its predecessor's suppression"
        )
        XCTAssertEqual(fixture.session.oversight.autoWakeSnoozes.count, 1)
        XCTAssertNotNil(fixture.session.oversight.snoozeTaskToken)

        fixture.session.cancelEphemeralRuntimeState()
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken)
        XCTAssertNil(fixture.session.oversight.snoozeDeadlineTask)
    }

    /// Snooze suppresses *admission*, not delivery: another lane's wake still ships the snoozed lane's
    /// update, and the accepted row names it because it was rendered.
    func testAnUnsnoozedLaneAdmitsAndDeliversTheSnoozedLanesUpdate() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [0, 1],
            laneIndices: [0, 1],
            edgeSequenceOffset: 10,
            selectedTargetIndices: [0, 1]
        )
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "an unsnoozed lane admits the unchanged canonical batch"
        )
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        let delivered = try Set(XCTUnwrap(claim.passive).receipt.deliveredStatuses.map(\.reference))
        XCTAssertTrue(
            delivered.contains(Self.laneReference(0)),
            "the canonical batch is never filtered by snooze state"
        )
        XCTAssertTrue(delivered.contains(Self.laneReference(1)))

        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
        let row = try XCTUnwrap(fixture.session.items.first { $0.id == reserved.wakeID })
        XCTAssertEqual(
            row.laneUpdateDisplayAttribution?.attributedLaneCount,
            2,
            "the accepted row names every delivered lane, hitchhikers included"
        )
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "delivering a snoozed lane's update does not clear its snooze"
        )
    }

    func testPureOverflowCannotAdmitWhileAnyLiveLaneIsSnoozed() throws {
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
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0, 1],
            overflow: 2,
            selectedTargetIndices: [0, 1]
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "unattributed overflow may have come from the lane the user just silenced"
        )

        _ = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear))
        XCTAssertNotNil(
            fixture.session.oversight.pendingAutoWake,
            "with every live lane selected and unsnoozed, overflow admits on its own again"
        )
    }

    func testASnoozeDuringDispatchSucceedsWithoutRetractingThePhysicalCall() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var dispatching = reserved
        dispatching.phase = .dispatching
        dispatching.attemptedFingerprint = reserved.wakeFingerprint
        dispatching.physicalOutcome = .ambiguous
        dispatching.task = nil
        fixture.session.oversight.pendingAutoWake = dispatching

        let outcome = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(outcome.change, .snoozed)
        XCTAssertTrue(outcome.currentDispatchAlreadyStarted)
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.phase,
            .dispatching,
            "a snooze applies to later admission and never retracts a call that may be in flight"
        )

        let cleared = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear))
        XCTAssertEqual(cleared.change, .cleared)
        XCTAssertTrue(cleared.currentDispatchAlreadyStarted)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
    }

    func testASnoozeRetractsAPreparingWakeAndTheFinalFenceThenRefusesIt() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.phase,
            .cancelledBeforeDispatch,
            "preparation owns the only finalizer that can prove no transport call happened"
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

    /// Clearing a snooze that retracted a *preparing* wake must not dismantle the provider fence.
    ///
    /// The tombstone is what keeps an in-flight provider path fenced: providers mint their own
    /// dispatch IDs, and `agentSessionLinkEffectiveDispatchID` rewrites one to the wake's identity
    /// only while an attempt exists in a dispatch phase. Retiring the tombstone to make room for a
    /// successor therefore looks like tidying up and is actually an unfencing — the still-preparing
    /// call would take the ordinary-dispatch early return and deliver the snoozed lane with no claim
    /// and no provenance row. The reevaluation a clear owes is replayed after the tombstone's own
    /// finalizer settles instead.
    func testClearingASnoozeWhileAWakePreparesKeepsTheProviderFenceIntact() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        _ = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear))
        // Still tombstoned, still the same identity: the clear reevaluated, and reevaluating is not a
        // licence to release a fence a provider call may still be behind.
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // The load-bearing consequence: a provider's *own* dispatch ID is still rewritten to the
        // wake's, so the fence still sees it and still refuses.
        let providerDispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkEffectiveDispatchID(
                for: fixture.session,
                dispatchID: providerDispatchID
            ).autoWakeID,
            reserved.wakeID
        )
        // Asserted before the acquire, which legitimately spends the tombstone: the teardown-safe
        // restatement of the same rule has to see it too, or a teardown mid-dispatch becomes the one
        // path that lets an empty wake turn through.
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(
            fixture.session,
            providerDispatchID
        ))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: providerDispatchID
        ))
        let successor = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "spending the tombstone must drain the clear reevaluation it absorbed"
        )
        XCTAssertNotEqual(successor.wakeID, reserved.wakeID)

        // The successor absorbs later queue movement rather than creating a second reservation.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, successor.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.queueRevision, 2)
    }

    /// Losing the admission basis a *second* time must not release the fence.
    ///
    /// The sibling test above clears the snooze, which restores the basis and never reaches the
    /// basis-lost path — so it passes either way. This one keeps the lane snoozed and publishes
    /// again, which is the ordinary case: `cancel` is not idempotent across phases, and a second
    /// cancel of an already-tombstoned attempt falls through to clearing the slot. That would delete
    /// the dispatch-ID rewrite while a provider path is still preparing, and the snoozed lane would
    /// then wake the model unfenced — no claim, no provenance row.
    func testLosingTheAdmissionBasisAgainWhileTombstonedKeepsTheFence() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // The snoozed lane goes on being noisy. Every one of these re-drives the absorb branch and
        // finds no admission basis, because the only selected lane is still snoozed.
        for (offset, revision) in [(10, UInt64(2)), (20, 3)] {
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: revision,
                edgeSequenceOffset: UInt64(offset)
            )
            XCTAssertEqual(
                fixture.session.oversight.pendingAutoWake?.wakeID,
                reserved.wakeID,
                "the tombstone must survive a repeated basis loss"
            )
            XCTAssertEqual(
                fixture.session.oversight.pendingAutoWake?.phase,
                .cancelledBeforeDispatch
            )
        }
        // An extension re-drives it too, and so does an idempotent repeat.
        for command in [
            AgentSessionLinkAutoWakeSnoozeCommand.set(durationSeconds: 1200),
            .set(durationSeconds: 60)
        ] {
            _ = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: command))
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        }

        // The consequence the fence exists for: a provider's own dispatch ID still resolves to the
        // wake, so the still-preparing call is still refused.
        let providerDispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkEffectiveDispatchID(
                for: fixture.session,
                dispatchID: providerDispatchID
            ).autoWakeID,
            reserved.wakeID
        )
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(
            fixture.session,
            providerDispatchID
        ))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: providerDispatchID
        ))
    }

    /// Kept for the acquire-side settlement of an explicitly identified wake.
    func testAcquiringATombstonedWakeByItsOwnIdentityRefusesAndReleasesIt() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // The acquire path is the one place a tombstone is released synchronously: the provider
        // reached its transport boundary, was refused, and the identity is spent.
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

    /// Many records, one task: even a cancelled predecessor resumed normally cannot re-arm or
    /// expire the replacement's records. This exercises cancellation, not token-only invalidation.
    func testOneNearestDeadlineTaskSurvivesExtensionAndACancelledDeadlineCannotRearmItsReplacement() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, laneIndex: 1, command: .set(durationSeconds: 1200))
        )
        let firstDeadline = clock.instant.advanced(by: .seconds(600))
        // Cancellation reaps clock sleepers asynchronously; a yield budget is not a drain.
        try await AsyncTestWait.waitUntil("two records to share only the nearest deadline") {
            await MainActor.run { clock.pendingDeadlines == [firstDeadline] }
        }
        let firstToken = try XCTUnwrap(fixture.session.oversight.snoozeTaskToken)
        let firstTask = try XCTUnwrap(fixture.session.oversight.snoozeDeadlineTask)
        let resumedBeforeExtension = clock.resumedSleepCount
        let replacementDeadline = clock.instant.advanced(by: .seconds(1200))
        let extendedDeadline = clock.instant.advanced(by: .seconds(3600))

        // No suspension between cancellation and firing: the old sleeper resumes successfully
        // before its asynchronous cancellation cleanup can reap it.
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 3600))
        )
        let replacementToken = try XCTUnwrap(fixture.session.oversight.snoozeTaskToken)
        XCTAssertNotEqual(replacementToken, firstToken)
        clock.advance(seconds: 600)
        XCTAssertEqual(clock.resumedSleepCount, resumedBeforeExtension + 1, "the superseded sleeper actually resumed")
        await firstTask.value

        try await AsyncTestWait.waitUntil("the replacement deadline and cancelled sleepers to settle") {
            await MainActor.run { clock.pendingDeadlines == [replacementDeadline] }
        }
        XCTAssertEqual(
            fixture.session.oversight.snoozeTaskToken,
            replacementToken,
            "the completed cancelled task cannot re-arm the replacement"
        )
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            2,
            "the cancelled 600s arming cannot expire the records its replacement owns"
        )

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("the surviving deadline to expire only the due record") {
            await MainActor.run {
                fixture.session.oversight.autoWakeSnoozes.count == 1
                    && clock.pendingDeadlines == [extendedDeadline]
            }
        }
        XCTAssertNotNil(
            fixture.session.oversight.autoWakeSnoozes[AgentSessionLinkAutoWakeSnoozeKey(
                observerEndpoint: endpoint,
                reference: Self.laneReference(0)
            )],
            "the extended record survives its predecessor's deadline"
        )
        XCTAssertNotNil(
            fixture.session.oversight.snoozeTaskToken,
            "a remaining record keeps exactly one armed deadline"
        )
    }

    // MARK: - Routine wake interval and Wake now

    /// Deferred routine content is not consumed, and its own deadline releases it without another
    /// target edge — which is the whole difference between an interval and a dropped update.
    func testRoutineIntervalDefersRoutineWakesAndExpiresWithoutAnotherPublication() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "routine content inside the interval reserves nothing"
        )
        let intervalDeadline = clock.instant.advanced(by: .seconds(300))
        try await AsyncTestWait.waitUntil("only the shared deadline to carry the interval") {
            await MainActor.run { clock.pendingDeadlines == [intervalDeadline] }
        }
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.entries.count,
            1,
            "deferral is admission-only: the queue still holds the update"
        )

        clock.advance(seconds: 300)
        try await AsyncTestWait.waitUntil("the interval deadline to re-drive the retained snapshot") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake != nil }
        }
        let admitted = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(admitted.admissionBasis, .routineStatusOrOverflow)
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.queueRevision,
            1,
            "no second publication was required"
        )
    }

    /// The interval measures from the transport boundary: stamped once per attempt, stamped even
    /// while limiting is off, and never stamped by a dispatch that provably did not happen.
    func testOversightWakesStampOnlyTheirFirstPhysicalAcquisition() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        XCTAssertFalse(fixture.session.oversight.routineWakeIntervalEnabled)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(fixture.session.oversight.lastOversightWakeDispatch, "reservation stamps nothing")

        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: reserved.wakeID))
        let stamped = try XCTUnwrap(fixture.session.oversight.lastOversightWakeDispatch)
        XCTAssertEqual(stamped.instant, clock.instant)
        XCTAssertEqual(stamped.observerEndpoint, reserved.observerEndpoint)

        clock.advanceWithoutFiring(seconds: 120)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(
            fixture.session.oversight.lastOversightWakeDispatch,
            stamped,
            "a re-entrant acquire for the same dispatch must not restamp"
        )

        let notAttempted = try makeFixture()
        installSnoozeClock(notAttempted)
        try publishInventory(notAttempted, revision: 1)
        notAttempted.session.oversight.autoWakeOnUpdates = true
        try publishLane(notAttempted, linkSetRevision: 1, queueRevision: 1)
        let pending = try XCTUnwrap(notAttempted.session.oversight.pendingAutoWake)
        notAttempted.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: notAttempted.session,
            dispatchID: .autoWake(wakeID: pending.wakeID)
        )
        XCTAssertNil(
            notAttempted.session.oversight.lastOversightWakeDispatch,
            "a definite no-call leaves the interval untouched"
        )
    }

    /// Purposeful attention admits inside the window without changing the preference, and its own
    /// dispatch restarts the interval like any other oversight wake.
    func testPurposefulAttentionBypassesTheRoutineIntervalAndRestartsIt() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertAttentionBypassesRoutineInterval(reason)
        }
    }

    private func assertAttentionBypassesRoutineInterval(_ reason: AttentionReason) throws {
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

    /// Enabling the limit is a policy change like selection or snooze: it retracts a merely scheduled
    /// routine attempt, and it must never clear a tombstone that still fences a provider path.
    func testEnablingTheIntervalRetractsAScheduledRoutineWakeButNeverATombstone() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)

        fixture.session.oversight.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: endpoint,
            instant: clock.instant
        )
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetRoutineWakeInterval(
            enabled: true,
            seconds: 300,
            for: endpoint
        ))
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a scheduled routine attempt loses its basis to the new limit"
        )

        let fenced = try makeFixture()
        let fencedClock = installSnoozeClock(fenced)
        try publishInventory(fenced, revision: 1)
        fenced.session.oversight.autoWakeOnUpdates = true
        let fencedEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fenced.viewModel,
            tabID: fenced.tabID
        )
        try publishLane(fenced, linkSetRevision: 1, queueRevision: 1)
        var preparing = try XCTUnwrap(fenced.session.oversight.pendingAutoWake)
        preparing.task?.cancel()
        preparing.task = nil
        preparing.phase = .preparingDispatch
        fenced.session.oversight.pendingAutoWake = preparing
        fenced.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: fencedEndpoint,
            reason: .eligibilityLost
        )
        XCTAssertEqual(
            fenced.session.oversight.pendingAutoWake?.phase,
            .cancelledBeforeDispatch
        )

        fenced.session.oversight.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: fencedEndpoint,
            instant: fencedClock.instant
        )
        for seconds in [300, 900] {
            XCTAssertTrue(fenced.viewModel.agentSessionLinkSetRoutineWakeInterval(
                enabled: true,
                seconds: seconds,
                for: fencedEndpoint
            ))
            XCTAssertEqual(
                fenced.session.oversight.pendingAutoWake?.phase,
                .cancelledBeforeDispatch,
                "repeated interval changes must not clear the transport fence"
            )
        }
    }

    /// The user's own one-shot processes what routine policy is refusing, and changes none of it.
    func testWakeNowProcessesDeselectedAndSnoozedLanesWithoutChangingPolicy() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        fixture.session.oversight.autoWakeOnUpdates = false
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10,
            selectedTargetIndices: []
        )
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "precondition: selection, snooze, and the interval all refuse this content"
        )

        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .scheduled
        )
        let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(manual.isManual)
        XCTAssertNil(manual.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)
        XCTAssertTrue(fixture.session.oversight.autoWakeTargetSessionIDs.isEmpty)
        XCTAssertEqual(fixture.session.oversight.autoWakeSnoozes.count, 1, "the snooze is untouched")
        XCTAssertTrue(fixture.session.oversight.routineWakeIntervalEnabled)
        XCTAssertEqual(fixture.session.oversight.routineWakeIntervalSeconds, 300)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
    }

    /// Wake now answers for the instant it was clicked: it never queues itself behind a busy turn and
    /// never adds a second reservation.
    func testWakeNowRefusesBusyObserversAndRepeatedClicks() throws {
        let empty = try makeFixture()
        try publishInventory(empty, revision: 1)
        let emptyEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            empty.viewModel,
            tabID: empty.tabID
        )
        XCTAssertEqual(
            empty.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: emptyEndpoint),
            .refused(.noPendingUpdates)
        )
        XCTAssertNil(empty.session.oversight.pendingAutoWake)

        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        fixture.session.runState = .running
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .refused(.sessionBusy)
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a busy refusal stores nothing to run later"
        )

        fixture.session.runState = .idle
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .scheduled
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .refused(.alreadyWaking)
        )
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.wakeID,
            reserved.wakeID,
            "a second click cannot replace the reservation the first one made"
        )
    }

    /// Manual permission is scoped to its own attempt: it processes a shape that already failed, and
    /// leaves that failure suppressed for every later automatic publication.
    func testManualWakeIgnoresFailureSuppressionWithoutClearingIt() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let failedShape = reserved.wakeFingerprint
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
        fixture.session.oversight.suppressWake(failedShape, producerWakeID: UUID())

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "precondition: the automatic path is suppressed for this exact shape"
        )

        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .scheduled
        )
        XCTAssertTrue(try XCTUnwrap(fixture.session.oversight.pendingAutoWake).isManual)
        XCTAssertEqual(
            fixture.session.oversight.suppressedWakeFingerprint,
            failedShape,
            "the manual attempt ignores suppression without clearing it"
        )

        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 3)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "manual permission dies with its attempt rather than re-arming automatic retries"
        )
    }

    func testManualWakeRetriesSuppressedAttentionThroughPhysicalAcquisition() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [attention]
        )
        let failedShape = try XCTUnwrap(fixture.session.oversight.pendingAutoWake).wakeFingerprint
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
        fixture.session.oversight.suppressWake(failedShape, producerWakeID: UUID())

        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: manual.wakeID))
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failedShape)
    }

    func testManualWakePhysicalFailurePreservesAutomaticSuppression() throws {
        for hasPriorSuppression in [false, true] {
            let fixture = try makeFixture()
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = false
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
            let original = hasPriorSuppression ? try XCTUnwrap(
                fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
            ).wakeEligibilityFingerprint : nil
            fixture.session.oversight.suppressWake(original, producerWakeID: UUID())
            try publishLane(
                fixture, linkSetRevision: 1, queueRevision: 2,
                edgeSequenceOffset: 1, selectedTargetIndices: []
            )
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
            let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            XCTAssertNotEqual(manual.wakeFingerprint, original)
            XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: manual.wakeID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
                for: fixture.session, dispatchID: .autoWake(wakeID: manual.wakeID)
            )
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(
                fixture.session.oversight.suppressedWakeFingerprint, original,
                "manual failure must preserve automatic suppression, including nil"
            )
        }
    }

    func testManualWakeBecomingBusyRedrivesAbsorbedAttention() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let task = try XCTUnwrap(manual.task)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 2,
            selectedTargetIndices: [], attentionRequests: [Self.attentionRequest(0)]
        )
        fixture.session.runState = .running
        await task.value
        let successor = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotEqual(successor.wakeID, manual.wakeID)
        XCTAssertFalse(successor.isManual)
        XCTAssertNotNil(successor.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(fixture.session.runState, .running, "attention must wait for readiness, not interrupt")
    }

    func testManualWakeCannotAdmitAReplacementQueueEpoch() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.admissionBasis, .manual)

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            selectedTargetIndices: [],
            queueEpoch: UUID()
        )
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "the new epoch requires ordinary admission")
    }

    func testRoutineCountdownOnlyAppearsForOtherwiseEligiblePendingContent() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        func projection() -> AgentMonitorPendingUpdates {
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPendingUpdatesProjection(for: endpoint, outbound: [])
        }
        XCTAssertNil(projection().routineWakeDeferredUntil, "an empty queue schedules no wake")
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertEqual(projection().routineWakeDeferredUntil, clock.wallNow.addingTimeInterval(300))

        fixture.session.runState = .running
        XCTAssertNil(projection().routineWakeDeferredUntil, "busy is another gate")
        fixture.session.runState = .idle
        fixture.session.oversight.autoWakeOnUpdates = false
        XCTAssertNil(projection().routineWakeDeferredUntil, "deselected content cannot promise a wake")
        fixture.session.oversight.autoWakeOnUpdates = true
        try fixture.session.oversight.suppressWake(XCTUnwrap(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
        ).wakeEligibilityFingerprint, producerWakeID: UUID())
        XCTAssertNil(projection().routineWakeDeferredUntil, "failure suppression has no timed retry")
        fixture.session.oversight.clearWakeSuppression()
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        XCTAssertNil(projection().routineWakeDeferredUntil, "an existing attempt is not a countdown")
    }

    // MARK: - Routine wake interval helpers

    /// Turns the limit on with a stamp that makes it currently deferring.
    private func enableRoutineInterval(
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
    private func driveToPhysicalDispatch(_ fixture: Fixture, wakeID: UUID) throws -> Bool {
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
    private func installSnoozeClock(_ fixture: Fixture) -> AgentSessionLinkAutoWakeSnoozeTestClock {
        let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
        fixture.session.oversight.snoozeClock = clock.clock
        return clock
    }

    private func mutateSnooze(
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

    private func requireSnoozeSuccess<Value>(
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

    private func snoozeFailure(
        _ result: Result<some Any, AgentSessionLinkAutoWakeSnoozeFailure>
    ) -> AgentSessionLinkAutoWakeSnoozeFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    /// Lets cancelled deadline tasks finish unwinding before their bookkeeping is asserted.
    private func settleSnoozeTasks() async {
        for _ in 0 ..< 20 {
            await Task.yield()
        }
    }

    func testBusyPeriodicObserverSkipsEligibilityButMaintainsPreparingAttempt() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        fixture.session.runState = .running
        var probes = 0
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in
            probes += 1
            return true
        }
        for _ in 0 ..< 20 {
            fixture.session.noteMonitorObservationInputsChanged()
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }
        await settleSnoozeTasks()
        XCTAssertEqual(probes, 0)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        fixture.session.runState = .completed
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        fixture.session.runState = .running
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in false }
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
    }

    func testPeriodicCommittedDeletionFencesPreparedProducerBeforeCleanup() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let host = LiveWindowEndpointHost()
        host.register(fixture.viewModel, windowID: endpoint.windowID)
        let bridge = AgentSessionLinkRuntimeBridge(authority: DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
            runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
        )), host: host)
        let registry = AgentSessionDeletionRegistry.shared
        let oldCommit = registry.commitObserver
        let oldChange = registry.changeObserver
        let oldInvalidation = AgentSessionLinkInvalidationSink.invalidateBinding
        let oldReadiness = AgentSessionLinkCandidateReadinessSignal.onChange
        let oldExact = AgentSessionLinkLocationInvalidationSink.refreshExactTargets
        let oldObserved = AgentSessionLinkLocationInvalidationSink.refreshObservedTargets
        bridge.attach(host: host)
        defer {
            registry.commitObserver = oldCommit
            registry.changeObserver = oldChange
            AgentSessionLinkInvalidationSink.invalidateBinding = oldInvalidation
            AgentSessionLinkCandidateReadinessSignal.onChange = oldReadiness
            AgentSessionLinkLocationInvalidationSink.refreshExactTargets = oldExact
            AgentSessionLinkLocationInvalidationSink.refreshObservedTargets = oldObserved
            fixture.session.oversight.retirePeriodicScheduling()
        }
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { bridge.isPeriodicWakeObserverLive(for: $0) }
        let failed = try registry.beginDurableDeletion(sessionID: fixture.sessionID)
        registry.didFailDurableDeletion(failed)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        // Hold the producer at the physical-dispatch boundary. Readiness reconciliation is
        // independently allowed to cancel it on deletion; that must not win this test's race.
        fixture.session.oversight.periodicObservation?.cancel()
        fixture.session.oversight.periodicObservation = nil
        let rawID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        _ = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText(
            "periodic", session: fixture.session, dispatchID: rawID
        )
        let gate = AutoWakeCatalogAuthorityGate()
        let cleanup = registry.commitObserver
        registry.commitObserver = { sessionID, origin, fileRemoved in
            _ = await gate.requirement()
            await cleanup?(sessionID, origin, fileRemoved)
        }
        let token = try registry.beginDurableDeletion(sessionID: fixture.sessionID)
        let deletion = Task { @MainActor in await registry.didCommitDurableDeletion(token) }
        await gate.waitUntilEntered()
        // Assert the contested state, so an unrelated inventory withdrawal cannot make this pass.
        XCTAssertTrue(registry.isPermanentlyDeleted(sessionID: fixture.sessionID))
        XCTAssertEqual(host.agentSessionLinkCandidates().first { $0.domainEndpoint == endpoint }?.isClosing, true)
        XCTAssertFalse(fixture.viewModel.agentSessionLinkPromptInventoryBySessionID[fixture.sessionID]?.inventory.isEmpty ?? true)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: rawID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        await gate.open()
        await deletion.value
    }

    // MARK: - Periodic idle scheduling and shared dispatch ownership

    func testGlobalPauseKeepsNoticesAndAllowsManualWakeOrNormalResume() throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        for useAttention in [false, true] {
            settings.setAutomaticWakesPaused(true, commit: false)
            let fixture = try makeFixture()
            let runtime = fixture.viewModel.linkExecutionRuntime
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            defer { runtime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost) }
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: 1,
                attentionRequests: useAttention ? [Self.attentionRequest(0)] : []
            )
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            let retained = try XCTUnwrap(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID])
            XCTAssertTrue(retained.hasDeliverableContent)
            XCTAssertNil(fixture.session.oversight.lastOversightWakeDispatch)

            if useAttention {
                XCTAssertEqual(runtime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
                let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                XCTAssertTrue(manual.isManual)
                XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: manual.wakeID))
                runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: .autoWake(wakeID: manual.wakeID))
            } else {
                settings.setAutomaticWakesPaused(false, commit: false)
                let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                XCTAssertFalse(wake.isManual)
                XCTAssertEqual(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID], retained)
                XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
            }
        }
    }

    func testGlobalPauseRejectsStaleKeepAliveDeadlineAndResumesWithFreshInterval() throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let (fixture, clock, endpoint) = try periodicFixture()
        let runtime = fixture.viewModel.linkExecutionRuntime
        defer { fixture.session.oversight.retirePeriodicScheduling() }
        let oldDeadline = try XCTUnwrap(fixture.session.oversight.periodicDeadline)
        let oldToken = try XCTUnwrap(fixture.session.oversight.periodicDeadlineToken)
        settings.setAutomaticWakesPaused(true, commit: false)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        clock.advanceWithoutFiring(seconds: 1800)
        runtime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: oldToken, deadline: oldDeadline)
        runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        settings.setAutomaticWakesPaused(false, commit: false)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
        XCTAssertNotEqual(fixture.session.oversight.periodicDeadlineToken, oldToken)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testGlobalPausePreservesInFlightWakeAndRoutineSpacing() throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: wake.wakeID))
        let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wake.wakeID)
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetRoutineWakeInterval(enabled: true, seconds: 300, for: endpoint))
        settings.setAutomaticWakesPaused(true, commit: false)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: dispatchID))
        runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: dispatchID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 1)
        clock.advanceWithoutFiring(seconds: 120)
        settings.setAutomaticWakesPaused(false, commit: false)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotNil(fixture.session.oversight.snoozeDeadlineTask, "Resume defers the retained update to the original spacing boundary")
    }

    func testUnlinkedKeepAliveReachesNativeProviderWithoutCatalog() async throws {
        // Startup can reload connection flags. Use the test runner's isolated defaults, never
        // a real CLI connection or the user's defaults, and restore the fixture flag on exit.
        let defaults = UserDefaults.standard
        let previousConnection = defaults.object(forKey: "ClaudeCodeConnected")
        defaults.set(true, forKey: "ClaudeCodeConnected")
        defer { defaults.set(previousConnection, forKey: "ClaudeCodeConnected") }
        let tabID = UUID()
        let controller = MonitorFakeNativeController()
        await controller.setImmediateReplyDuringSend(true)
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
    }

    func testKeepAliveProjectionDoesNotArmOrReplaceDeadlinesAcross300Chats() throws {
        let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
        var total = 0
        var armed = 0
        var liveSessions: [AgentTabSession] = []
        defer { liveSessions.forEach { $0.oversight.retirePeriodicScheduling() } }
        for window in 0 ..< 35 {
            let fixture = try makeFixture(catalogReady: false, windowID: window + 100)
            let viewModel = fixture.viewModel
            let runtime = viewModel.linkExecutionRuntime
            let scope = try XCTUnwrap(runtime.scope)
            let workspaceID = try XCTUnwrap(fixture.workspaceManager.activeWorkspaceID)
            let count = window < 20 ? 9 : 8
            let sessions = Dictionary(uniqueKeysWithValues: (0 ..< count).map { index in
                let session = index == 0 ? fixture.session : AgentTabSession(tabID: UUID())
                if index != 0 {
                    session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
                }
                session.hasLoadedPersistedState = true
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.oversight.snoozeClock = clock.clock
                session.oversight.periodicIdleWakeEnabled = index.isMultiple(of: 2)
                session.oversight.periodicIdleWakeAllowsStandalone = session.oversight.periodicIdleWakeEnabled
                return (session.tabID, session)
            })
            scope.replaceSessions(sessions)
            viewModel.agentSessionLinkPeriodicObserverIsLive = { $0.windowID == window + 100 }
            if window.isMultiple(of: 7) { try publishInventory(fixture, revision: 1) }
            for session in sessions.values {
                liveSessions.append(session)
                total += 1
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: session.tabID)
                XCTAssertEqual(viewModel.makeStatusPillsSnapshot(subject: .tab(session.tabID)).keepAlive?.endpoint, endpoint)
                XCTAssertNil(session.oversight.periodicDeadlineTask, "Projection is not an arming event")
                runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
                let token = session.oversight.periodicDeadlineToken
                if session.oversight.periodicIdleWakeEnabled {
                    armed += 1
                    XCTAssertNotNil(token)
                    XCTAssertNotNil(session.oversight.periodicDeadlineTask)
                } else {
                    XCTAssertNil(token)
                    XCTAssertNil(session.oversight.periodicDeadlineTask)
                }
                for _ in 0 ..< 3 {
                    _ = viewModel.makeStatusPillsSnapshot(subject: .tab(session.tabID))
                }
                XCTAssertEqual(session.oversight.periodicDeadlineToken, token)
                XCTAssertNil(session.oversight.pendingAutoWake)
            }
        }
        XCTAssertEqual(total, 300)
        XCTAssertEqual(armed, 160)
    }

    func testLegacyKeepAliveRequiresLiveOversightUntilExplicitlyEnabledForStandaloneUse() throws {
        let fixture = try makeFixture(catalogReady: false)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let clock = installSnoozeClock(fixture)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { $0 == endpoint }
        let session = fixture.session
        session.oversight.periodicIdleWakeEnabled = true
        session.oversight.periodicIdleWakeIntervalSeconds = 600
        defer { session.oversight.retirePeriodicScheduling() }

        runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertTrue(session.oversight.periodicIdleWakeRequiresOversight)
        XCTAssertNil(session.oversight.periodicDeadline, "An absent inventory cannot authorize a legacy wake")
        try publishInventory(fixture, revision: 1)
        let deadline = try XCTUnwrap(session.oversight.periodicDeadline)
        let token = try XCTUnwrap(session.oversight.periodicDeadlineToken)
        XCTAssertEqual(deadline, clock.instant.advanced(by: .seconds(600)))

        let hold = runtime.agentSessionLinkWithholdPromptInventory(for: endpoint)
        XCTAssertNil(session.oversight.periodicDeadline)
        runtime.agentSessionLinkReleasePromptInventoryHold(
            hold, for: endpoint, publishing: Self.inventory(observerSessionID: fixture.sessionID, revision: 2, targetCount: 0)
        )
        clock.advanceWithoutFiring(seconds: 600)
        runtime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: deadline)
        XCTAssertNil(session.oversight.periodicDeadline, "Removing the last link keeps the old setting dormant")
        XCTAssertNil(session.oversight.pendingAutoWake)
        XCTAssertTrue(runtime.setWakePolicy(.periodicIdle(.intervalSeconds(7200)), for: endpoint))
        XCTAssertTrue(session.oversight.periodicIdleWakeRequiresOversight)
        XCTAssertNil(session.oversight.periodicDeadline)

        XCTAssertTrue(runtime.setWakePolicy(.periodicIdle(.enabled(true)), for: endpoint))
        XCTAssertFalse(session.oversight.periodicIdleWakeRequiresOversight)
        XCTAssertEqual(session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(7200)))
        XCTAssertNil(session.oversight.pendingAutoWake)
    }

    private func periodicFixture() throws -> (Fixture, AgentSessionLinkAutoWakeSnoozeTestClock, DomainAgentSessionLinkEndpointIdentity) {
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
    private func reservePeriodic(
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

    func testPeriodicScheduledCancellationRedrivesPendingAttention() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 1,
            targetIndices: [], laneIndices: [0], attentionRequests: [attention]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetPeriodicIdleWake(.enabled(false), for: endpoint))
        let successor = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(successor.isPeriodic)
        XCTAssertNotNil(successor.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
    }

    func testPeriodicEarlyAdmissionRefusalRedrivesPendingAttention() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let periodic = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 1,
            targetIndices: [], laneIndices: [0], attentionRequests: [attention]
        )
        fixture.session.runState = .running
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkRunPeriodicAttempt(periodic, session: fixture.session)
        let successor = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(successor.isPeriodic)
        XCTAssertNotNil(successor.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(fixture.session.runState, .running, "attention admission must not interrupt the active turn")
    }

    func testPeriodicRetryRetainsIndependentInputAfterOverseerMessageWithdrawal() async throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let (fixture, clock, observer) = try periodicFixture()
        let session = fixture.session
        defer { session.oversight.retirePeriodicScheduling() }
        let runtime = fixture.viewModel.linkExecutionRuntime
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: observer)
        let ref = Self.laneReference(0)
        let source = Self.laneTargetEndpoint(0)
        let fence = DomainAgentSessionLinkRevocationFence()
        let grant = DomainAgentSessionLinkGrant(id: ref.linkID, generation: ref.generation, observer: observer, target: source, createdAt: .distantPast, capabilities: [.poll])
        runtime.test_agentSessionLinkOverseerMessageProof = { _ in
            .init(grant: grant, fence: fence, consent: nil, now: { .distantPast })
        }
        let message = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 1),
            sourceEndpoint: source, observerEndpoint: observer, queuedAt: .distantPast, body: "Withdraw before retry"
        )
        runtime.agentSessionLinkPublishPassiveStatusNotices(Self.laneSnapshot(
            observerEndpoint: observer, targetIndices: [], laneIndices: [0], overseerMessages: [message]
        ), to: observer)
        session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let id = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        let monitoring = runtime.agentSessionLinkDecoratedProviderText(
            AgentSessionLinkExecutionRuntime.periodicWakeMessage, session: session, dispatchID: id
        )
        let claim = try XCTUnwrap(monitoring.claim)
        XCTAssertEqual(claim.dispatchID.autoWakeID, wakeID)
        let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: id))
        let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: id, claim: claim, proof: proof)
        let original = try XCTUnwrap(released.claim)
        XCTAssertEqual(original.overseerMessage?.occurrence, message.occurrence)
        XCTAssertNil(released.routineQuietMode)
        XCTAssertNil(released.appendingPeriodicQuietInstruction(for: .antigravity))
        XCTAssertNil(released.appendingPeriodicQuietInstruction(for: .codexExec))
        fence.revoke()
        XCTAssertThrowsError(try runtime.agentSessionLinkRetryPendingBaseline(
            for: session, dispatchID: .codexNativeSend(UUID()), claim: original, proof: proof
        ))
        settings.setAutomaticWakesPaused(true, commit: false)
        let retry = try runtime.agentSessionLinkRetryPendingBaseline(for: session, dispatchID: id, claim: original, proof: proof)
        XCTAssertNil(retry?.overseerMessage)
        XCTAssertNil(retry?.passive)
        session.oversight.periodicIdleWakeEnabled = false
        XCTAssertThrowsError(try runtime.agentSessionLinkRetryPendingBaseline(for: session, dispatchID: id, claim: original, proof: proof))
    }

    func testAntigravityPeriodicClaimlessReleaseUsesCapturedTokenAndRepeatIsOrdinary() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        fixture.session.selectedAgent = .antigravity
        seedMarkerLifetimeBaseline(fixture)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let natural = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .headlessRun(runID: UUID())))
        runtime.acceptAgentSessionLinkPromptClaim(natural)
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let owner = fixture.session.beginRunAttempt(source: "test.periodic.token")
        fixture.session.runState = .running
        let rawID = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: owner.attemptID)
        let monitoring = runtime.agentSessionLinkDecoratedProviderText(AgentSessionLinkExecutionRuntime.periodicWakeMessage, session: fixture.session, dispatchID: rawID)
        XCTAssertNil(monitoring.claim)
        let proof = await runtime.agentSessionLinkProveProviderInput(for: fixture.session, claim: nil)
        XCTAssertEqual(proof.routineQuietMode, .exactZeroToolToken)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
        let released = runtime.agentSessionLinkHandoffProviderInput(for: fixture.session, dispatchID: rawID, claim: nil, proof: proof)
        XCTAssertEqual(released.routineQuietMode, .exactZeroToolToken)
        XCTAssertTrue(released.text(AgentSessionLinkExecutionRuntime.periodicWakeMessage).contains("reply with exactly [rp:noop]"))
        XCTAssertEqual(fixture.session.quietLedger.routineWakeID(owner: owner), wakeID)
        XCTAssertFalse(fixture.session.liveItemIDs.contains(wakeID))
        let repeatRelease = runtime.agentSessionLinkHandoffProviderInput(for: fixture.session, dispatchID: rawID, claim: nil, proof: proof)
        XCTAssertNil(repeatRelease.routineQuietMode)
        XCTAssertTrue(fixture.session.quietLedger.hasOrdinaryOccurrence(owner: owner))
    }

    func testPeriodicEmptyQueueAcquiresAndAcceptsWithoutAClaimOrRoutineStamp() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let natural = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(natural)
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake?.queue)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let rawID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let monitoring = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText(
            AgentSessionLinkExecutionRuntime.periodicWakeMessage, session: fixture.session, dispatchID: rawID
        )
        XCTAssertNil(monitoring.claim)
        XCTAssertFalse(monitoring.mustAbortDispatch)
        XCTAssertEqual(monitoring.dispatchContext?.dispatchID.autoWakeID, wakeID)
        XCTAssertEqual(monitoring.text, AgentSessionLinkExecutionRuntime.periodicWakeMessage)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
        XCTAssertNil(fixture.session.oversight.lastOversightWakeDispatch)
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(session: fixture.session, context: monitoring.dispatchContext, claim: nil)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(fixture.session.items.isEmpty)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
    }

    func testPeriodicIdleBaselineDoesNotSlideAndBusyExpiryHasNoBacklog() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let original = try XCTUnwrap(fixture.session.oversight.periodicDeadline)
        let token = try XCTUnwrap(fixture.session.oversight.periodicDeadlineToken)
        clock.advanceWithoutFiring(seconds: 300)
        fixture.session.noteMonitorObservationInputsChanged()
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, original)
        fixture.session.runState = .running
        fixture.session.runState = .completed // Both edges occur before deferred Combine delivery.
        XCTAssertNil(fixture.session.oversight.periodicDeadlineToken)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
        clock.advanceWithoutFiring(seconds: 300)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: original)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testPeriodicTombstoneRejectsLateProducerAndForeignRefusalCannotRetireIt() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let producer = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        _ = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: producer)
        fixture.session.oversight.periodicIdleWakeEnabled = false
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        let foreign = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: foreign)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: producer))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: producer)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testPeriodicAcceptanceReleasesWaitingContinuationBeforeNotificationReevaluation() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let natural = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(natural)
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let raw = AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID())
        let monitoring = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        XCTAssertNil(monitoring.claim)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
        let waiting = Task { @MainActor in
            try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5)
        }
        for _ in 0 ..< 20 where fixture.session.instructionContinuation == nil {
            await Task.yield()
        }
        XCTAssertNotNil(fixture.session.instructionContinuation)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.admissionBasis, .periodic)
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(session: fixture.session, context: monitoring.dispatchContext, claim: nil)
        let notification = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(notification.isPeriodic)
        let response = try await waiting.value
        guard case .laneUpdateAutoWake = response.origin else { return XCTFail("notification must resume the waiting continuation") }
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertNil(fixture.session.oversight.periodicDeadlineToken)
        XCTAssertFalse(fixture.session.items.contains { $0.kind == .user })
    }

    func testPeriodicFinalizerWaitsForDelayedProducerBeforeRetiringTombstone() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let raw = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        _ = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        let gate = AutoWakeCatalogAuthorityGate()
        let producer = Task { @MainActor in
            _ = await gate.requirement()
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
        }
        fixture.session.oversight.pendingAutoWake?.periodicProducerTask = producer
        fixture.session.oversight.pendingAutoWake?.periodicStartReturned = true
        fixture.session.oversight.periodicIdleWakeEnabled = false
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        let finalizer = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSessionLinkAwaitPhysicalDispatchSettlement(wakeID: wakeID, endpoint: endpoint)
        }
        await gate.waitUntilEntered()
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(fixture.session, raw), "lost VM must still fail closed")
        await gate.open()
        await finalizer.value
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
    }

    func testAntigravityIntegratedRunnerCertifiesSuccessiveClaimlessPeriodicWakes() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        fixture.session.selectedAgent = .antigravity
        fixture.session.providerSessionID = "restored"
        seedMarkerLifetimeBaseline(fixture)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuietPeriodicACP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: ["ACP_LOAD": "1", "ACP_REPLY_TO_QUIET_TOKEN": "1"])
        provider.usesDefaultNormalizer = true
        let harness = AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            acpProviderFactory: { _, _ in provider }, workspacePath: directory.path,
            sessionLinkHost: fixture.viewModel, replayTranscript: true,
            antigravityHostIsDrained: { runID in !ServerNetworkManager.shared.hasPendingToolCardObservations(windowID: endpoint.windowID, runID: runID) }
        )
        let runtime = fixture.viewModel.linkExecutionRuntime
        let membership = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .headlessRun(runID: UUID())))
        runtime.acceptAgentSessionLinkPromptClaim(membership)
        var firstController: ACPAgentSessionController?
        for ordinal in 1 ... 2 {
            runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
            let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
            let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
            await startup.value
            await fixture.session.agentTask?.value
            XCTAssertEqual(fixture.session.runState, .completed)
            XCTAssertEqual(provider.promptedMessages.count, ordinal)
            XCTAssertTrue(try XCTUnwrap(provider.promptedMessages.last).userMessage.contains("reply with exactly [rp:noop]"))
            XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: UInt64(ordinal), ordinaryThrough: 0))
            XCTAssertEqual(fixture.session.items.filter { $0.quietCheckInWakeID == wakeID }.map(\.text), ["[rp:noop]"])
            XCTAssertFalse(fixture.session.liveItemIDs.contains(wakeID))
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            if ordinal == 1 {
                firstController = try XCTUnwrap(fixture.session.acpController)
            } else {
                XCTAssertTrue(fixture.session.acpController === firstController)
            }
            fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        }
        await fixture.session.acpController?.shutdown()
    }

    func testPeriodicACPResumeFailurePreservesIdentityAndHandoffWithoutPrompting() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let (harness, provider, responseGate, directory) = try makePeriodicACPHarness(
            fixture, holdMethod: "unused", failLoad: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = responseGate
        fixture.session.selectedAgent = .openCode
        fixture.session.providerSessionID = "missing-original-session"
        fixture.session.pendingHandoff.payload = "Preserve user handoff"
        let handoff = fixture.session.pendingHandoff
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
        await startup.value
        XCTAssertEqual(fixture.session.providerSessionID, "missing-original-session")
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertTrue(provider.promptedMessages.isEmpty)
        XCTAssertEqual(harness.acceptedDispatchCount, 0)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        XCTAssertNil(fixture.session.acpController)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testPeriodicClaudeResumeFailureDoesNotStartFreshButUserRecoveryStillWorks() async throws {
        for (periodic, hasResources) in [(true, true), (false, true), (false, false)] {
            let (fixture, clock, endpoint) = try periodicFixture()
            if periodic { _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint) }
            else { fixture.session.oversight.retirePeriodicScheduling() }
            let controller = MonitorFakeNativeController()
            await controller.setRejectResume(true)
            let freshController = MonitorFakeNativeController()
            var creations = 0
            // The coordinator captures its concrete workspace owner during initialization.
            let manager = hasResources ? AgentSessionLinkEndpointTestSupport.makeWorkspace(
                tabID: fixture.tabID, name: "Claude resume recovery"
            ) : nil
            let workspaceID = try hasResources ? XCTUnwrap(manager?.activeWorkspaceID) : UUID()
            let host = AgentModeViewModel(
                testWindowID: -904,
                codexControllerFactory: { _, _, _, _, _, _ in fatalError("Claude recovery must not construct Codex") },
                claudeControllerFactory: { _, _, _, _ in
                    creations += 1
                    return creations == 1 ? controller : freshController
                },
                testPromptManager: manager?.promptViewModel,
                testWorkspaceManager: manager
            )
            host.test_setCurrentTabIDOverride(fixture.tabID)
            defer { withExtendedLifetime(manager) {} }
            let session = host.session(for: fixture.tabID)
            session.hasLoadedPersistedState = true
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertNil(session.operationAdmissionFailureMessage)
            session.oversight.pendingAutoWake = fixture.session.oversight.pendingAutoWake
            session.selectedAgent = .claudeCode
            session.providerSessionID = "missing-original-session"
            session.items.append(.init(kind: .user, text: "Preserve this recovery history"))
            let coordinator = host.claudeCoordinator
            let runID = UUID()
            session.installRunID(runID)
            let ownership = session.beginRunAttempt(source: "test.periodic.resume")
            let result = await coordinator.test_ensureClaudeNativeSession(
                session: session, intent: .runAttempt(ownership: ownership, runID: runID)
            )
            let originalAttempts = await controller.startOrResumeExistingSessionIDs
            let freshAttempts = await freshController.startOrResumeExistingSessionIDs
            let attempts = originalAttempts + freshAttempts
            if periodic {
                guard case .failed = result else { return XCTFail("periodic resume must fail closed: \(result)") }
                XCTAssertEqual(attempts, ["missing-original-session"])
                XCTAssertEqual(creations, 1)
                XCTAssertEqual(session.providerSessionID, "missing-original-session")
            } else if !hasResources {
                XCTAssertEqual(result, .superseded, "A bound-looking session without its workspace is not recovery admission")
                XCTAssertEqual(attempts, ["missing-original-session"])
                XCTAssertEqual(creations, 1)
                XCTAssertNil(session.pendingHandoff.payload)
                let messages = await freshController.sentMessages
                XCTAssertTrue(messages.isEmpty, "Missing resources must not start or replay into a fresh provider")
            } else {
                XCTAssertEqual(result, .ready)
                XCTAssertEqual(attempts, ["missing-original-session", nil])
                XCTAssertEqual(creations, 2)
                let sent = await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "Continue", attachments: [],
                    intent: .runAttempt(ownership: ownership, runID: runID),
                    allowsCatalogRouteControllerRecovery: false
                )
                XCTAssertEqual(sent, .sent)
                let messages = await freshController.sentMessages
                XCTAssertEqual(messages.count, 1)
                XCTAssertTrue(try XCTUnwrap(messages.first).contains("<forked_session"))
                XCTAssertTrue(try XCTUnwrap(messages.first).contains("Preserve this recovery history"))
            }
            await controller.shutdown()
            await freshController.shutdown()
            await host.test_retireAndCancelFixture()
        }
    }

    func testPeriodicACPCancelledStartupLatchesLateProducerAndPreservesHandoff() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let factoryGate = AutoWakeCatalogAuthorityGate()
        let (harness, provider, responseGate, directory) = try makePeriodicACPHarness(
            fixture, holdMethod: "session/new", factoryGate: factoryGate
        )
        defer {
            responseGate.release()
            try? FileManager.default.removeItem(at: directory)
        }
        fixture.session.pendingHandoff.payload = "User handoff must remain untouched"
        let handoff = fixture.session.pendingHandoff
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
        await factoryGate.waitUntilEntered()
        XCTAssertNil(fixture.session.agentTask, "ACP startup is suspended before producer installation")
        fixture.session.oversight.periodicIdleWakeEnabled = false
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        await factoryGate.open()
        try await responseGate.waitUntilEntered()
        try await AsyncTestWait.waitUntil("ACP startup to return while its producer remains gated") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake?.periodicStartReturned == true }
        }
        XCTAssertNotNil(
            fixture.session.oversight.pendingAutoWake?.periodicProducerTask,
            "the exact composer owner must latch a producer installed after cancellation"
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertTrue(provider.promptedMessages.isEmpty)
        responseGate.release()
        await startup.value
        await fixture.session.agentTask?.value
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(provider.promptedMessages.isEmpty, "disabled periodic text must never reach controller.prompt")
        XCTAssertEqual(harness.acceptedDispatchCount, 0)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        await fixture.session.acpController?.shutdown()
    }

    func testPeriodicACPInstructionWaitDeliversAttentionBeforePromptResponse() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let (harness, provider, responseGate, directory) = try makePeriodicACPHarness(fixture, holdMethod: "session/prompt")
        defer {
            responseGate.release()
            try? FileManager.default.removeItem(at: directory)
        }
        // Consume membership first: this periodic physical call has genuinely no optional claim.
        let membership = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(membership)
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
        try await responseGate.waitUntilEntered()
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.periodicProducerDispatchID,
            try .acpPromptTurn(runAttemptID: XCTUnwrap(fixture.session.activeRunAttemptID))
        )
        XCTAssertEqual(harness.acceptedDispatchCount, 0, "ACP callback cannot run until the held prompt response returns")
        // Attention arrives before the wait is installed, exercising the existing reevaluation debt.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [Self.attentionRequest(0)]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates, "attention must not depend on routine wake selection")
        let waiting = Task { @MainActor in
            try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5)
        }
        let response = try await waiting.value
        XCTAssertFalse(response.timedOut)
        guard case .laneUpdateAutoWake = response.origin else {
            responseGate.release()
            await fixture.session.agentTask?.value
            await fixture.session.acpController?.shutdown()
            return XCTFail("exact attention must resume the ordinary wait before ACP completes")
        }
        XCTAssertEqual(harness.acceptedDispatchCount, 0, "yielding the execution slot must not manufacture an acceptance receipt")
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(fixture.session.items.contains { $0.kind == .user })
        XCTAssertEqual(provider.promptedMessages.count, 1, "attention resumes the existing run, not another ACP prompt")
        try MonitorSupplementAssertions.assertCarriesNoSupplement(XCTUnwrap(provider.promptedMessages.first).userMessage)
        responseGate.release()
        await fixture.session.agentTask?.value
        await startup.value
        XCTAssertEqual(harness.acceptedDispatchCount, 1, "the original transport callback still settles after its response")
        XCTAssertTrue(harness.acceptedClaims.isEmpty, "the original periodic turn was claimless")
        await fixture.session.acpController?.shutdown()
    }

    func testPeriodicACPContinuationReleaseRejectsUnacquiredCancelledAndForeignRuns() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let runAttemptID = fixture.session.beginRunAttempt(source: "test.periodic.acp.wait-fences").attemptID
        let raw = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: runAttemptID)
        var acquired = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        acquired.phase = .dispatching
        acquired.physicalOutcome = .ambiguous
        acquired.periodicProducerDispatchID = raw
        fixture.session.runState = .waitingForUser
        let _: UserInstructionResponse = try await withCheckedThrowingContinuation { continuation in
            installInstructionWaitForTest(session: fixture.session, runtime: fixture.viewModel.linkExecutionRuntime, continuation: continuation)
            for phase: AgentSessionLinkAutoWakeAttempt.Phase in [.preparingDispatch, .cancelledBeforeDispatch, .dispatching] {
                var attempt = acquired
                attempt.phase = phase
                if phase == .dispatching { attempt.physicalOutcome = .notAttempted }
                fixture.session.oversight.pendingAutoWake = attempt
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkReleasePeriodicACPContinuationSlot(for: fixture.session)
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
            }
            for foreign: AgentSessionLinkPromptDispatchID in [.acpPromptTurn(runAttemptID: UUID()), .acpActiveSteering(batchID: runAttemptID)] {
                var attempt = acquired
                attempt.periodicProducerDispatchID = foreign
                fixture.session.oversight.pendingAutoWake = attempt
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkReleasePeriodicACPContinuationSlot(for: fixture.session)
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
            }
            fixture.session.oversight.pendingAutoWake = acquired
            fixture.session.codexHookGateAttemptToken = UUID()
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkReleasePeriodicACPContinuationSlot(for: fixture.session)
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID, "a hook approval is not an ordinary wait")
            fixture.session.instructionWait = nil

            fixture.session.codexHookGateAttemptToken = nil
            continuation.resume(returning: UserInstructionResponse(text: nil, timedOut: false, elapsedSeconds: 0))
        }
        fixture.session.oversight.pendingAutoWake = nil
    }

    private func makePeriodicACPHarness(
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
    private func startPeriodicACP(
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

    func testPeriodicCanCarrySuspensionNoticeWithoutLaneData() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let runtime = fixture.viewModel.linkExecutionRuntime
        let original = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        runtime.acceptAgentSessionLinkPromptClaim(original)
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        fixture.session.isMCPOriginated = true
        let raw = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let closing = runtime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        let claim = try XCTUnwrap(closing.claim)
        XCTAssertEqual(claim.membership?.kind, .suspension)
        XCTAssertFalse(claim.hasLinks)
        XCTAssertNil(claim.passive)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
    }

    func testPeriodicDoesNotRequireInventoryButRetirementFailsClosed() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let raw = AgentSessionLinkPromptDispatchID.codexFallback(queueID: UUID())
        let runtime = fixture.viewModel.linkExecutionRuntime
        let reserved = runtime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        XCTAssertNotNil(reserved.claim)
        _ = runtime.agentSessionLinkWithholdPromptInventory(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
        XCTAssertTrue(runtime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
        XCTAssertFalse(
            runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw),
            "Withdrawn inventory must not release an already-reserved periodic supplement"
        )
        XCTAssertTrue(runtime.agentSessionLinkPromptClaimOutcome(for: fixture.session, dispatchID: raw).mustAbortDispatch)
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in false }
        XCTAssertFalse(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
    }

    // MARK: - Fixture

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let sessionID: UUID
        let tabID: UUID
        /// Retained: the view model holds its workspace manager weakly.
        let workspaceManager: WorkspaceManagerViewModel
        let nativeController: MonitorFakeNativeController
    }

    private func makeFixture(catalogReady: Bool = true, fenceProviderLaunch: Bool = false, windowID: Int = 1, codexController: MonitorFakeCodexController? = nil) throws -> Fixture {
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

    private func publishInventory(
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
    private func publishCatalogProjection(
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

    private func publishLane(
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

    private static func targetID(_ index: Int) -> UUID {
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

    private static func epoch(observerSessionID: UUID) -> AgentSessionLinkPromptEpoch {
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

    private static func laneTargetEndpoint(_ index: Int) -> DomainAgentSessionLinkEndpointIdentity {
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

    private static let laneQueueEpoch = UUID(
        uuidString: "0000000F-0000-0000-0000-000000005501"
    )!

    private static func attentionRequest(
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
}

// C3: real claim reservation, preparation and physical fences; no provider process is launched.
extension AgentSessionLinkAutoWakeTests {
    private func reserveQuietWake(_ fixture: Fixture) throws -> AgentSessionLinkOutboundPromptClaim {
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNotNil(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(
            wakeID: reserved.wakeID, endpoint: reserved.observerEndpoint
        ))
        return claim
    }

    private func beginAndAcquireQuietWake(_ fixture: Fixture, claim: AgentSessionLinkOutboundPromptClaim) throws -> AgentRunOwnership {
        let owner = fixture.session.beginRunAttempt(source: "test.quiet.physical")
        fixture.session.runState = .running
        // The adapter sees a running session, but must reuse the qualification frozen while idle.
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .codexNativeSend(UUID())), claim)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
        return owner
    }

    /// Marker-lifetime tests isolate the typed declaration owner, not catalog/native association.
    /// Keep the ordinary fake catalog unchanged: it must not advertise an unproved quiet hint.
    private func seedMarkerLifetimeBaseline(_ fixture: Fixture) {
        XCTAssertNil(fixture.session.activeRunOwnership)
        fixture.session.runState = .completed
        fixture.session.appendItem(.user("Existing ordinary request", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.session.appendItem(.assistant("Existing ordinary conclusion", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        XCTAssertNotNil(fixture.session.transcript.turns.last?.request)
    }

    private func beginMarkerLifetimeOwner(_ fixture: Fixture, wakeID: UUID, routine: Bool = true) throws -> AgentRunOwnership {
        XCTAssertNil(fixture.session.activeRunOwnership)
        if fixture.session.runID == nil { fixture.session.installRunID(UUID()) }
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let owner = fixture.session.beginRunAttempt(source: "test.marker-lifetime.typed-owner")
        XCTAssertNotNil(fixture.session.quietLedger.baseline(owner: owner), "A completed ordinary turn must precede declaration setup")
        fixture.session.runState = .running
        fixture.session.quietLedger.recordPhysicalDispatch(
            owner: owner, wakeID: wakeID, routineQuietCheckIn: routine, alreadyAcquired: false,
            sourceRevision: fixture.session.sourceItemsRevision
        )
        return owner
    }

    private func beginMarkerLifetimeAttempt(
        _ fixture: Fixture, claim: AgentSessionLinkOutboundPromptClaim, routine: Bool = true
    ) throws -> AgentRunOwnership {
        // Acquire the reservation before installing the isolated declaration owner. The real
        // missing-evidence claim remains ordinary; no production hint gate is bypassed or changed.
        XCTAssertFalse(claim.routineQuietCheckIn)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
        let wakeID = try XCTUnwrap(claim.dispatchID.autoWakeID)
        let owner = try beginMarkerLifetimeOwner(fixture, wakeID: wakeID, routine: routine)
        if routine {
            var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(attempt.wakeID, wakeID)
            XCTAssertNil(attempt.quietMarkerProducerLifetime)
            // This existing nonsemantic owner supplies ARC cleanup only, never certification.
            attempt.quietMarkerProducerLifetime = try AgentQuietMarkerProducerLifetime(
                wakeID: wakeID, binding: XCTUnwrap(fixture.session.currentRestorationBindingToken), session: fixture.session
            )
            fixture.session.oversight.pendingAutoWake = attempt
        }
        return owner
    }

    @discardableResult
    private func appendMarkerLifetimeDeclaration(_ fixture: Fixture, owner: AgentRunOwnership, wakeID: UUID) throws -> UUID {
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let runID = try XCTUnwrap(fixture.session.runID)
        let hostInvocationID = UUID()
        XCTAssertTrue(fixture.session.isCurrentRunAttemptForCurrentBinding(owner, expectedRunID: runID))
        XCTAssertEqual(fixture.session.quietLedger.declarationBodyEntryCardinality(owner: owner), 0)
        XCTAssertTrue(fixture.session.quietLedger.enterDeclarationBody(owner: owner, hostInvocationID: hostInvocationID))
        XCTAssertTrue(fixture.session.quietLedger.acceptDeclarationBody(
            owner: owner, hostInvocationID: hostInvocationID, wakeID: wakeID,
            origin: .init(endpoint: endpoint, runID: runID, runAttemptID: owner.attemptID),
            currentEndpoint: endpoint, currentRunID: runID
        ))
        // Direct owner fixtures do not run the tracker that completes a pending call row.
        // One completed canonical execution preserves H without later pending-tool repair.
        fixture.session.appendItem(.init(
            kind: .toolResult, text: "{\"result\":\"done\"}", toolName: "self_noop", toolInvocationID: hostInvocationID,
            toolArgsJSON: "{}", toolResultJSON: "{\"result\":\"done\"}", toolIsError: false,
            sequenceIndex: fixture.session.nextSequenceIndex
        ))
        return hostInvocationID
    }

    private func assertSavedMarkerLifetimeRowsSurviveFreshRestore(
        _ fixture: Fixture, savedTranscript: AgentTranscript? = nil, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let source = savedTranscript ?? fixture.session.transcript
        let sourceRows = AgentTranscriptIO.workingSourceItems(from: source)
        let expectedIDs = Set(sourceRows.filter { $0.quietCheckInWakeID != nil }.map(\.id))
        XCTAssertFalse(expectedIDs.isEmpty, file: file, line: line)
        // Normal persistence saves the canonical transcript WITH its local baseline carrier,
        // not a raw source-array import that intentionally lacks that projection context.
        let payload = try AgentSession(
            id: fixture.sessionID, workspaceID: XCTUnwrap(fixture.workspaceManager.activeWorkspace?.id),
            composeTabID: fixture.tabID, name: "Marker lifetime", transcript: source,
            lastRunState: AgentSessionRunState.completed.rawValue
        )
        let loaded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(payload))
        let transcript = try XCTUnwrap(loaded.transcript, file: file, line: line)
        let restored = AgentModeViewModel.TabSession(tabID: fixture.tabID)
        restored.setItemsSilently(AgentTranscriptIO.workingSourceItems(from: transcript), reason: .persistedSessionHydration)
        restored.transcript = transcript
        XCTAssertTrue(restored.quietLedger.hiddenSourceIDs.isEmpty, file: file, line: line)
        XCTAssertEqual(restored.quietLedger.facts, .zero, file: file, line: line)
        XCTAssertEqual(Set(restored.items.filter { $0.quietCheckInWakeID != nil }.map(\.id)), expectedIDs, file: file, line: line)
        let display = AgentTranscriptProjectionBuilder.build(from: transcript, excludingQuiet: true)
        XCTAssertTrue(Set(display.workingRows.map(\.id)).isDisjoint(with: expectedIDs), "Saved stamps hide certified rows without a run ledger", file: file, line: line)
        XCTAssertFalse(display.workingRows.contains { $0.toolName == "self_noop" || $0.text == "Declared closing" || $0.text == "private reasoning" }, file: file, line: line)
        let ordinaryText = Set(restored.items.filter {
            $0.quietCheckInWakeID == nil && ($0.kind == .user || $0.kind == .assistant)
        }.map(\.text))
        for text in ordinaryText {
            XCTAssertTrue(display.workingRows.contains { $0.text == text }, "Restore must retain ordinary baseline text", file: file, line: line)
        }
    }

    func testAntigravityColdAndRenewedCatalogQualifyExactTokenAndProviderSwapDemotes() async throws {
        for variant in ["cold", "renewed", "swap"] {
            let swapsProvider = variant == "swap"
            let fixture = try makeFixture(catalogReady: variant == "renewed", fenceProviderLaunch: true)
            fixture.session.selectedAgent = .antigravity
            seedMarkerLifetimeBaseline(fixture)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let claim = try reserveQuietWake(fixture)
            XCTAssertEqual(claim.routineQuietMode, .exactZeroToolToken)
            XCTAssertTrue(claim.fragment.contains("reply with exactly [rp:noop]"))
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.selfNoopHintIsCurrent(for: fixture.session))
            let owner = fixture.session.beginRunAttempt(source: "test.quiet.token")
            fixture.session.runState = .running
            if variant == "renewed" {
                _ = try publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: false)
            }
            if swapsProvider {
                fixture.session.selectedAgent = .claudeCode
            }
            let proof = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkProveProviderInput(for: fixture.session, claim: claim)
            XCTAssertEqual(proof.claim?.routineQuietMode, swapsProvider ? nil : .exactZeroToolToken)
            if !swapsProvider {
                XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
                XCTAssertNotNil(fixture.session.quietLedger.candidateStartKey(owner: owner))
                XCTAssertNil(fixture.session.quietLedger.displayCandidate)
            }
        }
    }

    func testAntigravityNonemptyOrUncertainInventoryOmitsLinkedAndPeriodicQuietInstructions() async throws {
        for (periodic, known) in [(false, true), (true, true), (false, false), (true, false)] {
            let fixture: Fixture
            let wakeID: UUID
            let rawID: AgentSessionLinkPromptDispatchID
            if periodic {
                let (configured, clock, endpoint) = try periodicFixture()
                fixture = configured
                fixture.session.selectedAgent = .antigravity
                seedMarkerLifetimeBaseline(fixture)
                let membership = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .headlessRun(runID: UUID())))
                fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(membership)
                wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
                fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
                rawID = .headlessRun(runID: UUID())
            } else {
                fixture = try makeFixture(catalogReady: false, fenceProviderLaunch: true)
                fixture.session.selectedAgent = .antigravity
                seedMarkerLifetimeBaseline(fixture)
                try publishInventory(fixture, revision: 1)
                fixture.session.oversight.autoWakeOnUpdates = true
                try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
                wakeID = try XCTUnwrap(fixture.session.oversight.pendingAutoWake?.wakeID)
                fixture.session.oversight.pendingAutoWake?.task?.cancel()
                rawID = .autoWake(wakeID: wakeID)
            }
            let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: "/unused")
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
            XCTAssertEqual(controller.antigravityToolInventory, .empty)
            var update = ["sessionUpdate": "tool_call", "status": "pending"]
            if known { update["toolCallId"] = "open" }
            _ = await controller.test_replayQuietNotifications([("session/update", ["sessionId": "warm", "update": update])], sessionID: "warm", loadReplay: false)
            XCTAssertEqual(controller.antigravityToolInventory, known ? .open : .uncertain)
            fixture.session.acpController = controller
            let runtime = fixture.viewModel.linkExecutionRuntime
            if !periodic {
                let claim = try reserveQuietWake(fixture)
                XCTAssertNil(claim.routineQuietMode)
                XCTAssertFalse(claim.fragment.contains("reply with exactly [rp:noop]"))
            }
            let owner = fixture.session.beginRunAttempt(source: "test.uncertain.token")
            fixture.session.runState = .running
            let monitoring = runtime.agentSessionLinkDecoratedProviderText("routine", session: fixture.session, dispatchID: rawID)
            let proof = await runtime.agentSessionLinkProveProviderInput(for: fixture.session, claim: monitoring.claim)
            XCTAssertNil(proof.routineQuietMode)
            XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
            let released = runtime.agentSessionLinkHandoffProviderInput(for: fixture.session, dispatchID: rawID, claim: monitoring.claim, proof: proof)
            XCTAssertNil(released.routineQuietMode)
            XCTAssertFalse(released.text("routine").contains("reply with exactly [rp:noop]"))
            XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: owner))
            await controller.shutdown()
        }
    }

    func testMissingReturnedNoopEvidenceKeepsPhysicalOriginAndReentryOrdinary() throws {
        for provider in [AgentProviderKind.codexExec, .claudeCode] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            fixture.session.selectedAgent = provider
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let claim = try reserveQuietWake(fixture)
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.selfNoopHintIsCurrent(for: fixture.session), "A family-ready fixture without the returned definition is not quiet support")
            XCTAssertFalse(claim.routineQuietCheckIn)
            XCTAssertFalse(claim.fragment.contains("Nothing needed? Call self_noop"))
            let owner = try beginAndAcquireQuietWake(fixture, claim: claim)
            XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: owner))
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
            fixture.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
            XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1))
            XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.isEmpty)
            XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.quiet.complete"))
            let replacement = fixture.session.beginRunAttempt(source: "test.quiet.replay")
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
            fixture.session.sealQuietCheckIn(owner: replacement, terminalState: .completed, normal: true, hasSuccessor: false)
            XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 2, ordinaryThrough: 2))
        }
    }

    func testManualAttentionAndUnqualifiedProviderClaimsStayOrdinary() throws {
        for mode in ["manual", "attention", "devin", "otherACP"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            fixture.session.selectedAgent = mode == "devin" ? .devin : mode == "otherACP" ? .openCode : .codexExec
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: 1,
                attentionRequests: mode == "attention" ? [Self.attentionRequest(0)] : []
            )
            if mode == "manual" {
                var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                attempt.admissionBasis = .manual
                fixture.session.oversight.pendingAutoWake = attempt
            }
            let claim = try reserveQuietWake(fixture)
            XCTAssertFalse(claim.routineQuietCheckIn, mode)
            let owner = try beginAndAcquireQuietWake(fixture, claim: claim)
            fixture.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
            XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), mode)
        }
    }

    func testClearPreservesPendingQuietMarkerButManualMarkerRemainsVisibleInSuccessor() async throws {
        for manual in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            fixture.session.selectedAgent = .codexExec
            seedMarkerLifetimeBaseline(fixture)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            if manual {
                var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                attempt.admissionBasis = .manual
                fixture.session.oversight.pendingAutoWake = attempt
            }
            let old = try reserveQuietWake(fixture)
            let oldBinding = fixture.session.currentRestorationBindingToken
            let oldOwner = try beginMarkerLifetimeAttempt(fixture, claim: old, routine: !manual)
            let oldWake = try XCTUnwrap(old.dispatchID.autoWakeID)
            let oldProducer = fixture.session.retainQuietMarkerProducer(for: old)
            if !manual { try appendMarkerLifetimeDeclaration(fixture, owner: oldOwner, wakeID: oldWake) }
            fixture.session.sealQuietCheckIn(owner: oldOwner, terminalState: .completed, normal: true, hasSuccessor: false)
            XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: oldOwner, source: "test.old.complete"))
            fixture.session.runState = .completed
            // Ambiguous coordinator settlement is NOT physical producer completion.
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: old.dispatchID)
            fixture.viewModel.clearChat(tabID: fixture.tabID)
            XCTAssertEqual(fixture.session.currentRestorationBindingToken, oldBinding)
            XCTAssertEqual(fixture.session.quietLedger.hiddenSourceIDs.contains(oldWake), !manual)
            seedMarkerLifetimeBaseline(fixture)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
            let successor = try reserveQuietWake(fixture)
            let newOwner = try beginMarkerLifetimeAttempt(fixture, claim: successor)
            try appendMarkerLifetimeDeclaration(fixture, owner: newOwner, wakeID: XCTUnwrap(successor.dispatchID.autoWakeID))
            // The captured old cohort, not a claim-cache entry, survives slot retirement/clear.
            let callback = Task { @MainActor [lifetime = oldProducer] in
                fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(old)
                withExtendedLifetime(lifetime) {}
            }
            XCTAssertEqual(fixture.session.quietLedger.hiddenSourceIDs.contains(oldWake), !manual)
            await callback.value
            XCTAssertEqual(fixture.session.items.first(where: { $0.id == oldWake })?.id, oldWake)
            XCTAssertTrue(fixture.session.quietLedger.hostMarkerIDs.contains(oldWake))
            fixture.session.sealQuietCheckIn(owner: newOwner, terminalState: .completed, normal: true, hasSuccessor: false)
            XCTAssertEqual(fixture.session.quietLedger.facts?.ordinaryThrough, manual ? 1 : 0)
            XCTAssertEqual(fixture.session.quietLedger.hiddenSourceIDs.contains(oldWake), !manual)
            XCTAssertEqual(fixture.session.items.first(where: { $0.id == oldWake })?.quietCheckInWakeID, manual ? nil : oldWake)
            // Hydration retires the materialized ledger mask, not its durable row certificate.
            let rows = fixture.session.items
            fixture.session.setItemsSilently(rows, reason: .persistedSessionHydration)
            XCTAssertFalse(fixture.session.quietLedger.hiddenSourceIDs.contains(oldWake))
            XCTAssertEqual(fixture.session.items.first(where: { $0.id == oldWake })?.quietCheckInWakeID, manual ? nil : oldWake)
            XCTAssertTrue(try fixture.session.quietLedger.hiddenSourceIDs.contains(XCTUnwrap(successor.dispatchID.autoWakeID)))
            try assertSavedMarkerLifetimeRowsSurviveFreshRestore(fixture)
        }
    }

    func testLateW1AcceptanceCannotClearSameFingerprintW2StopOrFailure() throws {
        for stop in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let first = try reserveQuietWake(fixture)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: first.dispatchID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: first.dispatchID)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(false, for: endpoint))
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(true, for: endpoint))
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let second = try reserveQuietWake(fixture)
            XCTAssertNotEqual(first.dispatchID, second.dispatchID)
            XCTAssertEqual(first.passiveQueue, second.passiveQueue)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: second.dispatchID))
            if stop { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session) }
            else { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: second.dispatchID) }
            let suppression = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(first)
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, suppression)
            XCTAssertTrue(try fixture.session.liveItemIDs.contains(XCTUnwrap(first.dispatchID.autoWakeID)))
            if stop { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: second.dispatchID) }
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 2)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake, "same failed shape must not call again")
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(second)
            XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint, "only W2 can clear its slot")
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 3, edgeSequenceOffset: 10)
            XCTAssertNotNil(fixture.session.oversight.pendingAutoWake, "genuinely new edge remains admissible")
        }
    }
}

private actor QuietMarkerProducerHolder {
    private var lifetime: AgentQuietMarkerProducerLifetime?
    init(_ lifetime: AgentQuietMarkerProducerLifetime?) {
        self.lifetime = lifetime
    }

    func release() {
        lifetime = nil
    }
}

extension AgentSessionLinkAutoWakeTests {
    private func sealedPendingMarker() throws -> (Fixture, AgentSessionLinkOutboundPromptClaim) {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        fixture.session.selectedAgent = .codexExec
        seedMarkerLifetimeBaseline(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let claim = try reserveQuietWake(fixture)
        let owner = try beginMarkerLifetimeAttempt(fixture, claim: claim)
        let invocation = try appendMarkerLifetimeDeclaration(fixture, owner: owner, wakeID: XCTUnwrap(claim.dispatchID.autoWakeID))
        fixture.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
        XCTAssertEqual(fixture.session.items.first(where: { $0.toolInvocationID == invocation })?.quietCheckInWakeID, claim.dispatchID.autoWakeID)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.pending.sealed"))
        fixture.session.runState = .completed
        return (fixture, claim)
    }

    func testLastProducerReleaseOnAndOffMainActorRetiresOnlyUnmaterializedMarker() async throws {
        for offActor in [false, true] {
            let (fixture, claim) = try sealedPendingMarker()
            let wakeID = try XCTUnwrap(claim.dispatchID.autoWakeID)
            var producer = fixture.session.retainQuietMarkerProducer(for: claim)
            weak var lifetime = producer
            XCTAssertNotNil(lifetime)
            XCTAssertTrue(producer === fixture.session.retainQuietMarkerProducer(for: claim))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
            if offActor {
                let holder = QuietMarkerProducerHolder(producer)
                producer = nil
                XCTAssertNotNil(lifetime)
                await holder.release()
            } else { producer = nil }
            try await AsyncTestWait.waitUntil("final release cleans pending ID on MainActor") {
                await MainActor.run { !fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID) }
            }
            XCTAssertNil(lifetime)
            XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 0))
            try assertSavedMarkerLifetimeRowsSurviveFreshRestore(fixture)
        }
    }

    func testQueuedMainActorCallbackStronglyRetainsSharedLifetimeAcrossClearAndSlotRetirement() async throws {
        let (fixture, claim) = try sealedPendingMarker()
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let savedBeforeClear = fixture.session.transcript
        let wakeID = try XCTUnwrap(claim.dispatchID.autoWakeID)
        var producer = fixture.session.retainQuietMarkerProducer(for: claim)
        weak var lifetime = producer
        let gate = AutoWakeCatalogAuthorityGate()
        let callback = Task { @MainActor [producer] in
            _ = await gate.requirement()
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
            withExtendedLifetime(producer) {}
        }
        await gate.waitUntilEntered()
        producer = nil
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        fixture.viewModel.clearChat(tabID: fixture.tabID)
        XCTAssertNotNil(lifetime)
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        await gate.open()
        await callback.value
        try await AsyncTestWait.waitUntil("queued callback releases its producer lifetime") {
            await MainActor.run { lifetime == nil }
        }
        XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), "materialized marker retains its own verdict")
        XCTAssertEqual(fixture.session.items.first(where: { $0.id == wakeID })?.quietCheckInWakeID, wakeID)
        try assertSavedMarkerLifetimeRowsSurviveFreshRestore(fixture, savedTranscript: savedBeforeClear)
        // Retain an actual source anchor after the working suffix no longer contains the row.
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        XCTAssertNotNil(fixture.session.fullTranscriptProjection.rowAnchorIndex[wakeID])
        fixture.session.setItemsSilentlyForRetentionCompaction([])
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        fixture.session.clearDerivedTranscriptCaches()
        XCTAssertFalse(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), "both row and source anchor really retired")
    }

    func testLateFinalReleaseCannotPruneReplacementBindingAndSavedStampsSurviveEmptyLedgerRestore() async throws {
        let (fixture, claim) = try sealedPendingMarker()
        let previousInvocations = Set(fixture.session.items.compactMap(\.toolInvocationID))
        let wakeID = try XCTUnwrap(claim.dispatchID.autoWakeID)
        var producer = fixture.session.retainQuietMarkerProducer(for: claim)
        weak var lifetime = producer
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        let old = fixture.session.currentRestorationBindingToken
        _ = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotEqual(fixture.session.currentRestorationBindingToken, old)
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.isEmpty)
        // Reuse the wake ID deliberately, but create a new current owner/body/canonical pair.
        // The replacement producer belongs to this binding; old cleanup must not retire it.
        seedMarkerLifetimeBaseline(fixture)
        let successor = try beginMarkerLifetimeOwner(fixture, wakeID: wakeID)
        let replacementProducer = try AgentQuietMarkerProducerLifetime(
            wakeID: wakeID, binding: XCTUnwrap(fixture.session.currentRestorationBindingToken), session: fixture.session
        )
        defer { withExtendedLifetime(replacementProducer) {} }
        let newInvocation = try appendMarkerLifetimeDeclaration(fixture, owner: successor, wakeID: wakeID)
        XCTAssertFalse(previousInvocations.contains(newInvocation), "The replacement body has its own exact host identity, not copied declaration evidence")
        fixture.session.sealQuietCheckIn(owner: successor, terminalState: .completed, normal: true, hasSuccessor: false)
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        producer = nil
        try await AsyncTestWait.waitUntil("old producer reference releases") { await MainActor.run { lifetime == nil } }
        // A MainActor round trip drains final-release work queued before it.
        await Task { @MainActor in }.value
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        try assertSavedMarkerLifetimeRowsSurviveFreshRestore(fixture)
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testNativeClaudeSuspendedAcceptanceRetainsQuietMarkerAcrossClearAndSuccessor() async throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .claudeCode
        seedMarkerLifetimeBaseline(fixture)
        let projection = try publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true)
        let routeToken = try XCTUnwrap(projection.routeToken)
        fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
        fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in routeToken }
        fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
            candidate == routeToken && tabID == fixture.tabID
        }
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let claim = try reserveQuietWake(fixture)
        let owner = try beginMarkerLifetimeAttempt(fixture, claim: claim)
        let gate = AutoWakeCatalogAuthorityGate()
        await fixture.nativeController.setSendSuspension { _ = await gate.requirement() }
        addTeardownBlock { await gate.open() }
        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(fixture.session.runID))
        let producer = Task { @MainActor in
            await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
        }
        await gate.waitUntilEntered()
        let wakeID = try XCTUnwrap(claim.dispatchID.autoWakeID)
        try appendMarkerLifetimeDeclaration(fixture, owner: owner, wakeID: wakeID)
        fixture.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
        XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 0))
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.claude.sealed"))
        fixture.session.runState = .completed
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let savedBeforeClear = fixture.session.transcript
        fixture.viewModel.clearChat(tabID: fixture.tabID)
        weak var cohort = fixture.session.oversight.pendingAutoWake?.quietMarkerProducerLifetime
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotNil(cohort, "only the suspended native local, not the retired reservation, owns this lifetime")
        let successor = fixture.session.beginRunAttempt(source: "test.claude.successor")
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        await gate.open()
        _ = await producer.value
        XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        XCTAssertEqual(fixture.session.items.first(where: { $0.id == wakeID })?.quietCheckInWakeID, wakeID)
        XCTAssertEqual(fixture.session.activeRunOwnership, successor)
        try assertSavedMarkerLifetimeRowsSurviveFreshRestore(fixture, savedTranscript: savedBeforeClear)
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testAnchoredQuietRowsRetireAtProjectionInstallAndCannotBecomePendingOnReload() throws {
        let fixture = try makeFixture(fenceProviderLaunch: true)
        fixture.session.selectedAgent = .codexExec
        seedMarkerLifetimeBaseline(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let claim = try reserveQuietWake(fixture)
        let owner = try beginMarkerLifetimeAttempt(fixture, claim: claim)
        let wakeID = try XCTUnwrap(claim.dispatchID.autoWakeID)
        let producer = try XCTUnwrap(fixture.session.retainQuietMarkerProducer(for: claim))
        defer { withExtendedLifetime(producer) {} }
        try appendMarkerLifetimeDeclaration(fixture, owner: owner, wakeID: wakeID)
        let thinking = AgentChatItem.thinking("private reasoning", sequenceIndex: fixture.session.nextSequenceIndex)
        fixture.session.appendItem(thinking)
        let assistant = AgentChatItem.assistant("Declared closing", sequenceIndex: fixture.session.nextSequenceIndex)
        fixture.session.noteAcceptedStream(.init(type: "content", text: assistant.text), owner: owner)
        fixture.session.appendItem(assistant)
        fixture.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.rows.sealed"))
        fixture.session.runState = .completed
        let memberIDs = Set([thinking.id, assistant.id])
        let rows = fixture.session.items.filter { memberIDs.contains($0.id) }
        XCTAssertEqual(rows.count, 2)
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let savedBeforeRemoval = fixture.session.transcript
        let beforeRemoval = AgentTranscriptProjectionBuilder.build(from: savedBeforeRemoval, excludingQuiet: true)
        for row in rows {
            XCTAssertEqual(row.quietCheckInWakeID, wakeID)
            XCTAssertFalse(fixture.session.quietLedger.hiddenSourceIDs.contains(row.id), "Member stamps are not pending-marker entries")
            XCTAssertNotNil(fixture.session.fullTranscriptProjection.rowAnchorIndex[row.id])
            XCTAssertFalse(beforeRemoval.workingRows.contains { $0.id == row.id })
        }
        _ = try fixture.session.removeItem(at: XCTUnwrap(fixture.session.items.firstIndex { $0.id == assistant.id }))
        _ = try fixture.session.removeItem(at: XCTUnwrap(fixture.session.items.firstIndex { $0.id == thinking.id }))
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let retainedDisplay = AgentTranscriptProjectionBuilder.build(from: fixture.session.transcript, excludingQuiet: true)
        for row in rows {
            XCTAssertFalse(fixture.session.liveItemIDs.contains(row.id))
            XCTAssertFalse(fixture.session.quietLedger.hiddenSourceIDs.contains(row.id), "A retained member anchor cannot turn into a pending marker")
            if fixture.session.fullTranscriptProjection.rowAnchorIndex[row.id] != nil {
                XCTAssertFalse(retainedDisplay.workingRows.contains { $0.id == row.id }, "A retained canonical anchor keeps its saved certification")
            }
        }
        // Retire any canonical prefix anchors through their actual cache owner, then install the
        // empty presentation before hydration. Neither retired assistant nor thinking may become pending.
        fixture.session.clearDerivedTranscriptCaches()
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        for row in rows {
            XCTAssertNil(fixture.session.fullTranscriptProjection.rowAnchorIndex[row.id])
            XCTAssertFalse(fixture.session.quietLedger.hiddenSourceIDs.contains(row.id))
        }
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        fixture.session.setItemsSilently(rows, reason: .persistedSessionHydration)
        fixture.viewModel.refreshDerivedTranscriptState(for: fixture.session, publishActivePresentation: false)
        let restoredDisplay = AgentTranscriptProjectionBuilder.build(from: fixture.session.transcript, excludingQuiet: true)
        for row in rows {
            XCTAssertFalse(fixture.session.quietLedger.hiddenSourceIDs.contains(row.id), "rehydrated assistant/thinking cannot masquerade as pending markers")
            XCTAssertEqual(fixture.session.items.first(where: { $0.id == row.id })?.quietCheckInWakeID, wakeID)
            XCTAssertTrue(restoredDisplay.workingRows.contains { $0.id == row.id }, "A raw partial-row import without its ordinary baseline fails visible; it is not a normal persisted transcript")
        }
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), "a genuinely capable unmaterialized marker stays pending")
        XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 0))
        try assertSavedMarkerLifetimeRowsSurviveFreshRestore(fixture, savedTranscript: savedBeforeRemoval)
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testPeriodicActualReservationWithPendingRowsFreezesOrdinaryClaimAndZeroQuietSentence() throws {
        for provider in [AgentProviderKind.claudeCode, .codexExec] {
            let (fixture, clock, endpoint) = try periodicFixture()
            fixture.session.selectedAgent = provider
            try publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true)
            let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.admissionBasis, .periodic)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
                for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)
            ))
            XCTAssertFalse(claim.routineQuietCheckIn)
            XCTAssertFalse(claim.fragment.contains("Nothing needed? Call self_noop"))
            XCTAssertFalse(
                try XCTUnwrap(claim.passive).receipt.deliveredStatuses.isEmpty,
                "negative control carries real pending content, not an absent claim"
            )
            fixture.session.oversight.retirePeriodicScheduling()
        }
    }
}

private actor QuietWakeSendOrder {
    private var count = 0
    func advance() -> Int {
        count += 1
        return count
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testW1CutoffNineAcceptanceDuringW2FailureAtTenPaysOnlyNineAndCannotRearmPhysicalWake() async throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .claudeCode
        let projection = try publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true)
        let routeToken = try XCTUnwrap(projection.routeToken)
        fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
        fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in routeToken }
        fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
            candidate == routeToken && tabID == fixture.tabID
        }
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        typealias Notices = AgentSessionLinkPassiveStatusNotices
        var reducer = Notices(observerEndpoint: endpoint, queueEpoch: Self.laneQueueEpoch)
        func sample(_ status: Notices.Status, _ settled: UInt64, _ ordinary: UInt64) -> Notices.Sample {
            .init(
                reference: Self.laneReference(0),
                targetEndpoint: Self.laneTargetEndpoint(0),
                targetSessionID: Self.targetID(0),
                displayName: "Build API",
                status: status,
                idleForSend: status == .idle,
                runFacts: .init(settledThrough: settled, ordinaryThrough: ordinary)
            )
        }
        func publish() {
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
        }
        reducer.enable(samples: [sample(.idle, 8, 8)], linkSetRevision: 1)
        reducer.setAutoWakeLanes([.init(
            reference: Self.laneReference(0),
            targetEndpoint: Self.laneTargetEndpoint(0),
            targetSessionID: Self.targetID(0),
            isEffectivelySelected: true
        )])
        reducer.reconcile(samples: [sample(.idle, 9, 9)], linkSetRevision: 1, deliverable: true)
        publish()
        let first = try reserveQuietWake(fixture)
        let firstOwner = try beginAndAcquireQuietWake(fixture, claim: first)
        let firstGate = AutoWakeCatalogAuthorityGate()
        let secondGate = AutoWakeCatalogAuthorityGate()
        let order = QuietWakeSendOrder()
        await fixture.nativeController.setSendSuspension {
            switch await order.advance() {
            case 1: _ = await firstGate.requirement()
            case 2: _ = await secondGate.requirement()
            default: break
            }
        }
        addTeardownBlock { await firstGate.open()
            await secondGate.open()
        }
        let firstIntent = try ClaudeNativeSessionIntent.runAttempt(ownership: firstOwner, runID: XCTUnwrap(fixture.session.runID))
        let w1 = Task { @MainActor in
            await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "", attachments: [], intent: firstIntent, allowsCatalogRouteControllerRecovery: false
            )
        }
        await firstGate.waitUntilEntered()
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: first.dispatchID)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: firstOwner, source: "test.w1.local-finished"))
        fixture.session.runState = .completed
        reducer.reconcile(samples: [sample(.idle, 10, 10)], linkSetRevision: 1, deliverable: true)
        publish()
        let second = try reserveQuietWake(fixture)
        XCTAssertNotEqual(first.dispatchID, second.dispatchID)
        let secondOwner = try beginAndAcquireQuietWake(fixture, claim: second)
        let secondIntent = try ClaudeNativeSessionIntent.runAttempt(ownership: secondOwner, runID: XCTUnwrap(fixture.session.runID))
        let w2 = Task { @MainActor in
            await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "", attachments: [], intent: secondIntent, allowsCatalogRouteControllerRecovery: false
            )
        }
        await secondGate.waitUntilEntered()
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: second.dispatchID)
        let failedTen = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: secondOwner, source: "test.w2.stopped"))
        fixture.session.runState = .completed
        await firstGate.open()
        _ = await w1.value
        XCTAssertTrue(try fixture.session.liveItemIDs.contains(XCTUnwrap(first.dispatchID.autoWakeID)))
        // The fixture routes this production-created frozen receipt to its own reducer, exactly as
        // the shared bridge does in the app; never synthesize a newer payment from current facts.
        let firstReceipt = try XCTUnwrap(first.passive?.receipt)
        XCTAssertEqual(firstReceipt.deliveredStatuses.first?.settledThrough, 9)
        reducer.apply(firstReceipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: Self.laneReference(0)), 9)
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 10)
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failedTen)
        let calls = await fixture.nativeController.sentCount
        XCTAssertEqual(calls, 2)
        for index in 0 ..< 5 {
            reducer.reconcile(samples: [sample(.running, UInt64(10 + index), 10)], linkSetRevision: 1, deliverable: true)
            reducer.reconcile(samples: [sample(.idle, UInt64(11 + index), 10)], linkSetRevision: 1, deliverable: true)
            publish()
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        }
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failedTen)
        let after = await fixture.nativeController.sentCount
        XCTAssertEqual(after, calls, "quiet round trips/metadata cannot produce another physical call")
        await secondGate.open()
        _ = await w2.value
        try reducer.apply(XCTUnwrap(second.passive?.receipt))
        XCTAssertEqual(reducer.deliveredRunThrough(for: Self.laneReference(0)), 10)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        reducer.reconcile(samples: [sample(.idle, 16, 16)], linkSetRevision: 1, deliverable: true)
        publish()
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake, "new ordinary work may admit under unchanged controls")
        fixture.session.oversight.pendingAutoWake?.task?.cancel()
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testLateUnknownW1AcceptanceRebasesDebtWithoutClearingW2AndFreshProofRedisclosesOnlyWithoutFailure() throws {
        for storedFailure in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            typealias Notices = AgentSessionLinkPassiveStatusNotices
            var reducer = Notices(observerEndpoint: endpoint, queueEpoch: Self.laneQueueEpoch)
            func sample(_ status: Notices.Status, _ proof: AgentRunQuietFacts?) -> Notices.Sample {
                .init(
                    reference: Self.laneReference(0),
                    targetEndpoint: Self.laneTargetEndpoint(0),
                    targetSessionID: Self.targetID(0),
                    displayName: "Build API",
                    status: status,
                    runFacts: proof
                )
            }
            func publish() {
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
            }
            reducer.enable(samples: [sample(.running, .init(settledThrough: 8, ordinaryThrough: 8))], linkSetRevision: 1)
            reducer.setAutoWakeLanes([.init(reference: Self.laneReference(0), targetEndpoint: Self.laneTargetEndpoint(0), targetSessionID: Self.targetID(0), isEffectivelySelected: true)])
            reducer.reconcile(samples: [sample(.running, .init(settledThrough: 10, ordinaryThrough: 10))], linkSetRevision: 1, deliverable: true)
            reducer.reconcile(samples: [sample(.idle, nil)], linkSetRevision: 1, deliverable: true)
            publish()
            let first = try reserveQuietWake(fixture)
            XCTAssertNil(first.passive?.receipt.deliveredStatuses.first?.settledThrough)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: first.dispatchID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: first.dispatchID)
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(false, for: endpoint))
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(true, for: endpoint))
            publish()
            let second = try reserveQuietWake(fixture)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: second.dispatchID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: second.dispatchID)
            let failure = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(first)
            try reducer.apply(XCTUnwrap(first.passive?.receipt))
            XCTAssertEqual(reducer.deliveredRunThrough(for: Self.laneReference(0)), 8)
            XCTAssertEqual(reducer.snapshot.entries.first?.fromStatus, .idle)
            XCTAssertFalse(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
            XCTAssertEqual(reducer.snapshot.wakeEligibilityFingerprint, failure)
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failure)
            if !storedFailure { fixture.session.oversight.clearWakeSuppression() }
            for _ in 0 ..< 5 {
                reducer.reconcile(samples: [sample(.idle, nil)], linkSetRevision: 1, deliverable: true)
                publish()
                XCTAssertNil(fixture.session.oversight.pendingAutoWake, "unpaired debt cannot independently repeat at each interval")
            }
            if storedFailure {
                // Manual retry is still permitted on an unpaired inert hitchhiker. It changes no
                // routine failure identity and its physical failure pays nothing.
                XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
                let manual = try reserveQuietWake(fixture)
                XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: manual.dispatchID))
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: manual.dispatchID)
                XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failure)
                XCTAssertEqual(reducer.deliveredRunThrough(for: Self.laneReference(0)), 8)
            }
            reducer.reconcile(samples: [sample(.idle, .init(settledThrough: 10, ordinaryThrough: 10))], linkSetRevision: 1, deliverable: true)
            publish()
            if storedFailure {
                XCTAssertNil(fixture.session.oversight.pendingAutoWake, "fresh proof does not invent a new failed occurrence")
                XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failure)
                XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
            } else {
                XCTAssertNotNil(fixture.session.oversight.pendingAutoWake, "one fresh-proof redisclosure is owed without failure")
            }
            let retry = try reserveQuietWake(fixture)
            XCTAssertEqual(retry.passive?.receipt.deliveredStatuses.first?.settledThrough, 10)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: retry.dispatchID))
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(retry)
            try reducer.apply(XCTUnwrap(retry.passive?.receipt))
            publish()
            XCTAssertEqual(reducer.deliveredRunThrough(for: Self.laneReference(0)), 10)
            XCTAssertTrue(reducer.snapshot.entries.isEmpty)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        }
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testUndeclaredCloseThenControllerRunReplacementAndAcceptedLocalSuccessorReachActualObserverPhysicalWake() async throws {
        let observer = try makeFixture()
        let target = try makeFixture(windowID: 2)
        observer.session.selectedAgent = .claudeCode
        target.session.selectedAgent = .claudeCode
        observer.session.runState = .running // park wake admission until this test supplies its physical producer
        let catalog = try publishCatalogProjection(observer, revision: 2, hasAgentSessionLink: true)
        let token = try XCTUnwrap(catalog.routeToken)
        observer.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
        observer.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in token }
        observer.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
            candidate == token && tabID == observer.tabID
        }
        let host = LiveWindowEndpointHost()
        host.register(observer.viewModel, windowID: 1)
        host.register(target.viewModel, windowID: 2)
        let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
            runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
        ))
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: host, toolAdvertisementInvalidator: { _ in })
        var managedProofCalls = 0
        observer.viewModel.test_agentSessionLinkManagedMetadataProof = { endpoint, requirements in
            managedProofCalls += 1
            XCTAssertFalse(requirements.isEmpty)
            let proof = await bridge.proveManagedMetadata(observer: endpoint, requirements: requirements)
            XCTAssertNotNil(proof, "the isolated bridge owns the exact live grant")
            return proof
        }
        defer { observer.viewModel.test_agentSessionLinkManagedMetadataProof = nil }
        guard case .added = await bridge.addMonitorLink(observerSessionID: observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else {
            return XCTFail("grant failed")
        }
        let observerEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(observer.viewModel, tabID: observer.tabID)
        XCTAssertTrue(observer.viewModel.agentSessionLinkSetAutoWakeTargetSessionIDs([target.sessionID], for: observerEndpoint))
        let terminal = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        func finish(_ owner: AgentRunOwnership) async throws {
            let candidate = try XCTUnwrap(target.viewModel.agentSessionLinkCandidates(isWindowClosing: false).first)
            let opening = target.session.quietLedger.facts
            var preparingFacts: AgentRunQuietFacts?
            var inlineIdleFacts: AgentRunQuietFacts?
            var idleStillOwned = false
            let previous = target.session.onRunStateChanged
            target.session.onRunStateChanged = { session in
                previous?(session)
                guard session.runState == .completed else { return }
                let captured = host.agentSessionLinkObservationSnapshot(for: candidate)
                inlineIdleFacts = host.agentSessionLinkRunFacts(for: candidate, capturedStatus: captured.status)
                idleStillOwned = session.activeRunOwnership == owner
            }
            defer { target.session.onRunStateChanged = previous }
            let revision = await AgentRunTerminalCommitBarrier().commit(.init(
                binding: terminal.hooks.bindTerminalSession(target.session), ownership: owner,
                expectedRunID: target.session.runID, terminalState: .completed, source: "test.F1",
                attachmentDisposition: .deleteFiles, finalizeNonCodexUsage: false, supportsFollowUp: false,
                notifyTurnComplete: false, classifiesQuietCheckIn: true,
                prepareProviderState: {
                    let captured = host.agentSessionLinkObservationSnapshot(for: candidate)
                    preparingFacts = host.agentSessionLinkRunFacts(for: candidate, capturedStatus: captured.status)
                    return nil
                }
            ))
            XCTAssertNotNil(revision)
            XCTAssertEqual(preparingFacts, opening.flatMap { .init(settledThrough: $0.settledThrough, ordinaryThrough: $0.ordinaryThrough, supplementalNeedsUser: false) }, "real host accessor preserves the captured active counters after seal")
            XCTAssertEqual(inlineIdleFacts, target.session.quietLedger.facts.flatMap { .init(settledThrough: $0.settledThrough, ordinaryThrough: $0.ordinaryThrough, supplementalNeedsUser: false) })
            XCTAssertTrue(idleStillOwned, "first captured idle facts do not wait for ownership release")
            // Source publishers coalesce on the main queue. Wait for their existing signal, then
            // drain the owning serial publication and ordinary authoritative observer projection.
            await bridge.test_settleProjections()
            await bridge.test_settleTargetPublications()
            await bridge.test_settleProjections()
        }
        await bridge.test_settleTargetPublications()
        let old = target.session.beginRunAttempt(source: "test.F1.quiet")
        target.session.runState = .running
        let targetEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(target.viewModel, tabID: target.tabID)
        try await AsyncTestWait.waitUntil("F1 running frame accepted", timeout: 4) {
            await bridge.test_pairedRunStatus(for: targetEndpoint) == .running
        }
        await bridge.test_settleTargetPublications()
        // A physical-origin marker without a declaration remains ordinary. Registered W3 rings
        // own quiet certification; this fixture preserves downstream replacement/input/transport controls.
        target.session.quietLedger.markRoutineWake(owner: old, wakeID: UUID())
        try await finish(old)
        let oldVerdict = target.session.quietLedger.hiddenSourceIDs
        XCTAssertEqual(target.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertTrue(oldVerdict.isEmpty)
        let parked = try XCTUnwrap(observer.session.oversight.pendingAutoWake)
        XCTAssertEqual(parked.phase, .awaitingSettlement, "The already-running observer reserves debt but parks physical dispatch")
        let sendsWhileParked = await observer.nativeController.sentMessages.count
        XCTAssertEqual(sendsWhileParked, 0, "Busy settlement cannot dispatch the reserved debt")
        let firstNotices = try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID])
        XCTAssertEqual(firstNotices.entries.first?.ordinaryThrough, 1, "Undeclared source completion remains owed while admission is parked")
        target.session.installRunID(UUID())
        target.session.claudeController = MonitorFakeNativeController()
        let successor = target.session.beginRunAttempt(source: "test.F1.local-successor")
        target.session.runState = .running
        // Use the real accepted pre-row composer boundary on an open owner. waitingForUser by
        // itself is neutral (no interaction); without a continuation it uses the existing follow-up
        // queue, so this fixture does not invent a second provider callback during terminal replay.
        target.session.runState = .waitingForUser
        let result = target.viewModel.submitUserTurn(text: "local successor work", tabID: target.tabID)
        XCTAssertEqual(result, .submitted)
        XCTAssertTrue(target.session.items.contains { $0.kind == .user && $0.text == "local successor work" })
        target.session.runState = .running
        target.session.appendItem(.assistant("ordinary successor finished"))
        try await finish(successor)
        XCTAssertEqual(target.session.quietLedger.facts, .init(settledThrough: 2, ordinaryThrough: 2))
        XCTAssertEqual(target.session.quietLedger.hiddenSourceIDs, oldVerdict)
        let notices = try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID])
        XCTAssertEqual(notices.entries.first?.ordinaryThrough, 2)
        XCTAssertEqual(notices.entries.first?.latestVisibleAssistantPreview, "ordinary successor finished")
        observer.session.runState = .completed
        let claim = try reserveQuietWake(observer)
        let owner = try beginAndAcquireQuietWake(observer, claim: claim)
        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(observer.session.runID))
        _ = await observer.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: observer.session, text: "", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false
        )
        let physical = await observer.nativeController.sentMessages
        XCTAssertEqual(physical.count, 1)
        XCTAssertTrue(try XCTUnwrap(physical.first).contains("ordinary successor finished"))
        XCTAssertTrue(try XCTUnwrap(physical.first).contains("run_outcome=\"completed\""))
        XCTAssertEqual(managedProofCalls, 1, "physical delivery uses the isolated authority, not an approval bypass")
        XCTAssertEqual(claim.passive?.receipt.deliveredStatuses.first?.settledThrough, 2)
        try bridge.applyPassiveMonitorNoticeReceipt(XCTUnwrap(claim.passive?.receipt), observerEndpoint: observerEndpoint)
        XCTAssertTrue(try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID]).entries.isEmpty)
        target.session.pendingInstructions.removeAll()
        observer.session.oversight.pendingAutoWake?.task?.cancel()
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testQuietBatchReorderingKeepsFailureSuppressedWithoutBlockingFreshAdmissionBases() throws {
        typealias Notices = AgentSessionLinkPassiveStatusNotices
        for freshBasis in ["ordinary", "status", "attention", "overflow", "manual"] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            var reducer = Notices(observerEndpoint: endpoint, queueEpoch: Self.laneQueueEpoch)
            func sample(_ index: Int, _ settled: UInt64, _ ordinary: UInt64, status: Notices.Status = .idle) -> Notices.Sample {
                .init(
                    reference: Self.laneReference(index), targetEndpoint: Self.laneTargetEndpoint(index),
                    targetSessionID: Self.targetID(index), displayName: "Lane \(index)", status: status,
                    idleForSend: status == .idle, runFacts: .init(settledThrough: settled, ordinaryThrough: ordinary)
                )
            }
            func publish(_ snapshot: Notices.Snapshot) {
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
            }
            reducer.enable(samples: [sample(0, 8, 8), sample(1, 8, 8)], linkSetRevision: 1)
            reducer.setAutoWakeLanes((0 ..< 2).map { .init(
                reference: Self.laneReference($0), targetEndpoint: Self.laneTargetEndpoint($0),
                targetSessionID: Self.targetID($0), isEffectivelySelected: true
            ) })
            reducer.reconcile(samples: [sample(0, 9, 9), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            let original = reducer.snapshot
            XCTAssertEqual(original.entries.map(\.reference), [Self.laneReference(0), Self.laneReference(1)])
            publish(original)
            let first = try reserveQuietWake(fixture)
            let frozen = try XCTUnwrap(first.passive?.receipt)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: first.dispatchID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: first.dispatchID)
            let failed = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)

            // Only A's quiet cutoff/metadata advances: display order becomes B,A, not a new failure.
            reducer.reconcile(samples: [sample(0, 10, 9), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            let quiet = reducer.snapshot
            XCTAssertEqual(quiet.entries.map(\.reference), [Self.laneReference(1), Self.laneReference(0)])
            XCTAssertEqual(quiet.entries.last?.edgeSequence, original.entries.first?.edgeSequence)
            XCTAssertEqual(quiet.entries.last?.ordinaryThrough, 9)
            XCTAssertEqual(quiet.entries.last?.receiptSettledThrough, 10)
            XCTAssertGreaterThan(try XCTUnwrap(quiet.entries.last?.changeSequence), try XCTUnwrap(original.entries.first?.changeSequence))
            XCTAssertEqual(frozen.deliveredStatuses.map(\.reference), [Self.laneReference(0), Self.laneReference(1)])
            XCTAssertEqual(frozen.deliveredStatuses.map(\.settledThrough), [9, 9])
            for _ in 0 ..< 3 {
                publish(quiet)
            }
            XCTAssertNil(fixture.session.oversight.pendingAutoWake, "\(freshBasis): quiet-only reordering must not rearm the failed batch")
            guard fixture.session.oversight.pendingAutoWake == nil else {
                fixture.session.oversight.pendingAutoWake?.task?.cancel()
                continue
            }
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failed)

            switch freshBasis {
            case "ordinary":
                reducer.reconcile(samples: [sample(0, 11, 11), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            case "status":
                reducer.reconcile(samples: [sample(0, 10, 9, status: .waiting), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            case "attention":
                XCTAssertEqual(reducer.requestAttention(
                    reference: Self.laneReference(1), targetEndpoint: Self.laneTargetEndpoint(1),
                    targetSessionID: Self.targetID(1), linkSetRevision: 1
                ), .accepted)
            case "overflow", "manual": break
            default: return XCTFail("Unknown admission control")
            }
            var successor = reducer.snapshot
            if freshBasis == "overflow" {
                // Existing anonymous overflow producer shape; retain the reducer's exact row order.
                successor = .init(
                    observerEndpoint: successor.observerEndpoint, queueEpoch: successor.queueEpoch,
                    queueRevision: successor.queueRevision + 1, linkSetRevision: successor.linkSetRevision,
                    isEnabled: successor.isEnabled, isDeliverable: successor.isDeliverable,
                    entries: successor.entries, attentionRequests: successor.attentionRequests,
                    unacknowledgedOverflowCount: 1, overflowProduced: successor.overflowProduced + 1,
                    autoWakeLanes: successor.autoWakeLanes
                )
            }
            publish(successor)
            if freshBasis == "manual" {
                XCTAssertNil(fixture.session.oversight.pendingAutoWake)
                XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
            }
            let next = try reserveQuietWake(fixture)
            XCTAssertEqual(next.passive?.receipt.deliveredStatuses.map(\.reference), successor.entries.map(\.reference))
            XCTAssertEqual(next.passive?.receipt.deliveredStatuses.map(\.settledThrough), successor.entries.map(\.receiptSettledThrough))
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.isManual, freshBasis == "manual")
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: next.dispatchID), freshBasis)
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: next.dispatchID)
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, freshBasis == "manual" ? failed : successor.wakeEligibilityFingerprint)
            for _ in 0 ..< 3 {
                publish(successor)
            }
            XCTAssertNil(fixture.session.oversight.pendingAutoWake, "\(freshBasis): one attempt, not a retry loop")
        }
    }

    func testF3QuietLaneNewOrdinaryCoverageRearmsFailureBeforeClaimAndWhenBudgetOmitted() throws {
        for omitted in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            if omitted {
                let live = Self.inventory(observerSessionID: fixture.sessionID, revision: 1)
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(.init(
                    observerSessionID: fixture.sessionID, linkSetRevision: 1,
                    items: live.items + (2 ..< 200).map { index in
                        .init(
                            targetSessionID: UUID(uuidString: String(format: "F3000000-0000-0000-0000-%012d", index))!,
                            displayName: String(repeating: "inventory & lane", count: 8),
                            capabilityNames: ["poll", "read", "wait"]
                        )
                    }
                ), to: endpoint)
            }
            typealias Notices = AgentSessionLinkPassiveStatusNotices
            var reducer = Notices(observerEndpoint: endpoint, queueEpoch: Self.laneQueueEpoch)
            func sample(_ index: Int, _ settled: UInt64, _ ordinary: UInt64) -> Notices.Sample {
                .init(
                    reference: Self.laneReference(index),
                    targetEndpoint: Self.laneTargetEndpoint(index),
                    targetSessionID: Self.targetID(index),
                    displayName: index == 0 && omitted ? String(repeating: "&", count: 120) : "Lane \(index)",
                    status: .idle,
                    latestVisibleAssistantPreview: index == 0 && omitted ? String(repeating: "&", count: 280) : "finished",
                    runFacts: .init(settledThrough: settled, ordinaryThrough: ordinary)
                )
            }
            reducer.enable(samples: [sample(0, 8, 8), sample(1, 8, 8)], linkSetRevision: 1)
            reducer.setAutoWakeLanes((0 ..< 2).map { .init(reference: Self.laneReference($0), targetEndpoint: Self.laneTargetEndpoint($0), targetSessionID: Self.targetID($0), isEffectivelySelected: true) })
            // C precedes B in the real detail order, so the existing budget reserves small C and
            // can omit large B. B's quiet close preserves its earlier unpaid ordinary contribution.
            reducer.reconcile(samples: [sample(0, 8, 8), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            reducer.reconcile(samples: [sample(0, 9, 9), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            reducer.reconcile(samples: [sample(0, 10, 9), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
            if omitted {
                let claim = try reserveQuietWake(fixture)
                let rendered = try XCTUnwrap(claim.passive?.receipt.deliveredStatuses)
                XCTAssertTrue(rendered.contains { $0.reference == Self.laneReference(1) })
                XCTAssertFalse(rendered.contains { $0.reference == Self.laneReference(0) }, "B truly did not fit, not a fabricated receipt")
                XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
            } else {
                let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                XCTAssertNil(fixture.viewModel.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: .autoWake(wakeID: wake.wakeID), observerSessionID: fixture.sessionID))
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session)
            }
            let failed = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
            for _ in 0 ..< 3 {
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
            }
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            reducer.reconcile(samples: [sample(0, 11, 11), sample(1, 9, 9)], linkSetRevision: 1, deliverable: true)
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
            XCTAssertNotEqual(reducer.snapshot.wakeEligibilityFingerprint, failed)
            let next = try reserveQuietWake(fixture)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: next.dispatchID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: next.dispatchID)
            for _ in 0 ..< 3 {
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
            }
            XCTAssertNil(fixture.session.oversight.pendingAutoWake, "one rearm for new ordinary coverage, never a metadata retry loop")
        }
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testClaudeMissingReturnedNoopEvidencePreservesOrdinaryPhysicalEnvelopesFullReminderAndNearCap() async throws {
        for reminder in [false, true] {
            for nearCap in [false, true] {
                for basis in ["routine", "overflow"] {
                    var texts: [String] = []
                    var fragmentBytes: [Int] = []
                    var renderedRows: [[String]] = []
                    for routine in [false, true] {
                        let fixture = try makeFixture()
                        fixture.session.selectedAgent = .claudeCode
                        let catalog = try publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true)
                        let token = try XCTUnwrap(catalog.routeToken)
                        fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
                        fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in token }
                        fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in candidate == token && tabID == fixture.tabID }
                        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
                        func publish(_ revision: UInt64) {
                            let small = Self.inventory(observerSessionID: fixture.sessionID, revision: revision)
                            let extra: [AgentSessionLinkPromptInventoryItem] = nearCap ? (2 ..< 200).map { index in
                                .init(
                                    targetSessionID: UUID(uuidString: String(format: "C4000000-0000-0000-0000-%012d", index))!,
                                    displayName: String(repeating: "inventory & lane", count: 8),
                                    capabilityNames: ["poll", "read", "wait"]
                                )
                            } : []
                            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(.init(
                                observerSessionID: fixture.sessionID,
                                linkSetRevision: revision,
                                items: small.items + extra
                            ), to: endpoint)
                            let offered = Self.laneSnapshot(observerEndpoint: endpoint, linkSetRevision: revision, queueRevision: revision)
                            let snapshot = AgentSessionLinkPassiveStatusNotices.Snapshot(
                                observerEndpoint: endpoint, queueEpoch: offered.queueEpoch, queueRevision: revision,
                                linkSetRevision: revision, isEnabled: true, isDeliverable: true,
                                entries: (basis == "overflow" ? [] : offered.entries).map { row in
                                    .init(
                                        reference: row.reference,
                                        targetEndpoint: row.targetEndpoint,
                                        targetSessionID: row.targetSessionID,
                                        displayName: nearCap ? String(repeating: "&", count: 120) : row.displayName,
                                        fromStatus: row.fromStatus,
                                        toStatus: row.toStatus,
                                        observedAt: row.observedAt,
                                        latestVisibleAssistantPreview: nearCap ? String(repeating: "&", count: 280) : "finished",
                                        changeSequence: row.changeSequence,
                                        edgeSequence: row.edgeSequence
                                    )
                                }, unacknowledgedOverflowCount: basis == "overflow" ? 1 : 0,
                                overflowProduced: basis == "overflow" ? 1 : 0, autoWakeLanes: offered.autoWakeLanes
                            )
                            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
                        }
                        publish(1)
                        if reminder {
                            let owner = fixture.session.beginRunAttempt(source: "test.copy.primer")
                            fixture.session.runState = .running
                            let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(fixture.session.runID))
                            _ = await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
                                session: fixture.session, text: "primer", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false
                            )
                            XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.copy.primer.finished"))
                            fixture.session.runState = .completed
                        }
                        fixture.session.oversight.autoWakeOnUpdates = true
                        publish(reminder ? 2 : 1)
                        if !routine {
                            var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                            attempt.admissionBasis = .manual
                            fixture.session.oversight.pendingAutoWake = attempt
                        }
                        let claim = try reserveQuietWake(fixture)
                        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.selfNoopHintIsCurrent(for: fixture.session))
                        XCTAssertFalse(claim.routineQuietCheckIn, "Routine opportunity alone cannot substitute for current returned-definition evidence")
                        let owner = try beginAndAcquireQuietWake(fixture, claim: claim)
                        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(fixture.session.runID))
                        _ = await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
                            session: fixture.session, text: "", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false
                        )
                        let sent = await fixture.nativeController.sentMessages
                        let physical = try XCTUnwrap(sent.last)
                        XCTAssertFalse(physical.contains("Nothing needed? Call self_noop"), "Missing proof preserves ordinary transport even for the routine basis")
                        XCTAssertTrue(physical.contains(claim.fragment), "measure the physical provider bytes, not only a render handed to the test")
                        texts.append(physical)
                        fragmentBytes.append(claim.fragment.utf8.count)
                        try renderedRows.append(XCTUnwrap(claim.passive?.receipt.deliveredStatuses).map(\.targetEndpoint.sessionID.uuidString))
                    }
                    let data = try JSONSerialization.data(withJSONObject: [
                        "provider": "claudeCode", "adapter": "physical-native", "basis": basis, "guidance": reminder ? "reminder" : "full",
                        "budget": nearCap ? "near-cap" : "generous", "before": texts[0], "after": texts[1],
                        "beforeFragmentBytes": fragmentBytes[0], "afterFragmentBytes": fragmentBytes[1],
                        "beforeRows": renderedRows[0], "renderedRows": renderedRows[1]
                    ], options: [.sortedKeys])
                    print("QUIET_C4_ENVELOPE " + data.base64EncodedString())
                }
            }
        }
    }
}

extension AgentSessionLinkAutoWakeTests {
    private func installQuietNativeRoute(_ fixture: Fixture) throws {
        let token = try XCTUnwrap(publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true).routeToken)
        fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
        fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in token }
        fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { value, tabID in value == token && tabID == fixture.tabID }
    }

    /// Quiet ring/reprompt success belongs to the registered W3 tests, which enter the actual
    /// self_noop body and canonical native-host path. A declaration-free fake cannot prove it.
    func testEPersistentFailingTwoWayNativeRingAdvancesOrdinaryWatermarksAtExistingInterval() async throws {
        let codex = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder())
        let a = try makeFixture(windowID: 1)
        let b = try makeFixture(windowID: 2, codexController: codex)
        a.session.selectedAgent = .claudeCode
        b.session.selectedAgent = .codexExec
        try installQuietNativeRoute(a)
        let codexCatalog = MonitorInventoryPublisher(viewModel: b.viewModel, observerSessionID: b.sessionID, tabID: b.tabID)
        await codexCatalog.publishCodex(revision: 1, targetCount: 1)
        codex.setStartOrResumeHook { await codexCatalog.republishCurrentCodexCatalog() }
        addTeardownBlock { await codexCatalog.cleanupCodexCatalogPublications() }
        let host = LiveWindowEndpointHost()
        host.register(a.viewModel, windowID: 1)
        host.register(b.viewModel, windowID: 2)
        let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: .distantPast))
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: host, toolAdvertisementInvalidator: { _ in })
        let terminal = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        defer {
            a.viewModel.test_agentSessionLinkManagedMetadataProof = nil
            b.viewModel.test_agentSessionLinkManagedMetadataProof = nil
        }
        for (observer, target) in [(a, b), (b, a)] {
            observer.viewModel.test_agentSessionLinkManagedMetadataProof = { endpoint, requirements in
                let proof = await bridge.proveManagedMetadata(observer: endpoint, requirements: requirements)
                XCTAssertNotNil(proof, "the ring's isolated authority must authorize its physical handoff")
                return proof
            }
            guard case .added = await bridge.addMonitorLink(observerSessionID: observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else { return XCTFail("ring grant failed") }
            observer.session.isPreparingInitialWorktree = true
            observer.session.oversight.autoWakeOnUpdates = false
        }
        func finish(_ fixture: Fixture, _ owner: AgentRunOwnership) async throws {
            _ = await AgentRunTerminalCommitBarrier().commit(.init(
                binding: terminal.hooks.bindTerminalSession(fixture.session), ownership: owner, expectedRunID: fixture.session.runID,
                terminalState: .completed, source: "test.E.ring", attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: false, classifiesQuietCheckIn: true
            ))
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            try await AsyncTestWait.waitUntil("ring source idle frame accepted") { await bridge.test_pairedRunStatus(for: endpoint) == .idle }
            await bridge.test_settleTargetPublications()
            await bridge.test_refreshStatus(sessionIDs: [a.sessionID, b.sessionID])
        }
        for fixture in [a, b] {
            fixture.session.runState = .running
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            try await AsyncTestWait.waitUntil("ring ordinary running frame accepted") { await bridge.test_pairedRunStatus(for: endpoint) == .running }
            let owner = fixture.session.beginRunAttempt(source: "test.E.ordinary")
            fixture.session.noteAcceptedTaskInput()
            try await finish(fixture, owner)
        }
        do {
            b.viewModel.test_codexCoordinator.installTerminalCommitBarrier(AgentRunTerminalCommitBarrier(), terminalSessionBinder: terminal.hooks.bindTerminalSession)
            // One shared deterministic instant; timestamps are recorded INSIDE the actual fake
            // send/start boundary, not at reservation or by inferring that an adapter was called.
            let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
            let start = clock.wallNow
            var calls: [(provider: String, seconds: TimeInterval)] = []
            await a.nativeController.setFailSendAfterRecord(true)
            await a.nativeController.setSendSuspension {
                await MainActor.run { calls.append(("Claude", clock.wallNow.timeIntervalSince(start))) }
            }
            codex.setStartFailure(true) {
                await MainActor.run { calls.append(("Codex", clock.wallNow.timeIntervalSince(start))) }
            }
            for fixture in [a, b] {
                fixture.session.oversight.snoozeClock = clock.clock
                fixture.session.oversight.routineWakeIntervalEnabled = true
                fixture.session.oversight.routineWakeIntervalSeconds = 300
                fixture.session.isPreparingInitialWorktree = true
            }
            func freshNotices(for observer: Fixture) async throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
                let target = observer.session === a.session ? b : a
                try await AsyncTestWait.waitUntil("failing ring observer has the peer's exact fresh ordinary facts") {
                    await bridge.test_settleTargetPublications()
                    await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
                    return observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID]?.entries.first?.runFacts == target.session.quietLedger.facts
                }
                return try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID])
            }
            var maxQueueRows = 0
            // A real failure pays no receipt. Each failed ordinary closure advances a NEW source
            // watermark, so the peer can keep waking. The contract bounds cadence/queue, NOT an
            // invented universal cycle dampener or a new retry/backoff rule.
            for round in 0 ..< 8 {
                if round > 0 {
                    clock.advanceWithoutFiring(seconds: 299)
                    for fixture in [a, b] {
                        fixture.session.oversight.autoWakeOnUpdates = true
                        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
                        let notices = try await freshNotices(for: fixture)
                        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(notices, to: endpoint)
                        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "Fresh ordinary debt must still respect the existing interval")
                    }
                    XCTAssertEqual(calls.count, round * 2)
                    clock.advanceWithoutFiring(seconds: 1)
                }
                for fixture in [a, b] {
                    fixture.session.oversight.autoWakeOnUpdates = true
                    let notices = try await freshNotices(for: fixture)
                    let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
                    // Owner publication is an admission hint even when its bounded display value
                    // is unchanged. Existing timer expiry/readiness tests separately exercise the
                    // automatic re-drive; this fixture cancels its task to control physical sends.
                    fixture.viewModel.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(notices, to: endpoint)
                    // The peer may already have an interval-expiry readiness waiter. Hold both
                    // providers at the existing worktree hard gate, then cancel this exact task
                    // before releasing only this side for its controlled native transport call.
                    fixture.session.oversight.pendingAutoWake?.task?.cancel()
                    fixture.session.isPreparingInitialWorktree = false
                    guard fixture.session.oversight.pendingAutoWake != nil else {
                        return XCTFail("Failing ring has no reserved attempt at round=\(round) provider=\(fixture.session.selectedAgent) freshOrdinary=\(String(describing: notices.entries.first?.ordinaryThrough))")
                    }
                    let claim = try reserveQuietWake(fixture)
                    let before = try XCTUnwrap(fixture.session.quietLedger.facts)
                    let callCount = calls.count
                    let owner = fixture.session.selectedAgent == .codexExec
                        ? fixture.session.beginRunAttempt(source: "test.E.failing.codex")
                        : try beginAndAcquireQuietWake(fixture, claim: claim)
                    fixture.session.runState = .running
                    try await AsyncTestWait.waitUntil("failing ring running frame accepted") { await bridge.test_pairedRunStatus(for: endpoint) == .running }
                    if fixture.session.selectedAgent == .claudeCode {
                        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(fixture.session.runID))
                        let outcome = await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(session: fixture.session, text: "", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false)
                        guard case .failed = outcome else { return XCTFail("Expected physical Claude failure, got \(outcome)") }
                        _ = await AgentRunTerminalCommitBarrier().commit(.init(
                            binding: terminal.hooks.bindTerminalSession(fixture.session), ownership: owner, expectedRunID: fixture.session.runID,
                            terminalState: .failed, source: "test.E.claude.sendFailure", attachmentDisposition: .restoreToPending,
                            finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: false
                        ))
                    } else {
                        // The real Codex error path owns failed terminalization; do not insert a
                        // final row or mint a second completion on behalf of the fake provider.
                        fixture.session.runState = .completed
                        let outcome = await fixture.viewModel.test_codexCoordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
                        guard case .failed = outcome else { return XCTFail("Expected physical Codex failure, got \(outcome)") }
                    }
                    XCTAssertEqual(calls.count, callCount + 1, "Exactly one physical fake call per failed producer in this no-retry scenario")
                    let after = try XCTUnwrap(fixture.session.quietLedger.facts)
                    XCTAssertEqual(after.settledThrough, before.settledThrough + 1)
                    XCTAssertEqual(after.ordinaryThrough, after.settledThrough)
                    XCTAssertNil(fixture.session.activeRunOwnership)
                    try await AsyncTestWait.waitUntil("failing ring exact new paired ordinary closure accepted") {
                        let status = await bridge.test_pairedRunStatus(for: endpoint)
                        let facts = await bridge.test_pairedRunFacts(for: endpoint)
                        return status == .idle && facts == AgentRunQuietFacts(settledThrough: after.settledThrough, ordinaryThrough: after.ordinaryThrough, supplementalNeedsUser: false)
                    }
                    await bridge.test_settleTargetPublications()
                    await bridge.test_refreshStatus(sessionIDs: [a.sessionID, b.sessionID])
                    // Disable this side's automatic reservation while its peer's NEW ordinary
                    // closure arrives. It is re-enabled at the next controlled interval boundary.
                    fixture.session.oversight.autoWakeOnUpdates = false
                    fixture.session.isPreparingInitialWorktree = true
                    for observer in [a, b] {
                        let queue = try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID])
                        maxQueueRows = max(maxQueueRows, queue.entries.count)
                        XCTAssertLessThanOrEqual(queue.entries.count, 1, "One linked target keeps one coalesced row, not one row per failure")
                        XCTAssertEqual(queue.unacknowledgedOverflowCount, 0)
                        XCTAssertFalse(queue.entries.isEmpty, "No acceptance means no invented delivery/payment")
                    }
                }
            }
            for provider in ["Claude", "Codex"] {
                let times = calls.filter { $0.provider == provider }.map(\.seconds)
                XCTAssertEqual(times, (0 ..< 8).map { TimeInterval($0 * 300) })
                for (prior, next) in zip(times, times.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(next - prior, 300)
                }
            }
            for fixture in [a, b] {
                XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: 9, ordinaryThrough: 9))
                XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            }
            print("QUIET_C5_FAILING_RING rounds=8 physicalFailures=\(calls.count) providerCallSeconds=\(calls.map { "\($0.provider):\(Int($0.seconds))" }.joined(separator: ",")) minSameProviderIntervalSeconds=300 maxQueueRows=\(maxQueueRows) overflow=0 finalOrdinaryThrough=9,9 policy=existing-no-universal-damping")
        }
    }

    func testEPersistentNativeFailureKeepsQueueAndIntervalAndHardGatesWithoutNewBackoff() async throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .claudeCode
        try installQuietNativeRoute(fixture)
        let clock = installSnoozeClock(fixture)
        fixture.session.oversight.routineWakeIntervalEnabled = true
        fixture.session.oversight.routineWakeIntervalSeconds = 300
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishInventory(fixture, revision: 1)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let claim = try reserveQuietWake(fixture)
        let owner = try beginAndAcquireQuietWake(fixture, claim: claim)
        await fixture.nativeController.setFailSendAfterRecord(true)
        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(fixture.session.runID))
        _ = await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(session: fixture.session, text: "", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false)
        let sendsAfterFailure = await fixture.nativeController.sentMessages.count
        XCTAssertGreaterThan(sendsAfterFailure, 0)
        let suppressed = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
        fixture.session.runState = .completed
        for _ in 0 ..< 100 {
            clock.advanceWithoutFiring(seconds: 6)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        }
        let afterTicks = await fixture.nativeController.sentMessages.count
        XCTAssertEqual(afterTicks, sendsAfterFailure)
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, suppressed)
        XCTAssertFalse(try XCTUnwrap(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]).entries.isEmpty, "Failure pays nothing and expiry does not erase queued work")
        fixture.session.isPreparingInitialWorktree = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 1, metadataSequenceOffset: 1)
        try await AsyncTestWait.waitUntil("new edge waits on the existing hard readiness gate") {
            fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
        }
        let sendsWhileHardBlocked = await fixture.nativeController.sentMessages.count
        XCTAssertEqual(sendsWhileHardBlocked, sendsAfterFailure)
        fixture.session.oversight.pendingAutoWake?.task?.cancel()
        fixture.session.isPreparingInitialWorktree = false
        let successor = try reserveQuietWake(fixture)
        XCTAssertNotEqual(successor.dispatchID, claim.dispatchID)
        XCTAssertEqual(fixture.session.oversight.routineWakeIntervalSeconds, 300)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: successor.dispatchID)
        print("QUIET_C5_FAILURE_CADENCE ticks=100 advancedSeconds=600 extraPhysicalRetries=0 queuePreserved=true existingIntervalSeconds=300 hardGatePreserved=true")
    }
}

extension AgentSessionLinkAutoWakeTests {
    func testSameValuedAuthoritativeQueueStillRedrivesObserverReadinessAfterHardGate() async throws {
        let observer = try makeFixture()
        observer.session.selectedAgent = .claudeCode
        try installQuietNativeRoute(observer)
        let target = try makeFixture(fenceProviderLaunch: true, windowID: 2)
        let host = LiveWindowEndpointHost()
        host.register(observer.viewModel, windowID: 1)
        host.register(target.viewModel, windowID: 2)
        let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: .distantPast))
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: host, toolAdvertisementInvalidator: { _ in })
        guard case .added = await bridge.addMonitorLink(observerSessionID: observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else { return XCTFail("readiness grant failed") }
        // The link-time seed carries no paired proof, and first paired facts baseline a new lane.
        // Settle the lane's paired resting baseline before the target runs; otherwise whether the
        // owed run is visible depends on whether a refresh happened to sample it mid-run.
        var targetSamples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        bridge.test_onPassiveSample = { sample in
            if sample.targetSessionID == target.sessionID { targetSamples.append(sample) }
        }
        await bridge.test_settleTargetPublications()
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        XCTAssertEqual(targetSamples.last?.status, .idle)
        XCTAssertEqual(targetSamples.last?.runFacts, .zero, "the observer must hold the lane's paired resting baseline")
        observer.session.oversight.autoWakeOnUpdates = true
        observer.session.isPreparingInitialWorktree = true
        let replay = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        _ = await AgentQuietCheckInReplay.settle(target.session, harness: replay, form: 3, wakeID: UUID())
        await bridge.test_settleTargetPublications()
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        let owed = try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID])
        XCTAssertTrue(owed.entries.contains(where: \.isRoutineWakeEligible))
        try await AsyncTestWait.waitUntil("owned readiness waiter is subscribed") {
            observer.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
        }
        let reserved = try XCTUnwrap(observer.session.oversight.pendingAutoWake)
        let beforeReady = await observer.nativeController.sentMessages.count
        XCTAssertEqual(beforeReady, 0)
        observer.session.isPreparingInitialWorktree = false
        // No passive publication from the test. The ordinary indexed authoritative refresh used to
        // provide the admission hint even when the target's queue/display value remained identical.
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        XCTAssertEqual(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID], owed)
        try await AsyncTestWait.waitUntil("same-valued queue's owned readiness waiter admits provider preparation") {
            observer.session.oversight.pendingAutoWake?.phase == .preparingDispatch
        }
        XCTAssertEqual(observer.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID], owed)
        // Preparation admission is the assertion, not fabricated transport acceptance/payment.
        // The registered W3 Claude/Codex-first rings separately prove accepted physical handoffs.
        observer.session.oversight.pendingAutoWake?.task?.cancel()
        observer.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: reserved.observerEndpoint, reason: .settingDisabled)
    }
}
