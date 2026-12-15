import Foundation
import LocalAuthentication
@testable import RepoPromptSecureStorage
import Security
import XCTest

final class KeychainServiceTests: XCTestCase {
    func testSuccessorProbeIgnoresUnrelatedAndSuccessorServicesAndReadsNoPasswords() throws {
        let fake = FakeSecItemClient { query, result in
            XCTAssertEqual(query.stringValue(for: kSecClass), kSecClassGenericPassword as String)
            XCTAssertEqual(query.stringValue(for: kSecMatchLimit), kSecMatchLimitAll as String)
            XCTAssertNil(query.stringValue(for: kSecUseAuthenticationUI))
            XCTAssertTrue(query.disallowsInteraction)
            XCTAssertNil(query.stringValue(for: kSecAttrService))
            XCTAssertEqual(query.boolValue(for: kSecUseDataProtectionKeychain), false)
            XCTAssertEqual(query.boolValue(for: kSecReturnAttributes), true)
            XCTAssertNil(query.boolValue(for: kSecReturnData))
            result?.pointee = [
                [:],
                [kSecAttrService as String: Data([0xFF])],
                [kSecAttrService as String: "unrelated.service"],
                [kSecAttrService as String: KeychainService.successorServiceName]
            ] as NSArray
            return errSecSuccess
        }

        XCTAssertEqual(try KeychainService.legacyMigrationFootprint(secItemClient: fake), .absent)
        XCTAssertEqual(fake.copyQueries.count, 1)
        XCTAssertTrue(fake.operationLog.isEmpty)
    }

    func testSuccessorProbeFindsLegacyJournalAndOrphanedBridgeEntries() throws {
        let orphan = KeychainService.identityMigrationBridgeServiceNamePrefix + "00000000-0000-0000-0000-000000000001"
        let legacy = KeychainService.officialV2ServiceName
        let cases: [([String], KeychainService.LegacyMigrationFootprint)] = [
            ([KeychainService.legacyCanonicalServiceName], .legacyCredentials),
            ([legacy], .legacyCredentials),
            ([KeychainService.identityMigrationLegacyStateServiceName], .unresolvedMigration),
            ([legacy, orphan], .unresolvedMigration),
            ([orphan, legacy], .unresolvedMigration)
        ]
        for (services, expected) in cases {
            let fake = FakeSecItemClient { _, result in
                result?.pointee = services.map { [kSecAttrService as String: Data($0.utf8)] } as NSArray
                return errSecSuccess
            }
            XCTAssertEqual(try KeychainService.legacyMigrationFootprint(secItemClient: fake), expected)
        }
    }

    func testSuccessorProbeSeparatesAbsenceFromUnavailableOrIncompleteResults() throws {
        XCTAssertEqual(try KeychainService.legacyMigrationFootprint(
            secItemClient: FakeSecItemClient { _, _ in errSecItemNotFound }
        ), .absent)
        XCTAssertThrowsError(try KeychainService.legacyMigrationFootprint(
            secItemClient: FakeSecItemClient { _, _ in errSecInteractionNotAllowed }
        )) { error in
            XCTAssertEqual(error as? KeychainService.KeychainError, .interactionNotAllowed)
        }
        XCTAssertThrowsError(try KeychainService.legacyMigrationFootprint(
            secItemClient: FakeSecItemClient { _, _ in errSecSuccess }
        )) { error in
            XCTAssertEqual(error as? KeychainService.KeychainError, .invalidData)
        }
    }

    func testCommittedBridgeConflictProbeUsesOnlyTheSuccessorService() throws {
        let fake = FakeSecItemClient { query, result in
            XCTAssertEqual(query.stringValue(for: kSecAttrService), KeychainService.successorServiceName)
            XCTAssertNil(query.boolValue(for: kSecReturnData))
            result?.pointee = [[kSecAttrService as String: KeychainService.successorServiceName]] as NSArray
            return errSecSuccess
        }
        XCTAssertTrue(try KeychainService.hasSuccessorCredentials(secItemClient: fake))
        XCTAssertTrue(fake.operationLog.isEmpty)
    }

