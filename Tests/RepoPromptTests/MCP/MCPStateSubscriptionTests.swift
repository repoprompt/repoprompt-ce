import Combine
import Darwin
import Foundation
import MCP
import Observation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSupport
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

private actor RouteInvocationGate {
    private var entered = false
    private var released = false
    private var entries: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var validationCalls = 0

    func recordValidation() -> Bool {
        validationCalls += 1
        return true
    }

    func enter() async {
        entered = true
        let pending = entries
        entries.removeAll()
        pending.forEach { $0.resume() }
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }

    func didEnter() -> Bool {
        entered
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entries.append($0) } }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor RouteHistoryScanner: HistorySessionScanning {
    enum Failure: Error { case scan }
    private(set) var scans = 0
    private var fails = false
    private var gate: RouteInvocationGate?

    func setFailure(_ value: Bool) {
        fails = value
    }

    func block(on gate: RouteInvocationGate) {
        fails = false
        self.gate = gate
    }

    func scanAllWorkspaces() async throws -> [HistoryWorkspaceScanResult] {
        scans += 1
        if fails { throw Failure.scan }
        await gate?.enter()
        try Task.checkCancellation()
        return []
    }

    func scanAllWorkspacesRefreshing() async throws -> [HistoryWorkspaceScanResult] {
        try await scanAllWorkspaces()
    }

    nonisolated func sessionsMatchingFilters(
        _: [HistoryWorkspaceScanResult], workspace _: String?, agentKind _: String?, model _: String?,
        filePath _: String?, from _: Date?, to _: Date?
    ) -> [HistoryFilteredSessionRecord] {
        []
    }

    func loadTranscriptForSearch(sessionID _: UUID, workspaceDir _: URL) async throws -> AgentTranscript {
        throw Failure.scan
    }

    func transcriptDerivedFieldsAreStale(for _: AgentSessionMetadataRecord, sessionID _: UUID, workspaceDir _: URL) async -> Bool {
        false
    }
}

/// Regression coverage for per-subscriber MCP state streams.
///
/// `MCPService` previously exposed one shared `AsyncStream` (`stateStream`) to
/// every window's `MCPServerViewModel`. `AsyncStream` distributes each yield to
/// a single waiting iterator, so windows could steal each other's snapshots —
/// including pending-approval updates — and a closed window's iterator kept its
/// view model (and everything it holds) alive forever.
///
/// These tests pin the replacement contract: every live subscriber receives
/// every snapshot, a late subscriber is seeded with the current state,
/// `unsubscribeFromStateUpdates` finishes only that subscriber's stream, and a
/// view model can be deallocated once observation stops.
final class MCPStateSubscriptionTests: XCTestCase {
    @MainActor
    func testCanonicalReceiptsKeepTheirOwnContextsOnSharedPhysicalRoute() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        let route = MCPHostRouteResources(identity: .legacyWindow(42), coordinator: nil, runtime: runtime)
        addTeardownBlock { await route.close() }

        let runID = UUID()
        let manager = ServerNetworkManager.shared
        func registration(workspaceID: UUID) async throws -> MCPRunRoutingCleanupReceipt {
            let snapshot = MCPTabContextSnapshot(
                tabID: UUID(), windowID: route.identity.routeID, workspaceID: workspaceID,
                promptText: "", selection: .init(), selectedMetaPromptIDs: [], tabName: "Epoch",
                runID: runID, explicitlyBound: true
            )
            let issued = await manager.installClientConnectionPolicy(
                for: "epoch-\(workspaceID)", windowID: route.identity.routeID, restrictedTools: [],
                tabID: snapshot.tabID, runID: runID, purpose: .agentModeRun, routingOwner: route,
                originatingContextSource: { _, _ in
                    { .init(snapshot: snapshot, isCurrent: { true }, validateCarrier: { true }) }
                }
            )
            let receipt = try XCTUnwrap(issued)
            addTeardownBlock { await manager.cleanupRunRoutingState(ownedBy: receipt) }
            return receipt
        }

        let workspaceA = UUID()
        let workspaceB = UUID()
        let predecessor = try await registration(workspaceID: workspaceA)
        let connectionA = UUID()
        let admittedA = await route.installPendingPolicy(predecessor, connectionID: connectionA, clientName: nil, tabID: nil)
        let successor = try await registration(workspaceID: workspaceB)
        XCTAssertNotEqual(predecessor.policyID, successor.policyID)
        let connectionB = UUID()
        let admittedB = await route.installPendingPolicy(successor, connectionID: connectionB, clientName: nil, tabID: nil)
        XCTAssertEqual(admittedA?.workspaceID, workspaceA)
        XCTAssertEqual(admittedB?.workspaceID, workspaceB)

        let predecessorToken = try XCTUnwrap(admittedA?.token)
        let staleRollback = route.rollbackPendingPolicy(predecessor, token: predecessorToken, clientName: nil)
        guard case .supersededByOtherConnection? = staleRollback else {
            return XCTFail("Stale predecessor must not roll back the successor")
        }
        await manager.cleanupRunRoutingState(ownedBy: predecessor)
        await manager.cleanupRunRoutingState(ownedBy: predecessor)
        let survivingPolicies = await manager.debugPendingPolicySnapshot(for: "epoch-\(workspaceB)")
        XCTAssertEqual(survivingPolicies.map(\.runID), [runID])
        XCTAssertNil(route.runRouteBindings.tabContextByConnectionID[connectionA])
        XCTAssertEqual(route.runRouteBindings.tabContextByConnectionID[connectionB]?.workspaceID, workspaceB)
        XCTAssertEqual(route.runRouteBindings.connectionIDByRunID[runID], connectionB)
        XCTAssertFalse(route.isClosing)

