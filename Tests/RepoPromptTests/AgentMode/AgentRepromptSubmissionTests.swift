import AppKit
import Combine
import Foundation
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI
import XCTest

@MainActor
final class AgentRepromptSubmissionTests: XCTestCase {
    func testFollowUpKeysRespectModeAndIdleEditing() {
        var props = AgentComposerProps.empty
        XCTAssertNil(props.followUpAction(for: .tab, behavior: .steer, shortcutsEnabled: true))
        XCTAssertNil(props.followUpAction(for: .returnKey, behavior: .queue, shortcutsEnabled: true))
        props.canQueueWhileRunning = true
        for behavior in AgentFollowUpBehavior.allCases {
            XCTAssertEqual(props.followUpAction(for: .returnKey, behavior: behavior, shortcutsEnabled: false), behavior)
            XCTAssertEqual(props.followUpAction(for: .alternate, behavior: behavior, shortcutsEnabled: true), behavior == .queue ? .steer : .queue)
            XCTAssertEqual(props.followUpAction(for: .tab, behavior: behavior, shortcutsEnabled: true), .queue)
            XCTAssertNil(props.followUpAction(for: .tab, behavior: behavior, shortcutsEnabled: false))
            XCTAssertNil(props.followUpAction(for: .alternate, behavior: behavior, shortcutsEnabled: false))
        }
    }