    func testSuccessorRejectsUnverifiedAccessBeforeReadingOrMutating() throws {
        let fake = FakeSecItemClient { query, result in
            XCTAssertEqual(query.boolValue(for: kSecReturnRef), true)
            XCTAssertNil(query.boolValue(for: kSecReturnData))
            result?.pointee = NSObject()
            return errSecSuccess
        }
        let service = try KeychainService.standaloneSuccessor(
            bundleURL: Bundle.main.bundleURL,
            secItemClient: fake,
            itemAccessProvider: FakeSecKeychainItemAccessProvider()
        )
        XCTAssertEqual(service.serviceName, KeychainService.successorServiceName)
        XCTAssertThrowsError(try service.get(for: "permission")) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .invalidAccess)
        }
        XCTAssertThrowsError(try service.save("value", for: "permission")) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .invalidAccess)
        }
        XCTAssertThrowsError(try service.delete(for: "permission")) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .invalidAccess)
        }
        XCTAssertEqual(fake.copyQueries.count, 3)
        XCTAssertTrue(fake.operationLog.isEmpty)
        XCTAssertTrue(fake.deleteQueries.isEmpty)
        XCTAssertTrue(fake.classicDeleteItems.isEmpty)
    }

    func testSuccessorRejectsUntrustedBundleBeforeCreatingItem() throws {
        let fake = FakeSecItemClient { _, _ in errSecItemNotFound }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = try KeychainService.standaloneSuccessor(bundleURL: missing, secItemClient: fake)
        XCTAssertThrowsError(try service.save("value", for: "permission")) { error in
            XCTAssertEqual(
                error as? KeychainItemCreationAttributeError,
                .trustedApplicationValidationFailed(path: missing.path)
            )
        }
        XCTAssertTrue(fake.operationLog.isEmpty)
    }

    func testValidatedSaveDoesNotUpdateItemThatAppearsAfterLookup() {
        let fake = FakeSecItemClient(
            copyHandler: { _, _ in errSecItemNotFound },
            addHandler: { _, _ in errSecDuplicateItem },
            updateHandler: { _, _ in errSecSuccess }
        )
        let service = KeychainService(
            serviceName: KeychainService.successorServiceName,
            secItemClient: fake,
            itemCreationAttributeProvider: FakeItemCreationAttributeProvider(),
            itemAccessValidator: FakeItemAccessValidator()
        )
        XCTAssertThrowsError(try service.save("value", for: "permission")) { error in
            XCTAssertEqual(error as? KeychainService.KeychainError, .duplicateItem)
        }
        XCTAssertEqual(fake.operationLog, ["add"])
    }

    func testSuccessorRoundTripAcrossLaunchesUsesOnlyValidatedItem() throws {
        let item = NSObject()
        let mode = KeychainAccessMode.nonInteractive(reason: .test)
        var stored: Data?
        let fake = FakeSecItemClient(
            copyHandler: { query, result in
                guard let stored else { return errSecItemNotFound }
                if query.boolValue(for: kSecReturnRef) == true {
                    result?.pointee = item
                } else {
                    XCTAssertTrue(query.matchesOnly(item))
                    result?.pointee = stored as NSData
                }
                return errSecSuccess
            },
            addHandler: { query, _ in
                XCTAssertEqual(query.stringValue(for: kSecAttrAccess), "test-access-policy")
                stored = query.dataValue(for: kSecValueData)
                return errSecSuccess
            },
            updateHandler: { query, attributes in
                XCTAssertTrue(query.matchesOnly(item))
                stored = attributes.dataValue(for: kSecValueData)
                return errSecSuccess
            },
            deleteHandler: { query in
                XCTAssertTrue(query.matchesOnly(item))
                stored = nil
                return errSecSuccess
            }
        )
        func launch() -> KeychainService {
            KeychainService(
                serviceName: KeychainService.successorServiceName,
                secItemClient: fake,
                itemCreationAttributeProvider: FakeItemCreationAttributeProvider(),
                itemAccessValidator: FakeItemAccessValidator(),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )
        }

        try launch().save("initial", for: "permission", accessMode: mode)
        let next = launch()
        XCTAssertEqual(try next.get(for: "permission", accessMode: mode), "initial")
        try next.save("changed", for: "permission", accessMode: mode)
        XCTAssertEqual(try launch().get(for: "permission", accessMode: mode), "changed")
        try next.delete(for: "permission", accessMode: mode)
        XCTAssertNil(stored)
        XCTAssertThrowsError(try launch().get(for: "permission", accessMode: mode)) { error in
            XCTAssertEqual(error as? KeychainService.KeychainError, .itemNotFound)
        }
        XCTAssertEqual(fake.operationLog, ["add", "update"])
        for query in fake.copyQueries + fake.updateQueries + fake.deleteQueries + fake.addQueries {
            XCTAssertEqual(query.stringValue(for: kSecAttrService), KeychainService.successorServiceName)
            XCTAssertEqual(query.stringValue(for: kSecAttrAccount), "permission")
            XCTAssertEqual(query.boolValue(for: kSecUseDataProtectionKeychain), false)
            XCTAssertTrue(query.disallowsInteraction)
        }
    }

    func testNoninteractiveReadAddsUISkip() throws {
        let fake = FakeSecItemClient { _, result in
            result?.pointee = Data("stored-value".utf8) as NSData
            return errSecSuccess
        }
        let service = makeService(secItemClient: fake)

        let value = try service.get(
            for: "api-key",
            accessMode: .nonInteractive(reason: .test)
        )

        XCTAssertEqual(value, "stored-value")
        let query = try XCTUnwrap(fake.copyQueries.first)
        XCTAssertEqual(query.stringValue(for: kSecUseAuthenticationUI), kSecUseAuthenticationUISkip as String)
    }

    func testInteractiveReadDoesNotAddUISkip() throws {
        let fake = FakeSecItemClient { _, result in
            result?.pointee = Data("stored-value".utf8) as NSData
            return errSecSuccess
        }
        let service = makeService(secItemClient: fake)

        XCTAssertEqual(try service.get(for: "api-key", accessMode: .interactive), "stored-value")
        let query = try XCTUnwrap(fake.copyQueries.first)
        XCTAssertNil(query.stringValue(for: kSecUseAuthenticationUI))
    }

    func testReadMapsSecurityStatusesToSanitizedErrors() {
        let scenarios: [(OSStatus, KeychainService.KeychainError)] = [
            (errSecItemNotFound, .itemNotFound),
            (errSecInteractionNotAllowed, .interactionNotAllowed),
            (errSecUserCanceled, .userInteractionCancelled),
            (errSecAuthFailed, .authenticationFailed),
            (errSecInvalidOwnerEdit, .invalidOwnerEdit),
            (OSStatus(-12345), .unexpectedStatus(-12345))
        ]

        for (status, expectedError) in scenarios {
            let service = makeService(secItemClient: FakeSecItemClient { _, _ in status })
            XCTAssertThrowsError(
                try service.get(for: "api-key", accessMode: .nonInteractive(reason: .test)),
                "status=\(status)"
            ) { error in
                XCTAssertEqual(error as? KeychainService.KeychainError, expectedError, "status=\(status)")
            }
        }
    }

    func testCanonicalMissingThrowsItemNotFoundWithoutFallback() throws {
        let canonicalService = "test.canonical.missing"
        let fake = FakeSecItemClient { _, _ in
            errSecItemNotFound
        }
        let service = makeService(serviceName: canonicalService, secItemClient: fake)

        XCTAssertThrowsError(
            try service.get(for: "api-key", accessMode: .nonInteractive(reason: .test))
        ) { error in
            XCTAssertEqual(error as? KeychainService.KeychainError, .itemNotFound)
        }

        XCTAssertEqual(fake.copyQueries.map { $0.stringValue(for: kSecAttrService) }, [canonicalService])
    }

    func testCanonicalInteractionDenialFailsClosedWithoutFallback() throws {
        let canonicalService = "test.canonical.denied"
        let fake = FakeSecItemClient { query, result in
            switch query.stringValue(for: kSecAttrService) {
            case canonicalService:
                return errSecInteractionNotAllowed
            case "test.noncanonical.denied":
                result?.pointee = Data("noncanonical-value".utf8) as NSData
                return errSecSuccess
            default:
                return errSecItemNotFound
            }
        }
        let service = makeService(serviceName: canonicalService, secItemClient: fake)

        XCTAssertThrowsError(
            try service.get(for: "api-key", accessMode: .nonInteractive(reason: .test))
        ) { error in
            XCTAssertEqual(error as? KeychainService.KeychainError, .interactionNotAllowed)
        }

        XCTAssertEqual(fake.copyQueries.map { $0.stringValue(for: kSecAttrService) }, [canonicalService])
    }

    func testDeleteDeletesOnlyCanonicalService() throws {
        let canonicalService = "test.canonical.delete"
        let fake = FakeSecItemClient(
            copyHandler: { _, _ in errSecItemNotFound },
            deleteHandler: { _ in errSecSuccess }
        )
        let service = makeService(serviceName: canonicalService, secItemClient: fake)

        try service.delete(for: "api-key", accessMode: .nonInteractive(reason: .test))

        XCTAssertEqual(fake.deleteQueries.map { $0.stringValue(for: kSecAttrService) }, [canonicalService])
        let deleteQuery = try XCTUnwrap(fake.deleteQueries.first)
        XCTAssertEqual(deleteQuery.stringValue(for: kSecUseAuthenticationUI), kSecUseAuthenticationUISkip as String)
    }

    func testInteractiveDeleteRecoversInvalidOwnerUsingOnlyValidatedReference() throws {
        let item = NSObject()
        var lookupCount = 0
        let fake = FakeSecItemClient(
            copyHandler: { _, result in
                lookupCount += 1
                guard lookupCount == 1 else { return errSecItemNotFound }
                result?.pointee = item
                return errSecSuccess
            },
            deleteHandler: { _ in errSecInvalidOwnerEdit }
        )
        let validator = FakeItemAccessValidator()
        let service = KeychainService(
            serviceName: "test.migration.bridge",
            secItemClient: fake,
            itemIdentityAttributes: [kSecAttrLabel as String: "expected-label"],
            itemAccessValidator: validator,
            itemAccessProvider: FakeSecKeychainItemAccessProvider()
        )

        try service.delete(for: "ZAIAPI")

        XCTAssertEqual(fake.deleteQueries.count, 1)
        XCTAssertEqual(fake.classicDeleteItems.count, 1)
        XCTAssertTrue(fake.classicDeleteItems.first === item)
        XCTAssertEqual(validator.validationCount, 2)
        XCTAssertEqual(fake.copyQueries.count, 2)
        for query in fake.copyQueries {
            XCTAssertEqual(query.stringValue(for: kSecAttrService), "test.migration.bridge")
            XCTAssertEqual(query.stringValue(for: kSecAttrAccount), "ZAIAPI")
            XCTAssertEqual(query.stringValue(for: kSecAttrLabel), "expected-label")
            XCTAssertEqual(query.boolValue(for: kSecReturnRef), true)
            XCTAssertNil(query.boolValue(for: kSecReturnData))
        }
        let lookup = try XCTUnwrap(fake.copyQueries.first)
        XCTAssertEqual(lookup.stringValue(for: kSecAttrService), "test.migration.bridge")
        XCTAssertEqual(lookup.stringValue(for: kSecAttrAccount), "ZAIAPI")
        XCTAssertEqual(lookup.boolValue(for: kSecReturnRef), true)
        XCTAssertNil(lookup.boolValue(for: kSecReturnData))
        XCTAssertTrue(fake.addQueries.isEmpty)
        XCTAssertTrue(fake.updateQueries.isEmpty)
    }

    func testInvalidOwnerRecoveryNeverRunsForNoninteractiveOrUnvalidatedDeletes() {
        for hasValidator in [false, true] {
            for accessMode: KeychainAccessMode in [.interactive, .nonInteractive(reason: .test)] {
                guard !hasValidator || accessMode.isNonInteractive else { continue }
                let fake = FakeSecItemClient(
                    copyHandler: { _, result in
                        result?.pointee = NSObject()
                        return errSecSuccess
                    },
                    deleteHandler: { _ in errSecInvalidOwnerEdit }
                )
                let service = KeychainService(
                    serviceName: "test.migration.bridge",
                    secItemClient: fake,
                    itemAccessValidator: hasValidator ? FakeItemAccessValidator() : nil,
                    itemAccessProvider: FakeSecKeychainItemAccessProvider()
                )

                XCTAssertThrowsError(try service.delete(for: "ZAIAPI", accessMode: accessMode)) { error in
                    XCTAssertEqual(error as? KeychainService.KeychainError, .invalidOwnerEdit)
                }
                XCTAssertEqual(fake.deleteQueries.count, 1)
                XCTAssertTrue(fake.classicDeleteItems.isEmpty)
            }
        }
    }

    func testDeleteDoesNotRecoverOtherStatusesOrSuppressRecoveryFailures() throws {
        for status in [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, OSStatus(-12345)] {
            let fake = FakeSecItemClient(
                copyHandler: { _, result in
                    result?.pointee = NSObject()
                    return errSecSuccess
                },
                deleteHandler: { _ in status }
            )
            let service = KeychainService(
                serviceName: "test.migration.bridge",
                secItemClient: fake,
                itemAccessValidator: FakeItemAccessValidator(),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )
            XCTAssertThrowsError(try service.delete(for: "ZAIAPI"))
            XCTAssertTrue(fake.classicDeleteItems.isEmpty)
        }

        for status in [errSecSuccess, errSecItemNotFound, errSecInvalidItemRef, errSecAuthFailed, errSecUserCanceled] {
            var lookupCount = 0
            let fake = FakeSecItemClient(
                copyHandler: { _, result in
                    lookupCount += 1
                    guard lookupCount == 1 else { return errSecItemNotFound }
                    result?.pointee = NSObject()
                    return errSecSuccess
                },
                deleteHandler: { _ in errSecInvalidOwnerEdit },
                classicDeleteHandler: { _ in status }
            )
            let service = KeychainService(
                serviceName: "test.migration.bridge",
                secItemClient: fake,
                itemAccessValidator: FakeItemAccessValidator(),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )
            if status == errSecSuccess || status == errSecItemNotFound || status == errSecInvalidItemRef {
                XCTAssertNoThrow(try service.delete(for: "ZAIAPI"))
            } else {
                XCTAssertThrowsError(try service.delete(for: "ZAIAPI")) { error in
                    let expected: KeychainService.KeychainError = status == errSecAuthFailed
                        ? .authenticationFailed : .userInteractionCancelled
                    XCTAssertEqual(error as? KeychainService.KeychainError, expected)
                }
            }
            XCTAssertEqual(fake.classicDeleteItems.count, 1)
        }
    }

    func testRecoveryNeverDeletesReplacementOrReportsSuccessWhileMatchingItemRemains() {
        for recoveryStatus in [errSecSuccess, errSecItemNotFound, errSecInvalidItemRef] {
            let original = NSObject()
            let replacement = NSObject()
            var lookupCount = 0
            let fake = FakeSecItemClient(
                copyHandler: { _, result in
                    lookupCount += 1
                    result?.pointee = lookupCount == 1 ? original : replacement
                    return errSecSuccess
                },
                deleteHandler: { _ in errSecInvalidOwnerEdit },
                classicDeleteHandler: { _ in recoveryStatus }
            )
            let service = KeychainService(
                serviceName: "test.migration.bridge",
                secItemClient: fake,
                itemAccessValidator: FakeItemAccessValidator(),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )

            XCTAssertThrowsError(try service.delete(for: "ZAIAPI")) { error in
                XCTAssertEqual(error as? KeychainService.KeychainError, .deletionNotConfirmed)
            }
            XCTAssertEqual(fake.classicDeleteItems.count, 1)
            XCTAssertTrue(fake.classicDeleteItems.first === original)
            XCTAssertEqual(fake.deleteQueries.count, 1)
            XCTAssertEqual(lookupCount, 2)
        }
    }

    func testDeleteValidationFailureNeverInvokesEitherDeleteAPI() {
        for validationError in [KeychainACLValidationError.extraPrincipal, .wildcardPrincipal, .missingPrincipal] {
            let fake = FakeSecItemClient(copyHandler: { _, result in
                result?.pointee = NSObject()
                return errSecSuccess
            })
            let service = KeychainService(
                serviceName: "test.migration.bridge",
                secItemClient: fake,
                itemAccessValidator: FakeItemAccessValidator(error: validationError),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )

            XCTAssertThrowsError(try service.delete(for: "ZAIAPI")) { error in
                XCTAssertEqual(error as? KeychainACLValidationError, validationError)
            }
            XCTAssertTrue(fake.deleteQueries.isEmpty)
            XCTAssertTrue(fake.classicDeleteItems.isEmpty)
        }
    }

    func testValidatedNormalDeleteConfirmsAbsenceWithoutRecovery() throws {
        var lookupCount = 0
        let fake = FakeSecItemClient(copyHandler: { _, result in
            lookupCount += 1
            guard lookupCount == 1 else { return errSecItemNotFound }
            result?.pointee = NSObject()
            return errSecSuccess
        })
        let validator = FakeItemAccessValidator()
        let service = KeychainService(
            serviceName: "test.migration.bridge",
            secItemClient: fake,
            itemAccessValidator: validator,
            itemAccessProvider: FakeSecKeychainItemAccessProvider()
        )

        try service.delete(for: "ZAIAPI")

        XCTAssertEqual(fake.copyQueries.count, 2)
        XCTAssertEqual(fake.deleteQueries.count, 1)
        XCTAssertEqual(validator.validationCount, 1)
        XCTAssertTrue(fake.classicDeleteItems.isEmpty)
    }

    func testValidatedDeleteNeverFollowsOrHidesASecondMatchingItem() {
        for status in [errSecSuccess, errSecItemNotFound] {
            let original = NSObject()
            var lookupCount = 0
            let fake = FakeSecItemClient(
                copyHandler: { query, result in
                    lookupCount += 1
                    XCTAssertEqual(query.boolValue(for: kSecReturnRef), true)
                    XCTAssertNil(query.boolValue(for: kSecReturnData))
                    XCTAssertFalse(query.matchesOnly(original))
                    result?.pointee = lookupCount == 1 ? original : NSObject()
                    return errSecSuccess
                },
                deleteHandler: { query in
                    XCTAssertTrue(query.matchesOnly(original))
                    return status
                }
            )
            let service = KeychainService(
                serviceName: KeychainService.successorServiceName,
                secItemClient: fake,
                itemAccessValidator: FakeItemAccessValidator(),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )
            XCTAssertThrowsError(try service.delete(for: "permission")) { error in
                XCTAssertEqual(error as? KeychainService.KeychainError, .deletionNotConfirmed)
            }
            XCTAssertEqual(lookupCount, 2)
            XCTAssertEqual(fake.deleteQueries.count, 1)
            XCTAssertTrue(fake.classicDeleteItems.isEmpty)
        }
    }

    func testRecoveryPostcheckDenialOrMissingReferenceNeverReportsSuccess() {
        for status in [errSecInteractionNotAllowed, errSecSuccess] {
            var lookupCount = 0
            let fake = FakeSecItemClient(
                copyHandler: { _, result in
                    lookupCount += 1
                    guard lookupCount == 1 else { return status }
                    result?.pointee = NSObject()
                    return errSecSuccess
                },
                deleteHandler: { _ in errSecInvalidOwnerEdit }
            )
            let service = KeychainService(
                serviceName: "test.migration.bridge",
                secItemClient: fake,
                itemAccessValidator: FakeItemAccessValidator(),
                itemAccessProvider: FakeSecKeychainItemAccessProvider()
            )

            XCTAssertThrowsError(try service.delete(for: "ZAIAPI")) { error in
                if status == errSecInteractionNotAllowed {
                    XCTAssertEqual(error as? KeychainService.KeychainError, .interactionNotAllowed)
                } else {
                    XCTAssertEqual(error as? KeychainItemAccessProviderError, .invalidItemReference)
                }
            }
            XCTAssertEqual(fake.classicDeleteItems.count, 1)
            XCTAssertEqual(fake.copyQueries.count, 2)
            XCTAssertEqual(fake.deleteQueries.count, 1)
        }
    }

    func testSystemClassicDeleteRejectsNonKeychainReferences() {
        XCTAssertEqual(SystemSecItemClient().deleteClassicItem(NSObject()), errSecParam)
    }

    func testMigrationPrincipalsDescribeAppBundleWithoutChangingSigningAuthority() throws {
        let bundle = URL(fileURLWithPath: "/Applications/RepoPrompt CE.app")
        let anchor = bundle.appendingPathComponent("Contents/Resources/IdentityMigration/RepoPromptIdentityAnchor")
        let authority = try KeychainAccessAuthority.identityMigration(bundleURL: bundle, anchorURL: anchor)
        let applications = authority.creationAttributeProvider.applications

        XCTAssertEqual(applications.map(\.descriptionPath), [bundle.path, bundle.path])
        XCTAssertEqual(applications.map(\.codeURL), [bundle, anchor])
        XCTAssertEqual(applications.map(\.requirementSource), [
            RuntimeCodeSigningPolicy.developerIDRequirement,
            RuntimeCodeSigningPolicy.successorDeveloperIDRequirement
        ])
    }

    func testDeleteRevalidatesHeldReferenceBeforeRecoveryAndFailsClosedOnACLChange() {
        let fake = FakeSecItemClient(
            copyHandler: { _, result in
                result?.pointee = NSObject()
                return errSecSuccess
            },
            deleteHandler: { _ in errSecInvalidOwnerEdit }
        )
        let validator = FakeItemAccessValidator(
            error: KeychainACLValidationError.extraPrincipal,
            failOnValidation: 2
        )
        let service = KeychainService(
            serviceName: "test.migration.bridge",
            secItemClient: fake,
            itemAccessValidator: validator,
            itemAccessProvider: FakeSecKeychainItemAccessProvider()
        )

        XCTAssertThrowsError(try service.delete(for: "ZAIAPI")) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .extraPrincipal)
        }
        XCTAssertEqual(validator.validationCount, 2)
        XCTAssertTrue(fake.classicDeleteItems.isEmpty)
    }

    func testSaveUpdatesCanonicalNoninteractiveItemWithoutAddingWhenPresent() throws {
        let fake = FakeSecItemClient(
            copyHandler: { _, _ in errSecItemNotFound },
            updateHandler: { _, _ in errSecSuccess }
        )
        let service = makeService(serviceName: KeychainService.officialV2ServiceName, secItemClient: fake)

        try service.save("stored-value", for: "api-key", accessMode: .nonInteractive(reason: .test))

        XCTAssertEqual(fake.operationLog, ["update"])
        XCTAssertTrue(fake.addQueries.isEmpty)
        let updateQuery = try XCTUnwrap(fake.updateQueries.first)
        XCTAssertEqual(updateQuery.stringValue(for: kSecClass), kSecClassGenericPassword as String)
        XCTAssertEqual(updateQuery.stringValue(for: kSecAttrService), KeychainService.officialV2ServiceName)
        XCTAssertEqual(updateQuery.stringValue(for: kSecAttrAccount), "api-key")
        XCTAssertEqual(updateQuery.stringValue(for: kSecUseAuthenticationUI), kSecUseAuthenticationUISkip as String)
        let updateAttributes = try XCTUnwrap(fake.updateAttributes.first)
        XCTAssertEqual(updateAttributes.dataValue(for: kSecValueData), Data("stored-value".utf8))
    }

    func testSaveAddsCanonicalNoninteractiveItemAfterMissingUpdate() throws {
        let fake = FakeSecItemClient(
            copyHandler: { _, _ in errSecItemNotFound },
            addHandler: { _, _ in errSecSuccess },
            updateHandler: { _, _ in errSecItemNotFound }
        )
        let service = makeService(serviceName: KeychainService.officialV2ServiceName, secItemClient: fake)

        try service.save("stored-value", for: "api-key", accessMode: .nonInteractive(reason: .test))

        XCTAssertEqual(fake.operationLog, ["update", "add"])
        let updateQuery = try XCTUnwrap(fake.updateQueries.first)
        XCTAssertEqual(updateQuery.stringValue(for: kSecAttrService), KeychainService.officialV2ServiceName)
        XCTAssertEqual(updateQuery.stringValue(for: kSecAttrAccount), "api-key")
        XCTAssertEqual(updateQuery.stringValue(for: kSecUseAuthenticationUI), kSecUseAuthenticationUISkip as String)
        let addQuery = try XCTUnwrap(fake.addQueries.first)
        XCTAssertEqual(addQuery.stringValue(for: kSecClass), kSecClassGenericPassword as String)
        XCTAssertEqual(addQuery.stringValue(for: kSecAttrService), KeychainService.officialV2ServiceName)
        XCTAssertEqual(addQuery.stringValue(for: kSecAttrAccount), "api-key")
        XCTAssertEqual(addQuery.stringValue(for: kSecUseAuthenticationUI), kSecUseAuthenticationUISkip as String)
        XCTAssertEqual(addQuery.dataValue(for: kSecValueData), Data("stored-value".utf8))
        XCTAssertNil(addQuery.stringValue(for: kSecAttrAccessible))
        XCTAssertNil(addQuery.boolValue(for: kSecAttrSynchronizable))
    }

    func testSaveAddsCreationAttributesOnlyWhenCreatingItem() throws {
        let fake = FakeSecItemClient(
            copyHandler: { _, _ in errSecItemNotFound },
            addHandler: { _, _ in errSecSuccess },
            updateHandler: { _, _ in errSecItemNotFound }
        )
        let provider = FakeItemCreationAttributeProvider()
        let service = KeychainService(
            serviceName: KeychainService.identityMigrationBridgeServiceNamePrefix,
            secItemClient: fake,
            itemCreationAttributeProvider: provider
        )

        try service.save("stored-value", for: "api-key", accessMode: .nonInteractive(reason: .test))

        XCTAssertEqual(provider.callCount, 1)
        XCTAssertEqual(fake.addQueries.first?.stringValue(for: kSecAttrAccess), "test-access-policy")
        XCTAssertNil(fake.addQueries.first?.stringValue(for: kSecAttrAccessible))
        XCTAssertNil(fake.addQueries.first?.boolValue(for: kSecAttrSynchronizable))
        XCTAssertNil(fake.updateAttributes.first?.stringValue(for: kSecAttrAccess))
    }

    func testCreateUsesAttemptScopedServiceIdentityWithoutGenericMarker() throws {
        let attemptIdentifier = "123e4567-e89b-12d3-a456-426614174000"
        let serviceName = try XCTUnwrap(
            KeychainService.identityMigrationBridgeServiceName(for: attemptIdentifier)
        )
        let fake = FakeSecItemClient(
            copyHandler: { _, _ in errSecItemNotFound },
            addHandler: { _, _ in errSecSuccess }
        )
        let provider = FakeItemCreationAttributeProvider()
        let service = KeychainService(
            serviceName: serviceName,
            secItemClient: fake,
            itemCreationAttributeProvider: provider
        )

        try service.create("stored-value", for: "api-key", accessMode: .nonInteractive(reason: .test))

        XCTAssertEqual(fake.operationLog, ["add"])
        XCTAssertTrue(fake.updateQueries.isEmpty)
        let addQuery = try XCTUnwrap(fake.addQueries.first)
        XCTAssertEqual(addQuery.stringValue(for: kSecAttrService), serviceName)
        XCTAssertNil(addQuery.dataValue(for: kSecAttrGeneric))
        XCTAssertEqual(addQuery.stringValue(for: kSecAttrAccess), "test-access-policy")
        XCTAssertNil(addQuery.stringValue(for: kSecAttrAccessible))
        XCTAssertNil(addQuery.boolValue(for: kSecAttrSynchronizable))
    }

    func testAttemptScopedServiceIdentityRequiresCanonicalUUIDAndIsDistinct() throws {
        let first = "123e4567-e89b-12d3-a456-426614174000"
        let second = "123e4567-e89b-12d3-a456-426614174001"
        let firstService = try XCTUnwrap(KeychainService.identityMigrationBridgeServiceName(for: first))
        let secondService = try XCTUnwrap(KeychainService.identityMigrationBridgeServiceName(for: second))

        XCTAssertNotEqual(firstService, secondService)
        XCTAssertTrue(firstService.hasSuffix(first))
        XCTAssertNil(KeychainService.identityMigrationBridgeServiceName(for: first.uppercased()))
        XCTAssertNil(KeychainService.identityMigrationBridgeServiceName(for: "attempt-123"))
    }

    func testACLPrincipalValidationRequiresExactDesignatedRequirements() throws {
        let legacyRequirement = Data("legacy-requirement".utf8)
        let successorRequirement = Data("successor-requirement".utf8)
        let expected = [legacyRequirement, successorRequirement]

        XCTAssertNoThrow(try ClassicKeychainACLValidator.validate(
            principals: [.requirement(successorRequirement), .requirement(legacyRequirement)],
            expected: expected
        ))
        XCTAssertThrowsError(try ClassicKeychainACLValidator.validate(
            principals: [.requirement(legacyRequirement)],
            expected: expected
        )) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .missingPrincipal)
        }
        XCTAssertThrowsError(try ClassicKeychainACLValidator.validate(
            principals: [.requirement(legacyRequirement), .wildcard],
            expected: expected
        )) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .wildcardPrincipal)
        }
        XCTAssertThrowsError(try ClassicKeychainACLValidator.validate(
            principals: [.requirement(legacyRequirement), .requirement(Data("attacker".utf8))],
            expected: expected
        )) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .extraPrincipal)
        }
    }

    func testReadRejectsForgedItemACLBeforeReturningCredentialValue() {
        let fake = FakeSecItemClient { query, result in
            if query.boolValue(for: kSecReturnRef) == true {
                result?.pointee = NSObject()
            } else {
                result?.pointee = Data("attacker-value".utf8) as NSData
            }
            return errSecSuccess
        }
        let validator = FakeItemAccessValidator(error: KeychainACLValidationError.extraPrincipal)
        let service = KeychainService(
            serviceName: KeychainService.identityMigrationLegacyStateServiceName,
            secItemClient: fake,
            itemAccessValidator: validator,
            itemAccessProvider: FakeSecKeychainItemAccessProvider()
        )

        XCTAssertThrowsError(
            try service.get(for: "migration-journal", accessMode: .nonInteractive(reason: .test))
        ) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .extraPrincipal)
        }
        XCTAssertEqual(fake.copyQueries.count, 1)
        XCTAssertEqual(fake.copyQueries.first?.boolValue(for: kSecReturnRef), true)
    }

    func testBridgeManifestACLIsValidatedBeforeFreshAccessRebuild() {
        let fake = FakeSecItemClient { _, result in
            result?.pointee = NSObject()
            return errSecSuccess
        }
        let validator = FakeItemAccessValidator(error: KeychainACLValidationError.extraPrincipal)
        let rebuilder = FakeKeychainAccessRebuilder()
        let provider = ExistingKeychainItemAccessAttributeProvider(
            serviceName: "attempt-service",
            account: SecureStorageIdentityMigrationCoordinator.bridgeManifestAccount,
            accessValidator: validator,
            itemAccessProvider: FakeSecKeychainItemAccessProvider(),
            accessRebuilder: rebuilder,
            secItemClient: fake
        )

        XCTAssertThrowsError(try provider.attributesForNewItem()) { error in
            XCTAssertEqual(error as? KeychainACLValidationError, .extraPrincipal)
        }
        XCTAssertEqual(validator.validationCount, 1)
        XCTAssertEqual(rebuilder.rebuildCount, 0)
    }

    func testBridgeManifestACLIsRebuiltAndFreshAccessIsValidatedBeforeUse() throws {
        let fake = FakeSecItemClient { _, result in
            result?.pointee = NSObject()
            return errSecSuccess
        }
        let donorAccess = NSObject()
        let freshAccess = NSObject()
        let validator = FakeItemAccessValidator()
        let rebuilder = FakeKeychainAccessRebuilder(
            donorAccess: donorAccess,
            freshAccess: freshAccess
        )
        let provider = ExistingKeychainItemAccessAttributeProvider(
            serviceName: "attempt-service",
            account: SecureStorageIdentityMigrationCoordinator.bridgeManifestAccount,
            accessValidator: validator,
            itemAccessProvider: FakeSecKeychainItemAccessProvider(access: donorAccess),
            accessRebuilder: rebuilder,
            secItemClient: fake
        )

        let attributes = try provider.attributesForNewItem()

        XCTAssertTrue(attributes[kSecAttrAccess as String] as AnyObject === freshAccess)
        XCTAssertEqual(validator.validationCount, 2)
        XCTAssertEqual(rebuilder.rebuildCount, 1)
    }

    func testFreshAccessRebuilderCreatesDistinctClassicAccessObject() throws {
        var trustedApplication: SecTrustedApplication?
        let applicationStatus = CommandLine.arguments[0].withCString { executablePath in
            SecTrustedApplicationCreateFromPath(executablePath, &trustedApplication)
        }
        XCTAssertEqual(applicationStatus, errSecSuccess)
        let unwrappedApplication = try XCTUnwrap(trustedApplication)

        var donorAccess: SecAccess?
        let accessStatus = SecAccessCreate(
            "RepoPrompt CE rebuilder test" as CFString,
            [unwrappedApplication] as CFArray,
            &donorAccess
        )
        XCTAssertEqual(accessStatus, errSecSuccess)
        let unwrappedDonorAccess = try XCTUnwrap(donorAccess)

        let freshAccess = try FreshClassicKeychainAccessRebuilder().rebuild(unwrappedDonorAccess)

        XCTAssertEqual(CFGetTypeID(freshAccess as CFTypeRef), SecAccessGetTypeID())
        XCTAssertFalse(freshAccess === unwrappedDonorAccess)
    }

    func testPersistentServiceNamesAreIsolatedAndLegacyIsRepairOnly() throws {
        let fingerprintA = String(repeating: "A", count: 64)
        let fingerprintB = String(repeating: "B", count: 64)
        XCTAssertEqual(KeychainService.debugServiceName, "com.repoprompt.ce.debug.keychain")
        XCTAssertEqual(
            KeychainService.appleDevelopmentDebugServiceName(teamIdentifier: "9S455R5DTM"),
            "com.repoprompt.ce.debug.apple-development.9s455r5dtm.keychain.v1"
        )
        let names = Set([
            KeychainService.legacyCanonicalServiceName,
            KeychainService.officialV2ServiceName,
            KeychainService.successorServiceName,
            KeychainService.identityMigrationBridgeServiceNamePrefix,
            KeychainService.identityMigrationLegacyStateServiceName,
            KeychainService.localSelfSignedServiceName(fingerprint: fingerprintA, generation: 1),
            KeychainService.localSelfSignedServiceName(fingerprint: fingerprintA, generation: 2),
            KeychainService.localSelfSignedServiceName(fingerprint: fingerprintB, generation: 1),
            KeychainService.debugServiceName,
            KeychainService.appleDevelopmentDebugServiceName(teamIdentifier: "9S455R5DTM")
        ])
        XCTAssertEqual(names.count, 10)

        let fake = FakeSecItemClient { _, _ in errSecItemNotFound }
        let legacy = KeychainService.legacyRepairSource(secItemClient: fake)
        XCTAssertThrowsError(try legacy.get(for: "api-key", accessMode: .nonInteractive(reason: .test)))
        XCTAssertEqual(
            fake.copyQueries.map { $0.stringValue(for: kSecAttrService) },
            [KeychainService.legacyCanonicalServiceName]
        )
    }

    private func makeService(
        serviceName: String = "test.canonical.service",
        secItemClient: SecItemClient
    ) -> KeychainService {
        KeychainService(
            serviceName: serviceName,
            secItemClient: secItemClient
        )
    }
}