        let successorToken = try XCTUnwrap(admittedB?.token)
        let rollback = route.rollbackPendingPolicy(successor, token: successorToken, clientName: nil)
        if case .restored? = rollback {} else {
            XCTFail("The originating canonical adapter must roll back the installation")
        }
        XCTAssertNil(route.runRouteBindings.tabContextByConnectionID[connectionB])
        await route.consumeCleanup(successor)
    }

    @MainActor
    func testOriginatingContextRefusalDoesNotConsultRouteDefault() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil, runtime: runtime)
        addTeardownBlock { await route.close() }
        route.installProviderContextSource { _, _ in
            XCTFail("An explicit originating source must never fall back to the route default")
            return nil
        }
        let admission = route.admitProviderContext(runID: UUID(), tabID: nil, originatingContextSource: { _, _ in nil })
        guard case .refused = admission else { return XCTFail("An unavailable originating context must fail closed") }
    }

    @MainActor
    func testHostDrainReleasesOnlyItsExecutionLease() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        let owner = MCPHostRouteResources.LeaseOwner(
            identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
        )
        let predecessor = try XCTUnwrap(owner.acquire(.execution))
        let successor = try XCTUnwrap(owner.acquire(.execution))
        func makeHost(_ lease: MCPHostRouteResources.LeaseOwner.Lease) -> AgentSessionRuntimeHost {
            AgentSessionRuntimeHost(
                route: owner.route, executionRouteLease: lease,
                workspacePath: { _ in nil }, runtimeWorkspacePaths: { _ in throw AgentHostWorkspaceResources.Failure.authorityUnavailable },
                connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
                modelRouterSettingsStore: .shared, catalogDiagnosticsSink: AppAgentSessionLinkCatalogEventSink(),
                perfRecorder: AppAgentModePerfRecorder()
            )
        }
        let hostA = makeHost(predecessor)
        let hostB = makeHost(successor)
        XCTAssertNil(predecessor.transferToExecutionHost(on: owner.route))
        await owner.requestTerminalDisposal()
        await predecessor.release()
        await successor.release()
        XCTAssertFalse(owner.route.isClosing, "The acquiring callers no longer have release authority")

        for (host, closesRoute) in [(hostA, false), (hostB, true)] {
            let drain = host.beginRetirement(adapters: .init(
                managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                captureProvider: { _ in throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            ))
            drain.attemptRecovery()
            let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(outcome, .released)
            XCTAssertEqual(owner.route.isClosing, closesRoute)
        }
    }

    @MainActor
    func testPhysicalRouteDisposalWaitsForSuccessorEpochExecutionLease() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        let owner = MCPHostRouteResources.LeaseOwner(
            identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
        )
        let route = owner.route
        let presentation = try XCTUnwrap(owner.acquire(.presentation))
        let predecessor = try XCTUnwrap(owner.acquire(.execution))
        let registered = await route.ensureRegistered(workspaceID: nil, contextID: nil, revision: 0)
        let descriptor = try XCTUnwrap(registered)
        let successor = try XCTUnwrap(owner.acquire(.execution))

        await predecessor.release()
        XCTAssertFalse(route.isClosing)
        await owner.requestTerminalDisposal()
        XCTAssertNil(owner.acquire(.presentation))
        XCTAssertNil(owner.acquire(.execution))
        await presentation.release()
        await predecessor.release()
        XCTAssertFalse(route.isClosing)
        let retained = await runtime.routingCoordinator.snapshot()
        XCTAssertTrue(retained.windows.contains { $0.windowID == descriptor.windowID && $0.generation == descriptor.generation })

        await successor.release()
        XCTAssertTrue(route.isClosing)
        XCTAssertNil(route.descriptor)
        await owner.requestTerminalDisposal()
        let closed = await runtime.routingCoordinator.snapshot()
        XCTAssertFalse(closed.windows.contains { $0.windowID == descriptor.windowID })
    }

    @MainActor
    func testWithdrawnWindowCallCannotReleaseATabBindingDuringRoutePreparation() async throws {
        let server = makeServerViewModel(service: makeService(), validation: { _, _, _ in true })
        let route = server.routeResources
        let connectionID = UUID()
        let tabID = UUID()
        let windowID = route.identity.routeID
        let bindings = route.runRouteBindings
        bindings.tabContextByConnectionID[connectionID] = MCPTabContextSnapshot(
            tabID: tabID, windowID: windowID, workspaceID: UUID(), promptText: "",
            selection: .init(), selectedMetaPromptIDs: [], tabName: "Pending", runID: nil, explicitlyBound: false
        )
        let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: windowID)
        let name = MCPWindowToolName.setStatus
        let invocation = ToolInvocationContext.trustedLocal(toolName: name, metadata: metadata)
        let admission = MCPToolEffectAdmission(ledger: .init(), connectionID: connectionID)
        defer { admission.operationDidSettle() }
        try admission.enterHost()
        admission.deferToClaim()
        XCTAssertTrue(admission.expireIfUnclaimed())
        do {
            try await MCPToolEffectAdmission.$current.withValue(admission) {
                try await server.runTool(route: route, name, freshnessPolicy: .none, invocationContext: invocation) {
                    XCTFail("A withdrawn call must not reach the provider")
                }
            }
            XCTFail("A withdrawn call must be rejected")
        } catch {
            XCTAssertTrue(MCPToolExecutionCancelledError.matches(error), "\(error)")
        }
        XCTAssertEqual(bindings.tabContextByConnectionID[connectionID]?.tabID, tabID)
        // Exercise the same binding outside the withdrawn call to prove normal resolution releases it.
        _ = try? server.resolveTabContextSnapshot(route: route, from: metadata, toolName: name)
        XCTAssertNil(bindings.tabContextByConnectionID[connectionID])
    }

    @MainActor
    func testModelEndpointRefusesWriterReacquisitionOnTheSameBinding() async throws {
        let server = makeServerViewModel(service: makeService())
        let manager = try XCTUnwrap(server.workspaceManager)
        await manager.awaitInitialized()
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let sessionID = UUID()
        var tab = ComposeTabState()
        tab.activeAgentSessionID = sessionID
        let workspace = WorkspaceModel(
            name: "Model route selection", repoPaths: [], ephemeralFlag: true, composeTabs: [tab]
        )
        manager.workspaces = [workspace]
        let workspaceID = workspace.id
        let tabID = tab.id
        let runID = UUID()
        let connectionID = UUID()
        let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
        let routeID = route.identity.routeID
        let session = AgentTabSession(tabID: tabID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        scope.replaceSessions([tabID: session])
        let original = try scope.admit(session: session)
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: routeID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID,
            persistentBindingGeneration: original.writer.binding.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
        route.installModelEndpointResolver { [weak scope] requestedTabID in
            guard requestedTabID == tabID, let scope, let session = scope.sessions[tabID],
                  let command = try? scope.admit(session: session) else { return nil }
            return .init(endpoint: endpoint, writer: command.identity)
        }

        let receipt = MCPRunRoutingCleanupReceipt(
            managerIdentity: ObjectIdentifier(store), policyID: UUID(), runID: runID, routeID: routeID,
            routingAuthorityGeneration: 1, routingWaitGeneration: nil, routeOwner: route
        )
        _ = try XCTUnwrap(route.runRouteBindings.beginPendingPolicy(
            connectionID: connectionID, runID: runID, windowID: routeID, cleanupReceipt: receipt
        ))
        var context = MCPTabContextSnapshot(
            tabID: tabID, windowID: routeID, workspaceID: workspaceID, promptText: "",
            selection: .init(), selectedMetaPromptIDs: [], tabName: "Original",
            runID: runID, activeAgentSessionID: sessionID, explicitlyBound: false
        )
        context.routeOwnerIdentity = ObjectIdentifier(route)
        route.runRouteBindings.tabContextByConnectionID[connectionID] = context
        route.publishBinding(connectionID: connectionID, context: context, cleanupReceipt: receipt)
        XCTAssertEqual(route.modelObserverEndpoint(
            registration: receipt, connectionID: connectionID, workspaceID: workspaceID, tabID: tabID
        ), endpoint)
        XCTAssertNil(route.modelObserverEndpoint(
            registration: receipt, connectionID: connectionID, workspaceID: UUID(), tabID: tabID
        ))

        // A request snapshot can predate writer capture. Read the binding's current proof on writeback.
        var mutation = context
        mutation.selection = StoredSelection(selectedPaths: ["/workspace/Selection.swift"])
        let verification = await server.persistResolvedTabContextSnapshot(
            route: route,
            .init(snapshot: mutation, source: .runInstall),
            metadata: .init(connectionID: connectionID, clientName: nil, windowID: routeID),
            mutated: true
        )
        XCTAssertEqual(verification?.canonicalSelection, mutation.selection)
        let refreshed = try XCTUnwrap(route.runRouteBindings.tabContextByConnectionID[connectionID])
        XCTAssertEqual(refreshed.selection, mutation.selection)
        XCTAssertEqual(refreshed.routeOwnerIdentity, ObjectIdentifier(route))
        XCTAssertEqual(route.modelObserverEndpoint(
            registration: receipt, connectionID: connectionID, workspaceID: workspaceID, tabID: tabID
        ), endpoint)

        scope.replaceSessions([:])
        scope.replaceSessions([tabID: session])
        let reacquired = try scope.admit(session: session)
        XCTAssertNotEqual(reacquired.identity, original.identity)
        XCTAssertEqual(session.bindingTransitionGeneration, endpoint.bindingTransitionGeneration)
        route.publishBinding(connectionID: connectionID, context: context, cleanupReceipt: receipt)
        XCTAssertNil(route.modelObserverEndpoint(
            registration: receipt, connectionID: connectionID, workspaceID: workspaceID, tabID: tabID
        ))
    }

    private func makeService() -> MCPService {
        MCPService(
            hostBootstrapOperation: {},
            controllerStartOperation: {},
            controllerFullShutdownOperation: {}
        )
    }

    private func collectAll(_ stream: AsyncStream<MCPService.Snapshot>) async -> [MCPService.Snapshot] {
        var items: [MCPService.Snapshot] = []
        for await snapshot in stream {
            items.append(snapshot)
        }
        return items
    }

    /// Polls a condition with a bounded timeout. Used where state delivery
    /// crosses actors (subscribe/apply hops are asynchronous).
    @MainActor
    private func waitUntil(
        _ condition: @MainActor () async -> Bool,
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let satisfied = await condition()
        XCTAssertTrue(satisfied, "Timed out waiting for condition", file: file, line: line)
    }

    /// Two subscribers must each receive every snapshot. On the shared-stream
    /// implementation each yield reached exactly one iterator, so at least one
    /// subscriber would miss updates.
    func testEverySubscriberReceivesEverySnapshot() async {
        let service = makeService()
        let (idA, streamA) = await service.subscribeToStateUpdates()
        let (idB, streamB) = await service.subscribeToStateUpdates()

        await service.join(windowID: 1)
        await service.leave(windowID: 1)
        await service.refreshState()

        await service.unsubscribeFromStateUpdates(id: idA)
        await service.unsubscribeFromStateUpdates(id: idB)

        let snapshotsA = await collectAll(streamA)
        let snapshotsB = await collectAll(streamB)

        // 1 seed snapshot at subscribe + 3 broadcast yields.
        XCTAssertEqual(snapshotsA.count, 4)
        XCTAssertEqual(snapshotsB.count, 4)
        XCTAssertEqual(snapshotsA, snapshotsB)
    }

    /// A subscriber that joins after state changed must observe the current
    /// snapshot first rather than missing it.
    func testLateSubscriberReceivesCurrentSnapshot() async {
        let service = makeService()
        await service.setPendingApprovalForTesting("early-client")

        let (id, stream) = await service.subscribeToStateUpdates()
        await service.unsubscribeFromStateUpdates(id: id)

        let snapshots = await collectAll(stream)
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?.pendingClientID, "early-client")
    }

    /// Unsubscribing must finish only that subscriber's stream and stop its
    /// deliveries; other subscribers keep receiving updates.
    func testUnsubscribeFinishesOnlyThatStream() async {
        let service = makeService()
        let (idA, streamA) = await service.subscribeToStateUpdates()
        let (idB, streamB) = await service.subscribeToStateUpdates()
        let initialCount = await service.stateSubscriberCountForTesting()
        XCTAssertEqual(initialCount, 2)

        await service.unsubscribeFromStateUpdates(id: idA)
        let remainingCount = await service.stateSubscriberCountForTesting()
        XCTAssertEqual(remainingCount, 1)

        await service.setPendingApprovalForTesting("client-1")
        await service.unsubscribeFromStateUpdates(id: idB)

        let snapshotsA = await collectAll(streamA)
        let snapshotsB = await collectAll(streamB)

        // A only saw the seed snapshot; B saw the seed + the approval update.
        XCTAssertEqual(snapshotsA.count, 1)
        XCTAssertNil(snapshotsA.last?.pendingClientID)
        XCTAssertEqual(snapshotsB.count, 2)
        XCTAssertEqual(snapshotsB.last?.pendingClientID, "client-1")
        let finalCount = await service.stateSubscriberCountForTesting()
        XCTAssertEqual(finalCount, 0)
    }

    /// A pending-approval snapshot must reach every live window's stream, not
    /// whichever iterator happened to be parked on a shared stream.
    func testPendingApprovalBroadcastsToAllSubscribers() async {
        let service = makeService()
        var streams: [AsyncStream<MCPService.Snapshot>] = []
        var ids: [UUID] = []
        for _ in 0 ..< 3 {
            let (id, stream) = await service.subscribeToStateUpdates()
            ids.append(id)
            streams.append(stream)
        }

        await service.setPendingApprovalForTesting("client-xyz")
        for id in ids {
            await service.unsubscribeFromStateUpdates(id: id)
        }

        for stream in streams {
            let snapshots = await collectAll(stream)
            XCTAssertEqual(snapshots.last?.pendingClientID, "client-xyz")
        }
    }

    @MainActor
    private func makeServerViewModel(service: MCPService, validation: MCPToolInvocationValidator? = nil) -> MCPServerViewModel {
        let store = WorkspaceFileContextStore()
        let fileManager = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let aiQueriesService = AIQueriesService(keyManager: keyManager)
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let settingsManager = WindowSettingsManager(windowID: -1)
        let prompt = PromptViewModel(
            fileManager: fileManager,
            aiQueriesService: aiQueriesService,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: settingsManager
        )
        let workspaceManager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let oracle = OracleViewModel(
            aiQueriesService: aiQueriesService,
            promptViewModel: prompt,
            workspaceManager: workspaceManager,
            chatData: ChatDataService()
        )
        return MCPServerViewModel(
            service: service,
            promptVM: prompt,
            oracleVM: oracle,
            workspaceManager: workspaceManager,
            windowID: -1,
            workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("workspace search is not used by these tests")
            },
            ensureGitDataRootLoaded: { _, _ in
                throw MCPError.internalError("git-data loading is not used by these tests")
            },
            validateInvocation: validation ?? { context, routeID, owner in
                await ServerNetworkManager.shared.validateToolInvocationContext(
                    context, expectedWindowID: routeID, expectedServerViewModelIdentity: owner
                )
            }
        )
    }

    @MainActor
    private func makeHistoryRouteRuntime() async throws -> MCPDomainRuntime {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("route-binding-\(UUID())")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: UUID().uuidString, storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        return runtime
    }

    @MainActor
    private struct TreeRouteFixture {
        let route: MCPHostRouteResources
        let tree: MCPDomainResolvedTool
        let connectionID: UUID
        let workspace: WorkspaceModel
        let documentURL: URL
        let files: WorkspaceFileContextStore
        let root: WorkspaceRootRecord
        let lease: AgentHostWorkspaceResources.Lease
    }

    @MainActor
    private func registeredTreeAfterServerRelease(
        runtime: MCPDomainRuntime, worktree: Bool = false, gate: RouteInvocationGate? = nil,
        identity: MCPHostRouteIdentity? = nil, validation: MCPToolInvocationValidator? = nil
    ) async throws -> TreeRouteFixture {
        // Test repositories stay inside this admitted checkout, never in a /tmp worktree.
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let git = try ReviewGitRepositoryFixture(name: "RouteTree", parentDirectory: repoRoot.appendingPathComponent(".build/validation-artifacts/m9-tree"))
        let directory = git.sandbox
        let base = try git.makeRepository(named: "logical", files: ["BaseOnly.swift": "base", "Sources/Selected.swift": "selected"])
        let physical = directory.appendingPathComponent("bound")
        var worktreeIdentity: GitWorktreeIdentitySnapshot?
        if worktree {
            try git.runGit(["worktree", "add", "--detach", physical.path, "HEAD"], at: base)
            try FileManager.default.removeItem(at: physical.appendingPathComponent("BaseOnly.swift"))
            try git.write("bound", to: "BoundOnly.swift", at: physical)
            try git.write("selected bound", to: "Sources/Selected.swift", at: physical)
            worktreeIdentity = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: physical))
            XCTAssertFalse(try XCTUnwrap(worktreeIdentity).isMain)
        }
        let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let root = try await files.loadRoot(path: base.path)
        var workspace = WorkspaceModel(name: "Canonical tree", repoPaths: [base.path])
        var tab = ComposeTabState()
        tab.selection = StoredSelection(selectedPaths: [base.appendingPathComponent("Sources/Selected.swift").path])
        tab.activeAgentSessionID = worktree ? UUID() : nil
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id
        let route = MCPHostRouteResources(identity: identity ?? MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime)
        let documentURL = runtime.configuration.workspaceStorageDirectory.appendingPathComponent("tree-\(workspace.id).json")
        _ = try await DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: route.identity.routeID).create(workspace, fileURL: documentURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: documentURL.path), "Use actual canonical persistence")
        let context = DomainContextIdentity(workspaceID: workspace.id, contextID: tab.id)
        let lease = try await AgentHostWorkspaceResources(files: files, contexts: runtime.contextStore).acquire(context: context, rootIDs: [root.id])
        addTeardownBlock {
            await route.close()
            await lease.release()
            await files.unloadRoot(id: root.id)
            git.cleanup()
        }
        let bindings: [AgentSessionWorktreeBinding] = worktreeIdentity.map { identity in [.init(
            id: "tree-binding", repositoryID: identity.repository.repositoryID, repoKey: identity.repository.repoKey,
            logicalRootPath: base.path, logicalRootName: base.lastPathComponent,
            worktreeID: identity.worktreeID, worktreeRootPath: physical.path,
            commonGitDir: identity.repository.commonGitDir, isMainWorktree: identity.isMain, source: "test"
        )] } ?? []
        let suiteName = "RouteTree.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: directory.appendingPathComponent("settings.json")))
        var resources = MCPFileReadResources(workspace: lease, settings: settings)
        if let gate { resources.beforeReplyValidationForTesting = { await gate.enter() } }
        var server: MCPServerViewModel? = makeServerViewModel(service: makeService(), validation: validation)
        let released = { @MainActor [weak server, weak prompt = server?.promptVM, weak manager = server?.workspaceManager] in
            server == nil && prompt == nil && manager == nil
        }
        let lifetimeStatus = { @MainActor [weak server, weak prompt = server?.promptVM, weak manager = server?.workspaceManager] in
            "released server=\(server == nil), prompt=\(prompt == nil), workspace=\(manager == nil)"
        }
        let catalog = try XCTUnwrap(server).makeToolCatalog(route: route, fileReads: resources)
        let physicalNames = try Set(XCTUnwrap(server).makeToolCatalog(route: server!.routeResources).materializeTools().map(\.name))
        _ = await route.ensureRegistered(workspaceID: workspace.id, contextID: tab.id, revision: 0)
        let connectionID = UUID()
        var snapshot = MCPTabContextSnapshot(tabID: tab.id, windowID: route.identity.routeID, workspaceID: workspace.id, promptText: "", selection: .init(), selectedMetaPromptIDs: [], tabName: "Original", runID: nil, activeAgentSessionID: tab.activeAgentSessionID, worktreeBindings: bindings, explicitlyBound: true)
        snapshot.routeOwnerIdentity = ObjectIdentifier(route)
        route.runRouteBindings.tabContextByConnectionID[connectionID] = snapshot
        route.publishBinding(connectionID: connectionID, context: snapshot)
        await route.settleRoutingPublications()
        server?.stopServiceObservation()
        server?.promptVM.cancelInitialModelRefreshForWindowClose()
        server?.promptVM.gitViewModel.prepareForWindowClose()
        server?.workspaceManager?.prepareForWindowClose()
        await server?.workspaceManager?.awaitPostSwitchGitDataLoadShutdown()
        await server?.promptVM.awaitInitialModelRefreshCompletion()
        await server?.workspaceManager?.awaitRootReconciliationShutdown()
        await server?.workspaceManager?.awaitOwnSavesForWindowClose()
        await server?.promptVM.stopTokenCountUpdateTimer()
        server = nil
        await waitUntil { released() }
        XCTAssertTrue(released(), "The complete catalog must retain no server, prompt or workspace VM: \(lifetimeStatus())")
        // First materialization and authoritative registration happen only after all three VMs
        // are gone. No pre-deallocation tool cache may conceal a physical dependency.
        XCTAssertEqual(try Set(catalog.materializeTools().map(\.name)), physicalNames)
        _ = try await route.registerCatalog(catalog)
        let resolved = await runtime.toolRegistry.resolve(toolName: "get_file_tree", scope: .window(id: route.identity.routeID))
        return try TreeRouteFixture(route: route, tree: XCTUnwrap(resolved), connectionID: connectionID, workspace: workspace, documentURL: documentURL, files: files, root: root, lease: lease)
    }

    @MainActor
    private func invokeTree(_ fixture: TreeRouteFixture, args: [String: Value]) async throws -> Value {
        let invocation = ToolInvocationContext.trustedLocal(toolName: "get_file_tree", metadata: .init(connectionID: fixture.connectionID, clientName: nil, windowID: fixture.route.identity.routeID))
        return try await MCPInvocationContextBridge.withInvocation(invocation) { try await fixture.tree.binding(args) }
    }

    @MainActor
    func testRegisteredFileTreeUsesCanonicalSelectionAndPhysicalBoundRootsWithoutVMs() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let count = WindowState.windowCounter
            for worktree in [false, true] {
                let fixture = try await registeredTreeAfterServerRelease(runtime: runtime, worktree: worktree)
                let full = try await invokeTree(fixture, args: ["mode": .string("full")])
                let tree = try XCTUnwrap(full.objectValue?["tree"]?.stringValue)
                XCTAssertTrue(tree.contains(worktree ? "BoundOnly.swift" : "BaseOnly.swift"), tree)
                XCTAssertFalse(tree.contains(worktree ? "BaseOnly.swift" : "BoundOnly.swift"), tree)
                let selected = try await invokeTree(fixture, args: ["mode": .string("selected")])
                let selection = try XCTUnwrap(selected.objectValue?["tree"]?.stringValue)
                XCTAssertTrue(selection.contains("Selected.swift"), selection)
                XCTAssertFalse(selection.contains("Only.swift"), "Selection comes from canonical context bytes, not the intentionally empty route snapshot")
                for args: [String: Value] in [["type": .string("roots")], ["mode": .string("folders")], ["mode": .string("auto"), "path": .string("Sources"), "max_depth": .int(1)]] {
                    let value = try await invokeTree(fixture, args: args)
                    XCTAssertNil(value.objectValue?["error_code"], String(describing: value))
                }
                do {
                    _ = try await invokeTree(fixture, args: ["mode": .string("invalid")])
                    XCTFail("Preserve invalid-mode diagnostics")
                } catch let error as MCPError { XCTAssertEqual(error, .invalidParams("invalid mode: invalid")) }
                for name in ["read_file", "file_search", "file_actions", "apply_edits", "prompt"] {
                    let resolved = await runtime.toolRegistry.resolve(toolName: name, scope: .window(id: fixture.route.identity.routeID))
                    let tool = try XCTUnwrap(resolved)
                    let request = ToolInvocationContext.trustedLocal(toolName: name, metadata: .init(connectionID: fixture.connectionID, clientName: nil, windowID: fixture.route.identity.routeID))
                    do {
                        _ = try await MCPInvocationContextBridge.withInvocation(request) { try await tool.binding([:]) }
                        XCTFail("Unmigrated \(name) must not enter physical-window execution")
                    } catch let error as MCPError { XCTAssertEqual(error, .invalidRequest("Tool \(name) is not supported by the independent Agent session route"))
                    } catch DomainMutationPolicyError.principalMissing {
                        XCTAssertTrue(["file_actions", "apply_edits"].contains(name), "Protected mutation admission remains in front of physical dispatch")
                    }
                }
                XCTAssertEqual(fixture.route.toolExecutionRuntime.activeExecutionCount, 0)
            }
            XCTAssertEqual(WindowState.windowCounter, count)
        }
    }

    @MainActor
    func testRegisteredCodeStructureReadsExactCanonicalSelectionAndBoundWorktreeWithoutVMs() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let fixture = try await registeredTreeAfterServerRelease(runtime: runtime, worktree: true)
            let name = MCPWindowToolName.getCodeStructure
            let registered = await runtime.toolRegistry.resolve(toolName: name, scope: .window(id: fixture.route.identity.routeID))
            let tool = try XCTUnwrap(registered)
            let metadata = MCPRequestMetadata(connectionID: fixture.connectionID, clientName: nil, windowID: fixture.route.identity.routeID)
            func invoke(paths: [String]? = nil) async throws -> Value {
                var arguments: [String: Value] = ["signatures": .bool(false)]
                if let paths { arguments["paths"] = .array(paths.map(Value.string)) }
                let request = ToolInvocationContext.trustedLocal(toolName: name, metadata: metadata)
                let input = arguments
                return try await MCPInvocationContextBridge.withInvocation(request) { try await tool.binding(input) }
            }
            func seedPaths(_ value: Value) -> [String] {
                (value.objectValue?["roots"]?.arrayValue ?? []).flatMap { root in
                    (root.objectValue?["seeds"]?.arrayValue ?? []).compactMap { $0.objectValue?["path"]?.stringValue }
                }
            }

            let selected = try await invoke()
            XCTAssertEqual(seedPaths(selected), ["\(fixture.root.name)/Sources/Selected.swift"], String(describing: selected))
            let explicit = try await invoke(paths: [fixture.root.fullPath + "/BoundOnly.swift"])
            XCTAssertEqual(seedPaths(explicit), ["\(fixture.root.name)/BoundOnly.swift"], String(describing: explicit))
            let missing = try await invoke(paths: [fixture.root.fullPath + "/BaseOnly.swift"])
            XCTAssertTrue(seedPaths(missing).isEmpty)
            XCTAssertEqual(missing.objectValue?["issues"]?.arrayValue?.first?.objectValue?["code"]?.stringValue, "path_not_found")
            XCTAssertEqual(fixture.route.toolExecutionRuntime.activeExecutionCount, 0)
        }
    }

    @MainActor
    func testRegisteredFileReadsKeepTwoConnectionsScopedToTheirOwnTabs() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let fixture = try await registeredTreeAfterServerRelease(runtime: runtime)
            var workspace = fixture.workspace
            var secondTab = ComposeTabState()
            secondTab.selection = StoredSelection(selectedPaths: [fixture.root.fullPath + "/BaseOnly.swift"])
            workspace.composeTabs.append(secondTab)
            let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(workspace), fileURL: fixture.documentURL)
            _ = await runtime.workspaceStore.registerReadDocument(document)

            let route = fixture.route
            let secondConnectionID = UUID()
            var second = MCPTabContextSnapshot(
                tabID: secondTab.id, windowID: route.identity.routeID, workspaceID: workspace.id,
                promptText: "", selection: .init(), selectedMetaPromptIDs: [], tabName: "Second", runID: nil, explicitlyBound: true
            )
            second.routeOwnerIdentity = ObjectIdentifier(route)
            route.runRouteBindings.tabContextByConnectionID[secondConnectionID] = second
            route.publishBinding(connectionID: secondConnectionID, context: second)
            await route.settleRoutingPublications()
            XCTAssertEqual(route.descriptor?.activeContextID, secondTab.id)

            let codeStructure = await runtime.toolRegistry.resolve(toolName: MCPWindowToolName.getCodeStructure, scope: .window(id: route.identity.routeID))
            let codeBinding = try XCTUnwrap(codeStructure).binding
            let pairs = [(fixture.connectionID, "Selected.swift", "BaseOnly.swift"), (secondConnectionID, "BaseOnly.swift", "Selected.swift")]
            for (id, expected, unexpected) in pairs {
                let metadata = MCPRequestMetadata(connectionID: id, clientName: nil, windowID: route.identity.routeID)
                let treeRequest = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.getFileTree, metadata: metadata)
                let reply = try await MCPInvocationContextBridge.withInvocation(treeRequest) { try await fixture.tree.binding(["mode": .string("selected")]) }
                let tree = try XCTUnwrap(reply.objectValue?["tree"]?.stringValue)
                XCTAssertTrue(tree.contains(expected), tree)
                XCTAssertFalse(tree.contains(unexpected), tree)

                let codeRequest = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.getCodeStructure, metadata: metadata)
                let code = try await MCPInvocationContextBridge.withInvocation(codeRequest) { try await codeBinding(["signatures": .bool(false)]) }
                let seeds = (code.objectValue?["roots"]?.arrayValue ?? []).flatMap { root in
                    (root.objectValue?["seeds"]?.arrayValue ?? []).compactMap { $0.objectValue?["path"]?.stringValue }
                }
                XCTAssertEqual(seeds.map { ($0 as NSString).lastPathComponent }, [expected], String(describing: code))
            }
        }
    }

    @MainActor
    func testRegisteredCodeStructureRejectsContextReplacedBeforeReply() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let replyGate = RouteInvocationGate()
            let fixture = try await registeredTreeAfterServerRelease(runtime: runtime, gate: replyGate)
            let name = MCPWindowToolName.getCodeStructure
            let registered = await runtime.toolRegistry.resolve(toolName: name, scope: .window(id: fixture.route.identity.routeID))
            let tool = try XCTUnwrap(registered)
            let metadata = MCPRequestMetadata(connectionID: fixture.connectionID, clientName: nil, windowID: fixture.route.identity.routeID)
            var changed = fixture.workspace
            changed.composeTabs[0].selection = StoredSelection(selectedPaths: [fixture.root.fullPath + "/BaseOnly.swift"])
            let document = try DomainWorkspaceAuthorityClient.document(for: changed, fileURL: fixture.documentURL)
            let pending = Task {
                let request = ToolInvocationContext.trustedLocal(toolName: name, metadata: metadata)
                return try await MCPInvocationContextBridge.withInvocation(request) { try await tool.binding(["signatures": .bool(false)]) }
            }
            addTeardownBlock {
                pending.cancel()
                await replyGate.release()
                _ = await pending.result
            }
            try await AsyncTestWait.waitUntil("code structure reply reached its final validation") { await replyGate.didEnter() }
            _ = await runtime.workspaceStore.registerReadDocument(document)
            await replyGate.release()
            let reply = try await pending.value
            XCTAssertEqual(reply.objectValue?["status"]?.stringValue, "unavailable")
            XCTAssertEqual(reply.objectValue?["issues"]?.arrayValue?.first?.objectValue?["code"]?.stringValue, "workspace_authority_superseded")
            XCTAssertEqual(reply.objectValue?["roots"]?.arrayValue, [])
            XCTAssertEqual(fixture.route.toolExecutionRuntime.activeExecutionCount, 0)
        }
    }

    @MainActor
    func testRegisteredFileTreeRejectsRevocationAcrossRealTreeAwaitButIgnoresUnrelatedPresenter() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            for change in ["context", "sameContext", "binding", "roots", "removed", "connection", "catalog", "close", "presentation", "cancel"] {
                let gate = RouteInvocationGate()
                let fixture = try await registeredTreeAfterServerRelease(runtime: runtime, worktree: true, gate: gate)
                let pending = Task { try await self.invokeTree(fixture, args: ["mode": .string("selected")]) }
                addTeardownBlock { pending.cancel()
                    await gate.release()
                    _ = await pending.result
                }
                try await AsyncTestWait.waitUntil("tree reply validation entered") { await gate.didEnter() }
                switch change {
                case "context":
                    var replacement = fixture.workspace
                    replacement.composeTabs[0].selection = StoredSelection()
                    let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(replacement), fileURL: fixture.documentURL)
                    _ = await runtime.workspaceStore.registerReadDocument(document)
                case "sameContext":
                    var removed = fixture.workspace
                    removed.composeTabs = []
                    removed.activeComposeTabID = nil
                    _ = try await runtime.workspaceStore.registerReadDocument(DomainWorkspaceAuthorityClient.document(for: removed, fileURL: fixture.documentURL))
                    var successor = fixture.workspace
                    successor.composeTabs[0].name = "Same ID successor"
                    successor.composeTabs[0].selection = StoredSelection()
                    _ = try await runtime.workspaceStore.registerReadDocument(DomainWorkspaceAuthorityClient.document(for: successor, fileURL: fixture.documentURL))
                case "binding":
                    var successor = try XCTUnwrap(fixture.route.runRouteBindings.tabContextByConnectionID[fixture.connectionID])
                    successor.readFileAutoSelectionGeneration += 1
                    fixture.route.runRouteBindings.tabContextByConnectionID[fixture.connectionID] = successor
                    fixture.route.publishBinding(connectionID: fixture.connectionID, context: successor)
                    await fixture.route.settleRoutingPublications()
                case "roots": try await fixture.files.replaceRootLifetimeForTesting(rootID: fixture.root.id)
                case "removed":
                    await fixture.files.unloadRoot(id: fixture.root.id)
                    await fixture.lease.release()
                case "connection":
                    _ = await runtime.routingCoordinator.registerConnection(connectionID: fixture.connectionID, operationID: UUID())
                case "catalog": try await fixture.route.unregisterCatalog(XCTUnwrap(fixture.route.catalogHandle))
                case "close": fixture.route.closeDomainAdmission()
                case "presentation":
                    _ = await runtime.routingCoordinator.openWindow(windowID: 100_000, activeWorkspaceID: UUID(), activeContextID: UUID(), presentationRevision: 1, operationID: UUID())
                case "cancel": pending.cancel()
                default: XCTFail("Unknown case")
                }
                await gate.release()
                do {
                    let value = try await pending.value
                    if change == "presentation" {
                        XCTAssertTrue(value.objectValue?["tree"]?.stringValue?.contains("Selected.swift") == true)
                    } else {
                        XCTAssertNotNil(value.objectValue?["error_code"], "Must not return stale bytes after \(change): \(value)")
                        XCTAssertFalse(value.objectValue?["tree"]?.stringValue?.contains("Selected.swift") == true)
                    }
                } catch is CancellationError { XCTAssertEqual(change, "cancel")
                } catch is MCPToolExecutionCancelledError { XCTAssertEqual(change, "cancel")
                } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal {
                    XCTAssertTrue(["catalog", "close", "binding"].contains(change))
                } catch is DomainReadContextResolutionError { XCTAssertEqual(change, "connection") }
                XCTAssertEqual(fixture.route.toolExecutionRuntime.activeExecutionCount, 0)
            }
        }
    }

    @MainActor
    func testRegisteredFileTreeDrainsCanonicalHighWaterOnlyForSelectedMode() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let fixture = try await registeredTreeAfterServerRelease(runtime: runtime)
            let metadata = MCPRequestMetadata(connectionID: fixture.connectionID, clientName: nil, windowID: fixture.route.identity.routeID)
            let connection = try fixture.route.fileReadConnection(metadata: metadata, workspaceID: fixture.workspace.id)
            let handle = try await fixture.route.fileReadHandle(for: connection)
            var changed = fixture.workspace
            changed.composeTabs[0].selection = StoredSelection(selectedPaths: [fixture.root.fullPath + "/BaseOnly.swift"])
            let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(changed), fileURL: fixture.documentURL)
            let gate = RouteInvocationGate()
            addTeardownBlock { await gate.release() }
            _ = try await runtime.readSideEffectCoordinator.submit(handle: handle, effectClass: .selection, operationID: UUID(), fingerprint: "tree-selection") {
                await gate.enter()
                _ = await runtime.workspaceStore.registerReadDocument(document)
            }
            try await AsyncTestWait.waitUntil("selection effect entered") { await gate.didEnter() }
            var completed = false
            let full = Task { @MainActor in
                let value = try await self.invokeTree(fixture, args: ["mode": .string("full")])
                completed = true
                return value
            }
            addTeardownBlock { full.cancel()
                await gate.release()
                _ = await full.result
            }
            try await AsyncTestWait.waitUntil("non-selected tree must not drain selection") { await MainActor.run { completed } }
            _ = try await full.value
            let selected = Task { try await self.invokeTree(fixture, args: ["mode": .string("selected")]) }
            addTeardownBlock { selected.cancel()
                await gate.release()
                _ = await selected.result
            }
            await gate.release()
            let value = try await selected.value
            let tree = try XCTUnwrap(value.objectValue?["tree"]?.stringValue)
            XCTAssertNil(value.objectValue?["error_code"], tree)
            XCTAssertTrue(tree.contains("BaseOnly.swift"), tree)
            XCTAssertFalse(tree.contains("Selected.swift"), "Selection is captured after the real side-effect ACK and domain revision refresh")
        }
    }

    @MainActor
    func testRegisteredFileTreeRefusesExtraStoreRootAndSameIDSuccessor() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let fixture = try await registeredTreeAfterServerRelease(runtime: runtime)
            let extra = runtime.configuration.temporaryDirectory.appendingPathComponent("foreign")
            try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
            try "foreign".write(to: extra.appendingPathComponent("MustNotEscape.swift"), atomically: true, encoding: .utf8)
            let root = try await fixture.files.loadRoot(path: extra.path)
            addTeardownBlock { await fixture.files.unloadRoot(id: root.id) }
            let denied = try await invokeTree(fixture, args: ["mode": .string("full")])
            XCTAssertEqual(denied.objectValue?["error_code"], .string("workspace_authority_mismatch"))
            XCTAssertFalse(denied.objectValue?["tree"]?.stringValue?.contains("MustNotEscape.swift") == true)
            try await fixture.route.unregisterCatalog(XCTUnwrap(fixture.route.catalogHandle))
            let successor = try await registeredTreeAfterServerRelease(runtime: runtime, identity: fixture.route.identity)
            do {
                _ = try await invokeTree(fixture, args: [:])
                XCTFail("Original binding cannot borrow a same-ID successor")
            } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal {}
            await fixture.route.close()
            let value = try await invokeTree(successor, args: ["mode": .string("full")])
            XCTAssertNil(value.objectValue?["error_code"])
        }
    }

    @MainActor
    func testRegisteredFileTreeNetworkBindingRequiresOriginalCatalogOwnerProof() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let recorder = RouteInvocationGate()
            let fixture = try await registeredTreeAfterServerRelease(runtime: runtime, validation: { _, _, _ in await recorder.recordValidation() })
            let route = fixture.route
            let handle = try XCTUnwrap(route.catalogHandle)
            let captured = await ServerNetworkManager.shared.captureWindowToolDispatchIdentity(windowID: route.identity.routeID, catalogRegistrationHandle: handle)
            let original = try XCTUnwrap(captured)
            let foreignOwner = NSObject()
            for change in ["catalog", "owner", "missing", "none"] {
                let dispatch = MCPWindowToolDispatchIdentity(windowID: original.windowID, windowStateIdentity: original.windowStateIdentity, serverViewModelIdentity: change == "owner" ? ObjectIdentifier(foreignOwner) : original.serverViewModelIdentity, catalogRegistrationHandle: change == "catalog" ? .init(registryID: handle.registryID, registrationID: .init(), generation: handle.generation) : handle)
                let invocationID = UUID()
                let invocation = ToolInvocationContext(origin: .network, invocationID: invocationID, requestID: nil, toolName: "get_file_tree", metadata: .init(connectionID: fixture.connectionID, clientName: nil, windowID: route.identity.routeID, invocationID: invocationID), dispatchAuthorization: change == "missing" ? nil : .init(connectionID: fixture.connectionID, connectionIdentity: ObjectIdentifier(foreignOwner), lifecycleGeneration: 1, windowIdentity: dispatch))
                let before = await recorder.validationCalls
                do {
                    let value = try await MCPInvocationContextBridge.withInvocation(invocation) { try await fixture.tree.binding(["mode": .string("full")]) }
                    XCTAssertEqual(change, "none")
                    XCTAssertNil(value.objectValue?["error_code"])
                } catch MCPInvocationContextFailure.missingAuthorization { XCTAssertEqual(change, "missing")
                } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal { XCTAssertTrue(["catalog", "owner"].contains(change)) }
                let after = await recorder.validationCalls
                if change == "none" { XCTAssertGreaterThan(after, before) }
                else { XCTAssertEqual(after, before) }
            }
        }
    }

    @MainActor
    private func registeredHistoryAfterServerRelease(
        runtime: MCPDomainRuntime, scanner: RouteHistoryScanner,
        identity: MCPHostRouteIdentity? = nil, validation: MCPToolInvocationValidator? = nil
    ) async throws -> (MCPHostRouteResources, MCPDomainResolvedTool, MCPDomainResolvedTool) {
        let route = MCPHostRouteResources(
            identity: identity ?? MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
        )
        addTeardownBlock { await route.close() }
        let service = makeService()
        var server: MCPServerViewModel? = makeServerViewModel(service: service, validation: validation)
        let serverIsReleased = { @MainActor [weak server] in server == nil }
        server?.historyScannerFactoryForTesting = { scanner }
        let catalog = try XCTUnwrap(server).makeToolCatalog(route: route)
        _ = await route.ensureRegistered(workspaceID: nil, contextID: nil, revision: 0)
        let handle = try await route.registerCatalog(catalog)
        let captured = await runtime.toolRegistry.resolve(toolName: "history", scope: .window(id: route.identity.routeID))
        let history = try XCTUnwrap(captured)
        XCTAssertEqual(history.handle, handle)
        let other = await runtime.toolRegistry.resolve(toolName: "read_file", scope: .window(id: route.identity.routeID))
        server?.stopServiceObservation()
        server = nil
        await waitUntil { serverIsReleased() }
        XCTAssertTrue(serverIsReleased(), "The registered invocation binding must not retain its server VM")
        return try (route, history, XCTUnwrap(other))
    }

    @MainActor
    private func invokeRegistered(_ tool: MCPDomainResolvedTool, routeID: Int, connectionID: UUID? = nil) async throws -> Value {
        let invocation = ToolInvocationContext.trustedLocal(
            toolName: tool.binding.definition.name,
            metadata: .init(connectionID: connectionID, clientName: nil, windowID: routeID)
        )
        return try await MCPInvocationContextBridge.withInvocation(invocation) {
            try await tool.binding(["op": .string("list_sessions")])
        }
    }

    @MainActor
    func testRegisteredHistoryBindingOutlivesServerButNotOriginalRoute() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let scanner = RouteHistoryScanner()
            let (route, history, readFile) = try await registeredHistoryAfterServerRelease(runtime: runtime, scanner: scanner)
            let workspace = WorkspaceModel(name: "Route-only history authority", repoPaths: [])
            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: route.identity.routeID)
            _ = try await authority.create(
                workspace, fileURL: runtime.configuration.workspaceStorageDirectory.appendingPathComponent("route-only.json")
            )
            guard case let .matched(location) = await route.historyWorkspaceLocations.resolve(.id(workspace.id)) else {
                return XCTFail("History must read the route runtime's store, not the absent server authority")
            }
            XCTAssertEqual(location.runtimeID, runtime.identity.runtimeID)
            XCTAssertEqual(location.workspaceID, workspace.id)
            let value = try await invokeRegistered(history, routeID: route.identity.routeID)
            XCTAssertEqual(value.objectValue?["total_sessions"], .int(0))
            let scans = await scanner.scans
            XCTAssertEqual(scans, 1, "The actual registered catalog binding must reach the existing history backend")
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 0)
            do {
                _ = try await invokeRegistered(readFile, routeID: route.identity.routeID)
                XCTFail("Unmigrated file capabilities must not enter physical-window execution")
            } catch let error as MCPError {
                XCTAssertEqual(error, .invalidRequest("Tool read_file is not supported by the independent Agent session route"))
            }
            route.closeDomainAdmission()
            do {
                _ = try await invokeRegistered(history, routeID: route.identity.routeID)
                XCTFail("Closing the original route must refuse even with a retained binding")
            } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal {}
            let finalScans = await scanner.scans
            XCTAssertEqual(finalScans, 1)
        }
    }

    @MainActor
    func testRegisteredHistoryNetworkInvocationRequiresExactOriginalDispatchProof() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let recorder = RouteInvocationGate()
            let scanner = RouteHistoryScanner()
            let (route, history, _) = try await registeredHistoryAfterServerRelease(
                runtime: runtime, scanner: scanner, validation: { _, _, _ in await recorder.recordValidation() }
            )
            let handle = try XCTUnwrap(route.catalogHandle)
            let captured = await ServerNetworkManager.shared.captureWindowToolDispatchIdentity(
                windowID: route.identity.routeID, catalogRegistrationHandle: handle
            )
            let original = try XCTUnwrap(captured)
            let foreignOwner = NSObject()
            let connectionID = UUID()
            for change in ["catalog", "owner", "missing", "none"] {
                let dispatch = MCPWindowToolDispatchIdentity(
                    windowID: original.windowID, windowStateIdentity: original.windowStateIdentity,
                    serverViewModelIdentity: change == "owner" ? ObjectIdentifier(foreignOwner) : original.serverViewModelIdentity,
                    catalogRegistrationHandle: change == "catalog" ? .init(
                        registryID: handle.registryID, registrationID: .init(), generation: handle.generation
                    ) : handle
                )
                let invocationID = UUID()
                let context = ToolInvocationContext(
                    origin: .network, invocationID: invocationID, requestID: nil, toolName: "history",
                    metadata: .init(connectionID: connectionID, clientName: nil, windowID: route.identity.routeID, invocationID: invocationID),
                    dispatchAuthorization: change == "missing" ? nil : .init(
                        connectionID: connectionID, connectionIdentity: ObjectIdentifier(foreignOwner), lifecycleGeneration: 1,
                        windowIdentity: dispatch
                    )
                )
                let before = await recorder.validationCalls
                do {
                    _ = try await MCPInvocationContextBridge.withInvocation(context) {
                        try await history.binding(["op": .string("list_sessions")])
                    }
                    XCTAssertEqual(change, "none")
                } catch MCPInvocationContextFailure.missingAuthorization {
                    XCTAssertEqual(change, "missing")
                } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal {
                    XCTAssertTrue(change == "catalog" || change == "owner")
                }
                let after = await recorder.validationCalls
                if change == "none" { XCTAssertGreaterThan(after, before) }
                else { XCTAssertEqual(after, before, "Wrong original proof must refuse before the injected validator") }
            }
            let scans = await scanner.scans
            XCTAssertEqual(scans, 1)
        }
    }

    @MainActor
    func testIsolatedHostUsesExactRegistryScopeForRouteSupport() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        let manager = ServerNetworkManager(domainHost: runtime.domainHost)
        let routeID = MCPRouteIdentityAllocator.allocateHost().routeID
        let support = MCPRouteToolSupport.restricted(supportedToolNames: ["agent_manage"], projections: ["agent_manage": .init(operations: ["list_agents"])])
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "agent_manage"))
        try await runtime.toolRegistry.register(registrationID: .init(), scope: .window(id: routeID), bindings: [.init(definition: definition) { _ in .null }], routeToolSupport: support)
        let connection = UUID()
        let exact = await manager.resolvedRouteToolSupport(forConnection: connection, windowID: routeID)
        let unbound = await manager.resolvedRouteToolSupport(forConnection: connection, windowID: nil)
        XCTAssertEqual(exact, support)
        XCTAssertEqual(unbound, .unrestricted)
        let absent = await manager.resolvedRouteToolSupport(forConnection: connection, windowID: 42)
        XCTAssertEqual(absent, .none)
        let catalog = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true,
            disabledToolNames: [],
            policy: .init(restrictedToolNames: [], additionalToolNames: [], role: .direct, allowsAgentExternalControlTools: true),
            routeToolSupport: absent
        ))
        XCTAssertFalse(catalog.definitions.contains { $0.name == definition.name })
    }

    @MainActor
    func testGlobalRegistrationWaitsForCanonicalToolPreparation() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let globals = AppGlobalMCPServiceComposition.shared
            let gate = RouteInvocationGate()
            let registration = Task { @MainActor in
                try await MCPCanonicalToolSchemaCache.$beforeFirstUseForTesting.withValue({
                    await gate.enter()
                }) {
                    try await globals.ensureRegistered()
                }
            }
            do {
                try await AsyncTestWait.waitUntil("global registration reached catalog preparation") { await gate.didEnter() }
            } catch {
                await gate.release()
                _ = await registration.result
                throw error
            }
            let pending = globals.registrationScopeStateForTesting
            XCTAssertEqual(pending.status, .registering)
            XCTAssertTrue(pending.handles.isEmpty)
            await gate.release()
            try await registration.value
            let ready = globals.registrationScopeStateForTesting
            XCTAssertEqual(ready.status, .registered)
            XCTAssertEqual(ready.handles.count, 2)
        }
    }

    @MainActor
    func testIndependentRouteCatalogIsReadyWithoutPresentationUntilClosed() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let (route, _, _) = try await registeredHistoryAfterServerRelease(runtime: runtime, scanner: RouteHistoryScanner())
            let ready = await MCPToolCatalogReadiness.shared.awaitReady(windowID: route.identity.routeID)
            XCTAssertTrue(ready)
            let manager = ServerNetworkManager(domainHost: runtime.domainHost)
            let settings = ToolAvailabilityStore.shared.disabledTools
            let active = await manager.resolvedRouteToolSupport(forConnection: UUID(), windowID: route.identity.routeID)
            XCTAssertEqual(active, .restricted(supportedToolNames: ["history"]))
            let runID = UUID(), connectionID = UUID(), clientName = "route-support-\(UUID())"
            var workspace = WorkspaceModel(name: "RouteSupport", repoPaths: [])
            let tab = ComposeTabState()
            workspace.composeTabs = [tab]
            workspace.activeComposeTabID = tab.id
            let documentURL = runtime.configuration.workspaceStorageDirectory.appendingPathComponent("route-support-\(workspace.id).json")
            _ = try await DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: route.identity.routeID)
                .create(workspace, fileURL: documentURL)
            let snapshot = MCPTabContextSnapshot(
                tabID: tab.id, windowID: route.identity.routeID, workspaceID: workspace.id,
                promptText: "", selection: .init(), selectedMetaPromptIDs: [], tabName: "RouteSupport",
                runID: runID, explicitlyBound: true
            )
            let issuedReceipt = await manager.installClientConnectionPolicy(
                for: clientName, windowID: route.identity.routeID,
                restrictedTools: [], tabID: snapshot.tabID, runID: runID,
                purpose: .agentModeRun, routingOwner: route,
                originatingContextSource: { _, _ in
                    { .init(snapshot: snapshot, isCurrent: { true }, validateCarrier: { true }) }
                }
            )
            let receipt = try XCTUnwrap(issuedReceipt)
            addTeardownBlock {
                if !receipt.isConsumed { await manager.cleanupRunRoutingState(ownedBy: receipt) }
            }
            let applied = await manager.debugApplyPendingPolicy(
                clientName: clientName, connectionID: connectionID,
                sessionKey: "route-support-\(runID)", pidGateTimeout: 0.25, requireRunRouting: true
            )
            XCTAssertEqual(applied.outcome, "applied")
            let boundContext = await manager.workflowPromptContext(for: connectionID)
            let agent = try XCTUnwrap(boundContext)
            XCTAssertEqual(MCPPromptRegistry.listPrompts(agent: agent).map(\.name), ["rp-reminder"])
            XCTAssertThrowsError(try MCPPromptRegistry.getPrompt(named: "rp-build", arguments: nil, agent: agent))
            let external = await manager.workflowPromptContext(for: UUID())
            XCTAssertNil(external)
            XCTAssertTrue(MCPPromptRegistry.listPrompts(agent: external).contains { $0.name == "rp-build" })
            let mcpBuild = try MCPPromptRegistry.getPrompt(named: "rp-build", arguments: nil, agent: external)
            let allowed = MCPPromptRegistry.AgentContext(support: .unrestricted, sessionPolicy: .init(), disabledTools: [], mcpEnabled: true)
            let agentBuild = try MCPPromptRegistry.getPrompt(named: "rp-build", arguments: nil, agent: allowed)
            guard case let .text(externalText) = mcpBuild.messages.first?.content,
                  case let .text(agentText) = agentBuild.messages.first?.content else { return XCTFail("Missing Build prompt") }
            XCTAssertTrue(externalText.contains("oracle_send"))
            XCTAssertTrue(agentText.contains("ask_oracle"))
            XCTAssertFalse(agentText.contains("oracle_send"))
            let boundNilWindow = await manager.resolvedRouteToolSupport(forConnection: connectionID, windowID: nil)
            XCTAssertEqual(boundNilWindow, .restricted(supportedToolNames: ["history"]))
            let mismatchedWindow = await manager.resolvedRouteToolSupport(forConnection: connectionID, windowID: route.identity.routeID + 1)
            XCTAssertEqual(mismatchedWindow, .none)
            let matchingWindow = await manager.resolvedRouteToolSupport(forConnection: connectionID, windowID: route.identity.routeID)
            XCTAssertEqual(matchingWindow, .restricted(supportedToolNames: ["history"]))

            await manager.cleanupRunRoutingState(ownedBy: receipt)
            let retiredRun = await manager.debugCachedRunID(for: connectionID)
            XCTAssertNil(retiredRun)
            let retiredPolicy = await manager.debugConnectionPolicyState(for: connectionID)
            XCTAssertEqual(retiredPolicy.purpose, .agentModeRun)
            XCTAssertEqual(retiredPolicy.windowID, route.identity.routeID)
            let retiringContext = await manager.workflowPromptContext(for: connectionID)
            let retiringAgent = try XCTUnwrap(retiringContext)
            XCTAssertEqual(retiringAgent.support, .none)
            XCTAssertEqual(MCPPromptRegistry.listPrompts(agent: retiringAgent).map(\.name), ["rp-reminder"])

            route.closeDomainAdmission()
            let closed = await manager.resolvedRouteToolSupport(forConnection: UUID(), windowID: route.identity.routeID)
            XCTAssertEqual(closed, .none)
            XCTAssertEqual(ToolAvailabilityStore.shared.disabledTools, settings)
            await route.close()
            let closedIsReady = await MCPToolCatalogReadiness.shared.awaitReady(windowID: route.identity.routeID, timeout: 0.25)
            XCTAssertFalse(closedIsReady)
        }
    }

    func testAgentWorkflowPromptOnlyRendersAvailableHousekeeping() throws {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        let policy = AgentWorkflowAvailability.SessionPolicy(role: .engineer, allowsAgentExternalControlTools: true)
        let agent = MCPPromptRegistry.AgentContext(support: support, sessionPolicy: policy, disabledTools: [], mcpEnabled: true)
        let restricted = MCPPromptRegistry.AgentContext(
            support: support, sessionPolicy: policy, disabledTools: [MCPWindowToolName.fileActions], mcpEnabled: true
        )
        let agentPrompt = try MCPPromptRegistry.getPrompt(named: "rp-orchestrate", arguments: nil, agent: agent)
        let restrictedPrompt = try MCPPromptRegistry.getPrompt(named: "rp-orchestrate", arguments: nil, agent: restricted)
        let externalPrompt = try MCPPromptRegistry.getPrompt(named: "rp-orchestrate", arguments: nil)
        guard case let .text(agentText) = agentPrompt.messages.first?.content,
              case let .text(restrictedText) = restrictedPrompt.messages.first?.content,
              case let .text(externalText) = externalPrompt.messages.first?.content else { return XCTFail("Missing Orchestrate prompt") }
        XCTAssertFalse(agentText.contains("cleanup_sessions"))
        XCTAssertFalse(agentText.contains("agent_manage list_sessions"))
        XCTAssertTrue(agentText.contains("agent_run poll"))
        XCTAssertEqual(agentText.contains("file_actions.delete"), support.supports(.fileActions(["delete"])))
        XCTAssertFalse(restrictedText.contains("file_actions.delete"))
        XCTAssertTrue(externalText.contains("cleanup_sessions"))
        XCTAssertTrue(externalText.contains("file_actions.delete"))
    }

    @MainActor
    func testEnteredRouteMappingRetainsOnlyOriginalCleanupOwnerUntilConsumed() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let route = MCPHostRouteResources(
                identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
            )
            addTeardownBlock { await route.close() }
            var server: MCPServerViewModel? = makeServerViewModel(service: makeService())
            let serverIsReleased = { @MainActor [weak server] in server == nil }
            let catalog = try XCTUnwrap(server).makeToolCatalog(route: route)
            _ = await route.ensureRegistered(workspaceID: nil, contextID: nil, revision: 0)
            _ = try await route.registerCatalog(catalog)
            let network = ServerNetworkManager.shared
            let receiptValue = await network.installClientConnectionPolicy(
                for: "binding-cleanup-\(UUID())", windowID: route.identity.routeID,
                restrictedTools: [], runID: UUID(), purpose: .agentModeRun, routingOwner: route
            )
            let receipt = try XCTUnwrap(receiptValue)
            let installed = await route.installPendingPolicy(receipt, connectionID: UUID(), clientName: nil, tabID: nil)
            XCTAssertNotNil(installed)
            server?.stopServiceObservation()
            server = nil
            XCTAssertFalse(serverIsReleased(), "An entered mapping retains its exact physical cleanup adapter")
            await route.close()
            XCTAssertFalse(serverIsReleased(), "Closing admission is not acknowledgement of mapping cleanup")
            await network.cleanupRunRoutingState(ownedBy: receipt)
            await waitUntil { serverIsReleased() }
            XCTAssertTrue(serverIsReleased())
        }
    }

    @MainActor
    func testRegisteredHistoryRechecksCatalogRevocationAcrossInvocationAwait() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let scanner = RouteHistoryScanner()
            let gate = RouteInvocationGate()
            let (route, history, _) = try await registeredHistoryAfterServerRelease(
                runtime: runtime, scanner: scanner, validation: { _, _, _ in
                    await gate.enter()
                    return true
                }
            )
            let pending = Task { try await self.invokeRegistered(history, routeID: route.identity.routeID) }
            await gate.waitUntilEntered()
            let original = try XCTUnwrap(route.catalogHandle)
            await route.unregisterCatalog(original)
            await gate.release()
            do {
                _ = try await pending.value
                XCTFail("Catalog revocation during admission must prevent provider entry")
            } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal {}
            let scans = await scanner.scans
            XCTAssertEqual(scans, 0)
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 0)
        }
    }

    @MainActor
    func testRegisteredHistoryNeverFollowsSameIDReplacementOrLateCleanup() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let originalScanner = RouteHistoryScanner()
            let (original, history, _) = try await registeredHistoryAfterServerRelease(runtime: runtime, scanner: originalScanner)
            let handle = try XCTUnwrap(original.catalogHandle)
            let originalDescriptor = try XCTUnwrap(original.descriptor)
            await original.unregisterCatalog(handle)
            let successorScanner = RouteHistoryScanner()
            let (successor, replacement, _) = try await registeredHistoryAfterServerRelease(
                runtime: runtime, scanner: successorScanner, identity: original.identity
            )
            let successorDescriptor = try XCTUnwrap(successor.descriptor)
            XCTAssertNotEqual(originalDescriptor.generation, successorDescriptor.generation)
            do {
                _ = try await invokeRegistered(history, routeID: original.identity.routeID)
                XCTFail("The old binding must not borrow the successor's catalog or route proof")
            } catch ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal {}
            await original.close()
            let routing = await runtime.routingCoordinator.snapshot()
            XCTAssertTrue(routing.windows.contains {
                $0.windowID == successorDescriptor.windowID && $0.generation == successorDescriptor.generation && !$0.isClosing
            }, "Late close must leave the successor domain descriptor registered")
            let value = try await invokeRegistered(replacement, routeID: successor.identity.routeID)
            XCTAssertEqual(value.objectValue?["total_sessions"], .int(0))
            let oldScans = await originalScanner.scans
            let newScans = await successorScanner.scans
            XCTAssertEqual(oldScans, 0)
            XCTAssertEqual(newScans, 1, "Original cleanup must leave the replacement route usable")
        }
    }

    @MainActor
    func testRegisteredHistoryPreservesProviderErrorCancellationAndEnteredWork() async throws {
        let runtime = try await makeHistoryRouteRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let scanner = RouteHistoryScanner()
            let (route, history, _) = try await registeredHistoryAfterServerRelease(runtime: runtime, scanner: scanner)
            await scanner.setFailure(true)
            do {
                _ = try await invokeRegistered(history, routeID: route.identity.routeID)
                XCTFail("The original provider error must not become a route failure or retry")
            } catch RouteHistoryScanner.Failure.scan {}
            let gate = RouteInvocationGate()
            await scanner.block(on: gate)
            let connectionID = UUID(), runID = UUID()
            let installed = await ServerNetworkManager.shared.installClientConnectionPolicy(
                for: "history-index-\(UUID())", windowID: route.identity.routeID,
                restrictedTools: [], runID: runID, purpose: .agentModeRun, routingOwner: route
            )
            let cleanup = try XCTUnwrap(installed)
            XCTAssertEqual(route.runRouteBindings.register(
                connectionID: connectionID, runID: runID, windowID: route.identity.routeID, cleanupReceipt: cleanup
            ), .registered(displacedConnectionID: nil))
            let pending = Task { try await self.invokeRegistered(history, routeID: route.identity.routeID, connectionID: connectionID) }
            await gate.waitUntilEntered()
            XCTAssertTrue(route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID))
            pending.cancel()
            await gate.release()
            do {
                _ = try await pending.value
                XCTFail("Cancellation must remain cancellation after provider entry")
            } catch is MCPToolExecutionCancelledError {}
            let scans = await scanner.scans
            XCTAssertEqual(scans, 2, "Entered provider work is retained; no retry or effect rollback is fabricated")
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 0)
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: cleanup)
        }
    }

    /// Composition must leave old events untouched: pruning belongs to window
    /// appearance, not to any of the per-window view-model constructors.
    @MainActor
    func testTwentySixViewModelsDoNotPruneEventDirectoryDuringComposition() throws {
        let directory = MCPExternalClientEvent.eventsDirectoryURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prefix = "startup-scale-" + UUID().uuidString
        let files = (0 ..< 3000).map { directory.appendingPathComponent("\(prefix)-\($0).json") }
        defer {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
        for file in files {
            try Data("{}".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-8 * 24 * 3600)],
                ofItemAtPath: file.path
            )
        }

        let service = makeService()
        var servers: [MCPServerViewModel] = []
        let started = ProcessInfo.processInfo.systemUptime
        for _ in 0 ..< 26 {
            servers.append(makeServerViewModel(service: service))
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        defer { for server in servers {
            server.stopServiceObservation()
        } }

        print("STARTUP_SCALE windows=26 events=3000 composition_seconds=\(elapsed)")
        XCTAssertLessThan(elapsed, 5, "Window composition must not wait on repeated event housekeeping")
        XCTAssertTrue(
            files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
            "View-model composition must not prune old events"
        )
    }

    /// The view model's observation loop must not retain the view model: after
    /// teardown stops observation and external references drop, the VM (and its
    /// subscription) must be released. On the shared-stream implementation the
    /// loop held `self` forever and the subscriber slot leaked.
    @MainActor
    func testViewModelDeallocatesAfterObservationStops() async {
        let service = makeService()
        var server: MCPServerViewModel? = makeServerViewModel(service: service)
        weak var weakServer = server

        // The observation task subscribes asynchronously; wait for it to land.
        await waitUntil { await service.stateSubscriberCountForTesting() == 1 }

        server?.stopServiceObservation()
        server = nil

        await waitUntil { weakServer == nil }
        await waitUntil { await service.stateSubscriberCountForTesting() == 0 }
    }

    /// The live window's view model must observe a pending approval, which is
    /// what surfaces the approval overlay.
    @MainActor
    func testViewModelAppliesPendingApprovalSnapshot() async {
        let service = makeService()
        let server = makeServerViewModel(service: service)

        await service.setPendingApprovalForTesting("client-live")

        await waitUntil { server.pendingClientID == "client-live" }
        XCTAssertTrue(server.isApprovalOverlayVisible)

        server.stopServiceObservation()
    }
}

