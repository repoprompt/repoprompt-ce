import AppKit
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptPersistence
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SQLite3
import XCTest

final class AppDomainRuntimeCompositionTests: XCTestCase {
    @MainActor
    func testVisibleClaudeCompletesInvestigationThroughItsRegisteredRoute() async throws {
        try await verifyVisibleInvestigation(.claudeCode)
    }

    @MainActor
    func testVisibleCodexCompletesInvestigationThroughItsRegisteredRoute() async throws {
        try await verifyVisibleInvestigation(.codexExec, renameTo: "Renamed")
    }

    @MainActor
    private func verifyVisibleInvestigation(_ agent: AgentProviderKind, renameTo: String? = nil) async throws {
        let network = ServerNetworkManager.shared
        let wasRunning = await network.isRunning()
        addTeardownBlock { if !wasRunning { await network.stop() } }
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(
            activeSessionID: sessionID, oracle: ControlledHostOracleTransport(), renameTo: renameTo
        )
        let git = try ReviewGitRepositoryFixture(parentDirectory: fixture.directory)
        try git.initializeRepository(at: fixture.root)
        try git.write("func savedHostNeedle() {}\n", to: "Witness.swift", at: fixture.root)
        try git.stage("Witness.swift", at: fixture.root)
        try git.commit("Add witness", at: fixture.root)
        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
                workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
                resources: fixture.resources, apiSettings: fixture.apiSettings, settingsStore: fixture.settingsStore, runtime: fixture.runtime
            ) { host, roots in
                try await self.installTestVisibleExecution(host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService)
            }
            do {
                try await self.runVisibleInvestigation(agent: agent, sessionID: sessionID, host: host, fixture: fixture)
            } catch {
                await self.retireVisibleHost(host)
                throw error
            }
            await self.retireVisibleHost(host)
        }
    }

    @MainActor
    private func runVisibleInvestigation(agent: AgentProviderKind, sessionID: UUID, host: AgentSessionRuntimeHost, fixture: VisibleHostPreparationFixture) async throws {
        let network = ServerNetworkManager.shared
        let settings = fixture.apiSettings
        settings.isOpenAIKeyValid = true
        settings.isClaudeCodeConnected = true
        settings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
        var profile = fixture.settingsStore.globalAgentModelsProfile()
        profile.contextBuilderAgentRaw = AgentProviderKind.claudeCode.rawValue
        profile.planningModelRaw = AIModel.gpt54Mini.rawValue
        fixture.settingsStore.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)

        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        let session = host.scope.makeSession(tabID: tab.id)
        session.selectedAgent = agent
        session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: sessionID, workspaceID: fixture.workspace.id))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        let run = UUID()
        session.installRunID(run)
        let attempt = session.beginRunAttempt(source: "visible-investigation")
        defer { _ = session.endRunAttempt(ifCurrent: attempt, source: "visible-investigation") }
        host.scope.replaceSessions([tab.id: session])

        let name = try XCTUnwrap(agent.mcpClientNameHint)
        let policy = await network.installClientConnectionPolicy(
            for: name, windowID: host.routeID, restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
            tabID: tab.id, runID: run, additionalTools: AgentModeMCPPolicyInstaller.additionalTools(for: agent),
            purpose: .agentModeRun, taskLabelKind: .engineer, requiresExpectedAgentPID: true,
            routingOwner: host.route, originatingContextSource: host.originatingContextSource
        )
        let receipt = try XCTUnwrap(policy)
        await network.registerExpectedAgentPID(getpid(), for: name, runID: run, registration: receipt)
        let client: ContextBuilderMultiRootDiscoveryDriver.RoutedConnection
        do {
            client = try await ContextBuilderMultiRootDiscoveryDriver.openConnection(name: name, purpose: .agentModeRun)
        } catch {
            await network.cleanupRunRoutingState(ownedBy: receipt)
            throw error
        }
        // The in-process discovery provider shares this PID and authenticates its own run below.
        await network.clearExpectedAgentPID(getpid(), for: name, runID: run, registration: receipt)
        let sample = fixture.root.appendingPathComponent("Witness.swift")
        host.discoveryProviderForTesting = { authority, registration, _ in
            RoutedDiscoveryProvider(registration: registration, name: authority.agentKind.mcpClientNameHint!) { child in
                let prompt = try await child.client.callTool(name: "prompt", arguments: ["op": .string("set"), "text": .string("Inspect the witness")])
                XCTAssertNotEqual(prompt.isError, true)
                let select = try await child.client.callTool(name: "manage_selection", arguments: ["op": .string("set"), "paths": .array([.string(sample.path)])])
                XCTAssertNotEqual(select.isError, true)
                let context = try await child.client.callTool(name: "workspace_context", arguments: ["include": .array([.string("prompt"), .string("selection")])])
                XCTAssertTrue(ContextBuilderMultiRootDiscoveryDriver.text(context).contains("Witness.swift"))
            }
        }
        defer { host.discoveryProviderForTesting = nil }
        do {
            @MainActor func call(_ tool: String, _ args: [String: Value]) async throws -> Value {
                let result = try await client.client.callTool(name: tool, arguments: args.merging(["_rawJSON": .bool(true)]) { _, new in new })
                let body = ContextBuilderMultiRootDiscoveryDriver.text(result)
                guard result.isError != true else { throw MCPError.invalidRequest("\(tool): \(body)") }
                return try JSONDecoder().decode(Value.self, from: Data(body.utf8))
            }
            let advertised = try await Set(client.client.listTools().tools.map(\.name))
            XCTAssertTrue(advertised.isSuperset(of: ["file_actions", "context_builder", "ask_oracle", "oracle_chat_log", "manage_selection"]))
            for mode: String? in [nil, "clarify", "review", "plan", "question"] {
                var args: [String: Value] = ["instructions": .string("Inspect the witness")]
                args["response_type"] = mode.map(Value.string)
                if mode == "plan" { args["export_response"] = .bool(true) }
                let reply = try await call("context_builder", args)
                XCTAssertEqual(reply.objectValue?["status"], .string("completed"))
                if mode == "plan" {
                    // Check the generated chat before any independent ask_oracle call can create history.
                    let chatID = try XCTUnwrap(reply.objectValue?["plan"]?.objectValue?["chat_id"]?.stringValue)
                    let chats = fixture.workspaceURL.deletingLastPathComponent().appendingPathComponent("Chats")
                    if fixture.workspace.customStoragePath == nil {
                        let sibling = fixture.runtime.configuration.workspaceStorageDirectory.appendingPathComponent(
                            "Workspace-\(fixture.workspace.name)-\(fixture.workspace.id)/Chats"
                        )
                        XCTAssertFalse(FileManager.default.fileExists(atPath: sibling.path))
                    }
                    let files = try FileManager.default.contentsOfDirectory(at: chats, includingPropertiesForKeys: nil)
                    let generated = try files.filter { $0.lastPathComponent.hasPrefix("ChatSession-") && $0.pathExtension == "json" }
                        .map { try JSONDecoder().decode(ChatSession.self, from: Data(contentsOf: $0)) }
                    let saved = try XCTUnwrap(generated.first { $0.shortID == chatID })
                    XCTAssertEqual(saved.workspaceID, fixture.workspace.id)
                    XCTAssertEqual(saved.agentModeSessionID, sessionID)
                    let exported = try await call("read_file", ["path": XCTUnwrap(reply.objectValue?["oracle_export_path"])])
                    XCTAssertTrue(exported.objectValue?["content"]?.stringValue?.contains("Controlled Oracle reply") == true)
                }
            }
            _ = try await call("manage_selection", ["op": .string("set"), "paths": .array([.string(sample.path)])])
            let synthesis = try await call("ask_oracle", ["message": .string("Independently investigate the finding"), "model": .string(AIModel.gpt54Mini.rawValue), "additional_oracles": .array([])])
            let history = try await call("oracle_chat_log", ["chat_id": XCTUnwrap(synthesis.objectValue?["chat_id"])])
            XCTAssertFalse(history.objectValue?["messages"]?.arrayValue?.isEmpty ?? true)
            let conclusion = try XCTUnwrap(synthesis.objectValue?["response"]?.stringValue)
            XCTAssertEqual(conclusion, "Witness.swift defines savedHostNeedle.")
            let report = fixture.root.appendingPathComponent("investigation.md")
            let write = try await call("file_actions", ["action": .string("create"), "path": .string(report.path), "content": .string(conclusion)])
            XCTAssertEqual(write.objectValue?["mutation_state"], .string("applied"))
            XCTAssertEqual(try String(contentsOf: report, encoding: .utf8), conclusion)

            // The active run can still read its roots after an external document error, but a
            // fresh mutation cannot derive writable authority from the already read-only snapshot.
            let workspaceBytes = try Data(contentsOf: fixture.workspaceURL)
            defer { try? workspaceBytes.write(to: fixture.workspaceURL, options: .atomic) }
            try Data("malformed workspace".utf8).write(to: fixture.workspaceURL, options: .atomic)
            _ = await fixture.runtime.workspaceStore.reloadExternalChanges()
            let degraded = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
            XCTAssertEqual(degraded?.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))

            let witness = try await call("read_file", ["path": .string(sample.path)])
            XCTAssertTrue(witness.objectValue?["content"]?.stringValue?.contains("savedHostNeedle") == true)
            let refusedPath = fixture.root.appendingPathComponent("read-only.md")
            let refused = try await call("file_actions", ["action": .string("create"), "path": .string(refusedPath.path), "content": .string("should not be written")])
            XCTAssertEqual(refused.objectValue?["mutation_state"], .string("not_applied"))
            XCTAssertEqual(refused.objectValue?["error_code"], .string("workspace_authority_superseded"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: refusedPath.path))
        } catch {
            await client.cleanup()
            await network.cleanupRunRoutingState(ownedBy: receipt)
            throw error
        }
        await client.cleanup()
        await network.cleanupRunRoutingState(ownedBy: receipt)
    }

    @MainActor
    func testProtectedTrashSettlesOnlyAnAttributedResult() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let root = fixture.root
        let service = try await FileSystemService(path: root.path)
        let runtime = fixture.runtime
        for scenario in ["replacement", "unrelated-removal", "missing-result", "wrong-result", "confirmed"] {
            let source = root.appendingPathComponent(scenario)
            let elsewhere = root.appendingPathComponent(scenario + "-elsewhere")
            try Data("admitted".utf8).write(to: source)
            await service.setMutationIOWillExecuteHandlerForTesting { _ in
                if scenario == "replacement" {
                    do {
                        try FileManager.default.moveItem(at: source, to: elsewhere)
                        try Data("replacement".utf8).write(to: source)
                    } catch { XCTFail("Preparing replacement: \(error)") }
                }
            }
            await service.setMoveItemToTrashIOForTesting { url in
                switch scenario {
                case "replacement":
                    XCTFail("A changed leaf reached Finder Trash")
                    return nil
                case "unrelated-removal":
                    try FileManager.default.moveItem(at: url, to: elsewhere)
                    throw CocoaError(.fileNoSuchFile)
                case "missing-result": return nil
                case "wrong-result": return root
                default:
                    try FileManager.default.moveItem(at: url, to: elsewhere)
                    return elsewhere
                }
            }
            do {
                let reply = try await protectedTrash(source, service: service, runtime: runtime)
                XCTAssertEqual(scenario, "confirmed")
                XCTAssertEqual(reply.objectValue?["mutation_state"], .string("applied"))
            } catch {
                if scenario == "replacement" {
                    XCTAssertEqual(error as? DomainMutationPathFenceError, .pathResolutionChanged(source.path))
                    XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "replacement")
                } else {
                    guard case .partialSuccessAfterCommit = error as? DomainProtectedMutationError else {
                        return XCTFail("Unexpected Trash error for \(scenario): \(error)")
                    }
                }
            }
            let journal = try await runtime.mutationJournal.snapshot()
            let status: DomainMutationJournalStatus = switch scenario {
            case "replacement": .failedBeforeCommit
            case "confirmed": .applied
            default: .indeterminateAfterCommit
            }
            XCTAssertEqual(journal.recordSnapshots.first { $0.operationID == scenario }?.status, status)
        }
    }

    @MainActor
    private func protectedTrash(_ source: URL, service: FileSystemService, runtime: MCPDomainRuntime) async throws -> Value {
        let root = source.deletingLastPathComponent().path
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "file_actions"))
        let binding = MCPDomainToolBinding(definition: definition) { args in
            try await MCPFileActionExecution.reply(args: args) { _, path, _, _, _, id in
                try await MCPDomainMutationCommitContext.admitPhysicalTargets([path], rootMappings: [.init(canonicalRoot: root, physicalRoot: root)])
                try await service.moveItemToTrash(atRelativePath: source.lastPathComponent)
                return .init(warning: nil, operationID: id, mutationState: "applied", freshness: "fresh")
            }
        }
        let security = DomainToolInvocationSecurityContext(
            principal: .init(principalID: UUID(), stableKey: "trash", displayName: "Trash fixture", kind: .runScoped, assurance: .hostLaunchToken, processID: nil, runID: UUID(), provider: "fixture", verifiedIdentityFingerprint: nil),
            connectionID: UUID(), connectionGeneration: 1, invocationID: UUID(),
            runtimeID: runtime.identity.runtimeID, runtimeGeneration: runtime.identity.lifecycleGeneration,
            authorizedCanonicalRoots: [root], ephemeralGrantedToolNames: ["file_actions"]
        )
        return try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(security) {
            try await runtime.protectedMutationProvider.protectedBinding(binding)([
                "action": .string("delete"), "path": .string(source.path), "operation_id": .string(source.lastPathComponent)
            ])
        }
    }

    @MainActor
    func testCancelledProtectedTrashReconcilesOnceAndPreservesCompletedPlan() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let export = fixture.root.appendingPathComponent("superseded.md")
        let plan = fixture.root.appendingPathComponent("plan.md")
        let destination = fixture.directory.appendingPathComponent("trashed.md")
        try Data("draft".utf8).write(to: export)
        try Data("completed".utf8).write(to: plan)
        let service = try await FileSystemService(path: fixture.root.path)
        let gate = TestReleaseFence()
        defer { gate.release() }
        await service.setMutationIOWillBeginHandlerForTesting { _ in await gate.enterAndWait() }
        await service.setMoveItemToTrashIOForTesting { url in
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        let waiter = Task { try await protectedTrash(export, service: service, runtime: fixture.runtime) }
        await gate.waitUntilEntered()
        try await AsyncTestWait.waitUntil("protected Trash waiter registered") { await service.pendingMutationWaiterCountForTesting() == 1 }
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("Cancellation while Finder is pending must report an indeterminate outcome")
        } catch let error as DomainProtectedMutationError {
            guard case .partialSuccessAfterCommit = error else { throw error }
        }
        let journal = try await fixture.runtime.mutationJournal.snapshot()
        XCTAssertEqual(journal.recordSnapshots.first { $0.operationID == export.lastPathComponent }?.status, .indeterminateAfterCommit)
        XCTAssertTrue(FileManager.default.fileExists(atPath: export.path))
        gate.release()
        await service.awaitMutationDrain(conflictingWith: [export.lastPathComponent])
        let reconciled = await service.mutationMonitorCompletionCountForTesting()
        XCTAssertEqual(reconciled, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data("draft".utf8))
        XCTAssertEqual(try Data(contentsOf: plan), Data("completed".utf8))
    }

    @MainActor
    func testWindowCompositionInstallsLinkExecutionInItsHostScope() throws {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }

        let composition = WindowStateCompositionFactory.make(
            windowID: -2890,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        let presenter = composition.agentModeViewModel
        XCTAssertTrue(presenter.workspaceSwitchProvider === presenter.runtimeHost.workspaceSwitchCleanup)
        let scope = presenter.runtimeHost.scope
        // Inspect the scope before asking presentation for its projection.
        let installed = try XCTUnwrap(scope.linkExecution)
        XCTAssertNotNil(scope.worktrees.terminalContinuationLauncher)
        XCTAssertTrue(presenter.linkExecutionRuntime === installed)
        XCTAssertTrue(scope.linkExecution === installed)
    }

    @MainActor
    func testIncompleteVisibleHostPreparationReleasesItsIndependentRoute() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VisibleHost-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "visible-host-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("temporary"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let root = directory.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = WorkspaceModel(name: "Original", repoPaths: [root.path], customStoragePath: directory.appendingPathComponent("saved"))
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)
        let activations = AgentWorkspaceSessionIndexStore()
        let owner = activations.receiveWorkspaceSwitchNotification(workspace)
        let keys = KeyManager()
        let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
        let resources = AgentHostWorkspaceResources(
            files: WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled), contexts: runtime.contextStore
        )
        var candidate: AgentSessionRuntimeHost?
        var candidateRootLease: AgentHostWorkspaceResources.Lease?
        do {
            _ = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
                workspace: workspace, owner: owner, activations: activations, resources: resources,
                apiSettings: settings, settingsStore: .shared, runtime: runtime
            ) { host, rootLease in
                candidate = host
                candidateRootLease = rootLease
                XCTAssertEqual(rootLease.snapshot.document.workspaceID, workspace.id)
                XCTAssertEqual(rootLease.snapshot.document.metadata.repoPaths, [root.path])
                XCTAssertTrue(rootLease.rootsAreCurrent)
                XCTAssertEqual(host.route.identity.kind, .independent)
                XCTAssertTrue(host.route.isLeaseManaged)
                XCTAssertTrue(host.workspaceActivation?.isPresenterCurrent == true)
                // No execution or catalog is installed by this fixture.
            }
            XCTFail("A candidate without the required capabilities must not publish")
        } catch AgentHostWorkspaceResources.Failure.authorityUnavailable {
            let host = try XCTUnwrap(candidate)
            try await AsyncTestWait.waitUntil("the unpublished host releases its original route") {
                host.scope.hasReleasedWriterClaims && host.route.isClosing && host.scope.retainedDrain == nil
            }
            XCTAssertFalse(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host })
            XCTAssertTrue(try XCTUnwrap(candidateRootLease).isReleased)
            XCTAssertEqual(activations.latestSessionIndexOwner, owner)
        }
    }

    @MainActor
    func testPrepareVisibleAgentHostSucceedsWithNonDefaultFileSystemSettings() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        fixture.settingsStore.setRespectRepoIgnore(false, commit: false)
        fixture.settingsStore.setRespectCursorignore(false, commit: false)
        fixture.settingsStore.setSkipSymlinks(false, commit: false)
        let loaded = try await fixture.files.loadRoot(
            path: fixture.root.path,
            fileSystemSettings: fixture.settingsStore.fileSystemSettingsSnapshot()
        )
        addTeardownBlock { await fixture.files.unloadRoot(id: loaded.id) }

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: fixture.resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        XCTAssertTrue(host.workspaceActivation?.catalogFileLease?.rootsAreCurrent == true)
        XCTAssertEqual(host.workspaceActivation?.catalogFileLease?.roots.map(\.id), [loaded.id])
        XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)
        await retireVisibleHost(host)
    }

    @MainActor
    func testManagedLaneUsesCanonicalCarrierTransactionWithoutPresenter() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        fixture.apiSettings.isOpenCodeConnected = true
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: false
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }
        let original = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let baseline = try XCTUnwrap(original)
        let savedBytes = try Data(contentsOf: baseline.document.fileURL)
        var working = fixture.workspace
        working.composeTabs[0].selection = .init(selectedPaths: [fixture.root.appendingPathComponent("note.txt").path])
        let peer = try await fixture.authority.replaceWorkingFailClosed(
            working, fileURL: baseline.document.fileURL, expectedWorkspaceRevision: baseline.revisions.workingRevision
        )
        XCTAssertEqual(peer.disposition, .applied)
        let creatorID = UUID()
        let models = try XCTUnwrap(host.workspaceActivation?.modelAvailability)
        let selection = AgentSessionLanePolicy.RoleSelection(
            role: .pair, agentRaw: "openCode", modelRaw: AgentModelCatalog.defaultModelRaw(for: .openCode, availability: models),
            reasoningEffortRaw: nil, modelParameterSelections: []
        )
        do {
            _ = try await host.createManagedLane(
                workspaceID: working.id, creatorSessionID: creatorID, sessionName: "Revoked lane",
                selection: selection, authorizesPublication: { false }
            )
            XCTFail("Revoked origin must not allocate a lane")
        } catch AgentSessionLaneDestinationFailure.destinationChanged {
            XCTAssertTrue(host.scope.sessions.isEmpty)
        }
        do {
            _ = try await WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCreateLane(
                destinationWindowID: host.routeID, workspaceID: working.id, creatorSessionID: creatorID,
                sessionName: "Unavailable export", selection: selection, workflow: AgentWorkflow.oracleExport.definition,
                authorizesPublication: { true }
            )
            XCTFail("The managed host must refuse Oracle Export before publishing its carrier")
        } catch let reason as AgentWorkflowAvailability.Reason {
            XCTAssertEqual(reason, .missingRouteCapabilities(["prompt"]))
        }
        let afterRefusal = await fixture.authority.canonicalWorkspaceSnapshot(working.id)
        let unchanged = try XCTUnwrap(afterRefusal)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: unchanged.document.documentBytes).composeTabs, working.composeTabs)
        XCTAssertTrue(host.scope.sessions.isEmpty)
        let saved = try await AgentSessionDataService.shared.listAgentSessions(for: working)
        XCTAssertTrue(saved.isEmpty)
        let result = try await host.createManagedLane(
            workspaceID: working.id, creatorSessionID: creatorID, sessionName: "Managed lane",
            selection: selection, authorizesPublication: { true }
        )
        guard case let .created(sessionID, tabID, token) = result else {
            return XCTFail("The lane did not reach its configured first save")
        }
        let session = try XCTUnwrap(host.scope.sessions[tabID])
        XCTAssertEqual(session.createdByOverseerSessionID, creatorID)
        XCTAssertEqual(session.qualifiedRestorationReadiness, .authoritative(token, .freshBindingDurablyCreated))
        XCTAssertNil(session.parentSessionID)
        XCTAssertNil(session.mcpControlContext)
        XCTAssertNil(session.runID)
        let published = await fixture.authority.canonicalWorkspaceSnapshot(working.id)
        let snapshot = try XCTUnwrap(published)
        let model = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        XCTAssertEqual(model.composeTabs.first?.selection, working.composeTabs[0].selection)
        XCTAssertEqual(model.composeTabs.last?.activeAgentSessionID, sessionID)
        XCTAssertEqual(snapshot.revisions.savedRevision, baseline.revisions.savedRevision)
        XCTAssertEqual(try Data(contentsOf: baseline.document.fileURL), savedBytes)
        let record = try await AgentSessionDataService.shared.metadataRecordForSessionID(sessionID, for: model)
        XCTAssertEqual(record?.id, sessionID)
        XCTAssertEqual(record?.createdByOverseerSessionID, creatorID)
        let observer = try XCTUnwrap(host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID))
        let selectors: [String?] = [nil, working.id.uuidString, working.name.uppercased()]
        for selector in selectors {
            let destination = AgentSessionLaneMCPToolService.resolveDestination(
                workspaceSelector: selector, callerWindowID: host.routeID, callerWorkspaceID: working.id, observer: observer
            )
            XCTAssertEqual(destination.destination?.windowID, host.routeID)
            XCTAssertEqual(destination.destination?.workspaceID, working.id)
        }
    }

    @MainActor
    func testCanonicalLaneRetainsProvisionalBindingAcrossPeerSave() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        fixture.apiSettings.isOpenCodeConnected = true
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: false
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }
        let authority = fixture.authority
        let snapshot = await authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let before = try XCTUnwrap(snapshot)
        let models = try XCTUnwrap(host.workspaceActivation?.modelAvailability)
        let selection = AgentSessionLanePolicy.RoleSelection(
            role: .pair, agentRaw: "openCode", modelRaw: AgentModelCatalog.defaultModelRaw(for: .openCode, availability: models),
            reasoningEffortRaw: nil, modelParameterSelections: []
        )
        let peerTab = ComposeTabState(name: "Peer ordinary edit", promptText: "Keep the peer's saved draft")
        var peer = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
        peer.name = "Peer saved workspace name"
        peer.composeTabs.append(peerTab)
        let document = try DomainWorkspaceAuthorityClient.document(for: peer, fileURL: before.document.fileURL)
        let creatorID = UUID()
        var provisional: AgentTabSession?
        let result = try await host.createManagedLane(
            workspaceID: fixture.workspace.id, creatorSessionID: creatorID, sessionName: "Contended first lane",
            selection: selection, authorizesPublication: {
                // The first validation after writer preparation runs before the canonical
                // CAS. Commit the peer's complete document at that exact boundary.
                if provisional == nil, let writer = host.scope.sessions.values.first(where: { $0.createdByOverseerSessionID == creatorID }) {
                    provisional = writer
                    let current = await authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    XCTAssertEqual(current?.document.contentDigest, before.document.contentDigest)
                    do {
                        let outcome = try await authority.saveFailClosed(
                            document, expectedWorkspaceRevision: before.revisions.workingRevision,
                            expectedContentDigest: before.document.contentDigest
                        )
                        guard outcome.saved?.disposition == .applied else {
                            XCTFail("Expected peer commit before the lane's first CAS: \(outcome)")
                            return false
                        }
                    } catch {
                        XCTFail("Peer save failed: \(error)")
                        return false
                    }
                }
                return true
            }
        )
        guard case let .created(sessionID, tabID, token) = result else {
            return XCTFail("Expected the original lane to reach its configured first save: \(result)")
        }
        let original = try XCTUnwrap(provisional)
        XCTAssertTrue(host.scope.sessions[tabID] === original)
        XCTAssertEqual(original.activeAgentSessionID, sessionID)
        XCTAssertEqual(original.qualifiedRestorationReadiness, .authoritative(token, .freshBindingDurablyCreated))
        XCTAssertNil(original.runID)
        XCTAssertTrue(original.items.isEmpty)

        let published = await authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let saved = try XCTUnwrap(published)
        XCTAssertNil(saved.revisions.dirtyRevision)
        let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
        let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: saved.document.fileURL))
        for workspace in [canonical, disk] {
            XCTAssertEqual(workspace.name, peer.name)
            XCTAssertEqual(workspace.composeTabs.first { $0.id == peerTab.id }?.promptText, peerTab.promptText)
            XCTAssertEqual(workspace.composeTabs.filter { $0.activeAgentSessionID == sessionID }.map(\.id), [tabID])
            XCTAssertEqual(workspace.composeTabs.count(where: { $0.name == "Contended first lane" }), 1)
        }
    }

    @MainActor
    func testHostToolsAndCanonicalInputUseInjectedSettings() async throws {
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let settings = fixture.settingsStore
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings, settingsStore: settings,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(host, roots: roots, settings: settings, service: fixture.mcpService)
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        let (session, _, metadata) = try await bindAgentRun(
            host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
        )
        let lease = try XCTUnwrap(host.workspaceActivation?.catalogFileLease)
        XCTAssertTrue(host.makeHostFileReadResources(lease).settings === settings)
        XCTAssertTrue(host.makeCanonicalInputEnvironment()(session).settings === settings)

        settings.setCodeMapsGloballyDisabled(true, commit: false)
        let selection = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.manageSelection, metadata: metadata)
        do {
            _ = try await host.executeHostSelection(args: ["mode": .string("codemap_only")], invocation: selection)
            XCTFail("Expected the injected codemap restriction")
        } catch let MCPError.invalidParams(message) {
            XCTAssertEqual(message, MCPSelectionArguments.codeMapsGloballyDisabledMCPMessage)
        }

        var profile = settings.globalAgentModelsProfile()
        profile.restrictMCPAgentDiscoveryToRoleLabels = true
        settings.setWorkspaceAgentModelsProfile(workspaceID: fixture.workspace.id, profile: profile)
        let discovery = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.agentManage, metadata: metadata)
        let result = try await host.executeHostAgentManage(["op": .string("list_agents")], invocation: discovery)
        XCTAssertNotNil(result.objectValue?["task_labels"])
        XCTAssertNil(result.objectValue?["agents"])
        do {
            _ = try await host.executeHostAgentManage(["op": .string("cleanup_subagents"), "action": .string("delete")], invocation: discovery)
            XCTFail("An independent route must not dispatch owned subagent cleanup")
        } catch let MCPError.invalidRequest(message) {
            XCTAssertEqual(message, "This independent Agent route requires agent_manage op list_agents or list_workflows")
        }
    }

    #if DEBUG
        @MainActor
        func testHostGitArtifactRemainsReadableAfterTheWindowDetachesItsRoot() async throws {
            try await exerciseHostGitArtifactPublication(cancelBeforeAdvertisement: false)
        }

        @MainActor
        func testCancelledHostGitInvocationReleasesItsPinBeforeDelayedAdvertisement() async throws {
            try await exerciseHostGitArtifactPublication(cancelBeforeAdvertisement: true)
        }

        @MainActor
        func testHostGitArtifactsStayWithTheRegisteredDocumentAfterWorkspaceRename() async throws {
            try await exerciseHostGitArtifactPublication(cancelBeforeAdvertisement: false, renameTo: "Renamed")
        }

        @MainActor
        private func exerciseHostGitArtifactPublication(cancelBeforeAdvertisement: Bool, renameTo: String? = nil) async throws {
            let sessionID = UUID()
            let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID, renameTo: renameTo)
            let repository = try ReviewGitRepositoryFixture(parentDirectory: fixture.directory)
            try repository.initializeRepository(at: fixture.root)
            try repository.stage("note.txt", at: fixture.root)
            try repository.commit("Initial commit", at: fixture.root)
            try repository.write("retained Git artifact witness", to: "note.txt", at: fixture.root)

            let gitDataPath = fixture.workspaceURL.deletingLastPathComponent()
                .appendingPathComponent("_git_data", isDirectory: true)
            try FileManager.default.createDirectory(at: gitDataPath, withIntermediateDirectories: true)

            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
                let settings = fixture.settingsStore
                let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
                    workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
                    resources: fixture.resources, apiSettings: fixture.apiSettings, settingsStore: settings,
                    runtime: fixture.runtime
                ) { host, roots in
                    try await self.installTestVisibleExecution(host, roots: roots, settings: settings, service: fixture.mcpService)
                }
                let network = ServerNetworkManager.shared
                var routingReceipt: MCPRunRoutingCleanupReceipt?
                var unclaimedRetention: WorkspaceFileContextStore.RootRetention?

                @MainActor
                func exerciseRegisteredTools() async throws {
                    let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
                    let session = host.scope.makeSession(tabID: tab.id)
                    session.installPersistentSessionBinding(.init(
                        tabID: tab.id, sessionID: sessionID, workspaceID: fixture.workspace.id
                    ))
                    session.recordRestorationAuthoritative(.persistedPayloadApplied)
                    session.hasLoadedPersistedState = true
                    let runID = UUID()
                    session.installRunID(runID)
                    let attempt = session.beginRunAttempt(source: "host.git-artifact.fixture")
                    defer { XCTAssertTrue(session.endRunAttempt(ifCurrent: attempt, source: "host.git-artifact.fixture")) }
                    host.scope.replaceSessions([tab.id: session])

                    let client = "host-git-artifact-\(UUID())"
                    let policy = await network.installClientConnectionPolicy(
                        for: client, windowID: host.routeID, restrictedTools: [], runID: runID,
                        purpose: .agentModeRun, routingOwner: host.route, originatingContextSource: host.originatingContextSource
                    )
                    let receipt = try XCTUnwrap(policy)
                    routingReceipt = receipt
                    let connectionID = UUID()
                    let installed = await host.route.installPendingPolicy(
                        receipt, connectionID: connectionID, clientName: client, tabID: tab.id
                    )
                    let connectionToken = try XCTUnwrap(installed?.token)
                    let admitted = await host.route.canCommitPendingPolicy(receipt, token: connectionToken)
                    XCTAssertTrue(admitted)
                    await network.debugSeedConnectionRunRouting(
                        connectionID: connectionID, runID: runID, purpose: .agentModeRun,
                        windowID: host.routeID, registration: receipt
                    )
                    let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: client, windowID: host.routeID)
                    let binding = try host.route.fileReadConnection(metadata: metadata)
                    XCTAssertEqual(binding.runAttemptIDAtBinding, attempt.attemptID)
                    let execution = try XCTUnwrap(host.scope.linkExecution)
                    let endpoint = try XCTUnwrap(execution.agentSessionLinkObserverEndpoint(tabID: tab.id))
                    XCTAssertEqual(endpoint.sessionID, sessionID)
                    _ = try XCTUnwrap(host.route.canonicalHostInvocation(metadata))

                    func invoke(_ name: String, _ arguments: [String: Value]) async throws -> Value {
                        let invocation = ToolInvocationContext.trustedLocal(toolName: name, metadata: metadata)
                        let security = await network.debugDomainInvocationSecurityContextForTesting(
                            connectionID: connectionID, toolName: name
                        )
                        let registered = await fixture.runtime.toolRegistry.resolve(toolName: name, scope: .window(id: host.routeID))
                        let tool = try XCTUnwrap(registered)
                        return try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(security) {
                            try await MCPInvocationContextBridge.withInvocation(invocation) { try await tool.binding(arguments) }
                        }
                    }

                    let incumbent = try await fixture.files.loadOrJoinGitDataRoot(
                        path: gitDataPath.path, fileSystemSettings: settings.fileSystemSettingsSnapshot()
                    )
                    unclaimedRetention = incumbent.retention
                    await fixture.files.detachRootPresentations(ids: [incumbent.root.id])

                    let gitArguments: [String: Value] = ["op": .string("diff"), "artifacts": .bool(true)]
                    if cancelBeforeAdvertisement {
                        let activation = try XCTUnwrap(host.workspaceActivation)
                        let beforeAdvertisement = expectation(description: "Git selection committed and advertisement admitted")
                        let gate = AsyncStream<Void>.makeStream()
                        activation.test_beforeGitArtifactAdvertisement = {
                            beforeAdvertisement.fulfill()
                            for await _ in gate.stream {}
                        }
                        defer {
                            activation.test_beforeGitArtifactAdvertisement = nil
                            gate.continuation.finish()
                        }
                        let callerFinished = expectation(description: "Cancelled Git caller finished before advertisement")
                        let publication = Task {
                            defer { callerFinished.fulfill() }
                            return try await invoke(MCPWindowToolName.git, gitArguments)
                        }
                        await fulfillment(of: [beforeAdvertisement], timeout: 10)
                        publication.cancel()
                        await fulfillment(of: [callerFinished], timeout: 5)
                        gate.continuation.finish()
                        do {
                            _ = try await publication.value
                            XCTFail("The cancelled Git caller must report cancellation")
                        } catch is MCPToolExecutionCancelledError {}

                        let connection = try host.route.fileReadConnection(metadata: metadata)
                        let handle = try await host.route.fileReadHandle(for: connection)
                        let coordinator = host.route.readSideEffectCoordinator
                        let revision = try await coordinator.highWaterRevision(for: handle, effectClass: .gitArtifacts)
                        try await coordinator.drain(handle: handle, effectClass: .gitArtifacts, through: revision)

                        // The independent incumbent keeps the old lifetime queryable. A stale
                        // receipt cannot authorize an advertisement just because that root exists.
                        let context = await FrozenPromptGitReviewContext.make(
                            workspaceID: fixture.workspace.id, workspaceDirectoryPath: gitDataPath.deletingLastPathComponent().path,
                            workspaceRootPaths: fixture.workspace.repoPaths, tabID: tab.id, sessionID: sessionID,
                            bindings: [], base: "HEAD", store: fixture.files
                        )
                        let capability = try XCTUnwrap(context.artifactCapability)
                        XCTAssertEqual(capability.gitDataRoot, incumbent.root)
                        let canonical = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
                        let bytes = try XCTUnwrap(canonical?.document.documentBytes)
                        let saved = try JSONDecoder().decode(WorkspaceModel.self, from: bytes)
                        let selectedPath = try XCTUnwrap(saved.composeTabs.first?.selection.selectedPaths.first)
                        let prefix = incumbent.root.standardizedFullPath + "/"
                        XCTAssertTrue(selectedPath.hasPrefix(prefix), selectedPath)
                        let alias = "_git_data/" + selectedPath.dropFirst(prefix.count)
                        let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: tab.id)
                        XCTAssertEqual(
                            activation.gitArtifactAdvertisements.lookup(exactAlias: alias, identity: identity, capability: capability),
                            .rejected(.neverAdvertised)
                        )
                        await fixture.files.releaseRootRetention(incumbent.retention)
                        unclaimedRetention = nil
                        let afterRelease = await fixture.files.exactRootRef(path: gitDataPath.path, kind: .workspaceGitData)
                        XCTAssertNil(afterRelease)
                        return
                    }

                    let diff = try await invoke(MCPWindowToolName.git, gitArguments)
                    let aliases = diff.objectValue?["primary_artifacts"]?.objectValue?["auto_selected"]?.arrayValue
                    let alias = try XCTUnwrap(aliases?.first?.stringValue, "\(diff)")
                    await fixture.files.releaseRootRetention(incumbent.retention)
                    unclaimedRetention = nil

                    if let renameTo {
                        let derived = fixture.runtime.configuration.workspaceStorageDirectory
                            .appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: renameTo, id: fixture.workspace.id))
                            .appendingPathComponent("_git_data")
                        XCTAssertNotEqual(derived.path, gitDataPath.path)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: derived.path))
                    }
                    let exactRoot = await fixture.files.exactRootRef(path: gitDataPath.path, kind: .workspaceGitData)
                    XCTAssertEqual(exactRoot, incumbent.root)
                    let visibleRoots = await fixture.files.rootRefs(scope: .visibleWorkspacePlusGitData)
                    XCTAssertFalse(visibleRoots.contains(incumbent.root))
                    let read = try await invoke(MCPWindowToolName.readFile, ["path": .string(alias)])
                    XCTAssertFalse(read.objectValue?["content"]?.stringValue?.isEmpty ?? true, "\(read)")
                }

                let result: Result<Void, Error>
                do {
                    try await exerciseRegisteredTools()
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                if let unclaimedRetention {
                    await fixture.files.releaseRootRetention(unclaimedRetention)
                }
                if let routingReceipt {
                    await network.cleanupRunRoutingState(ownedBy: routingReceipt)
                }
                await retireVisibleHost(host)
                try result.get()
                let afterDrain = await fixture.files.exactRootRef(path: gitDataPath.path, kind: .workspaceGitData)
                XCTAssertNil(afterDrain)
            }
        }
    #endif

    @MainActor
    func testRegisteredAskUserResolvesTimeoutForTheRequestingHost() async throws {
        var requests: [(timeout: TimeInterval, invoke: @MainActor () async throws -> Value)] = []
        for timeout in [127.0, 193.0] {
            let sessionID = UUID()
            let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
            let settings = fixture.settingsStore
            var behavior = settings.contextBuilderBehaviorSettings()
            behavior.questionTimeoutSeconds = timeout
            settings.setContextBuilderBehaviorSettings(behavior, commit: false)
            let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
                workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
                resources: fixture.resources, apiSettings: fixture.apiSettings, settingsStore: settings,
                runtime: fixture.runtime
            ) { host, roots in
                try await self.installTestVisibleExecution(host, roots: roots, settings: settings, service: fixture.mcpService)
            }
            addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }
            let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
            let (_, _, metadata) = try await bindAgentRun(
                host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
            )
            let name = MCPWindowToolName.askUser
            let connectionID = try XCTUnwrap(metadata.connectionID)
            let invocation = ToolInvocationContext.trustedLocal(toolName: name, metadata: metadata)
            let security = await ServerNetworkManager.shared.debugDomainInvocationSecurityContextForTesting(
                connectionID: connectionID, toolName: name
            )
            let registered = await fixture.runtime.toolRegistry.resolve(toolName: name, scope: .window(id: host.routeID))
            let tool = try XCTUnwrap(registered)
            await fixture.runtime.interactionBroker.installNegotiatedElicitationProvider(.init(
                kind: .elicitation, present: { request in
                    try .double(XCTUnwrap(request.renewalTimeoutSeconds))
                }, cancel: { _ in }
            ), clientID: connectionID)
            requests.append((timeout, {
                try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(security) {
                    try await MCPInvocationContextBridge.withInvocation(invocation) { try await tool.binding([:]) }
                }
            }))
        }
        for request in requests {
            let reply = try await request.invoke()
            XCTAssertEqual(reply, .double(request.timeout))
        }
    }

    @MainActor
    func testMissingProjectRootDoesNotPreventAgentWorkspaceActivation() async throws {
        let fixture = try await makeVisibleHostPreparationFixture { root in
            [root.path, root.appendingPathComponent("removed-directory").path]
        }
        let loaded = try await fixture.files.loadRoot(
            path: fixture.root.path, fileSystemSettings: fixture.settingsStore.fileSystemSettingsSnapshot()
        )
        addTeardownBlock { await fixture.files.unloadRoot(id: loaded.id) }

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, lease in
            try await self.installTestVisibleExecution(
                host, roots: lease, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let activation = try XCTUnwrap(host.workspaceActivation)
        let lease = try XCTUnwrap(activation.workspaceLease)
        XCTAssertNil(activation.catalogFileLease)
        XCTAssertTrue(lease.projectPaths.isEmpty)
        XCTAssertTrue(lease.roots.isEmpty)
        XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)
        let directory = try XCTUnwrap(lease.executionDirectory(for: []))
        XCTAssertNotEqual(directory, fixture.root.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory), [])
        let current = await lease.isCurrent()
        XCTAssertTrue(current)

        await retireVisibleHost(host)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }

    @MainActor
    func testPrepareVisibleAgentHostSucceedsWhenReadOverlayExistsAndKeepsCanonicalRunRouting() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let canonicalBeforeValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let canonicalBefore = try XCTUnwrap(canonicalBeforeValue)

        var overlayWorkspace = fixture.workspace
        overlayWorkspace.name = "Transient Read Overlay"
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlayWorkspace),
            fileURL: fixture.workspaceURL
        )
        let overlay = await fixture.runtime.workspaceStore.registerReadDocument(overlayDocument)
        let overlayObserved = await fixture.runtime.workspaceStore.workspaceSnapshot(fixture.workspace.id)
        XCTAssertEqual(overlayObserved, overlay)
        XCTAssertNotEqual(overlay, canonicalBefore)

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: fixture.resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let catalogLease = try XCTUnwrap(host.workspaceActivation?.catalogFileLease)
        XCTAssertEqual(catalogLease.snapshotAuthority, .canonical)
        XCTAssertEqual(catalogLease.snapshot, canonicalBefore)
        XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)

        let runID = UUID()
        let connectionID = UUID()
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        var tabContext = MCPTabContextSnapshot(
            tabID: tab.id,
            windowID: host.routeID,
            workspaceID: fixture.workspace.id,
            promptText: "",
            selection: .init(),
            selectedMetaPromptIDs: [],
            tabName: tab.name,
            runID: runID,
            activeAgentSessionID: nil,
            explicitlyBound: false
        )
        tabContext.routeOwnerIdentity = ObjectIdentifier(host.route)
        host.route.publishBinding(connectionID: connectionID, context: tabContext)
        await host.route.settleRoutingPublications()

        let registration = try await fixture.runtime.routingCoordinator.currentRegistration(connectionID: connectionID)
        let handle = try await fixture.runtime.routingCoordinator.resolveReadContext(connection: registration)
        XCTAssertEqual(handle.bindingKind, .canonicalRunScoped(runID: runID))
        XCTAssertEqual(handle.workspaceRevision, canonicalBefore.revisions.workingRevision)
        XCTAssertNotEqual(handle.workspaceRevision, overlay.revisions.workingRevision)

        await retireVisibleHost(host)
    }

    @MainActor
    func testDomainInvocationSecurityContextUsesCanonicalRootsForCanonicalAndSavedRunsAcrossDivergentOverlay() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let overlayRoot = fixture.directory.appendingPathComponent("overlay-root", isDirectory: true)
        try FileManager.default.createDirectory(at: overlayRoot, withIntermediateDirectories: true)

        let savedSessionID = UUID()
        var canonicalWorkspace = fixture.workspace
        canonicalWorkspace.repoPaths = ["   ", "file:///ignored/repo", "  \(fixture.root.path)  ", fixture.root.path]
        var canonicalTab = try XCTUnwrap(canonicalWorkspace.composeTabs.first)
        canonicalTab.activeAgentSessionID = savedSessionID
        canonicalWorkspace.composeTabs = [canonicalTab]
        canonicalWorkspace.activeComposeTabID = canonicalTab.id

        let beforeSaveValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let beforeSave = try XCTUnwrap(beforeSaveValue)
        let saved = try await fixture.authority.save(
            canonicalWorkspace,
            fileURL: fixture.workspaceURL,
            expectedWorkspaceRevision: beforeSave.revisions.workingRevision,
            expectedContentDigest: beforeSave.document.contentDigest
        )
        XCTAssertEqual(saved.disposition, .applied)
        let canonicalSnapshotValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let canonicalSnapshot = try XCTUnwrap(canonicalSnapshotValue)

        var overlayWorkspace = canonicalWorkspace
        overlayWorkspace.name = "Transient Read Overlay With Divergent Root"
        overlayWorkspace.repoPaths = ["   ", "file:///ignored/overlay", "  \(overlayRoot.path)  ", overlayRoot.path]
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlayWorkspace),
            fileURL: fixture.workspaceURL
        )
        let overlaySnapshot = await fixture.runtime.workspaceStore.registerReadDocument(overlayDocument)
        XCTAssertNotEqual(overlaySnapshot.revisions.workingRevision, canonicalSnapshot.revisions.workingRevision)

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: canonicalWorkspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: fixture.resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let presentationRoute = MCPHostRouteResources(
            identity: MCPRouteIdentityAllocator.allocateHost(),
            coordinator: fixture.runtime.routingCoordinator,
            runtime: fixture.runtime
        )
        XCTAssertFalse(presentationRoute.isLeaseManaged)
        addTeardownBlock { @MainActor in await presentationRoute.close() }

        let canonicalRootPath = try XCTUnwrap(DomainMutationPathFence.canonicalPath(fixture.root.path))
        let overlayRootPath = try XCTUnwrap(DomainMutationPathFence.canonicalPath(overlayRoot.path))
        XCTAssertNotEqual(canonicalRootPath, overlayRootPath)

        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
            let network = ServerNetworkManager.shared
            let pid = Int(ProcessInfo.processInfo.processIdentifier)

            // 1. .canonicalRunScoped resolves canonical snapshot and canonical authorized roots.
            let canonicalRunID = UUID()
            let canonicalConnID = UUID()
            var canonicalTabContext = MCPTabContextSnapshot(
                tabID: canonicalTab.id,
                windowID: host.routeID,
                workspaceID: canonicalWorkspace.id,
                promptText: "",
                selection: .init(),
                selectedMetaPromptIDs: [],
                tabName: canonicalTab.name,
                runID: canonicalRunID,
                activeAgentSessionID: savedSessionID,
                explicitlyBound: false
            )
            canonicalTabContext.routeOwnerIdentity = ObjectIdentifier(host.route)
            host.route.publishBinding(connectionID: canonicalConnID, context: canonicalTabContext)
            await host.route.settleRoutingPublications()
            await network.debugSeedConnectionRunRouting(
                connectionID: canonicalConnID, runID: canonicalRunID, purpose: .agentModeRun, windowID: host.routeID
            )
            await network.debugSetDomainPeerIdentityForTesting(
                connectionID: canonicalConnID, identity: .verified(processID: pid, fingerprint: "canonical-security-test")
            )
            addTeardownBlock {
                await network.debugSetDomainPeerIdentityForTesting(connectionID: canonicalConnID, identity: nil)
                await network.cleanupRunRoutingState(for: canonicalRunID, windowID: host.routeID)
            }

            let canonicalReg = try await fixture.runtime.routingCoordinator.currentRegistration(connectionID: canonicalConnID)
            let canonicalResolved = try await fixture.runtime.routingCoordinator.resolveReadContextWithWorkspace(
                connection: canonicalReg
            )
            XCTAssertEqual(canonicalResolved.handle.bindingKind, .canonicalRunScoped(runID: canonicalRunID))
            XCTAssertEqual(canonicalResolved.workspace.revisions.workingRevision, canonicalSnapshot.revisions.workingRevision)

            let canonicalSecurity = await network.debugDomainInvocationSecurityContextForTesting(
                connectionID: canonicalConnID, toolName: "apply_edits"
            )
            XCTAssertTrue(canonicalSecurity.hasAuthoritativeRoutingContext)
            XCTAssertEqual(canonicalSecurity.workspaceRevision, canonicalSnapshot.revisions.workingRevision)
            XCTAssertEqual(canonicalSecurity.authorizedCanonicalRoots, [canonicalRootPath])
            _ = try await fixture.runtime.mutationPolicyStore.authorize(
                context: canonicalSecurity, toolName: "apply_edits", action: "replace",
                workspaceID: canonicalWorkspace.id, canonicalRoots: [canonicalRootPath]
            )
            do {
                _ = try await fixture.runtime.mutationPolicyStore.authorize(
                    context: canonicalSecurity, toolName: "apply_edits", action: "replace",
                    workspaceID: canonicalWorkspace.id, canonicalRoots: [overlayRootPath]
                )
                XCTFail("Canonical run security context must not authorize divergent overlay root")
            } catch DomainMutationPolicyError.grantMissing {}

            // 1b. Lease-managed canonical provider admission commits via providerBindingIsPublished(.canonicalRunScoped).
            let canonicalSession = host.scope.makeSession(tabID: canonicalTab.id)
            canonicalSession.installPersistentSessionBinding(.init(
                tabID: canonicalTab.id, sessionID: savedSessionID, workspaceID: canonicalWorkspace.id
            ))
            canonicalSession.hasLoadedPersistedState = true
            canonicalSession.recordRestorationAuthoritative(.persistedPayloadApplied)
            let providerPolicyRunID = UUID()
            canonicalSession.installRunID(providerPolicyRunID)
            let providerAttempt = canonicalSession.beginRunAttempt(source: "canonical.provider.policy")
            host.scope.replaceSessions([canonicalTab.id: canonicalSession])
            let providerClient = "canonical-provider-commit-\(UUID())"
            let providerPolicy = await network.installClientConnectionPolicy(
                for: providerClient, windowID: host.routeID, restrictedTools: [],
                runID: providerPolicyRunID, purpose: .agentModeRun,
                routingOwner: host.route, originatingContextSource: host.originatingContextSource
            )
            let providerReceipt = try XCTUnwrap(providerPolicy)
            addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: providerReceipt) }
            let providerConnID = UUID()
            let providerInstallation = await host.route.installPendingPolicy(
                providerReceipt, connectionID: providerConnID, clientName: providerClient, tabID: nil
            )
            let providerInstalled = try XCTUnwrap(providerInstallation)
            let providerCanCommit = await host.route.canCommitPendingPolicy(
                providerReceipt, token: providerInstalled.token
            )
            XCTAssertTrue(providerCanCommit)
            let providerReg = try await fixture.runtime.routingCoordinator.currentRegistration(connectionID: providerConnID)
            let providerResolved = try await fixture.runtime.routingCoordinator.resolveReadContextWithWorkspace(
                connection: providerReg
            )
            XCTAssertEqual(providerResolved.handle.bindingKind, .canonicalRunScoped(runID: providerPolicyRunID))
            _ = canonicalSession.endRunAttempt(ifCurrent: providerAttempt, source: "canonical.provider.policy")
            host.scope.replaceSessions([:])
            await network.cleanupRunRoutingState(ownedBy: providerReceipt)

            // 2. .savedRunScoped resolves canonical snapshot and canonical authorized roots across overlay.
            let savedRunID = UUID()
            let savedConnID = UUID()
            var savedTabContext = MCPTabContextSnapshot(
                tabID: canonicalTab.id,
                windowID: host.routeID,
                workspaceID: canonicalWorkspace.id,
                promptText: "",
                selection: .init(),
                selectedMetaPromptIDs: [],
                tabName: canonicalTab.name,
                runID: savedRunID,
                activeAgentSessionID: savedSessionID,
                explicitlyBound: false
            )
            savedTabContext.routeOwnerIdentity = ObjectIdentifier(host.route)
            savedTabContext.savedCarrierSessionID = savedSessionID
            host.route.publishBinding(connectionID: savedConnID, context: savedTabContext)
            await host.route.settleRoutingPublications()
            await network.debugSeedConnectionRunRouting(
                connectionID: savedConnID, runID: savedRunID, purpose: .agentModeRun, windowID: host.routeID
            )
            await network.debugSetDomainPeerIdentityForTesting(
                connectionID: savedConnID, identity: .verified(processID: pid, fingerprint: "saved-security-test")
            )
            addTeardownBlock {
                await network.debugSetDomainPeerIdentityForTesting(connectionID: savedConnID, identity: nil)
                await network.cleanupRunRoutingState(for: savedRunID, windowID: host.routeID)
            }

            let savedReg = try await fixture.runtime.routingCoordinator.currentRegistration(connectionID: savedConnID)
            let savedResolved = try await fixture.runtime.routingCoordinator.resolveReadContextWithWorkspace(
                connection: savedReg
            )
            XCTAssertEqual(
                savedResolved.handle.bindingKind,
                .savedRunScoped(runID: savedRunID, sessionID: savedSessionID)
            )
            XCTAssertEqual(savedResolved.workspace.revisions.workingRevision, canonicalSnapshot.revisions.workingRevision)

            let savedSecurity = await network.debugDomainInvocationSecurityContextForTesting(
                connectionID: savedConnID, toolName: "apply_edits"
            )
            XCTAssertTrue(savedSecurity.hasAuthoritativeRoutingContext)
            XCTAssertEqual(savedSecurity.workspaceRevision, canonicalSnapshot.revisions.workingRevision)
            XCTAssertEqual(savedSecurity.authorizedCanonicalRoots, [canonicalRootPath])
            _ = try await fixture.runtime.mutationPolicyStore.authorize(
                context: savedSecurity, toolName: "apply_edits", action: "replace",
                workspaceID: canonicalWorkspace.id, canonicalRoots: [canonicalRootPath]
            )
            do {
                _ = try await fixture.runtime.mutationPolicyStore.authorize(
                    context: savedSecurity, toolName: "apply_edits", action: "replace",
                    workspaceID: canonicalWorkspace.id, canonicalRoots: [overlayRootPath]
                )
                XCTFail("Saved run security context must not authorize divergent overlay root")
            } catch DomainMutationPolicyError.grantMissing {}

            // 3. Non-lease-managed .runScoped continues reading the transient overlay snapshot.
            let overlayRunID = UUID()
            let overlayConnID = UUID()
            var overlayTabContext = MCPTabContextSnapshot(
                tabID: canonicalTab.id,
                windowID: presentationRoute.identity.routeID,
                workspaceID: canonicalWorkspace.id,
                promptText: "",
                selection: .init(),
                selectedMetaPromptIDs: [],
                tabName: canonicalTab.name,
                runID: overlayRunID,
                activeAgentSessionID: savedSessionID,
                explicitlyBound: false
            )
            overlayTabContext.routeOwnerIdentity = ObjectIdentifier(presentationRoute)
            presentationRoute.publishBinding(connectionID: overlayConnID, context: overlayTabContext)
            await presentationRoute.settleRoutingPublications()
            await network.debugSeedConnectionRunRouting(
                connectionID: overlayConnID, runID: overlayRunID, purpose: .agentModeRun,
                windowID: presentationRoute.identity.routeID
            )
            await network.debugSetDomainPeerIdentityForTesting(
                connectionID: overlayConnID, identity: .verified(processID: pid, fingerprint: "overlay-security-test")
            )
            addTeardownBlock {
                await network.debugSetDomainPeerIdentityForTesting(connectionID: overlayConnID, identity: nil)
                await network.cleanupRunRoutingState(for: overlayRunID, windowID: presentationRoute.identity.routeID)
            }

            let overlayReg = try await fixture.runtime.routingCoordinator.currentRegistration(connectionID: overlayConnID)
            let overlayResolved = try await fixture.runtime.routingCoordinator.resolveReadContextWithWorkspace(
                connection: overlayReg
            )
            XCTAssertEqual(overlayResolved.handle.bindingKind, .runScoped(runID: overlayRunID))
            XCTAssertEqual(overlayResolved.workspace.revisions.workingRevision, overlaySnapshot.revisions.workingRevision)

            let overlaySecurity = await network.debugDomainInvocationSecurityContextForTesting(
                connectionID: overlayConnID, toolName: "apply_edits"
            )
            XCTAssertTrue(overlaySecurity.hasAuthoritativeRoutingContext)
            XCTAssertEqual(overlaySecurity.workspaceRevision, overlaySnapshot.revisions.workingRevision)
            XCTAssertEqual(overlaySecurity.authorizedCanonicalRoots, [overlayRootPath])

            // 4. domainReadBindingSatisfiesRequestedRun matches exact .canonicalRunScoped run ID only.
            XCTAssertTrue(MCPServerViewModel.domainReadBindingSatisfiesRequestedRun(
                requestedRunID: canonicalRunID,
                resolvedBindingKind: .canonicalRunScoped(runID: canonicalRunID)
            ))
            XCTAssertFalse(MCPServerViewModel.domainReadBindingSatisfiesRequestedRun(
                requestedRunID: UUID(),
                resolvedBindingKind: .canonicalRunScoped(runID: canonicalRunID)
            ))
            XCTAssertFalse(MCPServerViewModel.domainReadBindingSatisfiesRequestedRun(
                requestedRunID: nil,
                resolvedBindingKind: .canonicalRunScoped(runID: canonicalRunID)
            ))
        }

        await presentationRoute.close()
        await retireVisibleHost(host)
    }

    @MainActor
    func testCanonicalHostAndOverlayPresentationFileReadsCoexistAcrossReadOverlay() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let canonicalOnlyFile = fixture.root.appendingPathComponent("canonical-only.txt")
        let overlayOnlyFile = fixture.root.appendingPathComponent("overlay-only.txt")
        let noteFile = fixture.root.appendingPathComponent("note.txt")
        try Data("from canonical".utf8).write(to: canonicalOnlyFile)
        try Data("from overlay".utf8).write(to: overlayOnlyFile)

        let sessionID = UUID()
        var canonicalWorkspace = fixture.workspace
        let initialTab = try XCTUnwrap(canonicalWorkspace.composeTabs.first)
        var canonicalTab = initialTab
        canonicalTab.activeAgentSessionID = sessionID
        canonicalTab.selection = StoredSelection(selectedPaths: [canonicalOnlyFile.path])
        canonicalWorkspace.composeTabs = [canonicalTab]
        canonicalWorkspace.activeComposeTabID = canonicalTab.id

        let beforeSaveValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let beforeSave = try XCTUnwrap(beforeSaveValue)
        let saved = try await fixture.authority.save(
            canonicalWorkspace,
            fileURL: fixture.workspaceURL,
            expectedWorkspaceRevision: beforeSave.revisions.workingRevision,
            expectedContentDigest: beforeSave.document.contentDigest
        )
        XCTAssertEqual(saved.disposition, .applied)
        let canonicalSnapshotValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let canonicalSnapshot = try XCTUnwrap(canonicalSnapshotValue)

        var overlayWorkspace = canonicalWorkspace
        overlayWorkspace.name = "Transient Read Overlay"
        var overlayTab = canonicalTab
        overlayTab.selection = StoredSelection(selectedPaths: [overlayOnlyFile.path])
        overlayWorkspace.composeTabs = [overlayTab]
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlayWorkspace),
            fileURL: fixture.workspaceURL
        )
        let overlaySnapshot = await fixture.runtime.workspaceStore.registerReadDocument(overlayDocument)
        XCTAssertNotEqual(overlaySnapshot.revisions.workingRevision, canonicalSnapshot.revisions.workingRevision)

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: canonicalWorkspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: fixture.resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let catalogLease = try XCTUnwrap(host.workspaceActivation?.catalogFileLease)
        let session = host.scope.makeSession(tabID: canonicalTab.id)
        session.installPersistentSessionBinding(.init(
            tabID: canonicalTab.id, sessionID: sessionID, workspaceID: canonicalWorkspace.id
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        let hostRunID = UUID()
        session.installRunID(hostRunID)
        host.scope.replaceSessions([canonicalTab.id: session])
        let command = try host.scope.admit(session: session, expectedWorkspaceID: canonicalWorkspace.id)

        let hostConnectionID = UUID()
        var hostTabContext = MCPTabContextSnapshot(
            tabID: canonicalTab.id,
            windowID: host.routeID,
            workspaceID: canonicalWorkspace.id,
            promptText: "",
            selection: canonicalTab.selection,
            selectedMetaPromptIDs: [],
            tabName: canonicalTab.name,
            runID: hostRunID,
            activeAgentSessionID: sessionID,
            explicitlyBound: false
        )
        hostTabContext.routeOwnerIdentity = ObjectIdentifier(host.route)
        hostTabContext.modelWriterAtBinding = .captured(command.identity)
        host.route.runRouteBindings.tabContextByConnectionID[hostConnectionID] = hostTabContext
        host.route.publishBinding(connectionID: hostConnectionID, context: hostTabContext)
        await host.route.settleRoutingPublications()

        let hostFileReads = host.makeHostFileReadResources(catalogLease)
        let hostTreeBinding = try XCTUnwrap(hostFileReads.binding(named: MCPWindowToolName.getFileTree, route: host.route))
        let hostReadBinding = try XCTUnwrap(hostFileReads.binding(named: MCPWindowToolName.readFile, route: host.route))

        let hostTreeInvocation = ToolInvocationContext.trustedLocal(
            toolName: MCPWindowToolName.getFileTree,
            metadata: .init(connectionID: hostConnectionID, clientName: nil, windowID: host.routeID)
        )
        let hostTreeValue = try await MCPInvocationContextBridge.withInvocation(hostTreeInvocation) {
            try await hostTreeBinding(["mode": .string("selected")])
        }
        XCTAssertNil(hostTreeValue.objectValue?["error_code"], String(describing: hostTreeValue))
        let hostTree = try XCTUnwrap(hostTreeValue.objectValue?["tree"]?.stringValue)
        XCTAssertTrue(hostTree.contains("canonical-only.txt"), hostTree)
        XCTAssertFalse(hostTree.contains("overlay-only.txt"), hostTree)

        let hostReadInvocation = ToolInvocationContext.trustedLocal(
            toolName: MCPWindowToolName.readFile,
            metadata: .init(connectionID: hostConnectionID, clientName: nil, windowID: host.routeID)
        )
        let hostReadValue = try await MCPInvocationContextBridge.withInvocation(hostReadInvocation) {
            try await hostReadBinding(["path": .string(noteFile.path)])
        }
        XCTAssertNil(hostReadValue.objectValue?["error_code"], String(describing: hostReadValue))
        let hostContent = try XCTUnwrap(hostReadValue.objectValue?["content"]?.stringValue)
        XCTAssertTrue(hostContent.contains("synthetic"), hostContent)

        let presentationRoute = MCPHostRouteResources(
            identity: MCPRouteIdentityAllocator.allocateHost(),
            coordinator: fixture.runtime.routingCoordinator,
            runtime: fixture.runtime
        )
        XCTAssertFalse(presentationRoute.isLeaseManaged)
        let overlayLease = try await fixture.resources.acquire(
            context: .init(workspaceID: canonicalWorkspace.id, contextID: canonicalTab.id),
            rootIDs: catalogLease.roots.map(\.id)
        )
        addTeardownBlock { @MainActor in
            await presentationRoute.close()
            await overlayLease.release()
        }
        XCTAssertEqual(overlayLease.snapshotAuthority, .readOverlay)
        XCTAssertEqual(overlayLease.snapshot, overlaySnapshot)

        let overlayRunID = UUID()
        let overlayConnectionID = UUID()
        var overlayTabContext = MCPTabContextSnapshot(
            tabID: canonicalTab.id,
            windowID: presentationRoute.identity.routeID,
            workspaceID: canonicalWorkspace.id,
            promptText: "",
            selection: overlayTab.selection,
            selectedMetaPromptIDs: [],
            tabName: overlayTab.name,
            runID: overlayRunID,
            activeAgentSessionID: sessionID,
            explicitlyBound: false
        )
        overlayTabContext.routeOwnerIdentity = ObjectIdentifier(presentationRoute)
        presentationRoute.runRouteBindings.tabContextByConnectionID[overlayConnectionID] = overlayTabContext
        presentationRoute.publishBinding(connectionID: overlayConnectionID, context: overlayTabContext)
        await presentationRoute.settleRoutingPublications()

        let overlayFileReads = MCPFileReadResources(workspace: overlayLease, settings: fixture.settingsStore)
        let overlayTreeBinding = try XCTUnwrap(
            overlayFileReads.binding(named: MCPWindowToolName.getFileTree, route: presentationRoute)
        )
        let overlayTreeInvocation = ToolInvocationContext.trustedLocal(
            toolName: MCPWindowToolName.getFileTree,
            metadata: .init(connectionID: overlayConnectionID, clientName: nil, windowID: presentationRoute.identity.routeID)
        )
        let overlayTreeValue = try await MCPInvocationContextBridge.withInvocation(overlayTreeInvocation) {
            try await overlayTreeBinding(["mode": .string("selected")])
        }
        XCTAssertNil(overlayTreeValue.objectValue?["error_code"], String(describing: overlayTreeValue))
        let overlayTree = try XCTUnwrap(overlayTreeValue.objectValue?["tree"]?.stringValue)
        XCTAssertTrue(overlayTree.contains("overlay-only.txt"), overlayTree)
        XCTAssertFalse(overlayTree.contains("canonical-only.txt"), overlayTree)

        await presentationRoute.close()
        await overlayLease.release()
        await retireVisibleHost(host)
    }

    @MainActor
    func testDetachedHostReadAndTreeOutOfScopeErrorsReportBoundRootsNotVisibleWindowRoots() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let rootB = fixture.directory.appendingPathComponent("visible-workspace-B", isDirectory: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let sessionID = UUID()
        var canonicalWorkspace = fixture.workspace
        var canonicalTab = try XCTUnwrap(canonicalWorkspace.composeTabs.first)
        canonicalTab.activeAgentSessionID = sessionID
        canonicalWorkspace.composeTabs = [canonicalTab]
        canonicalWorkspace.activeComposeTabID = canonicalTab.id

        let beforeSaveValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let beforeSave = try XCTUnwrap(beforeSaveValue)
        let saved = try await fixture.authority.save(
            canonicalWorkspace,
            fileURL: fixture.workspaceURL,
            expectedWorkspaceRevision: beforeSave.revisions.workingRevision,
            expectedContentDigest: beforeSave.document.contentDigest
        )
        XCTAssertEqual(saved.disposition, .applied)

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: canonicalWorkspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: fixture.resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let catalogLease = try XCTUnwrap(host.workspaceActivation?.catalogFileLease)
        let session = host.scope.makeSession(tabID: canonicalTab.id)
        session.installPersistentSessionBinding(.init(
            tabID: canonicalTab.id, sessionID: sessionID, workspaceID: canonicalWorkspace.id
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        let hostRunID = UUID()
        session.installRunID(hostRunID)
        host.scope.replaceSessions([canonicalTab.id: session])
        let command = try host.scope.admit(session: session, expectedWorkspaceID: canonicalWorkspace.id)

        let hostConnectionID = UUID()
        var hostTabContext = MCPTabContextSnapshot(
            tabID: canonicalTab.id,
            windowID: host.routeID,
            workspaceID: canonicalWorkspace.id,
            promptText: "",
            selection: canonicalTab.selection,
            selectedMetaPromptIDs: [],
            tabName: canonicalTab.name,
            runID: hostRunID,
            activeAgentSessionID: sessionID,
            explicitlyBound: false
        )
        hostTabContext.routeOwnerIdentity = ObjectIdentifier(host.route)
        hostTabContext.modelWriterAtBinding = .captured(command.identity)
        host.route.runRouteBindings.tabContextByConnectionID[hostConnectionID] = hostTabContext
        host.route.publishBinding(connectionID: hostConnectionID, context: hostTabContext)
        await host.route.settleRoutingPublications()

        // Detach Workspace A's primary root so the visible window initially has no loaded roots.
        await fixture.files.detachRootPresentations(ids: catalogLease.roots.map(\.id))

        let hostFileReads = host.makeHostFileReadResources(catalogLease)
        let hostTreeBinding = try XCTUnwrap(hostFileReads.binding(named: MCPWindowToolName.getFileTree, route: host.route))
        let hostReadBinding = try XCTUnwrap(hostFileReads.binding(named: MCPWindowToolName.readFile, route: host.route))

        let canonicalRootPath = fixture.root.standardizedFileURL.path
        let rootBPath = rootB.standardizedFileURL.path
        let outsidePath = "/nonexistent-outside-\(UUID().uuidString)"

        let treeNoVisibleInvocation = ToolInvocationContext.trustedLocal(
            toolName: MCPWindowToolName.getFileTree,
            metadata: .init(connectionID: hostConnectionID, clientName: nil, windowID: host.routeID)
        )
        let treeNoVisibleValue = try await MCPInvocationContextBridge.withInvocation(treeNoVisibleInvocation) {
            try await hostTreeBinding(["mode": .string("full"), "path": .string(outsidePath)])
        }
        let treeNoVisibleText = try XCTUnwrap(treeNoVisibleValue.objectValue?["tree"]?.stringValue)
        XCTAssertTrue(treeNoVisibleText.contains(canonicalRootPath), treeNoVisibleText)
        XCTAssertFalse(treeNoVisibleText.contains("No workspace is currently loaded in this window"), treeNoVisibleText)
        XCTAssertFalse(treeNoVisibleText.contains("in this window"), treeNoVisibleText)
        XCTAssertFalse(treeNoVisibleText.contains("manage_workspaces"), treeNoVisibleText)
        XCTAssertTrue(treeNoVisibleText.contains("for this bound workspace"), treeNoVisibleText)

        let readNoVisibleInvocation = ToolInvocationContext.trustedLocal(
            toolName: MCPWindowToolName.readFile,
            metadata: .init(connectionID: hostConnectionID, clientName: nil, windowID: host.routeID)
        )
        do {
            _ = try await MCPInvocationContextBridge.withInvocation(readNoVisibleInvocation) {
                try await hostReadBinding(["path": .string("\(outsidePath)/file.txt")])
            }
            XCTFail("Expected out-of-scope read_file to fail with bound roots message")
        } catch let MCPError.invalidParams(message) {
            let text = try XCTUnwrap(message)
            XCTAssertTrue(text.contains(canonicalRootPath), text)
            XCTAssertFalse(text.contains("No workspace is currently loaded in this window"), text)
            XCTAssertFalse(text.contains("in this window"), text)
            XCTAssertFalse(text.contains("manage_workspaces"), text)
            XCTAssertTrue(text.contains("for this bound workspace"), text)
        }

        // Load an unrelated visible Workspace B root into the same store and verify neither
        // get_file_tree nor read_file on the detached host reports Workspace B's visible root.
        let visibleB = try await fixture.files.loadRoot(
            path: rootB.path,
            fileSystemSettings: fixture.settingsStore.fileSystemSettingsSnapshot()
        )
        addTeardownBlock { await fixture.files.unloadRoot(id: visibleB.id) }

        let treeWithVisibleBValue = try await MCPInvocationContextBridge.withInvocation(treeNoVisibleInvocation) {
            try await hostTreeBinding(["mode": .string("full"), "path": .string(outsidePath)])
        }
        let treeWithVisibleBText = try XCTUnwrap(treeWithVisibleBValue.objectValue?["tree"]?.stringValue)
        XCTAssertTrue(treeWithVisibleBText.contains(canonicalRootPath), treeWithVisibleBText)
        XCTAssertFalse(treeWithVisibleBText.contains(rootBPath), treeWithVisibleBText)
        XCTAssertFalse(treeWithVisibleBText.contains("in this window"), treeWithVisibleBText)
        XCTAssertFalse(treeWithVisibleBText.contains("manage_workspaces"), treeWithVisibleBText)
        XCTAssertTrue(treeWithVisibleBText.contains("for this bound workspace"), treeWithVisibleBText)

        do {
            _ = try await MCPInvocationContextBridge.withInvocation(readNoVisibleInvocation) {
                try await hostReadBinding(["path": .string("\(outsidePath)/file.txt")])
            }
            XCTFail("Expected out-of-scope read_file to report bound root instead of visible Workspace B root")
        } catch let MCPError.invalidParams(message) {
            let text = try XCTUnwrap(message)
            XCTAssertTrue(text.contains(canonicalRootPath), text)
            XCTAssertFalse(text.contains(rootBPath), text)
            XCTAssertFalse(text.contains("in this window"), text)
            XCTAssertFalse(text.contains("manage_workspaces"), text)
            XCTAssertTrue(text.contains("for this bound workspace"), text)
        }

        await retireVisibleHost(host)
    }

    @MainActor
    func testPrepareVisibleAgentHostSucceedsAcrossConcurrentLastUsedAndSaveDuringRootRetention() async throws {
        let fixture = try await makeVisibleHostPreparationFixture()
        let beforeValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let before = try XCTUnwrap(beforeValue)

        var resources = fixture.resources
        var didCommitConcurrentSave = false
        resources.test_afterRetainRootsBeforeRecheck = {
            guard !didCommitConcurrentSave else { return }
            didCommitConcurrentSave = true
            var updated = fixture.workspace
            updated.lastUsed = Date().addingTimeInterval(60)
            let outcome = try? await fixture.authority.save(
                updated,
                fileURL: fixture.workspaceURL,
                expectedWorkspaceRevision: before.revisions.workingRevision,
                expectedContentDigest: before.document.contentDigest
            )
            XCTAssertEqual(outcome?.disposition, .applied)
        }

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        XCTAssertTrue(didCommitConcurrentSave)
        let afterValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let after = try XCTUnwrap(afterValue)
        XCTAssertGreaterThan(after.revisions.workingRevision, before.revisions.workingRevision)
        XCTAssertNil(after.revisions.dirtyRevision)
        XCTAssertEqual(host.workspaceActivation?.catalogFileLease?.snapshot.revisions, after.revisions)
        XCTAssertTrue(host.workspaceActivation?.catalogFileLease?.rootsAreCurrent == true)

        await retireVisibleHost(host)
    }

    @MainActor
    func testCanonicalCarrierAdmissionAndWorktreePreparationNormalizeWhitespaceAndDuplicateRepoPaths() async throws {
        let oracle = ControlledHostOracleTransport()
        let fixture = try await makeVisibleHostPreparationFixture(oracle: oracle) { root in
            ["   ", "file:///ignored/repo", "  \(root.path)  ", root.path]
        }
        let sessionID = UUID()
        var canonicalWorkspace = fixture.workspace
        var canonicalTab = try XCTUnwrap(canonicalWorkspace.composeTabs.first)
        canonicalTab.activeAgentSessionID = sessionID
        canonicalWorkspace.composeTabs = [canonicalTab]
        canonicalWorkspace.activeComposeTabID = canonicalTab.id

        let beforeSaveValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let beforeSave = try XCTUnwrap(beforeSaveValue)
        let saved = try await fixture.authority.save(
            canonicalWorkspace,
            fileURL: fixture.workspaceURL,
            expectedWorkspaceRevision: beforeSave.revisions.workingRevision,
            expectedContentDigest: beforeSave.document.contentDigest
        )
        XCTAssertEqual(saved.disposition, .applied)

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: canonicalWorkspace,
            owner: fixture.owner,
            activations: fixture.activations,
            resources: fixture.resources,
            apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore,
            runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let (session, command, metadata) = try await bindAgentRun(
            host: host, tab: canonicalTab, sessionID: sessionID, workspaceID: canonicalWorkspace.id
        )
        let invocation = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.agentRun, metadata: metadata)
        let admission = try await AgentRunHostAdmission(host: host, invocation: invocation)
        let snapshot = try await admission.canonicalSnapshot()
        let canonicalRoot = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(fixture.root.path))
        XCTAssertEqual(
            Set(snapshot.document.metadata.canonicalLoadableRepoPaths.compactMap {
                DomainMutationPathFence.canonicalPath($0)
            }),
            [canonicalRoot]
        )

        let coordinator = AgentMCPStartWorktreeCoordinator(
            operationName: "agent_run.start",
            vcsService: .shared,
            gitTargetResolver: .init(),
            startupPhaseEventSink: AppWorktreeStartupPhaseEventSink()
        )
        let preparedRoot = try await AgentRunHostStartTransaction.prepareWorktree(
            coordinator.parseRequest(args: [:]),
            for: .newSession,
            from: admission,
            host: host,
            command: command,
            stopFence: AgentRunStartStopFence(session: session),
            proposedParentID: sessionID,
            requireTarget: {}
        )
        XCTAssertEqual(preparedRoot, canonicalRoot)

        let activation = try XCTUnwrap(host.workspaceActivation)
        let startupResources = try await host.captureStartupResources(for: command)
        XCTAssertEqual(startupResources.workspacePaths, [canonicalRoot])
        let launchInput = try await startupResources.captureProviderLaunchInput(for: command)
        XCTAssertEqual(try launchInput.claudeWorkspacePath(for: session), canonicalRoot)
        XCTAssertEqual(try launchInput.codexWorkspacePaths(for: session), .uniform(canonicalRoot))

        let initialInput = try await activation.captureInput(command: command, route: host.route)
        XCTAssertEqual(initialInput.workspace.workspacePaths, [canonicalRoot])

        let worktreeAdmission = try await activation.captureWorktreeAdmission(command: command, route: host.route)
        XCTAssertEqual(worktreeAdmission.resources.fallbackWorkspacePath, canonicalRoot)
        XCTAssertEqual(worktreeAdmission.resources.declaredRepoPaths, [canonicalRoot])

        var systemWorkspace = canonicalWorkspace
        systemWorkspace.isSystemWorkspace = true
        let systemDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(systemWorkspace),
            fileURL: fixture.workspaceURL
        )
        XCTAssertEqual(systemDocument.metadata.canonicalLoadableRepoPaths, [])
        XCTAssertNil(
            StandardizedPath.canonicalWorkspaceRootPaths(
                systemWorkspace.isSystemWorkspace ? [] : systemWorkspace.repoPaths
            ).first
        )

        let support = try await host.route.activeRouteToolSupport(connectionID: XCTUnwrap(metadata.connectionID), discovery: false, receipt: nil)
        for profile: MCPClientToolPolicyProfile in [.agentModeClaudeEngineer, .agentModeCodexEngineer] {
            let policy = MCPClientToolPolicyCatalog.classification(for: profile)
            let catalog = await fixture.runtime.domainHost.advertisedCatalog(.init(
                isGloballyEnabled: true, disabledToolNames: [], policy: .init(
                    restrictedToolNames: MCPDomainToolCatalog.toolNames(for: policy.restrictedCapabilities),
                    additionalToolNames: MCPDomainToolCatalog.toolNames(for: policy.grantedCapabilities),
                    role: policy.role, allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools
                ), routeToolSupport: support
            ))
            let names = Set(catalog.definitions.map(\.name))
            XCTAssertTrue(names.isSuperset(of: ["file_actions", "context_builder", "ask_oracle", "oracle_chat_log"]), "\(profile)")
            XCTAssertTrue(names.isDisjoint(with: ["prompt", "workspace_context", "oracle_send"]), "\(profile)")
        }

        // The same retained visible host can admit an Oracle on its exact roots. Closing the
        // presenter settings owner leaves the host lease in force until execution retires.
        let connectionID = try XCTUnwrap(metadata.connectionID)
        let runID = try XCTUnwrap(session.runID)
        var tabContext = try XCTUnwrap(host.route.runRouteBindings.tabContextByConnectionID[connectionID])
        fixture.apiSettings.isOpenAIKeyValid = true
        let ask = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.askOracle, metadata: .init(connectionID: connectionID, clientName: nil, windowID: host.routeID, invocationID: UUID()))
        let request: [String: Value] = ["message": .string("Hold Oracle across workspace switch"), "model": .string(AIModel.gpt54Mini.rawValue), "additional_oracles": .array([])]
        let accepted = Task { @MainActor in try await host.executeHostOracle(name: MCPWindowToolName.askOracle, args: request, invocation: ask) }
        defer { accepted.cancel() }
        try await AsyncTestWait.waitUntil("visible host stream is open") { await oracle.isWaitingForSwitch }
        fixture.apiSettings.prepareForWindowClose()
        await oracle.finishSwitch()
        let answer = try await accepted.value
        XCTAssertEqual(answer.objectValue?["response"], .string("Workspace A"))
        func assertRevoked(_ reason: String, beforeLateResponse: @escaping @MainActor @Sendable () async throws -> Void) async throws {
            let rejected = Task { @MainActor in try await host.executeHostOracle(name: MCPWindowToolName.askOracle, args: request, invocation: ask) }
            defer { rejected.cancel() }
            try await AsyncTestWait.waitUntil("Oracle has started before " + reason) { await oracle.isWaitingForSwitch }
            let discovery = ParkedHostDiscovery()
            host.discoveryProviderForTesting = { _, _, _ in discovery }
            defer { host.discoveryProviderForTesting = nil }
            fixture.apiSettings.isClaudeCodeConnected = true
            fixture.apiSettings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
            var builderProfile = fixture.settingsStore.globalAgentModelsProfile()
            builderProfile.contextBuilderAgentRaw = AgentProviderKind.claudeCode.rawValue
            fixture.settingsStore.setGlobalAgentModelsProfile(builderProfile, contextBuilderWriteIntent: .userInitiated)
            let builderInvocation = ToolInvocationContext.trustedLocal(toolName: MCPWindowToolName.contextBuilder, metadata: ask.metadata)
            let building = Task { @MainActor in try await host.executeHostContextBuilder([:], invocation: builderInvocation) }
            defer { building.cancel() }
            try await AsyncTestWait.waitUntil("discovery has started before " + reason) { discovery.started }
            let file = fixture.root.appendingPathComponent("revoked.md")
            let afterFence = reason != "canonical roots removed"
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "file_actions"))
            let binding = MCPDomainToolBinding(definition: definition) { args in
                let outer = try XCTUnwrap(MCPDomainMutationCommitContext.controller)
                let controller = DomainMutationCommitController(admitPhysicalTargets: { paths, mappings in
                    try await outer.admitPhysicalTargets(paths, rootMappings: mappings)
                    if !afterFence { try await beforeLateResponse() }
                }, physicalMutationGuard: {
                    let receipt = try await outer.physicalMutationGuard()
                    if afterFence { try await beforeLateResponse() }
                    return receipt
                }, physicalMutationCapability: { try await outer.physicalMutationCapability() }, willCommit: { try await outer.willCommit() })
                return try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(controller) {
                    try await host.executeHostFileActions(args, invocation: .trustedLocal(toolName: "file_actions", metadata: ask.metadata))
                }
            }
            let security = DomainToolInvocationSecurityContext(
                principal: .init(principalID: UUID(), stableKey: "visible-action", displayName: "visible fixture", kind: .runScoped, assurance: .hostLaunchToken, processID: nil, runID: runID, provider: "fixture", verifiedIdentityFingerprint: nil),
                connectionID: connectionID, connectionGeneration: 1, invocationID: UUID(),
                runtimeID: fixture.runtime.identity.runtimeID, runtimeGeneration: fixture.runtime.identity.lifecycleGeneration,
                workspaceID: canonicalWorkspace.id, authorizedCanonicalRoots: [canonicalRoot], ephemeralGrantedToolNames: ["file_actions"]
            )
            let refused = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(security) {
                try await fixture.runtime.protectedMutationProvider.protectedBinding(binding)([
                    "action": .string("create"), "path": .string(file.path), "content": .string(reason)
                ])
            }
            XCTAssertEqual(refused.objectValue?["error_code"], .string("workspace_authority_superseded"))
            XCTAssertEqual(refused.objectValue?["retryable"], .bool(true))
            XCTAssertEqual(refused.objectValue?["operation_id"], .string(security.invocationID.uuidString))
            XCTAssertNotNil(refused.objectValue?["suggestion"]?.stringValue)
            let journal = try await fixture.runtime.mutationJournal.snapshot()
            XCTAssertEqual(journal.recordSnapshots.first { $0.operationID == security.invocationID.uuidString }?.status, .failedBeforeCommit)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            await oracle.finishSwitch()
            do {
                _ = try await rejected.value
                XCTFail("Revocation must fence an in-flight Oracle: " + reason)
            } catch let error as MCPFileToolAuthorityFailure { XCTAssertEqual(error, .superseded) }
            do {
                _ = try await building.value
                XCTFail("Discovery accepted a revoked origin: " + reason)
            } catch {}
            XCTAssertTrue(discovery.disposed)
            XCTAssertTrue(host.route.contextBuilderRuns.isEmpty)
        }
        func setCanonicalPaths(_ paths: [String]) async throws {
            let current = await fixture.authority.canonicalWorkspaceSnapshot(canonicalWorkspace.id)
            let snapshot = try XCTUnwrap(current)
            var document = canonicalWorkspace
            document.repoPaths = paths
            let receipt = try await fixture.authority.save(
                document,
                fileURL: fixture.workspaceURL,
                expectedWorkspaceRevision: snapshot.revisions.workingRevision,
                expectedContentDigest: snapshot.document.contentDigest
            )
            XCTAssertEqual(receipt.disposition, .applied)
        }
        try await assertRevoked("canonical roots removed") { try await setCanonicalPaths([]) }
        try await setCanonicalPaths(canonicalWorkspace.repoPaths)
        try await assertRevoked("same-ID writer replaced") {
            let successor = host.scope.makeSession(tabID: canonicalTab.id)
            successor.installPersistentSessionBinding(.init(tabID: canonicalTab.id, sessionID: sessionID, workspaceID: canonicalWorkspace.id))
            successor.installRunID(runID)
            host.scope.replaceSessions([canonicalTab.id: successor])
        }
        host.scope.replaceSessions([canonicalTab.id: session])
        let restored = try host.scope.admit(session: session, expectedWorkspaceID: canonicalWorkspace.id)
        tabContext.modelWriterAtBinding = .captured(restored.identity)
        host.route.runRouteBindings.tabContextByConnectionID[connectionID] = tabContext
        host.route.publishBinding(connectionID: connectionID, context: tabContext)
        await host.route.settleRoutingPublications()
        try await assertRevoked("catalog retired") {
            let handle = try XCTUnwrap(host.route.catalogHandle)
            await host.route.unregisterCatalog(handle)
            // A silent stream has to observe revocation without a final provider chunk.
            try await AsyncTestWait.waitUntil("revoked provider stream was cancelled", timeout: 6) { await oracle.abortedStreams["Hold Oracle across workspace switch", default: 0] > 0 }
        }
        let data = ChatDataService(workspaceStorageDirectory: fixture.runtime.configuration.workspaceStorageDirectory)
        let files = try await data.chatSessionFiles(for: canonicalWorkspace)
        XCTAssertEqual(files.count, 1, "Only the originally admitted successful chat may be published")
        await retireVisibleHost(host)
    }

    @MainActor
    func testOracleHistoryPublicationRequiresCurrentWriterAndUnchangedTranscript() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = WorkspaceModel(name: "Oracle commit", repoPaths: [], customStoragePath: directory)
        let data = ChatDataService(workspaceStorageDirectory: directory)
        let session = ChatSession(workspaceID: workspace.id, composeTabID: UUID())
        do {
            _ = try await data.saveOracleSession(session, for: workspace) { throw MCPFileToolAuthorityFailure.superseded }
            XCTFail("Revocation after encoding must discard the staged transcript")
        } catch MCPFileToolAuthorityFailure.superseded {}
        let empty = try await data.chatSessionFiles(for: workspace)
        XCTAssertTrue(empty.isEmpty)
        let original = try await data.saveOracleSession(session, for: workspace) {}
        var successor = original
        successor.name = "Current transcript"
        _ = try await data.saveOracleSession(successor, for: workspace) {}
        do {
            _ = try await data.saveOracleSession(original, for: workspace) {}
            XCTFail("An older transcript cannot overwrite a concurrent save")
        } catch let error as ChatToolError {
            XCTAssertTrue(error.localizedDescription.contains("changed"))
        }
        let final = try await data.oracleSession(id: session.id, workspace: workspace)
        XCTAssertEqual(final?.name, "Current transcript")
    }

    @MainActor
    func testPrepareVisibleAgentHostBootstrapsBeforeReadingCanonicalWorkspace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VisibleHostBootstrap-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let root = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspacesDir = directory.appendingPathComponent("workspaces", isDirectory: true)
        let eventsDir = directory.appendingPathComponent("events", isDirectory: true)
        let tempDir = directory.appendingPathComponent("temporary", isDirectory: true)
        let profileID = "visible-host-bootstrap-\(UUID())"

        var workspace = WorkspaceModel(
            name: "PreBootstrap",
            repoPaths: [root.path],
            customStoragePath: directory.appendingPathComponent("saved", isDirectory: true)
        )
        workspace.composeTabs = [ComposeTabState()]
        let workspaceURL = workspacesDir.appendingPathComponent("\(workspace.id.uuidString).json")

        let seedRuntime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: profileID, storageDirectory: directory,
            workspaceStorageDirectory: workspacesDir, eventDirectory: eventsDir,
            temporaryDirectory: tempDir, externalReloadInterval: nil
        ))
        try await seedRuntime.start()
        let seedAuthority = DomainWorkspaceAuthorityClient(store: seedRuntime.workspaceStore, windowID: 0)
        let created = try await seedAuthority.create(workspace, fileURL: workspaceURL)
        XCTAssertEqual(created.disposition, .applied)
        _ = await seedRuntime.shutdown()

        let coldRuntime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: profileID, storageDirectory: directory,
            workspaceStorageDirectory: workspacesDir, eventDirectory: eventsDir,
            temporaryDirectory: tempDir, externalReloadInterval: nil
        ))
        addTeardownBlock { _ = await coldRuntime.shutdown() }

        let beforeBootstrap = await coldRuntime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
        XCTAssertNil(beforeBootstrap, "Cold runtime must not have bootstrapped before host preparation")

        let (defaults, suiteName) = try makeIsolatedDefaults()
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: directory.appendingPathComponent("settings.json"))
        )
        let activations = AgentWorkspaceSessionIndexStore()
        let owner = activations.receiveWorkspaceSwitchNotification(workspace)
        let keys = KeyManager()
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false
        )
        let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let resources = AgentHostWorkspaceResources(files: files, contexts: coldRuntime.contextStore)
        let mcpService = MCPService(
            hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )

        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: workspace,
            owner: owner,
            activations: activations,
            resources: resources,
            apiSettings: apiSettings,
            settingsStore: settingsStore,
            runtime: coldRuntime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: settingsStore, service: mcpService
            )
        }
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let afterBootstrap = await coldRuntime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
        XCTAssertNotNil(afterBootstrap)
        XCTAssertTrue(host.workspaceActivation?.catalogFileLease?.rootsAreCurrent == true)
        XCTAssertTrue(host.route.hasCurrentModelCatalogRoute)

        await retireVisibleHost(host)
    }

    @MainActor
    private struct VisibleHostPreparationFixture {
        let directory: URL
        let root: URL
        let workspace: WorkspaceModel
        let workspaceURL: URL
        let runtime: MCPDomainRuntime
        let authority: DomainWorkspaceAuthorityClient
        let activations: AgentWorkspaceSessionIndexStore
        let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
        let apiSettings: APISettingsViewModel
        let settingsStore: GlobalSettingsStore
        let files: WorkspaceFileContextStore
        let resources: AgentHostWorkspaceResources
        let mcpService: MCPService
    }

    @MainActor
    private func makeVisibleHostPreparationFixture(
        activeSessionID: UUID? = nil,
        oracle: ControlledHostOracleTransport? = nil,
        renameTo: String? = nil,
        repoPaths: ((URL) -> [String])? = nil
    ) async throws -> VisibleHostPreparationFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VisibleHost-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "visible-host-\(UUID())", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("temporary"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let root = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: root.appendingPathComponent("note.txt"))
        var workspace = WorkspaceModel(
            name: "Original",
            repoPaths: repoPaths?(root) ?? [root.path],
            customStoragePath: renameTo == nil ? directory.appendingPathComponent("saved", isDirectory: true) : nil
        )
        workspace.composeTabs = [ComposeTabState()]
        workspace.composeTabs[0].activeAgentSessionID = activeSessionID
        // Register the same document that owns this fixture's Agent and Chat sidecars.
        let registered = workspace.customStoragePath ?? runtime.configuration.workspaceStorageDirectory
            .appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id), isDirectory: true)
        let workspaceURL = registered.appendingPathComponent("workspace.json")
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(workspace, fileURL: workspaceURL)
        XCTAssertEqual(created.disposition, .applied)
        if let renameTo {
            let renamed = await authority.updateMetadata(workspaceID: workspace.id, patch: .init(name: .set(renameTo)))
            XCTAssertEqual(renamed.disposition, .applied)
            let document = try XCTUnwrap(renamed.workspace).document
            XCTAssertEqual(document.fileURL.standardizedFileURL, workspaceURL.standardizedFileURL)
            workspace = try WorkspaceModel.sessionWorkspace(from: document)
            XCTAssertEqual(workspace.name, renameTo)
        }

        let (defaults, suiteName) = try makeIsolatedDefaults()
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: directory.appendingPathComponent("settings.json"))
        )
        let activations = AgentWorkspaceSessionIndexStore()
        let owner = activations.receiveWorkspaceSwitchNotification(workspace)
        let keys = KeyManager()
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys, sendPromptOverride: oracle.map { probe in { @Sendable in await probe.send($0, model: $1) } }), keyManager: keys, loadStoredDataOnInit: false
        )
        let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let resources = AgentHostWorkspaceResources(files: files, contexts: runtime.contextStore)
        let mcpService = MCPService(
            hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        return VisibleHostPreparationFixture(
            directory: directory,
            root: root,
            workspace: workspace,
            workspaceURL: workspaceURL,
            runtime: runtime,
            authority: authority,
            activations: activations,
            owner: owner,
            apiSettings: apiSettings,
            settingsStore: settingsStore,
            files: files,
            resources: resources,
            mcpService: mcpService
        )
    }

    @MainActor
    private func bindAgentRun(
        host: AgentSessionRuntimeHost, tab: ComposeTabState, sessionID: UUID, workspaceID: UUID
    ) async throws -> (AgentTabSession, AgentSessionRuntimeStore.Command, MCPRequestMetadata) {
        let session = host.scope.makeSession(tabID: tab.id)
        session.installPersistentSessionBinding(.init(
            tabID: tab.id, sessionID: sessionID, workspaceID: workspaceID
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        let runID = UUID()
        session.installRunID(runID)
        host.scope.replaceSessions([tab.id: session])
        let command = try host.scope.admit(session: session, expectedWorkspaceID: workspaceID)

        let connectionID = UUID()
        var tabContext = MCPTabContextSnapshot(
            tabID: tab.id,
            windowID: host.routeID,
            workspaceID: workspaceID,
            promptText: "",
            selection: tab.selection,
            selectedMetaPromptIDs: [],
            tabName: tab.name,
            runID: runID,
            activeAgentSessionID: sessionID,
            explicitlyBound: false
        )
        tabContext.routeOwnerIdentity = ObjectIdentifier(host.route)
        tabContext.modelWriterAtBinding = .captured(command.identity)
        host.route.runRouteBindings.tabContextByConnectionID[connectionID] = tabContext
        host.route.publishBinding(connectionID: connectionID, context: tabContext)
        await host.route.settleRoutingPublications()
        await ServerNetworkManager.shared.debugSeedConnectionRunRouting(
            connectionID: connectionID,
            runID: runID,
            purpose: .agentModeRun,
            windowID: host.routeID
        )

        addTeardownBlock { @MainActor in
            await ServerNetworkManager.shared.cleanupRunRoutingState(for: runID, windowID: host.routeID)
        }
        return (session, command, .init(connectionID: connectionID, clientName: nil, windowID: host.routeID))
    }

    @MainActor
    private func installTestVisibleExecution(
        _ host: AgentSessionRuntimeHost,
        roots: AgentHostWorkspaceResources.Lease,
        settings: GlobalSettingsStore,
        service: MCPService,
        suppressesSessionPersistence: Bool = true
    ) async throws {
        guard let activation = host.workspaceActivation, activation.workspaceLease === roots,
              let workspace = try? JSONDecoder().decode(WorkspaceModel.self, from: roots.snapshot.document.documentBytes)
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let storage = AgentSessionStorageInputs(
            workspaceID: workspace.id,
            workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in AgentSessionRestoreSupport.normalizedSessionTitle(nil) },
            isSuppressed: { suppressesSessionPersistence },
            attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
        )
        host.scope.persistence.composition = storage.persistenceComposition(
            scope: host.scope,
            canonicalStorage: .init(workspaceID: workspace.id) { id in
                guard let snapshot = await activation.authority.canonicalWorkspaceSnapshot(id),
                      snapshot.health != .removed else { return nil }
                return try? JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            }
        )
        let perf = AppAgentModePerfRecorder()
        host.scope.persistence.perfRecorder = perf
        try host.installHostRunExecution(
            sessionTitle: { _ in AgentSessionRestoreSupport.normalizedSessionTitle(nil) },
            settings: settings,
            perf: perf,
            diagnostics: AppAgentSessionLinkCatalogEventSink()
        )
        host.scope.mcp.codexCoordinator = host.codexCoordinator
        host.scope.mcp.claudeCoordinator = host.claudeCoordinator
        _ = host.scope.interactions(routeID: host.routeID, approvalStore: .shared)
        try await host.registerHostCatalog(service: service)
    }

    @MainActor
    private func retireVisibleHost(_ host: AgentSessionRuntimeHost) async {
        guard !host.scope.hasReleasedWriterClaims else { return }
        let drain = host.beginRetirement()
        drain.attemptRecovery()
        let settled = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(settled, .released)
    }

    func testCollectLegacyRuntimeDefaultsSerializesBooleanScalarFragments() throws {
        for value in [true, false] {
            let (defaults, suiteName) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(value, forKey: "agentModeAutoEditEnabled")

            let collected = AppDomainRuntimeComposition.collectLegacyRuntimeDefaults(from: defaults)
            let data = try XCTUnwrap(collected["agentModeAutoEditEnabled"])

            XCTAssertEqual(try JSONDecoder().decode(Bool.self, from: data), value)
            XCTAssertEqual(String(decoding: data, as: UTF8.self), value ? "true" : "false")
        }
    }

    func testCollectLegacyRuntimeDefaultsPreservesRawDataAlongsideBoolean() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let approvalBytes = Data([0x00, 0xFF, 0x7B, 0x01])
        defaults.set(approvalBytes, forKey: "workspace.approvalSettings")
        defaults.set(false, forKey: "agentModeAutoEditEnabled")

        let collected = AppDomainRuntimeComposition.collectLegacyRuntimeDefaults(from: defaults)

        XCTAssertEqual(collected["workspace.approvalSettings"], approvalBytes)
        let booleanData = try XCTUnwrap(collected["agentModeAutoEditEnabled"])
        XCTAssertFalse(try JSONDecoder().decode(Bool.self, from: booleanData))
    }

    func testCollectLegacyRuntimeDefaultsSkipsInvalidValueWithoutMutationAndIsRepeatable() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let invalidDate = Date(timeIntervalSince1970: 1_725_000_000)
        defaults.set(invalidDate, forKey: "workspace.approvalSettings")
        defaults.set(true, forKey: "agentModeAutoEditEnabled")

        let first = AppDomainRuntimeComposition.collectLegacyRuntimeDefaults(from: defaults)
        let second = AppDomainRuntimeComposition.collectLegacyRuntimeDefaults(from: defaults)

        XCTAssertEqual(first, second)
        XCTAssertNil(first["workspace.approvalSettings"])
        let booleanData = try XCTUnwrap(first["agentModeAutoEditEnabled"])
        XCTAssertTrue(try JSONDecoder().decode(Bool.self, from: booleanData))
        XCTAssertEqual(defaults.object(forKey: "workspace.approvalSettings") as? Date, invalidDate)
        XCTAssertEqual(defaults.object(forKey: "agentModeAutoEditEnabled") as? Bool, true)
    }

    @MainActor
    func testDetachedCanonicalHostUnifiesAgentRunAndAgentManageOperations() async throws {
        let sessionID = UUID()
        let parentID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        let savedFile = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(
                id: sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: tab.id,
                name: "Detached Canonical Worker",
                transcript: AgentTranscriptIO.buildTranscript(
                    from: [.user("persisted prompt", sequenceIndex: 0)],
                    terminalState: .idle
                ),
                agentKind: AgentProviderKind.claudeCode.rawValue,
                agentModel: "claude-sonnet-4-5",
                parentSessionID: parentID,
                isMCPOriginated: true
            ),
            for: fixture.workspace
        )
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: true
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let (session, command, _) = try await bindAgentRun(
            host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
        )
        session.selectedAgent = .claudeCode
        session.isMCPOriginated = true
        session.parentSessionID = parentID
        session.appendItem(.user("detached live prompt", sequenceIndex: 0))
        session.appendItem(.assistant("detached live reply", sequenceIndex: 1))
        session.runState = .waitingForApproval

        let interactions = try XCTUnwrap(host.scope.installedInteractions)
        let mcpContext = try await host.scope.mcp.activateControlContext(
            command: command, activationID: UUID(), originatingConnectionID: UUID(),
            taskLabelKind: .engineer, startPending: false, markSessionAsMCPOriginated: true,
            requireInactiveRunState: false,
            resources: .init(
                approvalStore: interactions.approvalStore,
                approvalScope: interactions.approvalScope(for: session),
                providerBindings: host.providerBindingService,
                perfRecorder: session.perfRecorder
            ),
            revalidateAdmission: { _ in }
        )
        addTeardownBlock { @MainActor in
            session.runState = .idle
            session.isDirty = false
            _ = await host.scope.mcp.deactivateControlContext(
                session: session, expectedContext: mcpContext,
                approvalStore: interactions.approvalStore, cleanupRegistration: true
            )
        }

        let approval = AgentApprovalRequest(
            requestID: .acp("detached-permission"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "thread-detached",
            turnID: "turn-detached",
            itemID: "item-detached",
            command: "git status",
            plainApproveAvailable: true
        )
        session.enqueuePendingApproval(approval)
        host.scope.mcp.handleObservedMCPStateChange(for: session)

        // Open a separate window on a different workspace (simulating A -> B switch).
        let windowB = WindowState(
            domainRuntime: fixture.runtime,
            visibleAgentProviderResources: .live(),
            mcpTransport: fixture.mcpService
        )
        await windowB.joinDomainWorkspaceBridgeForTesting()
        WindowStatesManager.shared.registerWindowState(windowB)
        addTeardownBlock { @MainActor in
            await windowB.tearDown()
            WindowStatesManager.shared.unregisterWindowState(windowB)
        }
        let workspaceB = WorkspaceModel(name: "Other Workspace", repoPaths: [])
        windowB.workspaceManager.workspaces = [workspaceB, fixture.workspace]
        windowB.workspaceManager.activeWorkspace = workspaceB

        // 1. Provenance resolves from the detached canonical host despite windowB showing Workspace B.
        let provenance = await AgentSessionTargetOperationGuard.provenance(
            for: sessionID, agentModeVM: windowB.agentModeViewModel, workspace: workspaceB
        )
        XCTAssertEqual(provenance, DomainAgentSessionTargetProvenance.known(targetSessionID: sessionID, parentSessionID: parentID))

        // 2. agent_run poll and respond resolve directly against the detached canonical host.
        let runService = AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: { .init(connectionID: UUID(), clientName: "detached-test", windowID: windowB.windowID) },
            requireTargetWindow: { windowB },
            resolveRequestedTabID: { _ in nil },
            resolveSpawnParentSourceTabID: { _ in nil },
            resolveSpawnParentSessionID: { _, _ in nil },
            withHeartbeat: { _, _, _, _, op in try await op() },
            startRun: { _, _, _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("startRun unused")
            }
        )
        let pollArgs: [String: MCP.Value] = ["session_id": .string(sessionID.uuidString)]
        // A panel scoped to B cannot poll or send to A's detached writer,
        // even when a saved row in B names exactly the same session.
        for op in ["poll", "steer"] {
            var scoped = pollArgs
            scoped["op"] = .string(op)
            scoped["expected_workspace_id"] = .string(workspaceB.id.uuidString)
            if op == "steer" { scoped["message"] = .string("Must not reach the detached writer") }
            do {
                _ = try await runService.execute(args: scoped)
                XCTFail("Scoped operation reached another workspace")
            } catch let MCPError.invalidParams(message) {
                XCTAssertTrue(message?.contains("expected workspace") == true)
            }
        }
        let pollValue = try await runService.executeWait(args: pollArgs, forcePoll: true)
        XCTAssertEqual(pollValue.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.waitingForInput.rawValue)
        XCTAssertEqual(pollValue.objectValue?["session_id"]?.stringValue, sessionID.uuidString)

        let respondArgs: [String: MCP.Value] = [
            "session_id": .string(sessionID.uuidString),
            "interaction_id": .string(approval.id.uuidString),
            "response": .string("accept")
        ]
        let respondValue = try await runService.executeRespond(args: respondArgs)
        XCTAssertNil(session.pendingApproval)
        XCTAssertNotEqual(respondValue.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.expired.rawValue)

        // Detached respond with wait=true clears the answered approval in the store and blocks until the next prompt.
        let chainedApprovalA = AgentApprovalRequest(
            id: UUID(),
            requestID: .acp("detached-wait-a"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "detached-thread",
            turnID: "detached-turn",
            itemID: "detached-item-a",
            reason: "first detached tool",
            plainApproveAvailable: true
        )
        session.enqueuePendingApproval(chainedApprovalA)
        session.runState = .waitingForApproval
        await host.scope.mcp.publishObservedMCPStateChangeNow(for: session)

        let detachedRespondWait = Task { @MainActor in
            try await runService.executeRespond(args: [
                "session_id": .string(sessionID.uuidString),
                "interaction_id": .string(chainedApprovalA.id.uuidString),
                "response": .string("accept"),
                "wait": .bool(true),
                "timeout_seconds": .int(5)
            ])
        }
        defer { detachedRespondWait.cancel() }
        try await AsyncTestWait.waitUntil("detached respond cleared first approval") {
            session.pendingApproval == nil && session.runState == .running
        }
        let chainedApprovalB = AgentApprovalRequest(
            id: UUID(),
            requestID: .acp("detached-wait-b"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "detached-thread",
            turnID: "detached-turn",
            itemID: "detached-item-b",
            reason: "second detached tool",
            plainApproveAvailable: true
        )
        session.enqueuePendingApproval(chainedApprovalB)
        session.runState = .waitingForApproval
        host.scope.mcp.handleObservedMCPStateChange(for: session)
        let detachedWaitedValue = try await detachedRespondWait.value
        XCTAssertEqual(detachedWaitedValue.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.waitingForInput.rawValue)
        XCTAssertEqual(detachedWaitedValue.objectValue?["interaction_id"]?.stringValue, chainedApprovalB.id.uuidString)
        session.clearPendingApprovals()
        session.runState = .running
        await host.scope.mcp.publishObservedMCPStateChangeNow(for: session)

        do {
            let links = try XCTUnwrap(host.scope.linkExecution)
            let waitID = UUID()
            let attempt = session.beginRunAttempt(source: "detached reply followed by presentation")
            let gate = session.codexDispatchSerialGate.issueTicket()
            let waiter = Task { @MainActor in
                try await links.waitForInstruction(command: command, waitID: waitID, prompt: "Next?", timeoutSeconds: nil)
            }
            defer {
                session.codexDispatchSerialGate.finish(gate)
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                waiter.cancel()
                _ = session.endRunAttempt(ifCurrent: attempt, source: "detached reply followed by presentation")
            }
            try await AsyncTestWait.waitUntil("detached instruction wait installed") {
                session.instructionWaitID == waitID && session.instructionContinuation != nil
            }
            let text = "reply queued before attaching a presenter"
            let pendingReply = Task { @MainActor in
                try await runService.executeRespond(args: [
                    "session_id": .string(sessionID.uuidString),
                    "interaction_id": .string(waitID.uuidString),
                    "response": .string(text)
                ])
            }
            defer { pendingReply.cancel() }
            try await AsyncTestWait.waitUntil("detached reply published before dispatch") {
                session.items.contains { $0.kind == .user && $0.text == text }
            }

            let attachment = host.scope.presentation.attach(session, presenter: TestAgentSessionPresenter())
            defer { host.scope.presentation.detach(attachment) }
            XCTAssertTrue(command.isCurrent)
            XCTAssertFalse(AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(command.writer))
            XCTAssertFalse(windowB.agentModeViewModel.presentsRuntimeScope(host.scope))
            session.codexDispatchSerialGate.finish(gate)

            let receipt = try await pendingReply.value
            let delivered = try await waiter.value
            XCTAssertEqual(delivered.text, text)
            XCTAssertEqual(receipt.objectValue?["session_id"]?.stringValue, sessionID.uuidString)
            XCTAssertEqual(receipt.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.running.rawValue)
            XCTAssertEqual(session.items.count(where: { $0.kind == .user && $0.text == text }), 1)
        }

        // 3. agent_manage get_log, extract_handoff, and stop_session resolve the live detached host.
        let manageService = AgentManageMCPToolService(
            toolName: MCPWindowToolName.agentManage,
            captureRequestMetadata: { .init(connectionID: UUID(), clientName: "detached-test", windowID: windowB.windowID) },
            requireTargetWindow: { windowB },
            resolveSpawnSourceTabID: { _ in nil },
            resolveSpawnParentSessionID: { _, _ in nil },
            bindCurrentRequestToTab: { _, _ in }
        )
        do {
            _ = try await manageService.executeGetLog(args: [
                "session_id": .string(sessionID.uuidString), "expected_workspace_id": .string(workspaceB.id.uuidString)
            ])
            XCTFail("Scoped get_log returned another workspace's transcript")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("expected workspace") == true)
        }
        let sessionRefArgs: [String: MCP.Value] = ["session_id": .string(sessionID.uuidString)]
        do {
            // B is still switching workspaces. A's independent host owns this transcript.
            let caller = windowB.agentModeViewModel.runtimeSessionStore
            XCTAssertFalse(caller === host.scope)
            let wasPending = caller.isAwaitingWorkspaceAdoption
            caller.setWorkspaceAdoptionPending(true)
            defer { caller.setWorkspaceAdoptionPending(wasPending) }
            XCTAssertTrue(windowB.agentModeViewModel.isAwaitingWorkspaceAdoption)
            XCTAssertTrue(command.isCurrent)
            let logValue = try await manageService.executeGetLog(args: sessionRefArgs)
            XCTAssertTrue(logValue.objectValue?["transcript_xml"]?.stringValue?.contains("detached live reply") == true)
            let handoffValue = try await manageService.executeExtractHandoff(args: sessionRefArgs)
            XCTAssertEqual(handoffValue.objectValue?["source"]?.stringValue, "live")
            XCTAssertTrue(handoffValue.objectValue?["handoff_xml"]?.stringValue?.contains("detached live reply") == true)
        }
        do {
            host.scope.setWorkspaceAdoptionPending(true)
            defer { host.scope.setWorkspaceAdoptionPending(false) }
            XCTAssertFalse(command.isCurrent)
            do {
                _ = try await manageService.executeGetLog(args: sessionRefArgs)
                XCTFail("The detached writer's own adoption must still block transcript reads")
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, "The session transcript is unavailable.")
            }
        }
        XCTAssertTrue(command.isCurrent)

        session.runState = .running
        let stopValue = try await manageService.executeStopSession(args: sessionRefArgs)
        XCTAssertEqual(stopValue.objectValue?["stop_requested"]?.boolValue, true)
        XCTAssertEqual(stopValue.objectValue?["is_live"]?.boolValue, true)

        // 4. cleanup_sessions on Workspace A MUST NOT unlink the persisted session owned by the detached host.
        windowB.workspaceManager.activeWorkspace = fixture.workspace
        let cleanupArgs: [String: MCP.Value] = ["session_ids": .array([.string(sessionID.uuidString)])]
        let cleanupValue = try await manageService.executeCleanupSessions(args: cleanupArgs)
        XCTAssertEqual(cleanupValue.objectValue?["deleted_count"]?.intValue, 0)
        XCTAssertEqual(cleanupValue.objectValue?["skipped_count"]?.intValue, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedFile.path))
    }

    @MainActor
    private func verifyDetachedChildCensus(
        _ candidate: AgentSessionLinkEndpointCandidate, store: AgentSessionRuntimeStore, fixture: VisibleHostPreparationFixture
    ) async throws {
        let manager = WindowStatesManager.shared
        let scope = store.makeScope()
        defer { scope.removeAllSessions() }
        var observed: DomainAgentSessionLaneBoard?
        let token = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkInstallObservation(for: candidate) {
            observed = manager.sessionLinkHost.agentSessionLinkObservationSnapshot(for: candidate).board
        })
        defer { token.invalidate() }
        await manager.sessionLinkHost.agentSessionLinkRefreshSubagentCensus(for: [candidate])
        XCTAssertEqual(manager.sessionLinkHost.agentSessionLinkObservationSnapshot(for: candidate).board.directRunningHelperCount, 0)
        let child = AgentTabSession(tabID: UUID())
        child.installPersistentSessionBinding(.init(tabID: child.tabID, sessionID: UUID(), workspaceID: candidate.workspaceID))
        child.parentSessionID = candidate.sessionID
        child.runState = .running
        scope.installSession(child)
        await manager.sessionLinkHost.agentSessionLinkRefreshSubagentCensus(for: [candidate])
        XCTAssertEqual(manager.sessionLinkHost.agentSessionLinkObservationSnapshot(for: candidate).board.directRunningHelperCount, 1)
        child.runState = .completed
        try await AsyncTestWait.waitUntil("detached parent observed child completion") { observed?.subagentFinished == 1 }

        var tab = ComposeTabState()
        tab.activeAgentSessionID = child.activeAgentSessionID
        func publish(stashed: Bool, revision: UInt64) throws {
            var workspace = fixture.workspace
            if stashed { workspace.stashedTabs.append(StashedTab(tab: tab)) }
            else { workspace.composeTabs.append(tab) }
            let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(workspace), fileURL: fixture.workspaceURL)
            manager.sessionLinkHost.publishCanonicalOversightMetadata([.init(
                document: document, revisions: .init(workingRevision: revision, savedRevision: revision, dirtyRevision: nil),
                health: .writable, contexts: []
            )])
        }
        try publish(stashed: false, revision: 100)
        try publish(stashed: true, revision: 101)
        try await AsyncTestWait.waitUntil("stash removes the idle child without polling") {
            observed?.subagentFinished == 0 && observed?.directRunningHelperCount == 0 && observed?.children.isEmpty == true
        }
        child.runState = .running
        try await AsyncTestWait.waitUntil("running writer overrides the stash") { observed?.directRunningHelperCount == 1 }
        XCTAssertEqual(observed?.children.first?.sessionID, child.activeAgentSessionID)
        child.runState = .completed
        try await AsyncTestWait.waitUntil("completed writer returns to the stash") {
            observed?.directRunningHelperCount == 0 && observed?.subagentFinished == 0
        }
        try publish(stashed: false, revision: 102)
        try await AsyncTestWait.waitUntil("restore returns the idle child without polling") { observed?.subagentFinished == 1 }
    }

    @MainActor
    func testDetachedCanonicalHostVisibleInCommandCenterCensusAndConversationHost() async throws {
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: true
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let (session, _, _) = try await bindAgentRun(
            host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
        )
        addTeardownBlock { @MainActor in
            session.runState = .idle
            session.isDirty = false
        }
        session.appendItem(.user("detached cc prompt", sequenceIndex: 0))
        session.appendItem(.assistant("detached cc live output", sequenceIndex: 1))
        session.runState = .running

        XCTAssertNil(host.workspaceActivation?.retainedCarrierSessionID)
        let samples = WindowStatesManager.shared.sessionLinkHost.savedHostStatusSamples()
        let sample = try XCTUnwrap(samples.first(where: { $0.candidate.sessionID == sessionID }))
        XCTAssertEqual(sample.candidate.workspaceID, fixture.workspace.id)
        XCTAssertNotNil(sample.status)
        let cold = AgentSessionLinkCensusObservation(workspaceID: fixture.workspace.id, runtime: host.scope.store)
        try await cold.refresh(from: XCTUnwrap(host.workspaceActivation))
        XCTAssertNil(cold.snapshot(for: host.workspaceActivation?.censusWorkspace), "Metadata alone cannot establish active tab membership")
        try await verifyDetachedChildCensus(sample.candidate, store: host.scope.store, fixture: fixture)

        let row = CommandCenterSessionRow(
            sessionID: sessionID,
            workspaceID: fixture.workspace.id,
            tabID: tab.id,
            name: "Detached Host Session",
            provider: nil,
            attention: .working,
            detail: nil,
            provenance: .live(sample.candidate.domainEndpoint, sequence: 1, observedAt: Date())
        )
        let loadResult = await CommandCenterConversationHost.load(
            row, isEnabled: { true }, workspaceStore: fixture.runtime.workspaceStore
        )
        guard case let .ready(source) = loadResult else {
            return XCTFail("Expected detached canonical host to load as live .ready source, got \(loadResult)")
        }
        let snapshot: CommandCenterConversationModel.Snapshot = try XCTUnwrap(source.snapshot(50))
        XCTAssertNil(snapshot.windowID)
        XCTAssertEqual(snapshot.runState, AgentSessionRunState.running.rawValue)
        XCTAssertTrue(snapshot.rows.contains(where: { $0.text.contains("detached cc live output") }))

        let presenter = host.scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
            canPublishActiveTranscriptBindings: { _ in false }
        ))
        defer { host.scope.presentation.detach(presenter) }
        let invocationID = UUID()
        let update = host.codexCoordinator.applyLiveBashRunningUpdate(
            .init(invocationID: invocationID, processID: nil, appendedOutput: "canonical running output", sealsAssistantBoundary: false),
            session: session,
            observedAt: Date()
        )
        XCTAssertEqual(update, .materializedTranscript)
        XCTAssertTrue(session.items.contains {
            $0.toolInvocationID == invocationID && $0.toolResultJSON?.contains("canonical running output") == true
        })
    }

    @MainActor
    func testDetachedCanonicalHostSupportsRemoteRespondCancelAndCodexToolLock() async throws {
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: true
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let (session, _, _) = try await bindAgentRun(
            host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
        )
        addTeardownBlock { @MainActor in
            session.runState = .idle
            session.isDirty = false
        }
        session.selectedAgent = .codexExec
        session.runState = .waitingForApproval
        let approval = AgentApprovalRequest(
            requestID: .acp("remote-detached-permission"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "thread-remote",
            turnID: "turn-remote",
            itemID: "item-remote",
            command: "ls",
            plainApproveAvailable: true
        )
        session.enqueuePendingApproval(approval)

        XCTAssertTrue(WindowRemoteAgentControlService.hasActiveRetainedCodexRun())

        let remoteService = WindowRemoteAgentControlService(windowStatesManager: WindowStatesManager.shared)
        let respondReply = try await remoteService.execute(
            RemoteCommandRequest(
                operation: .respond,
                workspaceID: fixture.workspace.id.uuidString,
                sessionID: sessionID,
                interactionID: approval.id,
                decision: "accept"
            ),
            authorizeDispatch: {}
        )
        XCTAssertTrue(respondReply.accepted)
        XCTAssertNil(session.pendingApproval)

        session.runState = .running
        let cancelReply = try await remoteService.execute(
            RemoteCommandRequest(
                operation: .cancel,
                workspaceID: fixture.workspace.id.uuidString,
                sessionID: sessionID
            ),
            authorizeDispatch: {}
        )
        XCTAssertTrue(cancelReply.accepted)
        XCTAssertFalse(session.runState.isActive)
        XCTAssertFalse(WindowRemoteAgentControlService.hasActiveRetainedCodexRun())
    }

    @MainActor
    func testDetachedCanonicalHostRemoteSnapshotBootstrapReadHistoryAndGatewayEvents() async throws {
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        _ = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(
                id: sessionID,
                workspaceID: fixture.workspace.id,
                composeTabID: tab.id,
                name: "Detached Remote Session",
                transcript: AgentTranscriptIO.buildTranscript(
                    from: [.user("stale persisted prompt", sequenceIndex: 0)],
                    terminalState: .idle
                ),
                agentKind: AgentProviderKind.codexExec.rawValue,
                agentModel: "gpt-5.4"
            ),
            for: fixture.workspace
        )
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: true
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let (session, _, _) = try await bindAgentRun(
            host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
        )
        addTeardownBlock { @MainActor in
            session.runState = .idle
            session.isDirty = false
        }
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-5.4"

        // Create a real image file under the detached host's managed attachment retainedRoot.
        let location = try XCTUnwrap(host.scope.attachments.configuration?.location(session))
        let retainedRoot = try XCTUnwrap(location.retainedRoot)
        let retainedSessionDir = retainedRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: retainedSessionDir, withIntermediateDirectories: true)
        let attachmentID = UUID()
        let imageURL = retainedSessionDir.appendingPathComponent("\(attachmentID.uuidString).png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        try pngBytes.write(to: imageURL)
        let imageAttachment = AgentFileAttachment(
            id: attachmentID,
            source: .localFile(path: imageURL.path),
            title: "Detached Screenshot",
            kind: .image,
            fileName: imageURL.lastPathComponent,
            byteCount: pngBytes.count
        )

        let userItem = AgentChatItem.user(
            AgentMCPResidentTaskEnvelope.frame("hello detached with Bearer sk-secret-12345"),
            attachments: [imageAttachment],
            sequenceIndex: 0
        )
        session.appendItem(userItem)
        // Use the same compacted row and retained result that a live session exposes.
        let patch = "--- a/Foo.swift\n+++ b/Foo.swift\n@@ -1 +1 @@\n-old\n+new"
        let encodedPatch = try String(decoding: JSONEncoder().encode(patch), as: UTF8.self)
        let editResult = #"""
        {"structuredContent":{"status":"success","edits_requested":1,"edits_applied":1,
        "added_lines":1,"deleted_lines":1,"card_unified_diff":\#(encodedPatch)}}
        """#
        let toolResultItem = AgentChatItem.toolResult(
            name: "apply_edits", argsJSON: #"{"path":"Foo.swift"}"#,
            resultJSON: editResult, isError: false, sequenceIndex: 1
        )
        session.appendItem(toolResultItem)
        session.compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap()
        XCTAssertEqual(session.ephemeralToolResultPayloadByItemID[toolResultItem.id], editResult)
        session.appendItem(.assistant("detached live output", sequenceIndex: 2))
        session.runState = .running

        // A persisted compacted prefix has no raw working rows. A detached live update
        // still needs to return those older turns on the same Remote transcript.
        let archivedTurn = AgentTranscriptTurn(
            retentionTier: .archived,
            summary: .init(
                requestText: "archived request", conclusionText: "archived detached answer",
                compactConclusionText: nil, middleSummaryText: nil, toolCount: 0,
                notableToolNames: [], keyPaths: [], compactedActivityCount: 1, hadWarning: false, hadError: false
            ),
            terminalState: .completed, startedAt: .distantPast, lastActivityAt: .distantPast, completedAt: .distantPast
        )
        session.transcript.turns.insert(archivedTurn, at: 0)

        // 1. Zero open windows: workspace catalog, session query (bootstrap + full), and catalog service all surface the detached host.
        let workspaces = await WorkspaceManagerRemoteCatalogService(windows: []).allSavedWorkspaces()
        let workspaceRecord = try XCTUnwrap(workspaces.first(where: { $0.workspaceID == fixture.workspace.id }))
        XCTAssertFalse(workspaceRecord.isOpen)
        XCTAssertTrue(workspaceRecord.activeSessionIDs.contains(sessionID))
        XCTAssertEqual(workspaceRecord.repositoryRootSummary, fixture.root.lastPathComponent)
        XCTAssertFalse(workspaceRecord.repositoryRootSummary?.contains("/") ?? false)

        let tracker = RemoteTranscriptRevisionTracker()
        let sessionQuery = AgentModeRemoteSessionQueryService(contexts: [], windows: [], revisionTracker: tracker)
        // Capture the pending read first. Settle canonical maintenance before the full
        // query even on runners where the observer would normally finish later.
        session.derivedTranscriptSyncState = nil
        let bootstrapSessions = await sessionQuery.bootstrapRemoteSessions()
        let bootstrapRecord = try XCTUnwrap(bootstrapSessions.first(where: { $0.sessionID == sessionID }))
        XCTAssertTrue(bootstrapRecord.isLive)
        XCTAssertEqual(bootstrapRecord.runState, .working)
        XCTAssertEqual(bootstrapRecord.transcriptRevision, 1)

        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(
            for: session, reason: .liveMutation, buildDisplayProjection: false
        )
        let fullSessions = await sessionQuery.remoteSessions()
        XCTAssertEqual(fullSessions.count(where: { $0.sessionID == sessionID }), 1)
        XCTAssertEqual(fullSessions.first(where: { $0.sessionID == sessionID })?.transcriptRevision, bootstrapRecord.transcriptRevision)

        let catalog = await DesktopRemoteCatalogService(agentModes: []).remoteCatalog()
        XCTAssertEqual(catalog.metadata?.toolCatalog?.isMutable, false)

        // 2. WindowRemoteReadService: live transcript (unwrapped envelope, secret redacted, ephemeral diff), image, workspaceScope, history.
        let readService = WindowRemoteReadService(contexts: [], windows: [], revisionTracker: tracker)
        let page = try await readService.transcript(
            sessionID: sessionID,
            paging: .recentBackward(before: nil),
            limit: 50,
            includeDetails: true
        )
        XCTAssertTrue(page.items.contains(where: { $0.text?.contains("hello detached") == true }))
        XCTAssertFalse(page.items.contains(where: { $0.text?.contains("sk-secret-12345") == true }))
        XCTAssertTrue(page.items.contains(where: { $0.text?.contains("detached live output") == true }))
        XCTAssertEqual(page.transcriptRevision, bootstrapRecord.transcriptRevision)
        let editRow = try XCTUnwrap(page.items.first { $0.id == toolResultItem.id })
        XCTAssertTrue(editRow.summaryOnly)
        XCTAssertEqual(editRow.detail?.diffPreview?.files.first?.patch, patch)
        XCTAssertTrue(page.items.contains {
            $0.turnID == archivedTurn.id && $0.summaryOnly && $0.text == "archived detached answer"
        })

        let scopedReadService = WindowRemoteReadService(contexts: [], windows: [], workspaceScope: UUID())
        do {
            _ = try await scopedReadService.transcript(
                sessionID: sessionID, paging: .recentBackward(before: nil), limit: 10, includeDetails: false
            )
            XCTFail("Foreign workspaceScope must not read detached session")
        } catch RemoteReadServiceError.sessionNotFound {}

        let imageChunk = try await readService.imageAttachment(
            RemoteImageAttachmentRequest(
                sessionID: sessionID,
                itemID: userItem.id,
                attachmentID: imageAttachment.id,
                variant: .original
            )
        )
        XCTAssertEqual(imageChunk.bytes, pngBytes)

        let savedID = UUID()
        let savedAttachmentID = UUID()
        let savedDirectory = retainedRoot.appendingPathComponent(savedID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: savedDirectory, withIntermediateDirectories: true)
        let savedImageURL = savedDirectory.appendingPathComponent("\(savedAttachmentID.uuidString).png")
        try pngBytes.write(to: savedImageURL)
        let savedAttachment = AgentFileAttachment(
            id: savedAttachmentID,
            source: .localFile(path: savedImageURL.path),
            title: "Saved Screenshot",
            kind: .image,
            fileName: savedImageURL.lastPathComponent,
            byteCount: pngBytes.count
        )
        let savedItem = AgentChatItem.user("unloaded saved sibling", attachments: [savedAttachment], sequenceIndex: 0)
        _ = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(
                id: savedID,
                workspaceID: fixture.workspace.id,
                name: "Unloaded Saved Sibling",
                transcript: AgentTranscriptIO.buildTranscript(from: [savedItem], terminalState: .idle),
                agentKind: AgentProviderKind.codexExec.rawValue,
                agentModel: "gpt-5.4"
            ),
            for: fixture.workspace
        )
        let historyPage = try await readService.history(RemoteHistoryRPCRequest(workspaceID: fixture.workspace.id))
        XCTAssertTrue(historyPage.entries.contains(where: { $0.id == sessionID && $0.runState == .working }))
        XCTAssertTrue(historyPage.entries.contains(where: { $0.id == savedID }))
        let savedPage = try await readService.transcript(
            sessionID: savedID, paging: .recentBackward(before: nil), limit: 10, includeDetails: false
        )
        XCTAssertEqual(savedPage.items.first?.text, "unloaded saved sibling")
        let savedImageRequest = RemoteImageAttachmentRequest(
            sessionID: savedID, itemID: savedItem.id, attachmentID: savedAttachmentID, variant: .original
        )
        let savedImage = try await readService.imageAttachment(savedImageRequest)
        XCTAssertEqual(savedImage.bytes, pngBytes)
        do {
            _ = try await scopedReadService.imageAttachment(savedImageRequest)
            XCTFail("Foreign workspaceScope must not read a saved sibling attachment")
        } catch RemoteImageReadError.unavailable {}

        // 3. RemoteGatewayController: zero-window snapshot, sleep assertion, and live-state transition events.
        let gateway = RemoteGatewayController()
        gateway.configure(windowStatesManager: WindowStatesManager.shared)
        addTeardownBlock { @MainActor in gateway.stop() }
        let initialSnapshot = await gateway.test_snapshot(bootstrap: true)
        XCTAssertTrue(initialSnapshot.workspaces.contains(where: { $0.workspaceID == fixture.workspace.id.uuidString }))
        XCTAssertTrue(initialSnapshot.sessions.contains(where: { $0.sessionID == sessionID && $0.runState == .working }))

        await gateway.test_publishLiveStateChanges()
        XCTAssertTrue(gateway.availabilityController.preventsIdleSleepForActiveRun)
        let baselineCursor = await (gateway.test_snapshot()).eventCursor

        let approval = AgentApprovalRequest(
            requestID: .acp("gateway-detached-approval"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "thread-gw",
            turnID: "turn-gw",
            itemID: "item-gw",
            command: "ls",
            plainApproveAvailable: true
        )
        session.appendItem(.assistant("need approval", sequenceIndex: 3))
        session.enqueuePendingApproval(approval)
        session.runState = .waitingForApproval
        await gateway.test_publishLiveStateChanges()
        let waitingEvents = await gateway.test_replayEvents(after: baselineCursor)
        XCTAssertTrue(waitingEvents.contains(where: { $0.type == .transcriptItemsAppended }))
        XCTAssertTrue(waitingEvents.contains(where: { $0.type == .runWaitingForInput || $0.type == .interactionCreated }))

        let waitingCursor = waitingEvents.last?.sequence ?? baselineCursor
        session.clearPendingApprovals()
        session.runState = .completed
        await gateway.test_publishLiveStateChanges()
        let completedEvents = await gateway.test_replayEvents(after: waitingCursor)
        XCTAssertTrue(completedEvents.contains(where: { $0.type == .runCompleted }))
        XCTAssertFalse(gateway.availabilityController.preventsIdleSleepForActiveRun)

        let completedCursor = try XCTUnwrap(completedEvents.last?.sequence)
        await gateway.test_publishLiveStateChanges(timerPoll: true)
        session.originWorkflowDisplayName = "Workflow only"
        await gateway.test_publishLiveStateChanges(timerPoll: true)
        await gateway.test_refreshBeforeRemoteRead()
        let updates = await gateway.test_replayEvents(after: completedCursor)
        XCTAssertTrue(updates.contains { event in
            guard event.type == .sessionUpdated, case let .session(summary) = event.payload else { return false }
            return summary.sessionID == sessionID && summary.workflow == "Workflow only"
        })
    }

    @MainActor
    func testDetachedCanonicalHostRemoteContinueRunSteerBlockingAndAuthFence() async throws {
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let tab = try XCTUnwrap(fixture.workspace.composeTabs.first)
        let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
            workspace: fixture.workspace, owner: fixture.owner, activations: fixture.activations,
            resources: fixture.resources, apiSettings: fixture.apiSettings,
            settingsStore: fixture.settingsStore, runtime: fixture.runtime
        ) { host, roots in
            try await self.installTestVisibleExecution(
                host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                suppressesSessionPersistence: true
            )
        }
        host.scope.retainExecutableHost()
        addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

        let (session, command, _) = try await bindAgentRun(
            host: host, tab: tab, sessionID: sessionID, workspaceID: fixture.workspace.id
        )
        addTeardownBlock { @MainActor in
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
            session.runState = .idle
            session.isDirty = false
        }

        // Open a separate desktop window on Workspace B to prove detached continueRun never hijacks it.
        let workspaceB = WorkspaceModel(name: "Desktop Workspace B", repoPaths: [])
        let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: 0)
        _ = try await authority.create(
            workspaceB,
            fileURL: fixture.runtime.configuration.workspaceStorageDirectory
                .appendingPathComponent("\(workspaceB.id.uuidString).json")
        )
        let windowB = WindowState(
            domainRuntime: fixture.runtime,
            visibleAgentProviderResources: .live(),
            mcpTransport: fixture.mcpService
        )
        WindowStatesManager.shared.registerWindowState(windowB)
        addTeardownBlock { @MainActor in
            await windowB.tearDown()
            WindowStatesManager.shared.unregisterWindowState(windowB)
        }
        await windowB.workspaceManager.awaitWorkspaceReloadForTesting()
        try await AsyncTestWait.waitUntil("windowB projects Workspace B") {
            windowB.workspaceManager.workspace(withID: workspaceB.id) != nil
        }
        let switchedB = await windowB.workspaceManager.requestWorkspaceSwitch(
            to: workspaceB, reason: "detachedRemoteTestB", silent: true
        )
        XCTAssertTrue(switchedB.didSwitch)
        XCTAssertEqual(windowB.workspaceManager.activeWorkspaceID, workspaceB.id)

        let remoteService = WindowRemoteAgentControlService(windowStatesManager: WindowStatesManager.shared)

        // 1. Pending blocking approval returns a clean Remote rejection (never leaking MCP tool names).
        session.runState = .waitingForApproval
        session.enqueuePendingApproval(AgentApprovalRequest(
            requestID: .acp("blocking-approval"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "t", turnID: "turn", itemID: "item", command: "rm -rf /tmp/x",
            plainApproveAvailable: true
        ))
        do {
            _ = try await remoteService.execute(
                RemoteCommandRequest(
                    operation: .followUp,
                    workspaceID: fixture.workspace.id.uuidString,
                    sessionID: sessionID,
                    message: "should be blocked"
                ),
                authorizeDispatch: {}
            )
            XCTFail("Blocking approval must reject followUp")
        } catch let RemoteAgentControlServiceError.commandRejected(reason) {
            XCTAssertFalse(reason.contains("agent_run.respond"))
        }
        session.clearPendingApprovals()

        // 2. Active waiting-instruction run delivers detached steer without switching windowB.
        let links = try XCTUnwrap(host.scope.linkExecution)
        let waitID = UUID()
        let attempt = session.beginRunAttempt(source: "detached remote steer")
        let waiterTask = Task { @MainActor in
            try await links.waitForInstruction(command: command, waitID: waitID, prompt: "Next?", timeoutSeconds: nil)
        }
        defer {
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
            waiterTask.cancel()
            _ = session.endRunAttempt(ifCurrent: attempt, source: "detached remote steer")
        }
        try await AsyncTestWait.waitUntil("waiting continuation installed") {
            session.instructionWaitID == waitID && session.instructionContinuation != nil
        }

        // Revoked authorization must fail closed before touching the continuation or windowB.
        do {
            _ = try await remoteService.execute(
                RemoteCommandRequest(
                    operation: .steer,
                    workspaceID: fixture.workspace.id.uuidString,
                    sessionID: sessionID,
                    message: "unauthorized steer"
                ),
                authorizeDispatch: { throw RemoteAgentControlServiceError.commandRejected("revoked") }
            )
            XCTFail("Revoked authorization must reject detached steer")
        } catch RemoteAgentControlServiceError.commandRejected {}
        XCTAssertNotNil(session.instructionContinuation)

        let text = "steer detached host directly"
        let framed = AgentMCPResidentTaskEnvelope.frame(text)
        let gate = session.codexDispatchSerialGate.issueTicket()
        defer { session.codexDispatchSerialGate.finish(gate) }
        let pendingSteer = Task { @MainActor in
            try await remoteService.execute(
                RemoteCommandRequest(
                    operation: .steer,
                    workspaceID: fixture.workspace.id.uuidString,
                    sessionID: sessionID,
                    message: text
                ),
                authorizeDispatch: {}
            )
        }
        defer { pendingSteer.cancel() }
        try await AsyncTestWait.waitUntil("Remote steer published before dispatch") {
            session.items.contains { $0.kind == .user && $0.text == framed }
        }

        let attachment = host.scope.presentation.attach(session, presenter: TestAgentSessionPresenter())
        defer { host.scope.presentation.detach(attachment) }
        XCTAssertTrue(command.isCurrent)
        XCTAssertFalse(AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(command.writer))
        session.codexDispatchSerialGate.finish(gate)

        let steerReply = try await pendingSteer.value
        XCTAssertTrue(steerReply.accepted)
        let delivered = try await waiterTask.value
        XCTAssertTrue(delivered.text?.contains(text) == true)
        XCTAssertEqual(session.items.count(where: { $0.kind == .user && $0.text == framed }), 1)
        XCTAssertEqual(
            windowB.workspaceManager.activeWorkspaceID,
            workspaceB.id,
            "Detached Remote steer must not switch the user's visible desktop window"
        )
    }

    /// Matrix Row 4 (#1877): With Host A retained/detached and unrelated Workspace B visible
    /// (zero visible roots for A), registered `manage_worktree` list and bind through Host A's
    /// route must resolve only Host A's repositories/worktrees, persist bindings, and refuse
    /// after genuine activation release.
    @MainActor
    func testDetachedCanonicalHostRegisteredManageWorktreeListsAndBindsOnlyHostARootsWhileWorkspaceBVisible() async throws {
        let sessionID = UUID()
        let fixture = try await makeVisibleHostPreparationFixture(activeSessionID: sessionID)
        let git = try ReviewGitRepositoryFixture(parentDirectory: fixture.directory)
        addTeardownBlock { git.cleanup() }
        try git.initializeRepository(at: fixture.root)
        try git.write("host a file\n", to: "HostA.swift", at: fixture.root)
        try git.stage("HostA.swift", at: fixture.root)
        try git.commit("Initial host A", at: fixture.root)
        let worktreeA = git.sandbox.appendingPathComponent("row4-wt-a")
        _ = try git.runGit(["worktree", "add", "--detach", worktreeA.path, "HEAD"], at: fixture.root)

        let repoB = fixture.directory.appendingPathComponent("unrelated-repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        try git.initializeRepository(at: repoB)
        try git.write("workspace b file\n", to: "HostB.swift", at: repoB)
        try git.stage("HostB.swift", at: repoB)
        try git.commit("Initial host B", at: repoB)

        let targetSessionID = UUID()
        let targetTab = ComposeTabState(name: "Row 4 Target", activeAgentSessionID: targetSessionID)
        var workspaceA = fixture.workspace
        workspaceA.composeTabs.append(targetTab)
        let beforeSaveValue = await fixture.authority.canonicalWorkspaceSnapshot(fixture.workspace.id)
        let beforeSave = try XCTUnwrap(beforeSaveValue)
        let savedWorkspace = try await fixture.authority.save(
            workspaceA,
            fileURL: fixture.workspaceURL,
            expectedWorkspaceRevision: beforeSave.revisions.workingRevision,
            expectedContentDigest: beforeSave.document.contentDigest
        )
        XCTAssertEqual(savedWorkspace.disposition, .applied)
        _ = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(
                id: targetSessionID,
                workspaceID: workspaceA.id,
                composeTabID: targetTab.id,
                name: targetTab.name,
                items: [],
                agentKind: AgentProviderKind.codexExec.rawValue,
                parentSessionID: sessionID
            ),
            for: workspaceA
        )

        try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
            let host = try await WindowStateCompositionFactory.prepareVisibleAgentHost(
                workspace: workspaceA, owner: fixture.owner, activations: fixture.activations,
                resources: fixture.resources, apiSettings: fixture.apiSettings,
                settingsStore: fixture.settingsStore, runtime: fixture.runtime
            ) { host, roots in
                try await self.installTestVisibleExecution(
                    host, roots: roots, settings: fixture.settingsStore, service: fixture.mcpService,
                    suppressesSessionPersistence: false
                )
            }
            host.scope.retainExecutableHost()
            addTeardownBlock { @MainActor in await self.retireVisibleHost(host) }

            let tab = try XCTUnwrap(workspaceA.composeTabs.first)
            let (session, _, metadata) = try await bindAgentRun(
                host: host, tab: tab, sessionID: sessionID, workspaceID: workspaceA.id
            )
            // Add an idle sibling session on Host A so the active MCP caller can bind a worktree onto it.
            let targetSession = host.scope.makeSession(tabID: targetTab.id)
            targetSession.installPersistentSessionBinding(.init(
                tabID: targetTab.id, sessionID: targetSessionID, workspaceID: workspaceA.id
            ))
            targetSession.parentSessionID = sessionID
            targetSession.recordRestorationAuthoritative(.persistedPayloadApplied)
            targetSession.hasLoadedPersistedState = true
            host.scope.replaceSessions([tab.id: session, targetTab.id: targetSession])
            let attempt = session.beginRunAttempt(source: "row4-manage-worktree")
            addTeardownBlock { @MainActor in
                _ = session.endRunAttempt(ifCurrent: attempt, source: "row4-manage-worktree")
                await WorkspaceRootBindingProjectionMaterializer(store: fixture.files).release(sessionID: sessionID)
                await WorkspaceRootBindingProjectionMaterializer(store: fixture.files).release(sessionID: targetSessionID)
                session.isDirty = false
                targetSession.isDirty = false
            }

            // Detach Host A's roots from `.visibleWorkspace` and load unrelated Workspace B as the only visible root.
            let hostARootIDs = host.workspaceActivation?.workspaceLease?.roots.map(\.id) ?? []
            await fixture.files.detachRootPresentations(ids: hostARootIDs)
            let loadedB = try await fixture.files.loadRoot(path: repoB.path)
            let visibleBefore = await fixture.files.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(visibleBefore.map(\.id), [loadedB.id])

            let maybeRegistered = await fixture.runtime.toolRegistry.resolve(
                toolName: MCPWindowToolName.manageWorktree,
                scope: .window(id: host.routeID)
            )
            let registered = try XCTUnwrap(maybeRegistered)
            let connectionID = try XCTUnwrap(metadata.connectionID)
            await ServerNetworkManager.shared.debugSetDomainPeerIdentityForTesting(
                connectionID: connectionID,
                identity: .verified(processID: Int(getpid()), fingerprint: "row4-worktree-test")
            )
            addTeardownBlock {
                await ServerNetworkManager.shared.debugSetDomainPeerIdentityForTesting(
                    connectionID: connectionID, identity: nil
                )
            }
            func invokeManageWorktree(_ args: [String: MCP.Value]) async throws -> MCP.Value {
                let invocation = ToolInvocationContext.trustedLocal(
                    toolName: MCPWindowToolName.manageWorktree,
                    metadata: metadata
                )
                let security = await ServerNetworkManager.shared.debugDomainInvocationSecurityContextForTesting(
                    connectionID: connectionID,
                    toolName: MCPWindowToolName.manageWorktree
                )
                return try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(security) {
                    try await MCPInvocationContextBridge.withInvocation(invocation) {
                        try await registered.binding(args)
                    }
                }
            }

            // 1. `manage_worktree list` on Host A sees only Host A's roots/worktrees, never repoB.
            let listValue = try await invokeManageWorktree(["op": .string("list")])
            let listJSON = String(describing: listValue)
            XCTAssertTrue(listJSON.contains(worktreeA.lastPathComponent), "Expected Host A worktree in list: \(listJSON)")
            XCTAssertFalse(listJSON.contains(repoB.lastPathComponent), "Unrelated Workspace B root must never leak into Host A list: \(listJSON)")

            // 2. `manage_worktree bind` binds worktreeA on Host A's idle target session while Workspace B stays untouched.
            let bindValue = try await invokeManageWorktree([
                "op": .string("bind"),
                "worktree": .string(worktreeA.path),
                "session_id": .string(targetSessionID.uuidString)
            ])
            XCTAssertNil(bindValue.objectValue?["error_code"], String(describing: bindValue))
            XCTAssertEqual(targetSession.worktreeBindings.count, 1)
            XCTAssertEqual(
                URL(fileURLWithPath: targetSession.worktreeBindings[0].worktreeRootPath).standardizedFileURL.resolvingSymlinksInPath().path,
                worktreeA.standardizedFileURL.resolvingSymlinksInPath().path
            )
            let visibleAfter = await fixture.files.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(visibleAfter.map(\.id), [loadedB.id], "Workspace B visible roots must stay untouched")

            // 3. Genuine activation release causes subsequent manage_worktree calls on the revoked route to refuse.
            await host.workspaceActivation?.release()
            do {
                _ = try await invokeManageWorktree(["op": .string("list")])
                XCTFail("Released activation must refuse manage_worktree")
            } catch {}
        }
    }

    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "AppDomainRuntimeCompositionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }
}

/// Profile composition must select disjoint mutable stores for both app flavors.
@MainActor
final class DebugSessionStorageLocationsTests: XCTestCase {
    func testMutableStoreLocationsUseOneStateIdentityWithoutMovingDiscovery() {
        let locations = AppProfileLocations.current
        XCTAssertEqual(WorkspaceStoragePaths.defaultRoot, locations.workspaceRoot)
        XCTAssertEqual(AgentSessionDataService.defaultWorkspaceRootURL(), locations.workspaceRoot)
        XCTAssertEqual(ChatDataService.defaultWorkspaceRootURL(), locations.workspaceRoot)
        XCTAssertEqual(AgentWorkflowStore.workflowsDirectoryURL, locations.applicationSupportRoot.appendingPathComponent("Workflows", isDirectory: true))
        XCTAssertEqual(WindowSessionStore.sessionFileURL().deletingLastPathComponent(), locations.applicationSupportRoot)
        XCTAssertEqual(PresetFileStore.appSupportDirectoryName, locations.identity.applicationStateDirectoryName)
        XCTAssertEqual(GlobalSettingsFileStore.appSupportDirectoryName, locations.identity.applicationStateDirectoryName)
        XCTAssertEqual(locations.identity.applicationSupportDirectoryName, "RepoPrompt CE")
        if locations.identity.buildFlavor == .debug {
            XCTAssertEqual(locations.applicationSupportRoot.lastPathComponent, "RepoPrompt CE Debug")
            XCTAssertEqual(WorkspaceStoragePaths.userDataBackupDirectoryName, "RepoPrompt-Debug-Backup")
        } else {
            XCTAssertEqual(WorkspaceStoragePaths.userDataBackupDirectoryName, "RepoPrompt-Backup")
        }
    }

    func testTwoFlavorsWithSameRepositoryWorkspaceAndTabCannotOverwriteSelections() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("PartitionProfiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let release = AppProfileLocations(identity: .repoPromptCE(.release), homeDirectory: home)
        let debug = AppProfileLocations(identity: .repoPromptCE(.debug), homeDirectory: home)
        let releaseStore = PartitionStore(profileLocations: release)
        let debugStore = PartitionStore(profileLocations: debug)
        let scope = PartitionScope(workspaceID: UUID(), tabID: UUID())
        let repository = "/fixture/shared-repository"
        let file = "/fixture/shared-repository/source.swift"
        let releaseRanges = [LineRange(start: 2, end: 5)]
        let debugRanges = [LineRange(start: 20, end: 25)]
        var data = PartitionStore.PartitionData.empty()
        data.files[file] = .init(ranges: releaseRanges, fileModificationTime: nil)
        try await releaseStore.save(forRoot: repository, scope: scope, data: data)
        let before = try snapshot(release.applicationSupportRoot)

        data.files[file] = .init(ranges: debugRanges, fileModificationTime: nil)
        try await debugStore.save(forRoot: repository, scope: scope, data: data)
        let releaseResult = await releaseStore.load(forRoot: repository, scope: scope)
        let debugResult = await debugStore.load(forRoot: repository, scope: scope)
        XCTAssertEqual(releaseResult.files[file]?.ranges, releaseRanges)
        XCTAssertEqual(debugResult.files[file]?.ranges, debugRanges)
        XCTAssertEqual(try snapshot(release.applicationSupportRoot), before)

        let aliased = PartitionStore(
            baseURL: release.applicationSupportRoot.appendingPathComponent("Partitions"),
            profileLocations: debug
        )
        do {
            try await aliased.save(forRoot: repository, scope: scope, data: data)
            XCTFail("Debug must reject a release selection-store alias")
        } catch is ProfileLocationError {}
        XCTAssertEqual(try snapshot(release.applicationSupportRoot), before)
    }

    private func snapshot(_ root: URL) throws -> [String: Data] {
        let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var files: [String: Data] = [:]
        while let url = entries?.nextObject() as? URL {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                files[url.path] = try Data(contentsOf: url)
            }
        }
        return files
    }
}

/// Disposable fake HOME fixtures exercise the real startup publish boundary.
final class DebugStateBootstrapTests: XCTestCase {
    struct Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("DebugSeed-\(UUID().uuidString)")
        var release: AppProfileLocations {
            .init(identity: .repoPromptCE(.release), homeDirectory: home)
        }

        var debug: AppProfileLocations {
            .init(identity: .repoPromptCE(.debug), homeDirectory: home, releaseCustomStorageRoots: [])
        }

        var recovery: URL {
            debug.applicationSupportRoot.deletingLastPathComponent().appendingPathComponent("RepoPrompt CE Debug Recovery")
        }

        func write(_ data: Data, _ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        func writeJSON(_ value: Any, _ url: URL) throws {
            try write(JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), url)
        }

        func object(_ url: URL) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: home)
        }
    }

    func testExplicitSnapshotCopiesByValueAndCleanResetArchivesPriorDebugState() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let settings = f.release.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
        try f.writeJSON(["schemaVersion": 1, "value": "production"], settings)
        let sourceBytes = try Data(contentsOf: settings)
        let debugSettings = f.debug.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: ["fontSize": 14])
        XCTAssertEqual(try Data(contentsOf: debugSettings), sourceBytes)
        try f.writeJSON(["value": "debug-only"], debugSettings)
        let previousDebugBytes = try Data(contentsOf: debugSettings)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: ["fontSize": 14])
        XCTAssertFalse(FileManager.default.fileExists(atPath: debugSettings.path))
        let archives = try FileManager.default.contentsOfDirectory(at: f.recovery, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(try Data(contentsOf: archives[0].appendingPathComponent("Settings/globalSettings.json")), previousDebugBytes)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: ["fontSize": 14])
        XCTAssertEqual(try Data(contentsOf: debugSettings), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: settings), sourceBytes)
        XCTAssertEqual(DebugStateBootstrap.cleanSlateArgument, "--debug-clean-slate")
    }

    func testCustomWorkspaceJournalAndConversationBackingsAreCopiedWithoutResumeAuthority() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let id = UUID(), tabID = UUID(), sessionID = UUID()
        let custom = f.home.appendingPathComponent("CustomMetadata")
        let directory = custom.appendingPathComponent("original")
        let workspaceURL = directory.appendingPathComponent("workspace.json")
        let workspace: [String: Any] = [
            "id": id.uuidString,
            "name": "Fixture",
            "customStoragePath": directory.absoluteString,
            "composeTabs": [["id": tabID.uuidString, "activeAgentSessionID": sessionID.uuidString]]
        ]
        try f.writeJSON(workspace, workspaceURL)
        let backing = directory.appendingPathComponent("AgentSessions/attachments/image.bin")
        try f.write(Data([0, 1, 2, 3]), backing)
        let sessionURL = directory.appendingPathComponent("AgentSessions/AgentSession-" + sessionID.uuidString + ".json")
        try f.writeJSON([
            "id": sessionID.uuidString,
            "fileURL": sessionURL.absoluteString,
            "providerSessionID": "production-remote",
            "codexConversationID": "production-thread",
            "codexWindowResumeThreadID": "production-thread",
            "providerCleanupHandle": ["id": "production-remote"],
            "autoWakeOnOversightUpdates": true,
            "items": [["text": "kept history"]]
        ], sessionURL)
        try f.writeJSON([["id": id.uuidString, "name": "Fixture", "customStoragePath": directory.absoluteString]], custom.appendingPathComponent("workspacesIndex.json"))
        let runtime = f.release.applicationSupportRoot.appendingPathComponent("DomainRuntime/v1/default-37a8eec1ce19")
        var working = workspace
        working["name"] = "Unsaved"
        let workingData = try JSONSerialization.data(withJSONObject: working)
        try f.writeJSON(["version": 1, "workspaceID": id.uuidString, "fileURL": workspaceURL.absoluteString, "workingDocument": workingData.base64EncodedString()], runtime.appendingPathComponent("working-journals/" + id.uuidString + ".json"))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: ["GlobalCustomStorageURL": custom.path])
        let destination = f.debug.workspaceRoot.appendingPathComponent("Workspace-Unsaved-" + id.uuidString)
        let copied = try f.object(destination.appendingPathComponent("workspace.json"))
        XCTAssertEqual(copied["name"] as? String, "Unsaved")
        XCTAssertNil(copied["customStoragePath"])
        let copySession = try f.object(destination.appendingPathComponent("AgentSessions/" + sessionURL.lastPathComponent))
        XCTAssertNil(copySession["providerSessionID"])
        XCTAssertNil(copySession["providerCleanupHandle"])
        XCTAssertNil(copySession["codexConversationID"])
        XCTAssertNil(copySession["codexWindowResumeThreadID"])
        XCTAssertEqual(copySession["autoWakeOnOversightUpdates"] as? Bool, false)
        XCTAssertEqual(copySession["fileURL"] as? String, destination.appendingPathComponent("AgentSessions/" + sessionURL.lastPathComponent).absoluteString)
        XCTAssertNotNil(copySession["items"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("AgentSessions/attachments/image.bin")), Data([0, 1, 2, 3]))
        XCTAssertEqual(try f.object(workspaceURL)["name"] as? String, "Fixture")
        XCTAssertEqual(try f.object(sessionURL)["providerSessionID"] as? String, "production-remote")
    }

    func testDeletedWorkspaceStaysDeletedAndJournalOnlyWorkspaceIsRecoverable() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let removed = UUID(), recovered = UUID()
        let runtime = f.release.applicationSupportRoot.appendingPathComponent("DomainRuntime/v1/default-37a8eec1ce19")
        let dead = f.release.workspaceRoot.appendingPathComponent("Workspace-Removed-" + removed.uuidString + "/workspace.json")
        let fresh = f.release.workspaceRoot.appendingPathComponent("Workspace-Recovered-" + recovered.uuidString + "/workspace.json")
        try f.writeJSON(["id": removed.uuidString, "name": "Removed"], dead)
        try f.writeJSON([["id": removed.uuidString, "name": "Removed"]], f.release.workspaceRoot.appendingPathComponent("workspacesIndex.json"))
        try f.writeJSON(["version": 1, "workspaceID": removed.uuidString], runtime.appendingPathComponent("deletion-tombstones/" + removed.uuidString + ".json"))
        let bytes = try JSONSerialization.data(withJSONObject: ["id": recovered.uuidString, "name": "Recovered"])
        try f.writeJSON(["version": 1, "workspaceID": recovered.uuidString, "fileURL": fresh.absoluteString, "workingDocument": bytes.base64EncodedString()], runtime.appendingPathComponent("working-journals/" + recovered.uuidString + ".json"))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.debug.workspaceRoot.appendingPathComponent("Workspace-Removed-" + removed.uuidString).path))
        XCTAssertEqual(try f.object(f.debug.workspaceRoot.appendingPathComponent("Workspace-Recovered-" + recovered.uuidString + "/workspace.json"))["name"] as? String, "Recovered")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testDebugStateBootstrapReadsExternalWorkingDocumentAndRejectsTamperedOrUnsafeDigest() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let id = UUID()
        let runtime = f.release.applicationSupportRoot.appendingPathComponent("DomainRuntime/v1/default-37a8eec1ce19")
        let savedURL = f.release.workspaceRoot.appendingPathComponent("Workspace-Saved-" + id.uuidString + "/workspace.json")
        try f.writeJSON(["id": id.uuidString, "name": "Saved"], savedURL)
        try f.writeJSON([["id": id.uuidString, "name": "Saved"]], f.release.workspaceRoot.appendingPathComponent("workspacesIndex.json"))

        let workingBytes = try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "name": "ExternalWorking"])
        let digest = DomainContentDigest.sha256(workingBytes)
        let externalURL = runtime.appendingPathComponent("working-documents/\(id.uuidString)-\(digest).json")
        try f.write(workingBytes, externalURL)
        try f.writeJSON(
            ["version": 2, "workspaceID": id.uuidString, "fileURL": savedURL.absoluteString, "workingDocumentDigest": digest],
            runtime.appendingPathComponent("working-journals/\(id.uuidString).json")
        )
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        XCTAssertEqual(
            try f.object(f.debug.workspaceRoot.appendingPathComponent("Workspace-ExternalWorking-" + id.uuidString + "/workspace.json"))["name"] as? String,
            "ExternalWorking"
        )

        try FileManager.default.removeItem(at: f.debug.applicationSupportRoot)
        let journal = runtime.appendingPathComponent("working-journals/\(id.uuidString).json")
        let record = try f.object(journal)
        let pending: [String: Any] = ["operationID": UUID().uuidString, "documentDigest": digest]
        // The catalog and journal must identify the same document before
        // copying any sessions from the catalog directory.
        try f.writeJSON(
            ["version": 1, "entries": [["workspaceID": id.uuidString, "fileURL": savedURL.absoluteString]]],
            runtime.appendingPathComponent("workspace-catalog.json")
        )
        let invalid: [[String: Any]] = [
            ["version": 1],
            ["fileURL": f.release.workspaceRoot.appendingPathComponent("Other/workspace.json").absoluteString],
            ["pendingSave": ["operationID": UUID().uuidString, "documentDigest": String(repeating: "f", count: 64)]],
            ["workingDocument": workingBytes.base64EncodedString()],
            ["workingDocumentDigest": 42],
            ["version": 3]
        ]
        for change in invalid {
            try f.writeJSON(record.merging(change) { _, new in new }, journal)
            XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])) { error in
                guard case .unsafeFile = error as? DebugStateSnapshot.Failure else {
                    return XCTFail("Expected .unsafeFile, got \(error)")
                }
            }
            try? FileManager.default.removeItem(at: f.debug.applicationSupportRoot)
        }
        try f.writeJSON(record.merging(["pendingSave": pending]) { _, new in new }, journal)
        let originalSaved = try Data(contentsOf: savedURL)
        try f.write(workingBytes, savedURL)
        try FileManager.default.removeItem(at: externalURL)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let recoveredURL = f.debug.workspaceRoot.appendingPathComponent("Workspace-ExternalWorking-" + id.uuidString + "/workspace.json")
        XCTAssertEqual(try f.object(recoveredURL)["name"] as? String, "ExternalWorking")
        try FileManager.default.removeItem(at: f.debug.applicationSupportRoot)
        try f.write(originalSaved, savedURL)
        try f.writeJSON(record, journal)
        // Tampered external payload digest must fail closed on a fresh empty debug profile.
        try f.write(Data("{\"id\":\"\(id.uuidString)\",\"name\":\"Tampered\"}".utf8), externalURL)
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])) { error in
            guard case .unsafeFile = error as? DebugStateSnapshot.Failure else {
                return XCTFail("Expected .unsafeFile, got \(error)")
            }
        }

        // Malformed / traversal digest in journal must fail closed.
        try? FileManager.default.removeItem(at: f.debug.applicationSupportRoot)
        try f.writeJSON(
            ["version": 2, "workspaceID": id.uuidString, "fileURL": savedURL.absoluteString, "workingDocumentDigest": "../escape"],
            runtime.appendingPathComponent("working-journals/\(id.uuidString).json")
        )
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])) { error in
            guard case .unsafeFile = error as? DebugStateSnapshot.Failure else {
                return XCTFail("Expected .unsafeFile, got \(error)")
            }
        }
    }

    func testPersistedProductionPreferencesAreCapturedAndPriorPreferenceBytesAreRecoverable() throws {
        let f = Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.release.applicationSupportRoot, withIntermediateDirectories: true)
        let preferenceSource = f.home.appendingPathComponent("Library/Preferences/production.plist")
        let previousPreference = f.home.appendingPathComponent("Library/Preferences/debug.plist")
        let sourceBytes = try PropertyListSerialization.data(fromPropertyList: ["fontSize": 19], format: .binary, options: 0)
        let priorBytes = try PropertyListSerialization.data(fromPropertyList: ["fontSize": 11], format: .xml, options: 0)
        try f.write(sourceBytes, preferenceSource)
        try f.write(priorBytes, previousPreference)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:])
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], preferenceSourceURL: preferenceSource, previousPreferenceFileURL: previousPreference)
        let url = f.debug.applicationSupportRoot.appendingPathComponent("seedPreferences.plist")
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(values["fontSize"] as? Int, 19)
        let records = try FileManager.default.contentsOfDirectory(at: f.recovery, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        let record = try f.object(XCTUnwrap(records.first))
        XCTAssertEqual((record["previousPreferences"] as? String).flatMap { Data(base64Encoded: $0) }, priorBytes)
        XCTAssertEqual(try Data(contentsOf: preferenceSource), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: previousPreference), priorBytes)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:], preferenceSourceURL: preferenceSource)
        let cleanValues = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertTrue(cleanValues.isEmpty)
    }

    func testCatalogOnlyTombstoneCannotResurrectAnExistingWorkspaceFile() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let id = UUID()
        let source = f.release.workspaceRoot.appendingPathComponent("Workspace-Removed-" + id.uuidString + "/workspace.json")
        try f.writeJSON(["id": id.uuidString, "name": "Removed"], source)
        let catalog = f.release.applicationSupportRoot.appendingPathComponent("DomainRuntime/v1/default-37a8eec1ce19/workspace-catalog.json")
        try f.writeJSON(["version": 1, "entries": [["workspaceID": id.uuidString, "fileURL": source.absoluteString]], "deletions": [["workspaceID": id.uuidString]]], catalog)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let index = try JSONSerialization.jsonObject(with: Data(contentsOf: f.debug.workspaceRoot.appendingPathComponent("workspacesIndex.json"))) as? [Any]
        XCTAssertEqual(index?.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testChangedSourceAndSymlinkFailBeforeReplacingPriorDebugState() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let input = f.release.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
        try f.write(Data("first".utf8), input)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:])
        let sentinel = f.debug.applicationSupportRoot.appendingPathComponent("prior.txt")
        try f.write(Data("prior".utf8), sentinel)
        var plan = DebugStateSnapshot.Plan()
        try plan.add(input, as: "Settings/globalSettings.json")
        try f.write(Data("source changed".utf8), input)
        XCTAssertThrowsError(try DebugStateSnapshot(locations: f.debug).publish(plan: plan, cleanSlate: false, preferences: Data(), previousPreferences: Data()))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("prior".utf8))
        let alias = f.release.applicationSupportRoot.appendingPathComponent("Presets")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.debug.applicationSupportRoot)
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:]))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("prior".utf8))
    }

    func testRecoveryRetentionIsBoundedAndUnknownRecoveryDataIsNotDeleted() throws {
        let f = Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.release.applicationSupportRoot, withIntermediateDirectories: true)
        let original = Data("unclassified prior debug data".utf8)
        try f.write(original, f.debug.applicationSupportRoot.appendingPathComponent("Unmanaged/keep.bin"))
        for _ in 0 ..< 6 {
            _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:], previousPreferences: ["remember": "old debug"])
        }
        let entries = try FileManager.default.contentsOfDirectory(at: f.recovery, includingPropertiesForKeys: nil)
        let archives = entries.filter { UUID(uuidString: $0.lastPathComponent) != nil }
        XCTAssertEqual(archives.count, 4, "Three recognized snapshots plus the preserved pre-bootstrap original")
        XCTAssertEqual(archives.compactMap { try? Data(contentsOf: $0.appendingPathComponent("Unmanaged/keep.bin")) }, [original])
        let unknown = f.recovery.appendingPathComponent("unknown-user-file")
        try f.write(Data("preserve".utf8), unknown)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:])
        XCTAssertEqual(try Data(contentsOf: unknown), Data("preserve".utf8))
    }

    func testExplicitSnapshotPreservesDebugApprovalsAndEndpointWorkspaceWhileRefreshingOtherState() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let workspaceID = UUID(), sessionID = UUID(), tabID = UUID()
        let directory = "Workspace-Fixture-" + workspaceID.uuidString
        let prior = f.debug.workspaceRoot.appendingPathComponent(directory)
        let production = f.release.workspaceRoot.appendingPathComponent(directory)
        for root in [prior, production] {
            try f.writeJSON([["id": workspaceID.uuidString, "name": "Fixture"]], root.deletingLastPathComponent().appendingPathComponent("workspacesIndex.json"))
            try f.writeJSON([
                "id": workspaceID.uuidString, "name": "Fixture",
                "composeTabs": root == prior ? [["id": tabID.uuidString, "activeAgentSessionID": sessionID.uuidString]] : []
            ], root.appendingPathComponent("workspace.json"))
        }
        let backing = prior.appendingPathComponent("AgentSessions/AgentSession-" + sessionID.uuidString + ".json")
        try f.writeJSON(["id": sessionID.uuidString, "providerSessionID": "debug-owned-thread", "items": [["text": "debug-only history"]]], backing)
        try f.write(Data([7, 8, 9]), prior.appendingPathComponent("AgentSessions/attachments/image.bin"))
        let database = f.debug.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite")
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let owner = OverseerContinuityStore(databaseURL: database, profile: OverseerContinuityRepository.productionProfile)
        let grant = DomainDelegationScopeGrant(id: UUID(), granteeSessionID: sessionID, kind: .allSessions, capabilities: [.observe], guardrails: .init(), origin: .user, grantedAt: Date())
        _ = try owner.commit(operationID: UUID(), origin: "fixture", mutations: [.grant(OverseerContinuityRepository.scopeRow(grant))])
        let sourceBytes = try Data(contentsOf: production.appendingPathComponent("workspace.json"))
        for size in [15, 17] {
            _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: ["fontSize": size])
            XCTAssertEqual(try f.object(backing)["providerSessionID"] as? String, "debug-owned-thread")
            XCTAssertEqual(try f.object(prior.appendingPathComponent("workspace.json"))["composeTabs"] as? [[String: String]], [["id": tabID.uuidString, "activeAgentSessionID": sessionID.uuidString]])
            XCTAssertEqual(try DebugStateSnapshot.continuityIdentities(database).sessions, [sessionID.uuidString])
            XCTAssertEqual(try Data(contentsOf: prior.appendingPathComponent("AgentSessions/attachments/image.bin")), Data([7, 8, 9]))
            let preferences = try PropertyListSerialization.propertyList(from: Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent("seedPreferences.plist")), format: nil) as? [String: Int]
            XCTAssertEqual(preferences?["fontSize"], size)
        }
        XCTAssertEqual(try Data(contentsOf: production.appendingPathComponent("workspace.json")), sourceBytes)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backing.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.recovery.path).contains { UUID(uuidString: $0) != nil })
    }

    func testSQLiteBackupIsReadOnlyAndWrongProfileContinuityIsNotActivated() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let source = f.release.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &db), SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES ('source');", nil, nil, nil), SQLITE_OK)
        let bytes = try Data(contentsOf: source)
        let stamp = try DebugStateSnapshot.stamp(source)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let copy = f.debug.applicationSupportRoot.appendingPathComponent("ProductionContinuity/continuity.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.debug.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite").path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try DebugStateSnapshot.stamp(source), stamp)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; INSERT INTO fixture VALUES ('new');", nil, nil, nil), SQLITE_OK)
        let wal = URL(fileURLWithPath: source.path + "-wal")
        let walBytes = try Data(contentsOf: wal)
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:]))
        XCTAssertEqual(try Data(contentsOf: wal), walBytes)
    }
}

extension DebugStateBootstrapTests {
    private func oracleStore(_ locations: AppProfileLocations, interrupt: Bool = false) -> (DomainOracleConversationStore, URL) {
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 42, mode: .standalone, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(configuration: .init(
            mode: .standalone, profileIdentifier: locations.profileIdentifier,
            storageDirectory: locations.applicationSupportRoot,
            eventDirectory: locations.applicationSupportRoot.appendingPathComponent("Events"),
            temporaryDirectory: locations.applicationSupportRoot.appendingPathComponent("Temporary"), externalReloadInterval: nil
        ), identity: identity)
        return (DomainOracleConversationStore(persistence: persistence, identity: identity, mutationObserver: { phase in
            if interrupt, case .journalPersisted = phase { throw OraclePersistenceError.invalidDocument("fixture_interruption") }
        }), persistence.oracleStorageRoot)
    }

    private func oracleGroup(workspace: UUID, seed: String, context: OracleContextEnvelope? = nil) async throws -> OracleGroupDocument {
        let model = try OracleModelReference(providerID: "fixture", modelID: "model")
        let owner = try await OracleViewModel.oracleGroupOwner(workspaceID: workspace, tabID: UUID())
        let second = try OracleModelReference(providerID: "fixture", modelID: "second")
        let members = try [model, second].enumerated().map { index, model in
            try OracleGroupMember(laneID: OracleLaneID(index: index), publicChatID: index == 0 ? seed : seed + "-second", model: model)
        }
        let turn = try OracleTurnRecord(input: OracleInput(mode: .chat, userMessage: seed, context: context), state: .prepared, startedAt: Date(timeIntervalSince1970: 1000))
        return try OracleGroupDocument(
            group: OracleGroupDescriptor(size: 2),
            owner: owner,
            name: seed,
            revision: 1,
            createdAt: turn.startedAt,
            updatedAt: turn.startedAt,
            roster: OracleRoster(primary: model, additional: [second]),
            members: members,
            turns: [turn]
        )
    }

    private func retainOracleWorkspace(_ f: Fixture, id: UUID) throws {
        let workspace = f.debug.workspaceRoot.appendingPathComponent("Workspace-Fixture-" + id.uuidString)
        try f.writeJSON([["id": id.uuidString, "name": "Fixture"]], f.debug.workspaceRoot.appendingPathComponent("workspacesIndex.json"))
        try f.writeJSON(["id": id.uuidString, "name": "Fixture", "composeTabs": []], workspace.appendingPathComponent("workspace.json"))
        let grant = DomainDelegationScopeGrant(id: UUID(), granteeSessionID: UUID(), kind: .workspace(workspaceID: id), capabilities: [.observe], guardrails: .init(), origin: .user, grantedAt: Date())
        let encoder = JSONEncoder()
        try f.write(encoder.encode(DelegationScopeDocument(scopes: [grant])), f.debug.applicationSupportRoot.appendingPathComponent("delegationScopes.json"))
    }

    func testOracleRetentionRecoversCapturedIndexJournalAndReseedsWithoutResurrection() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let workspace = UUID()
        try retainOracleWorkspace(f, id: workspace)
        let (release, releaseRoot) = oracleStore(f.release)
        let (debug, debugRoot) = oracleStore(f.debug, interrupt: true)
        let retained = try await oracleGroup(workspace: workspace, seed: "debug-member")
        let deleted = try await oracleGroup(workspace: workspace, seed: "release-deleted")
        let unrelated = try await oracleGroup(workspace: UUID(), seed: "release-member")
        try await release.create(deleted)
        try await release.create(unrelated)
        do { try await debug.create(retained)
            XCTFail("Expected interruption")
        } catch {}
        let journalDirectory = debugRoot.appendingPathComponent("transactions")
        let journal = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: journalDirectory, includingPropertiesForKeys: nil).first)
        let journalBytes = try Data(contentsOf: journal)
        let releaseIndex = try Data(contentsOf: releaseRoot.appendingPathComponent("index.json"))
        for iteration in 0 ..< 2 {
            _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
            let (cold, _) = oracleStore(f.debug)
            let loaded = try await cold.load(member: .init(publicChatID: "debug-member"), owner: retained.owner)
            XCTAssertEqual(loaded, retained)
            let other = try await cold.load(member: .init(publicChatID: "release-member"), owner: unrelated.owner)
            XCTAssertEqual(other, unrelated)
            let absent = try await cold.load(member: .init(publicChatID: "release-deleted"), owner: deleted.owner)
            XCTAssertNil(absent)
            XCTAssertEqual(try Data(contentsOf: releaseRoot.appendingPathComponent("index.json")), releaseIndex)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
            if iteration == 0 {
                let archives = try FileManager.default.contentsOfDirectory(at: f.recovery, includingPropertiesForKeys: nil)
                let relative = DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: f.debug.profileIdentifier) + "/oracle/transactions/" + journal.lastPathComponent
                XCTAssertTrue(archives.contains { (try? Data(contentsOf: $0.appendingPathComponent(relative))) == journalBytes }, "The original journal survives unchanged in the archived source profile")
            }
        }
        let results = try retained.members.map { member in
            try OracleLaneResult(laneIndex: member.laneID.index, chatID: member.publicChatID, providerID: member.model.providerID, modelID: member.model.modelID, status: .completed, response: "completed reply")
        }
        let preparedTurn = try XCTUnwrap(retained.turns.last)
        let terminalTurn = OracleTurnRecord(id: preparedTurn.id, input: preparedTurn.input, state: .terminal, startedAt: preparedTurn.startedAt, finishedAt: preparedTurn.startedAt.addingTimeInterval(1), status: .completed, warnings: [], results: results)
        let terminal = try OracleGroupDocument(group: retained.group, owner: retained.owner, name: retained.name, revision: 2, createdAt: retained.createdAt, updatedAt: preparedTurn.startedAt.addingTimeInterval(1), roster: retained.roster, members: retained.members, turns: [terminalTurn])
        let (interrupted, _) = oracleStore(f.debug, interrupt: true)
        do { try await interrupted.save(terminal, expectedRevision: retained.revision)
            XCTFail("Expected interruption")
        } catch {}
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let (beforeDeletion, _) = oracleStore(f.debug)
        let loadedTerminal = try await beforeDeletion.load(groupID: retained.group.id, owner: retained.owner)
        XCTAssertEqual(loadedTerminal, terminal)
        try await beforeDeletion.delete(groupID: retained.group.id, owner: retained.owner, expectedRevision: terminal.revision)
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let (cold, _) = oracleStore(f.debug)
        let absent = try await cold.load(member: .init(publicChatID: "release-deleted"), owner: deleted.owner)
        XCTAssertNil(absent, "An empty retained debug set must not fall back to release")
        let deletedGroup = try await cold.load(groupID: retained.group.id, owner: retained.owner)
        XCTAssertNil(deletedGroup)
        for member in retained.members {
            let deletedMember = try await cold.load(member: .init(publicChatID: member.publicChatID), owner: retained.owner)
            XCTAssertNil(deletedMember)
        }
        let survivingRelease = try await cold.load(member: .init(publicChatID: "release-member"), owner: unrelated.owner)
        XCTAssertEqual(survivingRelease, unrelated)
    }

    func testOracleRetentionPreservesUnknownGroupFieldsAndReferencedArtifactBytes() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let workspace = UUID()
        try retainOracleWorkspace(f, id: workspace)
        let (debug, debugRoot) = oracleStore(f.debug)
        let artifactBytes = Data("retained frozen context\n".utf8)
        let artifactID = try await debug.storeArtifact(artifactBytes)
        let context = OracleContextEnvelope(content: .durableArtifact(id: artifactID), sha256: artifactID)
        let retained = try await oracleGroup(workspace: workspace, seed: "byte-preservation", context: context)
        try await debug.create(retained)
        let groupURL = debugRoot.appendingPathComponent("groups/" + retained.group.id.rawValue.uuidString + ".json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: groupURL)) as? [String: Any])
        json["future_retention_fixture"] = "unknown field must survive"
        let groupBytes = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted])
        try groupBytes.write(to: groupURL)
        let artifactURL = debugRoot.appendingPathComponent("artifacts/" + artifactID + ".blob")

        for _ in 0 ..< 2 {
            _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
            XCTAssertEqual(try Data(contentsOf: groupURL), groupBytes)
            XCTAssertEqual(try Data(contentsOf: artifactURL), artifactBytes)
            let (cold, _) = oracleStore(f.debug)
            for member in retained.members {
                let loaded = try await cold.load(member: .init(publicChatID: member.publicChatID), owner: retained.owner)
                XCTAssertEqual(loaded, retained)
            }
        }
    }

    func testOracleRetentionRetriesOptionalStoreAppearanceButIgnoresTemporaryChurn() throws {
        let f = Fixture()
        defer { f.cleanup() }
        try retainOracleWorkspace(f, id: UUID())
        try FileManager.default.createDirectory(at: f.release.applicationSupportRoot, withIntermediateDirectories: true)
        let (_, releaseRoot) = oracleStore(f.release)
        let (_, debugRoot) = oracleStore(f.debug)
        var captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { _ in
            captures += 1
            if captures == 1 { try f.write(Data("future".utf8), releaseRoot.appendingPathComponent("future-metadata")) }
        }
        XCTAssertEqual(captures, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: debugRoot.appendingPathComponent("future-metadata").path))
        captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { _ in
            captures += 1
            try f.write(Data("transient".utf8), releaseRoot.appendingPathComponent(".DS_Store"))
            try f.write(Data(), releaseRoot.appendingPathComponent("locks/new.lock"))
        }
        XCTAssertEqual(captures, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: debugRoot.appendingPathComponent(".DS_Store").path))
    }

    func testOracleRetentionOmitsOpaqueReleaseFilesAndPreservesDebugBytes() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let workspace = UUID()
        try retainOracleWorkspace(f, id: workspace)
        let (release, releaseRoot) = oracleStore(f.release)
        let (debug, debugRoot) = oracleStore(f.debug)
        try await release.create(oracleGroup(workspace: UUID(), seed: "release"))
        try await debug.create(oracleGroup(workspace: workspace, seed: "debug"))
        try f.write(Data("release".utf8), releaseRoot.appendingPathComponent("future-metadata"))
        try f.write(Data("debug".utf8), debugRoot.appendingPathComponent("future-metadata"))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let receipt = try Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent("debugSeedRetainedContinuity.json"))
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: receipt) as? [String: Any])
        XCTAssertEqual(report["oracleReleaseOmissions"] as? [[String: String]], [["path": "future-metadata", "reason": "opaque_release_file"]])
        XCTAssertEqual(try Data(contentsOf: releaseRoot.appendingPathComponent("future-metadata")), Data("release".utf8))
        XCTAssertEqual(try Data(contentsOf: debugRoot.appendingPathComponent("future-metadata")), Data("debug".utf8))
    }

    func testRealLegacyScopesAndOwnershipRetainArchivedCarriersWithoutLinksOrDatabase() throws {
        for kind in ["session", "tree", "workspace", "grantee", "ownership"] {
            let f = Fixture()
            defer { f.cleanup() }
            let workspaceID = UUID(), sessionID = UUID(), granteeID = UUID()
            let directory = f.debug.workspaceRoot.appendingPathComponent("Workspace-Archived-" + workspaceID.uuidString)
            try f.writeJSON([["id": workspaceID.uuidString, "name": "Archived"]], f.debug.workspaceRoot.appendingPathComponent("workspacesIndex.json"))
            // No compose tab: the endpoint is archived, not actively selected.
            try f.writeJSON(["id": workspaceID.uuidString, "name": "Archived", "composeTabs": []], directory.appendingPathComponent("workspace.json"))
            let backing = directory.appendingPathComponent("AgentSessions/AgentSession-" + sessionID.uuidString + ".json")
            try f.writeJSON(["id": sessionID.uuidString, "providerSessionID": "debug-owned"], backing)
            let encoder = JSONEncoder()
            let continuity: URL
            let bytes: Data
            if kind == "ownership" {
                continuity = f.debug.applicationSupportRoot.appendingPathComponent("delegationWorktreeOwnership.json")
                let record = WorktreeOwnershipRecord(worktreeID: "fixture", path: "/fixture/repository", createdBySessionID: sessionID, createdAt: Date())
                encoder.dateEncodingStrategy = .iso8601
                bytes = try encoder.encode(WorktreeOwnershipDocument(version: 1, worktrees: [record]))
            } else {
                continuity = f.debug.applicationSupportRoot.appendingPathComponent("delegationScopes.json")
                let scopeKind: DomainDelegationScopeKind = kind == "grantee" ? .allSessions : kind == "workspace" ? .workspace(workspaceID: workspaceID) : kind == "tree" ? .tree(rootSessionID: sessionID) : .session(targetSessionID: sessionID)
                let grant = DomainDelegationScopeGrant(id: UUID(), granteeSessionID: kind == "grantee" ? sessionID : granteeID, kind: scopeKind, capabilities: [.observe], guardrails: .init(), origin: .user, grantedAt: Date())
                if kind == "grantee" {
                    // A real v1 envelope predates clean-shutdown bookkeeping.
                    bytes = try JSONSerialization.data(withJSONObject: ["version": 1, "scopes": JSONSerialization.jsonObject(with: encoder.encode([grant]))])
                } else {
                    bytes = try encoder.encode(DelegationScopeDocument(scopes: [grant]))
                }
            }
            try f.write(bytes, continuity)
            for _ in 0 ..< 2 {
                _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
                XCTAssertEqual(try Data(contentsOf: continuity), bytes, kind)
                XCTAssertEqual(try f.object(backing)["providerSessionID"] as? String, "debug-owned", kind)
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.debug.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.debug.applicationSupportRoot.appendingPathComponent("agentSessionOversightLinks.json").path))
            }
        }
    }

    func testUnknownLegacySchemaAndWrongDatabaseProfileAbortRefreshRatherThanDroppingBacking() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let sentinel = f.debug.applicationSupportRoot.appendingPathComponent("prior.txt")
        let legacy = f.debug.applicationSupportRoot.appendingPathComponent("delegationScopes.json")
        try f.write(Data("keep".utf8), sentinel)
        try f.writeJSON(["version": 999, "scopes": []], legacy)
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:]))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        try FileManager.default.removeItem(at: legacy)
        let database = f.debug.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite")
        let owner = OverseerContinuityStore(databaseURL: database, profile: "another-profile")
        _ = try owner.engineSettings()
        let bytes = try Data(contentsOf: database)
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:]))
        XCTAssertEqual(try Data(contentsOf: database), bytes)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testManagedAttachmentsInItemsAndTranscriptSurviveRemovalOfProductionBacking() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let workspaceID = UUID(), sessionID = UUID()
        let folder = "Workspace-Images-" + workspaceID.uuidString
        let source = f.release.workspaceRoot.appendingPathComponent(folder)
        try f.writeJSON([["id": workspaceID.uuidString, "name": "Images"]], f.release.workspaceRoot.appendingPathComponent("workspacesIndex.json"))
        try f.writeJSON(["id": workspaceID.uuidString, "name": "Images"], source.appendingPathComponent("workspace.json"))
        let image = f.home.appendingPathComponent("source.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.setColor(.red, atX: 0, y: 0)
        let imageBytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try f.write(imageBytes, image)
        let imported = try AgentAttachmentStore().importFile(sourceURL: image, workspaceDirectory: source)
        let external = AgentFileAttachment(source: .localFile(path: image.path))
        let remote = AgentFileAttachment(source: .url("https://example.invalid/image.png"))
        let item = AgentChatItem(kind: .user, text: imported.fileURL.path, attachments: [imported.attachment, external, remote])
        let activity = AgentTranscriptActivity(id: UUID(), timestamp: Date(), sequenceIndex: 1, role: .assistant, itemKind: .assistant, text: imported.fileURL.path, attachments: [imported.attachment])
        let transcript = AgentTranscript(turns: [.init(request: .init(from: item), responseSpans: [.init(startedAt: Date(), activities: [activity])], startedAt: Date())])
        let encoder = JSONEncoder()
        let payload: [String: Any] = try [
            "id": sessionID.uuidString,
            "items": JSONSerialization.jsonObject(with: encoder.encode([item])),
            "transcript": JSONSerialization.jsonObject(with: encoder.encode(transcript)),
            "toolPayload": ["attachments": JSONSerialization.jsonObject(with: encoder.encode([imported.attachment]))],
            "text": imported.fileURL.path
        ]
        let file = "AgentSessions/AgentSession-" + sessionID.uuidString + ".json"
        try f.writeJSON(payload, source.appendingPathComponent(file))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:])
        let copied = try f.object(f.debug.workspaceRoot.appendingPathComponent(folder + "/" + file))
        try FileManager.default.removeItem(at: source)
        let copiedItemsData = try JSONSerialization.data(withJSONObject: XCTUnwrap(copied["items"]))
        let copiedItems = try JSONDecoder().decode([RepoPromptAgentRuntime.AgentChatItem].self, from: copiedItemsData)
        let copiedTranscriptData = try JSONSerialization.data(withJSONObject: XCTUnwrap(copied["transcript"]))
        let copiedTranscript = try JSONDecoder().decode(RepoPromptAgentRuntime.AgentTranscript.self, from: copiedTranscriptData)
        let expected = f.debug.workspaceRoot.appendingPathComponent(folder + "/agent_attachments/" + imported.fileURL.lastPathComponent)
        for attachment in try [copiedItems[0].attachments[0], XCTUnwrap(copiedTranscript.turns[0].request).attachments[0], copiedTranscript.turns[0].responseSpans[0].activities[0].attachments[0]] {
            XCTAssertEqual(attachment.source, .localFile(path: expected.path))
        }
        XCTAssertEqual(try Data(contentsOf: expected), imageBytes)
        XCTAssertNotNil(NSImage(contentsOf: expected), "Copied history can render its own managed image after the production backing is removed")
        XCTAssertEqual(copiedItems[0].attachments[1], external)
        XCTAssertEqual(copiedItems[0].attachments[2], remote)
        XCTAssertEqual(copiedItems[0].text, imported.fileURL.path)
        XCTAssertEqual(copied["text"] as? String, imported.fileURL.path)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: XCTUnwrap(copied["toolPayload"]), options: .sortedKeys), try JSONSerialization.data(withJSONObject: XCTUnwrap(payload["toolPayload"]), options: .sortedKeys))
    }

    func testMissingReleasePreferencesAndDebugOwnedRuntimeRecoverySurviveRepeatedRefresh() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let runtime = DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: f.debug.profileIdentifier)
        let paths = [runtime + "/settings/runtime-policy.json", runtime + "/settings/protected-mutations.json", runtime + "/settings/agent-sessions.json", runtime + "/settings/agent-worktree-bindings.json", "Settings/Backups/future.json", "Presets/Backups/future.json", "workspace-cleanup-backups/recovery.bin", "Workspaces/Workspace-Orphan-" + UUID().uuidString + "/AgentSessions/.self-compact-recovery/corrupt.json"]
        let bytes = Data("unknown exact debug-owned recovery bytes".utf8)
        for path in paths {
            try f.write(bytes, f.debug.applicationSupportRoot.appendingPathComponent(path))
        }
        let preferences: [String: Any] = ["fontSize": 13, "claudeRawEventLoggingEnabled": true, "enableAgentModePerfDiagnostics": true]
        for _ in 0 ..< 5 {
            _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: nil, previousPreferences: preferences, preferenceSourceURL: f.home.appendingPathComponent("missing.plist"))
            let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent("seedPreferences.plist")), format: nil) as? [String: Any])
            XCTAssertEqual(values["fontSize"] as? Int, 13)
            XCTAssertEqual(values["claudeRawEventLoggingEnabled"] as? Bool, true)
            for path in paths {
                XCTAssertEqual(try Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent(path)), bytes, path)
            }
        }
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: ["fontSize": 19], previousPreferences: preferences)
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent("seedPreferences.plist")), format: nil) as? [String: Any])
        XCTAssertEqual(values["fontSize"] as? Int, 19)
        XCTAssertEqual(values["enableAgentModePerfDiagnostics"] as? Bool, true)
    }

    func testFreshDebugDomainNeverInheritsReleaseDiagnosticPreferences() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let release: [String: Any] = ["fontSize": 19, "claudeRawEventLoggingEnabled": true, "claudeRawEventLogFilePath": "/release/logs", "enableAgentModePerfDiagnostics": true, "emitAgentModePerfDiagnosticsToOSLog": true]
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: release)
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent("seedPreferences.plist")), format: nil) as? [String: Any])
        XCTAssertEqual(values["fontSize"] as? Int, 19)
        for key in release.keys where key != "fontSize" {
            XCTAssertNil(values[key], key)
        }
    }

    func testHeadlessAdmissionPreventsSeedUntilAllWritersReleaseAndSeedExcludesNewWriters() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let sentinel = f.debug.applicationSupportRoot.appendingPathComponent("prior.txt")
        try f.write(Data("prior".utf8), sentinel)
        var policy: AppMetadataPathPolicy? = .init(locations: f.debug, roots: [f.debug.applicationSupportRoot])
        try policy?.acquireProfileAccess()
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:]))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("prior".utf8))
        policy = nil
        var seedLease: DebugProfileAccessLease? = try .acquire(locations: f.debug, exclusive: true)
        let nextWriter = AppMetadataPathPolicy(locations: f.debug, roots: [f.debug.applicationSupportRoot])
        XCTAssertThrowsError(try nextWriter.acquireProfileAccess())
        try seedLease?.allowWriters()
        try nextWriter.acquireProfileAccess()
        seedLease = nil
        try withExtendedLifetime(nextWriter) {
            XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:]))
        }
    }
}

@MainActor
final class DebugStorageRootAdmissionTests: XCTestCase {
    func testAppClientAdmitsSafeSelectionBeforeRuntimeCreateAndRejectsAliasesBeforeMove() async throws {
        let f = DebugStateBootstrapTests.Fixture()
        defer { f.cleanup() }
        let policy = AppMetadataPathPolicy(locations: f.debug, roots: [f.debug.applicationSupportRoot, f.debug.workspaceRoot])
        let runtime = MCPDomainRuntime(configuration: .init(mode: .app, profileIdentifier: f.debug.profileIdentifier, storageDirectory: f.debug.applicationSupportRoot, workspaceStorageDirectory: f.debug.workspaceRoot, eventDirectory: f.debug.applicationSupportRoot.appendingPathComponent("Events"), temporaryDirectory: f.home.appendingPathComponent("Temporary"), externalReloadInterval: nil, metadataPathPolicy: policy))
        let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1381, metadataPathPolicy: policy)
        let selected = try f.debug.customWorkspaceRoot(selectedDirectory: f.home.appendingPathComponent("Chosen"))
        var workspace = WorkspaceModel(name: "Selected", repoPaths: [])
        let destination = selected.appendingPathComponent("Workspace-Selected-" + workspace.id.uuidString + "/workspace.json")
        XCTAssertThrowsError(try policy.validate(destination))
        try client.admitStorageRoot(selected)
        let created = try await client.create(workspace, fileURL: destination)
        XCTAssertEqual(created.disposition, .applied)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        workspace.currentPromptText = "persisted after relocation"
        let current = await client.workspaceSnapshot(workspace.id)
        let snapshot = try XCTUnwrap(current)
        _ = try await client.saveFailClosed(workspace, fileURL: destination, expectedWorkspaceRevision: snapshot.revisions.workingRevision, expectedContentDigest: snapshot.document.contentDigest)
        XCTAssertEqual(try f.object(destination)["currentPromptText"] as? String, "persisted after relocation")
        let sourceBytes = try Data(contentsOf: destination)
        XCTAssertThrowsError(try client.admitStorageRoot(f.release.applicationSupportRoot))
        let alias = f.home.appendingPathComponent("Alias/RepoPrompt CE Debug")
        try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.release.applicationSupportRoot)
        XCTAssertThrowsError(try client.admitStorageRoot(alias))
        XCTAssertEqual(try Data(contentsOf: destination), sourceBytes)
    }
}

/// A running release app keeps writing while a debug launch captures it. Startup must
/// converge on one verified point-in-time snapshot instead of demanding an idle release,
/// and must still fail closed, never publishing torn state, when production never settles.
extension DebugStateBootstrapTests {
    private func liveProductionWorkspace(_ f: Fixture, sessions: Int) throws -> (directory: URL, sessions: [URL]) {
        let id = UUID()
        let directory = f.release.workspaceRoot.appendingPathComponent("Workspace-Live-" + id.uuidString)
        try f.writeJSON([["id": id.uuidString, "name": "Live"]], f.release.workspaceRoot.appendingPathComponent("workspacesIndex.json"))
        try f.writeJSON(["id": id.uuidString, "name": "Live"], directory.appendingPathComponent("workspace.json"))
        let urls = try (0 ..< sessions).map { index -> URL in
            let url = directory.appendingPathComponent("AgentSessions/AgentSession-" + UUID().uuidString + ".json")
            try f.writeJSON(["items": [["text": "session \(index) turn 0"]]], url)
            return url
        }
        return (directory, urls)
    }

    func testLiveTranscriptWritesBeyondTheOldRetryBudgetConvergeOnLatestVerifiedBytes() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (directory, sessions) = try liveProductionWorkspace(f, sessions: 6)
        let cache = DebugStateSnapshot.CaptureCache()
        var derivationsAtCapture: [Int] = []
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], captureCache: cache, retryDelay: 0) { attempt in
            derivationsAtCapture.append(cache.derivations)
            // An active release agent saves its transcript after each of the first four captures.
            if attempt < 4 { try f.writeJSON(["items": [["text": "turn \(attempt + 1)"]]], sessions[0]) }
        }
        XCTAssertEqual(derivationsAtCapture.count, 5)
        let copy = f.debug.workspaceRoot.appendingPathComponent(directory.lastPathComponent + "/AgentSessions/" + sessions[0].lastPathComponent)
        XCTAssertEqual(try f.object(copy)["items"] as? [[String: String]], [["text": "turn 4"]])
        XCTAssertEqual(try f.object(sessions[0])["items"] as? [[String: String]], [["text": "turn 4"]])
        // Each retry re-derived only the rewritten transcript, not every record again.
        XCTAssertEqual(zip(derivationsAtCapture.dropFirst(), derivationsAtCapture).map { $0 - $1 }, [1, 1, 1, 1])
    }

    func testWorkspaceDocumentChangedBetweenAttemptsIsReparsedNotServedFromCache() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (directory, sessions) = try liveProductionWorkspace(f, sessions: 1)
        let workspaceURL = directory.appendingPathComponent("workspace.json")
        let id = try XCTUnwrap(f.object(workspaceURL)["id"] as? String)
        var captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { attempt in
            captures += 1
            if attempt == 0 { try f.writeJSON(["id": id, "name": "Renamed", "isHiddenInMenus": true], workspaceURL) }
        }
        XCTAssertEqual(captures, 2)
        let index = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.debug.workspaceRoot.appendingPathComponent("workspacesIndex.json"))) as? [[String: Any]])
        XCTAssertEqual(index.count, 1)
        XCTAssertEqual(index.first?["name"] as? String, "Renamed")
        XCTAssertEqual(index.first?["isHiddenInMenus"] as? Bool, true)
        let renamed = f.debug.workspaceRoot.appendingPathComponent("Workspace-Renamed-" + id)
        XCTAssertEqual(try f.object(renamed.appendingPathComponent("workspace.json"))["name"] as? String, "Renamed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.appendingPathComponent("AgentSessions/" + sessions[0].lastPathComponent).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.debug.workspaceRoot.appendingPathComponent(directory.lastPathComponent).path))
    }

    func testChangedWorkingJournalIsReparsedWhileItsSavedDocumentStaysUnchanged() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (directory, _) = try liveProductionWorkspace(f, sessions: 1)
        let workspaceURL = directory.appendingPathComponent("workspace.json")
        let id = try XCTUnwrap(f.object(workspaceURL)["id"] as? String)
        let savedBytes = try Data(contentsOf: workspaceURL)
        let runtime = f.release.applicationSupportRoot.appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: f.release.profileIdentifier))
        let journal = runtime.appendingPathComponent("working-journals/" + id + ".json")
        func writeJournal(_ name: String) throws {
            let working = try JSONSerialization.data(withJSONObject: ["id": id, "name": name])
            try f.writeJSON(["version": 1, "workspaceID": id, "fileURL": workspaceURL.absoluteString, "workingDocument": working.base64EncodedString()], journal)
        }
        try writeJournal("Draft")
        var captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { attempt in
            captures += 1
            if attempt == 0 { try writeJournal("Redrafted") }
        }
        XCTAssertEqual(captures, 2)
        let copy = f.debug.workspaceRoot.appendingPathComponent("Workspace-Redrafted-" + id + "/workspace.json")
        XCTAssertEqual(try f.object(copy)["name"] as? String, "Redrafted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.debug.workspaceRoot.appendingPathComponent("Workspace-Draft-" + id).path))
        XCTAssertEqual(try Data(contentsOf: workspaceURL), savedBytes)
    }

    func testOneSourceCapturedTwiceAcrossAChangeIsRejectedRatherThanPublishedAsTwoVersions() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let source = f.release.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
        try f.write(Data("first".utf8), source)
        var plan = DebugStateSnapshot.Plan()
        try plan.add(source, as: "Settings/a.json")
        try f.write(Data("second".utf8), source)
        XCTAssertThrowsError(try plan.add(source, as: "Settings/b.json")) { error in
            guard case DebugStateSnapshot.Failure.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testDebugOwnedRecoveryUnderTemporaryLookingNamesIsRetainedVerbatim() throws {
        let f = Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.release.applicationSupportRoot, withIntermediateDirectories: true)
        let relative = "Workspaces/Workspace-Research.sb-tools-" + UUID().uuidString + "/AgentSessions/.self-compact-recovery/partial.tmp"
        let bytes = Data("debug-owned recovery".utf8)
        try f.write(bytes, f.debug.applicationSupportRoot.appendingPathComponent(relative))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0)
        XCTAssertEqual(try Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent(relative)), bytes)
    }

    func testProductionThatNeverSettlesFailsClosedWithoutStagingOrReplacingDebugState() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (_, sessions) = try liveProductionWorkspace(f, sessions: 1)
        let sentinel = f.debug.applicationSupportRoot.appendingPathComponent("prior.txt")
        try f.write(Data("prior".utf8), sentinel)
        var captures = 0
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { attempt in
            captures += 1
            try f.writeJSON(["items": [["text": "write \(attempt)"]]], sessions[0])
        }) { error in
            guard case DebugStateSnapshot.Failure.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(captures, DebugStateBootstrap.captureAttempts)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("prior".utf8))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: f.recovery.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "Unverified attempts must not stage or archive anything: \(leftovers)")
    }

    func testFinderMetadataAndAtomicWriteTemporariesNeitherSeedNorInvalidateCapture() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (directory, _) = try liveProductionWorkspace(f, sessions: 1)
        let settings = f.release.applicationSupportRoot.appendingPathComponent("Settings")
        try f.writeJSON(["value": "production"], settings.appendingPathComponent("globalSettings.json"))
        let finderMetadata = [directory.appendingPathComponent(".DS_Store"), settings.appendingPathComponent(".DS_Store")]
        for url in finderMetadata {
            try f.write(Data("view".utf8), url)
        }
        try f.write(Data("abandoned".utf8), directory.appendingPathComponent(".dat.nosync0001.AbCdEf"))
        var captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { attempt in
            captures += 1
            for url in finderMetadata {
                try f.write(Data("view \(attempt)".utf8), url)
            }
            try f.write(Data("in flight".utf8), directory.appendingPathComponent(".dat.nosync\(attempt).Tmp"))
        }
        XCTAssertEqual(captures, 1, "Non-state churn must not force a re-capture")
        let names = try FileManager.default.contentsOfDirectory(atPath: f.debug.workspaceRoot.appendingPathComponent(directory.lastPathComponent).path)
        XCTAssertEqual(names.filter { $0 == ".DS_Store" || $0.hasPrefix(".dat.nosync") }, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.debug.applicationSupportRoot.appendingPathComponent("Settings").path), ["globalSettings.json"])
    }

    func testSourceDeletedDuringCaptureIsRetriedRatherThanReportedUnsafe() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (directory, sessions) = try liveProductionWorkspace(f, sessions: 2)
        var captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { attempt in
            captures += 1
            if attempt == 0 { try FileManager.default.removeItem(at: sessions[1]) }
        }
        XCTAssertEqual(captures, 2)
        let copies = f.debug.workspaceRoot.appendingPathComponent(directory.lastPathComponent + "/AgentSessions")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copies.path), [sessions[0].lastPathComponent])
    }
}

/// Enumeration and verification share one selection rule per listing; cooperative
/// cancellation stops only at safe points and leaves no partial state behind.
extension DebugStateBootstrapTests {
    func testOwnedTreeExclusionChurnNeitherSeedsNorInvalidatesCapture() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let (directory, _) = try liveProductionWorkspace(f, sessions: 1)
        let settings = f.release.applicationSupportRoot.appendingPathComponent("Settings")
        try f.writeJSON(["value": "production"], settings.appendingPathComponent("globalSettings.json"))
        let index = directory.appendingPathComponent("AgentSessions/AgentSessionIndex.json")
        var captures = 0
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0) { attempt in
            captures += 1
            // Production rebuilds its index and takes locks/backups while the debug launch captures.
            try f.writeJSON(["rebuilt": attempt], index)
            try f.write(Data("pid".utf8), directory.appendingPathComponent("locks/owner"))
            try f.write(Data("claim".utf8), directory.appendingPathComponent("claims/\(attempt)"))
            try f.write(Data("backup".utf8), settings.appendingPathComponent("Backups/\(attempt).json"))
        }
        XCTAssertEqual(captures, 1, "Excluded names must not force a re-capture")
        let copy = f.debug.workspaceRoot.appendingPathComponent(directory.lastPathComponent)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.path).sorted(), ["AgentSessions", "workspace.json"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appendingPathComponent("AgentSessions/AgentSessionIndex.json").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.debug.applicationSupportRoot.appendingPathComponent("Settings").path), ["globalSettings.json"])
    }

    func testTransientRecognitionIsExactAndKeepsUserDerivedNames() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let root = f.release.applicationSupportRoot
        let partition = "Partitions/client.sb-tools-0123abcd4567/selection.json"
        try f.write(Data("selection".utf8), root.appendingPathComponent(partition))
        try f.writeJSON(["value": "production"], root.appendingPathComponent("Settings/globalSettings.json"))
        try f.write(Data("safe-save".utf8), root.appendingPathComponent("Settings/globalSettings.json.sb-4993fc53-J85yTY"))
        try f.write(Data("atomic".utf8), root.appendingPathComponent("Settings/.globalSettings.json.\(UUID().uuidString).tmp"))
        try f.write(Data("lock".utf8), root.appendingPathComponent("Settings/globalSettings.json.lock"))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0)
        XCTAssertEqual(try Data(contentsOf: f.debug.applicationSupportRoot.appendingPathComponent(partition)), Data("selection".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.debug.applicationSupportRoot.appendingPathComponent("Settings").path), ["globalSettings.json"])
    }

    func testOverlappingSelectionsMustAgreeOnTheMembershipEachConsumed() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let directory = f.release.applicationSupportRoot.appendingPathComponent("Settings")
        try f.write(Data("a".utf8), directory.appendingPathComponent("a.json"))
        try f.write(Data("skip".utf8), directory.appendingPathComponent("skip.json"))
        let filtered = DebugStateSnapshot.Selection(excluding: ["skip.json"])
        var plan = DebugStateSnapshot.Plan()
        XCTAssertEqual(try plan.children(directory, selection: filtered).map(\.lastPathComponent), ["a.json"])
        // A change confined to names the first selection skipped keeps both views consistent.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("skip.json"))
        XCTAssertEqual(try plan.children(directory, selection: .verbatim).map(\.lastPathComponent), ["a.json"])
        try plan.verify()
        // Reverse order: a verbatim view then a filtered view of a changed membership.
        var reversed = DebugStateSnapshot.Plan()
        _ = try reversed.children(directory, selection: .verbatim)
        try f.write(Data("skip".utf8), directory.appendingPathComponent("skip.json"))
        XCTAssertThrowsError(try reversed.children(directory, selection: filtered))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("skip.json"))
        // A name the first selection consumes cannot appear between enumerations or before verification.
        var racing = DebugStateSnapshot.Plan()
        _ = try racing.children(directory, selection: filtered)
        try f.write(Data("b".utf8), directory.appendingPathComponent("b.json"))
        XCTAssertThrowsError(try racing.children(directory, selection: .verbatim)) { error in
            guard case DebugStateSnapshot.Failure.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        try f.write(Data("late".utf8), directory.appendingPathComponent("late.json"))
        XCTAssertThrowsError(try plan.verify())
    }

    func testPagedSQLiteBackupHonorsCancellationBetweenBatchesAndCompletesOtherwise() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let source = f.release.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA page_size=4096; CREATE TABLE fixture(value BLOB); INSERT INTO fixture VALUES (zeroblob(1500000));", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(db)
        let stamp = try DebugStateSnapshot.stamp(source)
        let destinations = f.home.appendingPathComponent("Copies")
        try FileManager.default.createDirectory(at: destinations, withIntermediateDirectories: true)
        var checks = 0
        let cancelled = destinations.appendingPathComponent("cancelled.sqlite")
        XCTAssertThrowsError(try DebugStateSnapshot.copyDatabase(from: source, to: cancelled, cancellation: .init {
            checks += 1
            return checks > 1
        })) { error in
            guard case DebugStateSnapshot.Failure.cancelled = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(checks, 2, "One page batch ran before the stop request was honored")
        var batches = 0
        let complete = destinations.appendingPathComponent("complete.sqlite")
        try DebugStateSnapshot.copyDatabase(from: source, to: complete, cancellation: .init {
            batches += 1
            return false
        })
        XCTAssertGreaterThan(batches, 2, "A multi-batch source is copied in bounded page steps")
        XCTAssertEqual(try DebugStateSnapshot.stamp(source), stamp)
        // A production write between batches would restart the backup; the attempt ends as a
        // retryable source change instead of looping against a busy source.
        var calls = 0
        XCTAssertThrowsError(try DebugStateSnapshot.copyDatabase(from: source, to: destinations.appendingPathComponent("raced.sqlite"), expectedStamp: stamp, cancellation: .init {
            calls += 1
            if calls == 2 {
                var writer: OpaquePointer?
                XCTAssertEqual(sqlite3_open(source.path, &writer), SQLITE_OK)
                XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO fixture VALUES (x'01');", nil, nil, nil), SQLITE_OK)
                sqlite3_close_v2(writer)
            }
            return false
        })) { error in
            guard case DebugStateSnapshot.Failure.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        var copy: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(complete.path, &copy, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(copy) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(copy, "SELECT length(value) FROM fixture", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 1_500_000)
    }

    func testCancellationAfterStagedEntriesRemovesTheStageAndALaterLaunchSucceeds() throws {
        let f = Fixture()
        defer { f.cleanup() }
        for name in ["a.json", "b.json", "c.json"] {
            try f.writeJSON(["value": name], f.release.applicationSupportRoot.appendingPathComponent("Settings/" + name))
        }
        let sentinel = f.debug.applicationSupportRoot.appendingPathComponent("prior.txt")
        try f.write(Data("prior".utf8), sentinel)
        let recovery = f.recovery
        // The stop request arrives once publication has already written a staged entry.
        let stagedEntryWritten: () -> Bool = {
            let stages = ((try? FileManager.default.contentsOfDirectory(atPath: recovery.path)) ?? []).filter { UUID(uuidString: $0) != nil }
            return stages.contains { stage in
                ((try? FileManager.default.contentsOfDirectory(atPath: recovery.appendingPathComponent(stage + "/Settings").path)) ?? []).isEmpty == false
            }
        }
        var captures = 0
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0, cancellation: .init(stagedEntryWritten)) { _ in
            captures += 1
        }) { error in
            guard case DebugStateSnapshot.Failure.cancelled = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(captures, 1, "Cancellation is not retried")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: recovery.path)) ?? [], [])
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("prior".utf8))
        _ = try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: false, releasePreferences: [:], retryDelay: 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.debug.applicationSupportRoot.appendingPathComponent("Settings").path).sorted(), ["a.json", "b.json", "c.json"])
    }

    func testStartEmptyCleanPublicationHonorsCancellationAndKeepsTheProfile() throws {
        let f = Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.release.applicationSupportRoot, withIntermediateDirectories: true)
        let sentinel = f.debug.applicationSupportRoot.appendingPathComponent("prior.txt")
        try f.write(Data("prior".utf8), sentinel)
        var stop = false
        XCTAssertThrowsError(try DebugStateBootstrap.seed(locations: f.debug, cleanSlate: true, releasePreferences: [:], retryDelay: 0, cancellation: .init { stop }) { _ in
            stop = true
        }) { error in
            guard case DebugStateSnapshot.Failure.cancelled = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("prior".utf8))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: f.recovery.path)) ?? [], [])
    }

    func testStartupSIGTERMIsRecordedThenRestoredAndDelivered() throws {
        func disposition() -> Int {
            var current = sigaction()
            sigaction(SIGTERM, nil, &current)
            return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
        }
        let original = disposition()
        let request = try XCTUnwrap(DebugStateBootstrap.TerminationRequest.install())
        XCTAssertFalse(request.isRequested)
        XCTAssertNotEqual(disposition(), original)
        raise(SIGTERM) // Recorded by the startup handler, not delivered to the default action.
        XCTAssertTrue(request.isRequested)
        XCTAssertThrowsError(try DebugStateSnapshot.Cancellation { request.isRequested }.check())
        var delivered = false
        request.finish { delivered = true }
        XCTAssertTrue(delivered, "A recorded stop request is delivered after preparation")
        XCTAssertEqual(disposition(), original, "The previous disposition is reinstated before delivery")
        let next = try XCTUnwrap(DebugStateBootstrap.TerminationRequest.install())
        XCTAssertFalse(next.isRequested, "Each preparation starts without a stale request")
        next.finish { XCTFail("No request was made") }
        XCTAssertEqual(disposition(), original)
    }

    func testStartEmptyIsOfferedOnlyWhereAnEmptyProfileCanRecover() {
        let recoverable: [Error] = [DebugStateSnapshot.Failure.oracleRetention("fixture"), DebugStateSnapshot.Failure.sourceChanged, DebugStateSnapshot.Failure.unsafeFile, DebugStateSnapshot.Failure.database(SQLITE_BUSY), DebugStateSnapshot.Failure.unsupportedWAL]
        let unrecoverable: [Error] = [DebugStateSnapshot.Failure.cancelled, DebugStateSnapshot.Failure.unsafeDestination, DebugProfileAccessLease.Failure.busy, ProfileLocationError.releaseAlias("/fixture")]
        XCTAssertEqual(recoverable.map(DebugStateBootstrap.startEmptyCanRecover), Array(repeating: true, count: recoverable.count))
        XCTAssertEqual(unrecoverable.map(DebugStateBootstrap.startEmptyCanRecover), Array(repeating: false, count: unrecoverable.count))
    }
}

final class DebugProfileInitializationTests: XCTestCase {
    private let connectionKeys = [
        "ClaudeCodeConnected", "CodexCLIConnected", "OpenCodeCLIConnected",
        "CursorCLIConnected", "GrokBuildCLIConnected"
    ]

    func testNormalRelaunchPreservesEveryCLIConnectionAndDebugSettings() throws {
        try withProfile { fixture, defaults, domain in
            let sourceSettings = fixture.release.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
            let debugSettings = fixture.debug.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
            let releasePreferences = Dictionary(uniqueKeysWithValues: connectionKeys.map { ($0, false) })
            try writeReleasePreferences(releasePreferences, fixture: fixture)
            try fixture.writeJSON(["value": "production"], sourceSettings)

            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain), .imported)
            XCTAssertEqual(try Data(contentsOf: debugSettings), try Data(contentsOf: sourceSettings))
            for key in connectionKeys {
                XCTAssertFalse(defaults.bool(forKey: key), key)
                defaults.set(true, forKey: key)
            }
            defaults.set(17, forKey: "fontSize")
            try fixture.writeJSON(["value": "debug-only"], debugSettings)
            let debugBytes = try Data(contentsOf: debugSettings)
            let receiptURL = fixture.debug.applicationSupportRoot.appendingPathComponent("debugSeed.json")
            let receiptBytes = try Data(contentsOf: receiptURL)
            try fixture.writeJSON(["value": "production changed"], sourceSettings)
            try writeReleasePreferences(releasePreferences, fixture: fixture)

            for _ in 0 ..< 2 {
                XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, preferenceSourceURL: fixture.home), .reused)
                for key in connectionKeys {
                    XCTAssertTrue(defaults.bool(forKey: key), key)
                }
                XCTAssertEqual(defaults.integer(forKey: "fontSize"), 17)
                XCTAssertEqual(try Data(contentsOf: debugSettings), debugBytes)
                XCTAssertEqual(try Data(contentsOf: receiptURL), receiptBytes)
            }
            XCTAssertEqual(try fixture.object(sourceSettings)["value"] as? String, "production changed")
        }
    }

    func testExistingDebugFilesOrPreferencesWithoutReceiptAreAdopted() throws {
        for hasExistingFile in [false, true] {
            try withProfile { fixture, defaults, domain in
                let existingFile = fixture.debug.applicationSupportRoot.appendingPathComponent("unknown-debug-state.bin")
                let bytes = Data([0, 17, 255])
                if hasExistingFile {
                    try fixture.write(bytes, existingFile)
                } else {
                    defaults.set(false, forKey: "ClaudeCodeConnected")
                }
                let previousPreferences = defaults.persistentDomain(forName: domain) ?? [:]

                XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, preferenceSourceURL: fixture.home), .reused)

                XCTAssertTrue(NSDictionary(dictionary: previousPreferences).isEqual(to: defaults.persistentDomain(forName: domain) ?? [:]))
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.debug.applicationSupportRoot.appendingPathComponent("debugSeed.json").path))
                if hasExistingFile { XCTAssertEqual(try Data(contentsOf: existingFile), bytes) }
            }
        }
    }

    func testLegacyReceiptWithoutPublicationIDDoesNotReplayOldPreferences() throws {
        try withProfile { fixture, defaults, domain in
            let receiptURL = fixture.debug.applicationSupportRoot.appendingPathComponent("debugSeed.json")
            try fixture.writeJSON([
                "version": 1, "profile": fixture.debug.preferencesDomain,
                "cleanSlate": false, "copiedFiles": 0, "copiedBytes": 0, "seconds": 0
            ], receiptURL)
            let snapshotURL = fixture.debug.applicationSupportRoot.appendingPathComponent("seedPreferences.plist")
            let staleSnapshot = Data("not a plist: warm launches must not load this snapshot".utf8)
            try fixture.write(staleSnapshot, snapshotURL)
            defaults.set(true, forKey: "CodexCLIConnected")
            defaults.set(19, forKey: "fontSize")

            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, preferenceSourceURL: fixture.home), .reused)

            XCTAssertTrue(defaults.bool(forKey: "CodexCLIConnected"))
            XCTAssertEqual(defaults.integer(forKey: "fontSize"), 19)
            XCTAssertNil(defaults.object(forKey: DebugStateBootstrap.preferencesIDKey))
            XCTAssertEqual(try Data(contentsOf: snapshotURL), staleSnapshot)
        }
    }

    func testExplicitCleanSlateRemainsEmptyUntilAnotherExplicitReset() throws {
        try withProfile { fixture, defaults, domain in
            try writeReleasePreferences(["CodexCLIConnected": true], fixture: fixture)
            let sourceSettings = fixture.release.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
            let debugSettings = fixture.debug.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
            try fixture.writeJSON(["value": "production"], sourceSettings)
            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain), .imported)

            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, cleanSlate: true), .reset)
            let resetID = try XCTUnwrap(defaults.string(forKey: DebugStateBootstrap.preferencesIDKey))
            XCTAssertNil(defaults.object(forKey: "CodexCLIConnected"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: debugSettings.path))
            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain), .reused)
            XCTAssertNil(defaults.object(forKey: "CodexCLIConnected"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: debugSettings.path))
            XCTAssertEqual(defaults.string(forKey: DebugStateBootstrap.preferencesIDKey), resetID)

            defaults.set(true, forKey: "CodexCLIConnected")
            try fixture.writeJSON(["value": "new debug settings"], debugSettings)
            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, cleanSlate: true), .reset)
            XCTAssertNil(defaults.object(forKey: "CodexCLIConnected"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: debugSettings.path))
            XCTAssertNotEqual(defaults.string(forKey: DebugStateBootstrap.preferencesIDKey), resetID)
            XCTAssertEqual(try fixture.object(sourceSettings)["value"] as? String, "production")
        }
    }

    func testInterruptedPreferencePublicationRecoversOnceWithoutRecapturingProduction() throws {
        try withProfile { fixture, defaults, domain in
            let sourceSettings = fixture.release.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
            let debugSettings = fixture.debug.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
            try fixture.writeJSON(["value": "captured production"], sourceSettings)
            defaults.set(false, forKey: "ClaudeCodeConnected")
            let receipt = try DebugStateBootstrap.seed(
                locations: fixture.debug,
                cleanSlate: false,
                releasePreferences: ["ClaudeCodeConnected": true, "fontSize": 15]
            )
            try fixture.writeJSON(["value": "new production state"], sourceSettings)

            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, preferenceSourceURL: fixture.home), .recoveredPreferences)
            XCTAssertTrue(defaults.bool(forKey: "ClaudeCodeConnected"))
            XCTAssertEqual(defaults.integer(forKey: "fontSize"), 15)
            XCTAssertEqual(defaults.string(forKey: DebugStateBootstrap.preferencesIDKey), try XCTUnwrap(receipt.preferencesID).uuidString)
            XCTAssertEqual(try fixture.object(debugSettings)["value"] as? String, "captured production")

            defaults.set(false, forKey: "ClaudeCodeConnected")
            defaults.set(21, forKey: "fontSize")
            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain, preferenceSourceURL: fixture.home), .reused)
            XCTAssertFalse(defaults.bool(forKey: "ClaudeCodeConnected"))
            XCTAssertEqual(defaults.integer(forKey: "fontSize"), 21)
        }
    }

    func testHeadlessWriterAllowsReuseButPreventsImportAndReset() throws {
        for hasExistingPreferences in [false, true] {
            try withProfile { fixture, defaults, domain in
                if hasExistingPreferences { defaults.set(true, forKey: "CursorCLIConnected") }
                do {
                    let writer = try DebugProfileAccessLease.acquire(locations: fixture.debug, exclusive: false)
                    defer { withExtendedLifetime(writer) {} }
                    if hasExistingPreferences {
                        XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain), .reused)
                    } else {
                        XCTAssertThrowsError(try prepare(fixture, defaults: defaults, domain: domain)) { error in
                            guard case DebugProfileAccessLease.Failure.busy = error else { return XCTFail("Unexpected error: \(error)") }
                        }
                    }
                    XCTAssertThrowsError(try prepare(fixture, defaults: defaults, domain: domain, cleanSlate: true)) { error in
                        guard case DebugProfileAccessLease.Failure.busy = error else { return XCTFail("Unexpected error: \(error)") }
                    }
                }
                XCTAssertEqual(defaults.bool(forKey: "CursorCLIConnected"), hasExistingPreferences)
                XCTAssertNil(defaults.object(forKey: DebugStateBootstrap.preferencesIDKey))
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.debug.applicationSupportRoot.appendingPathComponent("debugSeed.json").path))
            }
        }
    }

    func testFailedInitialImportLeavesNoCompletedProfileAndCanRetry() throws {
        try withProfile { fixture, defaults, domain in
            let sourcePreferences = releasePreferencesURL(fixture)
            try fixture.write(Data("invalid property list".utf8), sourcePreferences)

            XCTAssertThrowsError(try prepare(fixture, defaults: defaults, domain: domain))
            XCTAssertTrue((defaults.persistentDomain(forName: domain) ?? [:]).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.debug.applicationSupportRoot.path))

            try writeReleasePreferences(["GrokBuildCLIConnected": true], fixture: fixture)
            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain), .imported)
            XCTAssertTrue(defaults.bool(forKey: "GrokBuildCLIConnected"))
        }
    }

    func testFinderBookkeepingAloneDoesNotSuppressInitialImport() throws {
        try withProfile { fixture, defaults, domain in
            try fixture.write(Data([0]), fixture.debug.applicationSupportRoot.appendingPathComponent(".DS_Store"))
            try writeReleasePreferences(["OpenCodeCLIConnected": true], fixture: fixture)

            XCTAssertEqual(try prepare(fixture, defaults: defaults, domain: domain), .imported)
            XCTAssertTrue(defaults.bool(forKey: "OpenCodeCLIConnected"))
        }
    }

    private func withProfile(_ body: (DebugStateBootstrapTests.Fixture, UserDefaults, String) throws -> Void) throws {
        let fixture = DebugStateBootstrapTests.Fixture()
        let domain = "DebugProfileInitializationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            fixture.cleanup()
        }
        try body(fixture, defaults, domain)
    }

    private func prepare(
        _ fixture: DebugStateBootstrapTests.Fixture,
        defaults: UserDefaults,
        domain: String,
        cleanSlate: Bool = false,
        preferenceSourceURL: URL? = nil
    ) throws -> DebugStateBootstrap.PreparationAction {
        try DebugStateBootstrap.prepareProfile(
            locations: fixture.debug,
            defaults: defaults,
            preferencesDomain: domain,
            cleanSlate: cleanSlate,
            preferenceSourceURL: preferenceSourceURL
        ).action
    }

    private func releasePreferencesURL(_ fixture: DebugStateBootstrapTests.Fixture) -> URL {
        fixture.home.appendingPathComponent("Library/Preferences/\(fixture.release.preferencesDomain).plist")
    }

    private func writeReleasePreferences(_ preferences: [String: Any], fixture: DebugStateBootstrapTests.Fixture) throws {
        try fixture.write(
            PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0),
            releasePreferencesURL(fixture)
        )
    }
}
