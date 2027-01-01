import Foundation
import os
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import XCTest

@MainActor
final class AgentSessionSaveRuntimeTests: XCTestCase {
    func testConfiguredFirstSaveAcknowledgesExactPayloadWithoutPresentation() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let prepared = try await AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        let service = AgentSessionDataService()
        var phases: [AgentSessionRequiredSavePhase] = []
        let result = try await f.commit(prepared, phases: { phases.append($0) }) { payload, workspace, count in
            try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        guard case let .committed(receipt) = result else { return XCTFail("Configured payload must earn acknowledgment") }
        let saved = try await service.loadAgentSession(from: XCTUnwrap(receipt.payload.fileURL))
        XCTAssertEqual(saved.id, f.creation.bindingToken.bindingIdentity.sessionID)
        XCTAssertEqual(saved.workspaceID, f.workspace.id)
        XCTAssertEqual(saved.transcript, f.payload.transcript)
        XCTAssertEqual(saved.effectiveItemCount, 2)
        XCTAssertNotNil(saved.lastUserMessageAt)
        XCTAssertTrue(receipt.acknowledgedCreation)
        XCTAssertEqual(receipt.binding, f.session.currentRestorationBindingToken)
        XCTAssertEqual(receipt.writerIdentity, f.writer.identity)
        XCTAssertEqual(receipt.writerIdentity.workspaceID, f.workspace.id)
        XCTAssertEqual(receipt.writerIdentity.sessionID, saved.id)
        XCTAssertEqual(receipt.writerIdentity.restoration, receipt.binding)
        XCTAssertTrue(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(f.session.isDirty)
        XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned], "Terminal owner, not storage, publishes the final durable phase")
    }

    func testCreationAdmissionBecomesOrdinaryAdmissionOnlyAfterDurableAcknowledgement() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        XCTAssertEqual(try XCTUnwrap(f.writer.query()).commandRejection, .restorationUnavailable)
        let creationCommand = try f.writer.admitCommand(.creation(f.creation)).get()
        XCTAssertTrue(creationCommand.isCurrent)
        XCTAssertEqual(creationCommand.identity, f.writer.query()?.identity)
        let prepared = try await AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        let service = AgentSessionDataService()
        let result = try await f.commit(prepared) { payload, workspace, count in
            try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        guard case let .committed(receipt) = result else { return XCTFail("Expected durable acknowledgement") }
        let command = try f.writer.admitCommand().get()
        XCTAssertEqual(command.identity, receipt.writerIdentity)
        XCTAssertTrue(command.isCurrent)
        f.scope.beginRetirement()
        XCTAssertFalse(command.isCurrent, "Retirement stops new commands, not originating persistence")
        XCTAssertTrue(f.writer.isCurrent)
        XCTAssertEqual(f.writer.query()?.commandRejection, .retiring)
        XCTAssertEqual(receipt.writerIdentity, command.identity, "Retirement cannot erase a completed receipt")
    }

    func testHeldFirstSaveRejectsConfigurationAndIncarnationChangesAfterDiskWrite() async throws {
        enum Change: CaseIterable { case configuration, model, name, rebind, request }
        for change in Change.allCases {
            let f = try Fixture()
            defer { f.cleanUp() }
            let prepared = try await AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
            let entered = expectation(description: "Durable effect before \(change)")
            var release: CheckedContinuation<Void, Never>?
            var currentName = f.payload.name
            var savedURL: URL?
            let service = AgentSessionDataService()
            let work = Task { @MainActor in
                try await f.commit(prepared, name: { currentName }) { payload, workspace, count in
                    savedURL = try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                    await withCheckedContinuation { release = $0
                        entered.fulfill()
                    }
                    return try XCTUnwrap(savedURL)
                }
            }
            await fulfillment(of: [entered], timeout: 5)
            switch change {
            case .configuration: f.session.autoEditEnabled.toggle()
            case .model: f.session.selectedModelRaw = "new-model-after-write"
            case .name: currentName = "Renamed during save"
            case .rebind:
                let original = f.session.currentRestorationBindingToken
                f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.payload.id, workspaceID: f.workspace.id))
                XCTAssertNotEqual(f.session.currentRestorationBindingToken, original, "Same UUID must still exercise a new binding incarnation")
            case .request: f.session.saveRequestGeneration &+= 1
            }
            release?.resume()
            let result = try await work.value
            guard case .deferred = result else { return XCTFail("\(change) must refuse stale acknowledgment") }
            let saved = try await service.loadAgentSession(from: XCTUnwrap(savedURL))
            XCTAssertEqual(saved.name, f.payload.name)
            XCTAssertTrue(f.session.isDirty)
            XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        }
    }

    func testCancellationAfterWritePreservesCreatingAndDirtyState() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let prepared = try await AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        let service = AgentSessionDataService()
        var savedURL: URL?
        var phases: [AgentSessionRequiredSavePhase] = []
        do {
            _ = try await f.commit(prepared, phases: { phases.append($0) }) { payload, workspace, count in
                savedURL = try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                throw CancellationError()
            }
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
        XCTAssertNotNil(savedURL)
        XCTAssertEqual(phases, [.writeMayHaveCommitted])
        XCTAssertTrue(f.session.isDirty)
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertNotNil(f.session.captureCreationRetryHandle())
    }

    func testUserAttachmentPromotesQueuedInactiveTranscriptRefresh() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        scope.persistence.presentation = .init(
            currentTabID: { nil },
            isActivelyPresenting: { _ in false },
            didRefreshDerivedState: { _ in },
            requestRefresh: { _ in },
            didCommit: { _, _, _ in }
        )

        session.beginRunAttempt(source: "test-background-refresh")
        session.runState = .running
        session.appendItem(.assistant("Background streaming", isStreaming: true))
        let delayedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let delayedGeneration = session.derivedTranscriptRefreshGeneration
        XCTAssertTrue(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)
        session.appendItem(.assistant("Another fragment", isStreaming: true))
        XCTAssertEqual(session.derivedTranscriptRefreshGeneration, delayedGeneration)
        XCTAssertFalse(delayedRefresh.isCancelled)

        let attachment = AgentFileAttachment(source: .localFile(path: "/fixture/notes.txt"), title: "notes.txt", kind: .text)
        session.appendItem(.user("Review the file", attachments: [attachment]))
        let promotedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(delayedRefresh.isCancelled)
        XCTAssertNotEqual(session.derivedTranscriptRefreshGeneration, delayedGeneration)
        XCTAssertFalse(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)

        await promotedRefresh.value
        await delayedRefresh.value
        XCTAssertEqual(session.transcript.turns.last?.request?.attachments, [attachment])
        XCTAssertNil(session.derivedTranscriptRefreshTask)
    }

    func testIdleAssistantCompletionPromotesQueuedInactiveTranscriptRefresh() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        scope.persistence.presentation = .init(
            currentTabID: { nil },
            isActivelyPresenting: { _ in false },
            didRefreshDerivedState: { _ in },
            requestRefresh: { _ in },
            didCommit: { _, _, _ in }
        )

        session.appendItem(.user("Ordinary request"))
        await session.derivedTranscriptRefreshTask?.value
        let ownership = session.beginRunAttempt(source: "test-background-refresh")
        session.runState = .running
        session.appendItem(.assistant("In progress", isStreaming: true))
        let delayedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)

        session.endRunAttempt(ifCurrent: ownership, source: "test-background-refresh")
        session.runState = .idle
        let completion = AgentChatItem.assistant("Later ordinary completion")
        session.appendItem(completion)
        let promotedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(delayedRefresh.isCancelled)
        XCTAssertFalse(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)

        await promotedRefresh.value
        await delayedRefresh.value
        XCTAssertEqual(session.transcript.turns.last?.conclusionActivityID, completion.id)
        XCTAssertNil(session.derivedTranscriptRefreshTask)
    }

    #if DEBUG
        func testScheduledLiveDerivedTranscriptRefreshComputesOffMainActorAndConvergesMidFlightMutations() async throws {
            try await verifyLiveRefresh(overlaps: 1)
        }

        func testContinuousInputPublishesLatestTranscriptWithoutWaitingForQuiet() async throws {
            try await verifyLiveRefresh(overlaps: 2)
        }

        func testTimedDeltaLetsOverlappingRefreshPublishBeforeFlushingAgain() async throws {
            try await verifyTimedFlushDuringRetry(explicitFlush: false)
        }

        func testExplicitFlushDuringRetryRetiresTheTimerBeforeTheNextBatch() async throws {
            try await verifyTimedFlushDuringRetry(explicitFlush: true)
        }

        private func verifyTimedFlushDuringRetry(explicitFlush: Bool) async throws {
            let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let retry = AsyncStream<Void>.makeStream()
            let timerFired = AsyncStream<Void>.makeStream()
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { isMain in
                XCTAssertFalse(isMain)
                let pass = attempts.withLock { count in
                    count += 1
                    return count
                }
                if pass == 1 {
                    await MainActor.run { XCTAssertTrue(session.applyAssistantDelta("first")) }
                } else if pass == 2 {
                    retry.continuation.yield()
                    for await _ in timerFired.stream {}
                    if explicitFlush {
                        await MainActor.run {
                            session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
                            session.pendingAssistantDelta = " third"
                        }
                    }
                }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }
            session.appendItem(.user("Explain", sequenceIndex: 0))
            let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            let timer = Task { @MainActor in
                for await _ in retry.stream {
                    session.pendingAssistantDelta = " second"
                    let generation = session.assistantDeltaTaskGeneration
                    // Signal while holding the main actor. The retry cannot commit before
                    // the timer actually suspends, so an immediate flush fails the check.
                    timerFired.continuation.finish()
                    await session.deliverTimedAssistantDelta(generation: generation) {
                        XCTAssertEqual(session.derivedTranscriptSyncState?.sourceItemsRevision, session.sourceItemsRevision)
                        XCTAssertFalse(explicitFlush, "An expired timer must not flush a successor batch")
                        XCTAssertEqual(session.transcript.turns.last?.responseSpans.last?.activities.last?.id, session.items.last?.id)
                        session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
                    }
                    return
                }
                XCTFail("Expected a retry for the overlapping delta")
            }
            await refresh.value
            retry.continuation.finish()
            await timer.value
            await session.derivedTranscriptRefreshTask?.value
            XCTAssertEqual(session.items.last?.text, "first second")
            XCTAssertEqual(session.assistantDeltaFlushGeneration, 1)
            XCTAssertEqual(session.pendingAssistantDelta, explicitFlush ? " third" : "")
            XCTAssertEqual(attempts.withLock { $0 }, explicitFlush ? 2 : 3)
            XCTAssertEqual(session.derivedTranscriptSyncState?.sourceItemsRevision, session.sourceItemsRevision)
        }

        private func verifyLiveRefresh(overlaps: Int) async throws {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])

            let recordedIsMainThread = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            let finalReply = AgentChatItem.assistant("Mid-flight converged answer", sequenceIndex: overlaps)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { isMainThread in
                let hit = recordedIsMainThread.withLock { threads in
                    threads.append(isMainThread)
                    return threads.count
                }
                guard hit <= overlaps else { return }
                // Inject a newer row after capture, before the worker can publish.
                await MainActor.run {
                    session.appendItem(hit == overlaps ? finalReply : .assistant("Partial", sequenceIndex: hit))
                }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            session.appendItem(.user("Explain architecture", sequenceIndex: 0))
            let refreshTask = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await refreshTask.value

            XCTAssertEqual(recordedIsMainThread.withLock { $0 }, [false, false])
            XCTAssertNil(session.derivedTranscriptRefreshTask)
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
            XCTAssertEqual(session.transcript.turns.last?.conclusionActivityID, finalReply.id)
            let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session)
            XCTAssertEqual(
                session.derivedTranscriptSyncState,
                AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: protection)
            )
        }

        func testReinstalledSessionDoesNotCoalesceIntoRetiredRefresh() async throws {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session])
            let reply = AgentChatItem.assistant("New membership", sequenceIndex: 1)
            let builds = OSAllocatedUnfairLock<Int>(initialState: 0)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                let first = builds.withLock { count in
                    count += 1
                    return count == 1
                }
                guard first else { return }
                await MainActor.run {
                    scope.replaceSessions([:])
                    scope.replaceSessions([session.tabID: session])
                    session.appendItem(reply)
                }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            session.appendItem(.user("Start", sequenceIndex: 0))
            let old = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await old.value
            await session.derivedTranscriptRefreshTask?.value
            XCTAssertTrue(old.isCancelled)
            XCTAssertEqual(builds.withLock { $0 }, 2)
            XCTAssertEqual(session.transcript.turns.last?.conclusionActivityID, reply.id)
            XCTAssertNil(session.derivedTranscriptRefreshMembership)
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
        }

        func testInFlightRefreshCannotCompactOrPublishDuringBindingTransition() async throws {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.session
            f.scope.observation.install(on: session)
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
            let previous = session.transcript
            let builds = OSAllocatedUnfairLock<Int>(initialState: 0)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                let first = builds.withLock { count in
                    count += 1
                    return count == 1
                }
                if first {
                    await MainActor.run { _ = session.beginPersistentBindingTransition() }
                }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            let result = AgentChatItem.toolResult(
                name: "read_file", invocationID: UUID(), resultJSON: #"{"content":"old binding"}"#,
                isError: false, sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(result)
            let revision = session.sourceItemsRevision
            let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await refresh.value

            XCTAssertTrue(session.bindingTransitionInProgress)
            XCTAssertEqual(builds.withLock { $0 }, 1)
            XCTAssertEqual(session.sourceItemsRevision, revision)
            XCTAssertEqual(session.items.last?.toolResultJSON, result.toolResultJSON)
            XCTAssertEqual(session.transcript, previous)
            XCTAssertNil(session.derivedTranscriptRefreshTask)

            // A route that did not replace the payload must still display the interrupted work.
            session.finishPersistentBindingTransition(generation: session.bindingTransitionGeneration)
            let resumed = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await resumed.value
            XCTAssertEqual(builds.withLock { $0 }, 2)
            XCTAssertNotEqual(session.transcript, previous)
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
        }
    #endif

    func testSaveQueueCoalescesAndDrainsIndependentlyOfPresentation() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let queue = scope.saveQueue
        let id = UUID()
        let other = UUID()
        XCTAssertTrue(queue.begin(sessionID: id))
        XCTAssertFalse(queue.begin(sessionID: id))
        XCTAssertFalse(queue.begin(sessionID: id))
        XCTAssertTrue(queue.begin(sessionID: other), "Different session IDs do not serialize unrelated effects")
        let waiting = expectation(description: "Waiter started")
        var completed = false
        let waiter = Task { @MainActor in
            waiting.fulfill()
            await queue.waitForInFlightSave(sessionID: id)
            completed = true
        }
        await fulfillment(of: [waiting], timeout: 5)
        waiter.cancel()
        XCTAssertFalse(completed, "Cancellation is not a writer drain receipt")
        XCTAssertFalse(queue.finish(sessionID: other))
        XCTAssertTrue(queue.finish(sessionID: id), "All overlapping saves coalesce into one follow-up")
        await waiter.value
        XCTAssertTrue(completed)
        XCTAssertTrue(queue.inFlightSessionIDs.isEmpty)
        XCTAssertTrue(queue.begin(sessionID: id))
        XCTAssertFalse(queue.finish(sessionID: id), "Follow-up request was consumed by completion")
        XCTAssertTrue(queue.begin(sessionID: id))
        XCTAssertFalse(queue.begin(sessionID: id))
        queue.discardFollowUp(sessionID: id)
        XCTAssertTrue(queue.inFlightSessionIDs.contains(id), "Deletion withdraws retry intent, not in-flight effects")
        XCTAssertFalse(queue.finish(sessionID: id))
    }

    func testOffMainConfigurationStampAcknowledgesFirstSave() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }

        let syncStamp = try AgentSessionPayloadBuilder.creationConfigurationStamp(for: f.payload)
        let offMainStamp = try await AgentSessionPayloadBuilder.creationConfigurationStampOffMain(for: f.payload)
        XCTAssertEqual(offMainStamp, syncStamp)

        let prepared = try await AgentSessionSaveRuntime.prepare(
            payload: f.payload,
            session: f.session,
            creation: .configured(f.creation)
        )
        let service = AgentSessionDataService()
        let result = try await f.commit(prepared) { payload, workspace, count in
            try await service.saveAgentSession(
                payload,
                for: AgentSessionWorkspaceDescriptor(workspace),
                preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: count
            )
        }
        guard case let .committed(receipt) = result else {
            return XCTFail("Expected configured first save after preparation to commit")
        }
        XCTAssertTrue(receipt.acknowledgedCreation)
        XCTAssertTrue(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(f.session.isDirty)
    }

    func testPrepareSaveAsyncMatchesSyncSnapshotForInactiveAndActiveSessions() async throws {
        let inactive = try Fixture()
        defer { inactive.cleanUp() }
        let syncInactive = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: inactive.session,
            isActiveOwnedForSave: false,
            perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: "none"
        )
        let background = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: inactive.session, isActiveOwnedForSave: { false }, perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: { "inactive" }, admissionIsCurrent: { true }
        )
        let asyncInactive = try XCTUnwrap(background)
        XCTAssertEqual(asyncInactive.snapshot.transcript, syncInactive.snapshot.transcript)
        XCTAssertEqual(asyncInactive.snapshot.canonicalVisibleRowCount, syncInactive.snapshot.canonicalVisibleRowCount)
        XCTAssertEqual(asyncInactive.shouldRefreshPresentation, syncInactive.shouldRefreshPresentation)

        let active = try Fixture()
        defer { active.cleanUp() }
        let foreground = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: active.session, isActiveOwnedForSave: { true }, perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: { "active" }, admissionIsCurrent: { true }
        )
        let asyncActive = try XCTUnwrap(foreground)
        XCTAssertEqual(asyncActive.snapshot.canonicalVisibleRowCount, 2)
        XCTAssertEqual(active.session.transcript, asyncActive.snapshot.transcript)
    }

    func testRejectedInitialStorageValidationOffersRecoveryWithoutAStaleRetry() async throws {
        let f = try Fixture()
        let persistence = f.scope.persistence
        defer {
            persistence.composition = nil
            f.cleanUp()
        }
        let workspace = f.workspace
        let sessionID = f.writer.identity.sessionID
        var reads = 0
        persistence.composition = ValidationComposition(
            workspace: workspace,
            sessionID: sessionID,
            canonicalStorage: .init(workspaceID: workspace.id) { _ in
                reads += 1
                return reads == 1 ? workspace : nil
            }
        )
        persistence.saver = { _, _, _ in
            XCTFail("Storage disappeared before the first write")
            throw CocoaError(.fileNoSuchFile)
        }

        let result = await persistence.commitConfiguredCreation(f.creation, writer: f.writer)

        guard case .deferred = result, case let .failedBeforeConfiguration(message)? = f.session.creationState?.phase else {
            return XCTFail("A rejected first save must offer New Session instead of leaving a chat preparing")
        }
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(f.session.captureCreationRetryHandle())
        XCTAssertFalse(f.session.hasConfiguredCreationReceipt(f.creation))
        XCTAssertTrue(f.session.isDirty)
    }

    func testModelChangeDuringStorageValidationDoesNotPinOrWriteStaleConfiguration() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let prepared = try await AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        var attempted = false
        do {
            _ = try await f.commit(prepared, storageIsCurrent: {
                f.session.selectedModelRaw = "selected-during-validation"
                return true
            }) { _, _, _ in
                attempted = true
                return f.root
            }
            XCTFail("A model change with no source revision must invalidate the frozen payload")
        } catch is AgentSessionSaveRuntime.PreparationFailure {}
        XCTAssertFalse(attempted)
        XCTAssertNil(f.session.captureCreationRetryHandle())
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertTrue(f.session.isDirty)
    }

    func testSaveRejectsRevokedMembershipBeforeInstallingProjection() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let membership = try XCTUnwrap(f.scope.membership(of: f.session))
        let original = f.session.transcript
        let revision = f.session.remoteTranscriptMutationRevision
        let preparation = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: f.session, isActiveOwnedForSave: { true }, perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: { "retired" }, admissionIsCurrent: {
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([f.session.tabID: f.session])
                return membership.isCurrent
            }
        )
        XCTAssertFalse(membership.isCurrent)
        XCTAssertNil(preparation)
        XCTAssertEqual(f.session.transcript, original)
        XCTAssertEqual(f.session.remoteTranscriptMutationRevision, revision)
        XCTAssertNil(f.session.derivedTranscriptSyncState)
    }

    func testSaveRetainsSequenceReservationMadeDuringBackgroundCompaction() async throws {
        for active in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let revision = f.session.sourceItemsRevision
            let prior = f.session.nextSequenceIndex
            let result = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
                for: f.session, isActiveOwnedForSave: { active }, perfRecorder: NoopAgentModePerfRecorder(),
                diagnosticPresentationID: { "sequence" }, admissionIsCurrent: {
                    _ = f.session.reserveHostMarkerPlacement()
                    return true
                }
            )
            let saved = try XCTUnwrap(result)
            XCTAssertEqual(f.session.sourceItemsRevision, revision)
            XCTAssertEqual(f.session.nextSequenceIndex, prior + 1)
            XCTAssertEqual(saved.snapshot.transcript.nextSequenceIndex, prior + 1)
            if active {
                XCTAssertEqual(f.session.derivedTranscriptSyncState?.nextSequenceIndex, prior + 1)
                XCTAssertEqual(f.session.transcript.nextSequenceIndex, prior + 1)
            } else {
                XCTAssertTrue(f.session.transcript.turns.isEmpty)
                XCTAssertFalse(saved.shouldRefreshPresentation)
            }
        }
    }

    func testSaveRechecksProtectedViewportBeforeApplyingCompaction() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let transcript = try XCTUnwrap(f.payload.transcript)
        let turn = try XCTUnwrap(transcript.turns.first)
        f.session.transcript = transcript
        let revision = f.session.sourceItemsRevision
        let result = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: f.session, isActiveOwnedForSave: { true }, perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: { "viewport" }, admissionIsCurrent: {
                f.session.transcriptViewportState = .init(
                    isDetachedFromLiveBottom: true,
                    detachedAuthority: .init(
                        targetID: nil, anchor: .request(turnID: turn.id), sequenceIndex: nil, blockID: nil, viewportMinY: nil
                    )
                )
                return true
            }
        )
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(f.session.sourceItemsRevision, revision)
        XCTAssertEqual(f.session.transcriptProjectionProtection, .protectedTurn(turn.id))
        XCTAssertEqual(f.session.derivedTranscriptSyncState?.projectionProtection, .protectedTurn(turn.id))
        XCTAssertEqual(saved.snapshot.transcript, f.session.transcript)
    }

    func testBackgroundSaveDoesNotPublishToTabThatLostPresentation() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var active = true
        let result = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: f.session, isActiveOwnedForSave: { active }, perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: { "switched" }, admissionIsCurrent: {
                active = false
                return true
            }
        )
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(saved.snapshot.canonicalVisibleRowCount, 2)
        XCTAssertFalse(saved.shouldRefreshPresentation)
        XCTAssertTrue(f.session.transcript.turns.isEmpty)
        XCTAssertNil(f.session.derivedTranscriptSyncState)
    }

    func testCompetingStopSignalsAgreeForConcurrentAndLateWaiters() async {
        let signal = AgentSessionLinkStopSignal<Int>()
        let values = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            for _ in 0 ..< 8 {
                group.addTask { await signal.value() }
            }
            for value in [1, 2] {
                group.addTask {
                    signal.finish(value)
                    return await signal.value()
                }
            }
            var values: [Int] = []
            for await value in group {
                values.append(value)
            }
            return values
        }
        signal.finish(3)
        let late = await signal.value()
        XCTAssertTrue([1, 2].contains(late))
        XCTAssertEqual(values, Array(repeating: late, count: 10))
    }

    func testOracleDrainTimeoutLeavesTheWorkerOwnedUntilCompletion() async {
        let release = AgentSessionLinkStopSignal<Void>()
        let drain = Task { await release.value() }
        let expired = await OracleBackgroundInvocationRegistry.awaitDrain(drain, timeout: 0)
        XCTAssertFalse(expired)
        XCTAssertFalse(drain.isCancelled)
        release.finish(())
        await drain.value
        let completed = await Task.detached {
            await OracleBackgroundInvocationRegistry.awaitDrain(drain, timeout: 5)
        }.value
        XCTAssertTrue(completed)
    }

    func testPrepareSaveAsyncWithPendingBackgroundRefreshDoesNotSynchronouslyRefreshOnMainActor() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.session.pendingDerivedTranscriptRefreshReason = .liveMutation
        let gate = AsyncStream<Void>.makeStream()
        let pendingTask = Task<Void, Never> {
            for await _ in gate.stream {}
        }
        f.session.derivedTranscriptRefreshTask = pendingTask
        defer { gate.continuation.finish() }

        var synchronousRefreshCallbacks = 0
        let preparation = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: f.session,
            isActiveOwnedForSave: { false },
            scope: f.scope,
            perfRecorder: NoopAgentModePerfRecorder(),
            diagnosticPresentationID: { "inactive" },
            admissionIsCurrent: { true },
            didRefreshDerivedState: { _ in synchronousRefreshCallbacks += 1 }
        )

        let saved = try XCTUnwrap(preparation)
        XCTAssertEqual(synchronousRefreshCallbacks, 0, "Background prepareSaveAsync must not synchronously refresh on MainActor")
        XCTAssertFalse(pendingTask.isCancelled, "Background prepareSaveAsync must not cancel an in-flight background refresh task")
        XCTAssertEqual(saved.snapshot.canonicalVisibleRowCount, 2)
        XCTAssertEqual(saved.snapshot.transcript.turns.count, 1)
    }

    #if DEBUG
        func testPendingToolRepairMaintainsCanonicalStateOffMainWithoutReaders() async throws {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.session
            session.runState = .cancelled
            session.setItemsSilently([
                .user("Read the log", sequenceIndex: 0),
                .toolCall(name: "bash", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            let builds = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { main in
                builds.withLock { $0.append(main) }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            let prepared = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
                for: session, isActiveOwnedForSave: { false }, scope: f.scope,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: { "inactive" },
                admissionIsCurrent: { true }
            )
            let saved = try XCTUnwrap(prepared)
            XCTAssertEqual(builds.withLock { $0 }, [false])
            XCTAssertEqual(session.items.last?.kind, .toolResult)
            XCTAssertEqual(session.transcript.turns.last?.responseSpans.last?.activities.last?.itemKind, .toolResult)
            XCTAssertEqual(session.transcript, saved.snapshot.transcript)
            XCTAssertEqual(session.transcriptProjectionCounts, saved.snapshot.projectionCounts)
            XCTAssertNotNil(session.derivedTranscriptSyncState)
            XCTAssertNil(session.displayProjectionSyncState)
            XCTAssertTrue(session.workingTranscriptProjection.workingBlocks.isEmpty)
        }

        func testPendingToolRepairResumesWhenBindingTransitionKeepsThePayload() async throws {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.session
            f.scope.observation.install(on: session)
            session.setItemsSilently([
                .user("Inspect", sequenceIndex: 0),
                .toolCall(name: "bash", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            let builds = OSAllocatedUnfairLock<Int>(initialState: 0)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                let first = builds.withLock { count in
                    count += 1
                    return count == 1
                }
                if first { await MainActor.run { _ = session.beginPersistentBindingTransition() } }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            let stale = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
                for: session, isActiveOwnedForSave: { false }, scope: f.scope,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: { "retired" },
                admissionIsCurrent: { true }
            )
            XCTAssertNil(stale)
            XCTAssertTrue(session.transcript.turns.isEmpty)
            XCTAssertEqual(session.pendingDerivedTranscriptRefreshReason, .saveSession)
            session.finishPersistentBindingTransition(generation: session.bindingTransitionGeneration)
            let replacement = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await replacement.value
            XCTAssertEqual(builds.withLock { $0 }, 2)
            XCTAssertEqual(session.transcript.turns.last?.responseSpans.last?.activities.last?.itemKind, .toolResult)
            XCTAssertNotNil(session.derivedTranscriptSyncState)
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
            XCTAssertNil(session.displayProjectionSyncState)
        }

        func testPendingToolRepairWaitsForExclusiveWriterBeforePublishing() async throws {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.session
            session.setItemsSilently([
                .user("Inspect", sequenceIndex: 0),
                .toolCall(name: "bash", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            let competingScope = f.store.makeScope()
            let competitor = AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })
            competitor.installPersistentSessionBinding(.init(
                tabID: session.tabID, sessionID: f.payload.id, workspaceID: f.workspace.id
            ))
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                await MainActor.run { competingScope.replaceSessions([competitor.tabID: competitor]) }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            func save() async -> AgentSessionTranscriptRefreshRuntime.SavePreparation? {
                await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
                    for: session, isActiveOwnedForSave: { false }, scope: f.scope,
                    perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: { "conflict" },
                    admissionIsCurrent: { true }
                )
            }
            // Losing ownership before the repair must not change even the live source.
            competingScope.replaceSessions([competitor.tabID: competitor])
            let untouched = session.items
            let rejected = await save()
            XCTAssertNil(rejected)
            XCTAssertEqual(session.items, untouched)
            XCTAssertEqual(session.items.last?.kind, .toolCall)
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)

            // Losing ownership in the worker leaves an explicit full refresh to resume.
            competingScope.replaceSessions([:])
            let stale = await save()
            XCTAssertNil(stale)
            XCTAssertTrue(session.transcript.turns.isEmpty)
            XCTAssertEqual(session.pendingDerivedTranscriptRefreshReason, .saveSession)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
            competingScope.replaceSessions([:])
            let recovered = await save()
            XCTAssertNotNil(recovered)
            XCTAssertEqual(session.transcript.turns.last?.responseSpans.last?.activities.last?.itemKind, .toolResult)
            XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
            XCTAssertNil(session.displayProjectionSyncState)
        }

        func testTailEditDuringRepairDoesNotReuseEarlierPendingToolTurn() async throws {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.session
            f.scope.observation.install(on: session)
            session.setItemsSilently([
                .user("First", sequenceIndex: 0),
                .toolCall(name: "bash", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 1),
                .user("Second", sequenceIndex: 2),
                .assistant("Before", sequenceIndex: 3)
            ], reason: .persistedSessionHydration)
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, buildDisplayProjection: false)
            XCTAssertEqual(session.transcript.turns.count, 2)
            XCTAssertEqual(session.transcript.turns.first?.responseSpans.first?.activities.first?.itemKind, .toolCall)
            let builds = OSAllocatedUnfairLock<Int>(initialState: 0)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                let first = builds.withLock { count in
                    count += 1
                    return count == 1
                }
                if first {
                    await MainActor.run {
                        var tail = session.items[3]
                        tail.text = "After"
                        session.replaceItem(at: 3, with: tail)
                        XCTAssertEqual(session.pendingDerivedTranscriptRefreshReason, .saveSession)
                    }
                }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }
            let prepared = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
                for: session, isActiveOwnedForSave: { false }, scope: f.scope,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: { "overlap" },
                admissionIsCurrent: { true }
            )
            let saved = try XCTUnwrap(prepared)
            XCTAssertEqual(builds.withLock { $0 }, 2)
            XCTAssertEqual(saved.snapshot.transcript.turns.first?.responseSpans.first?.activities.first?.itemKind, .toolResult)
            XCTAssertEqual(saved.snapshot.transcript.turns.last?.responseSpans.last?.activities.last?.text, "After")
            XCTAssertEqual(session.transcript, saved.snapshot.transcript)
            XCTAssertNil(session.displayProjectionSyncState)
        }

        func testPendingToolRepairCannotPublishForCancelledPeer() async throws {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.session
            session.runState = .cancelled
            session.setItemsSilently([
                .user("Check", sequenceIndex: 0),
                .toolCall(name: "bash", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            let reader = f.scope.presentation.observeTranscriptChanges(for: session) {
                XCTFail("The retired peer must not receive the replacement")
            }
            defer { reader.cancel() }
            let cancelPeer: @MainActor @Sendable () -> Void = { reader.cancel() }
            let builds = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { main in
                let first = builds.withLock { flags in
                    flags.append(main)
                    return flags.count == 1
                }
                if first { await cancelPeer() }
            }
            defer { AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil) }

            let prepared = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
                for: session, isActiveOwnedForSave: { false }, scope: f.scope,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: { "peer" },
                admissionIsCurrent: { true }
            )
            let saved = try XCTUnwrap(prepared)
            await session.derivedTranscriptRefreshTask?.value
            XCTAssertEqual(builds.withLock { $0 }, [false, false])
            XCTAssertEqual(session.transcript.turns.last?.responseSpans.last?.activities.last?.itemKind, .toolResult)
            XCTAssertEqual(session.transcript, saved.snapshot.transcript)
            XCTAssertNotNil(session.derivedTranscriptSyncState)
            XCTAssertNil(session.displayProjectionSyncState)
            XCTAssertTrue(session.workingTranscriptProjection.workingBlocks.isEmpty)
        }
    #endif

    func testEvictDisplayProjectionsPreservesCanonicalStateAndAllowsOffMainRecovery() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(
            for: f.session,
            reason: .manualRefresh,
            buildDisplayProjection: true
        )
        let originalTranscript = f.session.transcript
        let originalCounts = f.session.transcriptProjectionCounts
        let originalAnalytics = f.session.transcriptAnalyticsSnapshot
        XCTAssertFalse(f.session.workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertNotNil(f.session.displayProjectionSyncState)

        f.session.evictDisplayProjections()
        XCTAssertTrue(f.session.workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertTrue(f.session.baseTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertNil(f.session.displayProjectionSyncState)
        XCTAssertNil(f.session.displayProjectionTranscriptRevision)
        XCTAssertEqual(f.session.transcript, originalTranscript)
        XCTAssertEqual(f.session.transcriptProjectionCounts, originalCounts)
        XCTAssertEqual(f.session.transcriptAnalyticsSnapshot, originalAnalytics)

        let reader = f.scope.presentation.observeTranscriptChanges(for: f.session) {}
        defer { reader.cancel() }
        XCTAssertTrue(f.scope.observation.scheduleDisplayProjectionCatchUpIfNeeded(for: f.session, reason: .liveMutation))
        if let task = f.session.derivedTranscriptRefreshTask {
            await task.value
        }
        XCTAssertFalse(f.session.workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertNotNil(f.session.displayProjectionSyncState)
    }

    func testBashMetadataVerifiesBytesOutsideAllHashWindows() {
        let context = AgentToolResultProcessingContext(cachesToolExecutions: false)
        // Byte 1200 falls between the first and middle 1024-byte windows.
        let prefix = String(repeating: "a", count: 1200)
        let suffix = String(repeating: "a", count: 3200)
        let payloadA = prefix + "X" + suffix
        let payloadB = prefix + "Y" + suffix
        XCTAssertGreaterThan(payloadA.utf8.count, 4096)

        var calls = 0
        let firstA = context.bashMetadata(raw: "  \(payloadA)\n") {
            calls += 1
            return BashToolResultParser.Metadata(isRunning: false, statusWord: "success", exitCode: 0, processID: "pid-A", isSummaryOnly: false)
        }
        let cachedA = context.bashMetadata(raw: payloadA) {
            calls += 1
            return BashToolResultParser.Metadata(isRunning: true, statusWord: "running", exitCode: 99, processID: "wrong", isSummaryOnly: false)
        }
        let firstB = context.bashMetadata(raw: payloadB) {
            calls += 1
            return BashToolResultParser.Metadata(isRunning: false, statusWord: "failed", exitCode: 1, processID: "pid-B", isSummaryOnly: false)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(firstA.processID, "pid-A")
        XCTAssertEqual(cachedA.processID, "pid-A")
        XCTAssertEqual(firstB.processID, "pid-B")
    }

    func testToolCachesPreserveByteDistinctUnicodeAndTrimFoundationWhitespace() throws {
        let context = AgentToolResultProcessingContext(cachesToolExecutions: false)
        for id in ["\u{E9}", "e\u{301}"] {
            let raw = #"{"status":"running","processId":"\#(id)"}"#
            let json = try XCTUnwrap(context.jsonObject(from: "\u{B}" + raw + "\u{C}"))
            let value = try XCTUnwrap(json["processId"] as? String)
            XCTAssertEqual(Array(value.utf8), Array(id.utf8))
            let metadata = BashToolResultParser.parseMetadata(raw: raw, context: context)
            let metadataID = try XCTUnwrap(metadata.processID)
            XCTAssertEqual(Array(metadataID.utf8), Array(id.utf8))
            let parsed = BashToolResultParser.parse(raw: raw, argsJSON: nil, context: context)
            let parsedID = try XCTUnwrap(parsed.processID)
            XCTAssertEqual(Array(parsedID.utf8), Array(id.utf8))
        }
    }

    func testBashStatusReusesPrecomputedMetadata() throws {
        let bashItem = AgentChatItem.toolResult(
            name: "bash",
            invocationID: UUID(),
            resultJSON: "Process running with session id proc-123\n" + String(repeating: "log line\n", count: 50),
            isError: false,
            sequenceIndex: 1
        )
        let singlePassContext = AgentToolResultProcessingContext(cachesToolExecutions: false)
        let sanitized = try XCTUnwrap(
            AgentToolResultPersistencePolicy.sanitizedToolResult(for: bashItem, context: singlePassContext)
        )
        XCTAssertEqual(sanitized.transcriptStatus, .running)
        XCTAssertEqual(sanitized.processID, "proc-123")
        #if DEBUG || EDIT_FLOW_PERF
            let metrics = singlePassContext.snapshotMetrics()
            XCTAssertEqual(metrics.bashMetadataCacheMissCount, 1, "Bash metadata should parse at most once per payload")
            XCTAssertLessThanOrEqual(metrics.bashMetadataCacheHitCount, 2, "derivedStatusWord must reuse precomputed bash metadata")
        #endif
    }

    func testPersistenceKeepsSameIDEditsIncludingCanonicallyEquivalentRequestBytes() throws {
        let callID = UUID()
        let baseItems: [AgentChatItem] = [
            .user("Run bash", sequenceIndex: 0),
            .toolCall(name: "bash", invocationID: callID, argsJSON: #"{"command":"echo hi"}"#, sequenceIndex: 1),
            .toolResult(name: "bash", invocationID: callID, resultJSON: "Process completed with exit code 0\nhi", isError: false, sequenceIndex: 2),
            .assistant("Done.", sequenceIndex: 3)
        ]
        var transcript = AgentTranscriptIO.buildTranscript(from: baseItems, terminalState: .completed, nextSequenceIndex: 4, compact: false)
        transcript.turns[0].request?.text = "\u{E9}"
        let pass1 = AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistenceWithMetrics(transcript)
        let pass2 = AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistenceWithMetrics(transcript)
        XCTAssertEqual(pass1.transcript, pass2.transcript)
        XCTAssertEqual(pass1.sanitizedActivityCount, pass2.sanitizedActivityCount)

        let edit = "e\u{301}"
        transcript.turns[0].request?.text = edit
        let resaved = AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistence(transcript)
        let text = try XCTUnwrap(resaved.turns.first?.request?.text)
        XCTAssertEqual(Array(text.utf8), Array(edit.utf8))

        // A changed exit code must be reflected even if the invocation ID was reused.
        var mutated = transcript
        mutated.turns[0].responseSpans[0].activities[1].text = "Process completed with exit code 1\nboom"
        mutated.turns[0].responseSpans[0].activities[1].toolExecution?.resultJSON = "Process completed with exit code 1\nboom"
        mutated.turns[0].responseSpans[0].activities[1].toolExecution?.exitCode = nil
        mutated.turns[0].responseSpans[0].activities[1].toolExecution?.status = .failed
        let pass3 = AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistenceWithMetrics(mutated)
        XCTAssertNotEqual(pass3.transcript, pass1.transcript)
        XCTAssertEqual(pass3.transcript.turns[0].responseSpans[0].activities[1].toolExecution?.exitCode, 1)
    }

    #if DEBUG
        func testRequiredSavePersistsTimedDeltaBeforeTheSuspendedRetryCanPublish() async throws {
            let f = try Fixture()
            let session = f.session
            let workspace = f.workspace
            let persistence = f.scope.persistence
            let release = AgentSessionLinkStopSignal<Void>()
            defer {
                AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
                release.finish(())
                persistence.composition = nil
                f.cleanUp()
            }
            try await f.commitInitialSave()
            session.hasLoadedPersistedState = true
            session.runState = .running
            f.scope.observation.install(on: session)
            let retry = expectation(description: "Second live refresh suspended")
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                await MainActor.run {
                    AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { _ in
                        retry.fulfill()
                        await release.value()
                    }
                    XCTAssertTrue(session.applyAssistantDelta(" during refresh"))
                }
            }
            XCTAssertTrue(session.applyAssistantDelta("First"))
            let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
            await fulfillment(of: [retry], timeout: 5)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)

            let expected = "First during refresh plus pending"
            let saved = expectation(description: "Durability is independent of display progress")
            let writes = Task { @MainActor in
                defer { saved.fulfill() }
                // Settle the current source first. The buffered text alone now requires a write.
                try await persistence.flushSaveRequired(writer: f.writer).get()
                XCTAssertFalse(session.isDirty)
                let fired = self.expectation(description: "Flush timer fired")
                f.scope.enqueueAssistantDelta(" plus pending", for: session, delay: { fired.fulfill() })
                let timer = try XCTUnwrap(session.assistantDeltaFlushTask)
                await self.fulfillment(of: [fired], timeout: 5)
                XCTAssertEqual(session.pendingAssistantDelta, " plus pending")
                try await persistence.flushSaveRequired(writer: f.writer).get()
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: f.payload.id, for: workspace)
                let transcript = try XCTUnwrap(loaded?.transcript)
                XCTAssertEqual(AgentTranscriptIO.flattenFullTranscript(transcript).last?.text, expected)
                XCTAssertTrue(session.pendingAssistantDelta.isEmpty)
                XCTAssertTrue(timer.isCancelled)
            }
            await fulfillment(of: [saved], timeout: 10)
            release.finish(())
            try await writes.value
            await refresh.value
            await session.derivedTranscriptRefreshTask?.value
            XCTAssertEqual(session.items.last?.text, expected)
            XCTAssertEqual(session.assistantDeltaFlushGeneration, 1)
        }

        func testRequiredSaveIncludesUnscopedCodexWordBoundary() async throws {
            let f = try Fixture()
            let session = f.session
            let persistence = f.scope.persistence
            defer {
                persistence.composition = nil
                f.cleanUp()
            }
            try await f.commitInitialSave()
            session.mutateItem(at: 1) {
                $0.text = " done."
                $0.isStreaming = true
            }
            session.enqueueCodexAssistantText("T", at: 1)
            session.enqueueCodexAssistantText("he end.", at: 1)
            // A structural edit invalidates row normalization, not the pending batch.
            session.mutateItemsBatch { $0[0].text += "!" }
            XCTAssertNil(session.pendingCodexAssistantScope)
            XCTAssertEqual(session.pendingAssistantDelta, "The end.")

            try await persistence.flushSaveRequired(writer: f.writer).get()
            XCTAssertTrue(session.pendingAssistantDelta.isEmpty)
            XCTAssertEqual(session.items.last?.text, " done.\nThe end.")
            let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: f.payload.id, for: f.workspace)
            let transcript = try XCTUnwrap(loaded?.transcript)
            XCTAssertEqual(AgentTranscriptIO.flattenFullTranscript(transcript).last?.text, session.items.last?.text)
        }

        func testDebounceForDrainedTextDoesNotSupersedeItsOwnRequiredWrite() async throws {
            let f = try Fixture()
            let session = f.session
            let persistence = f.scope.persistence
            let save = persistence.saver
            let release = AgentSessionLinkStopSignal<Void>()
            defer {
                release.finish(())
                session.saveDebounceTask?.cancel()
                session.clearPendingAssistantDelta()
                persistence.saver = save
                persistence.composition = nil
                f.cleanUp()
            }
            try await f.commitInitialSave()
            session.hasLoadedPersistedState = true
            session.runState = .running
            f.scope.observation.install(on: session)
            persistence.debounce = { await release.value() }
            f.scope.enqueueAssistantDelta("In flight", for: session, delay: { await release.value() })
            var writes = 0
            persistence.saver = { payload, workspace, count in
                writes += 1
                let debounce = try XCTUnwrap(session.saveDebounceTask)
                release.finish(())
                await debounce.value
                return try await save(payload, workspace, count)
            }

            try await persistence.flushSaveRequired(writer: f.writer).get()
            XCTAssertEqual(writes, 1)
            XCTAssertFalse(session.isDirty)
            let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: f.payload.id, for: f.workspace)
            let transcript = try XCTUnwrap(loaded?.transcript)
            XCTAssertEqual(AgentTranscriptIO.flattenFullTranscript(transcript).last?.text, "In flight")
        }

        func testExplicitFlushDuringRequiredWriteWithholdsDurableAcknowledgement() async throws {
            let f = try Fixture()
            let session = f.session
            let persistence = f.scope.persistence
            let save = persistence.saver
            defer {
                session.saveDebounceTask?.cancel()
                persistence.saver = save
                persistence.composition = nil
                f.cleanUp()
            }
            try await f.commitInitialSave()
            session.isDirty = true
            persistence.saver = { payload, workspace, count in
                let file = try await save(payload, workspace, count)
                await persistence.flushSave(for: session.tabID)
                return file
            }

            var phases: [AgentSessionRequiredSavePhase] = []
            let result = await persistence.flushSaveRequired(writer: f.writer) { phases.append($0) }
            guard case .failure = result else { return XCTFail("A newer explicit flush must supersede the returned write") }
            XCTAssertEqual(phases, [.beforeWrite, .writeMayHaveCommitted, .writeReturned])
            XCTAssertTrue(session.isDirty)

            persistence.saver = save
            try await persistence.flushSaveRequired(writer: f.writer).get()
            XCTAssertFalse(session.isDirty)
        }

        func testRequiredSaveRejectsTextBufferedAsTheWriteCommits() async throws {
            let f = try Fixture()
            let session = f.session
            let persistence = f.scope.persistence
            let release = AgentSessionLinkStopSignal<Void>()
            defer {
                session.clearPendingAssistantDelta()
                release.finish(())
                persistence.composition = nil
                f.cleanUp()
            }
            try await f.commitInitialSave()
            session.isDirty = true
            let result = await persistence.flushSaveRequired(writer: f.writer) { phase in
                if case .durablySaved = phase {
                    f.scope.enqueueAssistantDelta("Arrived during commit", for: session, delay: { await release.value() })
                }
            }
            guard case .failure = result else { return XCTFail("A new batch still needs persistence") }
            XCTAssertFalse(session.isDirty)
            XCTAssertEqual(session.pendingAssistantDelta, "Arrived during commit")
            try await persistence.flushSaveRequired(writer: f.writer).get()
            XCTAssertTrue(session.pendingAssistantDelta.isEmpty)
            let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: f.payload.id, for: f.workspace)
            let transcript = try XCTUnwrap(loaded?.transcript)
            XCTAssertEqual(AgentTranscriptIO.flattenFullTranscript(transcript).last?.text, "Arrived during commit")
        }
    #endif

    @MainActor
    private final class ValidationComposition: AgentSessionPersistenceComposition {
        let targetWorkspace: any AgentSessionWorkspaceTarget
        let sessionID: UUID
        var canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage?
        var canonicalDisplayName: ((any AgentSessionWorkspaceTarget, UUID) -> String?)?

        init(
            workspace: any AgentSessionWorkspaceTarget,
            sessionID: UUID,
            canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage
        ) {
            targetWorkspace = workspace
            self.sessionID = sessionID
            self.canonicalStorage = canonicalStorage
        }

        func workspace() -> (any AgentSessionWorkspaceTarget)? {
            targetWorkspace
        }

        func workspaceWithID(_: UUID) -> (any AgentSessionWorkspaceTarget)? {
            targetWorkspace
        }

        func displayName(_: UUID) -> String {
            targetWorkspace.name
        }

        func isSuppressed() -> Bool {
            false
        }

        func bypassesSuppression() -> Bool {
            false
        }

        func isPreparedSavedHost() -> Bool {
            false
        }

        func creationIsCurrent(_ handle: AgentSessionCreationHandle) -> Bool {
            handle.session.creationHandleIsCurrent(handle) || handle.session.hasConfiguredCreationReceipt(handle)
        }

        func admitBinding(_: AgentTabSession) -> AgentSessionPersistenceRuntime.Admission? {
            .init(sessionID: sessionID, creation: nil)
        }
    }

    @MainActor
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9SaveRuntime-\(UUID())")
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope: AgentSessionRuntimeStore.Scope
        let workspace: AgentSessionWorkspaceDescriptor
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let creation: AgentSessionCreationHandle
        let writer: AgentSessionRuntimeStore.Writer
        let payload: AgentSession
        let token: AgentSessionSaveCommitToken

        init() throws {
            workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Runtime save", customStoragePath: root)
            scope = store.makeScope()
            let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
            creation = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspace.id))
            scope.replaceSessions([session.tabID: session])
            guard case let .unique(resolved) = store.resolveWriter(workspaceID: workspace.id, sessionID: claim.sessionID) else {
                throw NSError(domain: "M9SaveRuntime", code: 1)
            }
            writer = resolved
            session.runState = .completed
            session.setItemsSilently([
                AgentChatItem(kind: .user, text: "Persist this exact request", sequenceIndex: 0),
                AgentChatItem(kind: .assistant, text: "And its response", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            session.nextSequenceIndex = 2
            let preparation = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: session, isActiveOwnedForSave: false,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "none"
            )
            payload = AgentSessionPayloadBuilder.makePayload(
                session: session, sessionID: claim.sessionID, workspaceID: workspace.id, name: "Runtime save",
                snapshot: preparation.snapshot
            )
            token = .init(
                tabID: session.tabID,
                sessionIdentity: ObjectIdentifier(session),
                workspaceID: workspace.id,
                workspaceDirectoryPath: WorkspaceSessionSidecarMigration.workspaceDirectory(
                    for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
                ).standardizedFileURL.path,
                binding: resolved.binding,
                bindingTransitionGeneration: session.bindingTransitionGeneration,
                sourceItemsRevision: session.sourceItemsRevision,
                persistenceMutationGeneration: session.persistenceMutationGeneration,
                saveRequestGeneration: session.saveRequestGeneration
            )
        }

        func commit(
            _ prepared: AgentSessionSaveRuntime.PreparedWrite,
            name: (() -> String)? = nil,
            phases: ((AgentSessionRequiredSavePhase) -> Void)? = nil,
            storageIsCurrent: () async -> Bool = { true },
            saver: AgentSessionPayloadWriter.Saver
        ) async throws -> AgentSessionSaveRuntime.Outcome {
            try await AgentSessionSaveRuntime.commit(
                prepared, workspace: workspace, canonicalItemCount: payload.effectiveItemCount, writer: writer, token: token,
                storageIsCurrent: storageIsCurrent, currentName: name ?? { payload.name }, observingPhase: phases, saver: saver
            )
        }

        #if DEBUG
            func commitInitialSave() async throws {
                let persistence = scope.persistence
                let workspace = workspace
                persistence.composition = ValidationComposition(
                    workspace: workspace, sessionID: payload.id,
                    canonicalStorage: .init(workspaceID: workspace.id) { _ in workspace }
                )
                guard case .durablySaved = await persistence.commitConfiguredCreation(creation, writer: writer) else {
                    return XCTFail("Expected an acknowledged initial save")
                }
                persistence.debounce = { throw CancellationError() }
            }
        #endif

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