private final class FakeItemCreationAttributeProvider: KeychainItemCreationAttributeProvider {
    private(set) var callCount = 0

    func attributesForNewItem() throws -> [String: Any] {
        callCount += 1
        return [kSecAttrAccess as String: "test-access-policy"]
    }
}

private final class FakeItemAccessValidator: KeychainItemAccessValidator {
    private let error: Error?
    private let failOnValidation: Int
    private(set) var validationCount = 0

    init(error: Error? = nil, failOnValidation: Int = 1) {
        self.error = error
        self.failOnValidation = failOnValidation
    }

    func validate(_: AnyObject) throws {
        validationCount += 1
        if let error, validationCount >= failOnValidation {
            throw error
        }
    }
}

private struct FakeSecKeychainItemAccessProvider: SecKeychainItemAccessProvider {
    let access: AnyObject

    init(access: AnyObject = NSObject()) {
        self.access = access
    }

    func copyAccess(from _: AnyObject) throws -> AnyObject {
        access
    }
}

private final class FakeKeychainAccessRebuilder: KeychainAccessRebuilder {
    private let donorAccess: AnyObject?
    private let freshAccess: AnyObject
    private(set) var rebuildCount = 0

    init(
        donorAccess: AnyObject? = nil,
        freshAccess: AnyObject = NSObject()
    ) {
        self.donorAccess = donorAccess
        self.freshAccess = freshAccess
    }

