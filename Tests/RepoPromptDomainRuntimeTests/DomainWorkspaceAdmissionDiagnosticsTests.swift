import Darwin
import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainWorkspaceAdmissionDiagnosticsTests: XCTestCase {
    func testIntentionalWorkingEditIsRejectedThenNormalSaveClearsExactRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let created = try await authority.execute(fixture.command(.createWorkspace(fixture.document("saved-secret"))))
        let initial = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(initial.diagnostic.admissionState, .clean)
        let edit = try fixture.command(.replaceWorkingDocument(fixture.document("unsaved-secret")))
        let updated = await authority.execute(edit)
        let dirty = try XCTUnwrap(updated.after)
        XCTAssertEqual(dirty.workingRevision, try XCTUnwrap(created.after?.workingRevision) + 1)
        XCTAssertEqual(dirty.dirtyRevision, dirty.workingRevision)
        let rejected = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(rejected.diagnostic.transition, .admissionRejected)
        XCTAssertEqual(rejected.diagnostic.admissionState, .dirtyWithoutLiveSave)
        XCTAssertEqual(rejected.diagnostic.revisions, dirty)
        XCTAssertEqual(rejected.diagnostic.dirtyOrigin?.operationID, edit.operationID)
        XCTAssertEqual(rejected.diagnostic.dirtyOrigin?.revision, dirty.dirtyRevision)
        XCTAssertEqual(rejected.diagnostic.pendingSaveCount, 0)
        XCTAssertEqual(rejected.diagnostic.workingDiffersFromSaved, true)

        // A routing-only registration must not erase the dirty canonical evidence.
        _ = try await authority.registerReadDocument(fixture.document("routing-secret"))
        let overlayRejected = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(overlayRejected.snapshot?.document.contentDigest, updated.resultingDigest)
        XCTAssertEqual(overlayRejected.diagnostic.revisions, dirty)
        let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(saved.disposition, .applied)
        let accepted = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(accepted.diagnostic.transition, .admissionPassed)
        XCTAssertEqual(accepted.diagnostic.revisions, .init(workingRevision: dirty.workingRevision, savedRevision: dirty.workingRevision, dirtyRevision: nil))
        XCTAssertEqual(accepted.diagnostic.pendingSaveCount, 0)
        XCTAssertNil(accepted.diagnostic.dirtyOrigin)
        let trace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(trace.filter { $0.operation == .saveWorkspace }.map(\.transition), [.saveScheduled, .saveStarted, .saveCompleted])
        XCTAssertEqual(trace.first { $0.transition == .dirtyCleared }?.revisions, accepted.diagnostic.revisions)
        XCTAssertEqual(trace.first { $0.transition == .dirtyCleared }?.dirtyOrigin?.operationID, edit.operationID)
        XCTAssertTrue(zip(trace, trace.dropFirst()).allSatisfy { $0.sequence < $1.sequence && $0.uptimeNanoseconds <= $1.uptimeNanoseconds })
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(trace), encoding: .utf8))
        for secret in ["saved-secret", "unsaved-secret", "routing-secret", fixture.root.path, "private-prompt", "private-repository"] {
            XCTAssertFalse(json.contains(secret))
        }
    }

    func testAgentCarrierJournalCommitSurvivesRestartWithoutSavingPendingWorkspaceChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let store = DomainWorkspaceStore(authority: authority)
        let dirty = try await fixture.makeDirty(authority)
        let sessionID = UUID()
        let candidate = try fixture.document("working-secret", addingAgentSession: sessionID)
        let saved = try Data(contentsOf: candidate.fileURL)
        let refused = await store.replaceWorkingAgentCarrier(
            document: candidate, workspaceRevision: dirty.workingRevision,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { false }
        )
        XCTAssertEqual(refused.errorCode, .stateConflict)
        XCTAssertEqual(refused.diagnostic, "originating_context_revoked")
        let afterRefusal = await store.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(afterRefusal?.revisions, dirty)

        let accepted = await store.replaceWorkingAgentCarrier(
            document: candidate, workspaceRevision: dirty.workingRevision,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { true }
        )
        XCTAssertEqual(accepted.disposition, .applied)
        XCTAssertEqual(accepted.after?.savedRevision, dirty.savedRevision)
        XCTAssertEqual(accepted.after?.dirtyRevision, dirty.workingRevision + 1)
        XCTAssertEqual(try Data(contentsOf: candidate.fileURL), saved)
        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let recovered = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(recovered?.document.contentDigest, candidate.contentDigest)
        XCTAssertEqual(recovered?.revisions, accepted.after)
        XCTAssertEqual(recovered?.document.metadata.name, "working-secret")
        XCTAssertTrue(recovered?.document.metadata.agentIdentityClaims.contains { $0.activeAgentSessionID == sessionID } == true)

        let changedOnDisk = try fixture.document("external-workspace")
        try changedOnDisk.documentBytes.write(to: candidate.fileURL, options: [.atomic])
        let writeAfterMove = try await restarted.replaceWorkingAgentCarrier(
            document: fixture.document("second-child"), workspaceRevision: dirty.workingRevision + 1,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { true }
        )
        XCTAssertEqual(writeAfterMove.errorCode, .stateConflict)
        XCTAssertEqual(try Data(contentsOf: candidate.fileURL), changedOnDisk.documentBytes)
    }

    func testRecreatedWorkspaceWithTheSameWorkingRevisionRejectsAnOldToolSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let store = DomainWorkspaceStore(authority: authority)
        let id = fixture.workspaceID
        _ = try await authority.execute(fixture.command(.createWorkspace(fixture.document("original"))))
        _ = try await fixture.commitTool(store, name: "tool")
        let value = await store.agentToolWorkingRevision(id)
        let claim = try XCTUnwrap(value)
        let deleted = await authority.execute(fixture.command(.deleteWorkspace(workspaceID: id)))
        XCTAssertEqual(deleted.disposition, .applied)
        let replacement = try fixture.document("replacement")
        let created = await authority.execute(fixture.command(.createWorkspace(replacement)))
        XCTAssertEqual(created.disposition, .applied)
        let edit = try await authority.execute(fixture.command(.replaceWorkingDocument(fixture.document("unsaved-window"))))
        XCTAssertEqual(edit.after?.workingRevision, claim.workspace)
        XCTAssertNotNil(edit.after?.dirtyRevision)

        let stale = await fixture.saveClaim(store, claim: claim)
        XCTAssertEqual(stale.disposition, .conflict)
        XCTAssertEqual(stale.diagnostic, "catalog_revision_mismatch")
        let current = await store.canonicalWorkspaceSnapshot(id)
        XCTAssertEqual(current?.revisions, edit.after)
        XCTAssertEqual(try Data(contentsOf: replacement.fileURL), replacement.documentBytes)
    }

    func testToolClaimCannotCrossRecreationWhenAnotherWorkspaceRefreshedTheCatalog() async throws {
        try await checkRecreatedWorkspace(appendToolCommit: false)
    }

    func testToolCommitAfterRecreationCannotInheritOwnershipOfTheReplacementsEdit() async throws {
        try await checkRecreatedWorkspace(appendToolCommit: true)
    }

    private func checkRecreatedWorkspace(appendToolCommit: Bool) async throws {
        let first = try Fixture()
        defer { first.remove() }
        let other = Fixture(root: first.root)
        let authority = first.authority()
        let store = DomainWorkspaceStore(authority: authority)
        let id = first.workspaceID
        let baseline = try first.document("saved")
        let working = try first.document("tool")
        _ = await authority.execute(first.command(.createWorkspace(baseline)))
        _ = try await authority.execute(other.command(.createWorkspace(other.document("other"))))
        let original = try await first.commitTool(store, name: "tool")

        // Reuse even the original saved and working bytes, but the peer's edit is its own.
        let peer = first.authority()
        let deleted = await peer.execute(first.command(.deleteWorkspace(workspaceID: id)))
        XCTAssertEqual(deleted.disposition, .applied)
        let created = await peer.execute(first.command(.createWorkspace(baseline)))
        XCTAssertEqual(created.disposition, .applied)
        let edited = await peer.execute(first.command(.replaceWorkingDocument(working)))
        XCTAssertEqual(edited.after, original)
        let refreshed = try await authority.execute(other.command(.replaceWorkingDocument(other.document("new"))))
        XCTAssertEqual(refreshed.disposition, .applied)
        let value = await store.agentToolWorkingRevision(id)
        let claim = try XCTUnwrap(value)
        XCTAssertEqual(claim.catalog, created.catalogRevision)

        if appendToolCommit {
            _ = try await first.commitTool(store, name: "next")
            let inherited = await store.agentToolWorkingRevision(id)
            XCTAssertNil(inherited)
            XCTAssertEqual(try Data(contentsOf: baseline.fileURL), baseline.documentBytes)
            return
        }
        let rejected = await first.saveClaim(store, claim: claim)
        XCTAssertEqual(rejected.disposition, .conflict)
        XCTAssertEqual(rejected.diagnostic, "durable_save_revision_mismatch")
        let stale = await store.agentToolWorkingRevision(id)
        XCTAssertNil(stale)
        // A second caller may have captured the same claim before the first one failed.
        let overlapping = await first.saveClaim(store, claim: claim)
        XCTAssertEqual(overlapping.disposition, .conflict)
        XCTAssertEqual(overlapping.diagnostic, "agent_tool_receipt_mismatch")
        let current = await store.canonicalWorkspaceSnapshot(id)
        XCTAssertEqual(current?.revisions, original)
        XCTAssertEqual(try Data(contentsOf: baseline.fileURL), baseline.documentBytes)
    }

    func testUnrelatedCatalogConflictPreservesTheExactToolReceiptForNextSave() async throws {
        let first = try Fixture()
        defer { first.remove() }
        let other = Fixture(root: first.root)
        let authority = first.authority()
        let store = DomainWorkspaceStore(authority: authority)
        _ = try await authority.execute(first.command(.createWorkspace(first.document("saved"))))
        _ = try await first.commitTool(store, name: "tool")
        let value = await store.agentToolWorkingRevision(first.workspaceID)
        let claim = try XCTUnwrap(value)
        let peer = first.authority()
        let created = try await peer.execute(other.command(.createWorkspace(other.document("other"))))
        XCTAssertEqual(created.disposition, .applied)
        let rejected = await first.saveClaim(store, claim: claim)
        XCTAssertEqual(rejected.diagnostic, "catalog_revision_mismatch")
        let next = await store.agentToolWorkingRevision(first.workspaceID)
        let refreshed = try XCTUnwrap(next)
        XCTAssertEqual(refreshed.workspace, claim.workspace)
        XCTAssertEqual(refreshed.catalog, created.catalogRevision)
        let saved = await first.saveClaim(store, claim: refreshed)
        XCTAssertEqual(saved.disposition, .applied)
        let tool = try first.document("tool")
        XCTAssertEqual(try Data(contentsOf: tool.fileURL), tool.documentBytes)
    }

    func testAgentToolRevisionCoversOnlyAnUnbrokenRunOfToolCommits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let store = DomainWorkspaceStore(authority: authority)
        let id = fixture.workspaceID
        _ = try await authority.execute(fixture.command(.createWorkspace(fixture.document("saved"))))
        var claimed = await store.agentToolWorkingRevision(id)
        XCTAssertNil(claimed, "A clean workspace has nothing to save.")

        _ = try await fixture.commitTool(store, name: "read-1")
        let second = try await fixture.commitTool(store, name: "read-2")
        claimed = await store.agentToolWorkingRevision(id)
        XCTAssertEqual(claimed?.workspace, second.workingRevision)

        // A window edit on top ends the claim, and a later tool commit cannot restore it.
        _ = try await authority.execute(fixture.command(.replaceWorkingDocument(fixture.document("window-edit"))))
        claimed = await store.agentToolWorkingRevision(id)
        XCTAssertNil(claimed)
        _ = try await fixture.commitTool(store, name: "read-3")
        claimed = await store.agentToolWorkingRevision(id)
        XCTAssertNil(claimed, "This commit carries the window's unsaved edit.")

        // Saving that edit gives later tool commits a clean baseline again.
        let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: id)))
        XCTAssertNil(saved.after?.dirtyRevision)
        let next = try await fixture.commitTool(store, name: "read-4")
        claimed = await store.agentToolWorkingRevision(id)
        XCTAssertEqual(claimed?.workspace, next.workingRevision)

        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let reconstructed = await restarted.canonicalWorkspaceSnapshot(id)
        XCTAssertEqual(reconstructed?.revisions, next)
        claimed = await restarted.agentToolWorkingRevision(id)
        XCTAssertNil(claimed, "A relaunch cannot prove who wrote the journal.")
    }

    #if DEBUG
        func testToolSaveRejectsPeerRecreationAfterAdmissionUnderPersistenceLock() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let store = DomainWorkspaceStore(authority: authority)
            let id = fixture.workspaceID
            _ = try await authority.execute(fixture.command(.createWorkspace(fixture.document("original"))))
            _ = try await fixture.commitTool(store, name: "tool")
            let value = await store.agentToolWorkingRevision(id)
            let claim = try XCTUnwrap(value)

            let peer = fixture.authority()
            let replacement = try fixture.document("replacement")
            let working = try fixture.document("tool")
            // Both incarnations have the same dirty revision and working bytes.
            // Only the catalog generation distinguishes them at the locked write.
            await authority.testSetBeforeSavedPersistence { _ in
                let deleted = await peer.execute(fixture.command(.deleteWorkspace(workspaceID: id)))
                XCTAssertEqual(deleted.disposition, .applied)
                let created = await peer.execute(fixture.command(.createWorkspace(replacement)))
                XCTAssertEqual(created.disposition, .applied)
                let edited = await peer.execute(fixture.command(.replaceWorkingDocument(working)))
                XCTAssertEqual(edited.after?.workingRevision, claim.workspace)
                XCTAssertNotNil(edited.after?.dirtyRevision)
            }
            let outcome = await fixture.saveClaim(store, claim: claim)
            await authority.testSetBeforeSavedPersistence(nil)
            XCTAssertEqual(outcome.disposition, .conflict)
            XCTAssertEqual(outcome.diagnostic, "catalog_revision_mismatch")
            let current = await store.canonicalWorkspaceSnapshot(id)
            XCTAssertEqual(current?.document.contentDigest, working.contentDigest)
            XCTAssertNotNil(current?.revisions.dirtyRevision)
            XCTAssertEqual(try Data(contentsOf: replacement.fileURL), replacement.documentBytes)
        }

        /// The window's save lands while a tool commit is suspended, so only the tool's change is
        /// left unsaved even though the workspace was dirty when that commit began.
        func testAgentToolCommitOverlappingAWindowSaveIsClaimed() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let store = DomainWorkspaceStore(authority: authority)
            let dirty = try await fixture.makeDirty(authority)
            let entered = expectation(description: "tool commit captured its record")
            let gate = Gate()
            await authority.testSetBeforeWorkingPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let tool = Task { try await fixture.commitTool(store, name: "read") }
            await fulfillment(of: [entered], timeout: 5)
            let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
            XCTAssertNil(saved.after?.dirtyRevision)
            await gate.release()

            let committed = try await tool.value

            XCTAssertEqual(committed.savedRevision, dirty.workingRevision)
            let claimed = await store.agentToolWorkingRevision(fixture.workspaceID)
            XCTAssertEqual(claimed?.workspace, committed.workingRevision)
        }

        func testOverlappingWorkingCommitAndCASRefreshPreserveCancelledSaveEvidence() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            let initial = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            let workingEntered = expectation(description: "working mutation captured its record")
            let workingGate = Gate()
            await authority.testSetBeforeWorkingPersistence { _ in
                workingEntered.fulfill()
                await workingGate.wait()
            }
            let nextDocument = try fixture.document("next-working-secret")
            let working = Task { await authority.execute(fixture.command(.replaceWorkingDocument(nextDocument))) }
            await fulfillment(of: [workingEntered], timeout: 5)

            let saveEntered = expectation(description: "overlapping save reached persistence")
            let saveGate = Gate()
            await authority.testSetBeforeSavedPersistence { _ in
                saveEntered.fulfill()
                await saveGate.wait()
            }
            let saveCommand = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
            let save = Task { await authority.execute(saveCommand) }
            await fulfillment(of: [saveEntered], timeout: 5)
            save.cancel()
            await saveGate.release()
            let cancelled = await save.value
            XCTAssertEqual(cancelled.errorCode, .cancelled)
            let beforeResume = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            let terminal = try XCTUnwrap(beforeResume.diagnostic.lastSave)
            XCTAssertEqual(terminal.operationID, saveCommand.operationID)
            XCTAssertEqual(terminal.transition, .saveCancelled)
            XCTAssertEqual(terminal.attemptedRevision, dirty.workingRevision)
            XCTAssertEqual(terminal.error, .cancelled)

            await workingGate.release()
            let committed = await working.value
            XCTAssertEqual(committed.disposition, .applied)
            let afterResume = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(afterResume.diagnostic.revisions?.workingRevision, dirty.workingRevision + 1)
            XCTAssertEqual(afterResume.diagnostic.lastSave, terminal)
            XCTAssertEqual(afterResume.diagnostic.dirtyOrigin, initial.diagnostic.dirtyOrigin)
            XCTAssertEqual(afterResume.diagnostic.pendingSaveState, .none)
            XCTAssertEqual(afterResume.diagnostic.pendingSaveCount, 0)
            await authority.testSetBeforeWorkingPersistence(nil)
            await authority.testSetBeforeSavedPersistence(nil)

            // A second authority advances durable state. The original authority's failed
            // CAS reconstructs a new record, but must retain its newer local diagnostics.
            let competing = fixture.authority()
            let external = try await competing.execute(fixture.command(.replaceWorkingDocument(fixture.document("external-working-secret"))))
            XCTAssertEqual(external.disposition, .applied)
            let stale = try await authority.execute(.init(
                operationID: UUID(), expectedWorkspaceRevision: committed.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(fixture.document("stale-working-secret"))
            ))
            XCTAssertEqual(stale.errorCode, .stateConflict)
            let afterRefresh = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(afterRefresh.diagnostic.revisions, external.after)
            XCTAssertEqual(afterRefresh.diagnostic.lastSave, terminal)
            XCTAssertEqual(afterRefresh.diagnostic.dirtyOrigin, initial.diagnostic.dirtyOrigin)
            XCTAssertEqual(afterRefresh.diagnostic.admissionState, .dirtyWithoutLiveSave)
            let trace = await authority.transitionDiagnostics(fixture.workspaceID)
            XCTAssertEqual(trace.last { $0.transition == .reconstructed }?.lastSave, terminal)

            // A completed save followed by another edit is a different dirty lineage.
            // Retain factual save history, but do not attribute that new lineage to our edit.
            let externalSave = await competing.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
            XCTAssertEqual(externalSave.disposition, .applied)
            let nextLineage = try await competing.execute(fixture.command(.replaceWorkingDocument(fixture.document("new-lineage-secret"))))
            XCTAssertEqual(nextLineage.disposition, .applied)
            let nextConflict = try await authority.execute(.init(
                operationID: UUID(), expectedWorkspaceRevision: external.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(fixture.document("another-stale-secret"))
            ))
            XCTAssertEqual(nextConflict.errorCode, .stateConflict)
            let newLineage = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(newLineage.diagnostic.revisions, nextLineage.after)
            XCTAssertEqual(newLineage.diagnostic.lastSave, terminal)
            XCTAssertEqual(newLineage.diagnostic.dirtyOrigin?.operation, .reconstruction)
            XCTAssertEqual(newLineage.diagnostic.dirtyOrigin?.revision, nextLineage.after?.dirtyRevision)
            XCTAssertNil(newLineage.diagnostic.dirtyOrigin?.operationID)
        }

        func testInFlightCancellationRetainsDirtyStateAndRetryOwnsNewGeneration() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            let entered = expectation(description: "save reached persistence boundary")
            let gate = Gate()
            await authority.testSetBeforeSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            let inFlight = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(inFlight.diagnostic.admissionState, .dirtySaveInFlight)
            XCTAssertEqual(inFlight.diagnostic.pendingSaveCount, 1)
            XCTAssertEqual(inFlight.diagnostic.saveGeneration, 1)
            XCTAssertEqual(inFlight.diagnostic.pendingSaveState, .started)
            XCTAssertEqual(inFlight.diagnostic.revisions, dirty)
            save.cancel()
            await gate.release()
            let cancelled = await save.value
            XCTAssertEqual(cancelled.errorCode, .cancelled)
            let retained = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(retained.diagnostic.admissionState, .dirtyWithoutLiveSave)
            XCTAssertEqual(retained.diagnostic.revisions, dirty)
            XCTAssertEqual(retained.diagnostic.lastSave?.transition, .saveCancelled)
            XCTAssertEqual(retained.diagnostic.lastSave?.attemptedRevision, dirty.workingRevision)
            XCTAssertEqual(retained.diagnostic.lastSave?.error, .cancelled)
            XCTAssertEqual(retained.diagnostic.pendingSaveState, .none)
            let trace = await authority.transitionDiagnostics(fixture.workspaceID)
            XCTAssertEqual(trace.last { $0.operation == .saveWorkspace }?.transition, .saveCancelled)
            XCTAssertEqual(trace.last { $0.operation == .saveWorkspace }?.pendingSaveCount, 0)
            await authority.testSetBeforeSavedPersistence(nil)
            let retry = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
            XCTAssertEqual(retry.disposition, .applied)
            let final = await authority.transitionDiagnostics(fixture.workspaceID)
            XCTAssertEqual(final.last?.transition, .saveCompleted)
            XCTAssertEqual(final.last?.saveGeneration, 2)
            XCTAssertNil(final.last?.revisions?.dirtyRevision)
        }
    #endif

    func testFailedAndSupersededSavesDoNotClaimDirtyClear() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let dirty = try await fixture.makeDirty(authority)
        let stale = await authority.execute(.init(
            operationID: UUID(),
            expectedWorkspaceRevision: dirty.workingRevision - 1,
            origin: .appPresentation(windowID: 1),
            command: .saveWorkspaceDocument(workspaceID: fixture.workspaceID)
        ))
        XCTAssertEqual(stale.errorCode, .stateConflict)
        let staleTrace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(staleTrace.last?.transition, .saveSuperseded)
        XCTAssertFalse(staleTrace.contains { $0.transition == .saveStarted })
        // Force an actual document-write failure, without a timer or error-description fixture.
        let document = try fixture.document("working-secret")
        let original = try Data(contentsOf: document.fileURL)
        let failedSave = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
        try await fixture.failAfterSaveIntent(authority, failedSave, at: document.fileURL)
        let failureTrace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(failureTrace.last?.transition, .saveFailed)
        XCTAssertEqual(failureTrace.last?.pendingSaveCount, 0)
        XCTAssertEqual(failureTrace.last?.revisions, dirty)
        XCTAssertFalse(failureTrace.contains { $0.transition == .dirtyCleared })

        let unchanged = DomainWorkspaceCommandEnvelope(
            operationID: failedSave.operationID, origin: .appPresentation(windowID: 1),
            command: .replaceWorkingDocument(document)
        )
        let recorded = await authority.execute(unchanged)
        XCTAssertEqual(recorded.disposition, .unchanged)
        let restarted = fixture.authority()
        let replay = await restarted.execute(unchanged)
        XCTAssertEqual(replay.disposition, .deduplicated)
        let collision = await restarted.execute(failedSave)
        XCTAssertEqual(collision.errorCode, .operationIDCollision)
        XCTAssertEqual(try Data(contentsOf: document.fileURL), original)
        let recovered = await restarted.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(recovered.disposition, .applied)
        XCTAssertNil(recovered.after?.dirtyRevision)
    }

    func testFailedSaveIntentDoesNotBecomeAReceiptAfterAnotherWorkingEdit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let before = try await fixture.makeDirty(authority)
        let save = DomainWorkspaceCommandEnvelope(
            operationID: UUID(),
            expectedWorkspaceRevision: before.workingRevision,
            conflictRecoveryPolicy: .failClosed,
            origin: .appPresentation(windowID: 1),
            command: .saveWorkspaceDocument(workspaceID: fixture.workspaceID)
        )
        let next = try fixture.document("newer")
        let url = next.fileURL
        let original = try Data(contentsOf: url)
        try await fixture.failAfterSaveIntent(authority, save, at: url)

        let update = await authority.execute(fixture.command(.replaceWorkingDocument(next)))
        XCTAssertEqual(update.disposition, .applied)
        let retry = await fixture.authority().execute(save)
        XCTAssertEqual(retry.disposition, .conflict)
        XCTAssertEqual(retry.errorCode, .stateConflict)
        XCTAssertEqual(retry.workspace?.document.contentDigest, next.contentDigest)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testRestartReconstructsDirtyEvidenceAndRetentionIsGloballyBounded() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = fixture.authority()
        let dirty = try await fixture.makeDirty(writer)
        let restarted = fixture.authority()
        _ = await restarted.readySnapshot()
        let rejection = await restarted.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(rejection.diagnostic.revisions, dirty)
        XCTAssertEqual(rejection.diagnostic.dirtyOrigin?.operation, .reconstruction)
        XCTAssertNil(rejection.diagnostic.dirtyOrigin?.operationID, "Do not invent pre-restart provenance")
        XCTAssertEqual(rejection.diagnostic.admissionState, .dirtyWithoutLiveSave)
        let beforeRestart = await writer.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertNotEqual(rejection.diagnostic.runtimeID, beforeRestart.diagnostic.runtimeID)
        let reconstructed = await restarted.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(reconstructed.first?.transition, .reconstructed)
        for _ in 0 ..< DomainWorkspaceTransitionBuffer.capacity {
            _ = await restarted.agentAdmissionSnapshot(fixture.workspaceID)
        }
        let bounded = await restarted.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(bounded.count, DomainWorkspaceTransitionBuffer.capacity)
        XCTAssertEqual(bounded.last?.dirtyOrigin?.revision, dirty.dirtyRevision, "Eviction must not lose the live dirty origin")
        for _ in 0 ..< DomainWorkspaceTransitionBuffer.capacity {
            _ = await restarted.agentAdmissionSnapshot(UUID())
        }
        let evicted = await restarted.transitionDiagnostics(fixture.workspaceID)
        XCTAssertTrue(evicted.isEmpty, "Retention is global, not an unbounded map of workspace histories")
        let missing = await restarted.agentAdmissionSnapshot(UUID())
        XCTAssertEqual(missing.diagnostic.admissionState, .unavailable)
    }

    #if DEBUG
        func testBusyCatalogCacheCannotHoldUpPublicationOrHideANewerJournal() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let created = try await authority.execute(fixture.command(.createWorkspace(fixture.document("saved"))))
            XCTAssertEqual(created.disposition, .applied)
            let cache = fixture.runtimeRoot.appendingPathComponent("workspace-catalog-cache.json")
            let initial = try Data(contentsOf: cache)
            let lock = fixture.runtimeRoot.appendingPathComponent("locks/workspace-catalog-cache.lock")
            let fd = Darwin.open(lock.path, O_RDWR)
            guard fd >= 0 else { return XCTFail("Cache lock missing") }
            defer { Darwin.close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("Cache lock busy") }

            let candidate = try fixture.document("working", addingAgentSession: UUID())
            let bound = await authority.execute(fixture.command(.replaceWorkingDocument(candidate)))
            XCTAssertEqual(bound.disposition, .applied)
            let uncached = await fixture.authority().fastCatalogSummarySnapshot()
            XCTAssertEqual(uncached.entries.first?.name, "working")
            XCTAssertEqual(uncached.entries.first?.revisions, bound.after)
            let restored = await fixture.authority().readySnapshot()
            XCTAssertEqual(restored.workspaces.first?.document.contentDigest, candidate.contentDigest)
            XCTAssertEqual(try Data(contentsOf: cache), initial, "Neither reader may overwrite a busy cache")

            XCTAssertEqual(flock(fd, LOCK_UN), 0)
            let rebuilt = await fixture.authority().fastCatalogSummarySnapshot()
            XCTAssertEqual(rebuilt.entries.first?.revisions, bound.after)
            XCTAssertEqual(rebuilt.entries.first?.name, "working")
            XCTAssertNotEqual(try Data(contentsOf: cache), initial)
        }

        func testFirstSendRepairsOnlyAWorkspaceWithADurableCreateMarker() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let (authority, persistence) = fixture.authorityWithPersistence(guardPolicy: nil)
            let created = try await authority.execute(fixture.command(.createWorkspace(fixture.document("saved"))))
            XCTAssertEqual(created.disposition, .applied)

            // Simulate termination after the document and journal were written
            // but before the catalog registration was published.
            let catalog = fixture.runtimeRoot.appendingPathComponent("workspace-catalog.json")
            _ = try rewriteJSON(at: catalog) { $0["entries"] = [] }
            let sessionID = UUID()
            let candidate = try fixture.document("saved", addingAgentSession: sessionID)
            let result = await authority.execute(fixture.command(.replaceWorkingDocument(candidate)))
            XCTAssertEqual(result.disposition, .applied)
            XCTAssertEqual(result.catalogRevision, created.catalogRevision + 1)
            let repaired = try Data(contentsOf: catalog)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: repaired) as? [String: Any])
            let entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
            XCTAssertEqual(entries.compactMap { $0["workspaceID"] as? String }, [fixture.workspaceID.uuidString])

            let missing = try Fixture(root: fixture.root).document("missing")
            do {
                _ = try await persistence.repairRecoveredCreate(document: missing, now: Date())
                XCTFail("Missing workspace without a creation receipt must stay missing")
            } catch DomainPersistenceError.stateConflict {}
            XCTAssertEqual(try Data(contentsOf: catalog), repaired)
        }

        private func assertWriteQueued(_ persistence: DomainPersistenceCoordinator, workspaceID: UUID) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while persistence.queuedWorkspaceWritesForTesting(workspaceID) == 0, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertEqual(persistence.queuedWorkspaceWritesForTesting(workspaceID), 1)
        }

        func testFirstSendInAnotherWorkspaceCompletesWhileAutosaveIsWriting() async throws {
            try await checkUnrelatedFirstSend(editStartsFirst: false)
        }

        func testAutosaveOvertakingAnAdmittedEditCannotStallAnotherFirstSend() async throws {
            try await checkUnrelatedFirstSend(editStartsFirst: true)
        }

        private func checkUnrelatedFirstSend(editStartsFirst: Bool) async throws {
            let saving = expectation(description: "first workspace is saving")
            let release = DispatchSemaphore(value: 0)
            let first = try Fixture()
            defer { first.remove() }
            defer { release.signal() }
            let other = Fixture(root: first.root)
            let (authority, persistence) = first.authorityWithPersistence(guardPolicy: .init { replacement in
                guard replacement.location == .savedDocument, replacement.workspaceID == first.workspaceID else { return }
                saving.fulfill()
                guard release.wait(timeout: .now() + 30) == .success else { throw CocoaError(.fileWriteUnknown) }
            })
            _ = try await first.makeDirty(authority)
            let created = try await authority.execute(other.command(.createWorkspace(other.document("other"))))
            XCTAssertEqual(created.disposition, .applied)
            let local = try first.document("working-secret", addingAgentSession: UUID())
            let editGate = Gate()
            let edit: Task<DomainCommandOutcome, Never>
            if editStartsFirst {
                let reachedWrite = expectation(description: "edit about to acquire the physical write")
                await authority.testSetBeforeWorkingPersistence { id in
                    guard id == first.workspaceID else { return }
                    reachedWrite.fulfill()
                    await editGate.wait()
                }
                edit = Task { await authority.execute(first.command(.replaceWorkingDocument(local))) }
                await fulfillment(of: [reachedWrite], timeout: 5)
                await authority.testSetBeforeWorkingPersistence(nil)
            } else {
                edit = Task {
                    await editGate.wait()
                    return await authority.execute(first.command(.replaceWorkingDocument(local)))
                }
            }
            let save = Task { await authority.execute(first.command(.saveWorkspaceDocument(workspaceID: first.workspaceID))) }
            await fulfillment(of: [saving], timeout: 5)

            // Catalog membership must remain protected for the whole save.
            let lock = first.runtimeRoot.appendingPathComponent("locks/workspace-catalog.lock")
            let descriptor = Darwin.open(lock.path, O_RDWR)
            guard descriptor >= 0 else { return XCTFail("Missing workspace catalog lock") }
            let exclusive = flock(descriptor, LOCK_EX | LOCK_NB)
            let lockError = errno
            Darwin.close(descriptor)
            XCTAssertEqual(exclusive, -1)
            XCTAssertEqual(lockError, EWOULDBLOCK)

            // Queue an edit in the saving workspace first. Waiting for its disk turn
            // must not monopolize the in-memory catalog gate needed by the other send.
            await editGate.release()
            await assertWriteQueued(persistence, workspaceID: first.workspaceID)

            let sessionID = UUID()
            let draft = try other.document("other", addingAgentSession: sessionID)
            let sent = expectation(description: "unrelated first send committed before releasing the save")
            let send = Task {
                let result = await authority.execute(other.command(.replaceWorkingDocument(draft)))
                sent.fulfill()
                return result
            }
            await fulfillment(of: [sent], timeout: 5)
            release.signal()
            let bound = await send.value
            let saved = await save.value
            let edited = await edit.value
            XCTAssertEqual(edited.disposition, .applied)
            XCTAssertEqual(bound.disposition, .applied)
            XCTAssertEqual(saved.disposition, .applied)
            let reopened = await first.authority().readySnapshot()
            let firstRecord = try XCTUnwrap(reopened.workspaces.first { $0.document.workspaceID == first.workspaceID })
            let otherRecord = try XCTUnwrap(reopened.workspaces.first { $0.document.workspaceID == other.workspaceID })
            XCTAssertEqual(firstRecord.revisions, .init(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(firstRecord.document.contentDigest, local.contentDigest)
            XCTAssertEqual(otherRecord.document.metadata.contexts.last?.activeAgentSessionID, sessionID)
            XCTAssertEqual(otherRecord.revisions.dirtyRevision, 2)
        }

        func testQueuedMetadataEditRechecksItsCatalogRevisionAfterAnAutosave() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let saving = expectation(description: "autosave owns the workspace")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let (authority, persistence) = fixture.authorityWithPersistence(guardPolicy: .init { replacement in
                guard replacement.location == .savedDocument, replacement.workspaceID == fixture.workspaceID else { return }
                saving.fulfill()
                guard release.wait(timeout: .now() + 30) == .success else { throw CocoaError(.fileWriteUnknown) }
            })
            let dirty = try await fixture.makeDirty(authority)
            let initial = await authority.readySnapshot()
            let autosave = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [saving], timeout: 5)
            let metadata = DomainWorkspaceCommandEnvelope(
                operationID: UUID(), expectedCatalogRevision: initial.catalogRevision,
                expectedWorkspaceRevision: dirty.workingRevision, origin: .standalone,
                command: .updateWorkspaceMetadata(workspaceID: fixture.workspaceID, patch: .init(isHiddenInMenus: .set(true)))
            )
            let edit = Task { await authority.execute(metadata) }
            await assertWriteQueued(persistence, workspaceID: fixture.workspaceID)

            // This create owns the catalog gate before the autosave's disk slot is released.
            let other = Fixture(root: fixture.root)
            let create = try other.command(.createWorkspace(other.document("new")))
            let created = await authority.executeContextMutation(create) {
                release.signal()
                return true
            }
            let saved = await autosave.value
            let result = await edit.value
            XCTAssertEqual(saved.disposition, .applied)
            XCTAssertEqual(created.disposition, .applied)
            XCTAssertEqual(result.errorCode, .stateConflict)
            XCTAssertEqual(result.diagnostic, "catalog_revision_mismatch")
            let latest = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertEqual(latest?.document.metadata.isHiddenInMenus, false)
            XCTAssertEqual(latest?.revisions, saved.after)
        }

        func testFirstSendQueuesBehindPhysicalSaveAndCanWithdrawBeforeWriting() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let saving = expectation(description: "autosave holds the catalog and workspace locks")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let (authority, persistence) = fixture.authorityWithPersistence(guardPolicy: .init { replacement in
                guard replacement.location == .savedDocument else { return }
                saving.fulfill()
                guard release.wait(timeout: .now() + 30) == .success else { throw CocoaError(.fileWriteUnknown) }
            })
            let dirty = try await fixture.makeDirty(authority)
            let savingDocument = try fixture.document("working-secret")
            let save = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
            let autosave = Task { await authority.execute(save) }
            await fulfillment(of: [saving], timeout: 5)

            /// Observe admission while the real save is parked. No lock timeout or retry
            /// is needed to prove that the editor is waiting outside the file locks.
            func submit(_ sessionID: UUID) async throws -> Task<DomainCommandOutcome, Never> {
                let document = try fixture.document("working-secret", addingAgentSession: sessionID)
                let edit = DomainWorkspaceCommandEnvelope(
                    operationID: UUID(), expectedWorkspaceRevision: dirty.workingRevision,
                    conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
                    command: .replaceWorkingDocument(document)
                )
                let task = Task {
                    await authority.executeContextMutation(edit) {
                        // The source check must see the completed save, even if
                        // an older revision was on disk when this command queued.
                        (try? Data(contentsOf: savingDocument.fileURL)) == savingDocument.documentBytes
                    }
                }
                await assertWriteQueued(persistence, workspaceID: fixture.workspaceID)
                return task
            }

            let withdrawn = try await submit(UUID())
            withdrawn.cancel()
            let cancelled = await withdrawn.value
            XCTAssertEqual(cancelled.errorCode, .cancelled)
            XCTAssertEqual(persistence.queuedWorkspaceWritesForTesting(fixture.workspaceID), 0)

            let sessionID = UUID()
            let pending = try await submit(sessionID)
            release.signal()
            let saved = await autosave.value
            let bound = await pending.value
            XCTAssertEqual(saved.disposition, .applied)
            XCTAssertEqual(bound.disposition, .applied)
            let reopened = await fixture.authority().readySnapshot()
            let record = try XCTUnwrap(reopened.workspaces.first)
            XCTAssertEqual(record.document.metadata.contexts.count, 2)
            XCTAssertEqual(record.document.metadata.contexts.last?.activeAgentSessionID, sessionID)
            XCTAssertEqual(record.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
        }

        func testConcurrentWorkingCommitAfterSavedCommitNeverRegressesSavedRevision() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority, contextName: "first edit")
            XCTAssertEqual(dirty.workingRevision, 2)
            XCTAssertEqual(dirty.savedRevision, 1)

            // Pause `replaceWorkingDocument` after it reads `before` (working=2, saved=1) and right
            // before it enters `persistWorking`, then complete a saved commit at working=2 so disk
            // advances to savedRevision=2 before the working write acquires the workspace lock.
            let enteredWorking = expectation(description: "working commit captured dirty revisions")
            let allowWorking = Gate()
            await authority.testSetBeforeWorkingPersistence { workspaceID in
                guard workspaceID == fixture.workspaceID else { return }
                enteredWorking.fulfill()
                await allowWorking.wait()
            }

            let childSessionID = UUID()
            let nextDocument = try fixture.document("working-after-save", contextName: "first edit", addingAgentSession: childSessionID)
            let edit = DomainWorkspaceCommandEnvelope(
                operationID: UUID(),
                expectedWorkspaceRevision: dirty.workingRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appMCP(connectionID: nil),
                command: .replaceWorkingDocument(nextDocument)
            )
            let workingTask = Task { await authority.execute(edit) }
            await fulfillment(of: [enteredWorking], timeout: 5)
            await authority.testSetBeforeWorkingPersistence(nil)

            let save = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
            let saved = await authority.execute(save)
            XCTAssertEqual(saved.disposition, .applied)
            XCTAssertEqual(saved.after, DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil))

            await allowWorking.release()
            let workingOutcome = await workingTask.value
            XCTAssertEqual(workingOutcome.disposition, .applied)
            XCTAssertEqual(
                workingOutcome.after,
                DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3),
                "Concurrent working commit must preserve the savedRevision committed before it acquired the file lock"
            )

            let liveSnapshot = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let live = try XCTUnwrap(liveSnapshot)
            XCTAssertEqual(live.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(live.document.contentDigest, nextDocument.contentDigest)

            let savedBytes = try Data(contentsOf: nextDocument.fileURL)
            let restarted = fixture.authority()
            let replayedSave = await restarted.execute(save)
            XCTAssertEqual(replayedSave.disposition, .deduplicated)
            XCTAssertEqual(replayedSave.after, saved.after)
            XCTAssertEqual(replayedSave.resultingDigest, saved.resultingDigest)
            XCTAssertEqual(try Data(contentsOf: nextDocument.fileURL), savedBytes)
            let replayedEdit = await restarted.execute(edit)
            XCTAssertEqual(replayedEdit.disposition, .deduplicated)
            XCTAssertEqual(replayedEdit.after, workingOutcome.after)
            let reloadedSnapshot = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let reloaded = try XCTUnwrap(reloadedSnapshot)
            XCTAssertEqual(reloaded.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(reloaded.document.contentDigest, nextDocument.contentDigest)
            let unchanged = reloaded.contexts.first { $0.metadata.identity.contextID == fixture.contextID }
            XCTAssertEqual(unchanged?.revisions, DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil))
        }

        func testWorkingEditOvertakingSaveIsNeverReplacedByCapturedBytes() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let edit = try fixture.document("newer", contextName: "keep me")
            let original = try Data(contentsOf: edit.fileURL)
            let entered = expectation(description: "save captured original working document")
            let gate = Gate()
            await authority.testSetBeforeSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            await authority.testSetBeforeSavedPersistence(nil)
            let newer = await authority.execute(fixture.command(.replaceWorkingDocument(edit)))
            await gate.release()
            let result = await save.value
            XCTAssertEqual(newer.disposition, .applied)
            XCTAssertEqual(result.errorCode, .stateConflict)
            XCTAssertEqual(result.diagnostic, "durable_save_revision_mismatch")
            XCTAssertEqual(result.workspace?.document.contentDigest, edit.contentDigest)
            XCTAssertEqual(try Data(contentsOf: edit.fileURL), original)
            let restarted = await fixture.authority().readySnapshot()
            XCTAssertEqual(restarted.workspaces.first?.document.contentDigest, edit.contentDigest)
            XCTAssertEqual(restarted.workspaces.first?.revisions, newer.after)
        }

        func testExternalSaveRecoveryDoesNotReplayOverAnInterveningLocalEdit() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let external = try fixture.document("external")
            let newer = try fixture.document("local", contextName: "unsaved")
            try external.documentBytes.write(to: external.fileURL, options: [.atomic])
            let entered = expectation(description: "save about to reconcile the external change")
            let gate = Gate()
            await authority.testSetBeforeExternalReconciliation { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            let edit = await authority.execute(fixture.command(.replaceWorkingDocument(newer)))
            await gate.release()
            let result = await save.value
            XCTAssertEqual(edit.disposition, .applied)
            XCTAssertEqual(result.errorCode, .stateConflict)
            XCTAssertEqual(result.workspace?.document.contentDigest, newer.contentDigest)
            XCTAssertEqual(result.workspace?.revisions, edit.after)
            XCTAssertEqual(try Data(contentsOf: external.fileURL), external.documentBytes)
        }

        func testLateSaveReceiptDescribesSavedBytesButPublishesCurrentDirtySnapshot() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority, contextName: "saved")
            let edit = try fixture.document("newer", contextName: "dirty")
            let captured = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let entered = expectation(description: "save reached disk")
            let gate = Gate()
            await authority.testSetAfterSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
            let task = Task { await authority.execute(save) }
            await fulfillment(of: [entered], timeout: 5)
            let newer = await authority.execute(fixture.command(.replaceWorkingDocument(edit)))
            await gate.release()
            let result = await task.value
            XCTAssertEqual(newer.disposition, .applied)
            XCTAssertEqual(result.disposition, .applied)
            XCTAssertEqual(result.resultingDigest, captured?.document.contentDigest)
            XCTAssertEqual(result.after, DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil))
            let live = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertEqual(result.workspace, live)
            XCTAssertEqual(live?.document.contentDigest, edit.contentDigest)
            XCTAssertEqual(live?.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(live?.contexts.first?.revisions, live?.revisions)
            let replay = await fixture.authority().execute(save)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.after, result.after)
            XCTAssertEqual(replay.resultingDigest, result.resultingDigest)
        }

        func testUnpublishedSavedReceiptPreventsDuplicateWritesAndOperationIDReuse() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let next = try fixture.document("competing")
            let entered = expectation(description: "receipt durable before actor publication")
            let gate = Gate()
            await authority.testSetAfterSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let command = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
            let save = Task { await authority.execute(command) }
            await fulfillment(of: [entered], timeout: 5)
            await authority.testSetAfterSavedPersistence(nil)
            let duplicate = await authority.execute(command)
            let different = await authority.execute(.init(
                operationID: command.operationID,
                origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(next)
            ))
            await gate.release()
            let completed = await save.value
            XCTAssertEqual(completed.disposition, .applied)
            XCTAssertEqual(duplicate.disposition, .deduplicated)
            XCTAssertEqual(duplicate.after, completed.after)
            XCTAssertEqual(different.errorCode, .operationIDCollision)
            let after = await fixture.authority().readySnapshot()
            XCTAssertEqual(after.workspaces.first?.document.contentDigest, completed.resultingDigest)
            XCTAssertEqual(after.workspaces.first?.revisions, completed.after)
        }

        func testLateSaveCompletionDoesNotResurrectDeletedWorkspace() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let entered = expectation(description: "saved document committed before deletion")
            let gate = Gate()
            await authority.testSetAfterSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            let deleted = await authority.execute(fixture.command(.deleteWorkspace(workspaceID: fixture.workspaceID)))
            await gate.release()
            let result = await save.value
            XCTAssertEqual(deleted.disposition, .applied)
            XCTAssertEqual(result.disposition, .applied)
            XCTAssertNil(result.workspace)
            let live = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertNil(live)
            let restarted = await fixture.authority().readySnapshot()
            XCTAssertTrue(restarted.workspaces.isEmpty)
        }
    #endif

    func testLoadJournalReconcilesLaggedSavedRevisionFromSavedSidecar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (_, childDoc) = try await makeLaggedJournal(fixture)
        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let healedSnapshot = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        let healed = try XCTUnwrap(healedSnapshot)
        XCTAssertEqual(
            healed.revisions,
            DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3),
            "Loading a lagged journal must reconcile savedRevision from the matching saved-revision sidecar"
        )
        XCTAssertEqual(healed.document.contentDigest, childDoc.contentDigest)
    }

    func testRestoringOnlyTheMissingWorkingPayloadHealsADegradedWorkspace() async throws {
        try await verifyWorkingPayloadRecovery(removeSavedDocument: false)
    }

    func testRestoringOnlyTheWorkingPayloadRecoversAnUnavailableWorkspace() async throws {
        try await verifyWorkingPayloadRecovery(removeSavedDocument: true)
    }

    private func verifyWorkingPayloadRecovery(removeSavedDocument: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = fixture.authority()
        let revisions = try await fixture.makeDirty(writer)
        let before = await writer.canonicalWorkspaceSnapshot(fixture.workspaceID)
        let digest = try XCTUnwrap(before?.document.contentDigest)
        let path = try DomainWorkingDocumentStore.relativePath(workspaceID: fixture.workspaceID, digest: digest)
        let payload = fixture.runtimeRoot.appendingPathComponent(path)
        let held = fixture.root.appendingPathComponent("held-payload")
        try FileManager.default.moveItem(at: payload, to: held)

        let savedURL = try XCTUnwrap(before?.document.fileURL)
        if removeSavedDocument { try FileManager.default.removeItem(at: savedURL) }
        let restarted = fixture.authority()
        let degraded = await restarted.readySnapshot()
        if removeSavedDocument {
            XCTAssertTrue(degraded.workspaces.isEmpty)
            XCTAssertEqual(degraded.unavailableWorkspaceIDs, [fixture.workspaceID])
        } else {
            XCTAssertEqual(degraded.workspaces.first?.health, .degradedReadOnly(reason: "working_document_decode_failed"))
        }
        _ = await restarted.reloadExternalChanges()

        // Neither the saved workspace nor its journal changes when the missing bytes return.
        try FileManager.default.moveItem(at: held, to: payload)
        _ = await restarted.reloadExternalChanges()
        let current = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        let recovered = try XCTUnwrap(current)
        XCTAssertEqual(recovered.health, .writable)
        XCTAssertEqual(recovered.document.contentDigest, digest)
        XCTAssertEqual(recovered.revisions, revisions)
        XCTAssertEqual(FileManager.default.fileExists(atPath: savedURL.path), !removeSavedDocument)
    }

    func testLaggedJournalWithNewerSchemaStaysReadOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (url, childDoc) = try await makeLaggedJournal(fixture)
        let newBytes = try rewriteJSON(at: url) {
            $0["version"] = DomainWorkingJournal.schemaVersion + 1
            $0["futureField"] = "must survive"
        }

        let restarted = fixture.authority()
        let state = await restarted.readySnapshot()
        XCTAssertEqual(state.workspaces.first?.health, .degradedReadOnly(reason: "future_working_journal"))
        let result = await restarted.execute(fixture.command(.replaceWorkingDocument(childDoc)))
        XCTAssertEqual(result.disposition, .readOnly)
        XCTAssertEqual(try Data(contentsOf: url), newBytes)
    }

    func testLaggedJournalIgnoresSavedRevisionForAnotherWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (url, dirty) = try await makeLaggedJournal(fixture)
        let sidecar = url.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("revisions").appendingPathComponent(url.lastPathComponent)
        _ = try rewriteJSON(at: sidecar) { $0["workspaceID"] = UUID().uuidString }
        let state = await fixture.authority().readySnapshot()
        XCTAssertEqual(state.workspaces.first?.document.contentDigest, dirty.contentDigest)
        XCTAssertEqual(state.workspaces.first?.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 1, dirtyRevision: 3))
    }

    private func rewriteJSON(at url: URL, change: (inout [String: Any]) throws -> Void) throws -> Data {
        let bytes = try Data(contentsOf: url)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        try change(&json)
        let updated = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        try updated.write(to: url, options: [.atomic])
        return updated
    }

    private func makeLaggedJournal(_ fixture: Fixture) async throws -> (URL, DomainWorkspaceDocument) {
        let authority = fixture.authority()
        let dirty = try await fixture.makeDirty(authority)
        let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(saved.disposition, .applied)
        XCTAssertEqual(saved.after?.savedRevision, dirty.workingRevision)

        let childDoc = try fixture.document("dirty-after-save", addingAgentSession: UUID())
        let updated = await authority.execute(fixture.command(.replaceWorkingDocument(childDoc)))
        XCTAssertEqual(updated.disposition, .applied)
        XCTAssertEqual(updated.after, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))

        // Simulate an already-regressed working journal on disk (savedRevision=1 < sidecar savedRevision=2
        // while savedDigest matches the saved sidecar), preserving the dirty working document.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: fixture.root, includingPropertiesForKeys: nil))
        let journalURL = try XCTUnwrap(enumerator.compactMap { $0 as? URL }.first {
            $0.lastPathComponent == "\(fixture.workspaceID.uuidString).json"
                && $0.deletingLastPathComponent().lastPathComponent == "working-journals"
        })
        _ = try rewriteJSON(at: journalURL) { json in
            var revisions = try XCTUnwrap(json["revisions"] as? [String: Any])
            revisions["savedRevision"] = 1
            json["revisions"] = revisions
        }
        return (journalURL, childDoc)
    }
}

