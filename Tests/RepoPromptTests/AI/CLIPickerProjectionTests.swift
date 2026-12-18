import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import XCTest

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

    func testCapturedLabelsPreserveFirstMatchAndUnicode() {
        let ascii = CLIPickerProjection.Labels([option("Foo", "First"), option("foo", "Second")])
        XCTAssertEqual(ascii.label(for: " foo "), "First")
        XCTAssertEqual(ascii.label(for: "  "), "  ")
        XCTAssertEqual(ascii.label(for: "Unknown"), "Unknown")
        let options = [option("Straße", "Original"), option("STRASSE", "Other")]
        let unicode = CLIPickerProjection.Labels(options)
        XCTAssertEqual(unicode.label(for: "STRASSE"), options.first { $0.rawValue.caseInsensitiveCompare("STRASSE") == .orderedSame }?.displayName)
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
            let subscription = api.$availableModels.sink { models in
                if let model = models.first(where: { $0 == .openCodeCustom(name: "sample-1") }) { labels.append(model.displayName) }
            }
            defer { subscription.cancel() }
            api.rebuildAvailableModels()
            let ids = api.availableModels
            let captured = CLIPickerProjection.capture(codex: false, openCode: true, grokBuild: false)
            AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels(
                .init(options: [option("sample-1", "Updated"), option("sample-2", "Sample 2")], currentModelRaw: nil), for: .openCode
            )
            api.rebuildAvailableModels()
            XCTAssertEqual(CLIPickerProjection.Labels(captured.openCode ?? []).label(for: "sample-1"), "Sample 1")
            let next = CLIPickerProjection.capture(codex: false, openCode: true, grokBuild: false)
            XCTAssertEqual(CLIPickerProjection.Labels(next.openCode ?? []).label(for: "sample-1"), "Updated")
            XCTAssertEqual(api.availableModels, ids)
            XCTAssertEqual(labels, ["Sample 1", "Updated"])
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
}

@MainActor
final class CLIPickerProjectionBenchmarkTests: XCTestCase {
    func testRepeatedWindowPickerWorkload() throws {
        // Keep the routine fixture small. Use 100 and 1,000 per provider for local scale measurements.
        let count = 10
        let fence = CodexManagedSessionFence()
        try withPickerCatalog(count: count) {
            let expected = originalGroups()
            XCTAssertEqual(expected.count(where: { $0.providerType == .openCode }), count)
            for windows in [1, 54, 107] {
                var measurements: [String: [Double]] = [:]
                for trial in 0 ..< 5 {
                    let modes = trial.isMultiple(of: 2) ? ["local", "cold", "warm"] : ["cold", "local", "warm"]
                    for mode in modes {
                        let order = mode == "local" ? nil : CLIPickerProjection.Order()
                        if mode == "warm" { XCTAssertEqual(projectedGroups(order: order, fence: fence), expected) }
                        let start = DispatchTime.now().uptimeNanoseconds
                        var last: [AIModel] = []
                        for _ in 0 ..< windows {
                            last = projectedGroups(order: order, fence: fence)
                        }
                        measurements[mode, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                        XCTAssertEqual(last, expected)
                        if let order { XCTAssertEqual(order.materializations, 3) }
                    }
                }
                for (mode, samples) in measurements {
                    print("PICKER \(mode) options=\(count) windows=\(windows) ms=\(samples.sorted())")
                }
            }
        }
    }
}
