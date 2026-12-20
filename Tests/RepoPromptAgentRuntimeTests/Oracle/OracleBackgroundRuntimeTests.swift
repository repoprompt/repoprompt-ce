import Foundation
import os
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class OracleBackgroundRuntimeTests: XCTestCase {
    func testHandoffCommitWinsOverLaterAbortPending() {
        let handoff = OracleBackgroundHandoff()
        XCTAssertTrue(handoff.commit())
        XCTAssertTrue(handoff.isCommitted)
        handoff.abortPending()
        XCTAssertFalse(handoff.isCancelled)
    }

    func testHandoffAbortPendingPreventsCommit() {
        let handoff = OracleBackgroundHandoff()
        handoff.abortPending()
        XCTAssertTrue(handoff.isCancelled)
        XCTAssertFalse(handoff.commit())
        XCTAssertFalse(handoff.isCommitted)
    }

    func testCloseDuringFinalSaveKeepsReservationUntilQueryCleanupFinishesOffMainActor() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let query = Registry.QueryIdentity(sessionID: handle.chatID, queryID: handle.turnID)
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let observedOwners = OSAllocatedUnfairLock<[Registry.Owner]>(initialState: [])
        let token = registry.addAvailabilityObserver { changedOwner in
            observedOwners.withLock { $0.append(changedOwner) }
        }
        defer { registry.removeAvailabilityObserver(token) }

        let reference = try await registry.start(
            owner: owner,
            runID: UUID(),
            invocationID: UUID(),
            admissionIsCurrent: { true },
            settled: { events.withLock { $0.append("settled") } }
        ) { job in
            try job.reserveSingle(handle, mode: "chat") {
                // Force Stop after the initial query join, before the final save returns.
                events.withLock { $0.append("save") }
                _ = registry.close(owner)
            }
            try await job.preparedSingle()
            try job.registerSingleQuery(
                identity: query,
                isCurrent: { $0 == query },
                cancel: { _ in
                    XCTAssertTrue(registry.hasSingleReservation(handle))
                    events.withLock { $0.append("cleanup") }
                }
            )
            job.recordSingleOutcome(.completed("answer", saved: true))
        }

        try await registry.join(owner: owner, reference: reference)
        await registry.close(owner).value
        XCTAssertEqual(events.withLock { $0 }, ["save", "cleanup", "settled"])
        XCTAssertFalse(registry.hasSingleReservation(handle))
        XCTAssertTrue(registry.isDrained(owner))
        XCTAssertGreaterThanOrEqual(observedOwners.withLock(\.count), 2)
    }

    func testDeletionFenceBlocksBackgroundInvocationStartOffMainActor() async {
        let sessionID = UUID()
        let registry = OracleBackgroundInvocationRegistry(
            deletionFence: .init(
                isDeletionInProgress: { $0 == sessionID },
                isPermanentlyDeleted: { _ in false }
            )
        )
        let owner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: UUID(),
            binding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: sessionID)
        )
        do {
            _ = try await registry.start(
                owner: owner,
                runID: UUID(),
                invocationID: UUID(),
                admissionIsCurrent: { true },
                operation: { _ in }
            )
            XCTFail("Expected staleOwner when deletion fence reports deletion in progress")
        } catch let error as OracleBackgroundInvocationRegistry.RegistryError {
            XCTAssertEqual(error, .staleOwner)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPublicationCancelledDuringFinalAdmissionNeverDispatches() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let publication = OracleBackgroundPublicationHandoff()
        let entered = AgentSessionLinkStopSignal<Void>()
        let resume = AgentSessionLinkStopSignal<Void>()
        defer { resume.finish(()) }
        _ = try await registry.start(
            owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true },
            publication: .init(publication) { commit in
                entered.finish(())
                await resume.value()
                try commit()
            }
        ) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            XCTFail("A cancelled publication must not dispatch a provider")
        }
        let request = Task { try await publication.publish() }
        await entered.value()
        request.cancel()
        publication.abort()
        resume.finish(())
        do {
            try await request.value
            XCTFail("Expected cancellation after the publisher took the hooks")
        } catch is CancellationError {}
        await registry.close(owner).value
        XCTAssertFalse(registry.hasSingleReservation(handle))
        XCTAssertTrue(registry.snapshot(for: owner).invocations.isEmpty)
    }

    func testCloseWaitsForHostSettlementAfterPublishingTheResult() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let entered = AgentSessionLinkStopSignal<Void>()
        let resume = AgentSessionLinkStopSignal<Void>()
        defer { resume.finish(()) }
        let reference = try await registry.start(
            owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true },
            settled: {
                entered.finish(())
                await resume.value()
            }
        ) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            job.recordSingleOutcome(.completed("done", saved: true))
        }
        await entered.value()
        XCTAssertEqual(registry.singleSnapshot(handle, owner: owner)?.phase, .settled)
        XCTAssertNil(registry.cancellableEpoch(for: owner))
        let drain = registry.close(owner)
        XCTAssertFalse(registry.isDrained(owner))
        XCTAssertFalse(registry.isIdleForDeletion(owner.binding.sessionID))
        XCTAssertThrowsError(try registry.reopen(owner, admissionIsCurrent: { true }))
        resume.finish(())
        try await registry.join(owner: owner, reference: reference)
        await drain.value
        XCTAssertTrue(registry.isIdleForDeletion(owner.binding.sessionID))
        XCTAssertTrue(registry.isDrained(owner))
    }

    func testRetainedJobCannotResurrectOrRewriteASettledInvocation() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let retained = AgentSessionLinkStopSignal<Registry.Job>()
        let reference = try await registry.start(
            owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }
        ) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            job.recordSingleOutcome(.cancelled)
            retained.finish(job)
        }

        try await registry.join(owner: owner, reference: reference)
        let job = await retained.value()
        let before = registry.awarenessVersion(for: owner)
        job.cancelExecution()
        job.recordSingleOutcome(.completed("late", saved: true))
        let terminal = try XCTUnwrap(registry.singleSnapshot(handle, owner: owner))
        XCTAssertEqual(terminal.phase, .settled)
        guard case .cancelled? = terminal.singleOutcome else { return XCTFail("Late outcome replaced cancellation") }
        XCTAssertEqual(registry.awarenessVersion(for: owner).generation, before.generation)
        XCTAssertFalse(registry.hasLiveOwner(owner))
        XCTAssertTrue(registry.isIdleForDeletion(owner.binding.sessionID))
    }

    func testAwarenessReservesAndAcceptsOffMainActor() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let awareness = OracleBackgroundAwareness()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let runID = UUID()
        let gate = OracleBackgroundHandoff()
        defer { gate.cancel() }

        let reference = try await registry.start(
            owner: owner,
            runID: runID,
            invocationID: UUID(),
            admissionIsCurrent: { true }
        ) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            try? await gate.waitForCommit()
            job.recordSingleOutcome(.completed("done", saved: true))
        }

        let reservation = try XCTUnwrap(awareness.reserve(owner: owner, runID: runID, providerID: nil, registry: registry))
        XCTAssertTrue(reservation.text.contains("Oracle: 1 open"))
        XCTAssertNil(awareness.reserve(owner: owner, runID: runID, providerID: nil, registry: registry))
        awareness.accept(reservation, registry: registry)
        XCTAssertNil(awareness.reserve(owner: owner, runID: runID, providerID: nil, registry: registry))

        _ = gate.commit()
        try await registry.join(owner: owner, reference: reference)
        await registry.close(owner).value
    }
}