private actor Gate {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private struct Fixture {
    let root: URL
    let workspaceID = UUID()
    let contextID = UUID()
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AdmissionDiagnostics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    init(root: URL) {
        self.root = root
    }

    var runtimeRoot: URL {
        root.appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: "admission-diagnostics"))
    }

    func authority() -> DomainWorkspaceContextAuthority {
        authorityWithPersistence(guardPolicy: nil).0
    }

    func authorityWithPersistence(
        guardPolicy: DomainDurableReplacementGuard?
    ) -> (DomainWorkspaceContextAuthority, DomainPersistenceCoordinator) {
        let configuration = DomainRuntimeConfiguration(
            mode: .app,
            profileIdentifier: "admission-diagnostics",
            storageDirectory: root,
            workspaceStorageDirectory: root.appendingPathComponent("Workspaces"),
            eventDirectory: root.appendingPathComponent("Events"),
            temporaryDirectory: root.appendingPathComponent("tmp"),
            externalReloadInterval: nil,
            durableReplacementGuard: guardPolicy
        )
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .app, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(configuration: configuration, identity: identity)
        return (.init(identity: identity, persistence: persistence, metrics: .disabled), persistence)
    }

    func command(_ command: DomainWorkspaceCommand) -> DomainWorkspaceCommandEnvelope {
        .init(operationID: UUID(), origin: .appPresentation(windowID: 1), command: command)
    }

    func document(_ name: String, contextName: String = "private-prompt", addingAgentSession sessionID: UUID? = nil) throws -> DomainWorkspaceDocument {
        var tabs = [["id": contextID.uuidString, "name": contextName]]
        if let sessionID {
            tabs.append(["id": UUID().uuidString, "name": "child-carrier", "activeAgentSessionID": sessionID.uuidString])
        }
        let object: [String: Any] = [
            "id": workspaceID.uuidString,
            "name": name,
            "schemaVersion": 1,
            "repoPaths": ["/private-repository"],
            "isSystemWorkspace": false,
            "composeTabs": tabs,
            "activeComposeTabID": contextID.uuidString
        ]
        return try .decode(
            documentBytes: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            fileURL: root.appendingPathComponent("Workspaces/\(workspaceID.uuidString)/workspace.json")
        )
    }

    func failAfterSaveIntent(
        _ authority: DomainWorkspaceContextAuthority,
        _ save: DomainWorkspaceCommandEnvelope,
        at fileURL: URL
    ) async throws {
        // Keep the canonical bytes readable for conflict checks. Only the document
        // directory is read-only, so the pending journal can land before the document write fails.
        let directory = fileURL.deletingLastPathComponent().path
        XCTAssertEqual(chmod(directory, 0o500), 0)
        defer { XCTAssertEqual(chmod(directory, 0o700), 0) }
        let failed = await authority.execute(save)
        XCTAssertEqual(failed.errorCode, .persistenceFailure, failed.diagnostic ?? "")
        let url = runtimeRoot.appendingPathComponent("working-journals/\(workspaceID.uuidString).json")
        let journal = try JSONDecoder().decode(DomainWorkingJournal.self, from: Data(contentsOf: url))
        XCTAssertEqual(journal.pendingSave?.operationID, save.operationID)
    }

    func makeDirty(_ authority: DomainWorkspaceContextAuthority, contextName: String = "private-prompt") async throws -> DomainRevisionState {
        let created = try await authority.execute(command(.createWorkspace(document("saved-secret"))))
        XCTAssertEqual(created.disposition, .applied)
        let edited = try await authority.execute(command(.replaceWorkingDocument(document("working-secret", contextName: contextName))))
        XCTAssertEqual(edited.disposition, .applied)
        return try XCTUnwrap(edited.after)
    }

    func saveClaim(_ store: DomainWorkspaceStore, claim: (workspace: UInt64, catalog: UInt64, operationID: UUID)) async -> DomainCommandOutcome {
        await store.execute(.init(
            operationID: UUID(), expectedCatalogRevision: claim.catalog, expectedWorkspaceRevision: claim.workspace,
            expectedAgentToolOperationID: claim.operationID,
            conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
            command: .saveWorkspaceDocument(workspaceID: workspaceID)
        ))
    }

    func commitTool(_ store: DomainWorkspaceStore, name: String) async throws -> DomainRevisionState {
        let current = await store.canonicalWorkspaceSnapshot(workspaceID)
        let outcome = try await store.replaceWorkingAgentCarrier(
            document: document(name), workspaceRevision: XCTUnwrap(current).revisions.workingRevision,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { true }
        )
        XCTAssertEqual(outcome.disposition, .applied, outcome.diagnostic ?? "")
        return try XCTUnwrap(outcome.after)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
