import Combine
import Observation
import os
import RepoPromptACPProviders
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI
import XCTest

@MainActor
enum AgentSessionHostDrainTestEffects {
    static var empty: AgentSessionHostDrainRuntime.EffectJoin {
        .init(hasPending: { _ in false }, drain: { _ in }, hasPendingInScope: { false }, drainScope: {})
    }
}

final class AgentSessionHostDrainTestOwner: AgentSessionDrainOwner {}

@MainActor
final class AgentSessionRuntimeStoreTests: XCTestCase {
    func testPeerCapturesRowsAfterSynchronousDisplayCatchUp() throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        scope.observation.coalescesDerivedRefresh = { false }
        let session = scope.makeSession(tabID: UUID())
        let workspaceID = UUID(), sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        scope.replaceSessions([session.tabID: session])
        session.setItemsSilently([.user("Before the peer attached", sequenceIndex: 0)], reason: .testOverride)
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, buildDisplayProjection: false)
        XCTAssertEqual(session.transcript.turns.first?.request?.text, "Before the peer attached")
        XCTAssertTrue(session.workingTranscriptProjection.workingRows.isEmpty)
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected a unique peer writer")
        }
        let reader = AgentRunningSessionTranscript(writer: writer, title: "Peer")
        XCTAssertNil(session.derivedTranscriptRefreshTask)
        XCTAssertEqual(try XCTUnwrap(reader.snapshot).workingRows.map(\.text), ["Before the peer attached"])
    }

    func testRunningTranscriptSheetObservesPresentationAndDismissalOfTheSameWriter() {
        let runtime = AgentSessionRuntimeStore()
        let scope = runtime.makeScope()
        let session = scope.makeSession(tabID: UUID())
        let workspaceID = UUID(), sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        scope.replaceSessions([session.tabID: session])
        guard case let .unique(writer) = runtime.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected a unique runtime writer")
        }
        let transcript = AgentRunningSessionTranscript(writer: writer, title: "Running")
        @Bindable var store = AgentRunningSessionTranscriptStore()
        let selection = $store.transcript
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        @MainActor
        func observeSelection() {
            withObservationTracking {
                _ = store.transcript
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
        }

        observeSelection()
        store.transcript = transcript
        XCTAssertTrue(selection.wrappedValue === transcript)
        XCTAssertEqual(invalidations.withLock { $0 }, 1)
        observeSelection()
        selection.wrappedValue = nil
        XCTAssertNil(store.transcript)
        XCTAssertEqual(invalidations.withLock { $0 }, 2)
    }

    func testDrainRetainsHostThroughNonterminalEffectAndAcknowledgesDeallocation() async throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let gate = AgentSessionLinkStopSignal<Bool>()
        let interactions = scope.interactions(routeID: -1406, approvalStore: ApplyEditsApprovalStore())
        let effect = interactions.performEffect(for: session) { _ = await gate.value() }
        let releaseEntered = AgentSessionLinkStopSignal<Bool>()
        let releaseGate = AgentSessionLinkStopSignal<Bool>()
        var resourceReleases = 0
        var owner: AgentSessionHostDrainTestOwner? = AgentSessionHostDrainTestOwner()
        weak var weakOwner: AgentSessionHostDrainTestOwner?
        weakOwner = owner
        let drain = try AgentSessionHostDrainRuntime.begin(scope: scope, owner: XCTUnwrap(owner), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { [owner] _ in withExtendedLifetime(owner) {} }, probe: { _, current in current() }
        ), releaseResources: {
            XCTAssertTrue(scope.hasReleasedWriterClaims, "Resource release follows the full exact drain acknowledgement")
            resourceReleases += 1
            releaseEntered.finish(true)
            _ = await releaseGate.value()
        })
        owner = nil
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertNotNil(weakOwner)
        XCTAssertEqual(store.retainedDrains.count, 1)
        XCTAssertTrue(scope.isRetiring)
        gate.finish(true)
        await effect.value
        _ = await releaseEntered.value()
        let cancelledWaiter = Task { await drain.wait(until: .now.advanced(by: .seconds(5))) }
        cancelledWaiter.cancel()
        let cancelled = await cancelledWaiter.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertNil(drain.outcome)
        XCTAssertNotNil(weakOwner, "Completed session effects do not skip the original resource-release producer")
        XCTAssertEqual(store.retainedDrains.count, 1)
        releaseGate.finish(true)
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(scope.hasReleasedWriterClaims)
        XCTAssertEqual(resourceReleases, 1)
        XCTAssertTrue(store.retainedDrains.isEmpty)
        XCTAssertNil(weakOwner)
    }

    func testHostReleaseJoinsScopeInteractionCleanupForPreviouslyRemovedObject() async {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let interactions = scope.interactions(routeID: -1406, approvalStore: ApplyEditsApprovalStore())
        let gate = AgentSessionLinkStopSignal<Void>()
        interactions.performEffect(for: session) { await gate.value() }
        scope.replaceSessions([:])
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain())
        XCTAssertEqual(store.retainedDrains.count, 1)
        gate.finish(())
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(store.retainedDrains.isEmpty)
    }

    func testHostAggregateJoinsRemovedContinuationWorktreeAndStorageAccess() async {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let entered = expectation(description: "originating continuation entered")
        let gate = AgentSessionLinkStopSignal<Void>()
        scope.continuation.test_beforeScheduledACPFollowUpStart = {
            entered.fulfill()
            await gate.value()
        }
        scope.continuation.scheduleTypedACPFollowUp(session: session, instruction: .providerOnly("unstarted"), launch: nil)
        await fulfillment(of: [entered], timeout: 5)
        scope.worktrees.beginPendingOperation()
        let saveID = UUID()
        XCTAssertTrue(scope.saveQueue.begin(sessionID: saveID))
        scope.replaceSessions([:])
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in XCTFail("No current participant") }, probe: { _, _ in false }
        ))
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain())
        gate.finish(())
        await scope.continuation.drainPendingStarts(for: session)
        scope.worktrees.endPendingOperation()
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain(), "Storage access still belongs to its original owner")
        XCTAssertFalse(scope.saveQueue.finish(sessionID: saveID))
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(store.retainedDrains.isEmpty)
        XCTAssertEqual(session.runState, .idle, "Joining a removed continuation must not launch a new run")
    }

    func testSettlementObservationBuffersCompletionBeforeWaitAndWorktreeIsScopeWide() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let (id, changes) = scope.observeSettlement()
        defer { scope.removeSettlementObserver(id) }
        scope.worktrees.beginPendingOperation()
        scope.beginRetirement()
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.worktree))
        XCTAssertFalse(scope.releaseWriterClaim(for: session))
        scope.worktrees.endPendingOperation()
        var iterator = changes.makeAsyncIterator()
        let completion: Void? = await iterator.next()
        XCTAssertNotNil(completion)
        XCTAssertTrue(scope.releaseWriterClaim(for: session))
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain())
    }

    func testPerSessionReleaseWaitsForItsInteractionEffectNotASibling() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let held = scope.makeSession(tabID: UUID()), sibling = scope.makeSession(tabID: UUID())
        scope.replaceSessions([held.tabID: held, sibling.tabID: sibling])
        let interactions = scope.interactions(routeID: -1406, approvalStore: ApplyEditsApprovalStore())
        let entered = expectation(description: "interaction effect entered")
        var release: CheckedContinuation<Void, Never>?
        interactions.test_beforeApprovalCancellation = {
            await withCheckedContinuation { release = $0
                entered.fulfill()
            }
        }
        interactions.cancelPendingApplyEditsReview(for: held, reason: "fixture retirement")
        await fulfillment(of: [entered], timeout: 2)
        scope.beginRetirement()
        held.isDirty = false
        sibling.isDirty = false
        XCTAssertTrue(scope.settlement(for: held).blockers.contains(.effects))
        XCTAssertFalse(scope.releaseWriterClaim(for: held))
        XCTAssertTrue(scope.releaseWriterClaim(for: sibling))
        release?.resume()
        await interactions.drainPendingEffects(for: held)
        XCTAssertTrue(scope.releaseWriterClaim(for: held))
    }

    /// M9.4 phase 0 pins today's cancelling policy; later detach phases must flip this deliberately.
    func testLegacyWindowCloseCancelsOwnedRunBeforeDetachingPresentation() async {
        let (vm, session, ownership) = makeLegacyRunningFixture()
        let local = AgentQueuedComposerTurn(displayText: "later", tags: [], workflow: nil, workflowGeneration: 0)
        session.pendingInstructions = [
            .providerOnly("private"),
            .init(providerText: "expanded", localDraftText: "later", stopFence: .init(session: session), queuedTurn: local)
        ]
        await vm.prepareForWindowClose()
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session), [.init(text: "later", tags: [], workflow: nil)])
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
        XCTAssertTrue(vm.tabsWithActiveAgentRun.isEmpty)
        await vm.test_retireAndCancelFixture()
    }

    func testLegacyWorkspaceSwitchCancelsOwnedRunWithoutRetiringWriter() async throws {
        let (vm, session, ownership) = makeLegacyRunningFixture()
        let identity = try controlWriterIdentity(for: session)
        let provider = AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: vm)
        XCTAssertEqual(provider.switchSessionItems().first?.count, 1)
        await provider.cancelSwitchSessions()
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
        XCTAssertTrue(provider.switchSessionItems().isEmpty)
        XCTAssertEqual(try controlWriterIdentity(for: session), identity, "A workspace switch cancels but does not elect a writer")
        await vm.test_retireAndCancelFixture()
    }

    private func makeLegacyRunningFixture() -> (AgentModeViewModel, AgentTabSession, AgentRunOwnership) {
        let vm = AgentModeViewModel(
            testWindowID: -1406,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Characterisation must not launch a provider") }
        )
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .openCode
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        vm.test_installLiveSession(session)
        let ownership = session.beginRunAttempt(source: "m9.4.legacy-presentation-policy")
        session.runState = .running
        vm.runtimeSessionStore.presentation.makeRunHooks().setAgentRunActive(session, true)
        return (vm, session, ownership)
    }

    func testViewModelPublishesBeforeStorageChangesAndUsesRuntimeIndex() {
        let vm = AgentModeViewModel(
            testWindowID: -1406,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Store publication must not launch a provider") }
        )
        XCTAssertTrue(vm.runtimeSessionStore === vm.runtimeHost.scope)
        XCTAssertTrue(vm.runtimeSessionStore.executableHost === vm.runtimeHost, "An existing writer scope must resolve its original executable composition")
        XCTAssertTrue(vm.codexCoordinator === vm.runtimeHost.codexCoordinator)
        XCTAssertTrue(vm.claudeCoordinator === vm.runtimeHost.claudeCoordinator)
        XCTAssertNotNil(vm.runtimeHost.scope.execution, "Compose execution before creating a visible session")
        XCTAssertNotNil(vm.runtimeHost.scope.linkExecution)
        XCTAssertTrue(vm.runtimeHost.scope.sessions.isEmpty)
        let session = vm.runtimeHost.scope.makeSession(tabID: UUID())
        let sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID))
        let tabID = session.tabID
        var observedPresence: [Bool] = []
        let subscription = vm.events.sessionsWillChange.sink {
            observedPresence.append(vm.sessions[tabID] != nil)
        }
        defer { subscription.cancel() }
        let observationPresence = OSAllocatedUnfairLock(initialState: [Bool]())
        withObservationTracking {
            _ = vm.observedSession(for: tabID)
        } onChange: {
            MainActor.assumeIsolated {
                let isPresent = vm.sessions[tabID] != nil
                observationPresence.withLock { $0.append(isPresent) }
            }
        }
        vm.test_installLiveSession(session)
        XCTAssertEqual(observedPresence.first, false, "Preserve will-change ordering on event bus.")
        XCTAssertEqual(observationPresence.withLock { $0 }, [true], "The derived lookup must see the installed session.")
        XCTAssertTrue(vm.sessions[tabID] === session)
        XCTAssertEqual(vm.runtimeSessionStore.liveSessionTabIDs(for: sessionID), [tabID])
        observedPresence.removeAll()
        observationPresence.withLock { $0.removeAll() }
        withObservationTracking {
            _ = vm.observedSession(for: tabID)
        } onChange: {
            MainActor.assumeIsolated {
                let isPresent = vm.sessions[tabID] != nil
                observationPresence.withLock { $0.append(isPresent) }
            }
        }
        vm.test_removeSession(tabID: tabID)
        XCTAssertEqual(observedPresence.first, true)
        XCTAssertEqual(observationPresence.withLock { $0 }, [false], "SwiftUI must see the completed removal.")
        XCTAssertNil(vm.sessions[session.tabID])
        XCTAssertTrue(vm.runtimeSessionStore.liveSessionTabIDs(for: sessionID).isEmpty)
        XCTAssertNil(session.persistentSessionBindingDidChange)
    }

    func testAgentModeViewModelObservationTracksPropertiesIndependentlyAndIgnoresInternalState() {
        let vm = AgentModeViewModel(
            testWindowID: -1407,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Observation test must not launch a provider") }
        )

        let previewChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = vm.providerSwitchPreview
        } onChange: {
            previewChanges.withLock { $0 += 1 }
        }

        let searchChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = vm.sessionSidebarSearchText
        } onChange: {
            searchChanges.withLock { $0 += 1 }
        }

        let mutationChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = vm.providerSwitchMutation
        } onChange: {
            mutationChanges.withLock { $0 += 1 }
        }

        let tabID = UUID()
        let lookupChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = vm.observedSession(for: tabID)
        } onChange: {
            lookupChanges.withLock { $0 += 1 }
        }
        let untrackedSessionsRead = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = vm.sessions
        } onChange: {
            untrackedSessionsRead.withLock { $0 += 1 }
        }

        let internalChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = vm.workspaceSwitchInFlight
            _ = vm.isAgentModeActive
            _ = vm.runState
        } onChange: {
            internalChanges.withLock { $0 += 1 }
        }
        vm.workspaceSwitchInFlight = true
        vm.isAgentModeActive = true
        vm.runState = .running
        XCTAssertEqual(internalChanges.withLock { $0 }, 0)
        XCTAssertEqual(previewChanges.withLock { $0 }, 0)
        XCTAssertEqual(searchChanges.withLock { $0 }, 0)
        XCTAssertEqual(mutationChanges.withLock { $0 }, 0)

        // Sidebar search updates only sidebar search observers, never providerSwitchPreview or providerSwitchMutation.
        vm.sessionSidebarSearchText = "filter"
        XCTAssertEqual(searchChanges.withLock { $0 }, 1)
        XCTAssertEqual(previewChanges.withLock { $0 }, 0)
        XCTAssertEqual(mutationChanges.withLock { $0 }, 0)

        // Installing a session must not invalidate callers that read untracked `vm.sessions`.
        let session = vm.runtimeHost.scope.makeSession(tabID: UUID())
        vm.test_installLiveSession(session)
        XCTAssertEqual(lookupChanges.withLock { $0 }, 0)
        let target = vm.runtimeSessionStore.makeSession(tabID: tabID)
        vm.runtimeSessionStore.installSession(target)
        XCTAssertTrue(vm.observedSession(for: tabID) === target)
        XCTAssertEqual(lookupChanges.withLock { $0 }, 1)
        XCTAssertEqual(mutationChanges.withLock { $0 }, 0)
        XCTAssertEqual(untrackedSessionsRead.withLock { $0 }, 0)
        XCTAssertEqual(previewChanges.withLock { $0 }, 0)
    }
}

