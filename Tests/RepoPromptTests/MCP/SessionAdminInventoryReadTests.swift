import Combine
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptTestSupport
import RepoPromptVCS
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class SessionAdminInventoryReadTests: XCTestCase {
    final class Flag {
        var value: Bool
        init(_ value: Bool) {
            self.value = value
        }
    }

    /// Exercises the production inventory source, not a replacement snapshot implementation.
    actor Scanner: HistorySessionScanning {
        var queries: [String?] = []
        var budgets: [HistoryRequestBudget] = []
        var cancelOnScan = false
        var workspaces: [HistoryWorkspaceScanResult] = []
        var directRecords: [UUID: AgentSessionMetadataRecord] = [:]
        var directQueries: [UUID] = []

        func setDirectRecords(_ records: [AgentSessionMetadataRecord]) {
            directRecords = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        }

        func capturedDirectQueries() -> [UUID] {
            directQueries
        }

        func locateSession(sessionID: UUID, requestBudget: HistoryRequestBudget) async throws -> HistoryDirectSessionLookup {
            directQueries.append(sessionID)
            budgets.append(requestBudget)
            if cancelOnScan { throw CancellationError() }
            let location = directRecords[sessionID].map {
                HistoryDirectSessionLocation(record: $0, workspaceName: "Exact history", workspaceDir: URL(fileURLWithPath: "/tmp/inventory-direct"))
            }
            return HistoryDirectSessionLookup(location: location, diagnostics: [], isComplete: true)
        }

        func setWorkspaces(_ value: [HistoryWorkspaceScanResult]) {
            workspaces = value
        }

        func setCancellation() {
            cancelOnScan = true
        }

        func capturedQueries() -> [String?] {
            queries
        }

        func capturedBudgets() -> [HistoryRequestBudget] {
            budgets
        }

        func scanWorkspaces(matching workspace: String?, requestBudget: HistoryRequestBudget) async throws -> HistoryInventoryScan {
            queries.append(workspace)
            budgets.append(requestBudget)
            if cancelOnScan { throw CancellationError() }
            return HistoryInventoryScan(workspaces: workspaces)
        }

        func scanAllWorkspaces() async throws -> [HistoryWorkspaceScanResult] {
            XCTFail("inventory must use the budget-aware scanner seam")
            return []
        }

        func scanAllWorkspacesRefreshing() async throws -> [HistoryWorkspaceScanResult] {
            []
        }

        nonisolated func sessionsMatchingFilters(
            _: [HistoryWorkspaceScanResult], workspace _: String?, agentKind _: String?, model _: String?,
            filePath _: String?, from _: Date?, to _: Date?
        ) -> [HistoryFilteredSessionRecord] {
            []
        }

        func loadTranscriptForSearch(sessionID _: UUID, workspaceDir _: URL) async throws -> AgentTranscript {
            throw CancellationError()
        }

        func transcriptDerivedFieldsAreStale(
            for _: AgentSessionMetadataRecord, sessionID _: UUID, workspaceDir _: URL
        ) async -> Bool {
            false
        }
    }

    func grant(
        runtime: DelegationScopeRuntime, caller: UUID, kind: DomainDelegationScopeKind
    ) throws -> DomainDelegationScopeRecord {
        let request = try runtime.requestScope(
            requesterSessionID: caller, requesterTabID: UUID(), kind: kind,
            capabilities: [.observe, .organize], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        return try runtime.approve(requestID: request.id).get()
    }

    final class Handler: AgentSessionAdministrationOperationHandler {
        let operations: Set<DomainAgentSessionTargetOperation>
        var performed = false
        var targets: [UUID] = []
        init(_ operations: Set<DomainAgentSessionTargetOperation> = [.adminRename]) {
            self.operations = operations
        }

        func perform(_ batch: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
            performed = true
            targets = batch.request.targetSessionIDs
            return .object(["result": .string("ok")])
        }
    }

    final class FailureSource: AgentSessionInventorySource {
        var afterRead: () -> Void = {}
        func snapshot() async -> DomainAgentSessionInventorySnapshot {
            .init(records: [], edges: [], isComplete: false)
        }

        func snapshot(read _: AgentSessionInventoryRead) async throws -> DomainAgentSessionInventorySnapshot {
            afterRead()
            throw AgentSessionInventoryReadFailure.budgetExceeded
        }
    }

    final class LoadedProjectionSource: AgentSessionInventorySource {
        let source: LiveAgentSessionInventorySource?
        let records: [DomainAgentSessionInventoryRecord]
        let edges: [DomainAgentSessionInventoryEdge]
        var unresolvedSessions: [UUID: String] = [:]

        init(
            source: LiveAgentSessionInventorySource? = nil,
            records: [DomainAgentSessionInventoryRecord], edges: [DomainAgentSessionInventoryEdge] = []
        ) {
            self.source = source
            self.records = records
            self.edges = edges
        }

        func snapshot() async -> DomainAgentSessionInventorySnapshot {
            .init(records: records, edges: edges, isComplete: false, unresolvedSessions: unresolvedSessions)
        }

        func snapshot(read: AgentSessionInventoryRead) async throws -> DomainAgentSessionInventorySnapshot {
            if let source {
                let snapshot = try await source.snapshot(read: read)
                return .init(records: records, edges: snapshot.edges, isComplete: snapshot.isComplete)
            }
            return .init(
                records: records.filter { read.sessionIDs?.contains($0.sessionID) ?? true },
                edges: edges, isComplete: false, unresolvedSessions: unresolvedSessions
            )
        }
    }

    final class ProjectionClock: @unchecked Sendable {
        let startedAt = ContinuousClock().now
        let lock = NSLock()
        var calls = 0
        let stopAt: Int
        let cancels: Bool

        init(stopAt: Int, cancels: Bool = false) {
            self.stopAt = stopAt
            self.cancels = cancels
        }

        func now() -> ContinuousClock.Instant {
            let stopped = lock.withLock {
                calls += 1
                return calls >= stopAt
            }
            if stopped, cancels { withUnsafeCurrentTask { $0?.cancel() } }
            return stopped && !cancels ? startedAt + .seconds(2) : startedAt
        }

        func budget() -> HistoryRequestBudget {
            HistoryRequestBudget(
                startedAt: startedAt, deadline: startedAt + .seconds(1), maxTurns: 1000,
                yieldEveryTurns: 64, maxIndexBytes: 1_000_000, maxIndexFileBytes: 1_000_000,
                maxTranscriptBytes: 1_000_000, maxTranscriptFileBytes: 1_000_000,
                nowProvider: { self.now() }
            )
        }
    }

    func projectionWorkspace(count: Int) -> HistoryWorkspaceScanResult {
        let workspaceID = UUID()
        let records = (0 ..< count).map { index in
            AgentSessionMetadataRecord(
                id: UUID(), filename: "\(index).json", workspaceID: workspaceID, composeTabID: nil,
                name: "Record \(index)", savedAt: Date(), lastUserMessageAt: nil, itemCount: 0,
                transcriptProjectionCounts: nil, hasUnknownConversationContent: false,
                agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
                lastRunStateRaw: nil, autoEditEnabled: false, parentSessionID: nil,
                isMCPOriginated: false, serializationVersion: nil, observedFileSize: nil,
                observedFileModificationDate: nil, lastIndexedAt: Date()
            )
        }
        return HistoryWorkspaceScanResult(
            workspaceDir: URL(fileURLWithPath: "/tmp/inventory-projection-fixture"),
            workspaceName: "Projection", workspaceID: workspaceID, records: records,
            indexReadFailed: false, indexSchemaVersion: nil
        )
    }

    @MainActor
    final class LoadedWindowFixture {
        let window: WindowState
        let runtime: MCPDomainRuntime
        let directory: URL
        let ownsRuntime: Bool
        var carriers: WorkspaceModel?
        var indexEntries: [UUID: AgentSessionIndexEntry] = [:]

        private func indexOwner(workspaceID: UUID) async throws -> AgentModeViewModel.SessionIndexOwner {
            let viewModel = window.agentModeViewModel
            // Injected view models use a legacy fixture host without workspace adoption observers.
            guard viewModel.canonicalWorkspaceHostPreparation != nil else {
                return viewModel.sessionIndexStore.latestSessionIndexOwner
                    .flatMap { $0.workspaceID == workspaceID ? $0 : nil }
                    ?? .init(workspaceID: workspaceID, activationEpoch: 1)
            }

            let adopted = await viewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceID)
            let owner = try XCTUnwrap(
                adopted ? viewModel.currentPaneOwner : nil,
                "Fixture must adopt workspace \(workspaceID) before installing carrier metadata"
            )
            await viewModel.test_waitForSessionListCacheRefresh()
            return try XCTUnwrap(
                owner.workspaceID == workspaceID && viewModel.currentPaneOwner == owner && !viewModel.isAwaitingWorkspaceAdoption ? owner : nil,
                "Fixture must retain the adopted workspace owner through its index refresh"
            )
        }

        private func installIndexSnapshot(owner: AgentModeViewModel.SessionIndexOwner, workspace: WorkspaceModel) {
            let viewModel = window.agentModeViewModel
            viewModel.test_installSessionIndexSnapshot(indexEntries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
            if viewModel.canonicalWorkspaceHostPreparation != nil {
                // Keep later workspace switches on the real workspace manager's identity.
                viewModel.test_setActiveWorkspaceIDForSessionIndex(nil)
                XCTAssertFalse(viewModel.isAwaitingWorkspaceAdoption, "Fixture metadata must preserve workspace adoption")
            }
        }

        /// Install a value-only census fixture after all asynchronous window activation work.
        /// An earlier window's unpublished test projection can otherwise be refreshed while
        /// the next fixture is being activated. No production inventory read is mocked here.
        func installCarriers() async throws {
            let expected = try XCTUnwrap(carriers)
            let owner = try await indexOwner(workspaceID: expected.id)
            let manager = window.workspaceManager
            let catalog = manager.workspaces.map { "\($0.id):ephemeral=\($0.isEphemeral)" }
            var current = try XCTUnwrap(
                manager.activeWorkspace,
                "window=\(window.windowID) closing=\(window.isClosing) activeID=\(String(describing: manager.activeWorkspaceID)) established=\(manager.hasEstablishedWorkspaceSelectionForTesting) expected=\(expected.id) catalog=\(catalog)"
            )
            XCTAssertEqual(current.id, expected.id, "fixture activation must still own its workspace")
            guard current.id == expected.id else { throw AgentSessionInventoryReadFailure.incomplete(.sessionsChangedDuringRead) }
            current.composeTabs = expected.composeTabs
            current.stashedTabs = expected.stashedTabs
            current.activeComposeTabID = expected.activeComposeTabID
            let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == current.id })
            window.workspaceManager.workspaces[index] = current
            window.promptManager.loadComposeTabsFromWorkspace(current, syncPromptText: true)
            installIndexSnapshot(owner: owner, workspace: current)
        }

        /// These carriers belong to a live window. Capture through its save owner so a
        /// deferred UI publication is recaptured instead of racing a caller-local proposal.
        ///
        /// Activation also schedules a post-switch Git-data root load. Its root expansion marks
        /// the workspace dirty and reaches the stored tab (`expandedFolders`) only on a later
        /// publication, without another version bump. If it lands during save preparation it
        /// is a second pending edit, and a fixture that deliberately spends the save's single
        /// retry on its own edit then exhausts it. Join the activation's load, and the main-queue
        /// work it scheduled, so this capture starts from a settled foreground.
        func persistActiveCarriers() async throws -> URL {
            let manager = window.workspaceManager
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            manager.markWorkspaceDirty()
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspace.id, source: WorkspaceSaveSource("inventoryFixture")
            )
            let persistedID: UUID? = if case let .persisted(workspaceID, _) = outcome {
                workspaceID
            } else {
                nil
            }
            XCTAssertEqual(try XCTUnwrap(persistedID, "Fixture save must persist: \(outcome)"), workspace.id)
            return manager.workspaceFileURL(for: workspace)
        }

        init(window: WindowState, runtime: MCPDomainRuntime, directory: URL, ownsRuntime: Bool = true) {
            self.window = window
            self.runtime = runtime
            self.directory = directory
            self.ownsRuntime = ownsRuntime
        }

        static func make(
            activeID: UUID, parentID: UUID?, stashedID: UUID? = nil,
            agentFactory: WindowStateCompositionFactory.AgentModeViewModelFactory? = nil,
            processRuntime: MCPDomainRuntime? = nil, commitCarriersBeforeActivation: Bool = false
        ) async throws -> LoadedWindowFixture {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-loaded-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // WindowState() is the legacy/no-runtime composition in these headless tests.
            // Persistent creation requires an explicitly started app authority; give this
            // fixture its own bounded storage and lifecycle rather than weakening that guard.
            let runtime = processRuntime ?? MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "inventory-loaded-\(UUID())",
                storageDirectory: directory.appendingPathComponent("runtime"),
                workspaceStorageDirectory: directory.appendingPathComponent("Workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            if processRuntime == nil { try await runtime.start() }
            let window = if let agentFactory {
                WindowState(
                    agentModeViewModelFactory: agentFactory,
                    contextBuilderProviderFactory: { _, _, _, _ in AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1) },
                    domainRuntime: runtime
                )
            } else { WindowState(domainRuntime: runtime) }
            let fixture = LoadedWindowFixture(window: window, runtime: runtime, directory: directory, ownsRuntime: processRuntime == nil)
            window.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                print("WORKSPACE_SAVE_CONFLICT \(fields.sorted { $0.key < $1.key })")
            }
            WindowStatesManager.shared.registerWindowState(window)
            do {
                await window.workspaceManager.awaitInitialized()
                let active = ComposeTabState(name: "Loaded", activeAgentSessionID: activeID)
                let stashed = stashedID.map { ComposeTabState(name: "Stashed", activeAgentSessionID: $0) }
                // Publish the blank workspace through this fixture's own runtime. The
                // presentation creation API derives a new path from process-wide preferences,
                // which may still describe another test fixture's workspace storage.
                var blank = WorkspaceModel(name: "Inventory loaded \(activeID)", repoPaths: [], isSavedWorkspace: true)
                let root = runtime.configuration.workspaceStorageDirectory
                let manager = window.workspaceManager
                let file = manager.workspaceFileURL(for: blank, baseRoot: root)
                blank.customStoragePath = file.deletingLastPathComponent()
                let authority = DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore, windowID: window.windowID, metadataPathPolicy: runtime.configuration.metadataPathPolicy
                )
                let published = try await authority.create(blank, fileURL: file)
                _ = try XCTUnwrap(published.disposition == .applied ? published : nil, "Fixture creation failed: \(published.diagnostic ?? "")")
                let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await projection.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                var workspace = try XCTUnwrap(manager.workspace(withID: blank.id))
                workspace.composeTabs = [active]
                workspace.stashedTabs = stashed.map { [StashedTab(tab: $0)] } ?? []
                workspace.activeComposeTabID = active.id
                if commitCarriersBeforeActivation {
                    fixture.carriers = workspace
                    let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: window.windowID)
                    let saved = try await authority.save(
                        workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace),
                        expectedWorkspaceRevision: nil, expectedContentDigest: nil
                    )
                    guard saved.disposition == .applied else { throw DomainWorkspaceAuthorityOperationError(outcome: saved) }
                    _ = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(
                            id: activeID, workspaceID: workspace.id, composeTabID: active.id, name: "Targeted child",
                            agentKind: AgentProviderKind.claudeCode.rawValue, agentModel: "", parentSessionID: parentID,
                            isMCPOriginated: parentID != nil
                        ), for: workspace
                    )
                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                }
                let switched = await window.workspaceManager.reactivateWorkspaceAfterReplacement(workspace, reason: "inventoryLoadedTreeTest")
                XCTAssertEqual(switched, .switched)
                let owner = try await fixture.indexOwner(workspaceID: workspace.id)
                if commitCarriersBeforeActivation {
                    let vm = window.agentModeViewModel
                    let session = await vm.ensureSessionReady(tabID: active.id, expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(session.permitsBoundOperationAndSave)
                    XCTAssertEqual(session.activeAgentSessionID, activeID)
                    XCTAssertEqual(session.parentSessionID, parentID)
                    return fixture
                }
                // Activation reloads the manager's canonical projection; it does not publish
                // arbitrary fields from the caller's local workspace value. Install carriers
                // after activation has settled, rather than assuming that value was accepted.
                var current = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                current.composeTabs = workspace.composeTabs
                current.stashedTabs = workspace.stashedTabs
                current.activeComposeTabID = workspace.activeComposeTabID
                let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == current.id })
                window.workspaceManager.workspaces[index] = current
                window.promptManager.loadComposeTabsFromWorkspace(current, syncPromptText: true)
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.composeTabs.map(\.activeAgentSessionID), [activeID])
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.count, stashedID == nil ? 0 : 1)
                let entries = ([active] + (stashed.map { [$0] } ?? [])).map { tab in
                    var entry = AgentSessionIndexEntry(
                        id: tab.activeAgentSessionID!, tabID: tab.id, name: tab.name, savedAt: Date(),
                        itemCount: 0, autoEditEnabled: false, hasUnknownConversationContent: false,
                        isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
                    )
                    entry.lastRunStateRaw = "idle"
                    entry.parentSessionID = tab.activeAgentSessionID == activeID ? parentID : UUID()
                    if tab.activeAgentSessionID != activeID { entry.organizationalParentID = activeID }
                    return entry
                }
                fixture.carriers = current
                fixture.indexEntries = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
                fixture.installIndexSnapshot(owner: owner, workspace: current)
                return fixture
            } catch { await fixture.cleanup()
                throw error
            }
        }

        func cleanup() async {
            if !ownsRuntime, let carriers { _ = await window.workspaceManager.deleteWorkspaceAsync(carriers) }
            await window.agentModeViewModel.test_retireAndCancelFixture()
            WindowStatesManager.shared.unregisterWindowState(window)
            await window.workspaceManager.debugDrainScheduledSaves()
            await window.tearDown()
            if ownsRuntime {
                let shutdown = await runtime.shutdown()
                XCTAssertEqual(shutdown.finalLifecycle, .stopped)
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func assertTargetedChildLink(global: Bool, ownChild: Bool, revokeAfterLink: Bool = false, disableAfterLink: Bool = false) async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let caller = UUID(), target = UUID()
            let parent = ownChild ? caller : UUID()
            var fullAccess = global
            let appRuntime = AppDomainRuntimeComposition.shared.runtime
            let observerFixture = try await LoadedWindowFixture.make(
                activeID: caller, parentID: nil, processRuntime: appRuntime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await observerFixture.cleanup() }
            let targetFixture = try await LoadedWindowFixture.make(
                activeID: target, parentID: parent, processRuntime: appRuntime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await targetFixture.cleanup() }
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let previousGlobal = bridge.delegationScopes.isGlobalAutoApproveEnabled
            bridge.delegationScopes.isGlobalAutoApproveEnabled = { fullAccess }
            var decisions: [String] = []
            bridge.delegationScopes.test_scopeDecision = { _, text in decisions.append(text) }
            addTeardownBlock { @MainActor in
                bridge.test_afterTargetedLink = nil
                bridge.delegationScopes.test_scopeDecision = nil
                for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == caller {
                    bridge.delegationScopes.revoke(scopeID: scope.id)
                }
                bridge.delegationScopes.isGlobalAutoApproveEnabled = previousGlobal
            }
            for (fixture, id, parent) in [(observerFixture, caller, UUID?.none), (targetFixture, target, Optional(parent))] {
                let vm = fixture.window.agentModeViewModel
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                vm.test_refreshSessionListCache(for: workspace)
                await vm.test_waitForSessionListCacheRefresh()
                let entry = try XCTUnwrap(vm.ownerValidatedSessionIndex[id], "The real sidecar must refresh the owning index")
                XCTAssertEqual(entry.parentSessionID, parent)
            }
            let observerTab = try XCTUnwrap(observerFixture.carriers?.composeTabs.first)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(observerFixture.window.agentModeViewModel, tabID: observerTab.id)
            if revokeAfterLink {
                bridge.test_afterTargetedLink = {
                    if disableAfterLink { fullAccess = false
                        return
                    }
                    for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == caller {
                        bridge.delegationScopes.revoke(scopeID: scope.id)
                    }
                }
            }
            if !global, !ownChild {
                let targetTab = try XCTUnwrap(targetFixture.carriers?.composeTabs.first)
                let targetEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(targetFixture.window.agentModeViewModel, tabID: targetTab.id)
                let refusal = await bridge.addDelegatedMonitorLink(
                    observerEndpoint: endpoint,
                    targetEndpoint: targetEndpoint,
                    authorization: .init(isCurrent: { true })
                )
                XCTAssertEqual(refusal, .failed(.childSession), "OFF: another parent's child is not linkable without applicable consent")
            }
            if global, ownChild, !revokeAfterLink {
                // Both canonical writers remain exact while the sidebar has neither row.
                for (fixture, id) in [(observerFixture, caller), (targetFixture, target)] {
                    let vm = fixture.window.agentModeViewModel
                    let owner = try XCTUnwrap(vm.sessionIndexStore.sessionIndexOwner)
                    let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                    vm.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
                    XCTAssertNil(vm.ownerValidatedSessionIndex[id])
                }
            }
            let key = UUID().uuidString
            let response = await bridge.requestTargetedOversight(observer: endpoint, targetSessionID: target, message: revokeAfterLink ? "must not dispatch" : nil, idempotencyKey: key)
            if global {
                XCTAssertEqual(response.objectValue?["result"], .string(revokeAfterLink ? "partial" : "applied"), "\(response)")
                if revokeAfterLink {
                    XCTAssertEqual(response.objectValue?["code"], .string("scope_revoked"))
                    XCTAssertNotNil(response.objectValue?["link_id"]?.stringValue)
                    XCTAssertEqual(response.objectValue?["retryable"], .bool(false))
                    let replay = await bridge.requestTargetedOversight(observer: endpoint, targetSessionID: target, message: "must not dispatch", idempotencyKey: key)
                    XCTAssertEqual(replay, response, "A retry inspects the existing receipt, never starts the task again")
                }
            } else {
                XCTAssertEqual(response.objectValue?["result"], .string("approval_requested"))
                let before = await bridge.delegationActiveLink(observerSessionID: caller, targetSessionID: target)
                XCTAssertNil(before, "Neither parenthood nor a UUID bypasses the OFF-mode card")
                let requestID = try XCTUnwrap(response.objectValue?["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                _ = try bridge.delegationScopes.approve(requestID: requestID).get()
                try await AsyncTestWait.waitUntil("approved child link outcome") { decisions.contains { $0.contains("linked;") || $0.contains("link_refused") } }
            }
            if !revokeAfterLink {
                let link = await bridge.delegationActiveLink(observerSessionID: caller, targetSessionID: target)
                XCTAssertNotNil(link)
            }
        }
    }

    func humanSessionFactory(
        _ controller: MonitorFakeNativeController, onStart: @escaping @MainActor () -> Void
    ) -> WindowStateCompositionFactory.AgentModeViewModelFactory {
        { windowID, prompt, manager, server in
            let vm = AgentModeViewModel(
                testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                codexControllerFactory: { _, _, _, _, _, _ in fatalError("No Codex") },
                claudeControllerFactory: { _, _, _, _ in
                    onStart()
                    return controller
                },
                mcpServerEnabler: { true }, testMCPServer: server,
                testWorkspaceFileContextStore: prompt.workspaceFileContextStore
            )
            vm.promptManager = prompt
            vm.workspaceManager = manager
            return vm
        }
    }

    func verifyPendingChildWithdrawal(
        reader: AgentWindowSessionProjection, owner: AgentSessionRuntimeStore.Writer,
        actions: AgentWindowSessionActions, window: WindowState
    ) async throws {
        let store = window.agentModeViewModel.ui.sharedSession
        let original = store.resolveActions
        let session = owner.session
        let savedDraft = session.draftText
        var producer: AgentComposerStartCancellation?
        defer {
            store.resolveActions = original
            producer?.releaseProducer()
        }
        // Keep a real start claimed without allowing the provider to begin. The reader handles
        // acceptance and the normal Stop path owns withdrawal and restoration.
        store.resolveActions = { identity, tabID in
            guard identity == owner.identity, tabID == session.tabID else { return nil }
            return AgentWindowSessionActions(submit: { text, editor in
                guard let editor, editor.isCurrent(for: session),
                      let command = try? owner.admitCommand().get(),
                      let target = owner.scope.submissions.programmaticTarget(command)
                else { return .blocked(message: "Missing start target") }
                let attempt = AgentComposerSubmitAttempt(
                    id: UUID(), target: target, inputRevision: 0, noticeRevision: 0,
                    rawDraftSnapshot: text, draftOrigin: .peerWindow
                )
                guard case let .claimed(claim) = owner.scope.submissions.claim(attempt, command: command)
                else { return .blocked(message: "Start could not claim the writer") }
                claim.cancellation.peerInput = editor
                claim.cancellation.admitProducer()
                producer = claim.cancellation
                owner.scope.submissions.release(claim)
                return .submitted
            }, stop: actions.stop)
        }
        reader.draft.text = "Unsent turn"
        let submitted = await reader.send(reader.draft.text)
        store.resolveActions = original
        XCTAssertEqual(submitted, .submitted)
        XCTAssertTrue(reader.draft.text.isEmpty)
        let pending = try XCTUnwrap(producer)
        try await AsyncTestWait.waitUntil("Stop can withdraw the pending turn") {
            reader.transcript.snapshot?.turn.cancellation.expectedPendingComposerAttemptID == pending.attemptID
        }
        reader.draft.text = "Follow up after handoff"
        let target = try XCTUnwrap(reader.transcript.snapshot?.turn.cancellation)
        let stopped = await reader.stop(target)
        XCTAssertTrue(stopped)
        XCTAssertTrue(pending.isWithdrawn)
        XCTAssertEqual(reader.draft.text, "Unsent turn\nFollow up after handoff")
        XCTAssertEqual(session.draftText, savedDraft)
    }

    func assertExactTargetFlow(placement: String, retirement: String = "revoke", checksConnectionChanges: Bool = false, duringRun: String? = nil, longWatch: Bool = false, terminalStatus: NativeAgentRuntimeTurnStatus = .completed, reconnectBeforeActivation: Bool = false, deferredFixturePublication: Bool = false, checksLookout: Bool = false) async throws {
        // This is the full-access OFF approval-card flow. Never inherit the machine's real setting.
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { false }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        try await MCPSharedServerTestLease.shared.withLease { _ in
            // Fresh IDs: reusing a real session's UUID (the original T30 report) collides with the
            // signed-in user's saved sessions and history on a developer machine.
            let requesterID = UUID()
            let targetID = UUID()
            let controller = MonitorFakeNativeController()
            var providerStarts = 0
            let observerController = MonitorFakeNativeController()
            let realCatalog = placement == "current"
            let network = ServerNetworkManager.shared
            var connections: [UUID: PersistentMCPTestEndpoint] = [:]
            var targetRoutingConnections: [UUID: UUID] = [:]
            var registrations: [MCPDomainToolRegistrationHandle] = []
            var registeredWindows: Set<Int> = []
            var connectionTasks: [Task<Void, Never>] = []
            var connectionErrors: [String] = []
            let catalogChanged = realCatalog ? expectation(description: "Production activation emits tools/list_changed on the real requester socket") : nil
            catalogChanged?.assertForOverFulfill = false
            @MainActor func registerCatalog(_ server: MCPServerViewModel, windowID: Int) async throws {
                if registeredWindows.insert(windowID).inserted {
                    let registration = try await AppDomainRuntimeComposition.shared.register(server.windowMCPToolCatalogService)
                    registrations.append(registration.handle)
                }
            }
            if realCatalog { try await AppGlobalMCPServiceComposition.shared.ensureRegistered() }
            await network.setEnabled(true)
            await controller.installOwnedRouteConnector { receipt in
                // Only the requester is a real socket peer; using the same XCTest PID for both
                // controllers lets that peer consume the fake target's one-shot policy.
                if targetRoutingConnections[receipt.policyID] != nil { return }
                XCTAssertTrue(receipt.usesExplicitProviderContext)
                let route = try XCTUnwrap(receipt.routeOwner)
                let resolution = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: targetID)
                let writer: AgentSessionRuntimeStore.Writer? = if case let .unique(writer) = resolution { writer } else { nil }
                let target = try XCTUnwrap(writer)
                XCTAssertTrue(target.scope.executableHost?.route === route)
                targetRoutingConnections[receipt.policyID] = try await MonitorFakeNativeController.installFixtureRoute(
                    receipt, tabID: target.session.tabID
                )
            }
            addTeardownBlock { @MainActor in
                for task in connectionTasks {
                    await task.value
                }
                for (runID, connection) in connections {
                    connection.client.close()
                    await connection.connectionManager.stop()
                    await network.debugRemoveConnection(connection.connectionID)
                    await network.clearExpectedAgentPID(getpid(), for: AgentProviderKind.claudeMCPClientID, runID: runID)
                    await network.clearClientConnectionPolicy(for: AgentProviderKind.claudeMCPClientID, runID: runID)
                }
                for connectionID in targetRoutingConnections.values {
                    await network.debugRemoveConnection(connectionID)
                }
                for handle in registrations {
                    await AppDomainRuntimeComposition.shared.unregister(handle)
                }
            }
            @MainActor func providerFactory(_ controller: MonitorFakeNativeController, catalogPeer: Bool = false, onStart: @escaping @MainActor () -> Void) -> WindowStateCompositionFactory.AgentModeViewModelFactory {
                { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in fatalError("This fixture must never launch Codex") },
                        claudeControllerFactory: { runID, _, windowID, _ in
                            onStart()
                            if realCatalog, catalogPeer {
                                connectionTasks.append(Task { @MainActor in
                                    do {
                                        try await registerCatalog(server, windowID: windowID)
                                        // The external controller is fake; its socket peer is the
                                        // actual XCTest PID. Policy, route proof and tools/list
                                        // admission below are real, not a catalog projection stub.
                                        await network.registerExpectedAgentPID(getpid(), for: AgentProviderKind.claudeMCPClientID, runID: runID)
                                        connections[runID] = try await PersistentMCPTestEndpoint.make(
                                            label: "oversee-resumed", networkManager: network,
                                            clientName: AgentProviderKind.claudeMCPClientID,
                                            useProductionAgentAdmission: true,
                                            requiredToolNames: [MCPWindowToolName.agentSessionLink],
                                            retryCatalogDiscoveryForRunID: runID
                                        )
                                    } catch {
                                        let history = await network.debugRunRoutingHistoryPayload(runID: runID, limit: 20)
                                        connectionErrors.append("window=\(windowID) run=\(runID): \(error); routing=\(history)")
                                    }
                                })
                            }
                            return controller
                        },
                        // Keep real pending-policy arming: native PID leases must not see a no-op installer.
                        mcpServerEnabler: { true }, testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    // This disposable provider has no MCP process to register a tools/list reply.
                    // Supply only its transport/catalog witness; real scope/link authority stays live.
                    if !realCatalog {
                        let connectionID = UUID()
                        vm.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { [weak vm] runID, _, tabID in
                            guard let vm, let endpoint = vm.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) else { return nil }
                            let token = AgentSessionLinkRunCatalogRouteToken(
                                runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                                routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                            )
                            vm.linkExecutionRuntime.agentSessionLinkPublishRunCatalogProjection(.init(
                                runID: runID, routeToken: token, projectionRevision: 1,
                                hasAgentSessionLink: true, hasAnyActiveLink: true
                            ), to: endpoint)
                            return token
                        }
                        vm.test_agentSessionLinkCurrentRunCatalogRouteToken = { [weak vm] token, tabID in
                            // The synchronous fence receives the tab ID, not the run ID.
                            vm?.sessions[tabID]?.runID == token.runID
                                && vm?.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) == token.observerEndpoint
                        }
                    }
                    return vm
                }
            }
            let appRuntime = AppDomainRuntimeComposition.shared.runtime
            let observerFixture = try await LoadedWindowFixture.make(activeID: requesterID, parentID: nil, agentFactory: providerFactory(observerController, catalogPeer: true, onStart: {}), processRuntime: appRuntime)
            let targetFixture = try await LoadedWindowFixture.make(activeID: targetID, parentID: nil, processRuntime: appRuntime)
            addTeardownBlock { @MainActor in
                await targetFixture.cleanup()
                await observerFixture.cleanup()
                WindowStatesManager.shared.attachAgentSessionLinkBridge()
            }
            try await observerFixture.installCarriers()
            try await targetFixture.installCarriers()
            let observerVM = observerFixture.window.agentModeViewModel
            let observerTab = try XCTUnwrap(observerFixture.carriers?.composeTabs.first)
            let observer = observerVM.session(for: observerTab.id)
            observer.selectedAgent = .claudeCode
            _ = try XCTUnwrap(observerVM.test_installPersistentSessionBinding(sessionID: requesterID, on: observer, updateWorkspaceMetadata: true))
            observer.hasLoadedPersistedState = true
            observer.recordRestorationAuthoritative(.persistedPayloadApplied)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(observerVM, tabID: observerTab.id)
            let targetVM = targetFixture.window.agentModeViewModel
            let manager = WindowStatesManager.shared
            var sourceWorkspacePreparations = 0
            let keys = KeyManager()
            let targetSettings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
            targetSettings.isClaudeCodeConnected = true
            manager.sessionLinkHost.test_savedHostProviderEnvironments[targetID] = .init(
                resources: .live(), settings: targetSettings,
                claudeControllerFactory: { _, _, _, _ in
                    providerStarts += 1
                    return controller
                }
            )
            addTeardownBlock { @MainActor in
                manager.sessionLinkHost.test_savedHostProviderEnvironments.removeValue(forKey: targetID)
                if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: targetID),
                   let host = writer.scope.executableHost, host.route.identity.kind == .independent
                {
                    let drain = host.beginFinalShutdown()
                    drain.startIfNeeded()
                    _ = await drain.wait(until: .now.advanced(by: .seconds(15)))
                }
            }
            observerFixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
            try await AsyncTestWait.waitUntil("in-memory Claude availability", timeout: 5) {
                targetSettings.agentAvailability.claudeCodeAvailable
                    && observerFixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
            }
            let targetTab = try XCTUnwrap(targetFixture.carriers?.composeTabs.first)
            let workspaceIndex = try XCTUnwrap(targetFixture.window.workspaceManager.workspaces.firstIndex { $0.id == targetFixture.carriers?.id })
            let workspace = targetFixture.window.workspaceManager.workspaces[workspaceIndex]
            // Unlike the read-only inventory fixtures, this test dispatches a real write. Publish
            // both carriers through the workspace owner so a save cannot reload their older disk tabs.
            let targetManager = targetFixture.window.workspaceManager
            let targetPrompt = targetFixture.window.promptManager
            let nextFixtureView: FilesTab = targetPrompt.storedActiveSubView == .selected ? .context : .selected
            var fixturePreparations = 0
            if deferredFixturePublication {
                targetManager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, _ in
                    guard workspaceID == workspace.id else { return }
                    fixturePreparations += 1
                    if fixturePreparations == 1 {
                        targetPrompt.setActiveFilesTab(nextFixtureView, source: .user)
                    } else {
                        targetManager.publishActiveComposeTabSnapshot(commitToMemory: true)
                    }
                }
            }
            defer { targetManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let sourceWorkspaceURL = try await targetFixture.persistActiveCarriers()
            targetManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            if deferredFixturePublication {
                XCTAssertEqual(fixturePreparations, 2, "The active save must recapture one pending UI edit")
                let saved = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: Data(contentsOf: sourceWorkspaceURL), fileURL: sourceWorkspaceURL
                )
                XCTAssertEqual(saved.composeTabs.first { $0.id == targetTab.id }?.activeSubView, nextFixtureView)
            }
            _ = try await observerFixture.persistActiveCarriers()
            if let prior = targetVM.sessions[targetTab.id] {
                prior.saveDebounceTask?.cancel()
                prior.persistedLoadTask?.cancel()
                await prior.persistedLoadTask?.value
            }
            let savedURL = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: targetID, workspaceID: workspace.id, composeTabID: targetTab.id, name: "Never visited idle target",
                agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
            ), for: workspace)
            addTeardownBlock { try? FileManager.default.removeItem(at: savedURL) }
            // Workspace activation can materialize the selected row. Remove only this disposable
            // runtime to reproduce the never-visited saved carrier, not a fake live endpoint.
            targetVM.test_removeSession(tabID: targetTab.id)
            if placement == "stashed" {
                // Exercise the real mutation owner rather than racing a caller-local stash
                // replacement against the domain workspace projection's save preparation.
                _ = await targetFixture.window.promptManager.stashTab(targetTab.id)
                let stashedWorkspace = try XCTUnwrap(targetFixture.window.workspaceManager.activeWorkspace)
                XCTAssertTrue(stashedWorkspace.stashedTabs.contains { $0.tab.id == targetTab.id })
                targetFixture.carriers = stashedWorkspace
                targetVM.test_removeSession(tabID: targetTab.id)
            } else if placement == "historical" {
                var placed = workspace
                placed.composeTabs[0].activeAgentSessionID = UUID()
                targetFixture.carriers = placed
                try await targetFixture.installCarriers()
                _ = try await targetFixture.persistActiveCarriers()
                targetVM.test_removeSession(tabID: targetTab.id)
            } else if placement == "inactive" {
                let created = try targetFixture.window.workspaceManager.createPersistentWorkspace(name: "Unrelated visible workspace", repoPaths: [])
                let other = try await created.publishedWorkspace()
                let switched = await targetFixture.window.workspaceManager.requestWorkspaceSwitch(to: other)
                XCTAssertEqual(switched, .switched)
                XCTAssertNotEqual(targetFixture.window.workspaceManager.activeWorkspaceID, workspace.id)
            }
            await targetFixture.window.workspaceManager.awaitOwnSavesForWindowClose()
            let sourceWorkspaceBytesBefore = try Data(contentsOf: sourceWorkspaceURL)
            targetFixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                sourceWorkspacePreparations += 1
            }
            let visibleWorkspaceBefore = try XCTUnwrap(targetFixture.window.workspaceManager.activeWorkspace)
            let windowIDsBefore = manager.allWindows.map(\.windowID)
            let focusedBefore = targetFixture.window.isCurrentlyFocused
            let selectedBefore = targetFixture.window.promptManager.activeComposeTabID
            let bridge = AgentSessionLinkRuntimeBridge.shared
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            // The production test launch can suppress continuity persistence. Use the fixture's
            // directory so this journey can assert that the real store retains the pair.
            let previousIntentStore = bridge.intentStore
            let continuityDirectory = observerFixture.directory.appendingPathComponent("continuity")
            let intentStore = AgentSessionOversightIntentStore(
                fileURL: continuityDirectory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: continuityDirectory.appendingPathComponent("Backups"), mode: .enabled
            )
            bridge.installIntentStore(intentStore)
            defer { bridge.installIntentStore(previousIntentStore) }
            let previousTimeout = bridge.test_overseeWatchTimeout
            var completedTimeouts = 0
            if longWatch {
                bridge.test_overseeWatchTimeout = { count in
                    completedTimeouts = count
                    // Exercise the authority's immediate timeout twice, then park on a real wait.
                    return count < 2 ? 0 : 60
                }
            }
            defer { bridge.test_overseeWatchTimeout = previousTimeout }
            var decisions: [String] = []
            bridge.delegationScopes.test_scopeDecision = { _, text in decisions.append(text) }
            let wasSuppressed = bridge.delegationScopes.test_suppressDecisionDelivery
            bridge.delegationScopes.test_suppressDecisionDelivery = false
            addTeardownBlock { @MainActor in
                bridge.delegationScopes.test_scopeDecision = nil
                bridge.delegationScopes.test_suppressDecisionDelivery = wasSuppressed
            }
            var service = BecomeOverseerMCPToolService(
                captureRequestMetadata: { .init(connectionID: UUID(), clientName: "exact-target-flow", windowID: endpoint.windowID) },
                resolveObserverEndpoint: { _ in endpoint }, isEnabled: { true }, bridge: bridge
            )
            if !realCatalog {
                service.prepareActivationCommit = { _, _ in .init(commitIfCurrent: { $0() }, invalidate: {}) }
            } else {
                try await registerCatalog(observerFixture.window.mcpServer, windowID: endpoint.windowID)
                let runID = UUID()
                observer.installRunID(runID)
                await network.installClientConnectionPolicy(
                    for: AgentProviderKind.claudeMCPClientID, windowID: endpoint.windowID,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                    reason: "Exact-target activation production route", ttl: 60,
                    tabID: endpoint.tabID, runID: runID, additionalTools: nil,
                    purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: false
                )
                await network.setEnabled(true)
                var initialConnection = try await PersistentMCPTestEndpoint.make(
                    label: "oversee-bootstrap", networkManager: network,
                    clientName: AgentProviderKind.claudeMCPClientID,
                    useProductionAgentAdmission: true,
                    requiredToolNames: [MCPWindowToolName.becomeOverseer]
                )
                if reconnectBeforeActivation {
                    let predecessor = initialConnection
                    let token = try XCTUnwrap(predecessor.connectionManager.capabilityToken)
                    initialConnection = try await PersistentMCPTestEndpoint.make(
                        label: "oversee-bootstrap-reconnected", networkManager: network,
                        clientName: AgentProviderKind.claudeMCPClientID,
                        useProductionAgentAdmission: true, sessionToken: token,
                        requiredToolNames: [MCPWindowToolName.becomeOverseer]
                    )
                    // Exercise real predecessor disconnect after successor admission, not a
                    // global policy reset. The successor's exact route must survive it.
                    predecessor.client.close()
                    await predecessor.connectionManager.stop()
                    await network.debugRemoveConnection(predecessor.connectionID)
                    let reconnectedRun = await network.debugCachedRunID(for: initialConnection.connectionID)
                    XCTAssertEqual(reconnectedRun, runID)
                    XCTAssertEqual(observerFixture.window.mcpServer.runRouteBindings.connectionID(forRunID: runID), initialConnection.connectionID)
                }
                connections[runID] = initialConnection
                initialConnection.client.observeNotifications { data in
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       object["method"] as? String == "notifications/tools/list_changed"
                    {
                        catalogChanged?.fulfill()
                    }
                }
            }
            @MainActor func executeOversee(_ args: [String: Value]) async throws -> Value {
                guard realCatalog else { return try await service.execute(args: args) }
                let connection = try XCTUnwrap(observer.runID.flatMap { connections[$0] })
                let arguments: [String: Any] = args.reduce(into: ["_rawJSON": true]) { result, entry in
                    if case let .string(text) = entry.value { result[entry.key] = text }
                }
                let response = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: arguments)
                let envelope = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let result = try XCTUnwrap(envelope["result"] as? [String: Any])
                XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let text = content.compactMap { $0["text"] as? String }.joined()
                return try JSONDecoder().decode(Value.self, from: Data(text.utf8))
            }
            let args: [String: Value] = ["session_id": .string(targetID.uuidString), "message": .string("say hi"), "idempotency_key": .string("T30-one-request")]
            let requested = try await executeOversee(args)
            if let catalogChanged { await fulfillment(of: [catalogChanged], timeout: 5) }
            guard case let .object(result) = requested, case let .string(rawID) = result["request_id"], let requestID = UUID(uuidString: rawID) else { return XCTFail("\(requested)") }
            let request = try XCTUnwrap(bridge.delegationScopes.request(id: requestID, requesterSessionID: requesterID))
            XCTAssertEqual(request.kind, .session(targetSessionID: targetID))
            XCTAssertEqual(request.capabilities, [.observe, .control, .restructure])
            XCTAssertEqual(providerStarts, 0)
            XCTAssertNil(targetVM.sessions[targetTab.id], "No provider or hydration before consent")
            if !realCatalog { _ = try await executeOversee(args) }
            XCTAssertEqual(bridge.delegationScopes.pendingRequests(forTab: endpoint.tabID, sessionID: requesterID).count, 1, "one card, no blind retry")
            if realCatalog, let runID = observer.runID, let initial = connections.removeValue(forKey: runID) {
                // The synthetic original turn is over while the human reviews the card. Do not
                // let its still-open XCTest-PID socket steal the next native run's one-shot policy.
                initial.client.close()
                await initial.connectionManager.stop()
                await network.debugRemoveConnection(initial.connectionID)
                await network.clearClientConnectionPolicy(for: AgentProviderKind.claudeMCPClientID, windowID: endpoint.windowID, runID: runID)
                await network.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
            }
            if duringRun == "revoke-after-delivery" {
                bridge.test_afterTargetedDelivery = {
                    for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == requesterID {
                        bridge.delegationScopes.revoke(scopeID: scope.id)
                    }
                }
                addTeardownBlock { @MainActor in bridge.test_afterTargetedDelivery = nil }
            }
            @MainActor func canonicalWriter() throws -> AgentSessionRuntimeStore.Writer {
                let resolution = AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: workspace.id, sessionID: targetID)
                let writer: AgentSessionRuntimeStore.Writer? = if case let .unique(writer) = resolution { writer } else { nil }
                return try XCTUnwrap(writer, "Expected the saved target's canonical writer")
            }
            let granted = try bridge.delegationScopes.approve(
                requestID: requestID, presentedWindowID: endpoint.windowID,
                presentedTabID: endpoint.tabID, presentedSessionID: requesterID
            ).get()
            defer { _ = bridge.delegationScopes.revoke(scopeID: granted.id) }
            if duringRun == "revoke-after-delivery" {
                try await AsyncTestWait.waitUntil("accepted delivery reports revoked authority", timeout: 15) { decisions.contains { $0.contains("delivery_accepted_scope_revoked") } }
                let replay = try await executeOversee(args)
                XCTAssertEqual(replay.objectValue?["result"], .string("partial"))
                XCTAssertEqual(replay.objectValue?["code"], .string("delivery_accepted_scope_revoked"))
                XCTAssertEqual(replay.objectValue?["retryable"], .bool(false))
                // Revocation can cancel the accepted run before its provider starts.
                XCTAssertLessThanOrEqual(providerStarts, 1, "the replay must not start the task again")
                // Revocation right after acceptance may stop the run before the provider sends; the
                // invariant is that the replay never sends the task a second time.
                let sent = await controller.sentCount
                XCTAssertLessThanOrEqual(sent, 1, "the replay must not deliver the task again")
                return
            }
            try await AsyncTestWait.waitUntil("one approval automatically prepares, links and dispatches", timeout: 15) {
                decisions.contains { $0.contains("task_delivered") || $0.contains("refused") || $0.contains("failed") || $0.contains("not_dispatched") }
            }
            guard decisions.contains(where: { $0.contains("task_delivered") }) else {
                let failed = try? canonicalWriter().session
                return XCTFail("\(placement): availability=\(targetSettings.agentAvailability.claudeCodeAvailable), starts=\(providerStarts), agent=\(String(describing: failed?.selectedAgent)), state=\(String(describing: failed?.runState)), admission=\(String(describing: failed?.operationAdmissionFailureMessage)), items=\(String(describing: failed?.items.map(\.text))), decisions=\(decisions)")
            }
            let writer = try canonicalWriter()
            let targetSession = writer.session
            let targetHost = try XCTUnwrap(writer.scope.executableHost)
            XCTAssertEqual(targetHost.route.identity.kind, .independent)
            XCTAssertFalse(manager.allWindows.contains { $0.windowID == targetHost.routeID })
            XCTAssertEqual(writer.identity.workspaceID, workspace.id)
            XCTAssertEqual(targetSession.tabID, targetTab.id)
            do {
                try await AsyncTestWait.waitUntil("assigned task reaches the provider", timeout: 15) { await controller.sentCount == 1 }
            } catch {
                return XCTFail("Provider dispatch did not settle: starts=\(providerStarts), state=\(targetSession.runState), items=\(targetSession.items.map(\.text)), decisions=\(decisions)")
            }
            var lookoutRows: [AgentSessionStatusCensus.Row] = []
            let lookout = checksLookout ? AgentSessionStatusCensus.appCensus(isEnabled: { true }) : nil
            defer { lookout?.stop() }
            if let lookout {
                let startsBefore = providerStarts
                lookout.start { lookoutRows = $0 }
                lookout.refresh()
                let witnessed = try XCTUnwrap(lookoutRows.first { $0.sample.candidate.sessionID == targetID })
                XCTAssertEqual(witnessed.sample.status?.status, .running)
                XCTAssertEqual(witnessed.sample.outcome, .running)
                XCTAssertEqual(targetHost.routeID, witnessed.sample.candidate.windowID)
                XCTAssertEqual(providerStarts, startsBefore, "Looking never dispatches a provider")
                XCTAssertEqual(manager.allWindows.map(\.windowID), windowIDsBefore)
                XCTAssertEqual(targetFixture.window.promptManager.activeComposeTabID, selectedBefore)
                XCTAssertEqual(targetFixture.window.isCurrentlyFocused, focusedBefore)
            }
            // Retry while the app-owned continuation is watching: point at it, never steer twice.
            if realCatalog {
                try await AsyncTestWait.waitUntil("resumed requester has a real catalog connection", timeout: 15) { observer.runID.flatMap { connections[$0] } != nil || !connectionErrors.isEmpty }
                XCTAssertTrue(connectionErrors.isEmpty, "\(connectionErrors)")
                let resumedRunID = try XCTUnwrap(observer.runID)
                let connection = try XCTUnwrap(connections[resumedRunID])
                let route = await network.authoritativeRunCatalogRouteToken(
                    runID: resumedRunID, windowID: endpoint.windowID, tabID: endpoint.tabID
                )
                let proof = try XCTUnwrap(route, "The resumed requester must own a production route proof, not merely another run's catalog")
                XCTAssertEqual(proof.runID, resumedRunID)
                XCTAssertEqual(proof.connectionID, connection.connectionID)
                XCTAssertEqual(proof.observerEndpoint, endpoint)
                let mappedRoute = await network.cachedModelRunRoute(connectionID: connection.connectionID)
                XCTAssertEqual(mappedRoute?.runID, resumedRunID)
                let listed = try await connection.client.request(method: "tools/list", params: [:])
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: listed)
                let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                XCTAssertTrue(tools.contains { $0["name"] as? String == MCPWindowToolName.agentSessionLink }, "Resumed real Agent route must discover the management tool")
                XCTAssertNil(observerVM.test_agentSessionLinkAuthoritativeRunCatalogRouteToken)
                XCTAssertNil(observerVM.test_agentSessionLinkCurrentRunCatalogRouteToken)
            }
            let repeated = try await executeOversee(args)
            // A replay returns the retained outcome of the one delivered task, never a second task.
            XCTAssertEqual(repeated.objectValue?["result"], .string("applied"))
            XCTAssertEqual(repeated.objectValue?["request_id"], .string(requestID.uuidString))
            XCTAssertEqual(providerStarts, 1, "The provider starts for the assigned task, never merely to link")
            XCTAssertEqual(targetFixture.window.promptManager.activeComposeTabID, selectedBefore)
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspaceID, visibleWorkspaceBefore.id)
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id), visibleWorkspaceBefore.composeTabs.map(\.id))
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.activeAgentSessionID), visibleWorkspaceBefore.composeTabs.map(\.activeAgentSessionID))
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.stashedTabs.map(\.id), visibleWorkspaceBefore.stashedTabs.map(\.id))
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.stashedTabs.map(\.tab.activeAgentSessionID), visibleWorkspaceBefore.stashedTabs.map(\.tab.activeAgentSessionID))
            XCTAssertEqual(manager.allWindows.map(\.windowID), windowIDsBefore)
            XCTAssertEqual(targetFixture.window.isCurrentlyFocused, focusedBefore)
            let messages = await controller.sentMessages
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages.first?.contains("say hi") == true)
            let link = await bridge.delegationActiveLink(observerSessionID: requesterID, targetSessionID: targetID)
            XCTAssertEqual(link?.sourceScopeID, granted.id)
            if placement != "current" {
                XCTAssertEqual(sourceWorkspacePreparations, 0, "Preparing/running a hidden target must not enlist its UI workspace writer")
                XCTAssertEqual(try Data(contentsOf: sourceWorkspaceURL), sourceWorkspaceBytesBefore, "Only the exact session payload may be saved; source UI placement bytes stay untouched")
            }
            XCTAssertTrue(targetSession.permitsBoundOperationAndSave)
            XCTAssertFalse(decisions.contains { $0.contains("target_idle_with_new_activity") }, "Dispatch alone is not a reply")
            if longWatch {
                try await AsyncTestWait.waitUntil("watch rearms after two quiet timeouts") { completedTimeouts >= 2 }
                XCTAssertTrue(targetSession.runState.isActive)
                XCTAssertEqual(bridge.test_activeOverseeWatches, 1)
                let notices = decisions.filter { $0.contains("oversee target=\(targetID.uuidString)") }
                XCTAssertEqual(notices.count, 1, "Only the asynchronous delivery receipt should resume the requester")
                XCTAssertTrue(notices.first?.contains("task_delivered") == true)
                if duringRun == nil, terminalStatus == .completed {
                    let approval = AgentApprovalRequest(
                        requestID: .codex(.fixture(.int(7))), method: "item/commandExecution/requestApproval",
                        kind: .commandExecution, threadID: "thread", turnID: "turn", itemID: "pending"
                    )
                    targetSession.enqueuePendingApproval(approval)
                    bridge.publishTargetSnapshot(forTargetSession: targetID)
                    try await AsyncTestWait.waitUntil("approval resumes the requester after quiet timeouts") {
                        decisions.contains { $0.contains("target_waiting_for_approval") }
                    }
                    let removed = targetSession.removePendingApproval(id: approval.id)
                    XCTAssertEqual(removed?.id, approval.id)
                    bridge.publishTargetSnapshot(forTargetSession: targetID)
                }
            }
            if let duringRun, duringRun.hasSuffix("-active") {
                XCTAssertEqual(bridge.test_activeOverseeWatches, 1)
                switch duringRun {
                case "revoke-active": _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                case "delete-active":
                    // Completed retirement must include the original owned teardown, not just
                    // terminal publication or watch withdrawal. Hold its real lease cleanup.
                    let session = targetSession
                    let ownership = try XCTUnwrap(session.activeRunOwnership)
                    let original = try XCTUnwrap(session.runAttemptTerminalResources)
                    guard session.runState.isActive, original.ownership == ownership, !original.isClaimed,
                          session.claudeController === controller
                    else { return XCTFail("Deletion requires the original active attempt and unclaimed native resources") }
                    let release = AgentSessionLinkStopSignal<Void>()
                    defer { release.finish(()) }
                    var entered = false
                    var originalFinished = false
                    session.installRunAttemptTerminalResources(ownership: ownership) { terminalState in
                        let cleanup = original.claim(for: ownership, terminalState: terminalState)
                        XCTAssertNotNil(cleanup, "Preserve the original attempt's lease cleanup")
                        return {
                            entered = true
                            await release.value()
                            await cleanup?()
                            originalFinished = true
                        }
                    }
                    let installed = try XCTUnwrap(session.runAttemptTerminalResources)
                    guard installed !== original, installed.ownership == ownership, !installed.isClaimed else {
                        return XCTFail("The owned cleanup wrapper must actually be installed before deletion")
                    }
                    var deletionFinished = false
                    let deletion = Task { @MainActor in
                        defer { deletionFinished = true }
                        let registry = AgentSessionDeletionRegistry.shared
                        let token = try registry.beginDurableDeletion(sessionID: targetID)
                        do { try FileManager.default.removeItem(at: savedURL) }
                        catch { registry.didFailDurableDeletion(token)
                            throw error
                        }
                        await registry.didCommitDurableDeletion(token)
                        manager.sessionLinkHost.schedulePreparedOversightCleanup()
                        await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    }
                    @MainActor func drainAfterFailure() async {
                        release.finish(())
                        // A cancelled test still needs an uncancelled, bounded cleanup observer.
                        await Task { @MainActor in
                            var drainFinished = false
                            let drain = Task { @MainActor in
                                defer { drainFinished = true }
                                _ = await deletion.result
                                let originalDrain = targetHost.beginFinalShutdown()
                                originalDrain.startIfNeeded()
                                _ = await originalDrain.wait(until: .now.advanced(by: .seconds(4)))
                            }
                            do {
                                try await AsyncTestWait.waitUntil("owned failure cleanup settles", timeout: 5) { drainFinished }
                                await drain.value
                                if case let .failure(error) = await deletion.result {
                                    XCTFail("Deletion failed before retirement: \(error)")
                                }
                                XCTAssertTrue(writer.session === session)
                            } catch {
                                XCTFail("Owned cleanup remains retained but unjoined after its observation budget: \(error)")
                            }
                        }.value
                    }
                    let retired = {
                        bridge.test_activeOverseeWatches == 0 && bridge.delegationScopes.test_activeOverseeContinuationCount == 0
                            && targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                    }
                    do {
                        try await AsyncTestWait.waitUntil("original attempt cleanup entered", timeout: 5) { entered }
                        do {
                            try await AsyncTestWait.waitUntil("retirement cannot finish while cleanup is held", timeout: 5, condition: retired)
                        } catch is CancellationError { throw CancellationError() }
                        catch { /* The observation budget alone proves nothing; assert owned state below. */ }
                        let ownerHeld = targetHost.scope.isRetiring && targetHost.scope.retainedDrain?.scope === targetHost.scope
                            && !targetHost.scope.hasReleasedWriterClaims
                        let resourcesHeld = installed.isClaimed && original.isClaimed && !originalFinished
                            && session.lastTerminalCommitRevision?.ownership == ownership
                        XCTAssertTrue(ownerHeld, "The exact owner must remain retiring while original cleanup is held")
                        XCTAssertTrue(resourcesHeld, "The installed wrapper must hold the claimed original cleanup for this revision")
                        release.finish(())
                        try await AsyncTestWait.waitUntil("deletion and actual manager retirement settle", timeout: 5) { deletionFinished }
                        try await deletion.value
                        try await AsyncTestWait.waitUntil("the exact host and watcher have retired", timeout: 5, condition: retired)
                        // Observe actual retirement before any failure-only rescue join can run.
                        let finishedOriginal = originalFinished
                        let fullyRetired = retired()
                        let stops = await controller.shutdownCount
                        XCTAssertTrue(finishedOriginal, "Actual retirement must finish original cleanup before returning")
                        XCTAssertGreaterThan(stops, 0, "Actual retirement must finish provider shutdown before returning")
                        XCTAssertTrue(fullyRetired)
                        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
                        XCTAssertFalse(decisions.contains { $0.contains("target_idle_with_new_activity") })
                        if !ownerHeld || !resourcesHeld || !finishedOriginal || !fullyRetired || stops == 0 {
                            await drainAfterFailure()
                        }
                    } catch {
                        await drainAfterFailure()
                        throw error
                    }
                    return
                case "shutdown-active":
                    manager.setTerminatingForTesting(true)
                    let start = ContinuousClock.now
                    let outcomes = await AgentSessionHostDrainRuntime.shutdown([targetHost.beginFinalShutdown()])
                    XCTAssertEqual(outcomes, [.released])
                    XCTAssertLessThan(start.duration(to: .now), .seconds(4))
                    manager.setTerminatingForTesting(false)
                default: XCTFail("Unknown authority transition")
                }
                manager.sessionLinkHost.schedulePreparedOversightCleanup()
                try await AsyncTestWait.waitUntil("authority teardown leaves no live watcher, continuation or owner", timeout: 5) {
                    bridge.test_activeOverseeWatches == 0 && bridge.delegationScopes.test_activeOverseeContinuationCount == 0
                        && targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                }
                let stops = await controller.shutdownCount
                XCTAssertGreaterThan(stops, 0)
                XCTAssertFalse(decisions.contains { $0.contains("target_idle_with_new_activity") })
                if duringRun == "revoke-active" {
                    XCTAssertEqual(decisions.count { $0.contains("watch_ended") }, 1)
                }
                return
            }
            if let duringRun {
                XCTAssertTrue(targetSession.runState.isActive)
                switch duringRun {
                case "switch":
                    let index = try XCTUnwrap(targetFixture.window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                    targetFixture.window.workspaceManager.workspaces[index].composeTabs[0].activeAgentSessionID = UUID()
                case "unstash":
                    _ = try await targetFixture.window.promptManager.unstashTab(XCTUnwrap(targetFixture.window.workspaceManager.activeWorkspace?.stashedTabs.first?.id))
                case "close":
                    let sourceWindow = targetFixture.window
                    let visibleHost = sourceWindow.agentModeViewModel.runtimeHost
                    let visibleSettings = sourceWindow.apiSettingsViewModel
                    let savedActivation = try XCTUnwrap(targetHost.workspaceActivation)
                    XCTAssertTrue(savedActivation.test_hasSettingsLease(from: targetSettings))
                    XCTAssertFalse(savedActivation.test_hasSettingsLease(from: visibleSettings))
                    let visibleActivation = visibleHost.workspaceActivation
                    let visibleLeaseCount = visibleSettings.managedRuntimeLeaseCount
                    let hadVisibleLease = visibleActivation?.test_hasSettingsLease(from: visibleSettings) == true
                    sourceWindow.beginClose()
                    XCTAssertEqual(visibleSettings.managedRuntimeLeaseCount, visibleLeaseCount)
                    XCTAssertEqual(targetSettings.managedRuntimeLeaseCount, 1)
                    XCTAssertTrue(savedActivation.modelAvailability?.claudeCodeAvailable == true)
                    if hadVisibleLease {
                        await sourceWindow.tearDown()
                        if !visibleHost.scope.hasReleasedWriterClaims {
                            XCTAssertFalse(visibleHost.scope.sessions.values.contains { $0.runState.isActive })
                            let drain = visibleHost.beginAuthorizedRetirement()
                            let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
                            XCTAssertEqual(outcome, .released)
                        }
                        XCTAssertFalse(visibleActivation?.test_hasSettingsLease(from: visibleSettings) == true)
                        XCTAssertTrue(savedActivation.test_hasSettingsLease(from: targetSettings))
                    }
                    let stillLinked = await SessionAdminWindowsStructureHost().addLink(
                        observer: requesterID, target: targetID, sourceScopeID: granted.id,
                        isStillAuthorized: { bridge.delegationScopes.linkConsent.permits(scopeID: granted.id, observer: requesterID, target: targetID, at: Date()) }
                    )
                    XCTAssertEqual(stillLinked, .alreadyLinked, "An exact live runtime stays usable after its UI carrier closes")
                case "visit":
                    let origin = writer.identity
                    let blocked = await targetFixture.window.navigateAgentDeepLinkTab(targetTab.id, sessionID: targetID, workspaceID: workspace.id)
                    XCTAssertEqual(blocked, .blockedByActiveDifferentSession)
                    XCTAssertNotNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                    XCTAssertEqual(
                        try canonicalWriter().identity,
                        origin,
                        "A deferred visit keeps the exact saved writer, never elects the visitor"
                    )
                    XCTAssertNotEqual(
                        targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.activeAgentSessionID,
                        targetID,
                        "A busy prepared owner must not be hydrated into the visiting scope"
                    )
                default: XCTFail("Unknown active transition")
                }
                manager.sessionLinkHost.schedulePreparedOversightCleanup()
                await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                XCTAssertEqual(try canonicalWriter().identity, writer.identity, "Placement must not retire or replace an accepted run")
                XCTAssertFalse(targetHost.scope.isRetiring)
                XCTAssertTrue(targetSession.runState.isActive)
                let live = await bridge.delegationActiveLink(observerSessionID: requesterID, targetSessionID: targetID)
                XCTAssertEqual(live?.sourceScopeID, granted.id)
                let intents = await bridge.oversightInventory(includeLocation: false).persisted
                XCTAssertTrue(intents.contains { $0.observerSessionID == requesterID && $0.targetSessionID == targetID })
                let shutdowns = await controller.shutdownCount
                XCTAssertEqual(shutdowns, 0)
            }
            let terminalNotice = switch terminalStatus {
            case .completed: "target_idle_with_new_activity"
            case .failed, .claudeSizeFailure: "target_failed_with_new_activity"
            case .cancelled: "target_cancelled_with_new_activity"
            }
            await controller.completeLastTurn(text: "Hi!", status: terminalStatus)
            try await AsyncTestWait.waitUntil("target completion resumes requester automatically", timeout: 25) {
                decisions.contains { $0.contains(terminalNotice) }
            }
            try await AsyncTestWait.waitUntil("terminal result releases the rearmed watcher and task", timeout: 5) {
                bridge.test_activeOverseeWatches == 0 && bridge.delegationScopes.test_activeOverseeContinuationCount == 0
            }
            XCTAssertEqual(decisions.count(where: { $0.contains(terminalNotice) }), 1)
            if checksLookout {
                try await AsyncTestWait.waitUntil("Lookout receives prepared-owner terminal status through settled signals", timeout: 5) {
                    lookoutRows.contains { $0.sample.candidate.sessionID == targetID && $0.sample.outcome == .completed }
                }
                XCTAssertEqual(providerStarts, 1)
                XCTAssertEqual(manager.allWindows.map(\.windowID), windowIDsBefore)
            }
            if duringRun == "visit" {
                try await AsyncTestWait.waitUntil("queued UI visit hydrates the completed session without a second click", timeout: 15) {
                    targetHost.scope.hasReleasedWriterClaims
                        && targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.activeAgentSessionID == targetID
                        && targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.items.contains { $0.text.contains("Hi!") } == true
                }
                XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID], "The single queued visit was consumed at settlement")
                let visited = try XCTUnwrap(targetVM.sessions[targetTab.id])
                XCTAssertNotEqual(try controlWriterIdentity(for: visited), writer.identity)
            }
            XCTAssertTrue(targetSession.items.contains { $0.kind == .assistant && $0.text.contains("Hi!") })
            do {
                try await AsyncTestWait.waitUntil("approval and result actually reach the requester provider without user input", timeout: 30) {
                    await observerController.completeLastTurn()
                    return await observerController.sentMessages.contains { $0.contains(terminalNotice) }
                }
            } catch {
                let resumed = await observerController.sentMessages
                let readiness = AgentSessionLinkDeliveryReadiness.snapshot(session: observer, endpointMatchesGrant: true, isClosing: false)
                return XCTFail("Requester delivery did not settle: messages=\(resumed), state=\(observer.runState), readiness=\(String(describing: AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness))), items=\(observer.items.map(\.text)), terminating=\(WindowStatesManager.shared.isTerminating), admission=\(String(describing: observer.operationAdmissionFailureMessage)), endpoint=\(String(describing: observerVM.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: observerTab.id))), presentation=\(String(describing: DelegationScopeRuntime.loadedPresentation(forTab: observerTab.id, in: WindowStatesManager.shared.allWindows)?.sessionID)), sameSession=\(observerVM.sessions[observerTab.id] === observer), closing=\(observerFixture.window.isClosing), authority=\(bridge.delegationScopes.availability)")
            }
            let resumed = await observerController.sentMessages
            XCTAssertEqual(resumed.count(where: { $0.contains(terminalNotice) }), 1, "One final result across all watch re-arms")
            XCTAssertTrue(resumed.contains { $0.contains("RepoPrompt delegation decision") })
            if longWatch, terminalStatus == .completed {
                let followUp = try await executeOversee(["session_id": .string(targetID.uuidString), "message": .string("say hi again"), "idempotency_key": .string("T30-follow-up")])
                XCTAssertEqual(followUp.objectValue?["code"], .string("task_delivered"))
                XCTAssertEqual(decisions.count { $0.contains("task_delivered") }, 1, "Existing consent returns delivery directly without a second wake")
                try await AsyncTestWait.waitUntil("follow-up reaches provider") { await controller.sentCount == 2 }
                await controller.completeLastTurn(text: "Hi again!")
                try await AsyncTestWait.waitUntil("direct delivery still watches for completion", timeout: 30) {
                    await observerController.completeLastTurn()
                    return await observerController.sentMessages.count(where: { $0.contains(terminalNotice) }) == 2
                }
                let replies = await observerController.sentMessages
                XCTAssertEqual(replies.count(where: { $0.contains("task_delivered") }), 1)
                XCTAssertEqual(decisions.count { $0.contains(terminalNotice) }, 2)
            }
            if checksConnectionChanges {
                let disconnected = AgentRunStartOutcomeRecorder()
                targetSettings.isClaudeCodeConnected = false
                let command = try writer.admitCommand().get()
                _ = await targetHost.startCanonicalRequest(command: command, message: "must not start while disconnected", options: .init(), outcome: disconnected)
                guard case let .startFailed(reason) = disconnected.outcome else { return XCTFail("Disconnected connection must refuse startup") }
                XCTAssertTrue(reason?.contains("Claude Code is not connected") == true)
                let disconnectedSentCount = await controller.sentCount
                XCTAssertEqual(disconnectedSentCount, 1)
                targetSettings.isClaudeCodeConnected = true
                let reconnected = AgentRunStartOutcomeRecorder()
                let resumedCommand = try writer.admitCommand().get()
                _ = await targetHost.startCanonicalRequest(command: resumedCommand, message: "say hi after reconnect", options: .init(), outcome: reconnected)
                XCTAssertTrue(reconnected.outcome.didStart)
                try await AsyncTestWait.waitUntil("same canonical owner observes reconnect and starts") { await controller.sentCount == 2 }
                await controller.completeLastTurn(text: "Hi again!")
                try await AsyncTestWait.waitUntil("reconnected turn settles", timeout: 25) { !targetSession.runState.isActive }
            }
            if placement != "current" {
                switch retirement {
                case "retire":
                    let result = await SessionAdminWindowsStructureHost().stopLink(observer: requesterID, target: targetID, isStillAuthorized: {
                        bridge.delegationScopes.linkConsent.permits(scopeID: granted.id, observer: requesterID, target: targetID, at: Date())
                    })
                    XCTAssertEqual(result, .stopped)
                case "delete":
                    let registry = AgentSessionDeletionRegistry.shared
                    let token = try registry.beginDurableDeletion(sessionID: targetID)
                    try FileManager.default.removeItem(at: savedURL)
                    await registry.didCommitDurableDeletion(token)
                case "visit":
                    let visited = await targetFixture.window.navigateAgentDeepLinkTab(targetTab.id, sessionID: targetID, workspaceID: workspace.id)
                    XCTAssertEqual(visited, .routed)
                    XCTAssertTrue(targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.items.contains { $0.text.contains("Hi!") } == true, "Handoff reads the latest settled payload")
                    XCTAssertEqual(providerStarts, 1, "Visiting an idle owner must not launch another provider")
                case "visit-during":
                    XCTAssertTrue(targetHost.scope.hasReleasedWriterClaims)
                case "rebind":
                    let index = try XCTUnwrap(targetFixture.window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                    targetFixture.window.workspaceManager.workspaces[index].composeTabs[0].activeAgentSessionID = UUID()
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    XCTAssertEqual(try canonicalWriter().identity, writer.identity, "UI binding changes do not withdraw live consent")
                    _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                case "retire-during-visit", "retire-save-failure":
                    let ownedSession = targetSession
                    var release: CheckedContinuation<Void, Never>?
                    var holdNextSave = true
                    var failNextSave = retirement == "retire-save-failure"
                    defer { release?.resume() }
                    targetHost.scope.persistence.saver = { payload, borrowedWorkspace, counts in
                        if holdNextSave {
                            holdNextSave = false
                            await withCheckedContinuation { release = $0 }
                        }
                        if failNextSave {
                            failNextSave = false
                            throw CocoaError(.fileWriteNoPermission)
                        }
                        return try await AgentSessionDataService.shared.saveAgentSession(payload, for: borrowedWorkspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: counts)
                    }
                    ownedSession.isDirty = true
                    _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    try await AsyncTestWait.waitUntil("retiring owner is held inside final storage") { release != nil }
                    let drain = try XCTUnwrap(targetHost.scope.retainedDrain)
                    XCTAssertTrue(targetHost.scope.isRetiring)
                    XCTAssertFalse((try? writer.admitCommand().get()) != nil, "Retiring writer must not admit new commands")
                    XCTAssertTrue(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                    let prematureVisit = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID)
                    XCTAssertFalse(prematureVisit)
                    let prematurePrepare = await manager.sessionLinkHost.prepareSavedOversightTarget(targetID, isStillAuthorized: { true })
                    guard case .failure(.changed) = prematurePrepare else { return XCTFail("Draining owner cannot be replaced") }
                    var visits: [String] = []
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) { visits.append("obsolete") }
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) {
                        XCTAssertFalse(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                        guard case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: workspace.id, sessionID: targetID) else {
                            return XCTFail("The old exact writer must be released before a successor visit")
                        }
                        visits.append("latest")
                    }
                    XCTAssertTrue(visits.isEmpty)
                    release?.resume()
                    release = nil
                    let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    if retirement == "retire-save-failure" {
                        guard case .retained = outcome else { return XCTFail("Expected recoverable failure; got \(outcome)") }
                        XCTAssertTrue(visits.isEmpty, "Failed durability must not run the queued visit")
                        XCTAssertTrue(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                        XCTAssertTrue(ownedSession.isDirty)
                        XCTAssertTrue(targetHost.scope.retainedDrain === drain)
                        let ordinaryVisit = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID)
                        XCTAssertFalse(ordinaryVisit, "Visiting is not permission to retry the final save")
                        await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString)
                    } else {
                        XCTAssertEqual(outcome, .released)
                    }
                    try await AsyncTestWait.waitUntil("settled canonical writer resumes only the latest visit") { visits == ["latest"] }
                    XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                    XCTAssertFalse(ownedSession.isDirty)
                    XCTAssertNil(targetHost.scope.retainedDrain)
                    XCTAssertTrue(targetHost.scope.hasReleasedWriterClaims, "A retained presentation cannot retain a writer claim")
                case "handoff-save-failure":
                    var saves = 0
                    targetHost.scope.persistence.saver = { payload, workspace, count in
                        saves += 1
                        if saves == 1 { throw CocoaError(.fileWriteNoPermission) }
                        return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                    }
                    targetSession.isDirty = true
                    let released = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID)
                    XCTAssertFalse(released)
                    XCTAssertEqual(saves, 1)
                    let drain = try XCTUnwrap(targetHost.scope.retainedDrain)
                    guard case .retained? = drain.outcome else { return XCTFail("The failed handoff must retain its exact drain") }
                    XCTAssertTrue(targetSession.isDirty)
                    var visits = 0
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) { visits += 1 }
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    XCTAssertEqual(visits, 0)
                    XCTAssertTrue(targetSession.isDirty, "Cleanup must not retry a failed handoff save")
                    XCTAssertEqual(saves, 1)
                    await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString)
                    try await AsyncTestWait.waitUntil("the original drain delivers one deferred visit") { visits == 1 }
                    XCTAssertEqual(saves, 2)
                    XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                case "delete-during-drain":
                    var release: CheckedContinuation<Void, Never>?
                    defer { release?.resume() }
                    var saves = 0
                    targetHost.scope.persistence.saver = { _, _, _ in
                        saves += 1
                        await withCheckedContinuation { release = $0 }
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    targetSession.isDirty = true
                    let visit = Task { @MainActor in await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID) }
                    try await AsyncTestWait.waitUntil("original final save is in progress") { release != nil }
                    XCTAssertTrue(targetHost.scope.isRetiring)
                    XCTAssertTrue(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                    var visited = false
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) { visited = true }
                    let registry = AgentSessionDeletionRegistry.shared
                    let token = try registry.beginDurableDeletion(sessionID: targetID)
                    do { try FileManager.default.removeItem(at: savedURL) } catch {
                        registry.didFailDurableDeletion(token)
                        throw error
                    }
                    await registry.didCommitDurableDeletion(token)
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    release?.resume()
                    release = nil
                    _ = await visit.value
                    try await AsyncTestWait.waitUntil("durable deletion retires the save that failed after the tombstone") {
                        targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                    }
                    XCTAssertFalse(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                    XCTAssertFalse(visited, "A deleted target must not be hydrated by a deferred visit")
                    XCTAssertEqual(saves, 1, "A tombstone is not another attempt to write the deleted session")
                    XCTAssertFalse(FileManager.default.fileExists(atPath: savedURL.path))
                    XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                case "blocked-termination":
                    var release: CheckedContinuation<Void, Never>?
                    var shouldBlock = true
                    defer {
                        shouldBlock = false
                        release?.resume()
                        manager.setTerminatingForTesting(false)
                    }
                    targetHost.scope.persistence.saver = { payload, borrowedWorkspace, counts in
                        if shouldBlock {
                            shouldBlock = false
                            await withCheckedContinuation { release = $0 }
                        }
                        return try await AgentSessionDataService.shared.saveAgentSession(payload, for: borrowedWorkspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: counts)
                    }
                    targetSession.isDirty = true
                    manager.setTerminatingForTesting(true)
                    let start = ContinuousClock.now
                    let drain = targetHost.beginFinalShutdown()
                    drain.startIfNeeded()
                    let shutdown = Task { @MainActor in await drain.wait(until: start.advanced(by: .milliseconds(50))) }
                    try await AsyncTestWait.waitUntil("original saved-session writer is blocked") { release != nil }
                    let settled = await shutdown.value
                    XCTAssertEqual(settled, .timedOut, "A blocked write is not a durable teardown")
                    XCTAssertLessThan(start.duration(to: .now), .seconds(2))
                    XCTAssertThrowsError(try writer.admitCommand().get(), "The live writer stopped admitting commands at shutdown")
                    XCTAssertTrue(targetHost.scope.retainedDrain === drain, "The still-writing teardown retains the original data")
                    release?.resume()
                    release = nil
                    let final = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    XCTAssertEqual(final, .released)
                    XCTAssertTrue(targetHost.scope.hasReleasedWriterClaims)
                case "termination":
                    manager.setTerminatingForTesting(true)
                    let start = ContinuousClock.now
                    let outcomes = await AgentSessionHostDrainRuntime.shutdown([targetHost.beginFinalShutdown()])
                    XCTAssertEqual(outcomes, [.released])
                    XCTAssertLessThan(start.duration(to: .now), .seconds(4))
                    manager.setTerminatingForTesting(false)
                default:
                    _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                }
                try await AsyncTestWait.waitUntil("exact saved writer, execution route and settings lease released after \(retirement)", timeout: 5) {
                    targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                        && targetHost.route.isClosing && targetSettings.managedRuntimeLeaseCount == 0
                }
            }
            _ = bridge.delegationScopes.revoke(scopeID: granted.id)
            let denied = await bridge.authorizeTarget(operation: .monitorSteer, observerEndpoint: endpoint, targetSessionID: targetID)
            guard case .failure = denied else { return XCTFail("Exact-target revocation must deny immediately") }
            bridge.delegationScopes.test_scopeDecision = nil
            await bridge.test_settleProjections()
        }
    }

    func carrierEntry(
        _ id: UUID, tabID: UUID, savedAt: TimeInterval = 20, state: String? = "idle"
    ) -> AgentSessionIndexEntry {
        var entry = AgentSessionIndexEntry(
            id: id, tabID: tabID, name: "Metadata", savedAt: Date(timeIntervalSince1970: savedAt),
            itemCount: 1, autoEditEnabled: false, hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        entry.lastRunStateRaw = state
        return entry
    }

    func carrierGet(
        _ source: LiveAgentSessionInventorySource, sessionID: UUID, workspaceID: UUID
    ) async throws -> [String: Value] {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspaceID))
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let lease = DomainDelegationScopeLease(
            scopeID: scope.id, generation: scope.generation, capability: .observe,
            granteeSessionID: caller, targetSessionID: sessionID
        )
        let value = try await handler.perform(.init(
            request: .init(operation: .adminGet, caller: .agentSession(caller), targetSessionIDs: [sessionID]),
            scope: scope, leases: [lease], bases: [], itemsRequiringControl: [], confirmation: nil
        ))
        return try XCTUnwrap(value.objectValue)
    }

    func assertCarrierReadIncomplete(
        _ source: LiveAgentSessionInventorySource, sessionIDs: Set<UUID>? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let snapshot = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: sessionIDs))
        XCTAssertFalse(snapshot.unresolvedSessions.isEmpty, file: file, line: line)
        XCTAssertFalse(snapshot.recordsComplete, file: file, line: line)
        XCTAssertTrue(Set(snapshot.records.keys).isDisjoint(with: snapshot.unresolvedSessions.keys), file: file, line: line)
    }

    /// All asynchronous initialization precedes installing these identical value projections.
    /// These tests exercise production source joining without independent persistent authorities
    /// turning a same-canonical-carrier fixture into different-workspace conflict accidentally.
    func withCarrierWindows(
        count: Int, _ body: ([WindowState]) async throws -> Void
    ) async throws {
        var windows: [WindowState] = []
        for _ in 0 ..< count {
            let window = WindowState()
            windows.append(window)
            await window.workspaceManager.awaitInitialized()
        }
        do { try await body(windows) } catch {
            for window in windows.reversed() {
                await window.tearDown()
            }
            throw error
        }
        for window in windows.reversed() {
            await window.tearDown()
        }
    }

    func installCarrierWindow(
        _ window: WindowState, workspace: WorkspaceModel, entries: [UUID: AgentSessionIndexEntry],
        live: (sessionID: UUID, tabID: UUID, state: AgentSessionRunState)? = nil
    ) {
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        let vm = window.agentModeViewModel
        for tabID in Array(vm.sessions.keys) {
            vm.test_removeSession(tabID: tabID)
        }
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        vm.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
        if let live {
            let session = AgentModeViewModel.TabSession(tabID: live.tabID)
            session.installPersistentSessionBinding(.init(tabID: live.tabID, sessionID: live.sessionID, workspaceID: workspace.id))
            session.runState = live.state
            vm.test_installLiveSession(session)
        }
    }

    func directRecord(id: UUID, parent: UUID?, workspace: UUID?) -> AgentSessionMetadataRecord {
        AgentSessionMetadataRecord(
            id: id, filename: "AgentSession-\(id.uuidString).json", workspaceID: workspace, composeTabID: nil,
            name: "Exact member", savedAt: Date(), lastUserMessageAt: nil, itemCount: 0,
            transcriptProjectionCounts: nil, hasUnknownConversationContent: false,
            agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            lastRunStateRaw: "idle", autoEditEnabled: false, parentSessionID: parent,
            isMCPOriginated: false, serializationVersion: nil, observedFileSize: nil,
            observedFileModificationDate: nil, lastIndexedAt: Date()
        )
    }

    func testWorkspaceReadPushesSelectorAndBudgetIntoProductionScannerWithoutClaimingGlobalCompleteness() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let workspace = UUID()
        let budget = HistoryRequestBudget.standalone()
        let snapshot = try await source.snapshot(read: .init(workspaceID: workspace, budget: budget))
        let queries = await scanner.capturedQueries()
        let budgets = await scanner.capturedBudgets()
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first, workspace.uuidString)
        XCTAssertTrue(budgets.first === budget)
        XCTAssertFalse(snapshot.isComplete, "workspace absence is not global deletion proof")
        XCTAssertTrue(snapshot.recordsComplete, "the selected workspace can still have complete record coverage")
    }

    func testWorkspaceInventoryUsesOwnerSelectedCustomLocationWithoutEnumeratingOtherWorkspaces() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-owner-location-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspaceID = UUID(), caller = UUID(), target = UUID()
        // Capture both URL representations before storage exists. An unhinted URL must keep
        // naming this same registered directory after Foundation recognizes it as a directory.
        let locations = [false, true].map { isDirectory in
            HistoryWorkspaceLocation(
                runtimeID: UUID(), workspaceID: workspaceID, name: "Custom inventory",
                directory: directory.appendingPathComponent("CustomWorkspace", isDirectory: isDirectory)
            )
        }
        let sessions = locations[0].directory.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONEncoder().encode(AgentSessionMetadataIndex(entries: [directRecord(id: target, parent: nil, workspace: workspaceID)]))
            .write(to: sessions.appendingPathComponent("AgentSessionIndex.json"))
        for location in locations {
            let scanner = HistorySessionScanner(
                applicationSupportRoot: directory,
                workspaceDirectoryProvider: { _ in XCTFail("workspace inventory must not enumerate the application root")
                    return []
                },
                workspaceLocations: .init(resolve: { selector in
                    guard selector == .id(workspaceID) else {
                        XCTFail("scope selector must reach the owner as its UUID")
                        return .unavailable
                    }
                    return .matched(location)
                })
            )
            let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspaceID))
            let handler = AgentSessionInventoryOperationHandler(
                source: source, scopeChain: { runtime.scopeChain(from: $0) },
                isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
                isLeaseCurrent: { runtime.isCurrent($0) }
            )
            let value = try await handler.perform(.init(
                request: .init(operation: .adminInventory, caller: .agentSession(caller)),
                scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
            ))
            let reply = try XCTUnwrap(value.objectValue)
            XCTAssertEqual(reply["total"], .int(1))
            XCTAssertEqual(reply["total_complete"], .bool(true))
            XCTAssertEqual(reply["history_complete"], .bool(true))
            XCTAssertEqual(reply["endpoints_complete"], .bool(false))
            let rows = try XCTUnwrap(reply["sessions"]?.arrayValue)
            XCTAssertEqual(rows.compactMap { $0.objectValue?["session_id"]?.stringValue }, [target.uuidString])
            XCTAssertEqual(rows.first?.objectValue?["workspace_id"], .string(workspaceID.uuidString))
            let indexReads = await scanner.indexDecodeCountForTesting
            let transcriptReads = await scanner.transcriptDecodeCountForTesting
            XCTAssertEqual(indexReads, 1)
            XCTAssertEqual(transcriptReads, 0)
        }
    }

    func testWorkspaceInventorySeparatesRecordCoverageFromUnknownOrganizationAndEndpoints() async throws {
        let scanner = Scanner()
        let stored = projectionWorkspace(count: 2)
        await scanner.setWorkspaces([stored])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: XCTUnwrap(stored.workspaceID)))
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        func read(_ filter: [String: Value]? = nil) async throws -> [String: Value] {
            let batch = AgentSessionAdministrationAuthorizedBatch(
                request: .init(
                    operation: .adminInventory, caller: .agentSession(caller),
                    arguments: filter.map { ["filter": .object($0)] } ?? [:]
                ), scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
            )
            let value = try await handler.perform(batch)
            return try XCTUnwrap(value.objectValue)
        }
        let result = try await read()
        XCTAssertEqual(result["total"], .int(2))
        XCTAssertEqual(result["total_complete"], .bool(true))
        XCTAssertEqual(result["history_complete"], .bool(true))
        XCTAssertEqual(result["endpoints_complete"], .bool(false))
        for row in try XCTUnwrap(result["sessions"]?.arrayValue) {
            let object = try XCTUnwrap(row.objectValue)
            XCTAssertEqual(object["organization_complete"], .bool(false))
            XCTAssertNil(object["archived"])
            XCTAssertNil(object["pinned"])
            XCTAssertNil(object["group"])
            XCTAssertEqual(object["orphan_status_complete"], .bool(false))
        }
        let filters: [[String: Value]] = [["pinned": .bool(false)], ["archived": .bool(false)], ["group": .string("")]]
        for filter in filters {
            let filtered = try await read(filter)
            XCTAssertEqual(filtered["sessions"], .array([]))
            XCTAssertEqual(filtered["total_complete"], .bool(false), "unknown sidebar state may hide matches")
        }
        let projector = SpawnProvenanceDelegationMembershipProjector(source: SessionAdminScopeLifecycleTests.FakeProvenance())
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let mutation = Handler()
        frontDoor.register(mutation)
        let outcome = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            arguments: ["filter": .object(["pinned": .bool(false)]), "name": .string("Renamed")]
        ))
        guard case let .completed(value) = outcome else { return XCTFail("expected incomplete inventory outcome") }
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_incomplete"))
        XCTAssertFalse(mutation.performed, "unknown sidebar state must not produce a mutation or false no-matching result")
    }

    func testLoadedOnlyReadDoesNotOpenHistoryAndCannotProveOrphans() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
        let queries = await scanner.capturedQueries()
        XCTAssertTrue(queries.isEmpty)
        XCTAssertFalse(snapshot.isComplete)
    }

    func testProductionScannerCancellationPropagatesInsteadOfReturningEmptySuccess() async throws {
        let scanner = Scanner()
        await scanner.setCancellation()
        let readLinks = Flag(false)
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            readLinks.value = true
            return ([], [])
        })
        do {
            _ = try await source.snapshot(read: .init())
            XCTFail("cancelled scans must fail the operation")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        XCTAssertFalse(readLinks.value)
    }

    func testHandlerRechecksAuthorityAfterProductionRead() async throws {
        let scanner = Scanner()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: UUID()))
        let current = Flag(true)
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            current.value = false
            return ([], [])
        })
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { _ in current.value }, isLeaseCurrent: { _ in true }
        )
        let batch = AgentSessionAdministrationAuthorizedBatch(
            request: .init(operation: .adminInventory, caller: .agentSession(caller)), scope: scope,
            leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
        )
        do {
            _ = try await handler.perform(batch)
            XCTFail("revoked authority must not disclose even empty inventory")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testExactLoadedFrontDoorTargetAvoidsUnrelatedProductionHistoryScan() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        provenance.add(target, parent: nil, workspace: workspace)
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        _ = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            targetSessionIDs: [target], arguments: ["name": .string("Renamed")]
        ))
        let queries = await scanner.capturedQueries()
        XCTAssertTrue(queries.isEmpty)
        XCTAssertTrue(handler.performed)
    }

    func testAuthorizedExactGetDoesNotScanHistoryWhenLoadedProjectionDisappears() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .allSessions)
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        provenance.add(target, parent: nil, workspace: workspace)
        let core = AgentSessionAdministrationCore(
            scopes: runtime, projector: SpawnProvenanceDelegationMembershipProjector(source: provenance)
        )
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        core.register(handler)
        do {
            _ = try await core.perform(.init(
                operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
            ))
            XCTFail("an absent live projection must remain uniformly unavailable")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
        let queries = await scanner.capturedQueries()
        XCTAssertTrue(queries.isEmpty, "authorized exact get must not fall back to a global history scan")
    }

    func testFrontDoorRechecksAuthorityBeforeEmptyFilterEarlyResult() async throws {
        let scanner = Scanner()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: UUID()))
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            _ = runtime.release(scopeID: scope.id, caller: .agentSession(caller))
            return ([], [])
        })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: SessionAdminScopeLifecycleTests.FakeProvenance())
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        do {
            _ = try await frontDoor.perform(.init(
                operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
                arguments: ["filter": .object(["loaded": .bool(true)])]
            ))
            XCTFail("revocation must fence no_matching_sessions too")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
        XCTAssertFalse(handler.performed)
    }

    func testExactTabIdentityNeverUsesIndexFallbackOverDifferentActiveSession() {
        let requested = UUID()
        let other = UUID()
        var tab = ComposeTabState(activeAgentSessionID: other)
        XCTAssertFalse(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: tab.id))
        tab.activeAgentSessionID = nil
        XCTAssertTrue(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: tab.id))
        XCTAssertFalse(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: UUID()))
        tab.activeAgentSessionID = requested
        XCTAssertTrue(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: nil))
        // Active and stashed lookups intentionally use this same identity predicate.
    }

    func testGranteeGetsTypedBudgetOutcomeButRevocationStillGetsUniformDenial() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: UUID()))
        let source = FailureSource()
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { record in
                runtime.record(id: record.id).map { $0.isActive && $0.generation == record.generation } ?? false
            }, isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let batch = AgentSessionAdministrationAuthorizedBatch(
            request: .init(operation: .adminInventory, caller: .agentSession(caller)), scope: scope,
            leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
        )
        let value = try await handler.perform(batch)
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_budget_exceeded"))
        XCTAssertEqual(value.objectValue?["retryable"], .bool(false))
        source.afterRead = { _ = runtime.release(scopeID: scope.id, caller: .agentSession(caller)) }
        do {
            _ = try await handler.perform(batch)
            XCTFail("revocation must not be mislabeled as an operational budget outcome")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testHistoryOnlyGetReturnsReadUnavailableInsteadOfAppliedSkippedMutation() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        let source = LoadedProjectionSource(records: [
            .init(
                sessionID: target,
                name: "History member",
                workspaceID: workspace,
                isLoaded: false,
                runState: .idle,
                lastActivityAt: Date()
            )
        ])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler([.adminGet])
        frontDoor.register(handler)
        guard case let .completed(value) = try await frontDoor.perform(.init(
            operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
        )) else { return XCTFail("history-only scope member must get a read-shaped outcome") }
        XCTAssertEqual(value.objectValue?["result"], .string("unavailable"))
        XCTAssertEqual(value.objectValue?["code"], .string("workspace_not_loaded"))
        XCTAssertNil(value.objectValue?["items"])
        XCTAssertFalse(handler.performed)
    }

    func testIncompleteEndpointCensusRefusesFilterWithRecoverableCode() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(target, parent: nil, workspace: workspace)
        let source = LoadedProjectionSource(records: [
            .init(
                sessionID: target,
                name: "Unknown endpoints",
                workspaceID: workspace,
                isLoaded: true,
                runState: .idle,
                lastActivityAt: Date()
            )
        ])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        guard case let .completed(value) = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            arguments: ["filter": .object(["has_links": .bool(false)])]
        )) else { return XCTFail("incomplete census must return a typed refusal") }
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_incomplete"))
        XCTAssertEqual(value.objectValue?["subreason"], .string("filter_needs_complete_census"))
        XCTAssertEqual(value.objectValue?["retryable"], .bool(false))
        XCTAssertFalse(handler.performed)
    }

    func testBoundedLoadedGetWithKnownSameScopeNeighborDoesNotPresentEmptyLinksOrChildren() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let child = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        provenance.add(target, parent: nil, workspace: workspace)
        provenance.add(child, parent: target, workspace: workspace)
        let edge = DomainAgentSessionInventoryEdge(
            observerSessionID: target, targetSessionID: child, isLive: true, isPersisted: true
        )
        let source = LoadedProjectionSource(records: [
            .init(sessionID: target, name: "Target", workspaceID: workspace, isLoaded: true, runState: .idle, lastActivityAt: Date()),
            .init(
                sessionID: child,
                name: "Child",
                workspaceID: workspace,
                isLoaded: true,
                runState: .idle,
                parentSessionID: target,
                lastActivityAt: Date()
            )
        ], edges: [edge])
        let core = AgentSessionAdministrationCore(
            scopes: runtime, projector: SpawnProvenanceDelegationMembershipProjector(source: provenance)
        )
        core.register(AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        ))
        guard case let .completed(value) = try await core.perform(.init(
            operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
        )) else { return XCTFail("authorized loaded target must be readable") }
        let row = try XCTUnwrap(value.objectValue?["session"]?.objectValue)
        XCTAssertEqual(row["links_complete"], .bool(false))
        XCTAssertEqual(row["children_complete"], .bool(false))
        XCTAssertNil(row["links"], "unknown neighbor links must not be shown as factual empty arrays")
        XCTAssertNil(row["children"], "unknown children must not be shown as factual empty arrays")
        XCTAssertNil(row["link_count"])
        XCTAssertNil(row["roles"])
        XCTAssertEqual(value.objectValue?["history_complete"], .bool(false))
    }

    func testProjectionDeadlineCannotWidenNoLinksMutationFilter() async throws {
        let scanner = Scanner()
        await scanner.setWorkspaces([projectionWorkspace(count: 256)])
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let child = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(target, parent: nil, workspace: workspace)
        provenance.add(child, parent: target, workspace: workspace)
        let liveSource = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            ([], [.init(observerSessionID: target, targetSessionID: child)])
        })
        let source = LoadedProjectionSource(source: liveSource, records: [
            .init(
                sessionID: target,
                name: "Linked target",
                workspaceID: workspace,
                isLoaded: true,
                runState: .idle,
                lastActivityAt: Date()
            )
        ])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        let clock = ProjectionClock(stopAt: 80)
        let outcome = try await AgentSessionInventoryInvocation.budgetTaskLocal.withValue(clock.budget()) {
            try await frontDoor.perform(.init(
                operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
                arguments: ["filter": .object(["has_links": .bool(false)])]
            ))
        }
        guard case let .completed(value) = outcome else { return XCTFail("budget refusal must be a typed grantee-only outcome") }
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_budget_exceeded"))
        XCTAssertEqual(value.objectValue?["subreason"], .string("request_budget_exhausted"))
        XCTAssertEqual(value.objectValue?["retryable"], .bool(false))
        XCTAssertFalse(handler.performed)
    }

    func testProjectionDeadlineFailsClosedAfterSuccessfulScan() async throws {
        let scanner = Scanner()
        await scanner.setWorkspaces([projectionWorkspace(count: 256)])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let clock = ProjectionClock(stopAt: 80)
        do {
            _ = try await source.snapshot(read: .init(budget: clock.budget()))
            XCTFail("deadline exhaustion must not return factual empty edges")
        } catch let failure as AgentSessionInventoryReadFailure {
            XCTAssertEqual(failure, .budgetExceeded)
        } catch { XCTFail("unexpected error: \(error)") }
    }

    func testCancellationDuringSuccessfulScanProjectionPropagates() async throws {
        let scanner = Scanner()
        await scanner.setWorkspaces([projectionWorkspace(count: 256)])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let clock = ProjectionClock(stopAt: 80, cancels: true)
        let task = Task { @MainActor in
            try await source.snapshot(read: .init(budget: clock.budget()))
        }
        do {
            _ = try await task.value
            XCTFail("cancellation must be checked within the record projection, not just around scan")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testCancellationDuringLinkAwaitDoesNotReturnSuccess() async throws {
        let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { [] }, links: {
            withUnsafeCurrentTask { $0?.cancel() }
            return ([], [])
        })
        let task = Task { @MainActor in
            try await source.snapshot(read: .init(loadedOnly: true))
        }
        do {
            _ = try await task.value
            XCTFail("cancellation after an await must propagate")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testSuccessiveReadsShareInvocationBudget() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let budget = HistoryRequestBudget.standalone()
        try await AgentSessionInventoryInvocation.budgetTaskLocal.withValue(budget) {
            _ = try await source.snapshot(read: .init())
            _ = try await source.snapshot(read: .init())
        }
        let budgets = await scanner.capturedBudgets()
        XCTAssertEqual(budgets.count, 2)
        XCTAssertTrue(budgets.allSatisfy { $0 === budget })
    }

    func testOutputWorkspaceAndLoadedPredicatesDoNotDiscardInScopeLinkEndpoints() {
        var filter = DomainAgentSessionInventoryFilter()
        filter.workspaceID = UUID()
        filter.loaded = true
        filter.hasLinks = false
        let read = AgentSessionInventoryRead.scoped(chain: [], filter: filter)
        XCTAssertNil(read.workspaceID, "an output workspace filter must not narrow all-sessions visibility")
        XCTAssertFalse(read.loadedOnly, "loaded output rows still need unloaded link endpoints")
    }

    func testOrdinaryAllSessionsWorkspaceSelectorPushesDownButEdgePredicateDoesNot() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        var filter = DomainAgentSessionInventoryFilter()
        let workspace = UUID()
        filter.workspaceID = workspace
        let read = AgentSessionInventoryRead.scoped(chain: [], filter: filter)
        XCTAssertEqual(read.workspaceID, workspace)
        _ = try await source.snapshot(read: read)
        let queries = await scanner.capturedQueries()
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first, workspace.uuidString)
        filter.hasLinks = false
        XCTAssertNil(AgentSessionInventoryRead.scoped(chain: [], filter: filter).workspaceID)
    }

    func testInventoryReadPredicatesRefuseIncompleteCensusAndPartialRowsOmitNegativeFacts() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let record = DomainAgentSessionInventoryRecord(
            sessionID: target, name: "Unknown endpoints", workspaceID: workspace, isLoaded: true,
            runState: .idle, lastActivityAt: Date()
        )
        let source = LoadedProjectionSource(records: [record])
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { record in
                runtime.record(id: record.id).map { $0.isActive && $0.generation == record.generation } ?? false
            }, isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let predicates: [[String: Value]] = [
            ["has_links": .bool(false)], ["orphaned": .bool(false)], ["role": .string("overseer")]
        ]
        for predicate in predicates {
            let batch = AgentSessionAdministrationAuthorizedBatch(
                request: .init(
                    operation: .adminInventory,
                    caller: .agentSession(caller),
                    arguments: ["filter": .object(predicate)]
                ), scope: scope,
                leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
            )
            let value = try await handler.perform(batch)
            XCTAssertEqual(value.objectValue?["code"], .string("inventory_incomplete"))
            XCTAssertNil(value.objectValue?["sessions"], "unknown endpoints must not yield actionable candidate IDs")
        }
        let snapshot = DomainAgentSessionInventorySnapshot(records: [record], edges: [], isComplete: false)
        let row = try XCTUnwrap(AgentSessionInventoryRendering.row(record, snapshot: snapshot, now: Date()).objectValue)
        XCTAssertNil(row["link_count"])
        XCTAssertNil(row["roles"])
        XCTAssertNil(row["orphaned"])
        XCTAssertEqual(row["links_complete"], .bool(false))
        XCTAssertEqual(row["orphan_status_complete"], .bool(false))
    }

    /// W0(b): actual saved hydration and scheduled idle dispatch, with no pre-dispatch refresh.
    func testQuietW0OrdinaryBaselineCurrencyAtActiveInactiveAndSavedHostDispatch() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            for placement in ["active", "inactive", "saved"] {
                let selectedID = UUID(), targetID = placement == "active" ? selectedID : UUID()
                let factory: WindowStateCompositionFactory.AgentModeViewModelFactory = { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
                        headlessProviderFactory: { _, _ in XCTFail("Dispatch must stop before a provider")
                            return AgentSessionLinkCapturingHeadlessProvider()
                        },
                        mcpServerEnabler: { false }, testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    return vm
                }
                let fixture = try await LoadedWindowFixture.make(
                    activeID: selectedID, parentID: nil, agentFactory: factory,
                    processRuntime: placement == "saved" ? AppDomainRuntimeComposition.shared.runtime : nil
                )
                addTeardownBlock { @MainActor in await fixture.cleanup() }
                var carriers = try XCTUnwrap(fixture.carriers)
                let selectedTab = try XCTUnwrap(carriers.composeTabs.first)
                let targetTab: ComposeTabState
                if placement == "inactive" {
                    targetTab = ComposeTabState(name: "Inactive W0", activeAgentSessionID: targetID)
                    carriers.composeTabs.append(targetTab)
                    fixture.carriers = carriers
                } else { targetTab = selectedTab }
                fixture.indexEntries[targetID] = AgentSessionIndexEntry(
                    id: targetID, tabID: targetTab.id, name: "Quiet W0", savedAt: .distantPast,
                    itemCount: 2, autoEditEnabled: false, hasUnknownConversationContent: false,
                    isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
                )
                try await fixture.installCarriers()
                if placement == "saved" { _ = try await fixture.persistActiveCarriers() }
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let rows = [
                    AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), kind: .user, text: "Ordinary request", sequenceIndex: 0),
                    AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 2), kind: .assistant, text: "Ordinary completion", sequenceIndex: 1)
                ]
                let url = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                    id: targetID, workspaceID: workspace.id, composeTabID: targetTab.id, name: "Quiet W0",
                    transcript: AgentTranscriptIO.buildTranscript(from: rows, terminalState: .idle),
                    agentKind: "openCode", lastRunState: "idle"
                ), for: workspace)
                addTeardownBlock { try? FileManager.default.removeItem(at: url) }
                let vm = fixture.window.agentModeViewModel
                let runtime: AgentSessionLinkExecutionRuntime
                let session: AgentTabSession
                if placement == "saved" {
                    let manager = WindowStatesManager.shared
                    let keys = KeyManager()
                    let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
                    manager.sessionLinkHost.beginPreparedOversightPreparation(targetID)
                    addTeardownBlock { @MainActor in manager.sessionLinkHost.endPreparedOversightPreparation(targetID) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(
                        targetID, providerEnvironment: .init(resources: .live(), settings: settings), isStillAuthorized: { true }
                    ).get()
                    let host = try XCTUnwrap(writer.scope.executableHost)
                    XCTAssertEqual(host.route.identity.kind, .independent)
                    addTeardownBlock { @MainActor in
                        let drain = host.beginFinalShutdown()
                        drain.startIfNeeded()
                        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
                        XCTAssertEqual(result, .released)
                    }
                    session = writer.session
                    runtime = try XCTUnwrap(host.scope.linkExecution)
                } else {
                    session = await vm.ensureSessionReady(tabID: targetTab.id)
                    runtime = vm.linkExecutionRuntime
                }
                XCTAssertEqual(session.activeAgentSessionID, targetID)
                if placement == "inactive" { XCTAssertNotEqual(vm.currentTabID, targetTab.id) }
                session.oversight.autoWakeOnUpdates = true
                let laterOrdinary = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 3), kind: .assistant, text: "Later ordinary completion", sequenceIndex: 2)
                session.appendItem(laterOrdinary)
                let endpoint = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: targetTab.id))
                let observed = expectation(description: "\(placement) actual routine idle boundary")
                var currentAtDispatch = false
                runtime.test_beforeRoutineIdleFollowUpStart = { candidate, _ in
                    XCTAssertTrue(candidate === session)
                    let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: candidate)
                    currentAtDispatch = AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(for: candidate, projectionProtection: protection)
                    XCTAssertEqual(candidate.transcript.turns.last?.conclusionActivityID, laterOrdinary.id)
                    XCTAssertEqual(candidate.transcript.turns.last?.completedAt, laterOrdinary.timestamp)
                    observed.fulfill()
                    return false
                }
                defer { runtime.test_beforeRoutineIdleFollowUpStart = nil }
                runtime.agentSessionLinkPublishPromptInventory(
                    AgentSessionLinkAutoWakeTests.inventory(observerSessionID: targetID, revision: 1), to: endpoint
                )
                runtime.agentSessionLinkPublishPassiveStatusNotices(
                    AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: endpoint), to: endpoint
                )
                await fulfillment(of: [observed], timeout: 5)
                XCTAssertTrue(currentAtDispatch, "\(placement): cannot silently manufacture baseline currency")
                XCTAssertNil(session.activeRunOwnership, "The observer hook cannot start a fake provider run")
                XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, selectedTab.id)
            }
        }
    }

    func testHistoricalAndStashedMetadataResolutionDoesNotChangeVisibleBindingOrHydrate() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let current = UUID(), historical = UUID(), stashed = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: current, parentID: nil, stashedID: stashed)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            let tab = try XCTUnwrap(fixture.carriers?.composeTabs.first)
            fixture.indexEntries[historical] = AgentSessionIndexEntry(
                id: historical, tabID: tab.id, name: "Historical", savedAt: .distantPast,
                itemCount: 0, autoEditEnabled: false, hasUnknownConversationContent: false,
                isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
            try await fixture.installCarriers()
            _ = try await fixture.persistActiveCarriers()
            // The production resolver point-reads the saved payload, not a sidebar index.
            let savedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            for id in [historical, stashed] {
                let carrier = try XCTUnwrap(fixture.indexEntries[id])
                var payload = AgentSession(
                    id: id, workspaceID: savedWorkspace.id, composeTabID: carrier.tabID,
                    name: carrier.name, agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
                )
                // The index and durable payload must describe the same provenance.
                payload.parentSessionID = carrier.parentSessionID
                payload.createdByOverseerSessionID = carrier.createdByOverseerSessionID
                payload.organizationalParentID = carrier.organizationalParentID
                payload.delegationScopeID = carrier.delegationScopeID
                let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: savedWorkspace)
                addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            }
            let vm = fixture.window.agentModeViewModel
            let requester = vm.session(for: tab.id)
            _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: current, on: requester, updateWorkspaceMetadata: true))
            requester.hasLoadedPersistedState = true
            requester.recordRestorationAuthoritative(.persistedPayloadApplied)
            _ = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: tab.id)
            let selected = fixture.window.promptManager.activeComposeTabID
            let runtimeCount = vm.sessions.count
            for id in [historical, stashed] {
                let location = try await AppSavedAgentSessionExecution.resolve(id, domain: fixture.runtime, isStillAuthorized: { true }).target
                XCTAssertEqual(location.entry.id, id)
                XCTAssertNotNil(location.carrier(in: savedWorkspace))
                XCTAssertFalse(WindowStatesManager.shared.sessionLinkHost.hasPreparedRuntime(id), "Metadata lookup must not create a runtime")
                if id == stashed {
                    // A conflicting durable claim, not a mutable sidebar replica, must fail closed.
                    let tab = ComposeTabState(activeAgentSessionID: id)
                    var duplicate = WorkspaceModel(name: "Conflicting saved identity", repoPaths: [])
                    duplicate.customStoragePath = fixture.directory.appendingPathComponent("conflicting-sessions")
                    duplicate.composeTabs = [tab]
                    duplicate.activeComposeTabID = tab.id
                    let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: 101)
                    let created = try await authority.create(duplicate, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: duplicate))
                    XCTAssertEqual(created.disposition, .applied)
                    var conflicting = AgentSession(id: id, workspaceID: duplicate.id, composeTabID: tab.id, name: "Conflicting")
                    conflicting.parentSessionID = UUID()
                    _ = try await AgentSessionDataService.shared.saveAgentSession(conflicting, for: duplicate)
                    do {
                        _ = try await AppSavedAgentSessionExecution.resolve(id, domain: fixture.runtime, isStillAuthorized: { true })
                        XCTFail("Conflicting saved carriers must not choose a writer")
                    } catch AgentSavedSessionTargetLoader.Failure.ambiguous {
                        XCTAssertFalse(WindowStatesManager.shared.sessionLinkHost.hasPreparedRuntime(id))
                    }
                }
            }
            XCTAssertTrue(AgentSessionLinkRuntimeBridge.shared.delegationScopes.pendingRequests(forTab: tab.id, sessionID: current).isEmpty)
            XCTAssertEqual(vm.sessions.count, runtimeCount)
            XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, selected)
            XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.composeTabs.first?.activeAgentSessionID, current)
        }
    }

    func testTargetedChildLinkUsesGlobalOrApprovedExactConsentAndReturnsActualOutcome() async throws {
        try await assertTargetedChildLink(global: true, ownChild: true)
        try await assertTargetedChildLink(global: true, ownChild: false)
        try await assertTargetedChildLink(global: false, ownChild: true)
        try await assertTargetedChildLink(global: false, ownChild: false)
    }

    func testTargetedPostLinkRevocationReturnsPartialAndRetainsRetryReceipt() async throws {
        try await assertTargetedChildLink(global: true, ownChild: true, revokeAfterLink: true)
    }

    func testFullAccessOffAfterLinkRevalidatesConsentBeforeDelivery() async throws {
        try await assertTargetedChildLink(global: true, ownChild: false, revokeAfterLink: true, disableAfterLink: true)
    }

    func testReducedTargetApprovalReportsTheMissingCapabilitiesWithoutDelivering() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let runtime = AppDomainRuntimeComposition.shared.runtime
            // Both sides need canonical carriers: target preparation may refresh the shared
            // catalog before reduced consent is evaluated. It must not erase the observer.
            let observerFixture = try await LoadedWindowFixture.make(
                activeID: UUID(), parentID: nil, processRuntime: runtime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await observerFixture.cleanup() }
            let targetFixture = try await LoadedWindowFixture.make(
                activeID: UUID(), parentID: nil, processRuntime: runtime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await targetFixture.cleanup() }
            let vm = observerFixture.window.agentModeViewModel
            let tab = try XCTUnwrap(observerFixture.carriers?.composeTabs.first)
            let sessionID = try XCTUnwrap(tab.activeAgentSessionID)
            let session = try XCTUnwrap(vm.sessions[tab.id])
            XCTAssertTrue(session.permitsBoundOperationAndSave)
            XCTAssertEqual(session.persistentSessionBindingIdentity?.sessionID, sessionID)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: tab.id)
            let target = try XCTUnwrap(targetFixture.carriers?.composeTabs.first?.activeAgentSessionID)
            let bridge = AgentSessionLinkRuntimeBridge.shared
            var notices: [String] = []
            let previousGlobal = bridge.delegationScopes.isGlobalAutoApproveEnabled
            bridge.delegationScopes.isGlobalAutoApproveEnabled = { false }
            bridge.delegationScopes.test_scopeDecision = { _, text in notices.append(text) }
            addTeardownBlock { @MainActor in
                bridge.delegationScopes.test_scopeDecision = nil
                for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == sessionID {
                    bridge.delegationScopes.revoke(scopeID: scope.id)
                }
                bridge.delegationScopes.isGlobalAutoApproveEnabled = previousGlobal
            }
            let response = await bridge.requestTargetedOversight(observer: endpoint, targetSessionID: target, message: "say hi", idempotencyKey: UUID().uuidString)
            guard case let .string(rawID) = response.objectValue?["request_id"], let id = UUID(uuidString: rawID) else { return XCTFail("Expected one card; received \(response)") }
            _ = try bridge.delegationScopes.approve(requestID: id, capabilities: [.observe]).get()
            try await AsyncTestWait.waitUntil("precise reduced-consent notice") { notices.contains { $0.contains("missing_capabilities=control,restructure") } }
            XCTAssertFalse(notices.contains { $0.contains("task_delivered") || $0.contains("caller_changed_or_scope_revoked") })
            let link = await bridge.delegationActiveLink(observerSessionID: sessionID, targetSessionID: target)
            XCTAssertNil(link, "Reduced consent must not establish a management link")
        }
    }

    func testIdleDecisionIndeterminateSaveIsFlaggedAndPersistedOnlyRetriesStartWithoutAnotherRow() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            for mode in ["indeterminate", "persisted", "exhausted"] {
                let indeterminate = mode == "indeterminate"
                let exhausted = mode == "exhausted"
                let controller = MonitorFakeNativeController()
                var starts = 0
                let factory: WindowStateCompositionFactory.AgentModeViewModelFactory = { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in fatalError("Unexpected Codex") },
                        claudeControllerFactory: { _, _, _, _ in starts += 1
                            return controller
                        },
                        mcpServerEnabler: { true }, testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    return vm // Real pending-policy installer and lease; no catalog-witness stub.
                }
                let requesterID = UUID()
                let fixture = try await LoadedWindowFixture.make(activeID: requesterID, parentID: nil, agentFactory: factory)
                var cleaned = false
                addTeardownBlock { @MainActor in if !cleaned { await fixture.cleanup() } }
                try await fixture.installCarriers()
                let vm = fixture.window.agentModeViewModel
                let tab = try XCTUnwrap(fixture.carriers?.composeTabs.first)
                let session = vm.session(for: tab.id)
                _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: requesterID, on: session, updateWorkspaceMetadata: true))
                session.hasLoadedPersistedState = true
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.selectedAgent = .claudeCode
                fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                try await AsyncTestWait.waitUntil("notification provider available") { fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
                _ = try await fixture.persistActiveCarriers()
                var writes = 0
                vm.test_setAgentSessionSaver { _, _, _ in
                    writes += 1
                    if indeterminate { throw CocoaError(.fileWriteOutOfSpace) }
                    if writes == 1 { session.mcpFollowUpRunPending = true } // Drift after row save, before start.
                    return fixture.directory.appendingPathComponent("notice.json")
                }
                let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, windows: { [fixture.window] }, notifyCatalogChanged: { _ in })
                runtime.test_suppressDecisionDelivery = false
                if exhausted { runtime.test_decisionStartRetryDelay = .milliseconds(1) }
                var notices: [String] = []
                runtime.test_scopeDecision = { _, text in notices.append(text) }
                let grantTarget = UUID()
                let request = try runtime.requestScope(
                    requesterSessionID: requesterID, requesterTabID: tab.id, kind: .session(targetSessionID: grantTarget),
                    capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
                ).get()
                _ = try runtime.approve(requestID: request.id).get()
                let targets = [UUID(), UUID()]
                for target in targets {
                    runtime.notifyOverseeContinuation(
                        sessionID: requesterID, tabID: tab.id, requestID: UUID(),
                        result: "oversee target=\(target.uuidString); linked", outcome: "linked", targetSessionID: target
                    )
                }
                let exactPayload = notices.joined(separator: "\n")
                XCTAssertEqual(notices.count, 3)
                XCTAssertFalse(try XCTUnwrap(notices.first).contains(grantTarget.uuidString))
                if indeterminate {
                    try await AsyncTestWait.waitUntil("uncertain save flagged, never requeued") {
                        session.items.contains { $0.kind == .error && $0.text.contains("save is unconfirmed") } && runtime.test_pendingDecisionCount == 0
                    }
                    XCTAssertGreaterThanOrEqual(writes, 2, "Both write and compensating removal failed")
                    XCTAssertEqual(starts, 0)
                    session.notifyStateChanged()
                    XCTAssertEqual(runtime.test_pendingDecisionCount, 0)
                    XCTAssertEqual(AgentModeViewModel.delegationDecisionOutcome(.blocked(.persistenceIndeterminate)), .indeterminate)
                } else {
                    try await AsyncTestWait.waitUntil("saved row remains owned for start-only retry") {
                        runtime.test_pendingDecisionStartCount == 1 || (exhausted && session.items.contains { $0.kind == .error && $0.text.contains("after five retries") })
                    }
                    let rows = session.items.filter { $0.kind == .user }
                    XCTAssertEqual(rows.count, 1)
                    let row = try XCTUnwrap(rows.first)
                    let encoded = try JSONEncoder().encode(AgentTranscriptRequestAnchor(from: row))
                    let restored = try JSONDecoder().decode(AgentTranscriptRequestAnchor.self, from: encoded).toItem()
                    let batch = try XCTUnwrap(AgentTranscriptRow.delegationBatch(for: restored))
                    XCTAssertEqual(batch.decisions.map(\.outcome), ["granted", "linked", "linked"])
                    XCTAssertEqual(batch.decisions.compactMap(\.targetSessionID), [grantTarget] + targets)
                    XCTAssertEqual(batch.decisions.map(\.text), notices)
                    XCTAssertEqual(batch.text, exactPayload)
                    XCTAssertEqual(row.text, exactPayload)
                    let lookalike = AgentChatItem.user(exactPayload)
                    let legacy = try JSONDecoder().decode(AgentTranscriptRequestAnchor.self, from: JSONEncoder().encode(AgentTranscriptRequestAnchor(from: lookalike))).toItem()
                    XCTAssertNil(AgentTranscriptRow.delegationBatch(for: lookalike))
                    XCTAssertNil(AgentTranscriptRow.delegationBatch(for: legacy))
                    XCTAssertEqual(starts, 0)
                    if exhausted {
                        try await AsyncTestWait.waitUntil("bounded retries visibly give up without another row") {
                            runtime.test_pendingDecisionCount == 0 && session.items.contains { $0.kind == .error && $0.text.contains("after five retries") }
                        }
                        XCTAssertEqual(starts, 0)
                        XCTAssertEqual(writes, 1)
                        session.mcpFollowUpRunPending = false
                        session.notifyStateChanged()
                        XCTAssertEqual(runtime.test_pendingDecisionCount, 0)
                    } else {
                        session.mcpFollowUpRunPending = false
                        try await AsyncTestWait.waitUntil("saved notice starts without another approval or append", timeout: 15) { await controller.sentCount == 1 }
                        let sent = await controller.sentMessages
                        XCTAssertEqual(sent, [exactPayload])
                        XCTAssertEqual(starts, 1)
                    }
                    XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.id), rows.map(\.id))
                    let failedStart = try AgentSessionLinkSendDelivery(targetItemID: XCTUnwrap(rows.first?.id), acceptedAt: Date(), deliveryState: .runStartFailed, resultingRunState: "idle")
                    XCTAssertEqual(AgentModeViewModel.delegationDecisionOutcome(.delivered(failedStart)), .persisted(failedStart))
                }
                runtime.freezeForTermination()
                vm.test_setAgentSessionSaver { _, _, _ in fixture.directory.appendingPathComponent("notice.json") }
                await fixture.cleanup()
                cleaned = true
            }
        }
    }

    func testTargetedPostDeliveryRevocationReportsAcceptedPartialWithoutDuplicateTask() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "revoke-after-delivery")
    }

    func testExactTargetApprovalContinuesColdSavedLinkAndManagedTaskWithoutUserTurn() async throws {
        try await assertExactTargetFlow(placement: "current")
    }

    func testExactTargetApprovalPreparesHistoricalSessionWithoutRebindingVisibleTab() async throws {
        try await assertExactTargetFlow(placement: "historical")
    }

    func testExactTargetApprovalPreparesStashedSessionWithoutUnstashing() async throws {
        try await assertExactTargetFlow(placement: "stashed")
    }

    func testExactTargetApprovalPreparesInactiveWorkspaceWithoutSwitchingIt() async throws {
        try await assertExactTargetFlow(placement: "inactive")
    }

    func testPeerWindowSendsTextWithoutConsumingTheWritersAttachments() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let controller = MonitorFakeNativeController()
            let fixture = try await LoadedWindowFixture.make(
                activeID: UUID(), parentID: nil, agentFactory: humanSessionFactory(controller) {}
            )
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            _ = try await fixture.persistActiveCarriers()
            let window = fixture.window, vm = window.agentModeViewModel
            let settings = window.apiSettingsViewModel
            let connected = settings.isClaudeCodeConnected, cli = settings.claudeCodeCLIStatus
            defer {
                settings.isClaudeCodeConnected = connected
                settings.test_setClaudeCodeCLIStatus(cli)
            }
            settings.isClaudeCodeConnected = true
            settings.test_setClaudeCodeCLIStatus(.binaryPresent)
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let created = try await vm.createHumanSessionWithoutActivation(
                sessionName: "Shared chat",
                selection: .init(role: .pair, agentRaw: "claudeCode", modelRaw: "claude-fable-5-2", reasoningEffortRaw: nil, modelParameterSelections: []),
                expectedWorkspaceID: workspace.id
            )
            guard case let .created(id, tab, _) = created else { return XCTFail("Expected a saved session") }
            let writer = try XCTUnwrap(vm.runtimeWriter(sessionID: id))
            let actions = try XCTUnwrap(AgentWindowSessionActions.live(writer.identity, tabID: tab))
            let session = writer.session
            let image = AgentFileAttachment(source: .localFile(path: fixture.directory.appendingPathComponent("private.png").path))
            let file = AgentTaggedFileAttachment(relativePath: "private.txt", displayName: "private.txt")
            session.pendingFileAttachments = [image]
            session.pendingTaggedFileAttachments = [file]
            vm.storeDraftText(for: tab, "owner draft")
            let result = await actions.submit("peer text only")
            guard result == .submitted else { return XCTFail("The peer should send its text: \(result)") }
            try await AsyncTestWait.waitUntil("peer message dispatch", timeout: 15) { await controller.sentCount == 1 }
            let messages = await controller.sentMessages
            XCTAssertTrue(messages.first?.contains("peer text only") == true)
            let row = try XCTUnwrap(session.items.last { $0.kind == .user })
            XCTAssertTrue(row.attachments.isEmpty)
            XCTAssertTrue(row.taggedFileAttachments.isEmpty)
            XCTAssertEqual(session.pendingFileAttachments, [image])
            XCTAssertEqual(session.pendingTaggedFileAttachments, [file])
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "owner draft")
            _ = await vm.cancelAgentRun(target: vm.makeRunCancelTarget(tabID: tab, session: session))
        }
    }

    func testLiveSubagentChildHostInteractionSendStopQuestionAndAutoHandoff() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let controller = MonitorFakeNativeController()
            await controller.setSupportsCooperativeSteering(true)
            let fixture = try await LoadedWindowFixture.make(activeID: UUID(), parentID: nil)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            _ = try await fixture.persistActiveCarriers()
            let window = fixture.window
            let vm = window.agentModeViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
            XCTAssertTrue(adopted)
            let parentHost = vm.runtimeHost
            let parentActivation = try XCTUnwrap(parentHost.workspaceActivation)
            let parentTabID = try XCTUnwrap(window.promptManager.activeComposeTabID)
            let settings = window.apiSettingsViewModel
            let connected = settings.isClaudeCodeConnected, cli = settings.claudeCodeCLIStatus
            defer {
                settings.isClaudeCodeConnected = connected
                settings.test_setClaudeCodeCLIStatus(cli)
            }
            settings.isClaudeCodeConnected = true
            settings.test_setClaudeCodeCLIStatus(.binaryPresent)

            let parentSessionID = try XCTUnwrap(workspace.composeTabs.first(where: { $0.id == parentTabID })?.activeAgentSessionID)

            // Compose a genuine independent child AgentSessionRuntimeHost (retainedChildSessionID == childID, savedCarrierSessionID == nil).
            let allocation = AgentSessionCreationClaim(workspaceID: workspace.id)
            let childID = allocation.sessionID
            let routeResources = try XCTUnwrap(parentHost.route.makeChildExecutionRoute())
            let executionLease = try XCTUnwrap(routeResources.owner.acquire(.execution))
            let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
                FileManager.default.temporaryDirectory.path
            }
            let diagnostics = AppAgentSessionLinkCatalogEventSink()
            let perf = AppAgentModePerfRecorder()
            let childHost = AgentSessionRuntimeHost(
                route: routeResources.owner.route,
                executionRouteLease: executionLease,
                workspacePath: paths.sessionWorkspacePath,
                runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
                connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
                modelRouterSettingsStore: parentHost.modelRouterSettingsStore,
                catalogDiagnosticsSink: diagnostics,
                perfRecorder: perf,
                providerResources: parentHost.providerResources,
                claudeControllerFactory: { _, _, _, _ in controller }
            )
            await routeResources.owner.requestTerminalDisposal()
            addTeardownBlock { @MainActor in
                if !childHost.scope.hasReleasedWriterClaims {
                    let drain = childHost.beginAuthorizedRetirement()
                    _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                }
            }

            let childActivation = try await parentActivation.makeChildActivation(
                routeID: childHost.routeID, workspace: workspace, childSessionID: childID
            )
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id,
                workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { _ in "Live Subagent" },
                isSuppressed: { false },
                attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
            )
            let canonical = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspace.id) { id in
                guard let snapshot = await childActivation.authority.canonicalWorkspaceSnapshot(id),
                      snapshot.document.workspaceID == id, snapshot.health != .removed else { return nil }
                return try? WorkspaceModel.sessionWorkspace(from: snapshot.document)
            }
            childHost.scope.persistence.composition = storage.persistenceComposition(scope: childHost.scope, canonicalStorage: canonical)
            try await childHost.installWorkspaceActivation(
                childActivation, attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory,
                suppressesAttachmentPersistence: false
            )
            try await childActivation.retainHostFileResources(rootIDs: [])
            try childHost.installHostRunExecution(
                sessionTitle: { _ in "Live Subagent" },
                settings: parentHost.modelRouterSettingsStore,
                perf: perf,
                diagnostics: diagnostics
            )
            try await childHost.registerHostCatalog(service: routeResources.transport)
            childHost.scope.retainExecutableHost()

            let creation = try await AgentHostSessionCreation.publish(
                on: childHost,
                allocation: allocation,
                kind: .child(parentID: parentSessionID),
                name: "Live Subagent",
                connectionID: nil,
                validateSource: { true },
                sourceIsCurrent: { true },
                provesSource: { _ in true }
            )
            let childSession = creation.command.writer.session
            childSession.selectedAgent = .claudeCode
            childSession.selectedModelRaw = "claude-opus-4-6"
            childSession.selectedClaudeEffortRaw = "high"
            let committed = try await creation.commitConfiguredCreation()
            let childWriter = committed.writer
            let childTabID = childSession.tabID
            await controller.installOwnedRouteConnector { receipt in
                _ = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: childTabID)
            }

            // Refresh the window's workspace projection so the newly published subagent tab is visible in the sidebar.
            let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            let updatedWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertTrue(updatedWorkspace.composeTabs.contains { $0.id == childTabID && $0.activeAgentSessionID == childID })

            // Verify live headless actions resolve for the independent child host with no peer window to reveal.
            let liveActions = try XCTUnwrap(AgentWindowSessionActions.live(childWriter.identity, tabID: childTabID))
            XCTAssertNil(liveActions.reveal)

            // Mark the subagent as actively running and click it from the sidebar.
            let initialRunID = UUID()
            childSession.installRunID(initialRunID)
            childSession.runState = .running
            childHost.scope.presentation.runStateChanged(childSession)

            vm.setAgentModeActive(true)
            let sidebar = AgentSidebarActiveRowActions()
            sidebar.bind(agentModeVM: vm, promptManager: window.promptManager)
            let childRow = try XCTUnwrap(vm.agentChatsSidebarSessions(for: updatedWorkspace.composeTabs).first { $0.tabID == childTabID })
            sidebar.select(.init(
                session: childRow, workspaceID: workspace.id, isActive: false, runState: .running,
                attentionRunState: nil, oversight: .none, isSelected: false, showsSelectionPresentation: false,
                isInteractionEnabled: true, commandProgressKind: nil
            ))
            try await AsyncTestWait.waitUntil("clicking running subagent opens it in-pane") {
                vm.ui.sharedSession.current?.tabID == childTabID
            }
            XCTAssertNil(vm.ui.runningSessionTranscript.transcript, "Running subagent must not open the read-only modal sheet")
            XCTAssertEqual(window.promptManager.activeComposeTabID, childTabID)
            XCTAssertNil(vm.sessions[childTabID], "Opening the subagent in-pane must preserve the single writer")

            let projection = try XCTUnwrap(vm.ui.sharedSession.current)
            XCTAssertTrue(projection.isRetainedSession)
            XCTAssertTrue(projection.isSubagent)
            XCTAssertTrue(projection.canSend)
            XCTAssertEqual(projection.transcript.snapshot?.providerDisplayName, AgentProviderKind.claudeCode.displayName)
            XCTAssertEqual(projection.transcript.snapshot?.effortDisplayName, "High")
            XCTAssertEqual(projection.transcript.snapshot?.runState, .running)
            let originalTurn = try XCTUnwrap(projection.transcript.snapshot?.turn)
            let resolver = vm.ui.sharedSession.resolveActions
            vm.ui.sharedSession.resolveActions = { _, _ in nil }
            let refused = await projection.stop(originalTurn.cancellation)
            vm.ui.sharedSession.resolveActions = resolver
            XCTAssertFalse(refused, "A denied resolver must never fall through to the child host")
            XCTAssertEqual(childSession.runID, initialRunID)
            projection.draft.text = "Only in this window"

            // Switching away detaches the projection without disturbing the child host's independent lifetime.
            await window.promptManager.switchComposeTab(parentTabID)
            XCTAssertNil(vm.ui.sharedSession.current)
            XCTAssertTrue(childWriter.isCurrent)
            XCTAssertFalse(childHost.scope.isRetiring)
            XCTAssertEqual(childSession.runState, .running)

            // Switch back to the subagent tab and answer a pending ask_user question in-pane.
            await window.promptManager.switchComposeTab(childTabID)
            let reopened = try XCTUnwrap(vm.ui.sharedSession.current)
            XCTAssertEqual(reopened.tabID, childTabID)
            XCTAssertEqual(reopened.draft.text, "Only in this window")
            /// Reusing a provider request number after a reconnect creates a different Stop target.
            func pendingQuestion(generation: UInt64) -> AgentRequestUserInputRequest {
                AgentRequestUserInputRequest(
                    receipt: .fixture(.int(9), generation: generation), method: "item/tool/requestUserInput",
                    threadID: "t", turnID: "t", itemID: "i", questions: []
                )
            }
            childSession.pendingUserInputRequest = pendingQuestion(generation: 1)
            let obsoleteQuestion = AgentSessionRuntimeStore.captureSharedTurnTarget(for: childSession).cancellation
            childSession.pendingUserInputRequest = pendingQuestion(generation: 2)
            let stoppedReplacement = await reopened.stop(obsoleteQuestion)
            XCTAssertFalse(stoppedReplacement)
            XCTAssertEqual(childSession.pendingUserInputRequest?.receipt, pendingQuestion(generation: 2).receipt)
            childSession.pendingUserInputRequest = nil
            let detachedStop = await projection.stop(originalTurn.cancellation)
            XCTAssertFalse(detachedStop)
            XCTAssertEqual(childSession.runID, initialRunID)

            let question = AgentAskUserQuestion(
                id: "q1",
                header: "Confirm",
                question: "Proceed with subagent patch?",
                options: [
                    AgentAskUserOption(label: "Test", description: "Run tests"),
                    AgentAskUserOption(label: "Review", description: "Review changes")
                ],
                allowsMultiple: true,
                allowsCustom: false
            )
            let askInteraction = AgentAskUserInteraction(
                id: UUID(),
                title: "Subagent Question",
                context: nil,
                timeoutSeconds: 30,
                askedAt: Date(),
                questions: [question]
            )
            let childInteractions = try XCTUnwrap(childHost.scope.installedInteractions)
            let askTask = Task { @MainActor in
                try await childInteractions.askUser(command: committed, interaction: askInteraction)
            }
            defer { askTask.cancel() }
            try await AsyncTestWait.waitUntil("pending question surfaces in-pane") {
                if case let .askUser(pending) = reopened.transcript.snapshot?.pendingInteraction {
                    return pending.interaction.id == askInteraction.id && reopened.transcript.snapshot?.runState == .waitingForQuestion
                }
                return false
            }
            reopened.updateAskUserDraft(
                interactionID: askInteraction.id,
                questionID: "q1",
                draft: AgentAskUserDraft(selectedOptionLabels: ["Test"], customResponse: "")
            )
            // No event-loop turn between edits. The next edit must start with the first selection.
            var second = try XCTUnwrap(reopened.latestAnswer(interactionID: askInteraction.id, questionID: "q1"))
            second.selectedOptionLabels.append("Review")
            reopened.updateAskUserDraft(interactionID: askInteraction.id, questionID: "q1", draft: second)
            guard case let .askUser(answer)? = reopened.transcript.snapshot?.pendingInteraction else {
                return XCTFail("Expected immediate answer feedback")
            }
            XCTAssertEqual(answer.draftsByQuestionID["q1"]?.selectedOptionLabels, ["Test", "Review"])
            XCTAssertNil(reopened.latestAnswer(interactionID: UUID(), questionID: "q1"))
            reopened.resolveAskUserResponse(interactionID: askInteraction.id, skipAll: false)
            let askResponse = try await askTask.value
            XCTAssertFalse(askResponse.skipped)
            XCTAssertFalse(askResponse.timedOut)
            XCTAssertEqual(askResponse.answersByQuestionID["q1"]?.selectedOptions, ["Test", "Review"])

            // Clear the synthetic run ID and send a real turn through the child host's submission pipeline.
            _ = childSession.clearRunID(ifCurrent: initialRunID)
            childSession.runState = .completed
            // Hold prepared-oversight preparation briefly so we can send & stop before automatic handoff.
            WindowStatesManager.shared.sessionLinkHost.beginPreparedOversightPreparation(childID)
            var endedPreparation = false
            defer {
                if !endedPreparation {
                    WindowStatesManager.shared.sessionLinkHost.endPreparedOversightPreparation(childID)
                }
            }
            let staleSend = await reopened.send("late steer", expected: originalTurn)
            guard case .blocked = staleSend else { return XCTFail("A finished run must reject stale steering") }
            childSession.pendingHandoff.providerSwitchDelivery = .ready
            let handoff = await reopened.send("premature provider handoff")
            childSession.pendingHandoff.providerSwitchDelivery = nil
            XCTAssertEqual(handoff, .blocked(message: AgentSessionLinkSendFailure.providerHandoverNeedsReview.message))
            childSession.selectedAgent = .codexExec
            let control = await reopened.send("/computer-use off")
            childSession.selectedAgent = .claudeCode
            guard case .blocked = control else { return XCTFail("Local controls must never reach a provider") }
            XCTAssertFalse(childSession.items.contains { $0.text.contains("/computer-use off") })
            XCTAssertEqual(reopened.draft.text, "Only in this window")
            let sendResult = await reopened.send("start a fresh turn")
            XCTAssertEqual(sendResult, .submitted)
            try await AsyncTestWait.waitUntil("subagent turn dispatches through child host", timeout: 15) {
                await controller.sentCount == 1
            }
            let sentMessages = await controller.sentMessages
            XCTAssertTrue(sentMessages.first?.contains("start a fresh turn") == true)
            XCTAssertNil(vm.sessions[childTabID])

            try await AsyncTestWait.waitUntil("first turn is live and visible") {
                childSession.runState.isActive && !childSession.claudeExpectedTurnIDs.isEmpty
                    && reopened.transcript.snapshot?.turn == AgentSessionRuntimeStore.captureSharedTurnTarget(for: childSession)
            }
            let active = try XCTUnwrap(reopened.transcript.snapshot?.turn)
            let activeRunID = try XCTUnwrap(active.cancellation.expectedRunID)
            let staleStop = await reopened.stop(originalTurn.cancellation)
            XCTAssertFalse(staleStop)
            XCTAssertEqual(childSession.runID, activeRunID)
            // Stop between the claim and the workspace response must fence even an active steer.
            var fenced = false
            let observation = childHost.scope.presentation.observeTranscriptChanges(for: childSession) {
                guard !fenced, childSession.composerStartCancellation != nil else { return }
                fenced = true
                childSession.stopState.invalidateScheduledStarts()
            }
            let late = await reopened.send("discard this late steer", expected: active)
            observation.cancel()
            XCTAssertTrue(fenced)
            guard case .blocked = late else { return XCTFail("A stopped steer must not publish a row") }
            XCTAssertFalse(childSession.items.contains { $0.text.contains("discard this late steer") })
            XCTAssertEqual(childSession.runID, activeRunID)
            try await AsyncTestWait.waitUntil("reader receives the new Stop generation") {
                reopened.transcript.snapshot?.turn == AgentSessionRuntimeStore.captureSharedTurnTarget(for: childSession)
            }
            let steer = await reopened.send("steer live subagent", expected: reopened.transcript.snapshot?.turn)
            XCTAssertEqual(steer, .submitted)
            try await AsyncTestWait.waitUntil("second input reaches the same live provider", timeout: 15) {
                await controller.sentCount == 2
            }
            let deliveries = await controller.sentDeliveries
            let messages = await controller.sentMessages
            XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
            XCTAssertTrue(messages.last?.contains("steer live subagent") == true)
            XCTAssertEqual(childSession.runID, activeRunID)
            XCTAssertNil(vm.sessions[childTabID])
            let stopTarget = try XCTUnwrap(reopened.transcript.snapshot?.turn.cancellation)
            let stopped = await reopened.stop(stopTarget)
            XCTAssertTrue(stopped)
            try await AsyncTestWait.waitUntil("subagent run settles after stop") {
                !childSession.runState.isActive && childHost.scope.settlement(for: childSession).canJoinHostDrain
            }

            try await AsyncTestWait.waitUntil("reader sees settlement while preparation holds the writer") {
                reopened.transcript.snapshot?.canHandOffToLocalTab == true
            }
            XCTAssertTrue(vm.ui.sharedSession.current === reopened)
            // Releasing preparation must automatically move the tab onto the normal local host
            // without adopting the pinned child host as the window's workspace runtimeHost.
            try await verifyPendingChildWithdrawal(
                reader: reopened, owner: childWriter, actions: liveActions, window: window
            )
            WindowStatesManager.shared.sessionLinkHost.endPreparedOversightPreparation(childID)
            endedPreparation = true
            try await AsyncTestWait.waitUntil("idle child begins retiring after preparation ends") {
                childHost.scope.isRetiring
            }
            try await AsyncTestWait.waitUntil("retiring child releases the sole writer") {
                childHost.scope.hasReleasedWriterClaims
            }
            try await AsyncTestWait.waitUntil("selected tab acquires the exact local writer") {
                vm.ui.sharedSession.current == nil && vm.sessions[childTabID]?.activeAgentSessionID == childID
            }
            try await AsyncTestWait.waitUntil("local session finishes loading") {
                vm.sessions[childTabID]?.hasLoadedPersistedState == true
                    && vm.activeSessionLoadInProgressTabID == nil
            }
            XCTAssertTrue(vm.sessions[childTabID]?.qualifiedRestorationReadiness.isAuthoritative == true)
            XCTAssertTrue(vm.runtimeHost === parentHost, "Must never adopt a pinned child host as the window workspace host")
            XCTAssertEqual(vm.draftRuntime.text(for: childTabID), "Unsent turn\nFollow up after handoff")
        }
    }

    func testCommandCenterHumanCreationAndExistingSendLeaveRegularPresentationUnchanged() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            var starts = 0
            let controller = MonitorFakeNativeController()
            let factory = humanSessionFactory(controller) { starts += 1 }
            let fixture = try await LoadedWindowFixture.make(activeID: UUID(), parentID: nil, agentFactory: factory)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            _ = try await fixture.persistActiveCarriers()
            let window = fixture.window, vm = window.agentModeViewModel
            let priorConnected = window.apiSettingsViewModel.isClaudeCodeConnected
            let priorCLIStatus = window.apiSettingsViewModel.claudeCodeCLIStatus
            // The controller is fake; its provider availability must be fake too, rather than
            // depending on the developer's installed CLI/login or bypassing production admission.
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            window.apiSettingsViewModel.test_setClaudeCodeCLIStatus(.binaryPresent)
            defer {
                window.apiSettingsViewModel.isClaudeCodeConnected = priorConnected
                window.apiSettingsViewModel.test_setClaudeCodeCLIStatus(priorCLIStatus)
            }
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let tab = try XCTUnwrap(window.promptManager.activeComposeTabID)
            vm.storeDraftText(for: tab, "regular foreground draft")
            let initialAgent = vm.selectedAgent, initialModel = vm.selectedModelRaw
            let focused = window.isCurrentlyFocused
            let selection = AgentSessionLanePolicy.RoleSelection(
                role: .pair,
                agentRaw: "claudeCode",
                modelRaw: "claude-fable-5-2",
                reasoningEffortRaw: nil,
                modelParameterSelections: []
            )
            let created = try await vm.createHumanSessionWithoutActivation(sessionName: "CC human", selection: selection, expectedWorkspaceID: workspace.id)
            guard case let .created(sessionID, tabID, binding) = created else { return XCTFail("Expected a proven first save, got \(created)") }
            let session = try XCTUnwrap(vm.sessions[tabID])
            XCTAssertEqual(session.selectedAgent.rawValue, selection.agentRaw)
            XCTAssertFalse(session.isMCPOriginated)
            XCTAssertNil(session.mcpControlContext)
            XCTAssertNil(session.parentSessionID)
            XCTAssertNil(session.createdByOverseerSessionID)
            XCTAssertNil(session.organizationalParentID)
            XCTAssertNil(session.delegationScopeID)
            XCTAssertEqual(session.currentRestorationBindingToken, binding)
            XCTAssertEqual(session.restorationReadiness, .authoritative(binding, .freshBindingDurablyCreated))
            XCTAssertEqual(starts, 0, "Creation must not start a provider")
            XCTAssertEqual(window.promptManager.activeComposeTabID, tab)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, tab)
            XCTAssertEqual(vm.currentTabID, tab)
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "regular foreground draft")
            let props = AgentComposerProjection.props(vm: vm, subject: .tab(tabID))
            XCTAssertEqual(props.currentTabID, tabID)
            XCTAssertEqual(props.selectedAgent, session.selectedAgent)
            XCTAssertEqual(props.attachments.attachments, session.pendingFileAttachments)
            XCTAssertEqual(props.autoEffortServiceName, vm.makeComposerProps().autoEffortServiceName)
            XCTAssertNil(props.stagedSlashCommand)
            let endpoint = try XCTUnwrap(vm.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID))
            let row = CommandCenterSessionRow(
                sessionID: sessionID, workspaceID: workspace.id, tabID: tabID, name: "CC human",
                provider: nil, attention: .idle, detail: nil, provenance: .live(endpoint, sequence: 0, observedAt: Date())
            )
            let settings = GlobalSettingsStore.shared
            let priorGate = settings.experimentalCommandCenter()
            defer { settings.setExperimentalCommandCenter(priorGate, commit: false) }
            settings.setExperimentalCommandCenter(false, commit: false)
            XCTAssertFalse(CommandCenterSubmissionHost.edit(row, .togglePin))
            settings.setExperimentalCommandCenter(true, commit: false)
            XCTAssertTrue(CommandCenterSubmissionHost.edit(row, .togglePin))
            XCTAssertTrue(window.promptManager.currentComposeTabs.first { $0.id == tabID }?.isPinned == true)
            XCTAssertTrue(CommandCenterSubmissionHost.edit(row, .rename("CC renamed")))
            XCTAssertEqual(window.promptManager.currentComposeTabs.first { $0.id == tabID }?.name, "CC renamed")
            let otherIncarnation = DomainAgentSessionLinkEndpointIdentity(
                windowID: endpoint.windowID, workspaceID: endpoint.workspaceID,
                tabID: endpoint.tabID, sessionID: endpoint.sessionID,
                persistentBindingGeneration: endpoint.persistentBindingGeneration,
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration &+ 1
            )
            let staleBindingRow = CommandCenterSessionRow(
                sessionID: sessionID, workspaceID: workspace.id, tabID: tabID, name: row.name,
                provider: nil, attention: .idle, detail: nil, provenance: .live(otherIncarnation, sequence: 0, observedAt: Date())
            )
            XCTAssertFalse(CommandCenterSubmissionHost.canEdit(staleBindingRow))
            XCTAssertFalse(CommandCenterSubmissionHost.edit(staleBindingRow, .rename("Must not rename another incarnation")))
            XCTAssertEqual(window.promptManager.currentComposeTabs.first { $0.id == tabID }?.name, "CC renamed")
            let staleRow = CommandCenterSessionRow(sessionID: sessionID, workspaceID: UUID(), tabID: tabID, name: "Wrong project", provider: nil, attention: .idle, detail: nil, provenance: row.provenance)
            XCTAssertFalse(CommandCenterSubmissionHost.edit(staleRow, .rename("Must not rename")))
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(vm.currentTabID, tab)
            let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: session))
            XCTAssertEqual(target.expectedSourceAgentSessionID, sessionID)
            XCTAssertEqual(target.route, .existingAgentSession)
            vm.storeDraftText(for: tabID, "CC actual human turn")
            let sent = await vm.submitUserTurnCreatingSessionIfNeeded(text: "CC actual human turn", target: target, createAndActivateSessionTab: {
                XCTFail("CC must never activate/create through Send")
                return nil
            })
            guard sent == .submitted else { return XCTFail("The production submit refused the fake connected provider: \(sent)") }
            try await AsyncTestWait.waitUntil("one native message dispatch", timeout: 15) { await controller.sentCount == 1 }
            let messages = await controller.sentMessages
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages[0].contains("CC actual human turn"))
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(window.promptManager.activeComposeTabID, tab)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "regular foreground draft")
            XCTAssertEqual(vm.selectedAgent, initialAgent)
            XCTAssertEqual(vm.selectedModelRaw, initialModel)
            XCTAssertEqual(window.isCurrentlyFocused, focused)
            _ = await vm.cancelAgentRun(target: vm.makeRunCancelTarget(tabID: tabID, session: session))
            // Exercise the real shared CC actions, not the compatibility model.send branch.
            let ccStore = AgentComposerUIStore(props: AgentComposerProjection.props(vm: vm, subject: .tab(tabID)))
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tabID), composerUI: ccStore, windowID: window.windowID)
            actions.storeDraft(tabID, "rejected from CC", 0)
            let blockedTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: session))
            let attempt = AgentComposerSubmitAttempt(id: UUID(), target: blockedTarget, inputRevision: 1, noticeRevision: 0, rawDraftSnapshot: "rejected from CC")
            guard case let .accepted(submission) = actions.send(attempt, "rejected from CC") else {
                return XCTFail("Exact inactive send refused")
            }
            XCTAssertTrue(ccStore.hasPendingSubmission(tabID: tabID))
            XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tab))
            actions.storeDraft(tabID, "newer typing", 0)
            window.apiSettingsViewModel.isClaudeCodeConnected = false
            let blocked = await submission.value
            guard case .blocked = blocked else { return XCTFail("Disconnected provider must reject before dispatch") }
            XCTAssertEqual(vm.draftRuntime.text(for: tabID), "rejected from CC\nnewer typing")
            XCTAssertFalse(ccStore.hasPendingSubmission(tabID: tabID))
            XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tabID))
            XCTAssertFalse(session.isComposerSubmissionInFlight)
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "regular foreground draft")
            XCTAssertEqual(vm.currentTabID, tab)
            XCTAssertEqual(starts, 1)
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            let priorAutoEdit = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
            defer { ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(priorAutoEdit) }
            var humanDraft = AgentComposerDraftState(text: "production host turn", agent: .claudeCode, model: selection.modelRaw)
            humanDraft.autoEdit = true
            let attachment = fixture.directory.appendingPathComponent("deliberate.txt")
            try Data("Command Center attachment".utf8).write(to: attachment)
            let receipt = await CommandCenterSubmissionHost.coordinator().send(
                target: .draft(projectID: workspace.id, draftID: humanDraft.id),
                text: humanDraft.text,
                windowID: window.windowID,
                selection: selection,
                attachments: [attachment],
                draftConfiguration: humanDraft
            )
            XCTAssertEqual(receipt.outcome, .sent, receipt.message ?? "production host receipt")
            let hostedID = try XCTUnwrap(receipt.sessionID)
            let hosted = try XCTUnwrap(CommandCenterSubmissionHost.owner(hostedID))
            XCTAssertTrue(hosted.session.autoEditEnabled)
            XCTAssertFalse(hosted.session.isMCPOriginated)
            XCTAssertEqual(hosted.session.restorationReadiness, .authoritative(hosted.binding, .freshBindingDurablyCreated))
            let firstTurn = try XCTUnwrap(hosted.session.items.first { $0.kind == .user })
            XCTAssertEqual(firstTurn.attachments.map(\.fileName), [attachment.lastPathComponent])
            try await AsyncTestWait.waitUntil("production host native dispatch", timeout: 15) { await controller.sentCount == 2 }
            XCTAssertEqual(vm.currentTabID, tab)
            XCTAssertEqual(window.promptManager.activeComposeTabID, tab)
            _ = await vm.cancelAgentRun(target: vm.makeRunCancelTarget(tabID: hosted.session.tabID, session: hosted.session))
        }
    }

    func testCommandCenterConversationLoadsExactInactiveTabWithoutChangingRegularPresentation() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let foregroundID = UUID(), targetID = UUID()
            var providerStarts = 0
            let factory: WindowStateCompositionFactory.AgentModeViewModelFactory = { windowID, prompt, manager, server in
                let vm = AgentModeViewModel(
                    testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                    codexControllerFactory: { _, _, _, _, _, _ in fatalError("Conversation loading must not start Codex") },
                    headlessProviderFactory: { _, _ in
                        providerStarts += 1
                        return AgentSessionLinkCapturingHeadlessProvider()
                    }, mcpServerEnabler: { false }, testMCPServer: server,
                    testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                )
                vm.promptManager = prompt
                vm.workspaceManager = manager
                return vm
            }
            let fixture = try await LoadedWindowFixture.make(activeID: foregroundID, parentID: nil, agentFactory: factory)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            let window = fixture.window, vm = window.agentModeViewModel
            let initial = try XCTUnwrap(fixture.carriers)
            let foregroundTab = try XCTUnwrap(initial.activeComposeTabID)
            if let prior = vm.sessions[foregroundTab] {
                prior.saveDebounceTask?.cancel()
                prior.persistedLoadTask?.cancel()
                await prior.persistedLoadTask?.value
            }
            _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: foregroundID, workspaceID: initial.id, composeTabID: foregroundTab, name: "Foreground",
                transcript: AgentTranscriptIO.buildTranscript(from: [.user("foreground conversation", sequenceIndex: 0)], terminalState: .idle),
                agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
            ), for: initial)
            vm.test_removeSession(tabID: foregroundTab)
            try await fixture.installCarriers()
            _ = await vm.ensureSessionReady(tabID: foregroundTab, reconnectActiveProviders: false)
            // Use the existing non-activating tab owner instead of manufacturing a document
            // replacement. Stashed carriers deliberately have no canonical runtime-owner route.
            let created = await window.promptManager.createBackgroundComposeTab(
                strategy: .blank, name: "Selected", freshAgentSessionID: targetID
            )
            let targetTab = try XCTUnwrap(created)
            await window.workspaceManager.awaitOwnSavesForWindowClose()
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertEqual(workspace.activeComposeTabID, foregroundTab)
            XCTAssertTrue(workspace.composeTabs.contains { $0.id == targetTab.id && $0.activeAgentSessionID == targetID })
            let rows = [AgentChatItem.user("selected conversation", sequenceIndex: 0), AgentChatItem.assistant("saved reply", sequenceIndex: 1)]
            let savedFile = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: targetID, workspaceID: workspace.id, composeTabID: targetTab.id, name: targetTab.name,
                transcript: AgentTranscriptIO.buildTranscript(from: rows, terminalState: .idle),
                agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
            ), for: workspace)
            fixture.carriers = workspace
            fixture.indexEntries[targetID] = AgentSessionIndexEntry(
                id: targetID, tabID: targetTab.id, name: targetTab.name, savedAt: Date(), itemCount: 2,
                autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
            try await fixture.installCarriers()
            vm.test_removeSession(tabID: targetTab.id)
            vm.storeDraftText(for: foregroundTab, "regular draft")
            let foregroundSnapshot = vm.ui.transcript.snapshot
            let selectedAgent = vm.selectedAgent
            let selectedModel = vm.selectedModelRaw
            let focus = window.isCurrentlyFocused
            let windows = WindowStatesManager.shared.allWindows.map(\.windowID)
            let selectedRow = CommandCenterSessionRow(
                sessionID: targetID, workspaceID: workspace.id, tabID: targetTab.id, name: "Selected",
                provider: nil, attention: .saved, detail: nil, provenance: .saved(recordedAt: Date())
            )
            let savedBytes = try Data(contentsOf: savedFile)
            XCTAssertNil(SessionAdminWindows.runtimeOwner(for: targetID))
            let conversation = CommandCenterConversationModel(isEnabled: { true }, load: {
                await CommandCenterConversationHost.load($0, isEnabled: { true }, workspaceStore: fixture.runtime.workspaceStore)
            })
            defer { conversation.stop() }
            conversation.select(selectedRow)
            try await AsyncTestWait.waitUntil("selected inactive conversation loaded", timeout: 10) {
                !conversation.isLoading
            }
            XCTAssertNil(conversation.message)
            XCTAssertTrue(try XCTUnwrap(conversation.snapshot).rows.contains { $0.text == "selected conversation" })
            XCTAssertEqual(conversation.selectedID, selectedRow.id)
            XCTAssertEqual(window.promptManager.activeComposeTabID, foregroundTab)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.count, 0)
            XCTAssertEqual(vm.ui.transcript.snapshot, foregroundSnapshot)
            XCTAssertEqual(vm.draftRuntime.text(for: foregroundTab), "regular draft")
            XCTAssertEqual(vm.selectedAgent, selectedAgent)
            XCTAssertEqual(vm.selectedModelRaw, selectedModel)
            XCTAssertEqual(window.isCurrentlyFocused, focus)
            XCTAssertEqual(WindowStatesManager.shared.allWindows.map(\.windowID), windows)
            XCTAssertEqual(providerStarts, 0)
            XCTAssertNil(conversation.snapshot?.windowID, "Saved history has no runtime action route")
            XCTAssertNil(vm.sessions[targetTab.id], "Browsing must not materialize the inactive session")
            XCTAssertNil(SessionAdminWindows.runtimeOwner(for: targetID))
            XCTAssertEqual(try Data(contentsOf: savedFile), savedBytes)
            // A separate explicit owner activation may later make this session live. The
            // conversation must then adopt that exact owner, never manufacture another.
            _ = await vm.ensureSessionReady(tabID: targetTab.id, reconnectActiveProviders: false)
            let canonical = try XCTUnwrap(SessionAdminWindows.runtimeOwner(for: targetID))
            conversation.refresh()
            try await AsyncTestWait.waitUntil("saved conversation follows explicit live owner", timeout: 10) {
                conversation.snapshot?.windowID == window.windowID
            }
            XCTAssertTrue(SessionAdminWindows.runtimeOwner(for: targetID)?.session === canonical.session)
            XCTAssertTrue(canonical.location.window === window)
            XCTAssertTrue(vm.sessions[targetTab.id] === canonical.session)
            canonical.session.appendItem(.assistant("background update", sequenceIndex: 10))
            conversation.refresh()
            XCTAssertTrue(try XCTUnwrap(conversation.snapshot).rows.contains { $0.text == "background update" })
            XCTAssertEqual(vm.ui.transcript.snapshot, foregroundSnapshot)
            XCTAssertEqual(window.promptManager.activeComposeTabID, foregroundTab)
            XCTAssertEqual(providerStarts, 0)
        }
    }
}
