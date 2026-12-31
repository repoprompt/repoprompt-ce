import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import KeyboardShortcuts
import MCP
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptPersistence
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
import XCTest

@MainActor
final class AgentChatTitlebarSafetyTests: XCTestCase {
    func testTitleClusterOnlyInvalidatesWhenTheDisplayedStateChanges() {
        let titleCluster = AgentChatTitleClusterModel(title: "Initial")
        let titleChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = titleCluster.state
        } onChange: {
            titleChanges.withLock { $0 += 1 }
        }

        titleCluster.update(title: "Initial", showsChatOptions: false)
        XCTAssertEqual(titleChanges.withLock { $0 }, 0)
        titleCluster.update(title: "Renamed", showsChatOptions: true)
        XCTAssertEqual(titleChanges.withLock { $0 }, 1)
        XCTAssertEqual(titleCluster.state.title, "Renamed")
        XCTAssertTrue(titleCluster.state.showsChatOptions)
    }

    func testButtonPointerStandardAndAccessibilityActivationUseTargetAction() throws {
        let probe = ButtonActionProbe()
        let button = AgentChatOptionsButton()
        button.frame = NSRect(x: 0, y: 0, width: 26, height: 24)
        button.target = probe
        button.action = #selector(ButtonActionProbe.activate(_:))

        XCTAssertEqual(button.focusRingType, .exterior)
        XCTAssertEqual(button.focusRingMaskBounds, button.bounds)

        let pointerEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        button.mouseDown(with: pointerEvent)
        XCTAssertEqual(probe.senders.count, 1)
        XCTAssertTrue(probe.senders.last === button)

        button.performClick(nil)
        XCTAssertEqual(probe.senders.count, 2)
        XCTAssertTrue(probe.senders.last === button)

        _ = button.accessibilityPerformPress()
        XCTAssertEqual(probe.senders.count, 3)
        XCTAssertTrue(probe.senders.last === button)
    }

    func testMenuItemsCaptureImmutableRepresentedTarget() throws {
        let target = AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: UUID(),
            tabID: UUID(),
            agentSessionID: UUID(),
            tabName: "Captured"
        )
        let snapshot = AgentChatOptionsMenuSnapshot(target: target, isPinned: true)
        var invocations: [(String, AgentChatOptionsMenuTarget)] = []
        let menu = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: snapshot,
            actions: AgentChatOptionsMenuActions(
                togglePin: { invocations.append(("pin", $0)) },
                rename: { invocations.append(("rename", $0)) },
                stash: { invocations.append(("stash", $0)) },
                copyHandoffPrompt: { invocations.append(("copy", $0)) },
                copySessionID: { _ in },
                delete: { invocations.append(("delete", $0)) }
            )
        )

        XCTAssertEqual(menu.items.map(\.title), [
            "Unpin",
            "Rename",
            "Stash",
            "Handoff",
            "",
            "Delete"
        ])

        let unpinnedMenu = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: AgentChatOptionsMenuSnapshot(target: target, isPinned: false),
            actions: AgentChatOptionsMenuActions(
                togglePin: { _ in },
                rename: { _ in },
                stash: { _ in },
                copyHandoffPrompt: { _ in },
                copySessionID: { _ in },
                delete: { _ in }
            )
        )
        XCTAssertEqual(unpinnedMenu.items.map(\.title), [
            "Pin",
            "Rename",
            "Stash",
            "Handoff",
            "",
            "Delete"
        ])

        for index in [0, 1, 2, 3, 5] {
            let item = menu.items[index]
            XCTAssertTrue(item.target === item)
            XCTAssertTrue(try NSApplication.shared.sendAction(
                XCTUnwrap(item.action),
                to: item.target,
                from: item
            ))
        }

        XCTAssertEqual(invocations.map(\.0), ["pin", "rename", "stash", "copy", "delete"])
        XCTAssertEqual(invocations.map(\.1), Array(repeating: target, count: 5))
    }

    /// Chat Options offers only session actions, with or
    /// without Copy Session ID, and no submenu.
    func testChatOptionsMenuOffersNoWorkspaceColor() {
        let sessionID = UUID()
        let target = AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: UUID(),
            tabID: UUID(),
            agentSessionID: sessionID,
            tabName: "Captured"
        )
        let capture = AgentSessionCopyIDTarget(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            sessionID: sessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        for (copyTarget, expected) in [
            (nil, ["Pin", "Rename", "Stash", "Handoff", "", "Delete"]),
            (capture, ["Pin", "Rename", "Stash", "Handoff", "Copy Session ID", "", "Delete"])
        ] as [(AgentSessionCopyIDTarget?, [String])] {
            let menu = AgentChatOptionsMenuPresenter.makeMenu(
                snapshot: AgentChatOptionsMenuSnapshot(target: target, isPinned: false, copySessionIDTarget: copyTarget),
                actions: Self.noopActions()
            )
            XCTAssertEqual(menu.items.map(\.title), expected)
            XCTAssertFalse(menu.items.contains { $0.title == "Workspace Color" || $0.hasSubmenu })
        }
    }

    func testCopySessionIDItemAppearsOnlyWithAGenerationBearingCaptureAndPassesItThrough() throws {
        let sessionID = UUID()
        let target = AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: UUID(),
            tabID: UUID(),
            agentSessionID: sessionID,
            tabName: "Captured"
        )

        // No eligible endpoint: the action is not offered at all, rather than offered and then denied.
        let withoutCapture = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: AgentChatOptionsMenuSnapshot(target: target, isPinned: false),
            actions: Self.noopActions()
        )
        XCTAssertFalse(withoutCapture.items.map(\.title).contains("Copy Session ID"))

        let capture = AgentSessionCopyIDTarget(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            sessionID: sessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 4
        )
        var copied: [AgentSessionCopyIDTarget] = []
        let menu = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: AgentChatOptionsMenuSnapshot(
                target: target,
                isPinned: false,
                copySessionIDTarget: capture
            ),
            actions: Self.noopActions(copySessionID: { copied.append($0) })
        )
        XCTAssertEqual(menu.items.map(\.title), [
            "Pin",
            "Rename",
            "Stash",
            "Handoff",
            "Copy Session ID",
            "",
            "Delete"
        ])

        let item = menu.items[4]
        XCTAssertTrue(try NSApplication.shared.sendAction(
            XCTUnwrap(item.action),
            to: item.target,
            from: item
        ))
        // The menu carries the exact incarnation, not just the session ID, so a same-ID rebind
        // between menu open and click is still detectable at the clipboard write.
        XCTAssertEqual(copied, [capture])
    }

    func testTitleClusterCopiedNoticeIsRevisionGuardedAndSurvivesUnrelatedTitleUpdates() async throws {
        let model = AgentChatTitleClusterModel(title: "Alpha")
        XCTAssertNil(model.state.copiedNotice)

        model.showCopiedNotice("Session ID copied", duration: .milliseconds(60))
        XCTAssertEqual(model.state.copiedNotice, "Session ID copied")

        // A title/chat-options refresh must not clear an in-flight confirmation.
        model.update(title: "Alpha renamed", showsChatOptions: true)
        XCTAssertEqual(model.state.title, "Alpha renamed")
        XCTAssertEqual(model.state.copiedNotice, "Session ID copied")

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(model.state.copiedNotice)
    }

    func testLaterCopiedNoticeSupersedesAnInFlightReset() async throws {
        let model = AgentChatTitleClusterModel(title: "Alpha")
        model.showCopiedNotice("first", duration: .milliseconds(40))
        // The second notice takes a newer generation, so the first one's pending reset must not clear
        // it when it fires.
        model.showCopiedNotice("second", duration: .milliseconds(400))

        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(model.state.copiedNotice, "second")

        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.state.copiedNotice)
    }

    func testTitlebarCopyWritesNothingAndShowsNoFeedbackForAForeignWindow() {
        // A capture from another window can never be satisfied here: zero clipboard writes and no
        // false success confirmation.
        let model = AgentChatTitleClusterModel(title: "Alpha")
        let capture = AgentSessionCopyIDTarget(
            windowID: 1234,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        var writes: [String] = []
        let outcome = AgentSessionCopyIDPolicy.outcome(for: capture, liveCandidates: [])
        if case let .copied(value) = outcome {
            writes.append(value)
            model.showCopiedNotice("Session ID copied")
        }
        XCTAssertEqual(outcome, .staleTarget)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertNil(model.state.copiedNotice)
    }

    private static func noopActions(
        copySessionID: @escaping (AgentSessionCopyIDTarget) -> Void = { _ in }
    ) -> AgentChatOptionsMenuActions {
        AgentChatOptionsMenuActions(
            togglePin: { _ in },
            rename: { _ in },
            stash: { _ in },
            copyHandoffPrompt: { _ in },
            copySessionID: copySessionID,
            delete: { _ in }
        )
    }

    func testHandoffPromptRendersExactBuildAwareMCPAndCLIRouting() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )
        let bindRequest = try WindowRoutingService.parseBindContextRequest([
            "op": .string("bind"),
            "window_id": .int(target.windowID),
            "context_id": .string(target.tabID.uuidString)
        ])
        XCTAssertEqual(bindRequest.op, .bind)
        XCTAssertEqual(bindRequest.windowID, target.windowID)
        XCTAssertEqual(bindRequest.contextID, target.tabID)
        XCTAssertEqual(bindRequest.matchKind, .contextID)

        let expectedDebug = """
        Use RepoPrompt CE to continue this exact Agent Mode session.

        Session title: "Captured"
        Window ID: 7
        Workspace ID: 11111111-1111-1111-1111-111111111111
        Context ID (compose tab): 22222222-2222-2222-2222-222222222222
        Agent session ID: 33333333-3333-3333-3333-333333333333

        MCP:
        1. Call `bind_context` with `{"op":"bind","window_id":7,"context_id":"22222222-2222-2222-2222-222222222222"}`.
        2. Call `agent_manage` with `{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}`.
        3. Consume the returned `<forked_session>` XML before continuing.

        CLI equivalent (`rpce-cli-debug`):
        `rpce-cli-debug -w 7 --context-id 22222222-2222-2222-2222-222222222222 -c agent_manage -j '{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}'`
        """
        let expectedRelease = """
        Use RepoPrompt CE to continue this exact Agent Mode session.

        Session title: "Captured"
        Window ID: 7
        Workspace ID: 11111111-1111-1111-1111-111111111111
        Context ID (compose tab): 22222222-2222-2222-2222-222222222222
        Agent session ID: 33333333-3333-3333-3333-333333333333

        MCP:
        1. Call `bind_context` with `{"op":"bind","window_id":7,"context_id":"22222222-2222-2222-2222-222222222222"}`.
        2. Call `agent_manage` with `{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}`.
        3. Consume the returned `<forked_session>` XML before continuing.

        CLI equivalent (`rpce-cli`):
        `rpce-cli -w 7 --context-id 22222222-2222-2222-2222-222222222222 -c agent_manage -j '{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}'`
        """

        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli-debug"),
            expectedDebug
        )
        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli"),
            expectedRelease
        )
    }

    func testHandoffPromptEscapesSessionTitleAsOneHumanReadableLine() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Line 1\n\"quoted\" \\ path — 日本語 👨‍👩‍👧‍👦 \u{85}\u{2028}\u{2029}"
        )

        let prompt = try XCTUnwrap(AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli-debug"))
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)

        XCTAssertEqual(
            lines[2],
            #"Session title: "Line 1\n\"quoted\" \\ path — 日本語 👨‍👩‍👧‍👦 \u{85}\u{2028}\u{2029}""#
        )
        XCTAssertEqual(prompt.components(separatedBy: "Agent session ID:").count, 2)
        XCTAssertTrue(prompt.contains("Agent session ID: 33333333-3333-3333-3333-333333333333"))
    }

    func testHandoffPromptExplicitEmptyMatchesLegacyPromptByteForByte() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )

        for cliCommandName in ["rpce-cli-debug", "rpce-cli"] {
            XCTAssertEqual(
                AgentSessionHandoffPrompt.render(target: target, cliCommandName: cliCommandName, instructions: ""),
                AgentSessionHandoffPrompt.render(target: target, cliCommandName: cliCommandName)
            )
        }
    }

    func testHandoffPromptAppendsInstructionsVerbatim() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )
        let instructions = "  Lead with this\n\nKeep the blank line\t"
        let legacyPrompt = try XCTUnwrap(AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli-debug"))

        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(
                target: target,
                cliCommandName: "rpce-cli-debug",
                instructions: instructions
            ),
            legacyPrompt + "\n\nAdditional instructions:\n" + instructions
        )
    }

    func testHandoffPromptTreatsWhitespaceOnlyInstructionsAsNonEmpty() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )
        let instructions = " \n\t"
        let legacyPrompt = try XCTUnwrap(AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli"))

        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(
                target: target,
                cliCommandName: "rpce-cli",
                instructions: instructions
            ),
            legacyPrompt + "\n\nAdditional instructions:\n" + instructions
        )
    }

    func testHandoffInstructionsPolicyAcceptsTwentyThousandAndRejectsTwentyThousandOne() {
        let maximum = AgentSessionHandoffInstructionsPolicy.maximumCharacterCount
        let composedGrapheme = "👨‍👩‍👧‍👦"

        XCTAssertEqual(AgentSessionHandoffInstructionsPolicy.characterCount(of: composedGrapheme), 1)
        XCTAssertEqual(AgentSessionHandoffInstructionsPolicy.validation(of: ""), .valid(count: 0))
        XCTAssertEqual(
            AgentSessionHandoffInstructionsPolicy.validation(of: String(repeating: "a", count: maximum)),
            .valid(count: maximum)
        )
        XCTAssertEqual(
            AgentSessionHandoffInstructionsPolicy.validation(of: String(repeating: "a", count: maximum + 1)),
            .tooLong(count: maximum + 1, maximum: maximum)
        )
    }

    func testOnlyUserSwitchesRequestComposerActivationAndBackgroundCreationLeavesTabAlone() async throws {
        try await withFixture { fixture in
            let promptManager = fixture.window.promptManager
            var requestedTabIDs: [UUID] = []
            let observer = NotificationCenter.default.addObserver(
                forName: .composerActivationRequested, object: nil, queue: nil
            ) { notification in
                guard notification.userInfo?["windowID"] as? Int == promptManager.windowID,
                      let tabID = notification.userInfo?["tabID"] as? UUID else { return }
                MainActor.assumeIsolated { requestedTabIDs.append(tabID) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            await promptManager.switchComposeTab(fixture.tabBID, focusIntent: .preservesLiveText)
            XCTAssertEqual(promptManager.activeComposeTabID, fixture.tabBID)
            XCTAssertEqual(requestedTabIDs, [], "An automated switch must not end the user's typing")

            await promptManager.switchComposeTab(fixture.tabAID)
            XCTAssertEqual(requestedTabIDs, [fixture.tabAID])

            // Re-selecting the active tab changes nothing but must still focus its composer.
            await promptManager.switchComposeTab(fixture.tabAID)
            XCTAssertEqual(requestedTabIDs, [fixture.tabAID, fixture.tabAID])

            requestedTabIDs = []
            let background = await promptManager.createBackgroundComposeTab(strategy: .blank)
            XCTAssertNotNil(background)
            XCTAssertEqual(promptManager.activeComposeTabID, fixture.tabAID, "Background creation must not change the active tab")
            XCTAssertEqual(requestedTabIDs, [], "Background creation must not request composer focus")
        }
    }

    func testTitleColorMenuSetsAndClearsWorkspaceColorAcrossSidebarLayouts() async throws {
        try await withFixture { fixture in
            let window = fixture.window
            await awaitWindowTitleResolution(window)
            XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: fixture.workspaceID, color: nil))
            let choose = try XCTUnwrap(window.workspaceAccent.menuAction)
            choose(.lime)
            XCTAssertEqual(window.workspaceManager.workspace(withID: fixture.workspaceID)?.color, "lime")
            window.setAgentSidebarCollapsed(true)
            let clear = try XCTUnwrap(window.workspaceAccent.menuAction)
            clear(nil)
            XCTAssertNil(window.workspaceManager.workspace(withID: fixture.workspaceID)?.color)
        }
    }

    func testTitlebarAccessoryMovesOnlyComposeWhenCollapsed() {
        XCTAssertEqual(AgentModeTitlebarLeadingItem.items(isSidebarCollapsed: true), [.sidebarToggle, .newSession])
        XCTAssertEqual(AgentModeTitlebarLeadingItem.items(isSidebarCollapsed: false), [.sidebarToggle])
    }

    func testSnapshotAndTargetValidationFailClosedAcrossLifecycleChanges() async throws {
        try await withFixture { fixture in
            let snapshot = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot())
            let target = snapshot.target
            XCTAssertEqual(target.windowID, fixture.window.windowID)
            XCTAssertEqual(target.workspaceID, fixture.workspaceID)
            XCTAssertEqual(target.tabID, fixture.tabAID)
            XCTAssertEqual(target.agentSessionID, fixture.sessionAID)
            XCTAssertEqual(target.tabName, "Alpha")
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID + 1,
                    workspaceID: target.workspaceID,
                    tabID: target.tabID,
                    agentSessionID: target.agentSessionID,
                    tabName: target.tabName
                )
            ))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID,
                    workspaceID: UUID(),
                    tabID: target.tabID,
                    agentSessionID: target.agentSessionID,
                    tabName: target.tabName
                )
            ))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID,
                    workspaceID: target.workspaceID,
                    tabID: UUID(),
                    agentSessionID: target.agentSessionID,
                    tabName: target.tabName
                )
            ))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID,
                    workspaceID: target.workspaceID,
                    tabID: target.tabID,
                    agentSessionID: UUID(),
                    tabName: target.tabName
                )
            ))

            // Once Beta's title is actually published, a menu captured for Alpha no longer
            // describes the displayed conversation and must not act.
            await fixture.window.promptManager.switchComposeTab(fixture.tabBID)
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabBID)
            let betaTitle = await awaitWindowTitleResolution(fixture.window)
            XCTAssertEqual(betaTitle, "Titlebar Safety — Beta")
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, false)
            XCTAssertEqual(fixture.tab(fixture.tabBID)?.isPinned, false)

            // Back on a coherent Alpha, the identity controls run against the displayed target.
            await fixture.window.promptManager.switchComposeTab(fixture.tabAID)
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabAID)
            let alphaTitle = await awaitWindowTitleResolution(fixture.window)
            XCTAssertEqual(alphaTitle, "Titlebar Safety — Alpha")
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabBID)
            XCTAssertNil(fixture.window.agentChatTitleClusterMenuSnapshot())
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabAID)

            fixture.window.promptManager.renameComposeTab(fixture.tabAID, to: "Alpha Renamed")
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, false)
            fixture.window.promptManager.renameComposeTab(fixture.tabAID, to: "Alpha")
            await awaitWindowTitleResolution(fixture.window)
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, true)

            fixture.sessionA.testInstallPersistentSessionBinding(sessionID: UUID())
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, true)
            XCTAssertEqual(fixture.tab(fixture.tabBID)?.isPinned, false)
        }
    }

    func testCopySessionIDRejectsCaptureOnceAnotherConversationIsDisplayed() async throws {
        try await withFixture { fixture in
            fixture.sessionA.selectedAgent = .claudeCode
            XCTAssertTrue(fixture.sessionA.permitsBoundOperationAndSave)
            await awaitWindowTitleResolution(fixture.window)
            let capture = try XCTUnwrap(
                fixture.window.agentChatTitleClusterMenuSnapshot()?.copySessionIDTarget,
                "precondition: Alpha offers Copy Session ID"
            )

            await fixture.window.promptManager.switchComposeTab(fixture.tabBID)
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabBID)
            let betaTitle = await awaitWindowTitleResolution(fixture.window)
            XCTAssertEqual(betaTitle, "Titlebar Safety — Beta")
            var writes: [String] = []
            let copied = fixture.window.copyAgentSessionIDFromTitlebar(target: capture) { writes.append($0) }

            XCTAssertFalse(copied)
            XCTAssertTrue(writes.isEmpty, "\(writes)")
            XCTAssertNil(fixture.window.agentChatTitleCluster.state.copiedNotice)
        }
    }

    func testQuickHandoffUsesCurrentStoredDefault() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            var storedDefault = "Earlier default"
            var providerReadCount = 0
            var clipboard = "sentinel"
            var writeCount = 0
            let actions = fixture.window.agentChatTitleClusterMenuActions(
                handoffInstructionsProvider: {
                    providerReadCount += 1
                    return storedDefault
                },
                copyToClipboard: { value in
                    clipboard = value
                    writeCount += 1
                }
            )

            storedDefault = "Current default"
            actions.copyHandoffPrompt(target)

            XCTAssertEqual(providerReadCount, 1)
            XCTAssertEqual(writeCount, 1)
            XCTAssertEqual(
                clipboard,
                AgentSessionHandoffPrompt.render(
                    target: target,
                    cliCommandName: MCPFilesystemConstants.identity.pathCLICommandName,
                    instructions: "Current default"
                )
            )
        }
    }

    func testQuickHandoffRejectsStaleTargetWithoutClipboardWrite() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            var providerReadCount = 0
            var clipboard = "sentinel"
            var writeCount = 0
            let actions = fixture.window.agentChatTitleClusterMenuActions(
                handoffInstructionsProvider: {
                    providerReadCount += 1
                    return "Saved default"
                },
                copyToClipboard: { value in
                    clipboard = value
                    writeCount += 1
                }
            )

            fixture.window.promptManager.renameComposeTab(target.tabID, to: "Stale")
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            actions.copyHandoffPrompt(target)

            XCTAssertEqual(providerReadCount, 0)
            XCTAssertEqual(writeCount, 0)
            XCTAssertEqual(clipboard, "sentinel")
        }
    }

    func testQuickHandoffReportsOversizedStoredInstructionsWithoutCopying() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            let maximum = AgentSessionHandoffInstructionsPolicy.maximumCharacterCount
            let oversized = String(repeating: "a", count: maximum + 1)
            var feedback: [(count: Int, maximum: Int)] = []
            var clipboard = "sentinel"
            var writeCount = 0
            let actions = fixture.window.agentChatTitleClusterMenuActions(
                handoffInstructionsProvider: { oversized },
                handoffOversizedFeedback: { feedback.append((count: $0, maximum: $1)) },
                copyToClipboard: { value in
                    clipboard = value
                    writeCount += 1
                }
            )

            actions.copyHandoffPrompt(target)

            XCTAssertEqual(feedback.count, 1)
            XCTAssertEqual(feedback.first?.count, maximum + 1)
            XCTAssertEqual(feedback.first?.maximum, maximum)
            XCTAssertEqual(writeCount, 0)
            XCTAssertEqual(clipboard, "sentinel")
        }
    }

    func testCleanUnownedTabsCloseWithoutSavingButDirtyTabsStillRefuse() async throws {
        enum Ownership: CaseIterable { case conflicting, unscoped, wrongWorkspace }
        for ownership in Ownership.allCases {
            for dirty in [false, true] {
                try await withFixture { fixture in
                    // Finish the surviving tab's activation and its provider-control save before
                    // measuring removal writes; its delayed UI refresh is not a close of Alpha.
                    await fixture.window.promptManager.awaitInitialModelRefreshCompletion()
                    fixture.viewModel.test_setCurrentTabIDOverride(nil)
                    await fixture.window.promptManager.switchComposeTab(fixture.tabBID)
                    XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, fixture.tabBID)
                    let survivingSession = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabBID])
                    _ = fixture.viewModel.updatePermissionBindingState(from: survivingSession, syncUI: false)
                    fixture.viewModel.test_flushPendingUIRefresh()
                    // Switching tabs can also leave Alpha's outgoing save in flight. Drain
                    // both writers before intentionally invalidating Alpha's ownership.
                    let runtime = fixture.viewModel.persistenceRuntime
                    for tabID in [fixture.tabBID, fixture.tabAID] {
                        try await runtime.flushSaveRequired(for: tabID, workspaceID: fixture.workspaceID).get()
                    }
                    XCTAssertNil(survivingSession.saveDebounceTask)
                    XCTAssertFalse(try runtime.queue.hasPendingSave(sessionID: XCTUnwrap(survivingSession.activeAgentSessionID)))
                    let session = fixture.sessionA
                    let peerScope = AgentSessionRuntimeStore.shared.makeScope()
                    defer { peerScope.replaceSessions([:]) }
                    switch ownership {
                    case .conflicting:
                        let replica = AgentTabSession(tabID: UUID())
                        try replica.installPersistentSessionBinding(.init(
                            tabID: replica.tabID, sessionID: fixture.sessionAID, workspaceID: fixture.workspaceID
                        ))
                        replica.recordRestorationAuthoritative(.persistedPayloadApplied)
                        peerScope.replaceSessions([replica.tabID: replica])
                    case .unscoped, .wrongWorkspace:
                        try session.installPersistentSessionBinding(.init(
                            tabID: session.tabID, sessionID: fixture.sessionAID,
                            workspaceID: ownership == .unscoped ? nil : UUID()
                        ))
                        session.recordRestorationAuthoritative(.persistedPayloadApplied)
                    }
                    XCTAssertNil(session.saveDebounceTask)
                    XCTAssertNil(session.saveDebounceRequestID)
                    session.isDirty = dirty
                    XCTAssertNil(session.persistedLoadTask)
                    XCTAssertFalse(fixture.viewModel.persistenceRuntime.queue.hasPendingSave(sessionID: fixture.sessionAID))
                    var writes: [UUID] = []
                    fixture.viewModel.test_setAgentSessionSaver { [root = fixture.rootURL] payload, _, _ in
                        writes.append(payload.id)
                        return root
                    }

                    let report = await fixture.window.promptManager.closeComposeTabs(withIDs: [fixture.tabAID])
                    withExtendedLifetime(peerScope) {}
                    XCTAssertEqual(writes, [], "\(ownership), dirty=\(dirty)")
                    if dirty {
                        XCTAssertNotNil(fixture.tab(fixture.tabAID))
                        XCTAssertTrue(fixture.viewModel.sessions[fixture.tabAID] === session)
                        XCTAssertTrue(session.isDirty)
                        XCTAssertEqual(report.rejections.first?.message, "The session does not have a unique runtime writer for this workspace.")
                    } else {
                        XCTAssertTrue(report.rejections.isEmpty, "\(report.rejections)")
                        XCTAssertNil(fixture.tab(fixture.tabAID))
                        XCTAssertNil(fixture.viewModel.sessions[fixture.tabAID])
                    }
                    XCTAssertNotNil(fixture.tab(fixture.tabBID))
                }
            }
        }
    }

    func testCleanUnownedRemovalStillRefusesPendingPersistence() async throws {
        enum Pending: CaseIterable { case debounce, inFlight, followUp }
        for pending in Pending.allCases {
            try await withFixture { fixture in
                let session = fixture.sessionA
                let runtime = fixture.viewModel.persistenceRuntime
                try session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: fixture.sessionAID))
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.saveDebounceTask?.cancel()
                session.saveDebounceTask = nil
                session.saveDebounceRequestID = nil
                session.isDirty = false
                switch pending {
                case .debounce: session.saveDebounceRequestID = UUID()
                case .inFlight: XCTAssertTrue(runtime.queue.begin(sessionID: fixture.sessionAID))
                case .followUp: runtime.queue.requestFollowUp(sessionID: fixture.sessionAID)
                }
                defer {
                    session.saveDebounceRequestID = nil
                    if runtime.queue.inFlightSessionIDs.contains(fixture.sessionAID) {
                        _ = runtime.queue.finish(sessionID: fixture.sessionAID)
                    }
                    runtime.queue.discardFollowUp(sessionID: fixture.sessionAID)
                }
                var writes = 0
                fixture.viewModel.test_setAgentSessionSaver { [root = fixture.rootURL] _, _, _ in
                    writes += 1
                    return root
                }
                let decision = await fixture.viewModel.preflightComposeTabsRemoval(
                    [fixture.tabAID], reason: .close, workspaceID: fixture.workspaceID
                )
                guard case let .abort(failure) = decision else { return XCTFail("Pending \(pending) must not bypass persistence") }
                XCTAssertEqual(failure.message, "The session does not have a unique runtime writer for this workspace.")
                XCTAssertEqual(writes, 0)
                XCTAssertNotNil(fixture.tab(fixture.tabAID))
            }
        }
    }

    func testNoWriteRemovalClaimIsRecheckedAfterAnotherTabFlushes() async throws {
        for pendingSave in [false, true] {
            try await withFixture { fixture in
                let ordered = [fixture.tabAID, fixture.tabBID].sorted { $0.uuidString < $1.uuidString }
                let first = try XCTUnwrap(fixture.viewModel.sessions[ordered[0]])
                let second = try XCTUnwrap(fixture.viewModel.sessions[ordered[1]])
                let firstID = try XCTUnwrap(first.activeAgentSessionID)
                for session in [first, second] {
                    session.saveDebounceTask?.cancel()
                    session.saveDebounceTask = nil
                    session.saveDebounceRequestID = nil
                }
                try first.installPersistentSessionBinding(.init(tabID: first.tabID, sessionID: firstID))
                first.recordRestorationAuthoritative(.persistedPayloadApplied)
                first.isDirty = false
                second.isDirty = true
                defer { first.saveDebounceRequestID = nil }
                var savedIDs: [UUID] = []
                fixture.viewModel.test_setAgentSessionSaver { [root = fixture.rootURL] payload, _, _ in
                    savedIDs.append(payload.id)
                    if pendingSave {
                        first.saveDebounceRequestID = UUID()
                    } else {
                        first.isDirty = true
                    }
                    return root
                }
                let decision = await fixture.viewModel.preflightComposeTabsRemoval(
                    Set(ordered), reason: .close, workspaceID: fixture.workspaceID
                )
                guard case let .abort(failure) = decision else { return XCTFail("The no-write removal claim became stale") }
                XCTAssertEqual(failure.message, "A target session changed after required persistence completed.")
                XCTAssertEqual(savedIDs, [second.activeAgentSessionID].compactMap(\.self))
                XCTAssertNotNil(fixture.tab(first.tabID))
                XCTAssertNotNil(fixture.tab(second.tabID))
            }
        }
    }

    func testGuardedCloseAndStashRejectStaleMutationContext() async throws {
        try await withFixture { fixture in
            await fixture.window.promptManager.closeComposeTab(
                fixture.tabAID,
                isMutationContextCurrent: { false }
            )
            XCTAssertNotNil(fixture.tab(fixture.tabAID))
            XCTAssertNotNil(fixture.tab(fixture.tabBID))

            await fixture.window.promptManager.stashTab(
                fixture.tabAID,
                isMutationContextCurrent: { false }
            )
            XCTAssertNotNil(fixture.tab(fixture.tabAID))
            XCTAssertNotNil(fixture.tab(fixture.tabBID))
            XCTAssertFalse(
                fixture.window.workspaceManager.activeWorkspace?.stashedTabs
                    .contains(where: { $0.tab.id == fixture.tabAID }) == true
            )
        }
    }

    func testPostPreflightStashRefusalPreservesSessionTranscriptAndTab() async throws {
        try await withFixture { fixture in
            fixture.sessionA.setItemsSilently([
                .user("Keep this instruction", sequenceIndex: 0),
                .assistant("Keep this answer", sequenceIndex: 1)
            ], reason: .testOverride)
            fixture.viewModel.refreshDerivedTranscriptState(for: fixture.sessionA)
            let originalRows = fixture.sessionA.items.map(\.id)
            let preflight = fixture.window.promptManager.setComposeTabsRemovalPreflight { _, _, _ in .proceed }
            defer { fixture.window.promptManager.removeComposeTabsRemovalPreflight(preflight) }

            let report = await fixture.window.promptManager.stashComposeTabs(
                withIDs: [fixture.tabAID],
                postPreflightValidation: { false },
                expandCascade: false
            )

            XCTAssertFalse(report.rejections.isEmpty)
            XCTAssertNotNil(fixture.tab(fixture.tabAID))
            XCTAssertEqual(fixture.sessionA.items.map(\.id), originalRows)
            XCTAssertEqual(fixture.sessionA.items.count, 2)
            XCTAssertFalse(
                fixture.window.workspaceManager.activeWorkspace?.stashedTabs
                    .contains(where: { $0.tab.id == fixture.tabAID }) == true
            )
        }
    }

    func testGuardedCloseCommitsTabRemovalAfterListenerCleanupInvalidatesTarget() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            await fixture.window.promptManager.closeComposeTab(
                fixture.tabAID,
                isMutationContextCurrent: {
                    fixture.window.agentChatTitleClusterMenuTargetIsValid(target)
                }
            )

            XCTAssertNil(fixture.tab(fixture.tabAID))
            XCTAssertNotNil(fixture.tab(fixture.tabBID))
            XCTAssertNil(fixture.viewModel.explicitActiveSessionID(for: fixture.tabAID))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
        }
    }

    func testDeletionEntryPointsPersistTheirActualOrigin() async throws {
        for entry in ["titlebar", "sidebar", "unspecified", "mcp_close", "agent_close", "mcp_cleanup"] {
            try await withFixture { fixture in
                let directory = fixture.rootURL.appendingPathComponent("scope-history")
                let store = DelegationScopeStore(fileURL: directory.appendingPathComponent("scopes.json"), backupsDirectoryURL: directory, mode: .enabled)
                let scopeID = UUID()
                let grant = DomainDelegationScopeGrant(id: scopeID, granteeSessionID: fixture.sessionAID, kind: .tree(rootSessionID: fixture.sessionAID), capabilities: [.observe], guardrails: .init(), origin: .user, grantedAt: Date())
                let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
                await runtime.bootstrap(store: store)
                XCTAssertEqual(store.record(operationID: UUID(), grants: [grant], revoked: []), .applied)
                let registry = AgentSessionDeletionRegistry.shared
                let previousObserver = registry.commitObserver
                registry.commitObserver = { id, origin, removed in
                    runtime.revokeAll(involving: id, origin: origin, fileRemoved: removed)
                    await previousObserver?(id, origin, removed)
                }
                defer {
                    registry.commitObserver = previousObserver
                    runtime.freezeForTermination()
                }
                var expectedOrigin: OverseerScopeEnding.DeletionOrigin = .unknown
                var expectedInitiator = "unknown"
                var actor: UUID?
                switch entry {
                case "titlebar":
                    expectedOrigin = .userUI
                    expectedInitiator = "user"
                    let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
                    await fixture.window.deleteAgentChatFromTitlebar(target: target)
                case "sidebar":
                    expectedOrigin = .userUI
                    expectedInitiator = "user"
                    await fixture.viewModel.performSidebarBulkAction(.delete, origin: .command, commandProgressPlacement: .row, targets: .init(workspaceID: fixture.workspaceID, activeDeleteTabIDs: [fixture.tabAID], archivedDeleteTargets: [], stashTabIDs: [], pinTabIDs: [], unpinTabIDs: []), promptManager: fixture.window.promptManager)
                case "mcp_close", "agent_close":
                    expectedOrigin = .mcpClient
                    expectedInitiator = entry == "agent_close" ? "agent" : "mcp_client"
                    let connection = UUID()
                    if entry == "agent_close" {
                        await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: connection)
                        actor = fixture.viewModel.sessions[fixture.tabBID]?.activeAgentSessionID
                        fixture.window.mcpServer.runRouteBindings.tabContextByConnectionID[connection] = .init(tabID: fixture.tabBID, windowID: fixture.window.windowID, workspaceID: fixture.workspaceID, promptText: "", selection: StoredSelection(), selectedMetaPromptIDs: [], tabName: "Beta", runID: UUID(), explicitlyBound: false)
                    }
                    defer { fixture.window.mcpServer.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connection) }
                    let service = WindowRoutingService(windowStates: .shared, networkMgr: .shared)
                    await service.prepareDomainTools()
                    let tools = await service.tools
                    let tool = try XCTUnwrap(tools.first { $0.name == "manage_workspaces" })
                    let invocation = ToolInvocationContext.trustedLocal(toolName: "manage_workspaces", metadata: .init(connectionID: connection, clientName: "deletion-origin-test", windowID: fixture.window.windowID, runPurpose: entry == "agent_close" ? .agentModeRun : nil))
                    do {
                        _ = try await MCPInvocationContextBridge.withInvocation(invocation) {
                            try await tool(["action": .string("close_tab"), "window_id": .int(fixture.window.windowID), "tab": .string(fixture.tabAID.uuidString), "allow_active": .bool(true)])
                        }
                    } catch {
                        await ServerNetworkManager.shared.setRunPurpose(.unknown, for: connection)
                        throw error
                    }
                    await ServerNetworkManager.shared.setRunPurpose(.unknown, for: connection)
                case "mcp_cleanup":
                    fixture.sessionA.isMCPOriginated = true
                    expectedOrigin = .mcpClient
                    expectedInitiator = "mcp_client"
                    let connection = UUID()
                    let service = AgentManageMCPToolService(toolName: MCPWindowToolName.agentManage, captureRequestMetadata: { .init(connectionID: connection, clientName: "external-cleanup", windowID: fixture.window.windowID) }, requireTargetWindow: { fixture.window }, resolveSpawnSourceTabID: { _ in nil }, resolveSpawnParentSessionID: { _, _ in nil }, bindCurrentRequestToTab: { _, _ in })
                    let result = try await service.execute(args: ["op": .string("cleanup_sessions"), "session_ids": .array([.string(fixture.sessionAID.uuidString)])])
                    XCTAssertEqual(result.objectValue?["deleted_count"], .int(1), "\(result)")
                default:
                    await fixture.window.promptManager.closeComposeTab(fixture.tabAID)
                }
                await runtime.flushPersistence()
                _ = store.loadForLaunch()
                let ending = try XCTUnwrap(store.endedScopes[scopeID]?.ending, entry)
                XCTAssertEqual(ending.deletionOrigin, expectedOrigin, entry)
                XCTAssertEqual(ending.initiator, expectedInitiator, entry)
                XCTAssertEqual(ending.actorSessionID, actor, entry)
                XCTAssertNotNil(ending.fileRemoved, entry)
            }
        }
    }

    func testKeyboardCloseStashesWithoutEndingScopeOrDeletingSession() async throws {
        try await withFixture { fixture in
            let registry = AgentSessionDeletionRegistry.shared
            let previous = registry.commitObserver
            var deleted: [UUID] = []
            registry.commitObserver = { id, origin, removed in
                deleted.append(id)
                await previous?(id, origin, removed)
            }
            defer { registry.commitObserver = previous }
            await fixture.window.closeActiveComposeTabFromShortcut()?.value
            XCTAssertNil(fixture.tab(fixture.tabAID))
            XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.contains { $0.tab.id == fixture.tabAID } == true)
            XCTAssertFalse(deleted.contains(fixture.sessionAID), "Keyboard close archives; it must not invent a scope ending")
        }
    }

    func testUnsentForegroundDraftAllowsPinningOnCreationInTitlebarAndSidebarAndFailsClosedOnceBound() async throws {
        try await withFixture { fixture in
            let window = fixture.window
            let creation = await window.promptManager.createBlankComposeTab(
                schedulesWorkspaceSave: false,
                onAgentDraftCreated: { tab in
                    let draft = fixture.viewModel.makeSession(for: tab.id)
                    draft.initializeUnboundConversation(isForegroundDraft: true)
                    fixture.viewModel.installRuntimeSession(draft)
                    return true
                }
            )
            guard case let .created(draftTab) = creation else {
                return XCTFail("Expected blank foreground draft tab creation to succeed")
            }
            fixture.viewModel.test_setCurrentTabIDOverride(draftTab.id)
            _ = await awaitWindowTitleResolution(window)

            XCTAssertTrue(window.agentChatTitleCluster.state.showsChatOptions)
            let snapshot = try XCTUnwrap(window.agentChatTitleClusterMenuSnapshot())
            XCTAssertEqual(snapshot.target.tabID, draftTab.id)
            XCTAssertNil(snapshot.target.agentSessionID)
            XCTAssertFalse(snapshot.isPinned)
            XCTAssertNil(snapshot.copySessionIDTarget)
            XCTAssertNil(AgentSessionHandoffPrompt.render(target: snapshot.target, cliCommandName: "rpce-cli-debug"))

            let menu = AgentChatOptionsMenuPresenter.makeMenu(
                snapshot: snapshot,
                actions: Self.noopActions()
            )
            XCTAssertEqual(menu.items.map(\.title), ["Pin", "Rename", "", "Delete"])

            // Sidebar includes the unsent foreground draft row even when unbound MCP tabs are hidden.
            let initialRows = fixture.viewModel.sidebarSessions(for: window.promptManager.currentComposeTabs)
            let initialDraftRow = try XCTUnwrap(initialRows.first { $0.tabID == draftTab.id })
            XCTAssertNil(initialDraftRow.sessionID)
            XCTAssertFalse(initialDraftRow.isPinned)

            // Pinning via the titlebar shortcut works immediately before sending a message.
            window.performAgentChatShortcut(.pin)
            XCTAssertEqual(fixture.tab(draftTab.id)?.isPinned, true)
            let pinnedSnapshot = try XCTUnwrap(window.agentChatTitleClusterMenuSnapshot())
            XCTAssertTrue(pinnedSnapshot.isPinned)
            let pinnedRows = fixture.viewModel.sidebarSessions(for: window.promptManager.currentComposeTabs)
            XCTAssertEqual(pinnedRows.first { $0.tabID == draftTab.id }?.isPinned, true)

            // Handoff and Stash fail closed on an unsent draft target.
            var clipboardWrites = 0
            XCTAssertEqual(
                window.performAgentChatHandoffCopy(
                    target: snapshot.target,
                    instructions: "",
                    copyToClipboard: { _ in clipboardWrites += 1 }
                ),
                .staleTarget
            )
            XCTAssertEqual(clipboardWrites, 0)

            // Once the draft binds to a real Agent session, the captured nil-sessionID target fails closed.
            let boundSessionID = UUID()
            XCTAssertTrue(window.workspaceManager.compareAndSetActiveAgentSessionID(
                expected: nil,
                replacement: boundSessionID,
                forTabID: draftTab.id,
                inWorkspaceID: fixture.workspaceID
            ))
            fixture.viewModel.sessions[draftTab.id]?.testInstallPersistentSessionBinding(sessionID: boundSessionID)
            XCTAssertFalse(window.agentChatTitleClusterMenuTargetIsValid(snapshot.target))
            window.toggleAgentChatPinFromTitlebar(target: snapshot.target)
            XCTAssertEqual(fixture.tab(draftTab.id)?.isPinned, true, "Stale draft target must not toggle pin after binding")

            let boundSnapshot = try XCTUnwrap(window.agentChatTitleClusterMenuSnapshot())
            XCTAssertEqual(boundSnapshot.target.agentSessionID, boundSessionID)
        }
    }

    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let fixture = try await makeFixture()
        do {
            try await body(fixture)
        } catch {
            await cleanup(fixture)
            throw error
        }
        await cleanup(fixture)
    }

    private func makeFixture() async throws -> Fixture {
        _ = try WorkspaceTestProcessSandbox.validate()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentChatTitlebarSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        await window.workspaceManager.awaitInitialized()

        let storage = WorkspaceFixtureStorage(root: rootURL)
        do {
            let workspace = storage.isolate(window.workspaceManager.createWorkspace(
                name: "Titlebar Safety",
                repoPaths: [rootURL.path],
                ephemeral: true
            ), in: window.workspaceManager)
            await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "agentChatTitlebarSafetyTests"
            )

            let tabAID = UUID()
            let tabBID = UUID()
            let sessionAID = UUID()
            let sessionBID = UUID()
            let tabA = ComposeTabState(id: tabAID, name: "Alpha", activeAgentSessionID: sessionAID)
            let tabB = ComposeTabState(id: tabBID, name: "Beta", activeAgentSessionID: sessionBID)
            // These titlebar actions target restored conversations. A carrier UUID alone cannot
            // authorize Copy Session ID or the required flush before closing its tab.
            for (tab, sessionID) in [(tabA, sessionAID), (tabB, sessionBID)] {
                var payload = AgentSession(
                    id: sessionID, workspaceID: workspace.id, name: tab.name, autoEditEnabled: false
                )
                payload.composeTabID = tab.id
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
            }
            let workspaceIndex = try XCTUnwrap(
                window.workspaceManager.workspaces.firstIndex(where: { $0.id == workspace.id })
            )
            window.workspaceManager.workspaces[workspaceIndex].composeTabs = [tabA, tabB]
            window.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = tabAID
            window.promptManager.loadComposeTabsFromWorkspace(
                window.workspaceManager.workspaces[workspaceIndex],
                syncPromptText: true
            )

            let viewModel = window.agentModeViewModel
            let sessionA = await viewModel.ensureSessionReady(tabID: tabAID)
            let sessionB = await viewModel.ensureSessionReady(tabID: tabBID)
            for (session, sessionID) in [(sessionA, sessionAID), (sessionB, sessionBID)] {
                XCTAssertEqual(session.activeAgentSessionID, sessionID)
                XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertNil(session.operationAdmissionFailureMessage)
            }
            viewModel.setAgentModeActive(true)
            viewModel.test_setCurrentTabIDOverride(tabAID)
            window.setAgentTitlebarAccessoryVisible(true, onNewSession: {})
            // Snapshots describe the published title, so start from Alpha's real resolution.
            await awaitWindowTitleResolution(window)

            return Fixture(
                window: window,
                rootURL: rootURL,
                storage: storage,
                workspaceID: workspace.id,
                viewModel: viewModel,
                tabAID: tabAID,
                tabBID: tabBID,
                sessionAID: sessionAID,
                sessionA: sessionA
            )
        } catch {
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            await storage.remove()
            try? FileManager.default.removeItem(at: rootURL)
            throw error
        }
    }

    private func cleanup(_ fixture: Fixture) async {
        fixture.viewModel.test_setCurrentTabIDOverride(nil)
        fixture.window.setAgentTitlebarAccessoryVisible(false)
        fixture.window.beginClose()
        await fixture.window.tearDown()
        WindowStatesManager.shared.unregisterWindowState(fixture.window)
        await fixture.storage.remove()
        try? FileManager.default.removeItem(at: fixture.rootURL)
    }

    private final class ButtonActionProbe: NSObject {
        var senders: [NSButton] = []

        @objc func activate(_ sender: NSButton) {
            senders.append(sender)
        }
    }

    private struct Fixture {
        let window: WindowState
        let rootURL: URL
        let storage: WorkspaceFixtureStorage
        let workspaceID: UUID
        let viewModel: AgentModeViewModel
        let tabAID: UUID
        let tabBID: UUID
        let sessionAID: UUID
        let sessionA: AgentModeViewModel.TabSession

        @MainActor
        func tab(_ id: UUID) -> ComposeTabState? {
            window.workspaceManager.activeWorkspace?.composeTabs.first(where: { $0.id == id })
        }
    }
}

