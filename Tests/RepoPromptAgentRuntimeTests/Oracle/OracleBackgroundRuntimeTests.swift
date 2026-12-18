import Foundation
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

    @MainActor
    func testCloseDuringFinalSaveKeepsReservationUntilQueryCleanupFinishes() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let query = Registry.QueryIdentity(sessionID: handle.chatID, queryID: handle.turnID)
        var events: [String] = []

        let reference = try await registry.start(
            owner: owner,
            runID: UUID(),
            invocationID: UUID(),
            admissionIsCurrent: { true },
            settled: { events.append("settled") }
        ) { job in
            try job.reserveSingle(handle, mode: "chat") {
                // Force Stop after the initial query join, before the final save returns.
                events.append("save")
                _ = registry.close(owner)
            }
            try await job.preparedSingle()
            try job.registerSingleQuery(
                identity: query,
                isCurrent: { $0 == query },
                cancel: { _ in
                    XCTAssertTrue(registry.hasSingleReservation(handle))
                    events.append("cleanup")
                }
            )
            job.recordSingleOutcome(.completed("answer", saved: true))
        }

        try await registry.join(owner: owner, reference: reference)
        await registry.close(owner).value
        XCTAssertEqual(events, ["save", "cleanup", "settled"])
        XCTAssertFalse(registry.hasSingleReservation(handle))
        XCTAssertTrue(registry.isDrained(owner))
    }

    @MainActor
    func testDeletionFenceBlocksBackgroundInvocationStart() async {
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
}
