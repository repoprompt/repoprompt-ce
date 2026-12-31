import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptSettingsCore
import XCTest

final class ClaudeNativeEffortResolutionTests: XCTestCase {
    private actor FixedModelResolver: ClaudeCodeLaunchEnvironmentResolving {
        func resolve(
            variant _: ClaudeCodeRuntimeVariant,
            requestedModel _: String?
        ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            ClaudeCompatiblePluginLaunchEnvironment(
                effectiveModel: "claude-opus-5-5",
                environmentOverrides: [:],
                backendID: nil
            )
        }
    }

    private actor EffortRequests {
        var levels: [String] = []
        func record(_ level: String?) {
            if let level {
                levels.append(level)
            }
        }
    }

    @MainActor
    private func withClaudeDefaults(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let keys = ["claudeCodeEffortLevel", "claudeCodeEffortLevelsByModelSlug"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.removeObject(forKey: keys[1])
        ClaudeAgentToolPreferences.setEffortLevel(.high)
        try body()
    }

    @MainActor
    private func effortViewModel(windowID: Int = 1) -> AgentModeViewModel {
        AgentModeViewModel(
            testWindowID: windowID,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Effort selection tests must not start Codex")
            },
            claudeControllerFactory: { _, _, _, _ in
                preconditionFailure("Effort selection tests must not start Claude")
            },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "effort selection test") },
            mcpServerEnabler: { false }
        )
    }

    @MainActor
    private func activeEffortSession(in viewModel: AgentModeViewModel) -> AgentTabSession {
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedModelRaw = "claude-opus-5-5"
        viewModel.updateBindingsFromSession(session)
        return session
    }

    @MainActor
    func testAntigravitySecurePermissionNotificationRefreshesBothWindows() async throws {
        let first = effortViewModel()
        let second = effortViewModel(windowID: 2)
        first.test_setupObservers()
        second.test_setupObservers()
        let firstPreferences = first.providerBindingService.preferences
        let secondPreferences = second.providerBindingService.preferences
        let secureStore = try XCTUnwrap(firstPreferences.securePermissions)
        XCTAssertTrue(secondPreferences.securePermissions === secureStore)
        let firstRevision = firstPreferences.revision(for: .antigravity)
        let secondRevision = secondPreferences.revision(for: .antigravity)

        NotificationCenter.default.post(
            name: .agentPermissionSecureStoreDidChange, object: secureStore,
            userInfo: [AgentPermissionSecureStoreNotificationKey.domain: AgentPermissionSecureDomain.antigravity.rawValue]
        )
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertEqual(firstPreferences.revision(for: .antigravity), firstRevision + 1)
        XCTAssertEqual(secondPreferences.revision(for: .antigravity), secondRevision + 1)
    }

    @MainActor
    func testClaudeEffortChangeKeepsOtherWindowSessionAndControlsUnchanged() {
        withClaudeDefaults {
            let first = effortViewModel()
            let second = effortViewModel(windowID: 2)
            let firstSession = activeEffortSession(in: first)
            let secondSession = activeEffortSession(in: second)
            defer {
                firstSession.saveDebounceTask?.cancel()
                secondSession.saveDebounceTask?.cancel()
            }
            XCTAssertEqual(second.claudeCoordinator.currentClaudeEffortLevel(for: secondSession), .high)
            let settings = AgentProviderPermissionsSettingsViewModel(
                bindingService: second.providerBindingService,
                claudeEffortLevelProvider: { second.claudeCoordinator.currentClaudeEffortLevel(for: secondSession) }
            )
            XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, .high)

            first.setClaudeEffortLevel(.low)
            second.updatePermissionBindingState(from: secondSession, syncUI: false)

            XCTAssertEqual(firstSession.persistedReasoningEffortRaw, "low")
            XCTAssertEqual(secondSession.persistedReasoningEffortRaw, "high")
            XCTAssertEqual(first.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)
            XCTAssertEqual(second.activeProviderControlsBinding?.claudeTools?.effortLevel, .high)
            XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, .high)
            XCTAssertEqual(second.claudeCoordinator.currentClaudeEffortLevel(for: secondSession), .high)
            XCTAssertEqual(ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: "claude-opus-5-5", agentKind: .claudeCode
            ), .low)
        }
    }

    @MainActor
    func testNewClaudeSessionUsesLastUsedDefaultWithoutChangingExistingSession() {
        withClaudeDefaults {
            let first = effortViewModel()
            let second = effortViewModel(windowID: 2)
            let existing = activeEffortSession(in: first)
            let edited = activeEffortSession(in: second)
            defer {
                existing.saveDebounceTask?.cancel()
                edited.saveDebounceTask?.cancel()
            }
            second.setClaudeEffortLevel(.low)

            let newSession = first.session(for: UUID())
            defer { newSession.saveDebounceTask?.cancel() }
            XCTAssertEqual(first.claudeCoordinator.currentClaudeEffortLevel(for: newSession), .low)
            XCTAssertEqual(first.claudeCoordinator.currentClaudeEffortLevel(for: existing), .high)
        }
    }

    @MainActor
    func testNewClaudeSessionPreservesExplicitEncodedEffortOverLastUsedDefault() {
        withClaudeDefaults {
            let viewModel = effortViewModel()
            viewModel.selectedAgent = .claudeCode
            viewModel.selectModel(rawModel: "claude-opus-5-5:low")
            let session = viewModel.session(for: UUID())
            defer { session.saveDebounceTask?.cancel() }

            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .low)
            XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
            XCTAssertEqual(ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: session.selectedModelRaw, agentKind: .claudeCode
            ), .high)
        }
    }

    @MainActor
    func testRestoredClaudeEffortSurvivesChangedDefaultsAndEncodedModel() throws {
        try withClaudeDefaults {
            let persisted = AgentSession(
                name: "Saved effort", agentKind: AgentProviderKind.claudeCode.rawValue,
                agentModel: "claude-opus-5-5:high", agentReasoningEffort: "low"
            )
            let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(persisted))
            let viewModel = effortViewModel()
            let session = activeEffortSession(in: viewModel)
            defer { session.saveDebounceTask?.cancel() }
            session.selectedModelRaw = try XCTUnwrap(decoded.agentModel)
            viewModel.restoreClaudeEffort(from: decoded, to: session)
            viewModel.updatePermissionBindingState(from: session, syncUI: false)

            XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .low)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)
        }
    }

    @MainActor
    func testLegacyClaudeSessionAdoptsDefaultOnceAndPersistsIt() throws {
        try withClaudeDefaults {
            let legacy = AgentSession(name: "Legacy effort", agentKind: AgentProviderKind.claudeCode.rawValue)
            let viewModel = effortViewModel()
            let session = activeEffortSession(in: viewModel)
            defer { session.saveDebounceTask?.cancel() }
            viewModel.restoreClaudeEffort(from: legacy, to: session)
            XCTAssertEqual(session.persistedReasoningEffortRaw, "high")

            ClaudeAgentToolPreferences.setEffortLevel(.low, forModelRaw: session.selectedModelRaw, agentKind: .claudeCode)
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .high)
            let saved = AgentSession(name: "Adopted effort", agentReasoningEffort: session.persistedReasoningEffortRaw)
            let restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(saved))
            viewModel.restoreClaudeEffort(from: restored, to: session)
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .high)
        }
    }

    @MainActor
    func testClaudePickerOverridesEncodedEffortInBothControlsAndExecutionResolver() {
        withClaudeDefaults {
            let viewModel = effortViewModel()
            let session = activeEffortSession(in: viewModel)
            defer { session.saveDebounceTask?.cancel() }
            viewModel.selectModel(rawModel: "claude-opus-5-5:high")
            viewModel.setClaudeEffortLevel(.low)
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .low)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)

            viewModel.selectModel(rawModel: "claude-opus-5-5:high")
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .high)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .high)
        }
    }

    @MainActor
    func testNativeConfigurationUsesSessionEffortRatherThanSharedOrEncodedEffort() async {
        let requests = EffortRequests()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: FixedModelResolver()
        )
        await controller.test_installConfigurationTransport(controlRequest: { request in
            await requests.record((request["settings"] as? [String: Any])?["effortLevel"] as? String)
            return [:]
        }, write: { _ in })
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil },
            claudeControllerFactory: { _, _, _, _ in controller }
        )
        let session = AgentTabSession(tabID: UUID())
        session.selectedModelRaw = "claude-opus-5-5:high"
        session.selectedClaudeEffortRaw = "low"
        session.claudeController = controller

        await coordinator.applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: "test.session-effort")
        let levels = await requests.levels
        XCTAssertEqual(levels, ["low"])
    }

    func testTurnScopedEffortOverridesEncodedModelEffortInFlagSettings() async throws {
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: FixedModelResolver()
        )

        let overridden = try await controller.test_resolveApplyFlagSettingsRequest(
            model: "claude-opus-5-5:high",
            effortLevel: .low
        )
        XCTAssertEqual((overridden?["settings"] as? [String: Any])?["effortLevel"] as? String, "low")

        let baseline = try await controller.test_resolveApplyFlagSettingsRequest(
            model: "claude-opus-5-5:high",
            effortLevel: nil
        )
        XCTAssertEqual((baseline?["settings"] as? [String: Any])?["effortLevel"] as? String, "high")
    }

    @MainActor
    func testMCPExplicitClaudeEffortPinWinsOverStoredPreference() {
        let extracted = AgentExternalMCPRunStarter.extractReasoningEffort(from: "claude-opus-5-5:low")
        XCTAssertEqual(extracted.model, "claude-opus-5-5:low")
        XCTAssertEqual(extracted.effort, "low")
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: extracted.effort,
            isMCPOriginated: true,
            stored: .high
        ), .low)
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: extracted.effort,
            isMCPOriginated: false,
            stored: .high
        ), .low)
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5",
            agentKind: .claudeCode,
            pinnedEffortRaw: nil,
            isMCPOriginated: true,
            stored: .high
        ), .high)
        XCTAssertEqual(ClaudeAgentModeCoordinator.validatedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: "low",
            isMCPOriginated: true
        ), .low)
        XCTAssertNil(ClaudeAgentModeCoordinator.validatedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5",
            agentKind: .claudeCode,
            pinnedEffortRaw: "low",
            isMCPOriginated: false
        ))
    }

    @MainActor
    func testEncodedManualEffortIsBaselineButValidMCPPinStillWins() {
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: "high",
            isMCPOriginated: false,
            stored: .high
        ), .low)
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: "high",
            isMCPOriginated: true,
            stored: .medium
        ), .high)
    }

    @MainActor
    func testColdClaudeControlsDoNotSaveBeforeHydrationAndAdoptionPreservesContent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rpce-claude-cold-effort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        defer {
            WindowStatesManager.shared.unregisterWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let workspace = window.workspaceManager.createWorkspace(
            name: "Cold Claude effort", repoPaths: [root.path], ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "coldClaudeEffortTests")
        let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        let tabID = try XCTUnwrap(activeWorkspace.activeComposeTabID)
        let viewModel = window.agentModeViewModel
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5"
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer {
            viewModel.test_setCurrentTabIDOverride(nil)
            session.saveDebounceTask?.cancel()
        }
        session.saveDebounceTask?.cancel()
        session.hasLoadedPersistedState = false
        session.selectedClaudeEffortRaw = nil
        session.isDirty = false
        XCTAssertFalse(session.permitsBoundOperationAndSave, "An existing cold conversation has no restoration proof yet")
        var saves: [AgentSession] = []
        viewModel.test_setAgentSessionSaver { saved, _, _ in
            saves.append(saved)
            return root.appendingPathComponent("session.json")
        }
        let settings = AgentProviderPermissionsSettingsViewModel(
            bindingService: viewModel.providerBindingService,
            claudeEffortLevelProvider: { viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session) }
        )
        let expected = viewModel.providerBindingService.claudeEffortLevel(
            forModelRaw: session.selectedModelRaw, agentKind: session.selectedAgent
        )
        XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, expected)
        await viewModel.persistenceRuntime.flushSave(for: tabID)
        XCTAssertTrue(saves.isEmpty, "Projecting cold controls must not persist an incomplete existing conversation")
        XCTAssertNil(session.selectedClaudeEffortRaw, "Default adoption waits for authoritative hydration")

        // Commit the authoritative payload before restoring the legacy effort, as hydration does.
        session.setItemsSilently([.user("Existing conversation")], reason: .persistedSessionHydration)
        session.providerSessionID = "existing-provider-session"
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "Only the applied conversation payload may permit the legacy-effort migration save."
        )
        viewModel.restoreClaudeEffort(from: AgentSession(id: sessionID, name: "Legacy conversation"), to: session)
        await viewModel.persistenceRuntime.flushSave(for: tabID)
        XCTAssertEqual(saves.count, 1)
        let saved = try XCTUnwrap(saves.last)
        XCTAssertEqual(saved.id, sessionID)
        XCTAssertEqual(saved.agentReasoningEffort, expected.rawValue)
        XCTAssertEqual(saved.providerSessionID, "existing-provider-session")
        XCTAssertEqual(saved.toLiveItems().map(\.text), ["Existing conversation"])
    }

    @MainActor
    func testMCPConfigurationPreservesClaudePinAndClearsItForUnpinnedModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rpce-claude-effort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        defer {
            WindowStatesManager.shared.unregisterWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        await window.workspaceManager.awaitInitialized()
        let workspace = window.workspaceManager.createWorkspace(
            name: "Claude MCP effort pin",
            repoPaths: [root.path],
            ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "claudeEffortPinTests")
        let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        let tabID = try XCTUnwrap(activeWorkspace.activeComposeTabID)
        let workspaceIndex = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == activeWorkspace.id })
        window.workspaceManager.workspaces[workspaceIndex].customStoragePath = root.appendingPathComponent("sessions", isDirectory: true)
        let sessionID = UUID()
        let persisted = AgentSession(
            id: sessionID, workspaceID: activeWorkspace.id, composeTabID: tabID,
            name: "Claude effort pin", agentKind: AgentProviderKind.claudeCode.rawValue,
            agentModel: "claude-opus-5-5", isMCPOriginated: true
        )
        let savedFile = try await AgentSessionDataService.shared.saveAgentSession(
            persisted, for: window.workspaceManager.workspaces[workspaceIndex]
        )
        let viewModel = window.agentModeViewModel
        let pending = viewModel.session(for: tabID)
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: pending, updateWorkspaceMetadata: true
        ))
        pending.hasLoadedPersistedState = false
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "MCP configuration requires the existing conversation to be restored."
        )
        XCTAssertTrue(session.isMCPOriginated)
        viewModel.test_setCurrentTabIDOverride(UUID())
        defer {
            viewModel.test_setCurrentTabIDOverride(nil)
            for session in viewModel.sessions.values {
                session.saveDebounceTask?.cancel()
            }
        }
        viewModel.test_setAgentSessionSaver { saved, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(
                saved, for: workspace, preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: count
            )
        }

        try await viewModel.mcpConfigureSession(
            tabID: tabID,
            agentRaw: AgentProviderKind.claudeCode.rawValue,
            modelRaw: "claude-opus-5-5",
            reasoningEffortRaw: "low"
        )
        XCTAssertEqual(session.selectedReasoningEffortRaw, "low")
        XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
        session.isDirty = true
        await viewModel.persistenceRuntime.flushSave(for: tabID)
        let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: savedFile))
        XCTAssertEqual(saved.agentReasoningEffort, "low")
        XCTAssertEqual(viewModel.ownerValidatedSessionIndex[sessionID]?.agentReasoningEffortRaw, "low")

        viewModel.test_removeSession(tabID: tabID)
        let restored = viewModel.session(for: tabID)
        XCTAssertEqual(restored.persistedReasoningEffortRaw, "low")
        let hydrated = await viewModel.ensureSessionReady(tabID: tabID)
        XCTAssertTrue(hydrated === restored)
        _ = try XCTUnwrap(
            restored.permitsBoundOperationAndSave ? restored.currentRestorationBindingToken : nil,
            "Reconfiguring the reopened conversation requires its saved payload."
        )
        viewModel.restoreClaudeEffort(from: saved, to: restored)
        XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: restored), .low)

        try await viewModel.mcpConfigureSession(
            tabID: tabID,
            agentRaw: AgentProviderKind.claudeCode.rawValue,
            modelRaw: "claude-opus-5-5",
            reasoningEffortRaw: nil
        )
        XCTAssertNil(restored.selectedReasoningEffortRaw)
    }
}

