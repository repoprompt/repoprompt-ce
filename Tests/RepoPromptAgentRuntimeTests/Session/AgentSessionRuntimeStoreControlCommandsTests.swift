import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentSessionRuntimeStoreControlCommandsTests: XCTestCase {
    private func makeBoundSession(
        in scope: AgentSessionRuntimeStore.Scope,
        sessionID: UUID = UUID(),
        workspaceID: UUID = UUID()
    ) -> (AgentTabSession, AgentSessionRuntimeStore.Writer) {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var next = scope.sessions
        next[session.tabID] = session
        scope.replaceSessions(next)
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        guard case let .unique(writer) = scope.resolveWriter(sessionID: sessionID) else {
            fatalError("Expected unique writer for test session")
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
            runtimeID: UUID(),
            runtimeGeneration: 1,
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

    func testMCPControlQueriesRespectExactOwnershipAndAmbiguityVeto() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let sessionID = UUID()
        let (session, writer) = makeBoundSession(in: scope, sessionID: sessionID)
        let epoch = DomainAgentRunTurnEpoch(
            sessionID: sessionID,
            activationID: UUID(),
            registrationGeneration: 1,
            id: UUID(),
            ordinal: 1,
            continuityGeneration: 1,
            transitionKind: .initialStart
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

    func testMCPFollowUpRunPendingAndTerminalPublicationGuardIncarnation() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, writer) = makeBoundSession(in: scope)
        let context = makeControlContext(writer: writer)
        session.mcpControlContext = context

        let enabled = scope.setMCPFollowUpRunPending(sessionID: writer.identity.sessionID, true)
        XCTAssertTrue(enabled === session)
        XCTAssertTrue(session.mcpFollowUpRunPending)
        XCTAssertNil(scope.setMCPFollowUpRunPending(sessionID: writer.identity.sessionID, true))

        let cleared = scope.setMCPFollowUpRunPending(sessionID: writer.identity.sessionID, false)
        XCTAssertTrue(cleared === session)
        XCTAssertFalse(session.mcpFollowUpRunPending)

        let successor = DomainAgentRunTurnEpoch(
            sessionID: writer.identity.sessionID,
            activationID: context.activationID,
            registrationGeneration: context.registration.generation,
            id: UUID(),
            ordinal: 2,
            continuityGeneration: 1,
            transitionKind: .followUp
        )
        XCTAssertTrue(scope.applyMCPTerminalPublicationResult(
            session: session,
            binding: session.currentRestorationBindingToken,
            expectedContext: context,
            successorEpoch: successor,
            isResolved: true
        ))
        XCTAssertEqual(session.mcpControlContext?.currentEpoch, successor)
        XCTAssertEqual(session.mcpControlContext?.preparedEpoch, successor)
        XCTAssertNotNil(session.mcpControlCleanupTask)
        session.mcpControlCleanupTask?.cancel()
        session.mcpControlCleanupTask = nil

        // Removing the session from scope prevents terminal publication from mutating a retired object.
        scope.replaceSessions([:])
        let staleEpoch = DomainAgentRunTurnEpoch(
            sessionID: writer.identity.sessionID,
            activationID: context.activationID,
            registrationGeneration: context.registration.generation,
            id: UUID(),
            ordinal: 3,
            continuityGeneration: 1,
            transitionKind: .followUp
        )
        XCTAssertFalse(scope.applyMCPTerminalPublicationResult(
            session: session,
            binding: session.currentRestorationBindingToken,
            expectedContext: context,
            successorEpoch: staleEpoch,
            isResolved: true
        ))
        XCTAssertEqual(session.mcpControlContext?.currentEpoch, successor)
    }

    func testDetachMCPControlStateRestoresAutoEditNotifiesAndEnforcesRequireInactive() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, writer) = makeBoundSession(in: scope)
        let context = makeControlContext(writer: writer, forceAutoEditEnabled: true, autoEditEnabledBeforeOverride: false)
        session.mcpControlContext = context
        session.autoEditEnabled = true
        session.mcpFollowUpRunPending = true
        session.runState = .running

        var controlChanges: [Bool] = []
        var permissionChanges = 0
        let attachment = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
            mcpControl: { _, controlled in controlChanges.append(controlled) },
            permissions: { _ in permissionChanges += 1 }
        ))
        defer { scope.presentation.detach(attachment) }

        XCTAssertNil(scope.detachMCPControlState(
            session: session,
            expectedContext: context,
            requireInactive: true,
            publishChanges: true
        ))
        XCTAssertNotNil(session.mcpControlContext)

        session.runState = .idle
        var beforeDetachRan = false
        let generation = try XCTUnwrap(scope.detachMCPControlState(
            session: session,
            expectedContext: context,
            requireInactive: true,
            publishChanges: true,
            beforeDetach: { _ in beforeDetachRan = true }
        ))
        XCTAssertTrue(beforeDetachRan)
        XCTAssertNil(session.mcpControlContext)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertFalse(session.autoEditEnabled)
        XCTAssertEqual(controlChanges, [false])
        XCTAssertEqual(permissionChanges, 1)
        XCTAssertTrue(scope.isMCPControlDetached(session: session, generation: generation))

        session.runState = .running
        XCTAssertFalse(scope.isMCPControlDetached(session: session, generation: generation))
    }

    func testRemoteSessionControlCheckAndActiveProviderRunQuery() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let sessionID = UUID()
        let (session, _) = makeBoundSession(in: scope, sessionID: sessionID)
        session.selectedAgent = .codexExec

        let check = try XCTUnwrap(scope.remoteSessionControlCheck(tabID: session.tabID))
        XCTAssertEqual(check.activeAgentSessionID, sessionID)
        XCTAssertEqual(check.selectedAgent, .codexExec)
        XCTAssertTrue(check.permitsBoundOperationAndSave)
        XCTAssertNil(check.operationAdmissionFailureMessage)
        XCTAssertFalse(scope.hasActiveRun(for: .codexExec))

        session.runState = .running
        XCTAssertTrue(scope.hasActiveRun(for: .codexExec))
        XCTAssertFalse(scope.hasActiveRun(for: .claudeCode))
        XCTAssertNil(scope.remoteSessionControlCheck(tabID: UUID()))
    }

    func testOversightControlCommandsMutateAndQuerySessionOversight() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let (session, _) = makeBoundSession(in: scope)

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

        session.oversight.periodicIdleWakeRequiresOversight = false
        XCTAssertFalse(scope.periodicIdleWakeRequiresOversight(tabID: session.tabID))
        session.oversight.periodicIdleWakeRequiresOversight = true
        XCTAssertTrue(scope.periodicIdleWakeRequiresOversight(tabID: session.tabID))
        XCTAssertFalse(scope.periodicIdleWakeRequiresOversight(tabID: UUID()))
    }
}