    func rebuild(_ access: AnyObject) throws -> AnyObject {
        rebuildCount += 1
        if let donorAccess {
            XCTAssertTrue(access === donorAccess)
        }
        return freshAccess
    }
}

private final class FakeSecItemClient: SecItemClient {
    typealias CopyHandler = (CapturedQuery, UnsafeMutablePointer<AnyObject?>?) -> OSStatus

    private let copyHandler: CopyHandler
    private let addHandler: (CapturedQuery, UnsafeMutablePointer<AnyObject?>?) -> OSStatus
    private let updateHandler: (CapturedQuery, CapturedQuery) -> OSStatus
    private let deleteHandler: (CapturedQuery) -> OSStatus
    private let classicDeleteHandler: (AnyObject) -> OSStatus
    private(set) var classicDeleteItems: [AnyObject] = []

    private(set) var copyQueries: [CapturedQuery] = []
    private(set) var addQueries: [CapturedQuery] = []
    private(set) var updateQueries: [CapturedQuery] = []
    private(set) var updateAttributes: [CapturedQuery] = []
    private(set) var deleteQueries: [CapturedQuery] = []
    private(set) var operationLog: [String] = []

    init(
        copyHandler: @escaping CopyHandler,
        addHandler: @escaping (CapturedQuery, UnsafeMutablePointer<AnyObject?>?) -> OSStatus = { _, _ in errSecSuccess },
        updateHandler: @escaping (CapturedQuery, CapturedQuery) -> OSStatus = { _, _ in errSecItemNotFound },
        deleteHandler: @escaping (CapturedQuery) -> OSStatus = { _ in errSecSuccess },
        classicDeleteHandler: @escaping (AnyObject) -> OSStatus = { _ in errSecSuccess }
    ) {
        self.copyHandler = copyHandler
        self.addHandler = addHandler
        self.updateHandler = updateHandler
        self.deleteHandler = deleteHandler
        self.classicDeleteHandler = classicDeleteHandler
    }

    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> OSStatus {
        let captured = CapturedQuery(query)
        copyQueries.append(captured)
        return copyHandler(captured, result)
    }

