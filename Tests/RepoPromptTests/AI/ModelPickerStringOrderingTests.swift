import Combine
import Foundation
import Observation
import os
import RepoPromptACPProviders
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

final class ModelPickerStringOrderingTests: XCTestCase {
    func testSemanticOrderingUsesVersionEffortAndFamilyBeforeDisplayName() {
        let codexModels: [AIModel] = [
            .codexCustom(name: "gpt-5.2-high"),
            .codexCustom(name: "gpt-5.4-fast-high"),
            .codexCustom(name: "gpt-5.4-low")
        ]
        XCTAssertEqual(AIModel.sortedForPicker(codexModels).map(\.modelName), [
            "gpt-5.4-low",
            "gpt-5.4-fast-high",
            "gpt-5.2-high"
        ])

        let customModels: [AIModel] = [
            .customProvider(name: "Aardvark", provider: "custom", model: "zzz-1"),
            .customProvider(name: "Zed", provider: "custom", model: "aaa-1")
        ]
        XCTAssertEqual(AIModel.sortedForPicker(customModels).map(\.modelName), ["aaa-1", "zzz-1"])
    }

    func testDisplaySuffixStrippingDistinguishesFamilyTokensFromEffortTokens() {
        XCTAssertEqual(AIModel.stripCodexReasoningSuffix(from: "GPT-5.6 Sol Fast Ultra"), "GPT-5.6 Sol Fast")
        XCTAssertEqual(AIModel.stripCodexReasoningSuffix(from: "GPT-5.1 Codex Max"), "GPT-5.1 Codex Max")
        XCTAssertEqual(AIModel.stripCodexReasoningSuffix(from: "GPT-5.1 Codex Max High"), "GPT-5.1 Codex Max")
    }
}

private extension CLIPickerProjection {
    static func testProjection(
        codex: [CodexDynamicModelRecord]? = nil, openCode: [AgentModelOption]?, grokBuild: [AgentModelOption]?
    ) throws -> Self {
        try Self(
            data: codex.map { try JSONEncoder().encode($0) },
            records: codex ?? [],
            codex: codex.map { CodexDynamicModelMapper.options(from: $0) },
            openCode: openCode,
            grokBuild: grokBuild
        )
    }
}

