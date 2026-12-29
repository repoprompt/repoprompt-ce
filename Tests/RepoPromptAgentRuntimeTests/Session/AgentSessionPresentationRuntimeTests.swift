import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class TestAgentSessionPresenter: AgentSessionPresenter {
    var onActivityChanged: ((AgentTabSession, Bool) -> Void)?
    var onRefresh: ((AgentTabSession, Bool, AgentSessionPresentationRefreshScope) -> Void)?
    var onTurnComplete: ((AgentTabSession) -> Void)?
    var onTurnFailed: ((AgentTabSession, String?) -> Void)?
    var onComposerClaim: ((AgentTabSession) -> Void)?
    var onIsAvailable: (() -> Bool)?
    var onAdmitsNewWork: (() -> Bool)?
    var onIsActivelyPresenting: ((AgentTabSession) -> Bool)?
    var onDerivedTranscript: ((AgentTabSession) -> Void)?

    init(
        activityChanged: ((AgentTabSession, Bool) -> Void)? = nil,
        refresh: ((AgentTabSession, Bool, AgentSessionPresentationRefreshScope) -> Void)? = nil,
        turnComplete: ((AgentTabSession) -> Void)? = nil,
        turnFailed: ((AgentTabSession, String?) -> Void)? = nil,
        composerClaim: ((AgentTabSession) -> Void)? = nil,
        derivedTranscript: ((AgentTabSession) -> Void)? = nil,
        isAvailable: (() -> Bool)? = nil,
        admitsNewWork: (() -> Bool)? = nil,
        isActivelyPresenting: ((AgentTabSession) -> Bool)? = nil
    ) {
        onActivityChanged = activityChanged
        onRefresh = refresh
        onTurnComplete = turnComplete
        onTurnFailed = turnFailed
        onComposerClaim = composerClaim
        onDerivedTranscript = derivedTranscript
        onIsAvailable = isAvailable
        onAdmitsNewWork = admitsNewWork
        onIsActivelyPresenting = isActivelyPresenting
    }

    func derivedTranscript(_ session: AgentTabSession) {
        onDerivedTranscript?(session)
    }

    func isActivelyPresenting(_ session: AgentTabSession) -> Bool {
        onIsActivelyPresenting?(session) ?? false
    }

    func activityChanged(_ session: AgentTabSession, isActive: Bool) {
        onActivityChanged?(session, isActive)
    }

    func refresh(_ session: AgentTabSession, urgent: Bool, scope: AgentSessionPresentationRefreshScope) {
        onRefresh?(session, urgent, scope)
    }

    func turnComplete(_ session: AgentTabSession) {
        onTurnComplete?(session)
    }

    func turnFailed(_ session: AgentTabSession, error: String?) {
        onTurnFailed?(session, error)
    }

    func composerClaim(_ session: AgentTabSession) {
        onComposerClaim?(session)
    }

    func isAvailable() -> Bool {
        onIsAvailable?() ?? true
    }

    func admitsNewWork() -> Bool {
        onAdmitsNewWork?() ?? true
    }
}

@MainActor
final class AgentSessionPresentationRuntimeTests: XCTestCase {
    func testTranscriptDeliverySkipsCancelledReaderAndDefersNewReader() {
        let presentation = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var deliveries: [String] = []
        var later: AgentRuntimeSubscription?
        var replacement: AgentRuntimeSubscription?
        let first = presentation.observeTranscriptChanges(for: session) {
            deliveries.append("first")
            later?.cancel()
            if replacement == nil {
                replacement = presentation.observeTranscriptChanges(for: session) {
                    deliveries.append("replacement")
                }
            }
        }
        defer {
            first.cancel()
            later?.cancel()
            replacement?.cancel()
        }
        later = presentation.observeTranscriptChanges(for: session) { deliveries.append("cancelled") }

        presentation.transcriptSnapshotChanged(session)
        XCTAssertEqual(deliveries, ["first"])
        presentation.notifyTranscriptReaders()
        XCTAssertEqual(deliveries, ["first", "first", "replacement"])
        first.cancel()
        presentation.transcriptSnapshotChanged(session)
        XCTAssertEqual(deliveries, ["first", "first", "replacement", "replacement"])
    }