    func add(_ query: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> OSStatus {
        let captured = CapturedQuery(query)
        addQueries.append(captured)
        operationLog.append("add")
        return addHandler(captured, result)
    }

    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        let capturedQuery = CapturedQuery(query)
        let capturedAttributes = CapturedQuery(attributes)
        updateQueries.append(capturedQuery)
        updateAttributes.append(capturedAttributes)
        operationLog.append("update")
        return updateHandler(capturedQuery, capturedAttributes)
    }

    func deleteClassicItem(_ item: AnyObject) -> OSStatus {
        classicDeleteItems.append(item)
        return classicDeleteHandler(item)
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        let captured = CapturedQuery(query)
        deleteQueries.append(captured)
        return deleteHandler(captured)
    }
}

private struct CapturedQuery {
    private let dictionary: NSDictionary

    init(_ query: CFDictionary) {
        dictionary = query as NSDictionary
    }

    var disallowsInteraction: Bool {
        (dictionary[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true
    }

    func matchesOnly(_ item: AnyObject) -> Bool {
        guard let items = dictionary[kSecMatchItemList as String] as? [AnyObject] else { return false }
        return items.count == 1 && items.first === item
    }

    func stringValue(for key: CFString) -> String? {
        if let value = dictionary[key as String] as? String {
            return value
        }
        if let value = dictionary[key] as? String {
            return value
        }
        return nil
    }

    func dataValue(for key: CFString) -> Data? {
        if let value = dictionary[key as String] as? Data {
            return value
        }
        if let value = dictionary[key as String] as? NSData {
            return value as Data
        }
        if let value = dictionary[key] as? Data {
            return value
        }
        if let value = dictionary[key] as? NSData {
            return value as Data
        }
        return nil
    }

    func boolValue(for key: CFString) -> Bool? {
        if let value = dictionary[key as String] as? Bool {
            return value
        }
        if let value = dictionary[key] as? Bool {
            return value
        }
        return nil
    }
}
