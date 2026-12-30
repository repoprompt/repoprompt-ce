import Combine
import Foundation
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

@MainActor
private enum AgentSessionHostDrainTestEffects {
    static var empty: AgentSessionHostDrainRuntime.EffectJoin {
        .init(hasPending: { _ in false }, drain: { _ in }, hasPendingInScope: { false }, drainScope: {})
    }
}

private final class AgentSessionHostDrainTestOwner: AgentSessionDrainOwner {}

@MainActor
private final class AgentSessionScopeAppDelegateSpy: AgentSessionScopeAppDelegate {
    var hasPendingWorktree = false
    var drainedWorktrees = 0
    var onDrainLinkSendEffects: (@MainActor (AgentTabSession) async -> Void)?
    var onDrainLinkStopEffects: (@MainActor (AgentTabSession) async -> Void)?

    func submitDirectFollowUp(_: AgentDirectSendQueue.Input, to _: AgentTabSession) async {
        XCTFail("Unexpected direct-send submission during drain")
    }

    func hasPendingWorktreeTransitions() -> Bool {
        hasPendingWorktree
    }

    func drainWorktreeTransitions() async {
        drainedWorktrees += 1
        hasPendingWorktree = false
    }

    func drainLinkSendEffects(for session: AgentTabSession) async {
        await onDrainLinkSendEffects?(session)
    }

    func drainLinkStopEffects(for session: AgentTabSession) async {
        await onDrainLinkStopEffects?(session)
    }
}

@MainActor
private func controlWriterIdentity(
    for session: AgentTabSession,
    scope: AgentSessionRuntimeStore.Scope
) throws -> AgentSessionRuntimeStore.WriterIdentity {
    let id = try XCTUnwrap(session.activeAgentSessionID)
    guard case let .unique(writer) = scope.resolveWriter(sessionID: id), writer.session === session else {
        throw NSError(domain: "Control fixture requires an exact runtime writer", code: 1)
    }
    return writer.identity
}

