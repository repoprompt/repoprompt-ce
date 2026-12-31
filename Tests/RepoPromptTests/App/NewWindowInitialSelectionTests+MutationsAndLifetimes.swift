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
        func testUnacceptedImportRequestsOneRefreshThatReconcilesFully() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let accepted = manager.workspaceChooserPresentation
                let ghost = Fixture.model(id: UUID(), name: "Imported ghost")
                let acceptedBefore = events.catalogCheckpoints.count
                manager.replaceWorkspacesFromUnacceptedImport(manager.workspaces + [ghost])
                XCTAssertEqual(manager.workspaceChooserPresentation, accepted, "fence retains accepted rows")
                await f.awaitCatalogRefresh(window)
                let refreshed = events.catalogCheckpoints.dropFirst(acceptedBefore).compactMap(\.catalogReceipt)
                XCTAssertEqual(refreshed.map(\.kind), [.full], "the fence's one refresh is a full reconciliation")
                XCTAssertNil(manager.workspace(withID: ghost.id), "accepted full reconciliation replaces the import")
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("refresh reconciles: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return catalog.workspaces.contains { $0.id == ghost.id } }
                    return false
                })
            }
        }

        // MARK: Stamp-only invalidation

        func testStampOnlyCompleteReconciliationKeepsManagerAuthorityAndSubjectDelivery() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(snapshot)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                let initial = manager.workspaceChooserPresentation
                let generation = manager.domainCatalogReconciliationGeneration
                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                var emitted: [WorkspaceChooserPresentation] = []
                withObservationTracking {
                    _ = manager.workspaceChooserPresentation
                    _ = manager.activeWorkspace?.name
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                let subject = manager.events.workspaceChooserPresentationChanges.dropFirst().sink { emitted.append($0) }
                defer { subject.cancel() }
                let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(snapshot, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata).receipt)
                XCTAssertEqual(invalidations.withLock { $0 }, 0)
                XCTAssertEqual(emitted, [manager.workspaceChooserPresentation])
                XCTAssertNotEqual(initial, manager.workspaceChooserPresentation)
                XCTAssertEqual(receipt.reconciliationGeneration, generation + 1)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation,
                      case let .authority(stamp) = catalog.source
                else { return XCTFail("expected healthy authority catalog") }
                XCTAssertEqual(catalog.workspaces, models)
                XCTAssertEqual(stamp.reconciliationGeneration, receipt.reconciliationGeneration)
                XCTAssertTrue(stamp.isComplete)
            }
        }

        func testStampOnlyReconciliationFanoutAt28ManagersAnd300ChatTabs() async throws {
            // Synthetic corpus and scheduler, NOT live startup/render timing. Real managers and
            // authority admission; the fake sidebar drains one coalesced metadata read per turn,
            // modeling AgentWorkspaceRootsSidebarStore's cancel/yield resnapshot (no production seam).
            var seeds = [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)]
            for index in 0 ..< 30 {
                var row = Fixture.model(id: UUID(), name: "Saved \(index)")
                row.composeTabs = (0 ..< 10).map { tab in
                    ComposeTabState(id: UUID(), name: "Chat \(tab)", activeChatSessionID: UUID())
                }
                row.activeComposeTabID = row.composeTabs.first?.id
                seeds.append(row)
            }
            XCTAssertEqual(seeds.filter { !$0.isSystemWorkspace }.flatMap(\.composeTabs).count, 300)
            try await Fixture.run(seeds: seeds) { f in
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(snapshot)
                let managers = (0 ..< 28).map { _ in f.makeManager() }
                var invalidations = 0
                var deliveries = 0
                var qualifying = 0
                var pendingSidebar = Set<Int>()
                var sidebarResnapshots = 0
                var last = managers.map(\.workspaceChooserPresentation)
                var subscriptions: [AnyCancellable] = []
                for (index, manager) in managers.enumerated() {
                    subscriptions.append(manager.events.workspaceMetadataChanges.sink {
                        invalidations += 1
                        pendingSidebar.insert(index)
                    })
                    subscriptions.append(manager.events.workspaceChooserPresentationChanges.dropFirst().sink { next in
                        deliveries += 1
                        if case let .ready(oldCatalog, .current) = last[index],
                           case let .ready(newCatalog, .current) = next,
                           case let .authority(oldStamp) = oldCatalog.source,
                           case let .authority(newStamp) = newCatalog.source,
                           oldStamp.isComplete, newStamp.isComplete,
                           oldCatalog.workspaces == newCatalog.workspaces, oldStamp != newStamp
                        { qualifying += 1 }
                        last[index] = next
                    })
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                }
                defer { subscriptions.forEach { $0.cancel() } }
                @MainActor func drainSidebarTurn() {
                    for index in pendingSidebar {
                        // Same metadata inputs as the production sidebar; no chooser stamp read.
                        _ = managers[index].activeWorkspace?.name
                        _ = managers[index].activeWorkspace?.isSystemWorkspace ?? true
                        sidebarResnapshots += 1
                    }
                    pendingSidebar.removeAll()
                }
                drainSidebarTurn()
                let baselineInvalidations = invalidations
                let baselineResnapshots = sidebarResnapshots
                let baselineDeliveries = deliveries
                let clock = ContinuousClock()
                let start = clock.now
                let reconciliationsPerManager = 28
                for round in 1 ... reconciliationsPerManager {
                    let next = f.catalog(snapshot, sequence: snapshot.publicationSequence + UInt64(round), catalogRevision: snapshot.catalogRevision)
                    for manager in managers {
                        XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(next, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata).receipt)
                    }
                    // Four authority publications arrive in one modeled sidebar scheduler turn.
                    if round.isMultiple(of: 4) { drainSidebarTurn() }
                }
                drainSidebarTurn()
                let elapsed = start.duration(to: clock.now)
                let tailInvalidations = invalidations - baselineInvalidations
                let tailResnapshots = sidebarResnapshots - baselineResnapshots
                print("CHOOSER_SYNTHETIC managers=28 workspaceRows=31 chatLinkedTabs=300 K=28 qualifying=\(qualifying) subjectDeliveries=\(deliveries - baselineDeliveries) managerInvalidations=\(tailInvalidations) fakeSidebarResnapshots=\(tailResnapshots) initialInvalidations=\(baselineInvalidations) initialFakeSidebarResnapshots=\(baselineResnapshots) elapsed=\(elapsed)")
                XCTAssertEqual(qualifying, 28 * reconciliationsPerManager)
                XCTAssertEqual(deliveries - baselineDeliveries, qualifying)
                XCTAssertEqual(tailInvalidations, 0)
                XCTAssertEqual(tailResnapshots, 0)
                XCTAssertLessThan(elapsed, .seconds(15), "bounded fake reconciliation loop, not a live startup budget")
                for manager in managers {
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, UInt64(reconciliationsPerManager + 1))
                    XCTAssertEqual(manager.workspaces, models)
                }
            }
        }

        // MARK: #1142 review regressions

        func testEquivalentFailureReportsAdvanceWitnessesWithoutRepublishingUnchangedChooser() async throws {
            for acceptedBaseline in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(snapshot)
                    if acceptedBaseline {
                        XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                    }
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("equivalent cause"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    let first = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                    let olderClearance = manager.beginDomainCatalogAttempt()
                    let emissions = chooser.emitted.count
                    let invalidations = OSAllocatedUnfairLock(initialState: 0)
                    withObservationTracking {
                        _ = manager.workspaceChooserPresentation
                    } onChange: {
                        invalidations.withLock { $0 += 1 }
                    }
                    let repeatedAttempt = manager.beginDomainCatalogAttempt()
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("equivalent cause"), snapshot: snapshot, attempt: repeatedAttempt))
                    let latest = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                    XCTAssertEqual(latest.id, first.id)
                    XCTAssertGreaterThan(latest.reportVersion, first.reportVersion)
                    XCTAssertNotEqual(latest.legacyIssue, first.legacyIssue)
                    XCTAssertEqual(chooser.emitted.count, emissions, "witness-only report is not a chooser UI change")
                    XCTAssertEqual(invalidations.withLock { $0 }, 0, "witness-only report must not invalidate SwiftUI")
                    XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).failure, latest, "actual consumer reads fresh full witnesses")
                    var initialForNewSubscriber: WorkspaceChooserPresentation?
                    let newSubscriber = manager.events.workspaceChooserPresentationChanges.sink { initialForNewSubscriber = $0 }
                    newSubscriber.cancel()
                    XCTAssertEqual(initialForNewSubscriber?.failure, latest, "new subscriptions receive the latest stored value, not the last emitted value")

                    let covering = f.catalog(snapshot, sequence: snapshot.publicationSequence + 1, catalogRevision: snapshot.catalogRevision)
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(covering, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: olderClearance).receipt)
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, latest, "old captured witness cannot clear the silent newer report")
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, latest.legacyIssue?.issueID)
                    let beforeRetry = chooser.emitted.count
                    XCTAssertTrue(manager.beginWorkspaceChooserRetry(UUID()))
                    XCTAssertEqual(chooser.emitted.count, beforeRetry + 1)
                    XCTAssertTrue(try chooser.consume(.compact(maxRecent: 5)).recovery.isRetrying)
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("equivalent cause"), snapshot: covering, attempt: manager.beginDomainCatalogAttempt()))
                    let idle = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                    XCTAssertEqual(idle.id, latest.id)
                    XCTAssertGreaterThan(idle.reportVersion, latest.reportVersion)
                    XCTAssertEqual(idle.recovery, .idle)
                    XCTAssertEqual(chooser.emitted.count, beforeRetry + 2, "retrying-to-idle is a real UI change")
                    XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).recovery, .idle)
                    XCTAssertTrue(manager.beginWorkspaceChooserRetry(UUID()))
                    let currentRetry = manager.beginDomainCatalogAttempt()
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(covering, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: currentRetry).receipt)
                    XCTAssertNil(manager.workspaceChooserPresentation.failure)
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                    XCTAssertNil(try chooser.consume(.compact(maxRecent: 5)).failure)
                }
            }
        }

        func testReentrantTerminalReportDuringRetryEmissionKeepsNewestIdleWitness() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let chooser = f.makeChooserRecorder(manager: manager)
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same cause"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                let first = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                var newer: WorkspaceChooserFailure?
                var fired = false
                let subscription = manager.events.workspaceChooserPresentationChanges.dropFirst().sink { value in
                    guard value.failure?.recovery.isRetrying == true, !fired else { return }
                    fired = true
                    // Getter is still idle, but the announced retry must be reset by this newer report.
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery, .idle)
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same cause"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    newer = manager.workspaceChooserPresentation.failure
                }
                defer { subscription.cancel() }
                XCTAssertTrue(manager.beginWorkspaceChooserRetry(UUID()))
                XCTAssertTrue(fired)
                let latest = try XCTUnwrap(newer)
                XCTAssertEqual(latest.id, first.id)
                XCTAssertGreaterThan(latest.reportVersion, first.reportVersion)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure, latest, "returning older setter cannot overwrite the reentrant report")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).failure, latest)
                XCTAssertEqual(latest.recovery, .idle)
                XCTAssertTrue(chooser.emitted.contains { $0.failure == latest }, "newer idle must be emitted after the announced retry, regardless of subscriber order")
                var initial: WorkspaceChooserPresentation?
                let newSubscription = manager.events.workspaceChooserPresentationChanges.sink { initial = $0 }
                newSubscription.cancel()
                XCTAssertEqual(initial?.failure, latest)
            }
        }

        func testSynchronousRestartFromReadyRequiresNewRunFirstFullCatalog() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                var retiredRun: UUID?
                let restarted = Signal("restart from ready emission")
                var didRestart = false
                let observation = manager.events.workspaceChooserPresentationChanges.sink { value in
                    guard case .ready = value, !didRestart else { return }
                    didRestart = true
                    retiredRun = bridge.projectionObservationStateForTesting.runID
                    bridge.stop()
                    bridge.start()
                    restarted.fire()
                }
                defer { observation.cancel() }
                bridge.start()
                try await f.wait(restarted)
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertNotEqual(checkpoint.runID, retiredRun)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                XCTAssertFalse(events.catalogCheckpoints.contains { $0.runID == retiredRun })
            }
        }

        func testCrossedCatalogDocumentIdentitiesRejectDecoderAndIncompleteAdmission() async throws {
            // Decoder/admission defense, not end-to-end authority ingestion: bootstrap already rejects crossed seed IDs.
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                var records: [DomainWorkspaceSnapshot] = []
                for record in snapshot.workspaces {
                    let id = record.document.workspaceID
                    let crossedID = id == Fixture.aardvarkID ? Fixture.requestedID : Fixture.aardvarkID
                    var bytes = try Data(contentsOf: record.document.fileURL)
                    if id != Fixture.defaultID {
                        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                        json["id"] = crossedID.uuidString
                        bytes = try JSONSerialization.data(withJSONObject: json)
                    }
                    let document = DomainWorkspaceDocument(workspaceID: id, fileURL: record.document.fileURL, documentBytes: bytes, metadata: record.document.metadata)
                    var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
                    envelope["document"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document))
                    try records.append(JSONDecoder().decode(DomainWorkspaceSnapshot.self, from: JSONSerialization.data(withJSONObject: envelope)))
                }
                let unchecked = try records.map {
                    try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL)
                }
                XCTAssertEqual(Set(unchecked.map(\.id)), Fixture.standardIDs, "set equality alone cannot detect crossed identities")
                for record in records where record.document.workspaceID != Fixture.defaultID {
                    XCTAssertThrowsError(try manager.decodeDomainWorkspaceCatalogRecord(record))
                }
                let decoded = records.compactMap { try? manager.decodeDomainWorkspaceCatalogRecord($0) }
                let result = manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels)
                XCTAssertEqual(result.rejection, .invalidCatalog("model_set_mismatch"))
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 0)
                XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testCatalogFailureRechecksCloseAndCancellationAfterLegacyIssueEmission() async throws {
            for closes in [true, false] {
                try await Fixture.run { f in
                    let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let interrupted = Signal("failure legacy issue reentered lifetime")
                    var emissionsAtInterruption: Int?
                    let observation = manager.events.domainWorkspaceAuthorityIssueChanges.sink { issue in
                        guard issue != nil else { return }
                        if closes { window.beginClose() } else { withUnsafeCurrentTask { $0?.cancel() } }
                        emissionsAtInterruption = chooser.emitted.count
                        interrupted.fire()
                    }
                    defer { observation.cancel() }
                    let report = Task { @MainActor in
                        manager.reportDomainCatalogFailure(
                            .modelProjection("catalog-wide failure"),
                            snapshot: snapshot,
                            attempt: manager.beginDomainCatalogAttempt()
                        )
                    }
                    let reported = await report.value
                    XCTAssertFalse(reported)
                    try await f.wait(interrupted)
                    await window.joinDomainWorkspaceBridgeForTesting()
                    XCTAssertEqual(chooser.emitted.count, emissionsAtInterruption)
                    XCTAssertEqual(manager.workspaceChooserPresentation, .loading)
                    XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .loading)
                    XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                }
            }
        }

        func testHeldOlderReloadCannotReportDecodeFailureAfterRealSelfEcho() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let initial = try await f.awaitCatalogProjection(window)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let before = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(before.workspaces.contains { $0.document.workspaceID == Fixture.aardvarkID })
                let gate = f.makeGate()
                let entered = Signal("older real reload held before application")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = { entered.fire()
                    await heldIO.value
                }
                bridge.requestCatalogRefresh(isRetry: false)
                try await f.wait(entered)
                var edited = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                edited.currentPromptText = "Newer self echo"
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == edited.id })
                manager.workspaces[index] = edited
                _ = try await manager.saveWorkspaceToFileAsync(edited)
                let current = await f.runtime.workspaceStore.snapshot()
                let echo = await f.projectionObserver(for: window).waitForProjection(afterGeneration: initial.generation, through: current.publicationSequence)
                XCTAssertEqual(echo?.application, .selfEchoBaseline)
                let caughtUp = try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(caughtUp.publicationSequence, current.publicationSequence)
                XCTAssertEqual(caughtUp.application, .selfEchoBaseline)
                let currentCatalog = await f.projectionObserver(for: window).waitForProjection(afterGeneration: 0, through: current.publicationSequence, requireCatalogApplication: true, timeout: .zero)
                XCTAssertNil(currentCatalog, "current catch-up is not a current completeness receipt")
                var staleDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    staleDecodes += 1
                    return InjectedDecodeFailure()
                }
                gate.release()
                await f.awaitCatalogRefresh(window)
                XCTAssertEqual(staleDecodes, 0, "stale snapshot must be rejected before decode, then refetch current cache")
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .ready)
                XCTAssertEqual(bridge.projectionObservationStateForTesting.catalogCheckpoint?.publicationSequence, initial.publicationSequence, "valid self echo catches up without certifying a newer catalog")
                bridge.afterCatalogReloadForTesting = nil
            }
        }

        func testOrdinaryCatalogFailureRejectsManagerPublicationAndCatalogFloors() async throws {
            for publicationFloor in [true, false] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                    let before = manager.workspaceChooserPresentation
                    let staleAttempt = manager.beginDomainCatalogAttempt()
                    let record = try XCTUnwrap(snapshot.workspaces.first)
                    if publicationFloor {
                        XCTAssertTrue(manager.acceptDomainAuthoritySelfEchoBaseline(
                            workspaceID: record.document.workspaceID, revisions: record.revisions,
                            digest: record.document.contentDigest, health: record.health, catalogRevision: snapshot.catalogRevision,
                            publicationSequence: snapshot.publicationSequence + 1, baselineGeneration: receipt.reconciliationGeneration,
                            authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                            operationID: nil, eventRevisions: record.revisions
                        ))
                    } else {
                        manager.applyDomainAuthorityBaseline(workspaceID: record.document.workspaceID, revisions: record.revisions, digest: record.document.contentDigest, health: record.health, catalogRevision: snapshot.catalogRevision + 1)
                    }
                    XCTAssertFalse(manager.reportDomainCatalogFailure(.modelProjection("older decode"), snapshot: snapshot, attempt: staleAttempt))
                    XCTAssertEqual(manager.workspaceChooserPresentation, before)
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                }
            }
        }

        func testFailedSaveFenceInvalidatesCachedRecordsWhenUnrelatedDigestChanges() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let record = try XCTUnwrap(snapshot.workspaces.first)
                manager.beforeFailedSaveCatalogApplicationForTesting = { actual in
                    manager.applyDomainAuthorityBaseline(workspaceID: record.document.workspaceID, revisions: record.revisions, digest: record.document.contentDigest, health: record.health, catalogRevision: actual.catalogRevision + 1)
                }
                let reconciled = await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                XCTAssertFalse(reconciled)
                manager.beforeFailedSaveCatalogApplicationForTesting = nil
                let applications = events.catalogCheckpoints.count
                var fencedDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    fencedDecodes += 1
                    return InjectedDecodeFailure()
                }
                let unrelated = try await f.commitWorkspace(named: "Unrelated changed record", window: window, awaitProjection: false)
                let changed = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: changed.publicationSequence))
                XCTAssertGreaterThan(fencedDecodes, 0, "the independent full-required fence must invalidate unchanged cached records")
                XCTAssertEqual(events.catalogCheckpoints.count, applications + 1, "available subset is accepted with a warning")
                XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
                XCTAssertFalse(try chooser.consume(.compact(maxRecent: 10)).orderedIDs.contains(unrelated.id))
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertTrue(try chooser.consume(.compact(maxRecent: 10)).orderedIDs.contains(unrelated.id))
            }
        }

        func testFailureReportCannotOverwriteNewerFailureFromLegacyIssueSubscriber() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let older = manager.beginDomainCatalogAttempt()
                var newer: WorkspaceChooserFailure?
                var issueID: UUID?
                var fired = false
                let subscription = manager.events.domainWorkspaceAuthorityIssueChanges.dropFirst().sink { issue in
                    guard issue != nil, !fired else { return }
                    fired = true
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("newer nested failure"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    newer = manager.workspaceChooserPresentation.failure
                    issueID = manager.domainWorkspaceAuthorityIssue?.id
                }
                defer { subscription.cancel() }
                XCTAssertFalse(manager.reportDomainCatalogFailure(.modelProjection("older outer failure"), snapshot: snapshot, attempt: older))
                XCTAssertTrue(fired)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure, newer)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, issueID)
                XCTAssertNotNil(issueID)
            }
        }

        func testReentrantNewerFailureSurvivesRecoveryReconciliationAndIssueClearance() async throws {
            for duringIssueClearance in [true, false] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(snapshot)
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same failure"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    var issueEmissions: [DomainWorkspaceAuthorityIssue?] = []
                    let issueObserver = manager.events.domainWorkspaceAuthorityIssueChanges.sink { issueEmissions.append($0) }
                    defer { issueObserver.cancel() }
                    let recovery = manager.beginDomainCatalogAttempt()
                    let intermediate = manager.beginDomainCatalogAttempt()
                    let generation = manager.domainCatalogReconciliationGeneration
                    var newer: WorkspaceChooserFailure?
                    var issueID: UUID?
                    var fired = false
                    @MainActor func reportNewer() {
                        guard !fired else { return }
                        fired = true
                        XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same failure"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                        newer = manager.workspaceChooserPresentation.failure
                        issueID = manager.domainWorkspaceAuthorityIssue?.id
                    }
                    let subscription: AnyCancellable = if duringIssueClearance {
                        manager.events.domainWorkspaceAuthorityIssueChanges.dropFirst().sink { issue in
                            if issue == nil { reportNewer() }
                        }
                    } else {
                        manager.events.workspacesChanges.dropFirst().sink { _ in reportNewer() }
                    }
                    defer { subscription.cancel() }
                    let result = manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: recovery)
                    XCTAssertTrue(fired)
                    XCTAssertEqual(result.rejection, .superseded)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, newer)
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, issueID)
                    XCTAssertNotNil(issueID)
                    let finalEmission = issueEmissions.last ?? nil
                    XCTAssertEqual(finalEmission?.id, issueID, "clearance must replay the nested same-payload report")
                    XCTAssertFalse(manager.reportDomainCatalogFailure(.modelProjection("intermediate must remain superseded"), snapshot: snapshot, attempt: intermediate))
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, newer)
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, issueID)
                }
            }
        }

        // MARK: #1142 Slice 7 — independent lifecycle fences

        func testHeldRetryCancellationReturnsMatchingFailureToIdleBeforeIOCompletes() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let idle = manager.workspaceChooserPresentation
                XCTAssertNotNil(idle.failure)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("real retry reload returned; completion held")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = {
                    entered.fire()
                    await heldIO.value
                }
                manager.retryWorkspaceChooser()
                try await f.wait(entered)
                XCTAssertTrue(manager.workspaceChooserPresentation.failure?.recovery.isRetrying == true)
                bridge.cancelCatalogRefresh()
                XCTAssertEqual(manager.workspaceChooserPresentation, idle, "idle must publish before held I/O returns")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).recovery, .idle)
                bridge.afterCatalogReloadForTesting = nil
                gate.release()
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(manager.workspaceChooserPresentation, idle)
            }
        }

        func testCloseWhileRetryHeldRejectsNewRefreshAndSubscriptionRevival() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let (route, recorder) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = recorder.routes.count
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("retry runtime I/O completed before close")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = {
                    entered.fire()
                    await heldIO.value
                }
                manager.retryWorkspaceChooser()
                try await f.wait(entered)
                let presentationAtClose = manager.workspaceChooserPresentation
                let emissionCount = chooser.emitted.count
                let generationAtClose = bridge.projectionObservationStateForTesting.generation
                let activeAtClose = manager.activeWorkspaceID
                window.beginClose()
                var newRefreshes = 0
                bridge.afterCatalogReloadForTesting = { newRefreshes += 1 }
                bridge.requestCatalogRefresh(isRetry: false)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertEqual(newRefreshes, 0, "even nonretry refresh must be rejected before runtime I/O")
                bridge.stop()
                bridge.start()
                XCTAssertFalse(bridge.hasActiveSubscriptionForTesting, "close cannot revive the subscription")
                bridge.afterCatalogReloadForTesting = nil
                gate.release()
                await window.joinDomainWorkspaceBridgeForTesting()
                try await f.acknowledgeRouteConsumption(recorder)
                XCTAssertEqual(chooser.emitted.count, emissionCount)
                XCTAssertEqual(manager.workspaceChooserPresentation, presentationAtClose)
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, generationAtClose)
                XCTAssertEqual(manager.activeWorkspaceID, activeAtClose)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: "")).kind, .ready)
                f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "closed held retry")
            }
        }

        func testHeldOldRunRetryCannotCreditRestartedRun() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let oldRun = try XCTUnwrap(bridge.projectionObservationStateForTesting.runID)
                let gate = f.makeGate()
                let entered = Signal("old run real retry reload returned")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = {
                    entered.fire()
                    await heldIO.value
                }
                manager.retryWorkspaceChooser()
                try await f.wait(entered)
                bridge.stop()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery, .idle)
                bridge.afterCatalogReloadForTesting = nil
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertNotEqual(checkpoint.runID, oldRun)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                let presentation = manager.workspaceChooserPresentation
                let emissions = chooser.emitted.count
                let applications = events.catalogCheckpoints.count
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                gate.release()
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, checkpoint.generation)
                XCTAssertEqual(events.catalogCheckpoints.count, applications, "old completion cannot credit the new run")
                XCTAssertEqual(chooser.emitted.count, emissions)
                XCTAssertEqual(manager.workspaceChooserPresentation, presentation)
            }
        }

        func testFailedSaveReconciliationRejectsStaleApplicationsAndKeepsFullRequiredFence() async throws {
            // Delegates to the real reconciliation routine; does not simulate a persistence save failure.
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                await window.joinDomainWorkspaceBridgeForTesting()
                let before = manager.workspaceChooserPresentation
                let generation = manager.domainCatalogReconciliationGeneration
                let applications = events.catalogCheckpoints.count
                let snapshot = await f.runtime.workspaceStore.snapshot()
                manager.workspaces = try f.decoded(snapshot)
                let system = try XCTUnwrap(snapshot.workspaces.first { $0.document.workspaceID == Fixture.defaultID })
                var reads = 0
                manager.beforeFailedSaveCatalogApplicationForTesting = { actual in
                    reads += 1
                    // A real baseline-only outcome can raise the floor without reconciling membership.
                    manager.applyDomainAuthorityBaseline(
                        workspaceID: Fixture.defaultID, revisions: system.revisions, digest: system.document.contentDigest,
                        health: system.health, catalogRevision: actual.catalogRevision + 1
                    )
                }
                let reconciled = await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                manager.beforeFailedSaveCatalogApplicationForTesting = nil
                XCTAssertFalse(reconciled, "rejected applications must not be reported as reconciled")
                XCTAssertEqual(reads, 2, "one current refetch, then terminal rejection")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                XCTAssertEqual(events.catalogCheckpoints.count, applications)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.kind, .catalogChangedDuringRefresh)
                guard case let .ready(retained, .failed(failure)) = manager.workspaceChooserPresentation,
                      case let .ready(original, _) = before
                else { return XCTFail("rejection must retain accepted rows with a warning") }
                XCTAssertEqual(retained, original)
                XCTAssertEqual(failure.recovery, .idle)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                let covering = f.catalog(snapshot, sequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision + 1)
                let metadata = manager.applyDomainWorkspaceCatalog(
                    covering, projection: .metadata(baselineGeneration: generation), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .decodedModels
                )
                XCTAssertEqual(metadata.rejection, .fullProjectionRequired, "rejected repair must leave self-echo/metadata fenced")
                let full = try manager.applyDomainWorkspaceCatalog(
                    covering, projection: .full(f.decoded(covering)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .decodedModels
                )
                XCTAssertEqual(full.receipt?.kind, .full)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    covering, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt, "only accepted full reconciliation clears the fence")
            }
        }

        func testCloseBeforeFirstCatalogRejectsProjectionAndKeepsLoadingCaptureIndependent() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                let (route, recorder) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = recorder.routes.count
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(snapshot)
                let beforeIDs = manager.workspaces.map(\.id)
                let emissions = chooser.emitted.count
                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                var restoreCompletions = 0
                window.applyWindowRestoreEntry(entry) { restoreCompletions += 1 }
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
                window.beginClose()
                XCTAssertEqual(restoreCompletions, 1)
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    snapshot, projection: .full(models), preferredActiveWorkspaceID: Fixture.requestedID,
                    rootMapPolicy: .decodedModels
                ).rejection, .closing)
                XCTAssertFalse(manager.applyDomainWorkspaceProjection(
                    [], fileURLsByWorkspaceID: [:], revisionsByWorkspaceID: [:], digestsByWorkspaceID: [:],
                    healthByWorkspaceID: [:], catalogRevision: snapshot.catalogRevision,
                    preferredActiveWorkspaceID: Fixture.requestedID, publicationSequence: snapshot.publicationSequence
                ))
                XCTAssertFalse(manager.applyDomainAuthorityMetadataProjection(
                    revisionsByWorkspaceID: [:], digestsByWorkspaceID: [:], healthByWorkspaceID: [:],
                    catalogRevision: snapshot.catalogRevision, publicationSequence: snapshot.publicationSequence
                ))
                manager.reportDomainCatalogFailure(.catalogChangedDuringRefresh, snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt())
                manager.retryWorkspaceChooser()
                window.restartDomainWorkspaceProjectionForTesting()
                await window.joinDomainWorkspaceBridgeForTesting()
                try await f.acknowledgeRouteConsumption(recorder)
                XCTAssertEqual(manager.workspaces.map(\.id), beforeIDs)
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 0)
                XCTAssertEqual(chooser.emitted.count, emissions)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    XCTAssertEqual(try chooser.consume(query).kind, .loading)
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [])
                }
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertNil(f.projectionState(for: window).runID)
                XCTAssertNil(f.projectionState(for: window).catalogCheckpoint)
                let candidate = window.sessionCaptureCandidate()
                XCTAssertEqual(candidate.entry?.workspaceID, Fixture.requestedID, "loading cannot overwrite protected capture")
                XCTAssertTrue(WindowSessionSnapshotBuilder.build(
                    version: 4, candidates: [candidate], excludedWindowIDs: [window.windowID]
                ).windows.isEmpty, "explicit close remains excluded from capture")
                f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "close before first catalog")
            }
        }

        func testReentrantCloseDuringIssueClearanceCannotPublishReadyOrCreditCheckpoint() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                XCTAssertTrue(manager.reportDomainCatalogFailure(
                    .modelProjection("catalog-wide failure"),
                    snapshot: snapshot,
                    attempt: manager.beginDomainCatalogAttempt()
                ))
                XCTAssertNotNil(manager.domainWorkspaceAuthorityIssue)
                let acceptedCount = events.catalogCheckpoints.count
                let generation = f.projectionState(for: window).generation
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let closed = Signal("close reentered during covered issue clearance")
                var emissionsAtClose: Int?
                var presentationAtClose: WorkspaceChooserPresentation?
                let observation = manager.events.domainWorkspaceAuthorityIssueChanges.sink { issue in
                    guard issue == nil else { return }
                    window.beginClose()
                    emissionsAtClose = chooser.emitted.count
                    presentationAtClose = manager.workspaceChooserPresentation
                    closed.fire()
                }
                defer { observation.cancel() }
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                try await f.wait(closed)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(chooser.emitted.count, emissionsAtClose)
                XCTAssertEqual(manager.workspaceChooserPresentation, presentationAtClose)
                XCTAssertEqual(events.catalogCheckpoints.count, acceptedCount, "close must fence the returning caller's acceptance checkpoint")
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, generation)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .ready)
            }
        }

        func testCloseFromReadyEmissionDoesNotCreditReturningBridgeCheckpoint() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let closed = Signal("close from accepted chooser emission")
                var acceptedBeforeClose: WorkspaceChooserPresentation?
                var emissionCount: Int?
                var observed: [WorkspaceChooserPresentation] = []
                let observation = manager.events.workspaceChooserPresentationChanges.sink { value in
                    observed.append(value)
                    guard case .ready = value else { return }
                    acceptedBeforeClose = value
                    emissionCount = observed.count
                    window.beginClose()
                    closed.fire()
                }
                defer { observation.cancel() }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(closed)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(manager.workspaceChooserPresentation, acceptedBeforeClose, "the ready emission preceded close")
                XCTAssertEqual(observed.count, emissionCount, "no further chooser publication after close")
                XCTAssertEqual(chooser.emitted, observed, "subscriber order cannot change the emitted content")
                XCTAssertTrue(events.catalogCheckpoints.isEmpty, "the returning Bridge cannot credit an application after close")
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, 0)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
            }
        }

        // MARK: #1142 Slice 6 — production mutations and chooser policy

        func testRealAuthorityMembershipAndLibraryOpenUpdateBothChooserQueries() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let compact = WorkspaceChooserQuery.compact(maxRecent: 10)
                let expanded = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                }

                let inserted = try await f.commitWorkspace(named: "M inserted", window: window)
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [Fixture.aardvarkID, inserted.id, Fixture.requestedID])
                }
                f.releaseAllGates()
                let requested = try XCTUnwrap(manager.workspace(withID: Fixture.requestedID))
                let oldRecency = requested.lastUsed
                let opened = await manager.openWorkspaceFromLibrary(requested)
                XCTAssertTrue(opened.didSwitch)
                XCTAssertGreaterThan(try XCTUnwrap(manager.workspace(withID: requested.id)).lastUsed, oldRecency)
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [requested.id, Fixture.aardvarkID, inserted.id])
                }
                let deleted = try await manager.deleteWorkspaceAsync(XCTUnwrap(manager.workspace(withID: inserted.id)))
                XCTAssertTrue(deleted)
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [requested.id, Fixture.aardvarkID])
                }
            }
        }

        func testProductionChooserRankingSearchVisibilityAndLibraryCollectionTransitions() async throws {
            var newest = Fixture.model(id: UUID(), name: "Z newest")
            newest.lastUsed = Date(timeIntervalSince1970: 1_780_000_020)
            var alphaLow = try Fixture.model(id: XCTUnwrap(UUID(uuidString: "10000000-0000-0000-0000-000000000001")), name: "alpha")
            var alphaHigh = try Fixture.model(id: XCTUnwrap(UUID(uuidString: "20000000-0000-0000-0000-000000000001")), name: "ALPHA")
            var beta = Fixture.model(id: UUID(), name: "Beta")
            alphaLow.lastUsed = Date(timeIntervalSince1970: 1_780_000_010)
            alphaHigh.lastUsed = alphaLow.lastUsed
            beta.lastUsed = alphaLow.lastUsed
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent("Chooser-search-\(UUID())")
            let folder = parent.appendingPathComponent("CaseNeedle")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: parent) }
            beta.repoPaths = [folder.path]
            beta.isSavedWorkspace = true
            var hidden = Fixture.model(id: UUID(), name: "Hidden")
            hidden.isHiddenInMenus = true
            hidden.lastUsed = Date(timeIntervalSince1970: 1_780_000_050)
            var temporary = Fixture.model(id: UUID(), name: "Temporary")
            temporary.isSavedWorkspace = false
            temporary.lastUsed = Date(timeIntervalSince1970: 1_780_000_060)
            let seeds = [Fixture.standardSeeds[0], alphaHigh, hidden, beta, newest, temporary, alphaLow]
            try await Fixture.run(seeds: seeds) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                let temp = WorkspaceChooserQuery.expanded(collection: .temporary, searchText: "")
                let ranked = [newest.id, alphaLow.id, alphaHigh.id, beta.id]
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, ranked, "recency, localized name, then UUID")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 2)).orderedIDs, [newest.id, alphaLow.id])
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 0)).orderedIDs, [])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [temporary.id])
                let name = try chooser.consume(.expanded(collection: .saved, searchText: " \nAlPhA\t "))
                XCTAssertEqual(name.orderedIDs, [alphaLow.id, alphaHigh.id])
                XCTAssertEqual(name.trimmedQuery, "AlPhA")
                let path = try chooser.consume(.expanded(collection: .saved, searchText: "  caseneedle\n"))
                XCTAssertEqual(path.orderedIDs, [beta.id])
                let noMatch = try chooser.consume(.expanded(collection: .saved, searchText: "  absent  "))
                XCTAssertEqual(noMatch.kind, .ready)
                XCTAssertEqual(noMatch.orderedIDs, [])
                XCTAssertEqual(noMatch.collection, .saved)
                XCTAssertEqual(noMatch.trimmedQuery, "absent")
                XCTAssertNil(noMatch.failure)
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: " \n\t")).orderedIDs, ranked)

                try await manager.setWorkspaceLibraryMembership(XCTUnwrap(manager.workspace(withID: newest.id)), saved: false)
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, [alphaLow.id, alphaHigh.id, beta.id])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [temporary.id, newest.id])
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 2)).orderedIDs, [alphaLow.id, alphaHigh.id])
                try await manager.setWorkspaceLibraryMembership(XCTUnwrap(manager.workspace(withID: newest.id)), saved: true)
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, ranked)
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [temporary.id])
            }
        }

        func testLocalDeltasPreserveIncompleteWarningsAndUntouchedRetainedMembership() async throws {
            let introduced = Fixture.model(id: UUID(), name: "C partial-only")
            for retainsComplete in [false, true] {
                try await Fixture.run(seeds: Fixture.standardSeeds + [introduced]) { f in
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    let base = await f.runtime.workspaceStore.snapshot()
                    if retainsComplete {
                        let complete = f.catalog(base, sequence: 10, catalogRevision: 10, dropping: [introduced.id])
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            complete, projection: .full(f.decoded(complete)), preferredActiveWorkspaceID: nil,
                            rootMapPolicy: .snapshotMetadata
                        ).receipt)
                    }
                    let partial = f.catalog(
                        base, sequence: 11, catalogRevision: 11,
                        dropping: [Fixture.requestedID], unavailable: [Fixture.requestedID]
                    )
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        partial, projection: .full(f.decoded(partial)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let failure = try XCTUnwrap(receipt.completeness.failure)
                    let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                    let compact = WorkspaceChooserQuery.compact(maxRecent: 10)
                    let expected = retainsComplete ? [Fixture.aardvarkID] : [Fixture.aardvarkID, introduced.id]
                    let before = try chooser.consume(saved)
                    XCTAssertEqual(before.orderedIDs, expected)
                    XCTAssertEqual(before.failureID, failure.id)
                    XCTAssertEqual(manager.workspaces.contains { $0.id == Fixture.requestedID }, retainsComplete, "retain only a last-known accepted unavailable member")
                    XCTAssertTrue(manager.workspaces.contains { $0.id == introduced.id })

                    let a = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                    manager.workspaces[a].lastUsed = Date(timeIntervalSince1970: 1_780_000_100)
                    let local = manager.createWorkspace(name: "Local temporary", repoPaths: [], ephemeral: true, savedInLibrary: false)
                    for query in [saved, compact] {
                        let consumed = try chooser.consume(query)
                        XCTAssertEqual(consumed.orderedIDs, expected)
                        XCTAssertEqual(consumed.source, before.source)
                        XCTAssertEqual(consumed.failure, failure, "local deltas never recertify the incomplete reconciliation")
                    }
                    XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [local.id])
                    guard case let .ready(rows, .failed(warning)) = manager.workspaceChooserPresentation else {
                        return XCTFail("local changes must preserve warning and accepted rows")
                    }
                    XCTAssertEqual(rows.workspaces.first { $0.id == Fixture.aardvarkID }?.lastUsed, Date(timeIntervalSince1970: 1_780_000_100))
                    XCTAssertEqual(warning, failure)

                    // The partial-only row is not a local insertion; editing it must not add it to retained membership.
                    let c = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == introduced.id })
                    manager.workspaces[c].currentPromptText = "local edit to partial row"
                    manager.workspaces.removeAll { $0.id == Fixture.aardvarkID }
                    let remaining = retainsComplete ? [] : [introduced.id]
                    if case let .ready(catalog, _) = manager.workspaceChooserPresentation {
                        XCTAssertEqual(catalog.workspaces.contains { $0.id == Fixture.requestedID }, retainsComplete)
                    }
                    for query in [saved, compact] {
                        let consumed = try chooser.consume(query)
                        XCTAssertEqual(consumed.orderedIDs, remaining, "a local removal leaves only available, accepted rows")
                        XCTAssertEqual(consumed.source, before.source)
                        XCTAssertEqual(consumed.failure, failure)
                    }
                }
            }
        }

        func testAcceptedCatalogPreservesOwnedEphemeralsAndPendingCreationButNotLegacyGhost() async throws {
            let ghost = Fixture.model(id: UUID(), name: "Legacy ghost")
            try await Fixture.run(seeds: Fixture.standardSeeds + [ghost]) { f in
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let manager = f.makeManager()
                let chooser = f.makeChooserRecorder(manager: manager)
                XCTAssertNil(manager.workspace(withID: ghost.id), "authority-backed constructor skips legacy ghost")
                manager.workspaces = [ghost]
                let base = await f.runtime.workspaceStore.snapshot()
                let gate = f.makeGate()
                let prepared = Signal("pending creation stopped before authority publication")
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                    await prepared.fire()
                    await gate.wait()
                }
                defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
                let pending = manager.createWorkspace(name: "Pending saved", repoPaths: [])
                let join = f.startOwned { await manager.finishWorkspaceCreation(workspaceIDs: [pending.id]) }
                try await f.wait(prepared)
                let local = manager.createWorkspace(name: "Local temporary", repoPaths: [], ephemeral: true, savedInLibrary: false)
                var decoded = try f.decoded(base)
                let incoming = try XCTUnwrap(decoded.firstIndex { $0.id == Fixture.requestedID })
                decoded[incoming].isEphemeral = true
                let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt)
                XCTAssertEqual(receipt.completeness, .complete)
                XCTAssertNil(manager.workspace(withID: ghost.id), "legacy membership is not a pending creation")
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID), "incoming ephemeral is excluded")
                XCTAssertNotNil(manager.workspace(withID: pending.id), "owned pending publication survives")
                XCTAssertNotNil(manager.workspace(withID: local.id), "local ephemeral survives")
                for query in [WorkspaceChooserQuery.compact(maxRecent: 10), .expanded(collection: .saved, searchText: "")] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [pending.id, Fixture.aardvarkID])
                }
                XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [local.id])
                gate.release()
                await join.value
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                let current = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(current.workspaces.contains { $0.document.workspaceID == pending.id }, "the real creation completes")
            }
        }

        func testPassivePinnedCatalogFollowsOwningWindowUnpinArchiveAndRestore() async throws {
            var seeds = Fixture.standardSeeds
            let targetWorkspaceIndex = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
            var target = ComposeTabState(name: "Archive target")
            let sessionID = UUID()
            target.activeAgentSessionID = sessionID
            target.isPinned = true
            seeds[targetWorkspaceIndex].composeTabs.append(target)
            try await Fixture.run(seeds: seeds) { f in
                let initial = await f.runtime.workspaceStore.snapshot()
                let registered = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                var located = try JSONDecoder().decode(WorkspaceModel.self, from: registered.document.documentBytes)
                located.customStoragePath = registered.document.fileURL.deletingLastPathComponent()
                let seedClient = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -1363)
                let locationSaved = try await seedClient.save(
                    located,
                    fileURL: registered.document.fileURL,
                    expectedWorkspaceRevision: registered.revisions.workingRevision,
                    expectedContentDigest: registered.document.contentDigest
                )
                XCTAssertEqual(locationSaved.disposition, .applied)
                let payload = AgentSession(
                    id: sessionID,
                    workspaceID: located.id,
                    composeTabID: target.id,
                    name: target.name,
                    agentKind: AgentProviderKind.claudeCode.rawValue
                )
                let payloadURL = try await AgentSessionDataService.shared.saveAgentSession(payload, for: located)
                XCTAssertEqual(
                    payloadURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
                    registered.document.fileURL.deletingLastPathComponent().standardizedFileURL
                )
                let owner = f.makeWindow()
                let mirror = f.makeWindow()
                for window in [owner, mirror] {
                    await window.workspaceManager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                let selected = try XCTUnwrap(owner.workspaceManager.workspace(withID: Fixture.aardvarkID))
                let switched = await owner.workspaceManager.switchWorkspace(to: selected, saveState: false)
                XCTAssertTrue(switched.didSwitch)
                let restored = await owner.agentModeViewModel.ensureSessionReady(tabID: target.id, reconnectActiveProviders: false)
                XCTAssertEqual(restored.activeAgentSessionID, sessionID)
                XCTAssertTrue(restored.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertEqual(owner.agentModeViewModel.ownerValidatedSessionIndex[sessionID]?.tabID, target.id)
                let ownerHost = owner.agentModeViewModel.runtimeHost
                XCTAssertTrue(ownerHost.scope.sessions[target.id] === restored)
                XCTAssertFalse(mirror.agentModeViewModel.runtimeHost === ownerHost)
                XCTAssertNotEqual(mirror.workspaceManager.activeWorkspaceID, selected.id)
                XCTAssertEqual(mirror.workspaceManager.workspace(withID: selected.id)?.composeTabs.last?.isPinned, true)
                let originalMirrorVersion = mirror.workspaceManager.debugStateVersionForWorkspace(selected.id)
                let organizer = OpenWindowsAgentSessionOrganizer(windows: { [owner, mirror] })

                @MainActor
                func acknowledgeOwnerSave() async throws {
                    // A real owner persistence acknowledgement, not a test-only queue flush.
                    let outcome = await owner.workspaceManager.pollAndSaveStateWithOutcomeAsync()
                    XCTAssertTrue(outcome.acceptedForLifecycleAdmission, "\(outcome)")
                    for window in [owner, mirror] {
                        try await f.awaitCaughtUpWithCatalogBaseline(window)
                    }
                }
                @MainActor
                func assertCarrier(archived: Bool) async throws {
                    let catalog = await f.runtime.workspaceStore.snapshot()
                    let record = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == selected.id })
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                    let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: record.document.fileURL))
                    let ownerProjection = try XCTUnwrap(owner.workspaceManager.workspace(withID: selected.id))
                    let mirrorProjection = try XCTUnwrap(mirror.workspaceManager.workspace(withID: selected.id))
                    for (source, workspace) in [("canonical", canonical), ("disk", disk), ("owner", ownerProjection), ("mirror", mirrorProjection)] {
                        XCTAssertEqual(workspace.composeTabs.contains { $0.id == target.id }, !archived, source)
                        XCTAssertEqual(workspace.stashedTabs.contains { $0.tab.id == target.id }, archived, source)
                        let carrier = try XCTUnwrap(
                            workspace.composeTabs.first { $0.id == target.id }
                                ?? workspace.stashedTabs.first { $0.tab.id == target.id }?.tab
                        )
                        XCTAssertFalse(carrier.isPinned, source)
                        XCTAssertEqual(carrier.activeAgentSessionID, sessionID, source)
                    }
                    XCTAssertEqual(organizer.state(of: sessionID)?.isArchived, archived)
                    XCTAssertEqual(
                        mirror.workspaceManager.debugStateVersionForWorkspace(selected.id),
                        originalMirrorVersion,
                        "A passive catalog must not request a repair of another window's accepted mutation"
                    )
                }

                XCTAssertEqual(organizer.setPinned(false, sessionIDs: [sessionID]), [sessionID])
                try await acknowledgeOwnerSave()
                try await assertCarrier(archived: false)
                let archived = await organizer.archive([sessionID], isAuthorized: { _ in true })
                XCTAssertEqual(archived.archived, [sessionID])
                try await acknowledgeOwnerSave()
                try await assertCarrier(archived: true)

                // A later full catalog projection must not re-arm the old pin or revive its tab.
                var unrelated = try XCTUnwrap(owner.workspaceManager.workspace(withID: Fixture.requestedID))
                unrelated.name = "Unrelated catalog update"
                let before = await f.runtime.workspaceStore.snapshot()
                let prior = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == unrelated.id })
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -1363)
                let saved = try await client.save(
                    unrelated,
                    fileURL: prior.document.fileURL,
                    expectedWorkspaceRevision: prior.revisions.workingRevision,
                    expectedContentDigest: prior.document.contentDigest
                )
                XCTAssertEqual(saved.disposition, .applied)
                for window in [owner, mirror] {
                    try await f.awaitCatalogProjection(window)
                }
                try await assertCarrier(archived: true)

                // Archive undo uses this same unarchive owner path; verify canonical and disk readback.
                let unarchived = await organizer.unarchive([sessionID], isAuthorized: { _ in true })
                XCTAssertEqual(unarchived.restored, [sessionID])
                XCTAssertTrue(unarchived.failures.isEmpty)
                // No caller-triggered save may be needed to make an acknowledged restore durable.
                for window in [owner, mirror] {
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                try await assertCarrier(archived: false)
                await owner.workspaceManager.debugDrainScheduledSaves()
                for window in [owner, mirror] {
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                try await assertCarrier(archived: false)
            }
        }

        func testCanonicalOversightDisplaySurvivesRestoreRenameAndPresenterDeparture() async throws {
            var seeds = Fixture.standardSeeds
            let index = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
            let sessionID = UUID()
            let tab = ComposeTabState(name: "Restored oversight lane", activeAgentSessionID: sessionID)
            seeds[index].composeTabs.append(tab)
            try await Fixture.run(seeds: seeds) { fixture in
                let window = fixture.makeWindow()
                let workspaceManager = window.workspaceManager
                let vm = window.agentModeViewModel
                await workspaceManager.awaitInitialized()
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                let workspace = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                let payload = AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name)
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                let opened = await workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(opened.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                let host = try XCTUnwrap(adopted ? vm.runtimeHost : nil)
                fixture.ownAgentHostForCleanup(host)
                let restored = await vm.ensureSessionReady(tabID: tab.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                XCTAssertEqual(restored.activeAgentSessionID, sessionID)
                let links = try XCTUnwrap(host.scope.linkExecution)
                let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: tab.id))
                let manager = WindowStatesManager.shared
                let restoredCandidate = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(restoredCandidate.displayName, tab.name)
                XCTAssertEqual(restoredCandidate.locationLabel, "\(workspace.name) (main)")

                window.promptManager.renameComposeTab(tab.id, to: "Renamed oversight lane")
                workspaceManager.renameWorkspace(workspace, newName: "Renamed oversight workspace")
                await workspaceManager.debugDrainScheduledSaves()
                try await AsyncTestWait.waitUntil("local renames reached canonical workspace metadata") {
                    let metadata = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)?.document.metadata
                    return metadata?.name == "Renamed oversight workspace"
                        && metadata?.contexts.first(where: { $0.identity.contextID == tab.id })?.name == "Renamed oversight lane"
                }
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                let candidates = manager.sessionLinkHost.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: true)[sessionID]
                XCTAssertEqual(candidates?.count, 1)
                let renamed = try XCTUnwrap(candidates?.first)
                XCTAssertEqual(renamed.domainEndpoint, endpoint)
                XCTAssertEqual(renamed.displayName, "Renamed oversight lane")
                XCTAssertEqual(renamed.locationLabel, "Renamed oversight workspace (main)")

                // Labels come from the live binding, even when its checkout is not on disk.
                let worktreeID = UUID().uuidString
                vm.test_commitWorktreeBindings([.init(
                    id: worktreeID, repositoryID: worktreeID, repoKey: "test",
                    logicalRootPath: workspace.repoPaths.first ?? "/nonexistent/test-root", worktreeID: worktreeID,
                    worktreeRootPath: "/nonexistent/oversight-test-worktree", visualLabel: "Review checkout", source: "test"
                )], to: restored)
                let bound = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(bound.locationLabel, "Review checkout")
                try assertNewLaneUpdate(target: bound, label: "Review checkout: Renamed oversight lane")
                vm.test_commitWorktreeBindings([], to: restored)

                let other = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.requestedID))
                let switched = await workspaceManager.requestWorkspaceSwitch(to: other, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let otherReady = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                XCTAssertTrue(otherReady)
                XCTAssertFalse(host.scope.presentation.hasPresenter(for: restored))
                let retained = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(retained.displayName, renamed.displayName)
                XCTAssertEqual(retained.locationLabel, renamed.locationLabel)

                // Take the external editor's revision only after the outgoing window's writes.
                // Working-document commits are tracked separately from scheduled saves.
                try await fixture.acknowledgeWindowObservers(window)
                await workspaceManager.debugDrainScheduledSaves()
                await workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -1828)
                let snapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                let record = try XCTUnwrap(snapshot)
                var changed = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                changed.name = "Canonical workspace name"
                let tabIndex = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == tab.id })
                changed.composeTabs[tabIndex].name = "Canonical lane name"
                let saved = try await authority.save(
                    changed, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                guard saved.disposition == .applied else {
                    return XCTFail("Canonical rename failed: \(saved.disposition), \(String(describing: saved.errorCode))")
                }
                try await fixture.awaitCatalogProjection(window)
                let reloaded = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(reloaded.displayName, "Canonical lane name")
                XCTAssertEqual(reloaded.locationLabel, "Canonical workspace name (main)")

                try await assertCanonicalOversightLabelsThroughCoveredReconciliations(
                    window: window, endpoint: endpoint, authority: authority, fixture: fixture
                )
            }
        }

        func testWorkspaceAdoptionMarksReadyAndRecordsLifecycleOwnerBeforeProjectionNotification() async throws {
            try await Fixture.run(seeds: Fixture.standardSeeds) { fixture in
                let window = fixture.makeWindow()
                let workspaceManager = window.workspaceManager
                let vm = window.agentModeViewModel
                await workspaceManager.awaitInitialized()
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)

                let workspace = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                var observations: [(awaiting: Bool, matchesOwner: Bool)] = []
                let observer = NotificationCenter.default.addObserver(
                    forName: .agentSessionLinkOverseerProjectionDidChange,
                    object: vm,
                    queue: nil
                ) { _ in
                    MainActor.assumeIsolated {
                        guard vm.runtimeHost.workspaceActivation?.key.owner.workspaceID == workspace.id else { return }
                        observations.append((
                            awaiting: vm.isAwaitingWorkspaceAdoption,
                            matchesOwner: vm.runtimeHost.workspaceActivation?.lifecycleProjectionOwner === vm.sessionIndexStore
                        ))
                    }
                }
                defer { NotificationCenter.default.removeObserver(observer) }

                let opened = await workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(opened.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adopted)
                fixture.ownAgentHostForCleanup(vm.runtimeHost)

                XCTAssertFalse(observations.isEmpty, "Expected synchronous projection notification during workspace adoption")
                for observed in observations {
                    XCTAssertFalse(observed.awaiting, "Destination must not still report isAwaitingWorkspaceAdoption when projection notifies")
                    XCTAssertTrue(observed.matchesOwner, "Destination must record lifecycleProjectionOwner before projection notifies")
                }
            }
        }

        func testWorkspaceAdoptionReusesUnpinnedRetainedHostWhenActiveTabIsUnloaded() async throws {
            var seeds = Fixture.standardSeeds
            let index = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
            let sessionID1 = UUID()
            let sessionID2 = UUID()
            let tab1 = ComposeTabState(name: "Retained tab", activeAgentSessionID: sessionID1)
            let tab2 = ComposeTabState(name: "Unloaded active tab", activeAgentSessionID: sessionID2)
            seeds[index].composeTabs = [tab1, tab2]
            seeds[index].activeComposeTabID = tab1.id
            try await Fixture.run(seeds: seeds) { fixture in
                let window = fixture.makeWindow()
                let workspaceManager = window.workspaceManager
                let vm = window.agentModeViewModel
                await workspaceManager.awaitInitialized()
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)

                let workspace = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(id: sessionID1, workspaceID: workspace.id, composeTabID: tab1.id, name: tab1.name),
                    for: workspace
                )
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(id: sessionID2, workspaceID: workspace.id, composeTabID: tab2.id, name: tab2.name),
                    for: workspace
                )

                // Visit aardvark and hydrate only tab1, leaving tab2 unloaded.
                let opened = await workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(opened.didSwitch)
                let adoptedInitial = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adoptedInitial)
                let originalHost = vm.runtimeHost
                fixture.ownAgentHostForCleanup(originalHost)
                let restored1 = await vm.ensureSessionReady(tabID: tab1.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                XCTAssertEqual(restored1.activeAgentSessionID, sessionID1)
                XCTAssertNil(originalHost.scope.sessions[tab2.id], "tab2 should remain unloaded on originalHost")

                // Switch away to requested so originalHost detaches while retaining tab1.
                let other = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.requestedID))
                let switchedAway = await workspaceManager.requestWorkspaceSwitch(to: other, silent: true)
                XCTAssertTrue(switchedAway.didSwitch)
                let adoptedOther = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                XCTAssertTrue(adoptedOther)

                // Advance aardvark's canonical activeComposeTabID to unloaded tab2 while away.
                await workspaceManager.debugDrainScheduledSaves()
                let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -1829)
                let snapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                let record = try XCTUnwrap(snapshot)
                var updated = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                updated.activeComposeTabID = tab2.id
                let saved = try await authority.save(
                    updated, fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(saved.disposition, .applied)
                try await fixture.awaitCatalogProjection(window)

                // Switching back to aardvark whose active tab is unloaded must re-adopt originalHost
                // (which still owns tab1) instead of creating a duplicate host for the same workspace.
                let reloadedAardvark = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                let switchedBack = await workspaceManager.requestWorkspaceSwitch(to: reloadedAardvark, silent: true)
                XCTAssertTrue(switchedBack.didSwitch)
                let adoptedReturn = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adoptedReturn)
                XCTAssertTrue(vm.runtimeHost === originalHost, "Returning to a workspace whose active tab is unloaded must reuse its unpinned retained host")

                let restored2 = await vm.ensureSessionReady(tabID: tab2.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                XCTAssertEqual(restored2.activeAgentSessionID, sessionID2)
                XCTAssertTrue(restored2.permitsBoundOperationAndSave)

                let leftAgain = await workspaceManager.requestWorkspaceSwitch(to: other, silent: true)
                XCTAssertTrue(leftAgain.didSwitch)
                let adoptedAway = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                XCTAssertTrue(adoptedAway)

                // The active tab still has its exact writer. An inactive retained tab that
                // cannot present its session must not veto adoption of the active writer.
                restored1.hasLoadedPersistedState = false
                defer { restored1.hasLoadedPersistedState = true }
                let returnedAgain = await workspaceManager.requestWorkspaceSwitch(to: reloadedAardvark, silent: true)
                XCTAssertTrue(returnedAgain.didSwitch)
                let adoptedExactWriter = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adoptedExactWriter)
                XCTAssertTrue(vm.runtimeHost === originalHost)
            }
        }

        func testProductionLifecycleClaimsStillProtectOwnedPinsAndInactiveLiveSessions() async throws {
            for inactiveLiveSession in [false, true] {
                var seeds = Fixture.standardSeeds
                let index = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
                var target = ComposeTabState(name: "Protected target")
                let sessionID = UUID()
                target.activeAgentSessionID = sessionID
                target.isPinned = !inactiveLiveSession
                seeds[index].composeTabs.append(target)
                try await Fixture.run(seeds: seeds) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let workspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    let vm = window.agentModeViewModel
                    if inactiveLiveSession {
                        let payload = AgentSession(
                            id: sessionID, workspaceID: workspace.id, composeTabID: target.id, name: target.name,
                            autoWakeOnOversightUpdates: false
                        )
                        _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                    }
                    let opened = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(opened.didSwitch)
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    let host = try XCTUnwrap(adopted ? vm.runtimeHost : nil)
                    f.ownAgentHostForCleanup(host)
                    if inactiveLiveSession {
                        let session = await vm.ensureSessionReady(tabID: target.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                        XCTAssertEqual(session.activeAgentSessionID, sessionID)
                        XCTAssertTrue(session.permitsBoundOperationAndSave)
                        XCTAssertFalse(session.runState.isActive, "An idle live owner still needs protection during workspace teardown")
                        let other = try XCTUnwrap(manager.workspace(withID: Fixture.requestedID))
                        let switched = await manager.requestWorkspaceSwitch(to: other, saveState: false, silent: true)
                        XCTAssertTrue(switched.didSwitch)
                        let otherReady = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                        XCTAssertTrue(otherReady)
                        XCTAssertNotEqual(manager.activeWorkspaceID, Fixture.aardvarkID)
                        XCTAssertFalse(host === vm.runtimeHost)
                        XCTAssertTrue(host.scope.sessions[target.id] === session)
                        XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
                    } else {
                        XCTAssertNotEqual(
                            manager.activeWorkspace?.activeComposeTabID,
                            target.id,
                            "Every cold pin in the owned workspace is protected, not only the selected tab"
                        )
                        XCTAssertNil(try vm.authoritativeLiveSession(for: sessionID))
                    }
                    let originalVersion = manager.debugStateVersionForWorkspace(Fixture.aardvarkID)
                    let before = await f.runtime.workspaceStore.snapshot()
                    let record = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    var damaged = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                    damaged.composeTabs.removeAll { $0.id == target.id }
                    damaged.stashedTabs.append(StashedTab(tab: target))
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -1363)
                    let saved = try await client.save(
                        damaged,
                        fileURL: record.document.fileURL,
                        expectedWorkspaceRevision: record.revisions.workingRevision,
                        expectedContentDigest: record.document.contentDigest
                    )
                    XCTAssertEqual(saved.disposition, .applied)
                    try await f.awaitCatalogProjection(window)
                    let repaired = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    XCTAssertEqual(repaired.composeTabs.first { $0.id == target.id }, target)
                    XCTAssertFalse(repaired.stashedTabs.contains { $0.tab.id == target.id })
                    XCTAssertGreaterThan(manager.debugStateVersionForWorkspace(Fixture.aardvarkID), originalVersion)
                }
            }
        }

        func testCallerRootMapContractsAndProductionLifecycleOverlayReachChooser() async throws {
            try await Fixture.run { f in
                let base = await f.runtime.workspaceStore.snapshot()
                for policy in [DomainCatalogRootMapPolicy.snapshotMetadata, .decodedModels] {
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    manager.workspaces = try f.decoded(base)
                    let a = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                    var protectedTab = try XCTUnwrap(manager.workspaces[a].composeTabs.first)
                    protectedTab.name = "Protected local tab"
                    protectedTab.activeAgentSessionID = UUID()
                    manager.workspaces[a].composeTabs[0] = protectedTab
                    let lifecycle = AgentSessionLifecycleAuthority()
                    let claim = AgentSessionLifecycleAuthority.ProtectionClaim(
                        identity: .init(
                            workspaceID: Fixture.aardvarkID, tabID: protectedTab.id,
                            sessionID: protectedTab.activeAgentSessionID, persistentBindingGeneration: nil,
                            bindingTransitionGeneration: 0
                        ),
                        tab: protectedTab, isLive: true, isActive: true, isPinned: false, hasActiveRun: true
                    )
                    manager.setAgentSessionProjectionReconciler { projected, current, repairBaselines in
                        lifecycle.reconcileProjection(
                            projectedWorkspaces: projected, currentWorkspaces: current, claims: [claim], repairBaselines: repairBaselines
                        )
                    }
                    var models = try f.decoded(base)
                    let projectedA = try XCTUnwrap(models.firstIndex { $0.id == Fixture.aardvarkID })
                    models[projectedA].repoPaths = ["/isolated/cached-overlay"]
                    let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                        base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: policy
                    ).receipt)
                    XCTAssertEqual(receipt.completeness, .complete)
                    let expectedRoots = policy == .snapshotMetadata ? [] : ["/isolated/cached-overlay"]
                    let reconciled = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    XCTAssertEqual(reconciled.repoPaths, expectedRoots, "Bridge uses metadata; manager callers preserve decoded roots")
                    XCTAssertEqual(reconciled.composeTabs.first, protectedTab, "real lifecycle policy preserves the owned live tab")
                    guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                        return XCTFail("accepted overlay must reach the coherent chooser catalog")
                    }
                    let row = try XCTUnwrap(catalog.workspaces.first { $0.id == Fixture.aardvarkID })
                    XCTAssertEqual(row.repoPaths, expectedRoots)
                    XCTAssertEqual(row.composeTabs.first, protectedTab)
                    await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                    for query in [WorkspaceChooserQuery.compact(maxRecent: 10), .expanded(collection: .saved, searchText: "")] {
                        XCTAssertEqual(
                            try chooser.consume(query).orderedIDs,
                            policy == .snapshotMetadata ? [Fixture.aardvarkID, Fixture.requestedID] : [Fixture.requestedID]
                        )
                    }
                    let pathMatch = try chooser.consume(.expanded(collection: .saved, searchText: " cached-overlay "))
                    XCTAssertEqual(pathMatch.orderedIDs, [])
                }
            }
        }

        func testImportFenceSuppressesLocalMirroringUntilAvailableCatalogAcceptance() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                let compact = WorkspaceChooserQuery.compact(maxRecent: 10)
                let before = try chooser.consume(saved)
                let ghost = Fixture.model(id: UUID(), name: "Imported ghost")
                let generation = manager.domainCatalogReconciliationGeneration
                let acceptedCount = events.catalogCheckpoints.count
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    id == Fixture.aardvarkID ? InjectedDecodeFailure() : nil
                }
                manager.replaceWorkspacesFromUnacceptedImport(manager.workspaces + [ghost])
                XCTAssertEqual(try chooser.consume(saved), before, "unaccepted replacement never mirrors")
                let a = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                manager.workspaces[a].name = "Unaccepted local rename"
                let local = manager.createWorkspace(name: "Local during fence", repoPaths: [], ephemeral: true, savedInLibrary: false)
                XCTAssertEqual(try chooser.consume(saved), before, "subsequent local mutations stay fenced")
                XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [])
                await f.awaitCatalogRefresh(window)
                XCTAssertEqual(events.catalogCheckpoints.count, acceptedCount + 1, "valid members are accepted independently of a decode failure")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation + 1)
                let failure = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(failure.kind, .unavailableMembers([Fixture.aardvarkID]))
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    snapshot, projection: .metadata(baselineGeneration: generation), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).rejection, .fullProjectionRequired, "metadata cannot repair an import baseline")
                for query in [saved, compact] {
                    let consumed = try chooser.consume(query)
                    XCTAssertEqual(consumed.orderedIDs, [Fixture.requestedID])
                    XCTAssertEqual(consumed.source, before.source)
                    XCTAssertEqual(consumed.failureID, failure.id)
                }

                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                XCTAssertTrue(manager.workspaceChooserPresentation.failure?.recovery.isRetrying == true)
                await f.awaitCatalogRefresh(window)
                let applications = events.catalogCheckpoints.dropFirst(acceptedCount).compactMap(\.catalogReceipt)
                XCTAssertEqual(applications.map(\.kind), [.full, .full], "Retry must force full, not reuse Bridge metadata caches")
                XCTAssertNil(manager.workspace(withID: ghost.id))
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID)?.name, "Aardvark")
                for query in [saved, compact] {
                    let consumed = try chooser.consume(query)
                    XCTAssertEqual(consumed.orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                    XCTAssertNil(consumed.failure)
                }
                XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [local.id])
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return catalog.workspaces.contains { $0.id == ghost.id } }
                    return false
                })
            }
        }

        func testNonAuthorityManagerIsLocallyReadyWithoutBridgeAndKeepsLocalMutationsVisible() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager(withAuthority: false)
                let chooser = f.makeChooserRecorder(manager: manager)
                let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                let temp = WorkspaceChooserQuery.expanded(collection: .temporary, searchText: "")
                for query in [WorkspaceChooserQuery.compact(maxRecent: 10), saved] {
                    let initial = try chooser.consume(query)
                    XCTAssertEqual(initial.kind, .ready)
                    XCTAssertEqual(initial.source, .local)
                    XCTAssertNil(initial.failure)
                    XCTAssertEqual(initial.orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                }
                let local = manager.createWorkspace(name: "Local temporary", repoPaths: [], ephemeral: true, savedInLibrary: false)
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [local.id])
                try await manager.setWorkspaceLibraryMembership(XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID)), saved: false)
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [local.id, Fixture.aardvarkID])
                manager.reloadWorkspacesFromDisk()
                let reloaded = try chooser.consume(saved)
                XCTAssertEqual(reloaded.source, .local)
                XCTAssertNil(reloaded.failure)
                XCTAssertEqual(reloaded.orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [local.id, Fixture.aardvarkID])
            }
        }

        func testUnregisteredSameWindowDocumentCommitRequiresFreshProjection() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let initial = try await f.awaitCatalogProjection(window)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                let currentRecord = await client.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let record = try XCTUnwrap(currentRecord)
                var submitted = try manager.decodeDomainWorkspaceCatalogRecord(record)
                submitted.currentPromptText = "Canonical document submitted outside this manager"
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == submitted.id })
                manager.workspaces[index].currentPromptText = "Unrelated local overlay"
                var targetDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    if id == Fixture.aardvarkID { targetDecodes += 1 }
                    return nil
                }
                defer { manager.setCatalogRecordDecodeFailureForTesting(nil) }

                let outcome = try await client.replaceWorkingFailClosed(
                    submitted, fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                let current = await client.snapshot()
                let observed = await f.projectionObserver(for: window).waitForProjection(
                    afterGeneration: initial.generation, through: current.publicationSequence
                )
                let checkpoint = try XCTUnwrap(observed)
                XCTAssertEqual(
                    checkpoint.catalogReceipt?.kind,
                    .full,
                    "matching a window ID does not prove that the manager adopted the submitted bytes"
                )
                XCTAssertEqual(targetDecodes, 1, "an unproven newer document must be freshly decoded")
                XCTAssertEqual(manager.workspace(withID: submitted.id)?.currentPromptText, submitted.currentPromptText)
                let canonical = try XCTUnwrap(outcome.workspace)
                XCTAssertTrue(manager.hasAdoptedFullDocumentBaseline(
                    workspaceID: submitted.id, contentDigest: canonical.document.contentDigest
                ))
            }
        }

        func testEarlierOwnEventCannotAdoptANewerPeerDocumentFromItsPointRead() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let initial = await f.runtime.workspaceStore.snapshot()
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .decodedModels
                ).receipt)
                let subscription = await f.runtime.workspaceStore.subscribe()
                var events = subscription.events.makeAsyncIterator()
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                manager.workspaces[index].currentPromptText = "Own submitted document"
                _ = try await manager.saveWorkspaceToFileAsync(manager.workspaces[index])
                let observedWorkingEvent = await events.next()
                XCTAssertEqual(observedWorkingEvent?.kind, .workingStateCommitted)
                let observedOwnEvent = await events.next()
                let ownEvent = try XCTUnwrap(observedOwnEvent)
                XCTAssertEqual(ownEvent.workspaceID, Fixture.aardvarkID)
                XCTAssertEqual(ownEvent.kind, .savedDocumentCommitted)

                let peer = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -11280)
                let ownRecord = await peer.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let own = try XCTUnwrap(ownRecord)
                XCTAssertTrue(manager.acceptDomainAuthoritySelfEchoBaseline(
                    workspaceID: Fixture.aardvarkID, revisions: own.revisions,
                    digest: own.document.contentDigest, health: own.health,
                    catalogRevision: ownEvent.catalogRevision, publicationSequence: ownEvent.sequence,
                    baselineGeneration: receipt.reconciliationGeneration,
                    authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                    operationID: ownEvent.operationID, eventRevisions: ownEvent.revisions
                ), "the same event is admissible while its canonical document is still current")
                var replacement = try manager.decodeDomainWorkspaceCatalogRecord(own)
                replacement.currentPromptText = "Newer peer document"
                let peerOutcome = try await peer.replaceWorkingFailClosed(
                    replacement, fileURL: own.document.fileURL,
                    expectedWorkspaceRevision: own.revisions.workingRevision
                )
                XCTAssertEqual(peerOutcome.disposition, .applied)
                let newestRecord = await peer.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let newest = try XCTUnwrap(newestRecord)
                let before = manager.debugDomainAuthorityBaseline(for: Fixture.aardvarkID)
                XCTAssertFalse(manager.acceptDomainAuthoritySelfEchoBaseline(
                    workspaceID: Fixture.aardvarkID, revisions: newest.revisions,
                    digest: newest.document.contentDigest, health: newest.health,
                    catalogRevision: ownEvent.catalogRevision, publicationSequence: ownEvent.sequence,
                    baselineGeneration: receipt.reconciliationGeneration,
                    authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                    operationID: ownEvent.operationID, eventRevisions: ownEvent.revisions
                ), "the point read may advance while the event still names an older own operation")
                let after = manager.debugDomainAuthorityBaseline(for: Fixture.aardvarkID)
                XCTAssertEqual(after.revisions, before.revisions)
                XCTAssertEqual(after.digest, before.digest)
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID)?.currentPromptText, "Own submitted document")
                XCTAssertFalse(manager.hasAdoptedFullDocumentBaseline(
                    workspaceID: Fixture.aardvarkID, contentDigest: newest.document.contentDigest
                ))
            }
        }

        func testUnrelatedCatalogProjectionPreservesCurrentLocalDescendantOfCachedDocument() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                let initialSnapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let initial = try XCTUnwrap(initialSnapshot)
                let original = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let target = try XCTUnwrap(original.composeTabs.first)
                let generation = try XCTUnwrap(manager.adoptedFullDocumentGeneration(
                    workspaceID: original.id, contentDigest: initial.document.contentDigest
                ))
                let restoredTitle = "Restored local title awaiting its save"
                let changed = manager.updateComposeTabPresentation(workspaceID: original.id, tabIDs: [target.id]) { _, tab in
                    tab.name = restoredTitle
                }
                XCTAssertEqual(changed, [target.id])
                manager.markWorkspaceDirty(workspaceID: original.id)
                let dirtyVersion = manager.debugStateVersionForWorkspace(original.id)
                XCTAssertEqual(manager.adoptedFullDocumentGeneration(
                    workspaceID: original.id, contentDigest: initial.document.contentDigest
                ), generation, "a local descendant retains its adopted canonical ancestor")
                var targetDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    if id == original.id { targetDecodes += 1 }
                    return nil
                }
                defer { manager.setCatalogRecordDecodeFailureForTesting(nil) }

                // A real new record forces a full catalog application while this target's
                // canonical document is unchanged. No save or flush can mask the local rollback.
                let unrelated = try await f.commitWorkspace(named: "Unrelated catalog member", window: window)
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                let after = try XCTUnwrap(manager.workspace(withID: original.id))
                XCTAssertEqual(after.composeTabs.first { $0.id == target.id }?.name, restoredTitle)
                XCTAssertNotNil(manager.workspace(withID: unrelated.id))
                XCTAssertEqual(manager.debugStateVersionForWorkspace(original.id), dirtyVersion)
                XCTAssertEqual(targetDecodes, 0, "the same-lineage target must not be decoded again")
                let unchangedSnapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(original.id)
                let unchanged = try XCTUnwrap(unchangedSnapshot)
                XCTAssertEqual(unchanged.revisions, initial.revisions)
                XCTAssertEqual(unchanged.document.contentDigest, initial.document.contentDigest)

                // The retained descendant must still be writable through the real owner.
                _ = try await manager.saveWorkspaceToFileAsync(after)
                let savedSnapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(original.id)
                let saved = try XCTUnwrap(savedSnapshot)
                let canonical = try manager.decodeDomainWorkspaceCatalogRecord(saved)
                let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: saved.document.fileURL))
                XCTAssertEqual(canonical.composeTabs.first { $0.id == target.id }?.name, restoredTitle)
                XCTAssertEqual(disk.composeTabs.first { $0.id == target.id }?.name, restoredTitle)
                XCTAssertNil(saved.revisions.dirtyRevision)
            }
        }

        func testDegradedAcceptedCatalogsAdmitSelfEchoWithoutClearingWarnings() async throws {
            for state in 0 ..< 3 {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: 0))
                    let base = await f.runtime.workspaceStore.snapshot()
                    let snapshot = f.catalog(
                        base, sequence: 5, catalogRevision: 5,
                        health: state == 1 ? .degradedReadOnly(reason: "aggregate_unavailable") : .writable,
                        dropping: state == 0 ? [Fixture.requestedID] : [],
                        unavailable: state == 0 ? [Fixture.requestedID] : []
                    )
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .decodedModels
                    ).receipt)
                    if state == 2 {
                        XCTAssertTrue(manager.reportDomainCatalogFailure(.catalogChangedDuringRefresh, snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    }
                    let presented = manager.workspaceChooserPresentation
                    XCTAssertNotNil(presented.failure)
                    let record = try XCTUnwrap(snapshot.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: receipt.reconciliationGeneration))
                    XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: receipt.reconciliationGeneration + 1))
                    XCTAssertTrue(manager.acceptDomainAuthoritySelfEchoBaseline(
                        workspaceID: Fixture.aardvarkID, revisions: record.revisions, digest: record.document.contentDigest,
                        health: record.health, catalogRevision: 6, publicationSequence: 6,
                        baselineGeneration: receipt.reconciliationGeneration,
                        authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                        operationID: nil, eventRevisions: record.revisions
                    ))
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, receipt.reconciliationGeneration, "an echo is not a catalog reconciliation")
                    XCTAssertEqual(manager.workspaceChooserPresentation, presented, "an echo cannot erase degradation or certify freshness")
                    let recovered = f.catalog(base, sequence: 7, catalogRevision: 7)
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        recovered, projection: .full(f.decoded(recovered)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .decodedModels
                    ).receipt)
                    XCTAssertNil(manager.workspaceChooserPresentation.failure)
                    manager.prepareForWindowClose()
                    XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: manager.domainCatalogReconciliationGeneration))
                }
            }
        }

        func testRealSelfEchoWithUnavailableMemberAndFailedRefreshAvoidsCatalogReconciliation() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                var checkpoint = try await f.awaitCatalogProjection(window)
                let initial = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.kind, .unavailableMembers([Fixture.requestedID]))
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                for failRefresh in [false, true] {
                    if failRefresh {
                        let snapshot = await client.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(.catalogChangedDuringRefresh, snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    }
                    let failure = manager.workspaceChooserPresentation.failure
                    let generation = manager.domainCatalogReconciliationGeneration
                    let applications = events.catalogCheckpoints.count
                    var edited = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    edited.currentPromptText = failRefresh ? "Echo after failed refresh" : "Echo with missing peer"
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == edited.id })
                    manager.workspaces[index] = edited
                    _ = try await manager.saveWorkspaceToFileAsync(edited)
                    let current = await client.snapshot()
                    let echo = await f.projectionObserver(for: window).waitForProjection(
                        afterGeneration: checkpoint.generation, through: current.publicationSequence
                    )
                    checkpoint = try XCTUnwrap(echo)
                    XCTAssertEqual(checkpoint.application, .selfEchoBaseline)
                    XCTAssertEqual(events.catalogCheckpoints.count, applications)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, failure)
                }
                XCTAssertEqual(initial.unavailableWorkspaceIDs, [Fixture.requestedID])
            }
        }

        func testSelfEchoBaselineRequiresCatalogFloorAndUncancelledAdmission() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let current = f.catalog(base, sequence: 5, catalogRevision: 5)
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    current, projection: .full(f.decoded(current)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt)
                let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                @MainActor func accept(catalogRevision: UInt64, sequence: UInt64) -> Bool {
                    manager.acceptDomainAuthoritySelfEchoBaseline(
                        workspaceID: Fixture.aardvarkID, revisions: record.revisions, digest: record.document.contentDigest,
                        health: record.health, catalogRevision: catalogRevision, publicationSequence: sequence,
                        baselineGeneration: receipt.reconciliationGeneration,
                        authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                        operationID: nil, eventRevisions: record.revisions
                    )
                }
                XCTAssertFalse(accept(catalogRevision: 4, sequence: 6), "an echo below the catalog floor is stale")
                let cancelled = Task { @MainActor in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return accept(catalogRevision: 6, sequence: 6)
                }
                let cancelledResult = await cancelled.value
                XCTAssertFalse(cancelledResult, "cancelled admission never advances the baseline")
                XCTAssertTrue(accept(catalogRevision: 6, sequence: 6), "current, uncancelled control")
            }
        }

        func testSelfEchoBaselineRejectsHealthObservedAfterItsCanonicalRead() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let initial = await f.runtime.workspaceStore.snapshot()
                let baseline = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let authorityHealthGeneration = manager.domainAuthorityHealthGeneration
                let staleRead = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let stale = try XCTUnwrap(staleRead)
                XCTAssertEqual(stale.health, .writable)
                try Data("malformed externally edited workspace".utf8).write(to: stale.document.fileURL, options: .atomic)
                _ = await f.runtime.workspaceStore.reloadExternalChanges()
                let latest = await f.runtime.workspaceStore.snapshot()
                let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == stale.document.workspaceID })
                XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                XCTAssertEqual(degraded.revisions, stale.revisions)
                XCTAssertEqual(degraded.document.contentDigest, stale.document.contentDigest)
                manager.applyDomainAuthorityBaseline(
                    workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                    digest: degraded.document.contentDigest, health: degraded.health,
                    catalogRevision: latest.catalogRevision
                )
                XCTAssertFalse(manager.acceptDomainAuthoritySelfEchoBaseline(
                    workspaceID: stale.document.workspaceID, revisions: stale.revisions,
                    digest: stale.document.contentDigest, health: stale.health,
                    catalogRevision: initial.catalogRevision, publicationSequence: initial.publicationSequence,
                    baselineGeneration: baseline.reconciliationGeneration,
                    authorityHealthGeneration: authorityHealthGeneration,
                    operationID: nil, eventRevisions: stale.revisions
                ))
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.reconciliationGeneration)
                XCTAssertEqual(manager.catalogPreparationWitness.health[stale.document.workspaceID], degraded.health)
            }
        }
    }
