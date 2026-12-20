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

    func testAwarenessReservesAndAcceptsOffMainActor() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let awareness = OracleBackgroundAwareness()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let runID = UUID()
        let gate = OracleBackgroundHandoff()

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
