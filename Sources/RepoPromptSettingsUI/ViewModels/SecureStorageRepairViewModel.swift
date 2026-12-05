import Combine
import Foundation
import RepoPromptSecureStorage

@MainActor
package final class SecureStorageRepairViewModel: ObservableObject {
    @Published package private(set) var records: [SecureStorageRepairRecord] = []
    @Published package private(set) var hasScanned = false
    @Published package private(set) var isScanning = false
    @Published package private(set) var activeAccount: SecureStorageAccount?

    private let service: SecureStorageRepairService?

    package init(service: SecureStorageRepairService? = SecureStorageRepairService.makeForCurrentRuntime()) {
        self.service = service
    }

    package var isAvailable: Bool {
        service != nil
    }

    package func scan() async {
        guard let service else { return }
        isScanning = true
        records = await service.scan()
        hasScanned = true
        isScanning = false
    }

    package func importAccount(
        _ account: SecureStorageAccount,
        replaceExistingTarget: Bool = false
    ) async -> SecureStorageRepairRecord? {
        guard let service else { return nil }
        activeAccount = account
        let resolution: SecureStorageConflictResolution = replaceExistingTarget ? .replaceTarget : .preserveTarget
        let record = await service.importAccount(account, resolution: resolution)
        update(record)
        activeAccount = nil
        return record
    }

    package func deleteLegacy(_ account: SecureStorageAccount) async {
        guard let service else { return }
        activeAccount = account
        let record = await service.deleteLegacy(account, confirmed: true)
        update(record)
        activeAccount = nil
    }

    private func update(_ record: SecureStorageRepairRecord) {
        if let index = records.firstIndex(where: { $0.account == record.account }) {
            records[index] = record
        } else {
            records.append(record)
        }
    }
}