#endif

// MARK: - WindowRestoreLifetime contract

/// Contract tests for `WindowRestoreLifetime`: execution and protection are independent
/// lifetimes, protection is fenced by acceptance order, and capture follows the documented
/// precedence. Window/manager journeys live in `NewWindowInitialSelectionTests` above.
final class WindowRestoreLifetimeTests: XCTestCase {
    private func entry(_ id: UUID = UUID(), isSystem: Bool = false) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: .standard,
            workspaceID: id,
            workspaceName: nil,
            isSystemWorkspace: isSystem,
            isEphemeral: false,
            primaryRepoPath: nil,
            lastFocused: false,
            workspaceInstanceNumber: nil
        )
    }

    private func preservedID(_ disposition: WindowRestoreLifetime.CaptureDisposition) -> UUID? {
        if case let .preserve(entry) = disposition { return entry.workspaceID }
        return nil
    }

    private func isOmit(_ disposition: WindowRestoreLifetime.CaptureDisposition) -> Bool {
        if case .omit = disposition { return true }
        return false
    }

    private func isCaptureLive(_ disposition: WindowRestoreLifetime.CaptureDisposition) -> Bool {
        if case .captureLive = disposition { return true }
        return false
    }

    func testRetirementEndsExecutionButKeepsProtection() {
        var lifetime = WindowRestoreLifetime()
        let requested = entry()
        var completions = 0
        XCTAssertNil(lifetime.accept(requested) { completions += 1 })

        let retired = lifetime.retirePending()
        retired?()
        XCTAssertEqual(completions, 1)
        XCTAssertFalse(lifetime.hasPendingEntry)
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, requested.workspaceID, "Explicit intent wins over dispatch only")
        XCTAssertNil(lifetime.retirePending(), "Execution ends exactly once")
        XCTAssertNil(lifetime.takePendingForDispatch())
    }

    func testReleasedCompletionKeepsEntryPendingAndRunsOnce() throws {
        var lifetime = WindowRestoreLifetime()
        let requested = entry()
        var completions = 0
        _ = lifetime.accept(requested) { completions += 1 }

        lifetime.releasePendingCompletion()?()
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(lifetime.hasPendingEntry, "Releasing the obligation does not end execution")
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, requested.workspaceID)
        XCTAssertNil(lifetime.releasePendingCompletion())

        let dispatch = try XCTUnwrap(lifetime.takePendingForDispatch())
        XCTAssertEqual(dispatch.entry.workspaceID, requested.workspaceID)
        XCTAssertNil(dispatch.completion, "A released completion is never invoked again")
        _ = lifetime.accept(requested) { completions += 1 }
        lifetime.releasePendingCompletion()?()
        XCTAssertNil(lifetime.retirePending())
        XCTAssertEqual(completions, 2)
    }

    func testDispatchOwnsItsCompletionAcrossNewerAcceptance() throws {
        var lifetime = WindowRestoreLifetime()
        var log: [String] = []
        _ = lifetime.accept(entry()) { log.append("first") }
        let dispatch = try XCTUnwrap(lifetime.takePendingForDispatch())
        XCTAssertNil(lifetime.accept(entry()) { log.append("second") }, "A dispatched completion is never displaced")
        dispatch.completion?()
        let retired = lifetime.retirePending()
        retired?()
        XCTAssertEqual(log, ["first", "second"])
    }

    func testNewerAcceptanceReturnsDisplacedCompletionAndReplacesProtection() {
        var lifetime = WindowRestoreLifetime()
        var log: [String] = []
        _ = lifetime.accept(entry()) { log.append("displaced") }
        let newer = entry()
        let displaced = lifetime.accept(newer) { log.append("newer") }
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, newer.workspaceID, "Installed before the caller runs displaced")
        displaced?()
        XCTAssertEqual(log, ["displaced"])
    }

    func testSelectionPublishedBeforeAcceptanceCannotReleaseIt() {
        var lifetime = WindowRestoreLifetime()
        let staleWitness = lifetime.selectionWitness
        let requested = entry()
        _ = lifetime.accept(requested, completion: nil)

        lifetime.noteRealSelectionPublished(staleWitness)
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, requested.workspaceID)

        // Same target accepted twice: workspace identity is not acceptance identity.
        let witnessAfterFirst = lifetime.selectionWitness
        _ = lifetime.accept(requested, completion: nil)
        lifetime.noteRealSelectionPublished(witnessAfterFirst)
        XCTAssertNotNil(lifetime.protectedEntry, "A re-acceptance of the same target is still newer")

        lifetime.noteRealSelectionPublished(lifetime.selectionWitness)
        XCTAssertNil(lifetime.protectedEntry, "A selection published after acceptance releases it")
    }

    func testCaptureDispositionPrecedence() {
        var lifetime = WindowRestoreLifetime()
        XCTAssertTrue(isOmit(lifetime.captureDisposition(for: .none)), "No selection, no protection: omit")
        XCTAssertTrue(isOmit(lifetime.captureDisposition(for: .ephemeral)))
        XCTAssertTrue(isCaptureLive(lifetime.captureDisposition(for: .persistent)))

        let requested = entry()
        _ = lifetime.accept(requested, completion: nil)
        XCTAssertEqual(preservedID(lifetime.captureDisposition(for: .none)), requested.workspaceID)
        XCTAssertTrue(isOmit(lifetime.captureDisposition(for: .ephemeral)), "Ephemeral exclusion wins over protection")
        XCTAssertTrue(
            isCaptureLive(lifetime.captureDisposition(for: .persistent)),
            "Protection never overrides a real live selection"
        )
    }
}

