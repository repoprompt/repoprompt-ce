import Foundation
import Observation
import os
@testable import RepoPromptSecureStorage
@testable import RepoPromptSettingsUI
import XCTest

@MainActor
final class SecureStorageRepairViewModelTests: XCTestCase {
    func testInitializationDoesNotScanUntilUserInvokesScan() async {
        let legacy = CountingSecureStorageBackend()
        let target = CountingSecureStorageBackend()
        let service = SecureStorageRepairService(
            accounts: [.anthropicAPI],
            legacyStore: legacy,
            targetStore: target
        )

        let viewModel = SecureStorageRepairViewModel(service: service)

        XCTAssertTrue(viewModel.isAvailable)
        XCTAssertFalse(viewModel.hasScanned)
        XCTAssertEqual(legacy.getCount, 0)
        XCTAssertEqual(target.getCount, 0)

        await viewModel.scan()

        XCTAssertTrue(viewModel.hasScanned)
        XCTAssertEqual(viewModel.records.map(\.state), [.absent])
        XCTAssertEqual(legacy.getCount, 1)
        XCTAssertEqual(target.getCount, 0)
    }

    func testScanUpdatesRecordsWithoutInvalidatingTheObservedActiveAccount() async {
        let service = SecureStorageRepairService(
            accounts: [.anthropicAPI],
            legacyStore: CountingSecureStorageBackend(),
            targetStore: CountingSecureStorageBackend()
        )
        let viewModel = SecureStorageRepairViewModel(service: service)
        let activeAccountHits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = viewModel.activeAccount
        } onChange: {
            activeAccountHits.withLock { $0 += 1 }
        }

        let recordsHits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = viewModel.records
        } onChange: {
            recordsHits.withLock { $0 += 1 }
        }

        await viewModel.scan()
        XCTAssertEqual(viewModel.records.map(\.state), [.absent])
        XCTAssertEqual(recordsHits.withLock { $0 }, 1)
        XCTAssertEqual(activeAccountHits.withLock { $0 }, 0)

        let result = await viewModel.importAccount(.anthropicAPI)
        XCTAssertEqual(result?.state, .absent)
        XCTAssertEqual(activeAccountHits.withLock { $0 }, 1)
        XCTAssertNil(viewModel.activeAccount)
    }
}

private final class CountingSecureStorageBackend: SecureKeyValueStorageBackend, @unchecked Sendable {
    let persistsValuesAcrossLaunches = true

    private(set) var getCount = 0
    private let lock = NSLock()

    func save(_ value: String, for key: String, accessMode: KeychainAccessMode) throws {}

    func get(for key: String, accessMode: KeychainAccessMode) throws -> String {
        lock.lock()
        getCount += 1
        lock.unlock()
        throw KeychainService.KeychainError.itemNotFound
    }

    func delete(for key: String, accessMode: KeychainAccessMode) throws {}
}
