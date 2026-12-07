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