@MainActor
final class AgentSessionAdministrationRuntimeTests: XCTestCase {
    func testForkRejectsReacquiredSourceBeforeDestinationPreparation() async throws {
        let fixture = try Fixture()
        var preparations = 0
        fixture.scope.administration.prepareForkDestination = { _ in
            preparations += 1
            throw SessionAdminHostError.sessionUnavailable
        }
        fixture.scope.replaceSessions([:])
        fixture.scope.replaceSessions([fixture.source.tabID: fixture.source])
        XCTAssertFalse(fixture.command.isCurrent)
        do {
            _ = try await fixture.scope.administration.fork(command: fixture.command, upToItemID: UUID(), isStillAuthorized: { true })
            XCTFail("An old incarnation cannot start a fork")
        } catch {}
        XCTAssertEqual(preparations, 0)
    }

    func testForkPreparationCarriesExactIncarnationAcrossSuspension() async throws {
        let fixture = try Fixture()
        fixture.scope.administration.prepareForkDestination = { request in
            XCTAssertTrue(request.source === fixture.source)
            XCTAssertEqual(request.workspaceID, fixture.command.identity.workspaceID)
            XCTAssertTrue(request.isStillAuthorized())
            await Task.yield()
            fixture.scope.replaceSessions([:])
            fixture.scope.replaceSessions([fixture.source.tabID: fixture.source])
            XCTAssertFalse(request.isStillAuthorized(), "Same object and session ID cannot reacquire the old command")
            throw SessionAdminHostError.authorityEnded
        }
        do {
            _ = try await fixture.scope.administration.fork(command: fixture.command, upToItemID: UUID(), isStillAuthorized: { true })
            XCTFail("Preparation must not commit after losing its source")
        } catch {}
        XCTAssertEqual(fixture.scope.sessions.count, 1)
    }

