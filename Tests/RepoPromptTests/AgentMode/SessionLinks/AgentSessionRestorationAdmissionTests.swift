import Combine
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

/// A workspace carrier is not proof that its session payload was ever saved. Exercise the real
/// creation, file writer, workspace persistence, reload and admission owners together.
@MainActor
final class AgentSessionRestorationAdmissionTests: XCTestCase {
    func testUntouchedForegroundSessionWritesEmptyPayloadAndReopensAuthoritatively() async throws {
        let fixture = try await makeFixture()
        let creationResult = await fixture.vm.createAndActivateSessionTab()
        let createdTabID = try XCTUnwrap(creationResult)
        let created = try XCTUnwrap(fixture.vm.sessions[createdTabID])
        let sessionID = try XCTUnwrap(created.activeAgentSessionID)
        let payloadURL = sessionFile(root: fixture.root, sessionID: sessionID)
        let payload = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: payloadURL))
        XCTAssertEqual(payload.id, sessionID)
        XCTAssertEqual(payload.composeTabID, createdTabID)
        XCTAssertEqual(payload.workspaceID, fixture.workspaceID)
        XCTAssertTrue(payload.toLiveItems().isEmpty)
        XCTAssertTrue(created.qualifiedRestorationReadiness.isAuthoritative)

        let reopened = try await reopen(fixture)
        let restored = await reopened.vm.ensureSessionReady(tabID: createdTabID)
        XCTAssertEqual(restored.activeAgentSessionID, sessionID)
        XCTAssertTrue(restored.items.isEmpty)
        guard case .authoritative(_, .persistedPayloadApplied) = restored.qualifiedRestorationReadiness else {
            return XCTFail("The new runtime must earn authority from the saved payload")
        }
        XCTAssertNil(restored.restorationAdmissionFailureMessage)
        let route = try await reopened.vm.activateRoutedAgentSession(
            tabID: createdTabID, sessionID: sessionID,
            workspace: XCTUnwrap(reopened.manager.activeWorkspace)
        )
        XCTAssertEqual(route, .ready)
        XCTAssertTrue(reopened.providerRequests.events.isEmpty, "Opening an empty session must not start a provider")
    }

    func testReadOnlySubscriptionSessionsReopenWithoutAnUnsavableMigration() async throws {
        let pinned = AgentSessionSubscriptionBinding.pinned(
            profileID: .init(backend: .codex, uuid: UUID()), identityEpoch: UUID()
        )
        for unsupportedEnvelope in [false, true] {
            let root = try makeRoot()
            let tabID = UUID(), sessionID = UUID()
            let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
            let saved = AgentSession(
                id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "Read-only history",
                agentKind: AgentProviderKind.codexExec.rawValue, subscriptionAccountBinding: pinned,
                autoEditEnabled: false,
                selfCompactState: .init(latest: .malformedRecovery(at: Date(timeIntervalSince1970: 1)))
            )
            var bytes = try JSONEncoder().encode(saved)
            if unsupportedEnvelope {
                var document = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                document["subscriptionAccountBinding"] = ["version": 99, "kind": "detached"]
                bytes = try JSONSerialization.data(withJSONObject: document)
            }
            let url = sessionFile(root: root, sessionID: sessionID)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            let fixture = try await makeFixture(root: root, workspace: workspace)
            fixture.vm.test_setSuppressesAgentSessionPersistence(false)

            let restored = await fixture.vm.ensureSessionReady(tabID: tabID)
            XCTAssertTrue(restored.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertEqual(restored.subscriptionAccountBinding, unsupportedEnvelope ? .unreadable : pinned)
            XCTAssertEqual(restored.operationAdmissionFailureMessage, AgentSessionSubscriptionBinding.notRunnableMessage)
            XCTAssertEqual(restored.selfCompactState, saved.selfCompactState)
            XCTAssertNil(restored.lastUserMessageAt)
            XCTAssertFalse(restored.hasReconciledPersistedCodexCommandStatus)

            let permissions = fixture.vm.interactionRuntime
            XCTAssertNil(permissions.setAutoEditEnabled(true, for: restored))
            permissions.applyApprovalSnapshot(
                .init(scope: permissions.approvalScope(for: restored), autoEditEnabled: true, pendingReview: nil),
                to: restored
            )
            XCTAssertFalse(restored.autoEditEnabled)
            let originalTitle = fixture.manager.composeTab(with: tabID)?.name
            fixture.vm.renameSession(tabID: tabID, to: "Unwritable title")
            XCTAssertEqual(fixture.manager.composeTab(with: tabID)?.name, originalTitle)
            XCTAssertFalse(restored.isDirty)
            XCTAssertNil(restored.saveDebounceTask)

            let removal = await fixture.vm.preflightComposeTabsRemoval([tabID], reason: .close, workspaceID: workspace.id)
            XCTAssertEqual(removal, .proceed)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testSavedSessionLatchedByOldCompactionCanSwitchProviderOnReopen() async throws {
        let settledAt = Date(timeIntervalSince1970: 1_762_100_000)
        typealias Refresh = (kinds: [AgentChatItemKind], state: AgentSessionRunState)
        let failed: Refresh = ([.user, .error], .failed)
        let histories: [(name: String, since: [Refresh], answeredSince: Bool)] = [
            ("no later turn", [], false),
            ("answered", [([.user, .assistant], .completed)], true),
            ("answered, failed compact", [([.user, .assistant], .completed), ([], .running), ([.error], .failed)], true),
            ("stopped, successful compact", [([.user, .assistant], .cancelled), ([], .running), ([], .completed)], false),
            ("answered, notice, then a failed send", [([.user, .assistant], .completed), ([.system], .completed), failed], true),
            ("stopped mid-reply, then a failed send", [([.user, .assistant], .cancelled), failed], false)
        ]
        for history in histories {
            let root = try makeRoot()
            let tabID = UUID(), sessionID = UUID()
            let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
            var items = [
                AgentChatItem(timestamp: settledAt.addingTimeInterval(-100), kind: .user, text: "Question", sequenceIndex: 0),
                AgentChatItem(timestamp: settledAt.addingTimeInterval(-99), kind: .assistant, text: "Answer", sequenceIndex: 1)
            ]
            var transcript = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
            for refresh in history.since {
                for kind in refresh.kinds {
                    items.append(.init(
                        timestamp: settledAt.addingTimeInterval(Double(items.count)), kind: kind, text: "Row \(items.count)", sequenceIndex: items.count
                    ))
                }
                transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                    existingTranscript: transcript, workingItems: items, terminalState: refresh.state
                )
            }
            let attempt = AgentSelfCompactAttempt(idempotencyKey: "interrupted", note: "Continue the task.", phase: .parked)
            let saved = AgentSession(
                id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "Latched",
                transcript: transcript, agentKind: AgentProviderKind.claudeCode.rawValue,
                lastRunState: (history.since.last?.state ?? .completed).rawValue, autoEditEnabled: false,
                selfCompactState: .init(latest: .recoveryRequired(from: attempt, at: settledAt))
            )
            let url = sessionFile(root: root, sessionID: sessionID)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: url)

            let fixture = try await makeFixture(root: root, workspace: workspace)
            let restored = await fixture.vm.ensureSessionReady(tabID: tabID)
            XCTAssertTrue(restored.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertEqual(
                fixture.vm.providerSwitchTransitionAdmission(restored),
                history.answeredSince ? .clear : .hard(AgentSessionLinkSendBlocker.pendingSelfCompact.rawValue),
                history.name
            )
            XCTAssertEqual(restored.selfCompactState, saved.selfCompactState, "Reopening must keep the recovery record")
            XCTAssertTrue(fixture.providerRequests.events.isEmpty, "Unblocking must not need a new turn")
        }
    }

    func testRebindPreparationRejectsReacquiredBoundAndUnboundMembers() async throws {
        for loss in ["none", "boundSuccess", "unboundTarget", "boundTarget", "source"] {
            let fixture = try await makeFixture()
            let originalTabID = try XCTUnwrap(fixture.manager.activeWorkspace?.activeComposeTabID)
            let sourceTab = await fixture.vm.createAndActivateSessionTab()
            let source = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(sourceTab)])
            let sourceID = try XCTUnwrap(source.activeAgentSessionID)
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                workspaceID: fixture.workspaceID, sessionID: sourceID
            ) else { return XCTFail("Fixture must have an exclusive source writer") }
            let target: AgentTabSession
            if loss == "boundTarget" || loss == "boundSuccess" {
                let targetTab = await fixture.vm.createAndActivateSessionTab()
                target = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(targetTab)])
            } else {
                target = fixture.vm.session(for: originalTabID)
                XCTAssertNil(target.activeAgentSessionID)
            }
            let targetBinding = target.persistentSessionBindingIdentity
            let sourceBinding = source.persistentSessionBindingIdentity
            let bytes = try Data(contentsOf: sessionFile(root: fixture.root, sessionID: sourceID))
            let gate = TestReleaseFence(name: "binding ownership checks \(loss)")
            fixture.vm.test_afterRebindOwnershipChecks = { await gate.enterAndWait() }
            let rebind = Task { @MainActor in
                try await fixture.vm.test_rebindPersistentSession(sourceID, to: target)
            }
            defer { gate.release()
                fixture.vm.test_afterRebindOwnershipChecks = nil
            }
            guard await gate.waitUntilEntered() else { return XCTFail("Rebind never reached the ownership barrier: \(loss)") }
            XCTAssertTrue(source.bindingTransitionInProgress)
            XCTAssertTrue(target.bindingTransitionInProgress)
            let oldTarget = try XCTUnwrap(writer.scope.membership(of: target))
            let oldSource = try XCTUnwrap(writer.scope.membership(of: source))
            let succeeds = loss == "none" || loss == "boundSuccess"
            if !succeeds {
                let victim = loss == "source" ? source : target
                let members = writer.scope.sessions
                writer.scope.replaceSessions(members.filter { $0.key != victim.tabID })
                writer.scope.replaceSessions(members)
                XCTAssertEqual(victim.persistentSessionBindingIdentity, loss == "source" ? sourceBinding : targetBinding)
                XCTAssertFalse((loss == "source" ? oldSource : oldTarget).isCurrent)
            }
            gate.release()
            do {
                let binding = try await rebind.value
                XCTAssertTrue(succeeds, "A stale preparer cannot install a binding")
                XCTAssertEqual(binding.sessionID, sourceID)
                XCTAssertEqual(target.activeAgentSessionID, sourceID)
                XCTAssertNil(source.activeAgentSessionID)
                XCTAssertEqual(fixture.manager.activeAgentSessionID(forTabID: target.tabID), sourceID)
                XCTAssertNil(fixture.manager.activeAgentSessionID(forTabID: source.tabID))
            } catch {
                XCTAssertFalse(succeeds)
                XCTAssertEqual(error as? AgentModeViewModel.PersistentBindingMutationError, .staleTransition)
                XCTAssertEqual(source.persistentSessionBindingIdentity, sourceBinding)
                XCTAssertEqual(target.persistentSessionBindingIdentity, targetBinding)
                XCTAssertEqual(fixture.manager.activeAgentSessionID(forTabID: source.tabID), sourceID)
                XCTAssertEqual(fixture.manager.activeAgentSessionID(forTabID: target.tabID), targetBinding?.sessionID)
                XCTAssertEqual(
                    source.qualifiedRestorationReadiness.isAuthoritative,
                    loss != "source",
                    "Only the unchanged source may regain its pre-transition proof"
                )
            }
            fixture.vm.test_afterRebindOwnershipChecks = nil
            XCTAssertFalse(source.bindingTransitionInProgress, "The original preparation must release its generation latch")
            XCTAssertFalse(target.bindingTransitionInProgress)
            XCTAssertEqual(try Data(contentsOf: sessionFile(root: fixture.root, sessionID: sourceID)), bytes)
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testSupersededVisitCannotCommitRebindAfterWorktreeRelease() async throws {
        let fixture = try await makeFixture()
        let sourceTab = await fixture.vm.createAndActivateSessionTab()
        let targetTab = await fixture.vm.createAndActivateSessionTab()
        let source = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(sourceTab)])
        let target = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(targetTab)])
        let sourceBinding = try XCTUnwrap(source.persistentSessionBindingIdentity)
        let targetBinding = try XCTUnwrap(target.persistentSessionBindingIdentity)
        let windowManager = WindowStatesManager.makeForTesting(windowSessionFileURL: fixture.root.appendingPathComponent("windows.json"))
        defer { withExtendedLifetime(windowManager) {} }
        let registry = windowManager.sessionLinkHost
        fixture.vm.preparedSessionRuntimes = registry
        let intent = try XCTUnwrap(registry.beginRuntimeVisitIntent(sourceBinding.sessionID))
        let gate = TestReleaseFence(name: "rebind worktree release")
        fixture.vm.test_afterRebindWorktreeRelease = { await gate.enterAndWait() }
        let rebind = Task { @MainActor in
            try await fixture.vm.test_rebindPersistentSession(sourceBinding.sessionID, to: target, visitIntent: intent)
        }
        defer {
            gate.release()
            fixture.vm.test_afterRebindWorktreeRelease = nil
        }
        guard await gate.waitUntilEntered() else { return XCTFail("Rebind never reached the worktree release barrier") }
        XCTAssertEqual(source.persistentSessionBindingIdentity, sourceBinding)
        XCTAssertEqual(target.persistentSessionBindingIdentity, targetBinding)

        let newerIntent = try XCTUnwrap(registry.beginRuntimeVisitIntent(sourceBinding.sessionID))
        XCTAssertNotEqual(newerIntent, intent)
        gate.release()
        do {
            _ = try await rebind.value
            XCTFail("A superseded visit must leave both bindings intact")
        } catch {
            XCTAssertEqual(error as? AgentModeViewModel.PersistentBindingMutationError, .staleTransition)
        }
        XCTAssertEqual(source.persistentSessionBindingIdentity, sourceBinding)
        XCTAssertEqual(target.persistentSessionBindingIdentity, targetBinding)
        XCTAssertEqual(fixture.manager.activeAgentSessionID(forTabID: source.tabID), sourceBinding.sessionID)
        XCTAssertEqual(fixture.manager.activeAgentSessionID(forTabID: target.tabID), targetBinding.sessionID)
        XCTAssertTrue(source.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(source.bindingTransitionInProgress)
        XCTAssertFalse(target.bindingTransitionInProgress)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testHydrationReadCannotSettleAReacquiredSameObjectWriter() async throws {
        for outcome in ["payload", "missing", "error", "revision"] {
            let fixture = try await makeFixture()
            let created = await fixture.vm.createAndActivateSessionTab()
            let tabID = try XCTUnwrap(created)
            let session = try XCTUnwrap(fixture.vm.sessions[tabID])
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                workspaceID: fixture.workspaceID, sessionID: sessionID
            ) else { return XCTFail("Fixture must own its canonical writer") }
            let scope = writer.scope
            let bytes = try Data(contentsOf: sessionFile(root: fixture.root, sessionID: sessionID))
            if outcome == "missing" { try FileManager.default.removeItem(at: sessionFile(root: fixture.root, sessionID: sessionID)) }
            let generation = session.beginPersistentBindingTransition()
            session.finishPersistentBindingTransition(generation: generation)
            session.hasLoadedPersistedState = false
            let gate = TestReleaseFence(name: "hydration before reacquisition \(outcome)")
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                guard id == sessionID else { return }
                await gate.enterAndWait()
                if outcome == "error" { throw CocoaError(.fileReadCorruptFile) }
            }
            addTeardownBlock { await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil) }
            let loading = Task { @MainActor in await fixture.vm.ensureSessionReady(tabID: tabID) }
            defer { gate.release() }
            guard await gate.waitUntilEntered() else { return }
            let transition = session.persistentBindingTransitionToken()
            scope.replaceSessions([:])
            scope.replaceSessions([tabID: session])
            XCTAssertTrue(transition.matches(session))
            if outcome == "revision" {
                session.setItemsSilently([.init(kind: .user, text: "Successor local input", sequenceIndex: 0)], reason: .persistedSessionHydration)
            }
            let items = session.items
            gate.release()
            _ = await loading.value
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
            XCTAssertEqual(session.items, items, outcome)
            XCTAssertFalse(session.hasLoadedPersistedState, outcome)
            guard case .pending = session.qualifiedRestorationReadiness else { return XCTFail("Old \(outcome) read must not publish a proof") }
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
            // Local input is retained without authorizing a new read over it. Deciding whether
            // a later new load may replace that projection is a separate admission policy.
            if outcome == "revision" {
                XCTAssertEqual(session.items.map(\.text), ["Successor local input"])
                continue
            }
            // An ordinary successor load can still earn its own proof; stale-drop is not a
            // cancelled saved outcome that permanently disables automatic hydration.
            if outcome == "missing" { try bytes.write(to: sessionFile(root: fixture.root, sessionID: sessionID)) }
            _ = await fixture.vm.ensureSessionReady(tabID: tabID)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative, outcome)
        }
    }

    func testAskUserWrapperKeepsOriginalWriterAcrossHydrationReadiness() async throws {
        for change in ["none", "reacquire", "replacement", "binding"] {
            let fixture = try await makeFixture()
            let created = await fixture.vm.createAndActivateSessionTab()
            let tabID = try XCTUnwrap(created)
            let session = try XCTUnwrap(fixture.vm.sessions[tabID])
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                workspaceID: fixture.workspaceID, sessionID: sessionID
            ) else { return XCTFail("Fixture must own its canonical writer") }
            let generation = session.beginPersistentBindingTransition()
            session.finishPersistentBindingTransition(generation: generation)
            session.hasLoadedPersistedState = false
            let gate = TestReleaseFence(name: "askUser readiness \(change)")
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                if id == sessionID { await gate.enterAndWait() }
            }
            let interaction = AgentAskUserInteraction(title: "Original writer", timeoutSeconds: 60, questions: [
                AgentAskUserQuestion(id: "answer", question: "Which files?", options: [], allowsMultiple: false, allowsCustom: true)
            ])
            let completed = expectation(description: "question wrapper completed \(change)")
            var result: Result<AgentAskUserResponse, Error>?
            let asking = Task {
                do { result = try await .success(fixture.vm.askUser(tabID: tabID, interaction: interaction)) }
                catch { result = .failure(error) }
                completed.fulfill()
            }
            addTeardownBlock {
                gate.release()
                asking.cancel()
                await asking.value
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
            }
            guard await gate.waitUntilEntered() else { return XCTFail("The real question wrapper must reach hydration: \(change)") }
            let members = writer.scope.sessions
            switch change {
            case "reacquire":
                writer.scope.replaceSessions(members.filter { $0.key != tabID })
                writer.scope.replaceSessions(members)
            case "replacement":
                let successor = AgentTabSession(tabID: tabID)
                successor.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: fixture.workspaceID))
                writer.scope.replaceSessions(members.merging([tabID: successor]) { _, new in new })
            case "binding":
                session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: UUID(), workspaceID: fixture.workspaceID))
            default: break
            }
            gate.release()
            if change == "none" {
                try await AsyncTestWait.waitUntil("question installed after real hydration") {
                    await MainActor.run { session.pendingAskUser?.interaction.id == interaction.id }
                }
                XCTAssertTrue(session.hasLoadedPersistedState)
                XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertTrue(fixture.vm.notificationSkipAskUser(tabID: tabID, interactionID: interaction.id))
            }
            await fulfillment(of: [completed], timeout: 5)
            switch try XCTUnwrap(result) {
            case let .success(response):
                XCTAssertEqual(change, "none", "A stale readiness continuation must never ask on a successor")
                XCTAssertTrue(response.skipped)
            case let .failure(error):
                XCTAssertNotEqual(change, "none")
                guard case let MCPError.invalidParams(message) = error else {
                    return XCTFail("Unexpected readiness refusal: \(error)")
                }
                // Reacquisition drops the old hydration proof, so this case exercises the
                // wrapper's readiness refusal; replacement/rebind exercise its identity guard.
                XCTAssertEqual(
                    message,
                    change == "reacquire"
                        ? "Wait for this session to finish loading."
                        : "The Agent session changed while preparing its question."
                )
            }
            XCTAssertNil(session.pendingAskUser)
            XCTAssertNil(session.askUserContinuation)
            XCTAssertNil(fixture.vm.sessions[tabID]?.pendingAskUser)
            XCTAssertNil(fixture.vm.sessions[tabID]?.askUserContinuation)
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
        }
    }

    func testRuntimeHydrationCommitKeepsProviderOrderWithoutRequiringAPresenter() async throws {
        for change in ["none", "detached", "sortReacquire", "restoredReacquire"] {
            let fixture = try await makeFixture()
            let created = await fixture.vm.createAndActivateSessionTab()
            let session = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(created)])
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                workspaceID: fixture.workspaceID, sessionID: sessionID
            ) else { return XCTFail("Fixture must own its canonical writer") }
            let request = try AgentSessionHydrationRequest(
                workspace: XCTUnwrap(fixture.manager.activeWorkspace), tabID: session.tabID,
                sessionID: sessionID, resolvedDisplayName: "Commit hydration",
                hasPendingQuestionUI: false, transcriptViewportState: .liveBottom,
                isCompressedHistoryRevealed: false, initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
            )
            let prepared = try await fixture.writer.preparePersistedHydration(request)
            let source = try XCTUnwrap(prepared)
            let payload = AgentSessionHydrationPayload(
                sourceWorkspaceID: source.sourceWorkspaceID, sessionID: source.sessionID,
                persistedSession: source.persistedSession, canonicalLiveItems: source.canonicalLiveItems,
                transcript: source.transcript, builtPresentation: source.builtPresentation,
                canReusePreparedTranscript: source.canReusePreparedTranscript,
                preparedWithPendingQuestionUI: source.preparedWithPendingQuestionUI,
                normalizedRunState: source.normalizedRunState, normalizedSelection: source.normalizedSelection,
                lastUserMessageAt: source.lastUserMessageAt, restoredIndexEntry: source.restoredIndexEntry,
                needsReloadMigrationSave: true
            )
            let generation = session.beginPersistentBindingTransition()
            session.finishPersistentBindingTransition(generation: generation)
            session.hasLoadedPersistedState = false
            session.hasReconciledPersistedCodexCommandStatus = false
            let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
                session, in: writer.scope, transition: session.persistentBindingTransitionToken()
            ))
            _ = fixture.vm.attachmentRuntime
            fixture.vm.test_setSuppressesAgentSessionPersistence(false)
            let saves = session.saveRequestGeneration
            var events: [String] = []
            let attachment = writer.scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
                hydration: { observed, event in
                    XCTAssertTrue(observed === session)
                    XCTAssertFalse(session.hasLoadedPersistedState)
                    XCTAssertFalse(session.qualifiedRestorationReadiness.isAuthoritative)
                    switch event {
                    case .sortDate:
                        events.append("sort")
                        XCTAssertFalse(session.hasReconciledPersistedCodexCommandStatus)
                    case let .restored(entry):
                        events.append("restored")
                        XCTAssertEqual(entry.id, sessionID)
                        XCTAssertTrue(session.hasReconciledPersistedCodexCommandStatus)
                    }
                    if change == "sortReacquire" || (change == "restoredReacquire" && events.last == "restored") {
                        writer.scope.replaceSessions([:])
                        writer.scope.replaceSessions([session.tabID: session])
                    }
                }
            ))
            if change == "detached" { writer.scope.presentation.detach(attachment) }
            let committed = AgentSessionHydrationRuntime.commit(
                payload, attempt: attempt,
                selection: .init(agent: .codexExec, modelRaw: session.selectedModelRaw, explicitReasoningEffortRaw: nil),
                codexPolicy: fixture.vm.codexCoordinator.selectionPolicy(forModelRaw: session.selectedModelRaw, includeGlobalFallback: true),
                indexedPlacement: nil, codex: fixture.vm.codexCoordinator, claude: fixture.vm.claudeCoordinator
            )
            let expectedCommit = change == "none" || change == "detached"
            XCTAssertEqual(committed, expectedCommit, change)
            XCTAssertEqual(session.hasLoadedPersistedState, expectedCommit, change)
            XCTAssertEqual(session.qualifiedRestorationReadiness.isAuthoritative, expectedCommit, change)
            XCTAssertEqual(session.saveRequestGeneration, saves + (expectedCommit ? 1 : 0), change)
            XCTAssertEqual(session.hasReconciledPersistedCodexCommandStatus, change != "sortReacquire", change)
            XCTAssertEqual(events, change == "detached" ? [] : change == "sortReacquire" ? ["sort"] : ["sort", "restored"], change)
            // Even an empty payload advances the source revision. The removed AutoEdit task's
            // pre-apply transition could never pass its first guard after this application.
            XCTAssertGreaterThan(session.sourceItemsRevision, attempt.transition.sourceItemsRevision)
            XCTAssertFalse(attempt.transition.matches(session))
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
            session.saveDebounceTask?.cancel()
            writer.scope.presentation.detach(attachment)
        }
    }

    func testVMHydrationProjectsRestoredIndexSortDateAndCurrentModel() async throws {
        let fixture = try await makeFixture()
        let created = await fixture.vm.createAndActivateSessionTab()
        let session = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(created)])
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
        let request = AgentSessionHydrationRequest(
            workspace: workspace, tabID: session.tabID, sessionID: sessionID,
            resolvedDisplayName: fixture.vm.resolvedSessionDisplayName(for: session.tabID),
            hasPendingQuestionUI: false, transcriptViewportState: .liveBottom,
            isCompressedHistoryRevealed: false, initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )
        let prepared = try await fixture.writer.preparePersistedHydration(request)
        let payload = try XCTUnwrap(prepared)
        var stale = payload.restoredIndexEntry
        stale.name = "Stale projection"
        stale.lastUserMessageAt = Date(timeIntervalSince1970: 1)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: fixture.workspaceID, activationEpoch: 1)
        fixture.vm.test_installSessionIndexSnapshot([sessionID: stale], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        fixture.vm.test_setCurrentTabIDOverride(session.tabID)
        fixture.vm.applyCodexSelectionToBindings(modelRaw: "stale-display-only", reasoningEffortRaw: nil)
        fixture.vm.test_setSuppressesAgentSessionPersistence(false)
        XCTAssertEqual(fixture.vm.test_ownerValidatedSessionIndex[sessionID], stale)
        XCTAssertEqual(fixture.vm.sessionListSortDates[session.tabID], stale.lastUserMessageAt)
        let generation = session.beginPersistentBindingTransition()
        session.finishPersistentBindingTransition(generation: generation)
        session.hasLoadedPersistedState = false
        // Keep the real VM sink installed. A replaced or absent hydration handler would leave
        // the stale index/date in place even though the runtime payload earns readiness.
        _ = await fixture.vm.ensureSessionReady(tabID: session.tabID)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertEqual(fixture.vm.test_ownerValidatedSessionIndex[sessionID], payload.restoredIndexEntry)
        XCTAssertEqual(fixture.vm.sessionListSortDates[session.tabID], payload.restoredIndexEntry.lastUserMessageAt)
        XCTAssertEqual(fixture.vm.selectedModelRaw, session.selectedModelRaw)
        XCTAssertEqual(fixture.vm.selectedReasoningEffortRaw, session.selectedReasoningEffortRaw)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testRuntimeHydrationReadClassifiesBeforeTerminalSettlement() async throws {
        for disk in ["payload", "missing", "error"] {
            for change in ["none", "revision", "cancel", "revisionCancel", "reacquire", "reacquireRevision"] {
                let fixture = try await makeFixture()
                let created = await fixture.vm.createAndActivateSessionTab()
                let session = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(created)])
                let sessionID = try XCTUnwrap(session.activeAgentSessionID)
                guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                    workspaceID: fixture.workspaceID, sessionID: sessionID
                ) else { return XCTFail("Fixture must own its writer") }
                let generation = session.beginPersistentBindingTransition()
                session.finishPersistentBindingTransition(generation: generation)
                session.hasLoadedPersistedState = false
                let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
                    session, in: writer.scope, transition: session.persistentBindingTransitionToken()
                ))
                let request = try AgentSessionHydrationRequest(
                    workspace: XCTUnwrap(fixture.manager.activeWorkspace), tabID: session.tabID,
                    sessionID: sessionID, resolvedDisplayName: "Runtime hydration",
                    hasPendingQuestionUI: false, transcriptViewportState: .liveBottom,
                    isCompressedHistoryRevealed: false, initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
                )
                if disk == "missing" { try FileManager.default.removeItem(at: sessionFile(root: fixture.root, sessionID: sessionID)) }
                let gate = TestReleaseFence(name: "runtime read \(disk) \(change)")
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                    guard id == sessionID else { return }
                    await gate.enterAndWait()
                    if disk == "error" { throw CocoaError(.fileReadCorruptFile) }
                }
                addTeardownBlock { await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil) }
                let loading = Task { @MainActor in
                    await AgentSessionHydrationRuntime.read(request, attempt: attempt, dataService: .shared)
                }
                defer { gate.release() }
                guard await gate.waitUntilEntered() else { return }
                let drift = change == "revision" || change == "revisionCancel" || change == "reacquireRevision"
                let reacquired = change == "reacquire" || change == "reacquireRevision"
                if drift {
                    session.setItemsSilently([.init(kind: .user, text: "Local", sequenceIndex: 0)], reason: .persistedSessionHydration)
                }
                if reacquired {
                    writer.scope.replaceSessions([:])
                    writer.scope.replaceSessions([session.tabID: session])
                }
                if change == "cancel" || change == "revisionCancel" { loading.cancel() }
                gate.release()
                let outcome = await loading.value
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                let context = "\(disk) \(change)"
                let actual = switch outcome {
                case .payload: "payload"
                case .missing: "missing"
                case .failed: "error"
                case .cancelled: "cancel"
                case .sourceSuperseded: "superseded"
                case .localProjection: "local"
                case .obsolete: "obsolete"
                }
                let expected = reacquired ? "obsolete"
                    : drift ? (disk == "error" || change == "revisionCancel" ? "local" : "superseded")
                    : change == "cancel" ? "cancel" : disk
                XCTAssertEqual(actual, expected, context)
                XCTAssertFalse(session.hasLoadedPersistedState, "Reading alone grants no readiness: \(context)")
                guard case .pending = session.qualifiedRestorationReadiness else { return XCTFail(context) }
                if drift || reacquired {
                    XCTAssertFalse(AgentSessionHydrationRuntime.settleTerminal(attempt, reason: .missingPayload), context)
                    XCTAssertFalse(AgentSessionHydrationRuntime.settleTerminal(attempt, reason: .loadFailed), context)
                }
                if reacquired || !drift {
                    XCTAssertFalse(AgentSessionHydrationRuntime.settleTerminal(attempt, reason: .sourceRevisionSuperseded), context)
                }
                if actual == "superseded" {
                    XCTAssertTrue(AgentSessionHydrationRuntime.settleTerminal(attempt, reason: .sourceRevisionSuperseded), context)
                    XCTAssertEqual(session.items.map(\.text), ["Local"])
                    XCTAssertTrue(session.hasLoadedPersistedState)
                    guard case .terminal(_, .sourceRevisionSuperseded) = session.qualifiedRestorationReadiness else { return XCTFail(context) }
                } else if change == "none", disk != "payload" {
                    XCTAssertTrue(AgentSessionHydrationRuntime.settleTerminal(attempt, reason: disk == "missing" ? .missingPayload : .loadFailed), context)
                    XCTAssertTrue(session.hasLoadedPersistedState)
                }
                let readiness = session.qualifiedRestorationReadiness
                let loaded = session.hasLoadedPersistedState
                writer.scope.beginRetirement()
                for reason in [AgentSessionRestorationReadiness.Failure.missingPayload, .loadFailed, .sourceRevisionSuperseded] {
                    XCTAssertFalse(AgentSessionHydrationRuntime.settleTerminal(attempt, reason: reason), context)
                }
                XCTAssertEqual(session.qualifiedRestorationReadiness, readiness)
                XCTAssertEqual(session.hasLoadedPersistedState, loaded)
            }
        }
    }

    func testRuntimeHydrationRefusesMismatchedReadIdentityBeforeStorage() async throws {
        let fixture = try await makeFixture()
        let created = await fixture.vm.createAndActivateSessionTab()
        let session = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(created)])
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            workspaceID: fixture.workspaceID, sessionID: sessionID
        ) else { return XCTFail("Fixture must own its writer") }
        let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
            session, in: writer.scope, transition: session.persistentBindingTransitionToken()
        ))
        await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { _ in
            XCTFail("Mismatched identity must never reach storage preparation")
        }
        addTeardownBlock { await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil) }
        for mismatch in ["workspace", "session", "tab"] {
            let request = try AgentSessionHydrationRequest(
                workspace: mismatch == "workspace" ? makeWorkspace(root: fixture.root) : XCTUnwrap(fixture.manager.activeWorkspace),
                tabID: mismatch == "tab" ? UUID() : session.tabID,
                sessionID: mismatch == "session" ? UUID() : sessionID,
                resolvedDisplayName: "Refused read", hasPendingQuestionUI: false,
                transcriptViewportState: .liveBottom, isCompressedHistoryRevealed: false,
                initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
            )
            guard case .obsolete = await AgentSessionHydrationRuntime.read(request, attempt: attempt, dataService: .shared) else {
                return XCTFail("Mismatched \(mismatch) was admitted")
            }
        }
        await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
    }

    func testRejectedRoutePreservesOnlyTheSourceBindingsPreviouslyEarnedReadiness() async throws {
        for priorState in ["authoritative", "pending", "terminal"] {
            let fixture = try await makeFixture()
            let sourceTabID = await fixture.vm.createAndActivateSessionTab()
            let targetTabID = await fixture.vm.createAndActivateSessionTab()
            let source = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(sourceTabID)])
            let target = try XCTUnwrap(fixture.vm.sessions[XCTUnwrap(targetTabID)])
            XCTAssertTrue(source.permitsBoundOperationAndSave)
            XCTAssertTrue(target.permitsBoundOperationAndSave)
            let sourceID = try XCTUnwrap(source.activeAgentSessionID)
            let sourceBinding = try XCTUnwrap(source.persistentSessionBindingIdentity)
            let oldToken = try XCTUnwrap(source.currentRestorationBindingToken)
            let targetBinding = target.persistentSessionBindingIdentity
            if priorState == "pending" {
                let generation = source.beginPersistentBindingTransition()
                source.finishPersistentBindingTransition(generation: generation)
            }
            if priorState == "terminal" { source.recordRestorationTerminal(.loadFailed) }
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            // Legacy payloads without a saved tab reach the real move-owner check. The source's
            // live carrier remains authoritative and its active run must refuse that move.
            var payload = try readPayload(fixture, sessionID: sourceID)
            payload.composeTabID = nil
            _ = try await fixture.writer.saveAgentSession(payload, for: workspace)
            source.runState = .running
            let result = await fixture.vm.activateRoutedAgentSession(
                tabID: target.tabID, sessionID: sourceID, workspace: workspace
            )
            XCTAssertEqual(result, .blockedByActiveDifferentSession, priorState)
            XCTAssertEqual(source.persistentSessionBindingIdentity, sourceBinding, priorState)
            XCTAssertEqual(target.persistentSessionBindingIdentity, targetBinding, priorState)
            XCTAssertNotEqual(source.currentRestorationBindingToken, oldToken, "The refused move still retires its old incarnation.")
            XCTAssertEqual(source.permitsBoundOperationAndSave, priorState == "authoritative", priorState)
            XCTAssertTrue(target.permitsBoundOperationAndSave, priorState)
            XCTAssertNil(source.oversight.overseerActivation, priorState)
            source.runState = .idle
            if priorState == "authoritative" {
                let save = await fixture.vm.persistenceRuntime.flushSaveRequired(for: source.tabID, workspaceID: workspace.id)
                guard case .success = save else { return XCTFail("The unchanged source must remain saveable: \(save)") }
            }
            XCTAssertTrue(fixture.providerRequests.events.isEmpty, priorState)
        }
    }

    func testFailedRouteRearmsKeepAliveForRestoredOriginalBinding() async throws {
        let fixture = try await makeFixture()
        let createdTabID = await fixture.vm.createAndActivateSessionTab()
        let tabID = try XCTUnwrap(createdTabID)
        let session = try XCTUnwrap(fixture.vm.sessions[tabID])
        let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
        let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
        fixture.vm.agentSessionLinkPeriodicObserverIsLive = { _ in true }
        session.oversight.snoozeClock = clock.clock
        let original = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.vm, tabID: tabID)
        XCTAssertTrue(fixture.vm.agentSessionLinkSetPeriodicIdleWake(.intervalSeconds(600), for: original))
        XCTAssertTrue(fixture.vm.agentSessionLinkSetPeriodicIdleWake(.enabled(true), for: original))
        let oldDeadline = try XCTUnwrap(session.oversight.periodicDeadlineToken)
        let missing = UUID()
        let gate = TestReleaseFence(name: "Keep-alive failed route")
        await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
            if id == missing { await gate.enterAndWait() }
        }
        let route = Task { @MainActor in
            await fixture.vm.activateRoutedAgentSession(tabID: tabID, sessionID: missing, workspace: workspace)
        }
        addTeardownBlock {
            gate.release()
            _ = await route.value
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
        }
        guard await gate.waitUntilEntered() else { return }
        clock.advanceWithoutFiring(seconds: 300)
        gate.release()
        let result = await route.value
        XCTAssertEqual(result, .sessionNotFound)
        let restored = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.vm, tabID: tabID)
        XCTAssertEqual(restored.sessionID, original.sessionID)
        XCTAssertNotEqual(restored, original)
        XCTAssertNotEqual(session.oversight.periodicDeadlineToken, oldDeadline)
        XCTAssertEqual(session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        session.oversight.retirePeriodicScheduling()
    }

    func testFailedRouteCannotRestoreReadinessToUnreadyOrSupersededBinding() async throws {
        for change in ["pending", "terminal", "replaced", "rebound", "carrier", "revision"] {
            let fixture = try await makeFixture()
            let createdTabID = await fixture.vm.createAndActivateSessionTab()
            let tabID = try XCTUnwrap(createdTabID)
            let original = try XCTUnwrap(fixture.vm.sessions[tabID])
            let sessionID = try XCTUnwrap(original.activeAgentSessionID)
            XCTAssertTrue(original.permitsBoundOperationAndSave, "The fixture must start from a durably created session.")
            if change == "pending" {
                let generation = original.beginPersistentBindingTransition()
                original.finishPersistentBindingTransition(generation: generation)
            }
            if change == "terminal" { original.recordRestorationTerminal(.loadFailed) }
            let missingSessionID = UUID()
            let gate = TestReleaseFence(name: "failed route before \(change)")
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                if id == missingSessionID { await gate.enterAndWait() }
            }
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let route = Task { @MainActor in
                await fixture.vm.activateRoutedAgentSession(
                    tabID: tabID, sessionID: missingSessionID, workspace: workspace
                )
            }
            addTeardownBlock {
                gate.release()
                _ = await route.value
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
            }
            guard await gate.waitUntilEntered() else { return }
            switch change {
            case "replaced":
                let replacement = AgentModeViewModel.TabSession(tabID: tabID)
                replacement.testInstallPersistentSessionBinding(sessionID: sessionID)
                fixture.vm.test_replaceSessionForDeferredHydration(tabID: tabID, with: replacement)
            case "rebound":
                original.testInstallPersistentSessionBinding(sessionID: sessionID)
            case "carrier":
                XCTAssertTrue(fixture.manager.compareAndSetActiveAgentSessionID(
                    expected: sessionID, replacement: UUID(), forTabID: tabID, inWorkspaceID: workspace.id
                ))
            case "revision":
                let previousRevision = original.sourceItemsRevision
                original.appendItem(AgentChatItem.user("A newer local transcript", sequenceIndex: 0))
                XCTAssertGreaterThan(original.sourceItemsRevision, previousRevision, "The fixture must supersede the admitted payload revision.")
            default:
                break
            }
            gate.release()
            let result = await route.value
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
            XCTAssertEqual(result, .sessionNotFound, change)
            let current = try XCTUnwrap(fixture.vm.sessions[tabID])
            XCTAssertFalse(current.permitsBoundOperationAndSave, change)
            XCTAssertFalse(original.permitsBoundOperationAndSave, "The outgoing object cannot regain proof after \(change).")
            XCTAssertNil(current.oversight.overseerActivation, change)
            XCTAssertTrue(fixture.providerRequests.events.isEmpty, change)
        }
    }

    func testFailedFirstPayloadWriteLeavesCarrierUnavailableAfterFreshRuntimeReopen() async throws {
        let fixture = try await makeFixture()
        let initialTabIDs = Set(fixture.prompt.currentComposeTabs.map(\.id))
        // This is the actual atomic writer's boundary. A nonempty directory at the file path
        // deterministically rejects the write without replacing the saver with a success/failure stub.
        let sessionFolder = fixture.root.appendingPathComponent("AgentSessions").resolvingSymlinksInPath().standardizedFileURL
        await fixture.writer.test_setBeforeSessionWriteHook { url in
            guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == sessionFolder.path else { return }
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? Data("retained obstruction".utf8).write(to: url.appendingPathComponent("keep"))
        }
        let creationResult = await fixture.vm.createAndActivateSessionTab()
        XCTAssertNil(creationResult, "Creation must not report a durable empty session after its real write failed")
        let createdTab = try XCTUnwrap(fixture.prompt.currentComposeTabs.first { !initialTabIDs.contains($0.id) })
        let sessionID = try XCTUnwrap(createdTab.activeAgentSessionID)
        let payloadURL = sessionFile(root: fixture.root, sessionID: sessionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.appendingPathComponent("keep").path))
        let savedWorkspace = try await persistCarrier(fixture)
        XCTAssertEqual(savedWorkspace.composeTabs.first { $0.id == createdTab.id }?.activeAgentSessionID, sessionID)

        // Keep the obstruction until the first runtime has fully stopped, so teardown cannot retry
        // the first save successfully and accidentally turn this into a successful-restore test.
        await disposeForFreshRuntimeReopen(fixture)
        await fixture.writer.test_setBeforeSessionWriteHook(nil)
        try FileManager.default.removeItem(at: payloadURL)
        let reopened = try await makeFixture(root: fixture.root, workspace: savedWorkspace)
        let restored = await reopened.vm.ensureSessionReady(tabID: createdTab.id)
        guard case .terminal(_, .missingPayload) = restored.qualifiedRestorationReadiness else {
            return XCTFail("The durable carrier must be reported as unavailable after its initial payload write failed")
        }
        XCTAssertEqual(restored.activeAgentSessionID, sessionID)
        try await assertUnavailableAdmissionPreservesPayload(reopened, session: restored, expectedBytes: nil)
        XCTAssertEqual(reopened.manager.composeTab(with: createdTab.id)?.activeAgentSessionID, sessionID)
    }

    func testMalformedPayloadIsPreservedUntilExplicitRetryLoadsRepairedFile() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        let fixture = try await makeFixture(root: root, workspace: workspace)
        _ = try await persistCarrier(fixture)
        let payloadURL = sessionFile(root: root, sessionID: sessionID)
        try FileManager.default.createDirectory(at: payloadURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let malformed = Data("{\"id\":\"\(sessionID)\",\"important_history\":broken".utf8)
        try malformed.write(to: payloadURL, options: .atomic)

        let reopened = try await reopen(fixture)
        let restored = await reopened.vm.ensureSessionReady(tabID: tabID)
        guard case .terminal(_, .loadFailed) = restored.qualifiedRestorationReadiness else {
            return XCTFail("Malformed bytes must produce an explicit restoration failure")
        }
        XCTAssertNil(reopened.vm.captureUnavailableTabRemoval(for: restored))
        try await assertUnavailableAdmissionPreservesPayload(reopened, session: restored, expectedBytes: malformed)
        let firstRetry = await reopened.vm.retrySessionRestoration(tabID: tabID)
        XCTAssertFalse(firstRetry)
        XCTAssertEqual(try Data(contentsOf: payloadURL), malformed)

        // Repair is external to admission: Retry must read this real replacement payload rather
        // than bless the old empty runtime or save over the original file.
        let recoveredRow = AgentChatItem.user("History recovered from the repaired file", sequenceIndex: 0)
        var repaired = AgentSession(
            id: sessionID, workspaceID: workspace.id, name: "Recovered history",
            items: [AgentChatItemPersist(from: recoveredRow)], autoEditEnabled: false
        )
        repaired.composeTabID = tabID
        do {
            _ = try await reopened.writer.saveAgentSession(repaired, for: workspace)
            XCTFail("A normal save must preserve a file whose account binding cannot be read")
        } catch DecodingError.dataCorrupted {
            XCTAssertEqual(try Data(contentsOf: payloadURL), malformed)
        }
        try JSONEncoder().encode(repaired).write(to: payloadURL, options: .atomic)
        let retry = await reopened.vm.retrySessionRestoration(tabID: tabID)
        XCTAssertTrue(retry)
        XCTAssertTrue(restored.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertNil(restored.restorationAdmissionFailureMessage)
        XCTAssertTrue(restored.items.contains { $0.id == recoveredRow.id && $0.text == recoveredRow.text })
        XCTAssertTrue(reopened.providerRequests.events.isEmpty)
    }

    func testLegacyCarrierDoesNotSwallowNewSessionRecoveryOrTransferItsIdentity() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        let fixture = try await makeFixture(root: root, workspace: makeWorkspace(root: root, tabID: tabID, sessionID: sessionID))
        let reopened = try await reopen(fixture)
        let unavailable = await reopened.vm.ensureSessionReady(tabID: tabID)
        XCTAssertNotNil(unavailable.restorationAdmissionFailureMessage)
        XCTAssertFalse(reopened.vm.shouldSwallowNewSessionClick(for: tabID))

        let creationResult = await reopened.vm.createAndActivateSessionTab()
        let newTabID = try XCTUnwrap(creationResult)
        let newSessionID = try XCTUnwrap(reopened.vm.sessions[newTabID]?.activeAgentSessionID)
        XCTAssertNotEqual(newTabID, tabID)
        XCTAssertNotEqual(newSessionID, sessionID)
        XCTAssertEqual(reopened.manager.composeTab(with: tabID)?.activeAgentSessionID, sessionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: root, sessionID: sessionID).path))
        let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: sessionFile(root: root, sessionID: newSessionID)))
        XCTAssertEqual(saved.id, newSessionID)
        XCTAssertTrue(saved.toLiveItems().isEmpty)
    }

    func testRemoveUnavailableTabPreservesFilesAndOtherCarriersAcrossReopen() async throws {
        let root = try makeRoot()
        let sibling = try makeRoot()
        let tabID = UUID(), sessionID = UUID(), historyID = UUID()
        let next = ComposeTabState(name: "Next")
        let replica = ComposeTabState(name: "Other carrier", activeAgentSessionID: sessionID)
        var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        workspace.composeTabs.append(contentsOf: [next, replica])
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        _ = try await persistCarrier(fixture)

        let siblingFile = sessionFile(root: sibling, sessionID: sessionID)
        try FileManager.default.createDirectory(at: siblingFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let siblingBytes = Data("untouched sibling transcript".utf8)
        try siblingBytes.write(to: siblingFile)
        var history = AgentSession(id: historyID, workspaceID: workspace.id, name: "History", items: [], autoEditEnabled: false)
        history.composeTabID = tabID
        _ = try await fixture.writer.saveAgentSession(history, for: workspace)
        let historyFile = sessionFile(root: root, sessionID: historyID)
        let historyBytes = try Data(contentsOf: historyFile)

        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let preflight = fixture.prompt.setComposeTabsRemovalPreflight { [weak vm = fixture.vm] ids, reason, workspaceID in
            await vm?.preflightComposeTabsRemoval(ids, reason: reason, workspaceID: workspaceID) ?? .proceed
        }
        defer { fixture.prompt.removeComposeTabsRemovalPreflight(preflight) }
        let refused = await fixture.prompt.deleteComposeAndStashedTabs(composeTabIDs: [next.id, tabID], archivedTargets: [])
        XCTAssertEqual(refused.rejections.first?.reason, .requiredSessionPreflight)
        XCTAssertFalse(refused.didMutateProjection)

        let bridge = AgentSessionLinkRuntimeBridge.shared
        let scopes = bridge.delegationScopes
        let observerID = UUID()
        let request = try scopes.requestScope(
            requesterSessionID: observerID, requesterTabID: nil,
            kind: .session(targetSessionID: sessionID), capabilities: [.observe],
            guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        let grant = try scopes.approve(requestID: request.id).get()
        let intentStore = AgentSessionOversightIntentStore(
            fileURL: root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: root.appendingPathComponent("Backups"), mode: .enabled
        )
        bridge.installIntentStore(intentStore)
        defer {
            bridge.installIntentStore(nil)
            scopes.revoke(scopeID: grant.id)
        }
        _ = await intentStore.loadForLaunch()
        let pair = AgentSessionOversightIntent(observerSessionID: observerID, targetSessionID: sessionID, sourceScopeID: grant.id)
        _ = await intentStore.insert(pair)
        let intentBefore = await intentStore.token(for: pair)
        let token = try XCTUnwrap(intentBefore)

        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .removed)
        XCTAssertNil(fixture.vm.sessions[tabID])
        XCTAssertEqual(fixture.prompt.activeComposeTabID, next.id)
        XCTAssertEqual(try Data(contentsOf: siblingFile), siblingBytes)
        XCTAssertEqual(try Data(contentsOf: historyFile), historyBytes)
        XCTAssertFalse(AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID))
        XCTAssertFalse(AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: historyID))

        XCTAssertTrue(scopes.record(id: grant.id)?.isActive == true)
        let intentStillCurrent = await intentStore.isCurrent(token)
        XCTAssertTrue(intentStillCurrent)

        await fixture.manager.awaitOwnSavesForWindowClose()
        let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
            at: fixture.manager.workspaceFileURL(for: workspace), scheduleNormalizationWriteback: false
        )
        XCTAssertEqual(saved.composeTabs.map(\.id), [next.id, replica.id])
        XCTAssertEqual(saved.composeTabs.last?.activeAgentSessionID, sessionID)
        XCTAssertEqual(saved.activeComposeTabID, next.id)
        await disposeForFreshRuntimeReopen(fixture)
        let reopened = try await makeFixture(root: root, workspace: saved)
        XCTAssertFalse(reopened.prompt.currentComposeTabs.contains(where: { $0.id == tabID }))
    }

    func testUnavailableHandoffArchivesWithCopiedChatAndPreservesIdentity() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        workspace.composeTabs[0].name = "Original (handoff)"
        workspace.composeTabs.append(ComposeTabState(name: "Next"))
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let oracle = try XCTUnwrap(fixture.oracle)
        _ = await oracle.startNewChatSession(tabID: tabID)
        var chat = ChatSession(
            workspaceID: workspace.id, composeTabID: tabID,
            messages: [StoredMessage(isUser: false, rawText: "Copied answer")]
        )
        let file = try await ChatDataService().saveChatSession(chat, for: workspace)
        let bytes = try Data(contentsOf: file)
        chat.fileURL = file
        oracle.sessions.append(chat.listStub())
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let carrier = try XCTUnwrap(fixture.manager.composeTab(with: tabID))
        XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let prepared = await fixture.vm.prepareUnavailableTabClose(for: missing)
        let close = try XCTUnwrap(prepared)
        let target = close.target
        XCTAssertTrue(target.archiving)
        oracle.storeDraftText(for: chat.id, "Unsaved")
        let refused = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(refused, .refused)
        oracle.storeDraftText(for: chat.id, "")
        let result = await fixture.vm.removeUnavailableTab(target, savedChatProof: close.chatProof)
        XCTAssertEqual(result, .removed)
        XCTAssertNil(fixture.vm.sessions[tabID])
        XCTAssertEqual(fixture.prompt.activeComposeTabID, workspace.composeTabs[1].id)
        let saved = try await persistCarrier(fixture)
        XCTAssertFalse(saved.composeTabs.contains { $0.id == tabID })
        XCTAssertEqual(saved.stashedTabs.map(\.tab), [carrier])
        XCTAssertEqual(fixture.vm.filteredArchivedSessionTabs(saved.stashedTabs).map(\.tab.id), [tabID])
        let stale = AgentSessionIndexEntry(
            id: sessionID, tabID: tabID, name: carrier.name,
            lastUserMessageAt: nil, savedAt: Date(), lastRunStateRaw: nil,
            itemCount: 0, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            autoEditEnabled: false, parentSessionID: nil, hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        fixture.vm.test_installSessionIndexSnapshot([sessionID: stale], owner: owner, latestOwner: owner, activeWorkspace: saved)
        XCTAssertEqual(fixture.vm.test_ownerValidatedSessionIndex[sessionID], stale)
        XCTAssertEqual(fixture.vm.filteredArchivedSessionTabs(saved.stashedTabs).map(\.tab.id), [tabID])
        let restored = await fixture.prompt.restoreStashedComposeTab(containingTabID: tabID)
        XCTAssertEqual(restored?.activeAgentSessionID, sessionID)
        XCTAssertEqual(restored?.activeChatSessionID, carrier.activeChatSessionID)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: root, sessionID: sessionID).path))
    }

    func testRemoveUnavailableTabWithEmptyChatPlaceholder() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace, withOracle: true)
        let oracle = try XCTUnwrap(fixture.oracle)
        let placeholder = await oracle.startNewChatSession(tabID: tabID)
        let chatID = try XCTUnwrap(placeholder)
        XCTAssertEqual(fixture.manager.composeTab(with: tabID)?.activeChatSessionID, chatID)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))

        oracle.storeDraftText(for: chatID, "Unsaved Chat draft")
        let draftRefusal = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(draftRefusal, .refused)
        oracle.storeDraftText(for: chatID, "")
        let sessionIndex = try XCTUnwrap(oracle.sessions.firstIndex(where: { $0.id == chatID }))
        oracle.sessions[sessionIndex].messageCount = 1
        let residentRefusal = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(residentRefusal, .refused)
        oracle.sessions[sessionIndex].messageCount = nil
        oracle.pinSession(chatID)
        let inFlightRefusal = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(inFlightRefusal, .refused)
        oracle.unpinSession(chatID)
        oracle.beginTabChatWork(for: tabID)
        let headlessRefusal = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(headlessRefusal, .refused)
        oracle.endTabChatWork(for: tabID)

        let saved = ChatSession(id: chatID, workspaceID: workspace.id, composeTabID: tabID)
        let file = try await ChatDataService().saveChatSession(saved, for: workspace)
        let bytes = try Data(contentsOf: file)
        let diskRefusal = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(diskRefusal, .refused)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try FileManager.default.removeItem(at: file)
        let unrelated = ChatSession(workspaceID: workspace.id, composeTabID: UUID())
        let unrelatedFile = try await ChatDataService().saveChatSession(unrelated, for: workspace)
        let unrelatedBytes = try Data(contentsOf: unrelatedFile)
        try Data("Unreadable chat header".utf8).write(to: unrelatedFile)
        let lookupRefusal = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(lookupRefusal, .refused)
        try unrelatedBytes.write(to: unrelatedFile)

        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .removed)
        XCTAssertFalse(fixture.prompt.currentComposeTabs.contains(where: { $0.id == tabID }))
        let savedWorkspace = try await persistCarrier(fixture)
        XCTAssertFalse(savedWorkspace.composeTabs.contains(where: { $0.id == tabID }))
        XCTAssertEqual(try Data(contentsOf: unrelatedFile), unrelatedBytes)
    }

    func testUnavailableRemovalRefusesAutosaveBeforeFileSubmission() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let oracle = try XCTUnwrap(fixture.oracle)
        let started = await oracle.startNewChatSession(tabID: tabID)
        let chatID = try XCTUnwrap(started)
        let session = try XCTUnwrap(oracle.sessions.first(where: { $0.id == chatID }))
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let gate = TestReleaseFence(name: "autosave before Chat file submission")
        oracle.scheduleTrackedAutosave(for: session) {
            await gate.enterAndWait()
            _ = try? await oracle.autosaveSession(session)
        }
        defer { gate.release() }
        XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: missing), "Registration must precede the task's first turn")
        guard await gate.waitUntilEntered() else { return XCTFail("Autosave did not enter the gate") }
        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .refused)
        gate.release()
        await oracle.drainTrackedAutosaves(for: workspace.id)
        let file = root.appendingPathComponent("Chats/ChatSession-\(chatID.uuidString).json")
        let saved = try JSONDecoder().decode(ChatSession.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.composeTabID, tabID)
        XCTAssertTrue(fixture.prompt.currentComposeTabs.contains(where: { $0.id == tabID }))
    }

    func testInactiveMissingTabRefusesCurrentChatDraft() async throws {
        let root = try makeRoot()
        var workspace = makeWorkspace(root: root)
        let ghost = ComposeTabState(name: "Background missing", activeAgentSessionID: UUID())
        workspace.composeTabs.append(ghost)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace, withOracle: true)
        let oracle = try XCTUnwrap(fixture.oracle)
        let started = await oracle.startNewChatSession(tabID: ghost.id)
        let chatID = try XCTUnwrap(started)
        XCTAssertEqual(oracle.currentSessionID, chatID)
        XCTAssertNotEqual(fixture.prompt.activeComposeTabID, ghost.id)
        let missing = await fixture.vm.ensureSessionReady(tabID: ghost.id)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        oracle.inputText = "Keep this unflushed Chat draft"
        let refused = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(refused, .refused)
        XCTAssertEqual(oracle.inputText, "Keep this unflushed Chat draft")
        XCTAssertTrue(fixture.prompt.currentComposeTabs.contains(where: { $0.id == ghost.id }))
    }

    func testMissingTabRequiresOracleOwnerEvenWithoutChatBinding() async throws {
        for chatID in [nil, UUID()] {
            let root = try makeRoot()
            let tabID = UUID()
            var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
            workspace.composeTabs[0].activeChatSessionID = chatID
            let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace, withOracle: false)
            let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
            XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
            XCTAssertTrue(fixture.prompt.currentComposeTabs.contains(where: { $0.id == tabID }))
        }
    }

    func testUnavailableRemovalRefusesDefaultWorkspaceWithMismatchedRegisteredDocument() async throws {
        let registeredRoot = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        var workspace = makeWorkspace(root: registeredRoot, tabID: tabID, sessionID: sessionID)
        workspace.customStoragePath = nil
        workspace.name = "Optimistically renamed"
        let computedRoot = WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
        )
        try FileManager.default.createDirectory(at: computedRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: computedRoot) }
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "unavailable-removal-\(UUID())",
            storageDirectory: registeredRoot.appendingPathComponent("state"),
            workspaceStorageDirectory: registeredRoot,
            eventDirectory: registeredRoot.appendingPathComponent("events"),
            temporaryDirectory: registeredRoot.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        addTeardownBlock { _ = await runtime.shutdown() }
        let fixture = try await makeUnavailableTabFixture(
            root: computedRoot, workspace: workspace,
            authority: DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1)
        )
        let document = registeredRoot.appendingPathComponent("workspace.json")
        try JSONEncoder().encode(workspace).write(to: document)
        fixture.manager.domainWorkspaceFileURLsByID[workspace.id] = document

        var storedWorkspace = workspace
        storedWorkspace.customStoragePath = registeredRoot
        var saved = AgentSession(id: sessionID, workspaceID: workspace.id, name: "Registered conversation", items: [], autoEditEnabled: false)
        saved.composeTabID = tabID
        let file = try await fixture.writer.saveAgentSession(saved, for: storedWorkspace)
        let bytes = try Data(contentsOf: file)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: computedRoot.path).isEmpty)
        XCTAssertNil(fixture.manager.qualifiedUnavailableTabDocument(for: workspace))
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        XCTAssertEqual(missing.qualifiedRestorationReadiness.terminalFailure, .missingPayload)
        XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
        XCTAssertTrue(fixture.prompt.currentComposeTabs.contains(where: { $0.id == tabID }))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testSavedChatAbsenceRefusesWhileInjectedRootWriteIsPending() async throws {
        let injectedRoot = try makeRoot()
        var workspace = makeWorkspace(root: injectedRoot)
        workspace.customStoragePath = nil
        let actualRoot = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: injectedRoot)
        var proofWorkspace = workspace
        proofWorkspace.customStoragePath = actualRoot
        let data = ChatDataService(workspaceStorageDirectory: injectedRoot)
        let session = ChatSession(workspaceID: workspace.id, composeTabID: workspace.activeComposeTabID)
        let gate = TestReleaseFence(name: "injected-root Oracle write")
        let writeWorkspace = workspace
        let write = Task {
            try await data.saveOracleSession(session, for: writeWorkspace, requireCurrent: {
                await gate.enterAndWait()
            })
        }
        defer { gate.release()
            write.cancel()
        }
        guard await gate.waitUntilEntered() else { return }
        let pending = await ChatDataService.savedChatAbsenceProof(workspace: proofWorkspace)
        XCTAssertNil(pending, "A proof must not be issued while a write to the same physical folder is pending")
        gate.release()
        let saved = try await write.value
        XCTAssertEqual(saved.fileURL?.deletingLastPathComponent().standardizedFileURL.path, actualRoot.appendingPathComponent("Chats").standardizedFileURL.path)
        let refreshed = await ChatDataService.savedChatAbsenceProof(workspace: proofWorkspace)
        let carrier = try XCTUnwrap(workspace.composeTabs.first)
        XCTAssertFalse(try ChatDataService.confirmsNoSavedChat(XCTUnwrap(refreshed), for: carrier, workspace: proofWorkspace))
    }

    func testProtectedDeleteTargetCannotEscapeViaArchivedCascade() async throws {
        let root = try makeRoot()
        var workspace = makeWorkspace(root: root, sessionID: UUID())
        let parentID = try XCTUnwrap(workspace.activeComposeTabID)
        let childSessionID = UUID()
        let child = ComposeTabState(name: "Protected child", activeAgentSessionID: childSessionID)
        workspace.composeTabs.append(child)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        var saved = AgentSession(id: childSessionID, workspaceID: workspace.id, name: child.name, items: [], autoEditEnabled: false)
        saved.composeTabID = child.id
        _ = try await fixture.writer.saveAgentSession(saved, for: workspace)
        let file = sessionFile(root: root, sessionID: childSessionID)
        let bytes = try Data(contentsOf: file)
        let stashed = StashedTab(tab: child)
        let archived = PromptViewModel.ArchivedTabMutationTarget(stashedTabID: stashed.id, tabID: child.id)
        let plan = PromptViewModel.AgentSessionCascadePlan(archivedTargets: [archived])
        fixture.prompt.composeTabCascadeResolver = { _, _ in
            await MainActor.run {
                guard let current = fixture.manager.activeWorkspace else { return }
                XCTAssertTrue(fixture.manager.replaceComposeTabCarriers(
                    workspaceID: current.id, composeTabs: current.composeTabs.filter { $0.id != child.id },
                    stashedTabs: current.stashedTabs + [stashed]
                ))
            }
            return plan
        }
        fixture.prompt.agentSessionCascadeSnapshotResolver = { _, _, _ in plan }
        defer {
            fixture.prompt.composeTabCascadeResolver = nil
            fixture.prompt.agentSessionCascadeSnapshotResolver = nil
        }
        let result = await fixture.prompt.deleteComposeAndStashedTabs(
            composeTabIDs: [parentID], archivedTargets: [], protectedComposeTabIDs: [child.id]
        )
        XCTAssertEqual(result.rejections.first?.reason, .requiredSessionPreflight)
        XCTAssertFalse(result.didMutateProjection)
        XCTAssertTrue(fixture.manager.activeWorkspace?.composeTabs.contains(where: { $0.id == parentID }) == true)
        XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [stashed])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testSavedChatAbsenceProofInvalidatedByLaterWrite() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let carrier = try XCTUnwrap(workspace.composeTabs.first)
        let initial = await ChatDataService.savedChatAbsenceProof(workspace: workspace)
        let proof = try XCTUnwrap(initial)
        XCTAssertTrue(ChatDataService.confirmsNoSavedChat(proof, for: carrier, workspace: workspace))
        let fixture = try await makeFixture(root: root, workspace: workspace)
        _ = try await persistCarrier(fixture)
        XCTAssertTrue(ChatDataService.confirmsNoSavedChat(proof, for: carrier, workspace: workspace))
        try Data("unrelated workspace metadata".utf8).write(to: root.appendingPathComponent("metadata.json"), options: .atomic)
        XCTAssertTrue(ChatDataService.confirmsNoSavedChat(proof, for: carrier, workspace: workspace))
        let otherWorkspace = try makeWorkspace(root: makeRoot())
        _ = try await ChatDataService().saveChatSession(ChatSession(workspaceID: otherWorkspace.id, composeTabID: UUID()), for: otherWorkspace)
        XCTAssertTrue(ChatDataService.confirmsNoSavedChat(proof, for: carrier, workspace: workspace))
        let session = ChatSession(workspaceID: workspace.id, composeTabID: tabID)
        _ = try await ChatDataService().saveChatSession(session, for: workspace)
        XCTAssertFalse(ChatDataService.confirmsNoSavedChat(proof, for: carrier, workspace: workspace))
        let refreshed = await ChatDataService.savedChatAbsenceProof(workspace: workspace)
        XCTAssertFalse(try ChatDataService.confirmsNoSavedChat(XCTUnwrap(refreshed), for: carrier, workspace: workspace))
    }

    func testUnavailableRemovalRefusesChatCreatedDuringCommitValidation() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let folder = root.appendingPathComponent("Chats")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let prepared = await fixture.vm.prepareUnavailableTabClose(for: missing)
        let close = try XCTUnwrap(prepared)
        XCTAssertFalse(close.target.archiving)
        let session = ChatSession(workspaceID: workspace.id, composeTabID: tabID)
        let bytes = try JSONEncoder().encode(session)
        let file = folder.appendingPathComponent("ChatSession-\(session.id.uuidString).json")
        var wrote = false
        let observation = fixture.vm.events.sessionsWillChange.sink {
            guard !wrote else { return }
            do {
                try bytes.write(to: file, options: .atomic)
                wrote = true
            } catch { XCTFail("Could not create competing Chat file: \(error)") }
        }
        defer { observation.cancel() }
        let result = await fixture.vm.removeUnavailableTab(close.target, savedChatProof: close.chatProof)
        XCTAssertTrue(wrote)
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(fixture.prompt.currentComposeTabs.contains(where: { $0.id == tabID }))
    }

    func testUnavailableRemovalRefusesContextBuilderWorkAdmittedDuringCommitValidation() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let oracle = try XCTUnwrap(fixture.oracle)
        let builder = ContextBuilderAgentViewModel(
            promptManager: fixture.prompt,
            workspaceManager: fixture.manager,
            mcpServer: MCPServerViewModel(
                service: MCPService(
                    hostBootstrapOperation: {},
                    controllerStartOperation: {},
                    controllerFullShutdownOperation: {}
                ),
                promptVM: fixture.prompt,
                oracleVM: oracle,
                workspaceManager: fixture.manager,
                windowID: fixture.vm.windowID,
                workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in throw CocoaError(.featureUnsupported) },
                ensureGitDataRootLoaded: { _, _ in throw CocoaError(.featureUnsupported) }
            ),
            oracleViewModel: oracle,
            automaticModelPollingEnabled: false
        )
        defer { builder.prepareForWindowClose() }
        let session = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: session))
        XCTAssertFalse(builder.hasActiveWork(forTabID: tabID))

        let controlToken = try builder.beginMCPControlledRun(forTabID: tabID, responseType: nil, planModelName: nil)
        let pendingResult = await fixture.vm.removeUnavailableTab(target)
        builder.clearMCPControlledRun(forTabID: tabID, controlToken: controlToken)
        XCTAssertEqual(pendingResult, .refused)

        let builderSession = builder.session(for: tabID)
        let record = ContextBuilderRunRecord(
            runID: UUID(), tabID: tabID, session: builderSession,
            ownership: builderSession.beginRunAttempt(source: "unavailable-tab-removal-test"),
            origin: .ui, agentKind: .claudeCode, modelRaw: AgentModel.defaultModel.rawValue
        )
        defer { builder.cancelRunForTesting(record) }
        var didRegister = false
        let observation = fixture.vm.events.sessionsWillChange.sink {
            guard !didRegister else { return }
            didRegister = builder.registerRunRecordForTesting(record, makeCurrent: true)
        }
        defer { observation.cancel() }
        let activeResult = await fixture.vm.removeUnavailableTab(target)
        XCTAssertTrue(didRegister)
        XCTAssertEqual(activeResult, .refused)
        XCTAssertTrue(builder.hasActiveWork(forTabID: tabID))
        XCTAssertTrue(fixture.vm.sessions[tabID] === session)
        XCTAssertEqual(fixture.manager.composeTab(with: tabID), target.carrier)
    }

    func testSidebarDeleteUnvisitedMissingPayload() async throws {
        let root = try makeRoot()
        var workspace = makeWorkspace(root: root)
        let ghost = ComposeTabState(name: "Missing", activeAgentSessionID: UUID())
        workspace.composeTabs.append(ghost)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let preflight = fixture.prompt.setComposeTabsRemovalPreflight { [weak vm = fixture.vm] ids, reason, workspaceID in
            await vm?.preflightComposeTabsRemoval(ids, reason: reason, workspaceID: workspaceID) ?? .proceed
        }
        defer { fixture.prompt.removeComposeTabsRemovalPreflight(preflight) }
        XCTAssertNil(fixture.vm.sessions[ghost.id])
        fixture.prompt.promptText = "Keep the foreground draft"
        await fixture.vm.performSidebarBulkAction(
            .delete, origin: .command, commandProgressPlacement: .row,
            targets: .init(workspaceID: workspace.id, activeDeleteTabIDs: [ghost.id], archivedDeleteTargets: [], stashTabIDs: [], pinTabIDs: [], unpinTabIDs: []),
            promptManager: fixture.prompt
        )
        XCTAssertFalse(fixture.prompt.currentComposeTabs.contains(where: { $0.id == ghost.id }))
        XCTAssertEqual(fixture.prompt.activeComposeTabID, workspace.activeComposeTabID)
        XCTAssertEqual(fixture.prompt.promptText, "Keep the foreground draft")
        XCTAssertNil(fixture.vm.sessions[ghost.id])
    }

    func testSidebarDeleteRefusesMissingPayloadOwnedByAnotherWindow() async throws {
        let root = try makeRoot()
        var workspace = makeWorkspace(root: root)
        let ghost = ComposeTabState(name: "Shared missing", activeAgentSessionID: UUID())
        workspace.composeTabs.append(ghost)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace, windowID: -1)
        let missing = await fixture.vm.ensureSessionReady(tabID: ghost.id)
        XCTAssertNotNil(fixture.vm.captureUnavailableTabRemoval(for: missing))

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let other = WindowState(automaticProviderModelDiscoveryEnabled: false)
        WindowStatesManager.shared.registerWindowState(other)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        addTeardownBlock { @MainActor in
            other.beginClose()
            await other.tearDown()
            WindowStatesManager.shared.unregisterWindowState(other)
        }
        await other.workspaceManager.awaitInitialized()
        other.workspaceManager.workspaces = [workspace]
        other.workspaceManager.activeWorkspace = workspace
        other.promptManager.loadComposeTabsFromWorkspace(workspace)
        XCTAssertNotNil(other.workspaceManager.composeTab(with: ghost.id))
        XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
        await fixture.vm.performSidebarBulkAction(
            .delete, origin: .command, commandProgressPlacement: .row,
            targets: .init(workspaceID: workspace.id, activeDeleteTabIDs: [ghost.id], archivedDeleteTargets: [], stashTabIDs: [], pinTabIDs: [], unpinTabIDs: []),
            promptManager: fixture.prompt
        )
        XCTAssertTrue(fixture.prompt.currentComposeTabs.contains(where: { $0.id == ghost.id }))
        XCTAssertNotNil(other.workspaceManager.composeTab(with: ghost.id))

        let unrelated = try makeWorkspace(root: makeRoot())
        other.workspaceManager.workspaces.append(unrelated)
        other.workspaceManager.activeWorkspace = unrelated
        other.promptManager.loadComposeTabsFromWorkspace(unrelated)
        XCTAssertEqual(other.workspaceManager.activeWorkspaceID, unrelated.id)
        XCTAssertNotNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let gate = TestReleaseFence(name: "inactive window autosave")
        let pending = ChatSession(workspaceID: workspace.id, composeTabID: ghost.id)
        other.oracleViewModel.scheduleTrackedAutosave(for: pending) { await gate.enterAndWait() }
        defer { gate.release() }
        XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
        gate.release()
        await other.oracleViewModel.drainTrackedAutosaves(for: workspace.id)
    }

    func testSidebarBulkDeleteForegroundGhostSkipsSelectedHealthySuccessor() async throws {
        final class PreparedOwner: PreparedAgentSessionRuntimeRegistry {
            let sessionID: UUID
            var visits = 0
            init(sessionID: UUID) {
                self.sessionID = sessionID
            }

            func addingPreparedRuntimeCarriers(to snapshot: AgentSessionCarrierResolver.Snapshot, sessionIDs: Set<UUID>?, windowIDs: Set<Int>) -> AgentSessionCarrierResolver.Snapshot {
                snapshot
            }

            func hasPreparedRuntime(_ sessionID: UUID) -> Bool {
                self.sessionID == sessionID
            }

            func claimPreparedRuntimeVisit(_ sessionID: UUID) -> Bool {
                visits += 1
                return false
            }

            func finishPreparedRuntimeVisit(_ sessionID: UUID) {}
            func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool) async -> Bool {
                false
            }

            func queuePreparedRuntimeVisit(_ sessionID: UUID, resume: @escaping @MainActor () async -> Void) {}
            func beginPreparedOversightPreparation(_ id: UUID) {}
            func endPreparedOversightPreparation(_ id: UUID) {}
            func prepareScopedSavedTarget(_ sessionID: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool {
                false
            }
        }
        let root = try makeRoot()
        let ghostID = UUID()
        var workspace = makeWorkspace(root: root, tabID: ghostID, sessionID: UUID())
        let healthy = ComposeTabState(name: "Healthy neighbor", activeAgentSessionID: UUID())
        let survivor = ComposeTabState(name: "Survivor")
        workspace.composeTabs.append(contentsOf: [healthy, survivor])
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        var saved = try AgentSession(id: XCTUnwrap(healthy.activeAgentSessionID), workspaceID: workspace.id, name: healthy.name, items: [], autoEditEnabled: false)
        saved.composeTabID = healthy.id
        _ = try await fixture.writer.saveAgentSession(saved, for: workspace)
        let prepared = PreparedOwner(sessionID: saved.id)
        fixture.vm.preparedSessionRuntimes = prepared
        let preflight = fixture.prompt.setComposeTabsRemovalPreflight { [weak vm = fixture.vm] ids, reason, workspaceID in
            await vm?.preflightComposeTabsRemoval(ids, reason: reason, workspaceID: workspaceID) ?? .proceed
        }
        defer { fixture.prompt.removeComposeTabsRemovalPreflight(preflight) }
        fixture.prompt.agentSessionCascadeSnapshotResolver = { _, _, _ in .init() }
        let missing = await fixture.vm.ensureSessionReady(tabID: ghostID)
        XCTAssertNotNil(fixture.vm.captureUnavailableTabRemoval(for: missing))
        XCTAssertNil(fixture.vm.sessions[healthy.id])
        var activated: [UUID] = []
        let observer = fixture.prompt.activeComposeTabIDChanges.sink { id in
            if let id {
                activated.append(id)
            }
        }
        defer { observer.cancel() }
        let ids: Set<UUID> = [ghostID, healthy.id]
        fixture.vm.ui.sessionSidebar.selectAll(renderedOrder: ids.map { .active(tabID: $0) }, workspaceID: workspace.id)
        await fixture.vm.performSidebarBulkAction(
            .delete, origin: .selection, commandProgressPlacement: nil,
            targets: .init(workspaceID: workspace.id, activeDeleteTabIDs: ids, archivedDeleteTargets: [], stashTabIDs: [], pinTabIDs: [], unpinTabIDs: []),
            promptManager: fixture.prompt
        )
        XCTAssertEqual(fixture.prompt.currentComposeTabs.map(\.id), [survivor.id])
        XCTAssertEqual(fixture.prompt.activeComposeTabID, survivor.id)
        XCTAssertFalse(activated.contains(healthy.id))
        XCTAssertEqual(prepared.visits, 0)
        XCTAssertNil(fixture.vm.sessions[healthy.id])
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testSidebarBulkDeleteRemovesOnlyAdmittedProjectionsAndHealthyTabs() async throws {
        let root = try makeRoot()
        var workspace = makeWorkspace(root: root)
        let opened = ComposeTabState(name: "Opened missing", activeAgentSessionID: UUID())
        let unopened = ComposeTabState(name: "Unopened missing", activeAgentSessionID: UUID())
        let corrupt = ComposeTabState(name: "Corrupt", activeAgentSessionID: UUID())
        var dirty = ComposeTabState(name: "Dirty missing", activeAgentSessionID: UUID())
        dirty.promptText = "Keep this work"
        let healthy = ComposeTabState(name: "Healthy")
        let chatGhost = ComposeTabState(name: "Missing with Chat", activeChatSessionID: UUID(), activeAgentSessionID: UUID())
        workspace.composeTabs.append(contentsOf: [opened, unopened, corrupt, dirty, healthy, chatGhost])
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let corruptFile = try sessionFile(root: root, sessionID: XCTUnwrap(corrupt.activeAgentSessionID))
        try FileManager.default.createDirectory(at: corruptFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corruptBytes = Data("malformed agent data".utf8)
        try corruptBytes.write(to: corruptFile)
        let chat = try ChatSession(id: XCTUnwrap(chatGhost.activeChatSessionID), workspaceID: workspace.id, composeTabID: chatGhost.id)
        let chatFile = try await ChatDataService().saveChatSession(chat, for: workspace)
        let chatBytes = try Data(contentsOf: chatFile)
        _ = await fixture.vm.ensureSessionReady(tabID: opened.id)
        let preflight = fixture.prompt.setComposeTabsRemovalPreflight { [weak vm = fixture.vm] ids, reason, workspaceID in
            await vm?.preflightComposeTabsRemoval(ids, reason: reason, workspaceID: workspaceID) ?? .proceed
        }
        defer { fixture.prompt.removeComposeTabsRemovalPreflight(preflight) }
        fixture.prompt.agentSessionCascadeSnapshotResolver = { _, _, _ in .init() }
        let ids = Set([opened.id, unopened.id, corrupt.id, dirty.id, healthy.id, chatGhost.id])
        fixture.vm.ui.sessionSidebar.selectAll(renderedOrder: ids.map { .active(tabID: $0) }, workspaceID: workspace.id)
        await fixture.vm.performSidebarBulkAction(
            .delete, origin: .selection, commandProgressPlacement: nil,
            targets: .init(workspaceID: workspace.id, activeDeleteTabIDs: ids, archivedDeleteTargets: [], stashTabIDs: [], pinTabIDs: [], unpinTabIDs: []),
            promptManager: fixture.prompt
        )
        XCTAssertEqual(Set(fixture.prompt.currentComposeTabs.map(\.id)), try Set([XCTUnwrap(workspace.activeComposeTabID), corrupt.id, dirty.id, chatGhost.id]))
        XCTAssertEqual(try Data(contentsOf: chatFile), chatBytes)
        XCTAssertEqual(fixture.prompt.activeComposeTabID, workspace.activeComposeTabID)
        XCTAssertEqual(try Data(contentsOf: corruptFile), corruptBytes)
        XCTAssertEqual(fixture.manager.composeTab(with: dirty.id)?.promptText, dirty.promptText)
        let saved = try await persistCarrier(fixture)
        XCTAssertEqual(Set(saved.composeTabs.map(\.id)), Set(fixture.prompt.currentComposeTabs.map(\.id)))
    }

    func testRemoveUnavailableLastTabSelectsBlankAndRefusesUnsavedWork() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let pending = fixture.vm.session(for: tabID)
        XCTAssertNil(fixture.vm.captureUnavailableTabRemoval(for: pending))
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))

        missing.draftText = " "
        let refused = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(refused, .refused)
        XCTAssertEqual(missing.draftText, " ")
        missing.draftText = ""
        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .removed)
        let replacement = try XCTUnwrap(fixture.prompt.currentComposeTabs.first)
        XCTAssertEqual(fixture.prompt.currentComposeTabs.count, 1)
        XCTAssertNotEqual(replacement.id, tabID)
        XCTAssertEqual(fixture.prompt.activeComposeTabID, replacement.id)
    }

    func testRemoveUnavailableTabPreservesDisabledCustomPromptOverride() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        workspace.composeTabs[0].contextOverrides.overridePromptText = "Keep my custom prompt"
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))

        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.first?.contextOverrides.overridePromptText, "Keep my custom prompt")
        XCTAssertTrue(fixture.vm.sessions[tabID] === missing)
    }

    func testRemoveUnavailableTabSettlesItsRuntimeIfWorkspacePublicationSupersedesActivation() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        workspace.composeTabs.append(ComposeTabState(name: "Original successor"))
        let workspaceID = workspace.id
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        var other = try makeWorkspace(root: makeRoot())
        other.composeTabs[0].promptText = "Keep the replacement editor"
        let replacement = other
        fixture.manager.workspaces.append(replacement)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))

        let observer = fixture.manager.events.workspacesChanges.sink { [weak manager = fixture.manager, weak prompt = fixture.prompt] proposed in
            MainActor.assumeIsolated {
                guard let manager, manager.activeWorkspaceID == workspaceID,
                      let original = proposed.first(where: { $0.id == workspaceID }),
                      !original.composeTabs.contains(where: { $0.id == tabID })
                else { return }
                manager.activeWorkspace = replacement
                prompt?.loadComposeTabsFromWorkspace(replacement, syncPromptText: true)
            }
        }
        defer { observer.cancel() }

        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .workspaceSaveUnconfirmed)
        XCTAssertNil(fixture.vm.sessions[tabID])
        XCTAssertFalse(fixture.manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace.composeTabs.contains(where: { $0.id == tabID }) ?? true)
        XCTAssertEqual(fixture.manager.activeWorkspaceID, replacement.id)
        XCTAssertEqual(fixture.prompt.currentComposeTabs, replacement.composeTabs)
        XCTAssertEqual(fixture.prompt.promptText, replacement.composeTabs[0].promptText)
    }

    func testRemoveUnavailableTabDetachesDespiteLateAgentDraft() async throws {
        try await assertUnavailableTabPublicationEdit(editsPrompt: false)
    }

    func testRemoveUnavailableTabDoesNotClobberLatePromptEdit() async throws {
        try await assertUnavailableTabPublicationEdit(editsPrompt: true)
    }

    func testRemoveUnavailableTabDoesNotClobberPromptEditDuringSuccessorSelection() async throws {
        try await assertUnavailableTabPublicationEdit(editsPrompt: true, duringSelection: true)
    }

    private func assertUnavailableTabPublicationEdit(editsPrompt: Bool, duringSelection: Bool = false) async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let neighbor = ComposeTabState(name: "Successor", promptText: "Stored successor text")
        var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        workspace.composeTabs.append(neighbor)
        let workspaceID = workspace.id
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let edit = "Late publication edit"
        let observer = fixture.manager.events.workspacesChanges.sink { [weak prompt = fixture.prompt] proposed in
            MainActor.assumeIsolated {
                guard let original = proposed.first(where: { $0.id == workspaceID }),
                      original.composeTabs.map(\.id) == [neighbor.id],
                      original.activeComposeTabID == (duringSelection ? neighbor.id : tabID),
                      prompt?.activeComposeTabID == tabID
                else { return }
                if editsPrompt {
                    prompt?.promptText = edit
                } else {
                    missing.draftText = edit
                }
            }
        }
        defer { observer.cancel() }

        let outcome = await fixture.vm.removeUnavailableTab(target)
        XCTAssertNil(fixture.vm.sessions[tabID])
        XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.map(\.id), [neighbor.id])
        if editsPrompt {
            XCTAssertEqual(outcome, .workspaceSaveUnconfirmed)
            XCTAssertEqual(fixture.prompt.promptText, edit)
        } else {
            XCTAssertEqual(outcome, .removed)
            XCTAssertEqual(fixture.prompt.activeComposeTabID, neighbor.id)
            XCTAssertEqual(fixture.prompt.promptText, neighbor.promptText)
        }
    }

    func testRemoveUnavailableTabDoesNotDetachSameObjectReboundDuringPublication() async throws {
        let root = try makeRoot()
        let tabID = UUID(), originalSessionID = UUID(), replacementSessionID = UUID()
        var workspace = makeWorkspace(root: root, tabID: tabID, sessionID: originalSessionID)
        workspace.composeTabs.append(ComposeTabState(name: "Successor"))
        let workspaceID = workspace.id
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let observer = fixture.manager.events.workspacesChanges.sink { [weak vm = fixture.vm] proposed in
            MainActor.assumeIsolated {
                guard let original = proposed.first(where: { $0.id == workspaceID }),
                      !original.composeTabs.contains(where: { $0.id == tabID }),
                      missing.activeAgentSessionID == originalSessionID
                else { return }
                _ = vm?.test_installPersistentSessionBinding(sessionID: replacementSessionID, on: missing)
            }
        }
        defer { observer.cancel() }

        let outcome = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(outcome, .workspaceSaveUnconfirmed)
        XCTAssertTrue(fixture.vm.sessions[tabID] === missing)
        XCTAssertEqual(missing.activeAgentSessionID, replacementSessionID)
    }

    func testRemoveUnavailableLastTabDoesNotSaveLatePromptAfterBlankChanges() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let workspaceID = workspace.id
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let saves = LifecycleRecorder()
        let saveListener = fixture.manager.addBeforeSaveListener { _ in saves.record("save") }
        defer { fixture.manager.removeBeforeSaveListener(saveListener) }
        let edit = "Late edit while selecting the new blank tab"
        let observer = fixture.manager.events.workspacesChanges.sink { [weak manager = fixture.manager, weak prompt = fixture.prompt] proposed in
            MainActor.assumeIsolated {
                guard let manager, let selected = proposed.first(where: { $0.id == workspaceID }),
                      let blank = selected.composeTabs.first, blank.id != tabID,
                      selected.activeComposeTabID == blank.id, prompt?.promptText != edit
                else { return }
                prompt?.promptText = edit
                var renamed = blank
                renamed.name = "Renamed blank"
                manager.replaceComposeTabCarriers(
                    workspaceID: workspaceID, composeTabs: [renamed], stashedTabs: selected.stashedTabs
                )
            }
        }
        defer { observer.cancel() }

        let outcome = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(outcome, .workspaceSaveUnconfirmed)
        XCTAssertEqual(fixture.prompt.promptText, edit)
        XCTAssertNil(fixture.vm.sessions[tabID])
        XCTAssertTrue(saves.events.isEmpty)
    }

    func testRemoveUnavailableTabDoesNotCancelLoadOfObjectReacquiredDuringDetachment() async throws {
        let root = try makeRoot()
        let tabID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: UUID())
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        let presentation = fixture.vm.runtimeSessionStore.presentation
        let previousSink = presentation.detachedSink
        let load = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        var reacquired = false
        presentation.detachedSink = .init(turnComplete: { _ in }, turnFailed: { _, _ in }, stateChanged: { [weak vm = fixture.vm] in
            guard let vm, vm.sessions[tabID] == nil, !reacquired else { return }
            reacquired = true
            vm.test_replaceSessionForDeferredHydration(tabID: tabID, with: missing)
            missing.persistedLoadTask = load
        })
        defer {
            presentation.detachedSink = previousSink
            load.cancel()
            missing.persistedLoadTask = nil
        }

        let outcome = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(outcome, .workspaceSaveUnconfirmed)
        XCTAssertTrue(reacquired)
        XCTAssertTrue(fixture.vm.sessions[tabID] === missing)
        XCTAssertEqual(missing.persistedLoadTask, load)
        XCTAssertFalse(load.isCancelled)
    }

    func testRemoveUnavailableTabRefusesWhenBoundPayloadReappearsDuringConfirmation() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))

        let file = sessionFile(root: root, sessionID: sessionID)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var recovered = AgentSession(id: sessionID, workspaceID: workspace.id, name: "Recovered", items: [], autoEditEnabled: false)
        recovered.composeTabID = tabID
        let bytes = try JSONEncoder().encode(recovered)
        var restoredFile = false
        let observation = fixture.vm.events.sessionsWillChange.sink {
            guard !restoredFile else { return }
            do {
                try bytes.write(to: file, options: .atomic)
                restoredFile = true
            } catch {
                XCTFail("Could not restore the bound Agent payload: \(error)")
            }
        }
        defer { observation.cancel() }

        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertTrue(restoredFile)
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(fixture.manager.composeTab(with: tabID), target.carrier)
        XCTAssertEqual(fixture.prompt.activeComposeTabID, tabID)
        XCTAssertTrue(fixture.vm.sessions[tabID] === missing)
        XCTAssertEqual(missing.qualifiedRestorationReadiness.terminalFailure, .missingPayload)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testRemoveUnavailableTabConfirmationRefusesAfterRetryRestoresPayload() async throws {
        let root = try makeRoot()
        let tabID = UUID(), sessionID = UUID()
        let workspace = makeWorkspace(root: root, tabID: tabID, sessionID: sessionID)
        let fixture = try await makeUnavailableTabFixture(root: root, workspace: workspace)
        let missing = await fixture.vm.ensureSessionReady(tabID: tabID)
        let target = try XCTUnwrap(fixture.vm.captureUnavailableTabRemoval(for: missing))
        var repaired = AgentSession(id: sessionID, workspaceID: workspace.id, name: "Recovered", items: [], autoEditEnabled: false)
        repaired.composeTabID = tabID
        _ = try await fixture.writer.saveAgentSession(repaired, for: workspace)
        let restored = await fixture.vm.retrySessionRestoration(tabID: tabID)
        XCTAssertTrue(restored)
        let result = await fixture.vm.removeUnavailableTab(target)
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(fixture.prompt.activeComposeTabID, tabID)
        XCTAssertTrue(missing.qualifiedRestorationReadiness.isAuthoritative)
    }

    private func makeUnavailableTabFixture(root: URL, workspace: WorkspaceModel, withOracle: Bool = true, windowID: Int = 1, authority: DomainWorkspaceAuthorityClient? = nil) async throws -> Fixture {
        let fixture = try await makeFixture(root: root, workspace: workspace, withOracle: withOracle, windowID: windowID, authority: authority)
        // The lightweight fixture has no window to adopt the sidebar index owner. The real
        // loader still owns and settles the saved attempt under the installed workspace owner.
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        fixture.vm.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        return fixture
    }

    func testForegroundCreationCannotBlessOrSaveSameUUIDSuccessorAfterActivation() async throws {
        let fixture = try await makeFixture()
        let gate = TestReleaseFence(name: "foreground creation before completion")
        var created: AgentModeViewModel.TabSession?
        fixture.vm.test_afterFreshForegroundSessionCreation = { handle in
            created = handle.session
            await gate.enterAndWait()
        }
        let creation = Task { @MainActor in await fixture.vm.createAndActivateSessionTab() }
        registerGatedCreationCleanup(fixture, gate: gate, creation: creation)
        guard await gate.waitUntilEntered() else { return }
        let original = try XCTUnwrap(created)
        let sessionID = try XCTUnwrap(original.activeAgentSessionID)
        let replacement = AgentModeViewModel.TabSession(tabID: original.tabID)
        fixture.vm.test_replaceSessionForDeferredHydration(tabID: original.tabID, with: replacement)
        _ = fixture.vm.test_installPersistentSessionBinding(sessionID: sessionID, on: replacement, updateWorkspaceMetadata: false)
        replacement.setItemsSilently([.user("Successor history must survive", sequenceIndex: 0)], reason: .testOverride)
        replacement.parentSessionID = UUID()
        let parentID = replacement.parentSessionID
        let revision = replacement.sourceItemsRevision
        gate.release()

        let result = await creation.value
        XCTAssertNil(result)
        XCTAssertTrue(fixture.vm.sessions[original.tabID] === replacement)
        XCTAssertEqual(replacement.items.map(\.text), ["Successor history must survive"])
        XCTAssertEqual(replacement.sourceItemsRevision, revision)
        XCTAssertEqual(replacement.parentSessionID, parentID)
        XCTAssertFalse(replacement.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertNotNil(replacement.restorationAdmissionFailureMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: sessionID).path))
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testForegroundCreationRecognizesItsPayloadSavedBeforeCreationContinuation() async throws {
        let fixture = try await makeFixture()
        var savedTabID: UUID?
        var savedSessionID: UUID?
        fixture.vm.test_afterFreshForegroundSessionCreation = { handle in
            let session = handle.session
            savedTabID = session.tabID
            savedSessionID = session.activeAgentSessionID
            let token = session.currentRestorationBindingToken
            guard session.qualifiedRestorationReadiness.isCreating else {
                return XCTFail("The actual foreground owner must retain its creation claim until configured persistence")
            }
            do {
                try await self.assertPreparingAdmission(fixture, session: session)
            } catch {
                return XCTFail("Preparing foreground admission assertions failed: \(error)")
            }
            let saved = await fixture.vm.commitConfiguredSessionCreation(handle: handle)
            XCTAssertTrue(saved, "The exact configured owner must save before resuming creation")
            XCTAssertEqual(session.currentRestorationBindingToken, token)
            guard case let .authoritative(savedToken, .freshBindingDurablyCreated) = session.qualifiedRestorationReadiness else {
                return XCTFail("The real save must acknowledge this exact fresh binding")
            }
            XCTAssertEqual(savedToken, token)
        }

        let result = await fixture.vm.createAndActivateSessionTab()
        let createdTabID = try XCTUnwrap(result, "An already-acknowledged first save is successful creation")
        XCTAssertEqual(createdTabID, savedTabID)
        let sessionID = try XCTUnwrap(savedSessionID)
        let payloadURL = sessionFile(root: fixture.root, sessionID: sessionID)
        let persisted = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: payloadURL))
        XCTAssertEqual(persisted.id, sessionID)
        XCTAssertEqual(persisted.composeTabID, createdTabID)
        XCTAssertTrue(persisted.toLiveItems().isEmpty)
        XCTAssertEqual(fixture.prompt.currentComposeTabs.count(where: { $0.activeAgentSessionID == sessionID }), 1)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testFreshMCPRejectsGenericAdmissionUntilItsConfiguredOwnerSaves() async throws {
        let fixture = try await makeFixture()
        let originalTabIDs = Set(fixture.prompt.currentComposeTabs.map(\.id))
        var captured: AgentModeViewModel.TabSession?
        fixture.vm.test_setAfterDurableChildTabCreation {
            do {
                let tab = try XCTUnwrap(fixture.prompt.currentComposeTabs.first { !originalTabIDs.contains($0.id) })
                let session = try XCTUnwrap(fixture.vm.sessions[tab.id])
                captured = session
                try await self.assertPreparingAdmission(fixture, session: session)
            } catch {
                XCTFail("Preparing MCP admission assertions failed: \(error)")
            }
        }
        defer { fixture.vm.test_setAfterDurableChildTabCreation(nil) }

        let target = try await fixture.vm.mcpResolveOrCreateSessionTarget(
            tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Configured MCP session",
            expectedWorkspaceID: fixture.workspaceID
        )
        let handle = try XCTUnwrap(target.creationHandle)
        XCTAssertTrue(handle.session === captured)
        XCTAssertTrue(handle.session.qualifiedRestorationReadiness.isCreating)
        let model = "claude-sonnet-4-5"
        try await fixture.vm.mcpConfigureSession(
            tabID: target.tabID, agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: model,
            reasoningEffortRaw: "high", creationHandle: handle
        )
        XCTAssertNil(fixture.vm.captureSessionCreationRetry(for: handle.session))
        let committed = await fixture.vm.commitConfiguredSessionCreation(target: target)
        XCTAssertTrue(committed)
        let sessionID = try XCTUnwrap(target.sessionID)
        let payload = try readPayload(fixture, sessionID: sessionID)
        XCTAssertEqual(payload.agentKind, AgentProviderKind.claudeCode.rawValue)
        XCTAssertEqual(payload.agentModel, model)
        XCTAssertEqual(payload.agentReasoningEffort, "high")
        XCTAssertEqual(payload.composeTabID, target.tabID)
        XCTAssertTrue(payload.toLiveItems().isEmpty)
        XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testConfiguredFirstSaveCanRetryAfterCreationReturnsWithoutChangingOwner() async throws {
        let fixture = try await makeFixture()
        let failed = try await failConfiguredCreation(fixture)
        let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: failed.session))
        XCTAssertNotNil(retry.expectedConfigurationStamp)
        XCTAssertTrue(retry.session === failed.session)
        XCTAssertEqual(retry.bindingToken, failed.session.currentRestorationBindingToken)
        let model = failed.session.selectedModelRaw
        let autoEdit = failed.session.autoEditEnabled
        try await removeWriteObstruction(fixture, sessionID: failed.sessionID)

        let genericSave = await fixture.vm.persistenceRuntime.flushSaveRequired(for: failed.session.tabID, workspaceID: fixture.workspaceID)
        guard case .failure = genericSave else {
            return XCTFail("A ready configured creation still requires its exact owner to save")
        }
        await fixture.vm.persistenceRuntime.flushSave(for: failed.session.tabID)
        guard case .blocked = fixture.vm.submitUserTurn(text: "Do not dispatch before retry", tabID: failed.session.tabID) else {
            return XCTFail("A failed configured first save must keep submission blocked")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: failed.sessionID).path))
        XCTAssertTrue(failed.session.items.isEmpty)

        let committed = await fixture.vm.retrySessionInitialSave(retry)
        XCTAssertTrue(committed)
        let payload = try readPayload(fixture, sessionID: failed.sessionID)
        XCTAssertEqual(payload.agentModel, model)
        XCTAssertEqual(payload.autoEditEnabled, autoEdit)
        XCTAssertTrue(payload.toLiveItems().isEmpty)
        XCTAssertEqual(failed.session.qualifiedRestorationReadiness, .authoritative(retry.bindingToken, .freshBindingDurablyCreated))
        XCTAssertNil(fixture.vm.captureSessionCreationRetry(for: failed.session))
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testConfiguredCreationKeepsItsWriterAcrossTheSaveQueue() async throws {
        for cancelWhileQueued in [false, true] {
            let fixture = try await makeFixture()
            let failed = try await failConfiguredCreation(fixture)
            let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: failed.session))
            try await removeWriteObstruction(fixture, sessionID: failed.sessionID)
            let command = try XCTUnwrap(fixture.vm.runtimeCommand(sessionID: failed.sessionID, requirement: .creation(retry)))
            let writer = command.writer
            let scope = writer.scope
            let runtime = scope.persistence
            XCTAssertEqual(writer.restoration, retry.bindingToken)
            XCTAssertTrue(runtime.queue.begin(sessionID: failed.sessionID))
            let composition = try XCTUnwrap(runtime.composition)
            var entered = false
            final class CreationProbeComposition: AgentSessionPersistenceComposition {
                let base: any AgentSessionPersistenceComposition
                let onCreationCheck: () -> Void

                init(base: any AgentSessionPersistenceComposition, onCreationCheck: @escaping () -> Void) {
                    self.base = base
                    self.onCreationCheck = onCreationCheck
                }

                func workspace() -> (any AgentSessionWorkspaceTarget)? {
                    base.workspace()
                }

                func workspaceWithID(_ id: UUID) -> (any AgentSessionWorkspaceTarget)? {
                    base.workspaceWithID(id)
                }

                func displayName(_ tabID: UUID) -> String {
                    base.displayName(tabID)
                }

                func isSuppressed() -> Bool {
                    base.isSuppressed()
                }

                func bypassesSuppression() -> Bool {
                    base.bypassesSuppression()
                }

                func isPreparedSavedHost() -> Bool {
                    base.isPreparedSavedHost()
                }

                func saveAdmission(_ session: AgentTabSession) -> String? {
                    base.saveAdmission(session)
                }

                func creationIsCurrent(_ handle: AgentSessionCreationHandle) -> Bool {
                    onCreationCheck()
                    return base.creationIsCurrent(handle)
                }

                func admitBinding(_ session: AgentTabSession) -> AgentSessionPersistenceRuntime.Admission? {
                    base.admitBinding(session)
                }

                func isRestoringConfiguration() -> Bool {
                    base.isRestoringConfiguration()
                }

                var canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage? {
                    get { base.canonicalStorage }
                    set { base.canonicalStorage = newValue }
                }

                var canonicalDisplayName: ((any AgentSessionWorkspaceTarget, UUID) -> String?)? {
                    get { base.canonicalDisplayName }
                    set { base.canonicalDisplayName = newValue }
                }
            }
            runtime.composition = CreationProbeComposition(base: composition) { entered = true }
            let beforeDirty = failed.session.isDirty
            let task = Task { @MainActor in await fixture.vm.retrySessionInitialSave(retry) }
            addTeardownBlock { @MainActor in
                if runtime.queue.inFlightSessionIDs.contains(failed.sessionID) {
                    _ = runtime.queue.finish(sessionID: failed.sessionID)
                }
                task.cancel()
                _ = await task.value
            }
            try await AsyncTestWait.waitUntil("configured creation reached its existing save queue") { entered }
            if cancelWhileQueued {
                task.cancel()
            } else {
                let sessions = scope.sessions
                var removed = sessions
                removed.removeValue(forKey: failed.session.tabID)
                scope.replaceSessions(removed)
                scope.replaceSessions(sessions)
                XCTAssertFalse(writer.isCurrent)
                XCTAssertEqual(failed.session.currentRestorationBindingToken, retry.bindingToken)
            }
            XCTAssertFalse(runtime.queue.finish(sessionID: failed.sessionID), "A queued creator cannot invent a follow-up save")
            let committed = await task.value
            XCTAssertFalse(committed)
            XCTAssertEqual(failed.session.isDirty, beforeDirty)
            XCTAssertNil(failed.session.saveDebounceRequestID)
            XCTAssertNotNil(fixture.vm.captureSessionCreationRetry(for: failed.session))
            XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: failed.sessionID).path))
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testConfiguredCreationDoesNotCreditAReacquiredWriterAfterAcknowledgement() async throws {
        let fixture = try await makeFixture()
        let failed = try await failConfiguredCreation(fixture)
        let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: failed.session))
        try await removeWriteObstruction(fixture, sessionID: failed.sessionID)
        let command = try XCTUnwrap(fixture.vm.runtimeCommand(sessionID: failed.sessionID, requirement: .creation(retry)))
        let runtime = command.writer.scope.persistence
        let saver = runtime.saver
        var writes = 0
        var acknowledgements = 0
        runtime.saver = { payload, workspace, count in
            writes += 1
            return try await saver(payload, workspace, count)
        }
        fixture.vm.test_afterConfiguredCreationAcknowledgement = { handle in
            acknowledgements += 1
            XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
            let scope = command.writer.scope
            let sessions = scope.sessions
            var removed = sessions
            removed.removeValue(forKey: handle.session.tabID)
            scope.replaceSessions(removed)
            scope.replaceSessions(sessions)
            XCTAssertFalse(command.writer.isCurrent)
        }
        let committed = await fixture.vm.retrySessionInitialSave(retry)
        XCTAssertFalse(committed, "A durable record does not credit an operation whose writer was replaced")
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(acknowledgements, 1)
        XCTAssertEqual(try readPayload(fixture, sessionID: failed.sessionID).id, failed.sessionID)
        XCTAssertEqual(failed.session.qualifiedRestorationReadiness, .authoritative(retry.bindingToken, .freshBindingDurablyCreated))
        XCTAssertFalse(failed.session.isDirty)
        XCTAssertNil(failed.session.saveDebounceRequestID)
        let staleRetry = await runtime.commitConfiguredCreation(retry, writer: command.writer)
        guard case .deferred = staleRetry else { return XCTFail("The old writer cannot use the durable fast path") }
        let acknowledged = await fixture.vm.commitConfiguredSessionCreation(handle: retry)
        XCTAssertTrue(acknowledged, "Fresh ingress may observe the same durable record without another write")
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(acknowledgements, 1)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testRunStartKeepsItsOriginThroughPreparationAndConfiguredAcknowledgement() async throws {
        for drift in ["none", "republished", "preparationReacquired", "acknowledgementReacquired"] {
            let reacquireAfterAcknowledgement = drift == "acknowledgementReacquired"
            let fixture = try await makeFixture()
            let tabID = try XCTUnwrap(fixture.prompt.currentComposeTabs.first?.id)
            // Obtain the existing scope through an independently admitted identity, without
            // binding the original blank tab or inventing a runtime writer for it.
            let bootstrap = try await fixture.vm.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Scope fixture",
                expectedWorkspaceID: fixture.workspaceID
            )
            let bootstrapHandle = try XCTUnwrap(bootstrap.creationHandle)
            let command = try XCTUnwrap(fixture.vm.runtimeCommand(
                sessionID: XCTUnwrap(bootstrap.sessionID), requirement: .creation(bootstrapHandle)
            ))
            let scope = command.writer.scope
            let runtime = fixture.vm.persistenceRuntime
            let bind = try XCTUnwrap(runtime.composition?.admitBinding)
            let session = try XCTUnwrap(fixture.vm.session(for: tabID, createIfNeeded: true))
            XCTAssertNil(session.activeAgentSessionID)
            session.selectedAgent = .openCode
            var acknowledgements = 0
            var dispatches = 0
            var created: AgentSessionCreationHandle?
            var preparations = 0
            let originalMembership = try XCTUnwrap(scope.membership(of: session))
            let originalSaveRequestGeneration = session.saveRequestGeneration
            runtime.test_afterConfiguredCreationAcknowledgement = { handle in
                acknowledgements += 1
                XCTAssertTrue(handle.session === session)
                XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
                XCTAssertEqual(dispatches, 0)
                if reacquireAfterAcknowledgement {
                    let sessions = scope.sessions
                    var removed = sessions
                    removed.removeValue(forKey: tabID)
                    scope.replaceSessions(removed)
                    scope.replaceSessions(sessions)
                }
            }
            var environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { fixture.workspaceID }, prepareSession: { exact in
                    preparations += 1
                    guard preparations == 1 else { return }
                    XCTAssertTrue(exact === session)
                    let originalBinding = session.currentRestorationBindingToken
                    await Task.yield()
                    if drift == "preparationReacquired" {
                        let sessions = scope.sessions
                        var removed = sessions
                        removed.removeValue(forKey: tabID)
                        scope.replaceSessions(removed)
                        scope.replaceSessions(sessions)
                        XCTAssertFalse(originalMembership.isCurrent)
                    } else if drift == "republished" {
                        let sessions = scope.sessions
                        let sibling = scope.makeSession(tabID: UUID())
                        var republished = sessions
                        republished[sibling.tabID] = sibling
                        scope.replaceSessions(republished)
                        XCTAssertTrue(originalMembership.isCurrent)
                        scope.replaceSessions(sessions)
                        XCTAssertTrue(originalMembership.isCurrent)
                    }
                    XCTAssertEqual(session.currentRestorationBindingToken, originalBinding)
                },
                availabilityFailure: { _ in nil },
                bindSession: { exact in
                    let admission = bind(exact)
                    created = admission?.creation
                    return admission
                },
                providerSwitchRefusal: { _ in "Unexpected provider switch" },
                input: fixture.vm.providerInputRuntime,
                workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
                composition: { preconditionFailure("The fixture intercepts physical provider dispatch") }
            )
            environment.test_startOverride = { exact, _, _ in
                XCTAssertTrue(exact === session)
                XCTAssertEqual(acknowledgements, 1)
                dispatches += 1
                return true
            }
            let outcome = AgentRunStartOutcomeRecorder()
            _ = await scope.startup.start(
                session: session, initialMessage: "Start only after configured persistence", startOutcome: outcome,
                claudeCoordinator: .init(windowID: -1, workspacePathProvider: { _ in nil }),
                links: fixture.vm.linkExecutionRuntime, environment: environment
            )
            if drift == "preparationReacquired" {
                XCTAssertNil(created, "Old preparation must not bind the reacquired blank draft")
                XCTAssertNil(session.activeAgentSessionID)
                XCTAssertEqual(preparations, 1)
                XCTAssertEqual(acknowledgements, 0)
                XCTAssertEqual(session.saveRequestGeneration, originalSaveRequestGeneration)
                XCTAssertNil(session.saveDebounceRequestID)
                XCTAssertEqual(dispatches, 0)
                XCTAssertFalse(outcome.outcome.didStart)
                XCTAssertTrue(fixture.providerRequests.events.isEmpty)
                continue
            }
            let handle = try XCTUnwrap(created)
            XCTAssertEqual(acknowledgements, 1)
            XCTAssertEqual(dispatches, reacquireAfterAcknowledgement ? 0 : 1)
            XCTAssertEqual(outcome.outcome.didStart, !reacquireAfterAcknowledgement)
            XCTAssertEqual(try readPayload(fixture, sessionID: handle.bindingToken.bindingIdentity.sessionID).composeTabID, tabID)
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testExternalMCPStartHonorsPendingStopAfterConfiguredSaveBeforeDispatch() async throws {
        for stopPendingStart in [false, true] {
            let fixture = try await makeFixture()
            let target = try await fixture.vm.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "MCP start save fence",
                expectedWorkspaceID: fixture.workspaceID
            )
            let handle = try XCTUnwrap(target.creationHandle)
            let sessionID = try XCTUnwrap(target.sessionID)
            let gate = TestReleaseFence(name: "external MCP configured save acknowledged")
            var acknowledgements = 0
            var dispatches = 0
            fixture.vm.test_afterConfiguredCreationAcknowledgement = { acknowledged in
                XCTAssertTrue(acknowledged.session === handle.session)
                XCTAssertEqual(acknowledged.bindingToken, handle.bindingToken)
                acknowledgements += 1
                await gate.enterAndWait()
            }
            let starter = Task { @MainActor in
                try await AgentExternalMCPRunStarter.startPreservingCallerBinding(
                    target: target,
                    message: "Dispatch only if the pending start has not been stopped",
                    metadata: .init(connectionID: UUID(), clientName: "configured-save-stop-test", windowID: -1),
                    agentModeVM: fixture.vm,
                    agentRaw: AgentProviderKind.claudeCode.rawValue,
                    modelRaw: "claude-sonnet-4-5",
                    reasoningEffortRaw: "high",
                    dispatchInstruction: { dispatchedSessionID, tabID, _, _, _ in
                        XCTAssertEqual(dispatchedSessionID, sessionID)
                        XCTAssertEqual(tabID, target.tabID)
                        dispatches += 1
                        return .startedRun
                    }
                )
            }
            addTeardownBlock { @MainActor in
                fixture.vm.test_afterConfiguredCreationAcknowledgement = nil
                await fixture.writer.test_setBeforeSessionWriteHook(nil)
                gate.release()
                starter.cancel()
                _ = await starter.result
            }
            guard await gate.waitUntilEntered() else { return }

            // Stop happens after the actual first write is acknowledged, so an unchanged save
            // token cannot incidentally reject startup and conceal a missing producer fence.
            XCTAssertEqual(acknowledgements, 1)
            XCTAssertEqual(dispatches, 0)
            XCTAssertTrue(fixture.vm.sessions[target.tabID] === handle.session)
            XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
            XCTAssertNotNil(handle.session.mcpControlContext)
            XCTAssertTrue(handle.session.mcpFollowUpRunPending)
            XCTAssertNil(handle.session.activeRunOwnership)
            let beforeStop = try readPayload(fixture, sessionID: sessionID)
            XCTAssertEqual(beforeStop.id, sessionID)
            XCTAssertEqual(beforeStop.agentModel, "claude-sonnet-4-5")
            XCTAssertTrue(beforeStop.toLiveItems().isEmpty)
            let pendingFence = AgentRunStartStopFence(session: handle.session)
            if stopPendingStart {
                let binding = try XCTUnwrap(handle.session.persistentSessionBindingIdentity)
                let admission = AgentRunCancellationAdmission(
                    scope: .pendingStart, session: handle.session, binding: binding,
                    expectedOwnership: handle.session.activeRunOwnership, expectedRunID: handle.session.runID,
                    cancellationGeneration: handle.session.stopState.cancellationGeneration,
                    pendingStartFence: pendingFence,
                    validateAndClaim: {
                        fixture.vm.sessions[target.tabID] === handle.session
                            && handle.session.currentRestorationBindingToken == handle.bindingToken
                    }
                )
                XCTAssertTrue(fixture.vm.linkExecutionRuntime.withdrawPendingStartForSessionLink(session: handle.session, admission: admission))
                XCTAssertFalse(handle.session.mcpFollowUpRunPending)
                XCTAssertFalse(pendingFence.permitsStart(of: handle.session))
            } else {
                handle.session.mcpFollowUpRunPending = false
                XCTAssertTrue(pendingFence.permitsStart(of: handle.session), "Clearing presentation state does not withdraw the producer")
            }
            fixture.vm.test_afterConfiguredCreationAcknowledgement = nil
            gate.release()
            let result = await starter.result
            XCTAssertFalse(starter.isCancelled, "The pending Stop must be detected without cancelling the caller task")
            if stopPendingStart {
                guard case let .failure(error) = result else {
                    return XCTFail("A withdrawn startup must not resume dispatch after its configured save")
                }
                XCTAssertTrue(String(describing: error).contains("withdrawn or replaced"), "\(error)")
                XCTAssertEqual(dispatches, 0)
            } else {
                guard case let .success(outcome) = result else {
                    return XCTFail("Unchanged startup must still dispatch: \(result)")
                }
                XCTAssertEqual(outcome.delivery, .startedRun)
                XCTAssertEqual(dispatches, 1)
            }
            XCTAssertEqual(target.recoveryClaim?.state, .accepted)
            XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
            let retained = try readPayload(fixture, sessionID: sessionID)
            XCTAssertEqual(retained.id, sessionID)
            XCTAssertEqual(retained.composeTabID, target.tabID)
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testExternalMCPStartHonorsPendingStopDuringActualAutoEffortJudgment() async throws {
        let fixture = try await makeFixture()
        let gate = TestReleaseFence(name: "external MCP initial auto-effort judgment")
        let client = RestorationInitialEffortJevClient(gate: gate)
        let credentials = JevRouterCredentialService(
            secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend(values: [.jevRouterAPIKey: "fixture-key"])),
            client: client
        )
        guard case .saved = await credentials.validateStoredKey(operationID: UUID()) else {
            return XCTFail("The in-memory fake Jev credential must validate before dispatch")
        }
        let suiteName = "RestorationInitialEffort-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let settings = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: fixture.root.appendingPathComponent("router-settings.json"))
        )
        settings.setAutoEffortEnabled(true)
        let runtime = try AgentTaskRouterRuntime(registrations: [
            .init(
                service: JevDecisionService(credentialService: credentials),
                configuration: JevDecisionService.settingsRegistration(controller: credentials)
            )
        ], demandSource: settings)
        await runtime.reconcileDemand()
        try await AsyncTestWait.waitUntil("initial effort backend readiness") { runtime.isBackendReady(.jev) }
        fixture.vm.modelRouterSettingsStore = settings
        fixture.vm.modelRouterRuntime = runtime
        let target = try await fixture.vm.mcpResolveOrCreateSessionTarget(
            tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "MCP initial effort stop",
            expectedWorkspaceID: fixture.workspaceID
        )
        let handle = try XCTUnwrap(target.creationHandle)
        let sessionID = try XCTUnwrap(target.sessionID)
        let starter = Task { @MainActor in
            try await AgentExternalMCPRunStarter.startPreservingCallerBinding(
                target: target,
                message: "Review the session management implementation for correctness",
                metadata: .init(connectionID: UUID(), clientName: "initial-effort-stop-test", windowID: -1),
                agentModeVM: fixture.vm,
                agentRaw: AgentProviderKind.claudeCode.rawValue,
                modelRaw: "claude-opus-5-5",
                reasoningEffortRaw: "high"
            )
        }
        addTeardownBlock { @MainActor in
            fixture.vm.test_afterConfiguredCreationAcknowledgement = nil
            await fixture.writer.test_setBeforeSessionWriteHook(nil)
            gate.release()
            starter.cancel()
            _ = await starter.result
            fixture.vm.modelRouterRuntime = nil
        }
        guard await gate.waitUntilEntered() else { return }
        let requests = await client.requestCount
        XCTAssertEqual(requests, 1)
        XCTAssertNotNil(handle.session.autoEffortJudgmentID)
        XCTAssertTrue(handle.session.mcpFollowUpRunPending)
        XCTAssertNotNil(handle.session.mcpControlContext)
        XCTAssertNil(handle.session.activeRunOwnership)
        XCTAssertTrue(handle.session.items.isEmpty)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
        XCTAssertEqual(try readPayload(fixture, sessionID: sessionID).agentModel, "claude-opus-5-5")
        let pendingFence = AgentRunStartStopFence(session: handle.session)
        let admission = try AgentRunCancellationAdmission(
            scope: .pendingStart, session: handle.session,
            binding: XCTUnwrap(handle.session.persistentSessionBindingIdentity),
            expectedOwnership: handle.session.activeRunOwnership, expectedRunID: handle.session.runID,
            cancellationGeneration: handle.session.stopState.cancellationGeneration,
            pendingStartFence: pendingFence,
            validateAndClaim: {
                fixture.vm.sessions[target.tabID] === handle.session
                    && handle.session.currentRestorationBindingToken == handle.bindingToken
            }
        )
        XCTAssertTrue(fixture.vm.linkExecutionRuntime.withdrawPendingStartForSessionLink(session: handle.session, admission: admission))
        XCTAssertFalse(pendingFence.permitsStart(of: handle.session))
        gate.release()
        let result = await starter.result

        XCTAssertFalse(starter.isCancelled, "Stop must withdraw the producer without cancelling the external request")
        guard case let .failure(error) = result else {
            return XCTFail("The original producer must recheck Stop after the actual effort await")
        }
        XCTAssertTrue(String(describing: error).contains("withdrawn or replaced"), "\(error)")
        XCTAssertNil(handle.session.autoEffortJudgmentID)
        XCTAssertTrue(handle.session.items.isEmpty, "The stopped producer must not append its first user row")
        XCTAssertNil(handle.session.runID)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty, "The stopped producer must not reach a provider factory")
        XCTAssertEqual(target.recoveryClaim?.state, .accepted)
        XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
        let retained = try readPayload(fixture, sessionID: sessionID)
        XCTAssertEqual(retained.composeTabID, target.tabID)
        XCTAssertTrue(retained.toLiveItems().isEmpty)
    }

    func testScheduledSaveDuringConfiguredWritePreservesAcknowledgementAndReopensPayload() async throws {
        guard !AppLaunchConfiguration.current.suppressesAgentSessionPersistence else {
            return XCTFail("This regression requires persistence enabled so scheduleSave reaches its creation guard")
        }
        let fixture = try await makeFixture()
        let gate = TestReleaseFence(name: "configured first payload writer")
        let sessionFolder = fixture.root.appendingPathComponent("AgentSessions").resolvingSymlinksInPath().standardizedFileURL
        var captured: AgentSessionCreationHandle?
        fixture.vm.test_afterFreshForegroundSessionCreation = { captured = $0 }
        await fixture.writer.test_setBeforeSessionWriteHook { url in
            guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == sessionFolder.path else { return }
            await gate.enterAndWait()
        }
        let creation = Task { @MainActor in await fixture.vm.createAndActivateSessionTab() }
        registerGatedCreationCleanup(fixture, gate: gate, creation: creation)
        guard await gate.waitUntilEntered() else { return }
        let handle = try XCTUnwrap(captured)
        let sessionID = try XCTUnwrap(handle.session.activeAgentSessionID)
        let generation = handle.session.saveRequestGeneration
        XCTAssertNotNil(fixture.vm.captureSessionCreationRetry(for: handle.session))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: sessionID).path))

        fixture.vm.persistenceRuntime.scheduleSave(for: handle.session.tabID)
        XCTAssertEqual(handle.session.saveRequestGeneration, generation, "A generic scheduling request must not invalidate the owned write")
        XCTAssertNil(handle.session.saveDebounceTask)
        fixture.vm.test_afterFreshForegroundSessionCreation = nil
        await fixture.writer.test_setBeforeSessionWriteHook(nil)
        gate.release()
        let result = await creation.value

        XCTAssertEqual(result, handle.session.tabID)
        XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
        let payload = try readPayload(fixture, sessionID: sessionID)
        XCTAssertEqual(payload.composeTabID, handle.session.tabID)
        XCTAssertTrue(payload.toLiveItems().isEmpty)
        let reopened = try await reopen(fixture)
        let restored = await reopened.vm.ensureSessionReady(tabID: handle.session.tabID)
        XCTAssertEqual(restored.activeAgentSessionID, sessionID)
        guard case .authoritative(_, .persistedPayloadApplied) = restored.qualifiedRestorationReadiness else {
            return XCTFail("The acknowledged file must supply authority to a fresh runtime")
        }
        XCTAssertTrue(restored.items.isEmpty)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        XCTAssertTrue(reopened.providerRequests.events.isEmpty)
    }

    func testConfiguredSaveAcknowledgesOnlyItsCurrentStoragePlacement() async throws {
        for changesPlacement in [false, true] {
            let fixture = try await makeFixture()
            let gate = TestReleaseFence(name: "configured payload before storage placement change")
            let sessionFolder = fixture.root.appendingPathComponent("AgentSessions").resolvingSymlinksInPath().standardizedFileURL
            var captured: AgentSessionCreationHandle?
            fixture.vm.test_afterFreshForegroundSessionCreation = { captured = $0 }
            await fixture.writer.test_setBeforeSessionWriteHook { url in
                guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == sessionFolder.path else { return }
                await gate.enterAndWait()
            }
            let creation = Task { @MainActor in await fixture.vm.createAndActivateSessionTab() }
            registerGatedCreationCleanup(fixture, gate: gate, creation: creation)
            guard await gate.waitUntilEntered() else { return }
            let handle = try XCTUnwrap(captured)
            let sessionID = try XCTUnwrap(handle.session.activeAgentSessionID)
            let sourceRevision = handle.session.sourceItemsRevision
            let saveGeneration = handle.session.saveRequestGeneration
            let workspaceIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            let destinationRoot = changesPlacement
                ? fixture.root.appendingPathComponent("relocated", isDirectory: true)
                : fixture.root.appendingPathComponent(".", isDirectory: true)
            fixture.manager.workspaces[workspaceIndex].name = "Renamed while saving"
            fixture.manager.workspaces[workspaceIndex].customStoragePath = destinationRoot
            XCTAssertTrue(fixture.vm.sessions[handle.session.tabID] === handle.session)
            XCTAssertEqual(handle.session.currentRestorationBindingToken, handle.bindingToken)
            XCTAssertEqual(handle.session.sourceItemsRevision, sourceRevision)
            XCTAssertEqual(handle.session.saveRequestGeneration, saveGeneration)
            fixture.vm.test_afterFreshForegroundSessionCreation = nil
            await fixture.writer.test_setBeforeSessionWriteHook(nil)
            gate.release()
            let result = await creation.value

            let originalURL = sessionFile(root: fixture.root, sessionID: sessionID)
            let originalBytes = try Data(contentsOf: originalURL)
            let payload = try JSONDecoder().decode(AgentSession.self, from: originalBytes)
            XCTAssertEqual(payload.id, sessionID, "The original placement really committed a payload")
            XCTAssertEqual(payload.composeTabID, handle.session.tabID)
            if changesPlacement {
                XCTAssertNil(result, "An old-root write cannot acknowledge the current storage placement")
                XCTAssertTrue(handle.session.isDirty)
                XCTAssertTrue(handle.session.qualifiedRestorationReadiness.isCreating)
                XCTAssertFalse(handle.session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertNotNil(handle.session.operationAdmissionFailureMessage)
                let destinationURL = sessionFile(root: destinationRoot, sessionID: sessionID)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path))
                let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: handle.session))
                let retried = await fixture.vm.retrySessionInitialSave(retry)
                XCTAssertTrue(retried, "The same prepared configuration can be saved at its current placement")
                XCTAssertEqual(try Data(contentsOf: originalURL), originalBytes, "Do not delete or rewrite the already committed old-root file")
                let currentPayload = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: destinationURL))
                XCTAssertEqual(currentPayload.id, sessionID)
                XCTAssertEqual(currentPayload.composeTabID, handle.session.tabID)
            } else {
                XCTAssertEqual(result, handle.session.tabID, "A rename and normalized path with the same placement must still acknowledge")
            }
            XCTAssertFalse(handle.session.isDirty)
            XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testOrdinarySaveAtOldStoragePlacementLeavesCurrentSessionDirtyUntilResaved() async throws {
        let fixture = try await makeFixture()
        let created = await fixture.vm.createAndActivateSessionTab()
        let tabID = try XCTUnwrap(created)
        let session = try XCTUnwrap(fixture.vm.sessions[tabID])
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        let binding = try XCTUnwrap(session.currentRestorationBindingToken)
        let localItem = AgentChatItem.user("Keep this local message at the current placement", sequenceIndex: 0)
        session.appendItem(localItem)
        session.saveDebounceTask?.cancel()
        session.saveDebounceTask = nil
        let originalURL = sessionFile(root: fixture.root, sessionID: sessionID)
        let destinationRoot = fixture.root.appendingPathComponent("relocated", isDirectory: true)
        let destinationURL = sessionFile(root: destinationRoot, sessionID: sessionID)
        let firstWrite = TestReleaseFence(name: "ordinary save at original storage placement")
        let retryWrite = TestReleaseFence(name: "ordinary retry at current storage placement")
        await fixture.writer.test_setBeforeSessionWriteHook { url in
            if url.standardizedFileURL == originalURL.standardizedFileURL {
                await firstWrite.enterAndWait()
            } else if url.standardizedFileURL == destinationURL.standardizedFileURL {
                // An automatic retry must not repair the state before the first result is asserted.
                await retryWrite.enterAndWait()
            }
        }
        let saving = Task { @MainActor in
            await fixture.vm.persistenceRuntime.flushSaveRequired(for: tabID, workspaceID: fixture.workspaceID)
        }
        addTeardownBlock { @MainActor in
            await fixture.writer.test_setBeforeSessionWriteHook(nil)
            firstWrite.release()
            retryWrite.release()
            _ = await saving.value
            let scheduled = session.saveDebounceTask
            scheduled?.cancel()
            session.saveDebounceTask = nil
            await scheduled?.value
        }
        guard await firstWrite.waitUntilEntered() else { return }
        let workspaceIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
        fixture.manager.workspaces[workspaceIndex].customStoragePath = destinationRoot
        XCTAssertEqual(session.currentRestorationBindingToken, binding)
        firstWrite.release()
        let result = await saving.value
        guard case .failure = result else { return XCTFail("The completed old-root write must defer current-placement success") }
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(session.items.map(\.id), [localItem.id])
        XCTAssertEqual(try readPayload(fixture, sessionID: sessionID).toLiveItems().map(\.id), [localItem.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path))

        await fixture.writer.test_setBeforeSessionWriteHook(nil)
        let scheduled = session.saveDebounceTask
        scheduled?.cancel()
        session.saveDebounceTask = nil
        retryWrite.release()
        await scheduled?.value
        let retried = await fixture.vm.persistenceRuntime.flushSaveRequired(for: tabID, workspaceID: fixture.workspaceID)
        guard case .success = retried else { return XCTFail("The current placement must remain saveable: \(retried)") }
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(session.currentRestorationBindingToken, binding)
        let currentPayload = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: destinationURL))
        XCTAssertEqual(currentPayload.toLiveItems().map(\.id), [localItem.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
    }

    func testConfigurationMutationDuringWriterAwaitCannotAcknowledgeOrReplacePreparedPayload() async throws {
        guard !AppLaunchConfiguration.current.suppressesAgentSessionPersistence else {
            return XCTFail("This regression requires persistence enabled")
        }
        for mutation in ConfigurationMutation.allCases {
            let fixture = try await makeFixture()
            let gate = TestReleaseFence(name: "configured payload before \(mutation) mutation")
            let sessionFolder = fixture.root.appendingPathComponent("AgentSessions").resolvingSymlinksInPath().standardizedFileURL
            var captured: AgentSessionCreationHandle?
            fixture.vm.test_afterFreshForegroundSessionCreation = { captured = $0 }
            await fixture.writer.test_setBeforeSessionWriteHook { url in
                guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == sessionFolder.path else { return }
                await gate.enterAndWait()
            }
            let creation = Task { @MainActor in await fixture.vm.createAndActivateSessionTab() }
            registerGatedCreationCleanup(fixture, gate: gate, creation: creation)
            guard await gate.waitUntilEntered() else { return }
            let handle = try XCTUnwrap(captured)
            let sessionID = try XCTUnwrap(handle.session.activeAgentSessionID)
            let originalModel = handle.session.selectedModelRaw
            let originalParameters = handle.session.acpModelParameterSelections
            let originalAutoEdit = handle.session.autoEditEnabled
            let generation = handle.session.saveRequestGeneration
            mutateConfiguration(mutation, on: handle.session)
            XCTAssertEqual(handle.session.saveRequestGeneration, generation, "This must exercise the configuration fence, independently of scheduling")
            fixture.vm.test_afterFreshForegroundSessionCreation = nil
            await fixture.writer.test_setBeforeSessionWriteHook(nil)
            gate.release()

            let result = await creation.value
            XCTAssertNil(result, "\(mutation)")
            XCTAssertTrue(handle.session.qualifiedRestorationReadiness.isCreating, "\(mutation)")
            XCTAssertFalse(handle.session.qualifiedRestorationReadiness.isAuthoritative, "\(mutation)")
            let payloadURL = sessionFile(root: fixture.root, sessionID: sessionID)
            let originalBytes = try Data(contentsOf: payloadURL)
            let payload = try JSONDecoder().decode(AgentSession.self, from: originalBytes)
            XCTAssertEqual(payload.agentModel, originalModel, "\(mutation)")
            XCTAssertEqual(payload.acpModelParameterSelections, originalParameters, "\(mutation)")
            XCTAssertEqual(payload.autoEditEnabled, originalAutoEdit, "\(mutation)")
            let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: handle.session))
            let retried = await fixture.vm.retrySessionInitialSave(retry)
            XCTAssertFalse(retried, "\(mutation)")
            XCTAssertEqual(try Data(contentsOf: payloadURL), originalBytes, "Retry must preserve the originally prepared bytes: \(mutation)")
            XCTAssertTrue(handle.session.items.isEmpty, "\(mutation)")
            XCTAssertTrue(fixture.providerRequests.events.isEmpty, "\(mutation)")
        }
    }

    func testConfiguredRetryRejectsModelParametersAndAutoEditMutations() async throws {
        for mutation in ConfigurationMutation.allCases {
            let fixture = try await makeFixture()
            let failed = try await failConfiguredCreation(fixture)
            let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: failed.session))
            try await removeWriteObstruction(fixture, sessionID: failed.sessionID)
            mutateConfiguration(mutation, on: failed.session)

            let committed = await fixture.vm.retrySessionInitialSave(retry)
            XCTAssertFalse(committed, "Retry must preserve the failed configured payload: \(mutation)")
            let recaptured = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: failed.session))
            XCTAssertEqual(recaptured.expectedConfigurationStamp, retry.expectedConfigurationStamp)
            let recapturedResult = await fixture.vm.retrySessionInitialSave(recaptured)
            XCTAssertFalse(recapturedResult, "A rerendered Retry control must not capture a new payload: \(mutation)")
            XCTAssertFalse(failed.session.qualifiedRestorationReadiness.isAuthoritative, "\(mutation)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: failed.sessionID).path), "\(mutation)")
            XCTAssertTrue(failed.session.items.isEmpty, "\(mutation)")
            XCTAssertTrue(fixture.providerRequests.events.isEmpty, "\(mutation)")
        }
    }

    func testConfiguredRetryRefusesSameUUIDReplacementAndSameObjectRebind() async throws {
        for replaceRuntime in [true, false] {
            let fixture = try await makeFixture()
            let failed = try await failConfiguredCreation(fixture)
            let retry = try XCTUnwrap(fixture.vm.captureSessionCreationRetry(for: failed.session))
            try await removeWriteObstruction(fixture, sessionID: failed.sessionID)
            let successor: AgentModeViewModel.TabSession
            if replaceRuntime {
                successor = AgentModeViewModel.TabSession(tabID: failed.session.tabID)
                fixture.vm.test_replaceSessionForDeferredHydration(tabID: successor.tabID, with: successor)
            } else {
                successor = failed.session
                _ = fixture.vm.test_installPersistentSessionBinding(sessionID: nil, on: successor, updateWorkspaceMetadata: false)
            }
            _ = fixture.vm.test_installPersistentSessionBinding(sessionID: failed.sessionID, on: successor, updateWorkspaceMetadata: false)
            XCTAssertEqual(successor.activeAgentSessionID, failed.sessionID)
            if !replaceRuntime {
                XCTAssertNotEqual(successor.currentRestorationBindingToken, retry.bindingToken)
            }
            successor.setItemsSilently([.user("Retain successor history", sequenceIndex: 0)], reason: .testOverride)
            let revision = successor.sourceItemsRevision

            let committed = await fixture.vm.retrySessionInitialSave(retry)
            XCTAssertFalse(committed)
            XCTAssertTrue(fixture.vm.sessions[successor.tabID] === successor)
            XCTAssertEqual(successor.items.map(\.text), ["Retain successor history"])
            XCTAssertEqual(successor.sourceItemsRevision, revision)
            XCTAssertFalse(successor.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: failed.sessionID).path))
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    func testCancellationBeforeAndAfterConfiguredAcknowledgementPreservesDurabilityBoundary() async throws {
        for cancelAfterAcknowledgement in [false, true] {
            let fixture = try await makeFixture()
            var captured: AgentSessionCreationHandle?
            fixture.vm.test_afterFreshForegroundSessionCreation = { handle in
                captured = handle
                if !cancelAfterAcknowledgement {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            fixture.vm.test_afterConfiguredCreationAcknowledgement = { handle in
                XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
                if cancelAfterAcknowledgement {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            let creation = Task { @MainActor in await fixture.vm.createAndActivateSessionTab() }
            let result = await creation.value
            XCTAssertTrue(creation.isCancelled, "The owner must cross the tested boundary with cancellation set")
            let handle = try XCTUnwrap(captured)
            let sessionID = try XCTUnwrap(handle.session.activeAgentSessionID)
            if cancelAfterAcknowledgement {
                let payload = try readPayload(fixture, sessionID: sessionID)
                XCTAssertEqual(payload.composeTabID, handle.session.tabID)
                XCTAssertTrue(payload.toLiveItems().isEmpty)
                XCTAssertEqual(handle.session.qualifiedRestorationReadiness, .authoritative(handle.bindingToken, .freshBindingDurablyCreated))
            } else {
                XCTAssertNil(result)
                guard let state = handle.session.creationState,
                      case .failedBeforeConfiguration = state.phase
                else {
                    return XCTFail("A cancelled creator must retain failed preparation, not wait forever")
                }
                XCTAssertFalse(handle.session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertNotNil(handle.session.operationAdmissionFailureMessage)
                XCTAssertNil(fixture.vm.captureSessionCreationRetry(for: handle.session))
                XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: sessionID).path))
            }
            XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        }
    }

    private enum ConfigurationMutation: CaseIterable { case model, parameters, autoEdit }

    private func mutateConfiguration(_ mutation: ConfigurationMutation, on session: AgentModeViewModel.TabSession) {
        switch mutation {
        case .model:
            session.selectedModelRaw += "-changed"
        case .parameters:
            session.acpModelParameterSelections = [.init(
                providerID: .openCode, baseModelRaw: "vendor/model", kind: .thinking,
                configID: "effort", valueRaw: "high"
            )]
        case .autoEdit:
            session.autoEditEnabled.toggle()
        }
    }

    private func registerGatedCreationCleanup(_ fixture: Fixture, gate: TestReleaseFence, creation: Task<UUID?, Never>) {
        addTeardownBlock { @MainActor in
            fixture.vm.test_afterFreshForegroundSessionCreation = nil
            fixture.vm.test_afterConfiguredCreationAcknowledgement = nil
            fixture.vm.test_setAfterDurableChildTabCreation(nil)
            await fixture.writer.test_setBeforeSessionWriteHook(nil)
            gate.release()
            creation.cancel()
            _ = await creation.value
        }
    }

    private func assertPreparingAdmission(_ fixture: Fixture, session: AgentModeViewModel.TabSession) async throws {
        XCTAssertTrue(session.qualifiedRestorationReadiness.isCreating)
        XCTAssertNil(fixture.vm.captureSessionCreationRetry(for: session))
        let blocker = try XCTUnwrap(session.operationAdmissionFailureMessage)
        let requiredSave = await fixture.vm.persistenceRuntime.flushSaveRequired(for: session.tabID, workspaceID: fixture.workspaceID)
        guard case let .failure(error) = requiredSave else {
            return XCTFail("Generic required save must reject a preparing creation")
        }
        XCTAssertEqual(error.message, blocker)
        session.isDirty = true
        await fixture.vm.persistenceRuntime.flushSave(for: session.tabID)
        let submission = fixture.vm.submitUserTurn(text: "Do not dispatch while preparing", tabID: session.tabID)
        guard case let .blocked(message) = submission else {
            return XCTFail("A preparing creation must reject submission before admitting a user row")
        }
        XCTAssertEqual(message, blocker)
        let directRun = await fixture.vm.startAgentRun(tabID: session.tabID, initialMessage: "Do not dispatch")
        guard case let .failed(message)? = directRun else {
            return XCTFail("A preparing creation must reject direct provider admission")
        }
        XCTAssertEqual(message, blocker)
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: sessionID).path))
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertNil(session.runID)
        XCTAssertFalse(session.runState.isActive)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isCreating)
        XCTAssertNil(fixture.vm.captureSessionCreationRetry(for: session))
    }

    private func failConfiguredCreation(_ fixture: Fixture) async throws -> (session: AgentModeViewModel.TabSession, sessionID: UUID) {
        let initialTabIDs = Set(fixture.prompt.currentComposeTabs.map(\.id))
        let sessionFolder = fixture.root.appendingPathComponent("AgentSessions").resolvingSymlinksInPath().standardizedFileURL
        await fixture.writer.test_setBeforeSessionWriteHook { url in
            guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == sessionFolder.path else { return }
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? Data("retained obstruction".utf8).write(to: url.appendingPathComponent("keep"))
        }
        let result = await fixture.vm.createAndActivateSessionTab()
        XCTAssertNil(result)
        let tab = try XCTUnwrap(fixture.prompt.currentComposeTabs.first { !initialTabIDs.contains($0.id) })
        let session = try XCTUnwrap(fixture.vm.sessions[tab.id])
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionFile(root: fixture.root, sessionID: sessionID).appendingPathComponent("keep").path))
        XCTAssertTrue(session.qualifiedRestorationReadiness.isCreating)
        XCTAssertFalse(session.qualifiedRestorationReadiness.isAuthoritative)
        return (session, sessionID)
    }

    private func removeWriteObstruction(_ fixture: Fixture, sessionID: UUID) async throws {
        await fixture.writer.test_setBeforeSessionWriteHook(nil)
        try FileManager.default.removeItem(at: sessionFile(root: fixture.root, sessionID: sessionID))
    }

    private func readPayload(_ fixture: Fixture, sessionID: UUID) throws -> AgentSession {
        try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: sessionFile(root: fixture.root, sessionID: sessionID)))
    }

    private func assertUnavailableAdmissionPreservesPayload(
        _ fixture: Fixture, session: AgentModeViewModel.TabSession, expectedBytes: Data?,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let sessionID = try XCTUnwrap(session.activeAgentSessionID, file: file, line: line)
        let failure = try XCTUnwrap(session.restorationAdmissionFailureMessage, file: file, line: line)
        let workspace = try XCTUnwrap(fixture.manager.activeWorkspace, file: file, line: line)
        let originalItems = session.items.map(\.id)
        session.draftText = "Keep this unsent local draft"
        guard case let .blocked(message) = fixture.vm.submitUserTurn(text: session.draftText, tabID: session.tabID) else {
            return XCTFail("Unavailable restored session must reject local submission", file: file, line: line)
        }
        XCTAssertEqual(message, failure, file: file, line: line)
        let route = await fixture.vm.activateRoutedAgentSession(tabID: session.tabID, sessionID: sessionID, workspace: workspace)
        XCTAssertEqual(route, .sessionNotFound, file: file, line: line)
        guard case let .failed(message)? = await fixture.vm.startAgentRun(tabID: session.tabID, initialMessage: "Do not dispatch") else {
            return XCTFail("Direct provider admission must report restoration failure", file: file, line: line)
        }
        XCTAssertEqual(message, failure, file: file, line: line)

        let candidate = try XCTUnwrap(fixture.vm.agentSessionLinkCandidate(
            tabID: session.tabID, sessionID: sessionID, tabName: "Unavailable", isWindowClosing: false
        ), file: file, line: line)
        XCTAssertTrue(fixture.vm.linkExecutionRuntime.agentSessionLinkLiveSession(matching: candidate) === session, file: file, line: line)
        let request = AgentSessionLinkSendRequest(
            linkID: UUID(), linkGeneration: 1,
            observerEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID(), windowID: 2),
            observerDisplayName: "Observer", message: "Do not append attributed history", workflow: nil
        )
        var authorizationCommits = 0
        let delivery = await fixture.vm.linkExecutionRuntime.agentSessionLinkPerformSend(
            to: candidate, request: request,
            liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
            commitAuthorization: { authorizationCommits += 1
                return .committed
            }
        )
        guard case .blocked(.targetRestoreUnavailable) = delivery else {
            return XCTFail("Oversight delivery must reject unavailable restoration", file: file, line: line)
        }
        XCTAssertEqual(authorizationCommits, 0, file: file, line: line)
        // Both shortcuts matter: a clean carrier must not acknowledge required persistence, and
        // a later setting/draft mutation must not make the same unavailable session overwriteable.
        for dirty in [false, true] {
            session.isDirty = dirty
            let flush = await fixture.vm.persistenceRuntime.flushSaveRequired(for: session.tabID, workspaceID: workspace.id)
            guard case let .failure(error) = flush else {
                return XCTFail("Unavailable restoration must reject required save even when clean", file: file, line: line)
            }
            XCTAssertEqual(error.message, failure, file: file, line: line)
        }
        XCTAssertEqual(session.items.map(\.id), originalItems, file: file, line: line)
        XCTAssertEqual(session.draftText, "Keep this unsent local draft", file: file, line: line)
        XCTAssertFalse(session.qualifiedRestorationReadiness.isAuthoritative, file: file, line: line)
        XCTAssertTrue(fixture.providerRequests.events.isEmpty, file: file, line: line)
        let payloadURL = sessionFile(root: fixture.root, sessionID: sessionID)
        if let expectedBytes {
            XCTAssertEqual(try Data(contentsOf: payloadURL), expectedBytes, file: file, line: line)
        } else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: payloadURL.path), file: file, line: line)
        }
    }

    private struct Fixture {
        let root: URL
        let workspaceID: UUID
        let writer: AgentSessionDataService
        let vm: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let prompt: PromptViewModel
        let providerRequests: LifecycleRecorder
        let oracle: OracleViewModel?
    }

    private func makeRoot() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RestorationAdmission-\(UUID())")
        let root = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return root
    }

    private func makeWorkspace(root: URL, tabID: UUID = UUID(), sessionID: UUID? = nil) -> WorkspaceModel {
        WorkspaceModel(
            name: "Restoration admission", repoPaths: [], customStoragePath: root,
            composeTabs: [ComposeTabState(id: tabID, name: "Original", activeAgentSessionID: sessionID)], activeComposeTabID: tabID
        )
    }

    private func makeFixture(root suppliedRoot: URL? = nil, workspace suppliedWorkspace: WorkspaceModel? = nil, withOracle: Bool = false, windowID: Int = 1, authority: DomainWorkspaceAuthorityClient? = nil) async throws -> Fixture {
        let root = try suppliedRoot ?? makeRoot()
        let workspace = suppliedWorkspace ?? makeWorkspace(root: root)
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let queries = AIQueriesService(keyManager: keys)
        let api = APISettingsViewModel(aiQueriesService: queries, keyManager: keys, loadStoredDataOnInit: false)
        let prompt = PromptViewModel(fileManager: files, apiSettingsViewModel: api, windowID: -1, settingsManager: WindowSettingsManager(windowID: -1))
        let manager = WorkspaceManagerViewModel(fileManager: files, promptViewModel: prompt, domainWorkspaceAuthorityClient: authority, performInitialWorkspaceActivation: false)
        await manager.awaitInitialized()
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        prompt.loadComposeTabsFromWorkspace(workspace)
        let oracle = withOracle ? OracleViewModel(aiQueriesService: queries, promptViewModel: prompt, workspaceManager: manager, chatData: ChatDataService()) : nil
        let requests = LifecycleRecorder()
        let vm = AgentModeViewModel(
            testWindowID: windowID, testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                requests.record("codex")
                return LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            claudeControllerFactory: { _, _, _, _ in
                requests.record("claude")
                return MonitorFakeNativeController()
            },
            headlessProviderFactory: { _, _ in
                requests.record("headless")
                return AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
            },
            acpProviderFactory: { _, _ in requests.record("acp-provider")
                throw CocoaError(.featureUnsupported)
            },
            acpControllerFactory: { _, _ in requests.record("acp-controller")
                throw CocoaError(.featureUnsupported)
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { false }, testOracleViewModel: oracle
        )
        vm.workspaceManager = manager
        vm.promptManager = prompt
        let writer = AgentSessionDataService()
        vm.test_setAgentSessionSaver { session, owningWorkspace, count in
            try await writer.saveAgentSession(
                session, for: owningWorkspace, preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: count
            )
        }
        vm.completeAgentSessionLinkDiscoveryEpoch(vm.beginAgentSessionLinkDiscoveryEpoch(workspaceID: workspace.id))
        let fixture = Fixture(root: root, workspaceID: workspace.id, writer: writer, vm: vm, manager: manager, prompt: prompt, providerRequests: requests, oracle: oracle)
        addTeardownBlock { @MainActor in
            vm.test_afterFreshForegroundSessionCreation = nil
            vm.test_afterConfiguredCreationAcknowledgement = nil
            vm.test_setAfterDurableChildTabCreation(nil)
            await writer.test_setBeforeSessionWriteHook(nil)
            for session in vm.sessions.values {
                session.saveDebounceTask?.cancel()
            }
            await vm.test_retireAndCancelFixture()
            manager.prepareForWindowClose()
        }
        return fixture
    }

    private func persistCarrier(_ fixture: Fixture) async throws -> WorkspaceModel {
        fixture.manager.markWorkspaceDirty()
        let result = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
            workspaceID: fixture.workspaceID, source: WorkspaceSaveSource("restorationAdmissionTest")
        )
        guard case .persisted = result else {
            throw NSError(domain: "RestorationAdmissionTests.carrierSave", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(result)"])
        }
        let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
        return try WorkspaceManagerViewModel.loadWorkspaceFromFile(
            at: fixture.manager.workspaceFileURL(for: workspace), scheduleNormalizationWriteback: false
        )
    }

    private func reopen(_ fixture: Fixture) async throws -> Fixture {
        let workspace = try await persistCarrier(fixture)
        await disposeForFreshRuntimeReopen(fixture)
        return try await makeFixture(root: fixture.root, workspace: workspace)
    }

    private func disposeForFreshRuntimeReopen(_ fixture: Fixture) async {
        fixture.vm.test_afterFreshForegroundSessionCreation = nil
        fixture.vm.test_afterConfiguredCreationAcknowledgement = nil
        fixture.vm.test_setAfterDurableChildTabCreation(nil)
        await fixture.writer.test_setBeforeSessionWriteHook(nil)
        for session in fixture.vm.sessions.values {
            session.saveDebounceTask?.cancel()
        }
        await fixture.vm.test_retireAndCancelFixture()
        fixture.manager.prepareForWindowClose()
        // These cases model a fresh runtime reading only durable state, not a second live host.
        // The fixture and its XCTest teardown retain the old VM past close, so explicitly discard
        // its drained objects as process disposal would. Do not save or grant restoration proof here.
        let retiredSessionIDs = fixture.vm.sessions.values.compactMap(\.activeAgentSessionID)
        for tabID in Array(fixture.vm.sessions.keys) {
            fixture.vm.test_removeSession(tabID: tabID)
        }
        for sessionID in retiredSessionIDs {
            guard case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(
                workspaceID: fixture.workspaceID, sessionID: sessionID
            ) else {
                XCTFail("A fresh-runtime reopen must not inherit a retained in-memory writer")
                continue
            }
        }
    }

    private func sessionFile(root: URL, sessionID: UUID) -> URL {
        root.appendingPathComponent("AgentSessions").appendingPathComponent("AgentSession-\(sessionID.uuidString).json")
    }
}