final class MCPExternalEventsCleanupTests: XCTestCase {
    @MainActor
    func testManyWindowAppearancesPruneOnceOffMainThread() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = expectation(description: "background prune started")
        started.assertForOverFulfill = true
        let executions = ExecutionCounter()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let monitor = MCPExternalEventsMonitor(eventsDirectory: directory) { _ in
            XCTAssertFalse(Thread.isMainThread)
            executions.increment()
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }

        let first = monitor.scheduleCleanupOnce()
        XCTAssertEqual(executions.value, 0, "No prune in the synchronous appearance turn")
        await fulfillment(of: [started], timeout: 5)
        var tasks: [Task<Void, Never>] = []
        for _ in 0 ..< 25 {
            tasks.append(monitor.scheduleCleanupOnce())
        }
        XCTAssertEqual(executions.value, 1)
        release.signal()
        await first.value
        for task in tasks {
            await task.value
        }
        // Later windows must not restart maintenance after the first pass finishes.
        await monitor.scheduleCleanupOnce().value
        XCTAssertEqual(executions.value, 1)
    }

    func testSymlinkRetentionMatchesPreviousMetadataLookupWithoutRemovingTargets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("events")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cutoff = now.addingTimeInterval(-7 * 24 * 3600)
        let cases: [(String, TimeInterval, TimeInterval?)] = [
            ("recent-link.json", -60, -8 * 24 * 3600),
            ("old-link.json", -8 * 24 * 3600, -60),
            ("dangling.json", -8 * 24 * 3600, nil)
        ]
        var expectedNames: Set<String> = []
        var targets: [URL] = []
        for (name, linkAge, targetAge) in cases {
            let target = root.appendingPathComponent(name + ".target")
            if let targetAge {
                try Data("target".utf8).write(to: target)
                try FileManager.default.setAttributes(
                    [.modificationDate: now.addingTimeInterval(targetAge)], ofItemAtPath: target.path
                )
                targets.append(target)
            }
            let link = directory.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let timestamp = timespec(tv_sec: Int(now.addingTimeInterval(linkAge).timeIntervalSince1970), tv_nsec: 0)
            let times = [timestamp, timestamp]
            let result = times.withUnsafeBufferPointer {
                utimensat(AT_FDCWD, link.path, $0.baseAddress, AT_SYMLINK_NOFOLLOW)
            }
            XCTAssertEqual(result, 0)
            // Characterize the original decision, including dangling links, rather
            // than inventing a new link-following policy.
            let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
            let modification = try XCTUnwrap(attributes[.modificationDate] as? Date)
            if modification >= cutoff { expectedNames.insert(name) }
        }

        MCPExternalEventsMonitor.cleanupOldEvents(in: directory, now: now)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)), expectedNames)
        for target in targets {
            XCTAssertEqual(try Data(contentsOf: target), Data("target".utf8))
        }
    }

    func testRetentionPreservesRecentBoundaryHiddenAndNonJSONFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let retention: TimeInterval = 7 * 24 * 3600
        let cases: [(String, TimeInterval, Bool)] = [
            ("old.json", -retention - 1, false),
            ("cli-old.json", -retention - 1, false),
            ("boundary.json", -retention, true),
            ("recent.json", -60, true),
            ("future.json", 60, true),
            (".hidden.json", -retention - 1, true),
            ("old.txt", -retention - 1, true)
        ]
        for (name, age, _) in cases {
            let url = directory.appendingPathComponent(name)
            try Data("{}".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(age)], ofItemAtPath: url.path)
        }

        MCPExternalEventsMonitor.cleanupOldEvents(in: directory, now: now)
        for (name, _, shouldExist) in cases {
            XCTAssertEqual(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path), shouldExist, name)
        }
        // Missing directories remain a best-effort no-op.
        MCPExternalEventsMonitor.cleanupOldEvents(in: directory.appendingPathComponent("missing"), now: now)
    }

    @MainActor
    func testExternalEventObservationPublishesLoadedAndClearedEventsAndReplaysToLateSubscribers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let monitor = MCPExternalEventsMonitor(eventsDirectory: directory) { _ in }
        var received: [UUID?] = []
        let changes = monitor.latestEventChanges.sink { received.append($0?.id) }
        defer { changes.cancel() }
        let latestEventHits = ExecutionCounter()
        withObservationTracking {
            _ = monitor.latestEvent
        } onChange: {
            latestEventHits.increment()
        }
        monitor.clearEventForClient("cursor")
        XCTAssertEqual(monitor.lastConnectedClientProtocolName, "cursor")
        XCTAssertEqual(latestEventHits.value, 0)
        XCTAssertEqual(received, [nil])

        let event = MCPExternalClientEvent(
            source: .repopromptCLI, kind: .discoveryError, code: .timeoutNoServices,
            humanMessage: "No service found", clientName: "cursor"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(event).write(to: directory.appendingPathComponent("cli-test.json"))
        monitor.loadLatestRecent()
        XCTAssertEqual(latestEventHits.value, 1)
        XCTAssertEqual(received, [nil, event.id])

        var replay: [UUID?] = []
        let late = monitor.latestEventChanges.sink { replay.append($0?.id) }
        defer { late.cancel() }
        XCTAssertEqual(replay, [event.id])
        monitor.clearEventForClient("cursor")
        XCTAssertNil(monitor.latestEvent)
        XCTAssertEqual(replay, [event.id, nil])
        XCTAssertEqual(received, [nil, event.id, nil])
    }

    @MainActor
    func testAuthenticationOnlyInvalidatesTheFenceUntilAnotherLogoutBegins() {
        let fence = CodexManagedSessionFence()
        let logoutToken = fence.beginLogout()
        fence.finishLogout(token: logoutToken, succeeded: true)
        let logoutInProgressHits = ExecutionCounter()
        withObservationTracking {
            _ = fence.isLogoutInProgress
        } onChange: {
            logoutInProgressHits.increment()
        }
        let fencedHits = ExecutionCounter()
        withObservationTracking {
            _ = fence.isFenced
        } onChange: {
            fencedHits.increment()
        }
        let authToken = fence.capturePublicationToken()
        XCTAssertTrue(fence.finishAuthentication(token: authToken))
        XCTAssertEqual(logoutInProgressHits.value, 0)
        XCTAssertEqual(fencedHits.value, 1)
        let next = fence.beginLogout()
        XCTAssertEqual(logoutInProgressHits.value, 1)
        fence.finishLogout(token: next, succeeded: false)
    }

    #if DEBUG
        @MainActor
        func testWindowOpenerSeparatesDockAndURLRequests() {
            let opener = AppWindowOpener(commandCenter: CommandCenterWindowOpener())
            let urlRequestHits = ExecutionCounter()
            withObservationTracking {
                _ = opener.pendingURLWindowRequest
            } onChange: {
                urlRequestHits.increment()
            }
            opener.requestEmptyMainWindow()
            XCTAssertEqual(opener.pendingDockWindowRequestCount, 1)
            XCTAssertEqual(urlRequestHits.value, 0)
            opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
            XCTAssertTrue(opener.pendingURLWindowRequest)
            XCTAssertEqual(urlRequestHits.value, 1)
        }
    #endif
}