    func testCancellingObserverReleasesCapturedSubscriptionOutsideLock() {
        let source = AgentRuntimeEventBroadcaster<Int>()
        var deliveries: [Int] = []
        func makeOuter() -> AgentRuntimeSubscription {
            let inner = source.observe { deliveries.append($0) }
            return source.observe { [inner] _ in withExtendedLifetime(inner) {} }
        }

        let outer = makeOuter()
        source.send(1)
        outer.cancel()
        outer.cancel()
        source.send(2)
        XCTAssertEqual(deliveries, [1])
    }

    func testDroppingPopulatedScopeInvalidatesWriterCensus() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        var scope: AgentSessionRuntimeStore.Scope? = store.makeScope()
        let child = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let workspaceID = UUID()
        let sessionID = UUID()
        child.installPersistentSessionBinding(.init(tabID: child.tabID, sessionID: sessionID, workspaceID: workspaceID))
        let installed = expectation(description: "initial writer delivered")
        var didFulfillInstalled = false
        let initial = store.observeWriterRunStateChanges { ids in
            guard !didFulfillInstalled, ids.contains(sessionID) else { return }
            didFulfillInstalled = true
            installed.fulfill()
        }
        defer { initial.cancel() }
        scope?.installSession(child)
        await fulfillment(of: [installed], timeout: 5)
        XCTAssertEqual(store.censusSessions(workspaceID: workspaceID).count, 1)

