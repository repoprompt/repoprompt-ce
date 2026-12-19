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
        let writeAfterMove = await restarted.replaceWorkingAgentCarrier(
            document: try fixture.document("second-child"), workspaceRevision: dirty.workingRevision + 1,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { true }
        )
        XCTAssertEqual(writeAfterMove.errorCode, .stateConflict)
        XCTAssertEqual(try Data(contentsOf: candidate.fileURL), changedOnDisk.documentBytes)
    }

    #if DEBUG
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
        try FileManager.default.removeItem(at: document.fileURL)
        try FileManager.default.createDirectory(at: document.fileURL, withIntermediateDirectories: false)
        let failed = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(failed.errorCode, .persistenceFailure)
        let failureTrace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(failureTrace.last?.transition, .saveFailed)
        XCTAssertEqual(failureTrace.last?.pendingSaveCount, 0)
        XCTAssertEqual(failureTrace.last?.revisions, dirty)
        XCTAssertFalse(failureTrace.contains { $0.transition == .dirtyCleared })
        try FileManager.default.removeItem(at: document.fileURL)
        let recovered = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(recovered.disposition, .applied)
        XCTAssertNil(recovered.after?.dirtyRevision)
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

    func testConcurrentWorkingCommitAfterSavedCommitNeverRegressesSavedRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let dirty = try await fixture.makeDirty(authority)
        XCTAssertEqual(dirty.workingRevision, 2)
        XCTAssertEqual(dirty.savedRevision, 1)

        // Pause `replaceWorkingDocument` after it reads `before` (working=2, saved=1) and right
        // before it enters `persistWorking`, then complete a saved commit at working=2 so disk
        // advances to savedRevision=2 before the working write acquires the workspace lock.
        let enteredWorking = Gate()
        let allowWorking = Gate()
        await authority.testSetBeforeWorkingPersistence { workspaceID in
            guard workspaceID == fixture.workspaceID else { return }
            await enteredWorking.release()
            await allowWorking.wait()
        }

        let childSessionID = UUID()
        let nextDocument = try fixture.document("working-after-save", addingAgentSession: childSessionID)
        let workingTask = Task {
            await authority.execute(DomainWorkspaceCommandEnvelope(
                operationID: UUID(),
                expectedWorkspaceRevision: dirty.workingRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appMCP(connectionID: nil),
                command: .replaceWorkingDocument(nextDocument)
            ))
        }
        await enteredWorking.wait()
        await authority.testSetBeforeWorkingPersistence(nil)

        let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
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

        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let reloadedSnapshot = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        let reloaded = try XCTUnwrap(reloadedSnapshot)
        XCTAssertEqual(reloaded.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
        XCTAssertEqual(reloaded.document.contentDigest, nextDocument.contentDigest)
    }

    func testLoadJournalReconcilesLaggedSavedRevisionFromSavedSidecar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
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
        let rawJournal = try Data(contentsOf: journalURL)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawJournal) as? [String: Any])
        var revisions = try XCTUnwrap(json["revisions"] as? [String: Any])
        revisions["savedRevision"] = 1
        json["revisions"] = revisions
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: journalURL, options: [.atomic])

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

    func authority() -> DomainWorkspaceContextAuthority {
        let configuration = DomainRuntimeConfiguration(
            mode: .app,
            profileIdentifier: "admission-diagnostics",
            storageDirectory: root,
            workspaceStorageDirectory: root.appendingPathComponent("Workspaces"),
            eventDirectory: root.appendingPathComponent("Events"),
            temporaryDirectory: root.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        )
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .app, createdAt: Date())
        return .init(identity: identity, persistence: .init(configuration: configuration, identity: identity), metrics: .disabled)
    }

    func command(_ command: DomainWorkspaceCommand) -> DomainWorkspaceCommandEnvelope {
        .init(operationID: UUID(), origin: .appPresentation(windowID: 1), command: command)
    }

    func document(_ name: String, addingAgentSession sessionID: UUID? = nil) throws -> DomainWorkspaceDocument {
        var tabs = [["id": contextID.uuidString, "name": "private-prompt"]]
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

    func makeDirty(_ authority: DomainWorkspaceContextAuthority) async throws -> DomainRevisionState {
        let created = try await authority.execute(command(.createWorkspace(document("saved-secret"))))
        XCTAssertEqual(created.disposition, .applied)
        let edited = try await authority.execute(command(.replaceWorkingDocument(document("working-secret"))))
        XCTAssertEqual(edited.disposition, .applied)
        return try XCTUnwrap(edited.after)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