    func testCommittedDestinationReceiptSurvivesLateSourceRevocation() async throws {
        let fixture = try Fixture()
        var authorized = true
        let destination = fixture.scope.makeSession(tabID: UUID())
        let destinationID = UUID()
        destination.installPersistentSessionBinding(.init(
            tabID: destination.tabID, sessionID: destinationID, workspaceID: fixture.command.identity.workspaceID
        ))
        destination.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.scope.administration.prepareForkDestination = { request in
            XCTAssertTrue(request.isStillAuthorized())
            fixture.scope.replaceSessions([fixture.source.tabID: fixture.source, destination.tabID: destination])
            guard case let .unique(destinationWriter) = fixture.store.resolveWriter(sessionID: destinationID) else {
                throw SessionAdminHostError.sessionUnavailable
            }
            let receipt = AgentSessionAdministrationRuntime.ForkReceipt(identity: destinationWriter.identity)
            await Task.yield()
            authorized = false
            XCTAssertFalse(request.isStillAuthorized())
            // A later occupant of the same tab must never replace the acknowledged destination.
            destination.installPersistentSessionBinding(.init(
                tabID: destination.tabID, sessionID: UUID(), workspaceID: fixture.command.identity.workspaceID
            ))
            // Simulates the existing creation owner's durable receipt, not persistence itself.
            return receipt
        }
        let result = try await fixture.scope.administration.fork(
            command: fixture.command, upToItemID: UUID(), isStillAuthorized: { authorized }
        )
        XCTAssertEqual(result, destinationID)
        XCTAssertTrue(fixture.scope.sessions[destination.tabID] === destination)
        XCTAssertNotEqual(destination.activeAgentSessionID, result, "Completion must report the saved fork, not the replacement")
    }