final class ClaudeNativeAutoFallbackTests: XCTestCase {
    private actor ApplicationGate {
        private let fence = TestReleaseFence(name: "native Auto application error")
        func waitUntilEntered() async throws {
            guard await fence.waitUntilEntered(timeout: 3) else { fence.release()
                throw CancellationError()
            }
        }

        func pause() async {
            await fence.enterAndWait()
        }

        nonisolated func resume() {
            fence.release()
        }
    }

    private final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [Data] = []
        func append(_ line: Data) {
            lock.lock()
            defer { lock.unlock() }
            lines.append(line)
        }

        func line(at index: Int) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return lines.indices.contains(index) ? lines[index] : nil
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return lines.count
        }
    }

    private actor PassthroughResolver: ClaudeCodeLaunchEnvironmentResolving {
        func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            .init(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
        }
    }

    private func controller() -> ClaudeNativeProcessSessionController {
        .init(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: PassthroughResolver()
        )
    }

    @MainActor
    private func fixture(_ controller: ClaudeNativeProcessSessionController) throws -> (ClaudeAgentModeCoordinator, AgentTabSession, ClaudeNativeSessionIntent) {
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil },
            claudeControllerFactory: { _, _, _, _ in controller }, autoEffortConfigurationProvider: { .init(enabled: true, selectedBackendRawValue: nil, revision: 0) }
        )
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5:high"
        session.hasLoadedPersistedState = true
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        addTeardownBlock { @MainActor in scope.replaceSessions([:]) }
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The restored conversation must be ready before exercising native Auto fallback."
        )
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "test.native-auto-fallback")
        return (coordinator, session, .runAttempt(ownership: ownership, runID: runID))
    }

    @MainActor
    func testStaleAutoErrorCannotOverwriteNewerIdenticalOrABASelection() async throws {
        for afterClassification in [false, true] {
            for newerModels in [["claude-opus-5-5:high"], ["claude-sonnet-4-6:high", "claude-opus-5-5:high"]] {
                let controller = controller()
                let gate = ApplicationGate()
                let controls = Writes()
                let writes = Writes()
                await controller.test_installConfigurationTransport(controlRequest: { request in
                    controls.append(Data())
                    if (request["settings"] as? [String: Any])?["effortLevel"] as? String == "low" {
                        if !afterClassification { await gate.pause() }
                        throw NativeAgentRuntimeControllerError.invalidControlResponse("Auto rejected")
                    }
                    return [:]
                }, write: { writes.append($0) })
                if afterClassification { await controller.test_setBeforeApplicationErrorReturn { await gate.pause() } }
                let (coordinator, session, intent) = try fixture(controller)
                let send = Task {
                    await coordinator.test_sendClaudeNativeMessage(
                        session: session, text: "older ordinary turn", attachments: [], intent: intent,
                        allowsCatalogRouteControllerRecovery: false,
                        autoEffortSelection: .init(
                            provider: .claudeCode,
                            selectedModelRaw: session.selectedModelRaw,
                            manualEffortRaw: "high",
                            effortRaw: "low", backendID: .jev, autoEffortRevision: 0
                        )
                    )
                }
                defer { send.cancel()
                    gate.resume()
                }
                try await gate.waitUntilEntered()
                for model in newerModels {
                    try await controller.applyModelAndEffort(model: model, effortLevel: .high)
                }
                gate.resume()
                let outcome = await send.value
                guard case .failed = outcome else { XCTFail("Stale Auto failure must refuse the older prompt: \(outcome)")
                    continue
                }
                XCTAssertEqual(controls.count, 1 + newerModels.count, "A stale failure cannot issue manual fallback settings")
                XCTAssertEqual(writes.count, 0, "The older prompt must not dispatch")
                XCTAssertEqual(session.providerSessionID, "application-proof-session")
                XCTAssertTrue(session.claudeController === controller)
            }
        }
    }

    @MainActor
    func testCurrentAutoFailureRestoresManualEffortAndDelivers() async throws {
        let controller = controller()
        let controls = Writes()
        let writes = Writes()
        await controller.test_installConfigurationTransport(controlRequest: { request in
            try controls.append(JSONSerialization.data(withJSONObject: request))
            if (request["settings"] as? [String: Any])?["effortLevel"] as? String == "low" {
                throw NativeAgentRuntimeControllerError.invalidControlResponse("Auto rejected")
            }
            return [:]
        }, write: { writes.append($0) })
        let (coordinator, session, intent) = try fixture(controller)
        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "current ordinary turn", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false,
            autoEffortSelection: .init(
                provider: .claudeCode,
                selectedModelRaw: session.selectedModelRaw,
                manualEffortRaw: "high",
                effortRaw: "low", backendID: .jev, autoEffortRevision: 0
            )
        )
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(controls.count, 2)
        XCTAssertEqual(writes.count, 1)
        let restoredRequest = try XCTUnwrap(controls.line(at: 1))
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: restoredRequest) as? [String: Any])
        let settings = try XCTUnwrap(request["settings"] as? [String: Any])
        XCTAssertEqual(settings["model"] as? String, session.selectedModelRaw)
        XCTAssertEqual(settings["effortLevel"] as? String, "high")
    }

    @MainActor
    func testSupersededPickerFailureKeepsNewerAutoEffortRestoration() async throws {
        let controller = controller()
        let pickerGate = ApplicationGate()
        let controls = Writes()
        let applied = Writes()
        let writes = Writes()
        await controller.test_installConfigurationTransport(controlRequest: { request in
            let data = try JSONSerialization.data(withJSONObject: request)
            controls.append(data)
            if controls.count == 1 {
                await pickerGate.pause()
                throw NativeAgentRuntimeControllerError.invalidControlResponse("Picker rejected")
            }
            applied.append(data)
            return [:]
        }, write: { writes.append($0) })
        let (coordinator, session, intent) = try fixture(controller)
        let ensured = await coordinator.test_ensureClaudeNativeSession(session: session, intent: intent)
        XCTAssertEqual(ensured, .ready)
        let picker = Task { await coordinator.applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: "test.picker") }
        defer { picker.cancel()
            pickerGate.resume()
        }
        try await pickerGate.waitUntilEntered()
        let auto = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "Auto turn", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false,
            autoEffortSelection: .init(
                provider: .claudeCode, selectedModelRaw: session.selectedModelRaw,
                manualEffortRaw: "high", effortRaw: "low", backendID: .jev, autoEffortRevision: 0
            )
        )
        XCTAssertEqual(auto, .sent)
        // Complete through the real decoder, not a fake interruption or queue reset.
        await controller.test_handleConfigurationStdoutChunk(Data(
            #"{"type":"result","subtype":"success","session_id":"auto-fallback-session","result":"done","is_error":false}"#.utf8
        ) + Data([10]))
        let inFlight = await controller.hasTurnInFlight
        XCTAssertFalse(inFlight)
        pickerGate.resume()
        await picker.value
        let manual = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "Manual turn", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        XCTAssertEqual(manual, .sent)
        XCTAssertEqual(controls.count, 3, "A stale picker failure must preserve the Auto restoration marker")
        XCTAssertEqual(writes.count, 2)
        try assertLastAppliedEffort(applied, equals: "high")
    }

    @MainActor
    func testSupersededLandedAutoWriteRestoresAfterNewerPickerFails() async throws {
        let controller = controller()
        let autoGate = ApplicationGate()
        let pickerGate = ApplicationGate()
        let controls = Writes()
        let applied = Writes()
        let writes = Writes()
        await controller.test_installConfigurationTransport(controlRequest: { request in
            let data = try JSONSerialization.data(withJSONObject: request)
            controls.append(data)
            if (request["settings"] as? [String: Any])?["effortLevel"] as? String == "low" {
                await autoGate.pause()
            } else if controls.count == 2 {
                await pickerGate.pause()
                throw NativeAgentRuntimeControllerError.invalidControlResponse("Newer picker rejected")
            }
            applied.append(data)
            return [:]
        }, write: { writes.append($0) })
        let (coordinator, session, intent) = try fixture(controller)
        let auto = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "Superseded Auto turn", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false,
                autoEffortSelection: .init(
                    provider: .claudeCode, selectedModelRaw: session.selectedModelRaw,
                    manualEffortRaw: "high", effortRaw: "low", backendID: .jev, autoEffortRevision: 0
                )
            )
        }
        defer { auto.cancel()
            autoGate.resume()
            pickerGate.resume()
        }
        try await autoGate.waitUntilEntered()
        let picker = Task { await coordinator.applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: "test.newer-picker") }
        defer { picker.cancel() }
        try await pickerGate.waitUntilEntered()
        autoGate.resume()
        let outcome = await auto.value
        guard case .failed = outcome else { return XCTFail("Superseded Auto must not send: \(outcome)") }
        XCTAssertEqual(writes.count, 0)
        pickerGate.resume()
        await picker.value
        let manual = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "Manual turn", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        XCTAssertEqual(manual, .sent)
        XCTAssertEqual(controls.count, 3, "A landed but superseded Auto write still needs manual restoration")
        XCTAssertEqual(writes.count, 1)
        try assertLastAppliedEffort(applied, equals: "high")
    }

    @MainActor
    func testSupersededLandedAutoWriteRestoresAfterSuccessfulNewerPicker() async throws {
        let controller = controller()
        let autoGate = ApplicationGate()
        let controls = Writes()
        let applied = Writes()
        let writes = Writes()
        await controller.test_installConfigurationTransport(controlRequest: { request in
            let data = try JSONSerialization.data(withJSONObject: request)
            controls.append(data)
            if (request["settings"] as? [String: Any])?["effortLevel"] as? String == "low" {
                await autoGate.pause()
            }
            applied.append(data)
            return [:]
        }, write: { writes.append($0) })
        let (coordinator, session, intent) = try fixture(controller)
        let auto = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "Superseded Auto turn", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false,
                autoEffortSelection: .init(
                    provider: .claudeCode, selectedModelRaw: session.selectedModelRaw,
                    manualEffortRaw: "high", effortRaw: "low", backendID: .jev, autoEffortRevision: 0
                )
            )
        }
        defer { auto.cancel()
            autoGate.resume()
        }
        try await autoGate.waitUntilEntered()
        await coordinator.applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: "test.newer-picker")
        try assertLastAppliedEffort(applied, equals: "high")
        autoGate.resume()
        let outcome = await auto.value
        guard case .failed = outcome else { return XCTFail("Superseded Auto must not send: \(outcome)") }
        XCTAssertEqual(writes.count, 0)
        try assertLastAppliedEffort(applied, equals: "low")
        let manual = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "Manual turn", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        XCTAssertEqual(manual, .sent)
        XCTAssertEqual(controls.count, 3, "A landed but superseded Auto write still needs manual restoration")
        XCTAssertEqual(writes.count, 1)
        try assertLastAppliedEffort(applied, equals: "high")
    }

    private func assertLastAppliedEffort(_ applied: Writes, equals expected: String) throws {
        let data = try XCTUnwrap(applied.line(at: applied.count - 1))
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let settings = try XCTUnwrap(request["settings"] as? [String: Any])
        XCTAssertEqual(settings["effortLevel"] as? String, expected)
    }

    func testFailureTokenCannotBeReusedAfterFallbackOrTransportReplacement() async throws {
        for replaceTransport in [false, true] {
            let controller = controller()
            let controls = Writes()
            let accept: @Sendable ([String: Any]) async throws -> [String: Any] = { request in
                controls.append(Data())
                if (request["settings"] as? [String: Any])?["effortLevel"] as? String == "low" {
                    throw NativeAgentRuntimeControllerError.invalidControlResponse("Auto rejected")
                }
                return [:]
            }
            await controller.test_installConfigurationTransport(controlRequest: accept, write: { _ in })
            var captured: NativeAgentRuntimeConfigurationFailure?
            do {
                _ = try await controller.applyModelAndEffortForTurn(model: "A", effortLevel: .low, replacingFailure: nil)
                XCTFail("Expected failed Auto application")
            } catch let failure as NativeAgentRuntimeConfigurationFailure { captured = failure }
            let failure = try XCTUnwrap(captured)
            if replaceTransport {
                await controller.test_installConfigurationTransport(controlRequest: accept, write: { _ in })
                try await controller.applyModelAndEffort(model: "A", effortLevel: .high)
            } else {
                let restored = try await controller.applyModelAndEffortForTurn(model: "A", effortLevel: .high, replacingFailure: failure)
                XCTAssertEqual(restored, .applied)
            }
            let stale = try await controller.applyModelAndEffortForTurn(model: "A", effortLevel: .high, replacingFailure: failure)
            XCTAssertEqual(stale, .superseded)
            XCTAssertEqual(controls.count, 2, "Consumed or foreign-lifetime failures authorize no provider IO")
        }
    }
}

