import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSupport
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

private actor SavedHostListenerProbe {
    private(set) var startCount = 0
    func start() {
        startCount += 1
    }
}

@MainActor
final class AgentSavedSessionTargetLoaderTests: XCTestCase {
    func testExactDiskLookupNeedsNoWindowAndDoesNotChangeTheVisibleCarrier() async throws {
        let service = AgentSessionDataService()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let savedID = UUID()
        let tab = ComposeTabState(activeAgentSessionID: UUID())
        var workspace = WorkspaceModel(name: "Saved target", repoPaths: [], customStoragePath: directory)
        workspace.composeTabs = [tab]
        workspace.stashedTabs = []
        let file = try await service.saveAgentSession(AgentSession(
            id: savedID, workspaceID: workspace.id, composeTabID: tab.id,
            name: "Historical target", itemCount: 0
        ), for: workspace)
        let before = try Data(contentsOf: file)
        var reads = 0
        let result = await AgentSavedSessionTargetLoader.load(
            sessionID: savedID, workspaces: [workspace],
            readRecord: { id, candidate in
                reads += 1
                return try await service.metadataRecordForSessionID(id, for: candidate)
            },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { _ in true }
        )
        let target = try result.get()
        XCTAssertEqual(target.entry.id, savedID)
        XCTAssertEqual(target.entry.tabID, tab.id)
        XCTAssertEqual(target.tab.activeAgentSessionID, tab.activeAgentSessionID)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(try Data(contentsOf: file), before, "Metadata lookup must not rewrite the payload.")
    }

    func testExactWorkspaceLookupSurvivesAnUnavailableCatalogMember() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspaceRoot = directory.appendingPathComponent("workspaces")
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let missingID = UUID()
        let missingStorage = directory.appendingPathComponent("unavailable", isDirectory: true)
        try FileManager.default.createDirectory(at: missingStorage, withIntermediateDirectories: true)
        let missing = WorkspaceIndexEntry(
            id: missingID, name: "Unavailable workspace", customStoragePath: missingStorage, isSystemWorkspace: false, isHiddenInMenus: false
        )
        try JSONEncoder().encode([missing]).write(to: workspaceRoot.appendingPathComponent("workspacesIndex.json"))

        let parentID = UUID()
        let sessionID = UUID()
        let tab = ComposeTabState(activeAgentSessionID: sessionID)
        let storage = directory.appendingPathComponent("exact")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let workspace = WorkspaceModel(name: "Exact workspace", repoPaths: [], customStoragePath: storage, composeTabs: [tab])
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "exact-workspace-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: workspaceRoot, eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock { _ = await runtime.shutdown() }
        let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 101)
        let created = try await client.create(workspace, fileURL: storage.appendingPathComponent("workspace.json"))
        XCTAssertEqual(created.disposition, .applied)
        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
            id: sessionID, workspaceID: workspace.id, composeTabID: tab.id,
            name: "Saved child", itemCount: 0, parentSessionID: parentID
        ), for: workspace)
        let catalog = await runtime.workspaceStore.snapshot()
        XCTAssertEqual(catalog.unavailableWorkspaceIDs, [missingID])

        let exact = try await AppSavedAgentSessionExecution.resolve(sessionID, domain: runtime, workspaceID: workspace.id) { true }
        XCTAssertEqual(exact.target.entry.id, sessionID)
        XCTAssertEqual(exact.target.entry.parentSessionID, parentID)
        XCTAssertEqual(exact.target.tab.id, tab.id)
        XCTAssertTrue(AgentRunHostAdmission.allowsBoundStart(callerSessionID: parentID, parentSessionID: exact.target.entry.parentSessionID))
        XCTAssertFalse(AgentRunHostAdmission.allowsBoundStart(callerSessionID: UUID(), parentSessionID: exact.target.entry.parentSessionID))
        XCTAssertTrue(AgentRunHostAdmission.allowsBoundStart(callerSessionID: parentID, parentSessionID: nil))
        do {
            _ = try await AppSavedAgentSessionExecution.resolve(sessionID, domain: runtime) { true }
            XCTFail("An unscoped lookup cannot establish uniqueness across an incomplete catalog")
        } catch let failure as AgentSavedSessionTargetLoader.Failure {
            XCTAssertEqual(failure, .catalogIncomplete)
        }

        try FileManager.default.removeItem(at: missingStorage)
        let lookup = try await AppSavedAgentSessionExecution.resolve(sessionID, domain: runtime) { true }
        let validate = try XCTUnwrap(lookup.catalog.validateCanonicalTarget)
        try FileManager.default.createDirectory(at: missingStorage, withIntermediateDirectories: true)
        let stillValid = await validate(lookup.target)
        XCTAssertFalse(stillValid, "A returning directory invalidates the proof even without a catalog reload")

        do {
            _ = try await AppSavedAgentSessionExecution.resolve(sessionID, domain: runtime, workspaceID: missingID) { true }
            XCTFail("A missing origin must not fall back to another workspace")
        } catch let failure as AgentSavedSessionTargetLoader.Failure {
            XCTAssertEqual(failure, .changed)
        }
    }

    func testReadResamplesLiveEvidenceAndAuthoritativeRuntimeDoesNotNeedDisk() async throws {
        let id = UUID(), tab = ComposeTabState()
        var workspace = WorkspaceModel(name: "Live", repoPaths: [])
        workspace.composeTabs = [tab]
        workspace.stashedTabs = []
        var live = AgentSavedSessionTargetLoader.LiveMetadata(entry: entry(id, tab.id, name: "Before"), isAuthoritative: false)
        var reads = 0
        let result = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace],
            readRecord: { _, _ in
                reads += 1
                live = .init(entry: self.entry(id, tab.id, name: "After"), isAuthoritative: true)
                return nil
            },
            currentMetadata: { _ in live }, currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { $0.entry.name == "After" }
        )
        XCTAssertEqual(try result.get().entry.name, "After")
        let second = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace],
            readRecord: { _, _ in reads += 1
                throw CocoaError(.fileReadNoPermission)
            },
            currentMetadata: { _ in live }, currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { _ in true }
        )
        XCTAssertEqual(try second.get().entry.name, "After")
        XCTAssertEqual(reads, 1, "Known live state remains usable when persistence is unavailable.")
    }

    func testDeletionAndEarlierMatchInvalidationDuringReadsFailClosed() async {
        let id = UUID(), tab = ComposeTabState()
        var first = WorkspaceModel(name: "First", repoPaths: [])
        first.composeTabs = [tab]
        first.stashedTabs = []
        let later = WorkspaceModel(name: "Later", repoPaths: [])
        var available = true
        let deleted = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [first],
            readRecord: { _, _ in available = false
                return nil
            },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in first }, isAvailable: { available }, isCurrent: { _ in true }
        )
        assertFailure(deleted, .changed)

        var firstIsCurrent = true
        let moved = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [first, later],
            readRecord: { _, _ in firstIsCurrent = false
                return nil
            },
            currentMetadata: { workspaceID in
                workspaceID == first.id ? .init(entry: self.entry(id, tab.id), isAuthoritative: true) : nil
            },
            currentWorkspace: { $0 == first.id ? first : later },
            isAvailable: { true }, isCurrent: { _ in firstIsCurrent }
        )
        assertFailure(moved, .changed)
    }

    func testDistinctMissingAmbiguousAndUnreadableOutcomes() async {
        let id = UUID(), tab = ComposeTabState()
        var workspace = WorkspaceModel(name: "Outcomes", repoPaths: [])
        workspace.composeTabs = [tab]
        workspace.stashedTabs = []
        let missing = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace], readRecord: { _, _ in nil },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { _ in true }
        )
        assertFailure(missing, .missing)
        let unreadable = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace], readRecord: { _, _ in throw CocoaError(.fileReadCorruptFile) },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { _ in true }
        )
        assertFailure(unreadable, .unreadable)
        workspace.composeTabs.append(tab)
        let ambiguous = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace], readRecord: { _, _ in XCTFail("Live target does not need IO")
                return nil
            },
            currentMetadata: { _ in .init(entry: self.entry(id, tab.id), isAuthoritative: true) },
            currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { _ in true }
        )
        assertFailure(ambiguous, .ambiguous)
    }

    func testFreshStashedPlacementIsUsedAfterRead() async throws {
        let id = UUID(), tab = ComposeTabState()
        let stash = StashedTab(tab: tab)
        var workspace = WorkspaceModel(name: "Moving", repoPaths: [], composeTabs: [tab])
        let result = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace],
            readRecord: { _, _ in
                workspace.composeTabs = []
                workspace.stashedTabs = [stash]
                return nil
            },
            currentMetadata: { _ in .init(entry: self.entry(id, tab.id), isAuthoritative: false) },
            currentWorkspace: { _ in workspace }, isAvailable: { true }, isCurrent: { _ in true }
        )
        XCTAssertEqual(try result.get().stashedTabID, stash.id)
        XCTAssertEqual(try result.get().workspace.stashedTabs, [stash])
    }

    func testDiskIdentityMismatchAndTwoWorkspaceMatchesAreAmbiguous() async throws {
        let service = AgentSessionDataService()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), tab = ComposeTabState()
        let workspace = WorkspaceModel(name: "Original", repoPaths: [], customStoragePath: directory, composeTabs: [tab])
        _ = try await service.saveAgentSession(AgentSession(
            id: id, workspaceID: workspace.id, composeTabID: tab.id, name: "Disk", itemCount: 0
        ), for: workspace)
        let loadedRecord = try await service.metadataRecordForSessionID(id, for: workspace)
        let record = try XCTUnwrap(loadedRecord)
        let other = WorkspaceModel(name: "Other", repoPaths: [], composeTabs: [tab])
        for (requestedID, candidate) in [(UUID(), workspace), (id, other)] {
            let result = await AgentSavedSessionTargetLoader.load(
                sessionID: requestedID, workspaces: [candidate], readRecord: { _, _ in record },
                currentMetadata: { _ in nil }, currentWorkspace: { _ in candidate },
                isAvailable: { true }, isCurrent: { _ in true }
            )
            assertFailure(result, .ambiguous)
        }
        let duplicated = await AgentSavedSessionTargetLoader.load(
            sessionID: id, workspaces: [workspace, other], readRecord: { _, _ in nil },
            currentMetadata: { _ in .init(entry: self.entry(id, tab.id), isAuthoritative: true) },
            currentWorkspace: { $0 == workspace.id ? workspace : other }, isAvailable: { true }, isCurrent: { _ in true }
        )
        assertFailure(duplicated, .ambiguous)
    }

    func testCancellationDuringReadIsChangedNotUnreadable() async {
        let workspace = WorkspaceModel(name: "Cancelled", repoPaths: [])
        let result = await AgentSavedSessionTargetLoader.load(
            sessionID: UUID(), workspaces: [workspace], readRecord: { _, _ in throw CancellationError() },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace },
            isAvailable: { true }, isCurrent: { _ in true }
        )
        assertFailure(result, .changed)
    }

    private func entry(_ id: UUID, _ tabID: UUID, name: String = "Target") -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: id, tabID: tabID, name: name, savedAt: .distantPast,
            itemCount: 0, autoEditEnabled: false, hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
    }

    private func assertFailure(
        _ result: Result<AgentSavedSessionTargetLoader.Target, AgentSavedSessionTargetLoader.Failure>,
        _ expected: AgentSavedSessionTargetLoader.Failure,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case let .failure(actual) = result else { return XCTFail("Expected \(expected)", file: file, line: line) }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
}

@MainActor
final class AgentSavedSessionRuntimeLoadingTests: XCTestCase {
    private func assertIndependentFileActionCatalog(_ endpoint: PersistentMCPTestEndpoint) async throws {
        let response = try await endpoint.client.request(method: "tools/list", params: [:])
        let envelope = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
        let tools = try XCTUnwrap((envelope["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let actual = try XCTUnwrap(tools.first { $0["name"] as? String == "file_actions" })
        let canonical = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "file_actions"))
        XCTAssertEqual(actual["description"] as? String, canonical.description)
        let schema = try XCTUnwrap(actual["inputSchema"] as? [String: Any])
        let fields = try XCTUnwrap(schema["properties"] as? [String: Any])
        let action = try XCTUnwrap(fields["action"] as? [String: Any])
        let description = try XCTUnwrap(canonical.inputSchema.objectValue?["properties"]?.objectValue?["action"]?.objectValue?["description"]?.stringValue)
        XCTAssertEqual(action["description"] as? String, description)
        XCTAssertEqual(try Set(XCTUnwrap(action["enum"] as? [String])), ["create", "move", "delete"])
    }

    private func assertCurrentHostCatalogRoute(
        host: AgentSessionRuntimeHost, session: AgentTabSession,
        connectionID: UUID, registration: MCPRunRoutingCleanupReceipt, liveSocketIdentity: ObjectIdentifier? = nil
    ) async throws {
        let manager = ServerNetworkManager.shared
        // Only a scripted child without a socket needs a synthetic connection.
        if liveSocketIdentity == nil, await manager.runCatalogSocketIncarnation(for: connectionID) == nil {
            let baseline = await manager.debugTransportState()
            addTeardownBlock {
                await manager.debugRemoveConnection(connectionID)
                if !baseline.isRunning { await manager.stop() }
                await manager.setEnabled(baseline.isEnabled)
            }
            await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: connectionID, connection: TestMCPServerConnection())
        }
        let currentSocket = await manager.runCatalogSocketIncarnation(for: connectionID)
        let socket = try XCTUnwrap(currentSocket)
        if let liveSocketIdentity {
            XCTAssertEqual(socket.connectionIdentity, liveSocketIdentity, "The fixture must preserve the socket that owns tools/list")
        }
        XCTAssertEqual(session.runID, registration.runID)
        XCTAssertEqual(host.routeID, registration.routeID)
        let links = try XCTUnwrap(host.scope.linkExecution)
        let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let token = AgentSessionLinkRunCatalogRouteToken(
            runID: registration.runID, observerEndpoint: endpoint, connectionID: connectionID,
            routingAuthorityGeneration: registration.routingAuthorityGeneration,
            connectionLifecycleGeneration: socket.lifecycleGeneration
        )
        XCTAssertTrue(host.route.runRouteBindings.hasCurrentCatalogRouteToken(token, expectedTabID: session.tabID), "Fixture must have a live token on the host route")
        XCTAssertTrue(links.hasCurrentRunCatalogRouteTokenInCurrentMCPServer(token, tabID: session.tabID), "The composed host must expose the live route to quiet-wake qualification")
        XCTAssertFalse(links.hasCurrentRunCatalogRouteTokenInCurrentMCPServer(token, tabID: UUID()))
    }

    func testProductionSavedTargetRunsProviderAndRegisteredToolsAndPersistsWithoutWindow() async throws {
        try await exerciseSavedHost(.restoration)
    }

    func testProductionChildStartsInExistingLinkedWorktreeWithDirtyWorkspace() async throws {
        try await exerciseSavedHost(.linkedWorktree)
    }

    func testTopLevelDelegatesBuildToEngineerAndReadsCompletedArtifact() async throws {
        try await exerciseSavedHost(.delegatedArtifact)
    }

    func testBoundOracleSurvivesSiblingWorktreeChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OracleWorktreeScope-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let git = try ReviewGitRepositoryFixture(name: "OracleWorktreeScope", parentDirectory: directory)
        let mainRoot = try git.makeRepository(named: "repo", files: [
            "Witness.swift": "let witnessMarker = \"MAIN_CHECKOUT_MARKER\"\n"
        ])
        let secondaryRepo = try git.makeRepository(named: "repo-two", files: [
            "Secondary.swift": "let secondaryMarker = \"REPO2_CANONICAL_MARKER\"\n"
        ])
        let worktreeA = git.sandbox.appendingPathComponent("wt-a", isDirectory: true)
        let worktreeB1 = git.sandbox.appendingPathComponent("wt-b1", isDirectory: true)
        let worktreeB2 = git.sandbox.appendingPathComponent("wt-b2", isDirectory: true)
        let unboundWorktree = git.sandbox.appendingPathComponent("wt-unbound", isDirectory: true)
        try git.runGit(["worktree", "add", "-b", "branch-a", worktreeA.path], at: mainRoot)
        try git.runGit(["worktree", "add", "-b", "branch-b1", worktreeB1.path], at: mainRoot)
        try git.runGit(["worktree", "add", "-b", "branch-b2", worktreeB2.path], at: mainRoot)
        try "let witnessMarker = \"WORKTREE_A_MARKER\"\n".write(
            to: worktreeA.appendingPathComponent("Witness.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "let witnessMarker = \"WORKTREE_B1_MARKER\"\n".write(
            to: worktreeB1.appendingPathComponent("Witness.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "let witnessMarker = \"WORKTREE_B2_MARKER\"\n".write(
            to: worktreeB2.appendingPathComponent("Witness.swift"),
            atomically: true,
            encoding: .utf8
        )
        func makeBinding(id: String, logical: URL, worktree: URL) throws -> AgentSessionWorktreeBinding {
            let identity = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: worktree))
            return AgentSessionWorktreeBinding(
                id: id,
                repositoryID: identity.repository.repositoryID,
                repoKey: identity.repository.repoKey,
                logicalRootPath: logical.path,
                logicalRootName: logical.lastPathComponent,
                worktreeID: identity.worktreeID,
                worktreeRootPath: identity.worktreeRootPath,
                commonGitDir: identity.repository.commonGitDir,
                isMainWorktree: identity.isMain,
                source: "test"
            )
        }
        let bindingA = try makeBinding(id: "binding-a", logical: mainRoot, worktree: worktreeA)
        let bindingB1 = try makeBinding(id: "binding-b1", logical: mainRoot, worktree: worktreeB1)
        let bindingB2 = try makeBinding(id: "binding-b2", logical: mainRoot, worktree: worktreeB2)

        let keys = KeyManager()
        let oracleTransport = ControlledHostOracleTransport()
        await oracleTransport.registerHeldTag("SIBLING_GROUP_A")
        await oracleTransport.registerHeldTag("SIBLING_MAIN_ONLY")
        await oracleTransport.registerHeldTag("SIBLING_MIXED_ROOT")
        let preferences = GlobalSettingsStore.shared
        let priorAdditional = preferences.additionalOracleModelRaws()
        try preferences.setAdditionalOracleModelRaws([AIModel.gpt54.rawValue], commit: false)
        defer { try? preferences.setAdditionalOracleModelRaws(priorAdditional, commit: false) }
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys, sendPromptOverride: { await oracleTransport.send($0, model: $1) }),
            keyManager: keys,
            loadStoredDataOnInit: false
        )
        settings.isOpenAIKeyValid = true
        let transport = MCPService(
            controller: ServerController(),
            hostBootstrapOperation: {},
            controllerStartOperation: {},
            controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerEnvironment = AppSavedAgentSessionExecution.ProviderEnvironment(
            resources: .init(
                headless: { _, _ in preconditionFailure("unused") },
                acp: { _, _ in preconditionFailure("unused") },
                controller: { _, _ in preconditionFailure("unused") }
            ),
            settings: settings,
            mcpTransport: transport
        )
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "oracle-scope-\(UUID())",
            storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()

        do {
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                let parentSessionID = UUID()
                let sessionA = UUID()
                let sessionMainOnly = UUID()
                let sessionMixed = UUID()
                var tabA = ComposeTabState(activeAgentSessionID: sessionA)
                tabA.selection = StoredSelection(selectedPaths: [mainRoot.appendingPathComponent("Witness.swift").path])
                var tabMainOnly = ComposeTabState(activeAgentSessionID: sessionMainOnly)
                tabMainOnly.selection = StoredSelection(selectedPaths: [mainRoot.appendingPathComponent("Witness.swift").path])
                var tabMixed = ComposeTabState(activeAgentSessionID: sessionMixed)
                tabMixed.selection = StoredSelection(selectedPaths: [
                    mainRoot.appendingPathComponent("Witness.swift").path,
                    secondaryRepo.appendingPathComponent("Secondary.swift").path
                ])
                let workspaceStorage = directory.appendingPathComponent("workspace-storage", isDirectory: true)
                try FileManager.default.createDirectory(at: workspaceStorage, withIntermediateDirectories: true)
                let workspace = WorkspaceModel(
                    name: "Oracle Scope Workspace",
                    repoPaths: [mainRoot.path, secondaryRepo.path],
                    customStoragePath: workspaceStorage,
                    composeTabs: [tabA, tabMainOnly, tabMixed]
                )
                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 201)
                let created = try await authority.create(workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace))
                XCTAssertEqual(created.disposition, .applied)

                let sessionService = AgentSessionDataService()
                _ = try await sessionService.saveAgentSession(
                    AgentSession(
                        id: sessionA,
                        workspaceID: workspace.id,
                        composeTabID: tabA.id,
                        name: "Linked Child A",
                        items: [],
                        parentSessionID: parentSessionID,
                        worktreeBindings: [bindingA]
                    ),
                    for: workspace
                )
                _ = try await sessionService.saveAgentSession(
                    AgentSession(
                        id: sessionMainOnly,
                        workspaceID: workspace.id,
                        composeTabID: tabMainOnly.id,
                        name: "Main Only Control",
                        items: [],
                        worktreeBindings: []
                    ),
                    for: workspace
                )
                _ = try await sessionService.saveAgentSession(
                    AgentSession(
                        id: sessionMixed,
                        workspaceID: workspace.id,
                        composeTabID: tabMixed.id,
                        name: "Mixed Root Control",
                        items: [],
                        worktreeBindings: [bindingA]
                    ),
                    for: workspace
                )

                let windows = WindowStatesManager.shared
                let manager = ServerNetworkManager.shared
                let baseline = await manager.debugTransportState()
                var registeredConnections: [UUID] = []
                addTeardownBlock {
                    for connectionID in registeredConnections {
                        await manager.debugRemoveConnection(connectionID)
                    }
                    if !baseline.isRunning { await manager.stop() }
                    await manager.setEnabled(baseline.isEnabled)
                }

                @MainActor
                func prepareBoundRoute(
                    for targetSessionID: UUID
                ) async throws -> (host: AgentSessionRuntimeHost, writer: AgentSessionRuntimeStore.Writer, runID: UUID, connectionID: UUID) {
                    windows.sessionLinkHost.beginPreparedOversightPreparation(targetSessionID)
                    let writer = try await windows.sessionLinkHost.prepareSavedOversightTarget(
                        targetSessionID,
                        providerEnvironment: providerEnvironment,
                        isStillAuthorized: { true }
                    ).get()
                    let host = try XCTUnwrap(writer.scope.executableHost)
                    let session = writer.session
                    let runID = UUID()
                    let connectionID = UUID()
                    registeredConnections.append(connectionID)
                    session.installRunID(runID)
                    _ = session.beginRunAttempt(source: "oracle-scope-test")
                    await manager.debugInstallDirectAdmissionConnectionForTesting(
                        connectionID: connectionID,
                        connection: TestMCPServerConnection()
                    )
                    let resolve = try XCTUnwrap(host.captureProviderContext(runID: runID, tabID: session.tabID))
                    let receipt = MCPRunRoutingCleanupReceipt(
                        managerIdentity: ObjectIdentifier(windows),
                        policyID: UUID(),
                        runID: runID,
                        routeID: host.routeID,
                        routingAuthorityGeneration: 1,
                        routingWaitGeneration: nil,
                        routeOwner: host.route,
                        providerContextResolver: resolve,
                        usesExplicitProviderContext: true
                    )
                    let installed = await host.route.installPendingPolicy(receipt, connectionID: connectionID, clientName: nil, tabID: session.tabID)
                    let token = try XCTUnwrap(installed?.token)
                    let committed = await host.route.canCommitPendingPolicy(receipt, token: token)
                    XCTAssertTrue(committed)
                    await manager.debugSeedConnectionRunRouting(
                        connectionID: connectionID,
                        runID: runID,
                        purpose: .agentModeRun,
                        windowID: host.routeID,
                        registration: receipt
                    )
                    return (host, writer, runID, connectionID)
                }