/// #1112: the window title, workspace label and native title must never combine the incoming
/// workspace with the outgoing workspace's instance number while a real switch is in flight.
@MainActor
final class WorkspaceRestorationTitleTests: XCTestCase {
    func testSystemToWorkspaceGapRetainsCoherentTitleUntilTargetNumberIsAssigned() async throws {
        try await assertHeldSwitchKeepsCoherentTitle(systemNumber: 6, targetNumber: 1)
    }

    func testSystemToSecondInstanceNeverShowsSuffixlessTargetBeforeItsNumber() async throws {
        try await assertHeldSwitchKeepsCoherentTitle(systemNumber: 8, targetNumber: 2)
    }

    /// After the number is assigned but before the deferred title resolution, the workspace label
    /// still describes the published title rather than racing ahead of it.
    func testWorkspaceLabelFollowsPublishedTitleUntilDeferredResolution() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Labelled \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        let outgoingTitle = await resolveTitle(window)
        let outgoingLabel = window.workspaceDisplayName
        var atAssignment: (number: Int?, displayed: String, label: String)?
        let token = window.workspaceManager.addWorkspaceDidSwitchListener(label: "issue1112LabelProbe") { workspace in
            guard workspace?.id == target.id else { return }
            atAssignment = (window.workspaceInstanceNumber, window.displayedWindowTitle, window.workspaceDisplayName)
        }
        defer { window.workspaceManager.removeWorkspaceDidSwitchListener(token) }
        _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleLabel")