private final class ExecutionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }
}

#if DEBUG
    final class MCPConnectionAdmissionTests: XCTestCase {
        private func principal(pid: Int32 = 400, start: UInt64 = 1, parent: Int32 = 200) -> MCPApprovalProcessIdentity {
            MCPApprovalProcessIdentity(
                pid: pid, parentPID: parent, effectiveUID: geteuid(),
                startSeconds: start, startMicroseconds: 5, executablePath: "/test/launcher"
            )
        }

        func testSuspendedLivenessCheckCannotBeOvertakenByNewArrival() async {
            // Exercise both an initial arrival and a head dequeued after resolving UI.
            for queuedHead in [false, true] {
                let controller = ServerController(installNetworkCallbacks: false)
                let events = AdmissionEvents()
                let suspended = expectation(description: "FIFO head suspended (queued: \(queuedHead))")
                let gate = ApprovalLivenessGate(suspended: suspended)
                await controller.setApprovalCallback { clientID, generation, _ in
                    events.decide(clientID)
                    events.prompt(generation)
                }
                if queuedHead {
                    await controller.test_requestApproval(clientID: "active", approve: {}, deny: {})
                    await controller.test_requestApproval(
                        clientID: "head", isConnectionLive: { await gate.check() }, approve: {}, deny: {}
                    )
                }
                await gate.pause()
                let advance = Task {
                    if queuedHead {
                        await controller.resolvePendingApproval(allow: false, generation: events.generations[0])
                    } else {
                        await controller.test_requestApproval(
                            clientID: "head", isConnectionLive: { await gate.check() }, approve: {}, deny: {}
                        )
                    }
                }
                await fulfillment(of: [suspended], timeout: 2)
                await controller.test_requestApproval(clientID: "tail", approve: {}, deny: {})
                XCTAssertEqual(events.decisions, queuedHead ? ["active"] : [], "New arrival must not overtake the suspended head")
                await gate.resume()
                await advance.value
                XCTAssertEqual(events.decisions, queuedHead ? ["active", "head"] : ["head"])
                if let generation = events.generations.last {
                    await controller.resolvePendingApproval(allow: false, generation: generation)
                }
                XCTAssertEqual(events.decisions, queuedHead ? ["active", "head", "tail"] : ["head", "tail"])
                if let generation = events.generations.last {
                    await controller.resolvePendingApproval(allow: false, generation: generation)
                }
            }
        }

        private actor ApprovalLivenessGate {
            let suspended: XCTestExpectation
            private var paused = false
            private var continuation: CheckedContinuation<Bool, Never>?

            init(suspended: XCTestExpectation) {
                self.suspended = suspended
            }

            func pause() {
                paused = true
            }

            func check() async -> Bool {
                guard paused else { return true }
                return await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    suspended.fulfill()
                }
            }

            func resume() {
                paused = false
                continuation?.resume(returning: true)
                continuation = nil
            }
        }

        func testSessionApprovalCoversReconnectsButNotSameNameOrRecycledPID() async {
            let controller = ServerController(installNetworkCallbacks: false, processIsCurrent: { _ in true })
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, path in
                XCTAssertEqual(path, "/test/launcher")
                events.prompt(generation)
            }
            let launcher = principal()
            for _ in 0 ..< 2 {
                await controller.test_requestApproval(
                    clientID: "external-test-client", principal: launcher,
                    approve: { events.decide("allowed") }, deny: { events.decide("denied") }
                )
            }
            await controller.resolvePendingApproval(allow: true, generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["allowed", "allowed"])
            await controller.test_requestApproval(
                clientID: "different-self-reported-name", principal: launcher,
                approve: { events.decide("reconnected") }, deny: { events.decide("denied") }
            )
            XCTAssertEqual(events.decisions.last, "reconnected")
            XCTAssertEqual(events.generations.count, 1)
            await controller.test_requestApproval(
                clientID: "external-test-client", principal: principal(start: 2),
                approve: {}, deny: {}
            )
            XCTAssertEqual(events.generations.count, 2)
            await controller.resolvePendingApproval(allow: false, generation: events.generations[1])
        }

        func testStrictDenialSurvivesDefaultApprovalModeChangeUntilCooldownEnds() async throws {
            let suite = "MCPConnectionAdmissionTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let strict = AdmissionLiveness()
            let clock = AdmissionClock()
            let events = AdmissionEvents()
            let controller = ServerController(
                installNetworkCallbacks: false, approvalDefaults: defaults,
                strictConnectionApprovalEnabled: { strict.isLive },
                monotonicNow: { clock.now }, processIsCurrent: { _ in true }
            )
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            func reconnect() async {
                await controller.test_requestApproval(
                    clientID: "antigravity-client", principal: principal(),
                    approve: { events.decide("allowed") }, deny: { events.decide("denied") }
                )
            }
            await reconnect()
            let first = try XCTUnwrap(events.generations.first)
            await reconnect()
            strict.close()
            await controller.resolvePendingApproval(allow: false, generation: first)
            clock.advance(59)
            await reconnect()
            XCTAssertEqual(events.decisions, ["denied", "denied", "denied"])
            clock.advance(2)
            await reconnect()
            XCTAssertEqual(events.decisions.last, "allowed")
            XCTAssertEqual(events.generations, [first])
        }

        func testRemovedAntigravityDefaultStaysRemovedAcrossRestart() async throws {
            let suite = "MCPConnectionAdmissionTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let client = "antigravity-client"
            defaults.set([client, "my-client"], forKey: "mcp.alwaysAllowedClients")
            let controller = ServerController(installNetworkCallbacks: false, approvalDefaults: defaults)
            XCTAssertFalse(ServerController.isBuiltInAlwaysAllowedClient(client), "The dashboard needs to offer Remove")
            await controller.setAlwaysAllowed(clientID: client, allowed: false)
            let restarted = ServerController(
                installNetworkCallbacks: false, approvalDefaults: defaults, strictConnectionApprovalEnabled: { false }
            )
            let names = await restarted.alwaysAllowedClientIDs()
            XCTAssertFalse(names.contains(client))
            XCTAssertTrue(names.contains("my-client"))
            let events = AdmissionEvents()
            await restarted.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            await restarted.test_requestApproval(clientID: client, approve: { events.decide("allowed") }, deny: {})
            let generation = try XCTUnwrap(events.generations.first)
            XCTAssertTrue(events.decisions.isEmpty)
            await restarted.resolvePendingApproval(allow: true, generation: generation, alwaysAllow: true)
            let restored = await restarted.alwaysAllowedClientIDs()
            XCTAssertTrue(restored.contains(client))
            XCTAssertEqual(events.decisions, ["allowed"])
        }

        func testDenialCooldownDrainsQueuedRetriesAndDoesNotSlide() async {
            let clock = AdmissionClock()
            let controller = ServerController(
                installNetworkCallbacks: false, monotonicNow: { clock.now }, processIsCurrent: { _ in true }
            )
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            for _ in 0 ..< 2 {
                await controller.test_requestApproval(
                    clientID: "same-name", principal: principal(),
                    approve: { events.decide("allowed") }, deny: { events.decide("denied") }
                )
            }
            await controller.resolvePendingApproval(allow: false, generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["denied", "denied"])
            clock.advance(59)
            await controller.test_requestApproval(
                clientID: "same-name", principal: principal(),
                approve: {}, deny: { events.decide("cooldown") }
            )
            XCTAssertEqual(events.decisions.last, "cooldown")
            XCTAssertEqual(events.generations.count, 1)
            clock.advance(2)
            await controller.test_requestApproval(clientID: "same-name", principal: principal(), approve: {}, deny: {})
            XCTAssertEqual(events.generations.count, 2)
            await controller.resolvePendingApproval(allow: false, generation: events.generations[1])
            await controller.test_requestApproval(
                clientID: "same-name", principal: principal(pid: 401), approve: {}, deny: {}
            )
            XCTAssertEqual(events.generations.count, 3)
            await controller.resolvePendingApproval(allow: false, generation: events.generations[2])
        }

        func testBundledHelperUsesImmediateParentButUnverifiedPeerCannot() {
            let launcher = principal()
            let helper = principal(pid: 500, parent: launcher.pid)
            let replacement = principal(pid: 501, parent: launcher.pid)
            let processes = [launcher.pid: launcher, helper.pid: helper, replacement.pid: replacement]
            XCTAssertEqual(MCPApprovalProcessIdentity.resolve(peerPID: helper.pid, bundledHelper: true, read: { processes[$0] }), launcher)
            XCTAssertEqual(MCPApprovalProcessIdentity.resolve(peerPID: replacement.pid, bundledHelper: true, read: { processes[$0] }), launcher)
            XCTAssertEqual(MCPApprovalProcessIdentity.resolve(peerPID: helper.pid, bundledHelper: false, read: { processes[$0] }), helper)
            XCTAssertNil(MCPApprovalProcessIdentity.resolve(peerPID: 999, bundledHelper: true, read: { processes[$0] }))
            XCTAssertNil(MCPApprovalProcessIdentity.resolve(peerPID: helper.pid, bundledHelper: true, read: { $0 == helper.pid ? helper : nil }))
            var reads = 0
            XCTAssertNil(MCPApprovalProcessIdentity.resolve(peerPID: helper.pid, bundledHelper: true, read: {
                reads += 1
                return reads == 3 ? replacement : processes[$0]
            }))
        }

        func testCapacityRetiresDeadEntriesBeforeLongLivedLauncherConsent() async throws {
            let lifetimes = AdmissionLiveness()
            let controller = ServerController(
                installNetworkCallbacks: false,
                processIsCurrent: { $0.pid == 400 || $0.pid == 656 || lifetimes.isLive }
            )
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            for pid in Int32(400) ..< Int32(656) {
                await controller.test_requestApproval(clientID: "client", principal: principal(pid: pid), approve: {}, deny: {})
                let generation = try XCTUnwrap(events.generations.last)
                await controller.resolvePendingApproval(allow: true, generation: generation)
            }
            lifetimes.close()
            await controller.test_requestApproval(clientID: "client", principal: principal(pid: 656), approve: {}, deny: {})
            let generation = try XCTUnwrap(events.generations.last)
            await controller.resolvePendingApproval(allow: true, generation: generation)
            await controller.test_requestApproval(
                clientID: "long-lived-client", principal: principal(),
                approve: { events.decide("remembered") }, deny: { events.decide("denied") }
            )
            XCTAssertEqual(events.generations.count, 257)
            XCTAssertEqual(events.decisions, ["remembered"])
        }

        func testApprovalQueueIsBoundedAndResolvesOverflow() async {
            let controller = ServerController(installNetworkCallbacks: false)
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            for _ in 0 ..< 33 {
                await controller.test_requestApproval(clientID: "peer", approve: {}, deny: { events.decide("denied") })
            }
            XCTAssertEqual(events.generations.count, 1)
            XCTAssertEqual(events.decisions, ["denied"])
            for index in 0 ..< 32 {
                await controller.resolvePendingApproval(allow: false, generation: events.generations[index])
            }
            XCTAssertEqual(events.decisions.count, 33)
        }

        func testVanishedHelperRetainsConsentForLiveLauncherButCannotUseDeadConnection() async {
            let controller = ServerController(installNetworkCallbacks: false, processIsCurrent: { _ in true })
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            await controller.test_requestApproval(
                clientID: "external", principal: principal(), validate: { false },
                approve: { events.decide("unexpected") }, deny: { events.decide("gone") }
            )
            await controller.test_requestApproval(
                clientID: "external", principal: principal(),
                approve: { events.decide("allowed") }, deny: { events.decide("denied") }
            )
            await controller.resolvePendingApproval(allow: true, generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["gone", "allowed"])
            XCTAssertEqual(events.generations.count, 1)
            await controller.test_requestApproval(
                clientID: "external", principal: principal(), validate: { false },
                approve: { events.decide("unexpected") }, deny: { events.decide("rejected") }
            )
            XCTAssertEqual(events.decisions, ["gone", "allowed", "rejected"])
            XCTAssertEqual(events.generations.count, 1)
        }

        /// Avoid blocking Process.waitUntilExit across actor hops and bound cleanup.
        /// The exact mechanism of the CI hang was not identified.
        private func withAdmissionChild(_ operation: (ChildProcessExitObserver) async throws -> Void) async throws {
            let process = try ProcessLauncher.spawn(
                command: "/bin/sleep", arguments: ["60"], environment: [:], workingDirectory: nil, purpose: .tool
            )
            let child = ChildProcessExitObserver.observe(pid: process.pid)
            process.stdin?.closeFile()
            process.stdout.closeFile()
            process.stderr.closeFile()
            do {
                try await operation(child)
            } catch {
                _ = await stopAdmissionChild(child)
                throw error
            }
            _ = await stopAdmissionChild(child)
        }

        private func stopAdmissionChild(_ child: ChildProcessExitObserver) async -> Bool {
            // The observer owns reaping and closes signaling before PID reuse.
            // Repeated cleanup after an explicit stop is therefore safe.
            _ = child.signalRootProcessFamilyIfUnreaped(processGroupID: nil, signal: SIGKILL)
            let outcome = await child.wait(timeout: 5)
            let expected = ChildProcessExitObserver.Outcome.exited(.uncaughtSignal(signal: SIGKILL))
            XCTAssertEqual(outcome, expected, "Synthetic admission child exit/cleanup was not confirmed within five seconds")
            return outcome == expected
        }

        /// Uses real OS child lifetimes to exercise process resolution and consent;
        /// bundled-executable verification and the MCP socket path are separate boundaries.
        func testRealChildRespawnsShareLauncherConsentEvenAfterPromptingChildExits() async throws {
            for allow in [true, false] {
                let controller = ServerController(installNetworkCallbacks: false)
                let events = AdmissionEvents()
                await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
                try await withAdmissionChild { first in
                    let firstPID = first.pid
                    let firstPeer = try XCTUnwrap(MCPApprovalProcessIdentity.read(pid: firstPID))
                    let launcher = try XCTUnwrap(MCPApprovalProcessIdentity.resolve(peerPID: firstPID, bundledHelper: true))
                    XCTAssertEqual(launcher.pid, getpid())
                    await controller.test_requestApproval(
                        clientID: "external-test-client", principal: launcher,
                        validate: { MCPApprovalProcessIdentity.read(pid: firstPID) == firstPeer },
                        isConnectionLive: { MCPApprovalProcessIdentity.read(pid: firstPID) == firstPeer },
                        approve: { events.decide("unexpected") }, deny: { events.decide("old-helper-denied") }
                    )
                    guard await stopAdmissionChild(first) else { return }
                    try await withAdmissionChild { second in
                        let secondPID = second.pid
                        let secondPeer = try XCTUnwrap(MCPApprovalProcessIdentity.read(pid: secondPID))
                        let secondLauncher = try XCTUnwrap(MCPApprovalProcessIdentity.resolve(peerPID: secondPID, bundledHelper: true))
                        XCTAssertEqual(secondLauncher, launcher)
                        await controller.test_requestApproval(
                            clientID: "external-test-client", principal: secondLauncher,
                            validate: { MCPApprovalProcessIdentity.read(pid: secondPID) == secondPeer },
                            isConnectionLive: { MCPApprovalProcessIdentity.read(pid: secondPID) == secondPeer },
                            approve: { events.decide("new-helper-allowed") }, deny: { events.decide("new-helper-denied") }
                        )
                        await controller.resolvePendingApproval(allow: allow, generation: events.generations[0])
                        XCTAssertEqual(events.generations.count, 1)
                        XCTAssertEqual(events.decisions, ["old-helper-denied", allow ? "new-helper-allowed" : "new-helper-denied"])
                    }
                }
            }
        }

        func testClosedQueuedConnectionNeverPresentsAnotherDialog() async {
            let controller = ServerController(installNetworkCallbacks: false)
            let events = AdmissionEvents()
            let liveness = AdmissionLiveness()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            await controller.test_requestApproval(clientID: "active", approve: { events.decide("active") }, deny: {})
            await controller.test_requestApproval(
                clientID: "closed", isConnectionLive: { liveness.isLive },
                approve: { events.decide("unexpected") }, deny: { events.decide("closed") }
            )
            liveness.close()
            await controller.resolvePendingApproval(allow: true, generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["active", "closed"])
            XCTAssertEqual(events.generations.count, 1)
            await controller.test_requestApproval(
                clientID: "already-closed", isConnectionLive: { false }, approve: {}, deny: { events.decide("discarded") }
            )
            XCTAssertEqual(events.decisions.last, "discarded")
            XCTAssertEqual(events.generations.count, 1)
        }

        func testUnverifiedTimeoutDrainsOnlySameNameUnverifiedRequests() async {
            let controller = ServerController(installNetworkCallbacks: false)
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            for _ in 0 ..< 2 {
                await controller.test_requestApproval(clientID: "unknown", approve: {}, deny: { events.decide("timed-out") })
            }
            await controller.test_requestApproval(clientID: "other", approve: {}, deny: { events.decide("other") })
            await controller.test_timeoutApproval(generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["timed-out", "timed-out"])
            XCTAssertEqual(events.generations.count, 2)
            await controller.resolvePendingApproval(allow: false, generation: events.generations[1])
        }

        func testTimeoutCreatesCooldownAndDrainsOnlyMatchingProcess() async {
            let controller = ServerController(installNetworkCallbacks: false, processIsCurrent: { _ in true })
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            for _ in 0 ..< 2 {
                await controller.test_requestApproval(
                    clientID: "external", principal: principal(), approve: {}, deny: { events.decide("timeout") }
                )
            }
            await controller.test_requestApproval(
                clientID: "external", principal: principal(pid: 401), approve: {}, deny: { events.decide("other") }
            )
            await controller.test_timeoutApproval(generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["timeout", "timeout"])
            XCTAssertEqual(events.generations.count, 2)
            await controller.test_timeoutApproval(generation: events.generations[0])
            XCTAssertEqual(events.decisions.count, 2)
            await controller.resolvePendingApproval(allow: false, generation: events.generations[1])
        }

        func testProcessIdentityComesFromKernelAndDoesNotDependOnLauncherAncestry() throws {
            let observed = try XCTUnwrap(MCPApprovalProcessIdentity.read(pid: getpid()))
            XCTAssertEqual(observed.pid, getpid())
            XCTAssertEqual(observed.effectiveUID, geteuid())
            XCTAssertGreaterThan(observed.startSeconds, 0)
            XCTAssertFalse(observed.executablePath.isEmpty)
            XCTAssertEqual(principal(), principal(parent: 999))
            XCTAssertEqual(Set([principal(), principal(parent: 999)]).count, 1)
        }

        func testBundledHelperAdmissionStillRequiresExecutableVerification() {
            let names = [
                "claude-code", "codex-mcp-client", "gemini-cli-mcp-client",
                "opencode", "cursor", "cursor-mcp-client", "claude-ai",
                "Claude Code 2", "cursor-custom", "previously-approved-client",
                "RepoPrompt CLI", "RepoPrompt CLI Debug"
            ]
            for name in names {
                XCTAssertFalse(ServerController.canAutomaticallyApprove(clientName: name, bundledCLI: false), name)
            }
            XCTAssertTrue(ServerController.canAutomaticallyApprove(clientName: "RepoPrompt CLI", bundledCLI: true))
            XCTAssertTrue(ServerController.canAutomaticallyApprove(clientName: "RepoPrompt CLI Debug", bundledCLI: true))
            XCTAssertFalse(ServerController.canAutomaticallyApprove(clientName: "cursor", bundledCLI: true))
            XCTAssertFalse(ServerController.canSaveAlwaysAllowed(clientName: "RepoPrompt CLI"))
            XCTAssertFalse(ServerController.isBuiltInAlwaysAllowedClient("RepoPrompt CLI Debug"))
            XCTAssertTrue(ServerController.canSaveAlwaysAllowed(clientName: "external-test-client"))
            XCTAssertTrue(ServerController.isBuiltInAlwaysAllowedClient("cursor"))
        }

        func testLegacyNamesArePreservedAndCannotBypassBundledHelperVerification() throws {
            let suite = "MCPConnectionAdmissionTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let names = ["previously-approved-client", "RepoPrompt CLI", "cursor-custom"]
            defaults.set(names, forKey: "mcp.alwaysAllowedClients")
            XCTAssertEqual(ServerController.loadLegacyClientNames(defaults: defaults), Set(names))
            XCTAssertEqual(defaults.stringArray(forKey: "mcp.alwaysAllowedClients"), names)
            for name in names {
                XCTAssertFalse(ServerController.canAutomaticallyApprove(clientName: name, bundledCLI: false))
            }
        }

        func testStrictModeCannotSaveAlwaysAllowAndStaleResponseCannotSaveSuccessorName() async throws {
            for strict in [true, false] {
                let suite = "MCPConnectionAdmissionTests.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let controller = ServerController(
                    installNetworkCallbacks: false, approvalDefaults: defaults,
                    strictConnectionApprovalEnabled: { strict }
                )
                let events = AdmissionEvents()
                await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
                for name in ["first", "second"] {
                    await controller.test_requestApproval(
                        clientID: name, approve: { events.decide(name) }, deny: {}
                    )
                }
                let first = try XCTUnwrap(events.generations.first)
                await controller.resolvePendingApproval(allow: true, generation: first, alwaysAllow: true)
                await controller.resolvePendingApproval(allow: true, generation: first, alwaysAllow: true)
                XCTAssertEqual(defaults.stringArray(forKey: "mcp.alwaysAllowedClients") ?? [], strict ? [] : ["first"])
                XCTAssertEqual(events.decisions, ["first"])
                await controller.resolvePendingApproval(allow: false, generation: events.generations[1])
            }
        }

        func testAlwaysAllowCannotPersistForClosedAnonymousConnectionOrExitedProcess() async throws {
            for (hasPrincipal, connectionIsValid) in [(false, false), (true, false), (true, true)] {
                let suite = "MCPConnectionAdmissionTests.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let process = AdmissionLiveness()
                let controller = ServerController(
                    installNetworkCallbacks: false, approvalDefaults: defaults,
                    strictConnectionApprovalEnabled: { false }, processIsCurrent: { _ in process.isLive }
                )
                let events = AdmissionEvents()
                await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
                await controller.test_requestApproval(
                    clientID: "external-test-client", principal: hasPrincipal ? principal() : nil,
                    validate: { connectionIsValid },
                    approve: { events.decide("allowed") }, deny: { events.decide("denied") }
                )
                let generation = try XCTUnwrap(events.generations.first)
                process.close()
                await controller.resolvePendingApproval(allow: true, generation: generation, alwaysAllow: true)
                XCTAssertEqual(defaults.stringArray(forKey: "mcp.alwaysAllowedClients") ?? [], [])
                XCTAssertEqual(events.decisions, ["denied"])
            }
        }

        func testOneTimeApprovalDoesNotTransferToSameNamePeerOrStaleResponse() async {
            let controller = ServerController(installNetworkCallbacks: false)
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            await controller.test_requestApproval(
                clientID: "same-name", approve: { events.decide("first-allowed") }, deny: { events.decide("first-denied") }
            )
            await controller.test_requestApproval(
                clientID: "same-name", approve: { events.decide("second-allowed") }, deny: { events.decide("second-denied") }
            )
            XCTAssertEqual(events.generations.count, 1)
            let first = events.generations[0]
            await controller.resolvePendingApproval(allow: true, generation: first)
            XCTAssertEqual(events.decisions, ["first-allowed"])
            XCTAssertEqual(events.generations.count, 2)
            let second = events.generations[1]
            XCTAssertNotEqual(first, second)
            await controller.resolvePendingApproval(allow: true, generation: first)
            XCTAssertEqual(events.decisions, ["first-allowed"])
            await controller.resolvePendingApproval(allow: true, generation: second)
            XCTAssertEqual(events.decisions, ["first-allowed", "second-allowed"])
        }

        @MainActor
        func testApprovalAttentionRetriesWhenAppResignsActive() async {
            let manager = makeApprovalAttentionManager()
            let service = MCPService(controller: ServerController(installNetworkCallbacks: false))
            await service.setPendingApprovalForTesting("external-test-client", generation: 1)
            var requests = 0

            // No eligible host, but AppKit will ignore attention until the app resigns active.
            manager.updateMCPApprovalAttention(service: service, isAppActive: true) { requests += 1 }
            XCTAssertEqual(requests, 0)
            manager.updateMCPApprovalAttention(service: service, isAppActive: false) { requests += 1 }
            manager.updateMCPApprovalAttention(service: service, isAppActive: false) { requests += 1 }
            XCTAssertEqual(requests, 1)

            await service.setPendingApprovalForTesting("external-test-client", generation: 2)
            manager.updateMCPApprovalAttention(service: service, isAppActive: false) { requests += 1 }
            XCTAssertEqual(requests, 2)
        }

        @MainActor
        func testApprovalAttentionDoesNotDependOnWindowRegistration() async {
            let manager = makeApprovalAttentionManager()
            let service = MCPService(controller: ServerController(installNetworkCallbacks: false))
            await service.setPendingApprovalForTesting("external-test-client", generation: 1)
            XCTAssertTrue(manager.allWindows.isEmpty)

            var requests = 0
            manager.updateMCPApprovalAttention(service: service, isAppActive: false) { requests += 1 }
            XCTAssertEqual(requests, 1)
        }

        @MainActor
        func testDeferredApprovalAttentionDoesNotFireAfterApprovalClears() async {
            let manager = makeApprovalAttentionManager()
            let service = MCPService(controller: ServerController(installNetworkCallbacks: false))
            await service.setPendingApprovalForTesting("external-test-client", generation: 1)
            manager.updateMCPApprovalAttention(service: service, isAppActive: true) { XCTFail("App is active") }
            await service.clearPendingApproval(generation: 1)
            manager.updateMCPApprovalAttention(service: service, isAppActive: false) { XCTFail("Approval already cleared") }
        }

        @MainActor
        private func makeApprovalAttentionManager() -> WindowStatesManager {
            WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        }

        @MainActor
        func testApprovalPersistenceChoiceIsScopedToItsGeneration() {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            manager.setMCPApprovalAlwaysAllow(false, generation: 1)
            XCTAssertEqual(manager.mcpApprovalSessionOnlyGeneration, 1)
            manager.setMCPApprovalAlwaysAllow(false, generation: 2)
            manager.setMCPApprovalAlwaysAllow(true, generation: 1)
            manager.setMCPApprovalAlwaysAllow(false, generation: 1)
            XCTAssertEqual(manager.mcpApprovalSessionOnlyGeneration, 2)
            manager.setMCPApprovalAlwaysAllow(true, generation: 2)
            XCTAssertNil(manager.mcpApprovalSessionOnlyGeneration)
        }

        func testTwoWindowServiceResponsesCannotResolveSuccessorGeneration() async throws {
            let controller = ServerController(installNetworkCallbacks: false)
            let service = MCPService(
                controller: controller,
                hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {}
            )
            let (windowA, streamA) = await service.subscribeToStateUpdates()
            let (windowB, streamB) = await service.subscribeToStateUpdates()
            let events = AdmissionEvents()
            await controller.setApprovalCallback { name, generation, executablePath in
                await service.setPendingApprovalForTesting(name, generation: generation, executablePath: executablePath)
                events.prompt(generation)
            }
            for peer in ["first", "second"] {
                await controller.test_requestApproval(
                    clientID: "same-name", approve: { events.decide("\(peer)-allowed") }, deny: { events.decide("\(peer)-denied") }
                )
            }
            // Init may have installed the equivalent production callback. Read the generations
            // from the service streams themselves, just as two windows do.
            var iteratorA = streamA.makeAsyncIterator()
            _ = await iteratorA.next() // seed
            let nextFirstSnapshot = await iteratorA.next()
            let firstSnapshot = try XCTUnwrap(nextFirstSnapshot)
            let first = try XCTUnwrap(firstSnapshot.pendingApprovalGeneration)
            let initialHost = await WindowStatesManager.selectMCPApprovalHost(
                eligibleWindowIDs: [1, 2, 3], keyWindowID: 1, mainWindowID: 2
            )
            XCTAssertEqual([1, 2, 3].filter { $0 == initialHost }, [1])
            let replacementHost = await WindowStatesManager.selectMCPApprovalHost(
                eligibleWindowIDs: [2, 3], keyWindowID: 1, mainWindowID: nil
            )
            XCTAssertEqual([2, 3].filter { $0 == replacementHost }, [3])
            let (replacement, replacementStream) = await service.subscribeToStateUpdates()
            var replacementIterator = replacementStream.makeAsyncIterator()
            let survivingSnapshot = await replacementIterator.next()
            XCTAssertEqual(survivingSnapshot?.pendingApprovalGeneration, first)
            await service.unsubscribeFromStateUpdates(id: replacement)
            await service.continuePendingApproval(allow: true, generation: first)
            _ = await iteratorA.next() // clear before successor
            let nextSecondSnapshot = await iteratorA.next()
            let secondSnapshot = try XCTUnwrap(nextSecondSnapshot)
            let second = try XCTUnwrap(secondSnapshot.pendingApprovalGeneration)
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(secondSnapshot.pendingClientID, "same-name")
            await service.updateDiagnostics(MCPDiagnostics())
            // A delayed second-window click cannot clear or resolve the successor.
            await service.continuePendingApproval(allow: false, generation: first)
            XCTAssertEqual(events.decisions, ["first-allowed"])
            await service.continuePendingApproval(allow: false, generation: second)
            XCTAssertEqual(events.decisions, ["first-allowed", "second-denied"])
            // Publish a known diagnostic before finishing the streams, without relying
            // on when the controller's unawaited denial diagnostic happens to run.
            let marker = MCPDiagnostics(
                issue: .lastClientApprovalDenied(clientID: "same-name"),
                listenerStateDescription: "controlled approval diagnostic"
            )
            await service.updateDiagnostics(marker)
            await service.unsubscribeFromStateUpdates(id: windowA)
            await service.unsubscribeFromStateUpdates(id: windowB)
            var snapshotsB: [MCPService.Snapshot] = []
            for await snapshot in streamB {
                snapshotsB.append(snapshot)
            }
            // Diagnostics also publish snapshots; compare approval transitions, not notification counts.
            let approvalTransitions = snapshotsB.reduce(into: [MCPService.Snapshot]()) { transitions, snapshot in
                if let previous = transitions.last,
                   previous.pendingApprovalGeneration == snapshot.pendingApprovalGeneration,
                   previous.pendingClientID == snapshot.pendingClientID,
                   previous.pendingApprovalExecutablePath == snapshot.pendingApprovalExecutablePath
                { return }
                transitions.append(snapshot)
            }
            XCTAssertEqual(approvalTransitions.map(\.pendingApprovalGeneration), [nil, first, nil, second, nil])
            XCTAssertEqual(approvalTransitions.map(\.pendingClientID), [nil, "same-name", nil, "same-name", nil])
            XCTAssertEqual(approvalTransitions.map(\.pendingApprovalExecutablePath), [nil, nil, nil, nil, nil])
            // Diagnostic snapshots may also occur while the successor is pending. Start
            // the suffix after its final clear, rather than assuming five publications.
            let lastPendingIndex = try XCTUnwrap(snapshotsB.lastIndex { $0.pendingApprovalGeneration == second })
            let approvalSuffix = snapshotsB.dropFirst(lastPendingIndex + 2)
            _ = try XCTUnwrap(approvalSuffix.first { $0.diagnostics == marker })
            for snapshot in approvalSuffix {
                XCTAssertNil(snapshot.pendingClientID)
                XCTAssertNil(snapshot.pendingApprovalGeneration)
                XCTAssertNil(snapshot.pendingApprovalExecutablePath)
                XCTAssertNotEqual(snapshot.diagnostics, MCPDiagnostics(), "only diagnostic publications may follow the final clear")
            }
        }

        func testExplicitDenialRemainsConnectionSpecific() async {
            let controller = ServerController(installNetworkCallbacks: false)
            let events = AdmissionEvents()
            await controller.setApprovalCallback { _, generation, _ in events.prompt(generation) }
            for peer in ["first", "second"] {
                await controller.test_requestApproval(
                    clientID: "same-name", approve: { events.decide("\(peer)-allowed") }, deny: { events.decide("\(peer)-denied") }
                )
            }
            await controller.resolvePendingApproval(allow: false, generation: events.generations[0])
            XCTAssertEqual(events.decisions, ["first-denied"])
            await controller.resolvePendingApproval(allow: true, generation: events.generations[1])
            XCTAssertEqual(events.decisions, ["first-denied", "second-allowed"])
        }
    }

    private final class AdmissionLiveness: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var isLive: Bool {
            lock.withLock { value }
        }

        func close() {
            lock.withLock { value = false }
        }
    }

    private final class AdmissionClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 0
        var now: TimeInterval {
            lock.withLock { value }
        }

        func advance(_ seconds: TimeInterval) {
            lock.withLock { value += seconds }
        }
    }

    private final class AdmissionEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var storedGenerations: [UInt64] = []
        private var storedDecisions: [String] = []

        var generations: [UInt64] {
            lock.withLock { storedGenerations }
        }

        var decisions: [String] {
            lock.withLock { storedDecisions }
        }

        func prompt(_ generation: UInt64) {
            lock.withLock { storedGenerations.append(generation) }
        }

        func decide(_ decision: String) {
            lock.withLock { storedDecisions.append(decision) }
        }
    }

    /// Isolated socket-level coverage: real MCP initialize, kernel peer credentials,
    /// production admission/identity/liveness, and connection removal. No app launch.
    final class MCPConnectionApprovalTransportTests: XCTestCase {
        func testAlwaysAllowPersistsAcrossReconnectAndControllerRestart() async throws {
            try await exerciseReconnectAndRestart(strict: false, clientName: "external-test-client")
        }

        func testBuiltInNamesAreAllowedByDefault() async throws {
            try await exerciseReconnectAndRestart(strict: false, clientName: "cursor", builtIn: true)
        }

        func testStrictModeIgnoresSavedNamesAndResetsOnRestart() async throws {
            try await exerciseReconnectAndRestart(strict: true, clientName: "external-test-client")
        }

        func testStrictModeKeepsExplicitGlobalAutoApprove() async throws {
            try await exerciseReconnectAndRestart(strict: true, clientName: "external-test-client", autoApproveAll: true)
        }

        func testStrictModeAlsoPromptsForBuiltInNames() async throws {
            try await exerciseReconnectAndRestart(strict: true, clientName: "cursor")
        }

        func testAntigravityIsAllowedByDefaultWithoutChangingSavedNames() async throws {
            try await exerciseReconnectAndRestart(strict: false, clientName: "antigravity-client", builtIn: true)
        }

        func testAntigravityPromptsInStrictModeEvenWhenSaved() async throws {
            try await exerciseReconnectAndRestart(strict: true, clientName: "antigravity-client", builtIn: true)
        }

        private func exerciseReconnectAndRestart(
            strict: Bool, clientName: String, autoApproveAll: Bool = false, builtIn: Bool = false
        ) async throws {
            let suite = "MCPConnectionApprovalTransportTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            // Strict runs start with a saved name that default mode would honor.
            let savedNames = strict ? [clientName, "saved-custom-client"] : ["saved-custom-client"]
            defaults.set(savedNames, forKey: "mcp.alwaysAllowedClients")
            defaults.set(autoApproveAll, forKey: "mcpAutoApproveAllClients")
            let events = ApprovalEvents()
            // New owners model a RepoPrompt restart: only the same defaults survive.
            for _ in 0 ..< 2 {
                let network = ServerNetworkManager()
                let controller = ServerController(
                    networkManager: network, installNetworkCallbacks: false,
                    approvalDefaults: defaults, strictConnectionApprovalEnabled: { strict }
                )
                await controller.setApprovalCallback { [weak controller] name, generation, _ in
                    XCTAssertEqual(name, clientName)
                    events.prompt(generation)
                    await controller?.resolvePendingApproval(allow: true, generation: generation, alwaysAllow: true)
                }
                for _ in 0 ..< 2 {
                    let connection = try await makeConnection(network: network, controller: controller, clientName: clientName)
                    do {
                        _ = try await connection.client.connect(transport: connection.transport)
                    } catch {
                        await connection.close()
                        await network.stop()
                        throw error
                    }
                    await connection.close()
                }
                await controller.setApprovalCallback { _, _, _ in }
                await network.stop()
            }
            let expectedPrompts = autoApproveAll ? 0 : (strict ? 2 : (builtIn ? 0 : 1))
            XCTAssertEqual(events.generations.count, expectedPrompts)
            let expectedSavedNames = !strict && !builtIn && !autoApproveAll ? savedNames + [clientName] : savedNames
            XCTAssertEqual(defaults.stringArray(forKey: "mcp.alwaysAllowedClients")?.sorted(), expectedSavedNames.sorted())
        }

        func testAllowSurvivesSocketCloseBeforeClickAndAdmitsReconnectWithoutPrompt() async throws {
            try await exerciseDecisionAfterSocketCloses(allow: true)
        }

        func testDenySurvivesSocketCloseBeforeClickAndRejectsReconnectWithoutPrompt() async throws {
            try await exerciseDecisionAfterSocketCloses(allow: false)
        }

        func testAlwaysAllowSurvivesSocketCloseBeforeClickAndControllerRestart() async throws {
            try await exerciseDecisionAfterSocketCloses(allow: true, strict: false, alwaysAllow: true)
        }

        func testStrictDenialReleasesDefaultClientSlotAfterRelaxingApproval() async throws {
            try await exerciseDecisionAfterSocketCloses(allow: false, relaxAfterDenial: true)
        }

        private func exerciseDecisionAfterSocketCloses(
            allow: Bool, strict: Bool = true, alwaysAllow: Bool = false, relaxAfterDenial: Bool = false
        ) async throws {
            let suite = "MCPConnectionApprovalTransportTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let network = ServerNetworkManager()
            let clientName = relaxAfterDenial ? "antigravity-client" : "external-test-client"
            let strictMode = AdmissionLiveness()
            let controller = ServerController(
                networkManager: network, installNetworkCallbacks: false,
                approvalDefaults: defaults, strictConnectionApprovalEnabled: { strict && strictMode.isLive }
            )
            let autoApprove = await controller.getAutoApproveAllClients()
            XCTAssertFalse(autoApprove, "This regression must exercise manual approval, not the global bypass")
            let prompted = expectation(description: "External initialize requests manual approval")
            let events = ApprovalEvents()
            await controller.setApprovalCallback { [weak controller] name, generation, path in
                XCTAssertEqual(name, clientName)
                XCTAssertEqual(path, MCPApprovalProcessIdentity.read(pid: getpid())?.executablePath)
                events.prompt(generation)
                if events.generations.count == 1 {
                    prompted.fulfill()
                } else {
                    XCTFail("A replacement connection unexpectedly prompted again")
                    await controller?.resolvePendingApproval(allow: false, generation: generation)
                }
            }
            let first = try await makeConnection(network: network, controller: controller, clientName: clientName)
            let initialize = Task { try await first.client.connect(transport: first.transport) }
            await fulfillment(of: [prompted], timeout: 5)
            guard let generation = events.generations.first else {
                initialize.cancel()
                await first.close()
                await network.stop()
                return XCTFail("Production admission never presented an approval")
            }

            // Model a host abandoning initialize while the user is reading the dialog.
            // The OS principal remains alive, but the actual network lifecycle is gone.
            await first.close()
            let firstIsLive = await network.isConnectionLiveForApproval(first.id)
            XCTAssertFalse(firstIsLive)
            await controller.resolvePendingApproval(allow: allow, generation: generation, alwaysAllow: alwaysAllow)
            initialize.cancel()
            _ = await initialize.result
            let removed = await network.debugDirectAdmissionStateForTesting(connectionID: first.id)
            XCTAssertNil(removed.pendingClientID)

            if relaxAfterDenial { strictMode.close() }
            let second = try await makeConnection(network: network, controller: controller, clientName: clientName)
            do {
                do {
                    _ = try await second.client.connect(transport: second.transport)
                    XCTAssertTrue(allow, "A remembered denial must reject the replacement connection")
                } catch {
                    if allow { throw error }
                }
                XCTAssertEqual(events.generations.count, 1, "Replacement sockets from the same process must not prompt again")
                if !allow {
                    let rejectedID = second.id
                    try await AsyncTestWait.waitUntil("denied socket released its lifecycle") {
                        await network.debugDirectAdmissionStateForTesting(connectionID: rejectedID).connectionLifecycleGeneration == nil
                    }
                    let deniedIsLive = await network.isConnectionLiveForApproval(second.id)
                    let denied = await network.debugDirectAdmissionStateForTesting(connectionID: second.id)
                    XCTAssertFalse(deniedIsLive)
                    XCTAssertNil(denied.indexedClientID)
                    XCTAssertTrue(denied.activeClientIDs.isEmpty)
                    XCTAssertNil(denied.pendingClientID, "Cooldown rejection must release the reserved admission slot")
                }
            } catch {
                await second.close()
                await controller.setApprovalCallback { _, _, _ in }
                await network.stop()
                throw error
            }
            await second.close()
            await controller.setApprovalCallback { _, _, _ in }
            await network.stop()

            let shouldPersist = allow && alwaysAllow && !strict
            XCTAssertEqual(defaults.stringArray(forKey: "mcp.alwaysAllowedClients") ?? [], shouldPersist ? ["external-test-client"] : [])
            guard shouldPersist else { return }

            let restartedNetwork = ServerNetworkManager()
            let restartedController = ServerController(
                networkManager: restartedNetwork, installNetworkCallbacks: false,
                approvalDefaults: defaults, strictConnectionApprovalEnabled: { strict }
            )
            await restartedController.setApprovalCallback { [weak restartedController] _, generation, _ in
                events.prompt(generation)
                XCTFail("Always Allow after socket closure must survive controller recreation")
                await restartedController?.resolvePendingApproval(allow: false, generation: generation)
            }
            let reconnected = try await makeConnection(network: restartedNetwork, controller: restartedController)
            do {
                _ = try await reconnected.client.connect(transport: reconnected.transport)
                XCTAssertEqual(events.generations.count, 1)
            } catch {
                await reconnected.close()
                await restartedNetwork.stop()
                throw error
            }
            await reconnected.close()
            await restartedNetwork.stop()
        }

        private func makeConnection(
            network: ServerNetworkManager,
            controller: ServerController,
            clientName: String = "external-test-client"
        ) async throws -> SocketConnection {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            defer {
                for fd in descriptors where fd >= 0 {
                    Darwin.close(fd)
                }
            }
            var peerPID: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(descriptors[0], SOL_LOCAL, LOCAL_PEERPID, &peerPID, &length) == 0, peerPID > 1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ESRCH)
            }
            XCTAssertEqual(peerPID, getpid())
            let id = UUID()
            let token = UUID().uuidString
            let server = try BootstrapSocketConnectionManager(
                connectionID: id, sessionToken: token, clientPid: Int(peerPID),
                observedKernelPeerPID: Int(peerPID), clientName: clientName,
                purpose: .unknown, codeMapsDisabled: true, connectedFD: descriptors[0], parentManager: network
            )
            descriptors[0] = -1
            let transport = try UnixSocketMCPTransport(connectedFD: descriptors[1], connectionID: id, correlationConnectionID: token)
            descriptors[1] = -1
            await network.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: id, connection: server, pendingClientID: clientName
            )
            _ = await network.debugInstallConnectionLimiterForTesting(connectionID: id)
            do {
                try await server.start { info in
                    await controller.test_authorizeConnection(connectionID: id, clientName: info.name)
                }
            } catch {
                await transport.disconnect()
                await server.stop()
                await network.debugRemoveConnection(id)
                throw error
            }
            return SocketConnection(
                id: id, client: Client(name: clientName, version: "1.0"),
                transport: transport, server: server, network: network
            )
        }

        private struct SocketConnection {
            let id: UUID
            let client: Client
            let transport: UnixSocketMCPTransport
            let server: BootstrapSocketConnectionManager
            let network: ServerNetworkManager

            func close() async {
                await client.disconnect()
                await transport.disconnect()
                await server.stop()
                await network.debugRemoveConnection(id)
            }
        }

        private final class ApprovalEvents: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [UInt64] = []
            var generations: [UInt64] {
                lock.withLock { values }
            }

            func prompt(_ generation: UInt64) {
                lock.withLock { values.append(generation) }
            }
        }
    }