                let routeA = try await prepareBoundRoute(for: sessionA)
                defer {
                    routeA.writer.session.endCurrentRunAttempt(source: "cleanup-a")
                    routeA.writer.session.clearRunID(ifCurrent: routeA.runID)
                    windows.sessionLinkHost.endPreparedOversightPreparation(sessionA)
                }
                let store = try XCTUnwrap(routeA.host.workspaceActivation?.catalogFileLease?.resources.files)
                let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
                let ownerB = UUID()
                XCTAssertNotEqual(sessionA, ownerB)
                let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
                let otherStore = WorkspaceFileContextStore()

                // 1. Linked child A runs a 2-member group ask_oracle with export_response=true while B churns in the same store.
                let invocationA = ToolInvocationContext.trustedLocal(
                    toolName: MCPWindowToolName.askOracle,
                    metadata: .init(connectionID: routeA.connectionID, clientName: nil, windowID: routeA.host.routeID, invocationID: UUID())
                )
                let groupTaskA = Task { @MainActor in
                    try await routeA.host.executeHostOracle(
                        name: MCPWindowToolName.askOracle,
                        args: [
                            "message": .string("SIBLING_GROUP_A"),
                            "model": .string(AIModel.gpt54Mini.rawValue),
                            "additional_oracles": .array([.string(AIModel.gpt54.rawValue)]),
                            "export_response": .bool(true)
                        ],
                        invocation: invocationA
                    )
                }
                do {
                    try await AsyncTestWait.waitUntil("both group lanes for A reached the provider", timeout: 10) {
                        await oracleTransport.calls(matching: "SIBLING_GROUP_A").count == 2
                    }

                    // Control: create a worktree without binding it in the store.
                    try git.runGit(["worktree", "add", "-b", "branch-unbound", unboundWorktree.path], at: mainRoot)

                    // B creates and binds worktree B1 in the shared store.
                    let projectionB1 = await materializer.materialize(sessionID: ownerB, bindings: [bindingB1], visibleRoots: visibleRoots)
                    XCTAssertNotNil(projectionB1)
                    let loadedB1 = await store.exactRootRef(path: bindingB1.worktreeRootPath, kind: .sessionWorktree)
                    XCTAssertNotNil(loadedB1)

                    // B rebinds to worktree B2 -> prove B1 actually unloaded (last owner released).
                    let projectionB2 = await materializer.materialize(sessionID: ownerB, bindings: [bindingB2], visibleRoots: visibleRoots)
                    XCTAssertNotNil(projectionB2)
                    let unloadedB1 = await store.exactRootRef(path: bindingB1.worktreeRootPath, kind: .sessionWorktree)
                    XCTAssertNil(unloadedB1, "Rebinding B must unload B1 when B was its last owner")

                    // Control: aborted preparation on B (deferred/refused change).
                    let abortedPrep = try await materializer.prepare(
                        sessionID: ownerB,
                        bindings: [bindingB1],
                        visibleRoots: visibleRoots,
                        startupContext: nil,
                        initializationHintsByBindingID: [:]
                    )
                    await materializer.abort(abortedPrep)

                    // B unbinds and retires -> prove B2 actually unloaded.
                    await materializer.release(sessionID: ownerB)
                    let unloadedB2 = await store.exactRootRef(path: bindingB2.worktreeRootPath, kind: .sessionWorktree)
                    XCTAssertNil(unloadedB2, "Retiring B must unload B2 when B was its last owner")

                    // Control: another independent store loads and unloads a worktree.
                    let otherRoot = try await otherStore.loadRoot(path: bindingB1.worktreeRootPath, kind: .sessionWorktree)
                    await otherStore.unloadRoot(id: otherRoot.id)

                    // Wait past one 2-second watchdog check in OracleConversationExecution.
                    try await Task.sleep(for: .milliseconds(2400))

                    let callsA = await oracleTransport.calls(matching: "SIBLING_GROUP_A")
                    XCTAssertEqual(callsA.count, 2, "Must dispatch exactly once per member")
                    for call in callsA {
                        XCTAssertTrue(call.combinedXML.contains("WORKTREE_A_MARKER"))
                        XCTAssertFalse(call.combinedXML.contains("WORKTREE_B1_MARKER"))
                        XCTAssertFalse(call.combinedXML.contains("WORKTREE_B2_MARKER"))
                        XCTAssertFalse(call.combinedXML.contains("MAIN_CHECKOUT_MARKER"))
                        await oracleTransport.complete(callID: call.id, text: "Answer A from \(call.model.rawValue)")
                    }

                    let resultA = try await groupTaskA.value
                    XCTAssertEqual(resultA.objectValue?["context_id"]?.stringValue, tabA.id.uuidString)
                    XCTAssertEqual(resultA.objectValue?["agent_session_id"]?.stringValue, sessionA.uuidString)
                    XCTAssertEqual(resultA.objectValue?["agent_run_id"]?.stringValue, routeA.runID.uuidString)
                    let lanesA = try XCTUnwrap(resultA.objectValue?["oracle_results"]?.arrayValue)
                    XCTAssertEqual(lanesA.compactMap { $0.objectValue?["status"]?.stringValue }, ["completed", "completed"])
                    for lane in lanesA {
                        let chatID = try XCTUnwrap(lane.objectValue?["chat_id"])
                        let log = try await routeA.host.executeHostOracle(
                            name: MCPWindowToolName.oracleChatLog,
                            args: ["chat_id": chatID],
                            invocation: .trustedLocal(
                                toolName: MCPWindowToolName.oracleChatLog,
                                metadata: .init(connectionID: routeA.connectionID, clientName: nil, windowID: routeA.host.routeID, invocationID: UUID())
                            )
                        )
                        XCTAssertEqual(log.objectValue?["messages"]?.arrayValue?.count, 1)
                    }
                    // Verify export exists ONLY under worktree A, never under main or B.
                    let logicalExportPath = try XCTUnwrap(resultA.objectValue?["oracle_export_path"]?.stringValue)
                    let resolvedMainRoot = mainRoot.resolvingSymlinksInPath().standardizedFileURL
                    let resolvedLogicalExport = URL(fileURLWithPath: logicalExportPath).resolvingSymlinksInPath().standardizedFileURL.path
                    let relativeExport = resolvedLogicalExport.replacingOccurrences(of: resolvedMainRoot.path + "/", with: "")
                    XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeA.appendingPathComponent(relativeExport).path))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: mainRoot.appendingPathComponent(relativeExport).path))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeB1.appendingPathComponent(relativeExport).path))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeB2.appendingPathComponent(relativeExport).path))
                } catch {
                    XCTFail("Phase 1 (group A) failed: \(type(of: error)): \(error)")
                    groupTaskA.cancel()
                    await oracleTransport.finishAllHeld()
                    _ = try? await groupTaskA.value
                    await materializer.release(sessionID: ownerB)
                    await materializer.release(sessionID: sessionA)
                    throw error
                }

                // 2. Control: main-only (unbound) A survives sibling B churn in the same store.
                let routeMain = try await prepareBoundRoute(for: sessionMainOnly)
                defer {
                    routeMain.writer.session.endCurrentRunAttempt(source: "cleanup-main")
                    routeMain.writer.session.clearRunID(ifCurrent: routeMain.runID)
                    windows.sessionLinkHost.endPreparedOversightPreparation(sessionMainOnly)
                }
                let mainStore = try XCTUnwrap(routeMain.host.workspaceActivation?.catalogFileLease?.resources.files)
                XCTAssertTrue(mainStore === store, "Main-only session shares the workspace store")
                let mainTask = Task { @MainActor in
                    try await routeMain.host.executeHostOracle(
                        name: MCPWindowToolName.askOracle,
                        args: [
                            "message": .string("SIBLING_MAIN_ONLY"),
                            "model": .string(AIModel.gpt54Mini.rawValue),
                            "additional_oracles": .array([])
                        ],
                        invocation: .trustedLocal(
                            toolName: MCPWindowToolName.askOracle,
                            metadata: .init(connectionID: routeMain.connectionID, clientName: nil, windowID: routeMain.host.routeID, invocationID: UUID())
                        )
                    )
                }
                do {
                    try await AsyncTestWait.waitUntil("main-only ask_oracle reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "SIBLING_MAIN_ONLY").count == 1
                    }
                    _ = await materializer.materialize(sessionID: ownerB, bindings: [bindingB1], visibleRoots: visibleRoots)
                    await materializer.release(sessionID: ownerB)
                    let mainCalls = await oracleTransport.calls(matching: "SIBLING_MAIN_ONLY")
                    let mainCall = try XCTUnwrap(mainCalls.first)
                    XCTAssertTrue(mainCall.combinedXML.contains("MAIN_CHECKOUT_MARKER"))
                    XCTAssertFalse(mainCall.combinedXML.contains("WORKTREE_A_MARKER"))
                    await oracleTransport.complete(callID: mainCall.id, text: "Main-only OK")
                    let mainResult = try await mainTask.value
                    XCTAssertEqual(mainResult.objectValue?["response"]?.stringValue, "Main-only OK")
                } catch {
                    XCTFail("Phase 2 (main-only) failed: \(type(of: error)): \(error)")
                    mainTask.cancel()
                    await oracleTransport.finishAllHeld()
                    _ = try? await mainTask.value
                    await materializer.release(sessionID: ownerB)
                    throw error
                }

                // 3. Control: mixed-root A (repo bound to wt-a + secondaryRepo canonical) survives sibling B churn.
                let routeMixed = try await prepareBoundRoute(for: sessionMixed)
                defer {
                    routeMixed.writer.session.endCurrentRunAttempt(source: "cleanup-mixed")
                    routeMixed.writer.session.clearRunID(ifCurrent: routeMixed.runID)
                    windows.sessionLinkHost.endPreparedOversightPreparation(sessionMixed)
                }
                let mixedTask = Task { @MainActor in
                    try await routeMixed.host.executeHostOracle(
                        name: MCPWindowToolName.askOracle,
                        args: [
                            "message": .string("SIBLING_MIXED_ROOT"),
                            "model": .string(AIModel.gpt54Mini.rawValue),
                            "additional_oracles": .array([])
                        ],
                        invocation: .trustedLocal(
                            toolName: MCPWindowToolName.askOracle,
                            metadata: .init(connectionID: routeMixed.connectionID, clientName: nil, windowID: routeMixed.host.routeID, invocationID: UUID())
                        )
                    )
                }
                do {
                    try await AsyncTestWait.waitUntil("mixed-root ask_oracle reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "SIBLING_MIXED_ROOT").count == 1
                    }
                    _ = await materializer.materialize(sessionID: ownerB, bindings: [bindingB1], visibleRoots: visibleRoots)
                    await materializer.release(sessionID: ownerB)
                    let mixedCalls = await oracleTransport.calls(matching: "SIBLING_MIXED_ROOT")
                    let mixedCall = try XCTUnwrap(mixedCalls.first)
                    XCTAssertTrue(mixedCall.combinedXML.contains("WORKTREE_A_MARKER"))
                    XCTAssertTrue(mixedCall.combinedXML.contains("REPO2_CANONICAL_MARKER"))
                    XCTAssertFalse(mixedCall.combinedXML.contains("MAIN_CHECKOUT_MARKER"))
                    await oracleTransport.complete(callID: mixedCall.id, text: "Mixed-root OK")
                    let mixedResult = try await mixedTask.value
                    XCTAssertEqual(mixedResult.objectValue?["response"]?.stringValue, "Mixed-root OK")
                } catch {
                    XCTFail("Phase 3 (mixed-root) failed: \(type(of: error)): \(error)")
                    mixedTask.cancel()
                    await oracleTransport.finishAllHeld()
                    _ = try? await mixedTask.value
                    await materializer.release(sessionID: ownerB)
                    throw error
                }

                await materializer.release(sessionID: ownerB)
                await materializer.release(sessionID: sessionA)
                await materializer.release(sessionID: sessionMixed)
            }
            _ = await runtime.shutdown()
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
    }

    func testBoundOracleRejectsOwnScopeLoss() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OracleOwnScopeLoss-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let git = try ReviewGitRepositoryFixture(name: "OracleOwnScopeLoss", parentDirectory: directory)
        let repo1 = try git.makeRepository(named: "repo1", files: ["Witness1.swift": "let r1 = \"MAIN_1\"\n"])
        let repo2 = try git.makeRepository(named: "repo2", files: ["Witness2.swift": "let r2 = \"MAIN_2\"\n"])
        let wt1A = git.sandbox.appendingPathComponent("wt1-a", isDirectory: true)
        let wt1Alt = git.sandbox.appendingPathComponent("wt1-alt", isDirectory: true)
        let wt2A = git.sandbox.appendingPathComponent("wt2-a", isDirectory: true)
        try git.runGit(["worktree", "add", "-b", "branch-1a", wt1A.path], at: repo1)
        try git.runGit(["worktree", "add", "-b", "branch-1alt", wt1Alt.path], at: repo1)
        try git.runGit(["worktree", "add", "-b", "branch-2a", wt2A.path], at: repo2)
        try "let r1 = \"WT1_A\"\n".write(to: wt1A.appendingPathComponent("Witness1.swift"), atomically: true, encoding: .utf8)
        try "let r2 = \"WT2_A\"\n".write(to: wt2A.appendingPathComponent("Witness2.swift"), atomically: true, encoding: .utf8)

        func makeBinding(id: String, logical: URL, worktree: URL) throws -> AgentSessionWorktreeBinding {
            let identity = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: worktree))
            return AgentSessionWorktreeBinding(
                id: id,
                repositoryID: identity.repository.repositoryID,
                repoKey: identity.repository.repoKey,
                logicalRootPath: logical.path,
                logicalRootName: logical.lastPathComponent,
                worktreeID: identity.worktreeID,
                worktreeRootPath: identity.worktreeRootPath,
                commonGitDir: identity.repository.commonGitDir,
                isMainWorktree: identity.isMain,
                source: "test"
            )
        }
        let binding1A = try makeBinding(id: "b1a", logical: repo1, worktree: wt1A)
        let binding1Alt = try makeBinding(id: "b1alt", logical: repo1, worktree: wt1Alt)
        let binding2A = try makeBinding(id: "b2a", logical: repo2, worktree: wt2A)

        let keys = KeyManager()
        let oracleTransport = ControlledHostOracleTransport()
        for tag in [
            "LOSS_UNBIND_WATCHDOG", "LOSS_REBIND_IMMEDIATE", "LOSS_SECONDARY_ROOT",
            "LOSS_DELETE_DIR", "LOSS_CANONICAL_LEASE", "LOSS_BG_STANDALONE"
        ] {
            await oracleTransport.registerHeldTag(tag)
        }
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys, sendPromptOverride: { await oracleTransport.send($0, model: $1) }),
            keyManager: keys,
            loadStoredDataOnInit: false
        )
        settings.isOpenAIKeyValid = true
        let transport = MCPService(
            controller: ServerController(),
            hostBootstrapOperation: {},
            controllerStartOperation: {},
            controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerEnvironment = AppSavedAgentSessionExecution.ProviderEnvironment(
            resources: .init(
                headless: { _, _ in preconditionFailure("unused") },
                acp: { _, _ in preconditionFailure("unused") },
                controller: { _, _ in preconditionFailure("unused") }
            ),
            settings: settings,
            mcpTransport: transport
        )
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "oracle-own-loss-\(UUID())",
            storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()

        do {
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                let sessionID = UUID()
                var tab = ComposeTabState(activeAgentSessionID: sessionID)
                tab.selection = StoredSelection(selectedPaths: [
                    repo1.appendingPathComponent("Witness1.swift").path,
                    repo2.appendingPathComponent("Witness2.swift").path
                ])
                let workspaceStorage = directory.appendingPathComponent("workspace-storage", isDirectory: true)
                try FileManager.default.createDirectory(at: workspaceStorage, withIntermediateDirectories: true)
                let workspace = WorkspaceModel(
                    name: "Own Scope Loss Workspace",
                    repoPaths: [repo1.path, repo2.path],
                    customStoragePath: workspaceStorage,
                    composeTabs: [tab]
                )
                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 202)
                let created = try await authority.create(workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace))
                XCTAssertEqual(created.disposition, .applied)
                _ = try await AgentSessionDataService().saveAgentSession(
                    AgentSession(
                        id: sessionID,
                        workspaceID: workspace.id,
                        composeTabID: tab.id,
                        name: "Own Loss Session",
                        items: [],
                        worktreeBindings: [binding1A, binding2A]
                    ),
                    for: workspace
                )

                let windows = WindowStatesManager.shared
                windows.sessionLinkHost.beginPreparedOversightPreparation(sessionID)
                defer { windows.sessionLinkHost.endPreparedOversightPreparation(sessionID) }
                let writer = try await windows.sessionLinkHost.prepareSavedOversightTarget(
                    sessionID,
                    providerEnvironment: providerEnvironment,
                    isStillAuthorized: { true }
                ).get()
                let host = try XCTUnwrap(writer.scope.executableHost)
                let session = writer.session
                let runID = UUID()
                let connectionID = UUID()
                session.installRunID(runID)
                _ = session.beginRunAttempt(source: "own-loss-test")
                session.runState = .running
                defer {
                    session.runState = .idle
                    session.endCurrentRunAttempt(source: "own-loss-cleanup")
                    session.clearRunID(ifCurrent: runID)
                }
                let manager = ServerNetworkManager.shared
                let baseline = await manager.debugTransportState()
                addTeardownBlock {
                    await manager.debugRemoveConnection(connectionID)
                    if !baseline.isRunning { await manager.stop() }
                    await manager.setEnabled(baseline.isEnabled)
                }
                await manager.debugInstallDirectAdmissionConnectionForTesting(
                    connectionID: connectionID,
                    connection: TestMCPServerConnection()
                )

                @MainActor
                func bindCurrentPolicy() async throws {
                    let resolve = try XCTUnwrap(host.captureProviderContext(runID: runID, tabID: session.tabID))
                    let receipt = MCPRunRoutingCleanupReceipt(
                        managerIdentity: ObjectIdentifier(windows),
                        policyID: UUID(),
                        runID: runID,
                        routeID: host.routeID,
                        routingAuthorityGeneration: 1,
                        routingWaitGeneration: nil,
                        routeOwner: host.route,
                        providerContextResolver: resolve,
                        usesExplicitProviderContext: true
                    )
                    let installed = await host.route.installPendingPolicy(receipt, connectionID: connectionID, clientName: nil, tabID: session.tabID)
                    let token = try XCTUnwrap(installed?.token)
                    let committed = await host.route.canCommitPendingPolicy(receipt, token: token)
                    XCTAssertTrue(committed)
                    await manager.debugSeedConnectionRunRouting(
                        connectionID: connectionID,
                        runID: runID,
                        purpose: .agentModeRun,
                        windowID: host.routeID,
                        registration: receipt
                    )
                }
                try await bindCurrentPolicy()

                let store = try XCTUnwrap(host.workspaceActivation?.catalogFileLease?.resources.files)
                let chatData = ChatDataService(workspaceStorageDirectory: host.route.workspaceStorageDirectory)

                func askArgs(_ tag: String, extra: [String: Value] = [:]) -> [String: Value] {
                    [
                        "message": .string(tag),
                        "model": .string(AIModel.gpt54Mini.rawValue),
                        "additional_oracles": .array([])
                    ].merging(extra) { _, new in new }
                }

                @MainActor
                func makeInvocation(_ name: String = MCPWindowToolName.askOracle) -> ToolInvocationContext {
                    .trustedLocal(
                        toolName: name,
                        metadata: .init(connectionID: connectionID, clientName: nil, windowID: host.routeID, invocationID: UUID())
                    )
                }

                // 1. Own unbind during streaming -> caught by 2-second watchdog with worktreeScopeUnavailable (not superseded), no saved history or export.
                do {
                    let beforeChats = try await chatData.chatSessionFiles(for: workspace)
                    let task = Task { @MainActor in
                        try await host.executeHostOracle(
                            name: MCPWindowToolName.askOracle,
                            args: askArgs("LOSS_UNBIND_WATCHDOG", extra: ["export_response": .bool(true)]),
                            invocation: makeInvocation()
                        )
                    }
                    try await AsyncTestWait.waitUntil("unbind watchdog call reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "LOSS_UNBIND_WATCHDOG").count == 1
                    }
                    session.worktreeBindings = []
                    do {
                        _ = try await task.value
                        XCTFail("Unbinding own worktree must fail closed with worktreeScopeUnavailable")
                    } catch let failure as MCPFileToolAuthorityFailure {
                        XCTAssertEqual(failure, .worktreeScopeUnavailable)
                    } catch {
                        XCTFail("Sub-test 1 (unbind watchdog) threw unexpected error: \(type(of: error)): \(error)")
                    }
                    let afterChats = try await chatData.chatSessionFiles(for: workspace)
                    XCTAssertEqual(Set(beforeChats), Set(afterChats), "Revoked turn must not save unauthorized chat history")
                    session.worktreeBindings = [binding1A, binding2A]
                }

                // 2. Own rebind during streaming with immediate provider release -> post-provider check rejects with worktreeScopeUnavailable.
                do {
                    let task = Task { @MainActor in
                        try await host.executeHostOracle(
                            name: MCPWindowToolName.askOracle,
                            args: askArgs("LOSS_REBIND_IMMEDIATE"),
                            invocation: makeInvocation()
                        )
                    }
                    try await AsyncTestWait.waitUntil("rebind immediate call reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "LOSS_REBIND_IMMEDIATE").count == 1
                    }
                    let calls = await oracleTransport.calls(matching: "LOSS_REBIND_IMMEDIATE")
                    let call = try XCTUnwrap(calls.first)
                    session.worktreeBindings = [binding1Alt, binding2A]
                    await oracleTransport.complete(callID: call.id, text: "Should never be published")
                    do {
                        _ = try await task.value
                        XCTFail("Rebinding own worktree must fail closed on immediate post-provider check")
                    } catch let failure as MCPFileToolAuthorityFailure {
                        XCTAssertEqual(failure, .worktreeScopeUnavailable)
                    } catch {
                        XCTFail("Sub-test 2 (rebind immediate) threw unexpected error: \(type(of: error)): \(error)")
                    }
                    session.worktreeBindings = [binding1A, binding2A]
                }

                // 3. Secondary-root loss (keep primary wt1A, unload secondary wt2A) -> fails closed with worktreeScopeUnavailable.
                do {
                    let task = Task { @MainActor in
                        try await host.executeHostOracle(
                            name: MCPWindowToolName.askOracle,
                            args: askArgs("LOSS_SECONDARY_ROOT"),
                            invocation: makeInvocation()
                        )
                    }
                    try await AsyncTestWait.waitUntil("secondary root loss call reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "LOSS_SECONDARY_ROOT").count == 1
                    }
                    let calls = await oracleTransport.calls(matching: "LOSS_SECONDARY_ROOT")
                    let call = try XCTUnwrap(calls.first)
                    let secRef = await store.exactRootRef(path: binding2A.worktreeRootPath, kind: .sessionWorktree)
                    let secRoot = try XCTUnwrap(secRef)
                    await store.unloadRoot(id: secRoot.id)
                    await oracleTransport.complete(callID: call.id, text: "Secondary lost")
                    do {
                        _ = try await task.value
                        XCTFail("Losing a secondary bound root must fail closed")
                    } catch let failure as MCPFileToolAuthorityFailure {
                        XCTAssertEqual(failure, .worktreeScopeUnavailable)
                    } catch {
                        XCTFail("Sub-test 3 (secondary root loss) threw unexpected error: \(type(of: error)): \(error)")
                    }
                }

                // 4. Retained background standalone: revoke scope during streaming -> collect returns unavailable + answer_ready=false,
                // and cold exact-handle re-collect after registry eviction also has answer_ready=false.
                do {
                    let receipt = try await host.executeHostOracle(
                        name: MCPWindowToolName.askOracle,
                        args: askArgs("LOSS_BG_STANDALONE", extra: ["background": .bool(true)]),
                        invocation: makeInvocation()
                    )
                    XCTAssertEqual(receipt.objectValue?["status"], .string("running"))
                    let chatID = try XCTUnwrap(receipt.objectValue?["chat_id"])
                    let turnID = try XCTUnwrap(receipt.objectValue?["oracle_turn_id"])
                    try await AsyncTestWait.waitUntil("background standalone reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "LOSS_BG_STANDALONE").count == 1
                    }
                    let calls = await oracleTransport.calls(matching: "LOSS_BG_STANDALONE")
                    let call = try XCTUnwrap(calls.first)
                    let owner = try XCTUnwrap(session.oracleBackgroundOwner)
                    let ref = try XCTUnwrap(OracleBackgroundInvocationRegistry.shared.snapshot(for: owner).invocations.first?.reference)

                    // Revoke by replacing the checkout directory at the same path (inode/identity replacement).
                    let backup = directory.appendingPathComponent("wt2-backup", isDirectory: true)
                    try FileManager.default.moveItem(at: wt2A, to: backup)
                    try FileManager.default.createDirectory(at: wt2A, withIntermediateDirectories: true)
                    await oracleTransport.complete(callID: call.id, text: "Unauthorized standalone bg answer")
                    try await OracleBackgroundInvocationRegistry.shared.join(owner: owner, reference: ref)

                    // Restore wt2A and release the replaced root's ownership before collecting so the
                    // original owner's oracle_chat_log(collect) hydrates cleanly on the restored checkout.
                    try FileManager.default.removeItem(at: wt2A)
                    try FileManager.default.moveItem(at: backup, to: wt2A)
                    await store.releaseSessionWorktreeOwnership(ownerID: sessionID)

                    let collected = try await host.executeHostOracle(
                        name: MCPWindowToolName.oracleChatLog,
                        args: ["op": .string("collect"), "chat_id": chatID, "oracle_turn_id": turnID],
                        invocation: makeInvocation(MCPWindowToolName.oracleChatLog)
                    )
                    XCTAssertEqual(collected.objectValue?["status"], .string("unavailable"))
                    XCTAssertEqual(collected.objectValue?["answer_ready"], .bool(false))
                    XCTAssertNil(collected.objectValue?["answer"])

                    // Evict registry entry and re-collect by exact handle.
                    await OracleBackgroundInvocationRegistry.shared.close(owner).value
                    try OracleBackgroundInvocationRegistry.shared.remove(owner)
                    let coldCollected = try await host.executeHostOracle(
                        name: MCPWindowToolName.oracleChatLog,
                        args: ["op": .string("collect"), "chat_id": chatID, "oracle_turn_id": turnID],
                        invocation: makeInvocation(MCPWindowToolName.oracleChatLog)
                    )
                    XCTAssertEqual(coldCollected.objectValue?["answer_ready"], .bool(false))
                    XCTAssertNil(coldCollected.objectValue?["answer"])
                }

                // 5. Same-path retarget & directory deletion pre-dispatch -> zero provider calls.
                do {
                    let countBefore = await oracleTransport.count
                    await store.releaseSessionWorktreeOwnership(ownerID: sessionID)
                    let backup = directory.appendingPathComponent("wt1-deleted", isDirectory: true)
                    try FileManager.default.moveItem(at: wt1A, to: backup)
                    defer {
                        if FileManager.default.fileExists(atPath: backup.path) {
                            try? FileManager.default.removeItem(at: wt1A)
                            try? FileManager.default.moveItem(at: backup, to: wt1A)
                        }
                    }
                    do {
                        _ = try await host.executeHostOracle(
                            name: MCPWindowToolName.askOracle,
                            args: askArgs("LOSS_DELETE_DIR"),
                            invocation: makeInvocation()
                        )
                        XCTFail("Deleted checkout directory must fail before provider dispatch")
                    } catch let failure as MCPFileToolAuthorityFailure {
                        XCTAssertEqual(failure, .worktreeScopeUnavailable)
                    } catch {
                        XCTFail("Pre-dispatch directory deletion threw unexpected error: \(type(of: error)): \(error)")
                    }
                    let countAfterDelete = await oracleTransport.count
                    XCTAssertEqual(countAfterDelete, countBefore, "Pre-dispatch directory deletion must not call provider")
                }

                // 6. Canonical lease loss during streaming -> cancels and joins, throws worktreeScopeUnavailable.
                do {
                    await store.releaseSessionWorktreeOwnership(ownerID: sessionID)
                    let task = Task { @MainActor in
                        try await host.executeHostOracle(
                            name: MCPWindowToolName.askOracle,
                            args: askArgs("LOSS_CANONICAL_LEASE"),
                            invocation: makeInvocation()
                        )
                    }
                    defer {
                        task.cancel()
                        Task { await oracleTransport.finishAllHeld() }
                    }
                    try await AsyncTestWait.waitUntil("canonical lease loss call reached provider", timeout: 10) {
                        await oracleTransport.calls(matching: "LOSS_CANONICAL_LEASE").count == 1
                    }
                    let calls = await oracleTransport.calls(matching: "LOSS_CANONICAL_LEASE")
                    let call = try XCTUnwrap(calls.first)
                    let primaryRef = await store.exactRootRef(path: repo1.path, kind: .primaryWorkspace)
                    let primaryRoot = try XCTUnwrap(primaryRef)
                    await store.unloadRoot(id: primaryRoot.id)
                    await oracleTransport.complete(callID: call.id, text: "Should fail after canonical lease unload")
                    do {
                        _ = try await task.value
                        XCTFail("Canonical root unload must fail closed with worktreeScopeUnavailable")
                    } catch let failure as MCPFileToolAuthorityFailure {
                        XCTAssertEqual(failure, .worktreeScopeUnavailable)
                    } catch {
                        XCTFail("Sub-test 6 (canonical lease loss) threw unexpected error: \(type(of: error)): \(error)")
                    }
                }

                // 7. Fresh store hydrates fresh authority cleanly.
                do {
                    let freshStore = WorkspaceFileContextStore()
                    let loadedFresh1 = try await freshStore.loadRoot(path: repo1.path, kind: .primaryWorkspace)
                    let loadedFresh2 = try await freshStore.loadRoot(path: repo2.path, kind: .primaryWorkspace)
                    let freshVisible = [
                        WorkspaceRootRef(id: loadedFresh1.id, name: loadedFresh1.name, fullPath: loadedFresh1.standardizedFullPath),
                        WorkspaceRootRef(id: loadedFresh2.id, name: loadedFresh2.name, fullPath: loadedFresh2.standardizedFullPath)
                    ]
                    let freshLookup = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                        source: AgentWorkspaceLookupContextSource(
                            activeAgentSessionID: sessionID,
                            worktreeBindings: [binding1A, binding2A]
                        ),
                        visibleRoots: freshVisible,
                        store: freshStore
                    )
                    let freshProof = try await OracleBoundWorktreeScopeProof.capture(
                        lookup: freshLookup,
                        expectedSessionID: sessionID,
                        expectedBindings: [binding1A, binding2A],
                        store: freshStore
                    )
                    let unwrappedProof = try XCTUnwrap(freshProof)
                    let valid = await unwrappedProof.isScopeCurrent(requireOpenWatcherIngress: true)
                    XCTAssertTrue(valid)
                    await freshStore.releaseSessionWorktreeOwnership(ownerID: sessionID)
                    await freshStore.unloadRoots(ids: [loadedFresh1.id, loadedFresh2.id])
                }
            }
            _ = await runtime.shutdown()
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
    }

    private enum SavedHostScenario { case restoration, linkedWorktree, delegatedArtifact }

    private func exerciseSavedHost(_ scenario: SavedHostScenario) async throws {
        // Direct admission of the nested socket starts the fixture network generation.
        // Join it after all parent/child routes have finished, before the next runtime scope.
        let network = ServerNetworkManager.shared
        let networkWasRunning = await network.isRunning()
        addTeardownBlock { if !networkWasRunning { await network.stop() } }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SavedHost-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let git = try ReviewGitRepositoryFixture(name: "SavedHost", parentDirectory: directory)
        let root = try git.makeRepository(named: "repo", files: ["Witness.swift": "func savedHostNeedle() -> Int { 42 }\n// second line\n// third line\n// fourth line\n", "Transient.swift": "// temporary selection\n"])
        let file = root.appendingPathComponent("Witness.swift")
        let manuallyAddedWorktree: URL?
        if scenario == .linkedWorktree {
            let checkout = git.sandbox.appendingPathComponent("manual-child", isDirectory: true)
            try git.runGit(["worktree", "add", "-b", "manual-child", checkout.path], at: root)
            manuallyAddedWorktree = checkout.resolvingSymlinksInPath().standardizedFileURL
        } else {
            manuallyAddedWorktree = nil
        }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let assistantText = "The saved host completed this controlled turn."
        let preferences = GlobalSettingsStore.shared
        let previousAutoStart = preferences.mcpAutoStart()
        preferences.setMCPAutoStart(false, commit: false)
        defer { preferences.setMCPAutoStart(previousAutoStart, commit: false) }
        let listener = SavedHostListenerProbe()
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: { await listener.start() }, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let promptGate = try AgentSessionLinkACPResponseGate(directory: directory)
        let childGate = try AgentSessionLinkACPResponseGate(directory: directory, name: "child-response-gate")
        let continuationGate = try AgentSessionLinkACPResponseGate(directory: directory, name: "continuation-response-gate")
        let cancelledGate = try AgentSessionLinkACPResponseGate(directory: directory, name: "cancelled-response-gate")
        @MainActor func releaseGates() {
            promptGate.release()
            childGate.release()
            continuationGate.release()
            cancelledGate.release()
        }
        defer { releaseGates() }
        let childMessage = "Run the independent child witness"
        let followUp = "Continue the completed independent child"
        let cancelledMessage = "Hold the explicitly bound independent child"
        let exploreMessage = "Inspect the Deep Plan fixture"
        let promptGates = try JSONEncoder().encode([exploreMessage: "", childMessage: childGate.path, followUp: continuationGate.path, cancelledMessage: cancelledGate.path])
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode, commandPath: script.path, environment: [
                "ACP_ASSISTANT_TEXT_ON_PROMPT": assistantText,
                "ACP_HOLD_METHOD": "session/prompt", "ACP_RESPONSE_GATE": promptGate.path,
                "ACP_RESPONSE_GATES_JSON": String(decoding: promptGates, as: UTF8.self), "ACP_LOAD": "1"
            ]
        )
        provider.usesDefaultNormalizer = true
        let keys = KeyManager()
        let oracleTransport = ControlledHostOracleTransport()
        let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys, sendPromptOverride: { await oracleTransport.send($0, model: $1) }), keyManager: keys, loadStoredDataOnInit: false)
        settings.isOpenCodeConnected = true
        settings.isOpenAIKeyValid = true
        let providerEnvironment = AppSavedAgentSessionExecution.ProviderEnvironment(resources: .init(
            headless: { _, _ in preconditionFailure("The saved target must use its restored ACP provider") },
            acp: { _, _ in provider }, controller: {
                try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true)
            }
        ), settings: settings, mcpTransport: transport)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "saved-host-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"), temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        do {
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                let fixture = Fixture()
                defer { fixture.cleanUp() }
                let visible = ComposeTabState(activeAgentSessionID: UUID())
                let emptyTab = ComposeTabState(name: "Existing empty tab", promptText: "Keep this draft")
                let unparentedID = UUID()
                let unparented = ComposeTabState(name: "Independent saved tab", activeAgentSessionID: unparentedID)
                var stashedTab = fixture.tab
                let defaultHistoricalName = scenario == .linkedWorktree
                if defaultHistoricalName { stashedTab.name = "Displayed chat" }
                stashedTab.contextOverrides.useOverridePrompt = true
                stashedTab.contextOverrides.overridePromptText = "Stale override"
                stashedTab.contextBuilder.instructions = "Use code review evidence from the saved tab."
                let stash = StashedTab(tab: stashedTab)
                fixture.placement.workspace.composeTabs = [visible, unparented, emptyTab]
                fixture.placement.workspace.stashedTabs = [stash]
                fixture.placement.workspace.repoPaths = [root.path]
                fixture.placement.workspace.copyPresetId = BuiltInCopyPresets.codeReview.id
                let workspace = fixture.placement.workspace
                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 101)
                let created = try await authority.create(workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace))
                XCTAssertEqual(created.disposition, .applied)
                try await fixture.save(
                    agentKind: "openCode", agentModel: "model-a", name: defaultHistoricalName ? "T1" : "Saved target"
                )
                let expiredChildID = try XCTUnwrap(visible.activeAgentSessionID)
                _ = try await fixture.service.saveAgentSession(.init(
                    id: expiredChildID, workspaceID: workspace.id, composeTabID: visible.id,
                    name: "Previously saved child", parentSessionID: fixture.sessionID
                ), for: workspace)

                _ = try await fixture.service.saveAgentSession(.init(
                    id: unparentedID, workspaceID: workspace.id, composeTabID: unparented.id,
                    name: "Independent saved tab"
                ), for: workspace)

                let windows = WindowStatesManager.shared
                let count = WindowState.windowCounter
                let oracleCount = OracleViewModel.constructionCountForTesting
                let builderCount = ContextBuilderAgentViewModel.constructionCountForTesting
                let promptCount = PromptViewModel.constructionCountForTesting
                let workspaceCount = WorkspaceManagerViewModel.constructionCountForTesting
                windows.sessionLinkHost.beginPreparedOversightPreparation(fixture.sessionID)
                var holdingPreparation = true
                defer { if holdingPreparation { windows.sessionLinkHost.endPreparedOversightPreparation(fixture.sessionID) } }
                let loaded = await windows.sessionLinkHost.prepareSavedOversightTarget(fixture.sessionID, providerEnvironment: providerEnvironment, isStillAuthorized: { true })
                let writer = try loaded.get()
                let host = try XCTUnwrap(writer.scope.executableHost)
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                let parentEndpoint = try await PersistentMCPTestEndpoint.make(label: "saved-builder-parent", networkManager: .shared, requiredToolNames: [])
                func closeParent() async {
                    parentEndpoint.client.close()
                    await parentEndpoint.connectionManager.stop()
                    await ServerNetworkManager.shared.debugRemoveConnection(parentEndpoint.connectionID)
                }
                var originalFileReceipt: AgentSessionRuntimeHost.HostFileInvocation?
                var acceptedChild: AgentSessionRuntimeHost?
                scenarioChecks: do {
                    XCTAssertEqual(writer.session.tabID, stash.tab.id)
                    XCTAssertEqual(writer.session.items.map(\.text), ["Saved request", "Saved response"])
                    XCTAssertEqual(host.route.identity.kind, .independent)
                    XCTAssertNotNil(host.scope.execution)
                    XCTAssertNotNil(host.scope.linkExecution)
                    let registered = await host.route.hasActiveCatalog()
                    XCTAssertTrue(registered)
                    let reused = try await windows.sessionLinkHost.prepareSavedOversightTarget(fixture.sessionID, isStillAuthorized: { true }).get()
                    XCTAssertEqual(reused.identity, writer.identity)
                    XCTAssertTrue(reused.scope.executableHost === host)
                    XCTAssertEqual(writer.session.selectedAgent, .openCode)
                    let startsBeforeRun = await listener.startCount
                    XCTAssertEqual(startsBeforeRun, 0, "Catalog registration and saved hydration do not start the listener")
                    let message = "Continue the original saved chat"
                    let start = AgentRunStartOutcomeRecorder()
                    let command = try writer.admitCommand().get()
                    _ = await host.startCanonicalRequest(command: command, message: message, options: .init(skipsSlashExpansion: true), outcome: start)
                    XCTAssertTrue(start.outcome.didStart)
                    XCTAssertFalse(writer.scope.isRetiring)
                    let receipt = try await originatingPolicyReceipt(for: writer.session)
                    let startsOnRun = await listener.startCount
                    XCTAssertEqual(startsOnRun, 1, "First provider bootstrap brings up its exact registered transport")
                    let stillReady = await host.route.ensureHostProviderTransport()
                    XCTAssertTrue(stillReady)
                    let startsOnReuse = await listener.startCount
                    XCTAssertEqual(startsOnReuse, 1, "Another request joins the same listener")
                    XCTAssertFalse(preferences.mcpAutoStart(), "Demand-driven bootstrap must not modify Auto Start")
                    let connectionID = parentEndpoint.connectionID
                    let installation = await host.route.installPendingPolicy(receipt, connectionID: connectionID, clientName: nil, tabID: stash.tab.id)
                    let token = try XCTUnwrap(installation?.token)
                    let bindingIsCurrent = await host.route.canCommitPendingPolicy(receipt, token: token)
                    XCTAssertTrue(bindingIsCurrent, "Handshake must accept the exact saved binding before dispatch")
                    let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: host.routeID)
                    func invoke(
                        _ name: String, _ arguments: [String: Value], grantingAccess: Bool = true,
                        asChild child: (metadata: MCPRequestMetadata, runID: UUID)? = nil
                    ) async throws -> Value {
                        let source = child?.metadata ?? metadata
                        let sourceConnectionID = try XCTUnwrap(source.connectionID)
                        let routeID = try XCTUnwrap(source.windowID)
                        let resolution = try await runtime.domainHost.resolve(toolName: name, scope: .window(id: routeID))
                        let registration = try await runtime.routingCoordinator.currentRegistration(connectionID: sourceConnectionID)
                        let invocationID = UUID()
                        let security = DomainToolInvocationSecurityContext(
                            principal: .init(
                                principalID: UUID(), stableKey: "saved-route-witness", displayName: "Scripted provider",
                                kind: .runScoped, assurance: grantingAccess ? .hostLaunchToken : .displayNameOnly, processID: nil, runID: child?.runID ?? receipt.runID,
                                provider: "openCode", verifiedIdentityFingerprint: nil
                            ),
                            connectionID: sourceConnectionID, connectionGeneration: registration.generation, invocationID: invocationID,
                            runtimeID: runtime.identity.runtimeID, runtimeGeneration: runtime.identity.lifecycleGeneration,
                            workspaceID: workspace.id, authorizedCanonicalRoots: [root.path],
                            ephemeralGrantedToolNames: grantingAccess ? [name] : []
                        )
                        let request = ToolInvocationContext.trustedLocal(toolName: name, metadata: .init(connectionID: sourceConnectionID, clientName: source.clientName, windowID: routeID, invocationID: invocationID))
                        do {
                            return try await MCPInvocationContextBridge.withInvocation(request) {
                                try await runtime.domainHost.invoke(.init(
                                    invocationID: invocationID, connectionID: sourceConnectionID, resolution: resolution,
                                    arguments: arguments, securityContext: security
                                ))
                            }
                        } catch let error as MCPFileToolAuthorityFailure where name != MCPWindowToolName.contextBuilder {
                            let operation = arguments["op"]?.stringValue ?? ""
                            let publishesArtifacts = arguments["artifacts"]?.boolValue == true
                            let boundTab = arguments["_tabID"] != nil
                            let explicitWorktree = arguments["worktree"] != nil
                            XCTFail("Registered \(name) \(operation) (artifacts: \(publishesArtifacts), bound tab: \(boundTab), worktree: \(explicitWorktree)) failed its file receipt: \(error)")
                            throw error
                        }
                    }
                    await ServerNetworkManager.shared.debugSeedConnectionRunRouting(
                        connectionID: connectionID, runID: receipt.runID, purpose: .agentModeRun,
                        windowID: host.routeID, registration: receipt
                    )
                    // Finish bootstrap at the real connection boundary. Keep the controlled
                    // provider turn open explicitly, not by racing its routing deadline.
                    let generation = try XCTUnwrap(receipt.routingWaitGeneration)
                    await MCPRoutingWaiter.notifyRouted(runID: receipt.runID, generation: generation)
                    try await promptGate.waitUntilEntered()
                    try await assertCurrentHostCatalogRoute(
                        host: host, session: writer.session, connectionID: connectionID, registration: receipt,
                        liveSocketIdentity: ObjectIdentifier(parentEndpoint.connectionManager)
                    )
                    let hiddenWorkflows = AgentWorkflowStore.shared.hiddenBuiltInIDs
                    AgentWorkflowStore.shared.hiddenBuiltInIDs = []
                    defer { AgentWorkflowStore.shared.hiddenBuiltInIDs = hiddenWorkflows }
                    if scenario == .delegatedArtifact {
                        XCTAssertNil(writer.session.parentSessionID)
                        try await assertIndependentFileActionCatalog(parentEndpoint)
                        originalFileReceipt = try await host.captureHostFileInvocation(.trustedLocal(toolName: "read_file", metadata: metadata))
                        let preferences = GlobalSettingsStore.shared
                        let profile = preferences.globalAgentModelsProfile()
                        var configured = profile
                        let model = AgentModelSelectionID(agentRaw: "openCode", modelRaw: "model-a")
                        configured.mcpAgentRoleOverrides = (profile.mcpAgentRoleOverrides ?? [:]).merging(["engineer": model.rawValue]) { _, new in new }
                        preferences.setGlobalAgentModelsProfile(configured, contextBuilderWriteIntent: .userInitiated)
                        defer { preferences.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated) }
                        let artifact = root.appendingPathComponent("engineering/verification.md")
                        let assignment = childMessage + ": write the verification to " + artifact.path
                        let started = try await invoke("agent_run", [
                            "op": .string("start"), "model_id": .string("engineer"), "workflow_name": .string(AgentWorkflow.build.displayName),
                            "message": .string(assignment), "detach": .bool(true)
                        ])
                        let reference = try XCTUnwrap(started.objectValue?["session_id"])
                        let id = try XCTUnwrap(UUID(uuidString: reference.stringValue ?? ""))
                        guard case let .unique(launchedWriter) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id),
                              let launchedHost = launchedWriter.scope.executableHost else { throw MCPFileToolAuthorityFailure.unavailable }
                        acceptedChild = launchedHost
                        XCTAssertEqual(launchedWriter.session.parentSessionID, fixture.sessionID)
                        XCTAssertEqual(launchedWriter.session.mcpControlContext?.taskLabelKind, .engineer)
                        let control = try XCTUnwrap(launchedHost.retainedControlRegistration)
                        XCTAssertTrue(launchedWriter.isRetainedTranscriptSource)
                        let reader = AgentRunningSessionTranscript(writer: launchedWriter, title: "Engineer")
                        let (childReceipt, childConnectionID) = try await connectChild(launchedHost, writer: launchedWriter)
                        try await assertCurrentHostCatalogRoute(host: launchedHost, session: launchedWriter.session, connectionID: childConnectionID, registration: childReceipt)
                        try await childGate.waitUntilEntered()
                        XCTAssertTrue(provider.promptedMessages.contains { $0.userMessage.contains(assignment) && $0.userMessage.contains("Builder Mode") })
                        let childMetadata = MCPRequestMetadata(connectionID: childConnectionID, clientName: nil, windowID: launchedHost.routeID)
                        let result = try await invoke("file_actions", [
                            "action": .string("create"), "path": .string(artifact.path), "content": .string("Verification complete")
                        ], asChild: (childMetadata, childReceipt.runID))
                        XCTAssertEqual(result.objectValue?["mutation_state"], .string("applied"))
                        childGate.release()
                        let finished = try await invoke("agent_run", ["op": .string("wait"), "session_id": reference, "timeout": .int(20)])
                        XCTAssertEqual(finished.objectValue?["status"], .string("completed"))
                        try await AsyncTestWait.waitUntil("child reader observes completion without taking control") {
                            reader.snapshot?.runState == .completed && reader.snapshot?.workingRows.isEmpty == false
                        }
                        XCTAssertEqual(launchedHost.retainedControlRegistration, control)
                        XCTAssertEqual(launchedWriter.session.mcpControlContext?.registration, control)
                        XCTAssertTrue(launchedWriter.isCurrent)
                        let verified = try await invoke("read_file", ["path": .string(artifact.path)])
                        XCTAssertEqual(verified.objectValue?["content"], .string("Verification complete"))
                        let spawn = try await AgentRunHostAdmission(host: host, invocation: .trustedLocal(toolName: "agent_run", metadata: metadata))
                        let targets = try await spawn.captureReadTargets([id], operation: .runWait)
                        let cursor = try XCTUnwrap(spawn.readAccess(for: targets, operation: .runWait).waitCursor(id))
                        await AgentRunSessionStore.shared.test_expire(cursor: cursor)
                        try await AsyncTestWait.waitUntil("completed Engineer releases its writer") { launchedHost.scope.hasReleasedWriterClaims }
                        promptGate.release()
                        await writer.session.agentTask?.value
                        break scenarioChecks
                    }
                    let namingActivation = try XCTUnwrap(host.workspaceActivation)
                    if defaultHistoricalName {
                        let cancelled = Task<Void, Error> { @MainActor in
                            _ = try await namingActivation.commitHostTabNameIfDefault(
                                "Cancelled name", command: command, connectionID: connectionID,
                                validatesOrigin: {
                                    withUnsafeCurrentTask { $0?.cancel() }
                                    return true
                                }
                            )
                        }
                        do {
                            try await cancelled.value
                            XCTFail("Cancelled naming must lose its authority")
                        } catch {
                            XCTAssertTrue(cancelled.isCancelled)
                        }
                        XCTAssertNil(namingActivation.savedTitle)
                    }
                    let withdrawn = MCPToolEffectAdmission(ledger: .init(), connectionID: connectionID)
                    XCTAssertTrue(withdrawn.expireIfUnclaimed())
                    do {
                        _ = try await MCPToolEffectAdmission.$current.withValue(withdrawn) {
                            try await invoke(MCPWindowToolName.setStatus, ["session_name": .string("Withdrawn name")])
                        }
                        XCTFail("A withdrawn call must not reach the naming owner")
                    } catch {
                        XCTAssertTrue(MCPToolExecutionCancelledError.matches(error), "\(error)")
                    }
                    XCTAssertNil(namingActivation.savedTitle)
                    let naming = try await invoke(MCPWindowToolName.setStatus, [
                        "session_name": .string(defaultHistoricalName ? "Saved target" : "Do not replace")
                    ])
                    XCTAssertEqual(naming.objectValue?["session_name_applied"], .bool(defaultHistoricalName))
                    XCTAssertEqual(namingActivation.savedTitle, defaultHistoricalName ? "Saved target" : nil)
                    let attemptID = try XCTUnwrap(writer.session.activeRunAttemptID)
                    let connection = try host.route.fileReadConnection(metadata: metadata)
                    XCTAssertFalse(host.route.renewAdoptedProviderAttempt(
                        runID: receipt.runID, tabID: UUID(), writer: writer.identity, attemptID: UUID(), receipts: [receipt]
                    ))
                    XCTAssertTrue(host.route.fileReadConnectionIsCurrent(connection), "An unrelated tab cannot replace the admitted binding")
                    XCTAssertTrue(host.route.renewAdoptedProviderAttempt(
                        runID: receipt.runID, tabID: writer.session.tabID, writer: writer.identity, attemptID: attemptID, receipts: [receipt]
                    ))
                    let selfContext = try await invoke(MCPWindowToolName.agentSelf, ["op": .string("context")])
                    XCTAssertEqual(selfContext.objectValue?["result"], .string("ok"))
                    let read = try await invoke("read_file", ["path": .string(file.path)])
                    XCTAssertTrue(read.objectValue?["content"]?.stringValue?.contains("savedHostNeedle") == true, "\(read)")
                    let autoSelected = try await invoke("get_file_tree", ["mode": .string("selected")])
                    XCTAssertTrue(autoSelected.objectValue?["tree"]?.stringValue?.contains("Witness.swift") == true, "\(autoSelected)")
                    let structure = try await invoke("get_code_structure", ["paths": .array([.string(file.path)])])
                    XCTAssertTrue(String(describing: structure).contains("Witness.swift"), "\(structure)")
                    try await verifyPlanScaffold(root: root) { try await invoke($0, $1) }
                    let reviewExport = try await verifyIndependentContextBuilder(host: host, settings: settings, workspace: workspace, witness: file, transport: oracleTransport, parent: parentEndpoint) { try await invoke($0, $1) }
                    let oracleModel = AIModel.gpt54Mini.rawValue
                    let firstID = try await verifySavedOracleCalls(
                        workspace: workspace,
                        workspaceStorageDirectory: runtime.configuration.workspaceStorageDirectory,
                        session: writer.session,
                        interactions: XCTUnwrap(host.scope.installedInteractions),
                        sessionID: fixture.sessionID,
                        runID: receipt.runID,
                        oracleTransport: oracleTransport
                    ) { try await invoke($0, $1) }
                    let worktrees = try await invoke("manage_worktree", ["op": .string("list")])
                    XCTAssertEqual(worktrees.objectValue?["total_count"]?.intValue, scenario == .linkedWorktree ? 2 : 1, "\(worktrees)")
                    if let manuallyAddedWorktree {
                        XCTAssertTrue(String(describing: worktrees).contains(manuallyAddedWorktree.path), "\(worktrees)")
                    }
                    let history = try await invoke("history", [
                        "op": .string("list_sessions"), "workspace": .string(workspace.id.uuidString)
                    ])
                    XCTAssertTrue(String(describing: history).contains(fixture.sessionID.uuidString), "\(history)")
                    let searched = try await invoke("file_search", ["pattern": .string("savedHostNeedle"), "mode": .string("content")])
                    XCTAssertTrue(String(describing: searched).contains("Witness.swift"), "\(searched)")
                    _ = try await invoke("manage_selection", ["op": .string("clear")])
                    let select: [String: Value] = ["op": .string("SET"), "paths": .array([.string(file.path)])]
                    do {
                        _ = try await invoke("manage_selection", select, grantingAccess: false)
                        XCTFail("A route receipt is not permission to mutate selection")
                    } catch DomainMutationPolicyError.principalUnverified {
                        // The existing protected-mutation adapter must remain ahead of dispatch.
                    }
                    let selected = try await invoke("manage_selection", select)
                    XCTAssertEqual(selected.objectValue?["status"]?.stringValue, "ok")
                    let selectedTree = try await invoke("get_file_tree", ["mode": .string("selected")])
                    XCTAssertTrue(selectedTree.objectValue?["tree"]?.stringValue?.contains("Witness.swift") == true, "\(selectedTree)")
                    let linkRuntime = try XCTUnwrap(host.scope.linkExecution)
                    let endpoint = try XCTUnwrap(linkRuntime.agentSessionLinkObserverEndpoint(tabID: writer.session.tabID))
                    XCTAssertEqual(host.route.registeredModelObserverEndpoint(
                        registration: receipt, connectionID: connectionID, workspaceID: workspace.id, tabID: writer.session.tabID
                    ), endpoint, "The active catalog must resolve the model observer from the bound saved host")
                    XCTAssertNil(host.route.registeredModelObserverEndpoint(
                        registration: receipt, connectionID: connectionID, workspaceID: UUID(), tabID: writer.session.tabID
                    ), "A valid connection must not resolve an observer for another workspace")
                    let candidate = try XCTUnwrap(windows.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: false))
                    let laneTask = AgentSessionLinkSendRequest(
                        linkID: UUID(), linkGeneration: 1, observerEndpoint: endpoint, observerDisplayName: nil,
                        message: "Review this change", workflow: AgentWorkflow.oracleExport.definition, framing: .management
                    )
                    let refused = await linkRuntime.agentSessionLinkPerformSend(
                        to: candidate,
                        request: laneTask,
                        liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                        commitAuthorization: { XCTFail("Unavailable lane workflow reached commit")
                            return .committed
                        }
                    )
                    XCTAssertEqual(refused, .blocked(.workflowUnavailable))
                    let question = Task { @MainActor in
                        try await invoke("ask_user", ["question": .string("Continue the saved session?"), "timeout_seconds": .int(10)])
                    }
                    defer { question.cancel() }
                    try await AsyncTestWait.waitUntil("the registered question is pending on the exact saved writer") {
                        windows.sessionLinkHost.agentSessionLinkPendingInteraction(for: candidate).interaction != nil
                    }
                    let interaction = try XCTUnwrap(windows.sessionLinkHost.agentSessionLinkPendingInteraction(for: candidate).interaction)
                    let payload = try AgentRunMCPToolService.parseResponsePayload(args: ["answers": .object(["response": .string("Continue")])])
                    let wrong = await windows.sessionLinkHost.agentSessionLinkRespondToPendingInteraction(
                        for: candidate, request: .init(interactionID: UUID(), payload: payload), authorize: { true }
                    )
                    XCTAssertEqual(wrong, .interactionMismatch(currentInteractionID: interaction.id))
                    let request = AgentSessionLinkInteractionResponseRequest(interactionID: interaction.id, payload: payload)
                    let denied = await windows.sessionLinkHost.agentSessionLinkRespondToPendingInteraction(for: candidate, request: request, authorize: { false })
                    XCTAssertEqual(denied, .unavailable)
                    XCTAssertEqual(windows.sessionLinkHost.agentSessionLinkPendingInteraction(for: candidate).interaction?.id, interaction.id)
                    let answered = await windows.sessionLinkHost.agentSessionLinkRespondToPendingInteraction(for: candidate, request: request, authorize: { true })
                    XCTAssertEqual(answered, .submitted(kind: .question, decision: "answered"))
                    let response = try await question.value
                    XCTAssertTrue(String(describing: response).contains("Continue"), "\(response)")
                    XCTAssertNil(windows.sessionLinkHost.agentSessionLinkPendingInteraction(for: candidate).interaction)
                    let editArgs: [String: Value] = [
                        "path": .string(file.path), "search": .string("{ 42 }"), "replace": .string("{ 43 }"),
                        "operation_id": .string("saved-host-edit-witness")
                    ]
                    do {
                        _ = try await invoke("apply_edits", editArgs, grantingAccess: false)
                        XCTFail("An unverified provider must not reach file mutation")
                    } catch DomainMutationPolicyError.principalUnverified {}
                    let interactions = try XCTUnwrap(host.scope.installedInteractions)
                    let scope = ApplyEditsApprovalScope(windowID: host.routeID, tabID: stash.tab.id)
                    await interactions.approvalStore.setAutoEditEnabled(false, for: scope, updateGlobalDefault: false)
                    let editing = Task { @MainActor in try await invoke("apply_edits", editArgs) }
                    defer { editing.cancel() }
                    try await AsyncTestWait.waitUntil("apply_edits awaits the originating writer's approval") {
                        writer.session.pendingApplyEditsReview != nil
                    }
                    XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("{ 42 }"))
                    // Reproduce both pieces of A → B handoff at the shared host boundary:
                    // the presenter's ordinary A save and its newer B activation epoch.
                    let switchingOracle = Task { @MainActor in try await invoke("ask_oracle", ["message": .string("Hold Oracle across workspace switch"), "model": .string(oracleModel), "additional_oracles": .array([])]) }
                    defer { switchingOracle.cancel() }
                    try await AsyncTestWait.waitUntil("Oracle admitted on workspace A", timeout: 15) { await oracleTransport.isWaitingForSwitch }
                    let activation = try XCTUnwrap(host.workspaceActivation)
                    let beforeSwitchRead = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                    let beforeSwitch = try XCTUnwrap(beforeSwitchRead)
                    var departingWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: beforeSwitch.document.documentBytes)
                    departingWorkspace.lastSearchQuery = "flushed while leaving A"
                    let departingSave = try await activation.authority.saveFailClosed(
                        departingWorkspace, fileURL: beforeSwitch.document.fileURL,
                        expectedWorkspaceRevision: beforeSwitch.revisions.workingRevision,
                        expectedContentDigest: beforeSwitch.document.contentDigest
                    )
                    XCTAssertEqual(departingSave.saved?.disposition, .applied)
                    let nextRoot = directory.appendingPathComponent("presented-B", isDirectory: true)
                    try FileManager.default.createDirectory(at: nextRoot, withIntermediateDirectories: true)
                    let otherFile = nextRoot.appendingPathComponent(file.lastPathComponent)
                    try "workspace B stays untouched".write(to: otherFile, atomically: true, encoding: .utf8)
                    let otherWorkspace = WorkspaceModel(name: "Presenter moved to B", repoPaths: [nextRoot.path])
                    activation.activations.receiveWorkspaceSwitchNotification(otherWorkspace)
                    XCTAssertEqual(activation.activations.latestSessionIndexOwner?.workspaceID, otherWorkspace.id)
                    XCTAssertFalse(activation.isPresenterCurrent)
                    XCTAssertTrue(activation.owns(scope: writer.scope, route: host.route))
                    await oracleTransport.finishSwitch()
                    let switched = try await switchingOracle.value
                    XCTAssertEqual(switched.objectValue?["context_id"], .string(stash.tab.id.uuidString))
                    let switchedID = try XCTUnwrap(switched.objectValue?["chat_id"])
                    let stillOnA = try await invoke("oracle_chat_log", ["chat_id": switchedID])
                    XCTAssertEqual(stillOnA.objectValue?["messages"]?.arrayValue?.count, 1)
                    let review = try XCTUnwrap(writer.session.pendingApplyEditsReview)
                    let applied = await interactions.submitApplyEditsReviewDecision(command: command, reviewID: review.id, decision: .accept)
                    XCTAssertTrue(applied)
                    let edited = try await editing.value
                    XCTAssertEqual(edited.objectValue?["edits_applied"]?.intValue, 1, "\(edited)")
                    XCTAssertEqual(edited.objectValue?["operation_id"]?.stringValue, "saved-host-edit-witness")
                    XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("{ 43 }"))
                    XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), "workspace B stays untouched")
                    let readback = try await invoke("read_file", ["path": .string(file.path)])
                    XCTAssertTrue(readback.objectValue?["content"]?.stringValue?.contains("{ 43 }") == true, "\(readback)")
                    let status = try await invoke("git", ["op": .string("status")])
                    XCTAssertEqual(status.objectValue?["status"]?.objectValue?["branch"]?.stringValue, "main", "\(status)")
                    let diff = try await invoke("git", ["op": .string("diff"), "detail": .string("patches")])
                    XCTAssertTrue(String(describing: diff).contains("{ 43 }"), "\(diff)")
                    let published = try await invoke("git", ["op": .string("diff"), "artifacts": .bool(true), "scope": .string("selected")])
                    let primary = try XCTUnwrap(published.objectValue?["primary_artifacts"]?.objectValue, "\(published)")
                    let alias = try XCTUnwrap(primary["map"]?.stringValue)
                    XCTAssertTrue(primary["auto_selected"]?.arrayValue?.contains(.string(alias)) == true, "\(published)")
                    let removed = try await invoke("manage_selection", ["op": .string("remove"), "paths": .array([.string(alias)]), "strict": .bool(true)])
                    XCTAssertFalse(String(describing: removed).contains(alias), "\(removed)")
                    let repicked = try await invoke("manage_selection", ["op": .string("add"), "paths": .array([.string(alias)]), "strict": .bool(true)])
                    XCTAssertTrue(String(describing: repicked).contains(alias), "\(repicked)")
                    let artifact = try await invoke("read_file", ["path": .string(alias)])
                    XCTAssertTrue(artifact.objectValue?["content"]?.stringValue?.contains("Witness.swift") == true, "\(artifact)")
                    do {
                        originalFileReceipt = try await host.captureHostFileInvocation(.trustedLocal(toolName: "git", metadata: metadata))
                    } catch {
                        XCTFail("The still-live A host did not issue a retirement witness receipt: \(error)")
                        throw error
                    }
                    let workflows = try await invoke("agent_manage", ["op": .string("list_workflows")])
                    let listed = try XCTUnwrap(workflows.objectValue?["workflows"]?.arrayValue)
                    let builtinIDs = listed.filter { $0.objectValue?["source"] == .string("built_in") }.compactMap { $0.objectValue?["id"]?.stringValue }
                    XCTAssertEqual(Set(builtinIDs), Set(AgentWorkflow.allCases.filter { $0 != .oracleExport }.map(\.canonicalID)))
                    let toolSettings = ToolAvailabilityStore.shared
                    let originalDisabled = toolSettings.disabledTools
                    let availableIDs = Set(listed.compactMap { $0.objectValue?["id"]?.stringValue })
                    for (tool, removed): (String, [AgentWorkflow]) in [
                        ("file_actions", [.deepPlan]), ("apply_edits", [.build, .orchestrate])
                    ] {
                        await toolSettings.toggle(tool, enabled: false)
                        let filtered: Value
                        do {
                            filtered = try await invoke("agent_manage", ["op": .string("list_workflows")])
                        } catch {
                            await toolSettings.toggle(tool, enabled: !originalDisabled.contains(tool))
                            throw error
                        }
                        await toolSettings.toggle(tool, enabled: !originalDisabled.contains(tool))
                        let ids = try XCTUnwrap(filtered.objectValue?["workflows"]?.arrayValue).compactMap { $0.objectValue?["id"]?.stringValue }
                        XCTAssertEqual(Set(ids), availableIDs.subtracting(removed.map(\.canonicalID)), tool)
                    }
                    XCTAssertEqual(toolSettings.disabledTools, originalDisabled)
                    for (name, args): (String, [String: Value]) in [
                        ("prompt", [:]),
                        ("workspace_context", [:]),
                        ("oracle_send", [:]),
                        ("agent_manage", ["op": .string("cleanup_sessions")]),
                        ("agent_manage", ["op": .string("list_sessions")]),
                        ("agent_manage", [:])
                    ] {
                        do {
                            _ = try await invoke(name, args)
                            XCTFail("Independent route unexpectedly executed \(name)")
                        } catch MCPError.invalidRequest {}
                    }
                    let models = try await invoke("agent_manage", ["op": .string("list_agents"), "roles_only": .bool(true)])
                    XCTAssertNotNil(models.objectValue)

                    let spawn = try await AgentRunHostAdmission(host: host, invocation: .trustedLocal(toolName: "agent_run", metadata: metadata))
                    let provisional = try await AgentHostSessionCreation.publish(from: spawn, name: "Provisional child")
                    let childID = provisional.command.identity.sessionID
                    let child = provisional.command.writer.session
                    XCTAssertEqual(child.parentSessionID, fixture.sessionID)
                    XCTAssertEqual(child.ownedSubagentOf, fixture.sessionID)
                    XCTAssertEqual(host.scope.store.writerRunState(
                        workspaceID: workspace.id, tabID: child.tabID, sessionID: childID
                    )?.parentSessionID, fixture.sessionID)
                    XCTAssertNotEqual(provisional.host.routeID, host.routeID)
                    XCTAssertThrowsError(try provisional.command.writer.admitCommand().get(), "Publishing a carrier cannot admit provider execution") {
                        XCTAssertEqual($0 as? AgentSessionRuntimeStore.CommandRejection, .restorationUnavailable)
                    }
                    do {
                        let pendingWorkspace = try await spawn.canonicalWorkspace()
                        XCTAssertEqual(pendingWorkspace.composeTabs.last?.activeAgentSessionID, childID)
                        XCTAssertEqual(pendingWorkspace.activeComposeTabID, departingWorkspace.activeComposeTabID)
                        let coordinator = AgentMCPStartWorktreeCoordinator(
                            operationName: "agent_run.start", vcsService: .shared, gitTargetResolver: .init(),
                            startupPhaseEventSink: AppWorktreeStartupPhaseEventSink()
                        )
                        let origin = try await provisional.prepareWorktree(coordinator.parseRequest(args: [:]), from: spawn)
                        XCTAssertEqual(origin, root.standardizedFileURL.path)
                        let otherRepo = otherFile.deletingLastPathComponent().path
                        let foreign = try coordinator.parseRequest(args: ["worktree": .string("@main"), "worktree_repo_root": .string(otherRepo)])
                        do {
                            _ = try await provisional.prepareWorktree(foreign, from: spawn)
                            XCTFail("Child startup must not resolve worktree selectors against the newly visible workspace")
                        } catch let MCPError.invalidParams(message) {
                            XCTAssertTrue(message?.contains(otherRepo) == true, message ?? "Missing invalid-params detail")
                        }
                        XCTAssertTrue(child.worktreeBindings.isEmpty)
                    } catch {
                        await provisional.discardIfProvisional()
                        throw error
                    }
                    await provisional.discardIfProvisional()
                    try await AsyncTestWait.waitUntil("only the compensated child route is retired") {
                        provisional.host.scope.hasReleasedWriterClaims && provisional.host.route.isClosing
                    }
                    XCTAssertTrue(command.isCurrent)
                    let recoveredWorkspace = try await spawn.canonicalWorkspace()
                    XCTAssertEqual(recoveredWorkspace.composeTabs, [visible, unparented, emptyTab])
                    XCTAssertEqual(recoveredWorkspace.lastSearchQuery, "flushed while leaving A")
                    let emptyAdmission = try await AgentHostSessionCreation.publish(
                        from: spawn, name: "Do not rename the existing tab", bindingEmptyTabID: emptyTab.id
                    )
                    do {
                        XCTAssertNil(emptyAdmission.command.writer.session.ownedSubagentOf)
                        let bound = try await spawn.canonicalWorkspace()
                        XCTAssertEqual(bound.composeTabs.map(\.id), [visible.id, unparented.id, emptyTab.id])
                        let carrier = try XCTUnwrap(bound.composeTabs.last)
                        XCTAssertEqual(carrier.activeAgentSessionID, emptyAdmission.command.identity.sessionID)
                        XCTAssertEqual(carrier.name, emptyTab.name)
                        XCTAssertEqual(carrier.promptText, emptyTab.promptText)
                        XCTAssertEqual(bound.activeComposeTabID, recoveredWorkspace.activeComposeTabID)

                        var overlay = bound
                        let index = try XCTUnwrap(overlay.composeTabs.firstIndex { $0.id == emptyTab.id })
                        overlay.composeTabs[index].promptText = "Transient child prompt"
                        overlay.composeTabs[index].selection = .init(selectedPaths: [file.path])
                        let overlayDocument = try DomainWorkspaceDocument.decode(
                            documentBytes: JSONEncoder().encode(overlay), fileURL: beforeSwitch.document.fileURL
                        )
                        _ = await authority.store.registerReadDocument(overlayDocument)
                        let input = try await emptyAdmission.host.captureCanonicalInput(
                            session: emptyAdmission.command.writer.session, command: emptyAdmission.command
                        )
                        XCTAssertEqual(input.promptText, emptyTab.promptText)
                        XCTAssertEqual(input.selection, emptyTab.selection)
                    } catch {
                        await emptyAdmission.discardIfProvisional()
                        throw error
                    }
                    await emptyAdmission.discardIfProvisional()
                    try await AsyncTestWait.waitUntil("binding-only compensation releases its writer") {
                        emptyAdmission.host.scope.hasReleasedWriterClaims && emptyAdmission.host.route.isClosing
                    }
                    let cleared = try await spawn.canonicalWorkspace()
                    XCTAssertEqual(cleared.composeTabs.map(\.id), [visible.id, unparented.id, emptyTab.id])
                    let unbound = try XCTUnwrap(cleared.composeTabs.last)
                    var preserved = emptyTab
                    preserved.lastModified = unbound.lastModified
                    XCTAssertEqual(unbound, preserved)
                    XCTAssertEqual(cleared.activeComposeTabID, recoveredWorkspace.activeComposeTabID)
                    let modelID = AgentModelSelectionID(agentRaw: "openCode", modelRaw: "model-a").rawValue
                    let beforeWorkflowRefusal = try await spawn.canonicalSnapshot()
                    let providerChecksBeforeRefusal = provider.supportCallCount
                    var routingDecisions = 0
                    AgentRunHostAdmission.test_didRequestStartRouting = { routingDecisions += 1 }
                    defer { AgentRunHostAdmission.test_didRequestStartRouting = nil }
                    for targetTab in [nil, unparented.id] {
                        var args: [String: Value] = [
                            "op": .string("start"), "message": .string("Refactor"),
                            "workflow_id": .string(AgentWorkflow.refactor.canonicalID), "model_id": .string("pair"),
                            "worktree_create": .bool(true)
                        ]
                        if let targetTab { args["_tabID"] = .string(targetTab.uuidString) }
                        do {
                            _ = try await invoke("agent_run", args)
                            XCTFail("Child workflow must refuse before publication or worktree preparation")
                        } catch let MCPError.invalidRequest(message) {
                            XCTAssertTrue(message?.contains("agent_run") == true)
                        }
                    }
                    do {
                        _ = try await invoke("agent_run", [
                            "op": .string("start"),
                            "message": .string("Review the edit"),
                            "workflow_id": .string(AgentWorkflow.oracleExport.canonicalID),
                            "model_id": .string(modelID)
                        ])
                        XCTFail("The child start must reject the unavailable workflow")
                    } catch let MCPError.invalidRequest(message) {
                        XCTAssertTrue(message?.contains("prompt") == true)
                    }
                    XCTAssertEqual(routingDecisions, 0)
                    XCTAssertEqual(provider.supportCallCount, providerChecksBeforeRefusal)
                    let worktreesAfterRefusal = try await invoke("manage_worktree", ["op": .string("list")])
                    XCTAssertEqual(worktreesAfterRefusal.objectValue?["total_count"], worktrees.objectValue?["total_count"])
                    try await AsyncTestWait.waitUntil("refused bound start retires its temporary saved-session host") {
                        if case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: unparentedID) { return true }
                        return false
                    }
                    let afterRefusedStart = try await spawn.canonicalSnapshot()
                    XCTAssertEqual(afterRefusedStart.revisions.workingRevision, beforeWorkflowRefusal.revisions.workingRevision)
                    let afterWorkflowRefusal = try await spawn.canonicalWorkspace()
                    XCTAssertEqual(afterWorkflowRefusal.composeTabs, cleared.composeTabs)
                    do {
                        _ = try await invoke(MCPWindowToolName.agentRun, [
                            "op": .string("start"), "_tabID": .string(unparented.id.uuidString),
                            "model_id": .string(modelID), "message": .string("Rejected before it can change ownership"),
                            "worktree": .string("@main"), "worktree_repo_root": .string(nextRoot.path), "detach": .bool(true)
                        ])
                        XCTFail("The bound start must refuse an unrelated worktree root")
                    } catch let MCPError.invalidParams(message) {
                        XCTAssertTrue(message?.contains(nextRoot.path) == true, message ?? "Missing worktree refusal")
                    }
                    let rejectedPayload = try await fixture.service.loadAgentSession(id: unparentedID, for: workspace)
                    XCTAssertNil(try XCTUnwrap(rejectedPayload).parentSessionID)
                    do {
                        _ = try await invoke(MCPWindowToolName.agentRun, ["op": .string("poll"), "session_id": .string(unparentedID.uuidString)])
                        XCTFail("A rejected bound start must not grant child-control authorization")
                    } catch {
                        XCTAssertEqual(error.localizedDescription, AgentSessionTargetOperationGuard.denialError(sessionID: unparentedID).localizedDescription)
                    }
                    let global = GlobalSettingsStore.shared
                    let savedProfile = global.globalAgentModelsProfile()
                    var profile = savedProfile
                    var roles = profile.mcpAgentRoleOverrides ?? [:]
                    roles["explore"] = modelID
                    roles["pair"] = modelID
                    profile.mcpAgentRoleOverrides = roles
                    global.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
                    defer { global.setGlobalAgentModelsProfile(savedProfile, contextBuilderWriteIntent: .userInitiated) }
                    XCTAssertNil(writer.session.parentSessionID)
                    let exploration = try await invoke("agent_run", [
                        "op": .string("start"), "model_id": .string("explore"), "message": .string(exploreMessage), "detach": .bool(true)
                    ])
                    let exploreReference = try XCTUnwrap(exploration.objectValue?["session_id"])
                    let exploreID = try XCTUnwrap(UUID(uuidString: exploreReference.stringValue ?? ""))
                    guard case let .unique(explorer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: exploreID),
                          let exploreHost = explorer.scope.executableHost else { throw MCPFileToolAuthorityFailure.unavailable }
                    acceptedChild = exploreHost
                    _ = try await connectChild(exploreHost, writer: explorer)
                    let explored = try await invoke("agent_run", ["op": .string("wait"), "session_id": exploreReference, "timeout": .int(20)])
                    XCTAssertEqual(explored.objectValue?["session_id"], exploreReference)
                    XCTAssertTrue(provider.promptedMessages.contains { $0.userMessage.contains(exploreMessage) })
                    let targets = try await spawn.captureReadTargets([exploreID], operation: .runWait)
                    let cursor = try XCTUnwrap(spawn.readAccess(for: targets, operation: .runWait).waitCursor(exploreID))
                    await AgentRunSessionStore.shared.test_expire(cursor: cursor)
                    try await AsyncTestWait.waitUntil("the finished explore child releases its host") { exploreHost.scope.hasReleasedWriterClaims }
                    acceptedChild = nil
                    var childStartArgs: [String: Value] = [
                        "op": .string("start"), "message": .string(childMessage + ". Read the review at " + reviewExport + " and edit the witness."),
                        "workflow_id": .string(AgentWorkflow.build.canonicalID), "session_name": .string("Accepted child"), "timeout": .int(10), "detach": .bool(true)
                    ]
                    let snapshot = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                    let beforeChild = try XCTUnwrap(snapshot)
                    let savedWorkspace = try Data(contentsOf: beforeChild.document.fileURL)
                    let peerSelection = StoredSelection(selectedPaths: [file.path])
                    if let manuallyAddedWorktree {
                        childStartArgs["model_id"] = .string(modelID)
                        childStartArgs["worktree"] = .string(manuallyAddedWorktree.path)
                        childStartArgs["worktree_repo_root"] = .string(root.path)
                        var working = try JSONDecoder().decode(WorkspaceModel.self, from: beforeChild.document.documentBytes)
                        let peerIndex = try XCTUnwrap(working.composeTabs.firstIndex { $0.id == unparented.id })
                        working.composeTabs[peerIndex].selection = peerSelection
                        let pending = try await authority.replaceWorkingFailClosed(
                            working, fileURL: beforeChild.document.fileURL, expectedWorkspaceRevision: beforeChild.revisions.workingRevision
                        )
                        XCTAssertEqual(pending.disposition, .applied)
                        XCTAssertNotNil(pending.after?.dirtyRevision)
                        XCTAssertEqual(try Data(contentsOf: beforeChild.document.fileURL), savedWorkspace)
                    }
                    let childOutcome = try await invoke(MCPWindowToolName.agentRun, childStartArgs)
                    let launchedRawID = try XCTUnwrap(childOutcome.objectValue?["session_id"]?.stringValue)
                    let launchedID = try XCTUnwrap(UUID(uuidString: launchedRawID))
                    guard case let .unique(launchedWriter) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: launchedID),
                          let launchedHost = launchedWriter.scope.executableHost
                    else { throw MCPFileToolAuthorityFailure.unavailable }
                    acceptedChild = launchedHost
                    XCTAssertEqual(childOutcome.objectValue?["status"], .string("running"))
                    XCTAssertEqual(launchedWriter.session.parentSessionID, fixture.sessionID)
                    if let manuallyAddedWorktree {
                        XCTAssertEqual(launchedWriter.session.worktreeBindings.count, 1)
                        let binding = try XCTUnwrap(launchedWriter.session.worktreeBindings.first)
                        let checkout = URL(fileURLWithPath: binding.worktreeRootPath).resolvingSymlinksInPath().standardizedFileURL
                        XCTAssertEqual(checkout.path, manuallyAddedWorktree.path)
                        let afterChildRead = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                        let afterChild = try XCTUnwrap(afterChildRead)
                        let working = try JSONDecoder().decode(WorkspaceModel.self, from: afterChild.document.documentBytes)
                        XCTAssertEqual(afterChild.revisions.savedRevision, beforeChild.revisions.savedRevision)
                        XCTAssertNotNil(afterChild.revisions.dirtyRevision)
                        XCTAssertEqual(try Data(contentsOf: afterChild.document.fileURL), savedWorkspace)
                        XCTAssertEqual(working.composeTabs.first(where: { $0.id == unparented.id })?.selection, peerSelection)
                        XCTAssertEqual(working.composeTabs.first(where: { $0.id == launchedWriter.session.tabID })?.activeAgentSessionID, launchedID)
                    } else {
                        XCTAssertEqual(launchedWriter.session.mcpControlContext?.taskLabelKind, .pair)
                    }
                    XCTAssertTrue(spawn.sourceIsCurrent, "Starting the child does not rebind its caller")
                    // The scripted ACP provider does not connect its own MCP client. Complete
                    // the child's handshake independently, with its issued policy and route.
                    let (childReceipt, childConnectionID) = try await connectChild(launchedHost, writer: launchedWriter)
                    try await assertCurrentHostCatalogRoute(host: launchedHost, session: launchedWriter.session, connectionID: childConnectionID, registration: childReceipt)
                    let originalChildConnection = try launchedHost.route.fileReadConnection(
                        metadata: .init(connectionID: childConnectionID, clientName: nil, windowID: launchedHost.routeID)
                    )
                    let childPromptContext = await ServerNetworkManager.shared.workflowPromptContext(for: childConnectionID)
                    let childPrompt = try XCTUnwrap(childPromptContext)
                    XCTAssertTrue(childPrompt.sessionPolicy.isParented)
                    if manuallyAddedWorktree != nil { XCTAssertEqual(childPrompt.sessionPolicy.role, .direct) }
                    XCTAssertTrue(MCPPromptRegistry.listPrompts(agent: childPrompt).contains { $0.name == "rp-build" })
                    XCTAssertFalse(MCPPromptRegistry.listPrompts(agent: childPrompt).contains { $0.name == "rp-refactor" })
                    XCTAssertThrowsError(try MCPPromptRegistry.getPrompt(named: "rp-refactor", arguments: nil, agent: childPrompt))
                    let reference = Value.string(launchedID.uuidString)
                    let polled = try await invoke(MCPWindowToolName.agentRun, ["op": .string("poll"), "session_id": reference])
                    XCTAssertEqual(polled.objectValue?["session_id"], reference)
                    XCTAssertEqual(polled.objectValue?["status"], .string("running"))
                    let batch = try await invoke(MCPWindowToolName.agentRun, ["op": .string("poll"), "session_ids": .array([reference, reference])])
                    XCTAssertEqual(batch.objectValue?["poll"]?.objectValue?["polled_count"], .int(1))
                    XCTAssertEqual(batch.objectValue?["snapshots"]?.arrayValue?.first?.objectValue?["session_id"], reference)
                    let waited = try await invoke(MCPWindowToolName.agentRun, ["op": .string("wait"), "session_ids": .array([reference]), "timeout": .int(0)])
                    XCTAssertEqual(waited.objectValue?["session_id"], reference)
                    let expired = try await invoke(MCPWindowToolName.agentRun, ["op": .string("poll"), "session_id": .string(expiredChildID.uuidString)])
                    XCTAssertEqual(expired.objectValue?["status"], .string("expired"))
                    if case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: expiredChildID) {} else {
                        XCTFail("Polling an expired child must not load a writer")
                    }
                    do {
                        _ = try await invoke(MCPWindowToolName.agentRun, ["op": .string("cancel"), "session_id": .string(fixture.sessionID.uuidString)])
                        XCTFail("Originating parent cannot cancel itself through its child-control route")
                    } catch {
                        XCTAssertEqual(error.localizedDescription, AgentSessionTargetOperationGuard.denialError(sessionID: fixture.sessionID).localizedDescription)
                    }
                    let readTargets = try await spawn.captureReadTargets([launchedID], operation: .runWait)
                    let childReadAccess = spawn.readAccess(for: readTargets, operation: .runWait)
                    let childCursor = try XCTUnwrap(childReadAccess.waitCursor(launchedID))
                    XCTAssertEqual(childCursor.registration, launchedWriter.session.mcpControlContext?.registration)
                    let activeChild = await childReadAccess.snapshot(launchedID)
                    XCTAssertEqual(activeChild.parentSessionID, fixture.sessionID)
                    XCTAssertEqual(activeChild.status, .running)
                    try await spawn.requireReadTargets(readTargets, operation: .runWait)
                    let waitScope = try XCTUnwrap(spawn.beginReadWait(for: readTargets, timeoutSeconds: 2))
                    let tools = host.route.toolExecutionRuntime
                    let childWait = Task {
                        defer {
                            tools.endAgentRunWaitScope(waitScope.token, completion: .init(
                                reason: .cancelled, result: "interrupted_by_steering", winnerSessionID: nil,
                                pendingSessionIDs: [launchedID], errorDescription: nil
                            ))
                        }
                        return await AgentRunSessionStore.waitUntilInteresting(cursor: childCursor, timeoutSeconds: 2)
                    }
                    let didDrain = await tools.wakeAndDrainAgentRunWaitersOwnedByActiveRun(
                        runID: receipt.runID, source: "independent-child-witness", steeringMessage: "Parent received new input",
                        timeoutSeconds: 1, steeringOriginRunID: { receipt.runID }, publicationForSessionID: { _ in
                            XCTFail("An independently hosted child wait must not fall back to the parent's scope")
                            return nil
                        }
                    )
                    XCTAssertTrue(didDrain)
                    let disposition = await childWait.value
                    let receivedWake = if case let .noteworthySnapshot(wake) = disposition { wake } else { nil as AgentRunSessionStore.NoteworthyWake? }
                    let wake = try XCTUnwrap(receivedWake, "Child wait did not receive the exact steering wake: \(disposition)")
                    XCTAssertEqual(wake.reason, .steeringRequested)
                    XCTAssertEqual(wake.snapshot.sessionID, launchedID)
                    XCTAssertEqual(wake.steeringOriginRunID, receipt.runID)
                    let childMetadata = MCPRequestMetadata(connectionID: childConnectionID, clientName: nil, windowID: launchedHost.routeID)
                    settings.isClaudeCodeConnected = true
                    settings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
                    launchedHost.discoveryProviderForTesting = { authority, registration, _ in
                        RoutedDiscoveryProvider(registration: registration, name: authority.agentKind.mcpClientNameHint!) { child in
                            let prompt = try await child.client.callTool(name: "prompt", arguments: ["op": .string("set"), "text": .string("Child prompt")])
                            XCTAssertNotEqual(prompt.isError, true)
                            let selection = try await child.client.callTool(name: "manage_selection", arguments: ["op": .string("set"), "paths": .array([.string(file.path)])])
                            XCTAssertNotEqual(selection.isError, true)
                        }
                    }
                    let childContext = try await invoke("context_builder", [:], asChild: (childMetadata, childReceipt.runID))
                    XCTAssertEqual(childContext.objectValue?["prompt"], .string("Child prompt"))
                    let childSnapshot = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                    let childDocument = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(childSnapshot).document.documentBytes)
                    let committedChild = try XCTUnwrap(childDocument.composeTabs.first { $0.id == launchedWriter.session.tabID })
                    XCTAssertEqual(committedChild.promptText, "Child prompt")
                    XCTAssertEqual(committedChild.selection.selectedPaths, [file.path])
                    launchedHost.discoveryProviderForTesting = nil
                    let childPlan = root.appendingPathComponent("plans/child.md")
                    if scenario == .restoration {
                        let assignment = try await invoke("read_file", ["path": .string(reviewExport)], asChild: (childMetadata, childReceipt.runID))
                        XCTAssertTrue(assignment.objectValue?["content"]?.stringValue?.contains("Controlled Oracle reply") == true)
                        let childInteractions = try XCTUnwrap(launchedHost.scope.installedInteractions)
                        await childInteractions.approvalStore.setAutoEditEnabled(true, for: .init(windowID: launchedHost.routeID, tabID: launchedWriter.session.tabID), updateGlobalDefault: false)
                        _ = try await invoke("apply_edits", [
                            "path": .string(file.path), "search": .string("{ 43 }"), "replace": .string("{ 44 }")
                        ], asChild: (childMetadata, childReceipt.runID))
                        let childWrite = try await invoke("file_actions", ["action": .string("create"), "path": .string(childPlan.path), "content": .string("child")], asChild: (childMetadata, childReceipt.runID))
                        XCTAssertEqual(childWrite.objectValue?["mutation_state"], .string("applied"))
                        let childSelection = try await invoke("manage_selection", ["op": .string("get"), "path_display": .string("full")], asChild: (childMetadata, childReceipt.runID))
                        let parentSelection = try await invoke("manage_selection", ["op": .string("get"), "path_display": .string("full")])
                        XCTAssertTrue(try XCTUnwrap(childSelection.objectValue?["files"]?.arrayValue).contains { $0.objectValue?["path"] == .string(childPlan.path) })
                        XCTAssertFalse(try XCTUnwrap(parentSelection.objectValue?["files"]?.arrayValue).contains { $0.objectValue?["path"] == .string(childPlan.path) })
                    }
                    _ = try await invoke("manage_selection", ["op": .string("clear")], asChild: (childMetadata, childReceipt.runID))
                    let callsBeforeRefusal = await oracleTransport.count
                    do {
                        _ = try await invoke("ask_oracle", ["message": .string("Read sibling"), "chat_id": firstID], asChild: (childMetadata, childReceipt.runID))
                        XCTFail("A child must not continue its parent's Oracle conversation")
                    } catch {}
                    let afterRefusal = await oracleTransport.count
                    XCTAssertEqual(afterRefusal, callsBeforeRefusal)
                    let childReview = try await invoke("ask_oracle", ["message": .string("Review the captured parent selection"), "mode": .string("review"), "model": .string(oracleModel), "additional_oracles": .array([])], asChild: (childMetadata, childReceipt.runID))
                    XCTAssertEqual(childReview.objectValue?["context_id"], .string(launchedWriter.session.tabID.uuidString))
                    XCTAssertEqual(childReview.objectValue?["agent_session_id"], .string(launchedID.uuidString))
                    let captured = await oracleTransport.reviewBlocks.joined()
                    XCTAssertTrue(captured.contains("savedHostNeedle"), "The provider received the frozen parent selection even after the child cleared its own selection")
                    try launchedHost.scope.mcp.stageAgentRunOracleReviewSource(
                        .unavailable(.init(
                            delegationID: UUID(),
                            sourceTabID: stash.tab.id,
                            workspaceID: workspace.id,
                            sourceAgentSessionID: fixture.sessionID,
                            sourceAgentRunID: receipt.runID,
                            reason: .sourceCaptureFailed("controlled parent capture")
                        )),
                        session: launchedWriter.session,
                        sessionID: launchedID,
                        workspaceID: workspace.id,
                        expectedParentSessionID: fixture.sessionID
                    )
                    _ = launchedHost.scope.mcp.mcpBindPendingAgentRunOracleReviewContext(tabID: launchedWriter.session.tabID, runID: childReceipt.runID)
                    let countBeforeFailure = await oracleTransport.count
                    do {
                        _ = try await invoke("ask_oracle", ["mode": .string("review"), "message": .string("Missing parent review")], asChild: (childMetadata, childReceipt.runID))
                        XCTFail("Failed parent source capture must refuse")
                    } catch {
                        XCTAssertTrue(error.localizedDescription.contains("controlled parent capture"), error.localizedDescription)
                    }
                    let countAfterFailure = await oracleTransport.count
                    XCTAssertEqual(countBeforeFailure, countAfterFailure)
                    let childQuestion = Task { @MainActor in
                        try await invoke(
                            "ask_user",
                            ["question": .string("Continue the child?"), "timeout_seconds": .int(10)],
                            asChild: (childMetadata, childReceipt.runID)
                        )
                    }
                    defer { childQuestion.cancel() }
                    let childRuntime = launchedWriter.scope.mcp
                    let childSession = launchedWriter.session
                    try await AsyncTestWait.waitUntil("the registered question reaches the exact child writer") {
                        childRuntime.mcpPendingInteraction(for: childSession)?.kind == .question
                    }
                    let childInteraction = try XCTUnwrap(childRuntime.mcpPendingInteraction(for: childSession))
                    let protectedInputRows = childSession.items.filter { $0.kind == .user }.map(\.id)
                    do {
                        _ = try await invoke(MCPWindowToolName.agentRun, ["op": .string("steer"), "session_id": reference, "message": .string("Do not consume the protected question")])
                        XCTFail("Steering cannot answer a protected question")
                    } catch {
                        XCTAssertEqual(childRuntime.mcpPendingInteraction(for: childSession)?.id, childInteraction.id)
                        XCTAssertEqual(childSession.items.filter { $0.kind == .user }.map(\.id), protectedInputRows)
                    }
                    var responseArgs: [String: Value] = [
                        "op": .string("respond"), "session_id": reference, "interaction_id": .string(UUID().uuidString),
                        "answers": .object(["response": .string("Continue child")])
                    ]
                    do {
                        _ = try await invoke(MCPWindowToolName.agentRun, responseArgs)
                        XCTFail("A response for another interaction cannot consume the child's question")
                    } catch {
                        XCTAssertEqual(childRuntime.mcpPendingInteraction(for: childSession)?.id, childInteraction.id)
                    }
                    responseArgs["interaction_id"] = .string(childInteraction.id.uuidString)
                    let controlResponse = try await invoke(MCPWindowToolName.agentRun, responseArgs)
                    XCTAssertEqual(controlResponse.objectValue?["session_id"], reference)
                    let childAnswer = try await childQuestion.value
                    XCTAssertTrue(String(describing: childAnswer).contains("Continue child"), "\(childAnswer)")
                    XCTAssertNil(childRuntime.mcpPendingInteraction(for: childSession))
                    @MainActor func assertUnavailable(_ op: String, interactionID: UUID? = nil) async {
                        for (key, selector, missingTool) in [
                            ("workflow_name", AgentWorkflow.refactor.displayName, "agent_run"),
                            ("workflow_id", AgentWorkflow.refactor.canonicalID, "agent_run"),
                            ("workflow_name", AgentWorkflow.oracleExport.displayName, "prompt"),
                            ("workflow_id", AgentWorkflow.oracleExport.canonicalID, "prompt")
                        ] {
                            let rows = childSession.items.map(\.id)
                            let audit = childSession.automationTurnAudit
                            let prompts = provider.promptedMessages.count
                            var args: [String: Value] = ["op": .string(op), "session_id": reference, key: .string(selector)]
                            if let interactionID {
                                args["interaction_id"] = .string(interactionID.uuidString)
                                args["response"] = .string("Unavailable response")
                            } else {
                                args["message"] = .string("Unavailable steer")
                            }
                            do {
                                _ = try await invoke(MCPWindowToolName.agentRun, args)
                                XCTFail("Accepted unavailable workflow on \(op)")
                            } catch let MCPError.invalidRequest(detail) {
                                XCTAssertTrue(detail?.contains(missingTool) == true, "\(String(describing: detail))")
                            } catch { XCTFail("Unexpected refusal: \(error)") }
                            XCTAssertEqual(childSession.items.map(\.id), rows)
                            XCTAssertEqual(childSession.automationTurnAudit, audit)
                            XCTAssertEqual(provider.promptedMessages.count, prompts)
                        }
                    }
                    try await childGate.waitUntilEntered()
                    await assertUnavailable("steer")
                    do {
                        let priorState = childSession.runState
                        childSession.runState = .waitingForUser
                        let links = try XCTUnwrap(launchedWriter.scope.linkExecution)
                        let pendingInstruction = Task { @MainActor in
                            try await withCheckedThrowingContinuation { continuation in
                                installInstructionWaitForTest(session: childSession, runtime: links, continuation: continuation)
                            }
                        }
                        defer {
                            childSession.instructionContinuation?.resume(throwing: CancellationError())
                            childSession.instructionWait = nil
                        }
                        try await AsyncTestWait.waitUntil("child instruction wait") { @MainActor in childSession.instructionContinuation != nil }
                        let waitID = try XCTUnwrap(childRuntime.mcpPendingInteraction(for: childSession)?.id)
                        await assertUnavailable("respond", interactionID: waitID)
                        XCTAssertEqual(childSession.instructionWaitID, waitID)
                        let workflows = AgentWorkflowStore.shared
                        let custom = try workflows.createWorkflow(name: "Control \(UUID())")
                        defer { try? workflows.deleteWorkflow(custom) }
                        _ = try await invoke(MCPWindowToolName.agentRun, [
                            "op": .string("respond"),
                            "session_id": reference,
                            "interaction_id": .string(waitID.uuidString),
                            "workflow_id": .string(custom.id),
                            "response": .string("Custom instruction")
                        ])
                        let accepted = try await pendingInstruction.value
                        XCTAssertTrue(accepted.text?.contains(custom.displayName) == true)
                        childSession.runState = priorState
                    }
                    let terminalWait = Task { @MainActor in
                        try await invoke(MCPWindowToolName.agentRun, ["op": .string("wait"), "session_id": reference, "timeout": .int(10)])
                    }
                    defer { terminalWait.cancel() }
                    try await AsyncTestWait.waitUntil("registered wait belongs to the still-running saved parent") {
                        host.route.toolExecutionRuntime.hasActiveChildAgentRunWaits(runID: receipt.runID)
                    }
                    childGate.release()
                    let terminal = try await terminalWait.value
                    XCTAssertEqual(terminal.objectValue?["status"], .string("completed"), "\(terminal)")
                    if scenario == .restoration {
                        let completedArtifact = try await invoke("read_file", ["path": .string(childPlan.path)])
                        XCTAssertEqual(completedArtifact.objectValue?["content"], .string("child"))
                        let verifiedEdit = try await invoke("read_file", ["path": .string(file.path)])
                        XCTAssertTrue(verifiedEdit.objectValue?["content"]?.stringValue?.contains("{ 44 }") == true)
                    }
                    await childSession.agentTask?.value
                    XCTAssertTrue(writer.session.runState.isActive)
                    XCTAssertTrue(launchedWriter.isCurrent, "Provider exit alone must not release an admitted control owner")

                    await assertUnavailable("steer")
                    let steered = try await invoke(MCPWindowToolName.agentRun, [
                        "op": .string("steer"), "session_id": reference, "message": .string(followUp), "wait": .bool(false)
                    ])
                    XCTAssertEqual(steered.objectValue?["session_id"], reference)
                    let (resumedProcess, resumedConnectionID) = try await connectChild(launchedHost, writer: launchedWriter)
                    XCTAssertEqual(resumedProcess.runID, childReceipt.runID)
                    XCTAssertEqual(resumedConnectionID, childConnectionID)
                    XCTAssertFalse(launchedHost.route.fileReadConnectionIsCurrent(originalChildConnection))
                    try await continuationGate.waitUntilEntered()
                    continuationGate.release()
                    try await AsyncTestWait.waitUntil("the steer produces a physical provider input") {
                        provider.promptedMessages.contains { $0.userMessage.contains(followUp) }
                    }
                    await childSession.agentTask?.value

                    // Displace the parent carrier after the exact child row has hit disk, without
                    // changing either live writer. The input stays durable; provider launch loses.
                    let blockedMessage = "Keep this input but do not dispatch with a displaced parent"
                    let persistence = launchedWriter.scope.persistence
                    let originalSaver = persistence.saver
                    var displacedParent = false
                    persistence.saver = { payload, storageWorkspace, count in
                        let url = try await originalSaver(payload, storageWorkspace, count)
                        if !displacedParent, payload.workingSourceItems().contains(where: { $0.text == blockedMessage }) {
                            let latest = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                            let snapshot = try XCTUnwrap(latest)
                            var document = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                            document.stashedTabs.removeAll { $0.id == stash.id }
                            let receipt = try await activation.authority.saveFailClosed(
                                document, fileURL: snapshot.document.fileURL,
                                expectedWorkspaceRevision: snapshot.revisions.workingRevision,
                                expectedContentDigest: snapshot.document.contentDigest
                            )
                            XCTAssertEqual(receipt.saved?.disposition, .applied)
                            displacedParent = receipt.saved?.disposition == .applied
                        }
                        return url
                    }
                    defer { persistence.saver = originalSaver }
                    do {
                        _ = try await invoke(MCPWindowToolName.agentRun, [
                            "op": .string("steer"), "session_id": reference, "message": .string(blockedMessage), "wait": .bool(false)
                        ])
                        XCTFail("A changed parent carrier must prevent provider launch after saving the input")
                    } catch let MCPError.invalidParams(message) {
                        XCTAssertTrue(message?.contains("saved") == true, message ?? "Missing durable-input receipt")
                    }
                    persistence.saver = originalSaver
                    XCTAssertTrue(displacedParent)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertTrue(launchedWriter.isCurrent)
                    XCTAssertFalse(childSession.runState.isActive)
                    XCTAssertFalse(provider.promptedMessages.contains { $0.userMessage.contains(blockedMessage) })
                    let stoppedInput = try await fixture.service.loadAgentSession(id: launchedID, for: workspace)
                    XCTAssertTrue(try XCTUnwrap(stoppedInput).workingSourceItems().contains { $0.kind == .user && $0.text == blockedMessage })
                    let fresh = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                    let displaced = try XCTUnwrap(fresh)
                    var restored = try JSONDecoder().decode(WorkspaceModel.self, from: displaced.document.documentBytes)
                    restored.stashedTabs.append(stash)
                    let restoredParent = try await activation.authority.saveFailClosed(
                        restored, fileURL: displaced.document.fileURL,
                        expectedWorkspaceRevision: displaced.revisions.workingRevision,
                        expectedContentDigest: displaced.document.contentDigest
                    )
                    XCTAssertEqual(restoredParent.saved?.disposition, .applied)
                    let previousTargets = try await spawn.captureReadTargets([launchedID], operation: .runWait)
                    let previousRead = spawn.readAccess(for: previousTargets, operation: .runWait)
                    let previousCursor = try XCTUnwrap(previousRead.waitCursor(launchedID))

                    try await assertReadOnlySubscriptionRefusesCanonicalInput(childSession) { arguments in
                        try await invoke(MCPWindowToolName.agentRun, arguments)
                    }
                    var restartArgs: [String: Value] = [
                        "op": .string("start"), "_tabID": .string(childSession.tabID.uuidString), "message": .string(cancelledMessage),
                        "model_id": .string(modelID), "timeout": .int(10), "detach": .bool(true)
                    ]
                    let originalBindings = childSession.worktreeBindings
                    if manuallyAddedWorktree != nil {
                        restartArgs["inherit_worktree"] = .bool(true)
                        do {
                            _ = try await invoke(MCPWindowToolName.agentRun, restartArgs)
                            XCTFail("An explicit inheritance request must refuse conflicting bindings")
                        } catch let MCPError.invalidParams(detail) {
                            XCTAssertTrue(detail?.contains("child worktree bindings conflict") == true, detail ?? "Missing worktree refusal")
                        }
                        restartArgs.removeValue(forKey: "inherit_worktree")
                    }
                    let restarted = try await invoke(MCPWindowToolName.agentRun, restartArgs)
                    XCTAssertEqual(restarted.objectValue?["session_id"], reference, "An explicit bound tab must retain its exact existing session")
                    XCTAssertEqual(childSession.worktreeBindings, originalBindings)
                    let (stopReceipt, stopConnection) = try await connectChild(launchedHost, writer: launchedWriter)
                    try await cancelledGate.waitUntilEntered()
                    XCTAssertNotEqual(childSession.mcpControlContext?.registration, previousCursor.registration)
                    await AgentRunSessionStore.shared.test_expire(cursor: previousCursor)
                    XCTAssertTrue(launchedWriter.isCurrent, "An old control registration cannot retire its successor")
                    let parkedDiscovery = ParkedHostDiscovery()
                    launchedHost.discoveryProviderForTesting = { _, _, _ in parkedDiscovery }
                    let stopMetadata = MCPRequestMetadata(connectionID: stopConnection, clientName: nil, windowID: launchedHost.routeID)
                    settings.isClaudeCodeConnected = true
                    settings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
                    let childDiscovery = Task { @MainActor in
                        try await invoke("context_builder", ["instructions": .string("Wait for Stop")], asChild: (stopMetadata, stopReceipt.runID))
                    }
                    defer { childDiscovery.cancel() }
                    try await AsyncTestWait.waitUntil("child-owned discovery reached its provider before Stop", timeout: 20) { parkedDiscovery.started }
                    let childStop = childSession.stopState.cancellationGeneration
                    let parentStop = writer.session.stopState.cancellationGeneration
                    let stopping = Task { @MainActor in
                        try await invoke(MCPWindowToolName.agentRun, ["op": .string("cancel"), "session_id": reference])
                    }
                    defer { stopping.cancel() }
                    try await AsyncTestWait.waitUntil("cancellation claims the child's actual provider turn") {
                        childSession.stopState.cancellationGeneration != childStop
                    }
                    let cancelled = try await stopping.value
                    cancelledGate.release()
                    do { _ = try await childDiscovery.value
                        XCTFail("Stop accepted a late Context Builder result")
                    } catch {}
                    XCTAssertTrue(parkedDiscovery.disposed)
                    XCTAssertTrue(launchedHost.route.contextBuilderRuns.isEmpty)
                    launchedHost.discoveryProviderForTesting = nil
                    XCTAssertEqual(cancelled.objectValue?["status"], .string("cancelled"), "\(cancelled)")
                    XCTAssertEqual(writer.session.stopState.cancellationGeneration, parentStop)
                    XCTAssertTrue(writer.session.runState.isActive)
                    await childSession.agentTask?.value
                    let finalTargets = try await spawn.captureReadTargets([launchedID], operation: .runWait)
                    let finalRead = spawn.readAccess(for: finalTargets, operation: .runWait)
                    let finalCursor = try XCTUnwrap(finalRead.waitCursor(launchedID))
                    await AgentRunSessionStore.shared.test_expire(cursor: finalCursor)
                    try await AsyncTestWait.waitUntil("the exact expired child control permits natural host settlement", timeout: 15) {
                        launchedHost.scope.hasReleasedWriterClaims && launchedHost.route.isClosing
                    }

                    promptGate.release()
                    await writer.session.agentTask?.value
                    XCTAssertTrue(provider.promptedMessages.contains { $0.userMessage.contains(message) })
                    let wrapped = try XCTUnwrap(provider.promptedMessages.first { $0.userMessage.contains(childMessage) })
                    XCTAssertTrue(wrapped.userMessage.contains("Build"))
                    XCTAssertTrue(wrapped.userMessage.contains(reviewExport))
                    XCTAssertFalse(wrapped.userMessage.contains("cleanup_sessions"))
                    XCTAssertFalse(wrapped.userMessage.contains("agent_manage list_sessions"))
                    let durableChild = try await fixture.service.loadAgentSession(id: launchedID, for: workspace)
                    XCTAssertEqual(durableChild?.parentSessionID, fixture.sessionID)
                    XCTAssertEqual(durableChild?.ownedSubagentOf, fixture.sessionID)
                    let childRows = try XCTUnwrap(durableChild).workingSourceItems()
                    XCTAssertTrue(childRows.contains { $0.kind == .assistant && $0.text.contains(assistantText) }, "Missing durable child reply: \(childRows.map(\.text))")
                    XCTAssertTrue(childRows.contains { $0.kind == .user && $0.text.contains(followUp) })
                    XCTAssertGreaterThanOrEqual(childRows.count(where: { $0.kind == .assistant && $0.text.contains(assistantText) }), 2)
                    acceptedChild = nil
                    let parent = UUID()
                    let placement = try XCTUnwrap(SessionAdminWindowsStructureHost().commitOrganizationalPlacement(
                        sessionID: fixture.sessionID, parentID: parent, delegationScopeID: nil
                    ))
                    try await placement.persisted()
                    let persisted = try await fixture.service.loadAgentSession(id: fixture.sessionID, for: workspace)
                    XCTAssertEqual(persisted?.organizationalParentID, parent)
                    XCTAssertEqual(persisted?.name, "Saved target", "The saved title survives a differently bound tab")
                    let transcript = try XCTUnwrap(persisted).workingSourceItems()
                    XCTAssertTrue(
                        transcript.contains(where: { $0.kind == .assistant && $0.text.contains(assistantText) }),
                        "The new provider output must be present in the durable canonical transcript"
                    )
                    let current = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
                    let document = try XCTUnwrap(current?.document.documentBytes)
                    let unchanged = try JSONDecoder().decode(WorkspaceModel.self, from: document)
                    XCTAssertEqual(unchanged.composeTabs.count, 5)
                    XCTAssertTrue(unchanged.composeTabs.contains { $0.activeAgentSessionID == exploreID })
                    XCTAssertEqual(unchanged.composeTabs.first, visible)
                    XCTAssertEqual(unchanged.composeTabs.last?.activeAgentSessionID, launchedID)
                    XCTAssertEqual(unchanged.activeComposeTabID, departingWorkspace.activeComposeTabID)
                    XCTAssertEqual(unchanged.stashedTabs, [stash])
                    XCTAssertEqual(unchanged.lastSearchQuery, "flushed while leaving A")
                    XCTAssertEqual(ContextBuilderAgentViewModel.constructionCountForTesting, builderCount)
                    XCTAssertEqual(OracleViewModel.constructionCountForTesting, oracleCount)
                    XCTAssertEqual(WindowState.windowCounter, count)
                    XCTAssertEqual(PromptViewModel.constructionCountForTesting, promptCount)
                    XCTAssertEqual(WorkspaceManagerViewModel.constructionCountForTesting, workspaceCount)
                } catch {
                    await closeParent()
                    releaseGates()
                    if let acceptedChild, !acceptedChild.scope.hasReleasedWriterClaims {
                        let childDrain = acceptedChild.beginFinalShutdown()
                        childDrain.startIfNeeded()
                        _ = await childDrain.wait(until: .now.advanced(by: .seconds(5)))
                    }
                    let drain = host.beginFinalShutdown()
                    drain.startIfNeeded()
                    _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    throw error
                }
                await closeParent()
                holdingPreparation = false
                windows.sessionLinkHost.endPreparedOversightPreparation(fixture.sessionID)
                try await AsyncTestWait.waitUntil("ordinary saved-host completion retires its owner", timeout: 15) {
                    writer.scope.hasReleasedWriterClaims && host.route.isClosing && writer.scope.retainedDrain == nil
                }
                let staleReceipt = try XCTUnwrap(originalFileReceipt)
                do {
                    try await staleReceipt.requireCurrent()
                    XCTFail("Actual retirement must revoke the original tool receipt")
                } catch let error as MCPFileToolAuthorityFailure {
                    XCTAssertEqual(error, .superseded)
                }
            }
        } catch {
            _ = await runtime.shutdown()
            throw error
        }
        _ = await runtime.shutdown()
    }

    private func assertReadOnlySubscriptionRefusesCanonicalInput(
        _ session: AgentTabSession, invoke: ([String: Value]) async throws -> Value
    ) async throws {
        let sessionID: Value = try .string(XCTUnwrap(session.activeAgentSessionID).uuidString)
        let binding = session.subscriptionAccountBinding
        let generation = session.mcpControlActivationGeneration
        let context = session.mcpControlContext
        let selectedModel = session.selectedModelRaw
        let rowCount = session.items.count
        let autoEdit = session.autoEditEnabled
        session.subscriptionAccountBinding = .detached
        defer { session.subscriptionAccountBinding = binding }

        let poll = try await invoke(["op": .string("poll"), "session_id": sessionID])
        XCTAssertEqual(poll.objectValue?["session_id"], sessionID)
        let input: [[String: Value]] = [
            [
                "op": .string("start"),
                "_tabID": .string(session.tabID.uuidString),
                "model_id": .string("invalid-provider:invalid-model"),
                "message": .string("Refuse before model resolution"),
                "detach": .bool(true)
            ],
            ["op": .string("steer"), "session_id": sessionID, "message": .string("Refuse before saving input"), "wait": .bool(false)]
        ]
        for arguments in input {
            do {
                _ = try await invoke(arguments)
                XCTFail("Canonical MCP input must refuse a read-only subscription session")
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, AgentSessionSubscriptionBinding.notRunnableMessage)
            }
        }
        XCTAssertEqual(session.mcpControlActivationGeneration, generation)
        XCTAssertEqual(session.mcpControlContext, context)
        XCTAssertEqual(session.selectedModelRaw, selectedModel)
        XCTAssertEqual(session.autoEditEnabled, autoEdit)
        XCTAssertEqual(session.items.count, rowCount)
        XCTAssertFalse(session.mcpFollowUpRunPending)
    }

    private func verifyPlanScaffold(root: URL, invoke: (String, [String: Value]) async throws -> Value) async throws {
        let draft = root.appendingPathComponent("plans/draft.md")
        let plan = root.appendingPathComponent("plans/plan.md")
        let creation: [String: Value] = [
            "action": .string("create"),
            "path": .string(draft.path),
            "content": .string("Draft"),
            "operation_id": .string("scaffold")
        ]
        let receipt = try await invoke("file_actions", creation)
        XCTAssertEqual(receipt.objectValue?["status"], .string("ok"))
        XCTAssertEqual(receipt.objectValue?["action"], .string("create"))
        XCTAssertEqual(receipt.objectValue?["path"], .string(draft.path))
        XCTAssertEqual(receipt.objectValue?["operation_id"], .string("scaffold"))
        XCTAssertEqual(receipt.objectValue?["mutation_state"], .string("applied"))
        XCTAssertEqual(receipt.objectValue?["freshness"], .string("fresh"))
        XCTAssertNil(receipt.objectValue?["warning"])
        func selected() async throws -> Set<String> {
            let result = try await invoke("manage_selection", ["op": .string("get"), "path_display": .string("full")])
            return try Set(XCTUnwrap(result.objectValue?["files"]?.arrayValue).compactMap { $0.objectValue?["path"]?.stringValue })
        }
        let initial = try await selected()
        XCTAssertTrue(initial.contains(draft.path))
        do {
            _ = try await invoke("file_actions", creation.merging(["if_exists": .string("error"), "content": .string("Collision")]) { _, new in new })
            XCTFail("Create replaced an existing draft")
        } catch { XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "Draft") }
        _ = try await invoke("file_actions", creation.merging(["if_exists": .string("overwrite"), "content": .string("Revised")]) { _, new in new })
        do {
            _ = try await invoke("file_actions", ["action": .string("move"), "path": .string(draft.path), "new_path": .string(root.appendingPathComponent("Witness.swift").path)])
            XCTFail("Move replaced an existing destination")
        } catch { XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "Revised") }
        let moved = try await invoke("file_actions", ["action": .string("move"), "path": .string(draft.path), "new_path": .string(plan.path)])
        XCTAssertEqual(moved.objectValue?["new_path"], .string(plan.path))
        XCTAssertEqual(try String(contentsOf: plan, encoding: .utf8), "Revised")
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.path))
        let transferred = try await selected()
        XCTAssertEqual(transferred, initial.subtracting([draft.path]).union([plan.path]))
        do {
            _ = try await invoke("file_actions", ["action": .string("delete"), "path": .string("plans/plan.md")])
            XCTFail("Delete accepted a relative path")
        } catch { XCTAssertTrue(FileManager.default.fileExists(atPath: plan.path)) }
    }

    private func verifySavedOracleCalls(
        workspace: WorkspaceModel,
        workspaceStorageDirectory: URL,
        session: AgentTabSession,
        interactions: AgentSessionInteractionRuntime,
        sessionID: UUID,
        runID: UUID,
        oracleTransport: ControlledHostOracleTransport,
        invoke: @escaping @MainActor (String, [String: Value]) async throws -> Value
    ) async throws -> Value {
        let oracleModel = AIModel.gpt54Mini.rawValue
        let preferences = GlobalSettingsStore.shared
        let witness = try URL(fileURLWithPath: XCTUnwrap(workspace.repoPaths.first)).appendingPathComponent("Witness.swift")
        let first = try await invoke("ask_oracle", [
            "message": .string("First Oracle question"),
            "model": .string(oracleModel),
            "additional_oracles": .array([]),
            "attachments": .array([.object(["path": .string(witness.path)])])
        ])
        let firstAttachments = await oracleTransport.lastAttachmentNames
        XCTAssertEqual(firstAttachments, ["Witness.swift"])
        let firstID = try XCTUnwrap(first.objectValue?["chat_id"])
        XCTAssertEqual(first.objectValue?["agent_run_id"], .string(runID.uuidString))
        let follow = try await invoke("ask_oracle", ["chat_id": firstID, "message": .string("Follow up"), "mode": .string("plan"), "export_response": .bool(true)])
        XCTAssertEqual(follow.objectValue?["chat_id"], firstID)
        let followAttachments = await oracleTransport.lastAttachmentNames
        XCTAssertTrue(followAttachments.isEmpty, "Attachments are scoped to the invoking turn")
        XCTAssertNotNil(follow.objectValue?["oracle_export_instruction"]?.stringValue)
        let path = try XCTUnwrap(follow.objectValue?["oracle_export_path"])
        let exported = try await invoke("read_file", ["path": path])
        XCTAssertTrue(exported.objectValue?["content"]?.stringValue?.contains("Controlled Oracle reply") == true)
        let expectedFollowUp = "Controlled Oracle reply from " + oracleModel + ControlledHostOracleTransport.longReplySuffix
        let log = try await invoke("oracle_chat_log", ["include_user": .bool(true), "limit": .int(100)])
        XCTAssertEqual(log.objectValue?["messages"]?.arrayValue?.count, 4)
        XCTAssertEqual(log.objectValue?["messages"]?.arrayValue?.last?.objectValue?["text"]?.stringValue, expectedFollowUp)
        let latest = try await invoke("oracle_chat_log", ["chat_id": firstID, "limit": .int(0)])
        XCTAssertEqual(latest.objectValue?["messages"]?.arrayValue?.count, 1)
        XCTAssertEqual(latest.objectValue?["messages"]?.arrayValue?.last?.objectValue?["text"]?.stringValue, expectedFollowUp)
        do {
            _ = try await invoke("oracle_chat_log", ["chat_id": .int(42)])
            XCTFail("An explicit non-string chat ID must not read the latest chat")
        } catch MCPError.invalidParams {}

        let priorAdditional = preferences.additionalOracleModelRaws()
        try preferences.setAdditionalOracleModelRaws([AIModel.gpt54.rawValue], commit: false)
        defer { try? preferences.setAdditionalOracleModelRaws(priorAdditional, commit: false) }
        let data = ChatDataService(workspaceStorageDirectory: workspaceStorageDirectory)
        for (message, reason) in [("Explicit incomplete", "fixture length limit"), ("Markerless exhaustion", "before reporting completion"), ("Completed title only", "without a response")] {
            var args: [String: Value] = ["message": .string(message), "model": .string(oracleModel), "additional_oracles": .array([]), "export_response": .bool(true)]
            let before = try await data.chatSessionFiles(for: workspace)
            do {
                _ = try await invoke("ask_oracle", args)
                XCTFail("Unexpected single answer for \(message)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
            }
            let after = try await data.chatSessionFiles(for: workspace)
            XCTAssertEqual(Set(before), Set(after))
            args["additional_oracles"] = .array([.string(AIModel.gpt54.rawValue)])
            let failed = try await invoke("ask_oracle", args)
            let lanes = try XCTUnwrap(failed.objectValue?["oracle_results"]?.arrayValue)
            XCTAssertEqual(lanes.compactMap { $0.objectValue?["status"]?.stringValue }, ["failed", "failed"])
            XCTAssertNil(failed.objectValue?["oracle_export_path"])
            for lane in lanes {
                let row = try XCTUnwrap(lane.objectValue)
                XCTAssertNil(row["response"]?.stringValue)
                let log = try await invoke("oracle_chat_log", ["chat_id": XCTUnwrap(row["chat_id"])])
                XCTAssertEqual(log.objectValue?["messages"]?.arrayValue, [])
            }
        }
        let priorCount = await oracleTransport.count
        let chatData = ChatDataService(workspaceStorageDirectory: workspaceStorageDirectory)
        for (tab, owner, run): (UUID, UUID?, UUID?) in [(session.tabID, nil, nil), (session.tabID, sessionID, UUID()), (session.tabID, UUID(), runID), (UUID(), sessionID, runID)] {
            let foreign = ChatSession(workspaceID: workspace.id, composeTabID: tab, agentModeSessionID: owner, agentModeRunID: run, messages: [.init(isUser: false, rawText: "private history")])
            _ = try await chatData.saveChatSession(foreign, for: workspace)
            for tool in ["oracle_chat_log", "ask_oracle"] {
                var arguments: [String: Value] = ["chat_id": .string(foreign.shortID)]
                if tool == "ask_oracle" { arguments["message"] = .string("Foreign continuation") }
                do {
                    _ = try await invoke(tool, arguments)
                    XCTFail("Foreign chat was accepted by \(tool)")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("Agent Mode owner") || error.localizedDescription.contains("current run") || error.localizedDescription.contains("different tab"), error.localizedDescription)
                }
            }
        }
        let afterOwnerChecks = await oracleTransport.count
        XCTAssertEqual(afterOwnerChecks, priorCount)
        let groupArgs: [String: Value] = ["message": .string("Grouped Oracle"), "model": .string(oracleModel), "additional_oracles": .array([.string(AIModel.gpt54.rawValue)])]
        let roster = try ModelPreset(name: "Controlled saved-host roster", modelStrings: [oracleModel, AIModel.gpt54.rawValue])
        let priorExposure = preferences.mcpShowModelPresets()
        let priorDisabled = preferences.mcpTemporarilyDisablePresets()
        preferences.setMCPShowModelPresets(true, commit: false)
        preferences.setMCPTemporarilyDisablePresets(false, commit: false)
        ModelPresetsManager.shared.presets.append(roster)
        defer {
            ModelPresetsManager.shared.presets.removeAll { $0.id == roster.id }
            preferences.setMCPShowModelPresets(priorExposure, commit: false)
            preferences.setMCPTemporarilyDisablePresets(priorDisabled, commit: false)
        }
        let presetReply = try await invoke("ask_oracle", ["message": .string("Plan with preset"), "mode": .string("plan"), "model": .string(roster.id.uuidString)])
        XCTAssertEqual(presetReply.objectValue?["oracle_results"]?.arrayValue?.count, 2)
        let grouped = try await invoke("ask_oracle", groupArgs)
        XCTAssertEqual(grouped.objectValue?["oracle_results"]?.arrayValue?.count, 2)
        let primary = try XCTUnwrap(grouped.objectValue?["chat_id"])
        let continued = try await invoke("ask_oracle", ["chat_id": primary, "message": .string("Continue the group"), "export_response": .bool(true)])
        XCTAssertEqual(continued.objectValue?["chat_id"], primary)
        XCTAssertEqual(continued.objectValue?["oracle_group_id"], grouped.objectValue?["oracle_group_id"])
        XCTAssertEqual(continued.objectValue?["oracle_results"]?.arrayValue?.compactMap { $0.objectValue?["status"]?.stringValue }, ["completed", "completed"])
        let groupExport = try await invoke("read_file", ["path": XCTUnwrap(continued.objectValue?["oracle_export_path"])])
        let markdown = try XCTUnwrap(groupExport.objectValue?["content"]?.stringValue)
        XCTAssertTrue(markdown.contains("Controlled Oracle reply from " + oracleModel))
        XCTAssertTrue(markdown.contains("Controlled Oracle reply from " + AIModel.gpt54.rawValue))
        let bg = try await invoke("ask_oracle", groupArgs.merging(["message": .string("Hold Oracle"), "background": .bool(true)]) { _, new in new })
        XCTAssertEqual(bg.objectValue?["status"], .string("running"))
        let handles: [String: Value] = try ["oracle_group_id": XCTUnwrap(bg.objectValue?["oracle_group_id"]), "oracle_turn_id": XCTUnwrap(bg.objectValue?["oracle_turn_id"])]
        try await AsyncTestWait.waitUntil("both background Oracle streams reached the provider") { await oracleTransport.heldCount == 2 }
        let cancelledOracle = try await invoke("ask_oracle", handles.merging(["op": .string("cancel")]) { _, new in new })
        XCTAssertEqual(cancelledOracle.objectValue?["status"], .string("cancelling"))
        let bgOwner = try XCTUnwrap(session.oracleBackgroundOwner)
        let ref = try XCTUnwrap(OracleBackgroundInvocationRegistry.shared.snapshot(for: bgOwner).invocations.first?.reference)
        try await OracleBackgroundInvocationRegistry.shared.join(owner: bgOwner, reference: ref)
        let collected = try await invoke("oracle_chat_log", handles.merging(["op": .string("collect")]) { _, new in new })
        XCTAssertEqual(collected.objectValue?["oracle_results"]?.arrayValue?.compactMap { $0.objectValue?["status"]?.stringValue }, ["cancelled", "cancelled"])
        let stopped = try await invoke("ask_oracle", groupArgs.merging(["message": .string("Hold Oracle"), "background": .bool(true)]) { _, new in new })
        XCTAssertEqual(stopped.objectValue?["status"], .string("running"))
        try await AsyncTestWait.waitUntil("second pair of background streams reached the provider") { await oracleTransport.heldCount == 4 }
        let drained = await interactions.awaitOracleBackgroundDrain(for: session)
        XCTAssertTrue(drained)
        XCTAssertTrue(OracleBackgroundInvocationRegistry.shared.isDrained(bgOwner))
        try await AsyncTestWait.waitUntil("both targeted cancellation and Stop joined the upstream streams") { await oracleTransport.abortedStreams["Hold Oracle"] == 4 }
        session.isChangingExecutionLocation = true
        let blockedBackground = try await invoke("ask_oracle", groupArgs.merging(["message": .string("Transitioning"), "background": .bool(true)]) { _, new in new })
        let blockedCollect = try await invoke("oracle_chat_log", ["op": .string("collect")])
        session.isChangingExecutionLocation = false
        XCTAssertEqual(blockedBackground.objectValue?["code"], .string("oracle_background_unsupported"))
        XCTAssertEqual(blockedBackground.objectValue?["reason"], .string("session"))
        XCTAssertEqual(blockedCollect.objectValue?["code"], .string("oracle_background_unsupported"))
        XCTAssertEqual(blockedCollect.objectValue?["reason"], .string("session"))
        let history = OracleConversationHistory(workspace: workspace, data: chatData, tabID: session.tabID, sessionID: sessionID, runID: runID)
        let blankLookup = try await history.lookup("   ")
        let omittedLookup = try await history.lookup(nil)
        XCTAssertEqual(blankLookup.id, omittedLookup.id)
        return firstID
    }

    func testIndependentModelCatalogRetainsIdleRouteWithoutAdmittingToolBodies() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        try await CanonicalSavedWorkspaceFixture.run(fixture.placement.workspace) { workspace in
            try await fixture.save()
            let manager = WindowStatesManager.shared
            manager.sessionLinkHost.beginPreparedOversightPreparation(fixture.sessionID)
            defer { manager.sessionLinkHost.endPreparedOversightPreparation(fixture.sessionID) }
            let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(fixture.sessionID, isStillAuthorized: { true }).get()
            let host = try XCTUnwrap(writer.scope.executableHost)
            let session = writer.session
            let route = host.route
            let runID = UUID()
            let connectionID = UUID()
            session.installRunID(runID)
            let first = session.beginRunAttempt(source: "catalog-witness")
            defer {
                session.endCurrentRunAttempt(source: "catalog-witness-cleanup")
                session.clearRunID(ifCurrent: runID)
            }
            let resolve = try XCTUnwrap(host.captureProviderContext(runID: runID, tabID: session.tabID))
            let registration = MCPRunRoutingCleanupReceipt(
                managerIdentity: ObjectIdentifier(manager), policyID: UUID(), runID: runID, routeID: route.identity.routeID,
                routingAuthorityGeneration: 1, routingWaitGeneration: nil, routeOwner: route,
                providerContextResolver: resolve, usesExplicitProviderContext: true
            )
            let installed = await route.installPendingPolicy(registration, connectionID: connectionID, clientName: nil, tabID: session.tabID)
            let token = try XCTUnwrap(installed?.token)
            let committed = await route.canCommitPendingPolicy(registration, token: token)
            XCTAssertTrue(committed)
            let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: route.identity.routeID)
            let captured = try route.fileReadConnection(metadata: metadata)
            let endpoint = try XCTUnwrap(host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID))
            @MainActor func catalogObserver() -> DomainAgentSessionLinkEndpointIdentity? {
                route.registeredModelObserverEndpoint(
                    registration: registration, connectionID: connectionID, workspaceID: workspace.id, tabID: session.tabID
                )
            }
            XCTAssertEqual(catalogObserver(), endpoint)
            XCTAssertEqual(route.canonicalHostInvocation(metadata)?.command.identity, writer.identity)

            XCTAssertTrue(session.endRunAttempt(ifCurrent: first, source: "catalog-witness-idle"))
            session.runState = .idle
            XCTAssertEqual(catalogObserver(), endpoint, "The idle process retains only its exact model observer")
            XCTAssertNil(route.canonicalHostInvocation(metadata), "An idle catalog read must not authorize an old tool body")

            let next = session.beginRunAttempt(source: "catalog-witness-successor")
            XCTAssertNotEqual(first.attemptID, next.attemptID)
            XCTAssertNil(catalogObserver(), "An old mapping must not observe a different active attempt")
            XCTAssertNil(route.canonicalHostInvocation(metadata))
            XCTAssertTrue(route.renewAdoptedProviderAttempt(
                runID: runID, tabID: session.tabID, writer: writer.identity, attemptID: next.attemptID, receipts: [registration]
            ))
            XCTAssertFalse(route.fileReadConnectionIsCurrent(captured), "Renewal revokes the previous attempt's receipt")
            XCTAssertEqual(catalogObserver(), endpoint)
            XCTAssertEqual(route.canonicalHostInvocation(metadata)?.command.identity, writer.identity)
            await route.consumeCleanup(registration)
            XCTAssertNil(catalogObserver())
        }
    }

    func testDurableDeletionReleasesFailedSavedHostDrainWithoutResumingVisit() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        try await CanonicalSavedWorkspaceFixture.run(fixture.placement.workspace) { workspace in
            let service = AgentSessionDataService.shared
            let file = try await service.saveAgentSession(.init(
                id: fixture.sessionID, workspaceID: workspace.id, composeTabID: fixture.tab.id, name: "Saved target"
            ), for: workspace)
            let original = try Data(contentsOf: file)
            let manager = WindowStatesManager.shared
            manager.attachAgentSessionLinkBridge()
            manager.sessionLinkHost.beginPreparedOversightPreparation(fixture.sessionID)
            var holding = true
            @MainActor func releasePreparation() {
                guard holding else { return }
                holding = false
                manager.sessionLinkHost.endPreparedOversightPreparation(fixture.sessionID)
            }
            defer { releasePreparation() }
            let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(fixture.sessionID, isStillAuthorized: { true }).get()
            let host = try XCTUnwrap(writer.scope.executableHost)
            do {
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                writer.session.organizationalParentID = UUID()
                writer.session.isDirty = true
                releasePreparation()
                try await AsyncTestWait.waitUntil("original saved host retains failed final save") {
                    if case .retained? = writer.scope.retainedDrain?.outcome { return true }
                    return false
                }
                let drain = try XCTUnwrap(writer.scope.retainedDrain)
                XCTAssertFalse(host.route.isClosing)
                manager.sessionLinkHost.queuePreparedRuntimeVisit(fixture.sessionID) { XCTFail("A deleted transcript must not resume its visit") }
                try FileManager.default.removeItem(at: file)
                try original.write(to: file, options: .atomic)
                XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
                try await service.deleteAgentSession(id: fixture.sessionID, for: workspace)
                manager.sessionLinkHost.schedulePreparedOversightCleanup()
                try await AsyncTestWait.waitUntil("physical deletion settles the original saved host") {
                    drain.outcome == .released && writer.scope.retainedDrain == nil && host.route.isClosing
                }
                XCTAssertTrue(writer.scope.hasReleasedWriterClaims)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Retirement must never recreate a deleted payload")
                XCTAssertTrue(AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: fixture.sessionID))
            } catch {
                releasePreparation()
                if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    try? FileManager.default.removeItem(at: file)
                }
                let drain = host.beginFinalShutdown()
                drain.attemptRecovery()
                _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                throw error
            }
        }
    }

    private func connectChild(_ launchedHost: AgentSessionRuntimeHost, writer launchedWriter: AgentSessionRuntimeStore.Writer) async throws -> (MCPRunRoutingCleanupReceipt, UUID) {
        let session = launchedWriter.session
        let childReceipt = try await originatingPolicyReceipt(for: session)
        let childRoute = launchedHost.route
        if let current = childRoute.runRouteBindings.connectionID(forRunID: childReceipt.runID) {
            // A reused provider renews the existing route from its own startup
            // task. Do not issue a synthetic successor mapping on its behalf.
            try await AsyncTestWait.waitUntil("the retained ACP route admits its next exact attempt") {
                childRoute.canonicalHostInvocation(
                    .init(connectionID: current, clientName: nil, windowID: launchedHost.routeID)
                )?.command.identity == launchedWriter.identity
            }
            if let generation = childReceipt.routingWaitGeneration {
                await MCPRoutingWaiter.notifyRouted(runID: childReceipt.runID, generation: generation)
            }
            return (childReceipt, current)
        }
        let childConnectionID = UUID()
        let childInstallation = await childRoute.installPendingPolicy(
            childReceipt, connectionID: childConnectionID, clientName: nil, tabID: session.tabID
        )
        let childToken = try XCTUnwrap(childInstallation?.token)
        let childBindingIsCurrent = await childRoute.canCommitPendingPolicy(childReceipt, token: childToken)
        XCTAssertTrue(childBindingIsCurrent)
        await ServerNetworkManager.shared.debugSeedConnectionRunRouting(
            connectionID: childConnectionID, runID: childReceipt.runID, purpose: .agentModeRun,
            windowID: launchedHost.routeID, registration: childReceipt
        )
        let childGeneration = try XCTUnwrap(childReceipt.routingWaitGeneration)
        await MCPRoutingWaiter.notifyRouted(runID: childReceipt.runID, generation: childGeneration)
        return (childReceipt, childConnectionID)
    }

    private func originatingPolicyReceipt(for session: AgentTabSession) async throws -> MCPRunRoutingCleanupReceipt {
        var result: MCPRunRoutingCleanupReceipt?
        try await AsyncTestWait.waitUntil("saved host provider registered its originating route") {
            guard let runID = session.runID, let controller = session.acpController,
                  let host = await controller.hostForRoutingHandoff(expectedRunID: runID) as? ACPAgentSessionAppHost else { return false }
            result = host.test_originatingRoutingCleanupReceipt()
            return result != nil
        }
        return try XCTUnwrap(result)
    }

    func testExactColdWriterHydratesInPlaceAndCannotRebindDuringPayloadRead() async throws {
        for replace in [false, true] {
            let f = Fixture()
            defer { f.cleanUp() }
            try await f.save()
            let original = f.scope.makeSession(tabID: f.tab.id)
            let binding = AgentPersistentSessionBindingIdentity(tabID: f.tab.id, sessionID: f.sessionID, workspaceID: f.placement.workspace.id)
            original.installPersistentSessionBinding(binding)
            f.scope.replaceSessions([f.tab.id: original])
            guard case let .unique(writer) = f.scope.resolveWriter(sessionID: f.sessionID) else {
                return XCTFail("Must start with one exact cold writer")
            }
            XCTAssertTrue(AgentSavedSessionTargetLoader.canHydrateOriginalColdWriter(writer))
            let successor = f.scope.makeSession(tabID: f.tab.id)
            if replace {
                f.beforePayload = { _ in
                    successor.installPersistentSessionBinding(binding)
                    f.scope.replaceSessions([f.tab.id: successor])
                }
            }
            let result = await f.load(originalColdWriter: writer)
            if replace {
                assertFailure(result, reason: .lookup(.changed), effects: .loadingClaimDisplaced)
                XCTAssertTrue(f.scope.sessions[f.tab.id] === successor)
                XCTAssertFalse(successor.hasLoadedPersistedState)
                XCTAssertTrue(successor.items.isEmpty)
            } else {
                let restored = try result.get()
                XCTAssertEqual(restored.source, .existingWriter)
                XCTAssertEqual(restored.writer.identity, writer.identity)
                XCTAssertTrue(restored.writer.session === original)
                XCTAssertEqual(original.items.map(\.text), ["Saved request", "Saved response"])
            }
        }
    }

    func testColdTargetRestoresQueuedInputBeforeItAdmitsAWake() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let tag = AgentTaggedFileAttachment(relativePath: "Draft.swift", displayName: "Draft.swift")
        let queue = [AgentQueuedDraft(text: "inspect this", tags: [tag], workflow: nil)]
        var saved = AgentSession(
            id: f.sessionID, workspaceID: f.placement.workspace.id,
            composeTabID: f.tab.id, name: "Cold target", lastRunState: "completed"
        )
        saved.pendingComposerQueueRecovery = queue
        _ = try await f.service.saveAgentSession(saved, for: f.placement.workspace)
        let result = try await f.load().get()
        let session = result.writer.session
        XCTAssertTrue(session.permitsBoundOperationAndSave)
        XCTAssertTrue(session.hasLinkedWakeDraft)
        XCTAssertEqual(session.draftText, "inspect this")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session), queue)
        _ = try await f.load().get()
        XCTAssertEqual(session.draftText, "inspect this")
        XCTAssertEqual(f.payloadReads, 1)
    }

    func testSavedHistoricalPayloadLoadsIntoCanonicalWriterWithoutWindowComposition() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        let carrier = f.placement.workspace.composeTabs
        let result = try await f.load().get()
        XCTAssertEqual(result.source, .savedPayload)
        XCTAssertTrue(result.writer.scope === f.scope)
        XCTAssertTrue(result.writer.session.permitsBoundOperationAndSave)
        XCTAssertEqual(result.writer.session.items.map(\.text), ["Saved request", "Saved response"])
        XCTAssertEqual(f.placement.workspace.composeTabs, carrier, "Historical lookup must not select or rebind the visible carrier")
        XCTAssertNil(f.scope.execution, "Loading does not install a fake execution service")
        XCTAssertNil(f.scope.linkExecution)
        XCTAssertNil(f.scope.persistence.presentation)
        XCTAssertNil(f.scope.attachments.invalidatePreviews)
        XCTAssertNil(result.writer.session.activeRunOwnership)
        let second = try await f.load().get()
        XCTAssertEqual(second.source, .existingWriter)
        XCTAssertTrue(second.writer.session === result.writer.session)
        XCTAssertEqual(f.payloadReads, 1)
    }

    func testStashedHistoricalCarrierLoadsWithoutChangingPresentation() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let visible = ComposeTabState(activeAgentSessionID: UUID())
        let stash = StashedTab(tab: f.tab)
        f.placement.workspace.composeTabs = [visible]
        f.placement.workspace.stashedTabs = [stash]
        try await f.save()

        let result = try await f.load().get()
        XCTAssertEqual(result.writer.session.tabID, stash.tab.id)
        XCTAssertEqual(result.writer.identity.sessionID, f.sessionID)
        XCTAssertEqual(f.placement.workspace.composeTabs, [visible])
        XCTAssertEqual(f.placement.workspace.stashedTabs, [stash])
    }

    func testCanonicalCarrierRevalidationRechecksAuthorizationAfterAwait() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        f.validateCanonicalTarget = { target in
            await Task.yield()
            if f.payloadReads == 1 { f.authorized = false }
            return target.carrier(in: f.placement.workspace) != nil
        }
        await assertFailure(f.load(), reason: .lookup(.changed), effects: .loadingClaimReleased)
        XCTAssertEqual(f.payloadReads, 1)
        XCTAssertTrue(f.scope.sessions.isEmpty)
    }

    func testExistingForeignScopeIsReturnedWithoutComposingOrPopulatingColdScope() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        let original = try await f.load().get()
        let cold = f.store.makeScope()
        let reused = try await f.load(into: cold).get()
        XCTAssertEqual(reused.source, .existingWriter)
        XCTAssertTrue(reused.writer.scope === original.writer.scope)
        XCTAssertTrue(cold.sessions.isEmpty)
        XCTAssertNil(cold.persistence.composition)
        XCTAssertEqual(f.payloadReads, 1)
    }

    func testConflictingAndUnreadyWritersDoNotFallBackToSavedPayload() async {
        let f = Fixture()
        defer { f.cleanUp() }
        let first = f.scope.makeSession(tabID: f.tab.id)
        first.installPersistentSessionBinding(.init(tabID: first.tabID, sessionID: f.sessionID, workspaceID: f.placement.workspace.id))
        f.scope.replaceSessions([first.tabID: first])
        await assertFailure(f.load(), reason: .commandRejected(.restorationUnavailable), effects: .none)
        let otherScope = f.store.makeScope()
        let other = otherScope.makeSession(tabID: UUID())
        XCTAssertEqual(otherScope.bindingRejection(f.sessionID, on: other), .conflictingWriter)
        // Deliberate legacy corruption after proving normal binding admission refuses it.
        other.installPersistentSessionBinding(.init(tabID: other.tabID, sessionID: f.sessionID, workspaceID: f.placement.workspace.id))
        otherScope.replaceSessions([other.tabID: other])
        await assertFailure(f.load(), reason: .lookup(.ambiguous), effects: .none)
        XCTAssertEqual(f.payloadReads, 0)
        XCTAssertTrue(f.scope.sessions[first.tabID] === first)
        otherScope.replaceSessions([:])
    }

    func testPayloadFailureReleasesOnlyItsLoadingClaimAndExplicitRetryCanRestore() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        f.beforePayload = { _ in throw CocoaError(.fileReadCorruptFile) }
        await assertFailure(f.load(), reason: .lookup(.unreadable), effects: .loadingClaimReleased)
        XCTAssertTrue(f.scope.sessions.isEmpty)
        guard case .unavailable(.absent) = f.store.resolveWriter(sessionID: f.sessionID) else { return XCTFail("Failed clean load must not strand a writer") }
        f.beforePayload = nil
        let retried = try await f.load().get()
        XCTAssertTrue(retried.writer.session.permitsBoundOperationAndSave)
    }

    func testReacquiredLoadingClaimCannotBeHydratedOrReleasedByItsOldRead() async throws {
        for failsRead in [false, true] {
            let f = Fixture()
            defer { f.cleanUp() }
            try await f.save()
            var retained: AgentTabSession?
            f.beforePayload = { _ in
                let session = try XCTUnwrap(f.scope.sessions[f.tab.id])
                let transition = session.persistentBindingTransitionToken()
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([session.tabID: session])
                XCTAssertTrue(transition.matches(session))
                retained = session
                if failsRead { throw CocoaError(.fileReadCorruptFile) }
            }
            await assertFailure(
                f.load(), reason: .lookup(failsRead ? .unreadable : .changed), effects: .loadingClaimRetained
            )
            let session = try XCTUnwrap(retained)
            XCTAssertTrue(f.scope.sessions[f.tab.id] === session)
            XCTAssertTrue(session.items.isEmpty)
            XCTAssertFalse(session.hasLoadedPersistedState)
            XCTAssertFalse(session.qualifiedRestorationReadiness.isAuthoritative)
        }
    }

    func testRevocationAndStorageMoveAfterReadCannotPublishReadiness() async throws {
        for moveStorage in [false, true] {
            let f = Fixture()
            defer { f.cleanUp() }
            try await f.save()
            f.afterPayload = {
                if moveStorage { f.placement.workspace.customStoragePath = f.root.appendingPathComponent("moved") }
                else { f.authorized = false }
            }
            await assertFailure(f.load(), reason: .lookup(.changed), effects: .loadingClaimReleased)
            XCTAssertTrue(f.scope.sessions.isEmpty)
        }
    }

    func testLocalMutationDuringPayloadReadIsRetainedWithHonestFailureEffect() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        f.afterPayload = {
            guard let session = f.scope.sessions[f.tab.id] else { return XCTFail("Loading claim missing") }
            session.setItemsSilently([.init(kind: .user, text: "New local input", sequenceIndex: 0)], reason: .persistedSessionHydration)
            session.isDirty = true
        }
        await assertFailure(f.load(), reason: .lookup(.changed), effects: .loadingClaimRetained)
        let retained = try XCTUnwrap(f.scope.sessions[f.tab.id])
        XCTAssertEqual(retained.items.map(\.text), ["New local input"])
        XCTAssertFalse(retained.permitsBoundOperationAndSave)
        XCTAssertTrue(retained.isDirty)
    }

    func testSuppressionAndOccupiedTabHaveNoLoadingSideEffects() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        f.placement.suppressed = true
        await assertFailure(f.load(), reason: .suppressed, effects: .none)
        f.placement.suppressed = false
        let draft = f.scope.makeSession(tabID: f.tab.id)
        f.scope.replaceSessions([draft.tabID: draft])
        await assertFailure(f.load(), reason: .occupiedTab, effects: .none)
        XCTAssertEqual(f.payloadReads, 0)
        XCTAssertTrue(f.scope.sessions[draft.tabID] === draft)
    }

    func testRetirementAndReplacementDuringReadCannotPublishOrEvictSuccessor() async throws {
        for replace in [false, true] {
            let f = Fixture()
            defer { f.cleanUp() }
            try await f.save()
            let successor = f.scope.makeSession(tabID: f.tab.id)
            f.afterPayload = {
                if replace { f.scope.replaceSessions([successor.tabID: successor]) }
                else { f.scope.beginRetirement() }
            }
            await assertFailure(f.load(), reason: .lookup(.changed), effects: replace ? .loadingClaimDisplaced : .loadingClaimReleased)
            if replace { XCTAssertTrue(f.scope.sessions[f.tab.id] === successor) }
            else { XCTAssertTrue(f.scope.sessions.isEmpty) }
        }
    }

    func testOldMetadataCannotOverwriteNewPayloadPlacement() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        let parent = UUID()
        f.beforePayload = { _ in
            let saved = try await f.service.loadAgentSession(id: f.sessionID, for: f.placement.workspace)
            var payload = try XCTUnwrap(saved)
            payload.organizationalParentID = parent
            _ = try await f.service.saveAgentSession(payload, for: f.placement.workspace)
        }
        let loaded = try await f.load().get()
        XCTAssertEqual(loaded.writer.session.organizationalParentID, parent)
    }

    func testMissingStorageCompositionRefusesBeforePublishingClaim() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        f.scope.persistence.composition = nil
        await assertFailure(f.load(), reason: .compositionUnavailable, effects: .none)
        XCTAssertTrue(f.scope.sessions.isEmpty)
        XCTAssertEqual(f.payloadReads, 0)
    }

    func testAttachmentStorageFollowsBoundCatalogRootWithoutPresentation() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        let configuration = try XCTUnwrap(f.scope.attachments.configuration)
        let draft = f.scope.makeSession(tabID: UUID())
        XCTAssertNotNil(configuration.location(draft), "An unbound first turn retains its canonical temporary location")
        let session = try await f.load().get().writer.session
        let captured = try XCTUnwrap(configuration.location(session))
        XCTAssertNotNil(captured.retainedRoot)
        let originalLocationIsCurrent = await configuration.locationIsCurrent(captured, session)
        XCTAssertTrue(originalLocationIsCurrent)
        f.placement.workspace.customStoragePath = f.root.appendingPathComponent("moved")
        let movedLocationIsCurrent = await configuration.locationIsCurrent(captured, session)
        XCTAssertFalse(movedLocationIsCurrent)
        f.placement.suppressed = true
        XCTAssertNil(configuration.location(session)?.retainedRoot)
    }

    func testInterruptedColdWriterIsRejectedWithoutPayloadReadAndSurfacedExplicitly() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await f.save()
        let session = f.scope.makeSession(tabID: f.tab.id)
        let binding = AgentPersistentSessionBindingIdentity(tabID: f.tab.id, sessionID: f.sessionID, workspaceID: f.placement.workspace.id)
        session.installPersistentSessionBinding(binding)
        session.recordRestorationInterrupted()
        f.scope.replaceSessions([f.tab.id: session])
        guard case let .unique(writer) = f.scope.resolveWriter(sessionID: f.sessionID) else {
            return XCTFail("Must start with one unique writer")
        }

        XCTAssertFalse(AgentSavedSessionTargetLoader.canHydrateOriginalColdWriter(writer))
        let expected = try XCTUnwrap(AgentSavedSessionTargetLoader.interruptedFailure(for: session))
        await assertFailure(f.load(originalColdWriter: writer), reason: .lookup(expected), effects: .none)
        XCTAssertEqual(f.payloadReads, 0, "interrupted cold writer must not fall back to disk reload")
        XCTAssertTrue(f.scope.sessions[f.tab.id] === session)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)
    }

    func testInterruptedColdWriterFailurePropagatesThroughOversightAndForkPreparation() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try await CanonicalSavedWorkspaceFixture.run(f.placement.workspace) { workspace in
            try await f.save()
            let manager = WindowStatesManager.shared
            manager.sessionLinkHost.beginPreparedOversightPreparation(f.sessionID)
            defer { manager.sessionLinkHost.endPreparedOversightPreparation(f.sessionID) }
            let initialWriter = try await manager.sessionLinkHost.prepareSavedOversightTarget(f.sessionID) { true }.get()
            let scope = initialWriter.scope
            let coldSession = scope.makeSession(tabID: f.tab.id)
            coldSession.installPersistentSessionBinding(.init(tabID: f.tab.id, sessionID: f.sessionID, workspaceID: workspace.id))
            coldSession.recordRestorationInterrupted()
            scope.replaceSessions([f.tab.id: coldSession])

            let expected = try XCTUnwrap(AgentSavedSessionTargetLoader.interruptedFailure(for: coldSession))
            let check = await manager.sessionLinkHost.checkSavedOversightTarget(f.sessionID)
            XCTAssertEqual(check, expected)

            let prepared = await manager.sessionLinkHost.prepareSavedOversightTarget(f.sessionID) { true }
            guard case let .failure(preparedFailure) = prepared else {
                return XCTFail("expected interrupted preparation failure, got \(prepared)")
            }
            XCTAssertEqual(preparedFailure, expected)

            let forkOutcome = await SessionAdminWindowsStructureHost.savedTargetPreparation(f.sessionID) { true }
            let refusal = SessionAdminWindowsStructureHost.preparationRefusal(forkOutcome)
            XCTAssertEqual(refusal, .refused(
                code: "target_restoration_interrupted",
                detail: expected.userFacingMessage ?? "",
                nextCall: nil
            ))
        }
    }

    private func assertFailure(
        _ result: Result<AgentSavedSessionTargetLoader.RuntimeLoad, AgentSavedSessionTargetLoader.RuntimeLoadFailure>,
        reason: AgentSavedSessionTargetLoader.RuntimeLoadFailure.Reason,
        effects: AgentSavedSessionTargetLoader.RuntimeLoadFailure.Effects,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case let .failure(failure) = result else { return XCTFail("Expected refusal", file: file, line: line) }
        XCTAssertEqual(failure.reason, reason, file: file, line: line)
        XCTAssertEqual(failure.effects, effects, file: file, line: line)
    }

    @MainActor
    private final class Placement {
        var workspace: WorkspaceModel
        var suppressed = false
        init(_ workspace: WorkspaceModel) {
            self.workspace = workspace
        }
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M93Loading-\(UUID())")
        let sessionID = UUID()
        let tab = ComposeTabState(activeAgentSessionID: UUID())
        let service = AgentSessionDataService()
        let store = AgentSessionRuntimeStore()
        let scope: AgentSessionRuntimeStore.Scope
        let placement: Placement
        let storage: AgentSessionStorageInputs
        var authorized = true
        var validateCanonicalTarget: ((AgentSavedSessionTargetLoader.Target) async -> Bool)?
        var payloadReads = 0
        var beforePayload: ((AgentSessionHydrationRequest) async throws -> Void)?
        var afterPayload: (() -> Void)?

        init() {
            var workspace = WorkspaceModel(name: "Canonical catalog", repoPaths: [], customStoragePath: root)
            workspace.composeTabs = [tab]
            workspace.stashedTabs = []
            placement = Placement(workspace)
            scope = store.makeScope()
            let placement = placement
            storage = .init(
                workspaceID: workspace.id,
                workspaceWithID: { $0 == placement.workspace.id ? placement.workspace : nil },
                displayName: { _ in "Saved target" }, isSuppressed: { placement.suppressed },
                attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
            )
            scope.persistence.composition = storage.persistenceComposition(scope: scope)
            scope.attachments.configuration = storage.attachmentConfiguration()
        }

        func save(agentKind: String? = nil, agentModel: String? = nil, name: String = "Saved target") async throws {
            _ = try await service.saveAgentSession(.init(
                id: sessionID, workspaceID: placement.workspace.id, composeTabID: tab.id, name: name,
                items: [
                    AgentChatItem(kind: .user, text: "Saved request", sequenceIndex: 0),
                    AgentChatItem(kind: .assistant, text: "Saved response", sequenceIndex: 1)
                ].map { AgentChatItemPersist(from: $0) },
                agentKind: agentKind, agentModel: agentModel, lastRunState: "completed"
            ), for: placement.workspace)
        }

        func load(
            into destination: AgentSessionRuntimeStore.Scope? = nil, originalColdWriter: AgentSessionRuntimeStore.Writer? = nil
        ) async -> Result<AgentSavedSessionTargetLoader.RuntimeLoad, AgentSavedSessionTargetLoader.RuntimeLoadFailure> {
            await AgentSavedSessionTargetLoader.loadRuntime(
                sessionID: sessionID, scope: destination ?? scope,
                catalog: .init(
                    workspaces: { [self] in [placement.workspace] }, currentWorkspace: storage.workspaceWithID,
                    currentMetadata: { _, _ in nil }, isCurrent: { [self] target in
                        target.carrier(in: placement.workspace) == target.tab
                    }, validateCanonicalTarget: validateCanonicalTarget
                ), storage: storage,
                selection: { .init(agent: $0.normalizedSelection.agent, modelRaw: $0.normalizedSelection.modelRaw, explicitReasoningEffortRaw: nil) },
                codexPolicy: { _ in .init(options: [], defaultEffort: nil, lastUsed: nil) },
                isStillAuthorized: { [self] in authorized }, originalColdWriter: originalColdWriter,
                readRecord: { [service] in try await service.metadataRecordForSessionID($0, for: $1) },
                readPayload: { [self] request in
                    payloadReads += 1
                    try await beforePayload?(request)
                    let payload = try await service.preparePersistedHydration(request)
                    afterPayload?()
                    return payload
                }
            )
        }

        func cleanUp() {
            beforePayload = nil
            afterPayload = nil
            validateCanonicalTarget = nil
            for session in scope.sessions.values {
                session.saveDebounceTask?.cancel()
                session.derivedTranscriptRefreshTask?.cancel()
            }
            scope.replaceSessions([:])
            try? FileManager.default.removeItem(at: root)
        }
    }
}

