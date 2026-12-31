import AppKit
import Combine
import Foundation
import MCP
import Observation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
import XCTest

#if DEBUG
    @MainActor
    extension NewWindowInitialSelectionTests {
        func testChooserPresentationPublishesOnlyAcceptedAuthorityRows() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                var emitted: [WorkspaceChooserPresentation] = []
                let token = manager.events.workspaceChooserPresentationChanges.sink { emitted.append($0) }
                defer { token.cancel() }
                XCTAssertEqual(emitted, [.loading], "Constructor-loaded legacy rows are not accepted membership")
                XCTAssertTrue(manager.workspacesForMenu().isEmpty)
                f.project(manager, Fixture.standardSeeds)
                XCTAssertEqual(emitted.last, .loading, "Direct low-level reconciliation cannot promote the chooser")

                let base = await f.runtime.workspaceStore.snapshot()
                /// Real changes emit one coherent value; equivalent retained warnings only refresh witnesses.
                @MainActor func accept(
                    _ snapshot: DomainWorkspaceCatalogSnapshot, expectPublication: Bool = true, line: UInt = #line
                ) throws -> (DomainCatalogApplicationReceipt, WorkspaceChooserCatalog, WorkspaceChooserRefresh) {
                    let start = emitted.count
                    let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt, line: line)
                    let transition = emitted[start...]
                    let final: WorkspaceChooserPresentation
                    if expectPublication {
                        final = try XCTUnwrap(transition.last, "changed accepted catalog must publish", line: line)
                        XCTAssertTrue(transition.allSatisfy { $0 == final }, "no intermediate chooser value", line: line)
                    } else {
                        XCTAssertTrue(transition.isEmpty, "equivalent retained warning must not republish UI", line: line)
                        final = manager.workspaceChooserPresentation
                    }
                    guard case let .ready(catalog, refresh) = final else {
                        XCTFail("accepted catalog publishes ready rows, got \(final)", line: line)
                        throw Fixture.Failure.seedMismatch("not ready")
                    }
                    return (receipt, catalog, refresh)
                }
                func stamp(_ receipt: DomainCatalogApplicationReceipt, complete: Bool) -> WorkspaceChooserCatalog.Source {
                    .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: complete
                    ))
                }

                // Initial incomplete: available authority rows, stamped incomplete with a warning.
                let missingRequested = f.catalog(
                    base,
                    sequence: 10,
                    catalogRevision: 10,
                    dropping: [Fixture.requestedID],
                    unavailable: [Fixture.requestedID]
                )
                let (r10, c10, refresh10) = try accept(missingRequested)
                XCTAssertEqual(c10.source, stamp(r10, complete: false))
                XCTAssertEqual(Set(c10.workspaces.map(\.id)), [Fixture.defaultID, Fixture.aardvarkID])
                XCTAssertEqual(refresh10, try .failed(XCTUnwrap(r10.completeness.failure)))
                // A later incomplete receipt before any complete baseline replaces the available subset.
                let missingTwo = f.catalog(
                    base,
                    sequence: 11,
                    catalogRevision: 11,
                    dropping: [Fixture.requestedID, Fixture.aardvarkID],
                    unavailable: [Fixture.requestedID, Fixture.aardvarkID]
                )
                let (r11, c11, refresh11) = try accept(missingTwo)
                XCTAssertEqual(c11.workspaces.map(\.id), [Fixture.defaultID])
                XCTAssertEqual(c11.source, stamp(r11, complete: false))
                XCTAssertEqual(refresh11, try .failed(XCTUnwrap(r11.completeness.failure)))

                // First complete baseline: final reconciled rows, current.
                let (r12, c12, refresh12) = try accept(f.catalog(base, sequence: 12, catalogRevision: 12))
                XCTAssertEqual(c12.source, stamp(r12, complete: true))
                XCTAssertEqual(c12.workspaces, manager.workspaces)
                XCTAssertEqual(Set(c12.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertEqual(refresh12, .current)
                let readyComplete = emitted.last
                let rejectedStart = emitted.count
                XCTAssertNil(try manager.applyDomainWorkspaceCatalog(
                    missingTwo, projection: .full(f.decoded(missingTwo)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(emitted.count, rejectedStart, "A rejection publishes nothing")
                XCTAssertEqual(manager.workspaceChooserPresentation, readyComplete)

                // Later incompleteness retains the last complete list (and stamp) with a warning.
                let missingAardvark = f.catalog(
                    base,
                    sequence: 13,
                    catalogRevision: 13,
                    dropping: [Fixture.aardvarkID],
                    unavailable: [Fixture.aardvarkID]
                )
                let (r13, c13, refresh13) = try accept(missingAardvark)
                XCTAssertEqual(c13.workspaces, c12.workspaces, "retain known members for recovery")
                XCTAssertEqual(c13.source, c12.source)
                XCTAssertFalse(c13.selectableWorkspaces.contains { $0.id == Fixture.aardvarkID })
                XCTAssertTrue(manager.workspaces.contains { $0.id == Fixture.aardvarkID }, "unknown decode is not removal")
                let failure13 = try XCTUnwrap(r13.completeness.failure)
                XCTAssertEqual(refresh13, .failed(failure13))
                let (r14, _, refresh14) = try accept(f.catalog(
                    base,
                    sequence: 14,
                    catalogRevision: 14,
                    dropping: [Fixture.aardvarkID],
                    unavailable: [Fixture.aardvarkID]
                ), expectPublication: false)
                XCTAssertGreaterThan(try XCTUnwrap(r14.completeness.failure).reportVersion, failure13.reportVersion)
                let actualChooser = f.makeChooserRecorder(manager: manager)
                XCTAssertEqual(try actualChooser.consume(.compact(maxRecent: 5)).failure, r14.completeness.failure)
                XCTAssertEqual(r14.completeness.failure?.id, failure13.id, "an equivalent failure keeps its identity")
                XCTAssertEqual(refresh14, try .failed(XCTUnwrap(r14.completeness.failure)))

                // A local edit while retained updates only the touched row; untouched retained rows stay.
                let defaultIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.defaultID })
                manager.workspaces[defaultIndex].currentPromptText = "local edit"
                guard case let .ready(edited, editedRefresh) = manager.workspaceChooserPresentation else {
                    return XCTFail("local edit must keep the ready chooser")
                }
                XCTAssertEqual(edited.source, c12.source)
                XCTAssertEqual(Set(edited.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertEqual(edited.workspaces.first { $0.id == Fixture.defaultID }?.currentPromptText, "local edit")
                XCTAssertEqual(editedRefresh, refresh14)

                let (r15, c15, refresh15) = try accept(f.catalog(base, sequence: 15, catalogRevision: 15))
                XCTAssertEqual(c15.source, stamp(r15, complete: true))
                XCTAssertEqual(c15.workspaces, manager.workspaces)
                XCTAssertEqual(refresh15, .current)
            }
        }

        func testBridgeCheckpointCarriesAcceptedIncompleteReceipt() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                var emitted: [WorkspaceChooserPresentation] = []
                let token = manager.events.workspaceChooserPresentationChanges.sink { emitted.append($0) }
                defer { token.cancel() }
                let checkpoint = try await f.awaitCatalogProjection(window)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                XCTAssertEqual(receipt.kind, .full, "The first application is a full reconciliation")
                XCTAssertEqual(receipt.completeness.failure?.kind, .unavailableMembers([Fixture.requestedID]))
                XCTAssertEqual(receipt.reconciliationGeneration, manager.domainCatalogReconciliationGeneration)
                guard case let .ready(catalog, refresh) = manager.workspaceChooserPresentation else {
                    return XCTFail("accepted incomplete rows are usable: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), [Fixture.defaultID, Fixture.aardvarkID])
                XCTAssertEqual(catalog.source, .authority(.init(
                    publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                    reconciliationGeneration: receipt.reconciliationGeneration, isComplete: false
                )))
                XCTAssertEqual(refresh, try .failed(XCTUnwrap(receipt.completeness.failure)))
                XCTAssertEqual(emitted.first, .loading)
                let certifiedComplete = emitted.contains { value in
                    guard case let .ready(catalog, _) = value, case let .authority(stamp) = catalog.source else { return false }
                    return stamp.isComplete
                }
                XCTAssertFalse(certifiedComplete, "An incomplete catalog is never certified complete")
            }
        }

        func testCatalogBaselineCatchUpAcceptsSelfEchoWithoutRecertifyingMembership() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let baseline = try await f.awaitCatalogProjection(window)
                var edited = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                edited.currentPromptText = "Owned edit after the accepted catalog"
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == edited.id })
                manager.workspaces[index] = edited
                _ = try await manager.saveWorkspaceToFileAsync(edited)

                let caughtUp = try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(caughtUp.application, .selfEchoBaseline)
                XCTAssertNil(caughtUp.catalogReceipt, "An owned echo is not a catalog certification")
                XCTAssertGreaterThan(caughtUp.publicationSequence, baseline.publicationSequence)
                XCTAssertEqual(f.projectionState(for: window).catalogCheckpoint, baseline)
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.catalogReceipt?.reconciliationGeneration)
            }
        }

        func testBridgeStaleCatalogRejectionAdvancesNoCacheOrCheckpoint() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                // Startup may have advanced the current checkpoint with an owned self-echo.
                // Require current catch-up AND the accepted catalog baseline, not a new catalog
                // receipt through the echo's sequence. No new membership has been published yet.
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let initialCheckpoint = try XCTUnwrap(f.projectionState(for: window).catalogCheckpoint)
                let initial = try XCTUnwrap(initialCheckpoint.catalogReceipt)
                XCTAssertEqual(initial.completeness, .complete)
                let events = f.recordProjectionEvents(window)
                let before = await f.runtime.workspaceStore.snapshot()
                let system = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == Fixture.defaultID })
                // A command outcome taught this manager a catalog baseline newer than the next publication.
                manager.applyDomainAuthorityBaseline(
                    workspaceID: Fixture.defaultID, revisions: system.revisions, digest: system.document.contentDigest,
                    health: system.health, catalogRevision: before.catalogRevision + 2
                )
                let stale = try await f.commitWorkspace(named: "Stale C", window: window, awaitProjection: false)
                let afterStale = await f.runtime.workspaceStore.snapshot()
                guard afterStale.catalogRevision == before.catalogRevision + 1 else {
                    throw Fixture.Failure.seedMismatch("create must advance the catalog revision by one")
                }
                try await f.wait(events.resolution(through: afterStale.publicationSequence))
                XCTAssertTrue(
                    events.catalogCheckpoints.isEmpty,
                    "A rejected application must not emit a checkpoint: \(events.events)"
                )
                XCTAssertTrue(try events.events.contains(.rejected(
                    runID: XCTUnwrap(f.projectionState(for: window).runID),
                    publicationSequence: afterStale.publicationSequence, reason: .staleCatalogRevision
                )))
                XCTAssertNil(manager.workspace(withID: stale.id))
                XCTAssertEqual(f.projectionState(for: window).catalogCheckpoint, initialCheckpoint)

                let current = try await f.commitWorkspace(named: "Current D", window: window)
                let accepted = try XCTUnwrap(events.catalogCheckpoints.last?.catalogReceipt)
                XCTAssertEqual(accepted.kind, .full)
                XCTAssertEqual(accepted.completeness, .complete)
                XCTAssertNotNil(manager.workspace(withID: stale.id), "the uncommitted cache still decodes C")
                XCTAssertNotNil(manager.workspace(withID: current.id))
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("complete catalog is ready: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertTrue(Set([stale.id, current.id]).isSubset(of: Set(catalog.workspaces.map(\.id))))
            }
        }

        func testAuthorityReloadPreservesTabRenameMadeDuringPreparation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                let original = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let tab = try XCTUnwrap(original.composeTabs.first)
                let generation = manager.domainCatalogReconciliationGeneration
                let gate = f.makeGate()
                let entered = Signal("reload decoded the original title")
                manager.didPrepareFullCatalogForTesting = { onMain in
                    XCTAssertFalse(onMain)
                    entered.fire()
                    await gate.wait()
                }
                defer { manager.didPrepareFullCatalogForTesting = nil }
                manager.reloadWorkspacesFromDisk()
                try await f.wait(entered)
                let title = "Local rename during reload"
                XCTAssertEqual(manager.updateComposeTabPresentation(workspaceID: original.id, tabIDs: [tab.id]) { _, value in
                    value.name = title
                }, [tab.id])
                manager.markWorkspaceDirty(workspaceID: original.id)
                gate.release()
                await manager.awaitWorkspaceReloadForTesting()
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation + 1)
                XCTAssertEqual(manager.workspace(withID: original.id)?.composeTabs.first?.name, title)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testFailedSaveRefetchesAndRejectsOlderPointRevisionWithoutCatalogChange() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                let generation = manager.domainCatalogReconciliationGeneration
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let record = try XCTUnwrap(snapshot.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                let revision = record.revisions.workingRevision + 1
                var preparations = 0
                manager.didPrepareFullCatalogForTesting = { [weak manager] onMain in
                    XCTAssertFalse(onMain)
                    preparations += 1
                    guard preparations == 1 else { return }
                    manager?.applyDomainAuthorityBaseline(
                        workspaceID: record.document.workspaceID,
                        revisions: .init(workingRevision: revision, savedRevision: record.revisions.savedRevision, dirtyRevision: revision),
                        digest: record.document.contentDigest, health: record.health, catalogRevision: snapshot.catalogRevision
                    )
                }
                defer { manager.didPrepareFullCatalogForTesting = nil }
                let accepted = await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                XCTAssertFalse(accepted)
                XCTAssertEqual(preparations, 2)
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                XCTAssertTrue(manager.isOlderDomainRevision(record.revisions, workspaceID: record.document.workspaceID))
            }
        }

        func testAuthorityReloadAppliesNothingWhenAnyCatalogRecordFailsToDecode() async throws {
            struct InjectedDecodeFailure: Error {}
            try await Fixture.run { f in
                let manager = f.makeManager()
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 1, "a reload is an accepted full reconciliation")
                if case let .ready(catalog, .current) = manager.workspaceChooserPresentation {
                    XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                } else {
                    XCTFail("complete reload publishes ready rows: \(manager.workspaceChooserPresentation)")
                }
                let presented = manager.workspaceChooserPresentation
                let generation = manager.domainCatalogReconciliationGeneration

                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                XCTAssertNotNil(manager.workspace(withID: Fixture.aardvarkID), "a partial decode must not remove membership")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                // #1142 slice 5: the rejection keeps the accepted rows and attaches a scoped warning.
                guard case let .ready(previous, _) = presented,
                      case let .ready(retained, .failed(failure)) = manager.workspaceChooserPresentation,
                      case .modelProjection = failure.kind
                else { return XCTFail("later decode failure retains rows with a warning: \(manager.workspaceChooserPresentation)") }
                XCTAssertEqual(retained, previous)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .projectionFailure)
                XCTAssertEqual(failure.legacyIssue?.issueID, manager.domainWorkspaceAuthorityIssue?.id)
            }
        }

        func testWorkspaceDirtyVersionIsLocalAndDoesNotInvalidateActiveSelection() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let other = f.makeManager()
                let row = Fixture.model(id: UUID(), name: "Shared")
                for window in [manager, other] {
                    window.workspaces = [row]
                    window.setActiveWorkspaceID(row.id)
                }

                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                let otherVersion = other.debugStateVersionForWorkspace(row.id)
                let (selection, version) = withObservationTracking {
                    (manager.activeWorkspace?.id, manager.debugStateVersionForWorkspace(row.id))
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                XCTAssertEqual(selection, row.id)

                manager.markWorkspaceDirty(workspaceID: row.id)
                XCTAssertEqual(manager.debugStateVersionForWorkspace(row.id), version + 1)
                XCTAssertEqual(other.debugStateVersionForWorkspace(row.id), otherVersion)
                XCTAssertEqual(invalidations.withLock { $0 }, 0)

                manager.setActiveWorkspaceID(nil)
                XCTAssertEqual(invalidations.withLock { $0 }, 1)
                XCTAssertEqual(other.activeWorkspace?.id, row.id)
            }
        }

        func testMissingActiveWorkspaceInvalidatesWhenItsRowArrives() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let row = Fixture.model(id: UUID(), name: "Restored")
                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                manager.setActiveWorkspaceID(row.id)
                let initial = withObservationTracking {
                    manager.activeWorkspace
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                XCTAssertNil(initial)
                manager.workspaces = [row]
                XCTAssertEqual(invalidations.withLock { $0 }, 1)
                XCTAssertEqual(manager.activeWorkspaceID, row.id)
                XCTAssertEqual(manager.activeWorkspace?.name, row.name)
            }
        }

        func testActiveWorkspaceReplayReadsCommittedSelectionAfterNestedChange() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let first = Fixture.model(id: UUID(), name: "Outer")
                let second = Fixture.model(id: UUID(), name: "Inner")
                manager.workspaces = [first, second]
                let changes = manager.events.activeWorkspaceIDChanges
                var received: [UUID?] = []
                let observer = changes.dropFirst().sink { id in
                    received.append(id)
                    if id == first.id {
                        XCTAssertNil(manager.activeWorkspaceID)
                        manager.setActiveWorkspaceID(second.id)
                    }
                }
                manager.setActiveWorkspaceID(first.id)
                observer.cancel()
                XCTAssertEqual(received, [first.id, second.id])
                XCTAssertEqual(manager.activeWorkspaceID, first.id)
                var replay: [UUID?] = []
                changes.first().sink { replay.append($0) }.cancel()
                XCTAssertEqual(replay, [manager.activeWorkspaceID])
            }
        }

        func testUnacceptedImportInvalidatesInitialChooserBeforeAnyAcceptedRows() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let entries = snapshot.workspaces.map { DomainWorkspaceCatalogEntry(from: $0) }
                XCTAssertFalse(entries.isEmpty)
                manager.initialChooser = .init(entries: entries) { _ in nil }
                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                let visible = withObservationTracking {
                    manager.workspaceChooserPresentation == .loading && manager.initialChooser != nil
                        && !manager.isPreparingForWindowClose && !manager.requiresFullCatalogReconciliation
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                XCTAssertTrue(visible)
                manager.replaceWorkspacesFromUnacceptedImport([Fixture.model(id: UUID(), name: "Imported")])
                XCTAssertEqual(invalidations.withLock { $0 }, 1)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                XCTAssertEqual(manager.workspaceChooserPresentation, .loading)
            }
        }

        func testUnacceptedImportNeverReachesChooserUntilFullReconciliation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                @MainActor func apply(_ sequence: UInt64, _ projection: DomainCatalogProjection) -> DomainCatalogApplicationResult {
                    manager.applyDomainWorkspaceCatalog(
                        f.catalog(base, sequence: sequence, catalogRevision: sequence), projection: projection,
                        preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    )
                }
                let accepted = try XCTUnwrap(apply(5, .full(models)).receipt)
                let presented = manager.workspaceChooserPresentation
                XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: accepted.reconciliationGeneration))

                let ghost = Fixture.model(id: UUID(), name: "Imported ghost")
                manager.replaceWorkspacesFromUnacceptedImport(models + [ghost])
                XCTAssertNotNil(manager.workspace(withID: ghost.id), "the internal assignment is unchanged")
                XCTAssertEqual(manager.workspaceChooserPresentation, presented, "unaccepted rows never reach the chooser")
                XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: accepted.reconciliationGeneration))
                XCTAssertEqual(
                    Set(manager.workspacesForMenu(.init(includeSystem: true, includeTemporary: true)).map(\.id)),
                    Fixture.standardIDs,
                    "picker also hides imported ghost until acceptance"
                )
                XCTAssertEqual(apply(6, .metadata(baselineGeneration: accepted.reconciliationGeneration)), .rejected(.fullProjectionRequired))
                manager.workspaces[0].currentPromptText = "local edit after import"
                XCTAssertEqual(manager.workspaceChooserPresentation, presented, "the fence also holds local mirroring")

                let recovered = try XCTUnwrap(apply(7, .full(models)).receipt)
                XCTAssertNil(manager.workspace(withID: ghost.id))
                if case let .ready(catalog, .current) = manager.workspaceChooserPresentation {
                    XCTAssertEqual(catalog.workspaces, manager.workspaces)
                    XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                } else {
                    XCTFail("accepted full reconciliation clears the fence: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: recovered.reconciliationGeneration))
            }
        }

        // MARK: #1142 Failure identity and explicit recovery

        func testInitialDecodeFailureKeepsValidRowsAndReportsFailedMember() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                var attempts = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    attempts += 1
                    return InjectedDecodeFailure()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), [Fixture.defaultID, Fixture.requestedID])
                let failure = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(failure.kind, .unavailableMembers([Fixture.aardvarkID]))
                XCTAssertEqual(failure.recovery, .idle)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [Fixture.requestedID])
                    XCTAssertEqual(value.failureID, failure.id)
                    guard case let .authority(stamp) = value.source else { return XCTFail("authority subset") }
                    XCTAssertFalse(stamp.isComplete)
                }
                let before = attempts
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertGreaterThan(attempts, before, "unchanged failed digest must not take the metadata fast path")
                XCTAssertEqual(events.catalogCheckpoints.last?.catalogReceipt?.kind, .full)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.kind, failure.kind)
                let durable = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(Set(durable.workspaces.map(\.document.workspaceID)), Fixture.standardIDs)
            }
        }

        func testEstablishedActiveMemberDecodeFailureRetainsModelSelectionAndDegradedChooser() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                manager.workspaces[index].currentPromptText = "Last-known local prompt"
                let retained = try XCTUnwrap(manager.activeWorkspace)
                let acceptedChooser = manager.workspaceChooserPresentation
                var selections: [UUID?] = []
                let subscription = manager.events.activeWorkspaceIDChanges.sink { selections.append($0) }
                defer { subscription.cancel() }
                var attempts = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    attempts += 1
                    return InjectedDecodeFailure()
                }
                let authority = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12050)
                let initialCatalog = await authority.snapshot()
                let initialRecord = try XCTUnwrap(initialCatalog.workspaces.first { $0.document.workspaceID == retained.id })
                var changed = Fixture.standardSeeds[1]
                changed.name = "Updated authoritative Aardvark"
                let changedOutcome = try await authority.replaceWorking(
                    changed, fileURL: initialRecord.document.fileURL,
                    expectedWorkspaceRevision: initialRecord.revisions.workingRevision
                )
                XCTAssertEqual(changedOutcome.disposition, .applied)
                let changedCheckpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(changedCheckpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([retained.id]))
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained, "changed-digest failure retains the local model")
                // A new subscription incarnation cannot reuse the previous decode cache.
                await window.joinDomainWorkspaceBridgeForTesting()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([retained.id]))
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained)
                XCTAssertTrue(selections.allSatisfy { $0 == retained.id }, "no unload or replacement selection")
                guard case let .ready(previous, _) = acceptedChooser,
                      case let .ready(rows, .failed(failure)) = manager.workspaceChooserPresentation
                else { return XCTFail("last complete rows must remain degraded") }
                XCTAssertEqual(rows.workspaces, previous.workspaces)
                XCTAssertEqual(rows.source, previous.source)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertFalse(value.orderedIDs.contains(retained.id))
                    XCTAssertEqual(value.failureID, failure.id)
                }
                let beforeRetry = attempts
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertGreaterThan(attempts, beforeRetry, "retaining a model must not cache a failed decode as successful")
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained)
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id)?.currentPromptText, Fixture.standardSeeds[1].currentPromptText, "successful decode replaces the retained model")
                let durable = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(Set(durable.workspaces.map(\.document.workspaceID)), Fixture.standardIDs)
                XCTAssertEqual(manager.workspace(withID: retained.id)?.name, changed.name)
                let currentRecord = try XCTUnwrap(durable.workspaces.first { $0.document.workspaceID == retained.id })
                let deleted = await authority.delete(
                    workspaceID: retained.id, expectedCatalogRevision: durable.catalogRevision,
                    expectedWorkspaceRevision: currentRecord.revisions.workingRevision
                )
                XCTAssertEqual(deleted.disposition, .applied)
                try await f.awaitCatalogProjection(window)
                XCTAssertNil(manager.workspace(withID: retained.id), "a real authority deletion still removes the established model")
                XCTAssertNil(manager.activeWorkspaceID)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertFalse(value.orderedIDs.contains(retained.id))
                    XCTAssertNil(value.failure)
                }
            }
        }

        func testUnavailableMemberRetainsAuthorityBaselineButTrueRemovalReconcilesSelection() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
                let retained = try XCTUnwrap(manager.activeWorkspace)
                let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == retained.id })
                let dirtyRevision = record.revisions.workingRevision + 1
                manager.applyDomainAuthorityBaseline(
                    workspaceID: retained.id,
                    revisions: .init(workingRevision: dirtyRevision, savedRevision: record.revisions.savedRevision, dirtyRevision: dirtyRevision),
                    digest: record.document.contentDigest, health: record.health, catalogRevision: base.catalogRevision
                )
                // Saved bytes cannot classify a member whose current projection is unknown.
                try Data("{unreadable saved phase".utf8).write(to: record.document.fileURL, options: .atomic)
                let baseline = manager.debugDomainAuthorityBaseline(for: retained.id)
                var repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline] = [:]
                let lifecycle = AgentSessionLifecycleAuthority()
                manager.setAgentSessionProjectionReconciler { projected, current, baselines in
                    repairBaselines = baselines
                    return lifecycle.reconcileProjection(
                        projectedWorkspaces: projected, currentWorkspaces: current, claims: [], repairBaselines: baselines
                    )
                }
                let unavailable = f.catalog(
                    base, sequence: base.publicationSequence + 1, catalogRevision: base.catalogRevision + 1,
                    dropping: [retained.id], unavailable: [retained.id]
                )
                var receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    unavailable, projection: .full(f.decoded(unavailable)), preferredActiveWorkspaceID: retained.id,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(retained.id), "unknown projection must not create a restore guard from unreadable saved bytes")
                XCTAssertNil(repairBaselines[retained.id], "unknown is neither an absence nor a fresh working repair baseline")
                let metadata = f.catalog(
                    unavailable, sequence: unavailable.publicationSequence + 1, catalogRevision: unavailable.catalogRevision + 1,
                    unavailable: [retained.id]
                )
                receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                    metadata, projection: .metadata(baselineGeneration: receipt.reconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(retained.id))
                let repeated = f.catalog(
                    metadata, sequence: metadata.publicationSequence + 1, catalogRevision: metadata.catalogRevision + 1,
                    unavailable: [retained.id]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    repeated, projection: .full(f.decoded(repeated)), preferredActiveWorkspaceID: retained.id,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained)
                let preservedBaseline = manager.debugDomainAuthorityBaseline(for: retained.id)
                XCTAssertEqual(preservedBaseline.revisions, baseline.revisions)
                XCTAssertEqual(preservedBaseline.digest, baseline.digest)
                XCTAssertEqual(preservedBaseline.health, baseline.health)
                XCTAssertEqual(manager.workspaceFileURL(for: retained), base.workspaces.first { $0.document.workspaceID == retained.id }?.document.fileURL)

                // Same decoded records/digests, but the unavailable ID is now genuinely absent.
                let absent = f.catalog(
                    repeated, sequence: repeated.publicationSequence + 1, catalogRevision: repeated.catalogRevision + 1
                )
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    absent, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).rejection, .fullProjectionRequired, "changed unknown membership must not take the metadata fast path")

                // Another unavailable member must not hide the active member's genuine removal.
                let removed = f.catalog(
                    base, sequence: repeated.publicationSequence + 1, catalogRevision: repeated.catalogRevision + 1,
                    dropping: [retained.id, Fixture.requestedID], unavailable: [Fixture.requestedID]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    removed, projection: .full(f.decoded(removed)), preferredActiveWorkspaceID: retained.id,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertNil(manager.workspace(withID: retained.id))
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertEqual(repairBaselines[retained.id], .absent)
                XCTAssertNil(manager.debugDomainAuthorityBaseline(for: retained.id).revisions)
                XCTAssertNotNil(manager.workspace(withID: Fixture.requestedID), "only the still-authoritative unknown member is retained")
                let completeRemoval = f.catalog(
                    base, sequence: removed.publicationSequence + 1, catalogRevision: removed.catalogRevision + 1,
                    dropping: [retained.id]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    completeRemoval, projection: .full(f.decoded(completeRemoval)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                guard case let .ready(rows, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("complete removal must repair the degraded chooser")
                }
                XCTAssertFalse(rows.workspaces.contains { $0.id == retained.id })
            }
        }

        func testInventoryRefreshPreservesUnknownRestoreClassificationUntilDecodeRecovers() async throws {
            for initiallyPending in [true, false] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12051)
                    let base = await client.snapshot()
                    let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    var working = try XCTUnwrap(f.decoded(base).first { $0.id == Fixture.aardvarkID })
                    working.currentPromptText = "Dirty working phase"
                    let outcome = try await client.replaceWorking(
                        working, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision
                    )
                    XCTAssertEqual(outcome.disposition, .applied)
                    let dirty = await client.snapshot()
                    XCTAssertNotNil(dirty.workspaces.first { $0.document.workspaceID == working.id }?.revisions.dirtyRevision)
                    var saved = working
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? Fixture.requestedID : nil
                    try f.writeDocument(saved)
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        dirty, projection: .full(f.decoded(dirty)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                    XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(working.id), initiallyPending)

                    // Opposite saved-phase evidence is stale while this member cannot decode.
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                    try f.writeDocument(saved)
                    manager.setCatalogRecordDecodeFailureForTesting { id in
                        id == working.id ? NSError(domain: "InjectedMemberDecode", code: 1) : nil
                    }
                    let inventory = await manager.loadWorkspaceSnapshotFromDisk()
                    XCTAssertFalse(inventory.contains { $0.id == working.id }, "inventory remains a decoded authority view")
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(working.id),
                        initiallyPending,
                        "an inventory read must neither clear nor invent unknown restore classification"
                    )

                    manager.setCatalogRecordDecodeFailureForTesting(nil)
                    let recovered = await manager.loadWorkspaceSnapshotFromDisk()
                    XCTAssertTrue(recovered.contains { $0.id == working.id })
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(working.id),
                        !initiallyPending,
                        "decoded recovery can classify the current saved phase again"
                    )
                }
            }
        }

        func testIncompleteFullKeepsUnacceptedImportFenceUntilCompleteReconciliation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                var imported = models
                let index = try XCTUnwrap(imported.firstIndex { $0.id == Fixture.aardvarkID })
                imported[index].currentPromptText = "Unaccepted imported prompt"
                manager.replaceWorkspacesFromUnacceptedImport(imported)
                let unknown = f.catalog(
                    base,
                    sequence: base.publicationSequence,
                    catalogRevision: base.catalogRevision,
                    dropping: [Fixture.aardvarkID],
                    unavailable: [Fixture.aardvarkID]
                )
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID), imported[index])
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: receipt.reconciliationGeneration))
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    unknown, projection: .metadata(baselineGeneration: receipt.reconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).rejection, .fullProjectionRequired, "even the current generation cannot certify unresolved imported state")
                let complete = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertFalse(manager.requiresFullCatalogReconciliation)
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID), models[index])
                XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: complete.reconciliationGeneration))
            }
        }

        /// Two real dirty authority members ensure the bulk read suspends even when A is unknown.
        func testAgentDeepLinkDepartureDoesNotSaveUntouchedStartupDefault() async throws {
            let agentTabs = (0 ..< 2).map { ComposeTabState(name: "Agent \($0)", activeAgentSessionID: UUID()) }
            var target = Fixture.model(id: Fixture.requestedID, name: "Link target")
            target.composeTabs = agentTabs
            target.activeComposeTabID = agentTabs[0].id
            let defaultWorkspace = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            let chats = (0 ..< 30).map { index in
                var row = Fixture.model(id: UUID(), name: "Saved \(index)")
                row.composeTabs = (0 ..< 10).map { ComposeTabState(name: "Chat \($0)", activeChatSessionID: UUID()) }
                row.activeComposeTabID = row.composeTabs[0].id
                return row
            }
            let seeds = [defaultWorkspace, target] + chats
            try await Fixture.run(seeds: seeds) { f in
                let initial = await f.runtime.workspaceStore.snapshot()
                let targetRecord = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == target.id })
                var located = try JSONDecoder().decode(WorkspaceModel.self, from: targetRecord.document.documentBytes)
                located.customStoragePath = targetRecord.document.fileURL.deletingLastPathComponent()
                let seedClient = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -11800)
                let seedSave = try await seedClient.save(
                    located, fileURL: targetRecord.document.fileURL,
                    expectedWorkspaceRevision: targetRecord.revisions.workingRevision,
                    expectedContentDigest: targetRecord.document.contentDigest
                )
                XCTAssertEqual(seedSave.disposition, .applied)
                for tab in agentTabs {
                    let payload = try AgentSession(
                        id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: target.id,
                        composeTabID: tab.id, name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue
                    )
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: located)
                }

                let peers = (0 ..< 36).map { _ in f.makeManager() }
                let peerBridges = peers.enumerated().map { index, peer in
                    DomainWorkspacePresentationBridge(
                        workspaceManager: peer, client: .init(store: f.runtime.workspaceStore, windowID: -11900 - index)
                    )
                }
                let observers = peerBridges.map { DomainWorkspaceProjectionObserver(bridge: $0) }
                peerBridges.forEach { $0.start() }
                @MainActor func joinPeers() async {
                    peerBridges.forEach { $0.stop() }
                    for bridge in peerBridges {
                        await bridge.stopAndJoinForTesting()
                    }
                    for peer in peers {
                        await peer.debugDrainScheduledSaves()
                    }
                }

                @MainActor func catchUpPeers(through sequence: UInt64) async throws {
                    for observer in observers {
                        let checkpoint = await observer.waitForProjection(
                            afterGeneration: 0, through: sequence, requireCatalogApplication: true, timeout: .seconds(15)
                        )
                        _ = try XCTUnwrap(checkpoint, "peer did not converge through \(sequence)")
                    }
                }
                @MainActor func peerGenerations() -> UInt64 {
                    peerBridges.reduce(0) { $0 + $1.projectionObservationStateForTesting.generation }
                }
                do {
                    let baseline = await f.runtime.workspaceStore.snapshot()
                    try await catchUpPeers(through: baseline.publicationSequence)
                    var peerPublishes = 0
                    let peerSubscriptions = peers.map { peer in
                        peer.events.workspacesChanges.dropFirst().sink { _ in peerPublishes += 1 }
                    }
                    defer { peerSubscriptions.forEach { $0.cancel() } }
                    let clock = ContinuousClock()
                    let start = clock.now
                    let coldPeerGenerations = peerGenerations()
                    let owner = f.makeWindow()
                    let manager = owner.workspaceManager
                    // Exclude independent timer ticks, not explicit route or tab-switch saves.
                    manager.pollTimerWindowCountOverrideForTesting = 2
                    var ownerPublishes = 0
                    let ownerSubscription = manager.events.workspacesChanges.dropFirst().sink { _ in ownerPublishes += 1 }
                    defer { ownerSubscription.cancel() }
                    await manager.awaitInitialized()
                    await manager.debugDrainScheduledSaves()
                    let cold = await f.runtime.workspaceStore.snapshot()
                    try await catchUpPeers(through: cold.publicationSequence)
                    let coldOwner = try await f.awaitCaughtUpWithCatalogBaseline(owner)
                    let coldSaves = seeds.reduce(0) { $0 + manager.workspaceSaveDiagnosticsForTesting(workspaceID: $1.id).attemptCount }
                    print("LINK_OPEN_BASELINE phase=initialWindow saveAttempts=\(coldSaves) ownerProjection=\(coldOwner.generation) peerProjection=\(peerGenerations() - coldPeerGenerations) ownerPublishes=\(ownerPublishes) peerPublishes=\(peerPublishes) authorityEvents=\(cold.publicationSequence - baseline.publicationSequence) elapsed=\(start.duration(to: clock.now))")
                    XCTAssertNil(manager.activeWorkspaceID)

                    @MainActor func activate(_ tab: ComposeTabState) async throws {
                        let workspace = try XCTUnwrap(manager.activeWorkspace)
                        let sessionID = try XCTUnwrap(tab.activeAgentSessionID)
                        let result = await owner.agentModeViewModel.activateRoutedAgentSession(
                            tabID: tab.id, sessionID: sessionID, workspace: workspace
                        )
                        XCTAssertEqual(result, .ready)
                    }

                    @MainActor func measure(
                        _ phase: String, sample: Int, _ operation: () async throws -> Void
                    ) async throws -> DomainWorkspaceCatalogSnapshot {
                        let prior = await f.runtime.workspaceStore.snapshot()
                        let beforeOwnerGeneration = f.projectionState(for: owner).generation
                        let beforePeerGeneration = peerGenerations()
                        let beforeOwnerPublishes = ownerPublishes
                        let beforePeerPublishes = peerPublishes
                        manager.resetWorkspaceSaveDiagnosticsForTesting()
                        let started = clock.now
                        try await operation()
                        let operationElapsed = started.duration(to: clock.now)
                        await manager.debugDrainScheduledSaves()
                        let after = await f.runtime.workspaceStore.snapshot()
                        try await catchUpPeers(through: after.publicationSequence)
                        let ownerCheckpoint = try await f.awaitCaughtUpWithCatalogBaseline(owner)
                        let settledElapsed = started.duration(to: clock.now)
                        let saves = seeds.reduce(0) { $0 + manager.workspaceSaveDiagnosticsForTesting(workspaceID: $1.id).attemptCount }
                        let peerProjection = peerGenerations() - beforePeerGeneration
                        let events = after.publicationSequence - prior.publicationSequence
                        let ownerPublication = ownerPublishes - beforeOwnerPublishes
                        let peerPublication = peerPublishes - beforePeerPublishes
                        let defaults = manager.workspaceSaveDiagnosticsForTesting(workspaceID: defaultWorkspace.id)
                        print("LINK_OPEN_BASELINE phase=\(phase) sample=\(sample) saveAttempts=\(saves) defaultSaves=\(defaults.attemptCount) defaultCapturePublishes=\(defaults.capturePublicationCount) ownerProjection=\(ownerCheckpoint.generation - beforeOwnerGeneration) peerProjection=\(peerProjection) ownerPublishes=\(ownerPublication) peerPublishes=\(peerPublication) authorityEvents=\(events) operation=\(operationElapsed) settled=\(settledElapsed)")
                        XCTAssertLessThan(settledElapsed, .seconds(15), "offscreen fixture budget, not a UI latency target")
                        if phase == "sameTab" || phase == "defaultToSaved" {
                            XCTAssertEqual(saves, 0)
                            XCTAssertEqual(ownerCheckpoint.generation, beforeOwnerGeneration)
                            XCTAssertEqual(events, 0)
                            XCTAssertEqual(peerProjection, 0)
                            XCTAssertEqual(peerPublication, 0)
                            if phase == "sameTab" { XCTAssertEqual(ownerPublication, 0) }
                        } else if phase == "crossTab" {
                            XCTAssertGreaterThan(saves, 0)
                            XCTAssertGreaterThanOrEqual(peerProjection, UInt64(peers.count))
                        }
                        return after
                    }

                    // The real WindowState entry point would activate AppKit even without an NSWindow.
                    // Run its production model calls in order, without the focus or URL side effects.
                    _ = try await measure("defaultToSaved", sample: 1) {
                        let destination = try XCTUnwrap(manager.workspace(withID: target.id))
                        let result = await owner.requestAgentDeepLinkWorkspaceSwitch(to: destination)
                        XCTAssertTrue(result.didSwitch)
                        try await activate(agentTabs[0])
                        try await activate(agentTabs[0])
                    }
                    for sample in 1 ... 4 {
                        let from = agentTabs[(sample - 1) % 2]
                        let to = agentTabs[sample % 2]
                        _ = try await measure("sameTab", sample: sample) {
                            XCTAssertEqual(owner.promptManager.activeComposeTabID, from.id)
                            try await activate(from)
                            try await activate(from)
                        }
                        let committed = try await measure("crossTab", sample: sample) {
                            try await activate(to)
                            await owner.promptManager.switchComposeTab(to.id)
                            XCTAssertEqual(owner.promptManager.activeComposeTabID, to.id)
                            try await activate(to)
                        }
                        let record = try XCTUnwrap(committed.workspaces.first { $0.document.workspaceID == target.id })
                        let durable = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: record.document.fileURL))
                        XCTAssertNil(record.revisions.dirtyRevision)
                        XCTAssertEqual(durable.activeComposeTabID, to.id, "a real selection change must persist")
                    }
                } catch {
                    await joinPeers()
                    throw error
                }
                await joinPeers()
            }
        }

        func testAgentDeepLinkDepartureSavesActiveDraftFlushedByBeforeSaveListener() async throws {
            try await Fixture.run { f in
                let owner = f.makeWindow()
                let peer = f.makeWindow()
                for window in [owner, peer] {
                    await window.workspaceManager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                let manager = owner.workspaceManager
                let origin = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let openedOrigin = await manager.requestWorkspaceSwitch(to: origin, silent: true)
                XCTAssertTrue(openedOrigin.didSwitch)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID)
                try await f.awaitCaughtUpWithCatalogBaseline(peer)
                let draft = "Edited active workspace draft"
                let listener = manager.addBeforeSaveListener { workspace in
                    if workspace.id == Fixture.aardvarkID { owner.promptManager.promptText = draft }
                }
                defer { manager.removeBeforeSaveListener(listener) }
                let before = f.projectionState(for: peer).generation
                var observedDrafts: [String] = []
                let subscription = peer.workspaceManager.events.workspacesChanges.dropFirst().sink { workspaces in
                    if let text = workspaces.first(where: { $0.id == Fixture.aardvarkID })?.composeTabs.first?.promptText {
                        observedDrafts.append(text)
                    }
                }
                defer { subscription.cancel() }
                let target = try XCTUnwrap(manager.workspace(withID: Fixture.requestedID))
                let result = await owner.requestAgentDeepLinkWorkspaceSwitch(to: target)
                XCTAssertTrue(result.didSwitch)
                let projected = try await f.awaitCaughtUpWithCatalogBaseline(peer)
                XCTAssertGreaterThan(projected.generation, before)
                XCTAssertTrue(observedDrafts.contains(draft))
                let saved = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: f.workspaceURL(for: XCTUnwrap(peer.workspaceManager.workspace(withID: Fixture.aardvarkID)))))
                XCTAssertEqual(saved.composeTabs.first?.promptText, draft)
            }
        }

        func testInventoryReclassifiesOnceAfterScopedSupersessionWithoutSpinning() async throws {
            for missingScopedRecord in [false, true] {
                // Zero completes; two supersedes the retry; three holds unfinished scoped work.
                for supersessions in 0 ... 3 where supersessions != 3 || !missingScopedRecord {
                    try await Fixture.run { f in
                        let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                        let previousWindows = WindowStatesManager.shared.allWindows
                        WindowStatesManager.shared.allWindows = [window]
                        defer { WindowStatesManager.shared.allWindows = previousWindows }
                        let service = WindowRoutingService(windowStates: .shared, networkMgr: .shared)
                        await service.prepareDomainTools()
                        let tools = await service.tools
                        let list = try XCTUnwrap(tools.first { $0.name == "manage_workspaces" })
                        let invocation = ToolInvocationContext.trustedLocal(
                            toolName: "manage_workspaces", metadata: MCPRequestMetadata(connectionID: UUID(), clientName: "Inventory fixture", windowID: window.windowID)
                        )
                        let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                        let clean = await client.snapshot()
                        let models = try f.decoded(clean)
                        XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                            clean, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                        let aRecord = try XCTUnwrap(clean.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                        var a = try XCTUnwrap(models.first { $0.id == Fixture.aardvarkID })
                        a.currentPromptText = "Scoped A newly dirty"
                        let aOutcome = try await client.replaceWorking(
                            a, fileURL: aRecord.document.fileURL, expectedWorkspaceRevision: aRecord.revisions.workingRevision
                        )
                        XCTAssertEqual(aOutcome.disposition, .applied)
                        var savedA = a
                        if supersessions == 3 { savedA.consolidatedIntoWorkspaceID = Fixture.requestedID }
                        try f.writeDocument(savedA)
                        let bRecord = try XCTUnwrap(clean.workspaces.first { $0.document.workspaceID == Fixture.requestedID })
                        var b = try XCTUnwrap(models.first { $0.id == Fixture.requestedID })
                        b.currentPromptText = "B newly dirty, saved phase still marked"
                        let bOutcome = try await client.replaceWorking(
                            b, fileURL: bRecord.document.fileURL, expectedWorkspaceRevision: bRecord.revisions.workingRevision
                        )
                        XCTAssertEqual(bOutcome.disposition, .applied)
                        var savedB = b
                        savedB.consolidatedIntoWorkspaceID = Fixture.aardvarkID
                        try f.writeDocument(savedB)
                        if missingScopedRecord {
                            // Delete before inventory captures its snapshot: scoped unowned A
                            // supersedes at the SAME sequence, rather than testing stale retry refusal.
                            let current = await client.snapshot()
                            let record = try XCTUnwrap(current.workspaces.first { $0.document.workspaceID == a.id })
                            let deleted = await client.delete(
                                workspaceID: a.id, expectedCatalogRevision: current.catalogRevision,
                                expectedWorkspaceRevision: record.revisions.workingRevision
                            )
                            XCTAssertEqual(deleted.disposition, .applied)
                        }
                        XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(b.id))
                        manager.activeWorkspace = manager.workspace(withID: Fixture.defaultID)
                        let entered = Signal("first inventory classification gated")
                        let retryOrFinished = Signal("retry entered or inventory returned")
                        let scopedEntered = Signal("scoped classification still unfinished")
                        let scopedGate = f.makeGate()
                        var unfinishedScoped: Task<Void, Never>?
                        let firstGate = f.makeGate()
                        let retryGate = f.makeGate()
                        var bulkReads = 0
                        manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                            if id == a.id, supersessions == 3 {
                                await scopedGate.wait { scopedEntered.fire() }
                            }
                            guard id == nil else { return }
                            bulkReads += 1
                            if bulkReads == 1, supersessions > 0 {
                                await firstGate.wait { entered.fire() }
                            } else if bulkReads == 2, supersessions == 2 {
                                await retryGate.wait { retryOrFinished.fire() }
                            }
                        }
                        defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                        let inventory = f.startOwned { () -> [String: Any]? in
                            defer { retryOrFinished.fire() }
                            do {
                                let result = try await MCPInvocationContextBridge.withInvocation(invocation) {
                                    try await list(["action": .string("list")])
                                }
                                return try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
                            } catch {
                                XCTFail("bounded retry preserves the existing successful inventory response: \(error)")
                                return nil
                            }
                        }
                        if supersessions > 0 {
                            try await f.wait(entered)
                            if !missingScopedRecord, supersessions != 3 {
                                manager.setCatalogRecordDecodeFailureForTesting { $0 == a.id ? InjectedDecodeFailure() : nil }
                            }
                            if supersessions == 3 {
                                unfinishedScoped = f.startOwned {
                                    let scoped = await manager.requestWorkspaceSwitch(to: a, saveState: false)
                                    XCTAssertFalse(scoped.didSwitch)
                                }
                                try await f.wait(scopedEntered)
                            } else {
                                let scoped = await manager.requestWorkspaceSwitch(to: a, saveState: false)
                                XCTAssertFalse(scoped.didSwitch)
                            }
                            firstGate.release()
                            if supersessions == 2 {
                                // On the broken implementation inventory finishes instead of
                                // entering a retry; either signal makes this test finite and red.
                                try await f.wait(retryOrFinished)
                                if bulkReads == 2 {
                                    let secondScoped = await manager.requestWorkspaceSwitch(to: a, saveState: false)
                                    XCTAssertFalse(secondScoped.didSwitch)
                                }
                                retryGate.release()
                            }
                        }
                        let inventoryResponse = await inventory.value
                        let response = try XCTUnwrap(inventoryResponse)
                        XCTAssertEqual(response["status"] as? String, "ok")
                        let rows = try XCTUnwrap(response["workspaces"] as? [[String: Any]])
                        let exposesB = rows.contains { ($0["id"] as? String)?.lowercased() == b.id.uuidString.lowercased() }
                        let completed = supersessions < 2
                        XCTAssertEqual(exposesB, !completed, "visible inventory (missing=\(missingScopedRecord), supersessions=\(supersessions))")
                        XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(b.id), completed)
                        XCTAssertEqual(bulkReads, supersessions == 0 || supersessions == 3 ? 1 : 2, "exactly one retry, never a third attempt")
                        let deleteInventory = WindowRoutingService.workspaceInventoryModels(
                            [b], authorityIncompleteWorkspaceIDs: manager.pendingConsolidatedRestoreIDs, includeHidden: true
                        )
                        if completed {
                            XCTAssertThrowsError(try WindowRoutingService.test_resolveWorkspaceReference(
                                b.name, workspaces: deleteInventory, includeHiddenForName: false, action: "delete"
                            )) { error in
                                XCTAssertTrue(String(describing: error).contains("hidden"))
                            }
                        } else {
                            XCTAssertEqual(try WindowRoutingService.test_resolveWorkspaceReference(
                                b.name, workspaces: deleteInventory, includeHiddenForName: false, action: "delete"
                            ).id, b.id, "refusal or second supersession intentionally preserves today's fallback behavior")
                        }
                        if let unfinishedScoped {
                            // Inventory returned without waiting for or revoking the scoped owner.
                            XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(a.id))
                            scopedGate.release()
                            await unfinishedScoped.value
                            XCTAssertTrue(manager.pendingConsolidatedRestoreIDs.contains(a.id), "unfinished scoped result still owns its publication")
                        }
                    }
                }
            }
        }

        func testSameSequenceScopedRecoveryCannotBeOverwrittenByBulkClassification() async throws {
            for inventoryPath in [false, true] {
                for initiallyPending in [false, true] {
                    try await Fixture.run { f in
                        let manager = f.makeManager()
                        let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                        let unknown = f.catalog(
                            dirty,
                            sequence: dirty.publicationSequence,
                            catalogRevision: dirty.catalogRevision,
                            dropping: [target.id],
                            unavailable: [target.id]
                        )
                        if inventoryPath {
                            XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                                unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                            ).receipt)
                            await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                            manager.setCatalogRecordDecodeFailureForTesting { $0 == target.id ? InjectedDecodeFailure() : nil }
                        }
                        let entered = Signal("bulk saved-phase read captured same-sequence unknown")
                        let gate = f.makeGate()
                        manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                            if id == nil { await gate.wait { entered.fire() } }
                        }
                        defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                        let operation: Task<Void, Never>
                        if inventoryPath {
                            operation = f.startOwned { _ = await manager.loadWorkspaceSnapshotFromDisk() }
                        } else {
                            XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                                unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                            ).receipt)
                            let joining = Signal("join captured scheduled classifier")
                            operation = f.startOwned {
                                joining.fire()
                                await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                            }
                            try await f.wait(joining)
                        }
                        try await f.wait(entered)
                        var saved = target
                        saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                        try f.writeDocument(saved)
                        manager.setCatalogRecordDecodeFailureForTesting(nil)
                        manager.activeWorkspace = manager.workspace(withID: target.id)
                        let result = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                        XCTAssertFalse(result.didSwitch, "already-active or restore-blocked, without activation side effects")
                        XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), !initiallyPending)
                        gate.release()
                        await operation.value
                        XCTAssertEqual(
                            manager.pendingConsolidatedRestoreIDs.contains(target.id),
                            !initiallyPending,
                            "older bulk must not resurrect or erase the same-sequence scoped result (inventory=\(inventoryPath))"
                        )
                    }
                }
            }
        }

        func testSameSequenceUnknownAcceptanceRevokesAwaitedAvailableClassification() async throws {
            for initiallyPending in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                    var saved = target
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                    try f.writeDocument(saved)
                    let entered = Signal("inventory captured available candidate")
                    let gate = f.makeGate()
                    var holdFirst = true
                    manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                        if id == nil, holdFirst {
                            holdFirst = false
                            await gate.wait { entered.fire() }
                        }
                    }
                    defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                    let inventory = f.startOwned { _ = await manager.loadWorkspaceSnapshotFromDisk() }
                    try await f.wait(entered)
                    let unknown = f.catalog(
                        dirty,
                        sequence: dirty.publicationSequence,
                        catalogRevision: dirty.catalogRevision,
                        dropping: [target.id],
                        unavailable: [target.id]
                    )
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                    XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), initiallyPending)
                    gate.release()
                    await inventory.value
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(target.id),
                        initiallyPending,
                        "a superseded inventory read cannot publish stale saved evidence for a now-unknown member"
                    )
                }
            }
        }

        func testSameSequenceBulkAcceptanceRevokesScopedSavedClassification() async throws {
            for initiallyPending in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                    var saved = target
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                    try f.writeDocument(saved)
                    let entered = Signal("scoped saved-phase read captured available candidate")
                    let gate = f.makeGate()
                    manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                        if id == target.id { await gate.wait { entered.fire() } }
                    }
                    defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                    let scoped = f.startOwned { await manager.requestWorkspaceSwitch(to: target, saveState: false) }
                    try await f.wait(entered)
                    let unknown = f.catalog(
                        dirty,
                        sequence: dirty.publicationSequence,
                        catalogRevision: dirty.catalogRevision,
                        dropping: [target.id],
                        unavailable: [target.id]
                    )
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                    XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), initiallyPending)
                    manager.activeWorkspace = manager.workspace(withID: target.id)
                    gate.release()
                    let result = await scoped.value
                    XCTAssertFalse(result.didSwitch)
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(target.id),
                        initiallyPending,
                        "new accepted unknown evidence revokes an older same-sequence scoped saved read"
                    )
                }
            }
        }

        func testScopedUnknownResultRevokesOlderBulkSavedClassification() async throws {
            for inventoryPath in [false, true] {
                for missingRecord in [false, true] {
                    for initiallyPending in [false, true] {
                        try await Fixture.run { f in
                            let manager = f.makeManager()
                            let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                            let entered = Signal("bulk captured available target before scoped unknown result")
                            let gate = f.makeGate()
                            manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                                if id == nil { await gate.wait { entered.fire() } }
                            }
                            defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                            let operation: Task<Void, Never>
                            if inventoryPath {
                                operation = f.startOwned { _ = await manager.loadWorkspaceSnapshotFromDisk() }
                            } else {
                                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                                    dirty, projection: .full(f.decoded(dirty)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                                ).receipt)
                                let joining = Signal("joined older scheduled classifier")
                                operation = f.startOwned {
                                    joining.fire()
                                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                                }
                                try await f.wait(joining)
                            }
                            try await f.wait(entered)
                            var saved = target
                            saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                            try f.writeDocument(saved)
                            if missingRecord {
                                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12053)
                                let record = try XCTUnwrap(dirty.workspaces.first { $0.document.workspaceID == target.id })
                                let outcome = await client.delete(
                                    workspaceID: target.id,
                                    expectedCatalogRevision: dirty.catalogRevision,
                                    expectedWorkspaceRevision: record.revisions.workingRevision
                                )
                                XCTAssertEqual(outcome.disposition, .applied)
                                // Deletion removes the saved file. Recreate stale saved bytes so an
                                // obsolete bulk attempt can discriminate both guard directions.
                                try f.writeDocument(saved)
                            } else {
                                manager.setCatalogRecordDecodeFailureForTesting { $0 == target.id ? InjectedDecodeFailure() : nil }
                            }
                            manager.activeWorkspace = manager.workspace(withID: target.id)
                            let result = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                            XCTAssertFalse(result.didSwitch)
                            XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), initiallyPending)
                            gate.release()
                            await operation.value
                            XCTAssertEqual(
                                manager.pendingConsolidatedRestoreIDs.contains(target.id),
                                initiallyPending,
                                "unknown scoped evidence revokes older bulk (inventory=\(inventoryPath), missing=\(missingRecord))"
                            )
                        }
                    }
                }
            }
        }

        func testRetainedUnavailableMemberReregistersScopedReadAfterCanonicalTransition() async throws {
            for metadataOnly in [false, true] {
                for pendingRegistration in [false, true] {
                    try await Fixture.run { f in
                        let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                        let previousWindows = WindowStatesManager.shared.allWindows
                        WindowStatesManager.shared.allWindows = [window]
                        defer { WindowStatesManager.shared.allWindows = previousWindows }
                        let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                        let base = await client.snapshot()
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            base, projection: .full(f.decoded(base)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
                        let retained = try XCTUnwrap(manager.activeWorkspace)
                        // Establish the retained/unknown membership before registering D1. A
                        // subsequent unchanged membership can legitimately use the metadata path.
                        let initiallyUnavailable = f.catalog(
                            base, sequence: base.publicationSequence, catalogRevision: base.catalogRevision,
                            dropping: [retained.id], unavailable: [retained.id]
                        )
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            initiallyUnavailable, projection: .full(f.decoded(initiallyUnavailable)),
                            preferredActiveWorkspaceID: retained.id, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        let tabID = try XCTUnwrap(retained.activeComposeTabID)
                        let invocation = ToolInvocationContext.trustedLocal(
                            toolName: "workspace_context",
                            metadata: MCPRequestMetadata(
                                connectionID: UUID(), clientName: "Retained read fixture", windowID: window.windowID,
                                tabContextHint: MCPTabContextHint(tabID: tabID, workspaceID: retained.id, windowID: window.windowID)
                            )
                        )
                        let firstRead = try await window.mcpServer.resolveDomainReadContext(
                            route: window.mcpServer.routeResources,
                            toolName: "workspace_context",
                            requirement: .workspaceRequired,
                            invocationContext: invocation
                        )
                        window.mcpServer.releaseDomainReadAppExecutionContext(for: firstRead)
                        XCTAssertTrue(manager.debugDomainReadRegistrationStateExistsForWorkspace(retained.id))
                        var pending: WorkspaceManagerViewModel.DomainReadRegistrationToken?
                        if pendingRegistration {
                            manager.invalidateDomainReadRegistration(for: retained.id)
                            pending = manager.domainReadRegistrationToken(for: retained, fileURL: manager.workspaceFileURL(for: retained))
                            XCTAssertNotNil(pending)
                            _ = try await client.registerForRead(retained, fileURL: manager.workspaceFileURL(for: retained))
                        }
                        let original = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == retained.id })
                        var changed = retained
                        changed.currentPromptText = "Canonical D2 is not the retained window D1"
                        changed.composeTabs[0].name = "Canonical D2 context"
                        let outcome = try await client.replaceWorking(
                            changed, fileURL: original.document.fileURL, expectedWorkspaceRevision: original.revisions.workingRevision
                        )
                        XCTAssertEqual(outcome.disposition, .applied)
                        let beforeProjectionSnapshot = await client.workspaceSnapshot(retained.id)
                        let beforeProjectionRead = try XCTUnwrap(beforeProjectionSnapshot)
                        XCTAssertEqual(try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                            documentBytes: beforeProjectionRead.document.documentBytes, fileURL: beforeProjectionRead.document.fileURL
                        ).currentPromptText, changed.currentPromptText, "canonical transition removed the existing D1 read overlay")
                        let canonical = await client.snapshot()
                        let unavailable = f.catalog(
                            canonical, sequence: canonical.publicationSequence, catalogRevision: canonical.catalogRevision,
                            dropping: [retained.id], unavailable: [retained.id]
                        )
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            unavailable, projection: metadataOnly ? .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration) : .full(f.decoded(unavailable)),
                            preferredActiveWorkspaceID: retained.id, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                        XCTAssertEqual(manager.activeWorkspace?.currentPromptText, retained.currentPromptText)
                        XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
                        XCTAssertFalse(manager.debugDomainReadRegistrationStateExistsForWorkspace(retained.id))
                        if let pending { manager.confirmDomainReadRegistration(pending) }
                        XCTAssertFalse(manager.debugDomainReadRegistrationStateExistsForWorkspace(retained.id), "old pending token cannot re-confirm after projection invalidation")
                        let nextRead = try await window.mcpServer.resolveDomainReadContext(
                            route: window.mcpServer.routeResources,
                            toolName: "workspace_context",
                            requirement: .workspaceRequired,
                            invocationContext: invocation
                        )
                        defer { window.mcpServer.releaseDomainReadAppExecutionContext(for: nextRead) }
                        let handle = try XCTUnwrap(nextRead.handle)
                        let contextSnapshot = await f.runtime.contextStore.snapshot(handle.context)
                        XCTAssertEqual(contextSnapshot?.metadata.name, retained.composeTabs[0].name, "real scoped context read must match retained window D1")
                        let routedSnapshot = await f.runtime.contextStore.workspaceSnapshot(retained.id)
                        let readSnapshot = try XCTUnwrap(routedSnapshot)
                        XCTAssertEqual(
                            try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                                documentBytes: readSnapshot.document.documentBytes, fileURL: readSnapshot.document.fileURL
                            ).currentPromptText,
                            retained.currentPromptText,
                            "scoped read must represent retained D1, not canonical D2 (metadata=\(metadataOnly), pending=\(pendingRegistration))"
                        )
                        XCTAssertNil(manager.domainReadRegistrationToken(
                            for: retained, fileURL: manager.workspaceFileURL(for: retained)
                        ), "steady reads still reuse the newly confirmed registration")
                        let canonicalRead = await client.canonicalWorkspaceSnapshot(retained.id)
                        let durable = try XCTUnwrap(canonicalRead)
                        XCTAssertEqual(durable.document.contentDigest, beforeProjectionRead.document.contentDigest, "read registration must not mutate canonical D2")
                    }
                }
            }
        }

        func testScopedRestoreDecodeFailurePreservesGuardWithoutSavedRead() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let (_, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: true)
                try f.writeDocument(target)
                var savedReads = 0
                manager.beforeAuthorityRestoreSavedReadForTesting = { id in if id == target.id { savedReads += 1 } }
                defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                manager.setCatalogRecordDecodeFailureForTesting { $0 == target.id ? InjectedDecodeFailure() : nil }
                let blocked = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                XCTAssertFalse(blocked.didSwitch)
                XCTAssertTrue(manager.pendingConsolidatedRestoreIDs.contains(target.id))
                XCTAssertEqual(savedReads, 0, "unknown working identity cannot authorize saved-phase evidence")
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                _ = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(target.id))
                XCTAssertEqual(savedReads, 1)
            }
        }

        func testStartupUnavailableMembersWithoutAcceptedModelsDoNotInventRows() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                XCTAssertNil(manager.activeWorkspaceID)
                let base = await f.runtime.workspaceStore.snapshot()
                let unknownID = UUID()
                let unavailable = f.catalog(
                    base, sequence: base.publicationSequence + 1, catalogRevision: base.catalogRevision + 1,
                    dropping: [Fixture.aardvarkID], unavailable: [Fixture.aardvarkID, unknownID]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    unavailable, projection: .full(f.decoded(unavailable)), preferredActiveWorkspaceID: Fixture.aardvarkID,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertNil(manager.workspace(withID: Fixture.aardvarkID), "a disk row is not an accepted model")
                XCTAssertNil(manager.workspace(withID: unknownID))
                XCTAssertNil(manager.activeWorkspaceID, "unavailable startup target stays empty without inventing rows")
                let chooser = f.makeChooserRecorder(manager: manager)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.orderedIDs, [Fixture.requestedID])
                    XCTAssertEqual(value.failure?.kind, .unavailableMembers([Fixture.aardvarkID, unknownID]))
                }
            }
        }

        func testCorruptWorkspaceFileAmongValidMembersKeepsAvailableChooserRows() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.aardvarkID], beforeRuntimeStart: { f in
                let url = f.workspaceURL(for: Fixture.standardSeeds[1])
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{broken workspace".utf8).write(to: url, options: .atomic)
            }) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([Fixture.aardvarkID]))
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: "")).orderedIDs, [Fixture.requestedID])
                try f.writeSeedDocument(Fixture.aardvarkID)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
            }
        }

        func testAllModelDecodesFailAsIncompleteEmptyWithoutCreatingDefault() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { _ in InjectedDecodeFailure() }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers(Fixture.standardIDs))
                let value = try chooser.consume(.compact(maxRecent: 5))
                XCTAssertEqual(value.kind, .ready)
                XCTAssertEqual(value.orderedIDs, [])
                XCTAssertEqual(value.failure?.kind, .unavailableMembers(Fixture.standardIDs))
                let durable = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(Set(durable.workspaces.map(\.document.workspaceID)), Fixture.standardIDs)
            }
        }

        func testRetryAfterRepairReachesAcceptedMembershipAndRepeatedRequestsCoalesce() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let failure = try XCTUnwrap(manager.workspaceChooserPresentation.failure)

                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                guard case let .ready(_, .failed(retrying)) = manager.workspaceChooserPresentation,
                      case let .retrying(retryID) = retrying.recovery
                else { return XCTFail("Retry must mark the failure retrying: \(manager.workspaceChooserPresentation)") }
                XCTAssertEqual(retrying.id, failure.id, "retrying keeps the failure identity")
                let consumed = try chooser.consume(.expanded(collection: .saved, searchText: ""))
                XCTAssertEqual(consumed.kind, .ready)
                XCTAssertEqual(consumed.orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(consumed.recovery, .retrying(retryID))
                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery, .retrying(retryID), "a repeated click coalesces")

                await f.awaitCatalogRefresh(window)
                let receipts = events.catalogCheckpoints.compactMap(\.catalogReceipt)
                XCTAssertEqual(receipts.count, 2, "initial incomplete plus one coalesced repair: \(receipts)")
                XCTAssertEqual(receipts.last?.kind, .full)
                XCTAssertEqual(receipts.last?.completeness, .complete)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("repaired retry reaches accepted membership: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "the covered projection issue recovers")
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                    XCTAssertNil(value.failure)
                }
            }
        }

        func testCatalogAttemptsOrderBySequenceThenGenerationAndClearOnlyTheirWitnesses() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                @MainActor func snapshot(_ sequence: UInt64, health: DomainAuthorityHealth = .writable) -> DomainWorkspaceCatalogSnapshot {
                    f.catalog(base, sequence: sequence, catalogRevision: sequence, health: health)
                }
                @MainActor func full(_ sequence: UInt64, _ attempt: DomainCatalogAttempt, health: DomainAuthorityHealth = .writable)
                    -> DomainCatalogApplicationResult
                {
                    manager.applyDomainWorkspaceCatalog(
                        snapshot(sequence, health: health), projection: .full(models), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .decodedModels, attempt: attempt
                    )
                }
                @MainActor func metadata(_ sequence: UInt64, _ attempt: DomainCatalogAttempt) -> DomainCatalogApplicationResult {
                    manager.applyDomainWorkspaceCatalog(
                        snapshot(sequence),
                        projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
                        preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: attempt
                    )
                }
                @MainActor func report(_ diagnostic: String, _ sequence: UInt64, _ attempt: DomainCatalogAttempt) -> Bool {
                    manager.reportDomainCatalogFailure(.modelProjection(diagnostic), snapshot: snapshot(sequence), attempt: attempt)
                }
                var presentedFailure: WorkspaceChooserFailure? {
                    manager.workspaceChooserPresentation.failure
                }

                // Sequence first, then attempt generation: a late same-sequence attempt never replaces.
                let a1 = manager.beginDomainCatalogAttempt()
                let a2 = manager.beginDomainCatalogAttempt()
                XCTAssertTrue(report("cause", 5, a2))
                let f1 = try XCTUnwrap(presentedFailure)
                guard case .failed = manager.workspaceChooserPresentation else { return XCTFail("no accepted catalog: no rows") }
                let l1 = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue?.id)
                XCTAssertEqual(f1.legacyIssue?.issueID, l1)
                XCTAssertFalse(report("other cause", 5, a1), "an older same-sequence attempt cannot replace a newer report")
                XCTAssertEqual(presentedFailure, f1)
                let a3 = manager.beginDomainCatalogAttempt()
                XCTAssertTrue(report("cause", 5, a3))
                let f1v2 = try XCTUnwrap(presentedFailure)
                XCTAssertEqual(f1v2.id, f1.id, "an equivalent cause keeps its stable ID")
                XCTAssertGreaterThan(f1v2.reportVersion, f1.reportVersion)
                XCTAssertEqual(f1v2.legacyIssue?.issueID, l1, "the deduplicated legacy issue keeps its actual ID")
                XCTAssertNotEqual(f1v2.legacyIssue?.reportGeneration, f1.legacyIssue?.reportGeneration)

                // An attempt that began before a newer equivalent report updates rows but cannot clear it.
                let a4 = manager.beginDomainCatalogAttempt()
                let a5 = manager.beginDomainCatalogAttempt()
                XCTAssertTrue(report("cause", 5, a5))
                let f1v3 = try XCTUnwrap(presentedFailure)
                XCTAssertTrue(full(6, a4).receipt?.completeness == .complete)
                guard case let .ready(catalog6, .failed(retained)) = manager.workspaceChooserPresentation else {
                    return XCTFail("old success must keep the newer warning: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog6.workspaces.map(\.id)), Fixture.standardIDs, "accepted rows still update")
                XCTAssertEqual(retained, f1v3)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l1, "older full cannot clear the newer report")
                let a6 = manager.beginDomainCatalogAttempt()
                XCTAssertNotNil(full(6, a6).receipt, "equal-sequence retry is accepted")
                guard case .ready(_, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("a current witness clears: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "matching full clears the chooser's projection issue")
                XCTAssertEqual(full(6, a4), .rejected(.superseded), "late older completion at the same sequence")

                // Legacy non-catalog projection issue: same-payload newer report survives an older witness.
                struct NonCatalogFailure: LocalizedError {
                    var errorDescription: String? {
                        "non-catalog folder projection failure"
                    }
                }
                manager.reportDomainProjectionFailure(NonCatalogFailure())
                let l2 = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue?.id)
                let b1 = manager.beginDomainCatalogAttempt()
                manager.reportDomainProjectionFailure(NonCatalogFailure())
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l2, "publisher deduplicates the same payload")
                XCTAssertNotNil(full(7, b1).receipt)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l2, "same-payload newer report survives")
                XCTAssertNotNil(full(7, manager.beginDomainCatalogAttempt()).receipt)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "prior non-catalog projection issue clears on matching full")

                // Command issues have their own owner; catalog success never clears them.
                manager.reportDomainAuthorityFailure(NonCatalogFailure(), workspaceID: nil, operation: "fixture_command")
                XCTAssertNotNil(full(8, manager.beginDomainCatalogAttempt()).receipt)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .commandFailure)

                // Metadata clears only a chooser-owned recovered projection issue.
                manager.reportDomainProjectionFailure(NonCatalogFailure())
                let l3 = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue?.id)
                XCTAssertEqual(metadata(9, manager.beginDomainCatalogAttempt()).receipt?.kind, .metadata)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l3, "metadata never clears a non-chooser issue")
                XCTAssertTrue(report("changed digest", 9, manager.beginDomainCatalogAttempt()))
                let owned = try XCTUnwrap(presentedFailure)
                XCTAssertEqual(owned.legacyIssue?.issueID, manager.domainWorkspaceAuthorityIssue?.id)
                guard case .ready(_, .failed) = manager.workspaceChooserPresentation else {
                    return XCTFail("later failure retains accepted rows with a warning")
                }
                XCTAssertEqual(metadata(10, manager.beginDomainCatalogAttempt()).receipt?.completeness, .complete)
                guard case .ready(_, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("unchanged-digest recovery clears the eligible failure")
                }
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "metadata clears the chooser-owned recovered issue")

                // Health-only failure: an older attempt cannot clear it; a current metadata recovery can.
                let d0 = manager.beginDomainCatalogAttempt()
                let degraded = DomainAuthorityHealth.degradedReadOnly(reason: "workspace_index_decode_failed")
                XCTAssertEqual(
                    full(11, manager.beginDomainCatalogAttempt(), health: degraded).receipt?.completeness.failure?.kind,
                    .authorityUnavailable(degraded)
                )
                let healthFailure = try XCTUnwrap(presentedFailure)
                XCTAssertEqual(metadata(12, d0).receipt?.completeness, .complete)
                XCTAssertEqual(presentedFailure, healthFailure, "an older completion never clears a newer error")
                XCTAssertEqual(metadata(13, manager.beginDomainCatalogAttempt()).receipt?.kind, .metadata)
                guard case let .ready(recovered, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("current health recovery clears: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(recovered.workspaces.map(\.id)), Fixture.standardIDs)
            }
        }

        func testStaleFirstApplicationRefetchesOnceThenFailsVisiblyAndUnsuccessfulRetryReturnsIdle() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let before = await f.runtime.workspaceStore.snapshot()
                let system = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == Fixture.defaultID })
                // A baseline-only command outcome taught the manager a floor above the current catalog.
                manager.applyDomainAuthorityBaseline(
                    workspaceID: Fixture.defaultID, revisions: system.revisions, digest: system.document.contentDigest,
                    health: system.health, catalogRevision: before.catalogRevision + 2
                )
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(events.resolution(through: before.publicationSequence))
                XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                XCTAssertEqual(
                    events.events.count(where: { if case .rejected = $0 { true } else { false } }),
                    1,
                    "one refetch, then one resolved rejection: \(events.events)"
                )
                guard case let .failed(failure) = manager.workspaceChooserPresentation else {
                    return XCTFail("a blocked first application must not stay loading: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(failure.kind, .catalogChangedDuringRefresh)
                XCTAssertEqual(failure.recovery, .idle)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [])

                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery.isRetrying, true)
                await f.awaitCatalogRefresh(window)
                guard case let .failed(again) = manager.workspaceChooserPresentation else {
                    return XCTFail("an unsuccessful retry keeps the failure without rows: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(again.id, failure.id, "equivalent cause keeps its stable ID")
                XCTAssertGreaterThan(again.reportVersion, failure.reportVersion)
                XCTAssertEqual(again.recovery, .idle, "terminal failure returns to an enabled Retry")
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: "")).recovery, .idle)

                // Real commits reach the floor; the event's current witness clears the covered failure.
                let c = try await f.commitWorkspace(named: "Floor C", window: window, awaitProjection: false)
                let d = try await f.commitWorkspace(named: "Floor D", window: window)
                XCTAssertEqual(events.catalogCheckpoints.last?.catalogReceipt?.completeness, .complete)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("accepted current catalog clears the failure: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs.union([c.id, d.id]))
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 10)).kind, .ready)
            }
        }

        func testInitialIncompleteCatalogRendersAvailableRowsInBothLayoutsAndRetryRepairsMissingDocuments() async throws {
            let missingCID = try XCTUnwrap(UUID(uuidString: "C0000000-0000-0000-0000-000000000007"))
            let ghostID = try XCTUnwrap(UUID(uuidString: "6B000000-0000-0000-0000-000000000008"))
            let missingC = Fixture.model(id: missingCID, name: "Missing C")
            let ghost = Fixture.model(id: ghostID, name: "Legacy ghost G")
            let seeds = Fixture.standardSeeds + [missingC, ghost]
            try await Fixture.run(seeds: seeds, unavailableSeedIDs: [Fixture.requestedID, missingCID]) { f in
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                XCTAssertNil(manager.workspace(withID: ghostID), "authority-backed constructor skips legacy ghost")
                manager.workspaces = [ghost]
                let hosts = [WorkspaceLandingView.LayoutStyle.compact, .expanded].map { layout in
                    let host = NSHostingView(rootView: WorkspaceLandingView(
                        workspaceManager: manager, onOpenWorkspace: { _ in }, onManageWorkspaces: {}, onSelectFolder: {},
                        maxRecent: 5, maxWidth: 700, layoutStyle: layout
                    ))
                    host.frame = NSRect(x: 0, y: 0, width: 800, height: 650)
                    return host
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let initialCheckpoint = try await f.awaitCatalogProjection(window)
                let initial = try XCTUnwrap(initialCheckpoint.catalogReceipt)
                XCTAssertEqual(initial.kind, .full)
                let unavailable = try XCTUnwrap(initial.completeness.failure)
                XCTAssertEqual(unavailable.kind, .unavailableMembers([Fixture.requestedID, missingCID]))
                let catalogRevision = await f.runtime.workspaceStore.snapshot().catalogRevision

                /// Latest actual Landing consumption per layout after re-laying out the same hosts.
                @MainActor func landing(
                    _ expected: [UUID], failure: WorkspaceChooserFailure.Kind?, complete: Bool, _ context: String
                ) async throws {
                    try await f.relayout(hosts) {
                        [.compact, .expanded].allSatisfy { layout in
                            chooser.consumed.last { $0.layout == layout }.map {
                                $0.kind == .ready && $0.orderedIDs == expected && $0.failure?.kind == failure
                            } ?? false
                        }
                    }
                    for layout in [WorkspaceChooserConsumption.Layout.compact, .expanded] {
                        let value = try XCTUnwrap(chooser.consumed.last { $0.layout == layout }, context)
                        XCTAssertEqual(value.kind, .ready, "\(context) \(layout)")
                        XCTAssertEqual(value.orderedIDs, expected, "\(context) \(layout)")
                        XCTAssertEqual(value.failure?.kind, failure, "\(context) \(layout)")
                        guard case let .authority(stamp) = value.source else { return XCTFail("\(context): authority rows") }
                        XCTAssertEqual(stamp.isComplete, complete, "\(context) \(layout)")
                    }
                }
                try await landing([Fixture.aardvarkID], failure: unavailable.kind, complete: false, "initial incomplete")
                let afterAcceptance = chooser.consumed.count

                // A later rejected decode (real authority reload) retains the accepted subset and warning.
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                let rejected = WorkspaceChooserFailure.Kind.modelProjection(InjectedDecodeFailure.diagnostic)
                try await landing([Fixture.aardvarkID], failure: rejected, complete: false, "later rejection")

                // Retry after repairing B: the accepted subset gains B; C keeps the warning.
                try f.writeSeedDocument(Fixture.requestedID)
                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery.isRetrying, true)
                await f.awaitCatalogRefresh(window)
                try await f.awaitCatalogProjection(window)
                try await landing(
                    [Fixture.aardvarkID, Fixture.requestedID], failure: .unavailableMembers([missingCID]), complete: false, "B repaired"
                )

                // Retry after repairing C: complete health removes the covered warning.
                try f.writeSeedDocument(missingCID)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                try await f.awaitCatalogProjection(window)
                try await landing(
                    [Fixture.aardvarkID, missingCID, Fixture.requestedID], failure: nil, complete: true, "C repaired"
                )
                let repaired = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(repaired.catalogRevision, catalogRevision, "document recovery needs no catalog mutation")
                XCTAssertEqual(repaired.unavailableWorkspaceIDs, [])
                XCTAssertFalse(chooser.consumed.contains { $0.kind == .ready && $0.orderedIDs.contains(ghostID) }, "G never consumed")
                XCTAssertFalse(
                    chooser.consumed[afterAcceptance...].contains { $0.kind != .ready },
                    "after acceptance, rejection/retry never falls back to loading or row-less failure"
                )
            }
        }

        func testDegradedAndSystemOnlyIncompleteCatalogsNeverRenderHealthyEmpty() async throws {
            @MainActor func assertIncompleteEmpty(
                _ chooser: ChooserRecorder, _ kind: WorkspaceChooserFailure.Kind, _ context: String
            ) throws {
                for query in [
                    WorkspaceChooserQuery.compact(maxRecent: 5),
                    .expanded(collection: .saved, searchText: ""),
                    .expanded(collection: .temporary, searchText: ""),
                    .expanded(collection: .saved, searchText: "none")
                ] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready, "\(context) \(query)")
                    XCTAssertEqual(value.orderedIDs, [], "\(context) \(query)")
                    XCTAssertEqual(value.failure?.kind, kind, "\(context): available-empty keeps the warning")
                    guard case let .authority(stamp) = value.source else { return XCTFail("\(context): authority source") }
                    XCTAssertFalse(stamp.isComplete, "\(context): never healthy empty")
                }
            }
            // Malformed isolated legacy index before startup: aggregate degradation with zero records.
            try await Fixture.run(seeds: [], beforeRuntimeStart: { try $0.writeLegacyIndex(nil) }) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                let degraded = DomainAuthorityHealth.degradedReadOnly(reason: "workspace_index_decode_failed")
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .authorityUnavailable(degraded))
                try assertIncompleteEmpty(chooser, .authorityUnavailable(degraded), "degraded aggregate")

                let repaired = Fixture.model(id: Fixture.aardvarkID, name: "Aardvark")
                try f.writeDocument(repaired)
                try f.writeLegacyIndex([repaired])
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                try await f.awaitCatalogProjection(window)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("repaired aggregate recovers through Retry: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(catalog.workspaces.map(\.id), [Fixture.aardvarkID])
            }
            // Writable aggregate whose only available record is System, with an unavailable member.
            try await Fixture.run(
                seeds: [Fixture.standardSeeds[0], Fixture.standardSeeds[1]], unavailableSeedIDs: [Fixture.aardvarkID]
            ) { f in
                let (window, _, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([Fixture.aardvarkID]))
                try assertIncompleteEmpty(chooser, .unavailableMembers([Fixture.aardvarkID]), "System-only incomplete")
            }
        }

        func testRetryCancellationByStopOrClosePublishesNoArtificialError() async throws {
            // Stop before close: the matching retry returns to idle; rows/identity/version unchanged.
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let idle = manager.workspaceChooserPresentation
                XCTAssertNotNil(idle.failure)
                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery.isRetrying, true)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(manager.workspaceChooserPresentation, idle, "cancellation preserves prior rows, warning, and witnesses")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).recovery, .idle)
            }
            // Close: cancellation runs after closing is marked; nothing publishes afterwards.
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                manager.retryWorkspaceChooser()
                let retrying = manager.workspaceChooserPresentation
                XCTAssertEqual(retrying.failure?.recovery.isRetrying, true)
                let emittedAtClose = chooser.emitted.count
                window.beginClose()
                manager.retryWorkspaceChooser()
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(chooser.emitted.count, emittedAtClose, "no post-close idle/error/retry publication")
                XCTAssertEqual(manager.workspaceChooserPresentation, retrying)
            }
        }
    }
#endif
