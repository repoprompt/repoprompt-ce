import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentACPSteeringAttemptLedgerTests: XCTestCase {
    private func makeOwnership() -> AgentRunOwnership {
        AgentTabSession(tabID: UUID()).beginRunAttempt(source: "ledger-test")
    }

    private func makeInstruction(
        id: UUID = UUID(),
        userItemID: UUID? = UUID(),
        text: String,
        managed: AgentTabSession.ACPSteeringManagedContext? = nil
    ) -> AgentTabSession.ACPSteeringInstruction {
        AgentTabSession.ACPSteeringInstruction(
            id: id,
            targetRunID: nil,
            targetRunAttemptID: nil,
            providerText: text,
            attachments: [],
            taggedFileAttachments: [],
            draftText: managed == nil ? text : "",
            optimisticUserItemID: userItemID,
            createdAt: Date(),
            managed: managed
        )
    }

    func testStartingTransitionsToReadyOnlyAfterConsumerAndInitialWrite() {
        let ledger = AgentACPSteeringAttemptLedger(ownership: makeOwnership())
        var readyCount = 0
        ledger.onReady = { readyCount += 1 }

        XCTAssertEqual(ledger.phase, .starting)
        XCTAssertFalse(ledger.isReady)

        ledger.markConsumerReady()
        XCTAssertEqual(ledger.phase, .starting, "Consumer alone must not open steering before A wire write")
        XCTAssertEqual(readyCount, 0)

        let sourceID = UUID()
        ledger.noteInitialPromptWritten(provenance: [
            .init(sourceID: sourceID, providerText: "Prompt A")
        ])
        XCTAssertTrue(ledger.isReady)
        XCTAssertEqual(readyCount, 1)

        // Idempotent second call must not fire onReady again.
        ledger.markConsumerReady()
        XCTAssertEqual(readyCount, 1)
    }

    func testTerminalCutClaimsOnlyProvenUnwrittenBatchAndRevokesCanWrite() {
        let ownership = makeOwnership()
        let ledger = AgentACPSteeringAttemptLedger(ownership: ownership, initiallyReady: true)
        let batchID = UUID()
        let entry = makeInstruction(text: "Steer B")
        let receipt = ACPAgentSessionController.PromptWriteReceipt()

        XCTAssertNotNil(ledger.reserveBatch(batchID: batchID, entries: [entry], writeReceipt: receipt))
        XCTAssertTrue(ledger.canWrite(batchID: batchID))

        let taken = ledger.close(ownership: ownership, reason: "terminal.completed")
        XCTAssertEqual(taken?.map(\.id), [entry.id])
        XCTAssertFalse(ledger.canWrite(batchID: batchID))
        XCTAssertTrue(ledger.isClosed)
        XCTAssertTrue(ledger.wasClaimedForRecovery(batchID: batchID))
    }

    func testUncertainWriteInvalidatesProvenanceSoSuccessorNeverReplaysB() {
        let ownership = makeOwnership()
        let ledger = AgentACPSteeringAttemptLedger(
            ownership: ownership,
            initiallyReady: true,
            initialProvenance: [.init(sourceID: UUID(), providerText: "Prompt A")]
        )
        let batchID = UUID()
        let receipt = ACPAgentSessionController.PromptWriteReceipt()
        XCTAssertNotNil(ledger.reserveBatch(batchID: batchID, entries: [makeInstruction(text: "Uncertain B")], writeReceipt: receipt))

        let prior = ledger.predecessorProvenance
        ledger.finishPrompt(batchID: UUID(), confirmedMessages: nil)
        XCTAssertEqual(ledger.predecessorProvenance, prior)
        XCTAssertTrue(ledger.canWrite(batchID: batchID))

        ledger.finishPrompt(batchID: batchID, confirmedMessages: nil)
        XCTAssertEqual(ledger.phase, .awaitingTerminal)
        XCTAssertNil(ledger.inFlight)
        XCTAssertNil(ledger.reserveBatch(batchID: UUID(), entries: [makeInstruction(text: "Next")], writeReceipt: .init()))
        XCTAssertEqual(ledger.predecessorProvenance, .unknown)
        XCTAssertTrue(ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in true }).isEmpty)
    }

    func testIdentityBasedDedupPreservesIdenticalDeliberateMessagesAndDropsRevokedManaged() {
        let ownership = makeOwnership()
        let sourceA = UUID()
        let sourceB = UUID()
        let ledger = AgentACPSteeringAttemptLedger(
            ownership: ownership,
            initiallyReady: true,
            initialProvenance: [.init(sourceID: sourceA, providerText: "continue")]
        )

        // Identical text with distinct sourceID must remain distinct.
        let retained = ledger.interruptedMessages(excluding: [sourceB], isManagedCurrent: { _, _ in true })
        XCTAssertEqual(retained.map(\.providerText), ["continue"])

        // Same sourceID is excluded.
        let excluded = ledger.interruptedMessages(excluding: [sourceA], isManagedCurrent: { _, _ in true })
        XCTAssertTrue(excluded.isEmpty)

        // Managed predecessor fails closed when isManagedCurrent returns false.
        let batchID = UUID()
        let receipt = ACPAgentSessionController.PromptWriteReceipt()
        let sink = AgentSessionLinkManagedSteerSink()
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let managedCtx = AgentTabSession.ACPSteeringManagedContext(
            sink: sink, attributedItemID: sourceB, endpoint: endpoint, attribution: nil
        )
        XCTAssertNotNil(ledger.reserveBatch(batchID: batchID, entries: [makeInstruction(userItemID: sourceB, text: "managed B", managed: managedCtx)], writeReceipt: receipt))
        ledger.recordConfirmedWrite(batchID: batchID, messages: [
            .init(sourceID: sourceB, providerText: "managed B", managed: managedCtx)
        ])

        XCTAssertEqual(
            ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in true }).map(\.providerText),
            ["managed B"]
        )
        XCTAssertTrue(
            ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in false }).isEmpty
        )
    }

    func testAtomicWriteAdmissionAndRecoveryAreMutuallyExclusive() {
        // Case 1: Recovery revokes receipt first -> controller write admission fails closed.
        let ownershipA = makeOwnership()
        let ledgerA = AgentACPSteeringAttemptLedger(ownership: ownershipA, initiallyReady: true)
        let receiptA = ACPAgentSessionController.PromptWriteReceipt()
        let entryA = makeInstruction(text: "Revoked before write")
        XCTAssertNotNil(ledgerA.reserveBatch(batchID: UUID(), entries: [entryA], writeReceipt: receiptA))

        let takenA = ledgerA.close(ownership: ownershipA, reason: "stop")
        XCTAssertEqual(takenA?.map(\.id), [entryA.id])
        XCTAssertTrue(receiptA.isRevokedBeforeWrite)
        XCTAssertFalse(receiptA.tryClaimWriteAdmission(), "Revoked receipt must fail closed before write")

        // Case 2: Controller claims write admission first -> recovery cannot reclaim batch as unwritten.
        let ownershipB = makeOwnership()
        let ledgerB = AgentACPSteeringAttemptLedger(ownership: ownershipB, initiallyReady: true)
        let receiptB = ACPAgentSessionController.PromptWriteReceipt()
        let entryB = makeInstruction(text: "Admitted before Stop")
        let admittedBatchID = UUID()
        XCTAssertNotNil(ledgerB.reserveBatch(batchID: admittedBatchID, entries: [entryB], writeReceipt: receiptB))

        XCTAssertTrue(receiptB.tryClaimWriteAdmission())
        XCTAssertFalse(receiptB.isRevokedBeforeWrite)
        XCTAssertFalse(receiptB.mayHaveBeenWritten, "Write admission is distinct from positive-byte write evidence")
        let takenB = ledgerB.close(ownership: ownershipB, reason: "stop")
        XCTAssertNil(takenB, "Once controller claims write admission, recovery must treat batch as non-reclaimable")
        ledgerB.finishPrompt(batchID: admittedBatchID, confirmedMessages: [.init(sourceID: entryB.id, providerText: entryB.providerText)])
        XCTAssertEqual(ledgerB.phase, .closed(reason: "stop"), "A late response cannot reopen a closed attempt")
        XCTAssertNil(ledgerB.inFlight)
    }
}
