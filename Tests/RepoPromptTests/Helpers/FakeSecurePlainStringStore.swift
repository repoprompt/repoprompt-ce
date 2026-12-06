import Foundation
@testable import RepoPromptApp
import RepoPromptSecureStorage

/// In-memory `SecurePlainStringStoring` double with optional error injection and access-mode recording.
final class FakeSecurePlainStringStore: SecurePlainStringStoring {
    let persistsValuesAcrossLaunches: Bool

    var plainValues: [String: String] = [:]
    var plainGetError: Error?
    var beforePlainRead: ((SecureStorageAccount) -> Void)?
    var saveError: Error?
    var deleteError: Error?
    var failSaveKeys: Set<String> = []

    private(set) var plainGetAccessModes: [KeychainAccessMode] = []
    private(set) var plainSaveAccessModes: [KeychainAccessMode] = []
    private(set) var plainDeleteAccessModes: [KeychainAccessMode] = []
    private(set) var savedPlainValues: [(key: String, value: String)] = []

    init(
        plainPayload: String? = nil,
        plainGetError: Error? = nil,
        saveError: Error? = nil,
        deleteError: Error? = nil,
        persistsValuesAcrossLaunches: Bool = true
    ) {
        if let plainPayload {
            plainValues[AgentPermissionSecureDomain.codex.storageKey] = plainPayload
        }
        self.plainGetError = plainGetError
        self.saveError = saveError
        self.deleteError = deleteError
        self.persistsValuesAcrossLaunches = persistsValuesAcrossLaunches
    }

    static func failing(
        _ error: Error = KeychainService.KeychainError.interactionNotAllowed,
        persistsValuesAcrossLaunches: Bool = true
    ) -> FakeSecurePlainStringStore {
        FakeSecurePlainStringStore(
            plainGetError: error,
            saveError: error,
            deleteError: error,
            persistsValuesAcrossLaunches: persistsValuesAcrossLaunches
        )
    }

    func getPlainValue(for account: SecureStorageAccount, accessMode: KeychainAccessMode) throws -> String? {
        plainGetAccessModes.append(accessMode)
        beforePlainRead?(account)
        if let plainGetError {
            throw plainGetError
        }
        return plainValues[account.identifier]
    }

    func savePlainValue(
        _ value: String,
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode
    ) throws {
        plainSaveAccessModes.append(accessMode)
        if let saveError {
            throw saveError
        }
        if failSaveKeys.contains(account.identifier) {
            throw KeychainService.KeychainError.invalidData
        }
        plainValues[account.identifier] = value
        savedPlainValues.append((key: account.identifier, value: value))
    }

    func deletePlainValue(for account: SecureStorageAccount, accessMode: KeychainAccessMode) throws {
        plainDeleteAccessModes.append(accessMode)
        if let deleteError {
            throw deleteError
        }
        plainValues.removeValue(forKey: account.identifier)
    }
}
