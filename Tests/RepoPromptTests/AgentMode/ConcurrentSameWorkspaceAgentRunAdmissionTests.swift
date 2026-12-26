import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptRemoteProtocol
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    @MainActor
    final class ConcurrentSameWorkspaceAgentRunAdmissionTests: XCTestCase {
        private var cleanupOperation: (@MainActor () async -> Void)?

        override func setUp() async throws {
            try await super.setUp()
            await AdmissionTestSuiteGate.shared.acquire()
        }

        override func tearDown() async throws {
            if let cleanupOperation {
                await cleanupOperation()
                self.cleanupOperation = nil
            }
            await AdmissionTestSuiteGate.shared.release()
            try await super.tearDown()
        }

        private func trackCleanup(_ operation: @escaping @MainActor () async -> Void) {
            precondition(cleanupOperation == nil)
            cleanupOperation = operation
        }

        func testSixOverlappingAgentRunStartsPersistUniqueIdentitiesAndDispatchProvidersExactlyOnce() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let initialTabIDs = Set(initialTabs.map(\.id))
            let initialActiveTabID = initialWorkspace.activeComposeTabID
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let saveGate = AdmissionSaveGate()
            let providerRecorder = AdmissionProviderRecorder(expectedCount: 6)
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                savedWorkspaceID,
                _,
                _ in
                guard savedWorkspaceID == workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await saveGate.enterFirstAndWait()
            }
            defer {
                fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            }

            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder,
                validateBeforeProviderDispatch: { pair in
                    let canonicalSnapshot = await fixture.runtime.workspaceStore
                        .canonicalWorkspaceSnapshot(workspaceID)
                    let canonical = try XCTUnwrap(canonicalSnapshot)
                    let canonicalWorkspace = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: canonical.document.documentBytes
                    )
                    guard canonicalWorkspace.composeTabs.containsIdentity(pair) else {
                        throw AdmissionTestError.fixtureSetup(
                            "provider reached dispatch before canonical identity \(pair)"
                        )
                    }
                    let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: fixture.workspaceFileURL,
                        scheduleNormalizationWriteback: false
                    )
                    guard savedWorkspace.composeTabs.containsIdentity(pair) else {
                        throw AdmissionTestError.fixtureSetup(
                            "provider reached dispatch before disk identity \(pair)"
                        )
                    }
                }
            )
            let tasks = (0 ..< 6).map { index in
                Task { @MainActor in
                    try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("overlapping durable admission \(index)"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
            }

            do {
                try await waitUntil("first durable admission save to reach the gate") {
                    await saveGate.hasEntered()
                }
                do {
                    try await waitUntil("five same-workspace starts to queue") {
                        coordinator.snapshot().activeAdmissionCount == coordinatorBaseline.activeAdmissionCount + 1
                            && coordinator.waiterCount(for: workspaceID) == 5
                    }
                } catch {
                    throw AdmissionTestError.fixtureSetup(
                        "coordinator did not reach six-way overlap: baseline=\(coordinatorBaseline) current=\(coordinator.snapshot()) workspaceWaiters=\(coordinator.waiterCount(for: workspaceID))"
                    )
                }
                let heldWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertEqual(
                    Set(heldWorkspace.composeTabs.map(\.id)).subtracting(initialTabIDs).count,
                    1,
                    "Queued siblings must not append provisional tabs before acquiring the workspace admission."
                )
                let providerCountWhileSaveBlocked = await providerRecorder.count()
                XCTAssertEqual(
                    providerCountWhileSaveBlocked,
                    0,
                    "No provider may start before the first durable save gate opens."
                )

                await saveGate.open()
                try await waitUntil("all six providers to overlap") {
                    await providerRecorder.count() == 6
                }

                let observations = await providerRecorder.observations()
                let acceptedPairs = observations.map { AdmissionIdentityPair(tabID: $0.tabID, sessionID: $0.sessionID) }
                XCTAssertEqual(observations.count, 6)
                XCTAssertEqual(Set(acceptedPairs).count, 6)
                XCTAssertEqual(Set(observations.compactMap(\.lifecycleIdentity)).count, 6)
                XCTAssertTrue(observations.allSatisfy { $0.lifecycleIdentity?.workspaceID == workspaceID })

                let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertEqual(projectedWorkspace.activeComposeTabID, initialActiveTabID)
                assertExactAdmissionState(
                    in: projectedWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                assertExactAdmissionState(
                    in: fixture.window.promptManager.currentComposeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                for observation in observations {
                    let live = try XCTUnwrap(
                        try fixture.window.agentModeViewModel.authoritativeLiveSession(for: observation.sessionID)
                    )
                    XCTAssertEqual(live.tabID, observation.tabID)
                    XCTAssertEqual(live.activeAgentSessionID, observation.sessionID)
                }

                let canonicalSnapshot = await fixture.runtime.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let canonical = try XCTUnwrap(canonicalSnapshot)
                XCTAssertEqual(canonical.health, .writable)
                let canonicalWorkspace = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: canonical.document.documentBytes
                )
                assertExactAdmissionState(
                    in: canonicalWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                    at: fixture.workspaceFileURL,
                    scheduleNormalizationWriteback: false
                )
                assertExactAdmissionState(
                    in: savedWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )

                await providerRecorder.releaseAll()
                var values: [Value] = []
                for task in tasks {
                    try await values.append(task.value)
                }
                let responsePairs = try values.map { value -> AdmissionIdentityPair in
                    let object = try XCTUnwrap(value.objectValue)
                    let session = try XCTUnwrap(object["session"]?.objectValue)
                    return try AdmissionIdentityPair(
                        tabID: XCTUnwrap(session["context_id"]?.stringValue.flatMap(UUID.init(uuidString:))),
                        sessionID: XCTUnwrap(object["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                    )
                }
                XCTAssertEqual(Set(responsePairs), Set(acceptedPairs))
                let providerAttemptCounts = await providerRecorder.attemptCounts()
                XCTAssertEqual(providerAttemptCounts, Dictionary(
                    uniqueKeysWithValues: acceptedPairs.map { ($0, 1) }
                ))

                await fixture.closeWindowAndRuntime()
                try await fixture.withFreshRuntime(generation: 2) { restarted in
                    let restartedCatalog = await restarted.workspaceStore.snapshot()
                    let restartedSnapshot = await restarted.workspaceStore
                        .canonicalWorkspaceSnapshot(workspaceID)
                    let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                    XCTAssertEqual(restartedCatalog.health, .writable)
                    XCTAssertEqual(restartedWorkspace.health, .writable)
                    let restartedModel = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: restartedWorkspace.document.documentBytes
                    )
                    assertExactAdmissionState(
                        in: restartedModel.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: acceptedPairs
                    )
                }
                XCTAssertEqual(coordinator.snapshot(), coordinatorBaseline)
            } catch {
                await saveGate.open()
                await providerRecorder.releaseAll()
                tasks.forEach { $0.cancel() }
                var taskErrors: [String] = []
                for task in tasks {
                    do {
                        _ = try await task.value
                    } catch {
                        taskErrors.append(String(describing: error))
                    }
                }
                throw AdmissionTestError.fixtureSetup(
                    "\(error); taskErrors=\(taskErrors)"
                )
            }
        }

        func testSecondWindowRefreshesCanonicalAdmissionBeforePersistingItsOwnTarget() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let peer = try await fixture.makePeerWindow()
            let stalePeerWorkspace = try XCTUnwrap(
                peer.workspaceManager.workspace(withID: fixture.workspaceID)
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let saveGate = AdmissionSaveGate()
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == fixture.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await saveGate.enterFirstAndWait()
            }
            defer {
                fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
            }
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let firstService = makeAgentRunStartService(
                window: fixture.window,
                recorder: firstRecorder
            )
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let secondService = makeAgentRunStartService(window: peer, recorder: secondRecorder)
            var peerRefreshObserved = false
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                peerRefreshObserved = true
                XCTAssertEqual(
                    coordinator.snapshot().activeAdmissionCount,
                    coordinatorBaseline.activeAdmissionCount + 1,
                    "The peer refresh must run while its admission lease is active."
                )
                XCTAssertEqual(
                    coordinator.waiterCount(for: workspaceID),
                    0,
                    "The peer must leave the queue before reading canonical state."
                )
                return await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            }
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("first window canonical admission"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            var secondTask: Task<Value, Error>?
            do {
                try await waitUntil("first window admission to hold the workspace lease") {
                    await saveGate.hasEntered()
                }
                XCTAssertFalse(peerRefreshObserved)
                peer.promptManager.loadComposeTabsFromWorkspace(stalePeerWorkspace)

                let queuedTask = Task { @MainActor in
                    try await secondService.execute(args: [
                        "op": .string("start"),
                        "message": .string("second window canonical admission"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
                secondTask = queuedTask
                try await waitUntil("peer admission to queue behind the first window") {
                    coordinator.waiterCount(for: fixture.workspaceID) == 1
                }
                XCTAssertFalse(peerRefreshObserved)
                let peerProviderCountWhileQueued = await secondRecorder.count()
                XCTAssertEqual(peerProviderCountWhileQueued, 0)

                await saveGate.open()
                _ = try await firstTask.value
                _ = try await queuedTask.value
            } catch {
                await saveGate.open()
                firstTask.cancel()
                secondTask?.cancel()
                _ = try? await firstTask.value
                if let secondTask {
                    _ = try? await secondTask.value
                }
                throw error
            }

            XCTAssertTrue(peerRefreshObserved)
            let firstObservations = await firstRecorder.observations()
            let firstObservation = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(
                tabID: firstObservation.tabID,
                sessionID: firstObservation.sessionID
            )
            let secondObservations = await secondRecorder.observations()
            let secondObservation = try XCTUnwrap(secondObservations.first)
            let secondPair = AdmissionIdentityPair(
                tabID: secondObservation.tabID,
                sessionID: secondObservation.sessionID
            )

            let firstAttemptCounts = await firstRecorder.attemptCounts()
            let secondAttemptCounts = await secondRecorder.attemptCounts()
            XCTAssertEqual(firstAttemptCounts[firstPair], 1)
            XCTAssertEqual(secondAttemptCounts[secondPair], 1)
            let canonicalSnapshotValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalSnapshotValue)
            let canonical = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            XCTAssertTrue(canonical.composeTabs.containsIdentity(firstPair))
            XCTAssertTrue(canonical.composeTabs.containsIdentity(secondPair))
            XCTAssertEqual(Set([firstPair, secondPair]).count, 2)
        }

        func testUnchangedCodemapPublicationDoesNotExhaustAdmissionSavePreparation() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let files = fixture.window.workspaceFilesViewModel
            XCTAssertTrue(files.autoCodemapFiles.isEmpty)
            var preparations = 0
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor _, _, _ in
                preparations += 1
                // The root/selection reconciler can republish an unchanged empty list
                // while off-main document preparation is suspended. Exercise the real
                // Combine subscriber and drain its scheduled dirty-state callback.
                files.setAutoCodemapFilesForTesting([])
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            defer { fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                "op": .string("start"), "message": .string("unchanged selection must not veto admission"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let count = await recorder.count()
            XCTAssertEqual(count, 1)
            XCTAssertEqual(preparations, 1, "No real workspace mutation occurred; the two-attempt retry budget must remain unused")
        }

        func testUnchangedGitModePublicationDoesNotExhaustAdmissionSavePreparation() async throws {
            try await assertGitModePublicationDuringAdmissionSave(changesMode: false)
        }

        func testChangedGitModePublicationStillInvalidatesAdmissionSavePreparation() async throws {
            try await assertGitModePublicationDuringAdmissionSave(changesMode: true)
        }

        func testAgentAdmissionRetryPersistsPendingUIEditBeforeItsDeferredPublication() async throws {
            try await assertAdmissionRetryCapturesPendingUIEdit(publishDeferredSnapshot: false)
        }

        func testAgentAdmissionRetryDoesNotRejectDeferredPublicationOfTheSameUIEdit() async throws {
            try await assertAdmissionRetryCapturesPendingUIEdit(publishDeferredSnapshot: true)
        }

        private func assertAdmissionRetryCapturesPendingUIEdit(publishDeferredSnapshot: Bool) async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let foregroundID = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
            let nextView: FilesTab = prompt.storedActiveSubView == .selected ? .context : .selected
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0)
                let storedBefore = manager.workspace(withID: workspaceID)
                if preparations == 1 {
                    // The real UI action marks the workspace dirty synchronously; its model
                    // snapshot is published separately. No stored bytes have changed yet.
                    let versionBefore = manager.debugStateVersionForWorkspace(workspaceID)
                    prompt.setActiveFilesTab(nextView, source: .user)
                    XCTAssertGreaterThan(manager.debugStateVersionForWorkspace(workspaceID), versionBefore)
                    XCTAssertEqual(manager.workspace(withID: workspaceID), storedBefore)
                } else if publishDeferredSnapshot {
                    // A correct recapture already included this edit. Its deferred publication
                    // must be a no-op, rather than spending the retry on the same change twice.
                    manager.publishActiveComposeTabSnapshot(commitToMemory: true)
                    XCTAssertEqual(manager.workspace(withID: workspaceID), storedBefore)
                }
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(
                window: fixture.window,
                recorder: recorder,
                validateBeforeProviderDispatch: { _ in
                    XCTAssertFalse(
                        manager.debugHasUnsavedWorkingPublication(fixture.workspaceID),
                        "The successful retry must acknowledge the recaptured publication generation"
                    )
                }
            ).execute(args: [
                "op": .string("start"), "message": .string("capture the pending foreground edit"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 1)
            XCTAssertEqual(preparations, 2, "One actual UI edit requires only the existing one retry")
            let canonicalValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(canonicalValue)
            let canonicalWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in [canonicalWorkspace, savedWorkspace] {
                XCTAssertEqual(workspace.composeTabs.first { $0.id == foregroundID }?.activeSubView, nextView)
            }
            XCTAssertNil(canonical.revisions.dirtyRevision)
            XCTAssertFalse(manager.debugHasUnsavedWorkingPublication(fixture.workspaceID))
        }

        func testSecondPendingUIEditStillExhaustsTheExistingSaveRetryBudget() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0)
                let nextView: FilesTab = prompt.storedActiveSubView == .selected ? .context : .selected
                prompt.setActiveFilesTab(nextView, source: .user)
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            manager.markWorkspaceDirty()
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceID,
                source: WorkspaceSaveSource("agentSessionLifecycleUIRecaptureTest")
            )
            XCTAssertEqual(
                outcome,
                .rejected(reason: "workspace_save_failed", category: .localSavePreparationRetryExhausted)
            )
            XCTAssertEqual(preparations, 2)
        }

        func testDirectModelSaveRetryDoesNotImportAnUnpublishedUIEdit() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let proposal = try XCTUnwrap(manager.activeWorkspace)
            let foregroundID = try XCTUnwrap(proposal.activeComposeTabID)
            let proposedTab = try XCTUnwrap(proposal.composeTabs.first { $0.id == foregroundID })
            let proposedView = proposedTab.activeSubView
            let nextView: FilesTab = proposedView == .selected ? .context : .selected
            // Keep deferred foreground snapshots from publishing this UI-only edit during the direct save.
            manager.setSnapshotsSuspended(true, forTabID: foregroundID)
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0)
                if preparations == 1 {
                    prompt.setActiveFilesTab(nextView, source: .user)
                    // Join the action's dirty-badge callback before the one retry begins.
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                }
                let storedTab = manager.workspace(withID: workspaceID)?.composeTabs.first { $0.id == foregroundID }
                XCTAssertNotNil(storedTab)
                XCTAssertEqual(storedTab?.activeSubView, proposedView)
                XCTAssertEqual(prompt.storedActiveSubView, nextView)
            }
            defer {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                manager.setSnapshotsSuspended(false, forTabID: foregroundID)
            }
            _ = try await manager.saveWorkspaceToFileAsync(proposal, source: .directUnknown)
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            let savedTab = try XCTUnwrap(saved.composeTabs.first { $0.id == foregroundID })
            XCTAssertEqual(preparations, 2)
            XCTAssertEqual(savedTab.activeSubView, proposedView)
            XCTAssertEqual(prompt.storedActiveSubView, nextView)
        }

        func testSaveRetryCannotAcknowledgePendingUIWhileItsSnapshotIsSuspended() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let foregroundID = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
            let nextView: FilesTab = prompt.storedActiveSubView == .selected ? .context : .selected
            let canonicalBefore = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, _ in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                manager.setSnapshotsSuspended(true, forTabID: foregroundID)
                prompt.setActiveFilesTab(nextView, source: .user)
            }
            defer {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                manager.setSnapshotsSuspended(false, forTabID: foregroundID)
            }
            manager.markWorkspaceDirty()
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceID,
                source: WorkspaceSaveSource("agentSessionLifecycleSuspendedUIRecaptureTest")
            )
            XCTAssertEqual(outcome, .rejected(reason: "workspace_save_failed", category: .workspaceChanged))
            XCTAssertEqual(preparations, 1, "A suspended capture must not prepare stale bytes as its retry")
            let canonicalAfter = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertEqual(canonicalAfter?.document.contentDigest, canonicalBefore?.document.contentDigest)
            XCTAssertEqual(canonicalAfter?.revisions, canonicalBefore?.revisions)
            XCTAssertNotEqual(
                manager.debugLastSavedVersionForWorkspace(fixture.workspaceID),
                manager.debugStateVersionForWorkspace(fixture.workspaceID)
            )
            XCTAssertEqual(prompt.storedActiveSubView, nextView, "The refused capture must not reload over pending UI")
        }

        private func settleForegroundForSaveCapture(_ fixture: DurableAgentAdmissionFixture) async throws {
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            try prompt.loadComposeTabsFromWorkspace(XCTUnwrap(manager.activeWorkspace))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            manager.publishActiveComposeTabSnapshot(commitToMemory: true)
            try prompt.loadComposeTabsFromWorkspace(XCTUnwrap(manager.activeWorkspace))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        private func assertGitModePublicationDuringAdmissionSave(
            changesMode: Bool,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            let gitViewModel = fixture.window.promptManager.gitViewModel
            let initialMode = gitViewModel.gitDiffInclusionMode
            trackCleanup {
                gitViewModel.gitDiffInclusionMode = initialMode
                await fixture.cleanup()
            }
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            // The post-switch Git-data root starts expanded. Join that load and its
            // foreground badge update before measuring invalidations caused by Git mode.
            // Otherwise fixture normalization can consume the retry before this hook runs.
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            let workspace = try XCTUnwrap(manager.activeWorkspace, file: file, line: line)
            prompt.loadComposeTabsFromWorkspace(workspace)
            // The reload synchronously schedules (or coalesces into) the badge callback.
            // This FIFO barrier joins it whether the normalized foreground is dirty or clean.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let initialTabs = workspace.composeTabs
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0, file: file, line: line)
                // Settings sync can republish the same mode while document preparation
                // is suspended. The control changes it once, then republishes that value
                // on the retry; only the real transition may invalidate the capture.
                let currentMode = gitViewModel.gitDiffInclusionMode
                let publishedMode: GitDiffInclusionMode = changesMode && preparations == 1
                    ? (currentMode == .all ? .none : .all)
                    : currentMode
                gitViewModel.gitDiffInclusionMode = publishedMode
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                "op": .string("start"), "message": .string("Git mode publication during admission"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let observations = await recorder.observations()
            XCTAssertEqual(observations.count, 1, file: file, line: line)
            XCTAssertEqual(
                preparations,
                changesMode ? 2 : 1,
                "Only a changed Git mode may consume the one allowed save retry",
                file: file,
                line: line
            )
            let observation = try XCTUnwrap(observations.first, file: file, line: line)
            let pair = AdmissionIdentityPair(tabID: observation.tabID, sessionID: observation.sessionID)
            let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(snapshot, file: file, line: line)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: [pair],
                file: file,
                line: line
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: [pair],
                file: file,
                line: line
            )
        }

        func testCanonicalAdmissionRefreshReResolvesWorkspaceAfterReorder() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let staleWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity before peer reorder"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let first = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(tabID: first.tabID, sessionID: first.sessionID)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            peer.workspaceManager.workspaces[peerIndex] = staleWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(staleWorkspace)

            let gate = AdmissionHandoffGate()
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: peer, recorder: secondRecorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("peer admission after reorder"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            let target = peer.workspaceManager.workspaces.remove(at: peerIndex)
            peer.workspaceManager.workspaces.append(target)
            let unrelatedBefore = Array(peer.workspaceManager.workspaces.dropLast())
            await gate.open()
            _ = try await task.value

            XCTAssertEqual(Array(peer.workspaceManager.workspaces.dropLast()), unrelatedBefore)
            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertTrue(refreshed.composeTabs.containsIdentity(firstPair))
            let secondProviderCount = await secondRecorder.count()
            XCTAssertEqual(secondProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshMergesIntoReplacementWorkspaceAfterAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let staleWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity before local replacement"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let first = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(tabID: first.tabID, sessionID: first.sessionID)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            peer.workspaceManager.workspaces[peerIndex] = staleWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(staleWorkspace)

            let gate = AdmissionHandoffGate()
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: peer, recorder: secondRecorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("peer admission after replacement"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            let replacementTab = ComposeTabState(name: "Replacement-local tab")
            var replacement = staleWorkspace
            replacement.name = "Replacement-local workspace"
            replacement.composeTabs = [replacementTab]
            replacement.activeComposeTabID = replacementTab.id
            peer.workspaceManager.workspaces[peerIndex] = replacement
            await gate.open()
            _ = try await task.value

            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(refreshed.name, replacement.name)
            XCTAssertTrue(refreshed.composeTabs.contains { $0.id == replacementTab.id })
            XCTAssertTrue(refreshed.composeTabs.containsIdentity(firstPair))
            let secondProviderCount = await secondRecorder.count()
            XCTAssertEqual(secondProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshRejectsWorkspaceRemovedDuringAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let canonicalBeforeValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalBefore = try XCTUnwrap(canonicalBeforeValue)
            let canonicalModelBefore = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalBefore.document.documentBytes
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let provisionalCountBefore = coordinator.snapshot().provisionalSessionCount
            let gate = AdmissionHandoffGate()
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("removed while reading authority"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            manager.workspaces.removeAll { $0.id == fixture.workspaceID }
            await gate.open()
            do {
                _ = try await task.value
                XCTFail("A removed target must reject before provisional publication.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("disappeared"), String(describing: error))
            }

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot().provisionalSessionCount, provisionalCountBefore)
            let canonicalAfterValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalAfter = try XCTUnwrap(canonicalAfterValue)
            XCTAssertEqual(
                try JSONDecoder().decode(WorkspaceModel.self, from: canonicalAfter.document.documentBytes),
                canonicalModelBefore
            )
        }

        func testCanonicalAdmissionRefreshHonorsCancellationDuringAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let workspaceBefore = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let provisionalCountBefore = coordinator.snapshot().provisionalSessionCount
            let gate = AdmissionHandoffGate()
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            var admissionFinished = false
            let task = Task { @MainActor in
                defer { admissionFinished = true }
                return try await self.makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("cancelled while reading authority"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            do {
                try await waitUntil("canonical read hook or early admission exit") {
                    if admissionFinished { return true }
                    return await gate.hasEntered()
                }
            } catch {
                task.cancel()
                await gate.open()
                throw error
            }
            guard await gate.hasEntered() else {
                _ = try await task.value
                XCTFail("Admission returned before the canonical read hook.")
                return
            }
            task.cancel()
            await gate.open()
            do {
                _ = try await task.value
                XCTFail("Cancellation during canonical refresh must prevent admission.")
            } catch is CancellationError {}

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot().provisionalSessionCount, provisionalCountBefore)
            let workspaceAfter = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(workspaceAfter.composeTabs.map(\.id), workspaceBefore.composeTabs.map(\.id))
            XCTAssertEqual(
                workspaceAfter.composeTabs.map(\.activeAgentSessionID),
                workspaceBefore.composeTabs.map(\.activeAgentSessionID)
            )
            XCTAssertEqual(workspaceAfter.stashedTabs, workspaceBefore.stashedTabs)
        }

        func testCanonicalAdmissionRefreshReconcilesStashedIdentityBeforeCreatingUniqueTab() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let stalePeerWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity moved to stash"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let firstObservation = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(
                tabID: firstObservation.tabID,
                sessionID: firstObservation.sessionID
            )
            let canonicalValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            var canonical = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            let movedIndex = try XCTUnwrap(canonical.composeTabs.firstIndex { $0.id == firstPair.tabID })
            let moved = canonical.composeTabs.remove(at: movedIndex)
            canonical.stashedTabs.append(StashedTab(tab: moved))
            if canonical.activeComposeTabID == moved.id {
                canonical.activeComposeTabID = canonical.composeTabs.first?.id
            }
            // The refreshed identity must come from a committed authority revision. Replacing
            // only snapshot bytes leaves a fictitious digest that the next durable save rejects.
            let stashSave = try await DomainWorkspaceAuthorityClient(
                store: fixture.runtime.workspaceStore,
                windowID: fixture.window.windowID
            ).saveFailClosed(
                canonical,
                fileURL: fixture.workspaceFileURL,
                expectedWorkspaceRevision: canonicalSnapshot.revisions.workingRevision,
                expectedContentDigest: canonicalSnapshot.document.contentDigest
            )
            XCTAssertEqual(stashSave.saved?.disposition, .applied)
            let stashedValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let stashedSnapshot = try XCTUnwrap(stashedValue)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            peer.workspaceManager.workspaces[peerIndex] = stalePeerWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(stalePeerWorkspace)
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in
                stashedSnapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }

            let peerRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: peer, recorder: peerRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("new tab after stashed identity refresh"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])

            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertTrue(refreshed.stashedTabs.map(\.tab).containsIdentity(firstPair))
            XCTAssertFalse(refreshed.composeTabs.containsIdentity(firstPair))
            let allTabIDs = refreshed.composeTabs.map(\.id) + refreshed.stashedTabs.map(\.tab.id)
            XCTAssertEqual(Set(allTabIDs).count, allTabIDs.count)
            let peerProviderCount = await peerRecorder.count()
            XCTAssertEqual(peerProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshRejectsDuplicateTabIDWithoutMutationOrDispatch() async throws {
            let container = try makeTemporaryDirectory(named: "MalformedCanonicalIdentity")
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "malformed-canonical-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -882)
            let fixture = makeManagerFixture(
                coordinator: WorkspaceAgentAdmissionCoordinator(),
                domainWorkspaceAuthorityClient: authority
            )
            let manager = fixture.manager
            trackCleanup {
                manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
                manager.prepareForWindowClose()
                _ = await runtime.shutdown()
                storageOverride.restore()
            }
            try await runtime.start()

            // Exercise canonical admission with a manager-only fixture. A full WindowState
            // starts an independent Oracle task that can replace activeChatSessionID across
            // this test's awaits, making whole-workspace equality depend on its schedule.
            var tab = ComposeTabState(name: "Admission")
            tab.activeChatSessionID = UUID()
            let workspace = WorkspaceModel(
                name: "Malformed canonical admission",
                repoPaths: [],
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            let creation = try await authority.create(workspace, fileURL: manager.workspaceFileURL(for: workspace))
            guard creation.disposition == .applied else {
                throw AdmissionTestError.fixtureSetup("canonical admission workspace did not commit")
            }
            manager.workspaces = [workspace]
            let workspaceBefore = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let canonicalValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            var malformed = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            let duplicate = try XCTUnwrap(malformed.composeTabs.first)
            malformed.stashedTabs.append(StashedTab(tab: duplicate))
            let malformedSnapshot = try WorkspaceManagerViewModel.replacingWorkspaceProjectionForTesting(
                malformed,
                in: canonicalSnapshot
            )
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in malformedSnapshot }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            var operationRan = false

            do {
                try await manager.withAgentSessionAdmission(
                    workspaceID: workspace.id,
                    admissionID: UUID(),
                    refreshCanonicalState: true,
                    kind: .freshTab
                ) {
                    operationRan = true
                }
                XCTFail("Malformed canonical tab identity must reject admission.")
            } catch let error as AgentAdmissionCanonicalRefreshError {
                XCTAssertEqual(error, .duplicateTabID(duplicate.id))
            }

            XCTAssertFalse(operationRan)
            XCTAssertEqual(manager.workspace(withID: workspace.id), workspaceBefore)
        }

        func testRetainedRecoveryKeepsPeerProvisionalFenceUntilRecoveryTerminates() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let workspaceID = fixture.workspaceID
            let sessionID = UUID()
            let initiatingOwnerID = UUID()
            let recoveryID = UUID()
            let gate = AdmissionHandoffGate()
            XCTAssertTrue(coordinator.reserveProvisionalSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: initiatingOwnerID
            ))
            fixture.window.workspaceManager.retainProvisionalAgentAdmissionRecovery(
                recoveryID: recoveryID,
                workspaceID: workspaceID,
                sessionID: sessionID,
                reservationOwnerID: recoveryID
            ) {
                await gate.enterAndWait()
                return .complete(.localOnly)
            }
            await gate.waitUntilEntered()

            coordinator.releaseProvisionalSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: initiatingOwnerID
            )
            XCTAssertTrue(peer.workspaceManager.hasActiveProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID
            ))
            XCTAssertEqual(coordinator.snapshot().retainedRecoveryCount, baseline.retainedRecoveryCount + 1)

            await gate.open()
            try await waitUntil("retained recovery to release the process-shared reservation") {
                let snapshot = coordinator.snapshot()
                return snapshot.retainedRecoveryCount == baseline.retainedRecoveryCount
                    && snapshot.provisionalSessionCount == baseline.provisionalSessionCount
            }
            XCTAssertFalse(peer.workspaceManager.hasActiveProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID
            ))
        }

        private func presentSharedAgentTab(in fixture: DurableAgentAdmissionFixture) async throws
            -> (writer: WindowState, tab: UUID, session: UUID, workspace: WorkspaceModel)
        {
            let replica = fixture.window
            let liveWindow = try await fixture.makePeerWindow()
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: liveWindow, recorder: recorder).execute(args: [
                "op": .string("start"),
                "message": .string("Make a saved chat with a live writer"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let observations = await recorder.observations()
            let observation = try XCTUnwrap(observations.first)
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            var replicaWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
            replicaWorkspace.activeComposeTabID = observation.tabID
            let replicaIndex = try XCTUnwrap(replica.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            replica.workspaceManager.workspaces[replicaIndex] = replicaWorkspace

            let replicaAgentMode = replica.agentModeViewModel
            await replicaAgentMode.handleWorkspaceSwitch(replicaWorkspace)
            XCTAssertNil(replicaAgentMode.refusedWorkspaceActivationOwner)
            XCTAssertFalse(replicaAgentMode.isAwaitingWorkspaceAdoption)
            XCTAssertNil(replicaAgentMode.sessions[observation.tabID])
            return (liveWindow, observation.tabID, observation.sessionID, replicaWorkspace)
        }

        func testSharedSessionRoutesToExactOwnerDespiteEarlierReplicaOrStaleHint() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            let original = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            for hint in [nil, fixture.window.windowID, shared.writer.windowID] {
                let result = await AppDeepLinkRouter.shared.route(agentSession: .init(
                    windowID: hint, workspaceID: fixture.workspaceID, tabID: shared.tab, sessionID: shared.session
                ))
                XCTAssertEqual(result, .routed)
                XCTAssertEqual(shared.writer.promptManager.activeComposeTabID, shared.tab)
                XCTAssertNil(fixture.window.agentModeViewModel.sessions[shared.tab])
                XCTAssertTrue(shared.writer.agentModeViewModel.sessions[shared.tab] === original)
            }
        }

        func testTablessLinkPrefersCurrentWriterOverAnAgreeingReplicaWindowHint() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            let original = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            let foreground = try XCTUnwrap(shared.workspace.composeTabs.first { $0.id != shared.tab })
            await shared.writer.promptManager.switchComposeTab(foreground.id)
            XCTAssertEqual(shared.writer.promptManager.activeComposeTabID, foreground.id)
            let registry = WindowStatesManager.shared
            let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: fixture.runtime.workspaceStore)
            let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(fixture.workspaceID)&session_id=\(shared.session)&window_id=\(fixture.window.windowID)"))
            await router.route(url: url)
            XCTAssertEqual(shared.writer.promptManager.activeComposeTabID, shared.tab)
            XCTAssertNil(fixture.window.agentModeViewModel.sessions[shared.tab])
            XCTAssertTrue(shared.writer.agentModeViewModel.sessions[shared.tab] === original)
        }

        func testCommandCenterReadsUniqueWriterWithAgreeingWorkspaceReplicas() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let row = CommandCenterSessionRow(
                sessionID: shared.session, workspaceID: fixture.workspaceID, tabID: shared.tab,
                name: "Saved conversation", provider: nil, attention: .saved, detail: nil,
                provenance: .saved(recordedAt: Date())
            )
            let census = AgentSessionCarrierResolver.capture(
                windows: WindowStatesManager.shared.allWindows, sessionIDs: [shared.session], includeRuntimeOwners: true
            )
            XCTAssertTrue(census.replicatedSessionIDs.contains(shared.session))
            XCTAssertFalse(census.ambiguousSessionIDs.contains(shared.session))
            let owner = try XCTUnwrap(CommandCenterSubmissionHost.owner(row.id))
            XCTAssertTrue(owner.location.window === shared.writer)
            XCTAssertNil(CommandCenterSubmissionHost.owner(.init(workspaceID: UUID(), sessionID: shared.session)))
            let result = await CommandCenterConversationHost.load(
                row, isEnabled: { true }, workspaceStore: fixture.runtime.workspaceStore
            )
            guard case let .ready(source) = result else { return XCTFail("Expected the live session") }
            XCTAssertEqual(source.snapshot(20)?.windowID, shared.writer.windowID)
            fixture.window.beginClose()
            XCTAssertTrue(source.isCurrent())
            shared.writer.beginClose()
            XCTAssertFalse(source.isCurrent())
        }

        func testOpeningWorkspaceWithInactivePeerChatKeepsOtherTabWritable() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                "op": .string("start"), "message": .string("Create one durable chat"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let observations = await recorder.observations()
            let chat = try XCTUnwrap(observations.first)
            let peer = try await fixture.makePeerWindow()
            let active = try XCTUnwrap(peer.workspaceManager.activeWorkspace)
            let selected = try XCTUnwrap(active.activeComposeTabID)
            XCTAssertNotEqual(selected, chat.tabID)
            XCTAssertTrue(active.composeTabs.contains { $0.activeAgentSessionID == chat.sessionID })
            let vm = peer.agentModeViewModel
            XCTAssertNil(vm.refusedWorkspaceActivationOwner)
            XCTAssertNil(vm.composerSubmitDisabledReason(tabID: selected, session: vm.sessions[selected]))
            XCTAssertNil(vm.sessions[selected])
            vm.setAgentModeActive(true)
            XCTAssertEqual(vm.makeComposerSubmitTarget(tabID: selected, session: vm.sessions[selected])?.route, .createAgentSessionFromSourceTab)
            XCTAssertNil(vm.session(for: chat.tabID, createIfNeeded: true))
            XCTAssertNil(vm.sessions[chat.tabID])
            let result = await AppDeepLinkRouter.shared.route(agentSession: .init(
                workspaceID: active.id, tabID: chat.tabID, sessionID: chat.sessionID
            ))
            XCTAssertEqual(result, .routed)
            XCTAssertEqual(peer.promptManager.activeComposeTabID, selected)
        }

        func testPeerSubmissionCannotConsumeAnIdenticalOwnerDraftOrBypassPendingClaim() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let vm = shared.writer.agentModeViewModel
            let replica = fixture.window.agentModeViewModel
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            replica.setAgentModeActive(true)
            let projection = try XCTUnwrap(replica.ui.sharedSession.current)
            let session = try XCTUnwrap(vm.sessions[shared.tab])
            let text = "unsent in both windows"
            vm.storeDraftText(for: shared.tab, text)
            projection.draft.text = text
            let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: shared.tab, session: session))
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0,
                rawDraftSnapshot: text, draftOrigin: .peerWindow
            )
            guard case let .claimed(claim) = vm.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
            else { return XCTFail("The exact writer should admit a peer editor") }
            defer { vm.releaseComposerSubmitClaim(claim) }
            vm.clearComposerDraftIfUnchanged(for: claim)
            XCTAssertFalse(vm.runtimeSessionStore.submissions.clearSubmittedDraft(claim))
            XCTAssertEqual(session.draftText, text)
            let before = session.items.count
            guard case .blocked = await projection.send(text) else { return XCTFail("A second claim must fail") }
            XCTAssertEqual(session.items.count, before)
            XCTAssertEqual(projection.draft.text, text)
            XCTAssertEqual(session.draftText, text)
            replica.ui.sharedSession.detach()
            XCTAssertFalse(projection.isCurrent())
            guard case .blocked = await projection.send(text) else { return XCTFail("A stale window must not send") }
        }

        func testPeerOpeningDuringHydrationFollowsTheWritersTranscriptAndRunState() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let owner = shared.writer.agentModeViewModel
            let original = try XCTUnwrap(owner.sessions[shared.tab])
            let presentation = owner.runtimeSessionStore.presentation
            original.hasLoadedPersistedState = false
            defer { original.hasLoadedPersistedState = true }
            let reader = fixture.window.agentModeViewModel
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            reader.setAgentModeActive(true)
            reader.onTabChanged(shared.tab)
            let projection = try XCTUnwrap(reader.ui.sharedSession.current)
            XCTAssertNil(projection.transcript.snapshot)
            XCTAssertTrue(projection.transcript.isLoading)
            guard case .blocked = await projection.send("too early") else { return XCTFail("Still loading") }
            original.hasLoadedPersistedState = true
            presentation.hydrationProjected(original, event: .sortDate(nil))
            try await waitUntil("peer hydration") { projection.transcript.snapshot != nil }
            XCTAssertFalse(projection.transcript.isLoading)
            let prior = original.runState
            defer { original.runState = prior }
            original.runState = .running
            presentation.runStateChanged(original)
            try await waitUntil("peer run state") { projection.transcript.snapshot?.runState == .running }
            original.runState = .completed
            presentation.runStateChanged(original)
            try await waitUntil("peer completion") { projection.transcript.snapshot?.runState == .completed }
            XCTAssertNil(reader.sessions[shared.tab])
            XCTAssertTrue(presentation.hasPresenter(for: original))
        }

        func testSharedTabObservesOneWriterAndRecoversSendAfterPresenterCloses() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let replica = fixture.window
            let vm = replica.agentModeViewModel
            let original = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            replica.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            vm.setAgentModeActive(true)
            let projection = try XCTUnwrap(vm.ui.sharedSession.current)
            XCTAssertEqual(projection.tabID, shared.tab)
            projection.draft.text = "Continue this draft after handoff"
            XCTAssertEqual(projection.transcript.snapshot?.runState, original.runState)
            XCTAssertTrue(projection.isCurrent())
            XCTAssertNil(vm.sessions[shared.tab])
            let manager = WindowStatesManager.shared
            func assertSingleEndpoint() throws {
                guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                    sessionID: shared.session, expectedWorkspaceID: fixture.workspaceID
                ) else { return XCTFail("Expected one live writer") }
                XCTAssertTrue(writer.session === original)
                XCTAssertEqual(manager.sessionLinkHost.agentSessionLinkCandidates(
                    forSessionIDs: [shared.session], includeLocation: false
                )[shared.session]?.count, 1)
                XCTAssertEqual(manager.sessionLinkHost.agentSessionLinkCandidates(includeLocation: false).count(where: { $0.sessionID == shared.session }), 1)
            }
            try assertSingleEndpoint()
            shared.writer.beginClose()
            await shared.writer.tearDown()
            manager.unregisterWindowState(shared.writer)
            try await waitUntil("peer can offer Continue Here") { projection.transcript.isDetached }
            await projection.resumeHere()
            XCTAssertTrue(vm.sessions[shared.tab] === original)
            XCTAssertNil(vm.ui.sharedSession.current)
            XCTAssertFalse(projection.isCurrent())
            XCTAssertNil(vm.composerSubmitDisabledReason(tabID: shared.tab, session: original))
            XCTAssertEqual(vm.draftRuntime.text(for: shared.tab), "Continue this draft after handoff")
            XCTAssertEqual(vm.makeComposerSubmitTarget(tabID: shared.tab, session: original)?.route, .existingAgentSession)
            try assertSingleEndpoint()
        }

        func testTwoWindowsReadRootsForSharedAgentTabAndRejectStaleWorkspace() async throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            let first = base.appendingPathComponent("first")
            let second = base.appendingPathComponent("second")
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            let fixture = try await DurableAgentAdmissionFixture.make(repoPaths: [first.path])
            trackCleanup {
                await fixture.cleanup()
                try? FileManager.default.removeItem(at: base)
            }
            let replica = fixture.window
            let shared = try await presentSharedAgentTab(in: fixture)

            func roots(in window: WindowState, workspaceID: UUID, tabID: UUID) async throws -> ToolResultDTOs.FileTreeDTO {
                let server = window.mcpServer
                let name = MCPWindowToolName.getFileTree
                let tool = try XCTUnwrap(server.makeToolCatalog(route: server.routeResources).materializeTools().first { $0.name == name })
                let metadata = MCPRequestMetadata(
                    connectionID: UUID(),
                    clientName: nil,
                    windowID: window.windowID,
                    tabContextHint: .init(tabID: tabID, workspaceID: workspaceID, windowID: window.windowID)
                )
                let result = try await MCPInvocationContextBridge.withInvocation(.trustedLocal(toolName: name, metadata: metadata)) {
                    try await tool(["type": .string("roots")])
                }
                return try XCTUnwrap(result.decode(ToolResultDTOs.FileTreeDTO.self))
            }

            for window in [shared.writer, replica] {
                let reply = try await roots(in: window, workspaceID: fixture.workspaceID, tabID: shared.tab)
                XCTAssertEqual(reply.tree, first.path)
                XCTAssertEqual(reply.rootsCount, 1)
                XCTAssertNil(reply.errorCode)
            }
            let replicaBatchBindings = replica.agentModeViewModel.worktreeBindingStates(forAgentSessionIDs: [shared.session])
            XCTAssertEqual(replicaBatchBindings[shared.session], .hydrated([]))
            let replicaResolvedBindings = await replica.agentModeViewModel.resolveWorktreeBindingStateEnsuringOwnership(
                sessionID: shared.session,
                tabID: shared.tab
            )
            XCTAssertEqual(replicaResolvedBindings, .hydrated([]))
            let owner = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            owner.hasLoadedPersistedState = false
            let lostOwner = await replica.agentModeViewModel.resolveWorktreeBindingStateEnsuringOwnership(
                sessionID: shared.session, tabID: shared.tab
            )
            XCTAssertEqual(lostOwner, .unavailable)
            XCTAssertEqual(replica.agentModeViewModel.worktreeBindingStates(forAgentSessionIDs: [shared.session])[shared.session], .unavailable)
            owner.hasLoadedPersistedState = true
            XCTAssertEqual(replica.agentModeViewModel.mcpWorktreeBindingState(sessionID: shared.session, tabID: shared.tab), .hydrated([]))
            let wrongTab = await replica.agentModeViewModel.resolveWorktreeBindingStateEnsuringOwnership(
                sessionID: shared.session, tabID: UUID()
            )
            XCTAssertEqual(wrongTab, .unavailable)
            XCTAssertEqual(replica.agentModeViewModel.mcpWorktreeBindingState(sessionID: shared.session, tabID: nil), .unavailable)
            XCTAssertNil(replica.agentModeViewModel.sessions[shared.tab])

            let tab = ComposeTabState(name: "Other context")
            let other = WorkspaceModel(name: "Other workspace", repoPaths: [second.path], composeTabs: [tab], activeComposeTabID: tab.id)
            let manager = replica.workspaceManager
            let created = try await DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: replica.windowID)
                .create(other, fileURL: manager.workspaceFileURL(for: other))
            XCTAssertEqual(created.disposition, .applied)
            try await awaitDurableAdmissionCatalog(window: replica, runtime: fixture.runtime, workspaceID: other.id)
            let switched = await manager.switchWorkspace(to: other, saveState: false)
            XCTAssertTrue(switched.didSwitch)

            let staleBindings = replica.agentModeViewModel.worktreeBindingStates(forAgentSessionIDs: [shared.session])
            XCTAssertEqual(staleBindings[shared.session], .unavailable)
            let stale = try await roots(in: replica, workspaceID: fixture.workspaceID, tabID: shared.tab)
            XCTAssertNotNil(stale.errorCode, stale.tree)
            XCTAssertEqual(stale.rootsCount, 0)
            let moved = try await roots(in: replica, workspaceID: other.id, tabID: tab.id)
            XCTAssertEqual(moved.tree, second.path)
            let original = try await roots(in: shared.writer, workspaceID: fixture.workspaceID, tabID: shared.tab)
            XCTAssertEqual(original.tree, first.path)
        }

        func testRemoteFollowUpUsesLiveOwnerWithEarlierWorkspaceReplica() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let replica = fixture.window
            let shared = try await presentSharedAgentTab(in: fixture)
            let replicaAgentMode = replica.agentModeViewModel
            let liveAgentMode = shared.writer.agentModeViewModel
            let session = try XCTUnwrap(liveAgentMode.sessions[shared.tab])
            let readableSession = try await replicaAgentMode.mcpResolveSessionID(
                reference: shared.session.uuidString,
                workspace: shared.workspace
            )
            XCTAssertEqual(readableSession, shared.session)

            var resolvedOnLiveOwner = false
            liveAgentMode.test_setAfterExplicitTabSessionReady { resolvedOnLiveOwner = true }
            defer { liveAgentMode.test_setAfterExplicitTabSessionReady(nil) }
            let itemCount = session.items.count
            let authorizationFailure = "Pairing revoked before dispatch"
            let service = WindowRemoteAgentControlService(windowStatesManager: WindowStatesManager.shared)
            do {
                _ = try await service.execute(.init(
                    operation: .followUp,
                    workspaceID: fixture.workspaceID.uuidString,
                    sessionID: shared.session,
                    message: "Continue the existing chat"
                ), authorizeDispatch: {
                    if resolvedOnLiveOwner {
                        throw RemoteAgentControlServiceError.commandRejected(authorizationFailure)
                    }
                })
                XCTFail("The command must revalidate pairing after it resolves the live owner.")
            } catch let RemoteAgentControlServiceError.commandRejected(message) {
                XCTAssertEqual(message, authorizationFailure)
            }

            XCTAssertTrue(resolvedOnLiveOwner)
            XCTAssertEqual(session.items.count, itemCount)
            XCTAssertNil(replicaAgentMode.sessions[shared.tab])
        }

        func testSecondWindowCannotStartPublishedProvisionalSessionBeforeAcceptance() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let peer = try await fixture.makePeerWindow()
            let providerGate = AdmissionHandoffGate()
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            var provisionalPair: AdmissionIdentityPair?
            let firstService = makeAgentRunStartService(
                window: fixture.window,
                recorder: firstRecorder,
                validateBeforeProviderDispatch: { pair in
                    provisionalPair = pair
                    await providerGate.enterAndWait()
                }
            )
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("publish provisional cross-window target"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await providerGate.waitUntilEntered()
            let pair = try XCTUnwrap(provisionalPair)

            let publishedSnapshotValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let publishedSnapshot = try XCTUnwrap(publishedSnapshotValue)
            let publishedWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: publishedSnapshot.document.documentBytes
            )
            XCTAssertTrue(publishedWorkspace.composeTabs.containsIdentity(pair))
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            peer.workspaceManager.workspaces[peerIndex] = publishedWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(publishedWorkspace)
            let peerSessionBeforeResolution = peer.agentModeViewModel.sessions[pair.tabID]

            XCTAssertNil(
                try peer.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID),
                "A peer must not stop a durably published session while its shared reservation is active."
            )

            do {
                _ = try await peer.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: pair.tabID,
                    sessionID: pair.sessionID,
                    createIfNeeded: true,
                    sessionName: nil,
                    expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("A second window must not resolve another window's provisional target.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("still provisional in another window"),
                    "Unexpected provisional-fence error: \(error)"
                )
            }
            let providerCountBeforeAcceptance = await firstRecorder.count()
            XCTAssertEqual(providerCountBeforeAcceptance, 0)

            await providerGate.open()
            _ = try await firstTask.value
            let firstAttemptCounts = await firstRecorder.attemptCounts()
            XCTAssertEqual(firstAttemptCounts[pair], 1)

            // Publication settles the reservation, not the canonical writer's lifetime.
            // A replica must not hydrate another payload owner or return a target for local mutation.
            do {
                _ = try await peer.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: pair.tabID, sessionID: pair.sessionID, createIfNeeded: true,
                    sessionName: nil, expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("A peer must not hydrate a second writer after acceptance.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("owned by another window's runtime"), "\(error)")
            }
            XCTAssertTrue(peer.agentModeViewModel.sessions[pair.tabID] === peerSessionBeforeResolution)
            XCTAssertNil(peer.agentModeViewModel.sessions[pair.tabID]?.activeAgentSessionID)
            XCTAssertNil(try peer.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID))
            let accepted = try await fixture.window.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                tabID: pair.tabID,
                sessionID: pair.sessionID,
                createIfNeeded: true,
                sessionName: nil,
                expectedWorkspaceID: fixture.workspaceID
            )
            XCTAssertEqual(accepted.tabID, pair.tabID)
            XCTAssertEqual(accepted.sessionID, pair.sessionID)
            XCTAssertNil(accepted.recoveryClaim)
            let stoppable = try XCTUnwrap(
                try fixture.window.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID)
            )
            XCTAssertEqual(stoppable.tabID, pair.tabID)
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                sessionID: pair.sessionID, expectedWorkspaceID: fixture.workspaceID
            ) else { return XCTFail("The published target must retain one canonical writer.") }
            XCTAssertTrue(writer.session === stoppable)
            let finalAttemptCounts = await firstRecorder.attemptCounts()
            XCTAssertEqual(finalAttemptCounts[pair], 1)
        }

        func testAgentAdmissionsForDistinctDurableWorkspacesOverlap() async throws {
            let fixture = try await DistinctDurableAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let first = fixture.first
            let second = fixture.second
            let initialTabsByWorkspace = try Dictionary(uniqueKeysWithValues: [first, second].map { context in
                try (
                    context.workspaceID,
                    XCTUnwrap(context.window.workspaceManager.activeWorkspace).composeTabs
                )
            })
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let firstGate = AdmissionSaveGate()
            let secondGate = AdmissionSaveGate()
            let providerRecorder = AdmissionProviderRecorder(expectedCount: 2)
            first.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == first.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await firstGate.enterFirstAndWait()
            }
            second.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == second.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await secondGate.enterFirstAndWait()
            }
            defer {
                first.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                second.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            }
            let firstService = makeAgentRunStartService(
                window: first.window,
                recorder: providerRecorder
            )
            let secondService = makeAgentRunStartService(
                window: second.window,
                recorder: providerRecorder
            )
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("distinct workspace A"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            let secondTask = Task { @MainActor in
                try await secondService.execute(args: [
                    "op": .string("start"),
                    "message": .string("distinct workspace B"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }

            do {
                try await waitUntil("workspace A admission save to block") {
                    await firstGate.hasEntered()
                }
                try await waitUntil("workspace B admission save to overlap workspace A") {
                    await secondGate.hasEntered()
                }
                XCTAssertEqual(
                    coordinator.snapshot(),
                    .init(
                        activeAdmissionCount: baseline.activeAdmissionCount + 2,
                        waiterCount: baseline.waiterCount,
                        trackedWorkspaceCount: baseline.trackedWorkspaceCount + 2,
                        provisionalSessionCount: baseline.provisionalSessionCount + 2,
                        retainedRecoveryCount: baseline.retainedRecoveryCount
                    )
                )

                await firstGate.open()
                await secondGate.open()
                try await waitUntil("both distinct-workspace providers to overlap") {
                    await providerRecorder.count() == 2
                }
                let observations = await providerRecorder.observations()
                XCTAssertEqual(
                    Set(observations.compactMap { $0.lifecycleIdentity?.workspaceID }),
                    Set([first.workspaceID, second.workspaceID])
                )
                let observationsByWorkspace = Dictionary(
                    uniqueKeysWithValues: observations.compactMap { observation in
                        observation.lifecycleIdentity.map { ($0.workspaceID, observation) }
                    }
                )
                for context in [first, second] {
                    let observation = try XCTUnwrap(observationsByWorkspace[context.workspaceID])
                    let pair = AdmissionIdentityPair(
                        tabID: observation.tabID,
                        sessionID: observation.sessionID
                    )
                    let initialTabs = try XCTUnwrap(initialTabsByWorkspace[context.workspaceID])
                    let projected = try XCTUnwrap(context.window.workspaceManager.activeWorkspace)
                    assertExactAdmissionState(
                        in: projected.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    assertExactAdmissionState(
                        in: context.window.promptManager.currentComposeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    let canonicalSnapshot = await context.runtime.workspaceStore
                        .canonicalWorkspaceSnapshot(context.workspaceID)
                    let canonical = try XCTUnwrap(canonicalSnapshot)
                    let canonicalWorkspace = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: canonical.document.documentBytes
                    )
                    assertExactAdmissionState(
                        in: canonicalWorkspace.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: context.workspaceFileURL,
                        scheduleNormalizationWriteback: false
                    )
                    assertExactAdmissionState(
                        in: saved.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                }

                await providerRecorder.releaseAll()
                let firstValue = try await firstTask.value
                let secondValue = try await secondTask.value
                let responseIDs = Set([firstValue, secondValue].compactMap {
                    $0.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
                })
                XCTAssertEqual(responseIDs, Set(observations.map(\.sessionID)))
                XCTAssertEqual(coordinator.snapshot(), baseline)

                await fixture.closeWindowsAndRuntime()
                for context in [first, second] {
                    try await fixture.withFreshRuntime(for: context, generation: 2) { restarted in
                        let observation = try XCTUnwrap(observationsByWorkspace[context.workspaceID])
                        let pair = AdmissionIdentityPair(
                            tabID: observation.tabID,
                            sessionID: observation.sessionID
                        )
                        let initialTabs = try XCTUnwrap(initialTabsByWorkspace[context.workspaceID])
                        let restartedSnapshot = await restarted.workspaceStore
                            .canonicalWorkspaceSnapshot(context.workspaceID)
                        let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                        let restartedModel = try JSONDecoder().decode(
                            WorkspaceModel.self,
                            from: restartedWorkspace.document.documentBytes
                        )
                        assertExactAdmissionState(
                            in: restartedModel.composeTabs,
                            initialTabs: initialTabs,
                            acceptedPairs: [pair]
                        )
                    }
                }
            } catch {
                await firstGate.open()
                await secondGate.open()
                await providerRecorder.releaseAll()
                firstTask.cancel()
                secondTask.cancel()
                var taskErrors: [String] = []
                for task in [firstTask, secondTask] {
                    do {
                        _ = try await task.value
                    } catch {
                        taskErrors.append(String(describing: error))
                    }
                }
                throw AdmissionTestError.fixtureSetup(
                    "\(error); taskErrors=\(taskErrors)"
                )
            }
        }

        func testTypedAdmissionRejectionLeavesNoIdentityAcrossRestartAndDispatchesNoProvider() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let initialTabIDs = Set(initialTabs.map(\.id))
            let foregroundDraft = "Keep this foreground draft while the provisional child is rejected"
            let provisionalIdentity = ProvisionalAdmissionIdentityRecorder()
            let beforeSaveToken = fixture.window.workspaceManager.addBeforeSaveListener { workspace in
                guard workspace.id == workspaceID,
                      let tab = workspace.composeTabs.first(where: {
                          !initialTabIDs.contains($0.id) && $0.activeAgentSessionID != nil
                      }), let sessionID = tab.activeAgentSessionID
                else { return }
                if provisionalIdentity.value() == nil {
                    fixture.window.promptManager.promptText = foregroundDraft
                }
                provisionalIdentity.record(.init(tabID: tab.id, sessionID: sessionID))
            }
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let lifecycleEvents = AdmissionLifecycleEventRecorder()
            AgentSessionLifecycleAuthority.setEventObserverForTesting { lifecycleEvents.record($0) }
            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(
                .rejected(
                    reason: "authority_revision_conflict",
                    category: .authorityRevisionConflict
                )
            )
            defer {
                fixture.window.workspaceManager.removeBeforeSaveListener(beforeSaveToken)
                fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                AgentSessionLifecycleAuthority.setEventObserverForTesting(nil)
            }
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )

            do {
                _ = try await service.execute(args: [
                    "op": .string("start"),
                    "message": .string("reject this durable admission"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
                XCTFail("A typed authority conflict must reject before provider dispatch.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("workspace binding was not durably accepted"),
                    error.localizedDescription
                )
            }

            let rejectionEvent = try XCTUnwrap(lifecycleEvents.snapshot().last { event in
                event.caller == .agentRunStart
                    && event.decision == .rejected
                    && event.reason == AgentSessionLifecycleAuthority.RejectionReason
                    .workspacePersistenceRejected.rawValue
            })
            XCTAssertEqual(
                rejectionEvent.workspaceSaveResult,
                WorkspacePersistenceFailureCategory.authorityRevisionConflict.rawValue
            )
            XCTAssertEqual(
                WorkspacePersistenceFailureCategory.classify(reason: rejectionEvent.workspaceSaveResult),
                .authorityRevisionConflict
            )

            let rejectedPair = try XCTUnwrap(provisionalIdentity.value())
            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(projectedWorkspace.composeTabs.containsIdentity(rejectedPair))
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(fixture.window.promptManager.currentComposeTabs.containsIdentity(rejectedPair))
            XCTAssertNil(
                try fixture.window.agentModeViewModel.authoritativeLiveSession(
                    for: rejectedPair.sessionID
                )
            )

            XCTAssertEqual(projectedWorkspace.composeTabs.first?.promptText, foregroundDraft)
            await fixture.window.workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspaceID)
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            XCTAssertEqual(canonical.health, .writable)
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(canonicalWorkspace.composeTabs.containsIdentity(rejectedPair))
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(savedWorkspace.composeTabs.containsIdentity(rejectedPair))

            // A rejected attempt may only detach its own rolled-back runtime. Exercise the
            // same early boundary with a retained tab, rotated binding, and replacement owner.
            enum SurvivingOwner: CaseIterable { case stashed, rebound, replacement }
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let viewModel = fixture.window.agentModeViewModel
            for survivingOwner in SurvivingOwner.allCases {
                var survivor: AgentTabSession?
                var survivorSessionID: UUID?
                var attempt: AgentProvisionalAdmissionIdentity?
                prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { identity, receipt in
                    XCTAssertEqual(receipt.outcome.normalizedFailureCategory, .authorityRevisionConflict)
                    guard let runtime = viewModel.session(for: identity.tabID, createIfNeeded: false),
                          let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
                          let tabIndex = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: {
                              $0.id == identity.tabID
                          })
                    else { return XCTFail("Rejected creation must expose its captured runtime before rollback") }
                    XCTAssertTrue(runtime.qualifiedRestorationReadiness.isCreating)
                    attempt = identity
                    let tab = manager.workspaces[workspaceIndex].composeTabs.remove(at: tabIndex)
                    switch survivingOwner {
                    case .stashed:
                        manager.workspaces[workspaceIndex].stashedTabs.append(StashedTab(tab: tab))
                        survivor = runtime
                        survivorSessionID = identity.sessionID
                    case .rebound:
                        let successorID = UUID()
                        _ = viewModel.test_installPersistentSessionBinding(sessionID: successorID, on: runtime)
                        survivor = runtime
                        survivorSessionID = successorID
                    case .replacement:
                        viewModel.test_removeSession(tabID: identity.tabID)
                        let replacement = viewModel.session(for: identity.tabID)
                        _ = viewModel.test_installPersistentSessionBinding(sessionID: identity.sessionID, on: replacement)
                        survivor = replacement
                        survivorSessionID = identity.sessionID
                    }
                    prompt.loadComposeTabsFromWorkspace(manager.workspaces[workspaceIndex])
                }
                defer {
                    prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting(nil)
                    if let attempt {
                        viewModel.test_removeSession(tabID: attempt.tabID)
                        if let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }) {
                            manager.workspaces[workspaceIndex].stashedTabs.removeAll { $0.tab.id == attempt.tabID }
                            prompt.loadComposeTabsFromWorkspace(manager.workspaces[workspaceIndex])
                        }
                    }
                }
                do {
                    _ = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("reject while preserving \(survivingOwner)"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    XCTFail("Typed rejection must still refuse provider dispatch for \(survivingOwner)")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("workspace binding was not durably accepted"))
                }
                let retained = try XCTUnwrap(survivor)
                XCTAssertTrue(viewModel.session(for: retained.tabID, createIfNeeded: false) === retained)
                XCTAssertEqual(retained.activeAgentSessionID, survivorSessionID)
                XCTAssertNotNil(retained.operationAdmissionFailureMessage)
                let attemptedProviderCount = await providerRecorder.count()
                XCTAssertEqual(attemptedProviderCount, 0)
                if survivingOwner == .stashed {
                    XCTAssertTrue(manager.workspace(withID: workspaceID)?.stashedTabs.contains {
                        $0.tab.id == retained.tabID && $0.tab.activeAgentSessionID == survivorSessionID
                    } == true)
                } else {
                    XCTAssertFalse(manager.workspace(withID: workspaceID)?.composeTabs.contains {
                        $0.id == retained.tabID
                    } == true)
                }
            }

            fixture.window.workspaceManager.removeBeforeSaveListener(beforeSaveToken)
            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
            await fixture.closeWindowAndRuntime()
            try await fixture.withFreshRuntime(generation: 2) { restarted in
                let restartedSnapshot = await restarted.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                XCTAssertEqual(restartedWorkspace.health, .writable)
                let restartedModel = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: restartedWorkspace.document.documentBytes
                )
                assertExactAdmissionState(
                    in: restartedModel.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: []
                )
                XCTAssertFalse(restartedModel.composeTabs.containsIdentity(rejectedPair))
            }
        }

        func testQueuedAgentRunCancellationMutatesNoDurableStateAndDispatchesNoProvider() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            defer { holder.release() }
            let startTask = Task { @MainActor in
                try await service.execute(args: [
                    "op": .string("start"),
                    "message": .string("cancel while queued"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            let queuedSessionID: UUID
            do {
                queuedSessionID = try await waitForQueuedStartReservation(in: fixture)
            } catch {
                let queuePhaseError = error
                startTask.cancel()
                holder.release()
                do {
                    _ = try await startTask.value
                } catch {}
                throw queuePhaseError
            }
            startTask.cancel()
            do {
                _ = try await startTask.value
                XCTFail("A queued cancelled start must throw CancellationError.")
            } catch is CancellationError {}
            holder.release()
            try await waitForCancelledStartReservationRelease(workspaceID: workspaceID, sessionID: queuedSessionID)

            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot(), baseline)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )

            await fixture.closeWindowAndRuntime()
            try await fixture.withFreshRuntime(generation: 2) { restarted in
                let restartedSnapshot = await restarted.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                let restartedModel = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: restartedWorkspace.document.documentBytes
                )
                assertExactAdmissionState(
                    in: restartedModel.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: []
                )
            }
        }

        func testUnexpectedQueuePhaseFailureCancelsAndJoinsAgentRunStartBeforeRethrowingOriginalError() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            defer { holder.release() }
            let terminationProbe = AdmissionStartTaskTerminationProbe()
            let startTask = Task { @MainActor in
                do {
                    let value = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("unexpected queue-phase failure"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    await terminationProbe.recordTermination()
                    return value
                } catch {
                    await terminationProbe.recordTermination()
                    throw error
                }
            }
            let sentinelID = UUID()
            var queuedSessionID: UUID?

            do {
                do {
                    queuedSessionID = try await waitForQueuedStartReservation(in: fixture)
                    throw AdmissionTestError.queuePhaseSentinel(sentinelID)
                } catch {
                    let queuePhaseError = error
                    startTask.cancel()
                    holder.release()
                    do {
                        _ = try await startTask.value
                    } catch {}
                    throw queuePhaseError
                }
            } catch let AdmissionTestError.queuePhaseSentinel(observedID) {
                XCTAssertEqual(observedID, sentinelID)
            }

            let cancelledSessionID = try XCTUnwrap(queuedSessionID)
            try await waitForCancelledStartReservationRelease(workspaceID: workspaceID, sessionID: cancelledSessionID)

            let terminationCount = await terminationProbe.terminationCount()
            XCTAssertEqual(terminationCount, 1)
            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot(), baseline)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
        }

        private func waitForQueuedStartReservation(in fixture: DurableAgentAdmissionFixture) async throws -> UUID {
            let workspaceID = fixture.workspaceID
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            try await waitUntil("agent_run.start to queue behind the workspace holder") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            let reservations = fixture.window.agentModeViewModel.mcpSessionTargetDiscardAuthorityBySessionID
                .filter { $0.value.workspaceID == workspaceID }
            XCTAssertEqual(reservations.count, 1)
            let sessionID = try XCTUnwrap(reservations.keys.first)
            XCTAssertTrue(coordinator.hasActiveProvisionalSession(workspaceID: workspaceID, sessionID: sessionID))
            return sessionID
        }

        private func waitForCancelledStartReservationRelease(workspaceID: UUID, sessionID: UUID) async throws {
            // The cancelled request returns before its startup worker unwinds admission.
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            try await waitUntil("the cancelled start releases its provisional session reservation") {
                !coordinator.hasActiveProvisionalSession(workspaceID: workspaceID, sessionID: sessionID)
            }
        }

        func testSameWorkspaceAdmissionsAcquireInFIFOOrderAndTeardownEmpty() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holderID = UUID()
            let queuedIDs = (0 ..< 5).map { _ in UUID() }
            let recorder = AdmissionOrderRecorder()

            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: holderID
            )
            var queuedTasks: [Task<UUID, Error>] = []
            for (index, admissionID) in queuedIDs.enumerated() {
                queuedTasks.append(Task {
                    let lease = try await coordinator.acquire(
                        workspaceID: workspaceID,
                        admissionID: admissionID
                    )
                    await recorder.append(admissionID)
                    lease.release()
                    return admissionID
                })
                try await waitUntil("waiter \(index + 1) to enqueue") {
                    coordinator.waiterCount(for: workspaceID) == index + 1
                }
            }

            XCTAssertEqual(coordinator.activeCount(for: workspaceID), 1)
            XCTAssertTrue(holder.release())
            XCTAssertFalse(holder.release(), "Lease release must be idempotent.")
            for (task, expectedID) in zip(queuedTasks, queuedIDs) {
                let admittedID = try await task.value
                XCTAssertEqual(admittedID, expectedID)
            }

            let recordedOrder = await recorder.values()
            XCTAssertEqual(recordedOrder, queuedIDs)
            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testQueuedCancellationNeverAcquiresAndLeavesNoCoordinatorState() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let cancelledID = UUID()
            let cancelledTask = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: cancelledID
                )
            }
            try await waitUntil("cancelled waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }

            cancelledTask.cancel()
            do {
                _ = try await cancelledTask.value
                XCTFail("A cancelled queued admission must not acquire a lease.")
            } catch is CancellationError {}

            XCTAssertEqual(coordinator.waiterCount(for: workspaceID), 0)
            holder.release()
            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testCancellingFirstQueuedWaiterPreservesNextWaiterHandoff() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let waiterA = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: UUID()
                )
            }
            try await waitUntil("first waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            let waiterB = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: UUID()
                )
            }
            try await waitUntil("both waiters to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 2
            }

            waiterA.cancel()
            do {
                _ = try await waiterA.value
                XCTFail("The cancelled first waiter must not acquire a lease.")
            } catch is CancellationError {}

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 1,
                    waiterCount: 1,
                    trackedWorkspaceCount: 1,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
            holder.release()
            let waiterBLease = try await waiterB.value
            waiterBLease.release()
            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testCancellationAfterHandoffReleasesBeforeReturning() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let handoffGate = AdmissionHandoffGate()
            let handedOffID = UUID()
            coordinator.setDidResumeAfterHandoffHandlerForTesting { _, admissionID in
                guard admissionID == handedOffID else { return }
                await handoffGate.enterAndWait()
            }
            defer {
                coordinator.setDidResumeAfterHandoffHandlerForTesting(nil)
                Task { await handoffGate.open() }
            }

            let handedOffTask = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: handedOffID
                )
            }
            try await waitUntil("handoff waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            holder.release()
            await handoffGate.waitUntilEntered()
            handedOffTask.cancel()
            await handoffGate.open()

            do {
                _ = try await handedOffTask.value
                XCTFail("Cancellation after handoff must reject the acquisition.")
            } catch is CancellationError {}

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testDistinctWorkspaceAdmissionsOverlap() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceA = UUID()
            let workspaceB = UUID()

            let leaseA = try await coordinator.acquire(
                workspaceID: workspaceA,
                admissionID: UUID()
            )
            let leaseB = try await coordinator.acquire(
                workspaceID: workspaceB,
                admissionID: UUID()
            )

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 2,
                    waiterCount: 0,
                    trackedWorkspaceCount: 2,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
            leaseA.release()
            leaseB.release()
            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testManagerAdmissionHelperReleasesLeaseWhenOperationThrows() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let fixture = makeManagerFixture(coordinator: coordinator)
            defer { fixture.manager.prepareForWindowClose() }
            var now = Duration.zero
            var reports: [WorkspaceAgentAdmissionTiming.Report] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: {
                XCTAssertEqual(coordinator.snapshot().activeAdmissionCount, 0, "Emit only after lease release")
                reports.append($0)
            })

            do {
                _ = try await fixture.manager.withAgentSessionAdmission(
                    workspaceID: UUID(),
                    admissionID: UUID(),
                    kind: .freshTab,
                    timing: timing
                ) {
                    timing.begin(.save)
                    defer { timing.end() }
                    now += .seconds(44)
                    throw AdmissionTestError.expected
                }
                XCTFail("The controlled operation must throw.")
            } catch AdmissionTestError.expected {}

            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(reports.first?.slowestPhase, .save)
            XCTAssertEqual(reports.first?.totalMilliseconds, 44000)
            XCTAssertEqual(reports.first?.holdMilliseconds, 44000)
            XCTAssertEqual(reports.first?.outcome, .threw)
        }

        func testAdmissionTimingReportsKindOutcomeAndReleasedLeaseOnEveryExit() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let fixture = makeManagerFixture(coordinator: coordinator)
            defer { fixture.manager.prepareForWindowClose() }
            let cases: [(WorkspaceAgentAdmissionTiming.Kind, WorkspaceAgentAdmissionTiming.Outcome)] = [
                (.freshTab, .committed), (.existingTab, .rejected), (.recovery, .cancelled), (.discard, .threw)
            ]
            for (kind, outcome) in cases {
                var now = Duration.zero
                var reports: [WorkspaceAgentAdmissionTiming.Report] = []
                let workspaceID = UUID()
                let admissionID = UUID()
                let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: {
                    XCTAssertEqual(coordinator.snapshot().activeAdmissionCount, 0)
                    reports.append($0)
                })
                do {
                    _ = try await fixture.manager.withAgentSessionAdmission(
                        workspaceID: workspaceID, admissionID: admissionID, kind: kind,
                        classifyOutcome: { (accepted: Bool) in accepted ? .committed : .rejected }, timing: timing
                    ) {
                        now += .seconds(6)
                        if outcome == .cancelled { throw CancellationError() }
                        if outcome == .threw { throw AdmissionTestError.expected }
                        return outcome == .committed
                    }
                    XCTAssertTrue(outcome == .committed || outcome == .rejected)
                } catch is CancellationError {
                    XCTAssertEqual(outcome, .cancelled)
                } catch AdmissionTestError.expected {
                    XCTAssertEqual(outcome, .threw)
                }
                let report = try XCTUnwrap(reports.first)
                XCTAssertEqual(reports.count, 1)
                XCTAssertEqual(report.outcome, outcome)
                XCTAssertEqual(report.context.kind, kind)
                XCTAssertEqual(report.context.workspaceKey, WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))
                XCTAssertEqual(report.context.correlationKey, WorkspaceAgentAdmissionCoordinator.redactedID(admissionID))
                XCTAssertTrue(report.logMessage.contains("kind=\(kind.rawValue) outcome=\(outcome.rawValue)"))
            }
        }

        func testAgentAdmissionSaveRetriesOnceThenPersistsNewestState() async throws {
            let root = try makeTemporaryDirectory(named: "RetrySuccess")
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = makePersistentWorkspaceFixture(root: root)
            defer {
                fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                fixture.manager.prepareForWindowClose()
            }
            fixture.manager.resetWorkspaceSaveDiagnosticsForTesting()
            fixture.manager.markWorkspaceDirty()
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                remainingRetryCount in
                guard remainingRetryCount == 1 else { return }
                await MainActor.run {
                    guard let index = fixture.manager.workspaces.firstIndex(where: {
                        $0.id == workspaceID
                    }) else { return }
                    fixture.manager.workspaces[index].currentPromptText = "newest state"
                    fixture.manager.markWorkspaceDirty()
                }
            }

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspace.id,
                source: WorkspaceSaveSource("agentSessionLifecycleAdmissionTest")
            )

            guard case .persisted = outcome else {
                return XCTFail("The one allowed recapture must persist: \(outcome)")
            }
            XCTAssertEqual(
                fixture.manager.workspaceSaveDiagnosticsForTesting(
                    workspaceID: fixture.workspace.id
                ).attemptCount,
                2
            )
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.manager.workspaceFileURL(for: fixture.workspace),
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(saved.currentPromptText, "newest state")
        }

        func testAgentAdmissionSaveReportsLocalRetryExhaustionAfterTwoAttempts() async throws {
            let root = try makeTemporaryDirectory(named: "RetryExhaustion")
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = makePersistentWorkspaceFixture(root: root)
            defer {
                fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                fixture.manager.prepareForWindowClose()
            }
            fixture.manager.resetWorkspaceSaveDiagnosticsForTesting()
            fixture.manager.markWorkspaceDirty()
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                await MainActor.run {
                    guard let index = fixture.manager.workspaces.firstIndex(where: {
                        $0.id == workspaceID
                    }) else { return }
                    var workspace = fixture.manager.workspaces[index]
                    workspace.currentPromptText = (workspace.currentPromptText ?? "") + "x"
                    fixture.manager.workspaces[index] = workspace
                    fixture.manager.markWorkspaceDirty()
                }
            }

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspace.id,
                source: WorkspaceSaveSource("agentSessionLifecycleAdmissionTest")
            )

            XCTAssertEqual(
                outcome,
                .rejected(
                    reason: "workspace_save_failed",
                    category: .localSavePreparationRetryExhausted
                )
            )
            XCTAssertEqual(
                outcome.normalizedFailureCategory,
                .localSavePreparationRetryExhausted
            )
            XCTAssertEqual(
                fixture.manager.workspaceSaveDiagnosticsForTesting(
                    workspaceID: fixture.workspace.id
                ).attemptCount,
                2
            )
            XCTAssertNil(
                fixture.manager.debugLastSavedVersionForWorkspace(fixture.workspace.id)
            )
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.manager.workspaceFileURL(for: fixture.workspace).path
            ))
        }

        func testNormalizedFailureLeavesRemainDistinct() {
            let reasonCases: [(String, WorkspacePersistenceFailureCategory)] = [
                ("local_save_retry_exhausted", .localSavePreparationRetryExhausted),
                ("authority_revision_conflict", .authorityRevisionConflict),
                ("authority_external_conflict", .authorityExternalConflict),
                ("workspace_not_writable", .authorityReadOnly),
                ("lock_timed_out", .lockTimedOut),
                ("cancelled", .cancelled),
                ("persistence_failure", .persistenceFailure),
                ("workspace_changed", .workspaceChanged),
                ("durability_uncertain", .durabilityUncertain)
            ]
            XCTAssertEqual(Set(reasonCases.map(\.1)).count, reasonCases.count)
            for (reason, expected) in reasonCases {
                XCTAssertEqual(
                    WorkspacePersistenceOutcome.rejected(reason: reason)
                        .normalizedFailureCategory,
                    expected
                )
            }

            let domainCases: [(DomainCommandErrorCode, WorkspacePersistenceFailureCategory)] = [
                (.stateConflict, .authorityRevisionConflict),
                (.workspaceExternalConflict, .authorityExternalConflict),
                (.runtimeReadOnlyDegraded, .authorityReadOnly),
                (.workspaceReadOnlyDegraded, .authorityReadOnly),
                (.lockTimedOut, .lockTimedOut),
                (.cancelled, .cancelled),
                (.workspaceUnavailable, .workspaceChanged),
                (.persistenceFailure, .persistenceFailure)
            ]
            for (domainCode, expected) in domainCases {
                XCTAssertEqual(
                    WorkspacePersistenceFailureCategory.classify(
                        domainErrorCode: domainCode
                    ),
                    expected
                )
            }
        }

        private func makeAgentRunStartService(
            window: WindowState,
            recorder: AdmissionProviderRecorder,
            validateBeforeProviderDispatch: ((AdmissionIdentityPair) async throws -> Void)? = nil
        ) -> AgentRunMCPToolService {
            var service = AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: {
                    MCPServerViewModel.RequestMetadata(
                        connectionID: nil,
                        clientName: "same-workspace-admission-test",
                        windowID: window.windowID
                    )
                },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in nil },
                resolveSpawnParentSourceTabID: { _ in nil },
                resolveSpawnParentSessionID: { _, _ in nil },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { target, _, _, agentModeVM, agentRaw, modelRaw, reasoningEffortRaw, _, _, _, _, _, _ in
                    let sessionID = try XCTUnwrap(target.sessionID)
                    let pair = AdmissionIdentityPair(tabID: target.tabID, sessionID: sessionID)
                    try await validateBeforeProviderDispatch?(pair)
                    // Keep the production configured-first-save boundary even though provider
                    // execution is recorded here. A peer may restore this accepted session.
                    try await agentModeVM.mcpConfigureSession(
                        tabID: target.tabID,
                        agentRaw: agentRaw,
                        modelRaw: modelRaw,
                        reasoningEffortRaw: reasoningEffortRaw,
                        creationHandle: target.creationHandle
                    )
                    let committed = await agentModeVM.commitConfiguredSessionCreation(target: target)
                    _ = try XCTUnwrap(committed ? target.sessionID : nil, "Configured session must save before provider dispatch")
                    XCTAssertNil(agentModeVM.session(for: target.tabID).operationAdmissionFailureMessage)
                    try await recorder.recordAndWait(
                        .init(
                            tabID: target.tabID,
                            sessionID: sessionID,
                            lifecycleIdentity: target.lifecycleIdentity
                        )
                    )
                    let session = agentModeVM.session(for: target.tabID)
                    return AgentExternalMCPRunStarter.StartOutcome(
                        snapshot: AgentRunMCPSnapshot(
                            sessionID: sessionID,
                            tabID: target.tabID,
                            sessionName: "Concurrent admission",
                            agentRaw: agentRaw,
                            agentDisplayName: agentRaw.flatMap { AgentProviderKind(rawValue: $0)?.displayName },
                            modelRaw: modelRaw,
                            reasoningEffortRaw: reasoningEffortRaw,
                            status: .running,
                            statusText: "Provider admitted",
                            latestAssistantPreview: nil,
                            interaction: nil,
                            transcriptItemCount: 0,
                            updatedAt: Date(),
                            parentSessionID: session.parentSessionID,
                            failureReason: nil,
                            worktreeBindings: [],
                            activeWorktreeMerges: []
                        ),
                        delivery: .startedRun
                    )
                }
            )
            service.resolveOracleReviewLaunchSource = { _, targetWindow in
                let workspace = try XCTUnwrap(targetWindow.workspaceManager.activeWorkspace)
                let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
                let selectionRevision = targetWindow.workspaceManager.selectionRevisionForMCP(
                    workspaceID: workspace.id,
                    tabID: sourceTabID
                )
                let snapshot = AgentRunOracleReviewLaunchSnapshot(
                    route: .explicitWindowActiveCompose,
                    windowID: targetWindow.windowID,
                    workspaceID: workspace.id,
                    tabID: sourceTabID,
                    selectionRevision: selectionRevision,
                    promptText: "",
                    selection: StoredSelection(),
                    sourceAgentSessionID: nil,
                    routedRunID: nil
                )
                return ResolvedAgentRunOracleReviewLaunchSource(
                    snapshot: snapshot,
                    source: .unavailable(.init(
                        delegationID: UUID(),
                        sourceTabID: sourceTabID,
                        workspaceID: workspace.id,
                        sourceAgentSessionID: nil,
                        sourceAgentRunID: nil,
                        reason: .sourceCaptureFailed("Synthetic durable admission fixture")
                    ))
                )
            }
            return service
        }

        private func assertExactAdmissionState(
            in tabs: [ComposeTabState],
            initialTabs: [ComposeTabState],
            acceptedPairs: [AdmissionIdentityPair],
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let expectedTabIDs = Set(initialTabs.map(\.id))
                .union(acceptedPairs.map(\.tabID))
            XCTAssertEqual(tabs.count, expectedTabIDs.count, file: file, line: line)
            XCTAssertEqual(Set(tabs.map(\.id)), expectedTabIDs, file: file, line: line)

            let initialPairs = initialTabs.compactMap { tab in
                tab.activeAgentSessionID.map {
                    AdmissionIdentityPair(tabID: tab.id, sessionID: $0)
                }
            }
            let expectedPairs = Set(initialPairs + acceptedPairs)
            let actualPairs = tabs.compactMap { tab in
                tab.activeAgentSessionID.map {
                    AdmissionIdentityPair(tabID: tab.id, sessionID: $0)
                }
            }
            XCTAssertEqual(actualPairs.count, expectedPairs.count, file: file, line: line)
            XCTAssertEqual(Set(actualPairs), expectedPairs, file: file, line: line)
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(10),
            condition: () async -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while await !condition() {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut(description)
                }
                await Task.yield()
            }
        }

        private func makePersistentWorkspaceFixture(
            root: URL
        ) -> (manager: WorkspaceManagerViewModel, workspace: WorkspaceModel) {
            let fixture = makeManagerFixture(
                coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            let tab = ComposeTabState(name: "Admission")
            let workspace = WorkspaceModel(
                name: "Admission",
                repoPaths: [],
                customStoragePath: AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: root),
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            fixture.manager.workspaces = [workspace]
            fixture.manager.activeWorkspace = workspace
            fixture.prompt.loadComposeTabsFromWorkspace(workspace)
            return (fixture.manager, workspace)
        }

        private func makeManagerFixture(
            coordinator: WorkspaceAgentAdmissionCoordinator,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil
        ) -> (
            manager: WorkspaceManagerViewModel,
            prompt: PromptViewModel
        ) {
            let fileManager = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(
                    secureStorage: TestSecureStorageBackend()
                )
            )
            let apiSettings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: -882,
                settingsManager: WindowSettingsManager(windowID: -882)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: domainWorkspaceAuthorityClient,
                workspaceAgentAdmissionCoordinator: coordinator,
                performInitialWorkspaceActivation: false
            )
            return (manager, prompt)
        }

        private func makeTemporaryDirectory(named name: String) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-\(name)-\(UUID().uuidString)"
            )
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true
            )
            return url
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(5),
            condition: () -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while !condition() {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut(description)
                }
                await Task.yield()
            }
        }
    }

    @MainActor
    private struct DurableAdmissionWindow {
        let window: WindowState
        let runtime: MCPDomainRuntime
        let authorityRoot: URL
        let workspaceID: UUID
        let workspaceFileURL: URL
    }

    /// Creation and bridge projection are independent now that canonical decoding suspends.
    /// Admission tests begin only after the real bridge accepted this durable document; a
    /// synthetic local append cannot establish the full-document write baseline saves require.
    @MainActor
    private func awaitDurableAdmissionCatalog(
        window: WindowState, runtime: MCPDomainRuntime, workspaceID: UUID
    ) async throws {
        let catalog = await runtime.workspaceStore.snapshot()
        guard let record = catalog.workspaces.first(where: { $0.document.workspaceID == workspaceID }),
              let bridge = window.domainWorkspacePresentationBridgeForTesting
        else { throw AdmissionTestError.fixtureSetup("durable admission catalog unavailable") }
        let checkpoint = await DomainWorkspaceProjectionObserver(bridge: bridge).waitForProjection(
            afterGeneration: 0, through: catalog.publicationSequence, requireCatalogApplication: true
        )
        guard checkpoint != nil,
              window.workspaceManager.qualifiedDomainWorkspaceDescendant(record) != nil
        else { throw AdmissionTestError.fixtureSetup("durable admission catalog has no accepted full-document baseline") }
    }

    @MainActor
    private func completeDurableAdmissionWindowSetup(_ window: WindowState) async throws {
        // Switching starts an owned Git-data root load after foreground restoration.
        // Admission begins only once that setup and its badge publication have finished.
        await window.workspaceManager.waitUntilPostSwitchGitDataLoadComplete()
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let vm = window.agentModeViewModel
        let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        guard adopted else {
            throw AdmissionTestError.fixtureSetup("durable workspace did not adopt its Agent host: current=\(String(describing: vm.runtimeHost.workspaceActivation?.key.owner.workspaceID)) expected=\(workspace.id) awaiting=\(vm.isAwaitingWorkspaceAdoption) inFlight=\(vm.workspaceSwitchInFlight) sessions=\(vm.sessions.count)")
        }
        window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
        // The reload schedules or coalesces the dirty-badge callback synchronously.
        // FIFO ordering joins that specific callback before the fixture is returned.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    private final class DistinctDurableAdmissionFixture {
        let first: DurableAdmissionWindow
        let second: DurableAdmissionWindow
        private let storageOverride: AdmissionWorkspaceStorageOverride
        private var isClosed = false
        private var isCleanedUp = false

        private init(
            first: DurableAdmissionWindow,
            second: DurableAdmissionWindow,
            storageOverride: AdmissionWorkspaceStorageOverride
        ) {
            self.first = first
            self.second = second
            self.storageOverride = storageOverride
        }

        static func make() async throws -> DistinctDurableAdmissionFixture {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-Distinct-\(UUID().uuidString)",
                isDirectory: true
            )
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            } catch {
                try? FileManager.default.removeItem(at: container)
                throw error
            }
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let firstAuthorityRoot = authorityRoot.appendingPathComponent("authority-A", isDirectory: true)
            let secondAuthorityRoot = authorityRoot.appendingPathComponent("authority-B", isDirectory: true)
            let firstRuntime = makeRuntime(authorityRoot: firstAuthorityRoot, label: "A")
            let secondRuntime = makeRuntime(authorityRoot: secondAuthorityRoot, label: "B")
            do {
                try await firstRuntime.start()
                try await secondRuntime.start()
            } catch {
                _ = await secondRuntime.shutdown()
                _ = await firstRuntime.shutdown()
                storageOverride.restore()
                throw error
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let firstWindow = WindowState(domainRuntime: firstRuntime)
            let secondWindow = WindowState(domainRuntime: secondRuntime)
            for (label, window) in [("A", firstWindow), ("B", secondWindow)] {
                window.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                    print("WORKSPACE_SAVE_CONFLICT distinct-\(label) \(fields.sorted { $0.key < $1.key })")
                }
            }
            WindowStatesManager.shared.registerWindowState(firstWindow)
            WindowStatesManager.shared.registerWindowState(secondWindow)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)

            do {
                await firstWindow.workspaceManager.awaitInitialized()
                await secondWindow.workspaceManager.awaitInitialized()
                let first = try await makeDurableWindow(
                    firstWindow,
                    runtime: firstRuntime,
                    authorityRoot: firstAuthorityRoot,
                    label: "A"
                )
                let second = try await makeDurableWindow(
                    secondWindow,
                    runtime: secondRuntime,
                    authorityRoot: secondAuthorityRoot,
                    label: "B"
                )
                return DistinctDurableAdmissionFixture(
                    first: first,
                    second: second,
                    storageOverride: storageOverride
                )
            } catch {
                await close(firstWindow)
                await close(secondWindow)
                _ = await secondRuntime.shutdown()
                _ = await firstRuntime.shutdown()
                storageOverride.restore()
                throw error
            }
        }

        func withFreshRuntime<T>(
            for context: DurableAdmissionWindow,
            generation: UInt64,
            operation: (MCPDomainRuntime) async throws -> T
        ) async throws -> T {
            let restarted = MCPDomainRuntime(
                configuration: .init(
                    mode: .app,
                    profileIdentifier: "distinct-workspace-admission",
                    storageDirectory: context.authorityRoot,
                    eventDirectory: context.authorityRoot.appendingPathComponent("events-restart", isDirectory: true),
                    temporaryDirectory: context.authorityRoot.appendingPathComponent("tmp-restart", isDirectory: true),
                    externalReloadInterval: nil
                ),
                runtimeID: UUID(),
                lifecycleGeneration: generation
            )
            do {
                try await restarted.start()
                let result = try await operation(restarted)
                _ = await restarted.shutdown()
                return result
            } catch {
                _ = await restarted.shutdown()
                throw error
            }
        }

        func closeWindowsAndRuntime() async {
            guard !isClosed else { return }
            isClosed = true
            await Self.close(second.window)
            await Self.close(first.window)
            _ = await second.runtime.shutdown()
            _ = await first.runtime.shutdown()
        }

        func cleanup() async {
            guard !isCleanedUp else { return }
            isCleanedUp = true
            await closeWindowsAndRuntime()
            storageOverride.restore()
        }

        private static func makeRuntime(authorityRoot: URL, label: String) -> MCPDomainRuntime {
            MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "distinct-workspace-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events-\(label)", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp-\(label)", isDirectory: true),
                externalReloadInterval: nil
            ))
        }

        private static func makeDurableWindow(
            _ window: WindowState,
            runtime: MCPDomainRuntime,
            authorityRoot: URL,
            label: String
        ) async throws -> DurableAdmissionWindow {
            let originalTab = ComposeTabState(name: "Distinct durable foreground \(label)")
            let workspace = WorkspaceModel(
                name: "Distinct durable admission \(label) \(UUID().uuidString.prefix(8))",
                repoPaths: [],
                composeTabs: [originalTab],
                activeComposeTabID: originalTab.id
            )
            let workspaceFileURL = window.workspaceManager.workspaceFileURL(for: workspace)
            let creation = try await DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: window.windowID
            ).create(workspace, fileURL: workspaceFileURL)
            guard creation.disposition == .applied else {
                throw AdmissionTestError.fixtureSetup("explicit workspace creation did not commit")
            }
            await WorkspaceDiskWriterComposition.processWriter.flush(url: workspaceFileURL)
            try await awaitDurableAdmissionCatalog(window: window, runtime: runtime, workspaceID: workspace.id)
            let storedWorkspace = try XCTUnwrap(
                window.workspaceManager.workspaces.first { $0.id == workspace.id }
            )
            let switchResult = await window.workspaceManager.switchWorkspace(
                to: storedWorkspace,
                saveState: false,
                reason: "distinctWorkspaceAdmissionAcceptance"
            )
            guard switchResult.didSwitch else {
                throw AdmissionTestError.fixtureSetup(
                    switchResult.message ?? "distinct durable workspace did not become active"
                )
            }
            try await completeDurableAdmissionWindowSetup(window)
            _ = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            return DurableAdmissionWindow(
                window: window,
                runtime: runtime,
                authorityRoot: authorityRoot,
                workspaceID: workspace.id,
                workspaceFileURL: workspaceFileURL
            )
        }

        private static func close(_ window: WindowState) async {
            await window.agentModeViewModel.test_retireAndCancelFixture()
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
        }
    }

    @MainActor
    private final class DurableAgentAdmissionFixture {
        let authorityRoot: URL
        let storageOverride: AdmissionWorkspaceStorageOverride
        let runtime: MCPDomainRuntime
        let window: WindowState
        let workspaceID: UUID
        let workspaceFileURL: URL
        private var peerWindows: [WindowState] = []
        private var isClosed = false
        private var isCleanedUp = false

        private init(
            authorityRoot: URL,
            storageOverride: AdmissionWorkspaceStorageOverride,
            runtime: MCPDomainRuntime,
            window: WindowState,
            workspaceID: UUID,
            workspaceFileURL: URL
        ) {
            self.authorityRoot = authorityRoot
            self.storageOverride = storageOverride
            self.runtime = runtime
            self.window = window
            self.workspaceID = workspaceID
            self.workspaceFileURL = workspaceFileURL
        }

        static func make(repoPaths: [String] = []) async throws -> DurableAgentAdmissionFixture {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-Durable-\(UUID().uuidString)",
                isDirectory: true
            )
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "same-workspace-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            do {
                try await runtime.start()
            } catch {
                storageOverride.restore()
                throw error
            }

            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState(domainRuntime: runtime)
            window.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                print("WORKSPACE_SAVE_CONFLICT \(fields.sorted { $0.key < $1.key })")
            }
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            do {
                await window.workspaceManager.awaitInitialized()
                let originalTab = ComposeTabState(name: "Durable foreground")
                let workspace = WorkspaceModel(
                    name: "Concurrent durable admission \(UUID().uuidString.prefix(8))",
                    repoPaths: repoPaths,
                    composeTabs: [originalTab],
                    activeComposeTabID: originalTab.id
                )
                let workspaceFileURL = window.workspaceManager.workspaceFileURL(for: workspace)
                let creation = try await DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: window.windowID
                ).create(workspace, fileURL: workspaceFileURL)
                guard creation.disposition == .applied else {
                    throw AdmissionTestError.fixtureSetup("explicit workspace creation did not commit")
                }
                await WorkspaceDiskWriterComposition.processWriter.flush(url: workspaceFileURL)
                try await awaitDurableAdmissionCatalog(window: window, runtime: runtime, workspaceID: workspace.id)
                let storedWorkspace = try XCTUnwrap(
                    window.workspaceManager.workspaces.first { $0.id == workspace.id }
                )
                let switchResult = await window.workspaceManager.switchWorkspace(
                    to: storedWorkspace,
                    saveState: false,
                    reason: "sameWorkspaceAdmissionAcceptance"
                )
                guard switchResult.didSwitch else {
                    throw AdmissionTestError.fixtureSetup(
                        switchResult.message ?? "durable workspace did not become active"
                    )
                }
                try await completeDurableAdmissionWindowSetup(window)
                let canonicalSnapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
                let canonical = try XCTUnwrap(canonicalSnapshot)
                guard canonical.health == .writable else {
                    throw AdmissionTestError.fixtureSetup("canonical workspace was not writable")
                }
                return DurableAgentAdmissionFixture(
                    authorityRoot: authorityRoot,
                    storageOverride: storageOverride,
                    runtime: runtime,
                    window: window,
                    workspaceID: workspace.id,
                    workspaceFileURL: workspaceFileURL
                )
            } catch {
                await window.agentModeViewModel.test_retireAndCancelFixture()
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
                _ = await runtime.shutdown()
                storageOverride.restore()
                throw error
            }
        }

        func makeFreshRuntime(generation: UInt64) -> MCPDomainRuntime {
            MCPDomainRuntime(
                configuration: .init(
                    mode: .app,
                    profileIdentifier: "same-workspace-admission",
                    storageDirectory: authorityRoot,
                    eventDirectory: authorityRoot.appendingPathComponent("events-restart", isDirectory: true),
                    temporaryDirectory: authorityRoot.appendingPathComponent("tmp-restart", isDirectory: true),
                    externalReloadInterval: nil
                ),
                runtimeID: UUID(),
                lifecycleGeneration: generation
            )
        }

        func makePeerWindow() async throws -> WindowState {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let peer = WindowState(domainRuntime: runtime)
            peer.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                print("WORKSPACE_SAVE_CONFLICT \(fields.sorted { $0.key < $1.key })")
            }
            WindowStatesManager.shared.registerWindowState(peer)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            peerWindows.append(peer)
            await peer.workspaceManager.awaitInitialized()

            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while peer.workspaceManager.workspace(withID: workspaceID) == nil {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut("peer window workspace projection")
                }
                await Task.yield()
            }
            let workspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: workspaceID))
            let switchResult = await peer.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "sameWorkspacePeerAdmissionAcceptance"
            )
            guard switchResult.didSwitch else {
                throw AdmissionTestError.fixtureSetup(
                    switchResult.message ?? "peer durable workspace did not become active"
                )
            }
            try await completeDurableAdmissionWindowSetup(peer)
            return peer
        }

        func withFreshRuntime<T>(
            generation: UInt64,
            operation: (MCPDomainRuntime) async throws -> T
        ) async throws -> T {
            let restarted = makeFreshRuntime(generation: generation)
            do {
                try await restarted.start()
                let result = try await operation(restarted)
                _ = await restarted.shutdown()
                return result
            } catch {
                _ = await restarted.shutdown()
                throw error
            }
        }

        func closeWindowAndRuntime() async {
            guard !isClosed else { return }
            isClosed = true
            for peer in peerWindows.reversed() {
                await peer.agentModeViewModel.test_retireAndCancelFixture()
                peer.beginClose()
                await peer.tearDown()
                WindowStatesManager.shared.unregisterWindowState(peer)
            }
            peerWindows.removeAll()
            await window.agentModeViewModel.test_retireAndCancelFixture()
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            _ = await runtime.shutdown()
        }

        func cleanup() async {
            guard !isCleanedUp else { return }
            isCleanedUp = true
            await closeWindowAndRuntime()
            storageOverride.restore()
        }
    }

    private final class AdmissionWorkspaceStorageOverride {
        private let defaults: UserDefaults
        private let priorStoragePath: String?
        private let cleanupRoot: URL
        private var isRestored = false

        init(authorityRoot: URL, defaults: UserDefaults = .standard) {
            self.defaults = defaults
            priorStoragePath = defaults.string(forKey: "GlobalCustomStorageURL")
            cleanupRoot = authorityRoot.deletingLastPathComponent()
            defaults.set(
                authorityRoot.appendingPathComponent("Workspaces", isDirectory: true).path,
                forKey: "GlobalCustomStorageURL"
            )
        }

        func restore() {
            guard !isRestored else { return }
            isRestored = true
            if let priorStoragePath {
                defaults.set(priorStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                defaults.removeObject(forKey: "GlobalCustomStorageURL")
            }
            try? FileManager.default.removeItem(at: cleanupRoot)
        }

        deinit {
            restore()
        }
    }

    private struct AdmissionIdentityPair: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    private extension [ComposeTabState] {
        func containsIdentity(_ pair: AdmissionIdentityPair) -> Bool {
            contains { tab in
                tab.id == pair.tabID && tab.activeAgentSessionID == pair.sessionID
            }
        }
    }

    private final class AdmissionLifecycleEventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [AgentSessionLifecycleAuthority.Event] = []

        func record(_ event: AgentSessionLifecycleAuthority.Event) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [AgentSessionLifecycleAuthority.Event] {
            lock.withLock { events }
        }
    }

    private final class ProvisionalAdmissionIdentityRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var captured: AdmissionIdentityPair?

        func record(_ pair: AdmissionIdentityPair) {
            lock.withLock {
                if captured == nil {
                    captured = pair
                }
            }
        }

        func value() -> AdmissionIdentityPair? {
            lock.withLock { captured }
        }
    }

    private actor AdmissionProviderRecorder {
        struct Observation {
            let tabID: UUID
            let sessionID: UUID
            let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity?
        }

        private let expectedCount: Int
        private let blockProviders: Bool
        private var values: [Observation] = []
        private var counts: [AdmissionIdentityPair: Int] = [:]
        private var isReleased = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        init(expectedCount: Int, blockProviders: Bool = true) {
            self.expectedCount = expectedCount
            self.blockProviders = blockProviders
        }

        func recordAndWait(_ observation: Observation) async throws {
            let pair = AdmissionIdentityPair(tabID: observation.tabID, sessionID: observation.sessionID)
            counts[pair, default: 0] += 1
            guard counts[pair] == 1 else {
                throw AdmissionTestError.duplicateProviderDispatch(pair)
            }
            guard values.count < expectedCount else {
                throw AdmissionTestError.excessProviderDispatch(expectedCount)
            }
            values.append(observation)
            guard blockProviders, !isReleased else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func count() -> Int {
            values.count
        }

        func observations() -> [Observation] {
            values
        }

        func attemptCounts() -> [AdmissionIdentityPair: Int] {
            counts
        }

        func releaseAll() {
            isReleased = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private actor AdmissionSaveGate {
        private var didEnter = false
        private var isOpen = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterFirstAndWait() async {
            guard !didEnter else { return }
            didEnter = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func hasEntered() -> Bool {
            didEnter
        }

        func open() {
            isOpen = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private enum AdmissionTestError: Error {
        case expected
        case queuePhaseSentinel(UUID)
        case timedOut(String)
        case fixtureSetup(String)
        case duplicateProviderDispatch(AdmissionIdentityPair)
        case excessProviderDispatch(Int)
    }

    private actor AdmissionStartTaskTerminationProbe {
        private var count = 0

        func recordTermination() {
            count += 1
        }

        func terminationCount() -> Int {
            count
        }
    }

    private actor AdmissionOrderRecorder {
        private var recorded: [UUID] = []

        func append(_ id: UUID) {
            recorded.append(id)
        }

        func values() -> [UUID] {
            recorded
        }
    }

    private actor AdmissionHandoffGate {
        private var entered = false
        private var isOpen = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            entered = true
            let pendingEntryWaiters = entryWaiters
            entryWaiters.removeAll()
            pendingEntryWaiters.forEach { $0.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }

        func hasEntered() -> Bool {
            entered
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pendingReleaseWaiters = releaseWaiters
            releaseWaiters.removeAll()
            pendingReleaseWaiters.forEach { $0.resume() }
        }
    }

    private actor AdmissionTestSuiteGate {
        static let shared = AdmissionTestSuiteGate()

        private var isHeld = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            guard isHeld else {
                isHeld = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            guard !waiters.isEmpty else {
                isHeld = false
                return
            }
            waiters.removeFirst().resume()
        }
    }
#endif

@MainActor
final class WorkspaceAgentAdmissionTimingTests: XCTestCase {
    func testFortyFourSecondStallIsAttributedToEachExclusivePhase() throws {
        for slowPhase in WorkspaceAgentAdmissionTiming.Phase.allCases {
            var now = Duration.zero
            var reports: [WorkspaceAgentAdmissionTiming.Report] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: { reports.append($0) })
            let workspaceID = UUID()
            let admissionID = UUID()
            timing.configure(workspaceID: workspaceID, admissionID: admissionID, kind: .freshTab)
            now += slowPhase == .queueWait ? .seconds(44) : .seconds(1)
            timing.acquired()
            timing.begin(.refresh)
            now += slowPhase == .refresh ? .seconds(44) : .seconds(1)
            timing.begin(.catalogRefresh)
            now += slowPhase == .catalogRefresh ? .seconds(44) : .seconds(1)
            timing.end()
            // Baseline adoption can refresh again, with save work nested inside that refresh.
            timing.begin(.refresh)
            timing.begin(.save)
            now += slowPhase == .save ? .seconds(44) : .seconds(1)
            timing.end()
            timing.end()
            timing.end()
            now += slowPhase == .other ? .seconds(44) : .seconds(1)
            timing.recordSaveAttempt()
            timing.recordSaveAttempt()
            timing.finish(outcome: .committed)

            let report = try XCTUnwrap(reports.first)
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(report.slowestPhase, slowPhase)
            XCTAssertEqual(report.milliseconds[slowPhase.rawValue], 44000)
            XCTAssertEqual(report.totalMilliseconds, 48000)
            XCTAssertEqual(report.holdMilliseconds, slowPhase == .queueWait ? 4000 : 47000)
            XCTAssertEqual(report.counts, [1, 1, 1, 1, 1])
            XCTAssertEqual(report.saveAttempts, 2)
            XCTAssertEqual(report.context.workspaceKey, WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))
            XCTAssertEqual(report.context.correlationKey, WorkspaceAgentAdmissionCoordinator.redactedID(admissionID))
            XCTAssertFalse(report.logMessage.contains(workspaceID.uuidString))
            XCTAssertFalse(report.logMessage.contains(admissionID.uuidString))
            XCTAssertTrue(report.logMessage.contains("slowest=\(slowPhase.name)"))
        }
    }

    func testThresholdBoundaryAndRepeatedFinishEmitAtMostOneReport() {
        for elapsed in [Duration.milliseconds(4999), .seconds(5)] {
            var now = Duration.zero
            var messages: [String] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: { messages.append($0.logMessage) })
            let workspaceID = UUID()
            let admissionID = UUID()
            timing.configure(workspaceID: workspaceID, admissionID: admissionID, kind: .discard)
            now = elapsed
            timing.finish(outcome: .cancelled) // Includes cancellation before acquiring a lease.
            timing.finish(outcome: .threw)
            timing.acquired()
            timing.begin(.save)
            timing.end()
            timing.finish(outcome: .committed)
            if elapsed < .seconds(5) {
                XCTAssertEqual(messages, [])
            } else {
                XCTAssertEqual(messages, [
                    "event=agentAdmission.slow workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID)) correlation=\(WorkspaceAgentAdmissionCoordinator.redactedID(admissionID)) kind=discard outcome=cancelled totalMS=5000.000 holdMS=0.000 slowest=queue_wait saveAttempts=0 queue_waitMS=5000.000 queue_waitCount=1 refreshMS=0.000 refreshCount=0 catalog_refreshMS=0.000 catalog_refreshCount=0 saveMS=0.000 saveCount=0 otherMS=0.000 otherCount=0"
                ])
            }
        }
    }
}
