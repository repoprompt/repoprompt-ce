import CryptoKit
import Foundation
import RepoPromptCodeMapCore

package struct CodeMapSelectionGraphContribution: Hashable {
    package static let currentSchemaVersion: UInt32 = 1
    package static let currentPolicyVersion: UInt32 = 1

    private static let digestDomain = "codemap-selection-graph-contribution-v1"

    package let schemaVersion: UInt32
    package let policyVersion: UInt32
    package let artifactKey: CodeMapArtifactKey
    package let sortedUniqueDefinitions: [String]
    package let sortedUniqueReferences: [String]
    package let contributionDigest: CodeMapSHA256Digest

    package init(artifactKey: CodeMapArtifactKey, artifact: CodeMapSyntaxArtifact) {
        self.init(
            artifactKey: artifactKey,
            definitions: artifact.definedTypeNames,
            references: artifact.referencedTypes
        )
    }

    package init(
        artifactKey: CodeMapArtifactKey,
        artifactKeyCanonicalBytes: Data? = nil,
        definitions: some Sequence<String>,
        references: some Sequence<String>
    ) {
        let definitions = Self.canonicalNames(definitions)
        let references = Self.canonicalNames(references)

        schemaVersion = Self.currentSchemaVersion
        policyVersion = Self.currentPolicyVersion
        self.artifactKey = artifactKey
        sortedUniqueDefinitions = definitions
        sortedUniqueReferences = references
        contributionDigest = Self.digest(
            artifactKeyCanonicalBytes: artifactKeyCanonicalBytes ?? artifactKey.canonicalBytes,
            definitions: definitions,
            references: references
        )
    }

    /// Verifies in O(N) with zero `Set`/sorting allocations that `names` is already NFC-normalized,
    /// deduplicated, and strictly ordered by UTF-8 bytes — equivalent to
    /// `names.elementsEqual(canonicalNames(names), by: { $0.utf8.elementsEqual($1.utf8) })`.
    package static func isCanonicalSortedUnique(_ names: [String]) -> Bool {
        var previous: String?
        for name in names {
            if !name.utf8.allSatisfy({ $0 < 0x80 }),
               !name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
            {
                return false
            }
            if let previous, !previous.utf8.lexicographicallyPrecedes(name.utf8) {
                return false
            }
            previous = name
        }
        return true
    }

    /// Computes the canonical contribution digest and compares directly against `expectedDigest`
    /// without allocating a temporary `Data` wrapper.
    package static func matchesDigest(
        _ expectedDigest: CodeMapSHA256Digest,
        artifactKeyCanonicalBytes: Data,
        definitions: [String],
        references: [String]
    ) -> Bool {
        var hasher = CodeMapSelectionGraphContributionCanonicalHasher()
        hasher.appendString(digestDomain)
        hasher.append(currentSchemaVersion)
        hasher.append(currentPolicyVersion)
        hasher.appendData(artifactKeyCanonicalBytes)
        hasher.appendStrings(definitions)
        hasher.appendStrings(references)
        let computed = hasher.finalizeDigest()
        return computed.withUnsafeBytes { lhs in
            expectedDigest.bytes.withUnsafeBytes { rhs in
                lhs.count == rhs.count && lhs.elementsEqual(rhs)
            }
        }
    }

    /// Graph names preserve case, normalize to NFC, deduplicate after normalization, and
    /// sort by the normalized UTF-8 bytes. This policy is independent of locale and input order.
    private static func canonicalNames(_ names: some Sequence<String>) -> [String] {
        var unique = Set<String>()
        let hint = names.underestimatedCount
        if hint > 0 {
            unique.reserveCapacity(hint)
        }
        for name in names {
            // Pure-ASCII strings are already in NFC; avoid CFString bridging on the common path.
            let normalized = name.utf8.allSatisfy { $0 < 0x80 }
                ? name
                : name.precomposedStringWithCanonicalMapping
            unique.insert(normalized)
        }
        return unique.sorted { lhs, rhs in
            lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }

    private static func digest(
        artifactKeyCanonicalBytes: Data,
        definitions: [String],
        references: [String]
    ) -> CodeMapSHA256Digest {
        var hasher = CodeMapSelectionGraphContributionCanonicalHasher()
        hasher.appendString(digestDomain)
        hasher.append(currentSchemaVersion)
        hasher.append(currentPolicyVersion)
        hasher.appendData(artifactKeyCanonicalBytes)
        hasher.appendStrings(definitions)
        hasher.appendStrings(references)
        return try! CodeMapSHA256Digest(bytes: hasher.finalize())
    }
}

private struct CodeMapSelectionGraphContributionCanonicalHasher {
    private var hasher = SHA256()

    mutating func appendStrings(_ values: [String]) {
        precondition(values.count <= Int(UInt32.max))
        append(UInt32(values.count))
        for value in values {
            appendString(value)
        }
    }

    mutating func appendString(_ value: String) {
        var copy = value
        copy.withUTF8 { buffer in
            precondition(buffer.count <= Int(UInt32.max))
            append(UInt32(buffer.count))
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
        }
    }

    mutating func appendData(_ value: Data) {
        precondition(value.count <= Int(UInt32.max))
        append(UInt32(value.count))
        hasher.update(data: value)
    }

    mutating func append(_ value: UInt32) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { buffer in
            hasher.update(bufferPointer: buffer)
        }
    }

    func finalizeDigest() -> SHA256.Digest {
        hasher.finalize()
    }

    func finalize() -> Data {
        Data(hasher.finalize())
    }
}