actor ControlledHostOracleTransport {
    static let longReplySuffix = String(repeating: "x", count: 8100) + "-tail-past-8000"

    struct CapturedCall {
        let id: UUID
        let model: AIModel
        let tag: String
        let fileBlocks: [String]
        let combinedXML: String
    }

    private(set) var count = 0
    private(set) var lastPromptEvidence = ""
    private(set) var reviewBlocks: [String] = []
    private(set) var lastAttachmentNames: [String] = []
    private(set) var heldCount = 0
    private(set) var abortedStreams: [String: Int] = [:]
    private(set) var capturedCalls: [CapturedCall] = []
    private(set) var cancelledCallIDs: Set<UUID> = []
    var isWaitingForSwitch: Bool {
        switchStream != nil
    }

    private var switchStream: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation?
    private var heldTags: [String] = []
    private var heldContinuations: [UUID: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]

    func registerHeldTag(_ tag: String) {
        if !heldTags.contains(tag) {
            heldTags.append(tag)
        }
    }

    func calls(matching tag: String) -> [CapturedCall] {
        capturedCalls.filter { $0.tag == tag }
    }

    func yieldPartial(_ text: String, callID: UUID) {
        heldContinuations[callID]?.yield(.init(text: text, reasoning: nil, tokens: .init()))
    }

    func complete(callID: UUID, text: String) {
        guard let continuation = heldContinuations.removeValue(forKey: callID) else { return }
        continuation.yield(.init(text: text, reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        continuation.finish()
    }

    func fail(callID: UUID, error: Error) {
        guard let continuation = heldContinuations.removeValue(forKey: callID) else { return }
        continuation.finish(throwing: error)
    }

    func finishAllHeld() {
        let pending = heldContinuations
        heldContinuations.removeAll()
        for continuation in pending.values {
            continuation.finish()
        }
    }

    func send(_ prompt: AIMessage, model: AIModel) -> (id: UUID, stream: AsyncThrowingStream<ChatStreamOutput, Error>) {
        count += 1
        lastPromptEvidence = prompt.combinedXML
        lastAttachmentNames = prompt.attachments.map(\.fileName)
        let callID = UUID()
        let (stream, output) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let lastContent = prompt.conversationMessages.last?.content ?? ""
        let instruction = lastContent.split(separator: "\n").dropFirst().first.map(String.init)
        if instruction == "Review the captured parent selection" { reviewBlocks = prompt.fileBlocks }
        if let matchedTag = heldTags.first(where: { lastContent.contains($0) }) {
            capturedCalls.append(.init(
                id: callID,
                model: model,
                tag: matchedTag,
                fileBlocks: prompt.fileBlocks,
                combinedXML: prompt.combinedXML
            ))
            heldContinuations[callID] = output
            output.onTermination = { [weak self] termination in
                if case .cancelled = termination {
                    Task { await self?.recordHeldCancellation(callID: callID, tag: matchedTag) }
                }
            }
            return (callID, stream)
        }
        output.onTermination = { [weak self] termination in
            if case .cancelled = termination, let instruction {
                Task { await self?.recordCancellation(instruction) }
            }
        }
        if prompt.conversationMessages.last?.content.contains("Hold the Context Builder review") == true {
            switchStream = output
            return (UUID(), stream)
        }
        if model == .gpt54Mini, let prompt = prompt.conversationMessages.last?.content {
            if prompt.contains("failed primary fixture") {
                output.finish(throwing: ChatToolError.internalError("failed primary fixture"))
                return (UUID(), stream)
            }
            if prompt.contains("cancelled primary fixture") {
                output.finish(throwing: CancellationError())
                return (UUID(), stream)
            }
        }
        switch instruction {
        case "Explicit incomplete":
            output.yield(.init(text: "unfinished answer", reasoning: nil, tokens: .init(), terminalOutcome: .incomplete(reason: "fixture length limit")))
            output.finish()
        case "Markerless exhaustion":
            output.yield(.init(text: "unfinished answer", reasoning: nil, tokens: .init()))
            output.finish()
        case "Completed title only":
            output.yield(.init(text: "  <chatName=Metadata>  ", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            output.finish()
        case "Independently investigate the finding":
            let synthesis = prompt.fileBlocks.joined().contains("savedHostNeedle") ? "Witness.swift defines savedHostNeedle." : "Missing witness."
            output.yield(.init(text: synthesis, reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            output.finish()
        case "Critique the proposed plan":
            output.yield(.init(text: "Keep both Oracle recommendations and verify the edited witness.", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            output.finish()
        case "Hold Oracle": heldCount += 1
        case "Hold Oracle across workspace switch": switchStream = output
        default:
            let reply = "Controlled Oracle reply from " + model.rawValue
            output.yield(.init(text: reply + (prompt.conversationMessages.count > 1 ? Self.longReplySuffix : ""), reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            output.finish()
        }
        return (UUID(), stream)
    }

    private func recordCancellation(_ instruction: String) {
        abortedStreams[instruction, default: 0] += 1
    }

    private func recordHeldCancellation(callID: UUID, tag: String) {
        cancelledCallIDs.insert(callID)
        heldContinuations.removeValue(forKey: callID)
        abortedStreams[tag, default: 0] += 1
    }

    func finishSwitch() {
        switchStream?.yield(.init(text: "Workspace A", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        switchStream?.finish()
        switchStream = nil
    }
}