private func withPickerCatalog(count: Int, body: () -> Void) throws {
    let env = ProcessInfo.processInfo.environment
    guard let root = env["REPOPROMPT_TEST_SANDBOX_ROOT"], !root.isEmpty,
          let home = env["HOME"], home == env["CFFIXED_USER_HOME"], home.hasPrefix(root + "/"),
          URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path == URL(fileURLWithPath: home).resolvingSymlinksInPath().path
    else { throw XCTSkip("Requires the disposable dev-test sandbox") }
    let registry = AgentModelCatalogRuntime.shared.acpRegistry
    let options = (1 ... count).map { index in
        AgentModelOption(rawValue: "sample-\(index)", displayName: "Sample \(index)", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
    }
    let providers = [ACPProviderID.openCode, .grokBuild]
    let previous = providers.map { registry.resolvedSnapshot(for: $0) }
    defer {
        for (provider, snapshot) in zip(providers, previous) {
            registry.test_reset(providerID: provider)
            if let snapshot { registry.updateDiscoveredModels(snapshot, for: provider) }
        }
    }
    for provider in providers {
        registry.updateDiscoveredModels(.init(options: options, currentModelRaw: nil), for: provider)
    }
    body()
}

private func originalGroups() -> [AIModel] {
    let models = Set([AIProviderType.codex, .openCode, .grokBuild].flatMap(AIModel.modelsForProvider))
    let groups = Dictionary(grouping: models, by: \.providerType)
    return groups.keys.sorted {
        AIProviderType.displayName(for: $0).localizedCaseInsensitiveCompare(AIProviderType.displayName(for: $1)) == .orderedAscending
    }.flatMap { AIModel.sortedForPicker(groups[$0] ?? []) }
}

@MainActor
private func projectedGroups(order: CLIPickerProjection.Order? = nil, fence: CodexManagedSessionFence? = nil) -> [AIModel] {
    let projection = CLIPickerProjection.capture(codex: true, openCode: true, grokBuild: true)
    return CLIPickerProjection.orderedModels([], cliGroups: projection.orderedGroups(reusing: order, fence: fence))
}

@MainActor
final class CLIPickerProjectionTests: XCTestCase {
    private func option(_ raw: String, _ label: String) -> AgentModelOption {
        .init(rawValue: raw, displayName: label, description: nil, isPlaceholderDefault: false, isProviderDefault: false)
    }

    func testSortResolvesEachDistinctLabelOnce() {
        let models = (1 ... 12).map { AIModel.openCodeCustom(name: "sample-\($0)") }
        var resolutions: [AIModel: Int] = [:]
        let sorted = AIModel.sortedForPicker(models + models, records: []) { model in
            resolutions[model, default: 0] += 1
            return model.modelName
        }
        XCTAssertEqual(sorted.count, 2 * models.count)
        XCTAssertEqual(resolutions, Dictionary(uniqueKeysWithValues: models.map { ($0, 1) }))
    }

    func testOnlyChangedGroupsReorderAndDisconnectedWindowsOmitRows() throws {
        let owner = CLIPickerProjection.Order()
        let fence = CodexManagedSessionFence()
        func project(_ label: String?) throws -> CLIPickerProjection {
            try CLIPickerProjection.testProjection(
                openCode: label.map { [option("foo-a", $0), option("foo-b", "z")] },
                grokBuild: [option("grok", "Grok")]
            )
        }
        let first = try project("é")
        let original = first.orderedGroups(reusing: owner, fence: fence)
        XCTAssertEqual(first.orderedGroups(reusing: owner, fence: fence), original)
        XCTAssertNil(try project(nil).orderedGroups(reusing: owner, fence: fence)[.openCode])
        XCTAssertEqual(owner.materializations, 2)
        let changed = try project("e\u{301}")
        XCTAssertEqual(changed.orderedGroups(reusing: owner, fence: fence), changed.orderedGroups())
        XCTAssertEqual(owner.materializations, 3)
        XCTAssertEqual(first.orderedGroups(reusing: owner, fence: fence), original)
        XCTAssertEqual(owner.materializations, 4)
        let empty = try CLIPickerProjection.testProjection(openCode: [], grokBuild: nil)
        XCTAssertEqual(empty.orderedGroups(reusing: owner, fence: fence)[.openCode], [])
    }

    func testLogoutBetweenRebuildsAndDifferentFencesInvalidateOrder() throws {
        let owner = CLIPickerProjection.Order()
        let fence = CodexManagedSessionFence()
        let projection = try CLIPickerProjection.testProjection(codex: [], openCode: [], grokBuild: [])
        let expected = projection.orderedGroups()
        XCTAssertEqual(projection.orderedGroups(reusing: owner, fence: fence), expected)
        let stale = fence.capturePublicationToken()
        fence.finishLogout(token: fence.beginLogout(), succeeded: true)
        XCTAssertTrue(try fence.finishAuthentication(token: XCTUnwrap(fence.beginAuthenticationAttempt())))
        XCTAssertFalse(fence.allowsAuthenticationPublication(stale))
        XCTAssertEqual(projection.orderedGroups(reusing: owner, fence: fence), expected)
        XCTAssertEqual(owner.materializations, 6)
        let other = CodexManagedSessionFence()
        other.finishLogout(token: other.beginLogout(), succeeded: false)
        XCTAssertEqual(projection.orderedGroups(reusing: owner, fence: other), expected)
        XCTAssertEqual(owner.materializations, 9)
        let token = other.beginLogout()
        XCTAssertEqual(projection.orderedGroups(reusing: owner, fence: other), expected)
        other.finishLogout(token: token, succeeded: true)
        XCTAssertEqual(projection.orderedGroups(reusing: owner, fence: other), expected)
        XCTAssertEqual(owner.materializations, 9)
    }

    func testDynamicRecordsDriveFastVariantsAndInvalidateAllSemanticGroups() throws {
        let owner = CLIPickerProjection.Order()
        let fence = CodexManagedSessionFence()
        func capture(_ label: String) throws -> CLIPickerProjection {
            let records = [CodexDynamicModelRecord(
                id: "gpt-5.5",
                model: "gpt-5.5",
                displayName: label,
                description: "",
                isDefault: true,
                supportedReasoningEfforts: [.init(reasoningEffort: "high", description: "")],
                defaultReasoningEffort: "high"
            )]
            return try CLIPickerProjection.testProjection(
                codex: records,
                openCode: [option("a", "A")],
                grokBuild: [option("b", "B")]
            )
        }
        let first = try capture("First")
        let second = try capture("Second")
        let groups = first.orderedGroups(reusing: owner, fence: fence)
        XCTAssertTrue(groups[.codex]?.contains(.codexCustom(name: "gpt-5.5-fast-high")) == true)
        XCTAssertEqual(second.orderedGroups(reusing: owner, fence: fence), second.orderedGroups())
        XCTAssertEqual(owner.materializations, 6)
        XCTAssertNotEqual(AIModel.codexDisplayName("gpt-5.5", records: first.records), AIModel.codexDisplayName("gpt-5.5", records: second.records))
        XCTAssertEqual(second.orderedGroups(reusing: owner, fence: fence, locale: Locale(identifier: "tr_TR")), second.orderedGroups())
        XCTAssertEqual(owner.materializations, 9)
    }

    func testEqualIDsStillPublishChangedLabelsToEligibleWindow() throws {
        try withPickerCatalog(count: 2) {
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let api = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys),
                keyManager: keys,
                loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { false },
                antigravityCLIInstalledProvider: { false },
                devinRuntimeInstalledProvider: { false }
            )
            defer { api.prepareForWindowClose() }
            api.isOpenCodeConnected = true
            var labels: [String] = []
            let subscription = api.events.availableModelsChanges.sink { models in
                if let model = models.first(where: { $0 == .openCodeCustom(name: "sample-1") }) { labels.append(model.displayName) }
            }
            defer { subscription.cancel() }
            api.rebuildAvailableModels()
            let ids = api.availableModels
            let before = ModelOverridesSettingsView.computeSections(from: ids)
            let captured = CLIPickerProjection.capture(codex: false, openCode: true, grokBuild: false)
            AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels(
                .init(options: [option("sample-1", "Updated"), option("sample-2", "Sample 2")], currentModelRaw: nil), for: .openCode
            )
            api.rebuildAvailableModels()
            XCTAssertEqual(AgentModelOptionLabels(captured.openCode ?? []).label(for: "sample-1"), "Sample 1")
            let next = CLIPickerProjection.capture(codex: false, openCode: true, grokBuild: false)
            XCTAssertEqual(AgentModelOptionLabels(next.openCode ?? []).label(for: "sample-1"), "Updated")
            XCTAssertEqual(api.availableModels, ids)
            XCTAssertEqual(labels, ["Sample 1", "Updated"])
            let after = ModelOverridesSettingsView.computeSections(from: api.availableModels)
            let sampleIDs: Set<AIModel> = [.openCodeCustom(name: "sample-1"), .openCodeCustom(name: "sample-2")]
            let original = before.first { $0.provider == .openCode }?.models.filter { sampleIDs.contains($0.model) }
            let refreshed = after.first { $0.provider == .openCode }?.models.filter { sampleIDs.contains($0.model) }
            XCTAssertEqual(original?.map(\.displayName), ["Sample 1", "Sample 2"])
            XCTAssertEqual(refreshed?.map(\.displayName), ["Sample 2", "Updated"])
            api.isOpenCodeConnected = false
            api.rebuildAvailableModels()
            XCTAssertFalse(api.availableModels.contains { $0.providerType == .openCode })
        }
    }

    func testAvailabilityRemainsWindowLocalOnOrderHit() throws {
        let owner = CLIPickerProjection.Order()
        let fence = CodexManagedSessionFence()
        let row = AIModel.openCodeCustom(name: "upcoming")
        let projection = try CLIPickerProjection.testProjection(openCode: [option("upcoming", "Upcoming")], grokBuild: nil)
        let privateModel = AIModel.openaiCustom(name: "private")
        let before = AIModel.test_withAvailabilityDefinitions([(row, .distantFuture)]) {
            CLIPickerProjection.orderedModels([privateModel], cliGroups: projection.orderedGroups(reusing: owner, fence: fence))
        }
        XCTAssertEqual(before, [privateModel])
        let after = AIModel.test_withAvailabilityDefinitions([(row, .distantPast)]) {
            CLIPickerProjection.orderedModels([], cliGroups: projection.orderedGroups(reusing: owner, fence: fence))
        }
        XCTAssertEqual(after, [row])
        XCTAssertEqual(owner.materializations, 1)
    }

    func testOrderedIdentitiesAndLabels() throws {
        try withPickerCatalog(count: 2) {
            let projected = projectedGroups()
            XCTAssertEqual(projected, originalGroups())
            let rows = projected.filter { $0.providerType != .codex || $0.rawValue.hasPrefix("codex_cli_gpt-5.4-") }
            XCTAssertEqual(rows.map { "\($0.rawValue)=\($0.displayName)" }, [
                "codex_cli_gpt-5.4-low=CLI·GPT-5.4 Low", "codex_cli_gpt-5.4-medium=CLI·GPT-5.4 Medium",
                "codex_cli_gpt-5.4-high=CLI·GPT-5.4 High", "codex_cli_gpt-5.4-xhigh=CLI·GPT-5.4 XHigh",
                "grokbuild_custom_default=Default", "grokbuild_custom_sample-2=Sample 2", "grokbuild_custom_sample-1=Sample 1",
                "opencode_custom_sample-2=Sample 2", "opencode_custom_sample-1=Sample 1"
            ])
        }
    }

    func testOversizedCatalogRendersAndEvictsThePriorOrder() {
        let owner = CLIPickerProjection.Order()
        let fence = CodexManagedSessionFence()
        let rows = [option("small", "Small")]
        let small = CLIPickerProjection(data: nil, records: [], codex: nil, openCode: rows, grokBuild: nil)
        let large = CLIPickerProjection(
            data: Data(count: CodexDynamicModelStore.optionsBudget + 1),
            records: [], codex: nil, openCode: rows, grokBuild: nil
        )
        let expected = small.orderedGroups()
        XCTAssertEqual(small.orderedGroups(reusing: owner, fence: fence), expected)
        XCTAssertEqual(large.orderedGroups(reusing: owner, fence: fence), expected)
        XCTAssertEqual(owner.materializations, 1)
        XCTAssertEqual(small.orderedGroups(reusing: owner, fence: fence), expected)
        XCTAssertEqual(owner.materializations, 2)
    }

    func testExpandedModelsCanExceedTheCacheLimitEvenWhenSortKeysFit() {
        let owner = CLIPickerProjection.Order()
        let fence = CodexManagedSessionFence()
        let id = String(repeating: "a", count: CodexDynamicModelStore.optionsBudget / 2 + 1)
        let projection = CLIPickerProjection(
            data: nil, records: [], codex: nil, openCode: [option(id, "A")], grokBuild: nil
        )
        for _ in 0 ..< 2 {
            let rows = projection.orderedGroups(reusing: owner, fence: fence)
            XCTAssertEqual(rows[.openCode], [.openCodeCustom(name: id)])
        }
        XCTAssertEqual(owner.materializations, 2)
    }

    func testRepeatedWindowsReuseAllThreeProviderOrders() throws {
        let fence = CodexManagedSessionFence()
        let order = CLIPickerProjection.Order()
        try withPickerCatalog(count: 10) {
            let expected = originalGroups()
            XCTAssertEqual(expected.count(where: { $0.providerType == .openCode }), 10)
            for _ in 0 ..< 5 {
                XCTAssertEqual(projectedGroups(order: order, fence: fence), expected)
                XCTAssertEqual(order.materializations, 3)
            }
        }
    }

    private func makeAPISettings(preferences: ProviderModelPreferences? = nil) -> APISettingsViewModel {
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        return APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false,
            modelPreferences: preferences,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
    }

    func testProviderPickersShareSettingsAcrossWindowsAndResetTheCurrentSelection() throws {
        let suite = "ProviderPickerWindows.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ProviderModelPreferences(defaults: defaults)
        let first = makeAPISettings(preferences: preferences)
        let second = makeAPISettings(preferences: preferences)
        defer {
            first.prepareForWindowClose()
            second.prepareForWindowClose()
        }
        second.loadNonSecretStoredData()
        XCTAssertTrue(second.includeDefaultOpenRouterModels)
        XCTAssertNil(defaults.object(forKey: "includeDefaultOpenRouterModels"))

        let modelHits = OSAllocatedUnfairLock(initialState: 0)
        let includeDefaultHits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = second.ollamaModel
        } onChange: {
            modelHits.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = second.includeDefaultOpenRouterModels
        } onChange: {
            includeDefaultHits.withLock { $0 += 1 }
        }
        first.ollamaModel = "qwen3:32b"
        XCTAssertEqual(modelHits.withLock { $0 }, 1)
        XCTAssertEqual(includeDefaultHits.withLock { $0 }, 0)
        first.includeDefaultOpenRouterModels = false
        XCTAssertEqual(includeDefaultHits.withLock { $0 }, 1)
        XCTAssertFalse(second.includeDefaultOpenRouterModels)
        XCTAssertEqual(second.ollamaModel, "qwen3:32b")
        second.ollamaModel = ""
        XCTAssertEqual(first.ollamaModel, "")
        XCTAssertEqual(defaults.string(forKey: "ollamaModel"), "")
    }

    func testCoalescedCLIRefreshCorrectsIntermediateAvailabilityAndReplay() async {
        let api = makeAPISettings()
        defer { api.prepareForWindowClose() }
        let initial = api.isCodexConnected
        let corrected = expectation(description: "Subscribers see the final Codex state")
        var availability: [Bool] = []
        var direct: [Bool] = []
        var subscriptions = Set<AnyCancellable>()
        api.events.agentAvailabilityChanges.sink {
            availability.append($0.codexAvailable)
            if availability.count == 3 { corrected.fulfill() }
        }.store(in: &subscriptions)
        api.events.directConnectedCLIProvidersChanges.sink {
            direct.append($0.contains(.codexExec))
        }.store(in: &subscriptions)

        api.isCodexConnected.toggle()
        api.applyCLIAvailability(standalone: false, runtime: false, devin: false)
        XCTAssertEqual(api.agentAvailability.codexAvailable, !initial)
        api.isCodexConnected = initial
        await fulfillment(of: [corrected], timeout: 2)
        XCTAssertEqual(availability, [initial, !initial, initial])
        XCTAssertEqual(direct, availability)
        XCTAssertEqual(api.agentAvailability.codexAvailable, initial)
        XCTAssertEqual(api.directConnectedCLIProviders.contains(.codexExec), initial)
        var replay: Bool?
        api.events.agentAvailabilityChanges.first().sink { replay = $0.codexAvailable }.store(in: &subscriptions)
        XCTAssertEqual(replay, initial)
    }

    func testAPISettingsObservationTracksPropertiesIndependentlyAndBridgesCombine() async {
        let api = makeAPISettings()
        defer { api.prepareForWindowClose() }
        let initial = api.isClaudeCodeConnected
        let readiness = expectation(description: "Key validation changed")
        let autoApply = expectation(description: "CLI connection changed")
        var initializedValues: [Bool] = []
        var availabilityValues: [Bool] = []
        var validationCount = 0
        var onboardingCount = 0
        var autoApplyCount = 0
        var cancellables = Set<AnyCancellable>()
        api.events.isCLIAvailabilityInitializedChanges.sink { initializedValues.append($0) }.store(in: &cancellables)
        api.events.agentAvailabilityChanges.sink { availabilityValues.append($0.claudeCodeAvailable) }.store(in: &cancellables)
        api.events.contextBuilderProviderValidationChanges.dropFirst().sink { _ in validationCount += 1 }.store(in: &cancellables)
        api.events.providerReadinessChanges.sink { readiness.fulfill() }.store(in: &cancellables)
        api.events.onboardingProviderStatusChanges.sink { onboardingCount += 1 }.store(in: &cancellables)
        api.events.recommendationAutoApplyTriggerChanges.dropFirst().sink {
            autoApplyCount += 1
            autoApply.fulfill()
        }.store(in: &cancellables)

        XCTAssertEqual(initializedValues, [true])
        XCTAssertEqual(availabilityValues, [initial])
        let claudeHits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = api.isClaudeCodeConnected
        } onChange: {
            claudeHits.withLock { $0 += 1 }
        }

        api.openRouterModelsSearchText = "claude"
        api.isAnthropicKeyValid = true
        await fulfillment(of: [readiness], timeout: 2)
        XCTAssertEqual(claudeHits.withLock { $0 }, 0)
        XCTAssertEqual(onboardingCount, 0)
        XCTAssertEqual(autoApplyCount, 0)

        api.setContextBuilderProviderVerified(.codexExec, verified: true)
        XCTAssertEqual(validationCount, 1)
        XCTAssertEqual(autoApplyCount, 0)

        api.isClaudeCodeConnected.toggle()
        XCTAssertEqual(claudeHits.withLock { $0 }, 1)
        await fulfillment(of: [autoApply], timeout: 2)
        XCTAssertEqual(api.agentAvailability.claudeCodeAvailable, !initial)
        XCTAssertEqual(api.directConnectedCLIProviders.contains(.claudeCode), !initial)
        XCTAssertEqual(availabilityValues, [initial, !initial])
        XCTAssertEqual(onboardingCount, 1)
        XCTAssertEqual(autoApplyCount, 1)
    }
}
