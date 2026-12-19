import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import XCTest

final class OpenCodeACPModelPollingOwnerTests: XCTestCase {
    func testParametersRequireAvailableMetadataForTheExactWorkspaceAndAdvertisedModel() {
        let key = OpenCodeACPModelParameterKey(workspacePath: "/repo", modelRaw: "Vendor/Model")
        let set = ACPModelParameterSet(baseModelRaw: "vendor/model", parameters: [])
        func observation(_ state: OpenCodeACPModelParameterState) -> OpenCodeACPModelParameterSnapshot {
            .init(key: key, state: state, updatedAt: Date())
        }

        let available = observation(.available(set))
        XCTAssertEqual(available.parameterSet(workspacePath: "/repo/child/..", modelRaw: " VENDOR/model "), set)
        XCTAssertNil(available.parameterSet(workspacePath: nil, modelRaw: "vendor/model"))
        XCTAssertNil(available.parameterSet(workspacePath: "/other", modelRaw: "vendor/model"))
        XCTAssertNil(available.parameterSet(workspacePath: "/repo", modelRaw: "vendor/other"))
        let mismatched = observation(.available(.init(baseModelRaw: "vendor/other", parameters: [])))
        XCTAssertNil(mismatched.parameterSet(workspacePath: "/repo", modelRaw: "vendor/model"))
        XCTAssertNil(observation(.loading).parameterSet(workspacePath: "/repo", modelRaw: "vendor/model"))
        XCTAssertNil(observation(.noUsableParameters).parameterSet(workspacePath: "/repo", modelRaw: "vendor/model"))
    }

    private struct RefreshClient: OpenCodeACPModelDiscoveryClient {
        let result: ACPDiscoveredSessionModels?
        let failure: (any Error)?

        func discoverModels(workspacePath _: String?, modelRaw _: String?) async throws -> OpenCodeACPModelDiscoveryResult? {
            if let failure { throw failure }
            guard let result else { return nil }
            return OpenCodeACPModelDiscoveryResult(catalog: result, parameterState: nil)
        }
    }

    func testIdenticalRefreshVerifiesWarmCatalogAndShutdownStopsRefresh() async {
        let catalog = ACPDiscoveredSessionModels(
            options: [.init(rawValue: "warm", displayName: "Warm", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
            currentModelRaw: "warm"
        )
        let service = OpenCodeACPModelPollingService(
            client: RefreshClient(result: catalog, failure: nil),
            registry: .init(update: { _ in false }, snapshot: { catalog }, snapshotAfterWarm: { catalog })
        )
        let warm = await service.latestSnapshot()
        XCTAssertEqual(warm?.isLiveDiscovery, false)
        let outcome = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(outcome, .unchanged)
        let live = await service.latestSnapshot()
        XCTAssertEqual(live?.models, warm?.models)
        XCTAssertEqual(live?.isLiveDiscovery, true)
        await service.shutdown()
        let stopped = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(stopped, .skipped)
    }

    func testInjectedRegistryWarmsAndPublishesNormalizedCatalog() async {
        final class RegistryBox {
            var snapshot: ACPDiscoveredSessionModels?
            var warmCount = 0
            var updateCount = 0
        }
        let box = RegistryBox()
        let input = ACPDiscoveredSessionModels(
            options: [.init(rawValue: "input", displayName: "Input", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
            currentModelRaw: "input"
        )
        let normalized = ACPDiscoveredSessionModels(
            options: [.init(rawValue: "normalized", displayName: "Normalized", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
            currentModelRaw: "normalized"
        )
        let registry = OpenCodeACPModelPollingService.Registry(
            update: { _ in box.updateCount += 1
                box.snapshot = normalized
                return true
            },
            snapshot: { box.snapshot },
            snapshotAfterWarm: { box.warmCount += 1
                return box.snapshot
            }
        )
        let service = OpenCodeACPModelPollingService(client: RefreshClient(result: input, failure: nil), registry: registry)
        let before = await service.latestSnapshot()
        XCTAssertNil(before)
        XCTAssertEqual(box.warmCount, 1)
        let result = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(result, .updated)
        let snapshot = await service.latestSnapshot()
        XCTAssertEqual(snapshot?.models, normalized)
        XCTAssertEqual(snapshot?.isLiveDiscovery, true)
        XCTAssertEqual(box.updateCount, 1)
        await service.shutdown()
    }
}