    func testForeignDestinationReceiptReportsPartialIdentityWithoutRetargeting() async throws {
        let fixture = try Fixture(), foreign = try Fixture()
        fixture.scope.administration.prepareForkDestination = { _ in .init(identity: foreign.command.identity) }
        do {
            _ = try await fixture.scope.administration.fork(command: fixture.command, upToItemID: UUID(), isStillAuthorized: { true })
            XCTFail("A foreign destination cannot acknowledge this fork")
        } catch let partial as SessionAdminPartialForkError {
            XCTAssertEqual(partial.sessionID, foreign.command.identity.sessionID)
            XCTAssertEqual(partial.code, "target_changed")
        }
        XCTAssertEqual(fixture.scope.sessions.count, 1)
        XCTAssertEqual(foreign.scope.sessions.count, 1)
        XCTAssertTrue(foreign.command.isCurrent)
    }

    private struct Fixture {
        let store: AgentSessionRuntimeStore
        let scope: AgentSessionRuntimeStore.Scope
        let source: AgentTabSession
        let command: AgentSessionRuntimeStore.Command

        @MainActor
        init() throws {
            store = AgentSessionRuntimeStore()
            scope = store.makeScope()
            source = scope.makeSession(tabID: UUID())
            let workspaceID = UUID(), sessionID = UUID()
            source.installPersistentSessionBinding(.init(tabID: source.tabID, sessionID: sessionID, workspaceID: workspaceID))
            source.recordRestorationAuthoritative(.persistedPayloadApplied)
            scope.replaceSessions([source.tabID: source])
            guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
                throw SessionAdminHostError.sessionUnavailable
            }
            command = try writer.admitCommand().get()
        }
    }
}