        // Only a separate invalidation after release can satisfy the second expectation.
        let released = expectation(description: "writer no longer present")
        var didFulfillReleased = false
        let observer = store.observeWriterRunStateChanges { ids in
            guard !didFulfillReleased, ids.contains(sessionID) else { return }
            didFulfillReleased = true
            released.fulfill()
        }
        defer { observer.cancel() }
        scope = nil
        await fulfillment(of: [released], timeout: 5)
        XCTAssertTrue(store.censusSessions(workspaceID: workspaceID).isEmpty)
    }

    func testDetachLeavesWriterAndActivityOwnedWithoutPresentation() throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let workspaceID = UUID(), sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.runState = .running
        scope.replaceSessions([session.tabID: session])
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
            return XCTFail("Expected exact runtime owner")
        }
        let events = Events()
        let attachment = scope.presentation.attach(session, presenter: events.makePresenter())
        let hooks = scope.presentation.makeRunHooks()
        hooks.setAgentRunActive(session, true)
        let startedAt = try XCTUnwrap(session.activeAgentRunStartedAt)
        XCTAssertEqual(events.activity, [true])
        scope.presentation.detach(attachment)
        hooks.requestUIRefresh(session, true)
        hooks.notifyAgentTurnComplete(session)
        hooks.notifyAgentTurnFailed(session, "late failure")
        hooks.setAgentRunActive(session, true)
        XCTAssertEqual(session.activeAgentRunStartedAt, startedAt)
        XCTAssertEqual(session.runState, .running)
        XCTAssertTrue(writer.isCurrent, "Presentation detachment must never release writer ownership")
        hooks.setAgentRunActive(session, false)
        XCTAssertNil(session.activeAgentRunStartedAt, "Runtime accounting still settles with no presenter")
        XCTAssertEqual(events.activity, [true])
        XCTAssertEqual(events.refreshes, 0)
        XCTAssertEqual(events.completions, 0)
        XCTAssertEqual(events.failures, 0)
    }

    func testPresenterClosedToAdmissionStillReceivesTerminalActivityUntilDetach() {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let events = Events()
        var closing = false
        let presenter = events.makePresenter(admitsNewWork: { !closing })
        let attachment = runtime.attach(session, presenter: presenter)
        XCTAssertEqual(runtime.admissionAttachment(for: session), attachment)
        runtime.setAgentRunActive(session, isActive: true)

        closing = true
        XCTAssertNil(runtime.admissionAttachment(for: session))
        XCTAssertTrue(runtime.hasPresenter(for: session))
        runtime.setAgentRunActive(session, isActive: false)
        XCTAssertEqual(events.activity, [true, false])

        runtime.detach(attachment)
        XCTAssertFalse(runtime.hasPresenter(for: session))
    }

    func testOldDetachCannotDisconnectNewAttachmentAndRecycledTabCannotReceiveCallbacks() {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let oldEvents = Events(), newEvents = Events(), replacementEvents = Events()
        let old = runtime.attach(session, presenter: oldEvents.makePresenter())
        let current = runtime.attach(session, presenter: newEvents.makePresenter())
        runtime.detach(old)
        let hooks = runtime.makeRunHooks()
        hooks.requestUIRefresh(session, true)
        XCTAssertEqual(oldEvents.refreshes, 0)
        XCTAssertEqual(newEvents.refreshes, 1)
        runtime.detach(current)
        let replacement = AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })
        _ = runtime.attach(replacement, presenter: replacementEvents.makePresenter())
        hooks.requestUIRefresh(session, true)
        hooks.notifyAgentTurnComplete(session)
        hooks.setAgentRunActive(session, true)
        XCTAssertNil(replacement.activeAgentRunStartedAt)
        XCTAssertEqual(replacementEvents.refreshes, 0)
        hooks.requestUIRefresh(replacement, true)
        XCTAssertEqual(replacementEvents.refreshes, 1)
    }

    func testReattachmentSeedsAlreadySettledStateWithoutReplayingCompletion() throws {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let outgoing = Events(), incoming = Events()
        let initial = runtime.attach(session, presenter: outgoing.makePresenter())
        let hooks = runtime.makeRunHooks()
        session.runState = .running
        hooks.setAgentRunActive(session, true)
        runtime.detach(initial)
        session.runState = .idle
        hooks.setAgentRunActive(session, false)
        hooks.notifyAgentTurnComplete(session)

        var epochIsCurrent = true
        var seeds = 0
        let next = try XCTUnwrap(runtime.attachCurrent(session, presenter: incoming.makePresenter(), isDestinationCurrent: { epochIsCurrent }) { settled in
            XCTAssertTrue(settled === session)
            XCTAssertEqual(settled.runState, .idle)
            XCTAssertNil(settled.activeAgentRunStartedAt)
            seeds += 1
        })
        XCTAssertEqual(seeds, 1)
        XCTAssertEqual(incoming.completions, 0)
        runtime.detach(initial)
        hooks.requestUIRefresh(session, true)
        XCTAssertEqual(incoming.refreshes, 1)
        epochIsCurrent = false
        hooks.requestUIRefresh(session, true)
        XCTAssertEqual(incoming.refreshes, 1)
        runtime.detach(next)
    }

    func testRejectedProvisionalAttachmentLeavesCurrentPresenterInstalled() {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let incumbent = Events(), candidate = Events()
        _ = runtime.attach(session, presenter: incumbent.makePresenter())
        var destinationIsCurrent = true
        runtime.detachedSink = .init(turnComplete: { _ in }, turnFailed: { _, _ in }, stateChanged: {
            destinationIsCurrent = false
        })

        let refused = runtime.attachCurrent(session, presenter: candidate.makePresenter(), isDestinationCurrent: { destinationIsCurrent }) { _ in
            XCTFail("The destination was invalidated before seeding")
        }

        XCTAssertNil(refused)
        runtime.makeRunHooks().requestUIRefresh(session, true)
        XCTAssertEqual(incumbent.refreshes, 1)
        XCTAssertEqual(candidate.refreshes, 0)
    }

    func testReentrantSuccessorAttachmentPreventsObsoleteSeed() {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let obsolete = Events(), successor = Events()
        runtime.detachedSink = .init(turnComplete: { _ in }, turnFailed: { _, _ in }, stateChanged: {
            runtime.detachedSink = nil
            _ = runtime.attach(session, presenter: successor.makePresenter())
        })

        let stale = runtime.attachCurrent(session, presenter: obsolete.makePresenter(), isDestinationCurrent: { true }) { _ in
            XCTFail("An obsolete presenter must not seed over its successor")
        }

        XCTAssertNil(stale)
        runtime.makeRunHooks().requestUIRefresh(session, true)
        XCTAssertEqual(successor.refreshes, 1)
        XCTAssertEqual(obsolete.refreshes, 0)
    }

    func testRouterHooksDoNotRetainOptionalPresenter() throws {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var presenter: Events? = Events()
        weak let weakPresenter = presenter
        _ = try runtime.attach(session, presenter: XCTUnwrap(presenter?.makePresenter()))
        let hooks = runtime.makeRunHooks()
        hooks.setAgentRunActive(session, true)
        presenter = nil
        XCTAssertNil(weakPresenter, "The presentation adapter supplies weak host callbacks")
        hooks.setAgentRunActive(session, false)
        XCTAssertNil(session.activeAgentRunStartedAt)
    }

    func testDetachedSinkTakesOverOnlyAfterExactPresenterIsGone() throws {
        let runtime = AgentSessionPresentationRuntime()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var complete = 0, failed = 0, stateChanges = 0
        runtime.detachedSink = .init(
            turnComplete: { _ in complete += 1 }, turnFailed: { _, _ in failed += 1 },
            stateChanged: { stateChanges += 1 }
        )
        var presenter: Events? = Events()
        weak let weakPresenter = presenter
        let adapter = try XCTUnwrap(presenter).makePresenter(requireLiveHost: true)
        let old = runtime.attach(session, presenter: adapter)
        let hooks = runtime.makeRunHooks()
        hooks.notifyAgentTurnComplete(session)
        runtime.interactionChanged(session)
        XCTAssertEqual(presenter?.completions, 1)
        XCTAssertEqual(complete, 0)
        let beforeLoss = stateChanges
        presenter = nil
        XCTAssertNil(weakPresenter)
        hooks.notifyAgentTurnComplete(session)
        hooks.notifyAgentTurnFailed(session, "failure without a presenter")
        runtime.interactionChanged(session)
        XCTAssertEqual(complete, 1)
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(stateChanges, beforeLoss + 1)
        let next = Events()
        _ = runtime.attach(session, presenter: next.makePresenter())
        runtime.detach(old)
        hooks.notifyAgentTurnComplete(session)
        XCTAssertEqual(next.completions, 1)
        XCTAssertEqual(complete, 1, "A stale detach cannot re-enable fallback over a newer presenter")
    }

    func testTranscriptDisplayDemandSeparatesNoReaderInteractiveAndPeerSessionsWithObsoleteReaderFencing() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let workspaceID = UUID()

        func makeSession(sessionID: UUID, tabID: UUID) -> AgentTabSession {
            let session = scope.makeSession(tabID: tabID)
            session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
            session.hasLoadedPersistedState = true
            return session
        }

        let noReaderID = UUID()
        let interactiveID = UUID()
        let peerID = UUID()
        let noReader = makeSession(sessionID: noReaderID, tabID: UUID())
        let interactive = makeSession(sessionID: interactiveID, tabID: UUID())
        let peerOnly = makeSession(sessionID: peerID, tabID: UUID())
        scope.replaceSessions([
            noReader.tabID: noReader,
            interactive.tabID: interactive,
            peerOnly.tabID: peerOnly
        ])

        var interactivePublications = 0
        let interactivePresenter = TestAgentSessionPresenter(
            derivedTranscript: { _ in interactivePublications += 1 },
            isActivelyPresenting: { $0 === interactive }
        )
        let interactiveAttachment = scope.presentation.attach(interactive, presenter: interactivePresenter)
        defer { scope.presentation.detach(interactiveAttachment) }
        let interactiveReader = scope.presentation.registerTranscriptReader(for: interactive, kind: .interactive)
        defer { interactiveReader.subscription.cancel() }

        var peerToken1Deliveries = 0
        var peerLatestWorkingText: String?
        let peerReader1 = scope.presentation.observeTranscriptChangesWithReader(for: peerOnly, kind: .peer) { _ in
            peerToken1Deliveries += 1
            peerLatestWorkingText = peerOnly.workingTranscriptProjection.workingRows.last?.text
        }
        defer { peerReader1.subscription.cancel() }

        XCTAssertFalse(scope.presentation.hasTranscriptDisplayReaders(for: noReader))
        XCTAssertTrue(scope.presentation.hasTranscriptDisplayReaders(for: interactive))
        XCTAssertTrue(scope.presentation.hasTranscriptDisplayReaders(for: peerOnly))

        // Drive identical deterministic turns & pending text through all three sessions.
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let userID = UUID()
        let assistantID = UUID()
        let userItem = AgentChatItem(
            id: userID,
            timestamp: fixedDate,
            kind: .user,
            text: "Explain actor isolation",
            sequenceIndex: 0
        )
        let assistantItem = AgentChatItem(
            id: assistantID,
            timestamp: fixedDate.addingTimeInterval(1),
            kind: .assistant,
            text: "Part 1: ",
            sequenceIndex: 1,
            isStreaming: true
        )

        for session in [noReader, interactive, peerOnly] {
            session.appendItem(userItem)
            session.appendItem(assistantItem)
            _ = session.appendAssistantText("canonical transcript parity", at: 1)
        }

        for session in [noReader, interactive, peerOnly] {
            if let task = session.derivedTranscriptRefreshTask {
                await task.value
            }
        }

        // 1. Identical canonical turns and saved bytes across all three sessions.
        XCTAssertEqual(noReader.transcript, interactive.transcript)
        XCTAssertEqual(peerOnly.transcript, interactive.transcript)
        XCTAssertEqual(noReader.transcriptProjectionCounts, interactive.transcriptProjectionCounts)
        XCTAssertEqual(peerOnly.transcriptProjectionCounts, interactive.transcriptProjectionCounts)
        XCTAssertEqual(
            noReader.derivedTranscriptSyncState,
            AgentSessionTranscriptRuntime.syncState(
                for: noReader,
                projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: noReader)
            )
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let noReaderBytes = try encoder.encode(noReader.transcript)
        let interactiveBytes = try encoder.encode(interactive.transcript)
        let peerBytes = try encoder.encode(peerOnly.transcript)
        XCTAssertEqual(noReaderBytes, interactiveBytes)
        XCTAssertEqual(peerBytes, interactiveBytes)

        // 2. Zero display-only projection builds on the no-reader session; active & peer both built.
        XCTAssertEqual(noReader.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        XCTAssertNil(noReader.displayProjectionSyncState)
        XCTAssertTrue(noReader.workingTranscriptProjection.workingRows.isEmpty)

        XCTAssertGreaterThan(interactive.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        XCTAssertGreaterThan(interactivePublications, 0)
        XCTAssertEqual(interactive.workingTranscriptProjection.workingRows.last?.text, "Part 1: canonical transcript parity")

        XCTAssertGreaterThan(peerOnly.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        XCTAssertGreaterThan(peerToken1Deliveries, 0)
        XCTAssertEqual(peerLatestWorkingText, "Part 1: canonical transcript parity")

        // 3. Status changes on the no-reader session propagate immediately without a display reader.
        let statusDelivered = expectation(description: "no-reader status change delivered immediately")
        let statusObserver = store.observeWriterRunStateChanges { ids in
            if ids.contains(noReaderID) {
                statusDelivered.fulfill()
            }
        }
        defer { statusObserver.cancel() }
        noReader.runState = .running
        await fulfillment(of: [statusDelivered], timeout: 5)
        XCTAssertEqual(noReader.transcriptPerformanceSnapshot.projectionBuildCount, 0)

        // 4. Reopening (attaching a reader to) the no-reader session after the burst matches a full rebuild.
        let reopenReader = scope.presentation.registerTranscriptReader(for: noReader, kind: .interactive)
        defer { reopenReader.subscription.cancel() }
        XCTAssertTrue(scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: noReader, reason: .liveMutation))
        if let reopenTask = noReader.derivedTranscriptRefreshTask {
            await reopenTask.value
        }
        let fullRebuild = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: noReader.transcript,
            sourceItems: noReader.items,
            precomputedEphemeralPayloadByItemID: noReader.ephemeralToolResultPayloadByItemID,
            precomputedEphemeralPayloadRevisionByItemID: noReader.ephemeralToolResultPayloadRevisionByItemID,
            selectedAgent: noReader.selectedAgent,
            previousPerformanceSnapshot: .empty,
            trackedLocalInputIDs: Set(noReader.localInputIndex.records.map(\.itemID)),
            projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: noReader),
            isCompressedHistoryRevealed: noReader.isCompressedHistoryRevealed,
            isColdLoad: false
        )
        XCTAssertEqual(noReader.workingTranscriptProjection, fullRebuild.workingProjection)
        XCTAssertEqual(noReader.archivedTranscriptSnapshot, fullRebuild.archivedSnapshot)
        XCTAssertEqual(noReader.transcriptProjectionCounts, fullRebuild.projectionCounts)
        XCTAssertEqual(noReader.transcriptPerformanceSnapshot.projectionBuildCount, 1)

        // 5. Detach and reattach the peer under a new token, then release a delayed old build.
        //    Verify zero publication from the obsolete reader and a current snapshot for token 2.
        let gateEntered = expectation(description: "peer token 1 off-main build entered gate")
        final class ContinuationGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var released = false

            func wait() async {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if released {
                        lock.unlock()
                        continuation.resume()
                        return
                    }
                    self.continuation = continuation
                    lock.unlock()
                }
            }

            func release() {
                lock.lock()
                released = true
                let pending = continuation
                continuation = nil
                lock.unlock()
                pending?.resume()
            }
        }
        let oldBuildGate = ContinuationGate()
        AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: peerOnly.tabID) { isMain in
            XCTAssertFalse(isMain, "Display projection build must execute off MainActor")
            gateEntered.fulfill()
            await oldBuildGate.wait()
        }
        defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: peerOnly.tabID, nil) }

        let deliveriesBeforeOldBuild = peerToken1Deliveries
        _ = peerOnly.appendAssistantText(" [stale token 1]", at: 1)
        let oldBuildTask = try XCTUnwrap(peerOnly.derivedTranscriptRefreshTask)
        await fulfillment(of: [gateEntered], timeout: 5)

        // Detach peer token 1 and reattach peer token 2 while build 1 is suspended off-main.
        peerReader1.subscription.cancel()
        XCTAssertFalse(scope.presentation.isTranscriptReaderCurrent(peerReader1.token, for: peerOnly))

        var peerToken2Deliveries = 0
        var peerToken2LatestText: String?
        let peerReader2 = scope.presentation.observeTranscriptChangesWithReader(for: peerOnly, kind: .peer) { _ in
            peerToken2Deliveries += 1
            peerToken2LatestText = peerOnly.workingTranscriptProjection.workingRows.last?.text
        }
        defer { peerReader2.subscription.cancel() }
        XCTAssertTrue(scope.presentation.isTranscriptReaderCurrent(peerReader2.token, for: peerOnly))

        // Remove the gate for future builds, then release build 1 (originating from detached token 1).
        AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: peerOnly.tabID, nil)
        oldBuildGate.release()
        await oldBuildTask.value

        XCTAssertEqual(peerToken1Deliveries, deliveriesBeforeOldBuild, "Obsolete reader token 1 must not receive late publications")
        XCTAssertEqual(peerToken2Deliveries, 0, "Delayed build from obsolete token 1 must not publish into token 2")

        // Now catch up under token 2 and verify token 2 receives the current snapshot.
        _ = peerOnly.appendAssistantText(" [fresh token 2]", at: 1)
        if let newBuildTask = peerOnly.derivedTranscriptRefreshTask {
            await newBuildTask.value
        }
        XCTAssertEqual(peerToken1Deliveries, deliveriesBeforeOldBuild)
        XCTAssertGreaterThan(peerToken2Deliveries, 0)
        XCTAssertEqual(
            peerToken2LatestText,
            "Part 1: canonical transcript parity [stale token 1] [fresh token 2]"
        )
    }

    func testDataServiceRuntimeDelegateOverrideTakesPrecedenceOverDefault() async {
        struct StubDelegate: AgentSessionDataServiceRuntimeDelegate {
            func normalizePersistedSelection(agentRaw _: String?, modelRaw _: String?) -> AgentNormalizedSelection {
                AgentNormalizedSelection(agent: .codexExec, modelRaw: "stub-model")
            }
        }

        // App tests in the same process can install a live model catalog.
        let defaultService = AgentSessionDataService(runtimeDelegate: DefaultAgentSessionDataServiceRuntimeDelegate())
        let defaultSelection = await defaultService.resolvedRuntimeDelegate.normalizePersistedSelection(
            agentRaw: nil,
            modelRaw: nil
        )
        XCTAssertEqual(defaultSelection.agent, .claudeCode)
        XCTAssertEqual(defaultSelection.modelRaw, "")

        let customService = AgentSessionDataService(runtimeDelegate: StubDelegate())
        let customSelection = await customService.resolvedRuntimeDelegate.normalizePersistedSelection(
            agentRaw: nil,
            modelRaw: nil
        )
        XCTAssertEqual(customSelection.agent, .codexExec)
        XCTAssertEqual(customSelection.modelRaw, "stub-model")
    }

    @MainActor
    private final class Events {
        var activity: [Bool] = []
        var refreshes = 0
        var completions = 0
        var failures = 0

        func makePresenter(
            requireLiveHost: Bool = false,
            admitsNewWork: (() -> Bool)? = nil
        ) -> TestAgentSessionPresenter {
            TestAgentSessionPresenter(
                activityChanged: { [weak self] _, active in self?.activity.append(active) },
                refresh: { [weak self] _, _, _ in self?.refreshes += 1 },
                turnComplete: { [weak self] _ in self?.completions += 1 },
                turnFailed: { [weak self] _, _ in self?.failures += 1 },
                isAvailable: requireLiveHost ? { [weak self] in self != nil } : nil,
                admitsNewWork: admitsNewWork
            )
        }
    }
}