private actor RestorationInitialEffortJevClient: JevRoutingClientProtocol {
    let gate: TestReleaseFence
    private(set) var requestCount = 0

    init(gate: TestReleaseFence) {
        self.gate = gate
    }

    func listModels(apiKey _: String, timeout _: Duration) -> JevModelList {
        .init(models: [.init(name: "jev-latest")])
    }

    func judge(request: JevRoutingWireRequest, apiKey _: String, timeout _: Duration) async -> JevRoutingWireResponse {
        requestCount += 1
        await gate.enterAndWait()
        let choices = request.questions["effort"]?.criteria.keys.sorted() ?? []
        let chosen = choices.first ?? "high"
        return .init(
            model: JevRouterCredentialService.pinnedModel,
            answers: ["effort": .init(
                type: "choice", choice: chosen,
                probabilities: Dictionary(uniqueKeysWithValues: choices.map { ($0, $0 == chosen ? 1.0 : 0.0) }),
                confidence: 1.0
            )],
            usage: .init(inputTokens: 1, outputTokens: 1)
        )
    }
}

final class LegacyWorkspaceSessionMigrationTests: XCTestCase {
    @MainActor
    func testMissingConversationRejectsWriterInAnotherScope() {
        let store = AgentSessionRuntimeStore()
        let local = store.makeScope()
        let other = store.makeScope()
        let workspace = UUID(), tab = UUID(), id = UUID()
        func permitsRestore() -> Bool {
            LegacyWorkspaceSessionMigration.permitsRestore(tabID: tab, sessionID: id, workspaceID: workspace, in: local)
        }
        XCTAssertTrue(permitsRestore())
        let writer = other.makeSession(tabID: tab)
        writer.installPersistentSessionBinding(.init(tabID: tab, sessionID: id, workspaceID: workspace))
        other.installSession(writer)
        XCTAssertFalse(permitsRestore())
        other.removeSession(tabID: tab)
        let reader = local.makeSession(tabID: tab)
        reader.installPersistentSessionBinding(.init(tabID: tab, sessionID: id, workspaceID: workspace))
        local.installSession(reader)
        XCTAssertTrue(permitsRestore())
        reader.isDirty = true
        XCTAssertFalse(permitsRestore())
    }

