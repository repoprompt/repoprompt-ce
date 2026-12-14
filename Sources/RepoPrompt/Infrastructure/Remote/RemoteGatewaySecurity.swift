import CryptoKit
import Foundation
import RepoPromptRemoteProtocol
import RepoPromptSecureStorage
import Security

enum RemoteGatewaySecurityError: LocalizedError {
    case keychainFailure(OSStatus)
    case pairingSecretInvalid
    case pairingSecretExpired
    case endpointBindingInvalid
    case unsupportedProtocol(Int)
    case deviceCredentialUnavailable
    case attemptUnavailable
    case confirmationRejected
    case pairingInProgress
    case alreadyPaired
    case invalidNickname
    case duplicateNickname
    case gatewayUnavailable
    case storageResetUnavailable

    var response: RemoteErrorResponse {
        let code = switch self {
        case .pairingSecretExpired: "pairing_expired"
        case .pairingSecretInvalid, .attemptUnavailable: "pairing_unavailable"
        case .endpointBindingInvalid: "endpoint_mismatch"
        case .unsupportedProtocol: "unsupported_protocol_version"
        case .confirmationRejected: "pairing_confirmation_rejected"
        case .pairingInProgress: "pairing_in_progress"
        case .alreadyPaired: "already_paired"
        case .gatewayUnavailable: "gateway_unavailable"
        case .storageResetUnavailable: "pairing_storage_unavailable"
        default: "pairing_storage_unavailable"
        }
        return .init(code: code, message: localizedDescription, retryable: code == "pairing_storage_unavailable" || code == "gateway_unavailable")
    }

    var errorDescription: String? {
        switch self {
        case let .keychainFailure(status):
            "Remote credential storage failed (Keychain status \(status))."
        case .pairingSecretInvalid:
            "This pairing code is no longer available. Generate a new code on your Mac."
        case .pairingSecretExpired:
            "This pairing attempt expired. Generate a new code on your Mac."
        case .endpointBindingInvalid:
            "The authenticated Iroh endpoint binding is invalid."
        case let .unsupportedProtocol(version):
            "The pairing request uses unsupported protocol version \(version)."
        case .deviceCredentialUnavailable:
            "No paired device credential is available."
        case .attemptUnavailable:
            "This pairing attempt is no longer available. Generate a new code on your Mac."
        case .confirmationRejected:
            "The Mac could not verify this pairing confirmation. Generate a new code on your Mac."
        case .pairingInProgress:
            "A phone is already confirming this code. Resume on that phone or generate a new code."
        case .alreadyPaired:
            "This device is already paired. Unpair it in Mac Settings to pair it again."
        case .invalidNickname:
            "Enter a nickname between 1 and 128 characters."
        case .duplicateNickname:
            "Another paired device already uses that nickname."
        case .gatewayUnavailable:
            "Remote is unavailable on your Mac. Enable Remote in Mac Settings to resume."
        case .storageResetUnavailable:
            "Pairing storage can be reset when the existing record is unreadable."
        }
    }
}

struct RemoteGatewayKeychain {
    private static let accessMode = KeychainAccessMode.nonInteractive(reason: .backgroundAvailabilityCheck)
    static let shared = Self(backend: SecureKeyValueStorageFactory.defaultBackend())

    let backend: any SecureKeyValueStorageBackend

    func read(_ account: SecureStorageAccount) throws -> Data? {
        do {
            let value = try backend.get(for: account.identifier, accessMode: Self.accessMode)
            guard value != "revoked" else { return nil }
            guard let data = Data(base64Encoded: value) else { throw KeychainService.KeychainError.invalidData }
            return data
        } catch KeychainService.KeychainError.itemNotFound {
            return nil
        }
    }

    func write(_ data: Data, for account: SecureStorageAccount) throws {
        try backend.save(data.base64EncodedString(), for: account.identifier, accessMode: Self.accessMode)
    }

    func remove(_ account: SecureStorageAccount) throws {
        try backend.save("revoked", for: account.identifier, accessMode: Self.accessMode)
    }
}

