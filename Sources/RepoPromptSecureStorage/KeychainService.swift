//
//  KeychainService.swift
//  RepoPrompt
//
//  Secure Keychain-based storage for sensitive data
//

import Foundation
import LocalAuthentication
import Security

/// Controls whether a Keychain operation may display macOS authentication/approval UI.
package enum KeychainAccessMode: Equatable {
    case interactive
    case nonInteractive(reason: KeychainAccessReason)

    var isNonInteractive: Bool {
        if case .nonInteractive = self {
            return true
        }
        return false
    }
}

/// Sanitized reason metadata for noninteractive Keychain access.
package enum KeychainAccessReason: Equatable {
    case launch
    case bulkSettingsLoad
    case permissionDecision
    case backgroundAvailabilityCheck
    case test
}

protocol SecItemClient {
    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> OSStatus
    func add(_ query: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> OSStatus
    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus
    func delete(_ query: CFDictionary) -> OSStatus
    func deleteClassicItem(_ item: AnyObject) -> OSStatus
}

struct SystemSecItemClient: SecItemClient {
    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> OSStatus {
        SecItemCopyMatching(query, result)
    }

    func add(_ query: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> OSStatus {
        SecItemAdd(query, result)
    }

    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        SecItemUpdate(query, attributes)
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        SecItemDelete(query)
    }

    func deleteClassicItem(_ item: AnyObject) -> OSStatus {
        guard CFGetTypeID(item as CFTypeRef) == SecKeychainItemGetTypeID() else {
            return errSecParam
        }
        return SecKeychainItemDelete(unsafeBitCast(item, to: SecKeychainItem.self))
    }
}

protocol KeychainItemCreationAttributeProvider {
    func attributesForNewItem() throws -> [String: Any]
}

protocol KeychainItemAccessValidator {
    func validate(_ access: AnyObject) throws
}

protocol SecKeychainItemAccessProvider {
    func copyAccess(from result: AnyObject) throws -> AnyObject
}

protocol KeychainAccessRebuilder {
    func rebuild(_ access: AnyObject) throws -> AnyObject
}

enum KeychainItemAccessProviderError: Error, LocalizedError, Equatable {
    case invalidItemReference
    case accessCopyFailed(status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidItemReference:
            "The Keychain item reference is invalid"
        case let .accessCopyFailed(status):
            "Could not copy the Keychain access policy (status \(status))"
        }
    }
}

struct SystemSecKeychainItemAccessProvider: SecKeychainItemAccessProvider {
    func copyAccess(from result: AnyObject) throws -> AnyObject {
        guard CFGetTypeID(result as CFTypeRef) == SecKeychainItemGetTypeID() else {
            throw KeychainItemAccessProviderError.invalidItemReference
        }
        let item = unsafeBitCast(result, to: SecKeychainItem.self)
        var access: SecAccess?
        let status = SecKeychainItemCopyAccess(item, &access)
        guard status == errSecSuccess, let access else {
            throw KeychainItemAccessProviderError.accessCopyFailed(status: status)
        }
        return access
    }
}

