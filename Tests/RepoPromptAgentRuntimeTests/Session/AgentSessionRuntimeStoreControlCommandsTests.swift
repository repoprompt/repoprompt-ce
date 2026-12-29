import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentSessionRuntimeStoreControlCommandsTests: XCTestCase {
    @MainActor
    private final class ControlPresenter: AgentSessionPresenter {
        var events: [String] = []

        func mcpControl(_ session: AgentTabSession, controlled: Bool) {
            XCTAssertFalse(controlled)
            XCTAssertNil(session.mcpControlContext)
            events.append("control")
        }

        func permissions(_: AgentTabSession) {
            events.append("permissions")
        }
    }

    private func makeBoundSession(
        in scope: AgentSessionRuntimeStore.Scope,
        sessionID: UUID = UUID(),
        workspaceID: UUID = UUID()
    ) throws -> (AgentTabSession, AgentSessionRuntimeStore.Writer) {
        let session = scope.makeSession(tabID: UUID())
        scope.installSession(session)
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        guard case let .unique(writer) = scope.resolveWriter(sessionID: sessionID), writer.session === session else {
            throw NSError(domain: "Expected a unique writer for the test session", code: 1)
        }
        return (session, writer)
    }

    private func makeControlContext(
        writer: AgentSessionRuntimeStore.Writer,
        activationID: UUID = UUID(),
        generation: UInt64 = 1,
        currentEpoch: AgentRunTurnEpoch? = nil,
        forceAutoEditEnabled: Bool = true,
        autoEditEnabledBeforeOverride: Bool = false
    ) -> AgentMCPControlContext {
        let registration = DomainAgentSessionRegistration(
            runtimeID: currentEpoch?.runtimeID ?? UUID(),
            runtimeGeneration: currentEpoch?.runtimeGeneration ?? 1,
            sessionID: writer.identity.sessionID,
            generation: generation
        )
        return AgentMCPControlContext(
            sessionID: writer.identity.sessionID,
            activationID: activationID,
            writerIdentity: writer.identity,
            registration: registration,
            currentEpoch: currentEpoch,
            preparedEpoch: currentEpoch,
            originatingConnectionID: nil,
            interactionTransport: .mcp(sessionID: writer.identity.sessionID, originatingConnectionID: nil),
            suppressUserNotifications: true,
            forceAutoEditEnabled: forceAutoEditEnabled,
            autoEditEnabledBeforeOverride: autoEditEnabledBeforeOverride,
            taskLabelKind: nil,
            autoEditOverride: nil
        )
    }

    func testMCPControlQueriesRespectExactOwnershipAndAmbiguityVeto() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let sessionID = UUID()
        let (session, writer) = try makeBoundSession(in: scope, sessionID: sessionID)
        let epoch = DomainAgentRunTurnEpoch(
            runtimeID: UUID(),
            runtimeGeneration: 1,
            sessionID: sessionID,
            activationID: UUID(),
            registrationGeneration: 1,
            id: UUID(),
            ordinal: 1,
            continuityGeneration: 1,
            transitionKind: .initial
        )
        let context = makeControlContext(writer: writer, activationID: epoch.activationID, currentEpoch: epoch)
        session.mcpControlContext = context

        XCTAssertTrue(scope.containsExactSession(session))
        XCTAssertTrue(scope.mcpControlSessionForTeardown(sessionID: sessionID) === session)
        XCTAssertEqual(scope.mcpControlledWriter(sessionID: sessionID)?.identity, writer.identity)
        XCTAssertTrue(scope.mcpControlRead(sessionID: sessionID).session === session)
        XCTAssertEqual(scope.mcpRegistration(sessionID: sessionID), context.registration)
        XCTAssertEqual(
            scope.mcpWaitCursor(sessionID: sessionID),
            DomainAgentSessionWaitCursor(registration: context.registration, epoch: epoch)
        )
        XCTAssertTrue(scope.mcpControlContextMatches(
            tabID: session.tabID,
            sessionID: sessionID,
            activationID: context.activationID,
            registration: context.registration
        ))
        XCTAssertTrue(scope.matchesObservedMCPControl(
            session: session,
            binding: session.currentRestorationBindingToken,
            sessionID: sessionID,
            context: context
        ))

        let wrongRegistration = DomainAgentSessionRegistration(
            runtimeID: context.registration.runtimeID,
            runtimeGeneration: context.registration.runtimeGeneration,
            sessionID: sessionID,
            generation: 99
        )
        if case .expired = scope.mcpControlRead(sessionID: sessionID, registration: wrongRegistration) {
            // Expected mismatch.
        } else {
            XCTFail("Expected expired read for mismatched registration")
        }

        // A second local session carrying a copied context triggers the ambiguity veto.
        let duplicate = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        duplicate.mcpControlContext = context
        var sessions = scope.sessions
        sessions[duplicate.tabID] = duplicate
        scope.replaceSessions(sessions)

        XCTAssertNil(scope.mcpControlSessionForTeardown(sessionID: sessionID))
        XCTAssertNil(scope.mcpControlledWriter(sessionID: sessionID))
        XCTAssertFalse(scope.mcpControlContextMatches(
            tabID: session.tabID,
            sessionID: sessionID,
            activationID: context.activationID,
            registration: context.registration
        ))
    }

    func testMCPFollowUpRunPendingAndTerminalPublicationGuardIncarnation() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, writer) = try makeBoundSession(in: scope)
        let initial = DomainAgentRunTurnEpoch(
            runtimeID: UUID(), runtimeGeneration: 1, sessionID: writer.identity.sessionID,
            activationID: UUID(), registrationGeneration: 1, id: UUID(),
            ordinal: 1, continuityGeneration: 1, transitionKind: .initial
        )
        let context = makeControlContext(writer: writer, activationID: initial.activationID, currentEpoch: initial)
        session.mcpControlContext = context

        let enabled = scope.setMCPFollowUpRunPending(sessionID: writer.identity.sessionID, true)
        XCTAssertTrue(enabled === session)
        XCTAssertTrue(session.mcpFollowUpRunPending)
        XCTAssertNil(scope.setMCPFollowUpRunPending(sessionID: writer.identity.sessionID, true))

        let cleared = scope.setMCPFollowUpRunPending(sessionID: writer.identity.sessionID, false)
        XCTAssertTrue(cleared === session)
        XCTAssertFalse(session.mcpFollowUpRunPending)

        let successor = DomainAgentRunTurnEpoch(
            runtimeID: context.registration.runtimeID,
            runtimeGeneration: context.registration.runtimeGeneration,
            sessionID: writer.identity.sessionID,
            activationID: context.activationID,
            registrationGeneration: context.registration.generation,
            id: UUID(),
            ordinal: 2,
            continuityGeneration: 1,
            transitionKind: .relatedFollowUp
        )
        XCTAssertTrue(scope.applyMCPTerminalPublicationResult(
            session: session,
            binding: session.currentRestorationBindingToken,
            expectedContext: context,
            publishedEpoch: initial,
            result: .accepted(successorEpoch: successor)
        ))
        XCTAssertEqual(session.mcpControlContext?.currentEpoch, successor)
        XCTAssertEqual(session.mcpControlContext?.preparedEpoch, successor)
        XCTAssertNotNil(session.mcpControlCleanupTask)
        session.mcpControlCleanupTask?.cancel()
        session.mcpControlCleanupTask = nil

        let published = try XCTUnwrap(session.mcpControlContext)
        let binding = session.currentRestorationBindingToken
        let next = DomainAgentRunTurnEpoch(
            runtimeID: context.registration.runtimeID,
            runtimeGeneration: context.registration.runtimeGeneration,
            sessionID: writer.identity.sessionID,
            activationID: context.activationID,
            registrationGeneration: context.registration.generation,
            id: UUID(),
            ordinal: 3,
            continuityGeneration: 1,
            transitionKind: .relatedFollowUp
        )
        // An earlier turn within the same activation cannot overwrite its successor.
        XCTAssertFalse(scope.applyMCPTerminalPublicationResult(
            session: session, binding: binding, expectedContext: context,
            publishedEpoch: initial, result: .accepted(successorEpoch: successor)
        ))
        XCTAssertEqual(session.mcpControlContext, published)
        XCTAssertNil(session.mcpControlCleanupTask)

        // Reinstall the same object, binding and context. Only the claim incarnation changes.
        scope.removeSession(tabID: session.tabID)
        XCTAssertFalse(scope.applyMCPTerminalPublicationResult(
            session: session, binding: binding, expectedContext: published,
            publishedEpoch: successor, result: .accepted(successorEpoch: next)
        ))
        scope.installSession(session)
        XCTAssertTrue(scope.containsExactSession(session))
        XCTAssertEqual(session.currentRestorationBindingToken, binding)
        XCTAssertFalse(scope.matchesControlReadIdentity(writer.identity, session: session))
        XCTAssertFalse(scope.applyMCPTerminalPublicationResult(
            session: session, binding: binding, expectedContext: published,
            publishedEpoch: successor, result: .accepted(successorEpoch: next)
        ))
        XCTAssertEqual(session.mcpControlContext, published)
        XCTAssertNil(session.mcpControlCleanupTask)
    }

    func testDetachMCPControlStateRestoresAutoEditNotifiesAndEnforcesRequireInactive() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, writer) = try makeBoundSession(in: scope)
        let context = makeControlContext(writer: writer, forceAutoEditEnabled: true, autoEditEnabledBeforeOverride: false)
        session.mcpControlContext = context
        session.autoEditEnabled = true
        session.mcpFollowUpRunPending = true
        session.runState = .running

        let presenter = ControlPresenter()
        let attachment = scope.presentation.attach(session, presenter: presenter)
        defer { scope.presentation.detach(attachment) }

        XCTAssertNil(scope.detachMCPControlState(
            session: session,
            expectedContext: context,
            requireInactive: true,
            publishChanges: true,
            restorePermissionProfile: { _ in XCTFail("Active control must stay installed") }
        ))
        XCTAssertEqual(session.mcpControlContext, context)
        XCTAssertTrue(presenter.events.isEmpty)

        session.runState = .idle
        let generation = try XCTUnwrap(scope.detachMCPControlState(
            session: session,
            expectedContext: context,
            requireInactive: true,
            publishChanges: true,
            beforeDetach: { original in
                XCTAssertEqual(original.mcpControlContext, context)
                presenter.events.append("before")
            },
            restorePermissionProfile: { detached in
                XCTAssertNil(detached.mcpControlContext)
                XCTAssertFalse(detached.autoEditEnabled)
                XCTAssertFalse(detached.mcpFollowUpRunPending)
                presenter.events.append("reset")
            }
        ))
        XCTAssertNil(session.mcpControlContext)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertFalse(session.autoEditEnabled)
        XCTAssertEqual(presenter.events, ["before", "reset", "control", "permissions"])
        XCTAssertTrue(scope.isMCPControlDetached(session: session, generation: generation))

        session.runState = .running
        XCTAssertFalse(scope.isMCPControlDetached(session: session, generation: generation))
    }

    func testControlResetDoesNotDetachAReinstalledSessionDuringQueuedInputCleanup() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, writer) = try makeBoundSession(in: scope)
        let context = makeControlContext(writer: writer)
        session.mcpControlContext = context
        session.autoEditEnabled = true
        let activation = session.mcpControlActivationGeneration
        XCTAssertNil(scope.detachMCPControlState(
            session: session, expectedContext: context, requireInactive: true, publishChanges: true,
            beforeDetach: { original in
                scope.removeSession(tabID: original.tabID)
                scope.installSession(original)
            },
            restorePermissionProfile: { _ in XCTFail("A new installation owns the permissions") }
        ))
        XCTAssertFalse(scope.matchesControlReadIdentity(writer.identity, session: session))
        XCTAssertEqual(session.mcpControlActivationGeneration, activation)
        XCTAssertEqual(session.mcpControlContext, context)
        XCTAssertTrue(session.autoEditEnabled)
    }

    func testRemoteSessionControlCheckAndActiveProviderRunQuery() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let sessionID = UUID()
        let (session, _) = try makeBoundSession(in: scope, sessionID: sessionID)
        session.selectedAgent = .codexExec

        let check = try XCTUnwrap(scope.remoteSessionControlCheck(tabID: session.tabID))
        XCTAssertEqual(check.activeAgentSessionID, sessionID)
        XCTAssertEqual(check.selectedAgent, .codexExec)
        XCTAssertTrue(check.permitsBoundOperationAndSave)
        XCTAssertFalse(scope.hasActiveRun(for: .codexExec))

        session.runState = .running
        XCTAssertTrue(scope.hasActiveRun(for: .codexExec))
        XCTAssertFalse(scope.hasActiveRun(for: .claudeCode))
        XCTAssertNil(scope.remoteSessionControlCheck(tabID: UUID()))
    }

    func testOversightControlCommandsMutateAndQuerySessionOversight() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, _) = try makeBoundSession(in: scope)

        let queueEpoch = UUID()
        let occurrence = AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity(
            queueEpoch: queueEpoch,
            reference: DomainAgentSessionLinkReference(linkID: UUID(), generation: 1),
            messageSequence: 1
        )
        let fingerprint = AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint(
            queueEpoch: queueEpoch,
            edges: [],
            overseerMessageOccurrences: [occurrence],
            overflowProduced: 0
        )
        session.oversight.suppressWake(fingerprint, producerWakeID: UUID())
        session.oversight.reconcileOverseerMessageSuppression(pending: [occurrence], suppressing: [occurrence])
        XCTAssertEqual(session.oversight.suppressedWakeFingerprint, fingerprint)
        XCTAssertEqual(session.oversight.suppressedOverseerMessageOccurrences, [occurrence])

        scope.clearOversightWakeSuppression(tabID: session.tabID)
        XCTAssertNil(session.oversight.suppressedWakeFingerprint)

        scope.reconcileOversightOverseerMessageSuppression(tabID: session.tabID, pending: [])
        XCTAssertTrue(session.oversight.suppressedOverseerMessageOccurrences.isEmpty)

        session.oversight.periodicIdleWakeEnabled = false
        XCTAssertFalse(scope.periodicIdleWakeRequiresOversight(tabID: session.tabID))
        session.oversight.periodicIdleWakeEnabled = true
        session.oversight.periodicIdleWakeAllowsStandalone = false
        XCTAssertTrue(scope.periodicIdleWakeRequiresOversight(tabID: session.tabID))
        session.oversight.periodicIdleWakeAllowsStandalone = true
        XCTAssertFalse(scope.periodicIdleWakeRequiresOversight(tabID: session.tabID))
        XCTAssertFalse(scope.periodicIdleWakeRequiresOversight(tabID: UUID()))
    }
}
