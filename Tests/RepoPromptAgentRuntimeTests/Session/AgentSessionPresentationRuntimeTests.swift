import Foundation
import os
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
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

    func testTranscriptDemandPreservesCanonicalHistoryAndCatchesUpOnReopen() async throws {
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

        var peerDeliveries = 0
        var peerLatestWorkingText: String?
        let peerReader = scope.presentation.observeTranscriptChanges(for: peerOnly) {
            peerDeliveries += 1
            peerLatestWorkingText = peerOnly.workingTranscriptProjection.workingRows.last?.text
        }
        defer { peerReader.cancel() }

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
        #if DEBUG || EDIT_FLOW_PERF
            XCTAssertEqual(noReader.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        #endif
        XCTAssertNil(noReader.displayProjectionSyncState)
        XCTAssertTrue(noReader.workingTranscriptProjection.workingRows.isEmpty)

        #if DEBUG || EDIT_FLOW_PERF
            XCTAssertGreaterThan(interactive.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        #endif
        XCTAssertGreaterThan(interactivePublications, 0)
        XCTAssertEqual(interactive.workingTranscriptProjection.workingRows.last?.text, "Part 1: canonical transcript parity")

        #if DEBUG || EDIT_FLOW_PERF
            XCTAssertGreaterThan(peerOnly.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        #endif
        XCTAssertGreaterThan(peerDeliveries, 0)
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
        #if DEBUG || EDIT_FLOW_PERF
            XCTAssertEqual(noReader.transcriptPerformanceSnapshot.projectionBuildCount, 0)
        #endif

        // 4. Reopening (attaching a reader to) the no-reader session after the burst matches a full rebuild.
        let reopenReader = scope.presentation.attach(noReader, presenter: TestAgentSessionPresenter(isActivelyPresenting: { _ in true }))
        defer { scope.presentation.detach(reopenReader) }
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
        #if DEBUG || EDIT_FLOW_PERF
            XCTAssertEqual(noReader.transcriptPerformanceSnapshot.projectionBuildCount, 1)
        #endif
    }

    private func makeLoadedWriter() -> (AgentSessionRuntimeStore.Scope, AgentTabSession) {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.hasLoadedPersistedState = true
        scope.replaceSessions([session.tabID: session])
        return (scope, session)
    }

    #if DEBUG
        func testReplacementPeerCatchesUpWithoutAnotherMutationWhileOldBuildIsSuspended() async throws {
            let (scope, session) = makeLoadedWriter()
            let entered = expectation(description: "Captured the first peer's display")
            let release = AsyncStream<Void>.makeStream()
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { isMain in
                XCTAssertFalse(isMain)
                entered.fulfill()
                for await _ in release.stream {
                    break
                }
            }
            defer {
                AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
                release.continuation.finish()
            }
            let first = scope.presentation.observeTranscriptChanges(for: session) { XCTFail("Retired peer received an update") }
            session.appendItem(.user("Only request", sequenceIndex: 0))
            let original = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await fulfillment(of: [entered], timeout: 5)
            first.cancel()

            var delivered: [String] = []
            let second = scope.presentation.observeTranscriptChanges(for: session) {
                delivered.append(contentsOf: session.workingTranscriptProjection.workingRows.map(\.text))
            }
            defer { second.cancel() }
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
            XCTAssertTrue(scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session))
            let replacement = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            release.continuation.finish()
            await original.value
            await replacement.value
            XCTAssertTrue(original.isCancelled)
            XCTAssertEqual(delivered, ["Only request"])
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
        }
    #endif

    func testPresenterReplacementAndLastReaderLossPreserveCanonicalWork() async throws {
        let (scope, session) = makeLoadedWriter()
        let presenter = TestAgentSessionPresenter(isActivelyPresenting: { _ in true })
        let old = scope.presentation.attach(session, presenter: presenter)
        session.appendItem(.user("Start", sequenceIndex: 0))
        let first = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let replacement = scope.presentation.attach(session, presenter: presenter)
        scope.presentation.detach(old)
        XCTAssertTrue(scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session))
        XCTAssertTrue(first.isCancelled)
        let second = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        scope.presentation.detach(replacement)
        XCTAssertFalse(scope.presentation.hasTranscriptDisplayReaders(for: session))
        session.appendItem(.assistant("Last reply", sequenceIndex: 1))
        let final = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(second.isCancelled)
        await final.value
        XCTAssertEqual(session.transcript.turns.last?.allActivities.last?.text, "Last reply")
        XCTAssertTrue(session.workingTranscriptProjection.workingRows.isEmpty)
        XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
    }

    func testRetiringOnlyPeerStillCommitsLastMutationWithoutDisplayWork() async throws {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) { XCTFail("Retired peer received an update") }
        let request = AgentChatItem.user("Final request", sequenceIndex: 0)
        session.appendItem(request)
        let task = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        reader.cancel()
        await task.value
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertEqual(session.transcript.turns.first?.request?.id, request.id)
        XCTAssertTrue(session.workingTranscriptProjection.workingRows.isEmpty)
        XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
    }

    func testReopeningAfterHiddenFinalTurnChangesRemovesTheLastDisplayedAliases() async {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        session.appendItem(.user("First question", sequenceIndex: 0))
        session.appendItem(.assistant("First answer", sequenceIndex: 1))
        session.appendItem(.user("Follow-up", sequenceIndex: 2))
        let original = AgentChatItem.assistant("Before hiding", sequenceIndex: 3, isStreaming: true)
        session.appendItem(original)
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertEqual(session.transcript.turns.count, 2)
        XCTAssertNotNil(session.baseTranscriptProjection.rowAnchorIndex[original.id])
        let builds = session.transcriptPerformanceSnapshot.projectionBuildCount
        reader.cancel()

        let replacement = AgentChatItem.assistant("Fresh", sequenceIndex: 3, isStreaming: true)
        session.replaceItem(at: 3, with: replacement)
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertTrue(session.applyAssistantDelta(" reply"))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertFalse(session.displayProjectionMatchesTranscript)
        XCTAssertEqual(session.transcriptPerformanceSnapshot.projectionBuildCount, builds)
        XCTAssertEqual(
            session.transcriptProjectionCounts,
            AgentTranscriptProjectionBuilder.projectionCounts(for: session.transcript, replyPresentation: true)
        )
        let canonical = session.transcript

        var deliveries: [String] = []
        let reopened = scope.presentation.observeTranscriptChanges(for: session) {
            if let last = session.workingTranscriptProjection.workingRows.last { deliveries.append(last.text) }
        }
        defer { reopened.cancel() }
        scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session)
        await session.derivedTranscriptRefreshTask?.value

        XCTAssertEqual(deliveries, ["Fresh reply"])
        XCTAssertEqual(session.transcript, canonical)
        XCTAssertTrue(session.displayProjectionMatchesTranscript)
        XCTAssertNil(session.baseTranscriptProjection.rowAnchorIndex[original.id])
        XCTAssertNotNil(session.baseTranscriptProjection.rowAnchorIndex[replacement.id])
        let full = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: canonical, protection: session.transcriptProjectionProtection, turnCaches: [:], replyPresentation: true
        ).projection
        XCTAssertEqual(session.baseTranscriptProjection, full)
        XCTAssertEqual(session.workingTranscriptProjection, AgentTranscriptProjectionBuilder.workingProjection(from: full))
        #if DEBUG
            XCTAssertEqual(session.transcriptPerformanceSnapshot.lastProjectionReusedTurnCount, 1)
        #endif
    }

    #if DEBUG
        func testReopeningEvictedTabRebuildsHistoryEvenIfCanonicalRefreshWasInFlight() async throws {
            for duringRefresh in [false, true] {
                let (scope, session) = makeLoadedWriter()
                let reader = scope.presentation.observeTranscriptChanges(for: session) {}
                let first = AgentChatItem.user("Earlier question", sequenceIndex: 0)
                session.appendItem(first)
                session.appendItem(.assistant("Earlier answer", sequenceIndex: 1))
                session.appendItem(.user("Next question", sequenceIndex: 2))
                session.appendItem(.assistant("Visible", sequenceIndex: 3, isStreaming: true))
                await session.derivedTranscriptRefreshTask?.value
                XCTAssertNotNil(session.baseTranscriptProjection.rowAnchorIndex[first.id])
                reader.cancel()

                if duringRefresh {
                    AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                        await MainActor.run { session.evictDisplayProjections() }
                    }
                }
                defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }
                XCTAssertTrue(session.applyAssistantDelta(" plus hidden"))
                let hidden = try XCTUnwrap(session.derivedTranscriptRefreshTask)
                await hidden.value
                AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
                if !duringRefresh { session.evictDisplayProjections() }
                XCTAssertNil(session.displayProjectionTranscriptRevision)
                XCTAssertNil(session.uiState.canonicalProjection?.displayedPrefix)
                XCTAssertEqual(session.baseTranscriptProjection, .empty)
                let canonical = session.transcript
                let reopened = scope.presentation.observeTranscriptChanges(for: session) {}
                defer { reopened.cancel() }
                scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session)
                await session.derivedTranscriptRefreshTask?.value
                let full = AgentTranscriptProjectionBuilder.buildWithCaches(
                    from: canonical, protection: session.transcriptProjectionProtection, turnCaches: [:], replyPresentation: true
                ).projection
                XCTAssertEqual(session.transcript, canonical)
                XCTAssertNotNil(session.baseTranscriptProjection.rowAnchorIndex[first.id])
                XCTAssertEqual(session.workingTranscriptProjection.workingRows.last?.text, "Visible plus hidden")
                XCTAssertEqual(session.baseTranscriptProjection, full)
                XCTAssertEqual(session.workingTranscriptProjection, AgentTranscriptProjectionBuilder.workingProjection(from: full))
            }
        }
    #endif

    func testNewTurnWhileHiddenReusesOnlyTheUnchangedFrozenPrefix() async throws {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        var history: [AgentChatItem] = []
        for index in 0 ..< 240 {
            history.append(.user("Prompt \(index)", sequenceIndex: history.count))
            history.append(.assistant("Reply \(index)", sequenceIndex: history.count))
        }
        session.replaceItems(history)
        await session.derivedTranscriptRefreshTask?.value
        let displayed = session.transcript
        let oldPrefix = try XCTUnwrap(AgentTranscriptIO.validatedReusableFrozenPrefixTurnCount(in: displayed))
        XCTAssertGreaterThan(oldPrefix, 0)
        let builds = session.transcriptPerformanceSnapshot.projectionBuildCount
        reader.cancel()

        session.appendItem(.user("New question", sequenceIndex: session.nextSequenceIndex))
        XCTAssertTrue(session.applyAssistantDelta("Hidden"))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertTrue(session.applyAssistantDelta(" reply"))
        await session.derivedTranscriptRefreshTask?.value
        let canonical = session.transcript
        XCTAssertEqual(canonical.turns.count, displayed.turns.count + 1)
        XCTAssertEqual(session.transcriptPerformanceSnapshot.projectionBuildCount, builds)
        XCTAssertFalse(session.displayProjectionMatchesTranscript)

        let reopened = scope.presentation.observeTranscriptChanges(for: session) {}
        defer { reopened.cancel() }
        scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session)
        await session.derivedTranscriptRefreshTask?.value
        let full = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: canonical, protection: session.transcriptProjectionProtection, turnCaches: [:], replyPresentation: true
        ).projection
        XCTAssertEqual(session.transcript, canonical)
        XCTAssertEqual(session.baseTranscriptProjection, full)
        XCTAssertEqual(session.workingTranscriptProjection, AgentTranscriptProjectionBuilder.workingProjection(from: full))
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.last?.text, "Hidden reply")
        #if DEBUG
            let reused = try XCTUnwrap(session.transcriptPerformanceSnapshot.lastProjectionReusedTurnCount)
            XCTAssertGreaterThan(reused, 0)
            XCTAssertEqual(Array(displayed.turns.prefix(reused)), Array(canonical.turns.prefix(reused)))
            XCTAssertLessThanOrEqual(reused, try XCTUnwrap(AgentTranscriptIO.validatedReusableFrozenPrefixTurnCount(in: canonical)))
        #endif
    }

    func testHiddenPrefixEditRequiresAFreshProjectionEvenAfterMoreStreamingText() async {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        session.appendItem(.user("First question", sequenceIndex: 0))
        session.appendItem(.assistant("Withdrawn answer", sequenceIndex: 1))
        session.appendItem(.user("Follow-up", sequenceIndex: 2))
        XCTAssertTrue(session.applyAssistantDelta("Before hiding"))
        await session.derivedTranscriptRefreshTask?.value
        reader.cancel()

        XCTAssertTrue(session.applyAssistantDelta(" first"))
        await session.derivedTranscriptRefreshTask?.value
        session.mutateItem(at: 1) { $0.text = "Edited answer" }
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertTrue(session.applyAssistantDelta(" second"))
        await session.derivedTranscriptRefreshTask?.value

        let reopened = scope.presentation.observeTranscriptChanges(for: session) {}
        defer { reopened.cancel() }
        scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session)
        await session.derivedTranscriptRefreshTask?.value
        let rows = session.workingTranscriptProjection.workingRows.map(\.text)
        XCTAssertTrue(rows.contains("Edited answer"))
        XCTAssertFalse(rows.contains("Withdrawn answer"))
        XCTAssertEqual(rows.last, "Before hiding first second")
        XCTAssertEqual(
            session.baseTranscriptProjection,
            AgentTranscriptProjectionBuilder.buildWithCaches(
                from: session.transcript, protection: session.transcriptProjectionProtection, turnCaches: [:], replyPresentation: true
            ).projection
        )
    }

    func testReopeningAfterBackgroundRollbackRemovesWithdrawnRequest() async {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        session.appendItem(.user("Withdraw me", sequenceIndex: 0))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.map(\.text), ["Withdraw me"])
        reader.cancel()
        XCTAssertNotNil(session.removeItem(at: 0))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertTrue(session.transcript.turns.isEmpty)
        let reopened = scope.presentation.observeTranscriptChanges(for: session) {}
        defer { reopened.cancel() }
        scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session)
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertTrue(session.workingTranscriptProjection.workingRows.isEmpty)
        XCTAssertTrue(session.transcriptProjection.workingRows.isEmpty)
        XCTAssertTrue(session.fullTranscriptProjection.rowAnchorIndex.isEmpty)
    }

    func testRemovingRetainedUserBubbleKeepsItsCanonicalRequest() async throws {
        let (scope, session) = makeLoadedWriter()
        var request = AgentChatItem.user("Retained", sequenceIndex: 0)
        request.userInputOrigin = .localComposer
        session.appendItem(request)
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertEqual(session.transcript.turns.last?.request?.id, request.id)
        XCTAssertEqual(session.removeItem(at: 0)?.id, request.id)
        await session.derivedTranscriptRefreshTask?.value
        let retained = try XCTUnwrap(session.transcript.turns.last?.request)
        XCTAssertEqual(retained.id, request.id)
        XCTAssertEqual(retained.userInputOrigin, .localComposer)
        XCTAssertTrue(scope.sessions[session.tabID] === session)
    }

    func testRemovingUserBubblePreservesAnEmptyResponseWithRunIdentity() async throws {
        let (scope, session) = makeLoadedWriter()
        let request = AgentChatItem.user("Started", sequenceIndex: 0)
        session.appendItem(request)
        await session.derivedTranscriptRefreshTask?.value
        let runID = UUID()
        var turn = try XCTUnwrap(session.transcript.turns.first)
        var span = try XCTUnwrap(turn.responseSpans.first)
        span.runID = runID
        turn.responseSpans = [span]
        session.transcript.turns = [turn]
        XCTAssertEqual(session.removeItem(at: 0)?.id, request.id)
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertEqual(session.transcript.turns.first?.request?.id, request.id)
        XCTAssertEqual(session.transcript.turns.first?.responseSpans.first?.runID, runID)
        XCTAssertTrue(scope.sessions[session.tabID] === session)
    }

    func testHiddenToolReconciliationPublishesTheOnlyVisibleRequestOnce() async throws {
        let (scope, session) = makeLoadedWriter()
        var deliveries: [[String]] = []
        let reader = scope.presentation.observeTranscriptChanges(for: session) {
            deliveries.append(session.workingTranscriptProjection.workingRows.map(\.text))
        }
        defer { reader.cancel() }
        session.appendItem(.user("Visible request", sequenceIndex: 0))
        session.appendItem(.toolResult(name: "set_status", resultJSON: "{}"))
        let task = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        await task.value
        XCTAssertEqual(session.items.map(\.text), ["Visible request"])
        XCTAssertEqual(deliveries, [["Visible request"]])
        XCTAssertFalse(scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session))
    }

    func testReentrantAppendDuringRetentionStillReachesCanonicalHistory() async throws {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        defer { reader.cancel() }
        session.appendItem(.user("Start", sequenceIndex: 0))
        session.appendItem(.toolResult(name: "set_status", resultJSON: "{}"))
        let task = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        var appended = false
        let reply = AgentChatItem.assistant("Arrived during compaction", sequenceIndex: 2)
        let observer = session.observeStateChanges {
            guard !appended, session.items.count == 1 else { return }
            appended = true
            session.appendItem(reply)
        }
        defer { observer.cancel() }
        await task.value
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertTrue(appended)
        XCTAssertEqual(session.transcript.turns.last?.conclusionActivityID, reply.id)
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.last?.text, reply.text)
    }

    func testActiveSaveBeforeFirstDisplayBuildPreservesFrozenHistory() throws {
        let (scope, session) = makeLoadedWriter()
        let inputs: [AgentChatItem] = [
            .user("Historical question", sequenceIndex: 0), .assistant("First answer", sequenceIndex: 1),
            .user("Working question", sequenceIndex: 2), .assistant("Second answer", sequenceIndex: 3)
        ]
        var history = AgentTranscriptIO.importLegacyItems(inputs, terminalState: .completed)
        XCTAssertEqual(history.turns.count, 2)
        let first = try XCTUnwrap(history.turns.first)
        history.turns[0].retentionTier = .archived
        history.compactionFrontier = .init(frozenPrefixTurnCount: 1, lastFrozenTurnID: first.id)
        session.transcript = history
        session.setItemsSilently(Array(inputs.suffix(2)), reason: .persistedSessionHydration)
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, buildDisplayProjection: false)
        XCTAssertEqual(AgentTranscriptIO.validatedReusableFrozenPrefixTurnCount(in: session.transcript), 1)
        XCTAssertTrue(session.baseTranscriptProjection.archivedBlocks.isEmpty)
        let presenter = TestAgentSessionPresenter(isActivelyPresenting: { _ in true })
        let attachment = scope.presentation.attach(session, presenter: presenter)
        defer { scope.presentation.detach(attachment) }
        session.appendItem(.user("Fresh turn", sequenceIndex: 4))
        let saved = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session, isActiveOwnedForSave: true,
            perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "active"
        )
        let rebuilt = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: saved.snapshot.transcript, sourceItems: session.items,
            selectedAgent: session.selectedAgent, previousPerformanceSnapshot: .empty,
            projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session),
            isColdLoad: false
        )
        XCTAssertFalse(rebuilt.baseProjection.archivedBlocks.isEmpty)
        XCTAssertEqual(session.baseTranscriptProjection, rebuilt.baseProjection)
        XCTAssertEqual(saved.snapshot.projectionCounts, rebuilt.projectionCounts)
    }

    func testSaveRevisionExcludesAnAppendMadeDuringSourceReconciliation() async {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        defer { reader.cancel() }
        session.runState = .running
        session.appendItem(.user("First request", sequenceIndex: 0))
        session.appendItem(.toolResult(name: "set_status", resultJSON: "{}"))
        await session.derivedTranscriptRefreshTask?.value
        let late = AgentChatItem.user("New input", sequenceIndex: 2)
        var appended = false
        let observer = session.observeStateChanges {
            guard !appended, session.items.count == 1 else { return }
            appended = true
            session.appendItem(late)
        }
        defer { observer.cancel() }
        let initial = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session, isActiveOwnedForSave: true,
            perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "active"
        )
        XCTAssertTrue(appended)
        XCTAssertNotEqual(initial.sourceItemsRevision, session.sourceItemsRevision)
        XCTAssertFalse(initial.snapshot.transcript.turns.contains { $0.request?.id == late.id })
        await session.derivedTranscriptRefreshTask?.value
        let current = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session, isActiveOwnedForSave: true,
            perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "active"
        )
        XCTAssertEqual(current.sourceItemsRevision, session.sourceItemsRevision)
        XCTAssertEqual(current.snapshot.transcript.turns.last?.request?.id, late.id)
    }

    func testActiveSaveCannotMarkCanonicalOnlyHistoryAsDisplayed() async throws {
        let (scope, session) = makeLoadedWriter()
        session.runState = .running
        session.appendItem(.user("Show me", sequenceIndex: 0))
        session.appendItem(.toolResult(name: "set_status", resultJSON: "{}"))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertEqual(session.items.count, 2)
        XCTAssertTrue(session.workingTranscriptProjection.workingRows.isEmpty)
        let active = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(isActivelyPresenting: { _ in true }))
        defer { scope.presentation.detach(active) }
        XCTAssertTrue(scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session))
        let pending = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let saved = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session, isActiveOwnedForSave: true,
            perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "active"
        )
        await pending.value
        XCTAssertEqual(saved.snapshot.transcript, session.transcript)
        XCTAssertEqual(saved.sourceItemsRevision, session.sourceItemsRevision)
        XCTAssertEqual(session.items.map(\.text), ["Show me"])
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.map(\.text), ["Show me"])
        XCTAssertFalse(scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: session))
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

    func testValidatedProjectionCountsCacheDetectsTamperingAndResetsOnTranscriptMutation() async {
        let (scope, session) = makeLoadedWriter()
        let reader = scope.presentation.observeTranscriptChanges(for: session) {}
        defer { reader.cancel() }

        func catchUp() -> Bool {
            scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(
                for: session, reason: .liveMutation, validateProjectionIntegrity: true
            )
        }

        session.appendItem(.user("First prompt", sequenceIndex: 0))
        session.appendItem(.assistant("First answer", sequenceIndex: 1))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertFalse(catchUp())
        let firstRevision = session.remoteTranscriptMutationRevision
        XCTAssertEqual(session.uiState.validatedReplyPresentationProjectionCountsRevision, firstRevision)
        XCTAssertFalse(catchUp())

        session.uiState.transcriptProjectionCounts = .zero
        XCTAssertNil(session.uiState.validatedReplyPresentationProjectionCountsRevision)
        XCTAssertTrue(catchUp())
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertFalse(catchUp())
        XCTAssertNotEqual(session.transcriptProjectionCounts, .zero)

        // Working and visible projections still need checking on a cache hit.
        session.workingTranscriptProjection = .empty
        session.transcriptProjection = .empty
        XCTAssertTrue(catchUp())
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertFalse(session.workingTranscriptProjection.workingBlocks.isEmpty)

        let previous = session.remoteTranscriptMutationRevision
        session.appendItem(.user("Next prompt", sequenceIndex: 2))
        await session.derivedTranscriptRefreshTask?.value
        XCTAssertNotEqual(session.remoteTranscriptMutationRevision, previous)
        XCTAssertFalse(catchUp())
        XCTAssertEqual(session.uiState.validatedReplyPresentationProjectionCountsRevision, session.remoteTranscriptMutationRevision)
    }

    func testApplyingEmptyProjectionAndMatchingCountsStillRepairsNonemptyTranscript() {
        let (scope, session) = makeLoadedWriter()
        session.appendItem(.user("Keep this question", sequenceIndex: 0))
        scope.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        XCTAssertFalse(session.transcript.turns.isEmpty)
        let expected = session.workingTranscriptProjection.workingRows.map(\.id)
        XCTAssertFalse(expected.isEmpty)

        session.workingTranscriptProjection = .empty
        session.transcriptProjection = .empty
        session.transcriptProjectionCounts = .zero
        let incomplete = AgentSessionTranscriptRefreshRuntime.builtTranscriptPresentationSnapshot(for: session)
        XCTAssertTrue(AgentSessionTranscriptRuntime.apply(incomplete, to: session))
        XCTAssertTrue(session.transcriptProjection.workingBlocks.isEmpty)
        XCTAssertTrue(scope.observation.catchUpDerivedTranscriptIfNeeded(
            for: session, reason: .liveMutation, validateProjectionIntegrity: true
        ))
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.map(\.id), expected)
        XCTAssertNotEqual(session.transcriptProjectionCounts, .zero)
    }

    func testPersistedTranscriptOnlyMatchesFullPersistedPipeline() {
        let callID = UUID()
        let items: [AgentChatItem] = [
            .user("Inspect the workspace", sequenceIndex: 0),
            .toolCall(name: "read_file", invocationID: callID, argsJSON: #"{"path":"a.swift"}"#, sequenceIndex: 1),
            .toolResult(name: "read_file", invocationID: callID, resultJSON: #"{"status":"success","content":"let x = 1"}"#, isError: false, sequenceIndex: 2),
            .assistant("Done.", sequenceIndex: 3)
        ]
        let transcript = AgentTranscriptIO.buildTranscript(
            from: items,
            terminalState: .completed,
            nextSequenceIndex: 4,
            compact: true
        )
        let full = AgentTranscriptPolicyPipeline.persistedTranscript(from: transcript)
        let transcriptOnly = AgentTranscriptPolicyPipeline.persistedTranscriptOnly(from: transcript)
        XCTAssertEqual(transcriptOnly, full.transcript)

        // Runtime materialization of an already-normalized transcript must match on repeat.
        let firstRuntime = AgentTranscriptPolicyPipeline.runtimeTranscript(transcript)
        let secondRuntime = AgentTranscriptPolicyPipeline.runtimeTranscript(firstRuntime.transcript)
        XCTAssertEqual(secondRuntime.transcript, firstRuntime.transcript)
        XCTAssertEqual(secondRuntime.projection, firstRuntime.projection)
        XCTAssertEqual(secondRuntime.visibleToolResultRowIDs, firstRuntime.visibleToolResultRowIDs)
    }

    #if DEBUG
        func testPrepareTerminalPublicationAsyncRunsOffMainAndRefreshesCanonicalTranscript() async throws {
            let (scope, session) = makeLoadedWriter()
            session.runState = .running
            session.setItemsSilently([
                .user("Finish turn", sequenceIndex: 0),
                .assistant("Completed reply", sequenceIndex: 1)
            ], reason: .testOverride)

            let observedOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { isMain in
                observedOnMain.withLock { $0.append(isMain) }
            }
            defer {
                AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
            }

            let step = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .completed)
            XCTAssertEqual(session.runState, .running)
            XCTAssertTrue(session.transcript.turns.isEmpty)
            session.runState = .completed
            try XCTUnwrap(step)()
            XCTAssertEqual(session.derivedTranscriptSyncState?.runState, .completed)

            XCTAssertEqual(
                observedOnMain.withLock { $0 },
                [false],
                "prepareTerminalPublicationAsync must compute derived refresh off MainActor"
            )
            XCTAssertEqual(session.transcript.turns.count, 1)
            XCTAssertEqual(session.transcript.turns.first?.allActivities.last?.text, "Completed reply")
            // Second call with unchanged state must reuse the synchronized transcript with zero extra off-main work.
            let repeatStep = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .completed)
            try XCTUnwrap(repeatStep)()
            XCTAssertEqual(observedOnMain.withLock { $0 }, [false])
        }

        func testTerminalPreparationRejectsReplacedWriterDuringComputation() async {
            let (scope, session) = makeLoadedWriter()
            session.runState = .running
            session.setItemsSilently([.user("Original turn", sequenceIndex: 0)], reason: .testOverride)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                await MainActor.run {
                    scope.removeSession(tabID: session.tabID)
                    scope.installSession(session)
                }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            let step = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .completed)
            XCTAssertNil(step)
            XCTAssertTrue(session.transcript.turns.isEmpty)
        }

        func testTerminalPreparationAllowsCleanupButSkipsProjectionForConflictingWriter() async throws {
            let (scope, session) = makeLoadedWriter()
            let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
            let peer = scope.store.makeScope()
            let other = peer.makeSession(tabID: UUID())
            other.installPersistentSessionBinding(.init(tabID: other.tabID, sessionID: binding.sessionID, workspaceID: binding.workspaceID))
            session.runState = .running
            session.setItemsSilently([.user("Original turn", sequenceIndex: 0)], reason: .testOverride)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                await MainActor.run { peer.installSession(other) }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            let step = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .completed)
            guard case .conflicting = scope.resolveWriter(sessionID: binding.sessionID) else {
                return XCTFail("Expected the concurrent writer to block projection")
            }
            session.runState = .completed
            try XCTUnwrap(step)()
            XCTAssertTrue(session.transcript.turns.isEmpty)
            XCTAssertTrue(other.transcript.turns.isEmpty)
        }

        func testTerminalPreparationRechecksDisplayDemandAtPublication() async throws {
            let (scope, session) = makeLoadedWriter()
            session.runState = .running
            session.setItemsSilently([.user("Visible at settlement", sequenceIndex: 0)], reason: .testOverride)
            let step = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .completed)
            let reader = scope.presentation.observeTranscriptChanges(for: session) {}
            defer { reader.cancel() }
            session.runState = .completed
            try XCTUnwrap(step)()
            XCTAssertEqual(session.workingTranscriptProjection.workingRows.map(\.text), ["Visible at settlement"])
            XCTAssertEqual(session.displayProjectionSyncState?.runState, .completed)
        }

        func testTerminalPreparationUsesSourceAfterFinalCleanup() async throws {
            let (scope, session) = makeLoadedWriter()
            session.runState = .running
            let user = AgentChatItem.user("Run", sequenceIndex: 0)
            session.setItemsSilently([user], reason: .testOverride)
            let step = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .failed)
            session.setItemsSilently([user, .error("Late failure", sequenceIndex: 1)], reason: .testOverride)
            session.runState = .failed
            try XCTUnwrap(step)()
            XCTAssertEqual(AgentTranscriptIO.latestErrorText(from: session.transcript, latestTurnOnly: true), "Late failure")
            XCTAssertEqual(session.derivedTranscriptSyncState?.runState, .failed)
        }
    #endif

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
