import Darwin
import Foundation
import MCP
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptFoundation
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    final class BindContextFileAuthorityTests: XCTestCase {
        @MainActor
        func testRequestMetadataProjectsCapturedPacketWithoutLivePurposeRediscovery() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let metadata = MCPRequestMetadata(
                connectionID: UUID(),
                clientName: "Captured client",
                windowID: fixture.window.windowID,
                runPurpose: .agentModeRun,
                tabContextHint: MCPTabContextHint(
                    tabID: fixture.contextID,
                    workspaceID: fixture.workspace.id,
                    windowID: fixture.window.windowID
                ),
                invocationID: UUID(),
                requestID: .string("captured-request")
            )
            let invocation = ToolInvocationContext.trustedLocal(toolName: "metadata_test", metadata: metadata)
            let captured = await MCPInvocationContextBridge.withInvocation(invocation) {
                await fixture.window.mcpServer.captureRequestMetadata()
            }
            XCTAssertEqual(captured.connectionID, metadata.connectionID)
            XCTAssertEqual(captured.clientName, metadata.clientName)
            XCTAssertEqual(captured.windowID, metadata.windowID)
            XCTAssertEqual(captured.runPurpose, .agentModeRun)
            XCTAssertEqual(captured.tabContextHint, metadata.tabContextHint)
            XCTAssertEqual(captured.invocationID, metadata.invocationID)
            XCTAssertEqual(captured.requestID, metadata.requestID)
            XCTAssertNil(captured.explicitWindowRoutingHint)
        }

        @MainActor
        func testCurrentTabContextRejectsAmbientConnectionWithoutCapturedInvocation() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            try fixture.window.mcpServer.bindTabForConnection(
                route: fixture.window.mcpServer.routeResources,
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID
            )
            do {
                _ = try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(fixture.connectionID) {
                    try await MCPInvocationContextBridge.currentTaskLocal.withValue(nil) {
                        try await fixture.window.mcpServer.requireCurrentTabContext(route: fixture.window.mcpServer.routeResources, toolName: "metadata_test")
                    }
                }
                XCTFail("Ambient connection affinity must not replace a captured invocation")
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, "No active connection for metadata_test")
            } catch {
                XCTFail("Unexpected missing-invocation error: \(error)")
            }
        }

        @MainActor
        func testTabContextSnapshotPreservesDefaultsAndMutableCopyIsolation() {
            let tabID = UUID()
            let workspaceID = UUID()
            let sessionID = UUID()
            func snapshot(
                activeAgentSessionID: UUID? = nil,
                worktreeBindingState: AgentSessionWorktreeBindingState? = nil
            ) -> MCPTabContextSnapshot {
                MCPTabContextSnapshot(
                    tabID: tabID,
                    windowID: 41,
                    workspaceID: workspaceID,
                    promptText: "original",
                    selection: StoredSelection(selectedPaths: ["Original.swift"]),
                    selectedMetaPromptIDs: [],
                    tabName: "Context",
                    runID: nil,
                    activeAgentSessionID: activeAgentSessionID,
                    worktreeBindingState: worktreeBindingState,
                    explicitlyBound: true
                )
            }
            let original = snapshot()
            XCTAssertFalse(original.usedAgentOutputAsPrompt)
            XCTAssertEqual(original.selectionRevision, 0)
            XCTAssertEqual(original.selectedContextBuilderPromptIDs, [])
            XCTAssertEqual(original.readFileAutoSelectionGeneration, 0)
            XCTAssertEqual(original.worktreeBindingState, .notApplicable)
            XCTAssertNil(original.frozenFileToolAuthority)
            XCTAssertNil(original.frozenLookupContext)
            XCTAssertNil(original.contextBuilderReviewTargetResolution)
            XCTAssertEqual(snapshot(activeAgentSessionID: sessionID).worktreeBindingState, .hydrated([]))
            XCTAssertEqual(
                snapshot(activeAgentSessionID: sessionID, worktreeBindingState: .unhydrated).worktreeBindingState,
                .unhydrated
            )

            var copy = original
            copy.promptText = "changed"
            copy.selection = StoredSelection(selectedPaths: ["Changed.swift"])
            copy.selectionRevision = 7
            copy.readFileAutoSelectionGeneration = 9
            copy.worktreeBindings = []
            XCTAssertEqual(copy.worktreeBindingState, .hydrated([]))
            XCTAssertEqual(copy.promptText, "changed")
            XCTAssertEqual(copy.selection.selectedPaths, ["Changed.swift"])
            XCTAssertEqual(copy.selectionRevision, 7)
            XCTAssertEqual(copy.readFileAutoSelectionGeneration, 9)
            XCTAssertEqual(original.promptText, "original")
            XCTAssertEqual(original.selection.selectedPaths, ["Original.swift"])
            XCTAssertEqual(original.selectionRevision, 0)
            XCTAssertEqual(original.readFileAutoSelectionGeneration, 0)
            XCTAssertEqual(original.worktreeBindingState, .notApplicable)
            XCTAssertEqual(copy.tabID, original.tabID)
            XCTAssertEqual(copy.workspaceID, original.workspaceID)
            XCTAssertEqual(copy.explicitlyBound, original.explicitlyBound)
        }

        @MainActor
        func testFrozenLookupReplacementInvalidatesOnlyTheChangedSnapshotCopy() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            let original = MCPTabContextSnapshot(
                tabID: fixture.contextID,
                windowID: fixture.window.windowID,
                workspaceID: fixture.workspace.id,
                promptText: "",
                selection: StoredSelection(),
                selectedMetaPromptIDs: [],
                tabName: "Context",
                runID: nil,
                frozenFileToolAuthority: authority,
                explicitlyBound: true
            )
            var copy = original
            copy.frozenLookupContext = authority.lookupContext
            XCTAssertTrue(try XCTUnwrap(copy.frozenFileToolAuthority).hasSameRoutingAuthority(as: authority))
            copy.frozenLookupContext = nil
            XCTAssertNil(copy.frozenFileToolAuthority)
            XCTAssertNil(copy.frozenLookupContext)
            XCTAssertEqual(original.frozenLookupContext, authority.lookupContext)
            XCTAssertTrue(try XCTUnwrap(original.frozenFileToolAuthority).hasSameRoutingAuthority(as: authority))
        }

        @MainActor
        func testFrozenAuthorityCommitPropagatesOperationErrorAndFencesSupersededTicket() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            var attempts = 0
            do {
                _ = try authority.performIfCurrent(workspaceManager: fixture.window.workspaceManager) {
                    attempts += 1
                    throw AffinityFailure.injected
                }
                XCTFail("A current-authority operation error must propagate")
            } catch AffinityFailure.injected {
                XCTAssertEqual(attempts, 1)
            } catch {
                XCTFail("Unexpected operation error: \(error)")
            }
            fixture.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()
            let performed = try authority.performIfCurrent(workspaceManager: fixture.window.workspaceManager) {
                attempts += 1
            }
            XCTAssertFalse(performed)
            XCTAssertEqual(attempts, 1, "A superseded ticket must not enter the mutation body")
        }

        @MainActor
        func testBindStoresAuthorityConsumedByNextFileOperation() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            try fixture.window.mcpServer.bindTabForConnection(
                route: fixture.window.mcpServer.routeResources,
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let consumed = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                route: fixture.window.mcpServer.routeResources,
                from: metadata(for: fixture)
            )

            XCTAssertTrue(authority.hasSameRoutingAuthority(as: consumed))
            XCTAssertEqual(consumed.lookupContext, authority.lookupContext)
        }

        @MainActor
        func testRepeatedBindRefreshesStoredAuthorityWithoutChangingRoute() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let first = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            try fixture.window.mcpServer.bindTabForConnection(
                route: fixture.window.mcpServer.routeResources,
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: first
            )
            fixture.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()
            let refreshed = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            fixture.window.mcpServer.updateBoundFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                connectionID: fixture.connectionID,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                authority: refreshed
            )
            let consumed = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                route: fixture.window.mcpServer.routeResources,
                from: metadata(for: fixture)
            )

            XCTAssertTrue(refreshed.hasSameRoutingAuthority(as: consumed))
            XCTAssertFalse(first.hasSameRoutingAuthority(as: consumed))
        }

        @MainActor
        func testFailedReplacementPreservesPriorBinding() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            try fixture.window.mcpServer.bindTabForConnection(
                route: fixture.window.mcpServer.routeResources,
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let prior = fixture.window.mcpServer.connectionBindingSnapshot(
                route: fixture.window.mcpServer.routeResources,
                forConnection: fixture.connectionID
            )

            XCTAssertThrowsError(try fixture.window.mcpServer.bindTabForConnection(
                route: fixture.window.mcpServer.routeResources,
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: UUID(),
                workspaceID: UUID(),
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            ))

            let retained = fixture.window.mcpServer.connectionBindingSnapshot(
                route: fixture.window.mcpServer.routeResources,
                forConnection: fixture.connectionID
            )
            XCTAssertEqual(retained.windowID, prior.windowID)
            XCTAssertEqual(retained.workspaceID, prior.workspaceID)
            XCTAssertEqual(retained.tabID, prior.tabID)
            XCTAssertEqual(retained.explicitlyBound, prior.explicitlyBound)
        }

        @MainActor
        func testSupersededCatalogRejectsPreviouslyIssuedAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            fixture.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()

            do {
                try await authority.validate(
                    workspaceManager: fixture.window.workspaceManager,
                    store: fixture.window.promptManager.workspaceFileContextStore
                )
                XCTFail("A superseded readiness ticket must not remain usable")
            } catch let failure as MCPFileToolAuthorityFailure {
                XCTAssertEqual(failure, .superseded)
            }

            var enteredCommit = false
            let performed = try await fixture.window.mcpServer.performIfFileToolAuthorityIsCurrent(
                route: fixture.window.mcpServer.routeResources,
                authority,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            ) {
                enteredCommit = true
            }
            XCTAssertFalse(performed)
            XCTAssertFalse(enteredCommit)
        }

        @MainActor
        func testPhysicalFileTreeRejectsCatalogSupersededAfterProjection() async throws {
            let root = try makeTemporaryRoot()
            let fixture = try await makeFixture(rootPaths: [root.path])
            let server = fixture.window.mcpServer
            try server.bindTabForConnection(
                route: server.routeResources,
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID
            )
            let provider = server.fileToolProvider
            var projected: ToolResultDTOs.FileTreeDTO?
            provider.beforeReplyValidationForTesting = { value in
                projected = value.decode(ToolResultDTOs.FileTreeDTO.self)
                fixture.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()
            }
            defer { provider.beforeReplyValidationForTesting = nil }

            let tool = MCPWindowToolName.getFileTree
            let request = ToolInvocationContext.trustedLocal(toolName: tool, metadata: metadata(for: fixture))
            let value = try await MCPInvocationContextBridge.withInvocation(request) {
                try await provider.executeDomainRead(
                    toolName: tool,
                    context: .init(handle: nil, connectionID: fixture.connectionID),
                    appContext: nil,
                    args: ["type": .string("roots")],
                    sideEffects: .init { _, _, _, _, _ in XCTFail("Listing roots must not change the selection") }
                )
            }

            let original = try XCTUnwrap(projected)
            XCTAssertEqual(original.rootsCount, 1)
            XCTAssertTrue(original.tree.contains(root.lastPathComponent))
            XCTAssertNil(original.errorCode)
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.FileTreeDTO.self))
            XCTAssertEqual(reply.errorCode, "workspace_authority_superseded")
            XCTAssertEqual(reply.retryable, true)
            XCTAssertEqual(reply.rootsCount, 0)
            XCTAssertFalse(reply.tree.contains(root.lastPathComponent))
        }

        @MainActor
        func testCanonicalRootMutationAfterCaptureRejectsAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            let additionalRoot = try makeTemporaryRoot()
            let loaded = try await fixture.window.promptManager.workspaceFileContextStore.loadRoot(
                path: additionalRoot.path,
                kind: .primaryWorkspace
            )
            addTeardownBlock {
                await fixture.window.promptManager.workspaceFileContextStore.unloadRoot(id: loaded.id)
            }

            do {
                try await authority.validate(
                    workspaceManager: fixture.window.workspaceManager,
                    store: fixture.window.promptManager.workspaceFileContextStore
                )
                XCTFail("A changed canonical root set must invalidate captured authority")
            } catch let failure as MCPFileToolAuthorityFailure {
                XCTAssertEqual(failure, .mismatchedProjection)
            }
        }

        @MainActor
        func testAffinityFailurePreservesPriorBindingAndAuthority() async throws {
            let prior = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let replacement = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let priorAuthority = try await prior.window.mcpServer.resolveFileToolAuthority(
                route: prior.window.mcpServer.routeResources,
                tabID: prior.contextID,
                workspaceID: prior.workspace.id
            )
            try prior.window.mcpServer.bindTabForConnection(
                route: prior.window.mcpServer.routeResources,
                connectionID: prior.connectionID,
                clientName: nil,
                tabID: prior.contextID,
                workspaceID: prior.workspace.id,
                windowID: prior.window.windowID,
                frozenFileToolAuthority: priorAuthority
            )
            let replacementAuthority = try await replacement.window.mcpServer.resolveFileToolAuthority(
                route: replacement.window.mcpServer.routeResources,
                tabID: replacement.contextID,
                workspaceID: replacement.workspace.id
            )
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [prior.window, replacement.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            let service = WindowRoutingService(
                windowStates: WindowStatesManager.shared,
                networkMgr: ServerNetworkManager.shared,
                setActiveWindowForCurrentConnection: { _ in throw AffinityFailure.injected }
            )

            do {
                _ = try await service.test_bindTarget(
                    windowID: replacement.window.windowID,
                    workspaceID: replacement.workspace.id,
                    tabID: replacement.contextID,
                    repoPaths: replacement.workspace.repoPaths,
                    connectionID: prior.connectionID,
                    authority: replacementAuthority
                )
                XCTFail("The injected affinity failure must reject replacement")
            } catch {
                XCTAssertTrue(error is AffinityFailure)
            }

            let retained = prior.window.mcpServer.connectionBindingSnapshot(route: prior.window.mcpServer.routeResources, forConnection: prior.connectionID)
            XCTAssertEqual(retained.windowID, prior.window.windowID)
            XCTAssertEqual(retained.workspaceID, prior.workspace.id)
            XCTAssertEqual(retained.tabID, prior.contextID)
            let consumed = try await prior.window.mcpServer.requiredFileToolLookupContext(route: prior.window.mcpServer.routeResources, from: metadata(for: prior))
            XCTAssertTrue(priorAuthority.hasSameRoutingAuthority(as: consumed))
            XCTAssertNil(replacement.window.mcpServer.boundTabID(route: replacement.window.mcpServer.routeResources, forConnection: prior.connectionID))
        }

        @MainActor
        func testSupersededBindPreservesPriorNetworkAffinityAndBinding() async throws {
            let prior = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let replacement = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let priorAuthority = try await prior.window.mcpServer.resolveFileToolAuthority(
                route: prior.window.mcpServer.routeResources,
                tabID: prior.contextID,
                workspaceID: prior.workspace.id
            )
            try prior.window.mcpServer.bindTabForConnection(
                route: prior.window.mcpServer.routeResources,
                connectionID: prior.connectionID,
                clientName: nil,
                tabID: prior.contextID,
                workspaceID: prior.workspace.id,
                windowID: prior.window.windowID,
                frozenFileToolAuthority: priorAuthority
            )
            let replacementAuthority = try await replacement.window.mcpServer.resolveFileToolAuthority(
                route: replacement.window.mcpServer.routeResources,
                tabID: replacement.contextID,
                workspaceID: replacement.workspace.id
            )
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [prior.window, replacement.window]
            let gate = RootHydrationSuspensionGate()
            replacement.window.mcpServer.setAfterFileToolLookupContextRootValidationForTesting {
                await gate.hold()
            }
            let network = ServerNetworkManager.shared
            addTeardownBlock { @MainActor in
                await gate.release()
                replacement.window.mcpServer.setAfterFileToolLookupContextRootValidationForTesting(nil)
                WindowStatesManager.shared.allWindows = previousWindows
                await network.debugRemoveConnection(prior.connectionID)
            }
            try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(prior.connectionID) {
                try await network.setActiveWindowForCurrentConnection(prior.window.windowID)
            }
            let service = WindowRoutingService(windowStates: WindowStatesManager.shared, networkMgr: network)
            let bind = Task { @MainActor in
                try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(prior.connectionID) {
                    try await service.test_bindTarget(
                        windowID: replacement.window.windowID, workspaceID: replacement.workspace.id,
                        tabID: replacement.contextID, repoPaths: replacement.workspace.repoPaths,
                        connectionID: prior.connectionID, authority: replacementAuthority
                    )
                }
            }
            await gate.waitUntilHeld()
            let whilePending = await network.selectedWindow(for: prior.connectionID)
            XCTAssertEqual(whilePending, prior.window.windowID, "Unvalidated affinity must not be published")
            replacement.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()
            await gate.release()
            do {
                _ = try await bind.value
                XCTFail("Superseded authority must reject replacement")
            } catch {}
            let retainedWindow = await network.selectedWindow(for: prior.connectionID)
            XCTAssertEqual(retainedWindow, prior.window.windowID)
            XCTAssertEqual(prior.window.mcpServer.boundTabID(route: prior.window.mcpServer.routeResources, forConnection: prior.connectionID), prior.contextID)
            XCTAssertNil(replacement.window.mcpServer.boundTabID(route: replacement.window.mcpServer.routeResources, forConnection: prior.connectionID))
            let consumed = try await prior.window.mcpServer.requiredFileToolLookupContext(route: prior.window.mcpServer.routeResources, from: metadata(for: prior))
            XCTAssertTrue(priorAuthority.hasSameRoutingAuthority(as: consumed))

            // A failed transaction must settle and permit a subsequent valid replacement.
            replacement.window.mcpServer.setAfterFileToolLookupContextRootValidationForTesting(nil)
            let refreshed = try await replacement.window.mcpServer.resolveFileToolAuthority(
                route: replacement.window.mcpServer.routeResources,
                tabID: replacement.contextID,
                workspaceID: replacement.workspace.id
            )
            let changed = try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(prior.connectionID) {
                try await service.test_bindTarget(
                    windowID: replacement.window.windowID, workspaceID: replacement.workspace.id,
                    tabID: replacement.contextID, repoPaths: replacement.workspace.repoPaths,
                    connectionID: prior.connectionID, authority: refreshed
                )
            }
            XCTAssertTrue(changed)
            let finalWindow = await network.selectedWindow(for: prior.connectionID)
            XCTAssertEqual(finalWindow, replacement.window.windowID)
            XCTAssertNil(prior.window.mcpServer.boundTabID(route: prior.window.mcpServer.routeResources, forConnection: prior.connectionID))
            XCTAssertEqual(replacement.window.mcpServer.boundTabID(route: replacement.window.mcpServer.routeResources, forConnection: prior.connectionID), replacement.contextID)
        }

        @MainActor
        func testInferredWindowBindingRequiresCurrentEnabledWindowsAndTopology() async throws {
            let first = try await makeFixture(rootPaths: [])
            let second = try await makeFixture(rootPaths: [])
            let windows = WindowStatesManager.shared
            let original = windows.allWindows
            let id = first.connectionID
            let network = ServerNetworkManager.shared
            addTeardownBlock { @MainActor in
                windows.allWindows = original
                await network.debugRemoveConnection(id)
                for window in [first.window, second.window] {
                    window.mcpServer.updateWindowToolsEnabled(false)
                    window.beginClose()
                    await window.tearDown()
                }
            }
            windows.allWindows = [first.window]
            first.window.mcpServer.updateWindowToolsEnabled(true)
            let single = windows.routingSnapshotStore.snapshot
            let enabled = windows.mcpEnabledWindowIDs()
            XCTAssertEqual(enabled, [first.window.windowID])
            windows.allWindows.append(second.window)
            let stale = await network.setAutomaticConnectionWindowMapping(
                id, windowID: first.window.windowID, expectedTopology: single, expectedEnabledWindowIDs: enabled
            )
            XCTAssertFalse(stale)
            let both = windows.routingSnapshotStore.snapshot
            second.window.mcpServer.updateWindowToolsEnabled(true)
            let ambiguous = await network.setAutomaticConnectionWindowMapping(
                id, windowID: first.window.windowID, expectedTopology: both, expectedEnabledWindowIDs: enabled
            )
            XCTAssertFalse(ambiguous)
            let unbound = await network.selectedWindow(for: id)
            XCTAssertNil(unbound)
            second.window.mcpServer.updateWindowToolsEnabled(false)
            let valid = await network.setAutomaticConnectionWindowMapping(
                id, windowID: first.window.windowID, expectedTopology: both, expectedEnabledWindowIDs: enabled
            )
            XCTAssertTrue(valid)
            let selected = await network.selectedWindow(for: id)
            XCTAssertEqual(selected, first.window.windowID)
        }

        @MainActor
        func testManagedTabSelectionRetainsPriorAffinityWhenQueuedWindowDisappears() async throws {
            try await checkQueuedSelectionAfterWindowRemoval(create: false)
        }

        @MainActor
        func testManagedCreationReportsCommittedTabWhenQueuedWindowDisappears() async throws {
            try await checkQueuedSelectionAfterWindowRemoval(create: true)
        }

        @MainActor
        private func checkQueuedSelectionAfterWindowRemoval(create: Bool) async throws {
            let prior = try await makeFixture(rootPaths: [])
            let next = try await makeFixture(rootPaths: [])
            let windows = try WindowStatesManager.makeForTesting(
                windowSessionFileURL: makeTemporaryRoot().appendingPathComponent("windows.json")
            )
            windows.registerWindowState(prior.window)
            windows.registerWindowState(next.window)
            let id = prior.connectionID
            let network = ServerNetworkManager.shared
            let gate = RootHydrationSuspensionGate()
            addTeardownBlock { @MainActor in
                await gate.release()
                await network.debugRemoveConnection(id)
                for window in [prior.window, next.window] {
                    windows.unregisterWindowState(window)
                    window.beginClose()
                    await window.tearDown()
                }
            }
            let service = WindowRoutingService(windowStates: windows, networkMgr: network)
            await service.prepareDomainTools()
            let tools = await service.tools
            let tool = try XCTUnwrap(tools.first { $0.name == "manage_workspaces" })
            let context = ToolInvocationContext.trustedLocal(
                toolName: "manage_workspaces", metadata: .init(connectionID: id, clientName: "selection-test", windowID: next.window.windowID)
            )
            let first = Task { @MainActor in
                try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(id) {
                    try await network.withValidatedWindowBinding(windowID: prior.window.windowID, connectionID: id) {
                        await gate.hold()
                        return true
                    }
                }
            }
            await gate.waitUntilHeld()
            let lock = await network.debugWindowBindingMutexForTesting(connectionID: id)
            let mutex = try XCTUnwrap(lock)
            let enqueued = expectation(description: "target resolved and waiting to bind")
            var arguments: [String: Value] = [
                "action": .string(create ? "create_tab" : "select_tab"),
                "window_id": .int(next.window.windowID)
            ]
            if !create { arguments["tab"] = .string(next.contextID.uuidString) }
            let request = arguments
            await mutex.setDidEnqueueWaiterForTesting { enqueued.fulfill() }
            let select = Task { @MainActor in
                try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(id) {
                    try await MCPInvocationContextBridge.withInvocation(context) {
                        try await tool(request)
                    }
                }
            }
            await fulfillment(of: [enqueued], timeout: 5)
            await mutex.setDidEnqueueWaiterForTesting(nil)
            let created = next.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id).filter { $0 != next.contextID } ?? []
            XCTAssertEqual(created.count, create ? 1 : 0)
            windows.unregisterWindowState(next.window)
            await gate.release()
            _ = try await first.value
            do {
                _ = try await select.value
                XCTFail("Removed window accepted a pending selection")
            } catch {
                let detail = String(describing: error)
                if create {
                    let tabID = try XCTUnwrap(created.first)
                    XCTAssertTrue(detail.contains(tabID.uuidString), detail)
                    XCTAssertTrue(detail.contains("window \(next.window.windowID)"), detail)
                } else {
                    XCTAssertTrue(detail.contains("changed before selection"), detail)
                }
            }
            let selected = await network.selectedWindow(for: id)
            XCTAssertEqual(selected, prior.window.windowID)
            XCTAssertNil(next.window.mcpServer.boundTabID(route: next.window.mcpServer.routeResources, forConnection: id))
        }

        @MainActor
        func testManagedCloseRefusesTabThatBecameActiveDuringSave() async throws {
            let tabID = UUID()
            let fixture = try await makeFixture(rootPaths: [], extraTabIDs: [tabID])
            let window = fixture.window
            let windows = try WindowStatesManager.makeForTesting(
                windowSessionFileURL: makeTemporaryRoot().appendingPathComponent("windows.json")
            )
            windows.registerWindowState(window)
            addTeardownBlock { @MainActor in
                windows.unregisterWindowState(window)
                window.beginClose()
                await window.tearDown()
            }
            let service = WindowRoutingService(windowStates: windows, networkMgr: .shared)
            await service.prepareDomainTools()
            let tools = await service.tools
            let tool = try XCTUnwrap(tools.first { $0.name == "manage_workspaces" })
            let context = ToolInvocationContext.trustedLocal(
                toolName: "manage_workspaces", metadata: .init(connectionID: fixture.connectionID, clientName: "close-test", windowID: window.windowID)
            )
            let preflight = window.promptManager.setComposeTabsRemovalPreflight { _, _, _ in
                XCTAssertTrue(window.workspaceManager.updateActiveComposeTabSelection(
                    workspaceID: fixture.workspace.id, activeComposeTabID: tabID
                ))
                return .proceed
            }
            defer { window.promptManager.removeComposeTabsRemovalPreflight(preflight) }
            do {
                _ = try await MCPInvocationContextBridge.withInvocation(context) {
                    try await tool([
                        "action": .string("close_tab"), "window_id": .int(window.windowID),
                        "tab": .string(tabID.uuidString)
                    ])
                }
                XCTFail("A refused close must not report success")
            } catch {
                XCTAssertTrue(String(describing: error).contains("could not be closed"), "\(error)")
            }
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, tabID)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.composeTabs.map(\.id), [fixture.contextID, tabID])
        }

        @MainActor
        func testCloseImpactReadsToolRegistrationBeforeDashboardPublication() async throws {
            let fixture = try await makeFixture(rootPaths: [])
            let window = fixture.window
            let server = window.mcpServer
            let runtime = server.toolExecutionRuntime
            let changed = runtime.didChange
            addTeardownBlock { @MainActor in
                runtime.didChange = changed
                server.updateWindowToolsEnabled(false)
                window.beginClose()
                await window.tearDown()
            }
            server.updateWindowToolsEnabled(true)
            runtime.didChange = nil
            let id = UUID()
            runtime.registerToolExecution(executionID: id, runID: UUID(), connectionID: nil, toolName: "file_search", cancel: {})
            XCTAssertEqual(server.closeSafetyState.activeExecutionCount, 0)
            XCTAssertEqual(window.makeCloseImpactSnapshot().mcp.activeExecutionCount, 1)
            runtime.unregisterToolExecution(executionID: id)
            XCTAssertEqual(window.makeCloseImpactSnapshot().mcp.activeExecutionCount, 0)
        }

        @MainActor
        func testCancelledAffinityTransactionDoesNotStrandQueuedSelectionOrClear() async throws {
            let network = ServerNetworkManager.shared
            let connectionID = UUID()
            let gate = RootHydrationSuspensionGate()
            addTeardownBlock {
                await gate.release()
                await network.debugRemoveConnection(connectionID)
            }
            let first = Task { @MainActor in
                try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(connectionID) {
                    try await network.withValidatedWindowBinding(windowID: 101, connectionID: connectionID) {
                        await gate.hold()
                        try Task.checkCancellation()
                        return true
                    }
                }
            }
            await gate.waitUntilHeld()
            let mutexValue = await network.debugWindowBindingMutexForTesting(connectionID: connectionID)
            let mutex = try XCTUnwrap(mutexValue)
            let enqueued = expectation(description: "second affinity transaction queued")
            await mutex.setDidEnqueueWaiterForTesting { enqueued.fulfill() }
            let cancelledSettled = expectation(description: "queued cancellation settled before predecessor release")
            var didCancel = false
            let cancelled = Task { @MainActor in
                defer { cancelledSettled.fulfill() }
                do {
                    try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(connectionID) {
                        try await network.setActiveWindowForCurrentConnection(202)
                    }
                    XCTFail("Canceled queued transaction must not publish")
                } catch is CancellationError {
                    didCancel = true
                }
            }
            await fulfillment(of: [enqueued], timeout: 5)
            cancelled.cancel()
            await fulfillment(of: [cancelledSettled], timeout: 5)
            XCTAssertTrue(didCancel, "Cancellation must settle while the predecessor remains held")
            let beforeRelease = await network.selectedWindow(for: connectionID)
            XCTAssertNil(beforeRelease)
            await mutex.setDidEnqueueWaiterForTesting(nil)
            await gate.release()
            let firstChanged = try await first.value
            XCTAssertTrue(firstChanged)
            try await cancelled.value
            let predecessorSelection = await network.selectedWindow(for: connectionID)
            XCTAssertEqual(predecessorSelection, 101)
            try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(connectionID) {
                try await network.setActiveWindowForCurrentConnection(303)
            }
            let selected = await network.selectedWindow(for: connectionID)
            XCTAssertEqual(selected, 303)
            try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(connectionID) {
                try await network.clearActiveWindowForCurrentConnection()
            }
            let cleared = await network.selectedWindow(for: connectionID)
            XCTAssertNil(cleared)
        }

        @MainActor
        func testQueuedAutoSelectionRejectsSupersededAuthorityWithoutChangingCodemapPolicy() async throws {
            try await assertSupersededAutoSelectionPreservesStoredSelection(atCommitBoundary: false)
        }

        @MainActor
        func testAutoSelectionFinalCommitRejectsSupersededAuthority() async throws {
            try await assertSupersededAutoSelectionPreservesStoredSelection(atCommitBoundary: true)
        }

        @MainActor
        private func assertSupersededAutoSelectionPreservesStoredSelection(atCommitBoundary: Bool) async throws {
            let root = try makeTemporaryRoot()
            let path = root.appendingPathComponent("Sentinel.swift")
            try "struct Sentinel {}\n".write(to: path, atomically: true, encoding: .utf8)
            let fixture = try await makeFixture(rootPaths: [root.path])
            let server = fixture.window.mcpServer
            let authority = try await server.resolveFileToolAuthority(
                route: server.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            try server.bindTabForConnection(
                route: server.routeResources,
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let context = try XCTUnwrap(server.runRouteBindings.tabContextByConnectionID[fixture.connectionID])
            let key = MCPReadFileAutoSelectionCoordinator.ContextKey(
                windowID: fixture.window.windowID, workspaceID: fixture.workspace.id,
                tabID: fixture.contextID, route: .bound(connectionID: fixture.connectionID, runID: nil),
                bindingGeneration: context.readFileAutoSelectionGeneration
            )
            let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: fixture.contextID)
            let manager = fixture.window.workspaceManager
            var tab = try XCTUnwrap(manager.composeTab(for: identity))
            tab.selection = StoredSelection(selectedPaths: [], codemapAutoEnabled: true)
            XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: fixture.workspace.id))
            let prior = tab.selection
            let coordinator = server.readFileAutoSelectionCoordinator(route: server.routeResources)
            let gate = RootHydrationSuspensionGate()
            if atCommitBoundary {
                let selectionCoordinator = try XCTUnwrap(server.selectionCoordinator)
                selectionCoordinator.beforeAuthorizedCommitForTesting = { await gate.hold() }
            } else {
                server.setReadFileAutoSelectionCanonicalApplyGateForTesting { await gate.hold() }
            }
            addTeardownBlock { @MainActor in
                await gate.release()
                server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                server.selectionCoordinator?.beforeAuthorizedCommitForTesting = nil
            }
            XCTAssertTrue(coordinator.enqueue(
                intent: .full(paths: [path.path], automaticCodemapDisposition: .disableAutomaticPreservingManual),
                authority: authority, for: key
            ))
            await gate.waitUntilHeld()
            manager.republishReadyRootCatalogWithNextGenerationForTesting()
            XCTAssertTrue(server.isReadFileAutoSelectionContextCurrent(route: server.routeResources, key), "Tab identity deliberately stays unchanged")
            await gate.release()
            let result = await coordinator.drain(.canonicalSelection, for: key)
            XCTAssertEqual(result, .completed)
            XCTAssertEqual(manager.composeTab(for: identity)?.selection, prior)
            let settled = try XCTUnwrap(coordinator.debugContextSnapshot(for: key))
            XCTAssertEqual(settled.acceptedHighWaterSequence, settled.completedHighWaterSequence)
            XCTAssertFalse(settled.pendingWork)
            XCTAssertEqual(settled.waiterCount, 0)
            XCTAssertEqual(settled.changedApplyCount, 0)
        }

        @MainActor
        func testAutoSelectionFinalCommitRejectsRetiredPhysicalRootLifetime() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let server = fixture.window.mcpServer
            let canonical = try await server.resolveFileToolAuthority(
                route: server.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            let store = fixture.window.workspaceFileContextStore
            let physicalURL = try makeTemporaryRoot()
            let physicalRecord = try await store.loadRoot(path: physicalURL.path, kind: .sessionWorktree)
            let physicalValue = await store.exactRootRef(path: physicalURL.path, kind: .sessionWorktree)
            let physical = try XCTUnwrap(physicalValue)
            let logical = try XCTUnwrap(canonical.canonicalRoots.first)
            let projection = WorkspaceRootBindingProjection(
                sessionID: UUID(),
                boundRoots: [.init(
                    logicalRoot: logical, physicalRoot: physical,
                    binding: AgentSessionWorktreeBinding(
                        id: "lifetime", repositoryID: "repo", repoKey: "repo", logicalRootPath: logical.fullPath,
                        worktreeID: "worktree", worktreeRootPath: physical.fullPath, source: "test"
                    )
                )]
            )
            let context = WorkspaceLookupContext(rootScope: projection.lookupRootScope, bindingProjection: projection)
            let authority = try await MCPFrozenFileToolAuthority.capture(
                lookupContext: context, rootCatalogSnapshot: canonical.rootCatalogSnapshot,
                store: store, sourceIdentity: canonical.sourceIdentity
            )
            try server.bindTabForConnection(
                route: server.routeResources,
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let bound = try XCTUnwrap(server.runRouteBindings.tabContextByConnectionID[fixture.connectionID])
            let key = MCPReadFileAutoSelectionCoordinator.ContextKey(
                windowID: fixture.window.windowID, workspaceID: fixture.workspace.id, tabID: fixture.contextID,
                route: .bound(connectionID: fixture.connectionID, runID: nil),
                bindingGeneration: bound.readFileAutoSelectionGeneration
            )
            let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: fixture.contextID)
            let prior = try XCTUnwrap(fixture.window.workspaceManager.composeTab(for: identity)).selection
            let gate = RootHydrationSuspensionGate()
            let coordinator = try XCTUnwrap(server.selectionCoordinator)
            coordinator.beforeAuthorizedCommitForTesting = { await gate.hold() }
            addTeardownBlock { @MainActor in
                await gate.release()
                coordinator.beforeAuthorizedCommitForTesting = nil
                await store.unloadRoot(id: physicalRecord.id)
            }
            let apply = Task { @MainActor in
                await server.acceptReadFileAutoSelection(
                    route: server.routeResources,
                    selection: StoredSelection(
                        selectedPaths: prior.selectedPaths + [physicalURL.appendingPathComponent("Sentinel.swift").path],
                        manualCodemapPaths: prior.manualCodemapPaths,
                        slices: prior.slices,
                        codemapAutoEnabled: false
                    ),
                    lookupContext: context,
                    contextKey: key,
                    expectedBaseSelection: prior,
                    automaticCodemapDisposition: .disableAutomaticPreservingManual,
                    authority: authority
                )
            }
            await gate.waitUntilHeld()
            await store.unloadRoot(id: physicalRecord.id)
            XCTAssertTrue(server.isReadFileAutoSelectionContextCurrent(route: server.routeResources, key))
            await gate.release()
            let result = await apply.value
            XCTAssertNil(result)
            XCTAssertEqual(fixture.window.workspaceManager.composeTab(for: identity)?.selection, prior)
        }

        @MainActor
        func testAutoSelectionFinalCommitSurvivesSiblingPhysicalRootChurn() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let server = fixture.window.mcpServer
            let canonical = try await server.resolveFileToolAuthority(
                route: server.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            let store = fixture.window.workspaceFileContextStore
            let physicalAURL = try makeTemporaryRoot()
            let physicalBURL = try makeTemporaryRoot()
            let sentinelA = physicalAURL.appendingPathComponent("SentinelA.swift")
            try "// A\n".write(to: sentinelA, atomically: true, encoding: .utf8)
            let physicalARecord = try await store.loadRoot(path: physicalAURL.path, kind: .sessionWorktree)
            let physicalAValue = await store.exactRootRef(path: physicalAURL.path, kind: .sessionWorktree)
            let physicalA = try XCTUnwrap(physicalAValue)
            let logical = try XCTUnwrap(canonical.canonicalRoots.first)
            let projection = WorkspaceRootBindingProjection(
                sessionID: UUID(),
                boundRoots: [.init(
                    logicalRoot: logical, physicalRoot: physicalA,
                    binding: AgentSessionWorktreeBinding(
                        id: "lifetime-a", repositoryID: "repo", repoKey: "repo", logicalRootPath: logical.fullPath,
                        worktreeID: "worktree-a", worktreeRootPath: physicalA.fullPath, source: "test"
                    )
                )]
            )
            let context = WorkspaceLookupContext(rootScope: projection.lookupRootScope, bindingProjection: projection)
            let authority = try await MCPFrozenFileToolAuthority.capture(
                lookupContext: context, rootCatalogSnapshot: canonical.rootCatalogSnapshot,
                store: store, sourceIdentity: canonical.sourceIdentity
            )
            try server.bindTabForConnection(
                route: server.routeResources,
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let bound = try XCTUnwrap(server.runRouteBindings.tabContextByConnectionID[fixture.connectionID])
            let key = MCPReadFileAutoSelectionCoordinator.ContextKey(
                windowID: fixture.window.windowID, workspaceID: fixture.workspace.id, tabID: fixture.contextID,
                route: .bound(connectionID: fixture.connectionID, runID: nil),
                bindingGeneration: bound.readFileAutoSelectionGeneration
            )
            let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: fixture.contextID)
            let prior = try XCTUnwrap(fixture.window.workspaceManager.composeTab(for: identity)).selection
            let gate = RootHydrationSuspensionGate()
            let coordinator = try XCTUnwrap(server.selectionCoordinator)
            coordinator.beforeAuthorizedCommitForTesting = { await gate.hold() }
            addTeardownBlock { @MainActor in
                await gate.release()
                coordinator.beforeAuthorizedCommitForTesting = nil
                await store.unloadRoot(id: physicalARecord.id)
            }
            let intendedSelection = StoredSelection(
                selectedPaths: prior.selectedPaths + [sentinelA.path],
                manualCodemapPaths: prior.manualCodemapPaths,
                slices: prior.slices,
                codemapAutoEnabled: false
            )
            let apply = Task { @MainActor in
                await server.acceptReadFileAutoSelection(
                    route: server.routeResources,
                    selection: intendedSelection,
                    lookupContext: context,
                    contextKey: key,
                    expectedBaseSelection: prior,
                    automaticCodemapDisposition: .disableAutomaticPreservingManual,
                    authority: authority
                )
            }
            await gate.waitUntilHeld()
            let siblingRecord = try await store.loadRoot(path: physicalBURL.path, kind: .sessionWorktree)
            await store.unloadRoot(id: siblingRecord.id)
            await gate.release()
            let result = await apply.value
            XCTAssertNotNil(result)
            let expectedLogicalPath = logical.standardizedFullPath + "/SentinelA.swift"
            XCTAssertEqual(
                fixture.window.workspaceManager.composeTab(for: identity)?.selection.selectedPaths,
                prior.selectedPaths + [expectedLogicalPath]
            )
        }

        @MainActor
        func testDiscoveryKeepsFrozenPrimaryRootsAndAuthorizedGitArtifactsOnly() async throws {
            let root = try makeTemporaryRoot()
            let artifactRoot = try makeTemporaryRoot()
            let extraRoot = try makeTemporaryRoot()
            let primaryPath = root.appendingPathComponent("PrimarySentinel.swift")
            let artifactPath = artifactRoot.appendingPathComponent("ArtifactSentinel.swift")
            let extraPath = extraRoot.appendingPathComponent("UnauthorizedSentinel.swift")
            for path in [primaryPath, artifactPath, extraPath] {
                try "sentinel\n".write(to: path, atomically: true, encoding: .utf8)
            }
            let store = WorkspaceFileContextStore()
            let primary = try await store.loadRoot(path: root.path, kind: .primaryWorkspace)
            let artifact = try await store.loadRoot(path: artifactRoot.path, kind: .workspaceGitData)
            let captured = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindingState: .notApplicable),
                store: store
            )
            let emptyBindingContext = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: AgentWorkspaceLookupContextSource(activeAgentSessionID: UUID(), worktreeBindingState: .hydrated([])),
                store: store
            )
            XCTAssertEqual(emptyBindingContext, captured)
            let discovery = MCPServerViewModel.fileToolLookupContext(captured, applying: .visibleWorkspacePlusGitData)
            let ordinary = MCPServerViewModel.fileToolLookupContext(captured, applying: .visibleWorkspace)
            let extra = try await store.loadRoot(path: extraRoot.path, kind: .primaryWorkspace)
            addTeardownBlock {
                for id in [primary.id, artifact.id, extra.id] {
                    await store.unloadRoot(id: id)
                }
            }
            for (context, expectedPaths) in [(discovery, [primaryPath.path, artifactPath.path]), (ordinary, [primaryPath.path])] {
                let search = try await StoreBackedWorkspaceSearch.search(
                    pattern: "*Sentinel.swift", mode: .path, isRegex: false, caseInsensitive: true,
                    maxPaths: 100, paths: [], rootScope: context.rootScope, store: store, workspaceManager: nil
                )
                XCTAssertEqual(Set(search.paths ?? []), Set(expectedPaths))
                let tree = await store.makeCurrentSnapshotFileTreePresentation(
                    selection: StoredSelection(),
                    request: WorkspaceFileTreePresentationRequest(
                        mode: .full, filePathDisplay: .relative, onlyIncludeRootsWithSelectedFiles: false,
                        includeLegend: false, showCodeMapMarkers: false, rootScope: context.rootScope
                    ),
                    lookupContext: context
                )
                XCTAssertTrue(tree.content.contains("PrimarySentinel.swift"))
                XCTAssertEqual(tree.content.contains("ArtifactSentinel.swift"), context == discovery)
                XCTAssertFalse(tree.content.contains("UnauthorizedSentinel.swift"))
            }
            let rootless = WorkspaceLookupContext(
                rootScope: .validatedSessionBoundWorkspace(canonicalRoots: [], physicalRoots: []), bindingProjection: nil
            )
            let rootlessDiscovery = MCPServerViewModel.fileToolLookupContext(rootless, applying: .visibleWorkspacePlusGitData)
            let rootlessRoots = await store.rootRefs(scope: rootlessDiscovery.rootScope)
            XCTAssertEqual(rootlessRoots, [])
        }

        @MainActor
        func testBindSerializesHeldHydrationAsRetryableAuthorityFailure() async throws {
            let root = try makeTemporaryRoot()
            let targetWindow = WindowState()
            await targetWindow.workspaceManager.awaitInitialized()
            let contextID = UUID()
            let workspace = WorkspaceModel(
                name: "Held Hydration",
                repoPaths: [root.path],
                composeTabs: [ComposeTabState(id: contextID, name: "Context")],
                activeComposeTabID: contextID
            )
            targetWindow.workspaceManager.workspaces = [workspace]
            let gate = RootHydrationSuspensionGate()
            targetWindow.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { _ in
                await gate.hold()
            }
            addTeardownBlock { @MainActor in
                targetWindow.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                await gate.release()
            }
            let switchTask = Task { @MainActor in
                await targetWindow.workspaceManager.switchWorkspace(
                    to: workspace,
                    saveState: false,
                    reason: "bind-context-held-hydration-test"
                )
            }
            await gate.waitUntilHeld()

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [targetWindow]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let toolsEnabled = await targetWindow.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(toolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await targetWindow.mcpServer.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let result = try await connection.client.callTool(name: "bind_context", arguments: [
                "op": .string("bind"),
                "context_id": .string(contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(result.isError, true, toolText(result))
            let data = try XCTUnwrap(toolText(result).data(using: .utf8))
            let response = try JSONDecoder().decode(BindContextResponse.self, from: data)
            XCTAssertEqual(response.changed, false)
            XCTAssertEqual(response.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(response.retryable, true)
            XCTAssertEqual(response.retryAfterMilliseconds, 1000)
            XCTAssertFalse(response.binding.explicit)
            XCTAssertNil(response.binding.contextID)

            await gate.release()
            _ = await switchTask.value
        }

        @MainActor
        func testPublishedWorkspaceContractPreservesAppBindingAndCloseDiagnostic() async throws {
            let parent = try makeTemporaryRoot()
            let commaRoot = parent.appendingPathComponent("comma,root", isDirectory: true)
            try FileManager.default.createDirectory(at: commaRoot, withIntermediateDirectories: true)
            let fixture = try await makeFixture(rootPaths: [parent.path, commaRoot.path])
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in WindowStatesManager.shared.allWindows = previousWindows }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let enabled = await fixture.window.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            addTeardownBlock { @MainActor in _ = await fixture.window.mcpServer.setWindowToolsEnabled(false) }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let tools = try await connection.client.listTools().tools
            let bind = try XCTUnwrap(tools.first { $0.name == "bind_context" })
            let properties = try XCTUnwrap(bind.inputSchema.objectValue?["properties"]?.objectValue)
            XCTAssertEqual(properties["window_id"]?.objectValue?["type"], .string("integer"))
            let forms = try XCTUnwrap(properties["working_dirs"]?.objectValue?["anyOf"]?.arrayValue)
            XCTAssertEqual(forms.map { $0.objectValue?["type"] }, [.string("array"), .string("string")])
            XCTAssertTrue(forms.allSatisfy { $0.objectValue?["description"]?.stringValue?.isEmpty == false })
            let manage = try XCTUnwrap(tools.first { $0.name == "manage_workspaces" })
            XCTAssertNotNil(manage.inputSchema.objectValue?["properties"]?.objectValue?["window_id"])
            XCTAssertEqual(manage.inputSchema.objectValue?["required"], .array([.string("action")]))
            XCTAssertTrue(manage.description?.contains("Required for select_tab and close_tab") == true)

            // SDK inputs exercise the restored app selector and both compatible root forms.
            for selectors: [String: Value] in [
                ["window_id": .int(fixture.window.windowID)],
                ["working_dirs": .array([.string(parent.path), .string(commaRoot.path)])],
                ["working_dirs": .string(parent.path)]
            ] {
                let result = try await connection.client.callTool(
                    name: "bind_context",
                    arguments:
                    selectors.merging(["op": .string("bind"), "_rawJSON": .bool(true)]) { _, new in new }
                )
                XCTAssertNotEqual(result.isError, true, toolText(result))
                let response = try JSONDecoder().decode(BindContextResponse.self, from: Data(toolText(result).utf8))
                XCTAssertEqual(response.binding.contextID, fixture.contextID)
                XCTAssertTrue(response.binding.explicit)
            }
            // No explicit window_id: keep the existing schema-dependent app window injection usable.
            let listed = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                "action": .string("list_tabs"), "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(listed.isError, true, toolText(listed))
            let before = fixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id)
            let diagnostic: String
            do {
                let refused = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                    "action": .string("close_tab"), "_rawJSON": .bool(true)
                ])
                XCTAssertEqual(refused.isError, true, toolText(refused))
                diagnostic = toolText(refused)
            } catch {
                diagnostic = String(describing: error)
            }
            XCTAssertTrue(diagnostic.contains("Missing required 'tab' parameter (UUID or name) for 'close_tab' action."), diagnostic)
            XCTAssertFalse(diagnostic.contains("'context_id'"), diagnostic)
            XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id), before)
        }

        @MainActor
        func testGenuinelyRootlessBindProducesExplicitEmptyAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                route: fixture.window.mcpServer.routeResources,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            XCTAssertTrue(authority.rootCatalogSnapshot.isGenuinelyRootless)
            XCTAssertEqual(authority.lookupContext.bindingProjection, nil)
        }

        @MainActor
        func testUnboundOneShotHintsReadFilesWithoutInstallingBindingOrSelecting() async throws {
            let root = try makeTemporaryRoot()
            let file = root.appendingPathComponent("OneShotSentinel.swift")
            try "struct OneShotSentinel {}\n".write(to: file, atomically: true, encoding: .utf8)
            let fixture = try await makeFixture(rootPaths: [root.path])
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let enabled = await fixture.window.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            addTeardownBlock { @MainActor in
                _ = await fixture.window.mcpServer.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }
            let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: fixture.contextID)
            let initialSelection = try XCTUnwrap(fixture.window.workspaceManager.composeTab(for: identity)).selection

            let roots = try await connection.client.callTool(name: "get_file_tree", arguments: [
                "type": .string("roots"),
                "_windowID": .int(fixture.window.windowID),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(roots.isError, true, toolText(roots))
            let rootsReply = try JSONDecoder().decode(
                ToolResultDTOs.FileTreeDTO.self,
                from: XCTUnwrap(toolText(roots).data(using: .utf8))
            )
            XCTAssertEqual(rootsReply.rootsCount, 1)
            XCTAssertNil(rootsReply.errorCode)

            let read = try await connection.client.callTool(name: "read_file", arguments: [
                "path": .string(file.path),
                "context_id": .string(fixture.contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(read.isError, true, toolText(read))
            let readReply = try JSONDecoder().decode(
                ToolResultDTOs.ReadFileReply.self,
                from: XCTUnwrap(toolText(read).data(using: .utf8))
            )
            XCTAssertTrue(readReply.content.contains("OneShotSentinel"))
            XCTAssertNil(readReply.errorCode)

            let selected = try await connection.client.callTool(name: "get_file_tree", arguments: [
                "mode": .string("selected"),
                "context_id": .string(fixture.contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(selected.isError, true, toolText(selected))
            XCTAssertNil(fixture.window.mcpServer.boundTabID(route: fixture.window.mcpServer.routeResources, forConnection: connection.connectionID))
            XCTAssertEqual(fixture.window.workspaceManager.composeTab(for: identity)?.selection, initialSelection)
        }

        @MainActor
        func testRunScopedOneShotHintStillRequiresConnectionAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let runID = UUID()
            fixture.window.mcpServer.runRouteBindings.connectionIDToRunID[fixture.connectionID] = runID
            addTeardownBlock { @MainActor in
                fixture.window.mcpServer.runRouteBindings.connectionIDToRunID.removeValue(forKey: fixture.connectionID)
            }
            let metadata = MCPRequestMetadata(
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                windowID: fixture.window.windowID,
                tabContextHint: MCPTabContextHint(
                    tabID: fixture.contextID,
                    workspaceID: fixture.workspace.id,
                    windowID: fixture.window.windowID
                )
            )

            do {
                _ = try await fixture.window.mcpServer.requiredFileToolLookupContext(route: fixture.window.mcpServer.routeResources, from: metadata)
                XCTFail("A run-scoped hint without a connection binding must fail closed")
            } catch let failure as MCPFileToolAuthorityFailure {
                XCTAssertEqual(failure, .superseded)
            }
        }

        func testFileTreeReadinessFailureIsTypedAndRetryable() throws {
            let value = try failureValue(tool: MCPWindowToolName.getFileTree, args: ["type": .string("roots")])
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.FileTreeDTO.self))
            XCTAssertEqual(reply.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(reply.retryable, true)
            XCTAssertEqual(reply.retryAfterMilliseconds, 1000)
        }

        func testReadFileReadinessFailurePreservesRequestedPath() throws {
            let value = try failureValue(tool: MCPWindowToolName.readFile, args: ["path": .string("README.md")])
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.ReadFileReply.self))
            XCTAssertEqual(reply.displayPath, "README.md")
            XCTAssertEqual(reply.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(reply.retryable, true)
        }

        func testFileSearchReadinessFailureIsTypedAndEmpty() throws {
            let value = try failureValue(tool: MCPWindowToolName.search, args: ["pattern": .string("needle")])
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.SearchResultDTO.self))
            XCTAssertEqual(reply.totalMatches, 0)
            XCTAssertEqual(reply.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(reply.retryable, true)
        }

        func testCodeStructureReadinessFailurePrecedesProjection() throws {
            let value = try failureValue(
                tool: MCPWindowToolName.getCodeStructure,
                args: ["paths": .array([.string("Sources")])]
            )
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.CodeStructureReplyDTO.self))
            XCTAssertEqual(reply.status, .unavailable)
            XCTAssertEqual(reply.issues.map(\.code), ["workspace_authority_timeout"])
            XCTAssertEqual(reply.issues.map(\.retryable), [true])
            XCTAssertEqual(reply.files, [])
        }

        @MainActor
        func testStartExpiryDuringSourceBindingAwaitSkipsRebindWithoutWithdrawingChild() async throws {
            let childTabID = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], extraTabIDs: [childTabID])
            let server = fixture.window.mcpServer
            let metadata = metadata(for: fixture)
            try server.bindTabForConnection(route: server.routeResources, connectionID: fixture.connectionID, clientName: nil, tabID: fixture.contextID, workspaceID: fixture.workspace.id, windowID: fixture.window.windowID)
            let prior = server.connectionBindingSnapshot(route: server.routeResources, forConnection: fixture.connectionID)
            let gate = RootHydrationSuspensionGate()
            var bindingReached = false
            server.test_shouldPreserveAgentRunSourceBinding = { _, _ in bindingReached = true
                await gate.hold()
                return false
            }
            addTeardownBlock { await gate.release() }
            defer { server.test_shouldPreserveAgentRunSourceBinding = nil }
            let vm = fixture.window.agentModeViewModel
            let target = try await vm.mcpResolveOrCreateSessionTarget(tabID: childTabID, sessionID: nil, createIfNeeded: true, sessionName: nil)
            let expiry = AgentRunStartExpiry(toolName: "agent_explore", budgetSeconds: 5)
            let dispatched = expectation(description: "accepted child dispatches after expiry")
            let callerReturned = expectation(description: "binding caller returns before release")
            let caller = Task {
                defer { callerReturned.fulfill() }
                return try await AgentRunStartBudget.run(expiry: expiry) {
                    let result = try await AgentExternalMCPRunStarter.startApplyingRequestBindingPolicy(
                        target: target, message: "test", metadata: metadata,
                        bindCurrentRequestToTab: { tab, metadata, expiry in
                            try await server.bindCurrentRequestToTabIfPossible(route: server.routeResources, tabID: tab, metadata: metadata, startExpiry: expiry)
                        }, agentModeVM: vm, agentRaw: nil, modelRaw: nil, reasoningEffortRaw: nil,
                        dispatchInstruction: { _, _, _, _, _ in dispatched.fulfill()
                            return .startedRun
                        }, startExpiry: expiry
                    )
                    return Value.object(result.snapshot.asObject())
                } onExpiry: {
                    XCTAssertTrue(bindingReached, "Expiry must occur at the held binding stage")
                    XCTAssertNotNil(expiry.activatedSessionID)
                    return AgentRunMCPToolService.startExpiryValue(sessionID: expiry.activatedSessionID ?? UUID(), agentModeVM: vm)
                }
            }
            await fulfillment(of: [callerReturned], timeout: 6)
            await gate.release()
            let reply = try await caller.value
            XCTAssertEqual(reply.objectValue?["status"], .string("running"))
            await gate.release()
            await fulfillment(of: [dispatched], timeout: 3)
            XCTAssertEqual(server.connectionBindingSnapshot(route: server.routeResources, forConnection: fixture.connectionID).tabID, prior.tabID)
            XCTAssertNotNil(try vm.mcpRuntime.registration(sessionID: XCTUnwrap(target.sessionID)))
            // Nil tokens preserve the existing manage-session binding policy.
            try await server.bindCurrentRequestToTabIfPossible(route: server.routeResources, tabID: childTabID, metadata: metadata)
            XCTAssertEqual(server.connectionBindingSnapshot(route: server.routeResources, forConnection: fixture.connectionID).tabID, childTabID)
        }

        private func failureValue(tool: String, args: [String: Value]) throws -> Value {
            try MCPFileToolProvider.authorityFailureValue(
                toolName: tool,
                args: args,
                failure: .timedOut
            )
        }

        @MainActor
        private func makeFixture(rootPaths: [String], extraTabIDs: [UUID] = []) async throws -> Fixture {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
            let window = WindowState()
            await window.workspaceManager.awaitInitialized()
            let contextID = UUID()
            let workspace = WorkspaceModel(
                name: "Authority",
                repoPaths: rootPaths,
                composeTabs: [ComposeTabState(id: contextID, name: "Context")] + extraTabIDs.map { ComposeTabState(id: $0, name: "Extra") },
                activeComposeTabID: contextID
            )
            window.workspaceManager.workspaces = [workspace]
            let result = await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "bind-context-file-authority-test"
            )
            XCTAssertTrue(result.didSwitch)
            return Fixture(
                window: window,
                workspace: workspace,
                contextID: contextID,
                connectionID: UUID()
            )
        }

        private func makeTemporaryRoot() throws -> URL {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("repoprompt-bind-authority-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            return root
        }

        @MainActor
        private func metadata(for fixture: Fixture) -> MCPRequestMetadata {
            MCPRequestMetadata(
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                windowID: fixture.window.windowID
            )
        }

        private func toolText(_ result: (content: [MCP.Tool.Content], isError: Bool?)) -> String {
            result.content.compactMap { content -> String? in
                if case let .text(text, _, _) = content { return text }
                return nil
            }.joined(separator: "\n")
        }

        private func makeProductionMCPConnection() async throws -> ProductionMCPConnection {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            defer {
                for descriptor in descriptors where descriptor >= 0 {
                    Darwin.close(descriptor)
                }
            }

            let connectionID = UUID()
            let sessionToken = "bind-file-authority-\(UUID().uuidString)"
            let clientName = "BindContextFileAuthorityTests"
            let networkManager = ServerNetworkManager.shared
            let wasNetworkManagerRunning = await networkManager.isRunning()
            let connectionManager = try BootstrapSocketConnectionManager(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: Int(getpid()),
                observedKernelPeerPID: Int(getpid()),
                clientName: clientName,
                purpose: .unknown,
                codeMapsDisabled: true,
                connectedFD: descriptors[0],
                parentManager: networkManager
            )
            descriptors[0] = -1
            let clientTransport = try UnixSocketMCPTransport(
                connectedFD: descriptors[1],
                connectionID: connectionID,
                correlationConnectionID: sessionToken
            )
            descriptors[1] = -1
            await networkManager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connectionID,
                connection: connectionManager,
                pendingClientID: clientName
            )
            _ = await networkManager.debugInstallConnectionLimiterForTesting(connectionID: connectionID)

            do {
                try await connectionManager.start { $0.name == clientName }
                let client = Client(name: clientName, version: "1.0")
                _ = try await client.connect(transport: clientTransport)
                return ProductionMCPConnection(
                    client: client,
                    connectionID: connectionID,
                    connectionManager: connectionManager,
                    wasNetworkManagerRunning: wasNetworkManagerRunning
                )
            } catch {
                await clientTransport.disconnect()
                await connectionManager.stop()
                await networkManager.debugRemoveConnection(connectionID)
                if !wasNetworkManagerRunning {
                    await networkManager.stop()
                }
                throw error
            }
        }
    }

    private struct Fixture {
        let window: WindowState
        let workspace: WorkspaceModel
        let contextID: UUID
        let connectionID: UUID
    }

    private enum AffinityFailure: Error {
        case injected
    }

    private actor RootHydrationSuspensionGate {
        private var held = false
        private var released = false
        private var heldWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            held = true
            let waiters = heldWaiters
            heldWaiters.removeAll()
            waiters.forEach { $0.resume() }
            guard !released else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func waitUntilHeld() async {
            guard !held else { return }
            await withCheckedContinuation { heldWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private struct ProductionMCPConnection {
        let client: Client
        let connectionID: UUID
        let connectionManager: BootstrapSocketConnectionManager
        let wasNetworkManagerRunning: Bool

        func cleanup() async {
            let networkManager = ServerNetworkManager.shared
            await client.disconnect()
            await connectionManager.stop()
            await networkManager.debugRemoveConnection(connectionID)
            if !wasNetworkManagerRunning {
                await networkManager.stop()
            }
        }
    }
#endif