#endif

/// Records what each provider body observed and optionally parks it until released or cancelled.
private actor IndependentRouteProviderProbe {
    struct Entry {
        let waitOrigin: DomainAgentSessionLinkWaitInput?
        let selfOrigin: AgentSelfMCPCallOrigin?
    }

    private let autoRelease: Bool
    private var entries: [String: Entry] = [:]
    private var released: Set<String> = []
    private var cancelled: Set<String> = []
    private var entryWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var releaseWaiters: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]

    init(autoRelease: Bool) {
        self.autoRelease = autoRelease
    }

    func enter(_ key: String, entry: Entry) async throws {
        entries[key] = entry
        entryWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
        guard !autoRelease, !released.contains(key) else {
            try Task.checkCancellation()
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cancelled.insert(key)
                    continuation.resume(throwing: CancellationError())
                } else if released.contains(key) {
                    continuation.resume()
                } else {
                    releaseWaiters[key, default: [:]][waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(key: String, waiterID: UUID) {
        cancelled.insert(key)
        if let continuation = releaseWaiters[key]?.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        }
        if releaseWaiters[key]?.isEmpty == true {
            releaseWaiters.removeValue(forKey: key)
        }
    }

    func waitUntilEntered(_ key: String) async {
        guard entries[key] == nil else { return }
        await withCheckedContinuation { entryWaiters[key, default: []].append($0) }
    }

    func release(_ key: String) {
        released.insert(key)
        releaseWaiters.removeValue(forKey: key)?.values.forEach { $0.resume() }
    }

    func entry(_ key: String) -> Entry? {
        entries[key]
    }

    func wasCancelled(_ key: String) -> Bool {
        cancelled.contains(key)
    }
}

/// Accepts one local composer input after the route's synchronous origin snapshot, so a provider
/// body can prove it received the generation frozen at admission instead of a later one.
@MainActor
private final class LocalInputAfterAdmission {
    private let endpoint: DomainAgentSessionLinkEndpointIdentity
    private(set) var release: Task<Void, Never>?

    init(endpoint: DomainAgentSessionLinkEndpointIdentity) {
        self.endpoint = endpoint
    }

    func acceptOnce() {
        guard release == nil else { return }
        release = AgentSessionLinkRuntimeBridge.shared.acceptLocalInput(for: endpoint)
    }
}

/// Regression coverage for #1896: the independent Agent session route must apply the same
/// run-indexing, receipt-cancellation ownership, and `agent_session_link` wait-origin contract
/// as the physical-window route.
final class MCPIndependentRouteToolExecutionTests: XCTestCase {
    /// Synthetic binder allowlist for generic independent-route filtering coverage. Production
    /// `AgentHostMCPComposition` currently exposes `agent_run` and `agent_manage` (not
    /// `agent_explore`); including `agent_explore` here exercises `.agentExploreControl` filtering
    /// if admitted by a binder.
    private static let hostTools: Set<String> = [
        MCPWindowToolName.agentRun, MCPWindowToolName.agentManage, MCPWindowToolName.agentExplore,
        MCPWindowToolName.agentSessionLink, MCPWindowToolName.git
    ]

    func testRunOwnedPredicateExcludesOnlyExternalControlPlaneTools() {
        for name in [MCPWindowToolName.agentRun, MCPWindowToolName.agentManage, MCPWindowToolName.agentExplore] {
            XCTAssertFalse(MCPToolCapabilities.registersRunOwnedToolExecution(toolName: name), name)
        }
        for name in [MCPWindowToolName.git, MCPWindowToolName.readFile, MCPWindowToolName.agentSessionLink, MCPWindowToolName.history] {
            XCTAssertTrue(MCPToolCapabilities.registersRunOwnedToolExecution(toolName: name), name)
        }
    }

    @MainActor
    func testExternalControlToolsDoNotIndexUnderTheCallerRun() async throws {
        let runtime = try await makeRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let probe = IndependentRouteProviderProbe(autoRelease: false)
            let route = try await registerRoute(
                runtime: runtime, probe: probe, origin: makeOrigin(), validateInvocation: { _, _, _ in true }
            )
            let connectionID = UUID(), runID = UUID()
            let installed = await ServerNetworkManager.shared.installClientConnectionPolicy(
                for: "independent-index-\(UUID())", windowID: route.identity.routeID,
                restrictedTools: [], runID: runID, purpose: .agentModeRun, routingOwner: route
            )
            let cleanup = try XCTUnwrap(installed)
            XCTAssertEqual(route.runRouteBindings.register(
                connectionID: connectionID, runID: runID, windowID: route.identity.routeID, cleanupReceipt: cleanup
            ), .registered(displacedConnectionID: nil))

            let expectations: [(name: String, indexesRun: Bool)] = [
                (MCPWindowToolName.agentRun, false),
                (MCPWindowToolName.agentManage, false),
                (MCPWindowToolName.agentExplore, false),
                (MCPWindowToolName.git, true),
                (MCPWindowToolName.agentSessionLink, true)
            ]
            for (name, indexesRun) in expectations {
                let pending = Task { try await self.invoke(name, route: route, runtime: runtime, connectionID: connectionID) }
                await probe.waitUntilEntered(name)
                XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 1, name)
                XCTAssertEqual(
                    route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID), indexesRun,
                    "\(name) run indexing must match the physical-window route"
                )
                await probe.release(name)
                let value = try await pending.value
                XCTAssertEqual(value, .string(name))
                XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 0, name)
                XCTAssertFalse(route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID), name)
            }
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: cleanup)
        }
    }

    @MainActor
    func testAgentSessionLinkReceivesWaitOriginCapturedBeforeAdmissionAwaits() async throws {
        let runtime = try await makeRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let probe = IndependentRouteProviderProbe(autoRelease: true)
            let origin = makeOrigin()
            let bridge = AgentSessionLinkRuntimeBridge.shared
            // Establish a non-zero generation before dispatch so the provider proves it received
            // the live bridge snapshot rather than a default zero or a post-await generation.
            await bridge.acceptLocalInput(for: origin.endpoint).value
            let admitted = bridge.captureWaitInput(for: origin.endpoint)
            XCTAssertGreaterThan(admitted.generation, 0)

            let laterInput = LocalInputAfterAdmission(endpoint: origin.endpoint)
            let route = try await registerRoute(
                runtime: runtime, probe: probe, origin: origin, validateInvocation: { _, _, _ in
                    await laterInput.acceptOnce()
                    return true
                }
            )

            let value = try await invoke(MCPWindowToolName.agentSessionLink, route: route, runtime: runtime, connectionID: UUID())
            XCTAssertEqual(value, .string(MCPWindowToolName.agentSessionLink))
            XCTAssertNotNil(laterInput.release, "Local input must be accepted after the synchronous snapshot")
            XCTAssertEqual(bridge.captureWaitInput(for: origin.endpoint).generation, admitted.generation + 1)
            let linkEntry = await probe.entry(MCPWindowToolName.agentSessionLink)
            let entry = try XCTUnwrap(linkEntry)
            XCTAssertEqual(entry.waitOrigin, admitted, "The provider must observe the generation frozen at admission")
            XCTAssertEqual(entry.selfOrigin, origin)

            _ = try await invoke(MCPWindowToolName.git, route: route, runtime: runtime, connectionID: UUID())
            let gitEntry = await probe.entry(MCPWindowToolName.git)
            XCTAssertNil(try XCTUnwrap(gitEntry).waitOrigin, "Only agent_session_link carries a wait origin")
            await laterInput.release?.value
        }
    }

    @MainActor
    func testRetiringOriginatingReceiptCancelsUnindexedControlToolWithoutAffectingSuccessor() async throws {
        let runtime = try await makeRuntime()
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
            let probe = IndependentRouteProviderProbe(autoRelease: false)
            let route = try await registerRoute(
                runtime: runtime, probe: probe, origin: makeOrigin(), validateInvocation: { _, _, _ in true }
            )
            let otherRoute = MCPHostRouteResources(
                identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
            )
            addTeardownBlock { await otherRoute.close() }

            let handle = try XCTUnwrap(route.catalogHandle)
            let capturedDispatch = await ServerNetworkManager.shared.captureWindowToolDispatchIdentity(
                windowID: route.identity.routeID, catalogRegistrationHandle: handle
            )
            let dispatch = try XCTUnwrap(capturedDispatch)
            let connectionID = UUID(), runID = UUID()
            let connectionAnchor = NSObject()
            let connectionIdentity = ObjectIdentifier(connectionAnchor)

            let installedA = await ServerNetworkManager.shared.installClientConnectionPolicy(
                for: "independent-receipt-a-\(UUID())", windowID: route.identity.routeID,
                restrictedTools: [], runID: runID, purpose: .agentModeRun, routingOwner: route
            )
            let receiptA = try XCTUnwrap(installedA)
            addTeardownBlock { await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receiptA) }
            XCTAssertEqual(route.runRouteBindings.register(
                connectionID: connectionID, runID: runID, windowID: route.identity.routeID, cleanupReceipt: receiptA
            ), .registered(displacedConnectionID: nil))

            let predecessorArgs: [String: Value] = [
                "probe_key": .string("predecessor"),
                "wait_scope_parent_run_id": .string(runID.uuidString)
            ]
            let predecessorTask = Task {
                try await self.invokeNetwork(
                    MCPWindowToolName.agentRun, route: route, runtime: runtime, connectionID: connectionID,
                    connectionIdentity: connectionIdentity, dispatch: dispatch, runRoutingRegistrationID: receiptA.policyID,
                    arguments: predecessorArgs
                )
            }
            defer { predecessorTask.cancel() }
            await probe.waitUntilEntered("predecessor")
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 1)
            XCTAssertFalse(route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID))
            XCTAssertTrue(route.toolExecutionRuntime.hasActiveChildAgentRunWaits(runID: runID))
            #if DEBUG
                XCTAssertEqual(route.toolExecutionRuntime.waitScopeCount(parentRunID: runID), 1)
            #endif

            // Install a successor registration reusing the same (runID, connectionID, route),
            // matching ACP process-refresh ownership transfer.
            let installedB = await ServerNetworkManager.shared.installClientConnectionPolicy(
                for: "independent-receipt-b-\(UUID())", windowID: route.identity.routeID,
                restrictedTools: [], runID: runID, purpose: .agentModeRun, routingOwner: route
            )
            let receiptB = try XCTUnwrap(installedB)
            addTeardownBlock { await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receiptB) }
            XCTAssertNotEqual(receiptA.policyID, receiptB.policyID)
            XCTAssertTrue(route.runRouteBindings.transferProcessConnection(connectionID, from: receiptA, to: receiptB))

            let successorArgs: [String: Value] = [
                "probe_key": .string("successor"),
                "wait_scope_parent_run_id": .string(runID.uuidString)
            ]
            let successorTask = Task {
                try await self.invokeNetwork(
                    MCPWindowToolName.agentRun, route: route, runtime: runtime, connectionID: connectionID,
                    connectionIdentity: connectionIdentity, dispatch: dispatch, runRoutingRegistrationID: receiptB.policyID,
                    arguments: successorArgs
                )
            }
            defer { successorTask.cancel() }
            await probe.waitUntilEntered("successor")
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 2)
            XCTAssertFalse(route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID))
            #if DEBUG
                XCTAssertEqual(route.toolExecutionRuntime.waitScopeCount(parentRunID: runID), 2)
            #endif

            // Run-wide idle/cancel queries stay strictly keyed on indexedRunID, and a mismatched
            // route owner must never cancel executions on another route's runtime.
            XCTAssertEqual(route.toolExecutionRuntime.cancelActiveToolsForRun(runID: runID, reason: "run_cancel"), 0)
            XCTAssertEqual(otherRoute.toolExecutionRuntime.cancelActiveTools(ownedBy: receiptA, reason: "wrong_route"), 0)
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 2)

            // Retiring receiptA (twice for idempotency) must cancel only predecessor and settle
            // its wait scope, leaving the successor sharing (runID, connectionID) intact.
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receiptA)
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receiptA)
            do {
                _ = try await predecessorTask.value
                XCTFail("Retiring the originating receipt must cancel its in-flight control tool")
            } catch is MCPToolExecutionCancelledError {}
            let predecessorWasCancelled = await probe.wasCancelled("predecessor")
            XCTAssertTrue(predecessorWasCancelled, "Provider task must observe cancellation, not merely unregister bookkeeping")
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 1)
            XCTAssertFalse(route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID))
            XCTAssertTrue(route.toolExecutionRuntime.hasActiveChildAgentRunWaits(runID: runID))
            #if DEBUG
                XCTAssertEqual(route.toolExecutionRuntime.waitScopeCount(parentRunID: runID), 1)
            #endif
            let successorWasCancelled = await probe.wasCancelled("successor")
            XCTAssertFalse(successorWasCancelled, "Predecessor cleanup must not cancel the successor registration")

            await probe.release("successor")
            let successorResult = try await successorTask.value
            XCTAssertEqual(successorResult, .string(MCPWindowToolName.agentRun))
            XCTAssertEqual(route.toolExecutionRuntime.activeExecutionCount, 0)
            XCTAssertFalse(route.toolExecutionRuntime.hasActiveChildAgentRunWaits(runID: runID))
            #if DEBUG
                XCTAssertEqual(route.toolExecutionRuntime.waitScopeCount(parentRunID: runID), 0)
            #endif
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receiptB)
        }
    }

    // MARK: - Fixture

    private func makeOrigin() -> AgentSelfMCPCallOrigin {
        AgentSelfMCPCallOrigin(
            endpoint: DomainAgentSessionLinkEndpointIdentity(
                windowID: Int.random(in: 1_000_000 ... 9_000_000), workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            ),
            runID: UUID(), runAttemptID: UUID()
        )
    }

    private func makeRuntime() async throws -> MCPDomainRuntime {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("independent-route-\(UUID())")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: UUID().uuidString, storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        return runtime
    }

    /// Registers a complete canonical catalog whose provider bodies are probes, bound through the
    /// production independent-route binder the Agent host composition uses.
    @MainActor
    private func registerRoute(
        runtime: MCPDomainRuntime, probe: IndependentRouteProviderProbe, origin: AgentSelfMCPCallOrigin,
        validateInvocation: @escaping MCPToolInvocationValidator
    ) async throws -> MCPHostRouteResources {
        let route = MCPHostRouteResources(
            identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
        )
        addTeardownBlock { await route.close() }
        let service = MCPService(hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {})
        let binder = route.makeToolBinder(
            service: service, validateInvocation: validateInvocation, independentHostTools: Self.hostTools,
            captureIndependentOrigin: { _ in origin },
            captureIndependentWaitInput: { AgentSessionLinkRuntimeBridge.shared.captureWaitInput(for: $0) },
            windowExecution: { _, _, _, _ in throw MCPError.invalidRequest("This Agent route has no presenter") }
        )
        let bindings = try MCPAppToolGroup.orderedToolNames.map { name in
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
            return MCPDomainToolBinding(definition: definition) { [weak route] args in
                let key = args["probe_key"]?.stringValue ?? name
                let scope: AgentRunWaitScopeRegistration? = if let route,
                                                               let parentRunIDString = args["wait_scope_parent_run_id"]?.stringValue,
                                                               let parentRunID = UUID(uuidString: parentRunIDString)
                {
                    await MainActor.run {
                        route.toolExecutionRuntime.beginAgentRunWaitScope(
                            parentRunID: parentRunID,
                            metadata: .init(connectionID: nil, clientName: nil, windowID: route.identity.routeID),
                            sessionIDs: [UUID()],
                            timeoutSeconds: 60
                        )
                    }
                } else {
                    nil
                }
                do {
                    try await probe.enter(key, entry: .init(
                        waitOrigin: AgentSessionLinkWaitCallOrigin.current, selfOrigin: AgentSelfMCPCallOrigin.current
                    ))
                    if let route, let scope {
                        await MainActor.run {
                            route.toolExecutionRuntime.endAgentRunWaitScope(
                                scope.token,
                                completion: .init(
                                    reason: .snapshotReady, result: "ok", winnerSessionID: nil,
                                    pendingSessionIDs: [], errorDescription: nil
                                )
                            )
                        }
                    }
                    return .string(name)
                } catch {
                    if let route, let scope {
                        let reason: AgentRunWaitScopeCompletion.Reason = error is CancellationError ? .cancelled : .error
                        await MainActor.run {
                            route.toolExecutionRuntime.endAgentRunWaitScope(
                                scope.token,
                                completion: .init(
                                    reason: reason, result: reason.rawValue, winnerSessionID: nil,
                                    pendingSessionIDs: [], errorDescription: String(describing: error)
                                )
                            )
                        }
                    }
                    throw error
                }
            }
        }
        _ = await route.ensureRegistered(workspaceID: nil, contextID: nil, revision: 0)
        _ = try await route.registerCatalog(MCPAppToolCatalogRegistration(
            windowID: route.identity.routeID, providers: [], sharedBindings: bindings, runtime: binder
        ))
        return route
    }

    @MainActor
    private func invoke(
        _ name: String, route: MCPHostRouteResources, runtime: MCPDomainRuntime, connectionID: UUID,
        arguments: [String: Value] = [:]
    ) async throws -> Value {
        let resolved = await runtime.toolRegistry.resolve(toolName: name, scope: .window(id: route.identity.routeID))
        let tool = try XCTUnwrap(resolved, "\(name) must resolve from the route's registered catalog")
        let invocation = ToolInvocationContext.trustedLocal(
            toolName: name, metadata: .init(connectionID: connectionID, clientName: nil, windowID: route.identity.routeID)
        )
        return try await MCPInvocationContextBridge.withInvocation(invocation) {
            try await tool.binding(arguments)
        }
    }

    @MainActor
    private func invokeNetwork(
        _ name: String, route: MCPHostRouteResources, runtime: MCPDomainRuntime, connectionID: UUID,
        connectionIdentity: ObjectIdentifier, dispatch: MCPWindowToolDispatchIdentity,
        runRoutingRegistrationID: UUID?, arguments: [String: Value] = [:]
    ) async throws -> Value {
        let resolved = await runtime.toolRegistry.resolve(toolName: name, scope: .window(id: route.identity.routeID))
        let tool = try XCTUnwrap(resolved, "\(name) must resolve from the route's registered catalog")
        let invocationID = UUID()
        let invocation = ToolInvocationContext(
            origin: .network, invocationID: invocationID, requestID: nil, toolName: name,
            metadata: .init(connectionID: connectionID, clientName: nil, windowID: route.identity.routeID, invocationID: invocationID),
            dispatchAuthorization: .init(
                connectionID: connectionID, connectionIdentity: connectionIdentity,
                lifecycleGeneration: 1, windowIdentity: dispatch,
                runRoutingRegistrationID: runRoutingRegistrationID
            )
        )
        return try await MCPInvocationContextBridge.withInvocation(invocation) {
            try await tool.binding(arguments)
        }
    }
}