private actor IdleRetirementFakeController: NativeAgentRuntimeControlling {
    var hasActiveSession: Bool = true
    var hasTurnInFlight: Bool = false
    var resumeSessionID: String?
    private var retirement = AgentIdleRetirement()
    private(set) var claimCount = 0
    private(set) var shutdownCount = 0
    private(set) var shutdownWasCancelled = false
    private(set) var resumedID: String?
    private let claimFence: TestReleaseFence?
    private let shutdownFence: TestReleaseFence?
    private let onShutdown: (@Sendable () -> Void)?
    private var generation: UInt64 = 1
    private var streamPair = AsyncStream<NativeAgentRuntimeEvent>.makeStream()

    init(
        resumeSessionID: String?,
        claimFence: TestReleaseFence? = nil,
        shutdownFence: TestReleaseFence? = nil,
        onShutdown: (@Sendable () -> Void)? = nil
    ) {
        self.resumeSessionID = resumeSessionID
        self.claimFence = claimFence
        self.shutdownFence = shutdownFence
        self.onShutdown = onShutdown
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        streamPair.stream
    }

    var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<NativeAgentRuntimeEvent>) {
        (generation, streamPair.stream)
    }

    func ensureEventsStreamReady() async {}

    func resetEventsStreamForNewRun() async {
        streamPair.continuation.finish()
        generation &+= 1
        streamPair = AsyncStream<NativeAgentRuntimeEvent>.makeStream()
    }

    func claimIdleRetirement() async -> (claim: AgentIdleRetirement.Claim, sessionID: String?)? {
        claimCount += 1
        guard !hasTurnInFlight, let claim = retirement.claim() else { return nil }
        await claimFence?.enterAndWait()
        return (claim, resumeSessionID)
    }

    func admitConcurrentWork() -> Bool {
        retirement.admitWork()
    }

    func startOrResume(
        existingSessionID: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        resumedID = existingSessionID
        return NativeAgentRuntimeSessionRef(sessionID: existingSessionID ?? resumeSessionID ?? "fake-session")
    }

    func currentSessionRef() async -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: resumeSessionID)
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {}

    func sendUserMessage(_: String) async throws -> UUID {
        UUID()
    }

    func interruptTurn(reason _: String) async -> NativeAgentRuntimeInterruptOutcome {
        .acknowledged
    }

    func shutdown() async {
        shutdownCount += 1
        await shutdownFence?.enterAndWait()
        shutdownWasCancelled = Task.isCancelled
        hasActiveSession = false
        streamPair.continuation.finish()
        onShutdown?()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) async {}
}

