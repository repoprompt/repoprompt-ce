import Combine
import Observation
import os
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class RecommendationWizardScopedTargetTests: XCTestCase {
    func testEditingScopeResolverMapsInheritanceToGlobalOrWorkspace() {
        let workspaceID = UUID()

        XCTAssertEqual(
            AgentModelsEditingScope.resolve(
                workspaceID: nil,
                inheritanceMode: .useWorkspaceOverrides
            ),
            .global
        )
        XCTAssertEqual(
            AgentModelsEditingScope.resolve(
                workspaceID: workspaceID,
                inheritanceMode: .useGlobalSettings
            ),
            .global
        )
        XCTAssertEqual(
            AgentModelsEditingScope.resolve(
                workspaceID: workspaceID,
                inheritanceMode: .useWorkspaceOverrides
            ),
            .workspace(workspaceID)
        )
    }

    func testWorkspaceFallbackRefreshesOnlyMatchingWizardAmong51() async throws {
        // Release the engine's weakly held API before subscribing to isolate the settings debounce.
        let (store, engine) = try autoreleasepool {
            let fixture = try makeFixture()
            return (fixture.store, fixture.engine)
        }
        XCTAssertNil(engine.apiSettingsViewModel)
        let workspaces = (0 ..< 51).map { WorkspaceModel(name: "Project \($0)", repoPaths: []) }
        let source = workspaces[0]
        store.setWorkspaceAgentModelsProfile(workspaceID: source.id, profile: AgentModelsSettingsProfile())
        let api = makeOfflineAPISettings()
        let managers = workspaces.map { makeWorkspaceManager(workspaces: [$0], store: store, api: api) }
        // Drain the prompt's initial provider availability replay before installing observers.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let wizards = managers.enumerated().map { index, manager in
            RecommendationWizardViewModel(engine: engine, settingsStore: store, workspaceManager: manager, windowID: index)
        }
        var observations: [RecommendationObservation] = []
        defer { withExtendedLifetime((managers, wizards, observations)) {} }

        let matching = expectation(description: "Workspace fallback refreshed its wizard")
        let unexpected = expectation(description: "No duplicate or unrelated refresh")
        unexpected.isInverted = true
        var refreshed: [Int] = []
        for (index, wizard) in wizards.enumerated() {
            observations.append(RecommendationObservation(on: wizard) {
                refreshed.append(index)
                if index == 0 { matching.fulfill() }
                if refreshed.count == 2 { unexpected.fulfill() }
            })
        }

        let prompt = managers[0].promptViewModel
        prompt.fileManager.setCurrentWorkspaceID(source.id)
        prompt.setAvailableModels([.claude4Sonnet])
        prompt.pickDiffCapableFallback()
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: source.id)?.preferredComposeModelRaw, AIModel.claude4Sonnet.rawValue)
        await fulfillment(of: [matching], timeout: 3)
        // Observe the rest of the 100 ms debounce wave even if the matching wizard fired first.
        await fulfillment(of: [unexpected], timeout: 0.2)
        XCTAssertEqual(refreshed, [0])
        observations.removeAll()

        let global = expectation(description: "Global changes reach both inherited and overridden workspaces")
        global.expectedFulfillmentCount = wizards.count
        var globalRecipients = Set<Int>()
        for (index, wizard) in wizards.enumerated() {
            observations.append(RecommendationObservation(on: wizard) {
                if globalRecipients.insert(index).inserted { global.fulfill() }
            })
        }
        store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(planningModelRaw: AIModel.claude4Sonnet.rawValue),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        await fulfillment(of: [global], timeout: 3)
        XCTAssertEqual(globalRecipients, Set(wizards.indices))
    }

    func testLateProfileCompanionOnlyRefreshesWhenStoreDeliveryWasMissing() async throws {
        let (store, engine) = try autoreleasepool {
            let fixture = try makeFixture()
            return (fixture.store, fixture.engine)
        }
        XCTAssertNil(engine.apiSettingsViewModel)
        let workspace = WorkspaceModel(name: "Source", repoPaths: [])
        let api = makeOfflineAPISettings()
        let manager = makeWorkspaceManager(workspaces: [workspace], store: store, api: api)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: workspace.id, settingsStore: store)
        func drainCompanion() async {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
        func expectRefreshes(
            _ expectedCount: Int,
            on wizard: RecommendationWizardViewModel,
            description: String,
            action: () -> Void
        ) async {
            let expected = expectation(description: description)
            expected.expectedFulfillmentCount = expectedCount
            let unexpected = expectation(description: "No extra refresh: \(description)")
            unexpected.isInverted = true
            var observed = 0
            let observation = RecommendationObservation(on: wizard) {
                observed += 1
                if observed <= expectedCount {
                    expected.fulfill()
                } else if observed == expectedCount + 1 {
                    unexpected.fulfill()
                }
            }
            defer { observation.cancel() }
            action()
            await fulfillment(of: [expected], timeout: 3)
            // Observe the rest of the 100 ms debounce wave in case a duplicate companion refresh fires.
            await fulfillment(of: [unexpected], timeout: 0.25)
            XCTAssertEqual(observed, expectedCount, description)
        }
        defer {
            api.prepareForWindowClose()
            withExtendedLifetime((editor, manager)) {}
        }

        // Verify both global and workspace-override edits refresh once when the store bridge delivers.
        var activeWizard: RecommendationWizardViewModel?
        for mode in [AgentModelsInheritanceMode.useGlobalSettings, .useWorkspaceOverrides] {
            editor.setInheritanceMode(mode)
            await drainCompanion()
            let wizard = RecommendationWizardViewModel(
                engine: engine,
                settingsStore: store,
                workspaceManager: manager,
                windowID: 7
            )
            activeWizard = wizard
            await expectRefreshes(
                1,
                on: wizard,
                description: "Delivered \(mode) edit refreshes once"
            ) {
                editor.setOracleModel(raw: AIModel.gpt4o.rawValue)
            }
            await expectRefreshes(
                1,
                on: wizard,
                description: "Delivered \(mode) role edit refreshes once"
            ) {
                editor.setRoleDefaultSelection(.init(agent: .codexExec, modelRaw: "gpt-5.4-high"), for: .engineer)
            }
        }

        let wizard = try XCTUnwrap(activeWizard)
        defer { withExtendedLifetime(wizard) {} }

        // Without the application bridge, the companion notification still triggers a fallback refresh.
        store.eventHandler = { _, _ in }
        await expectRefreshes(
            1,
            on: wizard,
            description: "Missing store delivery falls back to companion refresh"
        ) {
            editor.setOracleModel(raw: AIModel.gpt61SolHigh.rawValue)
        }

        // Direct companion refreshes without a delivered store marker remain accepted.
        await expectRefreshes(
            1,
            on: wizard,
            description: "Direct companion refresh without delivered store marker"
        ) {
            NotificationCenter.default.post(
                name: .recommendationsShouldRefresh,
                object: nil,
                userInfo: AgentModelsSettingsNotification.userInfo(scope: .global)
            )
        }

        // An unrelated scope posted during the write cannot cover this workspace.
        store.eventHandler = { _, source in
            NotificationCenter.default.post(
                name: .agentModelsSettingsDidChange,
                object: source,
                userInfo: AgentModelsSettingsNotification.userInfo(scope: .workspace(UUID()))
            )
        }
        await expectRefreshes(
            1,
            on: wizard,
            description: "Unrelated scope during write does not suppress companion refresh"
        ) {
            editor.setOracleModel(raw: AIModel.gpt4o.rawValue)
        }

        // The same scope on another store is an independent notification and must not suppress ours.
        let other = try autoreleasepool { try makeFixture().store }
        store.eventHandler = { _, _ in
            other.postAgentModelsSettingsDidChange(scope: .workspace(workspace.id))
        }
        await expectRefreshes(
            2,
            on: wizard,
            description: "Different store notification does not suppress companion refresh"
        ) {
            editor.setOracleModel(raw: AIModel.gpt61SolHigh.rawValue)
        }

        // A companion refresh tagged with another store's identity must still be accepted by this wizard.
        await expectRefreshes(
            1,
            on: wizard,
            description: "Companion refresh tagged with another store identity is accepted"
        ) {
            var userInfo = AgentModelsSettingsNotification.userInfo(scope: .workspace(workspace.id))
            userInfo[AgentModelsSettingsNotification.deliveredStoreKey] = ObjectIdentifier(other)
            NotificationCenter.default.post(
                name: .recommendationsShouldRefresh,
                object: nil,
                userInfo: userInfo
            )
        }

        await store.settleDeferredProfileSavesForTermination()
    }

    func testCompanionEventsRespectWorkspaceAndGlobalDestinations() async throws {
        let (store, engine) = try autoreleasepool {
            let fixture = try makeFixture()
            return (fixture.store, fixture.engine)
        }
        XCTAssertNil(engine.apiSettingsViewModel)
        let source = WorkspaceModel(name: "Source", repoPaths: [])
        let other = WorkspaceModel(name: "Other", repoPaths: [])
        let api = makeOfflineAPISettings()
        let managers = [source, other].map { makeWorkspaceManager(workspaces: [$0], store: store, api: api) }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let wizards = managers.enumerated().map { index, manager in
            RecommendationWizardViewModel(engine: engine, settingsStore: store, workspaceManager: manager, windowID: index)
        }
        defer { withExtendedLifetime((managers, wizards)) {} }

        func check(_ name: Notification.Name, info: [String: Any], recipients: Set<Int>) async {
            let matching = expectation(description: "Expected recipients for \(name.rawValue)")
            matching.expectedFulfillmentCount = recipients.count
            let unexpected = recipients.count < wizards.count
                ? expectation(description: "No unrelated wizard refresh")
                : nil
            unexpected?.isInverted = true
            var observed = Set<Int>()
            let subscriptions = wizards.enumerated().map { index, wizard in
                RecommendationObservation(on: wizard) {
                    guard observed.insert(index).inserted else { return }
                    if recipients.contains(index) {
                        matching.fulfill()
                    } else {
                        unexpected?.fulfill()
                    }
                }
            }
            defer { withExtendedLifetime(subscriptions) {} }
            NotificationCenter.default.post(name: name, object: nil, userInfo: info)
            await fulfillment(of: [matching], timeout: 3)
            if let unexpected {
                await fulfillment(of: [unexpected], timeout: 0.2)
            }
            XCTAssertEqual(observed, recipients)
        }

        let local = AgentModelsSettingsNotification.userInfo(scope: .workspace(source.id))
        let global = AgentModelsSettingsNotification.userInfo(scope: .global, sourceWorkspaceID: source.id)
        await check(.recommendationsShouldRefresh, info: local, recipients: [0])
        await check(.recommendationsDidApply, info: local, recipients: [0])
        await check(.recommendationsShouldRefresh, info: [AgentModelsSettingsNotification.workspaceIDKey: other.id], recipients: [1])
        await check(.recommendationsDidApply, info: global, recipients: [0, 1])
        await check(.recommendationsShouldRefresh, info: [:], recipients: [0, 1])
    }

    func testQuickApplyGlobalTargetPreservesWorkspaceProfileAndUsesWorkspaceBookkeeping() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Global Project", repoPaths: [])
        let sentinel = AIModel.claude4Sonnet.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            ),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            )
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useGlobalSettings
        )
        let manager = makeWorkspaceManager(workspaces: [workspace])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )
        var receivedNotifications: [Notification] = []
        let notificationCancellable = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { ($0.object as? RecommendationWizardViewModel) === viewModel }
            .sink { receivedNotifications.append($0) }
        defer { notificationCancellable.cancel() }

        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Global settings")
        XCTAssertTrue(viewModel.canApplyRecommendations)
        XCTAssertTrue(viewModel.applyActionScopeLabels.contains("Agent Models: Global settings"))
        XCTAssertTrue(viewModel.applyActionScopeLabels.contains("MCP Presets: Global settings"))

        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        viewModel.applyAllRecommendations()

        XCTAssertEqual(fixture.store.globalAgentModelsProfile().planningModelRaw, recommended)
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw,
            sentinel
        )
        XCTAssertTrue(fixture.engine.hasCompletedRecently(workspaceID: workspace.id))
        XCTAssertEqual(receivedNotifications.count, 1)
        let notification = try XCTUnwrap(receivedNotifications.first)
        XCTAssertEqual(
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String,
            AgentModelsSettingsNotification.Scope.global.rawValue
        )
        XCTAssertEqual(notification.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID, workspace.id)
        XCTAssertNil(notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey])
    }

    func testWorkspaceProfileWriteRejectsQuickApplyBeforeDebounce() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Scoped Project", repoPaths: [])
        fixture.store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspace.id, mode: .useWorkspaceOverrides)
        let manager = makeWorkspaceManager(workspaces: [workspace], store: fixture.store)
        let wizard = RecommendationWizardViewModel(engine: fixture.engine, settingsStore: fixture.store, workspaceManager: manager)
        let external = AIModel.claude4Sonnet.rawValue
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(planningModelRaw: external)
        )

        wizard.applyAllRecommendations()
        XCTAssertEqual(fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw, external)
        XCTAssertFalse(fixture.engine.hasCompletedRecently(workspaceID: workspace.id))

        // The rejected action refreshed the wizard. A different workspace cannot stale it again.
        fixture.store.setWorkspaceAgentModelsProfile(workspaceID: UUID(), profile: AgentModelsSettingsProfile())
        wizard.applyAllRecommendations()
        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        XCTAssertEqual(fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw, recommended)
    }

    func testInheritanceChangeRecomputesWorkspaceTargetBeforeQuickApply() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Scoped Project", repoPaths: [])
        let sentinel = AIModel.claude4Sonnet.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            ),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            )
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useGlobalSettings
        )
        let manager = makeWorkspaceManager(workspaces: [workspace])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )
        var receivedNotifications: [Notification] = []
        let notificationCancellable = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { ($0.object as? RecommendationWizardViewModel) === viewModel }
            .sink { receivedNotifications.append($0) }
        defer { notificationCancellable.cancel() }

        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Global settings")
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useWorkspaceOverrides
        )

        XCTAssertEqual(viewModel.currentStep, .intro)
        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Workspace — Scoped Project")
        XCTAssertTrue(viewModel.canApplyRecommendations)

        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        viewModel.applyAllRecommendations()

        XCTAssertEqual(fixture.store.globalAgentModelsProfile().planningModelRaw, sentinel)
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw,
            recommended
        )
        XCTAssertEqual(receivedNotifications.count, 2)
        let workspaceNotification = try XCTUnwrap(receivedNotifications.first { notification in
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
                == AgentModelsSettingsNotification.Scope.workspace.rawValue
        })
        let globalNotification = try XCTUnwrap(receivedNotifications.first { notification in
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
                == AgentModelsSettingsNotification.Scope.global.rawValue
        })
        XCTAssertEqual(
            workspaceNotification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID,
            workspace.id
        )
        XCTAssertNil(globalNotification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey])
        for notification in receivedNotifications {
            XCTAssertEqual(
                notification.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID,
                workspace.id
            )
        }
    }

    func testSettingsBulkApplySeparatesWorkspaceEditsFromGlobalPresetExposure() throws {
        let fixture = try makeFixture()
        let workspaceID = UUID()
        fixture.store.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: AgentModelsSettingsProfile())
        fixture.store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        fixture.store.setMCPShowModelPresets(true)
        fixture.store.setMCPTemporarilyDisablePresets(false)
        let center = NotificationCenter()
        let settings = AgentModelsSettingsViewModel(
            apiSettingsVM: fixture.apiSettings,
            workspaceID: workspaceID,
            settingsManager: fixture.store,
            settingsStore: fixture.store,
            notificationCenter: center
        )
        XCTAssertNotNil(settings.recommendations.chatModel)
        XCTAssertEqual(settings.recommendations.mcpPresetExposure?.shouldTemporarilyDisablePresets, true)
        // Another window turned off the entire feature after the cached recommendation.
        fixture.store.setMCPShowModelPresets(false)
        var events: [Notification] = []
        let subscription = center.publisher(for: .recommendationsDidApply).sink { events.append($0) }
        defer { subscription.cancel() }

        settings.applyAllRecommendations(includePresetExposure: true)

        XCTAssertTrue(fixture.store.mcpShowModelPresets())
        XCTAssertTrue(fixture.store.mcpTemporarilyDisablePresets())
        XCTAssertEqual(events.count, 2)
        let first = try XCTUnwrap(events.first?.userInfo)
        let last = try XCTUnwrap(events.last?.userInfo)
        XCTAssertEqual(first[AgentModelsSettingsNotification.workspaceIDKey] as? UUID, workspaceID)
        XCTAssertEqual(last[AgentModelsSettingsNotification.scopeKey] as? String, AgentModelsSettingsNotification.Scope.global.rawValue)
        XCTAssertNil(last[AgentModelsSettingsNotification.workspaceIDKey])
        XCTAssertEqual(last[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID, workspaceID)
        XCTAssertEqual(last["reason"] as? String, "agent_models.apply_all_recommendations")
    }

    func testPresetOnlyWorkspaceTargetNotifiesGlobalScope() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Preset Project", repoPaths: [])
        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(
                planningModelRaw: recommended,
                preferredComposeModelRaw: recommended
            )
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useWorkspaceOverrides
        )
        let manager = makeWorkspaceManager(workspaces: [workspace])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )
        var receivedNotifications: [Notification] = []
        let notificationCancellable = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { ($0.object as? RecommendationWizardViewModel) === viewModel }
            .sink { receivedNotifications.append($0) }
        defer { notificationCancellable.cancel() }

        XCTAssertEqual(viewModel.applyActionScopeLabels, [viewModel.mcpPresetsScopeLabel])
        viewModel.nextStep()
        XCTAssertEqual(viewModel.currentStep, .presets)

        viewModel.applyCurrentStep()

        XCTAssertTrue(fixture.store.mcpShowModelPresets())
        XCTAssertTrue(fixture.store.mcpTemporarilyDisablePresets())
        XCTAssertEqual(receivedNotifications.count, 1)
        let notification = try XCTUnwrap(receivedNotifications.first)
        XCTAssertEqual(
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String,
            AgentModelsSettingsNotification.Scope.global.rawValue
        )
        XCTAssertNil(notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey])
        XCTAssertEqual(
            notification.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID,
            workspace.id
        )
    }

    func testWorkspaceSwitchCannotApplyPreviousWorkspaceRecommendations() throws {
        let fixture = try makeFixture()
        let first = WorkspaceModel(name: "First", repoPaths: [])
        let second = WorkspaceModel(name: "Second", repoPaths: [])
        let sentinel = AIModel.claude4Sonnet.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            ),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        for workspaceID in [first.id, second.id] {
            fixture.store.setWorkspaceAgentModelsProfile(
                workspaceID: workspaceID,
                profile: AgentModelsSettingsProfile(
                    planningModelRaw: sentinel,
                    preferredComposeModelRaw: sentinel
                )
            )
        }
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: first.id,
            mode: .useGlobalSettings
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: second.id,
            mode: .useWorkspaceOverrides
        )
        let manager = makeWorkspaceManager(workspaces: [first, second])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )

        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Global settings")
        manager.activeWorkspace = second
        XCTAssertEqual(manager.activeWorkspaceID, second.id)

        XCTAssertEqual(viewModel.currentStep, .intro)
        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Workspace — Second")
        XCTAssertTrue(viewModel.canApplyRecommendations)

        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        viewModel.applyAllRecommendations()

        XCTAssertEqual(fixture.store.globalAgentModelsProfile().planningModelRaw, sentinel)
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: first.id)?.planningModelRaw,
            sentinel
        )
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: second.id)?.planningModelRaw,
            recommended
        )
    }

    private func recommendedOpenAIModelRaw(from engine: AutoRecommendationEngine) throws -> String {
        let recommendations = engine.computeRecommendations(
            for: AgentModelsOperationIdentity(sourceWorkspaceID: UUID(), scope: .global),
            enabledProviders: [.openAI]
        )
        return try XCTUnwrap(recommendations.chatModel?.openAIOption?.modelString)
    }

    private func makeFixture() throws -> (
        store: GlobalSettingsStore,
        engine: AutoRecommendationEngine,
        apiSettings: APISettingsViewModel
    ) {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecommendationWizardScopedTargetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: temp)
        }

        let suiteName = "RecommendationWizardScopedTargetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(
                fileURL: temp.appendingPathComponent("Settings/globalSettings.json")
            )
        )
        store.installApplicationEventBridge()
        store.setGlobalRecommendationProviderFilter([.openAI])
        let apiSettings = makeOfflineAPISettings()
        apiSettings.openAIApiKey = "test-key"
        apiSettings.isOpenAIKeyValid = true
        let engine = AutoRecommendationEngine(
            settingsStore: store,
            profileSettingsManager: store,
            apiSettingsViewModel: apiSettings
        )
        return (store, engine, apiSettings)
    }

    private func makeOfflineAPISettings() -> APISettingsViewModel {
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        return APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
    }

    private func makeWorkspaceManager(
        workspaces: [WorkspaceModel],
        store: GlobalSettingsStore? = nil,
        api: APISettingsViewModel? = nil
    ) -> WorkspaceManagerViewModel {
        let fileManager = WorkspaceFilesViewModel()
        let apiSettings = api ?? makeOfflineAPISettings()
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1, store: store),
            refreshAvailableModelsOnInit: false
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        manager.workspaces = workspaces
        manager.activeWorkspace = workspaces.first
        return manager
    }

    @MainActor
    private final class RecommendationObservation {
        private weak var wizard: RecommendationWizardViewModel?
        private var onChange: (@MainActor () -> Void)?

        init(on wizard: RecommendationWizardViewModel, onChange: @escaping @MainActor () -> Void) {
            self.wizard = wizard
            self.onChange = onChange
            arm()
        }

        func cancel() {
            wizard = nil
            onChange = nil
        }

        private func arm() {
            guard let wizard else { return }
            withObservationTracking {
                _ = wizard.recommendations
            } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    self?.onChange?()
                    self?.arm()
                }
            }
        }
    }

    func testWizardObservationDoesNotKeepTheWindowModelAlive() throws {
        let fixture = try makeFixture()
        weak var observed: RecommendationWizardViewModel?
        let observation: RecommendationObservation
        do {
            let wizard = RecommendationWizardViewModel(
                engine: fixture.engine, settingsStore: fixture.store, workspaceManager: nil
            )
            observed = wizard
            observation = RecommendationObservation(on: wizard) {
                XCTFail("Unexpected recommendation edit")
            }
        }
        defer { observation.cancel() }
        XCTAssertNil(observed)
    }

    func testOnboardingForwardsConnectionAndErrorChangesWithoutInvalidatingTheStep() async throws {
        let (_, engine, api) = try makeFixture()
        defer { withExtendedLifetime(api) {} }
        api.isCodexConnected = false
        api.codexError = nil
        let onboarding = AgentOnboardingWizardViewModel(engine: engine, apiSettingsViewModel: api)
        let stepChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = onboarding.currentStepIndex
        } onChange: {
            stepChanged.withLock { $0 = true }
        }

        let connection = expectation(description: "The row observes a connection change from Settings")
        withObservationTracking {
            XCTAssertFalse(onboarding.codexConnected)
        } onChange: {
            connection.fulfill()
        }
        api.isCodexConnected = true
        await fulfillment(of: [connection], timeout: 3)
        XCTAssertTrue(onboarding.codexConnected)

        let error = expectation(description: "A credential error changes without a connection transition")
        withObservationTracking {
            XCTAssertNil(onboarding.codexError)
        } onChange: {
            error.fulfill()
        }
        api.codexError = "Sign in again"
        await fulfillment(of: [error], timeout: 3)
        XCTAssertEqual(onboarding.codexError, "Sign in again")
        XCTAssertTrue(onboarding.codexConnected)

        onboarding.isLoadingClaudeCode = true
        XCTAssertFalse(stepChanged.withLock { $0 })
        onboarding.nextStep()
        XCTAssertTrue(stepChanged.withLock { $0 })
    }
}