/// Creates a new classic Keychain access object from an authenticated donor's
/// decrypt policy. Persisted `SecAccess` objects can carry item-specific state
/// that causes `SecItemAdd` to reject reuse for a later item. Rebuilding the
/// trusted applications from their exact code requirements preserves authority
/// without carrying that persisted object state forward.
struct FreshClassicKeychainAccessRebuilder: KeychainAccessRebuilder {
    func rebuild(_ accessObject: AnyObject) throws -> AnyObject {
        guard CFGetTypeID(accessObject as CFTypeRef) == SecAccessGetTypeID() else {
            throw KeychainACLValidationError.invalidAccess
        }
        let access = unsafeBitCast(accessObject, to: SecAccess.self)
        guard let aclList = SecAccessCopyMatchingACLList(
            access,
            kSecACLAuthorizationDecrypt
        ) else {
            throw KeychainACLValidationError.decryptACLListMissing
        }
        let aclCount = CFArrayGetCount(aclList)
        guard aclCount == 1 else {
            throw KeychainACLValidationError.unexpectedDecryptACLCount(aclCount)
        }
        let aclValue = CFArrayGetValueAtIndex(aclList, 0)
        let aclObject: CFTypeRef = unsafeBitCast(aclValue, to: CFTypeRef.self)
        guard CFGetTypeID(aclObject) == SecACLGetTypeID() else {
            throw KeychainACLValidationError.accessACLTypeInvalid
        }
        let acl = unsafeBitCast(aclValue, to: SecACL.self)
        var applications: CFArray?
        var description: CFString?
        var promptSelector = SecKeychainPromptSelector(rawValue: 0)
        let contentsStatus = SecACLCopyContents(
            acl,
            &applications,
            &description,
            &promptSelector
        )
        guard contentsStatus == errSecSuccess else {
            throw KeychainACLValidationError.accessACLContentsCopyFailed(status: contentsStatus)
        }
        guard let applications else {
            throw KeychainACLValidationError.wildcardPrincipal
        }
        guard CFArrayGetCount(applications) > 0 else {
            throw KeychainACLValidationError.missingPrincipal
        }

        var freshApplications: [SecTrustedApplication] = []
        freshApplications.reserveCapacity(CFArrayGetCount(applications))
        for applicationIndex in 0 ..< CFArrayGetCount(applications) {
            let applicationValue = CFArrayGetValueAtIndex(applications, applicationIndex)
            let applicationObject: CFTypeRef = unsafeBitCast(applicationValue, to: CFTypeRef.self)
            guard CFGetTypeID(applicationObject) == SecTrustedApplicationGetTypeID() else {
                throw KeychainACLValidationError.malformedPrincipal
            }
            let application = unsafeBitCast(applicationValue, to: SecTrustedApplication.self)
            var requirement: SecRequirement?
            let requirementStatus = SecTrustedApplicationCopyRequirementSPI(
                application,
                &requirement
            )
            guard requirementStatus == errSecSuccess else {
                throw KeychainACLValidationError.trustedApplicationRequirementCopyFailed(
                    status: requirementStatus
                )
            }
            guard let requirement else {
                throw KeychainACLValidationError.trustedApplicationRequirementMissing
            }
            var freshApplication: SecTrustedApplication?
            let creationStatus = SecTrustedApplicationCreateFromRequirementSPI(
                nil,
                requirement,
                &freshApplication
            )
            guard creationStatus == errSecSuccess, let freshApplication else {
                throw KeychainItemCreationAttributeError.trustedApplicationCreationFailed(
                    path: "validated Keychain principal",
                    status: creationStatus
                )
            }
            freshApplications.append(freshApplication)
        }

        let accessDescription = description ?? "RepoPrompt CE secure storage" as CFString
        var freshAccess: SecAccess?
        let accessStatus = SecAccessCreate(
            accessDescription,
            freshApplications as CFArray,
            &freshAccess
        )
        guard accessStatus == errSecSuccess, let freshAccess else {
            throw KeychainItemCreationAttributeError.accessCreationFailed(status: accessStatus)
        }
        guard let freshACLList = SecAccessCopyMatchingACLList(
            freshAccess,
            kSecACLAuthorizationDecrypt
        ),
            CFArrayGetCount(freshACLList) == 1
        else {
            throw KeychainACLValidationError.decryptACLListMissing
        }
        let freshACLValue = CFArrayGetValueAtIndex(freshACLList, 0)
        let freshACLObject: CFTypeRef = unsafeBitCast(freshACLValue, to: CFTypeRef.self)
        guard CFGetTypeID(freshACLObject) == SecACLGetTypeID() else {
            throw KeychainACLValidationError.accessACLTypeInvalid
        }
        let freshACL = unsafeBitCast(freshACLValue, to: SecACL.self)
        let setStatus = SecACLSetContents(
            freshACL,
            freshApplications as CFArray,
            accessDescription,
            promptSelector
        )
        guard setStatus == errSecSuccess else {
            throw KeychainItemCreationAttributeError.accessCreationFailed(status: setStatus)
        }
        return freshAccess
    }
}

enum KeychainItemCreationAttributeError: Error, LocalizedError, Equatable {
    case trustedApplicationCreationFailed(path: String, status: OSStatus)
    case trustedApplicationValidationFailed(path: String)
    case accessCreationFailed(status: OSStatus)
    case referenceItemLookupFailed(status: OSStatus)
    case referenceItemInvalid
    case referenceItemAccessFailed(status: OSStatus)

    var errorDescription: String? {
        switch self {
        case let .trustedApplicationCreationFailed(path, status):
            "Could not create a Keychain trusted-application requirement for \(path) (status \(status))"
        case let .trustedApplicationValidationFailed(path):
            "The Keychain trusted application failed code-signing validation: \(path)"
        case let .accessCreationFailed(status):
            "Could not create the Keychain access policy (status \(status))"
        case let .referenceItemLookupFailed(status):
            "Could not find the Keychain access-policy reference item (status \(status))"
        case .referenceItemInvalid:
            "The Keychain access-policy reference item is invalid"
        case let .referenceItemAccessFailed(status):
            "Could not copy the Keychain access policy from the reference item (status \(status))"
        }
    }
}

/// Builds a classic macOS Keychain ACL from exact code requirements after validating
/// the corresponding signed executables. The migration preparer supplies its current
/// executable plus an embedded executable signed for the successor identity; no
/// credential data or authorization prompt is involved in constructing this policy.
struct TrustedApplicationCodeRequirement {
    // Documentation only, not signing authority. macOS's legacy SecItemDelete
    // guard compares its basename with the caller's canonical application name.
    let descriptionPath: String
    let codeURL: URL
    let requirementSource: String
}

enum KeychainACLPrincipal: Equatable {
    case requirement(Data)
    case wildcard
    case malformed
}