    func testReturnPreferenceUsesTheLiveSessionAndKeepsQueuedDraftsEditable() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .running
        let vm = fixture.viewModel
        let tab = session.tabID
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tab, session: session))
        actions.storeDraft(tab, "held", 0)
        XCTAssertTrue(actions.canSteerMessage(target))
        session.runState = .waitingForApproval
        XCTAssertEqual(
            actions.queueMessage(target, "held", .returnPreference),
            .refused(message: AgentModeViewModel.staleComposerSubmitTargetMessage)
        )
        let waiting = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tab, session: session))
        XCTAssertFalse(actions.canSteerMessage(waiting))
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.draftText, "held")
        XCTAssertEqual(actions.queueMessage(waiting, "held", .returnPreference), .queued)
        let row = try XCTUnwrap(session.userQueuedComposerMessages(canPromoteUnreserved: false).first)
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tab, id: row.id))
        XCTAssertEqual(session.draftText, "held")
        session.runState = .completed
        let idle = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tab, session: session))
        XCTAssertEqual(actions.queueMessage(idle, "held", .returnPreference), .notEligible)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    func testQueuePreferenceDoesNotSteerWhenComputerUseBlocksTheQueue() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.selectedAgent = .codexExec
        session.installRunID(UUID())
        session.runState = .running
        session.codexControllerFeatureState = .init(
            computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled
        )
        let vm = fixture.viewModel
        let tab = session.tabID
        let props = AgentComposerProjection.props(vm: vm, subject: .tab(tab))
        XCTAssertFalse(props.canQueueWhileRunning)
        XCTAssertNil(props.followUpAction(for: .tab, behavior: .queue, shortcutsEnabled: true))
        XCTAssertEqual(props.followUpAction(for: .returnKey, behavior: .queue, shortcutsEnabled: true), .queue)
        let target = try XCTUnwrap(props.submitTarget)
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
        actions.storeDraft(tab, "keep", 0)
        guard case .refused = actions.queueMessage(target, "keep", .returnPreference) else {
            return XCTFail("A blocked queue must not fall back to immediate dispatch")
        }
        XCTAssertEqual(session.draftText, "keep")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        actions.storeDraft(tab, "/computer-use off", 0)
        XCTAssertEqual(actions.queueMessage(target, "/computer-use off", .returnPreference), .notEligible, "Keep local control on Send")
    }

    func testExplicitSteerAdoptsTheVisibleDraftWithoutStartingAnAutoSendRewrite() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let vm = fixture.viewModel
        vm.setRepromptMode(.sendAutomatically)
        let session = fixture.session
        try fixture.installPersistentWriter()
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .running
        let actions = AgentComposerActions.make(vm: vm, subject: .currentTab, composerUI: vm.ui.composer, windowID: 1)
        vm.storeDraftText(for: session.tabID, "Visible draft")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        XCTAssertFalse(actions.prepareReprompt(target, "Visible draft", false))
        XCTAssertNil(vm.repromptOperation)
        XCTAssertTrue(actions.prepareReprompt(target, "Visible draft", true))
        XCTAssertNotNil(vm.repromptOperation, "An ordinary send still starts Re-prompt")
    }

    func testApprovalAfterExplicitSteerClaimRestoresDraftInsteadOfHidingAFollowUp() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.beginRunAttempt(source: "explicit-steer")
        session.runState = .running
        let vm = fixture.viewModel
        let tab = session.tabID
        vm.storeDraftText(for: tab, "steer")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tab, session: session))
        XCTAssertTrue(vm.canSteerComposerMessage(for: session))
        var latch = AgentComposerSubmissionLatch()
        let attempt = try XCTUnwrap(latch.begin(target: target, rawDraftSnapshot: "steer", requiresActiveSteering: true))
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected a live steer claim")
        }
        XCTAssertEqual(session.draftText, "")
        session.runState = .waitingForApproval
        vm.storeDraftText(for: tab, "new typing")
        let result = await vm.executePresentedComposerSubmitAttempt(text: "steer", claim: claim)
        guard case .blocked = result else { return XCTFail("Steering must stop at the approval") }
        XCTAssertEqual(session.draftText, "steer\nnew typing")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertFalse(session.items.contains { $0.kind == .user })
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
    }

    func testBusyFilesStayEditableAndRefusalRestoresSiblingsInOrder() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .waitingForApproval
        let vm = fixture.viewModel
        let tab = session.tabID
        let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(UUID()).txt")
        try Data("contents".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = AgentFileAttachment(source: .localFile(path: url.path))
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        session.pendingFileAttachments = [file]
        session.pendingTaggedFileAttachments = [tag]
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tab, session: session))
        actions.storeDraft(tab, "first", 0)
        vm.repromptUIStore.recoveries[tab] = .init(
            text: "first", originalDraft: "original", reason: "kept", draftAtInvalidation: "first",
            requiresDecision: false, bypassesPreparation: true
        )
        XCTAssertEqual(actions.queueMessage(target, "first", .providerFollowUp), .notEligible)
        XCTAssertEqual(actions.queueMessage(target, "first", .returnPreference), .notEligible, "Send must adopt a matching recovered rewrite")
        XCTAssertFalse(actions.canSteerMessage(target), "Waiting for approval cannot turn an override into an invisible follow-up")
        guard case .refused = actions.queueMessage(target, "first", .explicit) else { return XCTFail("Lost rewrite ownership") }
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        vm.repromptUIStore.recoveries[tab] = nil
        XCTAssertEqual(actions.queueMessage(target, "first", .providerFollowUp), .queued)
        let row = try XCTUnwrap(session.userQueuedComposerMessages(canPromoteUnreserved: true).first)
        XCTAssertFalse(row.canPromoteNow)
        XCTAssertEqual(row.attachmentCount, 1)
        XCTAssertEqual(row.taggedFileCount, 1)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tab, id: row.id))
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        let restored = actions.loadDraft(tab)
        XCTAssertEqual(restored.text, "first")
        actions.storeDraft(tab, restored.text, restored.restorationSequence)
        XCTAssertEqual(actions.queueMessage(target, restored.text, .explicit), .queued)
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tab, rawDraftSnapshot: "second"), .queued)
        vm.storeDraftText(for: tab, "newer")
        let head = session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        var launched = false
        await vm.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: head,
            launch: .init { target, input, outcome in
                launched = true
                XCTAssertEqual(target.items.last?.attachments, [file])
                XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(target)?.map(\.text), ["second"])
                XCTAssertEqual(input.followUpAttachments, [file])
                outcome.recordStartFailure(message: "refused")
            }
        )
        XCTAssertTrue(launched)
        XCTAssertEqual(session.draftText.split(separator: "\n"), ["first", "second", "newer"])
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertEqual(session.composerState.recoveredQueue.flatMap(\.attachments), [file])
    }

    func testAcceptedClaudeTaskRestoresUnwrittenQueuedTagsOnlyOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        let tag = AgentTaggedFileAttachment(relativePath: "Input.swift", displayName: "Input.swift")
        let turn = AgentQueuedComposerTurn(displayText: "review", tags: [tag], workflow: nil, workflowGeneration: 0)
        let input = AgentRunPendingInstruction(
            providerText: "expanded", localDraftText: "review", stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
        )
        var delivery: ((Bool) -> Void)?
        await fixture.viewModel.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: input,
            launch: .init { _, _, outcome in
                delivery = outcome.installQueuedClaudeDelivery()
                outcome.recordAccepted()
            }
        )
        XCTAssertEqual(session.items.last?.id, turn.id)
        let receipt = try XCTUnwrap(delivery)
        receipt(false)
        receipt(false)
        XCTAssertFalse(session.items.contains { $0.id == turn.id })
        XCTAssertEqual(session.draftText, "review")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.first?.tags, [tag])
    }

    func testDelayedClaudeRefusalAfterStopCannotRecoverASuccessorQueue() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        func entry(_ name: String) -> AgentRunPendingInstruction {
            let tag = AgentTaggedFileAttachment(relativePath: name, displayName: name)
            let turn = AgentQueuedComposerTurn(displayText: name, tags: [tag], workflow: nil, workflowGeneration: 0)
            return AgentRunPendingInstruction(
                providerText: "expanded", localDraftText: name, stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
            )
        }
        var delivery: ((Bool) -> Void)?
        await fixture.viewModel.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: entry("old"),
            launch: .init { _, _, outcome in
                delivery = outcome.installQueuedClaudeDelivery()
                outcome.recordAccepted()
            }
        )
        session.stopState.invalidateScheduledStarts()
        session.stopState.invalidateQueuedDeliveries()
        let successor = entry("new")
        session.pendingInstructions = [successor]
        try XCTUnwrap(delivery)(false)
        XCTAssertEqual(session.draftText, "old")
        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["old"])
        XCTAssertEqual(session.pendingInstructions, [successor])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["old", "new"])
    }

    func testDequeuedDraftSurvivesASaveAndRetirementExactlyOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        let file = AgentFileAttachment(source: .localFile(path: "/fixture/queued.txt"))
        let turn = AgentQueuedComposerTurn(displayText: "later", attachments: [file], tags: [], workflow: nil, workflowGeneration: 0)
        let input = AgentRunPendingInstruction(
            providerText: "expanded", localDraftText: "later", stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
        )
        let scope = fixture.viewModel.runtimeSessionStore
        scope.continuation.makeRunHooks(prepareLaunch: { nil }).startFollowUpRun(session, input)
        var payload = AgentSession(name: "Between dequeue and start")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: payload.name, payload: &payload)
        XCTAssertEqual(payload.pendingComposerQueueRecovery?.map(\.text), ["later"])
        XCTAssertEqual(payload.pendingComposerQueueRecovery?.flatMap(\.attachments), [file])
        scope.beginRetirement()
        await scope.continuation.drainPendingStarts(for: session)
        XCTAssertFalse(session.composerState.hasDispatchingTurns)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session), payload.pendingComposerQueueRecovery)
    }

    func testComposerQueueRetainsTextDuringAttachmentImport() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .running
        let vm = fixture.viewModel
        vm.storeDraftText(for: session.tabID, "see attachment")
        let intake = session.beginDraftAttachmentIntake()
        defer { intake.cancel() }
        guard case .refused = vm.enqueueComposerMessage(tabID: session.tabID) else {
            return XCTFail("A deferred paste must keep its draft until its file is available")
        }
        XCTAssertEqual(session.draftText, "see attachment")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    func testComposerQueueSeparatesIdenticalDraftsFromOrdinaryFollowUps() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        let tabID = session.tabID
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "idle"), .notEligible)
        session.runState = .running
        session.pendingInstructions = [.providerOnly("other")]
        let original = session.items
        for _ in 0 ..< 2 {
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "same"), .queued)
        }
        let rows = session.userQueuedComposerMessages(canPromoteUnreserved: true)
        XCTAssertEqual(rows.map(\.displayText), ["same", "same"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(session.items, original)
        let id = try XCTUnwrap(rows.last?.id)
        session.mcpFollowUpRunPending = true
        XCTAssertFalse(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
        guard case .blocked = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id) else {
            return XCTFail("Send now must not race a reserved follow-up")
        }
        session.mcpFollowUpRunPending = false
        vm.storeDraftText(for: tabID, "new draft")
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
        XCTAssertFalse(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
        XCTAssertTrue(session.draftText.hasPrefix("same"))
        XCTAssertTrue(session.draftText.hasSuffix("new draft"))
        XCTAssertEqual(session.pendingInstructions.first, .providerOnly("other"))
        XCTAssertEqual(session.pendingInstructions.last?.queuedTurn?.id, rows.first?.id)
    }

    private struct QueueComposerHost: View {
        let vm: AgentModeViewModel
        let tab: UUID
        // A subsequent draft publication would independently reload the editor and mask a missed clear.
        let props: AgentComposerProps
        @State private var reset = false
        @FocusState private var focused: Bool

        var body: some View {
            AgentComposerView(
                props: props, placeholderText: "Send a message...",
                actions: .make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1),
                promptManager: nil, workspaceSearchService: nil, selectionCoordinator: nil,
                windowID: 1, currentTabID: tab, subject: .tab(tab), repromptStore: vm.repromptUIStore,
                pendingSubmissionStore: vm.ui.composer, resetTextFieldTrigger: $reset,
                composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0),
                bubbleTopOverflow: .constant(0), isFocused: _focused
            )
        }
    }

    func testQueueClearsFocusedComposerTextStorage() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .running
        let vm = fixture.viewModel
        let tab = session.tabID
        let draft = "what's this about?"
        vm.storeDraftText(for: tab, draft)
        let composer = QueueComposerHost(vm: vm, tab: tab, props: AgentComposerProjection.props(vm: vm, subject: .tab(tab)))
        let host = NSHostingView(rootView: composer.frame(width: 640, height: 300))
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 300), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? AttachmentAwareTextView }.first)
        try await AsyncTestWait.waitUntil("composer restores draft") { editor.string == draft }
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        editor.setSelectedRange(NSRange(location: draft.utf16.count, length: 0))
        let queueReturn = try XCTUnwrap(editor.queueReturnHandler)
        XCTAssertTrue(queueReturn())
        let instruction = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertEqual(AgentQueuedDraft(instruction)?.text, draft)
        try await AsyncTestWait.waitUntil("focused composer clears queued draft") {
            host.layoutSubtreeIfNeeded()
            return editor.string.isEmpty
        }
        XCTAssertEqual(session.draftText, "")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.textStorage?.length, 0)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
    }

    func testComposerQueueCreatesRowOnlyAtLaunchAndRollsBackRefusal() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "  later  "), .queued)
        let instruction = try XCTUnwrap(session.pendingInstructions.first)
        let turn = try XCTUnwrap(instruction.queuedTurn)
        let data = try JSONEncoder().encode(XCTUnwrap(AgentQueuedDraft(instruction)))
        XCTAssertEqual(try JSONDecoder().decode(AgentQueuedDraft.self, from: data).text, "  later  ")
        session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        var launched = false
        await vm.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: instruction,
            launch: .init { target, input, outcome in
                launched = true
                XCTAssertEqual(target.items.last?.id, turn.id)
                XCTAssertEqual(target.items.last?.text, "later")
                XCTAssertEqual(input.followUpOptions.initialUserItemID, turn.id)
                outcome.recordStartFailure(message: "refused")
            }
        )
        XCTAssertTrue(launched)
        XCTAssertFalse(session.items.contains { $0.id == turn.id })
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertTrue(session.draftText.contains("later"))
    }

    func testShutdownWhileClaudeReceiptIsHeldPreservesBothQueuedDrafts() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        let vm = fixture.viewModel
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let turn = AgentQueuedComposerTurn(displayText: "head", tags: [tag], workflow: nil, workflowGeneration: 0)
        let entry = AgentRunPendingInstruction(
            providerText: "expanded", localDraftText: "head", stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
        )
        var delivery: ((Bool) -> Void)?
        await vm.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: entry,
            launch: .init { _, _, outcome in
                delivery = outcome.installQueuedClaudeDelivery()
                outcome.recordAccepted()
            }
        )
        session.runState = .running
        let file = AgentFileAttachment(source: .localFile(path: "/fixture/second.png"))
        session.pendingFileAttachments = [file]
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "second"), .queued)
        await vm.runService.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown, completion: .terminalTeardownCompleted
        )
        XCTAssertFalse(vm.runtimeSessionStore.isRetiring)
        try XCTUnwrap(delivery)(false)
        XCTAssertEqual(session.draftText, "head\nsecond")
        let drafts = try XCTUnwrap(AgentSessionPayloadBuilder.queuedDrafts(session))
        XCTAssertEqual(drafts.map(\.text), ["head\nsecond"])
        XCTAssertEqual(drafts.flatMap(\.attachments), [file])
        XCTAssertEqual(drafts.flatMap(\.tags), [tag])
    }

    func testShutdownPreservesOnlyLocalComposerInputForManualRecovery() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        let tag = AgentTaggedFileAttachment(relativePath: "Input.swift", displayName: "Input.swift")
        session.pendingTaggedFileAttachments = [tag]
        let file = AgentFileAttachment(source: .localFile(path: "/queued.png"))
        session.selectedAgent = .claudeCode
        session.pendingFileAttachments = [file]
        session.pendingInstructions = [.providerOnly("private provider input")]
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "review"), .queued)
        await vm.runService.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown, completion: .terminalTeardownCompleted
        )
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        var payload = AgentSession(name: "Recovery")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: "Recovery", payload: &payload)
        let saved = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(saved.pendingComposerQueueRecovery, [.init(text: "review", attachments: [file], tags: [tag], workflow: nil)])
    }

    func testRetirementRestoresAnUnstartedDequeuedTurnBeforeItsSiblings() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        for text in ["one", "two"] {
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: text), .queued)
        }
        let first = try XCTUnwrap(session.pendingInstructions.first)
        session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        let scope = vm.runtimeSessionStore
        scope.beginRetirement()
        await scope.continuation.startFollowUp(session: session, instruction: first, launch: nil)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["one", "two"])
    }

    func testOnlyEditsToRecoveredTextDirtyTheSessionIncludingRemoval() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        vm.storeDraftText(for: session.tabID, "before")
        session.composerState.recoveredQueue = [.init(text: "before", tags: [], workflow: nil)]
        session.isDirty = false
        vm.storeDraftText(for: session.tabID, "edited")
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(session.composerState.recoveredQueue.first?.text, "edited")
        session.isDirty = false
        vm.storeDraftText(for: session.tabID, "")
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        session.isDirty = false
        vm.storeDraftText(for: session.tabID, "ordinary text")
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
    }

    func testReplacingBindingClearsOnlyItsRecoveredComposerInput() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let vm = fixture.viewModel
        let tabID = session.tabID
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tabID), composerUI: vm.ui.composer, windowID: 1)
        XCTAssertTrue(vm.draftRuntime.restoreRejectedSubmission(
            session: session, draftText: "private A", attachments: [], taggedFiles: [tag], workflow: workflow,
            workflowMutationGeneration: session.userWorkflowSelectionMutationGeneration, message: ""
        ))
        let previous = try XCTUnwrap(vm.draftRuntime.ledger.tabs[tabID]?.pendingFragments.last?.sequence)
        session.composerState.recoveredQueue = [.init(text: "private A", tags: [tag], workflow: workflow)]
        session.installPersistentSessionBinding(binding)
        XCTAssertEqual(session.draftText, "private A")
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: binding.workspaceID))
        XCTAssertTrue(session.draftText.isEmpty)
        XCTAssertNil(session.selectedWorkflow)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        XCTAssertTrue(vm.draftRuntime.ledger.tabs[tabID]?.pendingFragments.isEmpty == true)
        let replacement = AgentComposerProjection.props(vm: vm, subject: .tab(tabID)).draftReplacementSequence
        XCTAssertGreaterThan(replacement, previous)
        actions.storeDraft(tabID, "private A", previous)
        XCTAssertTrue(session.draftText.isEmpty)
        vm.storeDraftText(for: tabID, "new B")
        XCTAssertEqual(session.draftText, "new B")
        let snapshot = actions.loadDraft(tabID)
        XCTAssertEqual(snapshot.restorationSequence, replacement)
        actions.storeDraft(tabID, "ordinary tab draft", snapshot.restorationSequence)
        session.installPersistentSessionBinding(binding)
        XCTAssertEqual(session.draftText, "ordinary tab draft")
    }

    func testRecoveredQueueKeepsWorkflowOnlyEntriesAndSubsequentTagEdits() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let tag = AgentTaggedFileAttachment(relativePath: "One.swift", displayName: "One.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let entry = AgentQueuedDraft(text: "", tags: [tag], workflow: workflow)
        XCTAssertEqual(entry.reviewText(selecting: nil), "Workflow “Inspect”")
        XCTAssertEqual(entry.reviewText(selecting: workflow.id), "")
        session.selectedWorkflow = workflow
        session.pendingTaggedFileAttachments = [tag]
        session.composerState.recoveredQueue = [entry]
        session.pendingTaggedFileAttachments.removeAll()
        var payload = AgentSession(name: "Edited recovery")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: payload.name, payload: &payload)
        let data = try JSONEncoder().encode(payload)
        let saved = try JSONDecoder().decode(AgentSession.self, from: data)
        let draft = try XCTUnwrap(saved.pendingComposerQueueRecovery?.first)
        XCTAssertTrue(draft.tags.isEmpty)
        XCTAssertEqual(draft.workflowID, workflow.id)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private template"))
        session.selectedWorkflow = nil
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: payload.name, payload: &payload)
        XCTAssertNil(payload.pendingComposerQueueRecovery)
    }

    func testStopRestoresQueuedWorkflowAndTagsWithoutRecoveringProviderSyntax() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let tag = AgentTaggedFileAttachment(relativePath: "One.swift", displayName: "One.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let file = AgentFileAttachment(source: .localFile(path: "/queued.png"))
        let turn = AgentQueuedComposerTurn(
            displayText: "inspect", attachments: [file], tags: [tag], workflow: workflow, workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
        session.pendingInstructions = [.init(
            providerText: "provider-only", localDraftText: "inspect", stopFence: AgentRunStartStopFence(session: session),
            queuedTurn: turn
        )]
        fixture.viewModel.runService.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(session.selectedWorkflow?.id, workflow.id)
        XCTAssertEqual(session.draftText, "inspect")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.first?.attachments, [file])
        session.pendingFileAttachments.removeAll()
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.first?.attachments, [])
    }

    #if DEBUG
        func testQueuedTurnRefusesUnavailableFileBeforeProviderDispatch() async throws {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            let session = fixture.session
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let vm = fixture.viewModel
            session.runState = .running
            let tag = AgentTaggedFileAttachment(relativePath: "Unavailable.swift", displayName: "Unavailable.swift")
            session.pendingTaggedFileAttachments = [tag]
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "inspect"), .queued)
            let instruction = try XCTUnwrap(session.pendingInstructions.first)
            let turn = try XCTUnwrap(instruction.queuedTurn)
            session.pendingInstructions.removeFirst()
            session.runState = .completed
            session.mcpFollowUpRunPending = true
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            var environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { nil }, prepareSession: { _ in }, availabilityFailure: { _ in nil },
                bindSession: { _ in .init(sessionID: sessionID, creation: nil) },
                providerSwitchRefusal: { _ in "Unexpected switch" }, input: vm.providerInputRuntime,
                workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
                composition: { preconditionFailure("A missing file must prevent dispatch") }
            )
            environment.test_startOverride = { _, _, _ in
                XCTFail("A queued turn with an unreadable file reached the provider")
                return true
            }
            var refusal: String?
            await vm.runtimeSessionStore.continuation.startFollowUp(
                session: session, instruction: instruction,
                launch: .init { target, input, outcome in
                    _ = await vm.runtimeSessionStore.startup.start(
                        session: target, initialMessage: input.providerText, taggedFileAttachments: input.queuedTurn?.tags ?? [],
                        directStartOptions: input.followUpOptions, startOutcome: outcome, claudeCoordinator: vm.claudeCoordinator,
                        links: vm.linkExecutionRuntime, environment: environment
                    )
                    if case let .startFailed(message) = outcome.outcome { refusal = message }
                }
            )
            XCTAssertTrue(try XCTUnwrap(refusal).contains(tag.relativePath))
            XCTAssertFalse(session.items.contains { $0.id == turn.id })
            XCTAssertFalse(session.mcpFollowUpRunPending)
            XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
            XCTAssertEqual(session.draftText, "inspect")
        }
    #endif

    private func makeRepromptCatalog() -> (APISettingsViewModel, PromptViewModel) {
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1), refreshAvailableModelsOnInit: false
        )
        return (api, prompt)
    }

    func testKeyLossRecoversCompletedRepromptWithoutModelListChange() async throws {
        let (api, prompt) = makeRepromptCatalog()
        defer { api.prepareForWindowClose() }
        api.isOpenAIKeyValid = true
        prompt.setAvailableModels([.gpt61SolLow])
        let fixture = try await AgentRepromptTestFixture(promptManager: prompt)
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let vm = fixture.viewModel
        vm.repromptAvailability = nil
        XCTAssertEqual(vm.resolvedRepromptModel(), .gpt61SolLow)
        let session = fixture.session
        vm.storeDraftText(for: session.tabID, "Original")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        XCTAssertTrue(vm.beginComposerReprompt(target: target, text: "Original", forceReview: true))
        try await ready(fixture)
        let rewrite = fixture.session.draftText
        XCTAssertNotEqual(rewrite, "Original")

        api.isOpenAIKeyValid = false
        try await AsyncTestWait.waitUntil("lost key invalidates the prepared draft", timeout: 5) {
            vm.repromptOperation == nil
        }
        XCTAssertEqual(prompt.availableModels, [.gpt61SolLow])
        XCTAssertEqual(fixture.session.draftText, "Original")
        XCTAssertEqual(vm.repromptUIStore.recoveries[fixture.session.tabID]?.text, rewrite)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testHiddenRepromptPublishesConfigurationAndKeepsEnabledUnavailableIntentReachable() async throws {
        let (api, prompt) = makeRepromptCatalog()
        defer { api.prepareForWindowClose() }
        let fixture = try await AgentRepromptTestFixture(promptManager: prompt)
        defer { fixture.cleanUp() }
        let viewModel = fixture.viewModel
        let button = OptionalToolbarButton.reprompt
        func isVisible() -> Bool {
            AgentStatusPillsRow.showsRepromptButton(viewModel.ui.statusPills.snapshot.reprompt, in: fixture.store.shownOptionalToolbarButtons)
        }
        XCTAssertFalse(isVisible())

        var modelAvailable = false
        viewModel.repromptAvailability = { modelAvailable && $0 == .gpt61SolLow }
        viewModel.setRepromptModelRaw(AIModel.gpt61SolLow.rawValue)
        XCTAssertNil(viewModel.ui.statusPills.snapshot.reprompt.resolvedModel)
        modelAvailable = true
        prompt.setAvailableModels([.gpt61SolLow])
        try await AsyncTestWait.waitUntil("hidden Re-prompt resolves updated catalog", timeout: 5) {
            viewModel.ui.statusPills.snapshot.reprompt.resolvedModel == .gpt61SolLow
        }
        fixture.store.setOptionalToolbarButton(button, shown: true)
        XCTAssertTrue(isVisible())
        XCTAssertTrue(viewModel.validateRepromptPillDisclosure(viewModel.ui.statusPills.snapshot.reprompt))
        let receiptKey = AgentRepromptDisclosure.key + viewModel.repromptAutomaticRecipient(for: .gpt61SolLow)
        let previousReceipt = UserDefaults.standard.object(forKey: receiptKey)
        defer { UserDefaults.standard.set(previousReceipt, forKey: receiptKey) }
        viewModel.setRepromptEnabled(true)

        fixture.store.setOptionalToolbarButton(button, shown: false)
        modelAvailable = false
        prompt.setAvailableModels([])
        try await AsyncTestWait.waitUntil("enabled Re-prompt observes lost model", timeout: 5) {
            !viewModel.ui.statusPills.snapshot.reprompt.isAvailable
        }
        let unavailable = viewModel.ui.statusPills.snapshot.reprompt
        XCTAssertTrue(unavailable.enabledIntent)
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertFalse(viewModel.validateRepromptPillDisclosure(unavailable))
        XCTAssertTrue(isVisible())
        viewModel.setRepromptEnabled(false)
        XCTAssertFalse(viewModel.ui.statusPills.snapshot.reprompt.enabledIntent)
        XCTAssertFalse(isVisible())
    }

    func testNextReturnUsesPreparedDraftWithoutATimingWindowAndOnlyInItsTab() {
        let store = AgentRepromptUIStore()
        let tabID = UUID(), otherTabID = UUID()
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "rewrite"))
        store.presentation = .init(id: UUID(), sourceTabID: tabID, original: "original", modelName: "model")
        store.presentation?.startedAt = .distantPast
        for phase in [AgentRepromptUIStore.Phase.generating, .refining, .clarifying, .completed, .failed] {
            store.presentation?.phase = phase
            XCTAssertTrue(store.hasPreparedDraft(tabID: tabID, text: "rewrite"), "The next Return must send even after a long wait")
            XCTAssertFalse(store.hasPreparedDraft(tabID: otherTabID, text: "rewrite"))
        }
        store.presentation = nil
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "rewrite"))
        store.recover(tabID: tabID, text: "rewrite", originalDraft: "original", reason: "changed", currentDraft: "rewrite", requiresDecision: true)
        XCTAssertTrue(store.hasPreparedDraft(tabID: tabID, text: "rewrite"))
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "An unrelated new request"))
        XCTAssertFalse(store.hasPreparedDraft(tabID: tabID, text: "/compact"))
        XCTAssertFalse(store.hasPreparedDraft(tabID: otherTabID, text: "rewrite"))
    }

    func testCurrentDraftOverrideFencesLateStreamAndRetainsFreshClaimBoundary() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Visible partial rewrite")
            _ = await gate.wait()
            try await publish("Late replacement must not win")
        })
        XCTAssertTrue(try fixture.begin(text: "Original in box"))
        try await AsyncTestWait.waitUntil("visible partial rewrite", timeout: 5) { fixture.session.draftText == "Visible partial rewrite" }
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        operation.useCurrentDraft("Visible partial rewrite")
        XCTAssertEqual(operation.phase, .completed)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        await gate.release()
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        XCTAssertEqual(fixture.session.draftText, "Visible partial rewrite")
        XCTAssertEqual(operation.phase, .completed)
        let claim = try fixture.claim(text: "Visible partial rewrite", local: true)
        XCTAssertEqual(fixture.viewModel.repromptDispatchTexts[claim.attempt.id], "Visible partial rewrite")
        XCTAssertNil(fixture.viewModel.repromptOperation)
    }

    func testImmediateSendHandoffClearsDraftBeforeAsyncWorkAndRestoresOnRejection() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.storeDraftText(for: tabID, "Ready to send")
        vm.repromptUIStore.recover(tabID: tabID, text: "Ready to send", originalDraft: "Original typed request", reason: "test", currentDraft: "Ready to send")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Ready to send")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted local send")
        }
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "", "Clear synchronously, before routing or session preparation")
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.text, "Ready to send")
        XCTAssertNil(vm.repromptUIStore.recoveries[tabID], "Recovery moves into the pending send, not a stale composer banner")
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.repromptDraft.recovery?.originalDraft, "Original typed request")
        XCTAssertTrue(fixture.session.items.isEmpty, "Pending UI must not change routing eligibility")
        vm.storeDraftText(for: tabID, "New typing")
        vm.releaseComposerSubmitClaim(claim)
        let result = await vm.executePresentedComposerSubmitAttempt(text: "Ready to send", claim: claim)
        guard case .blocked = result else { return XCTFail("Released claim must reject") }
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Ready to send\nNew typing")
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.originalDraft, "Original typed request")
        vm.finishPresentedComposerSubmitAttempt(claim, result: result)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Ready to send\nNew typing", "Recovery must be exactly once")
    }

    func testCancelledPreparedSendRetainsOriginalAndCleansTransferredWorkBeforeExecution() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original typed request"))
        try await ready(fixture)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let rewritten = fixture.session.draftText
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rewritten)
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted rewritten send")
        }
        XCTAssertEqual(vm.repromptDispatchOriginals[attempt.id], "Original typed request")
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertNil(vm.repromptDispatchOriginals[attempt.id])
        XCTAssertNil(vm.repromptDispatchTexts[attempt.id])
        XCTAssertNil(vm.repromptAudits[attempt.id])
        XCTAssertNil(vm.repromptSpeculations[attempt.id])
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.originalDraft, "Original typed request")
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.draftAtInvalidation, vm.draftRuntime.text(for: tabID))
        XCTAssertTrue(vm.repromptUIStore.hasPreparedDraft(tabID: tabID, text: rewritten))
        vm.repromptUIStore.recover(tabID: tabID, text: "New rewrite", originalDraft: "New original", reason: "new", currentDraft: "New draft")
        let newer = vm.repromptUIStore.recoveries[tabID]
        _ = await vm.executePresentedComposerSubmitAttempt(text: rewritten, claim: claim)
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID], newer, "Late cancelled executor must not replace newer recovery")
    }

    func testCancelPendingSendFencesDispatchAndRestoresOnlyOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.storeDraftText(for: tabID, "Pending message")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Pending message")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted local send")
        }
        XCTAssertTrue(vm.ui.composer.hasPendingSubmission(tabID: tabID))
        vm.storeDraftText(for: tabID, "Next draft")
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertFalse(vm.composerSubmitRuntime.isCurrent(claim))
        XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tabID))
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Pending message\nNext draft")
        // Loading the restored text acknowledges its ledger fragment, as the real editor does
        // before retrying that visible draft. Without this, the ledger deliberately retains it.
        let restoredSnapshot = vm.draftRuntime.loadSnapshot(tabID: tabID)
        XCTAssertEqual(restoredSnapshot.text, "Pending message\nNext draft")
        let retryTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let retryAttempt = AgentComposerSubmitAttempt(id: UUID(), target: retryTarget, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Pending message\nNext draft")
        guard case let .claimed(retryClaim) = vm.claimComposerSubmitForImmediatePresentation(retryAttempt) else {
            return XCTFail("Cancel must allow a fresh send before the previous executor settles")
        }
        defer { vm.finishPresentedComposerSubmitAttempt(retryClaim, result: .blocked(message: "test cleanup")) }
        let result = await vm.executePresentedComposerSubmitAttempt(text: "Pending message", claim: claim)
        guard case .blocked = result else { return XCTFail("Cancelled claim must not dispatch") }
        XCTAssertTrue(vm.composerSubmitRuntime.isCurrent(retryClaim), "Late cleanup must not release the retry's claim")
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "")
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[retryAttempt.id]?.text, "Pending message\nNext draft")
        XCTAssertTrue(fixture.session.items.isEmpty)
        fixture.store.setAutoEffortEnabled(false)
        let staleFallback = await vm.submitUserTurnAfterAutoEffort(text: "Pending message", claim: claim, session: fixture.session, destinationTabID: tabID)
        guard case .blocked = staleFallback else { return XCTFail("Disabled Auto Effort fast path must still fence a cancelled claim") }
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testImmediateSendCompletionNeverClearsNewDraftAndPreviewFollowsDestination() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.storeDraftText(for: tabID, "Submitted text")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Submitted text")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected admitted local send")
        }
        let destination = UUID()
        vm.movePendingComposerSubmission(claim, to: destination)
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.destinationTabID, destination)
        XCTAssertTrue(vm.ui.composer.hasPendingSubmission(tabID: destination))
        let destinationSession = vm.session(for: destination)
        destinationSession.selectedAgent = .claudeCode
        vm.test_setCurrentTabIDOverride(destination)
        let destinationTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: destination, session: destinationSession))
        let secondAttempt = AgentComposerSubmitAttempt(id: UUID(), target: destinationTarget, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Second send")
        // This destination has only a preview. It has never acquired the first send's writer.
        guard case let .claimed(secondClaim) = vm.claimComposerSubmitForImmediatePresentation(secondAttempt) else {
            return XCTFail("A preview in an unrelated chat must not block its runtime admission")
        }
        vm.releaseComposerSubmitClaim(secondClaim)
        vm.finishPresentedComposerSubmitAttempt(secondClaim, result: .submitted)
        vm.storeDraftText(for: tabID, "Next message")
        // This UI-only test stands in for the executor's real completion. Presentation cleanup
        // cannot itself acknowledge a producer that might still be suspended.
        vm.releaseComposerSubmitClaim(claim)
        vm.finishPresentedComposerSubmitAttempt(claim, result: .submitted)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Next message")
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
    }

    func testSubmittedDraftClearsOnlyItsRecoveryAndPublication() {
        let store = AgentRepromptUIStore()
        let tab = UUID(), other = UUID()
        store.recover(tabID: tab, text: "rewrite", originalDraft: "original", reason: "test", currentDraft: "rewrite")
        store.recover(tabID: other, text: "other rewrite", originalDraft: "other original", reason: "test", currentDraft: "other rewrite")
        store.draftPublications[tab] = .init(operationID: UUID(), revision: 1)
        let snapshot = store.submittedDraftSnapshot(tabID: tab)
        store.clearSubmittedDraft(snapshot)
        XCTAssertNil(store.recoveries[tab])
        XCTAssertNil(store.draftPublications[tab])
        XCTAssertNotNil(store.recoveries[other])
        store.recover(tabID: tab, text: "new rewrite", originalDraft: "new original", reason: "new preparation", currentDraft: "new rewrite")
        let newer = AgentRepromptUIStore.PublicationIdentity(operationID: UUID(), revision: 1)
        store.draftPublications[tab] = newer
        store.clearSubmittedDraft(snapshot)
        XCTAssertEqual(store.recoveries[tab]?.text, "new rewrite", "Old submission must not erase newer recovery")
        XCTAssertEqual(store.draftPublications[tab], newer)
    }

    func testRetiringWindowPreservesRestorationUntilTheEditorAcknowledgesIt() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let store = fixture.viewModel.repromptUIStore
        let tabID = fixture.session.tabID
        let generated = try XCTUnwrap(store.draftPublications[tabID])
        XCTAssertNotEqual(fixture.session.draftText, "Original")

        await fixture.viewModel.retireRuntimeForClosingOrQuit()
        let restored = try XCTUnwrap(store.draftPublications[tabID])
        XCTAssertEqual(fixture.session.draftText, "Original")
        XCTAssertNotEqual(restored, generated)
        XCTAssertFalse(store.shouldFlushDraftOnDeparture(tabID: tabID, acknowledged: generated))
        XCTAssertTrue(store.shouldFlushDraftOnDeparture(tabID: tabID, acknowledged: restored))
    }

    func testRepeatUsesEditedTextOrFirstOriginalWithoutHoldingAClaim() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let probe = AgentRepromptStreamProbe()
        fixture.viewModel.repromptService = .init(transport: { message, _, publish in
            await probe.append(message.conversationMessages[0].content)
            try await publish("Generated brief")
        })
        XCTAssertTrue(try fixture.begin(text: "First original"))
        try await ready(fixture)
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: fixture.session.draftText))
        try await ready(fixture)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "Edited rewrite")
        XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "Edited rewrite"))
        try await ready(fixture)
        let values = await probe.values
        let sources = try values.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])["originalText"] as? String }
        XCTAssertEqual(sources, ["First original", "First original", "Edited rewrite"])
        XCTAssertEqual(fixture.viewModel.repromptUIStore.presentation?.original, "First original")
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        fixture.viewModel.cancelReprompt()
        XCTAssertEqual(fixture.session.draftText, "First original")
    }

    func testKeptRecoveryRequiresExactDraftAndTransfersOriginalClassificationOnlyOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        let tabID = fixture.session.tabID
        fixture.viewModel.storeDraftText(for: tabID, "/compact rewrite")
        fixture.viewModel.repromptUIStore.recoveries[tabID] = .init(text: "/compact rewrite", originalDraft: "First original", reason: "Context changed", draftAtInvalidation: "/compact rewrite", requiresDecision: true)
        fixture.viewModel.keepRepromptRewrite(tabID: tabID)
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Only the exact explicitly kept rewrite bypasses preparation")
        XCTAssertNil(fixture.viewModel.repromptOperation)
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        XCTAssertEqual(fixture.viewModel.repromptDispatchOriginals[claim.attempt.id], "First original")
        let result = await fixture.viewModel.executeComposerSubmitAttempt(text: claim.attempt.rawDraftSnapshot, claim: claim, createAndActivateSessionTab: { nil })
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, "/compact rewrite")
        XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.last?.skipsSlashExpansion == true)
        XCTAssertFalse(fixture.viewModel.repromptUIStore.recoveries[tabID]?.requiresDecision == true)
        XCTAssertFalse(fixture.viewModel.repromptUIStore.recoveries[tabID]?.bypassesPreparation == true)
    }

    func testNewDraftNeverBorrowsAnUnrelatedRecoveryOriginal() async throws {
        for text in ["A different task", "/compact"] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let tabID = fixture.session.tabID
            fixture.viewModel.repromptUIStore.recoveries[tabID] = .init(text: "Old rewrite", originalDraft: "Old original", reason: "Original restored", draftAtInvalidation: "Old original", requiresDecision: true, bypassesPreparation: true)
            fixture.viewModel.storeDraftText(for: tabID, text)
            XCTAssertFalse(fixture.viewModel.repromptUIStore.hasPreparedDraft(tabID: tabID, text: text))
            fixture.viewModel.keepRepromptRewrite(tabID: tabID)
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[tabID]?.draftAtInvalidation, "Old original", "Keep must not re-stamp a historical recovery onto new text")
            let prepares = try fixture.begin(text: text)
            XCTAssertEqual(prepares, !text.hasPrefix("/"))
            if prepares {
                try await ready(fixture)
                XCTAssertEqual(fixture.viewModel.repromptOperation?.rawDraft, text)
            }
            let claim = try fixture.claim(text: fixture.session.draftText, local: true)
            defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
            XCTAssertEqual(fixture.viewModel.repromptDispatchOriginals[claim.attempt.id], prepares ? text : nil)
            XCTAssertFalse(fixture.viewModel.repromptUIStore.recoveries[tabID]?.bypassesPreparation == true)
        }
    }

    func testNewPreparationSupersedesOldRecoveryDecisionAndBypassAuthority() async throws {
        for unresolved in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.storeDraftText(for: fixture.session.tabID, "Current rewrite")
            fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID] = .init(text: "Current rewrite", originalDraft: "Old original", reason: "Context changed", draftAtInvalidation: "Current rewrite", requiresDecision: unresolved, bypassesPreparation: !unresolved)
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                _ = await gate.wait()
                try await publish("New complete brief")
            })
            let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
            XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "Current rewrite"))
            XCTAssertTrue(fixture.viewModel.beginComposerReprompt(target: target, text: "Current rewrite"), "Old bypass must not admit Send during a newer preparation")
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            await gate.release()
            try await ready(fixture)
            XCTAssertFalse(fixture.viewModel.beginComposerReprompt(target: target, text: fixture.session.draftText), "Old decisions must not block a newer completed review")
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "Current rewrite")
        }
    }

    func testRepeatOfGeneratedSlashTextRemainsLocalData() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let probe = AgentRepromptStreamProbe()
        fixture.viewModel.repromptService = .init(transport: { message, _, publish in
            await probe.append(message.conversationMessages[0].content)
            try await publish("/compact Generated literal text")
        })
        XCTAssertTrue(try fixture.begin(text: "Original request"))
        try await ready(fixture)
        let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: fixture.session.draftText))
        try await ready(fixture)
        let values = await probe.values
        XCTAssertEqual(values.count, 2)
        XCTAssertFalse(values[1].contains("Generated literal text"), "Unedited generated slash text repeats the first original")
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        fixture.viewModel.cancelReprompt()
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "/compact")
        XCTAssertFalse(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "/compact"), "Unowned slash commands still bypass")
    }

    func testPillDoesNotChangeAdmissionOfUnpreparedExistingSessionSends() async throws {
        for text in ["Ordinary follow-up", "/compact", ""] {
            var baseline: AgentModeViewModel.UserTurnSubmissionResult?
            for enabled in [false, true] {
                let fixture = try await AgentRepromptTestFixture()
                defer { fixture.cleanUp() }
                try fixture.installPersistentWriter()
                fixture.session.installRunID(UUID())
                fixture.session.runState = .running
                fixture.session.isMCPInstructionDispatchInProgress = true
                fixture.session.hasLoadedPersistedState = true
                fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
                fixture.viewModel.repromptEnabled = enabled
                fixture.viewModel.repromptService = .init(transport: { _, _, _ in XCTFail("Bypassed submission must not rewrite") })
                if text.isEmpty { fixture.session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/parity.png"))] }
                let claim = try fixture.claim(text: text, local: true)
                let result = await fixture.viewModel.executeComposerSubmitAttempt(text: text, claim: claim, createAndActivateSessionTab: { XCTFail("Existing session must not be replaced")
                    return nil
                })
                if enabled { XCTAssertEqual(result, baseline, "Pill parity: \(text)") }
                else { baseline = result }
                XCTAssertNil(fixture.viewModel.repromptOperation)
                XCTAssertTrue(fixture.viewModel.repromptDispatchTexts.isEmpty)
            }
        }
    }

    func testAutoSendWaitsForCommittedPublicationAndClaimsTheFinalDraftOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let generated = "# Ready\n\n" + String(repeating: "Final rewrite. ", count: 80) + "Done."
        vm.repromptService = .init(transport: { _, _, publish in try await publish(generated) })
        let pending = OSAllocatedUnfairLock<AgentRepromptUIStore.AutoSendRequest?>(initialState: nil)
        withObservationTracking {
            _ = vm.repromptUIStore.autoSendRequests
        } onChange: {
            MainActor.assumeIsolated {
                guard let operation = vm.repromptOperation else { return XCTFail("Expected a preparing operation") }
                let candidate = AgentRepromptUIStore.AutoSendRequest(
                    operationID: operation.id, tabID: tabID, text: operation.expectedDraft, generation: operation.expectedDraftGeneration
                )
                XCTAssertNil(vm.repromptUIStore.autoSendRequests[tabID])
                XCTAssertFalse(vm.consumeRepromptAutoSend(candidate, tabID: tabID, visibleDraft: generated, hasMarkedText: false))
                pending.withLock { $0 = candidate }
            }
        }
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let request = try XCTUnwrap(vm.repromptUIStore.autoSendRequest)
        XCTAssertEqual(pending.withLock { $0 }, request, "The exact request must be refused before publication commits")
        XCTAssertEqual(request.text, generated)
        // A lagging native streaming chunk is not the autosend authority. The canonical
        // final draft is installed already, and native edits/marked text fence consumption.
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: "Previous chunk", hasMarkedText: false))
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: true))
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: UUID(), visibleDraft: generated, hasMarkedText: false))
        XCTAssertTrue(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: false))
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: generated, hasMarkedText: false))
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: generated)
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Completed automatic rewrite must claim without another Return")
        }
        defer { vm.finishPresentedComposerSubmitAttempt(claim, result: .blocked(message: "test cleanup")) }
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.text, generated)
        XCTAssertNil(vm.repromptUIStore.autoSendRequest, "A committed request must clear, not be resurrected by willSet")
        XCTAssertNil(vm.repromptOperation)
        XCTAssertEqual(fixture.session.draftText, "")
    }

    func testDisablingRepromptFencesAPendingAutomaticSend() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let vm = fixture.viewModel
        let request = try XCTUnwrap(vm.repromptUIStore.autoSendRequest)
        // Simulates a shared setting changing outside the local pill action.
        vm.repromptEnabled = false
        XCTAssertFalse(vm.consumeRepromptAutoSend(request, tabID: fixture.session.tabID, visibleDraft: request.text, hasMarkedText: false))
        vm.invalidateRepromptIfNeeded()
        XCTAssertNil(vm.repromptOperation)
        XCTAssertNil(vm.repromptUIStore.autoSendRequest)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testAutoSendPublishesOnlyAtSuccessAndUsesFreshDispatchClaimOnce() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Prepared")
            _ = await gate.wait()
            try await publish(" brief")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Prepared" }
        XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        await gate.release()
        try await ready(fixture)
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        let request = try XCTUnwrap(fixture.viewModel.repromptUIStore.autoSendRequest)
        XCTAssertTrue(operation.consumeAutoSend(request))
        XCTAssertFalse(operation.consumeAutoSend(request))
        let claim = try fixture.claim(text: request.text, local: true)
        let result = await fixture.viewModel.executeComposerSubmitAttempt(text: request.text, claim: claim, createAndActivateSessionTab: { nil })
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(fixture.session.items.last(where: { $0.kind == .user })?.text, "Prepared brief")
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, "Prepared brief")
    }

    func testConnectedClaudeCanRepromptExplicitlyWithoutEnablingOrdinarySend() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false
        )
        api.isClaudeCodeConnected = true
        await api.updateAvailableModels()
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(), apiSettingsViewModel: api,
            windowID: -696, settingsManager: WindowSettingsManager(windowID: -696), refreshAvailableModelsOnInit: false
        )
        let vm = fixture.viewModel
        vm.promptManager = prompt
        vm.setRepromptIncludesRecentChat(false)
        let model = try XCTUnwrap(vm.resolvedRepromptModel())
        XCTAssertEqual(model.providerType, .claudeCode)
        vm.repromptService = .init(transport: { _, _, publish in try await publish("One-draft rewrite") })

        let receipt = AgentRepromptDisclosure.key + "claudeCode.no-chat"
        let oldReceipt = UserDefaults.standard.object(forKey: receipt)
        UserDefaults.standard.removeObject(forKey: receipt)
        defer { UserDefaults.standard.set(oldReceipt, forKey: receipt) }

        vm.repromptEnabled = true
        XCTAssertFalse(try fixture.begin(text: "Keep this draft local"), "Ordinary Send needs authorization for this payload")
        vm.repromptEnabled = false
        XCTAssertFalse(try fixture.begin(text: "Rewrite this only when asked"))
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        XCTAssertTrue(vm.requestComposerRepromptAgain(target: target, text: fixture.session.draftText))
        try await ready(fixture)
        XCTAssertEqual(fixture.session.draftText, "One-draft rewrite")
        XCTAssertFalse(vm.repromptEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: receipt))
        XCTAssertNil(vm.repromptUIStore.autoSendRequest)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testQuestionsAndOneShotFallBackToReviewEvenInAutoMode() async throws {
        for oneShot in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.setRepromptMode(.sendAutomatically)
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish(oneShot ? "One-shot brief" : "Body" + AgentRepromptStreamParser.delimiter + AgentRepromptServiceTests.questions + AgentRepromptStreamParser.endDelimiter)
            })
            if oneShot {
                fixture.viewModel.setRepromptEnabled(false)
                XCTAssertFalse(try fixture.begin(text: "Original"), "Pill-off Return is ordinary send")
                let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
                XCTAssertTrue(fixture.viewModel.requestComposerRepromptAgain(target: target, text: "Original"))
            } else {
                XCTAssertTrue(try fixture.begin(text: "Original"))
                try await AsyncTestWait.waitUntil("questions", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .clarifying }
                fixture.viewModel.repromptOperation?.completeQuestions(skipAll: true)
            }
            try await ready(fixture)
            XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Prepared Return sends, not rewrites")
            if oneShot { XCTAssertFalse(fixture.viewModel.repromptEnabled) }
        }
    }

    func testAutoIntentRejectsEditsAndCancel() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        let request = try XCTUnwrap(fixture.viewModel.repromptUIStore.autoSendRequest)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "User edit wins")
        XCTAssertFalse(operation.consumeAutoSend(request))
        fixture.viewModel.cancelReprompt()
        XCTAssertFalse(operation.consumeAutoSend(request))
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testFirstSendPreparesWithoutClaimAndSecondSendAdoptsEditedDraft() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("A streamed ")
            _ = await gate.wait()
            try await publish("brief.")
        })
        defer { Task { await gate.release() } }
        fixture.session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/kept-image.png"))]
        let images = fixture.session.pendingFileAttachments
        let token = fixture.session.composerSubmissionToken
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("incremental draft", timeout: 5) { fixture.session.draftText == "A streamed " }
        XCTAssertEqual(fixture.session.composerSubmissionToken, token)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertEqual(fixture.session.pendingFileAttachments, images)
        let requests = await fixture.backend.requests
        XCTAssertTrue(requests.isEmpty, "Never route partial tokens")
        await gate.release()
        try await ready(fixture)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "/review Edited as ordinary data")
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Second Send must not re-prompt even after edits")
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(fixture.viewModel.repromptDispatchTexts[claim.attempt.id], "/review Edited as ordinary data")
        XCTAssertNil(fixture.viewModel.repromptOperation)
        XCTAssertTrue(fixture.session.items.isEmpty, "Only executeSubmit can dispatch, not preparation")
    }

    func testCancelRestoresOriginalAndLateChunksCannotChangeIt() async throws {
        for hasPartial in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                if hasPartial { try await publish("Partial") }
                _ = await gate.wait()
                try await publish(" late result")
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            if hasPartial {
                try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
            }
            let oldID = try XCTUnwrap(fixture.viewModel.repromptOperation?.id)
            fixture.viewModel.cancelReprompt()
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertFalse(try fixture.begin(text: "Original"), "Cancelling always lets the next Send use the original, even before the first token")
            await gate.release()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertNil(fixture.viewModel.repromptOperation)
            XCTAssertNil(fixture.viewModel.repromptSpeculations[oldID])
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, hasPartial ? "Partial" : nil)
        }
    }

    func testUserEditingTakesOverBeforeAndDuringStreamingWithoutAnotherDecision() async throws {
        for hasPartial in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                if hasPartial { try await publish("Partial") }
                _ = await gate.wait()
                try await publish(" late")
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            if hasPartial {
                try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
            }
            let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
            let publication = fixture.viewModel.repromptUIStore.draftPublications[fixture.session.tabID]
            XCTAssertTrue(operation.beginUserEditing())
            XCTAssertEqual(operation.phase, .completed)
            XCTAssertTrue(operation.hasUserEdits)
            XCTAssertEqual(fixture.viewModel.repromptUIStore.draftPublications[fixture.session.tabID], publication, "Taking focus for a keystroke or IME must not replace native text")
            await gate.release()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(fixture.session.draftText, hasPartial ? "Partial" : "Original", "Fence the provider before the editor commits its first character")
            fixture.viewModel.storeDraftText(for: fixture.session.tabID, "User wins")
            XCTAssertEqual(fixture.session.draftText, "User wins")
            XCTAssertEqual(operation.expectedDraft, "User wins")
            XCTAssertEqual(operation.expectedDraftGeneration, fixture.session.draftMutationGeneration)
            XCTAssertFalse(try fixture.begin(text: "User wins"), "The next Send must not rewrite again or require Keep rewrite")
            XCTAssertNil(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID])
            fixture.viewModel.undoReprompt()
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "User wins")
        }
    }

    func testCancellingOriginalSendPreservesAlternativeRewriteAndCancellationChoice() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial rewrite")
            _ = await gate.wait()
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { fixture.session.draftText == "Partial rewrite" }
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        vm.cancelReprompt()
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        XCTAssertFalse(vm.prepareRepromptForComposerSend(target: target, text: "Original"))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Original")
        guard case .claimed = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Expected an admitted original send")
        }
        XCTAssertTrue(vm.draftRuntime.text(for: tabID).isEmpty)
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertEqual(vm.draftRuntime.text(for: tabID), "Original")
        XCTAssertEqual(vm.repromptUIStore.recoveries[tabID]?.text, "Partial rewrite")
        XCTAssertTrue(vm.repromptUIStore.hasCancelledDraft(tabID: tabID, text: "Original"))
        let retryTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        XCTAssertFalse(vm.prepareRepromptForComposerSend(target: retryTarget, text: "Original"))
        XCTAssertNil(vm.repromptOperation, "Retrying the restored original must not start another rewrite")
    }

    func testEditingClarificationOrFailureKeepsDraftSendableAndFencesAutoSend() async throws {
        for phase in [AgentRepromptUIStore.Phase.clarifying, .failed, .completed] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.setRepromptMode(.sendAutomatically)
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish("Rewrite")
                if phase == .clarifying {
                    try await publish(AgentRepromptStreamParser.delimiter + AgentRepromptServiceTests.questions + AgentRepromptStreamParser.endDelimiter)
                } else if phase == .failed { throw AgentRepromptError.incomplete }
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await AsyncTestWait.waitUntil("requested phase", timeout: 5) { fixture.viewModel.repromptOperation?.phase == phase }
            let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
            let intent = fixture.viewModel.repromptUIStore.autoSendRequest
            XCTAssertTrue(operation.beginUserEditing())
            if let intent { XCTAssertFalse(operation.consumeAutoSend(intent), "Beginning marked text fences an already queued auto-send before commit") }
            XCTAssertNil(fixture.viewModel.repromptUIStore.pendingQuestions)
            XCTAssertNil(fixture.viewModel.repromptUIStore.presentation?.error)
            XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
            fixture.viewModel.storeDraftText(for: fixture.session.tabID, "My edited request")
            XCTAssertEqual(operation.phase, .completed)
            XCTAssertFalse(try fixture.begin(text: "My edited request"))
            XCTAssertTrue(fixture.session.items.isEmpty)
        }
    }

    func testMetadataOnlyChunksDoNotRepublishComposer() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        let publisher = AgentRepromptCapturedPublisher()
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            await publisher.save(publish)
            try await publish("Body")
            _ = await gate.wait()
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("body visible", timeout: 5) { fixture.session.draftText == "Body" }
        let publication = fixture.viewModel.repromptUIStore.draftPublications[fixture.session.tabID]
        try await publisher.emit(AgentRepromptStreamParser.delimiter + AgentRepromptServiceTests.questions)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(fixture.viewModel.repromptUIStore.draftPublications[fixture.session.tabID], publication)
        try await publisher.emit(AgentRepromptStreamParser.endDelimiter)
        await gate.release()
        try await AsyncTestWait.waitUntil("clarification", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .clarifying }
        XCTAssertEqual(fixture.session.draftText, "Body")
    }

    func testSessionReplacementRejectsLateChunksAndDoesNotOverwriteReplacementDraft() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" stale")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
        let replacement = AgentTabSession(tabID: fixture.session.tabID)
        replacement.draftText = "Replacement draft"
        fixture.viewModel.test_installLiveSession(replacement)
        fixture.viewModel.invalidateRepromptIfNeeded()
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(fixture.viewModel.repromptOperation)
        XCTAssertEqual(replacement.draftText, "Replacement draft")
        XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.originalDraft, "Original", "The detached session's original stays explicitly recoverable")
    }

    func testUndoKeepsEditedVersionRecoverableAndBypassPreservesIt() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await ready(fixture)
        fixture.viewModel.storeDraftText(for: fixture.session.tabID, "My edited brief")
        fixture.viewModel.undoReprompt()
        XCTAssertEqual(fixture.session.draftText, "Original")
        XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "My edited brief")
        XCTAssertFalse(try fixture.begin(text: "/review"))
        XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "My edited brief")
        XCTAssertFalse(fixture.viewModel.restoreRepromptRecovery(tabID: fixture.session.tabID))
        XCTAssertTrue(fixture.viewModel.restoreRepromptRecovery(tabID: fixture.session.tabID, confirmedReplacement: true))
        XCTAssertEqual(fixture.session.draftText, "My edited brief")
    }

    func testInvalidationRestoresOriginalOrRequiresExplicitEditedDraftChoice() async throws {
        for change in ["claim-review", "stop-stream", "managed-review", "edited-review"] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            fixture.session.hasLoadedPersistedState = true
            fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            fixture.session.installRunID(UUID())
            fixture.session.runState = .running
            fixture.session.isMCPInstructionDispatchInProgress = true
            fixture.enableReprompt()
            let gate = AgentRepromptStartGate()
            let streaming = change.hasSuffix("stream")
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish("Rewrite")
                if streaming { _ = await gate.wait() }
            })
            defer { Task { await gate.release() } }
            XCTAssertTrue(try fixture.begin(text: "First original"), change)
            try await AsyncTestWait.waitUntil("rewrite visible", timeout: 5) { fixture.session.draftText == "Rewrite" }
            if !streaming { try await ready(fixture) }
            if change == "edited-review" {
                fixture.viewModel.storeDraftText(for: fixture.session.tabID, "User's edited rewrite")
            }
            if change == "stop-stream" { await fixture.viewModel.cancelAgentRun(tabID: fixture.session.tabID) }
            else if change == "managed-review" { fixture.session.installRunID(UUID()) }
            else { fixture.session.composerSubmissionToken = UUID() }
            fixture.viewModel.invalidateRepromptIfNeeded()
            XCTAssertNil(fixture.viewModel.repromptOperation, change)
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertTrue(fixture.session.items.allSatisfy { $0.kind != .user }, change)
            let recovery = try XCTUnwrap(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID], change)
            XCTAssertEqual(recovery.originalDraft, "First original", change)
            XCTAssertEqual(fixture.session.draftText, change == "edited-review" ? "User's edited rewrite" : "First original", change)
            if change == "edited-review" {
                XCTAssertTrue(recovery.requiresDecision)
                XCTAssertTrue(try fixture.begin(text: fixture.session.draftText), "Return must wait for a decision, not rewrite edited output")
                XCTAssertNil(fixture.viewModel.repromptOperation)
                fixture.viewModel.keepRepromptRewrite(tabID: fixture.session.tabID)
                XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Keep rewrite permits ordinary Send without another rewrite")
                XCTAssertTrue(fixture.viewModel.restoreRepromptOriginal(tabID: fixture.session.tabID))
                XCTAssertEqual(fixture.session.draftText, "First original")
                XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, "User's edited rewrite")
            } else {
                XCTAssertEqual(recovery.text, "Rewrite", change)
                XCTAssertTrue(fixture.viewModel.restoreRepromptRecovery(tabID: fixture.session.tabID))
                XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "A recovered rewrite sends directly rather than compounding rewrites")
            }
            await gate.release()
        }
    }

    func testQueueingCompletedRewriteRetiresItsPreparation() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        let vm = fixture.viewModel
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .running
        fixture.enableReprompt()
        vm.selectWorkflow(AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "Inspect this"))
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" rewrite")
        })
        XCTAssertTrue(try fixture.begin(text: "First draft"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { session.draftText == "Partial" }
        let operation = try XCTUnwrap(vm.repromptOperation)
        guard case .refused = vm.enqueueComposerMessage(tabID: session.tabID) else {
            return XCTFail("Queue accepted a partial rewrite")
        }
        XCTAssertTrue(vm.repromptOperation === operation)
        XCTAssertEqual(operation.phase, .generating)
        XCTAssertTrue(session.pendingInstructions.isEmpty)

        await gate.release()
        try await ready(fixture)

        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID), .queued)
        XCTAssertNil(vm.repromptOperation)
        XCTAssertEqual(session.draftText, "")
        XCTAssertTrue(try fixture.begin(text: "Second draft"))
        XCTAssertEqual(vm.repromptOperation?.rawDraft, "Second draft")
    }

    func testChangingWorkflowDuringAutomaticRepromptKeepsRewriteForReview() async throws {
        try await checkExecutionChangeDuringAutomaticReprompt { fixture in
            let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "Inspect this")
            fixture.viewModel.selectWorkflow(workflow)
            XCTAssertEqual(fixture.session.selectedWorkflow, workflow)
        }
    }

    func testChangingUsageBalancingDuringAutomaticRepromptKeepsRewriteForReview() async throws {
        try await checkExecutionChangeDuringAutomaticReprompt { fixture in
            let enabled = fixture.store.modelRouterConfiguration().usageBalancing.enabled
            fixture.store.setUsageBalancingEnabled(!enabled)
        }
    }

    func testChangingAutoWorkflowDuringAutomaticRepromptKeepsRewriteForReview() async throws {
        try await checkExecutionChangeDuringAutomaticReprompt { fixture in
            let enabled = fixture.store.autoWorkflowConfiguration().enabled
            fixture.store.setAutoWorkflowEnabled(!enabled)
        }
    }

    func testChangingClaudeEffortDuringAutomaticRepromptKeepsRewriteForReview() async throws {
        try await checkExecutionChangeDuringAutomaticReprompt(
            configureSession: { fixture in
                fixture.session.selectedAgent = .claudeCode
                fixture.session.selectedModelRaw = "claude-opus-5-5"
                fixture.viewModel.applySessionToBindings(fixture.session)
                fixture.viewModel.setClaudeEffortLevel(.medium)
            },
            change: { fixture in
                fixture.viewModel.setClaudeEffortLevel(.high)
            }
        )
    }

    func testIdleSessionWithBusyRewriteReturnsNotEligibleWhenQueueing() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let vm = fixture.viewModel
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" rewrite")
        })
        XCTAssertTrue(try fixture.begin(text: "First draft"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { session.draftText == "Partial" }
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID), .notEligible)
        await gate.release()
    }

    private func checkExecutionChangeDuringAutomaticReprompt(
        configureSession: (AgentRepromptTestFixture) -> Void = { _ in },
        change: (AgentRepromptTestFixture) -> Void
    ) async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        configureSession(fixture)
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" rewrite")
        })

        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { fixture.session.draftText == "Partial" }
        let operation = try XCTUnwrap(vm.repromptOperation)
        change(fixture)
        vm.invalidateRepromptIfNeeded()
        XCTAssertTrue(vm.repromptOperation === operation)
        XCTAssertTrue(operation.requiresExecutionReview)

        await gate.release()
        try await AsyncTestWait.waitUntil("completed rewrite", timeout: 5) { operation.phase == .completed }
        XCTAssertEqual(fixture.session.draftText, "Partial rewrite")
        XCTAssertNil(vm.repromptUIStore.autoSendRequests[fixture.session.tabID])
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText))
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        defer { vm.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(vm.repromptDispatchTexts[claim.attempt.id], "Partial rewrite")
    }

    func testSwitchingSessionsDoesNotInterruptARewrite() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" rewrite")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { fixture.session.draftText == "Partial" }
        let operation = try XCTUnwrap(vm.repromptOperation)

        let other = UUID()
        _ = vm.session(for: other)
        vm.test_setCurrentTabIDOverride(other)
        vm.invalidateRepromptIfNeeded()
        operation.scheduleValidation()
        await Task.yield()
        XCTAssertTrue(vm.repromptOperations[tabID] === operation, "A switch must not invalidate the rewrite")
        XCTAssertEqual(operation.phase, .generating)
        XCTAssertNil(vm.repromptUIStore.recoveries[tabID])
        XCTAssertNil(vm.repromptOperation, "The visible composer does not own the other session's rewrite")
        XCTAssertFalse(vm.repromptUIStore.hasPreparedDraft(tabID: other, text: "Unrelated"))
        XCTAssertFalse(vm.repromptUIStore.allowsAttachmentMutation(tabID: tabID, currentTabID: tabID), "Its attachments stay locked while it runs")
        XCTAssertTrue(vm.repromptUIStore.allowsAttachmentMutation(tabID: other, currentTabID: other))
        vm.ui.statusPills.update(vm.makeStatusPillsSnapshot())
        XCTAssertFalse(vm.ui.statusPills.snapshot.reprompt.isPreparing, "The other session's pill must not spin")

        await gate.release()
        try await AsyncTestWait.waitUntil("background completion", timeout: 5) { operation.phase == .completed }
        XCTAssertEqual(fixture.session.draftText, "Partial rewrite", "The rewrite streams into its own session")
        XCTAssertEqual(vm.draftRuntime.text(for: other), "")

        vm.test_setCurrentTabIDOverride(tabID)
        XCTAssertTrue(vm.repromptOperation === operation)
        XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Return sends the finished rewrite rather than rewriting it again")
        let claim = try fixture.claim(text: fixture.session.draftText, local: true)
        defer { vm.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(vm.repromptDispatchTexts[claim.attempt.id], "Partial rewrite")
        XCTAssertEqual(vm.repromptDispatchOriginals[claim.attempt.id], "Original")
    }

    func testBusyRunTransitionsDoNotInvalidateStreamingOrCompletedPreparation() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" done")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
        let operation = try XCTUnwrap(fixture.viewModel.repromptOperation)
        fixture.session.runState = .completed
        fixture.viewModel.invalidateRepromptIfNeeded()
        XCTAssertTrue(operation.validate(), "Busy-to-idle is not a composer mutation")
        await gate.release()
        try await ready(fixture)
        fixture.session.runState = .running
        fixture.viewModel.invalidateRepromptIfNeeded()
        XCTAssertTrue(operation.validate(), "Run-state diagnostics must not invalidate the same run target")
        XCTAssertEqual(fixture.session.draftText, "Partial done")
        XCTAssertNil(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID])
        let claim = try fixture.claim(text: "Partial done", local: true)
        defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(fixture.viewModel.repromptDispatchTexts[claim.attempt.id], "Partial done")
        XCTAssertEqual(fixture.viewModel.repromptDispatchOriginals[claim.attempt.id], "Original")
    }

    func testSessionsPrepareRewritesIndependently() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        let firstGate = AgentRepromptStartGate(), secondGate = AgentRepromptStartGate()
        defer { Task {
            await firstGate.release()
            await secondGate.release()
        } }
        vm.repromptService = .init(transport: { message, _, publish in
            let isFirst = message.conversationMessages[0].content.contains("Draft A")
            try await publish(isFirst ? "Partial A" : "Partial B")
            _ = await (isFirst ? firstGate : secondGate).wait()
            try await publish(" done")
        })
        XCTAssertTrue(try fixture.begin(text: "Draft A"))
        try await AsyncTestWait.waitUntil("first partial", timeout: 5) { fixture.session.draftText == "Partial A" }

        let other = UUID()
        let second = vm.session(for: other)
        second.selectedAgent = .claudeCode
        vm.test_setCurrentTabIDOverride(other)
        vm.storeDraftText(for: other, "Draft B")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: other, session: second))
        XCTAssertTrue(vm.beginComposerReprompt(target: target, text: "Draft B"), "Another session's rewrite must not block this one")
        try await AsyncTestWait.waitUntil("second partial", timeout: 5) { second.draftText == "Partial B" }
        XCTAssertEqual(vm.repromptOperations.count, 2, "Starting a second rewrite must not cancel the first")
        XCTAssertNil(vm.repromptUIStore.recoveries[tabID])
        XCTAssertEqual(fixture.session.draftText, "Partial A")

        await secondGate.release()
        try await AsyncTestWait.waitUntil("second completion", timeout: 5) { vm.repromptOperations[other]?.phase == .completed }
        XCTAssertEqual(second.draftText, "Partial B done")
        XCTAssertEqual(vm.repromptOperations[tabID]?.phase, .generating, "Each session has its own phase")

        await firstGate.release()
        try await AsyncTestWait.waitUntil("first completion", timeout: 5) { vm.repromptOperations[tabID]?.phase == .completed }
        XCTAssertEqual(fixture.session.draftText, "Partial A done")
        XCTAssertEqual(second.draftText, "Partial B done")
    }

    func testAutomaticModeSendsInBackgroundWithoutReturningToItsSession() async throws {
        try await verifyBackgroundAutomaticSend(switchAfterPublication: false)
    }

    func testSwitchingTabsAfterAutomaticSendPublishesDispatchesTheParkedRewriteOnce() async throws {
        try await verifyBackgroundAutomaticSend(switchAfterPublication: true)
    }

    private func verifyBackgroundAutomaticSend(switchAfterPublication: Bool) async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let gate = AgentRepromptStartGate()
        defer { Task { await gate.release() } }
        vm.repromptService = .init(transport: { _, _, publish in
            _ = await gate.wait()
            try await publish("Finished brief")
        })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        let other = UUID()
        _ = vm.session(for: other)
        if switchAfterPublication {
            await gate.release()
            try await AsyncTestWait.waitUntil("visible editor has an unconsumed rewrite") {
                vm.repromptUIStore.autoSendRequests[tabID]?.text == "Finished brief"
            }
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
        vm.test_setCurrentTabIDOverride(other)
        if switchAfterPublication {
            vm.onTabChanged(other)
            XCTAssertNil(vm.repromptUIStore.autoSendRequests[tabID])
            XCTAssertTrue(vm.ui.composer.hasPendingSubmission(tabID: tabID))
        } else {
            await gate.release()
        }
        try await AsyncTestWait.waitUntil("background queued turn", timeout: 5) { !fixture.session.pendingClaudeSteeringInstructions.isEmpty }
        XCTAssertEqual(vm.currentTabID, other, "Sending must not steal focus")
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.count, 1)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.first?.providerText, "Finished brief")
        XCTAssertNil(vm.repromptOperations[tabID])
        XCTAssertNil(vm.repromptUIStore.autoSendRequests[tabID])
        XCTAssertEqual(fixture.session.draftText, "")
        vm.invalidateRepromptIfNeeded()
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.count, 1, "Exactly once")
    }

    func testAutoSendIsNotSpentUntilItCanDispatch() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptMode(.sendAutomatically)
        let vm = fixture.viewModel
        let store = vm.repromptUIStore
        let tabID = fixture.session.tabID
        vm.repromptService = .init(transport: { _, _, publish in try await publish("Finished brief") })
        XCTAssertTrue(try fixture.begin(text: "Original"))
        try await AsyncTestWait.waitUntil("parked send", timeout: 5) { store.autoSendRequests[tabID] != nil }
        let request = try XCTUnwrap(store.autoSendRequests[tabID])

        XCTAssertNil(store.autoSendReadyID(tabID: tabID, visibleDraft: request.text, canSubmit: false), "A stale or missing target must not trigger consumption")
        XCTAssertNil(store.autoSendReadyID(tabID: tabID, visibleDraft: "Previous chunk", canSubmit: true))
        XCTAssertNil(store.autoSendReadyID(tabID: UUID(), visibleDraft: request.text, canSubmit: true))
        XCTAssertNil(store.autoSendReadyID(tabID: nil, visibleDraft: request.text, canSubmit: true))
        XCTAssertEqual(store.autoSendReadyID(tabID: tabID, visibleDraft: request.text, canSubmit: true), request.operationID, "Becoming dispatchable fires it")

        let other = UUID()
        _ = vm.session(for: other)
        vm.test_setCurrentTabIDOverride(other)
        vm.onTabChanged(other)
        XCTAssertEqual(vm.currentTabID, other)
        XCTAssertEqual(store.autoSendRequests[tabID], request, "An unlinked tab still needs visible session creation")
        XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tabID))
        vm.test_setCurrentTabIDOverride(tabID)

        // The request survives the wait, and consuming it leads to a real claim of the rewrite.
        XCTAssertTrue(vm.consumeRepromptAutoSend(request, tabID: tabID, visibleDraft: request.text, hasMarkedText: false))
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: request.text)
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("A consumed request must be able to dispatch")
        }
        defer { vm.finishPresentedComposerSubmitAttempt(claim, result: .blocked(message: "test cleanup")) }
        XCTAssertEqual(vm.ui.composer.pendingSubmissions[attempt.id]?.text, "Finished brief")
    }

    func testBackgroundRewriteStillStopsForStopSettingsAndTurningOff() async throws {
        for change in ["stop", "settings", "off"] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let vm = fixture.viewModel
            let tabID = fixture.session.tabID
            let gate = AgentRepromptStartGate()
            defer { Task { await gate.release() } }
            vm.repromptService = .init(transport: { _, _, publish in
                try await publish("Partial")
                _ = await gate.wait()
            })
            XCTAssertTrue(try fixture.begin(text: "Original"), change)
            try await AsyncTestWait.waitUntil("partial", timeout: 5) { fixture.session.draftText == "Partial" }
            let other = UUID()
            _ = vm.session(for: other)
            vm.test_setCurrentTabIDOverride(other)
            switch change {
            case "stop": await vm.cancelAgentRun(tabID: tabID)
            case "settings": vm.setRepromptMode(.sendAutomatically)
            default: vm.setRepromptEnabled(false)
            }
            XCTAssertNil(vm.repromptOperations[tabID], change)
            XCTAssertNil(vm.repromptUIStore.presentations[tabID], change)
            XCTAssertEqual(fixture.session.draftText, "Original", change)
        }
    }

    func testAutoModeSlashLeadingOutputForcesReviewAndEditedSlashCannotConsumeIntent() async throws {
        for generatedSlash in [true, false] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            fixture.viewModel.setRepromptMode(.sendAutomatically)
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                try await publish(generatedSlash ? " \n /compact generated" : "Normal brief")
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await ready(fixture)
            if generatedSlash {
                XCTAssertNil(fixture.viewModel.repromptUIStore.autoSendRequest)
                XCTAssertTrue(fixture.viewModel.repromptUIStore.presentation?.startsWithProviderCommand == true)
            } else {
                let intent = try XCTUnwrap(fixture.viewModel.repromptUIStore.autoSendRequest)
                fixture.viewModel.storeDraftText(for: fixture.session.tabID, "\t /compact edited")
                XCTAssertFalse(fixture.viewModel.repromptOperation?.consumeAutoSend(intent) == true)
                XCTAssertTrue(fixture.viewModel.repromptUIStore.presentation?.startsWithProviderCommand == true)
            }
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertFalse(try fixture.begin(text: fixture.session.draftText), "Only a deliberate Review Send can dispatch a provider command")
        }
    }

    func testClaimOrSettingsChangeInvalidatesWithoutDispatch() async throws {
        for changeSettings in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await ready(fixture)
            if changeSettings {
                var profile = fixture.store.globalAgentModelsProfile()
                profile.agentRepromptGuidance = "New guidance"
                fixture.store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
            } else { fixture.session.composerSubmissionToken = UUID() }
            fixture.viewModel.invalidateRepromptIfNeeded()
            XCTAssertNil(fixture.viewModel.repromptOperation)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertEqual(fixture.session.draftText, "Original")
            XCTAssertEqual(fixture.viewModel.repromptUIStore.recoveries[fixture.session.tabID]?.text, AgentRepromptServiceTests.valid)
        }
    }

    func testLatePublisherAfterSuccessOrFailureCannotMutateComposer() async throws {
        for fails in [false, true] {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            fixture.enableReprompt()
            let publisher = AgentRepromptCapturedPublisher()
            fixture.viewModel.repromptService = .init(transport: { _, _, publish in
                await publisher.save(publish)
                try await publish("Complete body")
                if fails { throw AgentRepromptError.incomplete }
            })
            XCTAssertTrue(try fixture.begin(text: "Original"))
            try await AsyncTestWait.waitUntil("settled", timeout: 5) {
                fixture.viewModel.repromptOperation?.phase == (fails ? .failed : .completed)
            }
            do { try await publisher.emit(" late bytes")
                XCTFail("Late publication was accepted")
            } catch { XCTAssertTrue(error is CancellationError) }
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(fixture.session.draftText, "Complete body")
        }
    }

    func testRealSecondSendTreatsGeneratedNativeSlashAsText() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        fixture.session.installRunID(UUID())
        fixture.session.runState = .running
        fixture.session.isMCPInstructionDispatchInProgress = true
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.enableReprompt()
        let approved = "/compact This line is literal approved text"
        fixture.viewModel.repromptService = .init(transport: { _, _, publish in try await publish(approved) })
        XCTAssertTrue(try fixture.begin(text: "Original request"))
        try await ready(fixture)
        XCTAssertFalse(try fixture.begin(text: approved))
        let claim = try fixture.claim(text: approved, local: true)
        let result = await fixture.viewModel.executeComposerSubmitAttempt(text: approved, claim: claim, createAndActivateSessionTab: {
            XCTFail("An existing session must not be replaced")
            return nil
        })
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(fixture.session.items.last(where: { $0.kind == .user })?.text, approved)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, approved)
        XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.skipsSlashExpansion, true)
    }

    func testSafetyCeilingIncludesCancellationIgnoringEffortJudgment() async throws {
        let store = AgentRepromptUIStore()
        let gate = AgentRepromptStartGate()
        let service = AgentRepromptService(transport: { _, _, _ in XCTFail("Timed-out judgment must not start the provider") }, timeoutOverride: 0.02)
        let operation = AgentRepromptOperation(
            sourceTabID: UUID(), rawDraft: "Original", draftGeneration: 0,
            request: .init(originalText: "Original"), model: .gpt61SolLow, service: service, store: store,
            currentDraft: { "Original" }, applyDraft: { _ in XCTFail("No tokens should publish")
                return 0
            },
            chooseEffort: { model in _ = await gate.wait()
                return model
            }, isCurrent: { true }
        )
        operation.start()
        try await AsyncTestWait.waitUntil("whole-call safety ceiling", timeout: 3) { store.presentation?.phase == .failed }
        XCTAssertEqual(store.presentation?.error, AgentRepromptError.timeout.errorDescription)
        operation.cancel(restoreOriginal: false)
        await gate.release()
    }

    func testSendOriginalCompletesPreparationButDoesNotDispatch() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        XCTAssertTrue(try fixture.begin(text: "Original"))
        fixture.viewModel.useRepromptOriginal()
        XCTAssertEqual(fixture.session.draftText, "Original")
        XCTAssertEqual(fixture.viewModel.repromptOperation?.phase, .completed)
        XCTAssertFalse(try fixture.begin(text: "Original"))
        let claim = try fixture.claim(text: "Original", local: true)
        defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
        XCTAssertEqual(fixture.viewModel.repromptAudits[claim.attempt.id]?.outcome, .sentOriginal)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    func testRejectedACPSteeringPreservesApprovedSlashText() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.session.runState = .running
        let queued = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: fixture.session.runID, targetRunAttemptID: fixture.session.activeRunAttemptID,
            providerText: "/review approved brief",
            attachments: [], taggedFileAttachments: [], draftText: "Original words",
            optimisticUserItemID: nil, createdAt: Date(), skipsSlashExpansion: true
        )
        fixture.session.pendingACPSteeringInstructions.append(queued)
        fixture.viewModel.test_settleRejectedACPSteeringSubmission(id: queued.id, session: fixture.session, stopFence: AgentRunStartStopFence(session: fixture.session))
        let pending = try XCTUnwrap(fixture.session.pendingInstructions.first)
        XCTAssertEqual(pending.providerText, queued.providerText)
        XCTAssertEqual(pending.localDraftText, queued.draftText)
        XCTAssertTrue(pending.skipsSlashExpansion)
    }

    func testEligibilityAndReplacementCarryAcrossAutomationAndHydrationWrappers() async throws {
        XCTAssertFalse(AgentModeViewModel.isRepromptEligible(text: " \n /unknown"))
        XCTAssertFalse(AgentModeViewModel.isRepromptEligible(text: " \n\t"))
        XCTAssertFalse(AgentModeViewModel.isRepromptEligible(text: "text", hasStagedCommand: true))
        for wrapper in 0 ..< 4 {
            let fixture = try await AgentRepromptTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            fixture.session.installRunID(UUID())
            fixture.session.runState = .running
            fixture.session.isMCPInstructionDispatchInProgress = true
            fixture.session.hasLoadedPersistedState = true
            fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let raw = "  Source words  "
            let approved = "/review This is approved text, not a new command"
            let claim = try fixture.claim(text: raw)
            defer { fixture.viewModel.releaseComposerSubmitClaim(claim) }
            switch wrapper {
            case 0:
                let result = await fixture.viewModel.submitUserTurnAfterFreshTaskRouting(text: "Source words", claim: claim, session: fixture.session, destinationTabID: fixture.session.tabID, repromptedText: approved)
                XCTAssertEqual(result, .submitted)
            case 1:
                let result = await fixture.viewModel.submitUserTurnAfterUsageBalancing(text: "Source words", claim: claim, session: fixture.session, destinationTabID: fixture.session.tabID, repromptedText: approved)
                XCTAssertEqual(result, .submitted)
            case 2:
                let result = await fixture.viewModel.submitUserTurnAfterAutoEffort(text: "Source words", claim: claim, session: fixture.session, destinationTabID: fixture.session.tabID, repromptedText: approved)
                XCTAssertEqual(result, .submitted)
            default:
                try await fixture.viewModel.submitUserTurnAfterHydration(tabID: fixture.session.tabID, originalWriter: XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: XCTUnwrap(fixture.session.activeAgentSessionID))).writer, trimmedText: "Source words", attachmentsToSend: [], taggedFilesToSend: [], activeWorkflow: nil, rawDraftText: raw, composerOrigin: .localComposer, repromptedText: approved, stopFence: AgentRunStartStopFence(session: fixture.session))
            }
            XCTAssertEqual(fixture.session.items.last(where: { $0.kind == .user })?.text, approved)
            XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.providerText, approved)
            XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.draftText, raw)
            XCTAssertEqual(fixture.session.pendingClaudeSteeringInstructions.last?.skipsSlashExpansion, true)
        }
    }

    private func ready(_ fixture: AgentRepromptTestFixture) async throws {
        try await AsyncTestWait.waitUntil("completed preparation", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .completed }
    }
}

actor AgentRepromptCapturedPublisher {
    private var publication: AgentRepromptService.Publication?
    func save(_ publication: @escaping AgentRepromptService.Publication) {
        self.publication = publication
    }

    func emit(_ text: String) async throws {
        try await publication?(text)
    }
}
