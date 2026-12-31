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
        func testFinalPreparationHandoffCannotRefreshItsHealthObservationWitness() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("final preparation held before covering catalog and health observation")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations == 1 {
                        let catalog = await f.runtime.workspaceStore.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: manager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    if preparations == 2 {
                        entered.fire()
                        await gate.wait()
                    }
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let original = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                _ = await f.runtime.workspaceStore.reloadExternalChanges()
                let latest = await f.runtime.workspaceStore.snapshot()
                let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                XCTAssertEqual(degraded.revisions, original.revisions)
                XCTAssertEqual(latest.catalogRevision, catalog.catalogRevision)
                manager.applyDomainAuthorityBaseline(
                    workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                    digest: degraded.document.contentDigest, health: degraded.health,
                    catalogRevision: latest.catalogRevision
                )
                var acceptedHealth: [DomainAuthorityHealth?] = []
                let observation = bridge.projectionObservationPublisherForTesting.sink { event in
                    guard case .applied = event else { return }
                    acceptedHealth.append(manager.catalogPreparationWitness.health[original.document.workspaceID])
                }
                defer { observation.cancel() }
                gate.release()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.publicationSequence, latest.publicationSequence)
                XCTAssertEqual(events.catalogCheckpoints.map(\.publicationSequence), [latest.publicationSequence], "the covered handoff cannot certify the older writable health")
                XCTAssertEqual(acceptedHealth, [degraded.health])
                XCTAssertEqual(preparations, 3, "two preparations use the original budget; the real degraded publication triggers the next projection")
            }
        }

        func testFinalPreparationHandoffRejectsRevokedFullDocumentBaseline() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("final preparation ready before covering reconciliation")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations == 1 {
                        // Force authority-attempt supersession, not the redundant local-edit
                        // decode retry removed by canonical preparation reuse.
                        manager.markWorkspaceDirty(workspaceID: Fixture.aardvarkID)
                        let catalog = await f.runtime.workspaceStore.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: manager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let models = manager.workspaces
                let repair = Task { @MainActor in
                    await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                }
                repair.cancel()
                let reconciled = await repair.value
                XCTAssertFalse(reconciled)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                let resolved = events.resolution(through: catalog.publicationSequence)
                gate.release()
                try await f.wait(resolved)
                XCTAssertEqual(preparations, 2, "a revoked baseline must not authorize a third decode")
                XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                XCTAssertNil(bridge.projectionObservationStateForTesting.checkpoint)
                XCTAssertEqual(manager.workspaces, models)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
            }
        }

        func testPointAdoptedDescendantSurvivesFirstBridgeCatalogPreparation() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let workspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let tab = try XCTUnwrap(workspace.composeTabs.first)
                let title = "Point-adopted descendant before first bridge projection"
                manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: [tab.id]) { _, value in
                    value.name = title
                }
                manager.markWorkspaceDirty(workspaceID: workspace.id)
                let adoptions = catalog.workspaces.map {
                    manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                XCTAssertEqual(manager.workspace(withID: workspace.id)?.composeTabs.first?.name, title)
                XCTAssertEqual(catalog.workspaces.map {
                    manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                }, adoptions)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testCancelledRepairFenceDuringPreparationForcesUnchangedRecordDecode() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("partial decode plan ready before independent repair fence")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    manager.markWorkspaceDirty(workspaceID: Fixture.defaultID)
                    if preparations == 1 {
                        entered.fire()
                        await gate.wait()
                    }
                }
                let added = try await f.commitWorkspace(named: "Repair fence race", window: window, awaitProjection: false)
                try await f.wait(entered)
                var fencedDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    fencedDecodes += 1
                    return NSError(domain: "PreparationFenceRegression", code: 1)
                }
                // This real repair raises its independent fence before observing cancellation.
                // It accepts no catalog and changes no model, dirty counter or publication floor.
                let repair = Task { @MainActor in
                    await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                }
                repair.cancel()
                let reconciled = await repair.value
                XCTAssertFalse(reconciled)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                let readsBeforeRelease = fencedDecodes
                gate.release()
                try await f.awaitCatalogProjection(window)
                XCTAssertGreaterThan(fencedDecodes, readsBeforeRelease, "the pre-fence reuse plan must not certify an unchanged cached member")
                XCTAssertGreaterThan(preparations, 1)
                XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
                XCTAssertNotNil(manager.workspace(withID: added.id))
            }
        }

        func testPointAuthorityOutcomeInvalidatesPreparationWithoutPublishingModels() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                await manager.awaitInitialized()
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12060)
                let initial = await client.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let record = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                var changed = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                changed.currentPromptText = "A peer's canonical working edit"
                let outcome = try await client.replaceWorkingFailClosed(
                    changed, fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                let latest = await client.snapshot()
                let canonical = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == changed.id })
                let witness = manager.catalogPreparationWitness
                let models = manager.workspaces
                let reconciliation = manager.domainCatalogReconciliationGeneration
                manager.applyDomainAuthorityBaseline(
                    workspaceID: changed.id, revisions: canonical.revisions,
                    digest: canonical.document.contentDigest, health: canonical.health,
                    catalogRevision: latest.catalogRevision
                )
                XCTAssertEqual(manager.workspaces, models, "a point outcome has not adopted the peer's full document")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, reconciliation)
                XCTAssertEqual(manager.catalogPreparationWitness.publicationSerial, witness.publicationSerial)
                XCTAssertNil(manager.qualifiedDomainWorkspaceDescendant(canonical), "point revision knowledge must never certify an unadopted document")
                XCTAssertNotEqual(manager.catalogPreparationWitness, witness, "revision/digest knowledge invalidates suspended cache reuse independently")
            }
        }

        func testLargePreparedDocumentPreservesBytesCASAndDurableSelectedTab() async throws {
            try await Fixture.run { f in
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12061)
                let initial = await client.snapshot()
                let record = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                var workspace = try XCTUnwrap(f.decoded(initial).first { $0.id == Fixture.aardvarkID })
                let date = Date(timeIntervalSince1970: 1_234_567_890)
                workspace.composeTabs = (0 ..< 1603).map { index in
                    ComposeTabState(name: "Session \(index)", lastModified: date, promptText: String(repeating: "immutable preparation ", count: 48))
                }
                workspace.activeComposeTabID = workspace.composeTabs[1100].id
                let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspace, fileURL: record.document.fileURL)
                let reference = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: record.document.fileURL)
                XCTAssertEqual(document.documentBytes, reference.documentBytes)
                XCTAssertEqual(document.contentDigest, reference.contentDigest)
                let saved = try await client.saveFailClosed(
                    document, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(saved.working?.disposition, .applied)
                XCTAssertEqual(saved.saved?.disposition, .applied)
                let durable = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: Data(contentsOf: record.document.fileURL), fileURL: record.document.fileURL
                )
                XCTAssertEqual(durable.composeTabs, workspace.composeTabs)
                XCTAssertEqual(durable.activeComposeTabID, workspace.activeComposeTabID)
                let stale = try await client.replaceWorkingFailClosed(
                    reference, expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(stale.disposition, .conflict, "prepared bytes must not bypass the original CAS baseline")
                XCTAssertEqual(try Data(contentsOf: record.document.fileURL), document.documentBytes)
            }
        }

        func testCatalogPreparationRunsOffMainAndKeepsInitialAuthorityMembership() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread, "the real catalog decoder must not run on main")
                    preparations += 1
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                XCTAssertGreaterThan(preparations, 0)
                XCTAssertTrue(Fixture.standardIDs.isSubset(of: Set(manager.workspaces.map(\.id))))
            }
        }

        func testLocalEditDuringCatalogPreparationIsNotRolledBackByPreparedOverlay() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let original = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let tab = try XCTUnwrap(original.composeTabs.first)
                let gate = f.makeGate()
                let entered = Signal("real decode completed before main-actor application")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread)
                    preparations += 1
                    if preparations == 1 {
                        entered.fire()
                        await gate.wait()
                    }
                }
                let added = try await f.commitWorkspace(named: "Preparation race", window: window, awaitProjection: false)
                try await f.wait(entered)
                let title = "Local edit while CPU preparation was suspended"
                XCTAssertEqual(manager.updateComposeTabPresentation(workspaceID: original.id, tabIDs: [tab.id]) { _, value in
                    value.name = title
                }, [tab.id])
                manager.markWorkspaceDirty(workspaceID: original.id)
                gate.release()
                try await f.awaitCatalogProjection(window)
                XCTAssertEqual(preparations, 1, "a current local descendant needs no authority refetch or repeated canonical decode")
                XCTAssertEqual(manager.workspace(withID: original.id)?.composeTabs.first?.name, title)
                XCTAssertNotNil(manager.workspace(withID: added.id))
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testStoppedCatalogPreparationCannotPublishOrCreditItsOldRun() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("initial projection prepared but not applied")
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread)
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let emissions = chooser.emitted.count
                bridge.stop()
                gate.release()
                await bridge.stopAndJoinForTesting()
                XCTAssertEqual(chooser.emitted.count, emissions)
                XCTAssertEqual(manager.workspaceChooserPresentation, .loading)
                XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                XCTAssertNil(bridge.projectionObservationStateForTesting.checkpoint)
            }
        }

        // MARK: 1. Empty-window startup & bridge checkpoint lifecycle

        func testUntouchedWindowStartsEmptyWithoutDefaultSwitch() async throws {
            // Aardvark sorts before legacy Default in the runtime catalog: neither is auto-selected.
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let projectionObserver = f.projectionObserver(for: window)
                let (route, recorder) = f.makeRecordedRoute(for: window)
                let routeStart = recorder.routes.count
                route.evaluateInitialRouteIfNeeded()
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
                XCTAssertTrue(manager.isInitialized)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertNil(manager.activeWorkspaceSwitch)

                let zeroCheckpoint = await projectionObserver.waitForProjection(afterGeneration: 0, through: 0)
                XCTAssertNotNil(zeroCheckpoint, "Sequence zero must still require a real bridge application")
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertTrue(Fixture.standardIDs.isSubset(of: Set(manager.workspaces.map(\.id))))
                try await f.acknowledgeRouteConsumption(recorder)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
                f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "after catalog projection")

                // Bridge checkpoint journeys: timeout, caller cancellation, stop, and restart.
                let applied = try XCTUnwrap(f.projectionState(for: window).checkpoint)
                XCTAssertEqual(applied.generation, f.projectionState(for: window).generation)
                let unsatisfiable = UInt64.max - 1
                let timedOut = await projectionObserver.waitForProjection(
                    afterGeneration: unsatisfiable, timeout: .milliseconds(50)
                )
                XCTAssertNil(timedOut, "A deadline resolves an unsatisfied wait with nil")
                XCTAssertEqual(projectionObserver.pendingWaiterCount, 0)
                let cancelledWait = f.startOwned {
                    await projectionObserver.waitForProjection(afterGeneration: unsatisfiable, timeout: .seconds(30))
                }
                try await f.awaitPendingProjectionWaiter(projectionObserver)
                cancelledWait.cancel()
                let cancelledResult = await cancelledWait.value
                XCTAssertNil(cancelledResult, "A registered waiter resolves nil on caller cancellation")
                let stoppedWait = f.startOwned {
                    await projectionObserver.waitForProjection(afterGeneration: unsatisfiable, timeout: .seconds(30))
                }
                try await f.awaitPendingProjectionWaiter(projectionObserver)
                let generation = f.projectionState(for: window).generation
                await window.joinDomainWorkspaceBridgeForTesting()
                let stoppedResult = await stoppedWait.value
                XCTAssertNil(stoppedResult, "Stop resolves a registered wait unsuccessfully")
                XCTAssertEqual(projectionObserver.pendingWaiterCount, 0)
                XCTAssertNil(f.projectionState(for: window).checkpoint, "Stop clears checkpoint validity")
                XCTAssertEqual(f.projectionState(for: window).generation, generation)
                window.restartDomainWorkspaceProjectionForTesting()
                let restartedCheckpoint = await projectionObserver.waitForProjection(
                    afterGeneration: generation, timeout: .seconds(15)
                )
                let restarted = try XCTUnwrap(restartedCheckpoint)
                XCTAssertNotEqual(restarted.runID, applied.runID, "A restarted incarnation is not credited to the old run")
                XCTAssertGreaterThan(restarted.generation, generation, "Generation stays monotonic across stop/start")
                XCTAssertNil(manager.activeWorkspaceID)
            }
        }

        // MARK: 2. Explicit intent retires pending restore

        func testExplicitOpenRetiresQueuedRestoreWhileCatalogIsHeld() async throws {
            // Explicit intent retires a queued, not-yet-dispatched restore (successful and rejected).
            for rejectsExplicitTarget in [false, true] {
                try await Fixture.run { f in
                    let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(snapshot)
                    manager.workspaces = models
                    let recorder = f.makeRecorder(manager: manager)
                    let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                    var completions = 0
                    window.applyWindowRestoreEntry(entry) { completions += 1 }
                    XCTAssertEqual(completions, 0)
                    if rejectsExplicitTarget {
                        manager.setActiveConsolidatedRestoreProtectionForTesting(Fixture.aardvarkID, isProtected: true)
                    }
                    let explicitTarget = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    let result = await manager.requestWorkspaceSwitch(to: explicitTarget)
                    XCTAssertEqual(completions, 1, "Pending restore completes once without dispatch")
                    XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                    manager.setActiveConsolidatedRestoreProtectionForTesting(Fixture.aardvarkID, isProtected: false)
                    window.restartDomainWorkspaceProjectionForTesting()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    try await f.acknowledgeWindowObservers(window)
                    XCTAssertEqual(completions, 1)
                    XCTAssertFalse(recorder.emittedIDs.contains(Fixture.requestedID), "Restore never dispatched")
                    if rejectsExplicitTarget {
                        guard case .blocked = result else { return XCTFail("Expected blocked, got \(result)") }
                        XCTAssertNil(manager.activeWorkspaceID)
                        XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                        XCTAssertEqual(
                            window.sessionCaptureCandidate().entry?.workspaceID,
                            Fixture.requestedID
                        )
                    } else {
                        XCTAssertTrue(result.didSwitch, "\(result)")
                        XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID)
                        XCTAssertNil(window.protectedRestoreEntryForTesting)
                    }
                }
            }
        }

        func testWindowCloseJoinsPublishedGitDataRootsBeforeTheirUIHandoff() async throws {
            // Include a cancelled predecessor: a later switch must not erase its cleanup owner.
            for loadCount in [1, 2] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    let files = window.workspaceFilesViewModel
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let targets = try [Fixture.requestedID, Fixture.aardvarkID].prefix(loadCount).map {
                        try XCTUnwrap(manager.workspace(withID: $0))
                    }
                    let paths = targets.map { manager.gitDataDirectory(for: $0).path }
                    let entered = paths.map { Signal("store published git-data root before UI handoff: \($0)") }
                    let gate = f.makeGate()
                    var stores: [UUID: WorkspaceFileContextStore] = [:]
                    manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                        guard let index = targets.firstIndex(where: { $0.id == workspaceID }) else { return }
                        let store = files.workspaceFileContextStore
                        stores[workspaceID] = store
                        let expectedPath = paths[index]
                        let signal = entered[index]
                        await store.setRootLoadWillReturnHandlerForTesting { path, _ in
                            guard path == expectedPath else { return }
                            await Task { @MainActor in
                                await gate.wait { signal.fire() }
                            }.value
                        }
                    }
                    defer { manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil) }
                    for (index, target) in targets.enumerated() {
                        let result = await manager.requestWorkspaceSwitch(to: target)
                        XCTAssertTrue(result.didSwitch, "\(result)")
                        try await f.wait(entered[index])
                        let store = try XCTUnwrap(stores[target.id])
                        let published = await store.roots()
                        XCTAssertEqual(published.map(\.standardizedFullPath), [paths[index]])
                    }
                    XCTAssertTrue(files.rootFolders.isEmpty, "the published roots have not reached their UI owner")

                    let joining = Signal("window teardown joins every post-switch load")
                    let finished = Signal("window teardown completed")
                    var joinedCount: Int?
                    manager.postSwitchGitDataLoadShutdownWillJoinForTesting = { count in
                        joinedCount = count
                        joining.fire()
                    }
                    defer { manager.postSwitchGitDataLoadShutdownWillJoinForTesting = nil }
                    let close = f.startOwned {
                        await window.tearDown()
                        f.markTornDown(window)
                        finished.fire()
                    }
                    try await f.wait(joining)
                    XCTAssertEqual(joinedCount, loadCount, "cancelled predecessors retain their task owner")
                    XCTAssertEqual(finished.count, 0, "teardown cannot finish ahead of owned root cleanup")
                    gate.release()
                    await close.value
                    for store in stores.values {
                        await store.setRootLoadWillReturnHandlerForTesting(nil)
                        let remaining = await store.roots()
                        XCTAssertTrue(remaining.isEmpty, "cancelled loads must unload their exact published roots")
                    }
                    XCTAssertTrue(files.rootFolders.isEmpty, "closing must not publish a late UI root")
                    await manager.ensureGitDataRootLoadedForActiveWorkspace(reason: "closed-window regression")
                    for store in stores.values {
                        let afterLateRequest = await store.roots()
                        XCTAssertTrue(afterLateRequest.isEmpty, "a closed window cannot admit a new git-data load")
                    }
                }
            }
        }

        // MARK: 3. Never-established projection policy

        func testNeverEstablishedProjectionNeverAutoSelectsWorkspace() async throws {
            try await Fixture.run(seeds: []) { f in
                let aardvark = Fixture.model(id: Fixture.aardvarkID, name: "Aardvark")
                let requested = Fixture.model(id: Fixture.requestedID, name: "Z requested")
                let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)

                let manager = f.makeManager()
                f.project(manager, [aardvark, system, requested], preferred: aardvark.id)
                XCTAssertNil(manager.activeWorkspaceID, "Never-established projection stays empty")
                XCTAssertFalse(manager.hasEstablishedWorkspaceSelectionForTesting)
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Set([aardvark.id, system.id, requested.id]))

                f.projectMetadata(manager, [aardvark, system, requested])
                XCTAssertNil(manager.activeWorkspaceID, "Metadata projection never invents a first selection")
                XCTAssertFalse(manager.hasEstablishedWorkspaceSelectionForTesting)

                let closing = f.makeManager()
                closing.prepareForWindowClose()
                f.project(closing, [aardvark, system])
                XCTAssertNil(closing.activeWorkspaceID)
            }
        }

        // MARK: 4. Established-selection loss returns to empty window

        func testProjectionClearsEstablishedSelectionLossToEmptyWindow() async throws {
            try await Fixture.run(seeds: []) { f in
                let aardvark = Fixture.model(id: Fixture.aardvarkID, name: "Aardvark")
                let requested = Fixture.model(id: Fixture.requestedID, name: "Z requested")
                let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
                var consolidatedRequested = requested
                consolidatedRequested.consolidatedIntoWorkspaceID = Fixture.aardvarkID

                @MainActor
                func establishedManager(coordinator: WorkspaceActivityCoordinator? = nil) -> WorkspaceManagerViewModel {
                    let manager = f.makeManager(coordinator: coordinator)
                    f.project(manager, [requested, aardvark])
                    XCTAssertNil(manager.activeWorkspaceID)
                    XCTAssertFalse(manager.hasEstablishedWorkspaceSelectionForTesting)
                    manager.activeWorkspace = manager.workspace(withID: requested.id)
                    XCTAssertTrue(manager.hasEstablishedWorkspaceSelectionForTesting)
                    XCTAssertEqual(manager.activeWorkspaceID, requested.id)
                    return manager
                }

                var manager = establishedManager()
                f.project(manager, [aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "omitted established ID clears to empty window")

                manager = establishedManager()
                manager.activeWorkspace = nil
                XCTAssertTrue(manager.hasEstablishedWorkspaceSelectionForTesting, "nil never erases history")
                f.project(manager, [aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "explicitly cleared selection stays empty")

                manager = establishedManager()
                f.project(manager, [consolidatedRequested, aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "consolidated active record clears to empty window")

                manager = establishedManager()
                manager.setActiveConsolidatedRestoreProtectionForTesting(requested.id, isProtected: true)
                f.project(manager, [requested, aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "pending-restore active record clears to empty window")
                manager.setActiveConsolidatedRestoreProtectionForTesting(requested.id, isProtected: false)

                manager = establishedManager()
                f.project(manager, [aardvark, requested], dirty: [requested.id], preferred: requested.id)
                XCTAssertEqual(manager.activeWorkspaceID, requested.id, "dirty current preserved")

                manager = establishedManager()
                f.project(manager, [aardvark, requested], dirty: [aardvark.id], preferred: aardvark.id)
                XCTAssertEqual(manager.activeWorkspaceID, requested.id, "dirty non-current preferred rejected")

                manager = establishedManager()
                f.project(manager, [aardvark, requested], preferred: aardvark.id)
                XCTAssertEqual(manager.activeWorkspaceID, aardvark.id, "clean preferred adopted")

                manager = establishedManager()
                f.project(manager, [aardvark, system], preferred: system.id)
                XCTAssertNil(manager.activeWorkspaceID, "legacy System workspace is never adopted")
            }
        }

        // MARK: 6. Queued restore after startup

        func testWorkspaceColorsRestoreAcrossThirtyFiveWindows() async throws {
            let colors = WorkspaceColor.allCases.map { Optional($0.rawValue) } + [nil, "future-color"]
            let coloredSeeds = colors.enumerated().map { index, color in
                let suffix = String(format: "%012d", index + 100)
                let id = UUID(uuidString: "C0100000-0000-0000-0000-" + suffix)!
                var model = Fixture.model(id: id, name: "Color fixture \(index)")
                model.color = color
                return model
            }
            let seeds = Fixture.standardSeeds.filter(\.isSystemWorkspace) + coloredSeeds
            let targets = coloredSeeds + coloredSeeds + [coloredSeeds[0], coloredSeeds[6], coloredSeeds[13]]
            XCTAssertEqual(targets.count, 35)
            try await Fixture.run(seeds: seeds) { f in
                let restores = targets.map { target in
                    let window = f.makeWindow()
                    let completion = Signal("workspace color restore for window \(window.windowID)")
                    window.applyWindowRestoreEntry(f.restoreEntry(for: target.id, window: window)) {
                        completion.fire()
                    }
                    return (window, completion, target)
                }
                for (window, completion, target) in restores {
                    try await f.wait(completion)
                    try await f.acknowledgeWindowObservers(window)
                    let resolved = Signal("coherent workspace color for window \(window.windowID)")
                    if window.workspaceAccent.state.workspaceID != target.id {
                        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
                            if window.workspaceAccent.state.workspaceID == target.id { resolved.fire() }
                        }
                        defer { window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil) }
                        try await f.wait(resolved)
                    }
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.color, target.color)
                    XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: target.workspaceColor))
                    XCTAssertTrue(window.displayedWindowTitle.contains(target.name))
                }
                let (writer, _, edited) = try XCTUnwrap(restores.first)
                let saved = Signal("workspace color saved")
                let changes = NotificationCenter.default.publisher(for: .workspaceListDidChange)
                    .filter { $0.userInfo?["managerID"] is UUID }
                    .first().sink { _ in saved.fire() }
                defer { changes.cancel() }
                writer.workspaceManager.setWorkspaceColor(edited, color: .blue)
                try await f.wait(saved)
                for (window, _, target) in restores {
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let expected = target.id == edited.id ? WorkspaceColor.blue : target.workspaceColor
                    let resolved = Signal("workspace color after peer save for window \(window.windowID)")
                    if window.workspaceAccent.state.color != expected {
                        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
                            if window.workspaceAccent.state.color == expected { resolved.fire() }
                        }
                        defer { window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil) }
                        try await f.wait(resolved)
                    }
                    XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: expected))
                }
                for target in coloredSeeds {
                    let document = try Data(contentsOf: f.workspaceURL(for: target))
                    let persisted = try JSONDecoder().decode(WorkspaceModel.self, from: document)
                    XCTAssertEqual(persisted.color, target.id == edited.id ? "blue" : target.color)
                }
            }
        }

        func testQueuedRestoreWaitsForAcceptedCatalogAfterInitializationWithRecoveryTwinInStaleIndex() async throws {
            var recovery = Fixture.model(id: Fixture.namesakeID, name: "Z requested")
            recovery.consolidatedIntoWorkspaceID = Fixture.requestedID
            let seeds = Fixture.standardSeeds + [recovery]
            try await Fixture.run(seeds: seeds) { f in
                let system = try XCTUnwrap(seeds.first { $0.isSystemWorkspace })
                try f.writeLegacyIndex([system, recovery])
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID))
                XCTAssertNil(manager.workspace(withID: recovery.id), "authority-backed init skips stale legacy index")

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("catalog-gated restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                await manager.awaitInitialized()
                try await f.acknowledgeWindowObservers(window)
                XCTAssertTrue(manager.isInitialized)
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)
                XCTAssertEqual(restored.count, 0)
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)

                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                XCTAssertNil(window.protectedRestoreEntryForTesting)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertEqual(try f.legacyIDs(), [system.id, recovery.id])
            }
        }

        /// A registered window whose catalog fails before acceptance must not hold the run-wide
        /// restore persistence gate, while its saved identity stays protected and still restores
        /// if a catalog is later accepted. The gate mirrors `WindowStatesManager`'s completion.
        func testCatalogFailureReleasesRestorePersistenceGateButKeepsIdentityWaiting() async throws {
            try await Fixture.run { f in
                let failed = f.makeWindow()
                let failedManager = failed.workspaceManager
                let healthy = f.makeWindow()
                await failed.joinDomainWorkspaceBridgeForTesting()
                await failedManager.awaitInitialized()
                await healthy.workspaceManager.awaitInitialized()
                try await f.awaitCatalogProjection(healthy)
                XCTAssertFalse(failedManager.hasAcceptedDomainCatalogForRestoration)

                var gate = WindowSessionRestorePersistenceGate()
                gate.beginRestoreSessionLoad()
                gate.finishRestoreSessionLoad(pendingEntryCount: 2)
                let failedDone = Signal("failed catalog releases its restore obligation")
                let healthyDone = Signal("healthy restore completion")
                for (window, done) in [(failed, failedDone), (healthy, healthyDone)] {
                    let windowID = window.windowID
                    gate.consumePendingRestoreEntry()
                    gate.beginRestoringWindow(windowID)
                    let target = window === failed ? Fixture.requestedID : Fixture.aardvarkID
                    window.applyWindowRestoreEntry(f.restoreEntry(for: target, window: window)) {
                        gate.finishRestoringWindow(windowID)
                        done.fire()
                    }
                }
                try await f.wait(healthyDone)
                XCTAssertEqual(healthy.workspaceManager.activeWorkspaceID, Fixture.aardvarkID)
                XCTAssertFalse(gate.shouldPersistNow(reason: "unrelated session change"))
                XCTAssertEqual(failedDone.count, 0, "an unresolved catalog still waits")

                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(failedManager.reportDomainCatalogFailure(
                    .catalogChangedDuringRefresh, snapshot: catalog, attempt: failedManager.beginDomainCatalogAttempt()
                ))
                try await f.wait(failedDone)
                try await f.acknowledgeWindowObservers(failed)
                XCTAssertFalse(gate.isRestoreInProgress, "a failed catalog cannot hold session persistence for the run")
                XCTAssertEqual(gate.takeFlushableDeferredReason(), "unrelated session change")
                XCTAssertTrue(gate.shouldPersistNow(reason: "termination"))
                XCTAssertTrue(failed.hasPendingRestoreEntryForTesting, "failure releases the obligation, not the entry")
                XCTAssertEqual(failed.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                XCTAssertEqual(failed.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
                XCTAssertNotEqual(failedManager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertNil(failedManager.pendingWorkspaceSwitchBlockedNotice, "failure is not reported as absence")

                let switched = Signal("recovered catalog dispatches the waiting restore")
                let observation = failedManager.events.activeWorkspaceIDChanges.sink { id in
                    if id == Fixture.requestedID { switched.fire() }
                }
                failed.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(failed)
                try await f.wait(switched)
                observation.cancel()
                try await f.acknowledgeWindowObservers(failed)
                XCTAssertFalse(failed.hasPendingRestoreEntryForTesting)
                XCTAssertNil(failed.protectedRestoreEntryForTesting)
                XCTAssertEqual(failedDone.count, 1, "the released completion is never invoked again")
                XCTAssertEqual(healthyDone.count, 1)
            }
        }

        /// A reconciliation fence raised after a dispatch is enqueued, but before its task runs, is
        /// temporary unreadiness rather than absence: the entry waits for the next acceptance.
        func testReconciliationFenceBetweenEnqueueAndDispatchKeepsRestorePending() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCatalogProjection(window)
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)

                let restored = Signal("fenced restore completion")
                window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: window)) {
                    restored.fire()
                }
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting, "enqueueing a dispatch does not claim it")
                // No suspension between enqueue and the fence: the dispatch task has not run yet.
                manager.replaceWorkspacesFromUnacceptedImport(models)
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 0)
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice, "no premature unavailable notice")

                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                XCTAssertNil(window.protectedRestoreEntryForTesting)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
            }
        }

        func testQueuedRestoreRechecksPendingAcceptanceBeforeTaskStarts() async throws {
            for closes in [false, true] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await window.joinDomainWorkspaceBridgeForTesting()
                    window.restartDomainWorkspaceProjectionForTesting()
                    try await f.awaitCatalogProjection(window)
                    await manager.awaitInitialized()
                    var completions = 0
                    window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: window)) {
                        completions += 1
                    }
                    XCTAssertTrue(window.hasPendingRestoreEntryForTesting, "enqueue must not consume the acceptance")
                    let newest = Signal("newest acceptance or close")
                    if closes {
                        window.beginClose()
                        newest.fire()
                    } else {
                        window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.aardvarkID, window: window)) {
                            newest.fire()
                        }
                    }
                    XCTAssertEqual(completions, 1)
                    try await f.wait(newest)
                    try await f.acknowledgeWindowObservers(window)
                    XCTAssertEqual(completions, 1)
                    XCTAssertNotEqual(manager.activeWorkspaceID, Fixture.requestedID)
                    if !closes { XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID) }
                }
            }
        }

        func testFailedWorkspaceAssignmentReleasesOversightDiscoveryForRestoredWindow() async throws {
            try await Fixture.run { f in
                let restored = f.makeWindow()
                let unassigned = f.makeWindow()
                let windows = WindowStatesManager.makeForTesting(windowSessionFileURL: f.base.appendingPathComponent("windows.json"))
                windows.allWindows = [restored, unassigned]
                defer { windows.allWindows = [] }

                let ready = Signal("workspace restored")
                restored.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: restored)) { ready.fire() }
                try await f.wait(ready)
                XCTAssertEqual(restored.workspaceManager.activeWorkspaceID, Fixture.requestedID)
                try await AsyncTestWait.waitUntil("restored workspace discovery completed") {
                    restored.agentModeViewModel.agentSessionLinkDiscoveryState.isComplete
                }

                let failed = Signal("missing workspace restore finished")
                unassigned.applyWindowRestoreEntry(f.restoreEntry(for: UUID(), window: unassigned)) { failed.fire() }
                XCTAssertTrue(windows.sessionLinkHost.agentSessionLinkDiscoveryStates().contains { !$0.isComplete })
                try await f.wait(failed)
                XCTAssertNil(unassigned.workspaceManager.activeWorkspaceID)
                XCTAssertEqual(unassigned.agentModeViewModel.agentSessionLinkDiscoveryState.epoch.generation, 0)

                let discovery = windows.sessionLinkHost.agentSessionLinkDiscoveryStates()
                XCTAssertEqual(discovery.map(\.epoch.windowID), [restored.windowID])
                XCTAssertTrue(discovery.allSatisfy(\.isComplete))
            }
        }

        func testMissingSavedWorkspaceIDNeverSubstitutesMatchingPathOrName() async throws {
            for matchesPath in [false, true] {
                for isRecovery in [false, true] {
                    var twin = Fixture.model(id: Fixture.namesakeID, name: "Saved project")
                    twin.consolidatedIntoWorkspaceID = isRecovery ? Fixture.requestedID : nil
                    let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
                    try await Fixture.run(seeds: [system, twin], beforeRuntimeStart: { f in
                        let root = f.base.appendingPathComponent("repo", isDirectory: true)
                        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                        var rootedTwin = twin
                        rootedTwin.repoPaths = [root.path]
                        try f.writeDocument(rootedTwin)
                    }) { f in
                        let window = f.makeWindow()
                        let manager = window.workspaceManager
                        await manager.awaitInitialized()
                        try await f.awaitCatalogProjection(window)
                        XCTAssertNil(manager.workspace(withID: Fixture.requestedID))
                        XCTAssertNotNil(manager.workspace(withID: twin.id))

                        let entry = f.restoreEntry(
                            for: Fixture.requestedID, window: window,
                            workspaceName: matchesPath ? "Previous project name" : twin.name,
                            primaryRepoPath: matchesPath ? f.base.appendingPathComponent("repo").path : nil
                        )
                        let restored = Signal("missing identity restore completion")
                        window.applyWindowRestoreEntry(entry) { restored.fire() }
                        try await f.wait(restored)
                        try await f.acknowledgeWindowObservers(window)

                        XCTAssertEqual(restored.count, 1)
                        XCTAssertNil(manager.activeWorkspaceID)
                        XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                        XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, entry.workspaceID)
                        let captured = try XCTUnwrap(window.sessionCaptureCandidate().entry)
                        XCTAssertEqual(captured.workspaceID, entry.workspaceID)
                        XCTAssertEqual(captured.workspaceName, entry.workspaceName)
                        XCTAssertEqual(captured.primaryRepoPath, entry.primaryRepoPath)
                        let issue = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue)
                        XCTAssertEqual(issue.operation, "window_restore")
                        XCTAssertEqual(issue.workspaceID, entry.workspaceID)
                        XCTAssertFalse(try XCTUnwrap(issue.diagnostic).isEmpty)
                        let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
                        XCTAssertTrue(try notice.message.contains(XCTUnwrap(entry.workspaceName)))
                        XCTAssertTrue(notice.message.contains(Fixture.requestedID.uuidString))
                    }
                }
            }
        }

        func testUnavailableSavedWorkspaceIDReportsFailureAndPreservesRestoreEntry() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCatalogProjection(window)
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertFalse(manager.isWorkspaceAvailableForWindowRestoration(Fixture.requestedID))
                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("unavailable identity restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)

                XCTAssertEqual(restored.count, 1)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.operation, "window_restore")
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.workspaceID, Fixture.requestedID)
                let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertTrue(notice.message.contains(Fixture.requestedID.uuidString))
            }
        }

        func testLegacySystemRestoreEntryIsSkippedCleanly() async throws {
            for exists in [false, true] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCatalogProjection(window)
                    let systemID = exists ? Fixture.defaultID : UUID()
                    let entry = f.restoreEntry(
                        for: systemID, window: window, workspaceName: "Default", isSystemWorkspace: true
                    )
                    let restored = Signal("legacy system restore skipped")
                    window.applyWindowRestoreEntry(entry) { restored.fire() }
                    try await f.wait(restored)
                    try await f.acknowledgeWindowObservers(window)

                    XCTAssertEqual(restored.count, 1)
                    XCTAssertNil(manager.activeWorkspaceID)
                    XCTAssertNil(window.protectedRestoreEntryForTesting)
                    XCTAssertNil(window.sessionCaptureCandidate().entry)
                    XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                }
            }
        }

        func testRestoreExcludesRecoveryCopiesAndAmbiguousLegacyMatches() async throws {
            enum Scenario: CaseIterable {
                case legacyUnique, legacyAmbiguous, legacyPathUnique, legacyPathAmbiguous, legacyRecoveryOnly, savedRecoveryID
            }
            for scenario in Scenario.allCases {
                let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
                let live = Fixture.model(id: Fixture.requestedID, name: "Shared project")
                let matchesPath = scenario == .legacyPathUnique || scenario == .legacyPathAmbiguous
                let isAmbiguous = scenario == .legacyAmbiguous || scenario == .legacyPathAmbiguous
                var twin = Fixture.model(
                    id: Fixture.namesakeID,
                    name: scenario == .legacyPathAmbiguous ? "Other project at the same root" : live.name
                )
                twin.consolidatedIntoWorkspaceID = isAmbiguous ? nil : live.id
                let candidates = scenario == .legacyRecoveryOnly ? [twin] : [twin, live]
                try await Fixture.run(seeds: [system] + candidates, beforeRuntimeStart: { f in
                    guard matchesPath else { return }
                    let root = f.base.appendingPathComponent("repo", isDirectory: true)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    for var candidate in candidates {
                        candidate.repoPaths = [root.path]
                        try f.writeDocument(candidate)
                    }
                }) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCatalogProjection(window)
                    let entry = f.restoreEntry(
                        for: scenario == .savedRecoveryID ? twin.id : nil,
                        window: window, workspaceName: live.name,
                        primaryRepoPath: matchesPath ? f.base.appendingPathComponent("repo").path : nil
                    )
                    let restored = Signal("legacy or recovery identity restore completion")
                    window.applyWindowRestoreEntry(entry) { restored.fire() }
                    try await f.wait(restored)
                    try await f.acknowledgeWindowObservers(window)

                    XCTAssertEqual(restored.count, 1)
                    if scenario == .legacyUnique || scenario == .legacyPathUnique {
                        XCTAssertEqual(manager.activeWorkspaceID, live.id)
                        XCTAssertNil(window.protectedRestoreEntryForTesting)
                        XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                    } else {
                        XCTAssertNil(manager.activeWorkspaceID)
                        let protected = try XCTUnwrap(window.protectedRestoreEntryForTesting)
                        XCTAssertEqual(protected.workspaceID, entry.workspaceID)
                        XCTAssertEqual(protected.workspaceName, entry.workspaceName)
                        XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceName, entry.workspaceName)
                        XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.operation, "window_restore")
                        let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
                        XCTAssertTrue(notice.message.contains(live.name))
                    }
                }
            }
        }

        func testLegacyManagerRestorationDoesNotWaitForDomainCatalog() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager(withAuthority: false)
                await manager.awaitInitialized()
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertTrue(manager.isWorkspaceAvailableForWindowRestoration(Fixture.requestedID))
            }
        }

        func testQueuedRestoreRunsAfterInitialCatalogProjectionCompletes() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                let (route, routeRecorder) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID, "armed at acceptance")
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.requestedID,
                    "nil-active capture re-emits the protected entry"
                )
                XCTAssertEqual(restored.count, 0, "No restore before accepted catalog")
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)

                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                try await f.wait(restored)
                try await f.acknowledgeRouteConsumption(routeRecorder)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertEqual(route.rootRoute, .main)
                XCTAssertNil(window.protectedRestoreEntryForTesting)
                // This composition fixture deliberately never registers a window manager.
                // Durable capture needs a qualified assignment; selection alone cannot invent it.
                XCTAssertNil(window.sessionCaptureCandidate().entry)
                window.setWorkspaceInstanceAssignment(.init(workspaceID: Fixture.requestedID, number: 1))
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.requestedID,
                    "successful selection captures its target"
                )

                _ = try await f.commitWorkspace(named: "Later user record", window: window)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID, "Projection preserves active selection")
            }
        }

        /// A selection published before a restore acceptance must not release that acceptance's
        /// protection, even when the window's observer delivers the selection afterwards.
        func testSelectionPublishedBeforeRestoreAcceptanceKeepsItsProtection() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                try await f.awaitCatalogProjection(window)
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                // Hold restore dispatch behind an unaccepted import fence while models are present.
                manager.replaceWorkspacesFromUnacceptedImport(models)
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)

                // Publish a real selection and accept a restore in the same MainActor turn, so the
                // observer's RunLoop delivery lands after the acceptance. The setter publishes
                // synchronously; a requested switch suspends and could let the observer drain first.
                manager.activeWorkspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                // Unregistered fixture: install the otherwise manager-owned coherent assignment.
                window.setWorkspaceInstanceAssignment(.init(workspaceID: Fixture.aardvarkID, number: 1))
                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)
                try await f.acknowledgeWindowObservers(window)

                XCTAssertEqual(
                    window.protectedRestoreEntryForTesting?.workspaceID,
                    Fixture.requestedID,
                    "A late-delivered pre-acceptance selection keeps the newer protection"
                )
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.aardvarkID,
                    "Protection never overrides a real live selection"
                )

                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertNil(window.protectedRestoreEntryForTesting, "Post-acceptance selection releases protection")
                XCTAssertNil(window.workspaceInstanceNumber(for: Fixture.requestedID))
                XCTAssertNil(window.sessionCaptureCandidate().entry, "a settled unregistered restore cannot retain outgoing identity")
                window.setWorkspaceInstanceAssignment(.init(workspaceID: Fixture.requestedID, number: 1))
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
            }
        }

        /// A displaced completion runs after the newer acceptance is installed, so reentrant
        /// acceptance or close sees it, and every acceptance completes exactly once.
        func testDisplacedRestoreCompletionReentrancy() async throws {
            for reentrantClose in [false, true] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    await window.joinDomainWorkspaceBridgeForTesting()

                    var log: [String] = []
                    let reentrantID = UUID()
                    window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: window)) {
                        log.append("A")
                        XCTAssertEqual(
                            window.protectedRestoreEntryForTesting?.workspaceID,
                            Fixture.aardvarkID,
                            "Newer acceptance is visible to the displaced completion"
                        )
                        if reentrantClose {
                            window.beginClose()
                        } else {
                            window.applyWindowRestoreEntry(f.restoreEntry(for: reentrantID, window: window)) {
                                log.append("B")
                            }
                        }
                    }
                    window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.aardvarkID, window: window)) {
                        log.append("C")
                    }

                    XCTAssertEqual(log, ["A", "C"], "Displaced C completes once, by reentrant displacement or close")
                    XCTAssertEqual(window.hasPendingRestoreEntryForTesting, !reentrantClose)
                    XCTAssertEqual(
                        window.protectedRestoreEntryForTesting?.workspaceID,
                        reentrantClose ? Fixture.aardvarkID : reentrantID,
                        "Retirement by close keeps protection; reentrant acceptance replaces it"
                    )

                    let teardown = f.startOwned { await window.tearDown() }
                    f.markTornDown(window)
                    await teardown.value
                    XCTAssertEqual(log, reentrantClose ? ["A", "C"] : ["A", "C", "B"], "Each acceptance completes exactly once")
                }
            }
        }

        // MARK: 7. Empty and user-only catalogs stay empty without creating synthetic Default

        func testEmptyAndUserOnlyCatalogsStayEmptyWithoutCreatingDefault() async throws {
            for seeds in [[], Fixture.userOnlySeeds] {
                try await Fixture.run(seeds: seeds) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    let (route, recorder) = f.makeRecordedRoute(for: window)
                    let routeStart = recorder.routes.count
                    route.evaluateInitialRouteIfNeeded()
                    await manager.awaitInitialized()
                    try await f.awaitCatalogProjection(window)
                    try await f.acknowledgeRouteConsumption(recorder)

                    XCTAssertNil(manager.activeWorkspaceID)
                    XCTAssertEqual(route.rootRoute, .workspaceEntry)
                    f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "empty or user-only startup")
                    let canonical = await f.runtime.workspaceStore.snapshot()
                    XCTAssertFalse(
                        canonical.workspaces.contains { $0.document.metadata.isSystemWorkspace },
                        "Startup must not create a synthetic Default workspace"
                    )
                    XCTAssertEqual(Set(canonical.workspaces.map(\.document.workspaceID)), Set(seeds.map(\.id)))
                }
            }
        }

        // MARK: 8. Non-System namesake is never automatically activated

        func testNamesakeDefaultWorkspaceIsNeverAutoActivatedAndRemainsSelectable() async throws {
            for seeds in [
                Fixture.namesakeSeeds,
                Fixture.namesakeSeeds + [Fixture.model(id: Fixture.defaultID, name: "System", isSystem: true)]
            ] {
                try await Fixture.run(seeds: seeds) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    XCTAssertNil(manager.activeWorkspaceID, "Neither namesake nor legacy System auto-activates on startup")
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "A user namesake is not an authority failure")
                    XCTAssertEqual(manager.workspaces.count, seeds.count, "No synthetic System workspace is created")
                    let namesake = try XCTUnwrap(manager.workspace(withID: Fixture.namesakeID))
                    XCTAssertFalse(namesake.isSystemWorkspace, "Namesake is not reclassified")
                    XCTAssertEqual(namesake.name, "Default")
                    let canonical = await f.runtime.workspaceStore.snapshot()
                    XCTAssertEqual(
                        canonical.workspaces.first { $0.document.workspaceID == Fixture.namesakeID }?.document.metadata.isSystemWorkspace,
                        false
                    )
                    let result = await manager.requestWorkspaceSwitch(to: namesake)
                    XCTAssertTrue(result.didSwitch, "Explicit activation of the user namesake stays allowed: \(result)")
                }
            }
        }

        // MARK: 9. Close finishes pending restore without activation

        func testWindowCloseFinishesPendingRestoreWithoutActivation() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                let recovery = f.countRecoveryBegins(manager)
                let recorder = f.makeRecorder(manager: manager)

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let closeCompleted = Signal("pending restore completed by close")
                window.applyWindowRestoreEntry(entry) { closeCompleted.fire() }
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.requestedID,
                    "nil-active capture keeps the protected entry before close"
                )

                let teardown = f.startOwned { await window.tearDown() }
                f.markTornDown(window)
                try await f.wait(closeCompleted)
                await teardown.value
                await manager.awaitInitialized()

                XCTAssertEqual(closeCompleted.count, 1, "pending completion fires exactly once")
                XCTAssertFalse(recorder.emittedIDs.contains(Fixture.requestedID), "restore never dispatched")
                XCTAssertEqual(recovery.count, 0, "no recovery during close")
                XCTAssertFalse(manager.test_isPollTimerActive, "timers stay stopped")
                XCTAssertNil(manager.activeWorkspaceID, "no late initial selection")
                XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                let candidate = window.sessionCaptureCandidate()
                XCTAssertEqual(candidate.entry?.workspaceID, Fixture.requestedID, "protected entry survives close")
                let snapshot = WindowSessionSnapshotBuilder.build(
                    version: 4,
                    candidates: [candidate],
                    excludedWindowIDs: [window.windowID]
                )
                XCTAssertTrue(snapshot.windows.isEmpty, "explicitly closed windows stay excluded")

                var lateCompletions = 0
                window.applyWindowRestoreEntry(entry) { lateCompletions += 1 }
                XCTAssertEqual(lateCompletions, 1, "restore ingress after close completes immediately")
                XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
            }

            // Close while an explicit switch is suspended in recovery after cancellation.
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                try await f.awaitCatalogProjection(window)
                let hydration = f.holdHydrationSpawn(manager, of: Fixture.aardvarkID)
                let recoveryGate = f.makeGate()
                let recoveryEntered = Signal("switch recovery began")
                manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting {
                    recoveryEntered.fire()
                    await recoveryGate.wait()
                }
                let recorder = f.makeRecorder(manager: manager)
                let aardvark = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let switchTask = f.startOwned { await manager.requestWorkspaceSwitch(to: aardvark) }
                try await f.wait(hydration.entered)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID, "switch published before recovery")

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let closeCompleted = Signal("pending restore completed by close during recovery")
                await window.joinDomainWorkspaceBridgeForTesting()
                manager.replaceWorkspacesFromUnacceptedImport(manager.workspaces)
                window.applyWindowRestoreEntry(entry) { closeCompleted.fire() }

                await manager.cancelCurrentWorkspaceSwitchAndReturnToEmpty()
                hydration.gate.release()
                try await f.wait(recoveryEntered)
                XCTAssertFalse(manager.hasCommittedRequestedWorkspaceSwitch, "Fallback recovery does not own the requested destination")

                let teardown = f.startOwned { await window.tearDown() }
                f.markTornDown(window)
                try await f.wait(closeCompleted)
                recoveryGate.release()
                _ = await switchTask.value
                await teardown.value
                await manager.awaitInitialized()

                XCTAssertEqual(closeCompleted.count, 1)
                XCTAssertFalse(recorder.emittedIDs.contains(Fixture.requestedID), "Restore never dispatched")
                XCTAssertNil(manager.activeWorkspaceSwitch)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice, "No blocked notice on close")
                XCTAssertFalse(manager.test_isPollTimerActive)
            }
        }

        // MARK: - Fixture gate cancellation

        func testGateCancellationLeavesOtherWaitersHeldUntilRelease() async {
            let gate = Gate()
            let entered = (0 ..< 3).map { Signal("gate waiter \($0) registered") }
            let completed = (0 ..< 3).map { Signal("gate waiter \($0) completed") }
            let tasks = (0 ..< 3).map { index in
                Task {
                    await gate.wait(onWaiting: { entered[index].fire() })
                    completed[index].fire()
                }
            }
            let registration = await XCTWaiter.fulfillment(of: entered.map(\.expectation), timeout: 15)
            XCTAssertEqual(registration, .completed)
            tasks[0].cancel()
            let cancellation = await XCTWaiter.fulfillment(of: [completed[0].expectation], timeout: 15)
            XCTAssertEqual(cancellation, .completed)
            XCTAssertEqual(completed.map(\.count), [1, 0, 0], "Cancellation must only resume its own waiter")
            gate.release()
            let released = await XCTWaiter.fulfillment(of: completed.dropFirst().map(\.expectation), timeout: 15)
            XCTAssertEqual(released, .completed, "Release must resume every remaining waiter")
            for task in tasks {
                await task.value
            }
            XCTAssertEqual(completed.map(\.count), [1, 1, 1])
        }

        func testGateReleaseCancellationRaceCompletesExactlyOnce() async {
            // Both actor orderings also exercise a queued cancellation handler arriving after release.
            for cancelFirst in [true, false] {
                let gate = Gate()
                let entered = Signal("race waiter registered, cancelFirst=\(cancelFirst)")
                let completed = Signal("race waiter completed, cancelFirst=\(cancelFirst)")
                let task = Task {
                    await gate.wait(onWaiting: { entered.fire() })
                    completed.fire()
                }
                let registration = await XCTWaiter.fulfillment(of: [entered.expectation], timeout: 15)
                XCTAssertEqual(registration, .completed)
                if cancelFirst {
                    task.cancel()
                    gate.release()
                } else {
                    gate.release()
                    task.cancel()
                }
                task.cancel()
                gate.release()
                let completion = await XCTWaiter.fulfillment(of: [completed.expectation], timeout: 15)
                XCTAssertEqual(completion, .completed, "cancelFirst=\(cancelFirst)")
                gate.release()
                await task.value
                XCTAssertEqual(completed.count, 1, "cancelFirst=\(cancelFirst)")
            }
        }

        func testGateRepeatedReleaseKeepsFutureWaitersUnblocked() async {
            let gate = Gate()
            gate.release()
            gate.release()
            let entered = Counter()
            let completed = Signal("wait after repeated release completed")
            let task = Task {
                await gate.wait(onWaiting: { entered.increment() })
                completed.fire()
            }
            let completion = await XCTWaiter.fulfillment(of: [completed.expectation], timeout: 15)
            XCTAssertEqual(completion, .completed)
            gate.release()
            await task.value
            XCTAssertEqual(entered.count, 0, "An open gate must not register new waiters")
            XCTAssertEqual(completed.count, 1)
        }

        func testGateCancellationBeforeRegistrationDoesNotEnterWait() async {
            let gate = Gate()
            let entered = Counter()
            let completed = Signal("pre-cancelled gate waiter completed")
            let task = Task {
                await gate.wait(onWaiting: { entered.increment() })
                completed.fire()
            }
            // MainActor cannot run the task body until this method yields.
            task.cancel()
            let cancellation = await XCTWaiter.fulfillment(of: [completed.expectation], timeout: 15)
            XCTAssertEqual(cancellation, .completed)
            XCTAssertEqual(entered.count, 0, "A pre-cancelled task must not register a waiter")
            gate.release()
            await task.value
            XCTAssertEqual(completed.count, 1)
        }

        // MARK: #1142 Actual chooser consumption (warm first application, not cold bootstrap)

        func testTrueEmptyAuthorityAcceptsEmptyChooserAndRemovesLegacyGhostWithoutCreatingDefault() async throws {
            let ghost = Fixture.model(id: Fixture.requestedID, name: "Deleted sole ghost")
            try await Fixture.run(seeds: [ghost]) { f in
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let before = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(before.health, .writable)
                XCTAssertTrue(before.workspaces.isEmpty)
                XCTAssertTrue(before.unavailableWorkspaceIDs.isEmpty)
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let chooser = f.makeChooserRecorder(manager: manager)
                XCTAssertNil(manager.workspace(withID: ghost.id), "authority-backed init skips legacy ghost")
                manager.workspaces = [ghost]
                await window.joinDomainWorkspaceBridgeForTesting()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                let reread = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(reread.health, .writable)
                XCTAssertTrue(reread.workspaces.isEmpty, "Empty catalog stays empty without creating Default")
                XCTAssertTrue(reread.unavailableWorkspaceIDs.isEmpty)
                XCTAssertEqual(reread.catalogRevision, before.catalogRevision, "Projection must not mutate empty authority")
                XCTAssertEqual(reread.publicationSequence, before.publicationSequence)
                XCTAssertEqual(receipt.kind, .full)
                XCTAssertEqual(receipt.completeness, .complete)
                XCTAssertEqual(receipt.catalogRevision, reread.catalogRevision)
                XCTAssertEqual(receipt.publicationSequence, reread.publicationSequence)
                XCTAssertNil(manager.workspace(withID: ghost.id))
                XCTAssertTrue(manager.workspaces.isEmpty)
                guard case let .ready(catalog, refresh) = try XCTUnwrap(chooser.emitted.last) else {
                    return XCTFail("True empty must emit ready, not catalog failure")
                }
                XCTAssertTrue(catalog.workspaces.isEmpty)
                XCTAssertEqual(refresh, .current)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [])
                    XCTAssertNil(value.failureID)
                    XCTAssertEqual(value.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                    )))
                }
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return !catalog.workspaces.isEmpty }
                    return false
                })
                XCTAssertNil(manager.activeWorkspaceID)
            }
        }

        // MARK: Genuine cold bootstrap (not warm Bridge first application)

        func testColdBootstrapKeepsRealWindowChoosersLoadingUntilSharedPersistenceCompletes() async throws {
            var checkedSeedBytes = false
            try await Fixture.run(deferredStart: true, beforeRuntimeStart: { f in
                XCTAssertEqual(try f.legacyIDs(), Fixture.standardIDs)
                let bytes = try Data(contentsOf: f.workspaceURL(for: Fixture.standardSeeds[1]))
                XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: bytes).id, Fixture.aardvarkID)
                checkedSeedBytes = true
            }) { f in
                XCTAssertTrue(checkedSeedBytes)
                let cold = await f.holdColdBootstrap()
                let windows = [f.makeWindow(), f.makeWindow()]
                let choosers = windows.map { f.makeChooserRecorder(manager: $0.workspaceManager) }
                f.startRuntime()
                guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                    throw Fixture.Failure.timedOut("cold bootstrap entry")
                }
                let heldEntries = await cold.gate.entries
                XCTAssertEqual(heldEntries, 1)
                for (window, chooser) in zip(windows, choosers) {
                    XCTAssertTrue(
                        window.workspaceManager.workspaces.isEmpty,
                        "Authority-backed init must not synchronously load legacy constructor rows while authority is held"
                    )
                    XCTAssertNil(f.projectionState(for: window).catalogCheckpoint)
                    XCTAssertEqual(chooser.emitted, [.loading])
                    XCTAssertTrue(window.workspaceManager.workspacesForMenu().isEmpty, "picker hides unaccepted constructor rows")
                    for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                        let value = try chooser.consume(query)
                        XCTAssertEqual(value.kind, .loading)
                        XCTAssertEqual(value.orderedIDs, [])
                        XCTAssertNil(value.source)
                        XCTAssertNil(value.failureID)
                    }
                }
                // Never snapshot before this release: snapshot is itself a bootstrap caller.
                await cold.gate.release()
                try await f.joinRuntimeStartAndValidateSeeds()
                for (window, chooser) in zip(windows, choosers) {
                    let checkpoint = try await f.awaitCatalogProjection(window)
                    let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                    XCTAssertEqual(receipt.kind, .full)
                    XCTAssertEqual(receipt.completeness, .complete)
                    for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                        let value = try chooser.consume(query)
                        XCTAssertEqual(value.kind, .ready)
                        XCTAssertEqual(Set(value.orderedIDs), [Fixture.aardvarkID, Fixture.requestedID])
                        XCTAssertEqual(value.source, .authority(.init(
                            publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                            reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                        )))
                        XCTAssertNil(value.failureID)
                    }
                }
                let completedEntries = await cold.gate.entries
                XCTAssertEqual(completedEntries, 1, "Runtime, both subscriptions and snapshots share one bootstrap task")
            }
        }

        func testClosingColdBootstrapSubscriberDoesNotCancelSurvivingWindow() async throws {
            try await Fixture.run(deferredStart: true) { f in
                let cold = await f.holdColdBootstrap()
                let closing = f.makeWindow()
                let closedChooser = f.makeChooserRecorder(manager: closing.workspaceManager)
                // Only this Window's Bridge can enter bootstrap: the runtime-start task has not yet been created.
                guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                    throw Fixture.Failure.timedOut("cold bootstrap entry")
                }
                let survivor = f.makeWindow()
                let chooser = f.makeChooserRecorder(manager: survivor.workspaceManager)
                f.startRuntime()
                closing.beginClose()
                // beginClose fences publication; stopping its real Bridge cancels the waiting subscriber.
                closing.stopDomainWorkspaceProjectionForTesting()
                XCTAssertNil(f.projectionState(for: closing).runID)
                let closedEmissions = closedChooser.emitted
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .loading)
                await cold.gate.release()
                try await f.joinRuntimeStartAndValidateSeeds()
                let checkpoint = try await f.awaitCatalogProjection(survivor)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                XCTAssertEqual(receipt.kind, .full)
                XCTAssertEqual(receipt.completeness, .complete)
                XCTAssertEqual(
                    try Set(chooser.consume(.expanded(collection: .saved, searchText: "")).orderedIDs),
                    [Fixture.aardvarkID, Fixture.requestedID]
                )
                await closing.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(closedChooser.emitted, closedEmissions, "Closed subscriber cannot publish after release")
                XCTAssertNil(f.projectionState(for: closing).catalogCheckpoint)
                let entries = await cold.gate.entries
                XCTAssertEqual(entries, 1)
                let sharedTaskWasCancelled = await cold.gate.wasCancelled
                XCTAssertFalse(sharedTaskWasCancelled, "Closing a subscriber must not cancel the shared bootstrap hook")
            }
        }

        func testColdBootstrapFailureExitReleasesAndJoinsEvenWhenOuterStartIsCancelled() async throws {
            enum ExpectedExit: Error { case held }
            for cancelOuterStart in [false, true] {
                var storage: URL?
                do {
                    try await Fixture.run(deferredStart: true) { f in
                        storage = f.base
                        let cold = await f.holdColdBootstrap()
                        _ = f.makeWindow()
                        f.startRuntime()
                        guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                            throw Fixture.Failure.timedOut("cold bootstrap entry")
                        }
                        if cancelOuterStart { f.cancelRuntimeStart() }
                        throw ExpectedExit.held
                    }
                    XCTFail("Expected fixture failure exit")
                } catch ExpectedExit.held {
                    let removed = try XCTUnwrap(storage)
                    XCTAssertFalse(
                        FileManager.default.fileExists(atPath: removed.path),
                        "Failure cleanup must release, join bootstrap, tear down and remove isolated storage"
                    )
                }
            }
        }

        func testActualChooserConsumesAuthorityOnlyWorkspaceAtItsExistingRank() async throws {
            var seeds = Fixture.standardSeeds
            for index in seeds.indices {
                seeds[index].lastUsed = Date(timeIntervalSince1970: Double(100 + index))
            }
            try await Fixture.run(seeds: seeds) { f in
                var c = Fixture.model(id: UUID(), name: "Authority-only C")
                c.lastUsed = Date(timeIntervalSince1970: 101.5)
                let author = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -11420)
                _ = try await author.create(c, fileURL: f.workspaceURL(for: c), operationID: UUID())
                let canonical = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(canonical.workspaces.contains { $0.document.workspaceID == c.id })
                XCTAssertFalse(try f.legacyIDs().contains(c.id), "C must discriminate authority from constructor membership")

                let window = f.makeWindow()
                let manager = window.workspaceManager
                let (route, selection) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = selection.routes.count
                let chooser = f.makeChooserRecorder(manager: manager)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertFalse(manager.workspaces.contains { $0.id == c.id })
                XCTAssertEqual(chooser.emitted.last, .loading)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 2), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .loading)
                    XCTAssertEqual(value.orderedIDs, [])
                    XCTAssertNil(value.source)
                    XCTAssertNil(value.failureID)
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                XCTAssertEqual(receipt.kind, .full)
                XCTAssertEqual(receipt.completeness, .complete)
                let expected = [Fixture.requestedID, c.id, Fixture.aardvarkID]
                for query in [WorkspaceChooserQuery.compact(maxRecent: 2), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, value.collection == .recent ? Array(expected.prefix(2)) : expected)
                    XCTAssertEqual(value.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                    )))
                }
                XCTAssertFalse(chooser.emitted.contains { presentation in
                    guard case let .ready(catalog, _) = presentation else { return false }
                    return !catalog.workspaces.contains { $0.id == c.id }
                }, "Emitted arguments never expose the constructor-only list")
                try await f.acknowledgeRouteConsumption(selection)
                f.assertNoUnsolicitedSelection(selection, routeStart: routeStart, context: "authority-only chooser")
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
            }
        }

        func testActualChooserNeverConsumesDeletedLegacyGhost() async throws {
            try await Fixture.run { f in
                let ghost = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.requestedID })
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let (route, selection) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = selection.routes.count
                let chooser = f.makeChooserRecorder(manager: manager)
                XCTAssertNil(manager.workspace(withID: ghost.id), "Authority-backed constructor must not load stale legacy ghost")
                await window.joinDomainWorkspaceBridgeForTesting()
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .loading)
                    XCTAssertEqual(value.orderedIDs, [])
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [Fixture.aardvarkID])
                }
                XCTAssertFalse(chooser.consumed.contains { $0.kind == .ready && $0.orderedIDs.contains(ghost.id) })
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return catalog.workspaces.contains { $0.id == ghost.id } }
                    return false
                })
                try await f.acknowledgeRouteConsumption(selection)
                f.assertNoUnsolicitedSelection(selection, routeStart: routeStart, context: "deleted ghost chooser")
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
            }
        }

        func testDeletedWorkspaceFolderLeavesChooserAndStaleRowCannotOpenIt() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Chooser-root-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            var project = Fixture.model(id: UUID(), name: "Temporary project saved to the library")
            project.repoPaths = [folder.path]
            project.isSavedWorkspace = true

            try await Fixture.run(seeds: Fixture.standardSeeds + [project]) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                let query = WorkspaceChooserQuery.expanded(collection: .saved, searchText: project.name)
                XCTAssertEqual(try chooser.consume(query).orderedIDs, [project.id])
                let staleRow = try XCTUnwrap(manager.workspace(withID: project.id))
                let currentSelection = manager.activeWorkspaceID

                try FileManager.default.removeItem(at: folder)
                let result = await manager.openWorkspaceFromLibrary(staleRow)
                let message = try XCTUnwrap(WorkspaceOpeningAvailability.foldersUnavailable.errorDescription)
                XCTAssertEqual(result, .blocked(message))
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                XCTAssertEqual(manager.activeWorkspaceID, currentSelection)
                XCTAssertFalse(manager.isSwitchingWorkspace)
                XCTAssertEqual(try chooser.consume(query).orderedIDs, [])
                XCTAssertNotNil(manager.workspace(withID: project.id), "The saved workspace remains available for recovery")

                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                manager.refreshWorkspaceOpeningAvailability()
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                XCTAssertEqual(try chooser.consume(query).orderedIDs, [project.id])
            }
        }

        func testOffscreenLandingLayoutsInvalidateFromLoadingToAcceptedRows() async throws {
            for layout in [WorkspaceLandingView.LayoutStyle.compact, .expanded] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    var folderOpens = 0
                    let landing = WorkspaceLandingView(
                        workspaceManager: manager, onOpenWorkspace: { _ in }, onManageWorkspaces: {},
                        onSelectFolder: { folderOpens += 1 }, maxRecent: 1, maxWidth: 700, layoutStyle: layout
                    )
                    let host = NSHostingView(rootView: landing)
                    host.frame = NSRect(x: 0, y: 0, width: 800, height: 650)
                    host.layoutSubtreeIfNeeded()
                    XCTAssertNil(host.window, "Offscreen hosting must never create an NSWindow")
                    XCTAssertEqual(chooser.consumed.last?.kind, .loading, "Actual Landing descendant must consume loading")
                    XCTAssertEqual(chooser.consumed.last?.orderedIDs, [])
                    landing.onSelectFolder()
                    XCTAssertEqual(folderOpens, 1, "Open Folder remains callable during loading")

                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                    ).receipt)
                    XCTAssertEqual(receipt.completeness, .complete)
                    // Re-layout this SAME host: no root replacement or direct child-body evaluation.
                    for _ in 0 ..< 20 {
                        host.needsLayout = true
                        host.layoutSubtreeIfNeeded()
                        if chooser.consumed.last?.kind == .ready { break }
                        let drain = Signal("offscreen chooser run-loop drain")
                        RunLoop.main.schedule { drain.fire() }
                        try await f.wait(drain)
                    }
                    let value = chooser.consumed.last
                    XCTAssertEqual(value?.kind, .ready)
                    XCTAssertEqual(value?.orderedIDs, layout == .compact ? [Fixture.aardvarkID] : [Fixture.aardvarkID, Fixture.requestedID])
                    XCTAssertEqual(value?.layout, layout == .compact ? .compact : .expanded)
                    XCTAssertEqual(value?.collection, layout == .compact ? .recent : .saved)
                    XCTAssertEqual(value?.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                    )))
                    XCTAssertTrue(chooser.emitted.allSatisfy {
                        if case let .ready(catalog, _) = $0 { return Set(catalog.workspaces.map(\.id)) == Fixture.standardIDs }
                        return $0 == .loading
                    }, "Unchanged authority/legacy control never invents a ready membership transition")
                }
            }
        }

        func testActualResultsQueriesPreserveIncompleteWarningEvenWithNoVisibleRows() async throws {
            let temporaryID = try XCTUnwrap(UUID(uuidString: "F0000000-0000-0000-0000-000000000005"))
            let hiddenID = try XCTUnwrap(UUID(uuidString: "F0000000-0000-0000-0000-000000000006"))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Chooser-results-\(UUID())")
            let folder = directory.appendingPathComponent("Folder-Path")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            var saved = Fixture.model(id: Fixture.aardvarkID, name: "Z Alpha saved")
            saved.repoPaths = [folder.path]
            saved.isSavedWorkspace = true
            saved.lastUsed = Date(timeIntervalSince1970: 100)
            var temporary = Fixture.model(id: temporaryID, name: "Temporary project")
            temporary.isSavedWorkspace = false
            temporary.lastUsed = Date(timeIntervalSince1970: 200)
            var hidden = Fixture.model(id: hiddenID, name: "Hidden newest")
            hidden.isHiddenInMenus = true
            hidden.lastUsed = Date(timeIntervalSince1970: 300)
            let seeds = [Fixture.standardSeeds[0], saved, temporary, hidden, Fixture.standardSeeds[2]]
            try await Fixture.run(seeds: seeds, unavailableSeedIDs: [Fixture.requestedID]) { f in
                let manager = f.makeManager()
                let chooser = f.makeChooserRecorder(manager: manager)
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt)
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                let failure = try XCTUnwrap(receipt.completeness.failure)
                let cases: [(WorkspaceChooserQuery, [UUID], String)] = [
                    (.compact(maxRecent: 1), [Fixture.aardvarkID], ""),
                    (.compact(maxRecent: 0), [], ""),
                    (.expanded(collection: .saved, searchText: "  aLPHa \n"), [Fixture.aardvarkID], "aLPHa"),
                    (.expanded(collection: .saved, searchText: "  folder-PATH  "), [Fixture.aardvarkID], "folder-PATH"),
                    (.expanded(collection: .temporary, searchText: ""), [temporaryID], ""),
                    (.expanded(collection: .saved, searchText: "not present"), [], "not present"),
                    (.expanded(collection: .temporary, searchText: "not present"), [], "not present")
                ]
                for (query, expected, trimmed) in cases {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, expected, "\(query)")
                    XCTAssertEqual(value.failureID, failure.id, "Zero filtered rows must not become healthy empty")
                    XCTAssertEqual(value.failure?.kind, .unavailableMembers([Fixture.requestedID]))
                    XCTAssertEqual(value.recovery, .idle)
                    XCTAssertEqual(value.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: false
                    )))
                    XCTAssertEqual(value.trimmedQuery, trimmed)
                    if case let .expanded(_, raw) = query { XCTAssertEqual(value.rawQuery, raw) }
                }
                XCTAssertEqual(manager.workspacesForMenu().map(\.id), [Fixture.aardvarkID], "Nonchooser forwarding retains default policy")
                XCTAssertEqual(manager.workspacesForMenu(.init(includeTemporary: true)).map(\.id), [temporaryID, Fixture.aardvarkID])
            }
        }

        // MARK: #1142 Accepted catalog application and completeness

        func testCatalogSnapshotReportsUnavailableMembersSeparatelyFromAggregateHealth() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(snapshot.isBootstrapped)
                XCTAssertEqual(snapshot.health, .writable, "A missing document does not degrade aggregate health")
                XCTAssertEqual(Set(snapshot.workspaces.map(\.document.workspaceID)), [Fixture.defaultID, Fixture.aardvarkID])
                XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [Fixture.requestedID])
            }
            try await Fixture.run { f in
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [], "Complete control")
            }
        }

        func testCatalogApplicationReturnsReceiptsAndRejectsWithoutMutation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                @MainActor func apply(
                    _ snapshot: DomainWorkspaceCatalogSnapshot,
                    _ projection: DomainCatalogProjection
                ) -> DomainCatalogApplicationResult {
                    manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: projection, preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    )
                }
                @MainActor func assertRejected(
                    _ result: @MainActor @autoclosure () -> DomainCatalogApplicationResult, _ reason: DomainCatalogRejection,
                    _ context: String, line: UInt = #line
                ) {
                    let before = (manager.workspaces, manager.domainCatalogReconciliationGeneration)
                    XCTAssertEqual(result(), .rejected(reason), context, line: line)
                    XCTAssertEqual(manager.workspaces, before.0, "\(context): rejection must not mutate", line: line)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, before.1, context, line: line)
                }
                let s5 = f.catalog(base, sequence: 5, catalogRevision: 5)
                assertRejected(apply(s5, .metadata(baselineGeneration: 0)), .fullProjectionRequired, "metadata cannot establish a first catalog")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 0)
                assertRejected(apply(s5, .full(Array(models.dropLast()))), .invalidCatalog("model_set_mismatch"), "partial model set")
                assertRejected(
                    apply(f.catalog(base, sequence: 5, catalogRevision: 5, bootstrapped: false), .full(models)),
                    .invalidCatalog("not_bootstrapped"),
                    "not bootstrapped"
                )

                let first = try XCTUnwrap(apply(s5, .full(models)).receipt)
                XCTAssertEqual(first, .init(kind: .full, publicationSequence: 5, catalogRevision: 5, reconciliationGeneration: 1, completeness: .complete))
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertEqual(apply(s5, .full(models)).receipt?.reconciliationGeneration, 2, "Equal-sequence recovery is accepted")
                assertRejected(apply(f.catalog(base, sequence: 4, catalogRevision: 5), .full(models)), .stalePublication, "older sequence")
                assertRejected(
                    apply(f.catalog(base, sequence: 6, catalogRevision: 4), .full(models)),
                    .staleCatalogRevision,
                    "older catalog revision with a newer sequence"
                )
                assertRejected(apply(s5, .metadata(baselineGeneration: 1)), .fullProjectionRequired, "stale metadata baseline")
                let withoutAardvark = f.catalog(base, sequence: 6, catalogRevision: 6, dropping: [Fixture.aardvarkID])
                assertRejected(
                    apply(withoutAardvark, .metadata(baselineGeneration: 2)),
                    .fullProjectionRequired,
                    "metadata cannot replace membership"
                )
                XCTAssertEqual(
                    apply(f.catalog(base, sequence: 6, catalogRevision: 6), .metadata(baselineGeneration: 2)).receipt,
                    .init(kind: .metadata, publicationSequence: 6, catalogRevision: 6, reconciliationGeneration: 3, completeness: .complete)
                )

                // Incompleteness never blocks internal reconciliation; completeness is a separate fact.
                let unavailable = f.catalog(base, sequence: 7, catalogRevision: 7, dropping: [Fixture.aardvarkID], unavailable: [Fixture.aardvarkID])
                let incomplete = try XCTUnwrap(try apply(unavailable, .full(f.decoded(unavailable))).receipt)
                guard case let .incomplete(failure) = incomplete.completeness else { return XCTFail("writable+unavailable is incomplete") }
                XCTAssertEqual(failure.kind, .unavailableMembers([Fixture.aardvarkID]))
                XCTAssertEqual(incomplete.reconciliationGeneration, 4)
                XCTAssertTrue(manager.workspaces.contains { $0.id == Fixture.aardvarkID }, "Unavailable authority member retains its last-known model")
                let degradedHealth = DomainAuthorityHealth.degradedReadOnly(reason: "workspace_index_decode_failed")
                let degraded = try XCTUnwrap(apply(f.catalog(base, sequence: 8, catalogRevision: 8, health: degradedHealth), .full(models)).receipt)
                XCTAssertEqual(degraded.completeness.failure?.kind, .authorityUnavailable(degradedHealth))
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Fixture.standardIDs, "Degraded aggregate still reconciles")

                manager.prepareForWindowClose()
                assertRejected(apply(f.catalog(base, sequence: 9, catalogRevision: 9), .full(models)), .closing, "closing")
            }
        }
    }
#endif