@MainActor
final class ClaudeIdleShutdownTests: XCTestCase {
    private func makeIdleSession(
        controller: IdleRetirementFakeController,
        providerSessionID: String? = nil
    ) -> AgentTabSession {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        session.providerSessionID = providerSessionID
        session.installRunID(UUID())
        session.claudeController = controller
        return session
    }

    func testIdleClaudeControllerWithResumeIDRetiresAndPreservesProviderSessionID() async {
        let controller = IdleRetirementFakeController(resumeSessionID: "claude-resume-123")
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: { _ in nil },
            idleShutdownDelayNanos: 0
        )
        var saveCount = 0
        let capabilities = ClaudeAgentModeCoordinator.HostCapabilities(
            isSessionCurrent: { _ in true },
            requestUIRefresh: { _, _ in },
            scheduleSave: { _ in saveCount += 1 },
            stageClaudeResumeRecoveryHandoff: { _ in false },
            prependPendingHandoff: { text, _ in text },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
            acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        )
        coordinator.installHostCapabilities(capabilities, providerBindingService: AgentModeProviderBindingService())

        let session = makeIdleSession(controller: controller)
        _ = await coordinator.test_installEventListener(for: session)

        let scheduled = coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "test-idle")
        XCTAssertTrue(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
        await scheduled?.value
        XCTAssertFalse(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
        let cancelled = await controller.shutdownWasCancelled
        XCTAssertFalse(cancelled)
        let shutdownCount = await controller.shutdownCount
        XCTAssertEqual(shutdownCount, 1)
        XCTAssertNil(session.claudeController)
        XCTAssertNil(session.runID)
        XCTAssertEqual(session.providerSessionID, "claude-resume-123")
        XCTAssertEqual(session.runState, .completed, "Expected idle retirement EOF must not mark the session failed")
        XCTAssertGreaterThanOrEqual(saveCount, 1)
    }

    func testIdleClaudeControllerWithoutResumeIDIsNotRetired() async {
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil }, idleShutdownDelayNanos: 0
        )
        for storedID: String? in [nil, "rejected-resume"] {
            let controller = IdleRetirementFakeController(resumeSessionID: nil)
            let session = makeIdleSession(controller: controller, providerSessionID: storedID)
            await coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "no-live-id")?.value
            let claims = await controller.claimCount
            let shutdowns = await controller.shutdownCount
            let canStillAdmitWork = await controller.admitConcurrentWork()
            XCTAssertEqual(claims, 1)
            XCTAssertEqual(shutdowns, 0)
            XCTAssertTrue(session.claudeController === controller)
            XCTAssertTrue(canStillAdmitWork)
        }
    }

    func testConcurrentWorkDuringClaimPreventsIdleShutdown() async {
        let fence = TestReleaseFence()
        defer { fence.release() }
        let controller = IdleRetirementFakeController(resumeSessionID: "claude-resume-race", claimFence: fence)
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil }, idleShutdownDelayNanos: 0
        )
        let session = makeIdleSession(controller: controller)
        let scheduled = coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "test-race")
        guard await fence.waitUntilEntered() else { return }

        let admitted = await controller.admitConcurrentWork()
        XCTAssertTrue(admitted)
        fence.release()
        await scheduled?.value
        let shutdownCount = await controller.shutdownCount
        XCTAssertEqual(shutdownCount, 0)
        XCTAssertTrue(session.claudeController === controller)
    }

    func testAcceptedSubmissionDuringIdleClaimKeepsItsRunAndController() async throws {
        let fence = TestReleaseFence()
        defer { fence.release() }
        let controller = IdleRetirementFakeController(resumeSessionID: "active-claim", claimFence: fence)
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil }, idleShutdownDelayNanos: 0
        )
        let session = makeIdleSession(controller: controller)
        let scope = AgentSessionRuntimeStore().makeScope()
        scope.replaceSessions([session.tabID: session])
        defer { scope.replaceSessions([:]) }
        let runID = try XCTUnwrap(session.runID)
        let scheduled = coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "composer")
        guard await fence.waitUntilEntered() else { return }
        let id = try XCTUnwrap(session.activeAgentSessionID)
        guard case let .unique(writer) = scope.resolveWriter(sessionID: id) else { return XCTFail("Missing writer") }
        let command = try writer.admitCommand().get()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "follow up"
        )
        guard case let .claimed(claim) = scope.submissions.claim(attempt, command: command) else {
            return XCTFail("Expected an accepted composer submission")
        }
        defer { scope.submissions.release(claim) }
        fence.release()
        await scheduled?.value
        XCTAssertTrue(session.claudeController === controller)
        XCTAssertEqual(session.runID, runID)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 0)
    }

    func testIdleDeadlineCannotClaimReplacementOrDetachSuccessorRun() async {
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil }, idleShutdownDelayNanos: 0
        )
        let original = IdleRetirementFakeController(resumeSessionID: "old")
        let session = makeIdleSession(controller: original)
        let first = coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "original")
        let fence = TestReleaseFence()
        defer { fence.release() }
        let replacement = IdleRetirementFakeController(resumeSessionID: "replacement")
        session.claudeController = replacement
        await first?.value
        let claims = await replacement.claimCount
        XCTAssertEqual(claims, 0)

        let gated = IdleRetirementFakeController(resumeSessionID: "new-run", claimFence: fence)
        session.claudeController = gated
        let next = coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "replacement")
        guard await fence.waitUntilEntered() else { return }
        session.installRunID(UUID())
        let successor = session.runID
        fence.release()
        await next?.value
        XCTAssertTrue(session.claudeController === gated)
        XCTAssertEqual(session.runID, successor)
        XCTAssertNil(session.providerSessionID)
    }

    func testNextRunResumesOnlyAfterTheIdleProcessExits() async {
        let fence = TestReleaseFence()
        defer { fence.release() }
        let original = IdleRetirementFakeController(resumeSessionID: "live-id", shutdownFence: fence)
        let successor = IdleRetirementFakeController(resumeSessionID: nil)
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil },
            claudeControllerFactory: { _, _, _, _ in successor }, idleShutdownDelayNanos: 0
        )
        let session = makeIdleSession(controller: original)
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        scope.replaceSessions([session.tabID: session])
        defer { scope.replaceSessions([:]) }
        let scheduled = coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "join")
        guard await fence.waitUntilEntered() else { return }
        XCTAssertTrue(coordinator.hasPendingResumeTransfer(for: session))
        XCTAssertNil(session.claudeController)
        XCTAssertEqual(session.providerSessionID, "live-id")
        let runID = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        session.runState = .running
        let owner = session.beginRunAttempt(source: "test.resume-after-idle")
        let launching = expectation(description: "Next run enters Claude startup")
        let launch = Task { @MainActor in
            launching.fulfill()
            return await coordinator.test_ensureClaudeNativeSession(
                session: session, intent: .runAttempt(ownership: owner, runID: runID)
            )
        }
        await fulfillment(of: [launching], timeout: 5)
        XCTAssertNil(session.claudeController, "Cannot start another process on the same conversation yet")
        fence.release()
        let result = await launch.value
        await scheduled?.value
        XCTAssertEqual(result, .ready)
        XCTAssertTrue(session.claudeController === successor)
        XCTAssertEqual(session.runID, runID)
        XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
        let resumedID = await successor.resumedID
        XCTAssertEqual(resumedID, "live-id")
        session.endRunAttempt(ifCurrent: owner, source: "test.resume-after-idle")
        await coordinator.shutdownClaudeSession(session)
    }

    func testPendingApprovalActiveToolsAndChildWaitsBlockIdleShutdown() {
        let controller = IdleRetirementFakeController(resumeSessionID: "claude-resume-guarded")
        var activeTools = false
        var activeChildWaits = false
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: { _ in nil },
            mcpRunActivity: { _ in .init(endedCount: 0, hasActiveTools: activeTools) },
            hasActiveChildAgentRunWaits: { _ in activeChildWaits },
            idleShutdownDelayNanos: 300_000_000_000
        )
        let session = makeIdleSession(controller: controller)

        activeTools = true
        coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "active-mcp-tools")
        XCTAssertFalse(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
        activeTools = false

        activeChildWaits = true
        coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "active-child-wait")
        XCTAssertFalse(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
        activeChildWaits = false

        let approval = AgentApprovalRequest(
            requestID: .claudeControl("perm-idle-guard"),
            method: "can_use_tool",
            kind: .commandExecution,
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: "item-1",
            command: "ls"
        )
        session.enqueuePendingApproval(approval)
        coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "pending-approval")
        XCTAssertFalse(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
        session.removePendingApproval(requestID: approval.requestID)

        coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "now-idle")
        XCTAssertTrue(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
        coordinator.stop()
        XCTAssertFalse(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))
    }

    func testProviderBusyCancelsIdleShutdownAndProviderIdleReschedules() async {
        let shutdownExpectation = expectation(description: "Provider-idle shutdown completed")
        let controller = IdleRetirementFakeController(
            resumeSessionID: "claude-resume-listener",
            onShutdown: { shutdownExpectation.fulfill() }
        )
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: { _ in nil },
            idleShutdownDelayNanos: 0
        )
        let session = makeIdleSession(controller: controller)
        guard let listener = await coordinator.test_installEventListener(for: session) else {
            return XCTFail("Expected event listener")
        }

        // Start with a scheduled idle timer, then prove provider activity cancels it.
        coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "initial-idle")
        XCTAssertTrue(coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID))

        let ownership = session.beginRunAttempt(source: "test.provider-busy")
        let subscription = listener.reserve()
        XCTAssertNotNil(subscription)
        let turnID = UUID()
        listener.receive(.providerTurnStarted(turnID: turnID))
        XCTAssertFalse(
            coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID),
            "Provider busy transition must cancel pending idle shutdown"
        )

        if let subscription {
            listener.close(subscription, returningTail: false)
        }
        session.endRunAttempt(ifCurrent: ownership, source: "test.provider-busy")
        coordinator.scheduleClaudeIdleShutdownIfNeeded(for: session, reason: "finalize-while-provider-busy")
        XCTAssertFalse(
            coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID),
            "Finalize must not schedule idle shutdown while provider turn is still active"
        )

        listener.receive(.turnCompleted(turnID: turnID, status: .completed))
        XCTAssertTrue(
            coordinator.idleShutdownScheduler.tasksByTabID.hasTask(for: session.tabID),
            "Provider idle transition must reschedule idle shutdown"
        )

        await fulfillment(of: [shutdownExpectation], timeout: 5)
        let shutdownCount = await controller.shutdownCount
        XCTAssertEqual(shutdownCount, 1)
        XCTAssertNil(session.claudeController)
    }
}