enum KeychainACLValidationError: Error, LocalizedError, Equatable {
    case invalidExpectedPrincipalPolicy
    case invalidAccess
    case decryptACLListMissing
    case unexpectedDecryptACLCount(Int)
    case accessACLTypeInvalid
    case accessACLContentsCopyFailed(status: OSStatus)
    case wildcardPrincipal
    case missingPrincipal
    case extraPrincipal
    case duplicatePrincipal
    case malformedPrincipal
    case trustedApplicationRequirementCopyFailed(status: OSStatus)
    case trustedApplicationRequirementMissing
    case requirementDataCopyFailed(status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidExpectedPrincipalPolicy:
            "The Keychain ACL principal policy is invalid"
        case .invalidAccess:
            "The Keychain access policy is invalid"
        case .decryptACLListMissing:
            "The Keychain access policy has no decrypt ACL"
        case let .unexpectedDecryptACLCount(count):
            "The Keychain access policy has an unexpected number of decrypt ACLs (\(count))"
        case .accessACLTypeInvalid:
            "The Keychain access-control list contains an invalid ACL"
        case let .accessACLContentsCopyFailed(status):
            "Could not inspect Keychain ACL contents (status \(status))"
        case .wildcardPrincipal:
            "The Keychain access policy contains a wildcard principal"
        case .missingPrincipal:
            "The Keychain access policy is missing an expected principal"
        case .extraPrincipal:
            "The Keychain access policy contains an unexpected principal"
        case .duplicatePrincipal:
            "The Keychain access policy contains a duplicate principal"
        case .malformedPrincipal:
            "The Keychain access policy contains a malformed principal"
        case let .trustedApplicationRequirementCopyFailed(status):
            "Could not inspect a Keychain trusted-application requirement (status \(status))"
        case .trustedApplicationRequirementMissing:
            "The Keychain trusted application has no code requirement"
        case let .requirementDataCopyFailed(status):
            "Could not serialize a Keychain trusted-application requirement (status \(status))"
        }
    }
}

/// Security.framework exports these SPIs on macOS, and its implementation is the
/// only API that creates and exposes the code requirement carried by a
/// SecTrustedApplication.
/// SecTrustedApplicationCopyData is deliberately not used: Apple documents that
/// payload as opaque, and current Security sources return the principal description
/// (normally a path), not the requirement that grants access.
@_silgen_name("SecTrustedApplicationCopyRequirement")
private func SecTrustedApplicationCopyRequirementSPI(
    _ application: SecTrustedApplication,
    _ requirement: UnsafeMutablePointer<SecRequirement?>
) -> OSStatus

@_silgen_name("SecTrustedApplicationCreateFromRequirement")
private func SecTrustedApplicationCreateFromRequirementSPI(
    _ description: UnsafePointer<CChar>?,
    _ requirement: SecRequirement,
    _ application: UnsafeMutablePointer<SecTrustedApplication?>
) -> OSStatus

/// Authenticates the one ACL that can decrypt a classic Keychain item. Every
/// trusted application in that ACL must carry one of the exact expected designated
/// requirements, with no wildcard, duplicate, missing, or additional principal.
struct ClassicKeychainACLValidator: KeychainItemAccessValidator {
    private let expectedPrincipalData: [Data]

    init(requirementSources: [String]) throws {
        guard !requirementSources.isEmpty else {
            throw KeychainACLValidationError.invalidExpectedPrincipalPolicy
        }
        let principalData = requirementSources.compactMap(RuntimeCodeSigningDetector.requirementData(from:))
        guard principalData.count == requirementSources.count,
              Set(principalData).count == principalData.count
        else {
            throw KeychainACLValidationError.invalidExpectedPrincipalPolicy
        }
        expectedPrincipalData = principalData
    }