private func remoteRandomBytes(byteCount: Int) throws -> Data {
    var bytes = Data(count: byteCount)
    let status = bytes.withUnsafeMutableBytes { buffer in
        SecRandomCopyBytes(kSecRandomDefault, byteCount, buffer.baseAddress!)
    }
    guard status == errSecSuccess else {
        throw RemoteGatewaySecurityError.keychainFailure(status)
    }
    return bytes
}

private func remoteBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .trimmingCharacters(in: CharacterSet(charactersIn: "="))
}

struct RemoteStoredDeviceCredential: Codable, Equatable {
    let deviceID: String
    let credential: String
    let expiresAt: Date
    var deviceName: String
    let irohPeerEndpointID: String
    var pairingAttemptID: UUID? = nil
}

enum RemoteConstantTimeComparison {
    /// Compares every byte up to the larger input length. Pairing callers hash
    /// both inputs first, so production comparisons always process 32 bytes.
    static func equals(_ lhs: Data, _ rhs: Data) -> Bool {
        let lhsBytes = [UInt8](lhs)
        let rhsBytes = [UInt8](rhs)
        let count = max(lhsBytes.count, rhsBytes.count)
        var difference = UInt64(lhsBytes.count ^ rhsBytes.count)
        for index in 0 ..< count {
            let lhsByte = index < lhsBytes.count ? lhsBytes[index] : 0
            let rhsByte = index < rhsBytes.count ? rhsBytes[index] : 0
            difference |= UInt64(lhsByte ^ rhsByte)
        }
        return difference == 0
    }
}

enum RemoteCredentialAuthority {
    static func accepts(
        authorizationHeader: String?,
        credential: RemoteStoredDeviceCredential?,
        at date: Date = Date()
    ) -> Bool {
        guard let credential,
              date < credential.expiresAt,
              let authorizationHeader,
              authorizationHeader.hasPrefix("Bearer ")
        else { return false }
        let bearer = authorizationHeader.dropFirst("Bearer ".count)
        guard bearer.utf8.count <= 256 else { return false }
        let received = Data(SHA256.hash(data: Data(bearer.utf8)))
        let expected = Data(SHA256.hash(data: Data(credential.credential.utf8)))
        return RemoteConstantTimeComparison.equals(received, expected)
    }

    static func acceptsIroh(
        authorizationHeader: String?,
        deviceID: String,
        authenticatedPeerEndpointID: String,
        credential: RemoteStoredDeviceCredential?,
        at date: Date = Date()
    ) -> Bool {
        guard let credential,
              credential.deviceID == deviceID,
              credential.irohPeerEndpointID == authenticatedPeerEndpointID
        else { return false }
        return accepts(authorizationHeader: authorizationHeader, credential: credential, at: date)
    }
}

private struct RemoteStoredNotificationRegistration: Codable, Equatable {
    let registration: RemoteNotificationRegistration
    let updatedAt: Date
}

struct RemotePendingPairingSecret: Codable, Equatable {
    let value: String
    let expiresAt: Date
}

struct RemotePendingPairing: Codable, Equatable {
    let attemptID: UUID
    let secretDigest: Data
    let serverEndpointID: String
    let expiresAt: Date
    var credential: RemoteStoredDeviceCredential
}

/// One Keychain item is the transaction boundary for prepare, promotion and revocation.
struct RemoteStoredPairingState: Codable, Equatable {
    private struct LegacyState: Decodable {
        let version: Int
        let active: RemoteStoredDeviceCredential?
        let pending: RemotePendingPairing?
        let advertisement: RemotePendingPairingSecret?
    }

    let version: Int
    var devices: [RemoteStoredDeviceCredential]
    var pending: RemotePendingPairing?
    var advertisement: RemotePendingPairingSecret?