@MainActor
final class MCPToolEffectBoundaryTests: XCTestCase {
    func testExpiredWindowCallCannotRunItsImplementationLate() async throws {
        let ran = BoundaryFlag()
        let admission = MCPToolEffectAdmission(ledger: .init(), connectionID: UUID())
        let tool = makeTool(beforeImplementation: {
            XCTAssertTrue(admission.expireIfUnclaimed(), "Preparation must stay withdrawable")
        }, implementation: { ran.set() })
        try admission.enterHost()
        do {
            _ = try await MCPToolEffectAdmission.$current.withValue(admission) { try await tool([:]) }
            XCTFail("An expired call must not return a result")
        } catch {
            XCTAssertTrue(MCPToolExecutionCancelledError.matches(error), "\(error)")
        }
        XCTAssertFalse(ran.isSet)
    }

    func testDefaultImplementationIsClaimedBeforeItRuns() async throws {
        let admission = MCPToolEffectAdmission(ledger: .init(), connectionID: UUID())
        let tool = makeTool(implementation: {
            XCTAssertFalse(admission.expireIfUnclaimed(), "A running body may already have taken effect")
        })
        try admission.enterHost()
        _ = try await MCPToolEffectAdmission.$current.withValue(admission) { try await tool([:]) }
    }

    func testSelfClaimingImplementationStaysWithdrawableUntilItClaims() async throws {
        let admission = MCPToolEffectAdmission(ledger: .init(), connectionID: UUID())
        let ran = BoundaryFlag()
        let tool = makeTool(boundary: .claimedByImplementation, implementation: {
            XCTAssertTrue(admission.expireIfUnclaimed())
            try MCPToolEffectAdmission.claimCurrent()
            ran.set()
        })
        try admission.enterHost()
        do {
            _ = try await MCPToolEffectAdmission.$current.withValue(admission) { try await tool([:]) }
            XCTFail("The late claim must be refused")
        } catch {
            XCTAssertTrue(MCPToolExecutionCancelledError.matches(error), "\(error)")
        }
        XCTAssertFalse(ran.isSet)
    }

    private func makeTool(
        boundary: MCPToolEffectBoundary = .implementation,
        beforeImplementation: @escaping @Sendable () -> Void = {},
        implementation: @escaping @Sendable () throws -> Void
    ) -> RepoPromptApp.Tool {
        let binder = MCPAppToolBinder(windowID: 7) { name, _, arguments, body in
            beforeImplementation()
            let context = ToolInvocationContext.trustedLocal(
                toolName: name,
                metadata: MCPRequestMetadata(connectionID: UUID(), clientName: nil, windowID: 7)
            )
            return try await body(MCPAppToolInvocation(toolName: name, windowID: 7, context: context), arguments)
        }
        return binder.canonicalTool(name: "set_status", freshnessPolicy: .none, effectBoundary: boundary) { _, _ in
            try implementation()
            return .bool(true)
        }
    }
}

private final class BoundaryFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}