        let probe = try XCTUnwrap(atAssignment)
        XCTAssertEqual(probe.number, 1)
        XCTAssertEqual(probe.displayed, outgoingTitle)
        XCTAssertEqual(probe.label, outgoingLabel)
        await resolveTitle(window)
        XCTAssertEqual(window.workspaceDisplayName, target.name)
    }

    /// A settled workspace that never received a number is not retained by a later, unrelated
    /// switch that has not yet published its target: that switch's operation does not own it.
    func testLaterSwitchBeforePublicationDoesNotFreezeSettledUnassignedTitle() async throws {
        let fixture = try await makeFixture(systemNumber: 6, register: false)
        let window = fixture.window
        let manager = window.workspaceManager
        for name in ["settled", "later"] {
            try FileManager.default.createDirectory(
                at: fixture.rootURL.appendingPathComponent(name), withIntermediateDirectories: true
            )
        }
        let settled = manager.createWorkspace(
            name: "Settled \(UUID().uuidString.prefix(6))",
            repoPaths: [fixture.rootURL.appendingPathComponent("settled").path],
            ephemeral: true
        )
        let later = manager.createWorkspace(
            name: "Later \(UUID().uuidString.prefix(6))",
            repoPaths: [fixture.rootURL.appendingPathComponent("later").path],
            ephemeral: true
        )
        _ = await manager.switchWorkspace(to: settled, saveState: false, reason: "titleOperation")
        let tabID = try XCTUnwrap(window.promptManager.activeComposeTabID)
        XCTAssertNil(window.workspaceInstanceNumber)
        let settledTitle = await resolveTitle(window)
        XCTAssertTrue(settledTitle.hasPrefix(settled.name), settledTitle)

        let gate = TitleGapGate()
        manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
            guard id == later.id else { return }
            await gate.hold()
        }
        let switchTask = Task { @MainActor in
            _ = await manager.switchWorkspace(to: later, saveState: false, reason: "titleOperation")
        }
        await gate.waitUntilHeld()
        XCTAssertTrue(manager.isSwitchingWorkspace)
        XCTAssertEqual(manager.activeWorkspaceID, settled.id)
        window.promptManager.renameComposeTab(tabID, to: "Renamed while later switch waits")
        let renamedTitle = await resolveTitle(window)
        XCTAssertEqual(renamedTitle, "\(settled.name) — Renamed while later switch waits")

        await gate.release()
        await switchTask.value
        manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
    }

    /// Cancelled before publication, recovery exits cleanly to the empty chooser and settles at
    /// switch finish with the default window title.
    func testRecoveryWithoutSwitchNotificationSettlesAtSwitchFinish() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let manager = window.workspaceManager
        let target = manager.createWorkspace(
            name: "Abandoned \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        _ = await resolveTitle(window)
        let gate = TitleGapGate()
        manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
            guard id == target.id else { return }
            await gate.hold()
        }
        defer { manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil) }
        let switchTask = Task { @MainActor in
            _ = await manager.switchWorkspace(to: target, saveState: false, reason: "titleRecovery")
        }
        await gate.waitUntilHeld()
        await manager.cancelCurrentWorkspaceSwitchAndReturnToEmpty()

        let naturalTitle = await titleResolvedAfterSwitchFinish(window) {
            await gate.release()
            await switchTask.value
        }
        XCTAssertNil(manager.activeWorkspaceID)
        XCTAssertNil(window.workspaceInstanceNumber)
        XCTAssertEqual(naturalTitle, WindowTitleFormatter.defaultTitle)
        XCTAssertEqual(fixture.nsWindow.title, WindowTitleFormatter.defaultTitle)
    }

    /// With no switch listener to assign a number, the finished switch settles the workspace as
    /// unassigned instead of retaining the previous title indefinitely.
    func testUnassignedSwitchSettlesAtSwitchFinish() async throws {
        let fixture = try await makeFixture(systemNumber: 6, register: false)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Unassigned \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        await resolveTitle(window)
        let naturalTitle = await titleResolvedAfterSwitchFinish(window) {
            _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleSettle")
        }
        let tabName = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first {
            $0.id == window.promptManager.activeComposeTabID
        }?.name)
        XCTAssertNil(window.workspaceInstanceNumber)
        XCTAssertEqual(naturalTitle, "\(target.name) — \(tabName)")
        XCTAssertEqual(window.workspaceDisplayName, target.name)
    }

    /// Runs `perform`, then returns the first title resolution that completes after a switch
    /// finishes, without requesting one; switch completion itself must schedule it.
    private func titleResolvedAfterSwitchFinish(
        _ window: WindowState,
        perform: () async -> Void
    ) async -> String? {
        let (titles, continuation) = AsyncStream<String>.makeStream()
        window.workspaceManager.setWorkspaceSwitchDidFinishHandlerForTesting { _ in
            window.setWindowTitleResolutionDidCompleteHandlerForTesting {
                window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil)
                continuation.yield(window.displayedWindowTitle)
                continuation.finish()
            }
        }
        defer { window.workspaceManager.setWorkspaceSwitchDidFinishHandlerForTesting(nil) }
        await perform()
        var iterator = titles.makeAsyncIterator()
        return await iterator.next()
    }

    /// A switch cancelled while held returns cleanly to the empty chooser without ever showing the target title.
    func testCancelledSwitchRecoversOutgoingAssignmentWithoutMixedTitle() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Cancelled \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        await resolveTitle(window)
        var published: [String] = []
        let observation = window.chromePresentation.observeDisplayedWindowTitle { published.append($0) }
        defer { observation.cancel() }
        let gate = TitleGapGate()
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
            guard id == target.id else { return }
            await gate.hold()
        }
        let switchTask = Task { @MainActor in
            _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleCancel")
        }
        await gate.waitUntilHeld()
        await window.workspaceManager.cancelCurrentWorkspaceSwitchAndReturnToEmpty()
        await gate.release()
        await switchTask.value
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
        await resolveTitle(window)

        XCTAssertNil(window.workspaceManager.activeWorkspaceID)
        XCTAssertNil(window.workspaceInstanceNumber)
        XCTAssertEqual(window.displayedWindowTitle, WindowTitleFormatter.defaultTitle)
        XCTAssertFalse(published.contains { $0.hasPrefix(target.name) }, "\(published)")
    }

    /// A true unload resets to the app default; a non-nil ID whose model is unresolved retains.
    func testUnloadResetsTitleButUnresolvedWorkspaceRetainsIt() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Loaded \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleUnload")
        await resolveTitle(window)
        let settledTitle = window.displayedWindowTitle
        XCTAssertTrue(settledTitle.hasPrefix(target.name), settledTitle)

        let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == target.id })
        let model = window.workspaceManager.workspaces.remove(at: index)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, settledTitle)
        XCTAssertEqual(window.workspaceDisplayName, target.name)
        window.workspaceManager.workspaces.insert(model, at: index)

        window.workspaceManager.activeWorkspace = nil
        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, WindowTitleFormatter.defaultTitle)
        XCTAssertEqual(window.workspaceDisplayName, WindowTitleFormatter.defaultTitle)
        XCTAssertEqual(fixture.nsWindow.title, WindowTitleFormatter.defaultTitle)
    }

    /// Settled workspace/conversation renames update; a selection this workspace does not own
    /// (another workspace's tab reaching the resolver) never decorates the title.
    func testSettledRenamesUpdateAndForeignSelectionDoesNotDecorate() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Named \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleRename")
        let tabID = try XCTUnwrap(window.promptManager.activeComposeTabID)
        window.promptManager.renameComposeTab(tabID, to: "Renamed chat")
        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, "\(target.name) — Renamed chat")

        let renamed = "Renamed \(UUID().uuidString.prefix(6))"
        let activeModel = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.workspaceManager.renameWorkspace(activeModel, newName: renamed)
        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, "\(renamed) — Renamed chat")

        // Production tab loading projects a foreign workspace's selection while this workspace stays active.
        window.promptManager.loadComposeTabsFromWorkspace(fixture.outgoing, syncPromptText: false)
        let foreignID = try XCTUnwrap(window.promptManager.activeComposeTabID)
        XCTAssertFalse(activeModel.composeTabs.contains { $0.id == foreignID })
        var selectionAtResolution: UUID?
        var ownedAtResolution: Bool?
        let foreignTitle = await resolveTitle(window) {
            selectionAtResolution = window.promptManager.activeComposeTabID
            ownedAtResolution = window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.id == foreignID }
        }
        XCTAssertEqual(selectionAtResolution, foreignID)
        XCTAssertEqual(ownedAtResolution, false, "the projected selection must be foreign when resolved")
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
        XCTAssertEqual(foreignTitle, renamed)
    }

    /// A same-ID colour edit on the active workspace repaints the title dot with no explicit title
    /// request; System has no dot.
    func testActiveWorkspaceColorChangeRepaintsTitleDotWithoutExplicitRequest() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Colored \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleColor")
        await resolveTitle(window)
        XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: nil))

        let repainted = expectation(description: "title re-resolved for the colour change")
        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
            guard window.workspaceAccent.state.color == .teal else { return }
            window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil)
            repainted.fulfill()
        }
        let choose = try XCTUnwrap(window.workspaceAccent.menuAction)
        choose(.teal)
        await fulfillment(of: [repainted], timeout: 5)
        XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: .teal))
        XCTAssertEqual(window.workspaceManager.activeWorkspace?.color, "teal")

        _ = await window.workspaceManager.exitToEmptyWorkspace(saveState: false, reason: "titleColorEmpty")
        await resolveTitle(window)
        XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: nil, color: nil))
        XCTAssertNil(window.workspaceAccent.menuAction)
        choose(.red)
        XCTAssertEqual(window.workspaceManager.workspace(withID: target.id)?.color, "teal")
    }

    /// Colour changes repaint the title dot without invalidating the window or title cluster.
    /// Other observers of the workspace list may still re-render; this test does not cover them.
    func testWorkspaceColorChangePublishesNothingOnWindowState() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Sticker \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleColorSticker")
        await resolveTitle(window)

        let windowPublishes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = window.kind
            _ = window.activeWorkspaceRuntime
            _ = window.workspaceInstanceAssignment
        } onChange: {
            windowPublishes.withLock { $0 += 1 }
        }
        let titlePublishes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = window.agentChatTitleCluster.state
        } onChange: {
            titlePublishes.withLock { $0 += 1 }
        }
        let repainted = expectation(description: "title re-resolved for the colour change")
        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
            guard window.workspaceAccent.state.color == .violet else { return }
            window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil)
            repainted.fulfill()
        }
        let choose = try XCTUnwrap(window.workspaceAccent.menuAction)
        choose(.violet)
        await fulfillment(of: [repainted], timeout: 5)
        XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: .violet))
        XCTAssertEqual(windowPublishes.withLock { $0 }, 0)
        XCTAssertEqual(titlePublishes.withLock { $0 }, 0, "the title cluster carries no colour")
    }

    func testWindowStateObservationTracksPropertiesIndependentlyAndIgnoresInternalState() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = fixture.outgoing
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
        let initialAssignment = WorkspaceInstanceAssignment(workspaceID: target.id, number: 6)
        window.setWorkspaceInstanceAssignment(initialAssignment)
        XCTAssertEqual(window.workspaceInstanceAssignment, initialAssignment)

        let kindChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = window.kind
            _ = window.wantsAgentTitlebarAccessory
            _ = window.isAgentSidebarCollapsed
            _ = window.lastAppliedWindowTitle
        } onChange: {
            kindChanges.withLock { $0 += 1 }
        }

        let assignmentChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = window.workspaceInstanceAssignment
        } onChange: {
            assignmentChanges.withLock { $0 += 1 }
        }

        // Internal @ObservationIgnored mutations and duplicate assignment installs must not invalidate observers.
        window.wantsAgentTitlebarAccessory.toggle()
        window.isAgentSidebarCollapsed.toggle()
        window.lastAppliedWindowTitle = "Transient"
        window.setWorkspaceInstanceAssignment(initialAssignment)
        XCTAssertEqual(kindChanges.withLock { $0 }, 0)
        XCTAssertEqual(assignmentChanges.withLock { $0 }, 0)

        // Mutating kind invalidates only kind observers.
        window.kind = .contextBuilder
        XCTAssertEqual(kindChanges.withLock { $0 }, 1)
        XCTAssertEqual(assignmentChanges.withLock { $0 }, 0)

        // Mutating workspaceInstanceAssignment invalidates assignment observers independently.
        let rearmedKindChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = window.kind
        } onChange: {
            rearmedKindChanges.withLock { $0 += 1 }
        }
        window.setWorkspaceInstanceAssignment(WorkspaceInstanceAssignment(workspaceID: target.id, number: 2))
        XCTAssertEqual(assignmentChanges.withLock { $0 }, 1)
        XCTAssertEqual(rearmedKindChanges.withLock { $0 }, 0)
    }

    func testRuntimeObservationDistinguishesReinstallReplacementAndClear() async throws {
        let fixture = try await makeFixture(systemNumber: 1)
        let window = fixture.window
        let previous = window.activeWorkspaceRuntime
        defer { window.setActiveWorkspaceRuntime(previous) }

        @MainActor func runtime(_ generation: UInt64) -> WorkspaceRuntime {
            WorkspaceRuntime(
                workspaceID: fixture.outgoing.id,
                lifecycleGeneration: generation,
                fileContextStore: window.workspaceFileContextStore,
                searchService: window.workspaceSearchService
            )
        }
        let original = runtime(1)
        let replacement = runtime(2)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        @MainActor func observeRuntime() -> WorkspaceRuntime? {
            withObservationTracking {
                window.activeWorkspaceRuntime
            } onChange: {
                changes.withLock { $0 += 1 }
            }
        }

        window.setActiveWorkspaceRuntime(original)
        XCTAssertTrue(observeRuntime() === original)
        window.setActiveWorkspaceRuntime(original)
        XCTAssertEqual(changes.withLock { $0 }, 0)
        window.setActiveWorkspaceRuntime(replacement)
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertTrue(observeRuntime() === replacement)
        window.setActiveWorkspaceRuntime(nil)
        XCTAssertEqual(changes.withLock { $0 }, 2)
        XCTAssertNil(window.activeWorkspaceRuntime)
    }

    func testTitleWorkspaceColorWithStaleExpectedWorkspaceWritesNothing() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let first = window.workspaceManager.createWorkspace(
            name: "First \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        let second = window.workspaceManager.createWorkspace(
            name: "Second \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        _ = await window.workspaceManager.switchWorkspace(to: first, saveState: false, reason: "titleColorStaleFirst")
        await resolveTitle(window)
        let stale = try XCTUnwrap(window.workspaceAccent.menuAction)
        let actions = window.agentChatTitleClusterMenuActions()
        func openMenu(for workspaceID: UUID) -> NSMenu {
            let target = AgentChatOptionsMenuTarget(
                windowID: window.windowID, workspaceID: workspaceID, tabID: UUID(), agentSessionID: UUID(), tabName: "Chat"
            )
            return AgentChatOptionsMenuPresenter.makeMenu(snapshot: .init(target: target, isPinned: false), actions: actions)
        }

        func pickPink(in menu: NSMenu) throws {
            let pink = try XCTUnwrap(menu.item(withTitle: "Window Color")?.submenu?.item(withTitle: "Pink"))
            XCTAssertTrue(try NSApplication.shared.sendAction(XCTUnwrap(pink.action), to: pink.target, from: pink))
        }

        let staleMenu = openMenu(for: first.id)
        let stalePicker = try XCTUnwrap(window.workspaceManager.activeWorkspaceColorAction(for: first.id))

        _ = await window.workspaceManager.switchWorkspace(to: second, saveState: false, reason: "titleColorStaleSecond")
        await resolveTitle(window)
        XCTAssertEqual(window.workspaceAccent.state.workspaceID, second.id)
        stale(.red)

        stalePicker(.red)
        try pickPink(in: staleMenu)
        XCTAssertNil(openMenu(for: first.id).item(withTitle: "Window Color"))
        XCTAssertNil(window.workspaceManager.activeWorkspaceColorAction(for: first.id))
        XCTAssertNil(window.workspaceManager.workspace(withID: first.id)?.color)
        XCTAssertNil(window.workspaceManager.workspace(withID: second.id)?.color)

        let choose = try XCTUnwrap(window.workspaceAccent.menuAction)
        choose(.red)
        XCTAssertEqual(window.workspaceManager.workspace(withID: second.id)?.color, "red")

        _ = await window.workspaceManager.switchWorkspace(to: first, saveState: false, reason: "titleColorReturn")
        await resolveTitle(window)
        stale(.teal)
        stalePicker(.teal)
        try pickPink(in: staleMenu)
        XCTAssertNil(window.workspaceManager.workspace(withID: first.id)?.color)
        XCTAssertEqual(window.workspaceManager.workspace(withID: second.id)?.color, "red")
        try pickPink(in: openMenu(for: first.id))
        XCTAssertEqual(window.workspaceManager.workspace(withID: first.id)?.color, "pink")
        let currentPicker = try XCTUnwrap(window.workspaceManager.activeWorkspaceColorAction(for: first.id))
        // A same-workspace refresh invalidates root reads without switching the menu target.
        window.workspaceManager.cancelRootReconciliationForLifecycleTransition()
        currentPicker(.lime)
        XCTAssertEqual(window.workspaceManager.workspace(withID: first.id)?.color, "lime")
        let clear = try XCTUnwrap(window.workspaceAccent.menuAction)
        clear(nil)
        XCTAssertNil(window.workspaceManager.workspace(withID: first.id)?.color)
    }

    /// The workspace colour is a dot before the title, never a full-width line: it takes no space
    /// while None, so an uncoloured title keeps its exact position.
    func testWorkspaceTitleDotOccupiesSpaceOnlyWhenColored() {
        let model = WorkspaceAccentModel()
        let id = UUID()
        for color: WorkspaceColor? in [nil, .red, nil, .magenta] {
            model.update(workspaceID: id, color: color, activation: 1, menuAction: nil)
            let host = NSHostingView(rootView: WorkspaceTitleColorDot(model: model))
            if color == nil {
                XCTAssertEqual(host.fittingSize, .zero)
            } else {
                XCTAssertEqual(host.fittingSize.height, 8)
                XCTAssertLessThanOrEqual(host.fittingSize.width, 12, "a dot, not a line")
            }
        }
    }

    func testSystemAndConsolidatedWorkspacesHaveNoColorActions() async throws {
        let fixture = try await makeFixture(systemNumber: 1)
        let window = fixture.window
        let manager = window.workspaceManager
        let id = fixture.outgoing.id
        await resolveTitle(window)
        let choose = try XCTUnwrap(window.workspaceAccent.menuAction)
        choose(.teal)
        await resolveTitle(window)
        let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == id })
        let original = manager.workspaces[index]
        for system in [true, false] {
            XCTAssertEqual(window.workspaceAccent.state.color, .teal)
            let repainted = expectation(description: "eligibility change retires the title action")
            window.setWindowTitleResolutionDidCompleteHandlerForTesting {
                guard window.workspaceAccent.state.workspaceID == nil else { return }
                window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil)
                repainted.fulfill()
            }
            var workspace = original
            workspace.isSystemWorkspace = system
            workspace.consolidatedIntoWorkspaceID = system ? nil : UUID()
            manager.workspaces[index] = workspace
            await fulfillment(of: [repainted], timeout: 5)
            window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil)
            XCTAssertNil(window.workspaceAccent.state.workspaceID)
            XCTAssertNil(window.workspaceAccent.state.color)
            XCTAssertNil(window.workspaceAccent.menuAction)
            XCTAssertNil(manager.activeWorkspaceColorAction(for: id))
            choose(.red)
            XCTAssertEqual(manager.workspace(withID: id)?.color, "teal")
            manager.workspaces[index] = original
            await resolveTitle(window)
        }
    }

    /// Registration during a held switch assigns the target through the manager's established
    /// allocation point; the outgoing selection still keeps the title from mixing identities.
    func testRegistrationDuringHeldSwitchNeverMixesTitle() async throws {
        let fixture = try await makeFixture(systemNumber: 6, register: false)
        let window = fixture.window
        await resolveTitle(window)
        XCTAssertTrue(window.displayedWindowTitle.hasPrefix(fixture.outgoing.name), window.displayedWindowTitle)
        let target = window.workspaceManager.createWorkspace(
            name: "Registered \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        var published: [String] = []
        let observation = window.chromePresentation.observeDisplayedWindowTitle { published.append($0) }
        defer { observation.cancel() }
        let gate = TitleGapGate()
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
            guard id == target.id else { return }
            await gate.hold()
        }
        let switchTask = Task { @MainActor in
            _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleRegister")
        }
        await gate.waitUntilHeld()
        WindowStatesManager.shared.registerWindowState(window)
        XCTAssertEqual(window.workspaceInstanceNumber, 1)
        await resolveTitle(window)
        XCTAssertFalse(window.workspaceDisplayName.hasPrefix("\(target.name) ("), window.workspaceDisplayName)

        await gate.release()
        await switchTask.value
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
        await resolveTitle(window)
        XCTAssertEqual(window.workspaceInstanceNumber, 1)
        XCTAssertEqual(window.workspaceDisplayName, target.name)
        XCTAssertFalse(published.contains { $0.hasPrefix("\(target.name) (") }, "\(published)")
    }

    /// While the real switch listener's owner adoption is queued (number already assigned), no
    /// published title or label names the target; it is published once the owner is current.
    func testTargetTitleIsNotPublishedWhileOwnerAdoptionIsQueued() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let viewModel = window.agentModeViewModel
        let target = window.workspaceManager.createWorkspace(
            name: "Queued \(UUID().uuidString.prefix(6))", repoPaths: [fixture.rootURL.path], ephemeral: true
        )
        let outgoingTitle = await resolveTitle(window)
        var publications: [(title: String, pending: Bool)] = []
        let observation = window.chromePresentation.observeDisplayedWindowTitle { title in
            publications.append((title, viewModel.hasPendingOwnerAdoption(forWorkspaceID: target.id)))
        }
        defer { observation.cancel() }
        var paneOwners: [AgentTranscriptPaneTarget.Owner] = []
        let paneObservation = viewModel.ui.transcript.paneTargetChanges.sink { paneOwners.append($0.owner) }
        defer { paneObservation.cancel() }
        var atQueued: (pending: Bool, number: Int?, displayed: String, label: String)?
        let token = window.workspaceManager.addWorkspaceDidSwitchListener(label: "issue1112QueuedProbe") { workspace in
            guard workspace?.id == target.id else { return }
            atQueued = (
                viewModel.hasPendingOwnerAdoption(forWorkspaceID: target.id),
                window.workspaceInstanceNumber,
                window.displayedWindowTitle,
                window.workspaceDisplayName
            )
        }
        defer { window.workspaceManager.removeWorkspaceDidSwitchListener(token) }

        let naturalTitle = await titleResolvedAfterSwitchFinish(window) {
            _ = await window.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "titleQueued")
        }
        let queued = try XCTUnwrap(atQueued)
        XCTAssertTrue(queued.pending, "precondition: real adoption queued after the number was assigned")
        XCTAssertEqual(queued.number, 1)
        XCTAssertEqual(queued.displayed, outgoingTitle)
        XCTAssertEqual(queued.label, "\(fixture.outgoing.name) (6)")
        XCTAssertFalse(publications.contains { $0.pending && $0.title.hasPrefix(target.name) }, "\(publications)")
        let installed = try XCTUnwrap(viewModel.currentPaneOwner)
        XCTAssertEqual(installed.workspaceID, target.id)
        XCTAssertTrue(naturalTitle?.hasPrefix(target.name) == true, "\(String(describing: naturalTitle))")
        // The emitted pane target carries the adoption's end: awaiting the target owner, then installed.
        let awaiting = try XCTUnwrap(
            paneOwners.firstIndex(of: .awaitingOwner(workspaceID: target.id)),
            "\(paneOwners)"
        )
        XCTAssertTrue(paneOwners[awaiting...].contains(.owner(installed)), "\(paneOwners)")
    }

    /// The exact overseer role comes from the real link authority for this workspace's selected tab
    /// and current runtime owner; it is retained through a held switch and retired once the next
    /// workspace is coherent, and a revoked link removes it.
    func testOverseerRoleFollowsRealLinkAuthorityAndCurrentOwner() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let link = try await makeSettledOverseerLink(fixture)
        var facts: (overseer: Bool, owner: UUID?, endpoint: UUID?)?
        let overseerTitle = link.overseerTitle

        await link.revokeAll()
        let revokedTitle = await resolveTitle(window) { facts = link.roleFacts() }
        XCTAssertEqual(facts?.overseer, false)
        XCTAssertEqual(revokedTitle, "\(link.workspace.name) — Observer")

        try await link.add()
        let relinkedTitle = await resolveTitle(window)
        XCTAssertEqual(relinkedTitle, overseerTitle)
        try FileManager.default.createDirectory(
            at: fixture.rootURL.appendingPathComponent("next"), withIntermediateDirectories: true
        )
        let next = window.workspaceManager.createWorkspace(
            name: "Next \(UUID().uuidString.prefix(6))",
            repoPaths: [fixture.rootURL.appendingPathComponent("next").path],
            ephemeral: true
        )
        let gate = TitleGapGate()
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
            guard id == next.id else { return }
            await gate.hold()
        }
        defer { window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil) }
        let switchTask = Task { @MainActor in
            _ = await window.workspaceManager.switchWorkspace(to: next, saveState: false, reason: "titleRole")
        }
        await gate.waitUntilHeld()
        let heldTitle = await resolveTitle(window)
        XCTAssertEqual(heldTitle, overseerTitle)

        await gate.release()
        await switchTask.value
        let settledTitle = await resolveTitle(window) { facts = link.roleFacts() }
        XCTAssertEqual(facts?.owner, next.id)
        XCTAssertTrue(settledTitle.hasPrefix(next.name), settledTitle)
        XCTAssertFalse(settledTitle.contains(WindowTitleFormatter.overseerPrefix), settledTitle)
    }

    /// A stale activation (the real public `handleWorkspaceSwitch(nil)` while this window still
    /// shows the workspace) leaves no current runtime owner; the still-resolvable endpoint's
    /// overseer projection is then not this workspace's runtime fact and must not decorate.
    func testOverseerRoleRequiresCurrentRuntimeOwner() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let viewModel = window.agentModeViewModel
        let link = try await makeSettledOverseerLink(fixture)

        await viewModel.handleWorkspaceSwitch(nil)
        var facts: (overseer: Bool, owner: UUID?, endpoint: UUID?)?
        var selection: UUID?
        let title = await resolveTitle(window) {
            facts = link.roleFacts()
            selection = window.promptManager.activeComposeTabID
        }
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, link.workspace.id, "precondition: still shown")
        XCTAssertEqual(selection, link.observerTabID, "precondition: owned selection")
        XCTAssertEqual(facts?.overseer, true, "precondition: projection still resolves")
        XCTAssertEqual(facts?.endpoint, link.workspace.id, "precondition: endpoint still resolves")
        XCTAssertNil(facts?.owner, "precondition: no current runtime owner")
        XCTAssertEqual(title, "\(link.workspace.name) — Observer")
    }

    private struct SettledOverseerLink {
        let workspace: WorkspaceModel
        let observerTabID: UUID
        let overseerTitle: String
        let add: @MainActor () async throws -> Void
        let revokeAll: @MainActor () async -> Void
        let roleFacts: @MainActor () -> (overseer: Bool, owner: UUID?, endpoint: UUID?)
    }

    /// Settles a workspace whose selected Observer tab oversees its Target tab through the real
    /// shared link authority (added, projected and later revoked by exact link ID and generation).
    private func makeSettledOverseerLink(_ fixture: Fixture) async throws -> SettledOverseerLink {
        let window = fixture.window
        let viewModel = window.agentModeViewModel
        let bridge = AgentSessionLinkRuntimeBridge.shared
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let root = fixture.rootURL.appendingPathComponent("role")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let overseen = window.workspaceManager.createWorkspace(
            name: "Overseer \(UUID().uuidString.prefix(6))", repoPaths: [root.path], ephemeral: true
        )
        let observerSessionID = UUID()
        let targetSessionID = UUID()
        let observerTab = ComposeTabState(id: UUID(), name: "Observer", activeAgentSessionID: observerSessionID)
        let targetTab = ComposeTabState(id: UUID(), name: "Target", activeAgentSessionID: targetSessionID)
        // Real link authority requires restored endpoints. Save both payloads before publishing
        // their carriers so workspace activation cannot observe either as a missing session.
        for (tab, sessionID) in [(observerTab, observerSessionID), (targetTab, targetSessionID)] {
            var payload = AgentSession(
                id: sessionID, workspaceID: overseen.id, name: tab.name,
                agentKind: AgentProviderKind.claudeCode.rawValue, autoEditEnabled: false
            )
            payload.composeTabID = tab.id
            _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: overseen)
        }
        let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == overseen.id })
        window.workspaceManager.workspaces[index].composeTabs = [observerTab, targetTab]
        window.workspaceManager.workspaces[index].activeComposeTabID = observerTab.id
        _ = await window.workspaceManager.switchWorkspace(to: overseen, saveState: false, reason: "titleRole")
        XCTAssertEqual(window.promptManager.activeComposeTabID, observerTab.id)
        for (tab, sessionID) in [(observerTab, observerSessionID), (targetTab, targetSessionID)] {
            let session = await viewModel.ensureSessionReady(tabID: tab.id)
            XCTAssertEqual(session.activeAgentSessionID, sessionID)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertNil(session.operationAdmissionFailureMessage)
        }
        let revokeAll: @MainActor () async -> Void = {
            for item in await authority.links(forObserver: observerSessionID).items {
                await bridge.revokeLink(linkID: item.linkID, generation: item.generation)
            }
            await bridge.test_settleProjections()
        }
        addTeardownBlock { @MainActor in await revokeAll() }
        let add: @MainActor () async throws -> Void = {
            let outcome = await bridge.addMonitorLink(
                observerSessionID: observerSessionID,
                rawTargetSessionID: targetSessionID.uuidString
            )
            guard case .added = outcome else { return XCTFail("link not added: \(outcome)") }
            await bridge.test_settleProjections()
        }
        let roleFacts: @MainActor () -> (overseer: Bool, owner: UUID?, endpoint: UUID?) = {
            (
                viewModel.agentSessionLinkIsOverseer(tabID: observerTab.id),
                viewModel.currentPaneOwner?.workspaceID,
                viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: observerTab.id)?.workspaceID
            )
        }

        try await add()
        var facts: (overseer: Bool, owner: UUID?, endpoint: UUID?)?
        let overseerTitle = await awaitWindowTitleResolution(window) { facts = roleFacts() }
        XCTAssertEqual(facts?.overseer, true)
        XCTAssertEqual(facts?.owner, overseen.id)
        XCTAssertEqual(facts?.endpoint, overseen.id)
        XCTAssertEqual(overseerTitle, WindowTitleFormatter.overseerPrefix + "\(overseen.name) — Observer")
        return SettledOverseerLink(
            workspace: overseen,
            observerTabID: observerTab.id,
            overseerTitle: overseerTitle,
            add: add,
            revokeAll: revokeAll,
            roleFacts: roleFacts
        )
    }

    /// Assignments are qualified installs: one for another workspace is stale, and nil is only an
    /// unload/termination result, never a way to publish the active workspace unnumbered.
    func testStaleAndNilAssignmentsCannotReplaceActiveWorkspaceNumber() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        XCTAssertEqual(window.workspaceInstanceNumber, 6)

        window.setWorkspaceInstanceAssignment(WorkspaceInstanceAssignment(workspaceID: UUID(), number: 9))
        XCTAssertEqual(window.workspaceInstanceNumber, 6)
        window.setWorkspaceInstanceAssignment(nil)
        XCTAssertEqual(window.workspaceInstanceNumber, 6)
    }

    /// An ID published outside any switch (authority-only adoption) has no pending assignment:
    /// the current workspace shows unassigned rather than retaining the outgoing title forever.
    func testIDPublishedOutsideSwitchShowsCurrentWorkspaceUnassigned() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Adopted \(UUID().uuidString.prefix(6))",
            repoPaths: [fixture.rootURL.path],
            ephemeral: true
        )
        await resolveTitle(window)

        window.workspaceManager.activeWorkspace = target
        XCTAssertFalse(window.workspaceManager.isSwitchingWorkspace)
        var ownedTabName: String??
        let title = await resolveTitle(window) {
            ownedTabName = window.promptManager.activeComposeTabID.map { tabID in
                window.workspaceManager.activeWorkspace?.composeTabs.first { $0.id == tabID }?.name
            }
        }

        XCTAssertNil(window.workspaceInstanceNumber)
        XCTAssertEqual(window.workspaceDisplayName, target.name)
        // The outgoing selection reached the resolver unowned and is ignored, never decorating.
        XCTAssertEqual(ownedTabName, .some(nil), "expected a selection this workspace does not own")
        XCTAssertEqual(title, target.name)
        XCTAssertEqual(fixture.nsWindow.title, title)
    }

    /// Natural post-compose gap: the target's saved tab is restored (and its tab notification
    /// delivered) while root loading holds the switch before its number is assigned.
    func testPostComposeGapKeepsTitleAndRejectsChatOptionsUntilTargetIsCoherent() async throws {
        let fixture = try await makeFixture(systemNumber: 6)
        let window = fixture.window
        let target = window.workspaceManager.createWorkspace(
            name: "Restored \(UUID().uuidString.prefix(6))",
            repoPaths: [fixture.rootURL.path],
            ephemeral: true
        )
        let sessionID = UUID()
        let tab = ComposeTabState(id: UUID(), name: "Saved chat", activeAgentSessionID: sessionID)
        let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == target.id })
        window.workspaceManager.workspaces[index].composeTabs = [tab]
        window.workspaceManager.workspaces[index].activeComposeTabID = tab.id
        let heldTarget = AgentChatOptionsMenuTarget(
            windowID: window.windowID, workspaceID: target.id, tabID: tab.id, agentSessionID: sessionID, tabName: tab.name
        )
        await resolveTitle(window)
        let coherentTitle = window.displayedWindowTitle
        var published: [String] = []
        let observation = window.chromePresentation.observeDisplayedWindowTitle { published.append($0) }
        defer { observation.cancel() }

        // The root can start before or after the saved tab is restored. Observe both
        // milestones before switching so neither can be missed while waiting for the other.
        let rootStarted = XCTestExpectation(description: "Target root started loading")
        let hydrating = XCTestExpectation(description: "Switch reached the post-compose hydration phase")
        let phaseObservation = window.workspaceManager.events.activeWorkspaceSwitchChanges
            .first { $0?.targetWorkspaceID == target.id && $0?.phase == .hydratingRoots }
            .sink { _ in hydrating.fulfill() }
        defer { phaseObservation.cancel() }

        let rootName = fixture.rootURL.lastPathComponent
        let gate = TitleGapGate()
        let store = window.workspaceFileContextStore
        await store.setRootLoadWillStartHandler { path in
            guard URL(fileURLWithPath: path).lastPathComponent == rootName else { return }
            rootStarted.fulfill()
            await gate.hold()
        }
        addTeardownBlock { @MainActor in
            await gate.release()
            await store.setRootLoadWillStartHandler(nil)
            window.agentModeViewModel.test_setCurrentTabIDOverride(nil)
            window.setAgentTitlebarAccessoryVisible(false)
        }
        let switchTask = Task { @MainActor in
            await window.workspaceManager.switchWorkspace(
                to: target, saveState: false, reason: "workspaceRestorationTitleTests"
            )
        }
        guard await XCTWaiter.fulfillment(of: [rootStarted, hydrating], timeout: 15) == .completed else {
            let phase = window.workspaceManager.activeWorkspaceSwitch?.phase.rawValue ?? "none"
            XCTFail("Missing target root or post-compose hydration checkpoint. Last switch phase was \(phase).")
            switchTask.cancel()
            await gate.release()
            _ = await switchTask.value
            return
        }
        XCTAssertEqual(window.workspaceManager.activeWorkspaceSwitch?.targetWorkspaceID, target.id)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceSwitch?.phase, .hydratingRoots)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
        XCTAssertNil(window.workspaceInstanceNumber)
        XCTAssertEqual(window.promptManager.activeComposeTabID, tab.id)
        _ = window.agentModeViewModel.session(for: tab.id)
        window.agentModeViewModel.setAgentModeActive(true)
        window.agentModeViewModel.test_setCurrentTabIDOverride(tab.id)
        window.setAgentTitlebarAccessoryVisible(true, onNewSession: {})
        var clipboardWrites = 0
        let actions = window.agentChatTitleClusterMenuActions(
            handoffInstructionsProvider: { "" },
            copyToClipboard: { _ in clipboardWrites += 1 }
        )

        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, coherentTitle)
        XCTAssertEqual(fixture.nsWindow.title, coherentTitle)
        XCTAssertFalse(window.agentChatTitleCluster.state.showsChatOptions)
        XCTAssertNil(window.agentChatTitleClusterMenuSnapshot())
        XCTAssertFalse(window.agentChatTitleClusterMenuTargetIsValid(heldTarget))
        actions.togglePin(heldTarget)
        actions.copyHandoffPrompt(heldTarget)
        XCTAssertEqual(window.workspaceManager.activeWorkspace?.composeTabs.first?.isPinned, false)
        XCTAssertEqual(clipboardWrites, 0)

        await gate.release()
        let result = await switchTask.value
        XCTAssertEqual(result, .switched)
        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, "\(target.name) — Saved chat")
        XCTAssertEqual(fixture.nsWindow.title, window.displayedWindowTitle)
        XCTAssertTrue(window.agentChatTitleCluster.state.showsChatOptions)
        XCTAssertEqual(window.agentChatTitleClusterMenuSnapshot()?.target, heldTarget)
        actions.togglePin(heldTarget)
        XCTAssertEqual(window.workspaceManager.activeWorkspace?.composeTabs.first?.isPinned, true)
        XCTAssertFalse(published.contains { $0.hasPrefix("\(target.name) (") }, "\(published)")
    }

    /// Holds a real switch after the target ID is published and before its number is assigned,
    /// resolves the production title there, then releases and checks the settled title.
    private func assertHeldSwitchKeepsCoherentTitle(systemNumber: Int, targetNumber: Int) async throws {
        let fixture = try await makeFixture(systemNumber: systemNumber)
        let window = fixture.window
        XCTAssertEqual(window.workspaceInstanceNumber, systemNumber)
        let target = window.workspaceManager.createWorkspace(
            name: "Restored \(UUID().uuidString.prefix(6))",
            repoPaths: [fixture.rootURL.path],
            ephemeral: true
        )
        for _ in 1 ..< targetNumber {
            WindowStatesManager.shared.recordWorkspaceSwitch(forWindowID: WindowState.reserveWindowIDForTesting(), to: target)
        }
        await resolveTitle(window)
        let coherentTitle = window.displayedWindowTitle
        let coherentLabel = window.workspaceDisplayName
        var published: [String] = []
        let observation = window.chromePresentation.observeDisplayedWindowTitle { published.append($0) }
        defer { observation.cancel() }

        let gate = TitleGapGate()
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
            guard id == target.id else { return }
            await gate.hold()
        }
        let switchTask = Task { @MainActor in
            _ = await window.workspaceManager.switchWorkspace(
                to: target, saveState: false, reason: "workspaceRestorationTitleTests"
            )
        }
        await gate.waitUntilHeld()
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)

        await resolveTitle(window)
        XCTAssertEqual(window.displayedWindowTitle, coherentTitle)
        XCTAssertEqual(window.workspaceDisplayName, coherentLabel)
        XCTAssertEqual(fixture.nsWindow.title, coherentTitle)

        await gate.release()
        await switchTask.value
        window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
        await resolveTitle(window)

        let settledLabel = targetNumber >= 2 ? "\(target.name) (\(targetNumber))" : target.name
        XCTAssertEqual(window.workspaceInstanceNumber, targetNumber)
        XCTAssertEqual(window.workspaceDisplayName, settledLabel)
        XCTAssertTrue(window.displayedWindowTitle.hasPrefix(settledLabel), window.displayedWindowTitle)
        XCTAssertEqual(fixture.nsWindow.title, window.displayedWindowTitle)
        // Every publication naming the target already carries its own settled label.
        let mixed = published.filter { $0.hasPrefix(target.name) && !$0.hasPrefix(settledLabel) }
        XCTAssertTrue(mixed.isEmpty, "\(published)")
        XCTAssertFalse(published.contains { $0.hasPrefix("\(target.name) (\(systemNumber))") }, "\(published)")
    }

    private struct Fixture {
        let window: WindowState
        let nsWindow: NSWindow
        let rootURL: URL
        let outgoing: WorkspaceModel
    }

    /// Registers a fresh window on an outgoing workspace with exactly `systemNumber`, seeded from an empty
    /// allocator by reserved window IDs; the process-wide allocator state is restored afterwards.
    private func makeFixture(systemNumber: Int, register: Bool = true) async throws -> Fixture {
        _ = try WorkspaceTestProcessSandbox.validate()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceRestorationTitleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        let nsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        nsWindow.isReleasedWhenClosed = false
        let previousAllocator = WindowStatesManager.shared.replaceInstanceAllocatorStateForTesting()
        addTeardownBlock { @MainActor in
            window.attachWindow(nil)
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            WindowStatesManager.shared.replaceInstanceAllocatorStateForTesting(previousAllocator)
            try? FileManager.default.removeItem(at: rootURL)
        }

        await window.workspaceManager.awaitInitialized()
        let outgoing = window.workspaceManager.createWorkspace(
            name: "Outgoing \(UUID().uuidString.prefix(6))",
            repoPaths: [],
            ephemeral: true
        )
        for _ in 1 ..< systemNumber {
            WindowStatesManager.shared.recordWorkspaceSwitch(forWindowID: WindowState.reserveWindowIDForTesting(), to: outgoing)
        }
        if register {
            WindowStatesManager.shared.registerWindowState(window)
        }
        _ = await window.workspaceManager.switchWorkspace(
            to: outgoing, saveState: false, reason: "workspaceRestorationTitleTests"
        )
        window.attachWindow(nsWindow)
        return Fixture(window: window, nsWindow: nsWindow, rootURL: rootURL, outgoing: outgoing)
    }

    @discardableResult
    private func resolveTitle(_ window: WindowState, probe: @escaping @MainActor () -> Void = {}) async -> String {
        await awaitWindowTitleResolution(window, probe: probe)
    }

    private actor TitleGapGate {
        private var held = false
        private var released = false
        private var heldWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            held = true
            heldWaiters.forEach { $0.resume() }
            heldWaiters.removeAll()
            guard !released else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func waitUntilHeld() async {
            guard !held else { return }
            await withCheckedContinuation { heldWaiters.append($0) }
        }

        func release() {
            released = true
            releaseWaiters.forEach { $0.resume() }
            releaseWaiters.removeAll()
        }
    }
}