    init(
        devices: [RemoteStoredDeviceCredential] = [],
        pending: RemotePendingPairing? = nil,
        advertisement: RemotePendingPairingSecret? = nil
    ) {
        version = 2
        self.devices = devices
        self.pending = pending
        self.advertisement = advertisement
    }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(Self.self, from: data), state.version == 2 {
            return state
        }
        if let state = try? decoder.decode(LegacyState.self, from: data), state.version == 1 {
            return Self(
                devices: state.active.map { [$0] } ?? [],
                pending: state.pending,
                advertisement: state.advertisement
            )
        }
        return try Self(devices: [decoder.decode(RemoteStoredDeviceCredential.self, from: data)])
    }
}

struct RemotePairedDevice: Equatable, Identifiable {
    let id: String
    let nickname: String
    let expiresAt: Date
    let isExpired: Bool
}

enum RemoteDesktopPairingStatus: Equatable {
    case idle
    case codeReady(expiresAt: Date)
    case codeExpired
    case pending(deviceName: String, expiresAt: Date)
    case attemptExpired
    case paired(expiresAt: Date)
    case credentialExpired
    case storageUnavailable
    case storageUnreadable
}

@MainActor
final class RemotePairingManager {
    static let pairingLifetime = RemoteWireProtocol.pairingAttemptLifetime
    static let credentialLifetime: TimeInterval = 60 * 60 * 24 * 30
    static let maximumDeviceNameCharacters = 128

    let desktopInstanceID: String
    private var pendingSecret: RemotePendingPairingSecret? {
        storedState.advertisement
    }

    private var storedState: RemoteStoredPairingState
    private(set) var storageError: Error?
    private let reloadStoredState: (() throws -> RemoteStoredPairingState)?
    private var notificationDevice: RemoteStoredDeviceCredential? {
        storedState.devices.count == 1 ? storedState.devices.first : nil
    }

    private var notificationRegistration: RemoteNotificationRegistration?

    private let now: () -> Date
    private let randomBytes: (Int) throws -> Data
    private let removeNotificationRegistration: () -> Void
    private let persistState: (RemoteStoredPairingState) throws -> Void
    private let encoder = JSONEncoder()