@MainActor
final class AgentSessionRuntimePermissionPreferencesTests: XCTestCase {
    func testSecurePreferenceDowngradeRetiresRetainedAntigravityController() async throws {
        try await assertRetainedAntigravityControllerRetires { secureStore, _ in
            XCTAssertTrue(secureStore.setAntigravityPermissionLevel(.default))
        }
    }

    func testSafeDefaultsProfileRetiresRetainedAntigravityController() async throws {
        try await assertRetainedAntigravityControllerRetires { _, session in
            session.permissionProfile = .mcpSafeDefaults
        }
    }

    private func assertRetainedAntigravityControllerRetires(
        changePermission: (AgentPermissionSecureStore, AgentTabSession) -> Void
    ) async throws {
        let secureStore = AgentPermissionSecureStore(secureStrings: SecureKeysService(secureStorage: EphemeralSecureKeyValueStore()))
        XCTAssertTrue(secureStore.setAntigravityPermissionLevel(.yolo))
        let binding = AgentModeProviderBindingService(preferences: AgentProviderPreferenceSnapshotStore(securePermissions: secureStore))
        let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
        let codex = CodexAgentModeCoordinator(
            windowID: route.identity.routeID, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { _, _, _, _, _, _, _, _, _ in preconditionFailure("Permission updates must not start Codex") },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            shouldManageCodexTooling: false, codexHookApprovalSettings: GlobalSettingsStore.shared
        )
        let host = AgentSessionRuntimeHost(
            route: route, codexCoordinator: codex,
            claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in nil }),
            providerResources: .live(), runRoutingCleaner: { _, _, _ in }, runToolCanceller: { _, _ in 0 },
            providerBindingService: binding
        )
        let session = host.scope.makeSession(tabID: UUID())
        session.selectedAgent = .antigravity
        let controller = try makeAntigravityController()
        session.acpController = controller
        host.scope.replaceSessions([session.tabID: session])
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in
            await controller.shutdown()
            host.scope.replaceSessions([:])
            let drain = host.beginRetirement(adapters: .init(
                managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                captureProvider: { _ in throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            ))
            drain.attemptRecovery()
            let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(outcome, .released)
        }
        XCTAssertNil(host.scope.presentation.currentAttachment(for: session))
        let retired = expectation(description: "the original Antigravity controller closes its event stream")
        let events = await controller.currentEventsStream()
        let observeRetirement = Task {
            for await _ in events {}
            retired.fulfill()
        }
        defer { observeRetirement.cancel() }
        changePermission(secureStore, session)
        await fulfillment(of: [retired], timeout: 5)
    }

    func testViewModelReplacementDetachesOldObjectAndCloseDrainsBeforeDetach() async throws {
        var vm: AgentModeViewModel? = AgentModeViewModel(
            testWindowID: -1406,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Presentation attachment cannot launch providers") }
        )
        let first = AgentTabSession(tabID: UUID())
        vm?.test_installLiveSession(first)
        let hooks = try XCTUnwrap(vm?.runtimeSessionStore.presentation.makeRunHooks())
        hooks.setAgentRunActive(first, true)
        XCTAssertEqual(vm?.tabsWithActiveAgentRun, [first.tabID])
        let replacement = AgentTabSession(tabID: first.tabID)
        vm?.test_installLiveSession(replacement)
        hooks.setAgentRunActive(replacement, true)
        hooks.setAgentRunActive(first, false)
        XCTAssertEqual(vm?.tabsWithActiveAgentRun, [replacement.tabID], "Late predecessor settlement cannot clear a successor's activity")
        XCTAssertNotNil(replacement.activeAgentRunStartedAt)
        await vm?.prepareForWindowClose()
        vm = nil
        hooks.setAgentRunActive(replacement, false)
        XCTAssertNil(replacement.activeAgentRunStartedAt)
    }

    private func makeAntigravityController() throws -> ACPAgentSessionController {
        // Construct the launch configuration for the test and never start its process.
        let names = ACPToolNameResolution(
            isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil },
            isRepoPromptToolNameWithServerPrefix: { _ in false }
        )
        let provider = AntigravityACPAgentProvider(
            executablePath: "/usr/bin/true", harnessPath: nil, installedRuntime: { nil },
            prepareSessionHome: { FileManager.default.temporaryDirectory }, toolNames: names,
            installedCLI: { "/usr/bin/true" }, includeRepoPromptMCPServer: false
        )
        return try ACPAgentSessionController(
            provider: provider,
            runRequest: ACPRunRequest(
                agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil,
                attachments: [], taskLabelKind: nil, sessionModeID: "yolo", autoApproveAllToolPermissions: true
            ),
            host: ACPAgentSessionAppHost(allowsModelCatalogPublication: false)
        )
    }
}