    func validate(_ access: AnyObject) throws {
        guard CFGetTypeID(access as CFTypeRef) == SecAccessGetTypeID() else {
            throw KeychainACLValidationError.invalidAccess
        }
        let access = unsafeBitCast(access, to: SecAccess.self)
        guard let aclList = SecAccessCopyMatchingACLList(
            access,
            kSecACLAuthorizationDecrypt
        ) else {
            throw KeychainACLValidationError.decryptACLListMissing
        }
        let aclCount = CFArrayGetCount(aclList)
        guard aclCount == 1 else {
            throw KeychainACLValidationError.unexpectedDecryptACLCount(aclCount)
        }

        var principals: [KeychainACLPrincipal] = []
        let aclValue = CFArrayGetValueAtIndex(aclList, 0)
        let aclObject: CFTypeRef = unsafeBitCast(aclValue, to: CFTypeRef.self)
        guard CFGetTypeID(aclObject) == SecACLGetTypeID() else {
            throw KeychainACLValidationError.accessACLTypeInvalid
        }
        let acl = unsafeBitCast(aclValue, to: SecACL.self)
        var applications: CFArray?
        var description: CFString?
        var promptSelector = SecKeychainPromptSelector(rawValue: 0)
        let contentsStatus = SecACLCopyContents(
            acl,
            &applications,
            &description,
            &promptSelector
        )
        guard contentsStatus == errSecSuccess else {
            throw KeychainACLValidationError.accessACLContentsCopyFailed(status: contentsStatus)
        }
        guard let applications else {
            throw KeychainACLValidationError.wildcardPrincipal
        }
        guard CFArrayGetCount(applications) > 0 else {
            throw KeychainACLValidationError.missingPrincipal
        }
        for applicationIndex in 0 ..< CFArrayGetCount(applications) {
            let applicationValue = CFArrayGetValueAtIndex(applications, applicationIndex)
            let applicationObject: CFTypeRef = unsafeBitCast(
                applicationValue,
                to: CFTypeRef.self
            )
            guard CFGetTypeID(applicationObject) == SecTrustedApplicationGetTypeID() else {
                principals.append(.malformed)
                continue
            }
            let application = unsafeBitCast(
                applicationValue,
                to: SecTrustedApplication.self
            )
            var requirement: SecRequirement?
            let requirementStatus = SecTrustedApplicationCopyRequirementSPI(
                application,
                &requirement
            )
            guard requirementStatus == errSecSuccess else {
                throw KeychainACLValidationError.trustedApplicationRequirementCopyFailed(
                    status: requirementStatus
                )
            }
            guard let requirement else {
                throw KeychainACLValidationError.trustedApplicationRequirementMissing
            }
            var data: CFData?
            let dataStatus = SecRequirementCopyData(requirement, [], &data)
            guard dataStatus == errSecSuccess else {
                throw KeychainACLValidationError.requirementDataCopyFailed(status: dataStatus)
            }
            guard let data, CFDataGetLength(data) > 0 else {
                principals.append(.malformed)
                continue
            }
            principals.append(.requirement(data as Data))
        }

        try Self.validate(principals: principals, expected: expectedPrincipalData)
    }

    static func validate(
        principals: [KeychainACLPrincipal],
        expected: [Data]
    ) throws {
        guard !expected.isEmpty,
              Set(expected).count == expected.count
        else {
            throw KeychainACLValidationError.invalidExpectedPrincipalPolicy
        }

        var seen: Set<Data> = []
        for principal in principals {
            switch principal {
            case .wildcard:
                throw KeychainACLValidationError.wildcardPrincipal
            case .malformed:
                throw KeychainACLValidationError.malformedPrincipal
            case let .requirement(data):
                guard !data.isEmpty else {
                    throw KeychainACLValidationError.malformedPrincipal
                }
                guard expected.contains(data) else {
                    throw KeychainACLValidationError.extraPrincipal
                }
                guard seen.insert(data).inserted else {
                    throw KeychainACLValidationError.duplicatePrincipal
                }
            }
        }
        guard seen == Set(expected) else {
            throw KeychainACLValidationError.missingPrincipal
        }
    }
}

struct KeychainAccessAuthority {
    let creationAttributeProvider: TrustedApplicationsKeychainAttributeProvider
    let accessValidator: ClassicKeychainACLValidator

    /// Both requirements represent the installed application, not the embedded
    /// anchor's filename. Keep the anchor as the successor's code-validation URL,
    /// while using the app bundle description expected by the legacy delete guard.
    static func identityMigration(bundleURL: URL, anchorURL: URL) throws -> Self {
        try Self(
            descriptor: "RepoPrompt CE identity migration bridge",
            applications: [
                TrustedApplicationCodeRequirement(
                    descriptionPath: bundleURL.path,
                    codeURL: bundleURL,
                    requirementSource: RuntimeCodeSigningPolicy.developerIDRequirement
                ),
                TrustedApplicationCodeRequirement(
                    descriptionPath: bundleURL.path,
                    codeURL: anchorURL,
                    requirementSource: RuntimeCodeSigningPolicy.successorDeveloperIDRequirement
                )
            ]
        )
    }

    init(
        descriptor: String,
        applications: [TrustedApplicationCodeRequirement]
    ) throws {
        guard applications.count == 2 else {
            throw KeychainACLValidationError.invalidExpectedPrincipalPolicy
        }
        creationAttributeProvider = TrustedApplicationsKeychainAttributeProvider(
            descriptor: descriptor,
            applications: applications
        )
        accessValidator = try ClassicKeychainACLValidator(
            requirementSources: applications.map(\.requirementSource)
        )
    }
}

final class TrustedApplicationsKeychainAttributeProvider: KeychainItemCreationAttributeProvider {
    let descriptor: String
    let applications: [TrustedApplicationCodeRequirement]

    private let lock = NSRecursiveLock()
    private var cachedAttributes: [String: Any]?

    init(descriptor: String, applications: [TrustedApplicationCodeRequirement]) {
        self.descriptor = descriptor
        self.applications = applications
    }

    func attributesForNewItem() throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if let cachedAttributes {
            return cachedAttributes
        }

        var trustedApplications: [SecTrustedApplication] = []
        trustedApplications.reserveCapacity(applications.count)

