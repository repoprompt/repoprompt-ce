import CryptoKit
import Foundation
import RepoPromptCodeMapCore
import RepoPromptVCS

package enum CodeMapRootManifestModelError: Error, Equatable {
    case invalidNamespace
    case invalidWorktreeIdentity
    case invalidRelativePath
    case invalidAuthority
    case invalidMode
    case invalidContribution
    case invalidOrdering
    case artifactKeyMismatch
    case inputTooLarge
    case corruptRecord
    case staleAuthority
}

package enum CodeMapRootManifestDecodeFailure: Error, Hashable {
    case invalidEnvelope
    case checksumMismatch
    case invalidMagic
    case unsupportedCodecVersion
    case namespaceValidation
    case namespaceDigestMismatch
    case expectedNamespaceMismatch
    case authorityValidation
    case orderingValidation
    case contributionValidation
    case recordValidation
    case trailingPayload
    case nonCanonicalEncoding
}

/// A Git-only manifest namespace. The shared repository namespace permits CAS/locator reuse,
/// while the exact worktree and loaded-root prefix deliberately prevent manifest reuse.
package struct CodeMapRootManifestNamespace: Hashable {
    package static let currentSchemaVersion: UInt32 = 1
    package static let currentPolicyVersion: UInt32 = 1
    package static let maximumCanonicalByteCount = 64 * 1024

    private static let domain = "codemap-root-manifest-namespace-v1"

    package let repositoryNamespace: GitBlobRepositoryNamespace
    package let worktreeIdentity: String
    package let repositoryRelativeLoadedRootPrefix: String
    package let objectFormat: GitObjectFormat
    package let schemaVersion: UInt32
    package let policyVersion: UInt32
    package let pipelineIdentity: CodeMapPipelineIdentity
    package let repositoryBindingEpoch: String
    package let worktreeBindingEpoch: String
    package let storageDigestHex: String

    package init(
        repositoryNamespace: GitBlobRepositoryNamespace,
        worktreeIdentity: String,
        repositoryRelativeLoadedRootPrefix: String,
        objectFormat: GitObjectFormat,
        schemaVersion: UInt32 = Self.currentSchemaVersion,
        policyVersion: UInt32 = Self.currentPolicyVersion,
        pipelineIdentity: CodeMapPipelineIdentity,
        repositoryBindingEpoch: String,
        worktreeBindingEpoch: String
    ) throws {
        guard Self.isWorktreeIdentity(worktreeIdentity) else {
            throw CodeMapRootManifestModelError.invalidWorktreeIdentity
        }
        guard Self.isRepositoryRelativePath(repositoryRelativeLoadedRootPrefix, allowEmpty: true) else {
            throw CodeMapRootManifestModelError.invalidRelativePath
        }
        guard schemaVersion > 0,
              policyVersion > 0,
              Self.isBoundedAuthorityString(repositoryBindingEpoch),
              Self.isBoundedAuthorityString(worktreeBindingEpoch)
        else {
            throw CodeMapRootManifestModelError.invalidNamespace
        }
        self.repositoryNamespace = repositoryNamespace
        self.worktreeIdentity = worktreeIdentity
        self.repositoryRelativeLoadedRootPrefix = repositoryRelativeLoadedRootPrefix
        self.objectFormat = objectFormat
        self.schemaVersion = schemaVersion
        self.policyVersion = policyVersion
        self.pipelineIdentity = pipelineIdentity
        self.repositoryBindingEpoch = repositoryBindingEpoch
        self.worktreeBindingEpoch = worktreeBindingEpoch
        let encoded = Self.encodeCanonicalBytes(
            repositoryNamespace: repositoryNamespace,
            worktreeIdentity: worktreeIdentity,
            repositoryRelativeLoadedRootPrefix: repositoryRelativeLoadedRootPrefix,
            objectFormat: objectFormat,
            schemaVersion: schemaVersion,
            policyVersion: policyVersion,
            pipelineIdentity: pipelineIdentity,
            repositoryBindingEpoch: repositoryBindingEpoch,
            worktreeBindingEpoch: worktreeBindingEpoch
        )
        guard encoded.count <= Self.maximumCanonicalByteCount else {
            throw CodeMapRootManifestModelError.inputTooLarge
        }
        storageDigestHex = Data(SHA256.hash(data: encoded)).lowercaseHex
    }

    package init(canonicalBytes: Data) throws {
        guard canonicalBytes.count <= Self.maximumCanonicalByteCount else {
            throw CodeMapRootManifestModelError.inputTooLarge
        }
        var reader = CodeMapRootManifestReader(data: canonicalBytes)
        guard try reader.readData(count: Self.domain.utf8.count) == Data(Self.domain.utf8) else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        let repositoryNamespace = try GitBlobRepositoryNamespace(
            rawValue: reader.readData(count: GitBlobRepositoryNamespace.encodedByteCount).lowercaseHex
        )
        let worktreeIdentity = try reader.readString(maximumByteCount: 128)
        let prefix = try reader.readString(maximumByteCount: 4 * 1024, allowEmpty: true)
        let objectFormat = try reader.readObjectFormat()
        let schemaVersion = try reader.readUInt32()
        let policyVersion = try reader.readUInt32()
        let pipelineBytes = try reader.readLengthPrefixedData(maximumByteCount: 32 * 1024)
        let repositoryBindingEpoch = try reader.readString(maximumByteCount: 1024)
        let worktreeBindingEpoch = try reader.readString(maximumByteCount: 1024)
        guard reader.isAtEnd else { throw CodeMapRootManifestModelError.corruptRecord }
        let pipeline: CodeMapPipelineIdentity
        do {
            pipeline = try CodeMapPipelineIdentity(canonicalBytes: pipelineBytes)
        } catch {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        try self.init(
            repositoryNamespace: repositoryNamespace,
            worktreeIdentity: worktreeIdentity,
            repositoryRelativeLoadedRootPrefix: prefix,
            objectFormat: objectFormat,
            schemaVersion: schemaVersion,
            policyVersion: policyVersion,
            pipelineIdentity: pipeline,
            repositoryBindingEpoch: repositoryBindingEpoch,
            worktreeBindingEpoch: worktreeBindingEpoch
        )
        guard canonicalBytes == self.canonicalBytes else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
    }

    package var canonicalBytes: Data {
        Self.encodeCanonicalBytes(
            repositoryNamespace: repositoryNamespace,
            worktreeIdentity: worktreeIdentity,
            repositoryRelativeLoadedRootPrefix: repositoryRelativeLoadedRootPrefix,
            objectFormat: objectFormat,
            schemaVersion: schemaVersion,
            policyVersion: policyVersion,
            pipelineIdentity: pipelineIdentity,
            repositoryBindingEpoch: repositoryBindingEpoch,
            worktreeBindingEpoch: worktreeBindingEpoch
        )
    }

    private static func encodeCanonicalBytes(
        repositoryNamespace: GitBlobRepositoryNamespace,
        worktreeIdentity: String,
        repositoryRelativeLoadedRootPrefix: String,
        objectFormat: GitObjectFormat,
        schemaVersion: UInt32,
        policyVersion: UInt32,
        pipelineIdentity: CodeMapPipelineIdentity,
        repositoryBindingEpoch: String,
        worktreeBindingEpoch: String
    ) -> Data {
        let pipelineBytes = pipelineIdentity.canonicalBytes
        let capacity = Self.domain.utf8.count
            + GitBlobRepositoryNamespace.encodedByteCount
            + 4 + worktreeIdentity.utf8.count
            + 4 + repositoryRelativeLoadedRootPrefix.utf8.count
            + 1 + 4 + 4
            + 4 + pipelineBytes.count
            + 4 + repositoryBindingEpoch.utf8.count
            + 4 + worktreeBindingEpoch.utf8.count
        var writer = CodeMapRootManifestWriter(capacity: capacity)
        writer.append(Data(Self.domain.utf8))
        writer.append(repositoryNamespace.rawValue.canonicalHexData)
        writer.appendString(worktreeIdentity)
        writer.appendString(repositoryRelativeLoadedRootPrefix)
        writer.append(objectFormat.manifestTag)
        writer.append(schemaVersion)
        writer.append(policyVersion)
        writer.appendLengthPrefixed(pipelineBytes)
        writer.appendString(repositoryBindingEpoch)
        writer.appendString(worktreeBindingEpoch)
        return writer.data
    }

    package var shard: String {
        String(storageDigestHex.prefix(2))
    }

    package var isCurrent: Bool {
        schemaVersion == Self.currentSchemaVersion && policyVersion == Self.currentPolicyVersion
    }

    package func contains(repositoryRelativePath: String) -> Bool {
        guard Self.isRepositoryRelativePath(repositoryRelativePath, allowEmpty: false) else { return false }
        if repositoryRelativeLoadedRootPrefix.isEmpty {
            return true
        }
        return repositoryRelativePath.hasPrefix(repositoryRelativeLoadedRootPrefix + "/")
    }

    fileprivate static func isRepositoryRelativePath(_ value: String, allowEmpty: Bool) -> Bool {
        let utf8 = value.utf8
        guard utf8.count <= 4 * 1024 else { return false }
        if utf8.isEmpty {
            return allowEmpty
        }
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        var segmentStart = utf8.startIndex
        var segmentLength = 0
        var dotCount = 0
        for index in utf8.indices {
            let byte = utf8[index]
            if byte == 0 {
                return false
            }
            if byte == slash {
                if segmentLength == 0 || (segmentLength <= 2 && dotCount == segmentLength) {
                    return false
                }
                segmentStart = utf8.index(after: index)
                segmentLength = 0
                dotCount = 0
            } else {
                if byte == dot {
                    dotCount += 1
                }
                segmentLength += 1
            }
        }
        _ = segmentStart
        return segmentLength > 0 && !(segmentLength <= 2 && dotCount == segmentLength)
    }

    fileprivate static func isBoundedAuthorityString(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && !value.contains("\0")
    }

    private static func isWorktreeIdentity(_ value: String) -> Bool {
        let suffix = value.dropFirst(3)
        return value.hasPrefix("wt_") && suffix.utf8.count == 64 && suffix.utf8.allSatisfy { byte in
            (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte) ||
                (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
        }
    }
}

/// The Git authority required to revalidate every record in one manifest snapshot.
package struct CodeMapRootManifestAuthority: Hashable {
    private static let domain = "codemap-root-manifest-authority-v1"

    package let authorityGeneration: UInt64
    package let repositoryBindingEpoch: String
    package let worktreeBindingEpoch: String
    package let layoutGeneration: String
    package let indexGeneration: String
    package let checkoutConfigurationGeneration: String
    package let attributeGeneration: String
    package let sparseGeneration: String
    package let metadataGeneration: String
    /// Precomputed SHA-256 digest of `canonicalBytes`. Stored once on init because
    /// `CodeMapRootManifestRecord.decodeCanonical` reads `authority.digest` for every record.
    package let digest: CodeMapSHA256Digest

    package init(
        authorityGeneration: UInt64,
        repositoryBindingEpoch: String,
        worktreeBindingEpoch: String,
        layoutGeneration: String,
        indexGeneration: String,
        checkoutConfigurationGeneration: String,
        attributeGeneration: String,
        sparseGeneration: String,
        metadataGeneration: String
    ) throws {
        guard authorityGeneration > 0,
              CodeMapRootManifestNamespace.isBoundedAuthorityString(repositoryBindingEpoch),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(worktreeBindingEpoch),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(layoutGeneration),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(indexGeneration),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(checkoutConfigurationGeneration),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(attributeGeneration),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(sparseGeneration),
              CodeMapRootManifestNamespace.isBoundedAuthorityString(metadataGeneration)
        else {
            throw CodeMapRootManifestModelError.invalidAuthority
        }
        self.authorityGeneration = authorityGeneration
        self.repositoryBindingEpoch = repositoryBindingEpoch
        self.worktreeBindingEpoch = worktreeBindingEpoch
        self.layoutGeneration = layoutGeneration
        self.indexGeneration = indexGeneration
        self.checkoutConfigurationGeneration = checkoutConfigurationGeneration
        self.attributeGeneration = attributeGeneration
        self.sparseGeneration = sparseGeneration
        self.metadataGeneration = metadataGeneration
        let encoded = Self.encodeCanonicalBytes(
            authorityGeneration: authorityGeneration,
            repositoryBindingEpoch: repositoryBindingEpoch,
            worktreeBindingEpoch: worktreeBindingEpoch,
            layoutGeneration: layoutGeneration,
            indexGeneration: indexGeneration,
            checkoutConfigurationGeneration: checkoutConfigurationGeneration,
            attributeGeneration: attributeGeneration,
            sparseGeneration: sparseGeneration,
            metadataGeneration: metadataGeneration
        )
        digest = try CodeMapSHA256Digest(bytes: Data(SHA256.hash(data: encoded)))
    }

    fileprivate init(canonicalBytes: Data) throws {
        var reader = CodeMapRootManifestReader(data: canonicalBytes)
        guard try reader.readData(count: Self.domain.utf8.count) == Data(Self.domain.utf8) else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        try self.init(
            authorityGeneration: reader.readUInt64(),
            repositoryBindingEpoch: reader.readString(maximumByteCount: 1024),
            worktreeBindingEpoch: reader.readString(maximumByteCount: 1024),
            layoutGeneration: reader.readString(maximumByteCount: 1024),
            indexGeneration: reader.readString(maximumByteCount: 1024),
            checkoutConfigurationGeneration: reader.readString(maximumByteCount: 1024),
            attributeGeneration: reader.readString(maximumByteCount: 1024),
            sparseGeneration: reader.readString(maximumByteCount: 1024),
            metadataGeneration: reader.readString(maximumByteCount: 1024)
        )
        guard reader.isAtEnd, canonicalBytes == self.canonicalBytes else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
    }

    fileprivate var canonicalBytes: Data {
        Self.encodeCanonicalBytes(
            authorityGeneration: authorityGeneration,
            repositoryBindingEpoch: repositoryBindingEpoch,
            worktreeBindingEpoch: worktreeBindingEpoch,
            layoutGeneration: layoutGeneration,
            indexGeneration: indexGeneration,
            checkoutConfigurationGeneration: checkoutConfigurationGeneration,
            attributeGeneration: attributeGeneration,
            sparseGeneration: sparseGeneration,
            metadataGeneration: metadataGeneration
        )
    }

    private static func encodeCanonicalBytes(
        authorityGeneration: UInt64,
        repositoryBindingEpoch: String,
        worktreeBindingEpoch: String,
        layoutGeneration: String,
        indexGeneration: String,
        checkoutConfigurationGeneration: String,
        attributeGeneration: String,
        sparseGeneration: String,
        metadataGeneration: String
    ) -> Data {
        let capacity = Self.domain.utf8.count
            + 8
            + 4 + repositoryBindingEpoch.utf8.count
            + 4 + worktreeBindingEpoch.utf8.count
            + 4 + layoutGeneration.utf8.count
            + 4 + indexGeneration.utf8.count
            + 4 + checkoutConfigurationGeneration.utf8.count
            + 4 + attributeGeneration.utf8.count
            + 4 + sparseGeneration.utf8.count
            + 4 + metadataGeneration.utf8.count
        var writer = CodeMapRootManifestWriter(capacity: capacity)
        writer.append(Data(Self.domain.utf8))
        writer.append(authorityGeneration)
        writer.appendString(repositoryBindingEpoch)
        writer.appendString(worktreeBindingEpoch)
        writer.appendString(layoutGeneration)
        writer.appendString(indexGeneration)
        writer.appendString(checkoutConfigurationGeneration)
        writer.appendString(attributeGeneration)
        writer.appendString(sparseGeneration)
        writer.appendString(metadataGeneration)
        return writer.data
    }
}

package enum CodeMapRootManifestGitMode: UInt8, Hashable {
    case regular = 1
    case executable = 2

    package var gitValue: String {
        switch self {
        case .regular: "100644"
        case .executable: "100755"
        }
    }

    package init(gitValue: String) throws {
        switch gitValue {
        case "100644": self = .regular
        case "100755": self = .executable
        default: throw CodeMapRootManifestModelError.invalidMode
        }
    }
}

package enum CodeMapRootManifestOutcome: UInt8, Hashable {
    case ready = 1
    case readyNoSymbols = 2
    case terminalOversize = 3
    case terminalDecodeFailure = 4
    case terminalParseFailure = 5
}

package struct CodeMapRootManifestContributionIdentity: Hashable {
    package let schemaVersion: UInt32
    package let policyVersion: UInt32
    package let digest: CodeMapSHA256Digest

    package init(_ contribution: CodeMapSelectionGraphContribution) {
        schemaVersion = contribution.schemaVersion
        policyVersion = contribution.policyVersion
        digest = contribution.contributionDigest
    }

    fileprivate init(schemaVersion: UInt32, policyVersion: UInt32, digest: CodeMapSHA256Digest) throws {
        guard schemaVersion > 0, policyVersion > 0 else {
            throw CodeMapRootManifestModelError.invalidContribution
        }
        self.schemaVersion = schemaVersion
        self.policyVersion = policyVersion
        self.digest = digest
    }
}

/// Persisted, path-free symbol metadata used only to plan bounded automatic-selection demand.
/// A matching envelope never authorizes publication; normal locator/CAS/demand validation still does.
package struct CodeMapRootManifestContributionEnvelope: Hashable {
    package static let maximumNameCount = 16384
    package static let maximumNameByteCount = 16 * 1024

    package let identity: CodeMapRootManifestContributionIdentity
    package let sortedUniqueDefinitions: [String]
    package let sortedUniqueReferences: [String]

    package init(_ contribution: CodeMapSelectionGraphContribution) {
        identity = CodeMapRootManifestContributionIdentity(contribution)
        sortedUniqueDefinitions = contribution.sortedUniqueDefinitions
        sortedUniqueReferences = contribution.sortedUniqueReferences
    }

    fileprivate init(
        identity: CodeMapRootManifestContributionIdentity,
        artifactKey: CodeMapArtifactKey,
        artifactKeyCanonicalBytes: Data? = nil,
        definitions: [String],
        references: [String]
    ) throws {
        guard identity.schemaVersion == CodeMapSelectionGraphContribution.currentSchemaVersion,
              identity.policyVersion == CodeMapSelectionGraphContribution.currentPolicyVersion,
              definitions.count <= Self.maximumNameCount,
              references.count <= Self.maximumNameCount,
              definitions.allSatisfy({ $0.utf8.count <= Self.maximumNameByteCount }),
              references.allSatisfy({ $0.utf8.count <= Self.maximumNameByteCount }),
              CodeMapSelectionGraphContribution.isCanonicalSortedUnique(definitions),
              CodeMapSelectionGraphContribution.isCanonicalSortedUnique(references),
              CodeMapSelectionGraphContribution.matchesDigest(
                  identity.digest,
                  artifactKeyCanonicalBytes: artifactKeyCanonicalBytes ?? artifactKey.canonicalBytes,
                  definitions: definitions,
                  references: references
              )
        else { throw CodeMapRootManifestModelError.invalidContribution }
        self.identity = identity
        sortedUniqueDefinitions = definitions
        sortedUniqueReferences = references
    }
}

/// A clean Git binding. Construction requires the existing clean-source/CAS association proof.
package struct CodeMapRootManifestRecord: Hashable {
    private enum Construction: Equatable {
        case verifiedAssociation
        case decodedCanonical
    }

    private final class Storage: Sendable {
        let repositoryRelativePath: String
        let locatorIdentity: GitBlobCodeMapLocatorIdentity
        let artifactKey: CodeMapArtifactKey
        let gitMode: CodeMapRootManifestGitMode
        let outcome: CodeMapRootManifestOutcome
        let contributionEnvelope: CodeMapRootManifestContributionEnvelope?
        let legacyContributionIdentity: CodeMapRootManifestContributionIdentity?
        let bindingGeneration: UInt64
        let sourceAuthorityGeneration: UInt64
        let sourceAuthorityDigest: CodeMapSHA256Digest
        let construction: Construction

        init(
            repositoryRelativePath: String,
            locatorIdentity: GitBlobCodeMapLocatorIdentity,
            artifactKey: CodeMapArtifactKey,
            gitMode: CodeMapRootManifestGitMode,
            outcome: CodeMapRootManifestOutcome,
            contributionEnvelope: CodeMapRootManifestContributionEnvelope?,
            legacyContributionIdentity: CodeMapRootManifestContributionIdentity?,
            bindingGeneration: UInt64,
            sourceAuthorityGeneration: UInt64,
            sourceAuthorityDigest: CodeMapSHA256Digest,
            construction: Construction
        ) {
            self.repositoryRelativePath = repositoryRelativePath
            self.locatorIdentity = locatorIdentity
            self.artifactKey = artifactKey
            self.gitMode = gitMode
            self.outcome = outcome
            self.contributionEnvelope = contributionEnvelope
            self.legacyContributionIdentity = legacyContributionIdentity
            self.bindingGeneration = bindingGeneration
            self.sourceAuthorityGeneration = sourceAuthorityGeneration
            self.sourceAuthorityDigest = sourceAuthorityDigest
            self.construction = construction
        }
    }

    private let storage: Storage

    package var repositoryRelativePath: String {
        storage.repositoryRelativePath
    }

    package var locatorIdentity: GitBlobCodeMapLocatorIdentity {
        storage.locatorIdentity
    }

    package var artifactKey: CodeMapArtifactKey {
        storage.artifactKey
    }

    package var gitMode: CodeMapRootManifestGitMode {
        storage.gitMode
    }

    package var outcome: CodeMapRootManifestOutcome {
        storage.outcome
    }

    package var contributionEnvelope: CodeMapRootManifestContributionEnvelope? {
        storage.contributionEnvelope
    }

    package var legacyContributionIdentity: CodeMapRootManifestContributionIdentity? {
        storage.legacyContributionIdentity
    }

    package var bindingGeneration: UInt64 {
        storage.bindingGeneration
    }

    package var contribution: CodeMapRootManifestContributionIdentity? {
        storage.contributionEnvelope?.identity ?? storage.legacyContributionIdentity
    }

    package var sourceAuthorityGeneration: UInt64 {
        storage.sourceAuthorityGeneration
    }

    package var sourceAuthorityDigest: CodeMapSHA256Digest {
        storage.sourceAuthorityDigest
    }

    private var construction: Construction {
        storage.construction
    }

    package var isVerifiedForPublication: Bool {
        storage.construction == .verifiedAssociation
    }

    package static func verifiedClean(
        namespace: CodeMapRootManifestNamespace,
        repositoryRelativePath: String,
        gitMode: CodeMapRootManifestGitMode,
        association: VerifiedGitBlobCodeMapLocatorAssociation,
        contribution: CodeMapSelectionGraphContribution?,
        authority: CodeMapRootManifestAuthority,
        bindingGeneration: UInt64
    ) throws -> Self {
        guard namespace.contains(repositoryRelativePath: repositoryRelativePath) else {
            throw CodeMapRootManifestModelError.invalidRelativePath
        }
        guard association.identity.repositoryNamespace == namespace.repositoryNamespace,
              association.identity.objectFormat == namespace.objectFormat,
              association.identity.pipelineIdentity == namespace.pipelineIdentity,
              association.artifactKey.pipelineIdentity == namespace.pipelineIdentity
        else {
            throw CodeMapRootManifestModelError.artifactKeyMismatch
        }
        let expectedContribution: CodeMapSelectionGraphContribution?
        let outcome: CodeMapRootManifestOutcome
        switch association.outcome {
        case let .ready(artifact):
            outcome = .ready
            expectedContribution = CodeMapSelectionGraphContribution(
                artifactKey: association.artifactKey,
                artifact: artifact
            )
        case .readyNoSymbols:
            outcome = .readyNoSymbols
            expectedContribution = CodeMapSelectionGraphContribution(
                artifactKey: association.artifactKey,
                definitions: [],
                references: []
            )
        case .oversize:
            outcome = .terminalOversize
            expectedContribution = nil
        case .decodeFailed:
            outcome = .terminalDecodeFailure
            expectedContribution = nil
        case .parseFailed:
            outcome = .terminalParseFailure
            expectedContribution = nil
        }
        guard contribution == expectedContribution else {
            throw CodeMapRootManifestModelError.invalidContribution
        }
        return try Self(
            namespace: namespace,
            repositoryRelativePath: repositoryRelativePath,
            locatorIdentity: association.identity,
            artifactKey: association.artifactKey,
            gitMode: gitMode,
            outcome: outcome,
            contributionEnvelope: contribution.map(CodeMapRootManifestContributionEnvelope.init),
            legacyContributionIdentity: nil,
            authority: authority,
            bindingGeneration: bindingGeneration,
            construction: .verifiedAssociation
        )
    }

    private init(
        namespace: CodeMapRootManifestNamespace,
        repositoryRelativePath: String,
        locatorIdentity: GitBlobCodeMapLocatorIdentity,
        artifactKey: CodeMapArtifactKey,
        gitMode: CodeMapRootManifestGitMode,
        outcome: CodeMapRootManifestOutcome,
        contributionEnvelope: CodeMapRootManifestContributionEnvelope?,
        legacyContributionIdentity: CodeMapRootManifestContributionIdentity?,
        authority: CodeMapRootManifestAuthority,
        bindingGeneration: UInt64,
        construction: Construction
    ) throws {
        guard namespace.contains(repositoryRelativePath: repositoryRelativePath),
              bindingGeneration > 0
        else {
            throw CodeMapRootManifestModelError.invalidRelativePath
        }
        guard locatorIdentity.repositoryNamespace == namespace.repositoryNamespace,
              locatorIdentity.objectFormat == namespace.objectFormat,
              locatorIdentity.pipelineIdentity == namespace.pipelineIdentity,
              artifactKey.pipelineIdentity == namespace.pipelineIdentity
        else {
            throw CodeMapRootManifestModelError.artifactKeyMismatch
        }
        guard authority.repositoryBindingEpoch == namespace.repositoryBindingEpoch,
              authority.worktreeBindingEpoch == namespace.worktreeBindingEpoch
        else {
            throw CodeMapRootManifestModelError.invalidAuthority
        }
        let contributionIdentity = contributionEnvelope?.identity ?? legacyContributionIdentity
        guard contributionEnvelope == nil || legacyContributionIdentity == nil else {
            throw CodeMapRootManifestModelError.invalidContribution
        }
        switch outcome {
        case .ready, .readyNoSymbols:
            guard contributionIdentity != nil else { throw CodeMapRootManifestModelError.invalidContribution }
        case .terminalOversize, .terminalDecodeFailure, .terminalParseFailure:
            guard contributionIdentity == nil else { throw CodeMapRootManifestModelError.invalidContribution }
        }
        storage = Storage(
            repositoryRelativePath: repositoryRelativePath,
            locatorIdentity: locatorIdentity,
            artifactKey: artifactKey,
            gitMode: gitMode,
            outcome: outcome,
            contributionEnvelope: contributionEnvelope,
            legacyContributionIdentity: legacyContributionIdentity,
            bindingGeneration: bindingGeneration,
            sourceAuthorityGeneration: authority.authorityGeneration,
            sourceAuthorityDigest: authority.digest,
            construction: construction
        )
    }

    package func restampedVerifiedAuthority(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority
    ) throws -> Self {
        guard isVerifiedForPublication else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        return try Self(
            namespace: namespace,
            repositoryRelativePath: repositoryRelativePath,
            locatorIdentity: locatorIdentity,
            artifactKey: artifactKey,
            gitMode: gitMode,
            outcome: outcome,
            contributionEnvelope: contributionEnvelope,
            legacyContributionIdentity: legacyContributionIdentity,
            authority: authority,
            bindingGeneration: bindingGeneration,
            construction: .verifiedAssociation
        )
    }

    fileprivate static func decodeCanonical(
        from reader: inout CodeMapRootManifestReader,
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        expectedPipelineBytes: Data,
        codecVersion: UInt32
    ) throws -> Self {
        let path = try reader.readString(maximumByteCount: 4 * 1024)
        let locatorBytes = try reader.readLengthPrefixedData(maximumByteCount: 32 * 1024)
        let keyBytes = try reader.readLengthPrefixedData(maximumByteCount: 32 * 1024)
        let locator: GitBlobCodeMapLocatorIdentity
        let key: CodeMapArtifactKey
        do {
            locator = try GitBlobCodeMapLocatorIdentity(
                canonicalBytes: locatorBytes,
                expectedPipelineIdentity: namespace.pipelineIdentity,
                expectedPipelineBytes: expectedPipelineBytes
            )
            key = try CodeMapArtifactKey(
                canonicalBytes: keyBytes,
                expectedPipelineIdentity: namespace.pipelineIdentity,
                expectedPipelineBytes: expectedPipelineBytes
            )
        } catch {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        guard let mode = try CodeMapRootManifestGitMode(rawValue: reader.readUInt8()),
              let outcome = try CodeMapRootManifestOutcome(rawValue: reader.readUInt8())
        else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        let contributionIdentity: CodeMapRootManifestContributionIdentity?
        switch try reader.readUInt8() {
        case 0:
            contributionIdentity = nil
        case 1:
            contributionIdentity = try CodeMapRootManifestContributionIdentity(
                schemaVersion: reader.readUInt32(),
                policyVersion: reader.readUInt32(),
                digest: CodeMapSHA256Digest(
                    bytes: reader.readData(count: CodeMapSHA256Digest.byteCount)
                )
            )
        default:
            throw CodeMapRootManifestModelError.invalidContribution
        }
        let contributionEnvelope: CodeMapRootManifestContributionEnvelope?
        if codecVersion >= 2, let contributionIdentity {
            let definitionCount = try Int(reader.readUInt32())
            guard definitionCount <= CodeMapRootManifestContributionEnvelope.maximumNameCount else {
                throw CodeMapRootManifestModelError.invalidContribution
            }
            var definitions: [String] = []
            definitions.reserveCapacity(definitionCount)
            for _ in 0 ..< definitionCount {
                try definitions.append(reader.readString(
                    maximumByteCount: CodeMapRootManifestContributionEnvelope.maximumNameByteCount
                ))
            }
            let referenceCount = try Int(reader.readUInt32())
            guard referenceCount <= CodeMapRootManifestContributionEnvelope.maximumNameCount else {
                throw CodeMapRootManifestModelError.invalidContribution
            }
            var references: [String] = []
            references.reserveCapacity(referenceCount)
            for _ in 0 ..< referenceCount {
                try references.append(reader.readString(
                    maximumByteCount: CodeMapRootManifestContributionEnvelope.maximumNameByteCount
                ))
            }
            contributionEnvelope = try CodeMapRootManifestContributionEnvelope(
                identity: contributionIdentity,
                artifactKey: key,
                artifactKeyCanonicalBytes: keyBytes,
                definitions: definitions,
                references: references
            )
        } else {
            contributionEnvelope = nil
        }
        let bindingGeneration = try reader.readUInt64()
        let sourceAuthorityGeneration = try reader.readUInt64()
        let sourceAuthorityDigestMatches = try reader.consumeMatchingBytes(authority.digest.bytes)
        let record = try Self(
            namespace: namespace,
            repositoryRelativePath: path,
            locatorIdentity: locator,
            artifactKey: key,
            gitMode: mode,
            outcome: outcome,
            contributionEnvelope: contributionEnvelope,
            legacyContributionIdentity: contributionEnvelope == nil ? contributionIdentity : nil,
            authority: authority,
            bindingGeneration: bindingGeneration,
            construction: .decodedCanonical
        )
        guard record.sourceAuthorityGeneration == sourceAuthorityGeneration,
              sourceAuthorityDigestMatches
        else {
            throw CodeMapRootManifestModelError.invalidAuthority
        }
        return record
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.storage === rhs.storage { return true }
        return lhs.storage.repositoryRelativePath == rhs.storage.repositoryRelativePath &&
            lhs.storage.locatorIdentity == rhs.storage.locatorIdentity &&
            lhs.storage.artifactKey == rhs.storage.artifactKey &&
            lhs.storage.gitMode == rhs.storage.gitMode &&
            lhs.storage.outcome == rhs.storage.outcome &&
            lhs.storage.contributionEnvelope == rhs.storage.contributionEnvelope &&
            lhs.storage.legacyContributionIdentity == rhs.storage.legacyContributionIdentity &&
            lhs.storage.bindingGeneration == rhs.storage.bindingGeneration &&
            lhs.storage.sourceAuthorityGeneration == rhs.storage.sourceAuthorityGeneration &&
            lhs.storage.sourceAuthorityDigest == rhs.storage.sourceAuthorityDigest
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(storage.repositoryRelativePath)
        hasher.combine(storage.locatorIdentity)
        hasher.combine(storage.artifactKey)
        hasher.combine(storage.gitMode)
        hasher.combine(storage.outcome)
        hasher.combine(storage.contributionEnvelope)
        hasher.combine(storage.legacyContributionIdentity)
        hasher.combine(storage.bindingGeneration)
        hasher.combine(storage.sourceAuthorityGeneration)
        hasher.combine(storage.sourceAuthorityDigest)
    }
}

package struct CodeMapRootManifestSnapshot: Hashable {
    package let namespace: CodeMapRootManifestNamespace
    package let authority: CodeMapRootManifestAuthority
    package let manifestGeneration: UInt64
    package let lastAccessEpochSeconds: UInt64
    package let records: [CodeMapRootManifestRecord]

    package init(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        manifestGeneration: UInt64,
        lastAccessEpochSeconds: UInt64,
        records: [CodeMapRootManifestRecord]
    ) throws {
        guard namespace.isCurrent,
              manifestGeneration > 0,
              authority.repositoryBindingEpoch == namespace.repositoryBindingEpoch,
              authority.worktreeBindingEpoch == namespace.worktreeBindingEpoch
        else {
            throw CodeMapRootManifestModelError.invalidAuthority
        }
        if records.count > 1 {
            // Byte order proves uniqueness for ASCII paths. The first non-ASCII path can
            // compare equal to an earlier ASCII path (e.g. Kelvin sign and K), so index
            // that prefix once and keep mutating the same set for the rest of the scan.
            var seenPaths = Set<String>()
            for (index, record) in records.enumerated() {
                let path = record.repositoryRelativePath
                guard index == 0 || records[index - 1].repositoryRelativePath.utf8.lexicographicallyPrecedes(path.utf8)
                else {
                    throw CodeMapRootManifestModelError.invalidOrdering
                }
                if seenPaths.isEmpty {
                    if path.utf8.allSatisfy({ $0 < 0x80 }) { continue }
                    seenPaths.reserveCapacity(records.count)
                    for prior in records[..<index] {
                        seenPaths.insert(prior.repositoryRelativePath)
                    }
                }
                guard seenPaths.insert(path).inserted else {
                    throw CodeMapRootManifestModelError.invalidOrdering
                }
            }
        }
        guard records.allSatisfy({
            $0.sourceAuthorityGeneration == authority.authorityGeneration &&
                $0.sourceAuthorityDigest == authority.digest
        }) else {
            throw CodeMapRootManifestModelError.invalidAuthority
        }
        guard records.allSatisfy({
            namespace.contains(repositoryRelativePath: $0.repositoryRelativePath) &&
                $0.locatorIdentity.repositoryNamespace == namespace.repositoryNamespace &&
                $0.locatorIdentity.objectFormat == namespace.objectFormat &&
                $0.locatorIdentity.pipelineIdentity == namespace.pipelineIdentity &&
                $0.artifactKey.pipelineIdentity == namespace.pipelineIdentity
        }) else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        self.namespace = namespace
        self.authority = authority
        self.manifestGeneration = manifestGeneration
        self.lastAccessEpochSeconds = lastAccessEpochSeconds
        self.records = records
    }
}

package enum CodeMapRootManifestCodec {
    package static let magic = Data("RPCMRMF1".utf8)
    package static let version: UInt32 = 2
    private static let legacyVersion: UInt32 = 1
    package static let maximumRecordCount = 100_000
    package static let maximumEncodedByteCount = 32 * 1024 * 1024

    private static let checksumByteCount = 32
    private static let minimumEncodedRecordByteCount = 64

    package static func encode(snapshot: CodeMapRootManifestSnapshot) throws -> Data {
        guard snapshot.records.count <= maximumRecordCount else {
            throw CodeMapRootManifestModelError.inputTooLarge
        }
        var writer = CodeMapRootManifestWriter()
        writer.append(magic)
        writer.append(version)
        writer.appendLengthPrefixed(snapshot.namespace.canonicalBytes)
        writer.appendLengthPrefixed(snapshot.authority.canonicalBytes)
        writer.append(snapshot.manifestGeneration)
        writer.append(snapshot.lastAccessEpochSeconds)
        writer.append(UInt32(snapshot.records.count))
        for record in snapshot.records {
            writer.appendString(record.repositoryRelativePath)
            writer.appendLengthPrefixed(record.locatorIdentity.canonicalBytes)
            writer.appendLengthPrefixed(record.artifactKey.canonicalBytes)
            writer.append(record.gitMode.rawValue)
            writer.append(record.outcome.rawValue)
            if let contribution = record.contribution {
                writer.append(UInt8(1))
                writer.append(contribution.schemaVersion)
                writer.append(contribution.policyVersion)
                writer.append(contribution.digest.bytes)
                guard let envelope = record.contributionEnvelope else {
                    throw CodeMapRootManifestModelError.invalidContribution
                }
                writer.append(UInt32(envelope.sortedUniqueDefinitions.count))
                for name in envelope.sortedUniqueDefinitions {
                    writer.appendString(name)
                }
                writer.append(UInt32(envelope.sortedUniqueReferences.count))
                for name in envelope.sortedUniqueReferences {
                    writer.appendString(name)
                }
            } else {
                writer.append(UInt8(0))
            }
            writer.append(record.bindingGeneration)
            writer.append(record.sourceAuthorityGeneration)
            writer.append(record.sourceAuthorityDigest.bytes)
        }
        var data = writer.data
        data.append(Data(SHA256.hash(data: data)))
        guard data.count <= maximumEncodedByteCount else {
            throw CodeMapRootManifestModelError.inputTooLarge
        }
        return data
    }

    package static func decode(
        _ data: Data,
        expectedNamespace: CodeMapRootManifestNamespace,
        filenameDigest: String
    ) throws -> CodeMapRootManifestSnapshot {
        let snapshot = try decodeStored(data, filenameDigest: filenameDigest)
        guard snapshot.namespace == expectedNamespace else {
            throw CodeMapRootManifestDecodeFailure.expectedNamespaceMismatch
        }
        return snapshot
    }

    package static func decodeStored(
        _ data: Data,
        filenameDigest: String,
        prevalidatedChecksum: Bool = false
    ) throws -> CodeMapRootManifestSnapshot {
        guard data.count <= maximumEncodedByteCount,
              data.count >= magic.count + 4 + checksumByteCount,
              filenameDigest.utf8.count == 64
        else {
            throw CodeMapRootManifestDecodeFailure.invalidEnvelope
        }
        let payloadEnd = data.count - checksumByteCount
        if !prevalidatedChecksum {
            _ = try validatedContentChecksum(data)
        }
        var reader = CodeMapRootManifestReader(data: data.prefix(payloadEnd))
        let storedMagic: Data
        do {
            storedMagic = try reader.readData(count: magic.count)
        } catch {
            throw CodeMapRootManifestDecodeFailure.invalidEnvelope
        }
        guard storedMagic == magic else {
            throw CodeMapRootManifestDecodeFailure.invalidMagic
        }
        let codecVersion: UInt32
        do {
            codecVersion = try reader.readUInt32()
        } catch {
            throw CodeMapRootManifestDecodeFailure.invalidEnvelope
        }
        guard codecVersion == version || codecVersion == legacyVersion else {
            throw CodeMapRootManifestDecodeFailure.unsupportedCodecVersion
        }
        let namespaceBytes: Data
        let authorityBytes: Data
        let manifestGeneration: UInt64
        let lastAccessEpochSeconds: UInt64
        let recordCount: UInt32
        do {
            namespaceBytes = try reader.readLengthPrefixedData(
                maximumByteCount: CodeMapRootManifestNamespace.maximumCanonicalByteCount
            )
            authorityBytes = try reader.readLengthPrefixedData(maximumByteCount: 16 * 1024)
            manifestGeneration = try reader.readUInt64()
            lastAccessEpochSeconds = try reader.readUInt64()
            recordCount = try reader.readUInt32()
        } catch {
            throw CodeMapRootManifestDecodeFailure.invalidEnvelope
        }
        guard recordCount <= UInt32(maximumRecordCount),
              Int(recordCount) <= reader.remainingByteCount / minimumEncodedRecordByteCount
        else {
            throw CodeMapRootManifestDecodeFailure.recordValidation
        }
        let namespace: CodeMapRootManifestNamespace
        do {
            namespace = try CodeMapRootManifestNamespace(canonicalBytes: namespaceBytes)
        } catch {
            throw CodeMapRootManifestDecodeFailure.namespaceValidation
        }
        let authority: CodeMapRootManifestAuthority
        do {
            authority = try CodeMapRootManifestAuthority(canonicalBytes: authorityBytes)
        } catch {
            throw CodeMapRootManifestDecodeFailure.authorityValidation
        }
        guard namespace.storageDigestHex == filenameDigest else {
            throw CodeMapRootManifestDecodeFailure.namespaceDigestMismatch
        }
        let expectedPipelineBytes = namespace.pipelineIdentity.canonicalBytes
        var records: [CodeMapRootManifestRecord] = []
        records.reserveCapacity(Int(recordCount))
        do {
            for _ in 0 ..< recordCount {
                try records.append(
                    CodeMapRootManifestRecord.decodeCanonical(
                        from: &reader,
                        namespace: namespace,
                        authority: authority,
                        expectedPipelineBytes: expectedPipelineBytes,
                        codecVersion: codecVersion
                    )
                )
            }
        } catch let failure as CodeMapRootManifestDecodeFailure {
            throw failure
        } catch CodeMapRootManifestModelError.invalidContribution {
            throw CodeMapRootManifestDecodeFailure.contributionValidation
        } catch CodeMapRootManifestModelError.invalidAuthority {
            throw CodeMapRootManifestDecodeFailure.authorityValidation
        } catch CodeMapRootManifestModelError.staleAuthority {
            throw CodeMapRootManifestDecodeFailure.authorityValidation
        } catch {
            throw CodeMapRootManifestDecodeFailure.recordValidation
        }
        guard reader.isAtEnd else { throw CodeMapRootManifestDecodeFailure.trailingPayload }
        let snapshot: CodeMapRootManifestSnapshot
        do {
            snapshot = try CodeMapRootManifestSnapshot(
                namespace: namespace,
                authority: authority,
                manifestGeneration: manifestGeneration,
                lastAccessEpochSeconds: lastAccessEpochSeconds,
                records: records
            )
        } catch CodeMapRootManifestModelError.invalidOrdering {
            throw CodeMapRootManifestDecodeFailure.orderingValidation
        } catch CodeMapRootManifestModelError.invalidContribution {
            throw CodeMapRootManifestDecodeFailure.contributionValidation
        } catch CodeMapRootManifestModelError.invalidAuthority {
            throw CodeMapRootManifestDecodeFailure.authorityValidation
        } catch CodeMapRootManifestModelError.staleAuthority {
            throw CodeMapRootManifestDecodeFailure.authorityValidation
        } catch {
            throw CodeMapRootManifestDecodeFailure.recordValidation
        }
        return snapshot
    }

    package static func validatedContentChecksum(_ data: Data) throws -> Data {
        guard data.count >= checksumByteCount,
              data.count <= maximumEncodedByteCount
        else {
            throw CodeMapRootManifestDecodeFailure.invalidEnvelope
        }
        let payloadEnd = data.count - checksumByteCount
        let checksum = Data(data.suffix(checksumByteCount))
        guard Data(SHA256.hash(data: data.prefix(payloadEnd))) == checksum else {
            throw CodeMapRootManifestDecodeFailure.checksumMismatch
        }
        return checksum
    }
}

private extension GitObjectFormat {
    var manifestTag: UInt8 {
        switch self {
        case .sha1: 1
        case .sha256: 2
        }
    }
}

private struct CodeMapRootManifestWriter {
    private(set) var data: Data

    init(capacity: Int = 0) {
        var data = Data()
        if capacity > 0 {
            data.reserveCapacity(capacity)
        }
        self.data = data
    }

    mutating func append(_ value: UInt8) {
        data.append(value)
    }

    mutating func append(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    mutating func append(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    mutating func append(_ value: Data) {
        data.append(value)
    }

    mutating func appendLengthPrefixed(_ value: Data) {
        precondition(value.count <= Int(UInt32.max))
        append(UInt32(value.count))
        append(value)
    }

    mutating func appendString(_ value: String) {
        let utf8 = value.utf8
        precondition(utf8.count <= Int(UInt32.max))
        append(UInt32(utf8.count))
        data.append(contentsOf: utf8)
    }
}

private struct CodeMapRootManifestReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(data: Data) {
        bytes = [UInt8](data)
    }

    var isAtEnd: Bool {
        offset == bytes.count
    }

    var remainingByteCount: Int {
        bytes.count - offset
    }

    mutating func readUInt8() throws -> UInt8 {
        guard offset < bytes.count else { throw CodeMapRootManifestModelError.corruptRecord }
        let value = bytes[offset]
        offset += 1
        return value
    }

    mutating func readUInt32() throws -> UInt32 {
        guard bytes.count - offset >= 4 else { throw CodeMapRootManifestModelError.corruptRecord }
        let idx = offset
        let value = (UInt32(bytes[idx]) << 24)
            | (UInt32(bytes[idx + 1]) << 16)
            | (UInt32(bytes[idx + 2]) << 8)
            | UInt32(bytes[idx + 3])
        offset = idx + 4
        return value
    }

    mutating func readUInt64() throws -> UInt64 {
        guard bytes.count - offset >= 8 else { throw CodeMapRootManifestModelError.corruptRecord }
        let idx = offset
        let high = (UInt64(bytes[idx]) << 56)
            | (UInt64(bytes[idx + 1]) << 48)
            | (UInt64(bytes[idx + 2]) << 40)
            | (UInt64(bytes[idx + 3]) << 32)
        let low = (UInt64(bytes[idx + 4]) << 24)
            | (UInt64(bytes[idx + 5]) << 16)
            | (UInt64(bytes[idx + 6]) << 8)
            | UInt64(bytes[idx + 7])
        offset = idx + 8
        return high | low
    }

    mutating func readData(count: Int) throws -> Data {
        guard count >= 0, count <= bytes.count - offset else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        let start = offset
        offset = start + count
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base.advanced(by: start), count: count)
        }
    }

    mutating func consumeMatchingBytes(_ expected: Data) throws -> Bool {
        let count = expected.count
        guard count <= bytes.count - offset else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        let start = offset
        offset = start + count
        return expected.withUnsafeBytes { expectedRaw in
            let expectedBytes = expectedRaw.bindMemory(to: UInt8.self)
            for idx in 0 ..< count where bytes[start + idx] != expectedBytes[idx] {
                return false
            }
            return true
        }
    }

    mutating func readLengthPrefixedData(maximumByteCount: Int) throws -> Data {
        let count = try readUInt32()
        guard count <= UInt32(maximumByteCount) else {
            throw CodeMapRootManifestModelError.inputTooLarge
        }
        return try readData(count: Int(count))
    }

    mutating func readString(maximumByteCount: Int, allowEmpty: Bool = false) throws -> String {
        let rawCount = try readUInt32()
        guard rawCount <= UInt32(maximumByteCount) else {
            throw CodeMapRootManifestModelError.inputTooLarge
        }
        let count = Int(rawCount)
        guard count <= bytes.count - offset else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        let start = offset
        offset = start + count
        if count == 0 {
            guard allowEmpty else { throw CodeMapRootManifestModelError.corruptRecord }
            return ""
        }
        let end = start + count
        var isASCII = true
        for idx in start ..< end where bytes[idx] >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            return bytes.withUnsafeBufferPointer { buffer in
                String(
                    decoding: UnsafeBufferPointer(
                        start: buffer.baseAddress?.advanced(by: start),
                        count: count
                    ),
                    as: UTF8.self
                )
            }
        }
        guard let value = String(bytes: bytes[start ..< end], encoding: .utf8) else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        return value
    }

    mutating func readObjectFormat() throws -> GitObjectFormat {
        switch try readUInt8() {
        case 1: .sha1
        case 2: .sha256
        default: throw CodeMapRootManifestModelError.corruptRecord
        }
    }
}

private extension String {
    var canonicalHexData: Data {
        var data = Data()
        data.reserveCapacity(utf8.count / 2)
        let bytes = Array(utf8)
        for index in stride(from: 0, to: bytes.count, by: 2) {
            data.append((Self.hexNibble(bytes[index]) << 4) | Self.hexNibble(bytes[index + 1]))
        }
        return data
    }

    static func hexNibble(_ byte: UInt8) -> UInt8 {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        default: byte - UInt8(ascii: "a") + 10
        }
    }
}