    func testEveryNewSessionFileRequiresItsExactMissingBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID()
        let tabs = [ComposeTabState(name: "First", activeAgentSessionID: first), ComposeTabState(name: "Second", activeAgentSessionID: second)]
        let origin = WorkspaceModel(
            name: "Source", repoPaths: ["/project"], customStoragePath: root.appendingPathComponent("origin"),
            ephemeralFlag: false, composeTabs: tabs
        )
        let target = WorkspaceModel(
            name: "Target", repoPaths: origin.repoPaths, customStoragePath: root.appendingPathComponent("target"),
            ephemeralFlag: false, composeTabs: tabs
        )
        let bindings = [tabs[0].id: first, tabs[1].id: second]
        let source = LegacyWorkspaceSessionMigration.Source(workspace: origin, bindings: bindings)
        let service = AgentSessionDataService()
        for (tab, id) in bindings {
            let session = AgentSession(id: id, workspaceID: origin.id, composeTabID: tab, name: "History")
            _ = try await service.saveAgentSession(session, for: origin)
        }
        let prepared = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        let batch = try XCTUnwrap(prepared)
        XCTAssertFalse(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: [tabs[0].id: first]))
        XCTAssertFalse(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: [tabs[0].id: second, tabs[1].id: first]))
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: bindings))
        let existing = try XCTUnwrap(batch.copies.first { $0.destinationURL.lastPathComponent == "AgentSession-\(second).json" })
        try FileManager.default.createDirectory(at: batch.destinationFolder, withIntermediateDirectories: true)
        try existing.data.write(to: existing.destinationURL)
        let retry = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(XCTUnwrap(retry), source: source, absent: [tabs[0].id: first]))
    }

    func testMergedFolderRequiresEveryTabAndRetainsExactPayload() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Workspaces")
        let id = UUID()
        let tab = ComposeTabState(name: "Source", activeAgentSessionID: id)
        let extra = ComposeTabState(name: "Extra")
        var origin = WorkspaceModel(name: "Old", repoPaths: ["/project"], ephemeralFlag: false, composeTabs: [tab, extra])
        let folder = WorkspaceSessionSidecarMigration.workspaceDirectory(for: origin, root: root)
        let sessions = folder.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONEncoder().encode(origin).write(to: folder.appendingPathComponent("workspace.json"))
        var target = WorkspaceModel(
            name: "New", repoPaths: origin.repoPaths, customStoragePath: root.appendingPathComponent("Destination"),
            ephemeralFlag: false, composeTabs: [tab]
        )
        let question = AgentChatItem.user("Retained", sequenceIndex: 0)
        let saved = AgentSession(
            id: id, workspaceID: origin.id, composeTabID: tab.id, name: "Original",
            transcript: AgentTranscriptIO.importLegacyItems([question]), autoEditEnabled: false
        )
        let bytes = try JSONEncoder().encode(saved)
        let original = sessions.appendingPathComponent("AgentSession-\(id).json")
        try bytes.write(to: original)
        let backups = base.appendingPathComponent("workspace-cleanup-backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let intermediate = WorkspaceModel(name: "Temporary", repoPaths: origin.repoPaths)
        func record(_ source: WorkspaceModel, _ destination: WorkspaceModel) throws {
            func header(_ model: WorkspaceModel) -> [String: String] {
                ["name": model.name, "id": model.id.uuidString]
            }
            let group: [String: Any] = ["canonicalBeforeMerge": header(destination), "duplicatesBeforeDelete": [header(source)]]
            try JSONSerialization.data(withJSONObject: ["groups": [group]]).write(to: backups.appendingPathComponent("workspace-dedup-\(source.id).json"))
        }
        try record(origin, intermediate)
        try record(intermediate, target)
        let folders = try LegacyWorkspaceSessionMigration.folders(for: target.id, in: root)
        func sources(_ eligible: Set<UUID>) -> [LegacyWorkspaceSessionMigration.Source] {
            LegacyWorkspaceSessionMigration.sources(folders: folders, eligible: eligible, target: target, missing: [id])
        }
        XCTAssertTrue(sources([origin.id]).isEmpty)
        target.stashedTabs = [StashedTab(tab: extra)]
        XCTAssertTrue(sources([]).isEmpty)
        let document = folder.appendingPathComponent("workspace.json")
        let intact = try Data(contentsOf: document)
        var corrupt = try XCTUnwrap(JSONSerialization.jsonObject(with: intact) as? [String: Any])
        var rows = try XCTUnwrap(corrupt["composeTabs"] as? [Any])
        rows[1] = 42
        corrupt["composeTabs"] = rows
        let malformed = try JSONSerialization.data(withJSONObject: corrupt)
        XCTAssertTrue(try JSONDecoder().decode(WorkspaceModel.self, from: malformed).composeTabsDecodeWasLossy)
        try malformed.write(to: document)
        XCTAssertTrue(sources([origin.id]).isEmpty)
        var ambiguous = origin
        ambiguous.stashedTabs = [StashedTab(tab: extra)]
        let duplicate = try JSONEncoder().encode(ambiguous)
        XCTAssertTrue(try JSONDecoder().decode(WorkspaceModel.self, from: duplicate).discardedOverlappingStashDuringDecode)
        try duplicate.write(to: document)
        XCTAssertTrue(sources([origin.id]).isEmpty)
        // A missing selection needs normalization, but does not remove a tab claim.
        var noSelection = origin
        noSelection.activeComposeTabID = nil
        try JSONEncoder().encode(noSelection).write(to: document)
        XCTAssertEqual(sources([origin.id]).first?.bindings, [tab.id: id])
        try intact.write(to: document)
        target.composeTabsDroppedDuringDecode = 1
        XCTAssertTrue(sources([origin.id]).isEmpty)
        target.composeTabsDroppedDuringDecode = 0
        let source = try XCTUnwrap(sources([origin.id]).first)
        XCTAssertEqual(source.bindings, [tab.id: id])
        let destination = try XCTUnwrap(target.customStoragePath)
        func stillMatches(_ current: WorkspaceModel) -> Bool {
            LegacyWorkspaceSessionMigration.acceptsDestination(current, for: source, directory: destination, root: root)
        }
        XCTAssertTrue(stillMatches(target))
        var moved = target
        moved.customStoragePath = root.appendingPathComponent("Different")
        XCTAssertFalse(stillMatches(moved))
        moved = target
        moved.repoPaths = ["/different"]
        XCTAssertFalse(stillMatches(moved))
        moved = target
        moved.stashedTabs.append(StashedTab(tab: ComposeTabState(name: "Conflict", activeAgentSessionID: id)))
        XCTAssertFalse(stillMatches(moved))
        moved = target
        moved.stashedTabs = []
        XCTAssertFalse(stillMatches(moved))
        // A second claimant is ambiguous even if its workspace document is missing.
        let competing = try XCTUnwrap(folders[intermediate.id]).appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: competing, withIntermediateDirectories: true)
        try bytes.write(to: competing.appendingPathComponent(original.lastPathComponent))
        XCTAssertTrue(sources([origin.id, intermediate.id]).isEmpty)
        XCTAssertTrue(sources([origin.id]).isEmpty)
        try record(target, origin)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.folders(for: target.id, in: root).isEmpty)
        origin.customStoragePath = folder
        let service = AgentSessionDataService()
        let prepared = try await service.prepareWorkspaceSessionRehome(from: origin, to: target)
        let batch = try XCTUnwrap(prepared)
        XCTAssertTrue(try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: [tab.id: id]))
        try await service.commitWorkspaceSessionRehome(batch)
        let loaded = try await service.readSavedConversation(id: id, for: target)
        let restored = try XCTUnwrap(loaded)
        XCTAssertEqual(restored.workspaceID, target.id)
        XCTAssertEqual(restored.composeTabID, tab.id)
        XCTAssertEqual(restored.transcript?.turns.first?.request?.id, question.id)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertThrowsError(try WorkspaceSessionSidecarMigration.validatePreparedCopies(batch.copies))
    }
}