@MainActor
final class WorkspaceChooserPublicationTests: XCTestCase {
    @MainActor
    private final class Owner {
        private let publication: WorkspaceChooserPublication

        var presentation: WorkspaceChooserPresentation {
            get { publication.current }
            set { publication.current = newValue }
        }

        var presentationChanges: AnyPublisher<WorkspaceChooserPresentation, Never> {
            publication.publisher
        }

        init(_ initial: WorkspaceChooserPresentation) {
            publication = WorkspaceChooserPublication(wrappedValue: initial)
        }
    }

    private func ready(
        generation: UInt64, complete: Bool = true,
        rows: [WorkspaceModel] = [], refresh: WorkspaceChooserRefresh = .current
    ) -> WorkspaceChooserPresentation {
        .ready(.init(workspaces: rows, source: .authority(.init(
            publicationSequence: generation, catalogRevision: generation,
            reconciliationGeneration: generation, isComplete: complete
        ))), refresh: refresh)
    }

    func testStampOnlyChangeDeliversSubjectAndStoresCurrentStampWithoutManagerInvalidation() {
        let initial = ready(generation: 1)
        let next = ready(generation: 2)
        let owner = Owner(initial)
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        var emitted: [WorkspaceChooserPresentation] = []
        var gettersDuringDelivery: [WorkspaceChooserPresentation] = []
        withObservationTracking {
            _ = owner.presentation
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let subject = owner.presentationChanges.dropFirst().sink {
            emitted.append($0)
            gettersDuringDelivery.append(owner.presentation)
        }
        defer { subject.cancel() }
        owner.presentation = next
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        XCTAssertEqual(emitted, [next])
        XCTAssertEqual(gettersDuringDelivery, [initial], "delivery retains preassignment semantics")
        XCTAssertEqual(owner.presentation, next)
        var newSubscriberValue: WorkspaceChooserPresentation?
        let newSubscriber = owner.presentationChanges.sink { newSubscriberValue = $0 }
        newSubscriber.cancel()
        XCTAssertEqual(newSubscriberValue, next)
        owner.presentation = next
        XCTAssertEqual(emitted, [next], "identical values retain existing deduplication")
        let third = ready(generation: 3)
        owner.presentation = third
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        XCTAssertEqual(emitted, [next, third])
        let changedRows = ready(generation: 4, rows: [WorkspaceModel(id: UUID(), name: "Visible change", repoPaths: [])])
        owner.presentation = changedRows
        XCTAssertEqual(invalidations.withLock { $0 }, 1, "stamp chain must not swallow a later row change")
        XCTAssertEqual(emitted, [next, third, changedRows])
        XCTAssertEqual(gettersDuringDelivery, [initial, next, third])
        XCTAssertEqual(owner.presentation, changedRows)
    }

    func testNonStampChangesStillInvalidateAndDeliver() {
        let failure = WorkspaceChooserFailure(id: UUID(), kind: .notBootstrapped, publicationSequence: 1, catalogRevision: 1)
        let row = WorkspaceModel(id: UUID(), name: "Saved", repoPaths: [])
        let healthy = ready(generation: 1)
        let cases: [(String, WorkspaceChooserPresentation, WorkspaceChooserPresentation)] = [
            ("rows", healthy, ready(generation: 2, rows: [row])),
            ("refresh", healthy, ready(generation: 2, refresh: .failed(failure))),
            ("unhealthy stamps", ready(generation: 1, refresh: .failed(failure)), ready(generation: 2, refresh: .failed(failure))),
            ("incomplete stamps", ready(generation: 1, complete: false), ready(generation: 2, complete: false)),
            ("complete to incomplete", healthy, ready(generation: 2, complete: false)),
            ("incomplete to complete", ready(generation: 1, complete: false), ready(generation: 2)),
            ("local to authority", .ready(.init(workspaces: [], source: .local), refresh: .current), ready(generation: 2)),
            ("authority to local", healthy, .ready(.init(workspaces: [], source: .local), refresh: .current)),
            ("loading to ready", .loading, ready(generation: 2)),
            ("ready to loading", healthy, .loading),
            ("failed to ready", .failed(failure), ready(generation: 2))
        ]
        for (label, initial, next) in cases {
            let owner = Owner(initial)
            let invalidations = OSAllocatedUnfairLock(initialState: 0)
            var emitted: [WorkspaceChooserPresentation] = []
            withObservationTracking {
                _ = owner.presentation
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
            let subject = owner.presentationChanges.dropFirst().sink { emitted.append($0) }
            owner.presentation = next
            XCTAssertEqual(invalidations.withLock { $0 }, 1, label)
            XCTAssertEqual(emitted, [next], label)
            XCTAssertEqual(owner.presentation, next, label)
            subject.cancel()
        }
    }

    func testStampOnlySubjectReentrancyKeepsNewestWriteAndAnnouncedComparison() {
        let initial = ready(generation: 1)
        let announced = ready(generation: 2)
        let newest = ready(generation: 3)
        let owner = Owner(initial)
        var emitted: [WorkspaceChooserPresentation] = []
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = owner.presentation
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let subject = owner.presentationChanges.dropFirst().sink { value in
            emitted.append(value)
            if value == announced {
                XCTAssertEqual(owner.presentation, initial)
                owner.presentation = newest
            }
        }
        defer { subject.cancel() }
        owner.presentation = announced
        XCTAssertEqual(emitted, [announced, newest])
        XCTAssertEqual(owner.presentation, newest)
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
    }

    func testReentrantStampOnlyWriteComparesAnnouncedRowsNotPreassignmentGetter() {
        let initial = ready(generation: 1)
        let rows = [WorkspaceModel(id: UUID(), name: "New row", repoPaths: [])]
        let announced = ready(generation: 2, rows: rows)
        let newest = ready(generation: 3, rows: rows)
        let owner = Owner(initial)
        var emitted: [WorkspaceChooserPresentation] = []
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        @MainActor func armTracking() {
            withObservationTracking {
                _ = owner.presentation
            } onChange: {
                invalidations.withLock { $0 += 1 }
                MainActor.assumeIsolated { armTracking() }
            }
        }
        armTracking()
        let subject = owner.presentationChanges.dropFirst().sink { value in
            emitted.append(value)
            if value == announced {
                XCTAssertEqual(owner.presentation, initial)
                owner.presentation = newest
            }
        }
        defer { subject.cancel() }
        owner.presentation = announced
        XCTAssertEqual(emitted, [announced, newest])
        XCTAssertEqual(owner.presentation, newest)
        XCTAssertEqual(invalidations.withLock { $0 }, 1, "only the visible row change invalidates")
    }

    func testManagerInvalidationReentrancyStillPreventsOlderSubjectAndBackingWrite() {
        let initial = ready(generation: 1)
        let newest = ready(generation: 3)
        let owner = Owner(initial)
        var emitted: [WorkspaceChooserPresentation] = []
        let subject = owner.presentationChanges.dropFirst().sink { emitted.append($0) }
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = owner.presentation
        } onChange: {
            let shouldFire = fired.withLock { flag -> Bool in
                guard !flag else { return false }
                flag = true
                return true
            }
            guard shouldFire else { return }
            MainActor.assumeIsolated {
                owner.presentation = newest
            }
        }
        defer { subject.cancel() }
        owner.presentation = .loading
        XCTAssertTrue(fired.withLock { $0 })
        XCTAssertEqual(emitted, [newest])
        XCTAssertEqual(owner.presentation, newest)
    }
}