@MainActor
private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(5),
    condition: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        if ContinuousClock.now >= deadline {
            throw NSError(domain: "Timed out waiting for \(description)", code: 1)
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
final class AgentSessionRuntimeStoreAndDrainTests: XCTestCase {
    func testObservedMembershipFollowsOnlyTheRequestedTabAcrossBulkReplacementAndRemoval() {
        let runtime = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = runtime.makeScope()
        let tab = UUID(), other = UUID()
        let original = scope.makeSession(tabID: tab)
        let replacement = scope.makeSession(tabID: tab)
        let sibling = scope.makeSession(tabID: other)
        scope.installSession(original)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        func track(_ expected: AgentTabSession) {
            withObservationTracking {
                XCTAssertTrue(scope.observation[tab] === expected)
            } onChange: {
                changes.withLock { $0 += 1 }
            }
        }
        track(original)
        scope.replaceSessions([tab: original, other: sibling])
        scope.removeSession(tabID: other)
        XCTAssertEqual(changes.withLock { $0 }, 0)
        scope.replaceSessions([tab: replacement])
        XCTAssertEqual(changes.withLock { $0 }, 1)
        track(replacement)
        scope.removeSession(tabID: tab)
        XCTAssertEqual(changes.withLock { $0 }, 2)
        XCTAssertNil(scope.observation[tab])
    }

    func testWriterRunStateFollowsOnlyUniqueLiveCarrier() throws {
        @MainActor
        final class Deletion {
            var status: AgentSessionDeletionStatus = .live
        }
        let deletion = Deletion()
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in deletion.status }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let other = store.makeScope()
        let tab = UUID(), id = UUID(), workspace = UUID()
        let session = scope.makeSession(tabID: tab)
        let binding = AgentPersistentSessionBindingIdentity(tabID: tab, sessionID: id, workspaceID: workspace)
        session.installPersistentSessionBinding(binding)
        session.runState = .running
        scope.replaceSessions([tab: session])
        func read() -> AgentSessionRuntimeStore.WriterRunState? {
            let scalar = store.writerRunState(workspaceID: workspace, tabID: tab, sessionID: id)
            let batch = store.writerRunStatesBySessionID(workspaceID: workspace, matching: [id], includingTab: { $0 == tab })
            XCTAssertEqual(batch[id]?.status, scalar)
            XCTAssertEqual(batch[id]?.tabID, scalar == nil ? nil : tab)
            return scalar
        }
        #if DEBUG
            var visits = 0
            store.test_onWriterScopeVisit = { visits += 1 }
        #endif
        let initial = try XCTUnwrap(store.writerRunState(workspaceID: workspace, tabID: tab, sessionID: id))
        #if DEBUG
            XCTAssertEqual(visits, 1, "Unrelated scopes must not be visited for a sidebar row")
            visits = 0
            XCTAssertEqual(read(), initial)
            XCTAssertEqual(visits, 2, "Each lookup must resolve only the matching scope")
            visits = 0
            XCTAssertTrue(store.writerRunStatesBySessionID(workspaceID: workspace, matching: [UUID()], includingTab: { _ in true }).isEmpty)
            XCTAssertEqual(visits, 0)
            store.test_onWriterScopeVisit = nil
        #endif
        XCTAssertEqual(initial.state, .running)
        XCTAssertFalse(scope.presentation.hasPresenter(for: session))
        XCTAssertNil(store.writerRunState(workspaceID: UUID(), tabID: tab, sessionID: id))
        XCTAssertNil(store.writerRunState(workspaceID: workspace, tabID: UUID(), sessionID: id))
        XCTAssertNil(store.writerRunState(workspaceID: workspace, tabID: tab, sessionID: UUID()))
        let duplicate = other.makeSession(tabID: UUID())
        duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: id, workspaceID: UUID()))
        other.replaceSessions([duplicate.tabID: duplicate])
        XCTAssertNil(read(), "A conflicting claim in another workspace cannot be filtered out before checking uniqueness")
        other.replaceSessions([:])
        XCTAssertEqual(read(), initial)
        deletion.status = .deleting
        XCTAssertNil(read())
        deletion.status = .deleted
        XCTAssertNil(read())
        deletion.status = .live
        session.installPersistentSessionBinding(.init(tabID: tab, sessionID: UUID(), workspaceID: workspace))
        XCTAssertNil(read())
        session.installPersistentSessionBinding(binding)
        XCTAssertNotEqual(try XCTUnwrap(read()).identity, initial.identity)
        scope.beginRetirement()
        XCTAssertNil(read())
    }

    func testWriterBatchReadsOnlyMatchingSessionIDsAndIncludedTabs() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let workspace = UUID()
        let scope = store.makeScope()
        let ids = [UUID(), UUID(), UUID()]
        let sessions = ids.enumerated().map { index, id in
            let session = scope.makeSession(tabID: UUID())
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: id, workspaceID: index == 2 ? UUID() : workspace))
            return session
        }
        scope.replaceSessions(Dictionary(uniqueKeysWithValues: sessions.map { ($0.tabID, $0) }))
        let expected = try XCTUnwrap(store.writerRunState(workspaceID: workspace, tabID: sessions[0].tabID, sessionID: ids[0]))
        #if DEBUG
            var visits = 0
            store.test_onWriterScopeVisit = { visits += 1 }
            defer { store.test_onWriterScopeVisit = nil }
        #endif
        for candidates in [Set(ids.prefix(2)), Set(ids + [UUID()])] {
            let batch = store.writerRunStatesBySessionID(workspaceID: workspace, matching: candidates) { $0 != sessions[1].tabID }
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[ids[0]]?.tabID, sessions[0].tabID)
            XCTAssertEqual(batch[ids[0]]?.status, expected)
        }
        #if DEBUG
            XCTAssertEqual(visits, 5, "Two requested sessions in the first read and three indexed matches in the second")
        #endif
    }

    func testWriterRunStateInvalidatesOnInstallTransitionAndRemoval() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let tab = UUID(), id = UUID(), workspace = UUID()
        let session = scope.makeSession(tabID: tab)
        session.installPersistentSessionBinding(.init(tabID: tab, sessionID: id, workspaceID: workspace))
        var observed: [AgentSessionRunState?] = []
        let token = store.observeWriterRunStateChanges { changed in
            guard changed.contains(id) else { return }
            observed.append(store.writerRunState(workspaceID: workspace, tabID: tab, sessionID: id)?.state)
        }
        defer { token.cancel() }
        scope.replaceSessions([tab: session])
        try await waitUntil("writer registration") { observed == [.idle] }
        let archive = store.makeLaneArchiveAdmission([.init(workspaceID: workspace, tabID: tab, sessionID: id)])
        XCTAssertTrue(archive.acquire())
        try await waitUntil("archive hides the badge") { observed == [.idle, nil] }
        archive.release()
        try await waitUntil("aborted archive restores the badge") { observed == [.idle, nil, .idle] }
        for state: AgentSessionRunState in [.running, .waitingForApproval, .failed, .idle, .running, .completed] {
            let expected = observed + [state]
            session.runState = state
            try await waitUntil("writer transition to \(state)") { observed == expected }
        }
        scope.replaceSessions([:])
        try await waitUntil("writer release") { observed.last == .some(nil) }
        scope.replaceSessions([tab: session])
        try await waitUntil("writer reinstallation") { observed.last == .some(.completed) }
        scope.beginRetirement()
        try await waitUntil("writer retirement before removal") { observed.last == .some(nil) }
    }

    func testMissingManagedOrSelfCompactJoinCapabilityRetainsWithoutProbeOrRelease() async {
        for missingSelfCompact in [false, true] {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])
            defer {
                scope.replaceSessions([:])
                _ = scope.releaseWriterClaimsAfterDrain()
                scope.acknowledgeDrain()
            }
            var probes = 0
            let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
                managedInput: missingSelfCompact ? AgentSessionHostDrainTestEffects.empty : nil,
                selfCompact: missingSelfCompact ? nil : AgentSessionHostDrainTestEffects.empty,
                finishProvider: { _ in XCTFail("Missing capability is not provider teardown permission") },
                probe: { _, _ in probes += 1
                    return true
                }
            ))
            XCTAssertTrue(scope.settlement(for: session).blockers.contains(.drainCapability))
            drain.attemptRecovery()
            guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("Missing joins cannot default to idle") }
            XCTAssertEqual(probes, 0)
            XCTAssertTrue(scope.sessions[session.tabID] === session)
            XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain())
            XCTAssertEqual(store.retainedDrains.count, 1)
        }
    }

    func testManagedAndSelfCompactEffectJoinsRemainPendingAfterVisibleStateDisappears() async {
        for selfCompact in [false, true] {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])
            let entered = expectation(description: "exact entered producer join")
            let gate = AgentSessionLinkStopSignal<Void>()
            var pending = true
            let join = AgentSessionHostDrainRuntime.EffectJoin(hasPending: { _ in pending }, drain: { exact in
                XCTAssertTrue(exact === session)
                entered.fulfill()
                await gate.value()
                pending = false
                session.noteMonitorObservationInputsChanged()
            }, hasPendingInScope: { pending }, drainScope: {
                if pending {
                    await gate.value()
                    pending = false
                    session.noteMonitorObservationInputsChanged()
                }
            })
            let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
                managedInput: selfCompact ? AgentSessionHostDrainTestEffects.empty : join,
                selfCompact: selfCompact ? join : AgentSessionHostDrainTestEffects.empty,
                finishProvider: { _ in }, probe: { _, current in current() }
            ))
            session.selfCompactState = AgentSelfCompactState()
            XCTAssertTrue(scope.settlement(for: session).blockers.contains(.effects))
            XCTAssertFalse(scope.releaseWriterClaim(for: session), "Phase disappearance is not an entered producer receipt")
            drain.attemptRecovery()
            await fulfillment(of: [entered], timeout: 5)
            let before = await drain.wait(until: .now)
            XCTAssertEqual(before, .timedOut)
            XCTAssertTrue(pending)
            XCTAssertFalse(scope.hasReleasedWriterClaims)
            gate.finish(())
            let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(result, .released)
            XCTAssertFalse(pending)
            XCTAssertTrue(store.retainedDrains.isEmpty)
        }
    }

    func testLegacyPreparedReleaseDoesNotAdoptDormantHostPolicyOrRequireWakeups() {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        session.pendingInstructions = [.providerOnly("already persisted queued work")]
        session.isDirty = true
        scope.beginRetirement()
        XCTAssertTrue(scope.settlement(for: session).legacyDrainCanRelease == false)
        XCTAssertFalse(scope.releaseWriterClaimsAfterDrain(), "Legacy dirty durability remains required")
        session.isDirty = false
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain(), "Full host policy cannot discard queued work")
        XCTAssertTrue(scope.settlementObservers.isEmpty, "Legacy caller installs no new subscription")
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain(), "Existing prepared-owner policy stays compatible until composition cutover")
    }

    func testExplicitRecoveryRechecksUnpublishedBlockerAndReusesRetainedOwner() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let finishedPump = Task<Void, Never> {}
        await finishedPump.value
        session.codexFallbackPumpTask = finishedPump
        let original = AgentSessionHostDrainTestOwner(), replacement = AgentSessionHostDrainTestOwner()
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: original, adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        let reused = AgentSessionHostDrainRuntime.begin(scope: scope, owner: replacement, adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in XCTFail("Must not replace original adapters") }, probe: { _, _ in false }
        ))
        XCTAssertTrue(reused === drain)
        XCTAssertEqual(store.retainedDrains.count, 1)
        drain.attemptRecovery()
        try await waitUntil("drain subscribed to blocker changes") { !scope.settlementObservers.isEmpty }
        XCTAssertNil(drain.outcome)
        session.codexFallbackPumpTask = nil
        // No terminal/publication signal accompanies this private producer handle clearing.
        drain.attemptRecovery()
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(store.retainedDrains.isEmpty)
    }

    func testAcknowledgedDrainCanDeallocateScopeAndSessionGraph() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        weak var weakScope: AgentSessionRuntimeStore.Scope?
        weak var weakSession: AgentTabSession?
        var drain: AgentSessionHostDrainRuntime?
        do {
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])
            weakScope = scope
            weakSession = session
            let owner = AgentSessionHostDrainTestOwner()
            let runtime = AgentSessionHostDrainRuntime.begin(scope: scope, owner: owner, adapters: .init(
                managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                finishProvider: { [owner] _ in withExtendedLifetime(owner) {} }, probe: { _, current in current() }
            ))
            drain = runtime
            runtime.attemptRecovery()
            let result = await runtime.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(result, .released)
        }
        XCTAssertNotNil(weakScope, "An external receipt can still inspect its acknowledged scope")
        XCTAssertNotNil(drain)
        drain = nil
        XCTAssertNil(weakScope)
        XCTAssertNil(weakSession)
        XCTAssertTrue(store.retainedDrains.isEmpty)
    }

    func testDrainRejectsStaleProbeAndRecoveryCannotAdoptReacquiredClaim() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let originalMembership = try XCTUnwrap(scope.membership(of: session)).identity
        // Explicit fixture-only cleanup after assertions; production recovery may not discard
        // this retained failed obligation or use legacy release to adopt a reacquired writer.
        defer {
            scope.replaceSessions([:])
            _ = scope.releaseWriterClaimsAfterDrain()
            scope.acknowledgeDrain()
        }
        let entered = expectation(description: "probe suspended")
        let gate = AgentSessionLinkStopSignal<Bool>()
        var probes = 0
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, _ in
                probes += 1
                if probes == 1 { entered.fulfill()
                    _ = await gate.value()
                }
                return true
            }
        ))
        drain.attemptRecovery()
        await fulfillment(of: [entered], timeout: 5)
        scope.replaceSessions([:])
        scope.replaceSessions([session.tabID: session])
        gate.finish(true)
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("A stale successful probe is not release") }
        scope.noteSettlementChanged()
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(store.retainedDrains.count, 1)
        XCTAssertTrue(scope.sessions[session.tabID] === session)
        drain.attemptRecovery()
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("Explicit recovery cannot adopt the reacquired claim") }
        XCTAssertEqual(probes, 1, "Never probe or release a successor through the original obligation")
        XCTAssertEqual(drain.sessionOutcomes[session.tabID]?.membership, originalMembership)
        XCTAssertTrue(scope.sessions[session.tabID] === session)
        XCTAssertFalse(scope.hasReleasedWriterClaims)
    }

    func testDrainRetainsWithoutJoiningStopWhenRunChangesDuringSendJoin() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        defer {
            scope.replaceSessions([:])
            _ = scope.releaseWriterClaimsAfterDrain()
            scope.acknowledgeDrain()
        }

        let replacementRunID = UUID()
        var stopJoinCount = 0
        let delegate = AgentSessionScopeAppDelegateSpy()
        delegate.onDrainLinkSendEffects = { exact in
            XCTAssertTrue(exact === session)
            exact.installRunID(replacementRunID)
        }
        delegate.onDrainLinkStopEffects = { _ in stopJoinCount += 1 }
        scope.appDelegate = delegate
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in XCTFail("A stale drain cannot finish provider work") },
            probe: { _, _ in false }
        ))

        drain.attemptRecovery()
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else {
            return XCTFail("The originating drain must retain the writer after the run changes")
        }
        XCTAssertEqual(stopJoinCount, 0)
        XCTAssertEqual(scope.sessions[session.tabID]?.runID, replacementRunID)
        XCTAssertFalse(scope.hasReleasedWriterClaims)
    }

    func testDrainRecoveryKeepsCapturedProviderReceiptInsteadOfAdoptingNewRun() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        defer {
            scope.replaceSessions([:])
            _ = scope.releaseWriterClaimsAfterDrain()
            scope.acknowledgeDrain()
        }
        var captures = 0
        var finishes = 0
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            captureProvider: { _ in
                captures += 1
                return .init(finish: { finishes += 1 }, probe: { _ in false })
            }
        ))
        drain.attemptRecovery()
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("The original provider probe must retain") }
        session.installRunID(UUID())
        drain.attemptRecovery()
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("Recovery must not adopt a new run") }
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(finishes, 1, "Do not invoke old teardown under a new execution snapshot")
        XCTAssertFalse(scope.hasReleasedWriterClaims)
    }

    func testDrainWaiterCancellationDoesNotDrainAndSiblingCanRelease() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let blocked = scope.makeSession(tabID: UUID()), sibling = scope.makeSession(tabID: UUID())
        scope.replaceSessions([blocked.tabID: blocked, sibling.tabID: sibling])
        let entered = expectation(description: "blocked probe entered")
        let siblingReleased = expectation(description: "sibling probe entered")
        let gate = AgentSessionLinkStopSignal<Bool>()
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { session, current in
                if session === blocked { entered.fulfill()
                    _ = await gate.value()
                } else { siblingReleased.fulfill() }
                return current()
            }
        ))
        drain.attemptRecovery()
        let observer = Task { await drain.wait(until: .now.advanced(by: .seconds(30))) }
        await fulfillment(of: [entered, siblingReleased], timeout: 5)
        observer.cancel()
        let cancelled = await observer.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertNil(scope.sessions[sibling.tabID])
        XCTAssertTrue(scope.sessions[blocked.tabID] === blocked)
        XCTAssertFalse(scope.hasReleasedWriterClaims)
        XCTAssertEqual(store.retainedDrains.count, 1)
        gate.finish(true)
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
    }

    func testAggregateManagedAndSelfCompactJoinsProtectRemovedObjectEffects() async {
        for selfCompact in [false, true] {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let original = scope.makeSession(tabID: UUID())
            scope.replaceSessions([original.tabID: original])
            scope.replaceSessions([:])
            let gate = AgentSessionLinkStopSignal<Void>()
            var pending = true
            let joins = AgentSessionHostDrainRuntime.EffectJoin(
                hasPending: { $0 === original && pending }, drain: { _ in XCTFail("There is no live participant") },
                hasPendingInScope: { pending }, drainScope: {
                    await gate.value()
                    pending = false
                    scope.noteSettlementChanged()
                }
            )
            let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
                managedInput: selfCompact ? AgentSessionHostDrainTestEffects.empty : joins,
                selfCompact: selfCompact ? joins : AgentSessionHostDrainTestEffects.empty,
                finishProvider: { _ in XCTFail("Removed objects are not new provider targets") }, probe: { _, _ in false }
            ))
            drain.attemptRecovery()
            let before = await drain.wait(until: .now)
            XCTAssertEqual(before, .timedOut)
            XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain(), "An empty live census does not acknowledge aggregate producer exit")
            XCTAssertEqual(store.retainedDrains.count, 1)
            gate.finish(())
            let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(result, .released)
            XCTAssertFalse(pending)
        }
    }

    func testDrainWakesWhenNonterminalContinuationProducerFinishes() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let entered = expectation(description: "continuation producer suspended")
        let gate = AgentSessionLinkStopSignal<Void>()
        scope.continuation.test_beforeScheduledACPFollowUpStart = {
            entered.fulfill()
            await gate.value()
        }
        scope.continuation.scheduleTypedACPFollowUp(session: session, instruction: .providerOnly("unstarted"), launch: nil)
        await fulfillment(of: [entered], timeout: 5)
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertTrue(scope.continuation.hasPendingStarts(for: session))
        gate.finish(())
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertEqual(session.runState, .idle, "No terminal transition is needed to wake the drain")
    }

    func testShutdownUsesOneDeadlineAndRetainsAllTimedOutOwners() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let gate = AgentSessionLinkStopSignal<Void>()
        let preparationGate = AgentSessionLinkStopSignal<Void>()
        let captured = expectation(description: "provider identities captured after original preparation")
        captured.expectedFulfillmentCount = 2
        var preparationCount = 0
        var captureCount = 0
        var drains: [AgentSessionHostDrainRuntime] = []
        for _ in 0 ..< 2 {
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])
            let normalizedRunID = UUID()
            let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
                managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                captureProvider: { original in
                    XCTAssertTrue(original === session)
                    XCTAssertEqual(original.runID, normalizedRunID)
                    captureCount += 1
                    captured.fulfill()
                    return .init(finish: { await gate.value() }, probe: { current in current() })
                }
            ))
            drain.prepareForFinalShutdown {
                preparationCount += 1
                await preparationGate.value()
                session.installRunID(normalizedRunID)
            }
            drain.prepareForFinalShutdown { XCTFail("Repeated shutdown cannot replace the original preparation") }
            drains.append(drain)
        }
        let start = ContinuousClock.now
        let results = await AgentSessionHostDrainRuntime.shutdown(drains)
        XCTAssertEqual(results, [.timedOut, .timedOut])
        XCTAssertLessThan(start.duration(to: .now), .seconds(3), "Two hosts must not each consume a two-second budget")
        XCTAssertEqual(store.retainedDrains.count, 2)
        XCTAssertTrue(drains.allSatisfy { !$0.scope.hasReleasedWriterClaims })
        XCTAssertEqual(preparationCount, 2)
        XCTAssertEqual(captureCount, 0, "A timeout is not original producer completion or permission to capture halfway through teardown")
        preparationGate.finish(())
        await fulfillment(of: [captured], timeout: 5)
        gate.finish(())
        for drain in drains {
            let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(result, .released)
        }
        XCTAssertTrue(store.retainedDrains.isEmpty)
    }

    func testPersistentWriterReceiptCannotRetainOrAdoptAnOwner() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let sessionID = UUID(), workspaceID = UUID()
        weak var weakScope: AgentSessionRuntimeStore.Scope?
        weak var weakSession: AgentTabSession?
        let receipt: AgentSessionRuntimeStore.WriterReceipt
        do {
            let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
            weakSession = session
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let scope = store.makeScope()
            weakScope = scope
            scope.replaceSessions([session.tabID: session])
            guard case let .unique(writer) = store.resolveWriter(sessionID: sessionID) else { return XCTFail("Missing writer") }
            receipt = try XCTUnwrap(AgentSessionRuntimeStore.WriterReceipt(writer.admitCommand(.restored).get()))
            XCTAssertEqual(receipt.disposition(for: session), .current)
            let conflicting = store.makeScope()
            let duplicate = conflicting.makeSession(tabID: UUID())
            duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: sessionID, workspaceID: workspaceID))
            conflicting.replaceSessions([duplicate.tabID: duplicate])
            XCTAssertEqual(receipt.disposition(for: session), .claimLost)
            conflicting.replaceSessions([:])
            XCTAssertEqual(receipt.disposition(for: session), .current)
            scope.beginRetirement()
            XCTAssertEqual(receipt.disposition(for: session), .ownedSuspended)
            scope.replaceSessions([:])
            scope.replaceSessions([session.tabID: session])
            XCTAssertEqual(receipt.disposition(for: session), .claimLost)
        }
        XCTAssertNil(weakScope, "A persistent task's receipt must not retain scope -> session -> task")
        XCTAssertNil(weakSession, "The value identity must not retain the session either")
        XCTAssertEqual(receipt.disposition(for: AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })), .claimLost)
    }

    func testBindingChangesAndDuplicateClaimsStayIndexedWithoutPresentation() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let first = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let second = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let original = UUID(), rebound = UUID()
        first.installPersistentSessionBinding(.init(tabID: first.tabID, sessionID: original))
        second.installPersistentSessionBinding(.init(tabID: second.tabID, sessionID: original))
        store.replaceSessions([first.tabID: first, second.tabID: second])
        XCTAssertTrue(store.sessions[first.tabID] === first)
        XCTAssertEqual(store.liveSessionTabIDs(for: original), [first.tabID, second.tabID])

        first.installPersistentSessionBinding(.init(tabID: first.tabID, sessionID: rebound))
        XCTAssertEqual(store.liveSessionTabIDs(for: original), [second.tabID])
        XCTAssertEqual(store.liveSessionTabIDs(for: rebound), [first.tabID])
        first.installPersistentSessionBinding(nil)
        XCTAssertTrue(store.liveSessionTabIDs(for: rebound).isEmpty)
        store.replaceSessions([first.tabID: first])
        XCTAssertTrue(store.liveSessionTabIDs(for: original).isEmpty)
        XCTAssertNil(second.persistentSessionBindingDidChange)
    }

    func testMembershipTracksUnboundIncarnationsWithoutAdmittingAPersistentWriter() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        XCTAssertNil(scope.membership(of: session))
        scope.replaceSessions([session.tabID: session])
        let original = try XCTUnwrap(scope.membership(of: session))
        XCTAssertTrue(original.isCurrent)
        XCTAssertTrue(original.permitsBindingPreparation)
        scope.replaceSessions([session.tabID: session])
        XCTAssertTrue(original.isCurrent, "Republishing membership is not a new owner")
        scope.replaceSessions([:])
        scope.replaceSessions([session.tabID: session])
        XCTAssertFalse(original.isCurrent, "Even an unbound same-object reacquisition is a new owner")
        let reacquired = try XCTUnwrap(scope.membership(of: session))
        session.installPersistentSessionBinding(nil)
        XCTAssertFalse(reacquired.isCurrent, "An explicit install rotates the existing slot")
        let unbound = try XCTUnwrap(scope.membership(of: session))
        let sessionID = UUID()
        XCTAssertTrue(scope.liveSessionTabIDs(for: sessionID).isEmpty)
        guard case .unavailable(.absent) = store.resolveWriter(sessionID: sessionID) else {
            return XCTFail("An unbound slot cannot elect a persistent writer")
        }
        let binding = AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: sessionID)
        session.installPersistentSessionBinding(binding)
        XCTAssertFalse(unbound.isCurrent)
        let unscoped = try XCTUnwrap(scope.membership(of: session))
        XCTAssertTrue(unscoped.permitsBindingPreparation, "Qualification must not require completed restoration")
        XCTAssertEqual(scope.liveSessionTabIDs(for: sessionID), [session.tabID])
        guard case .unavailable(.unscopedBinding) = store.resolveWriter(sessionID: sessionID) else {
            return XCTFail("Membership is not a workspace or restoration authority")
        }
        scope.beginRetirement()
        XCTAssertTrue(unscoped.isCurrent)
        XCTAssertFalse(unscoped.permitsBindingPreparation)
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain())
        XCTAssertFalse(unscoped.isCurrent)
        XCTAssertNil(scope.membership(of: session))
        XCTAssertTrue(scope.liveSessionTabIDs(for: sessionID).isEmpty)
    }

    func testMembershipRefusesConflictsWithoutLosingItsOriginatingCleanupReceipt() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope(), competing = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let unbound = try XCTUnwrap(scope.membership(of: session))
        competing.replaceSessions([session.tabID: session])
        XCTAssertTrue(unbound.isCurrent)
        XCTAssertFalse(unbound.permitsBindingPreparation, "Another scope cannot lend bootstrap authority")
        competing.replaceSessions([:])
        XCTAssertTrue(unbound.permitsBindingPreparation)
        let binding = AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID())
        session.installPersistentSessionBinding(binding)
        let bound = try XCTUnwrap(scope.membership(of: session))
        let duplicate = competing.makeSession(tabID: UUID())
        duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: binding.sessionID, workspaceID: binding.workspaceID))
        competing.replaceSessions([duplicate.tabID: duplicate])
        XCTAssertTrue(bound.isCurrent)
        XCTAssertFalse(bound.permitsBindingPreparation)
        competing.replaceSessions([:])
        XCTAssertTrue(bound.permitsBindingPreparation)
        let generation = session.beginPersistentBindingTransition()
        XCTAssertTrue(bound.permitsBindingPreparation, "Preparation suspends commands, not its own structural receipt")
        session.finishPersistentBindingTransition(generation: generation)
        XCTAssertTrue(bound.isCurrent)
    }

    func testRetiredCallbackCannotChangeReplacementIndex() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let tabID = UUID(), oldID = UUID(), newID = UUID()
        let old = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        old.installPersistentSessionBinding(.init(tabID: tabID, sessionID: oldID))
        store.replaceSessions([tabID: old])
        let retiredCallback = try XCTUnwrap(old.persistentSessionBindingDidChange)
        let replacement = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        replacement.installPersistentSessionBinding(.init(tabID: tabID, sessionID: newID))
        store.replaceSessions([tabID: replacement])
        XCTAssertNil(old.persistentSessionBindingDidChange)
        old.installPersistentSessionBinding(.init(tabID: tabID, sessionID: UUID()))
        retiredCallback(false)
        XCTAssertTrue(store.sessions[tabID] === replacement)
        XCTAssertTrue(store.liveSessionTabIDs(for: oldID).isEmpty)
        XCTAssertEqual(store.liveSessionTabIDs(for: newID), [tabID])

        // Reinstalling the same object must not detach its live binding callback.
        store.replaceSessions([tabID: replacement])
        replacement.installPersistentSessionBinding(.init(tabID: tabID, sessionID: oldID))
        XCTAssertEqual(store.liveSessionTabIDs(for: oldID), [tabID])
        XCTAssertTrue(store.liveSessionTabIDs(for: newID).isEmpty)
    }

    func testBindingCallbackDoesNotRetainStoreOrSession() throws {
        var store: AgentSessionRuntimeStore.Scope? = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        var session: AgentTabSession? = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        weak let weakStore = store
        weak let weakSession = session
        try store?.replaceSessions([XCTUnwrap(session?.tabID): XCTUnwrap(session)])
        let callback = session?.persistentSessionBindingDidChange
        session = nil
        XCTAssertNotNil(weakSession, "The store owns the live object.")
        store = nil
        XCTAssertNil(weakStore)
        XCTAssertNil(weakSession, "The derived-index callback must not form a retain cycle.")
        callback?(false)
    }

    func testWriterResolutionPinsWorkspaceObjectAndIncarnation() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let workspaceID = UUID(), sessionID = UUID()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        guard case .unavailable(.absent) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("No live claim must not elect a writer")
        }
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        scope.replaceSessions([session.tabID: session])
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("The exact scoped object must resolve")
        }
        XCTAssertTrue(writer.isCurrent)
        XCTAssertTrue(writer.session === session)
        guard case .conflicting = store.resolveWriter(workspaceID: UUID(), sessionID: sessionID) else {
            return XCTFail("A workspace mismatch must fail closed")
        }
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        XCTAssertFalse(writer.isCurrent, "Same UUID with a new generation cannot reuse a lease")
        _ = session.beginPersistentBindingTransition()
        guard case .unavailable(.bindingTransition) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("An in-flight rebind is not an admitted writer")
        }
    }

    func testUnscopedBindingCannotAdmitWriterAndLeaseRetainsScope() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        var scope: AgentSessionRuntimeStore.Scope? = store.makeScope()
        weak let retainedScope = scope
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let workspaceID = UUID(), sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID))
        scope?.replaceSessions([session.tabID: session])
        guard case .unavailable(.unscopedBinding) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("No selected-window fallback may supply missing workspace authority")
        }
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        var lease: AgentSessionRuntimeStore.Writer?
        if case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) {
            lease = writer
        }
        XCTAssertTrue(try XCTUnwrap(lease).isCurrent)
        scope = nil
        XCTAssertNotNil(retainedScope, "An admitted command keeps its exact owner alive across suspension")
        lease = nil
        XCTAssertNil(retainedScope)
        guard case .unavailable(.absent) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("A completed command leaves no phantom writer after its scope retires")
        }
    }

    func testConflictingScopesAreNotElectedAndRetiredScopesDoNotLeaveClaims() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let first = store.makeScope()
        var second: AgentSessionRuntimeStore.Scope? = store.makeScope()
        let workspaceID = UUID(), sessionID = UUID(), tabID = UUID()
        let a = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        let b = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        for session in [a, b] {
            session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        }
        first.replaceSessions([tabID: a])
        second?.replaceSessions([tabID: b])
        guard case .conflicting = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Agreeing metadata on distinct live objects is still conflicting writers")
        }
        second = nil
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("A dead scope cannot retain a phantom claim")
        }
        XCTAssertTrue(writer.session === a)
        first.replaceSessions([:])
        XCTAssertFalse(writer.isCurrent)
    }

    func testCommandCapabilityRejectsConflictsAndSameIdentityRebind() throws {
        let workspaceID = UUID()
        let claim = AgentSessionCreationClaim(workspaceID: workspaceID)
        @MainActor final class Deletion { var inProgress = false }
        let deletion = Deletion()
        let store = AgentSessionRuntimeStore(
            deletionStatus: { sessionID in
                deletion.inProgress && sessionID == claim.sessionID ? .deleting : .live
            },
            reconcileContextWindow: { _ in }
        )
        let scope = store.makeScope(), competing = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        let binding = AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspaceID)
        session.installPersistentSessionBinding(binding)
        let creation = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspaceID))
        scope.replaceSessions([session.tabID: session])
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: claim.sessionID) else {
            return XCTFail("Exact runtime must admit first configuration without presentation")
        }
        let command = try writer.admitCommand(.creation(creation)).get()
        XCTAssertNil(AgentSessionRuntimeStore.WriterReceipt(command), "Persistent provider tasks require restored admission")
        XCTAssertTrue(command.isCurrent)
        XCTAssertEqual(command.identity.restoration, session.currentRestorationBindingToken)
        deletion.inProgress = true
        XCTAssertFalse(command.isCurrent)
        XCTAssertEqual(writer.query()?.commandRejection, .deleted)
        deletion.inProgress = false
        XCTAssertTrue(command.isCurrent)
        let replica = AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })
        replica.installPersistentSessionBinding(binding)
        XCTAssertTrue(command.isCurrent, "An unregistered UI replica is not another writer")
        competing.replaceSessions([replica.tabID: replica])
        XCTAssertFalse(command.isCurrent, "An actual competing runtime claim fails closed")
        XCTAssertNil(writer.query())
        competing.replaceSessions([:])
        XCTAssertTrue(command.isCurrent)
        _ = session.beginPersistentBindingTransition()
        session.installPersistentSessionBinding(binding)
        XCTAssertFalse(command.isCurrent, "Even an identical binding has a new restoration incarnation")
        XCTAssertNil(writer.query())
        guard case let .unique(rebound) = store.resolveWriter(workspaceID: workspaceID, sessionID: claim.sessionID) else {
            return XCTFail("Expected rebound writer")
        }
        scope.replaceSessions([replica.tabID: replica])
        guard case let .unique(replaced) = store.resolveWriter(workspaceID: workspaceID, sessionID: claim.sessionID) else {
            return XCTFail("Expected replacement writer")
        }
        XCTAssertNotEqual(replaced.identity, rebound.identity, "A replacement cannot inherit its predecessor's acknowledgement")
        XCTAssertEqual(replaced.restoration, writer.restoration)
        XCTAssertNotEqual(replaced.identity, writer.identity, "Copied binding tokens do not make two objects the same incarnation")
        XCTAssertFalse(rebound.isCurrent)
        scope.replaceSessions([replica.tabID: replica])
        XCTAssertTrue(replaced.isCurrent, "Republishing the same object preserves its claim")
        scope.replaceSessions([:])
        scope.replaceSessions([replica.tabID: replica])
        XCTAssertFalse(replaced.isCurrent, "Reacquiring a released claim cannot revive an old acknowledgement")
        guard case let .unique(reacquired) = store.resolveWriter(workspaceID: workspaceID, sessionID: claim.sessionID) else {
            return XCTFail("Expected a newly admitted claim")
        }
        XCTAssertNotEqual(reacquired.identity.incarnationID, replaced.identity.incarnationID)
    }

    func testSameObjectInTwoScopesRemainsConflictingAcrossRebind() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let first = store.makeScope(), second = store.makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let workspaceID = UUID(), oldID = UUID(), newID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: oldID, workspaceID: workspaceID))
        first.replaceSessions([session.tabID: session])
        second.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: newID, workspaceID: workspaceID))
        guard case .conflicting = store.resolveWriter(workspaceID: workspaceID, sessionID: newID) else {
            return XCTFail("Rebinding cannot hide a competing scope")
        }
        first.replaceSessions([:])
        XCTAssertNotNil(session.persistentSessionBindingDidChange)
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: oldID, workspaceID: workspaceID))
        XCTAssertEqual(second.liveSessionTabIDs(for: oldID), [session.tabID])
    }

    func testRetirementBlocksSuccessorButPreservesOriginatingWriterUntilAcknowledgedDrain() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope(), successor = store.makeScope()
        let workspaceID = UUID(), sessionID = UUID()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        scope.replaceSessions([session.tabID: session])
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected exact originating writer")
        }
        let replacement = AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })
        XCTAssertFalse(successor.permitsBinding(sessionID, on: replacement), "A cold replica cannot create a second writer")
        XCTAssertFalse(scope.permitsBinding(sessionID, on: replacement), "Another object in the same scope is not the writer")
        XCTAssertTrue(scope.permitsBinding(sessionID, on: session))
        guard case let .unique(sessionOnlyWriter) = store.resolveWriter(sessionID: sessionID) else {
            return XCTFail("Session-only lookup must use the runtime's workspace, not UI metadata")
        }
        XCTAssertEqual(sessionOnlyWriter.identity, writer.identity)
        scope.beginRetirement()
        XCTAssertTrue(store.hasRetiringWriter(sessionID: sessionID))
        XCTAssertFalse(successor.permitsBinding(sessionID, on: replacement))
        XCTAssertTrue(scope.permitsBinding(sessionID, on: session), "Originating final save keeps its capability")
        XCTAssertTrue(writer.isCurrent)
        session.isDirty = true
        XCTAssertFalse(scope.releaseWriterClaimsAfterDrain(), "A failed save must retain the claim")
        session.isDirty = false
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
        XCTAssertFalse(scope.releaseWriterClaimsAfterDrain(), "An unsettled terminal publication still owns the session")
        session.runLifecycle.completeTerminalCommit()
        XCTAssertTrue(scope.saveQueue.begin(sessionID: sessionID))
        XCTAssertFalse(scope.releaseWriterClaimsAfterDrain(), "A possible durable effect must finish first")
        _ = scope.saveQueue.finish(sessionID: sessionID)
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain())
        XCTAssertFalse(writer.isCurrent, "Even a retained old scope cannot compete with the successor")
        XCTAssertFalse(store.hasRetiringWriter(sessionID: sessionID))
        XCTAssertTrue(successor.permitsBinding(sessionID, on: replacement))
        scope.replaceSessions([session.tabID: session])
        XCTAssertTrue(scope.sessions.isEmpty, "A released scope cannot resurrect its old writer")
    }

    func testPerSessionReleaseRequiresRetirementAndPreservesBusySiblingIdentity() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let workspaceID = UUID()
        let first = scope.makeSession(tabID: UUID()), sibling = scope.makeSession(tabID: UUID())
        for session in [first, sibling] {
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        }
        scope.replaceSessions([first.tabID: first, sibling.tabID: sibling])
        let origin = try controlWriterIdentity(for: sibling, scope: scope)
        XCTAssertFalse(scope.releaseWriterClaim(for: first), "An idle label is not a retirement fence")
        sibling.runState = .running
        sibling.isDirty = true
        let siblingID = try XCTUnwrap(sibling.activeAgentSessionID)
        XCTAssertTrue(scope.saveQueue.begin(sessionID: siblingID))
        scope.beginRetirement()
        first.isDirty = true
        XCTAssertFalse(scope.releaseWriterClaim(for: first), "Failed durability keeps the exact writer")
        first.isDirty = false
        XCTAssertTrue(scope.releaseWriterClaim(for: first), "A sibling's run/save does not join this session's drain")
        XCTAssertTrue(try scope.liveSessionTabIDs(for: XCTUnwrap(first.activeAgentSessionID)).isEmpty)
        XCTAssertTrue(scope.sessions[sibling.tabID] === sibling)
        XCTAssertEqual(try controlWriterIdentity(for: sibling, scope: scope), origin)
        XCTAssertFalse(scope.releaseWriterClaim(for: first), "Release is exact-object and cannot be repeated")
        scope.replaceSessions([first.tabID: first, sibling.tabID: sibling])
        XCTAssertNil(scope.sessions[first.tabID], "A stale map publication must not resurrect a released claim")
        XCTAssertEqual(try controlWriterIdentity(for: sibling, scope: scope), origin)
        XCTAssertFalse(scope.releaseWriterClaim(for: sibling))
        sibling.runState = .completed
        sibling.isDirty = false
        XCTAssertFalse(scope.releaseWriterClaim(for: sibling), "Its own save is still in flight")
        _ = scope.saveQueue.finish(sessionID: siblingID)
        XCTAssertTrue(scope.releaseWriterClaim(for: sibling))
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain())
    }

    func testSessionKeyedContinuationDrainCannotBeAcknowledgedByCancellingWaiter() async {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let first = scope.makeSession(tabID: UUID()), sibling = scope.makeSession(tabID: UUID())
        scope.replaceSessions([first.tabID: first, sibling.tabID: sibling])
        let entered = expectation(description: "sibling producer entered")
        var release: CheckedContinuation<Void, Never>?
        let launch = AgentSessionRunContinuationRuntime.Launch { session, _, _ in
            if session === sibling {
                await withCheckedContinuation { release = $0
                    entered.fulfill()
                }
            }
        }
        scope.continuation.scheduleTypedACPFollowUp(session: sibling, instruction: .providerOnly("held sibling"), launch: launch)
        await fulfillment(of: [entered], timeout: 2)
        scope.continuation.scheduleTypedACPFollowUp(session: first, instruction: .providerOnly("independent"), launch: launch)
        await scope.continuation.drainPendingStarts(for: first)
        XCTAssertFalse(scope.continuation.hasPendingStarts(for: first))
        XCTAssertTrue(scope.continuation.hasPendingStarts(for: sibling))
        let replacement = AgentTabSession(tabID: sibling.tabID, reconcileContextWindow: { _ in })
        XCTAssertFalse(scope.continuation.hasPendingStarts(for: replacement), "A recycled tab cannot inherit the original producer")
        await scope.continuation.drainPendingStarts(for: replacement)
        scope.beginRetirement()
        first.isDirty = false
        sibling.isDirty = false
        XCTAssertTrue(scope.releaseWriterClaim(for: first))
        XCTAssertFalse(scope.releaseWriterClaim(for: sibling))
        let joining = expectation(description: "cancelled waiter joined")
        var drained = false
        let drain = Task {
            joining.fulfill()
            await scope.continuation.drainPendingStarts(for: sibling)
            drained = true
        }
        await fulfillment(of: [joining], timeout: 2)
        drain.cancel()
        XCTAssertFalse(drained)
        release?.resume()
        await drain.value
        XCTAssertTrue(drained)
        XCTAssertFalse(scope.continuation.hasPendingStarts)
        XCTAssertFalse(sibling.mcpFollowUpRunPending)
        sibling.isDirty = false
        XCTAssertTrue(scope.releaseWriterClaim(for: sibling))
    }

    func testSettlementSeparatesLiveWorkDrainEffectsAndDurability() {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = scope.makeSession(tabID: UUID())
        let sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
        scope.replaceSessions([session.tabID: session])
        session.isDirty = false
        XCTAssertTrue(scope.settlement(for: session).isSettled)
        session.runState = .waitingForQuestion
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.run), "Waiting is live work, not a settlement boundary")
        session.runState = .completed
        let ownership = session.beginRunAttempt(source: "settlement-characterisation")
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.run), "An idle label cannot hide an owned attempt")
        XCTAssertTrue(session.endRunAttempt(ifCurrent: ownership, source: "settlement-test"))
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
        XCTAssertFalse(scope.settlement(for: session).isQuiescent)
        session.runLifecycle.completeTerminalCommit()
        session.mcpFollowUpRunPending = true
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.pendingStart))
        session.mcpFollowUpRunPending = false
        session.selfCompactAdmissionPendingID = UUID()
        XCTAssertFalse(scope.settlement(for: session).isQuiescent)
        session.selfCompactAdmissionPendingID = nil
        session.pendingInstructions = [.providerOnly("persisted queued instruction")]
        session.isDirty = false
        XCTAssertFalse(scope.settlement(for: session).isSettled)
        XCTAssertTrue(scope.settlement(for: session).legacyDrainCanRelease, "Legacy retirement keeps its prior acknowledgement contract")
        session.pendingInstructions = []
        session.codexFallbackPumpTask = Task {}
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.provider))
        session.codexFallbackPumpTask = nil
        session.isDirty = true
        XCTAssertTrue(scope.settlement(for: session).isQuiescent, "The existing handoff save may prepare a dirty payload")
        XCTAssertFalse(scope.settlement(for: session).isSettled)
        session.isDirty = false
        XCTAssertTrue(scope.saveQueue.begin(sessionID: sessionID))
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.effects))
        XCTAssertFalse(scope.settlement(for: session).isSettled)
        _ = scope.saveQueue.finish(sessionID: sessionID)
        XCTAssertTrue(scope.settlement(for: session).isSettled)
        scope.replaceSessions([session.tabID: AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })])
        XCTAssertEqual(scope.settlement(for: session).blockers, [.notInstalled])
    }

    func testTypedScopeAppDelegateBlocksSettlementAndDrainsWithoutClosureBag() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let delegate = AgentSessionScopeAppDelegateSpy()
        scope.appDelegate = delegate
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])

        delegate.hasPendingWorktree = true
        XCTAssertTrue(scope.hasPendingHostEffects)
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.worktree))

        delegate.hasPendingWorktree = false
        XCTAssertTrue(scope.settlement(for: session).isSettled)

        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        drain.attemptRecovery()
        let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(outcome, .released)
        XCTAssertGreaterThanOrEqual(delegate.drainedWorktrees, 1)
    }

    func testLiveReadsValidateOnlyClaimedScopesAndRejectReacquisition() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let other = store.makeScope()
        let tabID = UUID(), sessionID = UUID(), workspaceID = UUID()
        let session = scope.makeSession(tabID: tabID)
        let binding = AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID)
        session.installPersistentSessionBinding(binding)
        scope.replaceSessions([tabID: session])
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected the original writer")
        }
        #if DEBUG
            var visits = 0
            store.test_onWriterScopeVisit = { visits += 1 }
            XCTAssertNotNil(writer.readConversationTailSnapshot())
            store.test_onWriterScopeVisit = nil
            XCTAssertEqual(visits, 1, "Unrelated scopes must not be visited for each live read")
        #endif
        XCTAssertNil(writer.readSharedTurnTarget(forSubmission: true))
        XCTAssertNotNil(writer.readSharedTurnTarget(), "Stop can still target the loading session")
        let replica = other.makeSession(tabID: tabID)
        replica.installPersistentSessionBinding(binding)
        other.replaceSessions([tabID: replica])
        XCTAssertNil(writer.readPeerReadiness())
        XCTAssertNil(writer.readConversationTailSnapshot())
        other.replaceSessions([:])
        XCTAssertNotNil(writer.readPeerReadiness())

        session.beginPersistentBindingTransition()
        XCTAssertNil(writer.readLiveTranscriptState())
        session.installPersistentSessionBinding(binding)
        guard case let .unique(rebound) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected the same session to own a new incarnation")
        }
        XCTAssertTrue(writer.session === rebound.session)
        XCTAssertNotEqual(writer.identity, rebound.identity)
        XCTAssertNil(writer.readLiveTranscriptState())
        XCTAssertNotNil(rebound.readLiveTranscriptState())
    }

    func testWriterValueReadBoundaryProjectsSnapshotsTracksPendingMutationsAndFencesStaleOwners() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let workspaceID = UUID()
        let sessionID = UUID()
        let session = scope.makeSession(tabID: UUID())
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-5.4"
        session.selectedReasoningEffortRaw = "high"
        session.runState = .running
        session.runningStatusText = "  Running tool  "
        scope.replaceSessions([session.tabID: session])

        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected unique writer")
        }

        // 1. Live transcript state reflects pending raw mutations even before derived sync completes.
        session.appendItem(.init(kind: .user, text: "Inspect runtime", sequenceIndex: 0))
        let liveBefore = try XCTUnwrap(writer.readLiveTranscriptState())
        XCTAssertEqual(liveBefore.sessionID, sessionID)
        XCTAssertEqual(liveBefore.workspaceID, workspaceID)
        XCTAssertEqual(liveBefore.selectedAgent, .codexExec)
        XCTAssertEqual(liveBefore.selectedModelRaw, "gpt-5.4")
        XCTAssertEqual(liveBefore.transcript.turns.count, 1)
        XCTAssertEqual(liveBefore.transcript.turns.first?.request?.text, "Inspect runtime")

        session.appendItem(.init(kind: .assistant, text: "Streaming answer", sequenceIndex: 1, isStreaming: true))
        let liveAfter = try XCTUnwrap(writer.readLiveTranscriptState())
        XCTAssertNotEqual(liveAfter.mutationRevision, liveBefore.mutationRevision)
        XCTAssertEqual(liveAfter.transcript.turns.first?.allActivities.last?.text, "Streaming answer")
        XCTAssertTrue(liveBefore.transcript.allActivities.isEmpty, "The prior read must stay frozen")

        // 2. Peer snapshot, shared turn target, ask-user draft, and conversation tail read cleanly.
        let interactionID = UUID()
        let question = AgentAskUserQuestion(id: "q1", question: "Proceed?", options: [])
        let interaction = AgentAskUserInteraction(id: interactionID, questions: [question])
        var pendingAskUser = AgentAskUserPendingState(interaction: interaction)
        pendingAskUser.draftsByQuestionID["q1"] = AgentAskUserDraft(customResponse: "Yes")
        session.pendingAskUser = pendingAskUser

        let peer = try XCTUnwrap(writer.readPeerTranscriptSnapshot())
        XCTAssertEqual(peer.identity, writer.identity)
        XCTAssertEqual(peer.runState, .running)
        XCTAssertEqual(peer.runningStatusText, "Running tool")
        XCTAssertEqual(peer.selectedAgent, .codexExec)
        XCTAssertEqual(peer.selectedModelRaw, "gpt-5.4")
        XCTAssertEqual(peer.selectedReasoningEffortRaw, "high")
        XCTAssertEqual(peer.pendingInteraction, .askUser(pendingAskUser))
        XCTAssertEqual(writer.readPendingAskUser(), pendingAskUser)
        XCTAssertEqual(writer.readSharedTurnTarget(forSubmission: true), peer.turnTarget)
        XCTAssertTrue(AgentSessionRuntimeStore.permitsSubmission(peer.turnTarget, to: session))
        XCTAssertEqual(writer.readSharedTurnTarget(), peer.turnTarget)
        XCTAssertEqual(writer.readAskUserDraft(interactionID: interactionID, questionID: "q1")?.customResponse, "Yes")
        XCTAssertNil(writer.readAskUserDraft(interactionID: interactionID, questionID: "unknown"))
        XCTAssertNil(writer.readAskUserDraft(interactionID: UUID(), questionID: "q1"))

        let tail = try XCTUnwrap(writer.readConversationTailSnapshot())
        XCTAssertEqual(tail.tabID, session.tabID)
        XCTAssertEqual(tail.runState, .running)
        XCTAssertTrue(tail.hasPendingInteraction)
        XCTAssertEqual(tail.workingItems.count, 2)

        // Changing model invalidates the captured shared turn target.
        session.selectedModelRaw = "gpt-5.3"
        XCTAssertFalse(AgentSessionRuntimeStore.permitsSubmission(peer.turnTarget, to: session))

        // 3. Stale writer fails closed across every value read method.
        scope.replaceSessions([:])
        XCTAssertNil(writer.readLiveTranscriptState())
        XCTAssertNil(writer.readPeerReadiness())
        XCTAssertNil(writer.readPeerTranscriptSnapshot())
        XCTAssertNil(writer.readConversationTailSnapshot())
        XCTAssertNil(writer.readSharedTurnTarget())
        XCTAssertNil(writer.readAskUserDraft(interactionID: interactionID, questionID: "q1"))
        XCTAssertNil(writer.readPendingAskUser())
    }
}