        for application in applications {
            guard RuntimeCodeSigningDetector.validatesStaticCode(
                at: application.codeURL,
                requirementSource: application.requirementSource
            ) else {
                throw KeychainItemCreationAttributeError.trustedApplicationValidationFailed(
                    path: application.codeURL.path
                )
            }
            guard let requirement = RuntimeCodeSigningDetector.requirement(
                from: application.requirementSource
            ) else {
                throw KeychainACLValidationError.invalidExpectedPrincipalPolicy
            }
            var trustedApplication: SecTrustedApplication?
            let status = application.descriptionPath.withCString { description in
                SecTrustedApplicationCreateFromRequirementSPI(
                    description,
                    requirement,
                    &trustedApplication
                )
            }
            guard status == errSecSuccess, let trustedApplication else {
                throw KeychainItemCreationAttributeError.trustedApplicationCreationFailed(
                    path: application.codeURL.path,
                    status: status
                )
            }
            guard RuntimeCodeSigningDetector.validatesStaticCode(
                at: application.codeURL,
                requirementSource: application.requirementSource
            ) else {
                throw KeychainItemCreationAttributeError.trustedApplicationValidationFailed(
                    path: application.codeURL.path
                )
            }
            trustedApplications.append(trustedApplication)
        }

        var access: SecAccess?
        let status = SecAccessCreate(descriptor as CFString, trustedApplications as CFArray, &access)
        guard status == errSecSuccess, let access else {
            throw KeychainItemCreationAttributeError.accessCreationFailed(status: status)
        }
        let attributes = [kSecAttrAccess as String: access]
        cachedAttributes = attributes
        return attributes
    }
}

/// Authenticates the ACL from a committed bridge manifest, then reconstructs a fresh
/// equivalent access object for each newly added bridge record. This lets later builds
/// create additional records without either carrying a successor-signed anchor forever
/// or reusing persisted item-specific `SecAccess` state.
struct ExistingKeychainItemAccessAttributeProvider: KeychainItemCreationAttributeProvider {
    let serviceName: String
    let account: String
    let itemIdentityAttributes: [String: Any]
    let accessValidator: KeychainItemAccessValidator
    let itemAccessProvider: SecKeychainItemAccessProvider
    let accessRebuilder: KeychainAccessRebuilder
    let secItemClient: SecItemClient

    init(
        serviceName: String,
        account: String,
        itemIdentityAttributes: [String: Any] = [:],
        accessValidator: KeychainItemAccessValidator,
        itemAccessProvider: SecKeychainItemAccessProvider = SystemSecKeychainItemAccessProvider(),
        accessRebuilder: KeychainAccessRebuilder = FreshClassicKeychainAccessRebuilder(),
        secItemClient: SecItemClient = SystemSecItemClient()
    ) {
        self.serviceName = serviceName
        self.account = account
        self.itemIdentityAttributes = itemIdentityAttributes
        self.accessValidator = accessValidator
        self.itemAccessProvider = itemAccessProvider
        self.accessRebuilder = accessRebuilder
        self.secItemClient = secItemClient
    }

    func attributesForNewItem() throws -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]
        query.merge(itemIdentityAttributes) { _, replacement in replacement }

        var result: AnyObject?
        let lookupStatus = secItemClient.copyMatching(query as CFDictionary, &result)
        guard lookupStatus == errSecSuccess else {
            throw KeychainItemCreationAttributeError.referenceItemLookupFailed(status: lookupStatus)
        }
        guard let result else {
            throw KeychainItemCreationAttributeError.referenceItemInvalid
        }

        let donorAccess = try itemAccessProvider.copyAccess(from: result)
        try accessValidator.validate(donorAccess)
        let freshAccess = try accessRebuilder.rebuild(donorAccess)
        try accessValidator.validate(freshAccess)
        return [kSecAttrAccess as String: freshAccess]
    }
}