/// Requests the production deferred title update, waits for that resolution to publish, and
/// returns the title it installed; `probe` reads other facts at that same checkpoint.
@MainActor
@discardableResult
private func awaitWindowTitleResolution(
    _ window: WindowState,
    probe: @escaping @MainActor () -> Void = {}
) async -> String {
    await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
            window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil)
            probe()
            continuation.resume(returning: window.displayedWindowTitle)
        }
        window.requestWindowTitleUpdate(reason: .explicit)
    }
}

/// About 40 windows each subscribe to their active workspace's title facts; only a change to that
/// workspace's name, colour or colour eligibility may re-resolve a window's title.
final class ActiveWorkspaceTitleFactsTests: XCTestCase {
    func testOnlyChangesToTheActiveWorkspaceFactsEmit() {
        let x = WorkspaceModel(name: "X", repoPaths: [])
        let y = WorkspaceModel(name: "Y", repoPaths: [])
        let workspaces = CurrentValueSubject<[WorkspaceModel], Never>([x, y])
        let activeWorkspaceID = CurrentValueSubject<UUID?, Never>(y.id)
        var emitted: [ActiveWorkspaceTitleFacts?] = []
        let subscription = ActiveWorkspaceTitleFacts.publisher(
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID
        ).sink { emitted.append($0) }
        defer { subscription.cancel() }
        XCTAssertEqual(emitted, [ActiveWorkspaceTitleFacts(name: "Y", color: nil, acceptsWorkspaceColor: true)])

        var coloredX = x
        coloredX.color = "red"
        workspaces.send([coloredX, y])
        XCTAssertEqual(emitted.count, 1, "a colour change on X must not emit for a window showing Y")

        var touchedY = y
        touchedY.dateModified = .distantFuture
        touchedY.color = "chartreuse"
        workspaces.send([coloredX, touchedY])
        XCTAssertEqual(emitted.count, 1, "non-title fields and ids that render as None must not emit")

        var coloredY = y
        coloredY.color = "teal"
        workspaces.send([coloredX, coloredY])
        workspaces.send([coloredX, coloredY])
        XCTAssertEqual(emitted, [
            ActiveWorkspaceTitleFacts(name: "Y", color: nil, acceptsWorkspaceColor: true),
            ActiveWorkspaceTitleFacts(name: "Y", color: .teal, acceptsWorkspaceColor: true)
        ], "the active workspace's own change emits exactly once")
        coloredY.isSystemWorkspace = true
        workspaces.send([coloredX, coloredY])
        XCTAssertEqual(emitted.count, 3)
        XCTAssertEqual(emitted.last.flatMap(\.self)?.acceptsWorkspaceColor, false)
    }
}