    convenience init() {
        let decoder = JSONDecoder()
        let key = "RepoPrompt.remote.desktopInstanceID"
        let desktopInstanceID: String
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            desktopInstanceID = existing
        } else {
            desktopInstanceID = UUID().uuidString
            UserDefaults.standard.set(desktopInstanceID, forKey: key)
        }
        let notificationRegistration = try? RemoteGatewayKeychain.shared.read(.remoteNotificationRegistration)
            .flatMap { try decoder.decode(RemoteStoredNotificationRegistration.self, from: $0).registration }
        self.init(
            desktopInstanceID: desktopInstanceID,
            notificationRegistration: notificationRegistration,
            now: Date.init,
            randomBytes: remoteRandomBytes,
            reloadStoredState: {
                try RemoteGatewayKeychain.shared.read(.remotePairedDevice)
                    .map(RemoteStoredPairingState.decode) ?? RemoteStoredPairingState()
            },
            removeNotificationRegistration: {
                try? RemoteGatewayKeychain.shared.remove(.remoteNotificationRegistration)
            },
            persistState: { state in
                if state.pending == nil, state.advertisement == nil, state.devices.count <= 1 {
                    if let device = state.devices.first {
                        try RemoteGatewayKeychain.shared.write(JSONEncoder().encode(device), for: .remotePairedDevice)
                    } else {
                        try RemoteGatewayKeychain.shared.remove(.remotePairedDevice)
                    }
                } else {
                    try RemoteGatewayKeychain.shared.write(JSONEncoder().encode(state), for: .remotePairedDevice)
                }
            }
        )
    }

    init(
        desktopInstanceID: String,
        storedState: RemoteStoredPairingState = .init(),
        notificationRegistration: RemoteNotificationRegistration? = nil,
        now: @escaping () -> Date,
        randomBytes: @escaping (Int) throws -> Data,
        reloadStoredState: (() throws -> RemoteStoredPairingState)? = nil,
        removeNotificationRegistration: @escaping () -> Void = {},
        persistState: @escaping (RemoteStoredPairingState) throws -> Void
    ) {
        self.desktopInstanceID = desktopInstanceID
        self.storedState = storedState
        self.notificationRegistration = notificationRegistration
        self.now = now
        self.randomBytes = randomBytes
        self.reloadStoredState = reloadStoredState
        self.removeNotificationRegistration = removeNotificationRegistration
        self.persistState = persistState
        retryStorageRead()
    }

    func retryStorageRead() {
        guard let reloadStoredState else { return }
        do {
            storedState = try reloadStoredState()
            storageError = nil
        } catch {
            storageError = error
        }
    }

    var hasStoredPairing: Bool {
        !storedState.devices.isEmpty || storedState.pending != nil || pendingSecret != nil
    }

    var pairedDevices: [RemotePairedDevice] {
        guard storageError == nil else { return [] }
        let date = now()
        return storedState.devices.map {
            RemotePairedDevice(id: $0.deviceID, nickname: $0.deviceName, expiresAt: $0.expiresAt, isExpired: $0.expiresAt <= date)
        }
    }

    var isPaired: Bool {
        storageError == nil && storedState.devices.contains { now() < $0.expiresAt }
    }

    var status: RemoteDesktopPairingStatus {
        if let storageError {
            let unreadable = storageError is DecodingError
                || (storageError as? KeychainService.KeychainError) == .invalidData
            return unreadable ? .storageUnreadable : .storageUnavailable
        }
        if let pending = storedState.pending {
            return now() < pending.expiresAt
                ? .pending(deviceName: pending.credential.deviceName, expiresAt: pending.expiresAt)
                : .attemptExpired
        }
        if let pendingSecret {
            return now() < pendingSecret.expiresAt ? .codeReady(expiresAt: pendingSecret.expiresAt) : .codeExpired
        }
        if let expiry = storedState.devices.map(\.expiresAt).filter({ now() < $0 }).min() {
            return .paired(expiresAt: expiry)
        }
        return storedState.devices.isEmpty ? .idle : .credentialExpired
    }

    var pairedDeviceID: String? {
        guard let notificationDevice, now() < notificationDevice.expiresAt, storageError == nil else { return nil }
        return notificationDevice.deviceID
    }

    var pairedCredential: String? {
        guard pairedDeviceID != nil else { return nil }
        return notificationDevice?.credential
    }

    func credentialFingerprint(deviceID: String) -> Data? {
        guard storageError == nil,
              let device = storedState.devices.first(where: { $0.deviceID == deviceID && now() < $0.expiresAt })
        else { return nil }
        return Data(SHA256.hash(data: Data(device.credential.utf8)))
    }

    func renameDevice(id: String, nickname: String) throws {
        if let storageError { throw storageError }
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= Self.maximumDeviceNameCharacters else {
            throw RemoteGatewaySecurityError.invalidNickname
        }
        guard let index = storedState.devices.firstIndex(where: { $0.deviceID == id }) else {
            throw RemoteGatewaySecurityError.deviceCredentialUnavailable
        }
        let endpoint = storedState.devices[index].irohPeerEndpointID
        let replacing = storedState.pending?.credential.irohPeerEndpointID == endpoint
        if storedState.devices.contains(where: { $0.deviceID != id && Self.namesMatch($0.deviceName, name) }) {
            throw RemoteGatewaySecurityError.duplicateNickname
        }
        if !replacing, let pending = storedState.pending, now() < pending.expiresAt,
           Self.namesMatch(pending.credential.deviceName, name)
        {
            throw RemoteGatewaySecurityError.duplicateNickname
        }
        var updated = storedState
        updated.devices[index].deviceName = name
        if replacing { updated.pending?.credential.deviceName = name }
        try save(updated)
    }

    private static func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(rhs) == .orderedSame
    }

    var registeredNotification: RemoteNotificationRegistration? {
        notificationRegistration
    }

    func issueAdvertisement(server: RemoteIrohEndpointAddress) throws -> RemoteIrohPairingAdvertisement {
        if let storageError {
            throw storageError
        }
        let pending = try createPendingSecret()
        try save(.init(devices: storedState.devices, advertisement: pending))
        return makeAdvertisement(server: server, secret: pending)
    }

    func cancelPairing() throws {
        if let storageError { throw storageError }
        try save(.init(devices: storedState.devices))
    }

    func restoreAdvertisement(server: RemoteIrohEndpointAddress) -> RemoteIrohPairingAdvertisement? {
        guard let pendingSecret, case .codeReady = status else { return nil }
        return makeAdvertisement(server: server, secret: pendingSecret)
    }

    private func makeAdvertisement(
        server: RemoteIrohEndpointAddress, secret: RemotePendingPairingSecret
    ) -> RemoteIrohPairingAdvertisement {
        RemoteIrohPairingAdvertisement(
            desktopInstanceID: desktopInstanceID,
            server: server,
            oneTimeSecret: secret.value,
            expiresAt: secret.expiresAt,
            requiresPairingConfirmation: true
        )
    }

    func pairIroh(
        request: RemoteIrohPairingRequest,
        authenticatedPeerEndpointID: String,
        serverEndpointID: String,
        desktop: RemoteDesktopSummary
    ) throws -> RemoteIrohPairingResponse {
        try validateProtocolAndDesktop(
            protocolVersion: request.protocolVersion,
            requestedDesktopInstanceID: request.desktopInstanceID
        )
        guard request.expectedServerEndpointID == serverEndpointID,
              request.clientEndpointID == authenticatedPeerEndpointID,
              Self.isCanonicalEndpointID(serverEndpointID),
              Self.isCanonicalEndpointID(authenticatedPeerEndpointID)
        else {
            throw RemoteGatewaySecurityError.endpointBindingInvalid
        }
        if let storageError {
            throw storageError
        }
        guard !storedState.devices.contains(where: {
            $0.irohPeerEndpointID == authenticatedPeerEndpointID && now() < $0.expiresAt
        }) else { throw RemoteGatewaySecurityError.alreadyPaired }
        guard request.oneTimeSecret.utf8.count <= 256 else {
            throw RemoteGatewaySecurityError.pairingSecretInvalid
        }
        let digest = Data(SHA256.hash(data: Data(request.oneTimeSecret.utf8)))
        if let pending = storedState.pending {
            guard pending.attemptID == request.attemptID,
                  pending.serverEndpointID == serverEndpointID,
                  pending.credential.irohPeerEndpointID == authenticatedPeerEndpointID,
                  RemoteConstantTimeComparison.equals(digest, pending.secretDigest)
            else { throw RemoteGatewaySecurityError.pairingInProgress }
            guard now() < pending.expiresAt else { throw RemoteGatewaySecurityError.pairingSecretExpired }
            return provisionalResponse(for: pending, desktop: desktop)
        }

        try validatePendingSecret(digest)
        let credential = try createCredential(
            deviceName: request.deviceName,
            irohPeerEndpointID: authenticatedPeerEndpointID,
            attemptID: request.attemptID
        )
        guard let attemptID = request.attemptID else {
            // A legacy phone can redeem only a fresh QR; it cannot replace a staged or active pairing.
            try activate(credential)
            return RemoteIrohPairingResponse(
                pairingResponse: pairingResponse(for: credential, desktop: desktop),
                serverEndpointID: serverEndpointID,
                clientEndpointID: authenticatedPeerEndpointID
            )
        }
        let pending = RemotePendingPairing(
            attemptID: attemptID,
            secretDigest: digest,
            serverEndpointID: serverEndpointID,
            expiresAt: now().addingTimeInterval(Self.pairingLifetime),
            credential: credential
        )
        try save(.init(devices: storedState.devices, pending: pending))
        return provisionalResponse(for: pending, desktop: desktop)
    }

    /// Returns true only for the promotion. An authenticated retry returns the same acknowledgment.
    func confirmIroh(
        _ confirmation: RemotePairingConfirmation,
        authenticatedPeerEndpointID: String,
        serverEndpointID: String
    ) throws -> Bool {
        let hello = confirmation.authentication
        try validateProtocolAndDesktop(
            protocolVersion: hello.protocolVersion,
            requestedDesktopInstanceID: hello.desktopInstanceID
        )
        guard hello.expectedServerEndpointID == serverEndpointID else {
            throw RemoteGatewaySecurityError.endpointBindingInvalid
        }
        if let storageError {
            throw storageError
        }
        func matches(_ credential: RemoteStoredDeviceCredential) -> Bool {
            credential.pairingAttemptID == confirmation.attemptID && RemoteCredentialAuthority.acceptsIroh(
                authorizationHeader: "Bearer \(hello.credential)",
                deviceID: hello.deviceID,
                authenticatedPeerEndpointID: authenticatedPeerEndpointID,
                credential: credential,
                at: now()
            )
        }
        if let device = storedState.devices.first(where: { $0.deviceID == hello.deviceID }) {
            guard matches(device) else { throw RemoteGatewaySecurityError.confirmationRejected }
            return false
        }
        guard let pending = storedState.pending else { throw RemoteGatewaySecurityError.attemptUnavailable }
        guard pending.serverEndpointID == serverEndpointID, matches(pending.credential) else {
            throw RemoteGatewaySecurityError.confirmationRejected
        }
        guard now() < pending.expiresAt else { throw RemoteGatewaySecurityError.pairingSecretExpired }
        // Version 1 could stage a duplicate name before upgrading to multiple devices.
        var credential = pending.credential
        credential.deviceName = availableNickname(credential.deviceName, endpoint: credential.irohPeerEndpointID)
        try activate(credential)
        return true
    }

    private func activate(_ credential: RemoteStoredDeviceCredential) throws {
        let otherDevices = storedState.devices.filter { $0.irohPeerEndpointID != credential.irohPeerEndpointID }
        try save(.init(devices: otherDevices + [credential]))
        clearNotificationRegistration()
    }

    func isAuthorizedIroh(
        authorizationHeader: String?,
        deviceID: String,
        authenticatedPeerEndpointID: String
    ) -> Bool {
        storageError == nil && RemoteCredentialAuthority.acceptsIroh(
            authorizationHeader: authorizationHeader,
            deviceID: deviceID,
            authenticatedPeerEndpointID: authenticatedPeerEndpointID,
            credential: storedState.devices.first { $0.deviceID == deviceID },
            at: now()
        )
    }

    func revokeDevice(id: String) throws {
        if let storageError { throw storageError }
        guard let index = storedState.devices.firstIndex(where: { $0.deviceID == id }) else {
            throw RemoteGatewaySecurityError.deviceCredentialUnavailable
        }
        var updated = storedState
        let device = updated.devices.remove(at: index)
        if updated.pending?.credential.irohPeerEndpointID == device.irohPeerEndpointID {
            updated.pending = nil
        }
        try save(updated)
        if updated.devices.isEmpty || notificationRegistration != nil {
            clearNotificationRegistration()
        }
    }

    func revokeAllDevices() throws {
        // Durable credential deletion must succeed before the in-memory paired
        // state changes, otherwise a restart could resurrect a revoked phone.
        if let storageError {
            throw storageError
        }
        try clearPairingStorage()
    }

    func resetUnreadableStorage() throws {
        guard status == .storageUnreadable else {
            throw RemoteGatewaySecurityError.storageResetUnavailable
        }
        try clearPairingStorage()
    }

    private func clearPairingStorage() throws {
        try save(.init())
        storageError = nil
        clearNotificationRegistration()
    }

    private func clearNotificationRegistration() {
        notificationRegistration = nil
        removeNotificationRegistration()
    }

    func registerNotifications(_ registration: RemoteNotificationRegistration) throws {
        guard !registration.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              pairedDeviceID != nil
        else {
            throw RemoteGatewaySecurityError.deviceCredentialUnavailable
        }
        let stored = RemoteStoredNotificationRegistration(registration: registration, updatedAt: now())
        try RemoteGatewayKeychain.shared.write(
            encoder.encode(stored),
            for: .remoteNotificationRegistration
        )
        notificationRegistration = registration
    }

    private func createPendingSecret() throws -> RemotePendingPairingSecret {
        let issuedAt = now()
        let value = try remoteBase64URL(randomBytes(32))
        return RemotePendingPairingSecret(
            value: value,
            expiresAt: issuedAt.addingTimeInterval(Self.pairingLifetime)
        )
    }

    private func validateProtocolAndDesktop(
        protocolVersion: Int,
        requestedDesktopInstanceID: String
    ) throws {
        guard RemoteProtocol.supports(protocolVersion) else {
            throw RemoteGatewaySecurityError.unsupportedProtocol(protocolVersion)
        }
        guard requestedDesktopInstanceID == desktopInstanceID else {
            throw RemoteGatewaySecurityError.pairingSecretInvalid
        }
    }

    private func validatePendingSecret(_ candidateDigest: Data) throws {
        guard let pendingSecret else {
            throw RemoteGatewaySecurityError.pairingSecretInvalid
        }
        guard now() < pendingSecret.expiresAt else {
            throw RemoteGatewaySecurityError.pairingSecretExpired
        }
        let expectedDigest = Data(SHA256.hash(data: Data(pendingSecret.value.utf8)))
        guard RemoteConstantTimeComparison.equals(candidateDigest, expectedDigest) else {
            throw RemoteGatewaySecurityError.pairingSecretInvalid
        }
    }

    private func save(_ state: RemoteStoredPairingState) throws {
        try persistState(state)
        storedState = state
    }

    private func availableNickname(_ deviceName: String, endpoint: String) -> String {
        if let previous = storedState.devices.first(where: { $0.irohPeerEndpointID == endpoint }) {
            return previous.deviceName
        }
        let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(trimmedName.prefix(Self.maximumDeviceNameCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = bounded.isEmpty ? "Remote device" : bounded
        var proposed = baseName
        var number = 2
        while storedState.devices.contains(where: { Self.namesMatch($0.deviceName, proposed) }) {
            let suffix = " (\(number))"
            proposed = String(baseName.prefix(Self.maximumDeviceNameCharacters - suffix.count)) + suffix
            number += 1
        }
        return proposed
    }

    private func createCredential(
        deviceName: String,
        irohPeerEndpointID: String,
        attemptID: UUID?
    ) throws -> RemoteStoredDeviceCredential {
        try RemoteStoredDeviceCredential(
            deviceID: UUID().uuidString,
            credential: remoteBase64URL(randomBytes(48)),
            expiresAt: now().addingTimeInterval(Self.credentialLifetime),
            deviceName: availableNickname(deviceName, endpoint: irohPeerEndpointID),
            irohPeerEndpointID: irohPeerEndpointID,
            pairingAttemptID: attemptID
        )
    }

    private func provisionalResponse(
        for pending: RemotePendingPairing,
        desktop: RemoteDesktopSummary
    ) -> RemoteIrohPairingResponse {
        RemoteIrohPairingResponse(
            pairingResponse: pairingResponse(for: pending.credential, desktop: desktop),
            serverEndpointID: pending.serverEndpointID,
            clientEndpointID: pending.credential.irohPeerEndpointID,
            attemptID: pending.attemptID
        )
    }

    private static func isCanonicalEndpointID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    private func pairingResponse(
        for credential: RemoteStoredDeviceCredential,
        desktop: RemoteDesktopSummary
    ) -> RemotePairingResponse {
        RemotePairingResponse(
            desktop: desktop,
            deviceID: credential.deviceID,
            credential: credential.credential,
            credentialExpiresAt: credential.expiresAt
        )
    }
}