/// Secure storage service for one explicitly selected CE macOS Keychain domain.
package final class KeychainService: SecureKeyValueStorageBackend, @unchecked Sendable {
    static let legacyCanonicalServiceName = "com.pvncher.repoprompt.ce.keychain"
    static let officialV2ServiceName = "com.pvncher.repoprompt.ce.developer-id.keychain.v2"
    static let successorServiceName = "com.repoprompt.ce.developer-id.keychain.v1"
    static let identityMigrationBridgeServiceNamePrefix = "com.repoprompt.ce.identity-migration.keychain.v1."
    static let identityMigrationLegacyStateServiceName = "com.pvncher.repoprompt.ce.identity-migration.state.v2"
    static let localSelfSignedServiceNamePrefix = "com.pvncher.repoprompt.ce.local-self-signed."
    static let debugServiceName = "com.repoprompt.ce.debug.keychain"
    static let appleDevelopmentDebugServiceNamePrefix = "com.repoprompt.ce.debug.apple-development."

    static let officialV2Shared = KeychainService(serviceName: officialV2ServiceName)
    static let debugShared = KeychainService(serviceName: debugServiceName)

    /// A clean install trusts only the successor. The two-principal bridge
    /// remains exclusive to authenticated migrations.
    static func standaloneSuccessor(
        bundleURL: URL,
        secItemClient: SecItemClient = SystemSecItemClient(),
        itemAccessProvider: SecKeychainItemAccessProvider = SystemSecKeychainItemAccessProvider()
    ) throws -> KeychainService {
        let requirement = RuntimeCodeSigningPolicy.successorDeveloperIDRequirement
        let application = TrustedApplicationCodeRequirement(
            descriptionPath: bundleURL.path,
            codeURL: bundleURL,
            requirementSource: requirement
        )
        return try KeychainService(
            serviceName: successorServiceName,
            secItemClient: secItemClient,
            itemCreationAttributeProvider: TrustedApplicationsKeychainAttributeProvider(
                descriptor: "RepoPrompt CE secure storage",
                applications: [application]
            ),
            itemAccessValidator: ClassicKeychainACLValidator(requirementSources: [requirement]),
            itemAccessProvider: itemAccessProvider
        )
    }

    static func appleDevelopmentDebugServiceName(teamIdentifier: String) -> String {
        let normalizedTeamIdentifier = teamIdentifier.lowercased()
        precondition(
            !normalizedTeamIdentifier.isEmpty
                && normalizedTeamIdentifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) },
            "Apple Development team identifier must be non-empty and alphanumeric"
        )
        return "\(appleDevelopmentDebugServiceNamePrefix)\(normalizedTeamIdentifier).keychain.v1"
    }

    static func appleDevelopmentDebug(teamIdentifier: String) -> KeychainService {
        KeychainService(serviceName: appleDevelopmentDebugServiceName(teamIdentifier: teamIdentifier))
    }

    static func localSelfSignedServiceName(fingerprint: String, generation: Int) -> String {
        let normalizedFingerprint = fingerprint.filter(\.isHexDigit).lowercased()
        precondition(normalizedFingerprint.count == 64, "Local certificate fingerprint must be SHA-256")
        precondition(generation > 0, "Local secure-storage generation must be positive")
        return "\(localSelfSignedServiceNamePrefix)\(normalizedFingerprint).keychain.v\(generation)"
    }

    static func localSelfSigned(fingerprint: String, generation: Int) -> KeychainService {
        KeychainService(serviceName: localSelfSignedServiceName(fingerprint: fingerprint, generation: generation))
    }

    static func legacyRepairSource(secItemClient: SecItemClient = SystemSecItemClient()) -> KeychainService {
        KeychainService(serviceName: legacyCanonicalServiceName, secItemClient: secItemClient)
    }

    static func identityMigrationBridgeServiceName(for attemptIdentifier: String) -> String? {
        guard let uuid = UUID(uuidString: attemptIdentifier),
              uuid.uuidString.lowercased() == attemptIdentifier
        else {
            return nil
        }
        return "\(identityMigrationBridgeServiceNamePrefix)\(attemptIdentifier)"
    }

    enum LegacyMigrationFootprint: Equatable {
        case absent
        case legacyCredentials
        case unresolvedMigration
    }

    /// The classic search list is also the scope used by legacy and bridge reads.
    /// An attribute search can see service names without reading password data.
    static func legacyMigrationFootprint(
        secItemClient: SecItemClient = SystemSecItemClient()
    ) throws -> LegacyMigrationFootprint {
        var footprint = LegacyMigrationFootprint.absent
        let records = try migrationMetadata(secItemClient: secItemClient)
        for record in records {
            let attribute = record[kSecAttrService as String]
            let service: String
            if let name = attribute as? String {
                service = name
            } else if let bytes = attribute as? Data, let name = String(data: bytes, encoding: .utf8) {
                service = name
            } else {
                // RepoPrompt service names are ASCII. Unrelated records can omit the attribute.
                continue
            }
            // With no readable journal a new preparation could discard the
            // binding to a newer bridge. Check every record regardless of order.
            if service == identityMigrationLegacyStateServiceName
                || service.hasPrefix(identityMigrationBridgeServiceNamePrefix)
            {
                return .unresolvedMigration
            }
            if service == legacyCanonicalServiceName || service == officialV2ServiceName {
                footprint = .legacyCredentials
            }
        }
        return footprint
    }

    static func hasSuccessorCredentials(secItemClient: SecItemClient = SystemSecItemClient()) throws -> Bool {
        try !migrationMetadata(service: successorServiceName, secItemClient: secItemClient).isEmpty
    }

    private static func migrationMetadata(
        service: String? = nil,
        secItemClient: SecItemClient
    ) throws -> [[String: Any]] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseDataProtectionKeychain as String: false,
            kSecUseAuthenticationContext as String: context
        ]
        query[kSecAttrService as String] = service

        var result: AnyObject?
        let status = secItemClient.copyMatching(query as CFDictionary, &result)
        switch status {
        case errSecItemNotFound:
            return []
        case errSecSuccess:
            guard let records = result as? [[String: Any]], !records.isEmpty else {
                throw KeychainError.invalidData
            }
            return records
        default:
            throw Self.keychainError(for: status)
        }
    }

    let serviceName: String
    private let secItemClient: SecItemClient
    private let itemCreationAttributeProvider: KeychainItemCreationAttributeProvider?
    private let itemIdentityAttributes: [String: Any]
    private let itemAccessValidator: KeychainItemAccessValidator?
    private let itemAccessProvider: SecKeychainItemAccessProvider
    private let operationLock = NSRecursiveLock()

    package let persistsValuesAcrossLaunches = true

    init(
        serviceName: String = KeychainService.officialV2ServiceName,
        secItemClient: SecItemClient = SystemSecItemClient(),
        itemCreationAttributeProvider: KeychainItemCreationAttributeProvider? = nil,
        itemIdentityAttributes: [String: Any] = [:],
        itemAccessValidator: KeychainItemAccessValidator? = nil,
        itemAccessProvider: SecKeychainItemAccessProvider = SystemSecKeychainItemAccessProvider()
    ) {
        self.serviceName = serviceName
        self.secItemClient = secItemClient
        self.itemCreationAttributeProvider = itemCreationAttributeProvider
        self.itemIdentityAttributes = itemIdentityAttributes
        self.itemAccessValidator = itemAccessValidator
        self.itemAccessProvider = itemAccessProvider
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        operationLock.lock()
        defer { operationLock.unlock() }
        return try body()
    }

    private func query(
        _ values: [String: Any],
        accessMode: KeychainAccessMode,
        validatedItem: AnyObject? = nil
    ) -> [String: Any] {
        var query = values
        query.merge(itemIdentityAttributes) { _, replacement in replacement }
        if let validatedItem {
            // A same-named item in another Keychain has not been authenticated.
            query[kSecMatchItemList as String] = [validatedItem]
        }
        if itemAccessValidator != nil {
            query[kSecUseDataProtectionKeychain as String] = false
            if accessMode.isNonInteractive {
                // A skipped item is indistinguishable from a missing item, and
                // kSecUseAuthenticationUISkip is only valid for lookup queries.
                let context = LAContext()
                context.interactionNotAllowed = true
                query[kSecUseAuthenticationContext as String] = context
            }
        } else if accessMode.isNonInteractive {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        }
        return query
    }

    @discardableResult
    private func validateExistingItem(
        for key: String,
        accessMode: KeychainAccessMode
    ) throws -> AnyObject? {
        guard let itemAccessValidator else { return nil }
        let item = try lookupItemReference(for: key, accessMode: accessMode)
        let access = try itemAccessProvider.copyAccess(from: item)
        try itemAccessValidator.validate(access)
        return item
    }

    private func lookupItemReference(
        for key: String,
        accessMode: KeychainAccessMode
    ) throws -> AnyObject {
        let referenceQuery = query([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ], accessMode: accessMode)
        var result: AnyObject?
        let status = secItemClient.copyMatching(referenceQuery as CFDictionary, &result)
        guard status == errSecSuccess else {
            throw Self.keychainError(for: status)
        }
        guard let result else {
            throw KeychainItemAccessProviderError.invalidItemReference
        }
        return result
    }

    private static func keychainError(for status: OSStatus) -> KeychainError {
        switch status {
        case errSecItemNotFound:
            .itemNotFound
        case errSecDuplicateItem:
            .duplicateItem
        case errSecInteractionNotAllowed:
            .interactionNotAllowed
        case errSecUserCanceled:
            .userInteractionCancelled
        case errSecAuthFailed:
            .authenticationFailed
        case errSecInvalidOwnerEdit:
            .invalidOwnerEdit
        default:
            .unexpectedStatus(status)
        }
    }

    package enum KeychainError: Error, LocalizedError, Equatable {
        case itemNotFound
        case duplicateItem
        case invalidData
        case interactionNotAllowed
        case userInteractionCancelled
        case authenticationFailed
        case invalidOwnerEdit
        case deletionNotConfirmed
        case unexpectedStatus(OSStatus)

        package var errorDescription: String? {
            switch self {
            case .itemNotFound:
                "Item not found in keychain"
            case .duplicateItem:
                "Item already exists"
            case .invalidData:
                "Invalid data format"
            case .interactionNotAllowed:
                "Keychain interaction is not allowed in the current access mode"
            case .userInteractionCancelled:
                "Keychain interaction was cancelled"
            case .authenticationFailed:
                "Keychain authentication failed"
            case .invalidOwnerEdit:
                "macOS rejected this Keychain item's ownership metadata (status -25244)."
            case .deletionNotConfirmed:
                "Credential removal could not be confirmed because a matching Keychain item still exists."
            case let .unexpectedStatus(status):
                "Keychain error: \(status)"
            }
        }

        package var recoverySuggestion: String? {
            switch self {
            case .invalidOwnerEdit, .deletionNotConfirmed:
                "Retry the operation in the current official RepoPrompt CE app. If you intend to remove the credential and deletion still fails, use Keychain Access to verify its Account and Where fields before deleting only that credential. Do not delete migration journal or manifest items, reset the Keychain, or allow all applications. If the active item is unclear, contact support."
            default:
                nil
            }
        }
    }

    // MARK: - Save to Keychain

    /// Save a UTF-8 string to this service only.
    package func save(
        _ value: String,
        for key: String,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        try withLock {
            guard let data = value.data(using: .utf8) else {
                throw KeychainError.invalidData
            }

            let validatedItem: AnyObject?
            do {
                validatedItem = try validateExistingItem(for: key, accessMode: accessMode)
            } catch KeychainError.itemNotFound {
                // An item that appears after this lookup has an unknown ACL.
                // Let the atomic add report a duplicate without updating it.
                return try add(data, for: key, accessMode: accessMode)
            }

            let itemQuery = query([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: key
            ], accessMode: accessMode, validatedItem: validatedItem)

            let attributes: [String: Any] = [
                kSecValueData as String: data
            ]

            let updateStatus = secItemClient.update(itemQuery as CFDictionary, attributes as CFDictionary)
            switch updateStatus {
            case errSecSuccess:
                if itemAccessValidator != nil {
                    try validateExistingItem(for: key, accessMode: accessMode)
                }
                return
            case errSecItemNotFound:
                break
            default:
                throw Self.keychainError(for: updateStatus)
            }

            try add(data, for: key, accessMode: accessMode)
        }
    }

    /// Atomically creates a UTF-8 value without falling back to an update. The
    /// migration bridge uses this to avoid retaining an unproven existing ACL.
    package func create(
        _ value: String,
        for key: String,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        try withLock {
            guard let data = value.data(using: .utf8) else {
                throw KeychainError.invalidData
            }
            try add(data, for: key, accessMode: accessMode)
        }
    }

    private func add(
        _ data: Data,
        for key: String,
        accessMode: KeychainAccessMode
    ) throws {
        // kSecAttrAccess is the classic file-based Keychain ACL. Apple documents
        // kSecAttrAccessible as a data-protection-Keychain-only attribute on macOS.
        // A login Keychain may ignore kSecAttrAccessible here, but omitting an
        // inapplicable attribute keeps the item model explicit and portable.
        var newItem: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key,
            kSecValueData as String: data
        ]
        if let itemCreationAttributeProvider {
            try newItem.merge(itemCreationAttributeProvider.attributesForNewItem()) { _, replacement in
                replacement
            }
        }
        let addQuery = query(newItem, accessMode: accessMode)

        let addStatus = secItemClient.add(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw Self.keychainError(for: addStatus)
        }
        if itemAccessValidator != nil {
            try validateExistingItem(for: key, accessMode: accessMode)
        }
    }

    // MARK: - Retrieve from Keychain

    /// Retrieve a UTF-8 string from this service only.
    package func get(
        for key: String,
        accessMode: KeychainAccessMode = .interactive
    ) throws -> String {
        let data = try withLock {
            let validatedItem = try validateExistingItem(for: key, accessMode: accessMode)
            let itemQuery = query([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: key,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ], accessMode: accessMode, validatedItem: validatedItem)

            var result: AnyObject?
            let status = secItemClient.copyMatching(itemQuery as CFDictionary, &result)

            guard status == errSecSuccess else {
                throw Self.keychainError(for: status)
            }

            guard let data = result as? Data else {
                throw KeychainError.invalidData
            }
            return data
        }
        guard let value = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return value
    }

    // MARK: - Delete from Keychain

    /// Delete an item from this service only.
    package func delete(for key: String, accessMode: KeychainAccessMode = .interactive) throws {
        try withLock {
            let validatedItem: AnyObject?
            do {
                validatedItem = try validateExistingItem(for: key, accessMode: accessMode)
            } catch KeychainError.itemNotFound {
                return
            }
            let itemQuery = query([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: key
            ], accessMode: accessMode, validatedItem: validatedItem)

            let status = secItemClient.delete(itemQuery as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                if validatedItem != nil {
                    try confirmDeletion(for: key, accessMode: accessMode)
                }
                return
            }

            // SecItemDelete's classic-password safety guard compares descriptive
            // basenames, not code requirements. Older migration ACLs described the
            // executable/anchor instead of the app bundle, producing -25244.
            // Recover only for an interactive operation on an authenticated item.
            // SecKeychainItemDelete still enforces Keychain authorization; it has
            // no per-call UI-skip option, so never use it for background operations.
            guard status == errSecInvalidOwnerEdit,
                  !accessMode.isNonInteractive,
                  let validatedItem,
                  let itemAccessValidator
            else {
                throw Self.keychainError(for: status)
            }
            let access = try itemAccessProvider.copyAccess(from: validatedItem)
            try itemAccessValidator.validate(access)
            let recoveryStatus = secItemClient.deleteClassicItem(validatedItem)
            guard recoveryStatus == errSecSuccess
                || recoveryStatus == errSecItemNotFound
                || recoveryStatus == errSecInvalidItemRef
            else {
                throw Self.keychainError(for: recoveryStatus)
            }

            try confirmDeletion(for: key, accessMode: accessMode)
        }
    }

    /// The authenticated reference may have gone stale or another matching item
    /// may remain. Confirm absence without reading or deleting the replacement.
    private func confirmDeletion(for key: String, accessMode: KeychainAccessMode) throws {
        do {
            _ = try lookupItemReference(for: key, accessMode: accessMode)
        } catch KeychainError.itemNotFound {
            return
        }
        throw KeychainError.deletionNotConfirmed
    }
}
