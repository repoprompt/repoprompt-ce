import Observation
import os
@testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentContextExportRenderSnapshotTests: XCTestCase {
    func testRenderSnapshotReusesOneBindingResolutionAcrossIdentityAndReadinessDerivations() {
        let promptManager = makePromptManager()
        let viewModel = makeAgentModeViewModel()
        let sessionID = UUID()
        let tabID = UUID()
        let session = AgentModeViewModel.TabSession(tabID: tabID)
        viewModel.test_installLiveSession(session)
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session))
        viewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        var bindingResolutionCount = 0
        let context = AgentContextExportViewContext(
            promptManager: promptManager,
            selectionCoordinator: nil,
            currentTabID: tabID,
            activeAgentSessionID: sessionID,
            worktreeBindingsProvider: { requestedSessionID, requestedTabID in
                bindingResolutionCount += 1
                XCTAssertEqual(requestedSessionID, sessionID)
                XCTAssertEqual(requestedTabID, tabID)
                return viewModel.worktreeBindings(
                    forAgentSessionID: requestedSessionID,
                    tabID: requestedTabID
                )
            }
        )

        let snapshot = context.makeRenderSnapshot()
        let coordinator = AgentSelectedFilesModelCoordinator()

        for _ in 0 ..< 10 {
            _ = snapshot.modelRequestIdentity
            _ = coordinator.loadedFileCodemapCountSummary(for: snapshot.modelRequestIdentity)
            _ = AgentSelectedFilesModelCoordinator.unresolvedFileCodemapCountReadiness(
                for: snapshot.modelRequestIdentity,
                summary: AgentContextFileCodemapCountSummary.intent(from: snapshot.selectionSummary)
            )
        }

        XCTAssertEqual(bindingResolutionCount, 1)
        XCTAssertEqual(viewModel.test_persistentBindingResolutionBuildCount, 1)
    }

    func testSameTurnBindingConflictIsVisibleToNextAuthoritativeResolution() {
        let viewModel = makeAgentModeViewModel()
        let sessionID = UUID()
        let firstTabID = UUID()
        let secondTabID = UUID()
        let firstSession = AgentModeViewModel.TabSession(tabID: firstTabID)
        let secondSession = AgentModeViewModel.TabSession(tabID: secondTabID)

        viewModel.test_installLiveSession(firstSession)
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: firstSession))
        viewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        XCTAssertEqual(viewModel.test_bindingResolution(sessionID: sessionID), .unique(tabID: firstTabID))

        viewModel.test_installLiveSession(secondSession)
        XCTAssertEqual(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: secondSession), .conflictingWriter)
        XCTAssertNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: secondSession))
        XCTAssertNil(secondSession.persistentSessionBindingIdentity)
        // The read-side conflict test deliberately reconstructs legacy corruption.
        secondSession.testInstallPersistentSessionBinding(sessionID: sessionID)

        let expectedConflicts = [firstTabID, secondTabID].sorted { $0.uuidString < $1.uuidString }
        XCTAssertEqual(
            viewModel.test_bindingResolution(sessionID: sessionID),
            .ambiguous(tabIDs: expectedConflicts)
        )
        XCTAssertEqual(viewModel.test_persistentBindingResolutionBuildCount, 2)
    }

    func testCountObserversAttachedBeforeFirstDisplayReceiveResolvedIdentity() async throws {
        let context = AgentContextExportViewContext(
            promptManager: makePromptManager(), selectionCoordinator: nil, currentTabID: UUID(),
            activeAgentSessionID: nil, worktreeBindingsProvider: nil
        )
        let request = context.makeModelRequest(flushPendingUI: false)
        let coordinator = AgentSelectedFilesModelCoordinator { request in
            AgentContextExportModel(
                source: request.source, lookupContext: .visibleWorkspace, rows: [], totalSelectedDisplayTokens: 0,
                missingPaths: [], invalidPaths: [], codemapPresentation: .empty
            )
        }
        let displayed = OSAllocatedUnfairLock(initialState: false)
        let loaded = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = coordinator.displayedFileCodemapCountReadiness(for: request.identity)
        } onChange: {
            displayed.withLock { $0 = true }
        }
        withObservationTracking {
            _ = coordinator.loadedFileCodemapCountSummary(for: request.identity)
        } onChange: {
            loaded.withLock { $0 = true }
        }
        coordinator.refreshIfNeeded(request)
        try await AsyncTestWait.waitUntil("selected file counts") { coordinator.completedModelMatches(request.identity) }
        XCTAssertTrue(displayed.withLock { $0 })
        XCTAssertTrue(loaded.withLock { $0 })
        XCTAssertNotNil(coordinator.displayedFileCodemapCountReadiness(for: request.identity))
        XCTAssertNotNil(coordinator.loadedFileCodemapCountSummary(for: request.identity))
    }

    func testRetainedFileActionsRejectReplacedSessionsButAllowSelectionChanges() async throws {
        let manager = makePromptManager()
        let tab = UUID()
        func request(_ session: UUID) -> AgentSelectedFilesModelRequest {
            AgentContextExportViewContext(
                promptManager: manager, selectionCoordinator: nil, currentTabID: tab,
                activeAgentSessionID: session, worktreeBindingsProvider: nil
            ).makeModelRequest(flushPendingUI: false)
        }
        let original = request(UUID())
        let replacement = request(UUID())
        let route = original.identity.mutationRoute
        let coordinator = AgentSelectedFilesModelCoordinator { request in
            AgentContextExportModel(
                source: request.source, lookupContext: .visibleWorkspace, rows: [], totalSelectedDisplayTokens: 0,
                missingPaths: [], invalidPaths: [], codemapPresentation: .empty
            )
        }
        coordinator.refreshIfNeeded(original)
        try await AsyncTestWait.waitUntil("original model") { coordinator.completedModelMatches(original.identity) }
        let updated = AgentSelectedFilesModelIdentity(
            exportContextIdentity: AgentContextExportIdentity(
                tabID: route.tabID,
                selection: StoredSelection(selectedPaths: ["/new.swift"]),
                activeAgentSessionID: route.sessionID,
                worktreeBindingFingerprint: route.worktree
            ),
            filePathDisplay: original.filePathDisplay,
            codeMapUsage: original.codeMapUsage
        )
        XCTAssertNotEqual(updated, original.identity)
        XCTAssertNotNil(coordinator.displayedModel(for: updated.mutationRoute))
        coordinator.refreshIfNeeded(replacement)
        try await AsyncTestWait.waitUntil("replacement model") { coordinator.completedModelMatches(replacement.identity) }
        XCTAssertNil(coordinator.displayedModel(for: route))
        XCTAssertNotNil(coordinator.displayedModel(for: replacement.identity.mutationRoute))
    }

    private func makePromptManager() -> PromptViewModel {
        let fileManager = WorkspaceFilesViewModel()
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        return PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -990,
            settingsManager: WindowSettingsManager(windowID: -990)
        )
    }

    private func makeAgentModeViewModel() -> AgentModeViewModel {
        AgentModeViewModel(
            testWindowID: -990,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Binding-resolution tests must not start a Codex session")
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
    }
}