@MainActor
final class KeyboardShortcutCoverageTests: XCTestCase {
    func testCatalogHasUniqueIdentitiesAndCoversApplicationAndSessionCommands() {
        let rows = KeyboardShortcutCatalog.sections.flatMap(\.bindings)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        XCTAssertEqual(Set(rows.map(\.name)).count, rows.count)
        let names = Set(rows.map(\.name))
        for name: KeyboardShortcuts.Name in [.newWorkspaceWindow, .showAppSettings, .closeAppWindow, .checkForUpdates, .cmdS, .cmdShiftS] {
            XCTAssertTrue(names.contains(name))
        }
        for action in AgentChatShortcutAction.allCases {
            XCTAssertTrue(names.contains(action.shortcutName))
        }
        let workflow: [KeyboardShortcuts.Name] = [
            .stopAgentRun, .focusAgentComposer, .reopenStashedAgentSession, .nextAttentionAgentSession, .resetFontScale
        ]
        for name in workflow + LocalKeyboardShortcut.names {
            XCTAssertTrue(names.contains(name), "\(name.rawValue) must be customizable in Settings")
        }
        XCTAssertTrue(Set(KeyboardShortcutCatalog.applicationNames).isDisjoint(with: LocalKeyboardShortcut.names))
    }

    func testFormerlyFixedComposerKeysKeepTheirDefaultsAndNewWorkflowDefaultsFollowConventions() {
        XCTAssertEqual(KeyboardShortcuts.Name.repromptDraft.defaultShortcut, .init(.return, modifiers: [.command, .shift]))
        XCTAssertEqual(KeyboardShortcuts.Name.repromptSendOriginal.defaultShortcut, .init(.o, modifiers: [.command, .shift]))
        XCTAssertEqual(KeyboardShortcuts.Name.queueMessage.defaultShortcut, .init(.return, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.stopAgentRun.defaultShortcut, .init(.period, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.focusAgentComposer.defaultShortcut, .init(.l, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.reopenStashedAgentSession.defaultShortcut, .init(.t, modifiers: [.command, .shift]))
        XCTAssertEqual(KeyboardShortcuts.Name.nextAttentionAgentSession.defaultShortcut, .init(.a, modifiers: [.command, .shift]))
        XCTAssertEqual(KeyboardShortcuts.Name.resetFontScale.defaultShortcut, .init(.zero, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.increaseFontScale.defaultShortcut, .init(.equal, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.decreaseFontScale.defaultShortcut, .init(.minus, modifiers: .command))
    }

    func testLocalShortcutMatchesCurrentAssignmentAndConvertsForSwiftUI() throws {
        func key(_ code: Int, _ flags: NSEvent.ModifierFlags, _ characters: String = "\r") throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)
            ))
        }
        let original = KeyboardShortcuts.getShortcut(for: .repromptDraft)
        let originalQueue = KeyboardShortcuts.getShortcut(for: .queueMessage)
        defer {
            KeyboardShortcuts.setShortcut(original, for: .repromptDraft)
            KeyboardShortcuts.setShortcut(originalQueue, for: .queueMessage)
        }

        KeyboardShortcuts.reset(.repromptDraft)
        KeyboardShortcuts.reset(.queueMessage)
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_Return, [.command, .shift]), .repromptDraft))
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_ANSI_KeypadEnter, [.command, .shift]), .repromptDraft), "Keypad Enter keeps working")
        XCTAssertFalse(try LocalKeyboardShortcut.matches(key(kVK_Return, .command), .repromptDraft))
        XCTAssertFalse(try LocalKeyboardShortcut.matches(key(kVK_Return, []), .repromptDraft))
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_Return, .command), .queueMessage))
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_ANSI_KeypadEnter, .command), .queueMessage), "Keypad Enter keeps working for follow-up override")
        XCTAssertFalse(try LocalKeyboardShortcut.matches(key(kVK_Return, [.command, .shift]), .queueMessage))

        KeyboardShortcuts.setShortcut(.init(.r, modifiers: [.command, .option]), for: .repromptDraft)
        XCTAssertFalse(try LocalKeyboardShortcut.matches(key(kVK_Return, [.command, .shift]), .repromptDraft))
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_ANSI_R, [.command, .option], "r"), .repromptDraft))

        let recordedKeypadEnter = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_ANSI_KeypadEnter, carbonModifiers: cmdKey)
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_ANSI_KeypadEnter, .command), recordedKeypadEnter))
        XCTAssertTrue(try LocalKeyboardShortcut.matches(key(kVK_Return, .command), recordedKeypadEnter))

        KeyboardShortcuts.setShortcut(nil, for: .repromptDraft)
        XCTAssertFalse(try LocalKeyboardShortcut.matches(key(kVK_Return, [.command, .shift]), .repromptDraft))
        XCTAssertNil(LocalKeyboardShortcut.swiftUIShortcut(for: .repromptDraft))

        let originalSend = KeyboardShortcuts.getShortcut(for: .repromptSendOriginal)
        defer { KeyboardShortcuts.setShortcut(originalSend, for: .repromptSendOriginal) }
        KeyboardShortcuts.reset(.repromptSendOriginal)
        let send = try XCTUnwrap(LocalKeyboardShortcut.swiftUIShortcut(for: .repromptSendOriginal))
        XCTAssertEqual(send.key, KeyEquivalent("o"))
        XCTAssertEqual(send.modifiers, [.command, .shift])
    }

    func testTranscriptShortcutsRespectActiveScopeRemapsAndRemoval() throws {
        let transcriptNames: [(KeyboardShortcuts.Name, KeyEquivalent, SwiftUI.EventModifiers)] = [
            (.transcriptScrollToTop, .upArrow, [.command, .option]),
            (.transcriptScrollToBottom, .downArrow, [.command, .option]),
            (.transcriptPreviousResponse, .upArrow, [.command, .control]),
            (.transcriptNextResponse, .downArrow, [.command, .control]),
            (.transcriptToggleFoldAllTools, KeyEquivalent("f"), [.command, .option])
        ]
        for (name, expectedKey, expectedModifiers) in transcriptNames {
            let saved = KeyboardShortcuts.getShortcut(for: name)
            defer { KeyboardShortcuts.setShortcut(saved, for: name) }
            KeyboardShortcuts.reset(name)
            let converted = try XCTUnwrap(LocalKeyboardShortcut.swiftUIShortcut(for: name), "\(name.rawValue) should convert to SwiftUI shortcut")
            XCTAssertEqual(converted.key, expectedKey, "\(name.rawValue) must map special arrow keys to SwiftUI KeyEquivalent")
            XCTAssertEqual(converted.modifiers, expectedModifiers)
            XCTAssertNil(LocalKeyboardShortcut.swiftUIShortcut(for: name, isActive: false))

            let remap = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_PageDown, carbonModifiers: cmdKey | optionKey)
            KeyboardShortcuts.setShortcut(remap, for: name)
            let current = try XCTUnwrap(LocalKeyboardShortcut.swiftUIShortcut(for: name))
            XCTAssertEqual(current.key, .pageDown)
            XCTAssertEqual(current.modifiers, [.command, .option])
            KeyboardShortcuts.setShortcut(nil, for: name)
            XCTAssertNil(LocalKeyboardShortcut.swiftUIShortcut(for: name))
        }
    }

    func testNextAttentionSessionWrapsInSidebarOrderAndSkipsTheActiveSession() {
        let ids = (0 ..< 4).map { _ in UUID() }
        let next = AgentModeViewModel.nextAttentionSidebarSessionTabID
        XCTAssertEqual(next(ids[1], ids, [ids[0], ids[3]]), ids[3])
        XCTAssertEqual(next(ids[3], ids, [ids[0], ids[3]]), ids[0], "Wraps past the end")
        XCTAssertEqual(next(nil, ids, [ids[2]]), ids[2])
        XCTAssertNil(next(ids[2], ids, [ids[2]]), "The active session alone is not a jump target")
        XCTAssertNil(next(ids[0], ids, []))
    }

    func testStopFallsBackToNativeCancelOnlyForConventionalCommandPeriod() {
        XCTAssertTrue(GlobalKeyboardShortcutsCoordinator.shouldForwardNativeCancel(stopShortcut: .init(.period, modifiers: .command)))
        XCTAssertFalse(GlobalKeyboardShortcutsCoordinator.shouldForwardNativeCancel(stopShortcut: .init(.period, modifiers: [.command, .shift])))
        XCTAssertFalse(GlobalKeyboardShortcutsCoordinator.shouldForwardNativeCancel(stopShortcut: nil))
    }

    func testExistingMenuDefaultsArePreservedAndNewDefaultsDoNotCollide() {
        XCTAssertEqual(KeyboardShortcuts.Name.newWorkspaceWindow.defaultShortcut, .init(.n, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.showAppSettings.defaultShortcut, .init(.comma, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.closeAppWindow.defaultShortcut, .init(.w, modifiers: [.command, .shift]))
        XCTAssertEqual(KeyboardShortcuts.Name.checkForUpdates.defaultShortcut, .init(.u, modifiers: [.command, .option]))
        XCTAssertEqual(KeyboardShortcuts.Name.cmdS.defaultShortcut, .init(.s, modifiers: .command))
        XCTAssertEqual(KeyboardShortcuts.Name.cmdShiftS.rawValue, "cmdShiftS3")
        XCTAssertEqual(KeyboardShortcuts.Name.agentNewChat.defaultShortcut, .init(.n, modifiers: [.command, .option]))
        XCTAssertEqual(KeyboardShortcuts.Name.newComposeTab.defaultShortcut, .init(.t, modifiers: .command))
        XCTAssertNil(KeyboardShortcuts.Name.deleteAgentSession.defaultShortcut)
        let defaults = KeyboardShortcutCatalog.sections.flatMap(\.bindings).compactMap(\.name.defaultShortcut)
        XCTAssertEqual(Set(defaults).count, defaults.count)
    }

    func testRemapClearAndRestoreAreReflectedInDisplayWithoutReservingMenuKeys() {
        let name = KeyboardShortcuts.Name.newWorkspaceWindow
        let original = KeyboardShortcuts.getShortcut(for: name)
        defer {
            KeyboardShortcuts.setShortcut(original, for: name)
            GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.refresh()
        }
        let remapped = KeyboardShortcuts.Shortcut(.n, modifiers: [.command, .control])
        KeyboardShortcuts.setShortcut(remapped, for: name)
        GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.refresh()
        XCTAssertEqual(GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.title("New Window", for: name), "New Window    \(remapped.description)")
        KeyboardShortcuts.setShortcut(nil, for: name)
        GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.refresh()
        XCTAssertEqual(GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.title("New Window", for: name), "New Window")
        KeyboardShortcuts.reset(name)
        GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay.refresh()
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: name), name.defaultShortcut)
    }

    func testNewComposerReturnDefaultsYieldToSavedKeypadBindings() {
        let assigned = KeyboardShortcuts.Name("existing-return-\(UUID())")
        let raw = "new-return-\(UUID())"
        defer {
            KeyboardShortcuts.setShortcut(nil, for: assigned)
            KeyboardShortcuts.setShortcut(nil, for: .init(raw))
        }
        let recorded = KeyboardShortcuts.Shortcut(carbonKeyCode: kVK_ANSI_KeypadEnter, carbonModifiers: cmdKey | shiftKey)
        KeyboardShortcuts.setShortcut(recorded, for: assigned)
        XCTAssertTrue(LocalKeyboardShortcut.sameBinding(recorded, .init(.return, modifiers: [.command, .shift])))
        let added = KeyboardShortcuts.Name.sessionAction(raw, default: .init(.return, modifiers: [.command, .shift]))
        XCTAssertNil(KeyboardShortcuts.getShortcut(for: added))
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: assigned), recorded)
        XCTAssertFalse(LocalKeyboardShortcut.sameBinding(recorded, .init(.return, modifiers: .command)))
    }

    func testNewDefaultsYieldToSavedCustomAssignmentsAndPreserveExplicitClears() {
        let existing = KeyboardShortcuts.Name("shortcut-test-existing-\(UUID())")
        let raw = "shortcut-test-new-\(UUID())"
        let shortcut = KeyboardShortcuts.Shortcut(.p, modifiers: [.command, .shift, .control])
        defer {
            KeyboardShortcuts.setShortcut(nil, for: existing)
            KeyboardShortcuts.setShortcut(nil, for: .init(raw))
            UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_" + existing.rawValue)
            UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_" + raw)
        }
        KeyboardShortcuts.setShortcut(shortcut, for: existing)
        let added = KeyboardShortcuts.Name.sessionAction(raw, default: shortcut)
        XCTAssertNil(KeyboardShortcuts.getShortcut(for: added))
        XCTAssertEqual(added.defaultShortcut, shortcut)
        KeyboardShortcuts.setShortcut(nil, for: existing)
        let recreated = KeyboardShortcuts.Name.sessionAction(raw, default: shortcut)
        XCTAssertNil(KeyboardShortcuts.getShortcut(for: recreated), "An explicitly cleared assignment must remain cleared")
        KeyboardShortcuts.reset(recreated)
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: recreated), shortcut)
    }

    func testDisplayRefreshesAutomaticallyAfterBindingChange() async {
        let name = KeyboardShortcuts.Name.newWorkspaceWindow
        let original = KeyboardShortcuts.getShortcut(for: name)
        let display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay
        let preferred = KeyboardShortcuts.Shortcut(.n, modifiers: [.command, .control, .shift])
        let shortcut = original == preferred ? KeyboardShortcuts.Shortcut(.n, modifiers: [.command, .control]) : preferred
        display.refresh()
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = display.labels[name]
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let changed = expectation(description: "Binding display refreshed from defaults notification")
        var fulfilled = false
        let observation = display.observeChanges {
            guard !fulfilled, display.labels[name] == shortcut.description else { return }
            fulfilled = true
            changed.fulfill()
        }
        defer {
            observation.cancel()
            KeyboardShortcuts.setShortcut(original, for: name)
            display.refresh()
        }
        display.refresh()
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        KeyboardShortcuts.setShortcut(shortcut, for: name)
        await fulfillment(of: [changed], timeout: 3)
        XCTAssertEqual(invalidations.withLock { $0 }, 1)
        XCTAssertEqual(display.labels[name], shortcut.description)
    }

    func testAutomaticCloseAdapterOnlyRemovesStandardCloseEquivalent() {
        let menu = NSMenu()
        let close = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        close.keyEquivalentModifierMask = .command
        let unrelated = NSMenuItem(title: "Other", action: #selector(NSApplication.hide(_:)), keyEquivalent: "w")
        unrelated.keyEquivalentModifierMask = .command
        menu.addItem(close)
        menu.addItem(unrelated)
        ManagedCloseMenuShortcut.removeAutomaticCloseEquivalent(in: menu)
        XCTAssertEqual(close.keyEquivalent, "")
        XCTAssertEqual(close.title, "Close")
        XCTAssertEqual(close.action, #selector(NSWindow.performClose(_:)))
        XCTAssertEqual(unrelated.keyEquivalent, "w")
        // Also reconcile a replacement created by SwiftUI after the first pass.
        let rebuilt = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        rebuilt.keyEquivalentModifierMask = .command
        menu.addItem(rebuilt)
        ManagedCloseMenuShortcut.removeAutomaticCloseEquivalent(in: menu)
        XCTAssertEqual(rebuilt.keyEquivalent, "")
    }

    func testSessionShortcutsForwardExactCapturedTargetsAndRequireCopyIDCapture() {
        let sessionID = UUID()
        let target = AgentChatOptionsMenuTarget(windowID: 7, workspaceID: UUID(), tabID: UUID(), agentSessionID: sessionID, tabName: "Captured")
        let capture = AgentSessionCopyIDTarget(windowID: target.windowID, workspaceID: target.workspaceID, tabID: target.tabID, sessionID: sessionID, persistentBindingGeneration: UUID(), bindingTransitionGeneration: 4)
        var calls: [String] = []
        let record: (String, AgentChatOptionsMenuTarget) -> Void = { action, received in
            XCTAssertEqual(received, target)
            calls.append(action)
        }
        let actions = AgentChatOptionsMenuActions(
            togglePin: { record("pin", $0) },
            rename: { record("rename", $0) },
            stash: { record("stash", $0) },
            copyHandoffPrompt: { record("handoff", $0) },
            copySessionID: { XCTAssertEqual($0, capture)
                calls.append("id")
            },
            delete: { record("delete", $0) }
        )
        let snapshot = AgentChatOptionsMenuSnapshot(target: target, isPinned: false, copySessionIDTarget: capture)
        for action in AgentChatShortcutAction.allCases {
            action.perform(snapshot: snapshot, actions: actions)
        }
        XCTAssertEqual(calls, ["pin", "rename", "stash", "handoff", "id", "delete"])
        AgentChatShortcutAction.copySessionID.perform(snapshot: .init(target: target, isPinned: false), actions: actions)
        XCTAssertEqual(calls.count, 6)
    }

    func testSessionMenuKeepsPlainTitlesAndShowsCurrentBindingAsNativeKeyEquivalent() {
        let originalPin = KeyboardShortcuts.getShortcut(for: .pinAgentSession)
        let originalDelete = KeyboardShortcuts.getShortcut(for: .deleteAgentSession)
        defer {
            KeyboardShortcuts.setShortcut(originalPin, for: .pinAgentSession)
            KeyboardShortcuts.setShortcut(originalDelete, for: .deleteAgentSession)
        }
        let remapped = KeyboardShortcuts.Shortcut(.p, modifiers: [.command, .control])
        KeyboardShortcuts.setShortcut(remapped, for: .pinAgentSession)
        KeyboardShortcuts.setShortcut(nil, for: .deleteAgentSession)
        let target = AgentChatOptionsMenuTarget(windowID: 7, workspaceID: UUID(), tabID: UUID(), agentSessionID: UUID(), tabName: "Captured")
        let noop: (AgentChatOptionsMenuTarget) -> Void = { _ in }
        let menu = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: .init(target: target, isPinned: false),
            actions: .init(togglePin: noop, rename: noop, stash: noop, copyHandoffPrompt: noop, copySessionID: { _ in }, delete: noop)
        )

        // Titles stay the plain action names; the binding lives only in the key equivalent.
        XCTAssertEqual(menu.items.map(\.title), ["Pin", "Rename", "Stash", "Handoff", "", "Delete"])
        XCTAssertTrue(menu.items.allSatisfy { $0.attributedTitle == nil })
        XCTAssertEqual(menu.items[0].keyEquivalent, remapped.nsMenuItemKeyEquivalent)
        XCTAssertEqual(menu.items[0].keyEquivalentModifierMask, [.command, .control])
        // An unassigned action shows no key equivalent.
        XCTAssertEqual(menu.items[5].keyEquivalent, "")
        XCTAssertEqual(menu.items[5].keyEquivalentModifierMask, [])
    }
}
