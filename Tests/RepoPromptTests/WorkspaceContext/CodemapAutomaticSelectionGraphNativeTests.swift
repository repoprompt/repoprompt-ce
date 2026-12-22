import Darwin
import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptPersistence
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

final class CodemapAutomaticSelectionGraphNativeTests: XCTestCase {
    func testEnabledStartupKeepsDiscoveryPresentation() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore(nonGitCodeMapsEnabled: true)
        let gate = TestReleaseFence(name: "enabled root startup")
        await store.setCodemapGraphIndexBuildStartHandlerForTesting { _ in await gate.enterAndWait() }
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            gate.release()
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let entered = await gate.waitUntilEntered(timeout: 10)
        XCTAssertTrue(entered)
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        let snapshot = try XCTUnwrap(status)
        XCTAssertFalse(snapshot.isNonGitCodeMapsPolicyDisabled)
        let presentation = AgentWorkspaceCodemapPresentation.make(snapshot)
        XCTAssertNotEqual(presentation.state, .unavailable)
        XCTAssertTrue(presentation.showsProgress)
        let starting = WorkspaceCodemapRootStatusSnapshot(
            rootEpoch: snapshot.rootEpoch, availability: .notInitialized,
            isGenerationSuspended: false, isNonGitCodeMapsPolicyDisabled: false,
            coverage: snapshot.coverage, graphRevision: snapshot.graphRevision,
            appliedGeneration: snapshot.appliedGeneration, observedGeneration: snapshot.observedGeneration,
            updatesPending: snapshot.updatesPending, reconciliationAttempt: snapshot.reconciliationAttempt,
            reconciliationDeadlineUptimeNanoseconds: snapshot.reconciliationDeadlineUptimeNanoseconds,
            commitCadence: snapshot.commitCadence, diagnostics: snapshot.diagnostics,
            unavailableReason: nil, graphIndexBudget: nil
        )
        XCTAssertEqual(AgentWorkspaceCodemapPresentation.make(starting).statusText, "Preparing…")
        XCTAssertEqual(AgentWorkspaceCodemapPresentation.make(nil).statusText, "Preparing…")
        gate.release()
    }

    func testPolicyChangesPublishWhilePausedWithoutIndexWork() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore(nonGitCodeMapsEnabled: false)
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        let updates = CodemapLockedValues<WorkspaceCodemapRootStatusUpdate>()
        let stream = await store.codemapRootStatusUpdates()
        let observer = Task { for await update in stream {
            updates.append(update)
        } }
        addTeardownBlock {
            observer.cancel()
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        _ = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: true)
        await store.setNonGitCodeMapsEnabled(true)
        try await AsyncTestWait.waitUntil("enabled policy delivered while paused", timeout: 10) {
            updates.values.last?.roots.contains { $0.rootEpoch.rootID == loaded.id && !$0.isNonGitCodeMapsPolicyDisabled && $0.isGenerationSuspended } == true
        }
        let revision = updates.values.last?.revision ?? 0
        await store.setNonGitCodeMapsEnabled(false)
        try await AsyncTestWait.waitUntil("disabled policy delivered while paused", timeout: 10) {
            guard let latest = updates.values.last, latest.revision > revision else { return false }
            return latest.roots.contains { $0.rootEpoch.rootID == loaded.id && $0.isNonGitCodeMapsPolicyDisabled && $0.isGenerationSuspended }
        }
        let engine = try fixture.runtime().bindingEngine()
        let accounting = await engine.accounting()
        XCTAssertTrue(accounting.graphIndexRoots.isEmpty)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)
    }

    func testEmptyPlainRootWithNonGitDisabledDoesNotAdvertiseActivePreparation() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore(nonGitCodeMapsEnabled: false)
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let epochs = await store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[loaded.id])
        let phase = await store.codemapGraphIndexBuildLaunchPhaseForTesting(rootEpoch: rootEpoch)
        let engine = try fixture.runtime().bindingEngine()
        let accounting = await engine.accounting()
        XCTAssertNil(phase)
        XCTAssertTrue(accounting.graphIndexRoots.isEmpty)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)
        XCTAssertTrue(fixture.codeMapGitProcessAttempts.values.isEmpty)
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        let snapshot = try XCTUnwrap(status)
        XCTAssertTrue(snapshot.isNonGitCodeMapsPolicyDisabled)
        XCTAssertEqual(snapshot.availability, .notInitialized)
        XCTAssertNil(snapshot.unavailableReason)
        let presentation = AgentWorkspaceCodemapPresentation.make(snapshot)
        XCTAssertEqual(presentation.statusText, "Unavailable")
        XCTAssertFalse(presentation.canToggle)
        let summary = AgentWorkspaceCodemapSummary.make([presentation])
        XCTAssertFalse(
            presentation.showsProgress || summary.showsIndeterminateProgress,
            "No work was admitted, but root=\(presentation.statusText), active=\(presentation.isActivelyMapping), summary=\(summary.preSealProgressText)"
        )
    }

    func testEmptyPlainRootWithNonGitEnabledCompletesAndIndexesLaterFile() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        let completed = try await waitForGraphCompletion(engine: engine, rootID: loaded.id, timeout: .seconds(30))
        XCTAssertEqual(completed.progress.counts.processedCandidateCount, 0)
        XCTAssertNotNil(completed.progress.catalogCompletion)
        let empty = try await requireReadySnapshot(engine: engine, rootEpoch: completed.rootEpoch)
        XCTAssertTrue(empty.snapshot.coverage.isComplete)
        XCTAssertEqual(empty.snapshot.coverage.supportedCount, 0)
        XCTAssertTrue(empty.snapshot.nodesByFileID.isEmpty)
        try await AsyncTestWait.waitUntil("empty filesystem graph status is ready", timeout: 10) {
            await store.codemapRootStatusSnapshot(rootID: loaded.id)?.availability == .ready
        }
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        let presentation = AgentWorkspaceCodemapPresentation.make(status)
        XCTAssertEqual(presentation.statusText, "Mapped")
        XCTAssertFalse(presentation.showsProgress)
        XCTAssertFalse(AgentWorkspaceCodemapSummary.make([presentation]).showsIndeterminateProgress)

        try workspace.write("export interface LaterType { id: string }\n", to: "Later.ts")
        await store.replayObservedFileSystemDeltas(rootID: loaded.id, deltas: [.fileAdded("Later.ts")])
        let files = await store.files(inRoot: loaded.id)
        let file = try XCTUnwrap(files.first { $0.standardizedRelativePath == "Later.ts" })
        let updated = try await waitForReadySnapshot(
            engine: engine, rootEpoch: completed.rootEpoch, "later file contributes definitions"
        ) { snapshot in
            snapshot.snapshot.coverage.isComplete && Self.definitions(in: snapshot, fileID: file.id) == ["LaterType"]
        }
        XCTAssertEqual(definitions(in: updated, fileID: file.id), ["LaterType"])
        XCTAssertTrue(fixture.codeMapGitProcessAttempts.values.isEmpty)
    }

    func testEmptyUnbornGitRootCompletesWithoutNonGitOptIn() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = repository.sandbox.appendingPathComponent("root", isDirectory: true)
        try repository.runGit(
            ["-c", "init.defaultBranch=main", "init", "--quiet", rootURL.path], at: repository.sandbox
        )
        XCTAssertThrowsError(try repository.runGit(["rev-parse", "--verify", "HEAD"], at: rootURL))
        let fixture = try CodemapStoreFixture(name: #function)
        let store = fixture.makeProductionStore(nonGitCodeMapsEnabled: false)
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        let files = await store.files(inRoot: loaded.id)
        XCTAssertTrue(files.isEmpty)
        let engine = try fixture.runtime().bindingEngine()
        let completed = try await waitForGraphCompletion(engine: engine, rootID: loaded.id, timeout: .seconds(30))
        XCTAssertEqual(completed.progress.counts.processedCandidateCount, 0)
        XCTAssertNotNil(completed.progress.catalogCompletion)
        let empty = try await requireReadySnapshot(engine: engine, rootEpoch: completed.rootEpoch)
        XCTAssertTrue(empty.snapshot.coverage.isComplete)
        XCTAssertEqual(empty.snapshot.coverage.supportedCount, 0)
        XCTAssertTrue(empty.snapshot.nodesByFileID.isEmpty)
        try await AsyncTestWait.waitUntil("empty unborn Git graph status is ready", timeout: 10) {
            await store.codemapRootStatusSnapshot(rootID: loaded.id)?.availability == .ready
        }
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        let presentation = AgentWorkspaceCodemapPresentation.make(status)
        XCTAssertEqual(presentation.statusText, "Mapped")
        XCTAssertFalse(presentation.showsProgress)
        XCTAssertFalse(AgentWorkspaceCodemapSummary.make([presentation]).showsIndeterminateProgress)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)
    }

    func testEmptyPlainRootPauseEnableAndReloadWorkarounds() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let defaults = try XCTUnwrap(EmptyRootPauseDefaults(suiteName: "EmptyRootPause-\(UUID().uuidString)"))
        let store = fixture.makeProductionStore(
            nonGitCodeMapsEnabled: false, pausePolicy: WorkspaceCodemapRootPausePolicy(defaults: defaults)
        )
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        _ = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: true)
        let pausedStatus = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        let paused = AgentWorkspaceCodemapPresentation.make(pausedStatus)
        XCTAssertEqual(paused.statusText, "Paused")
        XCTAssertFalse(paused.showsProgress)
        XCTAssertFalse(AgentWorkspaceCodemapSummary.make([paused]).showsIndeterminateProgress)
        _ = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: false)
        let resumedStatus = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(AgentWorkspaceCodemapPresentation.make(resumedStatus).statusText, "Unavailable")

        await store.unloadRoot(id: loaded.id)
        let reloaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock { await store.unloadRoot(id: reloaded.id) }
        let reloadedStatus = await store.codemapRootStatusSnapshot(rootID: reloaded.id)
        XCTAssertFalse(AgentWorkspaceCodemapPresentation.make(reloadedStatus).showsProgress)
        try workspace.write("export interface EnabledLaterType { id: string }\n", to: "Later.ts")
        await store.replayObservedFileSystemDeltas(rootID: reloaded.id, deltas: [.fileAdded("Later.ts")])
        let addedStatus = await store.codemapRootStatusSnapshot(rootID: reloaded.id)
        XCTAssertEqual(AgentWorkspaceCodemapPresentation.make(addedStatus).statusText, "Unavailable")
        let engine = try fixture.runtime().bindingEngine()
        let beforeEnable = await engine.accounting()
        XCTAssertTrue(beforeEnable.graphIndexRoots.isEmpty)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)

        await store.setNonGitCodeMapsEnabled(true)
        let completed = try await waitForGraphCompletion(engine: engine, rootID: reloaded.id, timeout: .seconds(30))
        let files = await store.files(inRoot: reloaded.id)
        let file = try XCTUnwrap(files.first { $0.standardizedRelativePath == "Later.ts" })
        let snapshot = try await requireReadySnapshot(engine: engine, rootEpoch: completed.rootEpoch)
        XCTAssertEqual(definitions(in: snapshot, fileID: file.id), ["EnabledLaterType"])
        XCTAssertTrue(fixture.codeMapGitProcessAttempts.values.isEmpty)
    }

    func testPausedRootSurvivesReloadAndGlobalOverrideWithoutAdmittingWork() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write("struct Feature {}\n", to: "Feature.swift")
        let suite = "CodemapPauseTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let policy = WorkspaceCodemapRootPausePolicy(defaults: defaults)
        policy.setPaused(true, rootPath: workspace.rootURL.path)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore(pausePolicy: policy)
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        await store.unloadRoot(id: loaded.id)
        // Reconstruct both the policy and store, as on application restart.
        let restoredPolicy = WorkspaceCodemapRootPausePolicy(defaults: defaults)
        let restored = fixture.makeProductionStore(pausePolicy: restoredPolicy)
        let reloaded = try await restored.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await restored.unloadRoot(id: reloaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        XCTAssertNotEqual(loaded.id, reloaded.id)
        let status = await restored.codemapRootStatusSnapshot(rootID: reloaded.id)
        XCTAssertEqual(status?.isGenerationSuspended, true)
        XCTAssertFalse(AgentWorkspaceCodemapPresentation.make(status).canRetry)
        XCTAssertTrue(AgentWorkspaceCodemapPresentation.make(status).canToggle)
        let files = await restored.files(inRoot: reloaded.id)
        let result = try await restored.queryCodemapStructureGraphs(
            seedFileIDs: files.map(\.id), direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        XCTAssertEqual(result.status, .unavailable)
        XCTAssertEqual(result.roots.first?.issues.first?.code, "root_paused")
        let dto = await Self.structureDTO(result)
        XCTAssertNil(dto.retry)
        XCTAssertTrue(try Self.formattedStructure(dto).contains("paused"))
        let admission = await restored.prioritizeCodemapGraphIndexNow(rootID: reloaded.id)
        XCTAssertEqual(admission, .unavailable)
        await restored.setCodeMapsGloballyDisabled(true)
        let globallyDisabled = try await restored.queryCodemapStructureGraphs(
            seedFileIDs: files.map(\.id), direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        XCTAssertEqual(globallyDisabled.roots.first?.issues.first?.code, "codemaps_disabled")
        await restored.setCodeMapsGloballyDisabled(false)
        XCTAssertTrue(restoredPolicy.isPaused(rootPath: workspace.rootURL.path))
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)
        _ = await restored.setCodemapGenerationSuspended(rootID: reloaded.id, suspended: false)
        let engine = try fixture.runtime().bindingEngine()
        _ = try await waitForGraphCompletion(engine: engine, rootID: reloaded.id)
        XCTAssertFalse(WorkspaceCodemapRootPausePolicy(defaults: defaults).isPaused(rootPath: workspace.rootURL.path))
    }

    func testPausePreferenceIsKeyedByStandardizedPathAndNotMigratedAcrossPaths() throws {
        let suite = "CodemapPausePathIdentityTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let policy = WorkspaceCodemapRootPausePolicy(defaults: defaults)
        let base = "/rpce-pause-identity-\(UUID().uuidString)"
        let original = base + "/original"
        let moved = base + "/moved"
        let pausedDestination = base + "/paused-destination"

        policy.setPaused(true, rootPath: original)
        policy.setPaused(true, rootPath: pausedDestination)

        // A different spelling of the same path resolves to the same preference.
        XCTAssertTrue(policy.isPaused(rootPath: base + "/./original/"))
        // A renamed/moved directory is a new path with its own (default unpaused) preference.
        XCTAssertFalse(policy.isPaused(rootPath: moved))
        // A destination that was already paused stays paused.
        XCTAssertTrue(policy.isPaused(rootPath: pausedDestination))

        // Changing the new path's preference never touches the retained entries of other paths.
        policy.setPaused(true, rootPath: moved)
        policy.setPaused(false, rootPath: moved)
        let reloaded = WorkspaceCodemapRootPausePolicy(defaults: defaults)
        XCTAssertFalse(reloaded.isPaused(rootPath: moved))
        XCTAssertTrue(reloaded.isPaused(rootPath: original))
        XCTAssertTrue(reloaded.isPaused(rootPath: pausedDestination))

        // Resume on the original path clears only its own entry.
        policy.setPaused(false, rootPath: original)
        XCTAssertFalse(policy.isPaused(rootPath: original))
        XCTAssertTrue(policy.isPaused(rootPath: pausedDestination))
    }

    func testUnsupportedSeedsAreNonRetryableAndDoNotHideSupportedResults() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write("struct Feature {}\n", to: "Feature.swift")
        try workspace.write("# Documentation\n", to: "README.md")
        try workspace.write("a\tb\n", to: "data.tsv")
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let files = await store.files(inRoot: loaded.id)
        let unsupported = files.filter { $0.standardizedRelativePath != "Feature.swift" }
        let pending = try await store.queryCodemapStructureGraphs(
            seedFileIDs: unsupported.map(\.id), direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        XCTAssertEqual(pending.status, .unavailable)
        XCTAssertEqual(pending.issues.count, 2)
        XCTAssertTrue(pending.roots.isEmpty)
        XCTAssertTrue(pending.issues.allSatisfy { $0.code == "unsupported_file_type" && !$0.retryable })
        let unsupportedDTO = await Self.structureDTO(pending)
        XCTAssertNil(unsupportedDTO.retry)
        let engine = try fixture.runtime().bindingEngine()
        _ = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        let mixed = try await store.queryCodemapStructureGraphs(
            seedFileIDs: files.map(\.id), direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        XCTAssertEqual(mixed.status, .partial)
        XCTAssertEqual(mixed.roots.flatMap(\.nodes).count, 1)
        XCTAssertEqual(mixed.issues.count, 2)
        let dto = await Self.structureDTO(mixed)
        XCTAssertNil(dto.retry)
        XCTAssertTrue(try Self.formattedStructure(dto).contains("does not support Code Maps"))
    }

    func testGraphRetriesExhaustWithoutCheckpointAndRoutineSchedulingDoesNotRestart() async throws {
        for failAfterPageAcceptance in [false, true] {
            let workspace = try PlainWorkspaceFixture(name: #function)
            try workspace.write("struct Feature {}\n", to: "Feature.swift")
            let recover = CodemapLockedValues<Bool>()
            let events = CodemapLockedValues<WorkspaceCodemapBindingEngineHookEvent>()
            let fixture = try CodemapStoreFixture(
                name: #function,
                enginePolicy: .init(
                    graphIndexRetryInitialMilliseconds: 1,
                    graphIndexRetryMaximumMilliseconds: 1,
                    graphIndexRetryJitterPercent: 0,
                    maximumGraphIndexConsecutiveRetryCount: 2
                ),
                engineHooks: .init(event: { events.append($0) }),
                catalogTransform: { client in
                    WorkspaceCodemapBindingCatalogClient(
                        client.resolveManifestBinding,
                        readGraphIndexCatalogPage: { request in
                            if !failAfterPageAcceptance, recover.values.last != true {
                                return .unavailable(.catalogUnavailable)
                            }
                            return await client.readGraphIndexCatalogPage(request)
                        },
                        revalidateGraphIndexCatalogToken: { epoch, token in
                            if failAfterPageAcceptance, recover.values.last != true {
                                return .unavailable(.catalogUnavailable)
                            }
                            return await client.revalidateGraphIndexCatalogToken(epoch, token)
                        },
                        publishMarkerReadiness: client.publishMarkerReadiness,
                        reportRootAuthorityInvalidated: client.reportRootAuthorityInvalidated
                    )
                },
                forbidCodeMapGitProcesses: true
            )
            let store = fixture.makeProductionStore()
            let loaded = try await store.loadRoot(path: workspace.rootURL.path)
            addTeardownBlock {
                await store.unloadRoot(id: loaded.id)
                await fixture.shutdown()
                workspace.cleanup()
            }
            let engine = try fixture.runtime().bindingEngine()
            try await AsyncTestWait.waitUntil("graph retry terminal reaches store", timeout: 30) {
                await store.codemapRootStatusSnapshot(rootID: loaded.id)?.unavailableReason == .retryExhausted
            }
            let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
            XCTAssertTrue(AgentWorkspaceCodemapPresentation.make(status).canRetry)
            XCTAssertTrue(AgentWorkspaceCodemapPresentation.make(status).canToggle)
            XCTAssertEqual(AgentWorkspaceCodemapPresentation.make(status).statusText, "Retry scheduled")
            XCTAssertFalse(AgentWorkspaceCodemapPresentation.make(status).isActivelyMapping)
            let accounting = await engine.accounting()
            let root = try XCTUnwrap(accounting.graphIndexRoots.first)
            XCTAssertEqual(root.phase, .retryExhausted)
            XCTAssertEqual(root.retryAttempt, 2)
            XCTAssertNil(root.progress.catalogCompletion)
            XCTAssertEqual(events.values.count(where: { $0.kind == .graphIndexRetry && $0.graphIndexPhase == .suspendedBusy }), 2)
            let files = await store.files(inRoot: loaded.id)
            let result = try await store.queryCodemapStructureGraphs(
                seedFileIDs: files.map(\.id), direction: nil, maximumDepth: 1,
                budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
            )
            let dto = await Self.structureDTO(result)
            XCTAssertEqual(dto.roots.first?.index.reason, "graph_retry_exhausted")
            XCTAssertEqual(status?.graphIndexFailure?.cause, .catalogUnavailable)
            XCTAssertEqual(dto.roots.first?.index.cause, "catalog_unavailable")
            XCTAssertTrue(try Self.formattedStructure(dto).contains("the root's file list was unavailable"))
            XCTAssertNil(dto.retry)
            recover.append(true)
            _ = await engine.scheduleGraphIndex(rootEpoch: root.rootEpoch)
            let stillStopped = await engine.accounting().graphIndexRoots.first
            XCTAssertEqual(stillStopped?.phase, .retryExhausted)
            _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
            _ = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
            try await AsyncTestWait.waitUntil("explicit retry clears terminal status", timeout: 30) {
                await store.codemapRootStatusSnapshot(rootID: loaded.id)?.unavailableReason == nil
            }
        }
    }

    func testSuccessfulPageCheckpointsResetConsecutiveRetryBudget() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write("struct First {}\n", to: "A.swift")
        try workspace.write("struct Second {}\n", to: "B.swift")
        let reads = CodemapLockedValues<Bool>()
        let events = CodemapLockedValues<WorkspaceCodemapBindingEngineHookEvent>()
        let fixture = try CodemapStoreFixture(
            name: #function,
            enginePolicy: .init(
                maximumGraphIndexCatalogPageEntryCount: 1,
                maximumGraphIndexBatchCandidateCount: 1,
                graphIndexRetryInitialMilliseconds: 1,
                graphIndexRetryMaximumMilliseconds: 1,
                graphIndexRetryJitterPercent: 0,
                maximumGraphIndexConsecutiveRetryCount: 2
            ),
            engineHooks: .init(event: { events.append($0) }),
            catalogTransform: { client in
                WorkspaceCodemapBindingCatalogClient(
                    client.resolveManifestBinding,
                    readGraphIndexCatalogPage: { request in
                        reads.append(true)
                        if reads.values.count % 3 != 0 { return .unavailable(.catalogUnavailable) }
                        return await client.readGraphIndexCatalogPage(request)
                    },
                    revalidateGraphIndexCatalogToken: client.revalidateGraphIndexCatalogToken,
                    publishMarkerReadiness: client.publishMarkerReadiness,
                    reportRootAuthorityInvalidated: client.reportRootAuthorityInvalidated
                )
            },
            forbidCodeMapGitProcesses: true
        )
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        let completed = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        XCTAssertEqual(completed.retryAttempt, 0)
        XCTAssertGreaterThan(events.values.count(where: { $0.kind == .graphIndexRetry }), 2)
        XCTAssertEqual(completed.progress.counts.processedCandidateCount, 2)
    }

    func testBudgetLimitedGraphProjectsAsTerminalWithoutRetry() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = try repository.makeRepository(
            named: "root", files: ["Sources/Feature.swift": "struct Feature {}\n"]
        )
        let fixture = try CodemapStoreFixture(
            name: #function,
            enginePolicy: WorkspaceCodemapBindingEnginePolicy(
                maximumRetainedSourceByteCountPerRoot: 1
            )
        )
        let store = fixture.makeStore()
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        let epochs = await store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[loaded.id])
        _ = try await waitForBudgetStop(engine: engine, rootEpoch: rootEpoch)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty, "Budget projection must not depend on parsing latency")
        // Observe the public subscription, not just an engine diagnostic. Terminal work must
        // take precedence over honest incomplete coverage, and must not offer an ineffective retry.
        try await AsyncTestWait.waitUntil("budget terminal reaches public status", timeout: 30) {
            await store.currentCodemapRootStatusUpdate().roots.first?.availability == .unavailable
        }
        let update = await store.currentCodemapRootStatusUpdate()
        let snapshot = try XCTUnwrap(update.roots.first)
        XCTAssertEqual(snapshot.unavailableReason, .budgetLimited)
        XCTAssertNotEqual(snapshot.coverage?.isComplete, true)
        let budget = try XCTUnwrap(snapshot.graphIndexBudget)
        XCTAssertEqual(budget.dimension, .retainedSourceBytes)
        XCTAssertEqual(budget.limit, 1)
        XCTAssertGreaterThan(budget.attempted, budget.limit)
        let stream = await engine.graphIndexExecutionUpdates(rootEpoch: rootEpoch)
        var iterator = stream.makeAsyncIterator()
        let replayed = await iterator.next()
        XCTAssertEqual(replayed?.state, .budgetLimited(budget))
        let retry = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        XCTAssertEqual(retry, .unavailable)
        let presentation = AgentWorkspaceCodemapPresentation.make(snapshot)
        XCTAssertFalse(presentation.isActivelyMapping)
        XCTAssertFalse(presentation.showsProgress)
        XCTAssertFalse(presentation.canRetry)
        XCTAssertEqual(presentation.statusText, "Indexing limit reached")
        XCTAssertEqual(presentation.tooltip, budget.terminalMessage)

        let files = await store.files(inRoot: loaded.id)
        let file = try XCTUnwrap(files.first)
        let result = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [file.id],
            direction: nil,
            maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget,
            rootScope: .allLoaded
        )
        XCTAssertEqual(result.status, .unavailable)
        let issue = try XCTUnwrap(result.roots.first?.issues.first { $0.code == "graph_budget_exhausted" })
        XCTAssertFalse(issue.retryable)
        XCTAssertNil(issue.retryAfterMilliseconds)
        XCTAssertEqual(issue.attempted, Int(clamping: budget.attempted))
        XCTAssertEqual(issue.limit, 1)
        XCTAssertFalse(result.roots.flatMap(\.issues).contains { $0.code == "graph_indexing" || $0.code == "seed_pending" })
        let dto = await Self.structureDTO(result)
        XCTAssertEqual(dto.roots.first?.index.state, .stopped)
        XCTAssertEqual(dto.roots.first?.index.reason, "graph_budget_exhausted")
        XCTAssertNil(dto.retry)

        // Exercise the existing store projection seam independently of worker-recovery policy.
        let workerStateAccepted = await store.debugSetCodemapGraphIndexExecutionStateForTesting(rootID: loaded.id, state: .exhausted)
        XCTAssertTrue(workerStateAccepted)
        let workerStatus = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(workerStatus?.unavailableReason, .workerRecoveryExhausted)
        XCTAssertTrue(AgentWorkspaceCodemapPresentation.make(workerStatus).canRetry)
        let workerResult = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [file.id], direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        let workerDTO = await Self.structureDTO(workerResult)
        XCTAssertEqual(workerDTO.roots.first?.index.state, .stopped)
        XCTAssertEqual(workerDTO.roots.first?.index.reason, "graph_worker_recovery_exhausted")
        XCTAssertNil(workerDTO.retry)
        _ = await store.debugSetCodemapGraphIndexExecutionStateForTesting(rootID: loaded.id, state: .budgetLimited(budget))

        // A genuinely new catalog generation can rebuild. The stopped generation must not
        // remain sticky after the only supported candidate is removed.
        try FileManager.default.removeItem(at: rootURL.appendingPathComponent("Sources/Feature.swift"))
        await store.replayObservedFileSystemDeltas(rootID: loaded.id, deltas: [.fileRemoved("Sources/Feature.swift")])
        _ = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: true)
        _ = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: false)
        _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        try await AsyncTestWait.waitUntil("explicit rebuild clears terminal execution", timeout: 120) {
            await store.codemapRootStatusSnapshot(rootID: loaded.id)?.availability == .ready
        }
        let rebuilt = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertNil(rebuilt?.unavailableReason)
        XCTAssertNil(rebuilt?.graphIndexBudget)
    }

    private func waitForBudgetStop(
        engine: WorkspaceCodemapBindingEngine,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async throws -> WorkspaceCodemapGraphIndexBudget {
        let stopped = expectation(description: "terminal execution budget notification")
        let budgets = CodemapLockedValues<WorkspaceCodemapGraphIndexBudget>()
        let observer = Task {
            let stream = await engine.graphIndexExecutionUpdates(rootEpoch: rootEpoch)
            for await report in stream {
                if case let .budgetLimited(budget) = report.state {
                    budgets.append(budget)
                    stopped.fulfill()
                    return
                }
            }
        }
        defer { observer.cancel() }
        await fulfillment(of: [stopped], timeout: 120)
        guard let budget = budgets.values.last else {
            let accounting = await engine.accounting()
            XCTFail("Missing terminal budget; graph roots: \(accounting.graphIndexRoots)")
            throw GraphWaitError.timedOut
        }
        return budget
    }

    @MainActor
    private static func structureDTO(
        _ aggregate: WorkspaceCodemapStructureAggregateResult,
        revalidation: [WorkspaceCodemapRootEpoch: WorkspaceCodemapStructureGraphRevalidationResult] = [:]
    ) -> ToolResultDTOs.CodeStructureReplyDTO {
        MCPCodeStructureRead.codeStructureReplyDTO(
            aggregate: aggregate,
            presentation: nil,
            revalidation: revalidation,
            includesSignatures: false,
            budget: graphOnlyStructureBudget,
            size: .medium,
            worktreeScope: nil
        )
    }

    func testBudgetStopPreservesFirstCommittedBatchInMCP() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write("export interface SmallType { id: string }\n", to: "src/A.ts")
        // Names alone exceed the graph budget, without thousands of parser captures.
        let largeSource = (0 ..< 12).map {
            "export interface LargeType\($0)_\(String(repeating: "B", count: 512)) { id: string }"
        }.joined(separator: "\n")
        try workspace.write(largeSource, to: "src/B.ts")
        let fixture = try CodemapStoreFixture(
            name: #function,
            enginePolicy: WorkspaceCodemapBindingEnginePolicy(
                maximumGraphIndexBatchCandidateCount: 1,
                maximumRetainedGraphIndexByteCountPerRoot: 4096
            ),
            forbidCodeMapGitProcesses: true
        )
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        let epochs = await store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[loaded.id])
        let stoppedBudget = try await waitForBudgetStop(engine: engine, rootEpoch: rootEpoch)
        XCTAssertEqual(stoppedBudget.limit, 4096)
        try await AsyncTestWait.waitUntil("public partial graph is terminal", timeout: 30) {
            await store.codemapRootStatusSnapshot(rootID: loaded.id)?.unavailableReason == .budgetLimited
        }
        let files = await store.files(inRoot: loaded.id)
        let first = try XCTUnwrap(files.first { $0.standardizedRelativePath == "src/A.ts" })
        let aggregate = try await store.queryCodemapStructureGraphs(
            seedFileIDs: files.map(\.id), direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        XCTAssertEqual(aggregate.status, .partial)
        XCTAssertEqual(aggregate.orderedNodeFileIDs, [first.id])
        XCTAssertNotEqual(aggregate.roots.first?.coverage?.isComplete, true)
        XCTAssertEqual(aggregate.roots.first?.executionStop?.reason, .budgetExhausted)
        let dto = await Self.structureDTO(aggregate)
        XCTAssertEqual(dto.status, .partial)
        XCTAssertEqual(dto.roots.first?.index.state, .stopped)
        XCTAssertEqual(dto.roots.first?.index.reason, "graph_budget_exhausted")
        XCTAssertEqual(dto.summary.nodes, 1)
        XCTAssertNil(dto.retry)
        let output = try Self.formattedStructure(dto)
        XCTAssertTrue(output.contains("indexing stopped; committed relationships remain available"))
        XCTAssertFalse(output.contains("a retry may return more relationships"))
    }

    private static func formattedStructure(_ dto: ToolResultDTOs.CodeStructureReplyDTO) throws -> String {
        let data = try JSONEncoder().encode(dto)
        let value = try JSONDecoder().decode(Value.self, from: data)
        return ToolOutputFormatter.formatCodeStructure(value: value).compactMap { content in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined(separator: "\n")
    }

    func testExcludedSeedDoesNotReportAStoppedRoot() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Good {}\n", to: "Good.swift")
        try workspace.write("struct Locked {}\n", to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let store = harness.store
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)
        try await harness.waitForStatus(rootID: loaded.id) {
            $0.availability == .ready && $0.graphIndexExclusions.excludedFileCount == 1
        }
        let files = await store.files(inRoot: loaded.id)
        let locked = try XCTUnwrap(files.first { $0.name == "Locked.swift" })
        let result = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [locked.id], direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        var dto = await Self.structureDTO(result)
        let index = try XCTUnwrap(dto.roots.first?.index)
        XCTAssertEqual(dto.status, .unavailable)
        XCTAssertEqual(index.state, .incomplete)
        XCTAssertNil(index.reason)
        XCTAssertEqual(index.indexed, 1)
        XCTAssertEqual(index.total, 2)
        let text = try Self.formattedStructure(dto)
        XCTAssertTrue(text.contains("1 file could not be indexed: 1 unreadable"), text)
        XCTAssertTrue(text.contains("retry_indexing: true"), text)
        let root = try XCTUnwrap(dto.roots.first?.root)
        dto.indexRetries = [.init(root: root, outcome: "started", retryAfterMilliseconds: nil)]
        let retried = try Self.formattedStructure(dto)
        XCTAssertTrue(retried.contains("retry started"), retried)
        XCTAssertFalse(retried.contains("retry_indexing: true"), retried)
    }

    /// Every file but two is indexed, yet neither the reply nor the sidebar may call that complete.
    @MainActor
    func testExcludedFilesKeepReplyAndSidebarFromLookingFullyIndexed() throws {
        let epoch = WorkspaceCodemapRootEpoch(rootID: UUID(), rootLifetimeID: UUID())
        let token = WorkspaceCodemapGraphIndexCatalogToken(
            rootEpoch: epoch, topologyGeneration: 1, appliedIndexGeneration: 1,
            catalogGeneration: 1, ingressGeneration: 1, graphIndexInvalidationGeneration: 1
        )
        let coverage = try WorkspaceCodemapGraphCatalogCoverage.validated(
            rootEpoch: epoch, catalogWatermark: token, enumerationState: .complete, isCatalogSealed: true,
            supportedCount: 10, classifiedCount: 10, pendingCount: 0, contributedCount: 8, emptyCount: 0,
            terminalArtifactCount: 0, terminalExcludedCount: 2
        ).get()
        let exclusions = [
            WorkspaceCodemapGraphIndexExclusion(fault: .missing, count: 1),
            WorkspaceCodemapGraphIndexExclusion(fault: .unreadable, count: 1)
        ]
        let root = WorkspaceCodemapStructureRootResult(
            rootEpoch: epoch, rootDisplayName: "root", status: .partial, coverage: coverage,
            updatesPending: false, seeds: [],
            nodes: [.init(fileID: UUID(), path: "root/A.swift", depth: 0, isSeed: true, reachedBy: [])],
            edges: [], unresolved: [], truncation: nil,
            issues: [.init(
                code: "files_excluded", phase: "graph_index", path: nil, retryable: false,
                retryAfterMilliseconds: nil, attempted: 2, limit: nil, message: "\(exclusions.summary)."
            )],
            receipt: nil, exclusions: exclusions
        )
        var dto = Self.structureDTO(.init(status: .partial, roots: [root], issues: []))
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(dto), encoding: .utf8))
        XCTAssertFalse(encoded.contains("index_retries"), "Only a retry request may add this key")
        XCTAssertFalse(try Self.formattedStructure(dto).contains("Index retry"))
        dto.indexRetries = [.init(root: "root", outcome: "rate_limited", retryAfterMilliseconds: 41500)]
        XCTAssertTrue(try Self.formattedStructure(dto).contains("`root`: not retried; already retried recently, try again in 42 s"))
        let index = try XCTUnwrap(dto.roots.first?.index)
        XCTAssertEqual(index.state, .incomplete)
        XCTAssertEqual(index.indexed, 8)
        XCTAssertEqual(index.total, 10)
        XCTAssertEqual(index.excluded, [
            .init(reason: "file_missing", count: 1), .init(reason: "file_unreadable", count: 1)
        ])
        let text = try Self.formattedStructure(dto)
        XCTAssertTrue(text.contains("some files could not be indexed"), text)
        XCTAssertTrue(text.contains("2 files could not be indexed: 1 missing from disk, 1 unreadable"), text)
        XCTAssertFalse(text.contains("a retry may return more relationships"), text)

        let presentation = AgentWorkspaceCodemapPresentation(
            state: .ready, isCatalogSealed: true, classifiedCount: 8, supportedCount: 10, pendingCount: 0,
            updatesPending: false, graphRevision: 1, graphIndexExclusions: exclusions
        )
        XCTAssertTrue(presentation.canRetry)
        XCTAssertTrue(presentation.canToggle)
        XCTAssertEqual(presentation.statusText, "Mapped, 2 skipped")
        XCTAssertEqual(presentation.tone, .warning)
        XCTAssertEqual(presentation.percentageText, "80%")
        XCTAssertEqual(
            AgentWorkspaceCodemapSummary.make([presentation]).detailText,
            "Roots mapped • 2 files skipped"
        )
    }

    @MainActor
    func testTerminalMCPDTOAndFormatterPreserveReasonsAndDoNotPromoteSeedsToRetryable() throws {
        let cases: [(WorkspaceCodemapStructureStopReason, UInt64)] = [
            (.budgetExhausted, 2), (.budgetExhausted, .max),
            (.workerRecoveryExhausted, 0), (.retryExhausted, 0)
        ]
        for (reason, attempted) in cases {
            for hasData in [false, true] {
                let epoch = WorkspaceCodemapRootEpoch(rootID: UUID(), rootLifetimeID: UUID())
                let fileID = UUID()
                let budget: WorkspaceCodemapGraphIndexBudget? = reason == .budgetExhausted
                    ? .init(dimension: .retainedSourceBytes, attempted: attempted, limit: attempted == .max ? .max - 1 : 1) : nil
                let message = budget?.terminalMessage ?? "Indexing stopped: \(reason.rawValue). Use Code Map Retry."
                let root = WorkspaceCodemapStructureRootResult(
                    rootEpoch: epoch, rootDisplayName: "root", status: hasData ? .partial : .unavailable,
                    coverage: nil, updatesPending: false,
                    seeds: [.init(fileID: fileID, path: "root/Pending.ts", state: .notIndexed)],
                    nodes: hasData ? [.init(fileID: UUID(), path: "root/Committed.ts", depth: 0, isSeed: true, reachedBy: [])] : [],
                    edges: [], unresolved: [], truncation: nil,
                    issues: [
                        .init(
                            code: "seed_not_indexed",
                            phase: "graph_snapshot",
                            path: "root/Pending.ts",
                            retryable: false,
                            retryAfterMilliseconds: nil,
                            attempted: nil,
                            limit: nil,
                            message: "Seed is not indexed."
                        ),
                        .init(
                            code: reason.rawValue,
                            phase: "graph_index",
                            path: nil,
                            retryable: false,
                            retryAfterMilliseconds: nil,
                            attempted: budget.map { Int(clamping: $0.attempted) },
                            limit: budget.map { Int(clamping: $0.limit) },
                            message: message
                        )
                    ],
                    receipt: nil, executionStop: .init(reason: reason, budget: budget)
                )
                let dto = Self.structureDTO(.init(status: root.status, roots: [root], issues: []))
                XCTAssertEqual(dto.roots.first?.index.state, .stopped, reason.rawValue)
                XCTAssertEqual(dto.roots.first?.index.reason, reason.rawValue)
                XCTAssertEqual(dto.roots.first?.index.attempted, budget.map { Int(clamping: $0.attempted) })
                XCTAssertEqual(dto.roots.first?.index.limit, budget.map { Int(clamping: $0.limit) })
                XCTAssertNil(dto.retry)
                XCTAssertTrue(dto.roots.flatMap(\.issues).allSatisfy { !$0.retryable && $0.retryAfterMilliseconds == nil })
                let encoded = try JSONEncoder().encode(dto)
                let decoded = try JSONDecoder().decode(ToolResultDTOs.CodeStructureReplyDTO.self, from: encoded)
                XCTAssertEqual(decoded.roots.first?.index.state, .stopped)
                XCTAssertEqual(decoded.roots.first?.index.reason, reason.rawValue)
                let formatted = try Self.formattedStructure(decoded)
                XCTAssertTrue(formatted.contains(message.trimmingCharacters(in: CharacterSet(charactersIn: "."))))
                XCTAssertFalse(formatted.contains("a retry may return more relationships"))
                XCTAssertFalse(formatted.contains("Retry shortly"))
                if hasData {
                    XCTAssertTrue(formatted.contains("indexing stopped; committed relationships remain available"))
                    XCTAssertEqual(dto.summary.nodes, 1)
                } else {
                    XCTAssertTrue(formatted.components(separatedBy: "\n")[0].contains("unavailable"))
                    XCTAssertFalse(formatted.components(separatedBy: "\n")[0].contains("Seed is not indexed"))
                }
                // Active incomplete roots still permit polling; only the explicit stop prevents it.
                let active = WorkspaceCodemapStructureRootResult(
                    rootEpoch: epoch, rootDisplayName: "root", status: hasData ? .partial : .pending,
                    coverage: nil, updatesPending: true, seeds: root.seeds, nodes: root.nodes,
                    edges: [], unresolved: [], truncation: nil, issues: [root.issues[0]], receipt: nil
                )
                let activeDTO = Self.structureDTO(.init(status: active.status, roots: [active], issues: []))
                XCTAssertEqual(activeDTO.roots.first?.index.state, .indexing)
                XCTAssertEqual(activeDTO.roots.first?.issues.first?.retryable, true)
                XCTAssertEqual(activeDTO.retry?.retryable, true)
                let invalidated = Self.structureDTO(
                    .init(status: active.status, roots: [active], issues: []),
                    revalidation: [epoch: .invalid(code: "graph_revalidation_failed", message: "Authority changed.")]
                )
                XCTAssertEqual(invalidated.roots.first?.index.state, .stopped)
                XCTAssertEqual(invalidated.roots.first?.index.reason, "graph_revalidation_failed")
                XCTAssertNil(invalidated.roots.first?.updatesPending)
                XCTAssertNil(invalidated.retry)
                if !hasData {
                    let pending = WorkspaceCodemapStructureRootResult(
                        rootEpoch: .init(rootID: UUID(), rootLifetimeID: UUID()), rootDisplayName: "active",
                        status: .pending, coverage: nil, updatesPending: true,
                        seeds: [.init(fileID: UUID(), path: "active/Pending.ts", state: .pending)],
                        nodes: [], edges: [], unresolved: [], truncation: nil,
                        issues: [.init(
                            code: "graph_indexing",
                            phase: "graph_snapshot",
                            path: nil,
                            retryable: true,
                            retryAfterMilliseconds: 100,
                            attempted: nil,
                            limit: nil,
                            message: "Still indexing."
                        )],
                        receipt: nil
                    )
                    let mixed = Self.structureDTO(.init(status: .pending, roots: [root, pending], issues: []))
                    XCTAssertEqual(mixed.status, .pending)
                    XCTAssertEqual(mixed.retry?.retryable, true)
                    let mixedText = try Self.formattedStructure(mixed)
                    XCTAssertTrue(mixedText.contains("Retry shortly for active roots only"))
                    XCTAssertTrue(mixedText.contains("Stopped `root`"))
                    XCTAssertTrue(mixedText.contains(message.trimmingCharacters(in: CharacterSet(charactersIn: "."))))
                }
            }
        }
    }

    func testBudgetStoppedRootsRemainVisibleInSidebarSummary() {
        func presentation(_ state: AgentWorkspaceCodemapPresentation.State, budget: WorkspaceCodemapGraphIndexBudget? = nil) -> AgentWorkspaceCodemapPresentation {
            .init(
                state: state,
                isCatalogSealed: true,
                classifiedCount: 1,
                supportedCount: 2,
                pendingCount: 1,
                updatesPending: false,
                graphRevision: 1,
                graphIndexBudget: budget
            )
        }
        let stopped = presentation(.unavailable, budget: .init(dimension: .retainedSourceBytes, attempted: 2, limit: 1))
        for other in [presentation(.ready), presentation(.indexing), presentation(.paused), presentation(.recoveryExhausted)] {
            let summary = AgentWorkspaceCodemapSummary.make([stopped, other])
            XCTAssertNotEqual(summary.state, .ready)
            XCTAssertEqual(summary.stoppedRootCount, 1)
            XCTAssertTrue(summary.detailText.contains("1 stopped at indexing limit"))
            XCTAssertFalse(summary.detailText.contains("All available roots mapped"))
        }
        XCTAssertTrue(AgentWorkspaceCodemapSummary.make([stopped]).detailText.contains("1 stopped at indexing limit"))
        XCTAssertFalse(stopped.canRetry)
        XCTAssertFalse(stopped.isActivelyMapping)
    }

    func testGlobalDisableGatesManifestPublicationAndCancelsWriterUntilReenabled() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let relativePath = "Sources/Feature.swift"
        let rootURL = try repository.makeRepository(
            named: "root", files: [relativePath: "struct InitialFeature {}\n"]
        )
        let disabled = CodemapLockedValues<Bool>()
        disabled.append(true)
        let publications = CodemapLockedValues<Int>()
        let scans = CodemapLockedValues<Int>()
        let cancelledWrites = CodemapLockedValues<Int>()
        let armReaderRace = CodemapLockedValues<Bool>()
        let pauseReader = CodemapLockedValues<Bool>()
        let pausedWriterIDs = CodemapLockedValues<UUID>()
        let cancelledReaders = CodemapLockedValues<Int>()
        let readerGate = TestReleaseFence(name: "old writer setting read")
        let armStoreFence = CodemapLockedValues<Bool>()
        let cancelledStoreWrites = CodemapLockedValues<Int>()
        let storeFence = TestReleaseFence(name: "store final suspension")
        let beforeWrite = TestReleaseFence(name: "manifest publication admission")
        let fixture = try CodemapStoreFixture(
            name: #function,
            engineHooks: WorkspaceCodemapBindingEngineHooks(
                debugBeforeManifestStoreWrite: { _ in
                    await beforeWrite.enterAndWait()
                    if Task.isCancelled { cancelledWrites.append(1) }
                },
                event: { event in
                    if event.kind == .manifestRevisionQueued, armReaderRace.takeFirst() != nil {
                        pauseReader.append(true)
                    }
                }
            ),
            manifestStoreHooks: {
                struct TestManifestStoreHooks: CodeMapRootManifestStoreHooks {
                    let onBeforePublish: @Sendable () -> Void
                    let onBeforeMaintenanceLock: @Sendable () async -> Void
                    let onScanStarted: @Sendable () -> Void

                    func beforePublish() {
                        onBeforePublish()
                    }

                    func beforeMaintenanceLock() async {
                        await onBeforeMaintenanceLock()
                    }

                    func scanStarted() {
                        onScanStarted()
                    }
                }
                return TestManifestStoreHooks(
                    onBeforePublish: { publications.append(1) },
                    onBeforeMaintenanceLock: {
                        XCTAssertNil(WorkspaceCodemapDebugReadContext.manifestWriterID, "writer read identity must not leak into store publication")
                        if armStoreFence.takeFirst() != nil {
                            // Keep publication suspended after cancellation removes its writer state.
                            // The existing detached-fence pattern makes task return an explicit event.
                            await withTaskCancellationHandler {
                                await Task.detached { await storeFence.enterAndWait() }.value
                            } onCancel: {
                                cancelledStoreWrites.append(1)
                            }
                        }
                    },
                    onScanStarted: { scans.append(1) }
                )
            }(),
            globalCodeMapsDisabled: {
                let value = disabled.values.last ?? false
                if let writerID = WorkspaceCodemapDebugReadContext.manifestWriterID,
                   pauseReader.takeFirst() != nil
                {
                    pausedWriterIDs.append(writerID)
                    // Only the actual writer may consume this pause; submission and store
                    // readers share this closure but are not owned by writer cancellation.
                    // Keep this one old setting read suspended through ON/OFF. The detached
                    // fence is released explicitly; normal pre-write cancellation stays cooperative.
                    await withTaskCancellationHandler {
                        await Task.detached { await readerGate.enterAndWait() }.value
                    } onCancel: {
                        cancelledReaders.append(1)
                    }
                }
                return value
            }
        )
        let store = fixture.makeStore(codeMapsGloballyDisabled: true)
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            readerGate.release()
            storeFence.release()
            beforeWrite.release()
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        let epochs = await store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[loaded.id])
        let files = await store.files(inRoot: loaded.id)
        let file = try XCTUnwrap(files.first { $0.standardizedRelativePath == relativePath })

        // Await a real Git demand, not a time window. The persisted initial ON value must
        // gate writer admission even before the production observer's first delivery.
        _ = await store.requestCodemapArtifact(forFileID: file.id)
        let initiallyDisabled = await engine.accounting()
        XCTAssertEqual(initiallyDisabled.counters.manifestWriteBatches, 0)
        XCTAssertEqual(publications.values.count, 0)
        XCTAssertEqual(scans.values.count, 0)

        armReaderRace.append(true)
        disabled.append(false)
        await engine.refreshGlobalCodeMapsDisabled()
        await store.setCodeMapsGloballyDisabled(false)
        let demand = Task {
            _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
            return await store.requestCodemapArtifact(forFileID: file.id)
        }
        addTeardownBlock {
            readerGate.release()
            beforeWrite.release()
            demand.cancel()
            _ = await demand.value
        }
        let readerEntered = await readerGate.waitUntilEntered(timeout: 30)
        guard readerEntered else { return XCTFail("Enabled graph work must reach its writer setting read") }
        let pausedWriterID = try XCTUnwrap(
            pausedWriterIDs.values.first,
            "The cancellation fixture must pause the manifest writer, not an unrelated settings reader"
        )
        disabled.append(true)
        let disableDrain = Task { await engine.refreshGlobalCodeMapsDisabled() }
        addTeardownBlock {
            readerGate.release()
            beforeWrite.release()
            await disableDrain.value
        }
        try await AsyncTestWait.waitUntil("old writer is cancelled during its setting read", timeout: 30) {
            !cancelledReaders.values.isEmpty
        }
        XCTAssertEqual(pausedWriterIDs.values, [pausedWriterID])
        disabled.append(false)
        await engine.refreshGlobalCodeMapsDisabled()
        try "struct ReplacementFeature {}\n".write(
            to: rootURL.appendingPathComponent(relativePath), atomically: true, encoding: .utf8
        )
        let replacement = Task {
            await store.replayObservedFileSystemDeltas(
                rootID: loaded.id, deltas: [.fileModified(relativePath, Date())]
            )
            _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
            return await store.requestCodemapArtifact(forFileID: file.id)
        }
        addTeardownBlock {
            readerGate.release()
            beforeWrite.release()
            replacement.cancel()
            _ = await replacement.value
        }
        let entered = await beforeWrite.waitUntilEntered(timeout: 30)
        guard entered else { return XCTFail("Replacement writer must reach persistence") }
        readerGate.release()
        await disableDrain.value
        _ = await demand.value
        XCTAssertTrue(cancelledWrites.values.isEmpty, "An old writer must not cancel its OFF-era replacement")

        disabled.append(true)
        await engine.refreshGlobalCodeMapsDisabled()
        _ = await replacement.value
        XCTAssertFalse(cancelledWrites.values.isEmpty, "The admitted writer must be cancelled")
        XCTAssertEqual(publications.values.count, 0, "Recheck after the DEBUG suspension")
        XCTAssertEqual(scans.values.count, 0)
        beforeWrite.release()

        // The engine gate is not enough: ON can arrive during the store's own last hook.
        disabled.append(false)
        await engine.refreshGlobalCodeMapsDisabled()
        armStoreFence.append(true)
        try "struct StoreSuspendedFeature {}\n".write(
            to: rootURL.appendingPathComponent(relativePath), atomically: true, encoding: .utf8
        )
        let storeDemand = Task {
            await store.replayObservedFileSystemDeltas(
                rootID: loaded.id, deltas: [.fileModified(relativePath, Date())]
            )
            _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
            return await store.requestCodemapArtifact(forFileID: file.id)
        }
        addTeardownBlock {
            storeFence.release()
            storeDemand.cancel()
            _ = await storeDemand.value
        }
        let storeEntered = await storeFence.waitUntilEntered(timeout: 30)
        guard storeEntered else { return XCTFail("Writer must reach the store suspension") }
        let publishing = await engine.debugManifestWriterActivity(rootEpoch: rootEpoch)
        XCTAssertTrue(publishing.accountingComplete)
        XCTAssertFalse(publishing.quiescenceConfirmed)
        XCTAssertGreaterThan(publishing.liveTaskCount, 0)
        XCTAssertEqual(publishing.omittedLiveTaskCount, 0)
        let publishingTask = try XCTUnwrap(publishing.tasks.first {
            $0.rootEpoch == rootEpoch && $0.phase == "awaiting_publication"
        })
        XCTAssertNotNil(publishingTask.batchID)
        XCTAssertNotNil(publishingTask.origin)
        XCTAssertNotNil(publishingTask.batchStartedUptimeNanoseconds)

        disabled.append(true)
        let storeDisableDrain = Task { await engine.refreshGlobalCodeMapsDisabled() }
        addTeardownBlock {
            storeFence.release()
            await storeDisableDrain.value
        }
        try await AsyncTestWait.waitUntil("publication task cancelled while store fence remains held", timeout: 30) {
            !cancelledStoreWrites.values.isEmpty
        }
        let draining = await engine.debugManifestWriterActivity(rootEpoch: rootEpoch)
        XCTAssertEqual(draining.engineInstanceID, publishing.engineInstanceID)
        XCTAssertTrue(draining.accountingComplete)
        XCTAssertEqual(draining.namespaceCount, 0, "Cancellation has removed the writer dictionary")
        XCTAssertGreaterThan(draining.liveTaskCount, 0, "The suspended task still owns publication work")
        XCTAssertFalse(draining.quiescenceConfirmed, "An empty dictionary does not prove task completion")
        let drainingTask = try XCTUnwrap(draining.tasks.first { $0.writerID == publishingTask.writerID })
        XCTAssertEqual(drainingTask.rootEpoch, rootEpoch)
        XCTAssertEqual(drainingTask.batchID, publishingTask.batchID)
        XCTAssertEqual(drainingTask.phase, "awaiting_publication")
        XCTAssertEqual(drainingTask.taskStartedUptimeNanoseconds, publishingTask.taskStartedUptimeNanoseconds)

        storeFence.release()
        await storeDisableDrain.value
        _ = await storeDemand.value
        let drained = await engine.debugManifestWriterActivity(rootEpoch: rootEpoch)
        XCTAssertEqual(drained.engineInstanceID, publishing.engineInstanceID)
        XCTAssertTrue(drained.accountingComplete)
        XCTAssertEqual(drained.liveTaskCount, 0)
        XCTAssertEqual(drained.namespaceCount, 0)
        XCTAssertEqual(drained.tasks.count, 0)
        XCTAssertTrue(drained.quiescenceConfirmed, "Quiescence follows the writer task's actual return")
        XCTAssertEqual(publications.values.count, 0)
        XCTAssertEqual(scans.values.count, 0, "ON during the store suspension must not enter reconciliation")

        disabled.append(false)
        await engine.refreshGlobalCodeMapsDisabled()
        try "struct ResumedFeature {}\n".write(
            to: rootURL.appendingPathComponent(relativePath), atomically: true, encoding: .utf8
        )
        await store.replayObservedFileSystemDeltas(
            rootID: loaded.id, deltas: [.fileModified(relativePath, Date())]
        )
        _ = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        _ = await store.requestCodemapArtifact(forFileID: file.id)
        try await AsyncTestWait.waitUntil("reenabled writer publishes", timeout: 30) {
            !publications.values.isEmpty && !scans.values.isEmpty
        }
    }

    func testGlobalDisableCancelsDiscoveryAndIndexingAcrossStoresAndPreservesManualPause() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let firstRoot = try repository.makeRepository(
            named: "first", files: ["Sources/First.swift": "struct FirstWindowType {}\n"]
        )
        let secondRoot = try repository.makeRepository(
            named: "second", files: ["Sources/Second.swift": "struct SecondWindowType {}\n"]
        )
        let disabled = CodemapLockedValues<Bool>()
        disabled.append(true)
        let discovery = TestReleaseFence(name: "first window catalog discovery")
        let indexing = TestReleaseFence(name: "second window artifact indexing")
        let discoveryCancelled = CodemapLockedValues<Bool>()
        let indexingCancelled = CodemapLockedValues<Bool>()
        let fixture = try CodemapStoreFixture(
            name: #function,
            globalCodeMapsDisabled: { disabled.values.last ?? false },
            beforeArtifactBuild: { text in
                if text.contains("SecondWindowType") {
                    await indexing.enterAndWait()
                    indexingCancelled.append(Task.isCancelled)
                }
            }
        )
        let first = fixture.makeStore(codeMapsGloballyDisabled: true)
        let second = fixture.makeStore(codeMapsGloballyDisabled: true)
        await first.setCodemapGraphIndexCatalogBuildHandlerForTesting { _ in
            await discovery.enterAndWait()
            discoveryCancelled.append(Task.isCancelled)
        }
        let loadedFirst = try await first.loadRoot(path: firstRoot.path)
        let loadedSecond = try await second.loadRoot(path: secondRoot.path)
        addTeardownBlock {
            discovery.release()
            indexing.release()
            await first.unloadRoot(id: loadedFirst.id)
            await second.unloadRoot(id: loadedSecond.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        let state = try await fixture.manifestWriterSessionState()
        XCTAssertEqual(state.nextSequence, 1)
        XCTAssertEqual(state.activeCount, 0)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)
        let firstDisabled = await first.currentCodemapRootStatusUpdate()
        let secondDisabled = await second.currentCodemapRootStatusUpdate()
        XCTAssertTrue(firstDisabled.roots.allSatisfy(\.isGenerationSuspended))
        XCTAssertTrue(secondDisabled.roots.allSatisfy(\.isGenerationSuspended))

        disabled.append(false)
        let engine = try fixture.runtime().bindingEngine()
        await engine.refreshGlobalCodeMapsDisabled()
        await first.setCodeMapsGloballyDisabled(false, settingsRevision: 1)
        await second.setCodeMapsGloballyDisabled(false, settingsRevision: 1)
        let discoveryEntered = await discovery.waitUntilEntered(timeout: 30)
        let indexingEntered = await indexing.waitUntilEntered(timeout: 30)
        guard discoveryEntered, indexingEntered else { return XCTFail("Both windows must admit real work") }
        disabled.append(true)
        await engine.refreshGlobalCodeMapsDisabled()
        await first.setCodeMapsGloballyDisabled(true, settingsRevision: 3)
        await second.setCodeMapsGloballyDisabled(true, settingsRevision: 3)
        try await AsyncTestWait.waitUntil("global disable cancels suspended catalog discovery", timeout: 30) {
            discoveryCancelled.values.contains(true)
        }
        let coordinator = try fixture.runtime().coordinator
        try await AsyncTestWait.waitUntil("global disable detaches the indexing waiter", timeout: 30) {
            let accounting = await coordinator.accounting()
            return accounting.waiterCount == 0 && accounting.counters.lastWaiterCancellations > 0
        }
        // An already-admitted shared artifact transaction is intentionally non-preemptive.
        // ON cancels its graph owner, but the coordinator must finish its durable transaction.
        XCTAssertTrue(indexingCancelled.values.isEmpty)
        await first.setCodeMapsGloballyDisabled(false, settingsRevision: 2)
        let staleDelivery = await first.currentCodemapRootStatusUpdate()
        XCTAssertTrue(staleDelivery.roots.allSatisfy(\.isGenerationSuspended))
        _ = await second.setCodemapGenerationSuspended(rootID: loadedSecond.id, suspended: true)
        discovery.release()
        indexing.release()
        try await AsyncTestWait.waitUntil("admitted artifact transaction drains", timeout: 30) {
            !indexingCancelled.values.isEmpty
        }
        XCTAssertEqual(indexingCancelled.values, [false])
        await first.setCodemapGraphIndexCatalogBuildHandlerForTesting(nil)

        disabled.append(false)
        await engine.refreshGlobalCodeMapsDisabled()
        await first.setCodeMapsGloballyDisabled(false, settingsRevision: 4)
        await second.setCodeMapsGloballyDisabled(false, settingsRevision: 4)
        _ = try await waitForGraphCompletion(engine: engine, rootID: loadedFirst.id)
        let stillPaused = await second.currentCodemapRootStatusUpdate()
        XCTAssertTrue(stillPaused.roots.allSatisfy(\.isGenerationSuspended))
        _ = await second.setCodemapGenerationSuspended(rootID: loadedSecond.id, suspended: false)
        _ = try await waitForGraphCompletion(engine: engine, rootID: loadedSecond.id)
    }

    func testGlobalReenableResumesWhenStoreAndEngineDeliveriesAreReordered() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = try repository.makeRepository(
            named: "root", files: ["Sources/Feature.swift": "struct ReenabledFeature {}\n"]
        )
        let disabled = CodemapLockedValues<Bool>()
        disabled.append(false)
        let fixture = try CodemapStoreFixture(
            name: #function, globalCodeMapsDisabled: { disabled.values.last ?? false }
        )
        let store = fixture.makeStore()
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        _ = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        let initial = await engine.accounting()

        // The engine receives ON, but the store's ON delivery is held until after OFF.
        // Its store flag therefore still says enabled even though its graph was cancelled.
        disabled.append(true)
        await engine.refreshGlobalCodeMapsDisabled()
        disabled.append(false)
        await store.setCodeMapsGloballyDisabled(false, settingsRevision: 2)
        await store.setCodeMapsGloballyDisabled(true, settingsRevision: 1)
        let enabled = await store.currentCodemapRootStatusUpdate()
        XCTAssertFalse(enabled.roots.isEmpty)
        XCTAssertTrue(enabled.roots.allSatisfy { !$0.isGenerationSuspended })
        // Do not deliver the engine's OFF callback until work has actually resumed.
        // Otherwise that callback would mask the independent-observer ordering bug.
        _ = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        let resumed = await engine.accounting()
        XCTAssertGreaterThan(resumed.counters.graphIndexRunsStarted, initial.counters.graphIndexRunsStarted)
        await engine.refreshGlobalCodeMapsDisabled()

        // Also cover the normal store ON transition followed by store OFF ahead of engine OFF.
        disabled.append(true)
        await store.setCodeMapsGloballyDisabled(true, settingsRevision: 3)
        await engine.refreshGlobalCodeMapsDisabled()
        disabled.append(false)
        await store.setCodeMapsGloballyDisabled(false, settingsRevision: 4)
        _ = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        let resumedAgain = await engine.accounting()
        XCTAssertGreaterThan(resumedAgain.counters.graphIndexRunsStarted, resumed.counters.graphIndexRunsStarted)
        await engine.refreshGlobalCodeMapsDisabled()
    }

    func testPlainRootRequiresExplicitOptInAndRevokesOnDisable() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write("export interface OptedInType { id: string }\n", to: "src/OptedIn.ts")
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore(nonGitCodeMapsEnabled: false)
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let epochs = await store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[loaded.id])
        let disabledPhase = await store.codemapGraphIndexBuildLaunchPhaseForTesting(rootEpoch: rootEpoch)
        XCTAssertNil(disabledPhase)
        XCTAssertTrue(fixture.builtSourceTexts.values.isEmpty)
        XCTAssertTrue(fixture.codeMapGitProcessAttempts.values.isEmpty)

        await store.setNonGitCodeMapsEnabled(true)
        let engine = try fixture.runtime().bindingEngine()
        let accounting = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        XCTAssertEqual(accounting.progress.counts.processedCandidateCount, 1)
        XCTAssertFalse(fixture.builtSourceTexts.values.isEmpty)

        await store.setNonGitCodeMapsEnabled(false)
        let revoked = await engine.selectionGraph(rootEpoch: rootEpoch)
        XCTAssertNil(revoked)
    }

    func testSymlinkLoadedRootKeepsFilesystemSourceAuthorityBound() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write("export interface AliasedType { id: string }\n", to: "src/Aliased.ts")
        let alias = workspace.sandbox.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace.rootURL)
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: alias.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        let engine = try fixture.runtime().bindingEngine()
        let accounting = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        let pinned = try await requireReadySnapshot(engine: engine, rootEpoch: accounting.rootEpoch)
        let files = await store.files(inRoot: loaded.id)
        let file = try XCTUnwrap(files.first { $0.standardizedRelativePath == "src/Aliased.ts" })
        XCTAssertEqual(definitions(in: pinned, fileID: file.id), ["AliasedType"])
        XCTAssertTrue(fixture.codeMapGitProcessAttempts.values.isEmpty)
    }

    func testFilesystemTSAndTSXCodeMapsUseCurrentBytesWithoutGitOrManifestAccess() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write(
            """
            export interface AlphaCardProps {
              id: string;
            }

            export class AlphaCardModel {
              title: string;

              constructor(title: string) {
                this.title = title;
              }
            }

            """,
            to: "src/Alpha.ts"
        )
        try workspace.write(
            """
            export interface BetaButtonProps {
              label: string;
            }

            export type BetaButtonState = "idle" | "busy";

            """,
            to: "ui/Beta.tsx"
        )

        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }

        let engine = try fixture.runtime().bindingEngine()
        let rootAccounting = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        XCTAssertEqual(rootAccounting.phase, .complete)
        XCTAssertEqual(rootAccounting.retryAttempt, 0)
        XCTAssertEqual(rootAccounting.progress.counts.processedCandidateCount, 2)
        XCTAssertEqual(rootAccounting.progress.counts.terminalExcludedCount, 0)

        let sourceMode = await engine.sourceMode(rootEpoch: rootAccounting.rootEpoch)
        XCTAssertEqual(
            sourceMode,
            WorkspaceCodemapRootSourceMode(sourceKind: .filesystem, manifestMode: .notApplicable)
        )

        let files = await store.files(inRoot: loaded.id)
        let alpha = try XCTUnwrap(files.first { $0.standardizedRelativePath == "src/Alpha.ts" })
        let beta = try XCTUnwrap(files.first { $0.standardizedRelativePath == "ui/Beta.tsx" })

        let pinned = try await requireReadySnapshot(engine: engine, rootEpoch: rootAccounting.rootEpoch)
        XCTAssertTrue(pinned.snapshot.coverage.isComplete)
        XCTAssertEqual(pinned.snapshot.coverage.pendingCount, 0)
        XCTAssertEqual(
            definitions(in: pinned, fileID: alpha.id),
            ["AlphaCardModel", "AlphaCardProps"]
        )
        XCTAssertEqual(
            definitions(in: pinned, fileID: beta.id),
            ["BetaButtonProps", "BetaButtonState"]
        )

        // The preview/interactive demand route must render the same current bytes.
        let presentation = try await WorkspaceCodemapPresentationCoordinator(store: store)
            .presentation(
                for: .exact(fileIDs: [alpha.id, beta.id], completeRootSet: false),
                rootScope: .allLoaded,
                logicalRootDisplayNamesByRootID: [loaded.id: "PlainRoot"]
            )
        XCTAssertEqual(presentation.coverage, .complete)
        XCTAssertEqual(presentation.issues, [])
        let alphaEntry = try XCTUnwrap(presentation.renderedEntriesByFileID[alpha.id])
        let betaEntry = try XCTUnwrap(presentation.renderedEntriesByFileID[beta.id])
        XCTAssertTrue(alphaEntry.text.contains("AlphaCardModel"))
        XCTAssertTrue(alphaEntry.text.contains("AlphaCardProps"))
        XCTAssertTrue(betaEntry.text.contains("BetaButtonProps"))
        XCTAssertTrue(betaEntry.text.contains("BetaButtonState"))
        XCTAssertEqual(alphaEntry.logicalPath.displayPath, "PlainRoot/src/Alpha.ts")

        // Observed before teardown: no manifest writer was ever registered for this root, and no
        // manifest load or write was attempted on any origin.
        let writerState = try await fixture.manifestWriterSessionState()
        XCTAssertEqual(writerState.nextSequence, 1)
        XCTAssertEqual(writerState.activeCount, 0)
        let measurements = await engine.debugManifestMeasurementSnapshot(
            rootEpoch: rootAccounting.rootEpoch
        )
        XCTAssertEqual(measurements.byOrigin, [:])
        let manifestFailures = await engine.debugManifestFailureSnapshot(
            rootEpoch: rootAccounting.rootEpoch
        )
        XCTAssertEqual(manifestFailures.counts, [:])
        XCTAssertNil(manifestFailures.lastFailure)
        XCTAssertEqual(fixture.codeMapGitProcessAttempts.values, [])

        await store.unloadRoot(id: loaded.id)
        let writerStateAfterCleanup = try await fixture.manifestWriterSessionState()
        XCTAssertEqual(writerStateAfterCleanup.nextSequence, 1)
        XCTAssertEqual(writerStateAfterCleanup.activeCount, 0)
        XCTAssertEqual(fixture.codeMapGitProcessAttempts.values, [])
    }

    func testFilesystemSiblingRootsRemainIsolatedAfterWatcherEdit() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        let alphaRoot = try workspace.makeSiblingRoot(named: "alpha")
        let betaRoot = try workspace.makeSiblingRoot(named: "beta")
        try workspace.write(
            "export interface AlphaOnlyProps {\n  id: string;\n}\n",
            to: "src/App.ts",
            in: alphaRoot
        )
        try workspace.write(
            "export interface BetaOnlyProps {\n  id: string;\n}\n",
            to: "src/App.ts",
            in: betaRoot
        )

        let overlay = WorkspaceCodemapLiveOverlay()
        let indexGate = SiblingRootIndexReadGate()
        let fixture = try CodemapStoreFixture(
            name: #function,
            catalogTransform: { client in
                WorkspaceCodemapBindingCatalogClient(
                    client.resolveManifestBinding,
                    readGraphIndexCatalogPage: { request in
                        await indexGate.waitIfArmed(rootID: request.rootEpoch.rootID)
                        return await client.readGraphIndexCatalogPage(request)
                    },
                    revalidateGraphIndexCatalogToken: client.revalidateGraphIndexCatalogToken,
                    publishMarkerReadiness: client.publishMarkerReadiness,
                    reportRootAuthorityInvalidated: client.reportRootAuthorityInvalidated
                )
            },
            overlay: overlay, forbidCodeMapGitProcesses: true
        )
        let store = fixture.makeProductionStore()
        let loadedAlpha = try await store.loadRoot(path: alphaRoot.path)
        let loadedBeta = try await store.loadRoot(path: betaRoot.path)
        addTeardownBlock {
            await indexGate.release()
            await store.unloadRoot(id: loadedAlpha.id)
            await store.unloadRoot(id: loadedBeta.id)
            await fixture.shutdown()
            workspace.cleanup()
        }

        let engine = try fixture.runtime().bindingEngine()
        let alphaAccounting = try await waitForGraphCompletion(engine: engine, rootID: loadedAlpha.id)
        let betaAccounting = try await waitForGraphCompletion(engine: engine, rootID: loadedBeta.id)
        XCTAssertNotEqual(alphaAccounting.rootEpoch, betaAccounting.rootEpoch)

        let alphaFiles = await store.files(inRoot: loadedAlpha.id)
        let betaFiles = await store.files(inRoot: loadedBeta.id)
        let alphaFile = try XCTUnwrap(
            alphaFiles.first { $0.standardizedRelativePath == "src/App.ts" }
        )
        let betaFile = try XCTUnwrap(
            betaFiles.first { $0.standardizedRelativePath == "src/App.ts" }
        )
        XCTAssertNotEqual(alphaFile.id, betaFile.id)

        let initialAlpha = try await requireReadySnapshot(
            engine: engine,
            rootEpoch: alphaAccounting.rootEpoch
        )
        let initialBeta = try await requireReadySnapshot(
            engine: engine,
            rootEpoch: betaAccounting.rootEpoch
        )
        XCTAssertEqual(definitions(in: initialAlpha, fileID: alphaFile.id), ["AlphaOnlyProps"])
        XCTAssertEqual(definitions(in: initialBeta, fileID: betaFile.id), ["BetaOnlyProps"])

        // Captured before the mutation, so an immediate unnecessary sibling rebuild cannot escape
        // the comparison below. Attempts rather than completions: a rebuild that has merely started
        // is already a violation.
        let betaBuildsBeforeEdit = fixture.builtSourceTexts.values
            .count(where: { $0.contains("BetaOnlyProps") })

        let indexReadEntered = expectation(description: "Edited-root background index is held before its catalog read")
        await indexGate.arm(rootID: loadedAlpha.id, entered: indexReadEntered)
        try workspace.write(
            "export interface AlphaReplacedProps {\n  id: string;\n}\n",
            to: "src/App.ts",
            in: alphaRoot
        )
        await store.replayObservedFileSystemDeltas(
            rootID: loadedAlpha.id,
            deltas: [.fileModified("src/App.ts", Date())]
        )

        await fulfillment(of: [indexReadEntered], timeout: 10)

        // Structure for both roots after the edit. The edited root must show its new symbol; the
        // untouched sibling must still show its own and must not be rebuilt.

        let structure = try await WorkspaceCodemapPresentationCoordinator(store: store)
            .presentation(
                for: .exact(fileIDs: [alphaFile.id, betaFile.id], completeRootSet: false),
                rootScope: .allLoaded
            )
        XCTAssertEqual(structure.coverage, .complete)
        let alphaText = try XCTUnwrap(structure.renderedEntriesByFileID[alphaFile.id]?.text)
        let betaText = try XCTUnwrap(structure.renderedEntriesByFileID[betaFile.id]?.text)
        XCTAssertTrue(alphaText.contains("AlphaReplacedProps"))
        XCTAssertFalse(alphaText.contains("AlphaOnlyProps"))
        XCTAssertFalse(alphaText.contains("BetaOnlyProps"))
        XCTAssertTrue(betaText.contains("BetaOnlyProps"))
        XCTAssertFalse(betaText.contains("AlphaReplacedProps"))
        XCTAssertEqual(
            fixture.builtSourceTexts.values.count(where: { $0.contains("BetaOnlyProps") }),
            betaBuildsBeforeEdit,
            "An edit in one root must not rebuild the sibling root's identically named source"
        )

        // presentation() has already released its operation-owned demand. That revokes the
        // live ready slot; while the independent background index is held, the graph has no
        // replacement contribution. A generation fence alone is therefore not an index join.
        let afterDemandRelease = try await snapshotAfterOverlayPublication(
            engine: engine, overlay: overlay, rootEpoch: alphaAccounting.rootEpoch
        )
        XCTAssertEqual(definitions(in: afterDemandRelease, fileID: alphaFile.id), [])
        XCTAssertFalse(afterDemandRelease.snapshot.coverage.isComplete)
        let heldRoots = await engine.accounting().graphIndexRoots
        let heldAlpha = try XCTUnwrap(heldRoots.first { $0.rootEpoch == alphaAccounting.rootEpoch })
        XCTAssertNotEqual(heldAlpha.phase, .complete, "The index join must not accept pre-edit completion")
        await indexGate.release()
        _ = try await waitForGraphCompletion(engine: engine, rootID: loadedAlpha.id)
        let replacedAlpha = try await snapshotAfterOverlayPublication(
            engine: engine, overlay: overlay, rootEpoch: alphaAccounting.rootEpoch
        )
        XCTAssertEqual(definitions(in: replacedAlpha, fileID: alphaFile.id), ["AlphaReplacedProps"])
        XCTAssertFalse(
            definitions(in: replacedAlpha, fileID: alphaFile.id).contains("AlphaOnlyProps")
        )
        XCTAssertNil(replacedAlpha.snapshot.nodesByFileID[betaFile.id])

        let untouchedBeta = try await snapshotAfterOverlayPublication(
            engine: engine, overlay: overlay, rootEpoch: betaAccounting.rootEpoch
        )
        XCTAssertEqual(definitions(in: untouchedBeta, fileID: betaFile.id), ["BetaOnlyProps"])
        XCTAssertTrue(untouchedBeta.snapshot.coverage.isComplete)
        XCTAssertNil(untouchedBeta.snapshot.nodesByFileID[alphaFile.id])
        XCTAssertEqual(
            fixture.builtSourceTexts.values.count(where: { $0.contains("BetaOnlyProps") }),
            betaBuildsBeforeEdit,
            "The completed edited-root index must not rebuild its sibling either"
        )
        XCTAssertEqual(fixture.codeMapGitProcessAttempts.values, [])
    }

    func testFilesystemAuthorityReplacementAndReloadRejectStaleCompletions() async throws {
        let workspace = try PlainWorkspaceFixture(name: #function)
        try workspace.write(
            "export interface StaleAlphaProps {\n  id: string;\n}\n",
            to: "src/App.ts"
        )
        try workspace.write(
            "export interface StaleLegacyProps {\n  id: string;\n}\n",
            to: "src/Legacy.ts"
        )
        // A cataloged top-level `HEAD` with no `objects` or `refs` is still definite non-Git
        // evidence, and its removal is a repository-control delta. Recovery has to be able to
        // apply that delta itself instead of re-entering root-authority detachment.
        try workspace.write("ref: refs/heads/main\n", to: "HEAD")

        let staleBuildGate = TestReleaseFence(name: "stale filesystem artifact build")
        let gatedTexts = CodemapLockedValues<String>()
        let fixture = try CodemapStoreFixture(
            name: #function,
            forbidCodeMapGitProcesses: true,
            beforeArtifactBuild: { text in
                guard text.contains("StaleGammaProps"), gatedTexts.values.isEmpty else { return }
                gatedTexts.append(text)
                await staleBuildGate.enterAndWait()
            }
        )
        let store = fixture.makeProductionStore()
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            staleBuildGate.release()
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }

        let engine = try fixture.runtime().bindingEngine()
        let originalAccounting = try await waitForGraphCompletion(engine: engine, rootID: loaded.id)
        let rootEpoch = originalAccounting.rootEpoch
        let originalFiles = await store.files(inRoot: loaded.id)
        let originalFile = try XCTUnwrap(
            originalFiles.first { $0.standardizedRelativePath == "src/App.ts" }
        )
        let maybeOriginalGraph = await engine.selectionGraph(rootEpoch: rootEpoch)
        let originalGraph = try XCTUnwrap(maybeOriginalGraph)
        let originalSnapshot = try await requireReadySnapshot(engine: engine, rootEpoch: rootEpoch)
        XCTAssertEqual(
            definitions(in: originalSnapshot, fileID: originalFile.id),
            ["StaleAlphaProps"]
        )
        let originalGeneration = try XCTUnwrap(
            Self.filesystemAuthorityGeneration(originalSnapshot.receipt.rootAuthority)
        )

        // Case (a): same-epoch authority replacement while an old artifact build is still in flight.
        try workspace.write(
            "export interface StaleGammaProps {\n  id: string;\n}\n",
            to: "src/App.ts"
        )
        await store.replayObservedFileSystemDeltas(
            rootID: loaded.id,
            deltas: [.fileModified("src/App.ts", Date())]
        )
        let staleBuildEntered = await staleBuildGate.waitUntilEntered(timeout: 30)
        XCTAssertTrue(staleBuildEntered)

        let replacementRoot = try workspace.makeSiblingRoot(named: "replacement")
        try workspace.write(
            "export interface FreshBetaProps {\n  id: string;\n}\n",
            to: "src/App.ts",
            in: replacementRoot
        )
        try workspace.write(
            "export interface FreshOnlyProps {\n  id: string;\n}\n",
            to: "src/Fresh.ts",
            in: replacementRoot
        )
        try workspace.replaceRootDirectory(with: replacementRoot)
        staleBuildGate.release()

        // Nothing announced the replacement: no watcher delta, no interactive demand, and no
        // manual catalog reconciliation. A graph-only structure query is the first consumer, and
        // it must not answer from the retired directory's committed graph.
        let staleStructure = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [originalFile.id],
            direction: nil,
            maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget,
            rootScope: .allLoaded
        )
        XCTAssertEqual(staleStructure.roots.count, 1)
        let staleStructureRoot = try XCTUnwrap(staleStructure.roots.first)
        XCTAssertEqual(staleStructure.status, .pending)
        XCTAssertEqual(staleStructureRoot.status, .pending)
        XCTAssertTrue(
            staleStructureRoot.nodes.isEmpty,
            "A graph-only query must not serve the retired directory's committed graph"
        )
        XCTAssertNil(
            staleStructureRoot.receipt,
            "A retired committed graph must not hand out a receipt for the replaced root"
        )

        // Recovery owns the physical catalog too. The replacement has a different inventory, so a
        // rebuild over the retired catalog would map a file that is gone and omit the new one.
        // The retired `HEAD` must be gone as well: its removal is the repository-control delta that
        // recovery applies under its own barrier.
        try await AsyncTestWait.waitUntil(
            "replacement inventory replaces the retired catalog",
            timeout: 60
        ) {
            await store.files(inRoot: loaded.id)
                .map(\.standardizedRelativePath)
                .sorted() == ["src/App.ts", "src/Fresh.ts"]
        }
        let replacedFiles = await store.files(inRoot: loaded.id)
        let replacedFile = try XCTUnwrap(
            replacedFiles.first { $0.standardizedRelativePath == "src/App.ts" }
        )
        let freshFile = try XCTUnwrap(
            replacedFiles.first { $0.standardizedRelativePath == "src/Fresh.ts" }
        )

        // The ordinary structure consumer must observe the replacement root's current bytes.
        let replacedStructure = try await waitForRenderedStructure(
            store: store,
            rootID: loaded.id,
            relativePath: "src/App.ts",
            "replacement authority renders the current bytes",
            timeout: 60
        ) { $0.contains("FreshBetaProps") }
        XCTAssertFalse(replacedStructure.contains("StaleGammaProps"))
        XCTAssertFalse(replacedStructure.contains("StaleAlphaProps"))

        // The replacement authority must be strictly newer for the same root epoch, and its graph
        // must be rebuilt over the reconciled inventory rather than left empty behind a revoked
        // authority.
        let replacedSnapshot = try await waitForReadySnapshot(
            engine: engine,
            rootEpoch: rootEpoch,
            "replacement authority maps the current bytes",
            timeout: 30
        ) { snapshot in
            guard let generation = Self.filesystemAuthorityGeneration(snapshot.receipt.rootAuthority)
            else { return false }
            return generation > originalGeneration &&
                snapshot.snapshot.coverage.isComplete &&
                Self.definitions(in: snapshot, fileID: freshFile.id) == ["FreshOnlyProps"]
        }
        XCTAssertEqual(replacedSnapshot.receipt.rootEpoch, rootEpoch)
        XCTAssertEqual(definitions(in: replacedSnapshot, fileID: replacedFile.id), ["FreshBetaProps"])
        XCTAssertFalse(
            replacedSnapshot.snapshot.nodesByFileID.values.contains { node in
                node.contribution.sortedUniqueDefinitions.contains("StaleGammaProps") ||
                    node.contribution.sortedUniqueDefinitions.contains("StaleAlphaProps") ||
                    node.contribution.sortedUniqueDefinitions.contains("StaleLegacyProps")
            },
            "A completion from the revoked authority must never publish into the replacement graph"
        )

        // The same graph-only consumer serves again once the replacement graph is current.
        let recoveredStructure = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [replacedFile.id, freshFile.id],
            direction: nil,
            maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget,
            rootScope: .allLoaded
        )
        XCTAssertEqual(
            Set(recoveredStructure.orderedNodeFileIDs),
            [replacedFile.id, freshFile.id]
        )

        XCTAssertTrue(
            fixture.completedSourceTexts.values.contains { $0.contains("StaleGammaProps") },
            "The stale build must actually have completed for its rejection to be meaningful"
        )

        let maybeReplacementGraph = await engine.selectionGraph(rootEpoch: rootEpoch)
        let replacementGraph = try XCTUnwrap(maybeReplacementGraph)
        let staleReceiptDisposition = await replacementGraph.revalidate(
            originalSnapshot.receipt,
            affectedFileIDs: [originalFile.id]
        )
        XCTAssertEqual(staleReceiptDisposition, .invalid(.rootAuthorityMismatch))
        let originalGraphDisposition = await originalGraph.latestSnapshot()
        guard case .revoked = originalGraphDisposition else {
            return XCTFail("The revoked authority's graph must stop serving its old snapshot")
        }

        let replacementExtractionCount = fixture.builtSourceTexts.values
            .count(where: { $0.contains("FreshBetaProps") })
        XCTAssertEqual(replacementExtractionCount, 1)

        // Case (b): a second physical replacement whose catalog reconciliation cannot succeed.
        // `src/App.ts` keeps identical bytes, so only the directory identity changes; the added
        // file is what a completed reconciliation would have to publish.
        let secondReplacementRoot = try workspace.makeSiblingRoot(named: "second-replacement")
        try workspace.write(
            "export interface FreshBetaProps {\n  id: string;\n}\n",
            to: "src/App.ts",
            in: secondReplacementRoot
        )
        try workspace.write(
            "export interface FreshOnlyProps {\n  id: string;\n}\n",
            to: "src/Fresh.ts",
            in: secondReplacementRoot
        )
        try workspace.write(
            "export interface SecondOnlyProps {\n  id: string;\n}\n",
            to: "src/Second.ts",
            in: secondReplacementRoot
        )
        let acceptedReceipt = try XCTUnwrap(recoveredStructure.roots.first?.receipt)
        XCTAssertEqual(acceptedReceipt.rootEpoch, rootEpoch)

        let maybeService = await store.fileSystemServiceForTesting(rootID: loaded.id)
        let service = try XCTUnwrap(maybeService)
        for folder in ["", "src"] {
            await service.setFolderScanFailureCountForTesting(16, folder: folder)
        }
        try workspace.replaceRootDirectory(with: secondReplacementRoot)

        // Receipt acceptance is the first consumer after this replacement: no structure query, no
        // interactive demand. It must reject the receipt rather than confirm the retired binding.
        let revalidation = await store.revalidateCodemapStructureGraphs(recoveredStructure)
        guard case let .invalid(revalidationCode, _)? = revalidation[rootEpoch] else {
            return XCTFail("Receipt acceptance must reject a replaced root binding")
        }
        XCTAssertEqual(revalidationCode, "graph_revalidation_failed")

        // Observing exhaustion proves the predecessor cleanup drained and all reconciliation
        // attempts finished. A time window could pass while only the earlier cleanup fence held.
        try await AsyncTestWait.waitUntil("catalog recovery reports retry exhaustion", timeout: 30) {
            await store.currentCodemapRootStatusUpdate().roots.first {
                $0.rootEpoch == rootEpoch
            }?.unavailableReason == .retryExhausted
        }
        let exhaustedUpdate = await store.currentCodemapRootStatusUpdate()
        let exhaustedStatus = try XCTUnwrap(exhaustedUpdate.roots.first { $0.rootEpoch == rootEpoch })
        XCTAssertEqual(exhaustedStatus.availability, .unavailable)
        let exhaustedPresentation = AgentWorkspaceCodemapPresentation.make(exhaustedStatus)
        XCTAssertTrue(exhaustedPresentation.canRetry)
        XCTAssertFalse(exhaustedPresentation.isActivelyMapping)
        let retryAggregate = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [replacedFile.id], direction: nil, maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget, rootScope: .allLoaded
        )
        let retryDTO = await Self.structureDTO(retryAggregate)
        XCTAssertEqual(retryDTO.roots.first?.index.state, .stopped)
        XCTAssertEqual(retryDTO.roots.first?.index.reason, "graph_retry_exhausted")
        XCTAssertNil(retryDTO.retry)
        let fencedDemand = await store.requestCodemapArtifact(forFileID: replacedFile.id)
        guard case let .unavailable(fencedReason) = fencedDemand else {
            return XCTFail("Demand must not be admitted after catalog recovery exhausts")
        }
        XCTAssertEqual(fencedReason, .busy(retryAfterMilliseconds: nil))
        let fencedFiles = await store.files(inRoot: loaded.id).map(\.standardizedRelativePath)
        XCTAssertFalse(fencedFiles.contains("src/Second.ts"))

        // Retry uses the existing UI action; a subsequent suspension must retain the requirement
        // whether it cancels that retry or arrives after its attempts have already exhausted.
        let retry = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        XCTAssertEqual(retry, .scheduled)

        // A non-terminal detach must not discard the outstanding reconciliation requirement.
        // Suspending cancels the recovery task; resume has to restart it under the same barrier,
        // so nothing may be admitted until a scan actually succeeds — not the resume's own
        // schedule, and not an interactive demand or an explicit prioritize arriving after it.
        let unresolvedSuspension = await store.setCodemapGenerationSuspended(
            rootID: loaded.id,
            suspended: true
        )
        XCTAssertEqual(unresolvedSuspension, .changed)
        let unresolvedResume = await store.setCodemapGenerationSuspended(
            rootID: loaded.id,
            suspended: false
        )
        XCTAssertEqual(unresolvedResume, .changed)

        try await AsyncTestWait.waitUntil("resumed catalog recovery also exhausts", timeout: 30) {
            await store.currentCodemapRootStatusUpdate().roots.first {
                $0.rootEpoch == rootEpoch
            }?.unavailableReason == .retryExhausted
        }
        let resumedDemand = await store.requestCodemapArtifact(forFileID: replacedFile.id)
        guard case let .unavailable(resumedReason) = resumedDemand else {
            return XCTFail("Resume must not admit demand while catalog recovery is unresolved")
        }
        XCTAssertEqual(resumedReason, .busy(retryAfterMilliseconds: nil))
        let resumedFiles = await store.files(inRoot: loaded.id).map(\.standardizedRelativePath)
        XCTAssertFalse(
            resumedFiles.contains("src/Second.ts"),
            "A still-failing reconciliation must not be reported as completed recovery"
        )

        // Once the scans can succeed, the restarted recovery has to reconcile the replacement
        // inventory itself. No watcher delta and no manual reconciliation are delivered here, and
        // `src/Second.ts` exists only in the replacement directory, so its discovery can only come
        // from recovery's own scan — and the replacement graph must then index it.
        for folder in ["", "src"] {
            await service.setFolderScanFailureCountForTesting(0, folder: folder)
        }
        let repairedRetry = await store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        XCTAssertEqual(repairedRetry, .scheduled)
        try await AsyncTestWait.waitUntil(
            "restarted recovery reconciles the replacement inventory",
            timeout: 60
        ) {
            await store.files(inRoot: loaded.id)
                .map(\.standardizedRelativePath)
                .sorted() == ["src/App.ts", "src/Fresh.ts", "src/Second.ts"]
        }
        let secondFiles = await store.files(inRoot: loaded.id)
        let secondFile = try XCTUnwrap(
            secondFiles.first { $0.standardizedRelativePath == "src/Second.ts" }
        )
        let repairedSnapshot = try await waitForReadySnapshot(
            engine: engine,
            rootEpoch: rootEpoch,
            "restarted recovery releases indexing over the reconciled inventory",
            timeout: 60
        ) { snapshot in
            snapshot.snapshot.coverage.isComplete &&
                Self.definitions(in: snapshot, fileID: secondFile.id) == ["SecondOnlyProps"]
        }
        XCTAssertEqual(definitions(in: repairedSnapshot, fileID: secondFile.id), ["SecondOnlyProps"])
        let repairedStatus = await store.currentCodemapRootStatusUpdate().roots.first {
            $0.rootEpoch == rootEpoch
        }
        XCTAssertNil(try XCTUnwrap(repairedStatus).unavailableReason)

        // Case (c) unloads from an unresolved recovery, so the repair above is undone: the physical
        // binding is replaced once more and this recovery is again denied a successful scan.
        for folder in ["", "src"] {
            await service.setFolderScanFailureCountForTesting(16, folder: folder)
        }
        let thirdReplacementRoot = try workspace.makeSiblingRoot(named: "third-replacement")
        for (path, text) in [
            ("src/App.ts", "export interface FreshBetaProps {\n  id: string;\n}\n"),
            ("src/Fresh.ts", "export interface FreshOnlyProps {\n  id: string;\n}\n"),
            ("src/Second.ts", "export interface SecondOnlyProps {\n  id: string;\n}\n")
        ] {
            try workspace.write(text, to: path, in: thirdReplacementRoot)
        }
        try workspace.replaceRootDirectory(with: thirdReplacementRoot)
        _ = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [secondFile.id],
            direction: nil,
            maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget,
            rootScope: .allLoaded
        )

        // Case (c): unload while recovery is the only outstanding work. It is the sole record of
        // the revoked authority, so the terminal release depends on it reaching the cleanup flight.
        let beforeUnload = await engine.capabilitySnapshotForTesting()
        XCTAssertEqual(beforeUnload.historicalRecordCount, 0)
        await store.unloadRoot(id: loaded.id)
        let afterUnload = await engine.capabilitySnapshotForTesting()
        XCTAssertEqual(afterUnload.activeRecordCount, 0)
        XCTAssertEqual(
            afterUnload.historicalRecordCount,
            1,
            "Unloading during recovery-only work must still terminalize the revoked root epoch"
        )
        let unloadedDemand = await store.requestCodemapArtifact(forFileID: replacedFile.id)
        guard case let .unavailable(unloadedReason) = unloadedDemand else {
            return XCTFail("An unloaded root must not serve demand for its old file handle")
        }
        XCTAssertEqual(unloadedReason, .fileNotCataloged)

        let reloaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock { await store.unloadRoot(id: reloaded.id) }
        let reloadedAccounting = try await waitForGraphCompletion(engine: engine, rootID: reloaded.id)
        XCTAssertNotEqual(reloadedAccounting.rootEpoch, rootEpoch)
        XCTAssertNotEqual(reloadedAccounting.rootEpoch.rootLifetimeID, rootEpoch.rootLifetimeID)

        let reloadedFiles = await store.files(inRoot: reloaded.id)
        let reloadedFile = try XCTUnwrap(
            reloadedFiles.first { $0.standardizedRelativePath == "src/App.ts" }
        )
        let reloadedSnapshot = try await requireReadySnapshot(
            engine: engine,
            rootEpoch: reloadedAccounting.rootEpoch
        )
        XCTAssertEqual(definitions(in: reloadedSnapshot, fileID: reloadedFile.id), ["FreshBetaProps"])
        XCTAssertNil(reloadedSnapshot.snapshot.nodesByFileID[replacedFile.id])
        let maybeReloadedGraph = await engine.selectionGraph(rootEpoch: reloadedAccounting.rootEpoch)
        let reloadedGraph = try XCTUnwrap(maybeReloadedGraph)
        let reloadedStaleDisposition = await reloadedGraph.revalidate(
            replacedSnapshot.receipt,
            affectedFileIDs: [replacedFile.id]
        )
        XCTAssertEqual(reloadedStaleDisposition, .invalid(.rootEpochMismatch))

        // Cold reload reuses the verified content-addressed artifact instead of re-extracting.
        XCTAssertEqual(
            fixture.builtSourceTexts.values.count(where: { $0.contains("FreshBetaProps") }),
            replacementExtractionCount
        )

        // Case (d): unload arriving while the original cleanup is still registered, with another
        // non-terminal detach interposed in between. A retained path invalidation holds the
        // original cleanup open; suspending generation then detaches again, cancelling the
        // authority recovery and taking the revoked epoch's engine with it. That interposed work
        // has to be ordered after the original cleanup rather than dropped onto it, and the unload
        // that follows finds no session, launch, eligibility record or recovery flight left — only
        // the cleanup chain that now owns the epoch — yet still has to terminalize it.
        let reloadedEpoch = reloadedAccounting.rootEpoch
        let pathFlightGate = TestReleaseFence(name: "retained path invalidation flight")
        await store.setCodemapPathInvalidationStageHandlerForTesting { _, _, _ in
            await pathFlightGate.enterAndWait()
        }
        let retainedPathInvalidation = Task {
            await store.replayObservedFileSystemDeltas(
                rootID: reloaded.id,
                deltas: [.fileModified("src/App.ts", Date())]
            )
        }
        addTeardownBlock {
            pathFlightGate.release()
            await retainedPathInvalidation.value
        }
        let pathFlightEntered = await pathFlightGate.waitUntilEntered(timeout: 30)
        XCTAssertTrue(pathFlightEntered)
        await store.setCodemapPathInvalidationStageHandlerForTesting(nil)

        let overlapReplacementRoot = try workspace.makeSiblingRoot(named: "overlap-replacement")
        try workspace.write(
            "export interface FreshBetaProps {\n  id: string;\n}\n",
            to: "src/App.ts",
            in: overlapReplacementRoot
        )
        try workspace.replaceRootDirectory(with: overlapReplacementRoot)
        _ = try await store.queryCodemapStructureGraphs(
            seedFileIDs: [reloadedFile.id],
            direction: nil,
            maximumDepth: 1,
            budget: Self.graphOnlyStructureBudget,
            rootScope: .allLoaded
        )

        // Suspension is the interposed non-terminal detach. It reaches the store whether or not
        // the authority replacement above has already been accepted, and in both orderings it
        // leaves the epoch registered with the engine and no session holding it.
        let suspension = await store.setCodemapGenerationSuspended(
            rootID: reloaded.id,
            suspended: true
        )
        XCTAssertEqual(suspension, .changed)

        async let overlappedUnload: Void = store.unloadRoot(id: reloaded.id)
        pathFlightGate.release()
        await overlappedUnload
        await retainedPathInvalidation.value
        let afterOverlappedUnload = await engine.capabilitySnapshotForTesting()
        XCTAssertEqual(afterOverlappedUnload.activeRecordCount, 0)
        XCTAssertEqual(
            afterOverlappedUnload.historicalRecordCount,
            2,
            "Unload after an interposed detach must still terminalize the replaced root epoch"
        )

        // Case (e): unload after the cleanup chain has fully drained. Suspension detaches the
        // engine while the root stays loaded, so once that chain deregisters no session, flight,
        // recovery or eligibility record names the epoch at all — yet the engine still holds it,
        // including the capability record whose release writes the epoch's tombstone.
        let quiescedRoot = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock { await store.unloadRoot(id: quiescedRoot.id) }
        // Pause is now a durable path preference, not an epoch-local flag. This new
        // lifetime must explicitly resume before exercising the quiesced cleanup case.
        let restoredPause = await store.codemapRootStatusSnapshot(rootID: quiescedRoot.id)
        XCTAssertEqual(restoredPause?.isGenerationSuspended, true)
        let resumedQuiescedRoot = await store.setCodemapGenerationSuspended(
            rootID: quiescedRoot.id, suspended: false
        )
        XCTAssertEqual(resumedQuiescedRoot, .changed)
        _ = try await waitForGraphCompletion(engine: engine, rootID: quiescedRoot.id)
        let beforeQuiescedUnload = await engine.capabilitySnapshotForTesting()
        XCTAssertEqual(beforeQuiescedUnload.activeRecordCount, 1)
        let quiescedSuspension = await store.setCodemapGenerationSuspended(
            rootID: quiescedRoot.id,
            suspended: true
        )
        XCTAssertEqual(quiescedSuspension, .changed)
        // Returns only after the cleanup flight registered by that suspension has drained and
        // deregistered, so the unload below starts from a root with no outstanding codemap work.
        await store.fenceCodemapAuthorityForCheckoutMutation(rootIDs: [quiescedRoot.id])
        await store.unloadRoot(id: quiescedRoot.id)
        let afterQuiescedUnload = await engine.capabilitySnapshotForTesting()
        XCTAssertEqual(afterQuiescedUnload.activeRecordCount, 0)
        XCTAssertEqual(
            afterQuiescedUnload.historicalRecordCount,
            3,
            "Unload after the cleanup chain drained must still terminalize the suspended root epoch"
        )
        XCTAssertEqual(fixture.codeMapGitProcessAttempts.values, [])
    }

    func testUnrelatedGitIndexChurnDoesNotRestartGraphPage() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = try repository.makeRepository(
            named: "root",
            files: [
                "Sources/First.swift": "struct First {}\n",
                "Sources/Second.swift": "struct Second {}\n"
            ]
        )
        let indexURL = rootURL.appendingPathComponent(".git/index")
        let authorityCaptures = CodemapLockedValues<Int>()
        let fixture = try CodemapStoreFixture(
            name: #function,
            capabilityHooks: WorkspaceCodemapRootCapabilityServiceHooks(
                afterFirstAuthorityCapture: {
                    let shouldChurn = !authorityCaptures.values.isEmpty
                    authorityCaptures.append(1)
                    if shouldChurn {
                        try? FileManager.default.setAttributes(
                            [.modificationDate: Date()],
                            ofItemAtPath: indexURL.path
                        )
                    }
                }
            )
        )
        let store = fixture.makeStore()
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }

        let engine = try fixture.runtime().bindingEngine()
        let rootAccounting = try await waitForGraphCompletion(
            engine: engine,
            rootID: loaded.id
        )

        XCTAssertEqual(rootAccounting.phase, .complete)
        XCTAssertEqual(rootAccounting.retryAttempt, 0)
        XCTAssertNil(rootAccounting.retry)
        XCTAssertEqual(rootAccounting.progress.counts.processedCandidateCount, 2)
        XCTAssertGreaterThan(authorityCaptures.values.count, 1)
        let accounting = await engine.accounting()
        XCTAssertEqual(accounting.counters.graphIndexRetries, 0)
    }

    func testNestedRepositoryGraphUsesValidatedWorktreeBytesAndCompletesWithoutRetry() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let relativePath = "Nested/Sources/Feature.swift"
        let rootURL = try repository.makeRepository(
            named: "outer",
            files: [relativePath: "struct OuterBlobOnly { let value: Int }\n"]
        )
        let nestedRoot = rootURL.appendingPathComponent("Nested", isDirectory: true)
        try repository.initializeRepository(at: nestedRoot)
        try repository.write(
            "struct NestedWorktreeOnly { let value: Int }\n",
            to: "Sources/Feature.swift",
            at: nestedRoot
        )
        try repository.stage("Sources/Feature.swift", at: nestedRoot)
        try repository.commit("Nested worktree content", at: nestedRoot)

        let outerBlob = try repository.runGit(["show", "HEAD:\(relativePath)"], at: rootURL)
        let worktreeBytes = try String(
            contentsOf: rootURL.appendingPathComponent(relativePath),
            encoding: .utf8
        )
        XCTAssertTrue(outerBlob.contains("OuterBlobOnly"))
        XCTAssertTrue(worktreeBytes.contains("NestedWorktreeOnly"))

        let fixture = try CodemapStoreFixture(name: #function)
        let store = fixture.makeStore()
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }

        let files = await store.files(inRoot: loaded.id)
        let nestedFile = try XCTUnwrap(files.first {
            $0.standardizedRelativePath == relativePath
        })
        let engine = try fixture.runtime().bindingEngine()
        let rootAccounting = try await waitForGraphCompletion(
            engine: engine,
            rootID: loaded.id
        )

        XCTAssertEqual(rootAccounting.phase, .complete)
        XCTAssertEqual(rootAccounting.retryAttempt, 0)
        XCTAssertNil(rootAccounting.retry)
        XCTAssertNotNil(rootAccounting.progress.catalogCompletion)
        XCTAssertEqual(rootAccounting.progress.counts.transientCount, 0)
        XCTAssertEqual(rootAccounting.progress.counts.terminalExcludedCount, 0)

        let accounting = await engine.accounting()
        XCTAssertEqual(accounting.counters.graphIndexRetries, 0)
        let maybeGraph = await engine.selectionGraph(rootEpoch: rootAccounting.rootEpoch)
        let graph = try XCTUnwrap(maybeGraph)
        let pinned: WorkspaceCodemapGraphPinnedSnapshot
        switch await graph.latestSnapshot() {
        case let .ready(snapshot):
            pinned = snapshot
        case .pending:
            return XCTFail("Completed graph index should publish a graph snapshot")
        case let .revoked(reason):
            return XCTFail("Completed graph index should not be revoked: \(reason)")
        }

        XCTAssertTrue(pinned.snapshot.coverage.isComplete)
        XCTAssertEqual(pinned.snapshot.coverage.pendingCount, 0)
        XCTAssertEqual(pinned.snapshot.coverage.terminalExcludedCount, 0)
        let node = try XCTUnwrap(pinned.snapshot.nodesByFileID[nestedFile.id])
        XCTAssertTrue(node.contribution.sortedUniqueDefinitions.contains("NestedWorktreeOnly"))
        XCTAssertFalse(node.contribution.sortedUniqueDefinitions.contains("OuterBlobOnly"))
        guard case .contributed = pinned.snapshot.slotsByFileID[nestedFile.id]?.state else {
            return XCTFail("Nested source should contribute to the completed graph")
        }
        XCTAssertFalse(pinned.snapshot.slotsByFileID.values.contains { slot in
            if case .terminalExcluded(.repositoryBoundary) = slot.state { return true }
            return false
        })
        XCTAssertTrue(fixture.builtSourceTexts.values.contains { $0.contains("NestedWorktreeOnly") })
        XCTAssertFalse(fixture.builtSourceTexts.values.contains { $0.contains("OuterBlobOnly") })
    }

    /// Presentation readiness does not imply that the graph has committed its publication.
    /// Wait for the captured overlay generation, not for particular symbols or full coverage:
    /// a pending or incorrect slot at that generation must still fail the caller's assertions.
    private func snapshotAfterOverlayPublication(
        engine: WorkspaceCodemapBindingEngine,
        overlay: WorkspaceCodemapLiveOverlay,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async throws -> WorkspaceCodemapGraphPinnedSnapshot {
        let maybeGraph = await engine.selectionGraph(rootEpoch: rootEpoch)
        let graph = try XCTUnwrap(maybeGraph)
        // Subscribe before capturing the target so its commit cannot be missed.
        let events = await graph.statusUpdates()
        let maybeTarget = await overlay.graphContributionGeneration(rootEpoch: rootEpoch)
        let target = try XCTUnwrap(maybeTarget)
        let published = XCTestExpectation(description: "graph applies captured overlay generation")
        let snapshots = CodemapLockedValues<WorkspaceCodemapGraphPinnedSnapshot>()
        let observer = Task {
            for await status in events {
                if status.revocationReason != nil {
                    published.fulfill()
                    return
                }
                guard status.appliedGeneration >= target else { continue }
                if case let .ready(snapshot) = await graph.latestSnapshot() {
                    snapshots.append(snapshot)
                }
                published.fulfill()
                return
            }
        }
        defer { observer.cancel() }
        await fulfillment(of: [published], timeout: 10)
        return try XCTUnwrap(snapshots.values.last)
    }

    private func waitForGraphCompletion(
        engine: WorkspaceCodemapBindingEngine,
        rootID: UUID,
        timeout: Duration = .seconds(120),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> WorkspaceCodemapBindingEngineGraphIndexRootAccounting {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            let accounting = await engine.accounting()
            if let root = accounting.graphIndexRoots.first(where: { $0.rootEpoch.rootID == rootID }),
               root.phase == .complete
            {
                return root
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let roots = await engine.accounting().graphIndexRoots
        let states = roots.map { "phase=\($0.phase) retries=\($0.retryAttempt)" }
        XCTFail("Graph completion timed out: \(states)", file: file, line: line)
        throw GraphWaitError.timedOut
    }

    private func requireReadySnapshot(
        engine: WorkspaceCodemapBindingEngine,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async throws -> WorkspaceCodemapGraphPinnedSnapshot {
        let maybeGraph = await engine.selectionGraph(rootEpoch: rootEpoch)
        let graph = try XCTUnwrap(maybeGraph)
        switch await graph.latestSnapshot() {
        case let .ready(snapshot):
            return snapshot
        case .pending:
            throw GraphWaitError.snapshotPending
        case let .revoked(reason):
            throw GraphWaitError.snapshotRevoked(String(describing: reason))
        }
    }

    /// Waits for a ready snapshot of the newest graph installed for `rootEpoch` that satisfies
    /// `matching`. Same-epoch authority replacement installs a new graph, so the lookup is repeated
    /// on every attempt rather than pinned once.
    private func waitForReadySnapshot(
        engine: WorkspaceCodemapBindingEngine,
        rootEpoch: WorkspaceCodemapRootEpoch,
        _ description: String,
        timeout: TimeInterval = 30,
        matching: @escaping @Sendable (WorkspaceCodemapGraphPinnedSnapshot) -> Bool
    ) async throws -> WorkspaceCodemapGraphPinnedSnapshot {
        let matched = CodemapLockedValues<WorkspaceCodemapGraphPinnedSnapshot>()
        try await AsyncTestWait.waitUntil(description, timeout: timeout) {
            guard let graph = await engine.selectionGraph(rootEpoch: rootEpoch),
                  case let .ready(snapshot) = await graph.latestSnapshot(),
                  matching(snapshot)
            else { return false }
            matched.append(snapshot)
            return true
        }
        return try XCTUnwrap(matched.values.last)
    }

    /// Drives the ordinary structure/preview consumer until it renders matching text. Serving
    /// paths are what re-resolve a root after its authority is replaced, so the wait exercises the
    /// production route rather than polling an idle graph.
    private func waitForRenderedStructure(
        store: WorkspaceFileContextStore,
        rootID: UUID,
        relativePath: String,
        _ description: String,
        timeout: TimeInterval = 30,
        matching: @escaping @Sendable (String) -> Bool
    ) async throws -> String {
        let matched = CodemapLockedValues<String>()
        try await AsyncTestWait.waitUntil(description, timeout: timeout) {
            let files = await store.files(inRoot: rootID)
            guard let file = files.first(where: { $0.standardizedRelativePath == relativePath })
            else { return false }
            guard let presentation = try? await WorkspaceCodemapPresentationCoordinator(store: store)
                .presentation(
                    for: .exact(fileIDs: [file.id], completeRootSet: false),
                    rootScope: .allLoaded
                ),
                let text = presentation.renderedEntriesByFileID[file.id]?.text,
                matching(text)
            else { return false }
            matched.append(text)
            return true
        }
        return try XCTUnwrap(matched.values.last)
    }

    private func definitions(
        in snapshot: WorkspaceCodemapGraphPinnedSnapshot,
        fileID: UUID
    ) -> [String] {
        Self.definitions(in: snapshot, fileID: fileID)
    }

    private static func definitions(
        in snapshot: WorkspaceCodemapGraphPinnedSnapshot,
        fileID: UUID
    ) -> [String] {
        snapshot.snapshot.nodesByFileID[fileID]?.contribution.sortedUniqueDefinitions ?? []
    }

    /// Budget for direct committed-graph structure queries: the graph-only serving path that never
    /// issues interactive artifact demand.
    private static let graphOnlyStructureBudget = WorkspaceCodemapGraphQueryBudget(
        maximumTokenCount: 100_000,
        maximumNodeCount: 64,
        maximumEdgeCount: 256,
        maximumGraphByteCount: 1 << 20,
        graphEvidenceTokenCount: 0,
        renderTokenCount: 0
    )

    private static func filesystemAuthorityGeneration(
        _ token: WorkspaceCodemapRootAuthorityToken
    ) -> UInt64? {
        guard case let .filesystem(_, authorityGeneration) = token else { return nil }
        return authorityGeneration
    }
}

private final class EmptyRootPauseDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var pausedKeys: Set<String> = []

    override func bool(forKey defaultName: String) -> Bool {
        lock.withLock { pausedKeys.contains(defaultName) }
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        lock.withLock {
            if value { pausedKeys.insert(defaultName) } else { pausedKeys.remove(defaultName) }
        }
    }

    override func removeObject(forKey defaultName: String) {
        _ = lock.withLock { pausedKeys.remove(defaultName) }
    }
}

private enum GraphWaitError: Error {
    case timedOut
    case snapshotPending
    case snapshotRevoked(String)
}

/// Owned temporary workspace for plain, non-Git Code Map roots.
private final class PlainWorkspaceFixture: Sendable {
    let sandbox: URL
    let rootURL: URL

    init(name: String) throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlainWorkspaceFixture-\(name)-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        rootURL = sandbox.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    func makeSiblingRoot(named name: String) throws -> URL {
        let url = sandbox.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func write(_ contents: String, to relativePath: String, in root: URL? = nil) throws {
        let file = (root ?? rootURL).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }

    /// Replaces the loaded root with a different physical directory at the same path, which is a
    /// real binding change rather than ordinary content churn.
    func replaceRootDirectory(with replacement: URL) throws {
        let retired = sandbox.appendingPathComponent("retired-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: rootURL, to: retired)
        try FileManager.default.moveItem(at: replacement, to: rootURL)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: sandbox)
    }
}

private actor SiblingRootIndexReadGate {
    private var rootID: UUID?
    private var entered: XCTestExpectation?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func arm(rootID: UUID, entered: XCTestExpectation) {
        self.rootID = rootID
        self.entered = entered
    }

    func waitIfArmed(rootID: UUID) async {
        guard self.rootID == rootID else { return }
        entered?.fulfill()
        entered = nil
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        rootID = nil
        entered = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
