import CryptoKit
import Foundation
import os
import RepoPromptWorkspaceCore

package enum DomainWorkspaceStoragePath {
    package static func rawDirectoryName(name: String, id: UUID) -> String {
        "Workspace-\(name)-\(id.uuidString)"
    }

    package static func directoryName(name: String, id: UUID) -> String {
        let safeName = name
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return rawDirectoryName(name: safeName, id: id)
    }
}

package struct DomainContextIdentity: Codable, Hashable {
    package let workspaceID: UUID
    package let contextID: UUID

    package init(workspaceID: UUID, contextID: UUID) {
        self.workspaceID = workspaceID
        self.contextID = contextID
    }
}

package struct DomainRevisionState: Codable, Equatable {
    package let workingRevision: UInt64
    package let savedRevision: UInt64
    package let dirtyRevision: UInt64?

    package init(workingRevision: UInt64, savedRevision: UInt64, dirtyRevision: UInt64?) {
        self.workingRevision = workingRevision
        self.savedRevision = savedRevision
        self.dirtyRevision = dirtyRevision
    }

    package static let initial = DomainRevisionState(
        workingRevision: 0,
        savedRevision: 0,
        dirtyRevision: nil
    )
}

package enum DomainAuthorityHealth: Codable, Equatable {
    case writable
    case externalConflict(reason: String)
    case degradedReadOnly(reason: String)
    case removed

    package var acceptsMutations: Bool {
        if case .writable = self { return true }
        return false
    }

    package var reason: String? {
        switch self {
        case .writable:
            nil
        case let .externalConflict(reason), let .degradedReadOnly(reason):
            reason
        case .removed:
            "workspace_removed"
        }
    }
}

// swiftformat:disable:next redundantSendable
package enum DomainWorkspaceTabLocation: String, Codable, Equatable, Hashable, Sendable {
    case composed
    case stashed
}

// swiftformat:disable:next redundantSendable
package struct DomainProtectedAgentIdentity: Codable, Equatable, Hashable, Sendable {
    package let tabID: UUID
    package let location: DomainWorkspaceTabLocation
    package let activeAgentSessionID: UUID?
    package let isPinned: Bool

    package init(
        tabID: UUID,
        location: DomainWorkspaceTabLocation,
        activeAgentSessionID: UUID?,
        isPinned: Bool
    ) {
        self.tabID = tabID
        self.location = location
        self.activeAgentSessionID = activeAgentSessionID
        self.isPinned = isPinned
    }

    package var requiresProtection: Bool {
        activeAgentSessionID != nil || isPinned
    }
}

final class LazyWorkspaceContextsIndex: @unchecked Sendable {
    private enum State {
        case unparsed(Data)
        case parsed([UUID: (bytes: Data, digest: String)])
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(workspaceBytes: Data) {
        lock = OSAllocatedUnfairLock(initialState: .unparsed(workspaceBytes))
    }

    func payload(for contextID: UUID) -> (bytes: Data, digest: String) {
        let current = lock.withLock { $0 }
        switch current {
        case let .parsed(table):
            return table[contextID] ?? (Data(), DomainContentDigest.sha256(Data()))
        case let .unparsed(workspaceBytes):
            let extracted = DomainWorkspaceDocumentDecoder.extractAllContextPayloads(from: workspaceBytes)
            let table = lock.withLock { state -> [UUID: (bytes: Data, digest: String)] in
                if case let .parsed(existing) = state {
                    return existing
                }
                state = .parsed(extracted)
                return extracted
            }
            return table[contextID] ?? (Data(), DomainContentDigest.sha256(Data()))
        }
    }
}

private final class LazyExecutionDigestBox: @unchecked Sendable {
    private enum State {
        case computed(String)
        case deferred(documentBytes: Data, fallbackDigest: String)
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(computed digest: String) {
        lock = OSAllocatedUnfairLock(initialState: .computed(digest))
    }

    init(documentBytes: Data, fallbackDigest: String) {
        lock = OSAllocatedUnfairLock(initialState: .deferred(documentBytes: documentBytes, fallbackDigest: fallbackDigest))
    }

    func resolve() -> String {
        let current = lock.withLock { $0 }
        switch current {
        case let .computed(digest):
            return digest
        case let .deferred(documentBytes, fallbackDigest):
            let computed = DomainWorkspaceDocumentDecoder.executionContentDigest(
                from: documentBytes,
                fallbackDigest: fallbackDigest
            )
            return lock.withLock { state in
                if case let .computed(existing) = state {
                    return existing
                }
                state = .computed(computed)
                return computed
            }
        }
    }

    func isEqual(to other: LazyExecutionDigestBox) -> Bool {
        if self === other { return true }
        let lhsState = lock.withLock { $0 }
        let rhsState = other.lock.withLock { $0 }
        switch (lhsState, rhsState) {
        case let (.deferred(lhsBytes, lhsFallback), .deferred(rhsBytes, rhsFallback))
            where lhsFallback == rhsFallback && lhsBytes == rhsBytes:
            return true
        case let (.computed(lhsDigest), .computed(rhsDigest)):
            return lhsDigest == rhsDigest
        default:
            return resolve() == other.resolve()
        }
    }
}

package struct DomainContextMetadata: Codable, Equatable, Sendable {
    private enum ContextPayload: Sendable {
        case materialized(bytes: Data, digest: String)
        case deferred(index: LazyWorkspaceContextsIndex, contextID: UUID)

        func resolve() -> (bytes: Data, digest: String) {
            switch self {
            case let .materialized(bytes, digest):
                (bytes, digest)
            case let .deferred(index, contextID):
                index.payload(for: contextID)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case identity
        case name
        case activeAgentSessionID
        case activeChatSessionID
        case documentBytes
        case contentDigest
    }

    package let identity: DomainContextIdentity
    package let name: String
    package let activeAgentSessionID: UUID?
    package let activeChatSessionID: UUID?
    private let payload: ContextPayload

    package var documentBytes: Data {
        payload.resolve().bytes
    }

    package var contentDigest: String {
        payload.resolve().digest
    }

    package init(
        identity: DomainContextIdentity,
        name: String,
        activeAgentSessionID: UUID?,
        activeChatSessionID: UUID?,
        documentBytes: Data,
        contentDigest: String
    ) {
        self.identity = identity
        self.name = name
        self.activeAgentSessionID = activeAgentSessionID
        self.activeChatSessionID = activeChatSessionID
        payload = .materialized(bytes: documentBytes, digest: contentDigest)
    }

    init(
        identity: DomainContextIdentity,
        name: String,
        activeAgentSessionID: UUID?,
        activeChatSessionID: UUID?,
        deferredIndex: LazyWorkspaceContextsIndex
    ) {
        self.identity = identity
        self.name = name
        self.activeAgentSessionID = activeAgentSessionID
        self.activeChatSessionID = activeChatSessionID
        payload = .deferred(index: deferredIndex, contextID: identity.contextID)
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identity = try container.decode(DomainContextIdentity.self, forKey: .identity)
        name = try container.decode(String.self, forKey: .name)
        activeAgentSessionID = try container.decodeIfPresent(UUID.self, forKey: .activeAgentSessionID)
        activeChatSessionID = try container.decodeIfPresent(UUID.self, forKey: .activeChatSessionID)
        let bytes = try container.decode(Data.self, forKey: .documentBytes)
        let digest = try container.decode(String.self, forKey: .contentDigest)
        payload = .materialized(bytes: bytes, digest: digest)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(identity, forKey: .identity)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(activeAgentSessionID, forKey: .activeAgentSessionID)
        try container.encodeIfPresent(activeChatSessionID, forKey: .activeChatSessionID)
        let resolved = payload.resolve()
        try container.encode(resolved.bytes, forKey: .documentBytes)
        try container.encode(resolved.digest, forKey: .contentDigest)
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.identity == rhs.identity,
              lhs.name == rhs.name,
              lhs.activeAgentSessionID == rhs.activeAgentSessionID,
              lhs.activeChatSessionID == rhs.activeChatSessionID
        else { return false }
        if case let .deferred(lhsIndex, lhsID) = lhs.payload,
           case let .deferred(rhsIndex, rhsID) = rhs.payload,
           lhsIndex === rhsIndex,
           lhsID == rhsID
        {
            return true
        }
        let lhsResolved = lhs.payload.resolve()
        let rhsResolved = rhs.payload.resolve()
        return lhsResolved.digest == rhsResolved.digest && lhsResolved.bytes == rhsResolved.bytes
    }
}

package struct DomainWorkspaceMetadata: Codable, Equatable, Sendable {
    package let workspaceID: UUID
    package let schemaVersion: Int
    package let dateModified: Date
    package let lastUsed: Date
    package let name: String
    package let repoPaths: [String]
    package let color: String?
    package let customStoragePath: URL?
    package let isSystemWorkspace: Bool
    package let isHiddenInMenus: Bool
    package let consolidatedIntoWorkspaceID: UUID?
    package let isEphemeral: Bool
    package let isSavedWorkspace: Bool?
    package let activeContextID: UUID?
    package let contexts: [DomainContextMetadata]
    package let agentIdentityClaims: [DomainProtectedAgentIdentity]

    package init(
        workspaceID: UUID,
        schemaVersion: Int,
        dateModified: Date,
        lastUsed: Date,
        name: String,
        repoPaths: [String],
        color: String? = nil,
        customStoragePath: URL?,
        isSystemWorkspace: Bool,
        isHiddenInMenus: Bool,
        consolidatedIntoWorkspaceID: UUID? = nil,
        isEphemeral: Bool,
        isSavedWorkspace: Bool? = nil,
        activeContextID: UUID?,
        contexts: [DomainContextMetadata],
        agentIdentityClaims: [DomainProtectedAgentIdentity] = []
    ) {
        self.workspaceID = workspaceID
        self.schemaVersion = schemaVersion
        self.dateModified = dateModified
        self.lastUsed = lastUsed
        self.name = name
        self.repoPaths = repoPaths
        self.color = color
        self.customStoragePath = customStoragePath
        self.isSystemWorkspace = isSystemWorkspace
        self.isHiddenInMenus = isHiddenInMenus
        self.consolidatedIntoWorkspaceID = consolidatedIntoWorkspaceID
        self.isEphemeral = isEphemeral
        self.isSavedWorkspace = isSavedWorkspace
        self.activeContextID = activeContextID
        self.contexts = contexts
        self.agentIdentityClaims = agentIdentityClaims
    }

    /// Raw configured root paths that are loadable for this workspace (`[]` for system workspaces).
    package var loadableRepoPaths: [String] {
        isSystemWorkspace ? [] : repoPaths
    }

    /// Canonical, deduplicated loadable root paths in declaration order.
    package var lifecycleKind: WorkspaceLifecycleKind {
        WorkspaceLifecycleKind.classify(
            isEphemeral: isEphemeral,
            isSavedWorkspace: isSavedWorkspace,
            repoPaths: repoPaths
        )
    }

    package var canonicalLoadableRepoPaths: [String] {
        StandardizedPath.canonicalWorkspaceRootPaths(loadableRepoPaths)
    }

    /// Canonical set of loadable root paths for equality checks across snapshots and retained roots.
    package var canonicalLoadableRepoPathSet: Set<String> {
        Set(canonicalLoadableRepoPaths)
    }
}

package struct DomainWorkspaceDocument: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case workspaceID
        case fileURL
        case documentBytes
        case contentDigest
        case executionContentDigest
        case metadata
    }

    package let workspaceID: UUID
    package let fileURL: URL
    package let documentBytes: Data
    package let contentDigest: String
    private let executionDigestBox: LazyExecutionDigestBox
    package let metadata: DomainWorkspaceMetadata

    package var executionContentDigest: String {
        executionDigestBox.resolve()
    }

    package init(workspaceID: UUID, fileURL: URL, documentBytes: Data, metadata: DomainWorkspaceMetadata) {
        self.workspaceID = workspaceID
        self.fileURL = fileURL
        self.documentBytes = documentBytes
        let rawDigest = DomainContentDigest.sha256(documentBytes)
        contentDigest = rawDigest
        executionDigestBox = LazyExecutionDigestBox(documentBytes: documentBytes, fallbackDigest: rawDigest)
        self.metadata = metadata
    }

    private init(
        workspaceID: UUID,
        fileURL: URL,
        documentBytes: Data,
        contentDigest: String,
        executionDigestBox: LazyExecutionDigestBox,
        metadata: DomainWorkspaceMetadata
    ) {
        self.workspaceID = workspaceID
        self.fileURL = fileURL
        self.documentBytes = documentBytes
        self.contentDigest = contentDigest
        self.executionDigestBox = executionDigestBox
        self.metadata = metadata
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
        fileURL = try container.decode(URL.self, forKey: .fileURL)
        documentBytes = try container.decode(Data.self, forKey: .documentBytes)
        let decodedDigest = try container.decode(String.self, forKey: .contentDigest)
        contentDigest = decodedDigest
        if let decodedExecutionDigest = try container.decodeIfPresent(String.self, forKey: .executionContentDigest) {
            executionDigestBox = LazyExecutionDigestBox(computed: decodedExecutionDigest)
        } else {
            executionDigestBox = LazyExecutionDigestBox(documentBytes: documentBytes, fallbackDigest: decodedDigest)
        }
        metadata = try container.decode(DomainWorkspaceMetadata.self, forKey: .metadata)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encode(fileURL, forKey: .fileURL)
        try container.encode(documentBytes, forKey: .documentBytes)
        try container.encode(contentDigest, forKey: .contentDigest)
        try container.encode(executionContentDigest, forKey: .executionContentDigest)
        try container.encode(metadata, forKey: .metadata)
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspaceID == rhs.workspaceID
            && lhs.fileURL == rhs.fileURL
            && lhs.contentDigest == rhs.contentDigest
            && lhs.documentBytes == rhs.documentBytes
            && lhs.metadata == rhs.metadata
            && lhs.executionDigestBox.isEqual(to: rhs.executionDigestBox)
    }

    package static func decode(
        documentBytes: Data,
        fileURL: URL,
        precomputedContentDigest: String? = nil
    ) throws -> DomainWorkspaceDocument {
        let rawDigest = precomputedContentDigest ?? DomainContentDigest.sha256(documentBytes)
        let metadata = try DomainWorkspaceDocumentDecoder.decodeMetadata(from: documentBytes)
        return DomainWorkspaceDocument(
            workspaceID: metadata.workspaceID,
            fileURL: fileURL,
            documentBytes: documentBytes,
            contentDigest: rawDigest,
            executionDigestBox: LazyExecutionDigestBox(documentBytes: documentBytes, fallbackDigest: rawDigest),
            metadata: metadata
        )
    }

    /// Patches only top-level workspace metadata keys in the JSON payload, leaving compose tabs,
    /// stashed tabs, prompts, selections, and slices untouched.
    package func patchingMetadata(_ patch: DomainWorkspaceMetadataPatch) throws -> DomainWorkspaceDocument {
        guard var object = try JSONSerialization.jsonObject(with: documentBytes) as? [String: Any] else {
            throw DomainWorkspaceDocumentError.invalidTopLevel
        }
        if case let .set(name) = patch.name {
            object["name"] = name
        }
        if case let .set(color) = patch.color {
            if let color {
                object["color"] = color
            } else {
                object.removeValue(forKey: "color")
            }
        }
        if case let .set(isHiddenInMenus) = patch.isHiddenInMenus {
            object["isHiddenInMenus"] = isHiddenInMenus
        }
        if case let .set(isSavedWorkspace) = patch.isSavedWorkspace {
            if let isSavedWorkspace {
                object["isSavedWorkspace"] = isSavedWorkspace
            } else {
                object.removeValue(forKey: "isSavedWorkspace")
            }
        }
        if case let .set(lastUsed) = patch.lastUsed {
            object["lastUsed"] = lastUsed.timeIntervalSinceReferenceDate
        }
        if case let .set(dateModified) = patch.dateModified {
            let effectiveDate = patch.preserveNewerDateModified
                ? max(metadata.dateModified, dateModified)
                : dateModified
            object["dateModified"] = effectiveDate.timeIntervalSinceReferenceDate
        }
        if case let .set(repoPaths) = patch.repoPaths {
            object["repoPaths"] = repoPaths
        }
        let patchedBytes = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        return try Self.decode(documentBytes: patchedBytes, fileURL: fileURL)
    }
}

package struct DomainContextSnapshot: Codable, Equatable {
    package let metadata: DomainContextMetadata
    package let revisions: DomainRevisionState
    package let health: DomainAuthorityHealth
}

package struct DomainWorkspaceSnapshot: Codable, Equatable {
    package let document: DomainWorkspaceDocument
    package let revisions: DomainRevisionState
    package let executionRevision: UInt64
    package let health: DomainAuthorityHealth
    package let contexts: [DomainContextSnapshot]

    /// Identity and storage facts borrowed by a workspace operation. Revisions, compose
    /// contents and display choices can advance independently of the placement.
    package func hasSamePlacement(as baseline: DomainWorkspaceSnapshot) -> Bool {
        let before = baseline.document.metadata
        let after = document.metadata
        return document.fileURL == baseline.document.fileURL
            && after.workspaceID == before.workspaceID && after.repoPaths == before.repoPaths
            && after.customStoragePath == before.customStoragePath && after.isSystemWorkspace == before.isSystemWorkspace
            && after.isEphemeral == before.isEphemeral && after.consolidatedIntoWorkspaceID == before.consolidatedIntoWorkspaceID
    }

    package init(
        document: DomainWorkspaceDocument,
        revisions: DomainRevisionState,
        executionRevision: UInt64? = nil,
        health: DomainAuthorityHealth,
        contexts: [DomainContextSnapshot]
    ) {
        self.document = document
        self.revisions = revisions
        self.executionRevision = executionRevision ?? revisions.workingRevision
        self.health = health
        self.contexts = contexts
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        document = try container.decode(DomainWorkspaceDocument.self, forKey: .document)
        revisions = try container.decode(DomainRevisionState.self, forKey: .revisions)
        executionRevision = try container.decodeIfPresent(UInt64.self, forKey: .executionRevision)
            ?? revisions.workingRevision
        health = try container.decode(DomainAuthorityHealth.self, forKey: .health)
        contexts = try container.decode([DomainContextSnapshot].self, forKey: .contexts)
    }
}

/// A target-only activation read. It never claims that the full catalog is ready.
package struct DomainWorkspaceActivationSnapshot {
    package let workspace: DomainWorkspaceSnapshot?
    package let publicationSequence: UInt64
    package let catalogRevision: UInt64
}

/// Recovery-aware canonical selection shared by folder resolution and command admission.
package enum DomainExactRootSelection: Equatable {
    case matched(DomainWorkspaceSnapshot)
    case noMatch
    case recoveryBlocked
    case changed
}

/// Exact registered-workspace routing facts, independent of session/delegation authority.
// swiftformat:disable:next redundantSendable
package enum DomainWorkspaceReadSelector: Equatable, Sendable {
    case id(UUID)
    case exactName(String)
}

// swiftformat:disable:next redundantSendable
package struct DomainWorkspaceReadLocation: Equatable, Sendable {
    package let runtimeID: UUID
    package let lifecycleGeneration: UInt64
    package let locationGeneration: UInt64
    package let workspaceID: UUID
    package let name: String
    package let directory: URL
}

// swiftformat:disable:next redundantSendable
package enum DomainWorkspaceLocationSelection: Equatable, Sendable {
    case matched(DomainWorkspaceReadLocation)
    case ambiguous
    case unavailable
    case notReady
    case notRegistered
}

package struct DomainWorkspaceCatalogSnapshot: Equatable {
    package let runtimeIdentity: DomainRuntimeIdentity
    package let isBootstrapped: Bool
    package let publicationSequence: UInt64
    package let catalogRevision: UInt64
    package let health: DomainAuthorityHealth
    package let workspaces: [DomainWorkspaceSnapshot]
    /// Known, nondeleted catalog members the authority cannot currently supply a record for.
    /// Transient: completeness is separate from aggregate `health`, which may remain writable.
    package let unavailableWorkspaceIDs: Set<UUID>

    package init(
        runtimeIdentity: DomainRuntimeIdentity,
        isBootstrapped: Bool,
        publicationSequence: UInt64,
        catalogRevision: UInt64,
        health: DomainAuthorityHealth,
        workspaces: [DomainWorkspaceSnapshot],
        unavailableWorkspaceIDs: Set<UUID> = []
    ) {
        self.runtimeIdentity = runtimeIdentity
        self.isBootstrapped = isBootstrapped
        self.publicationSequence = publicationSequence
        self.catalogRevision = catalogRevision
        self.health = health
        self.workspaces = workspaces
        self.unavailableWorkspaceIDs = unavailableWorkspaceIDs
    }
}

package enum DomainWorkspaceEventKind: String, Codable {
    case bootstrapped
    case workspaceCreated
    case workspaceDeleted
    case workingStateCommitted
    case savedDocumentCommitted
    case externalReloaded
    case externalConflict
    case degraded
    case routingChanged
    case operationDeduplicated
}

package struct DomainWorkspaceEvent: Codable, Equatable {
    package let runtimeID: UUID
    package let sequence: UInt64
    package let catalogRevision: UInt64
    package let kind: DomainWorkspaceEventKind
    package let workspaceID: UUID?
    package let contextID: UUID?
    package let operationID: UUID?
    package let origin: DomainCommandOrigin?
    package let revisions: DomainRevisionState?
    package let timestamp: Date
    package let diagnostic: String?
}

/// Lightweight workspace catalog record decoupled from tab/prompt/selection documents.
package struct DomainWorkspaceCatalogEntry: Codable, Equatable, Sendable, Identifiable {
    package let workspaceID: UUID
    package let name: String
    package let repoPaths: [String]
    package let color: String?
    package let dateModified: Date
    package let lastUsed: Date
    package let customStoragePath: URL?
    package let fileURL: URL
    package let isSystemWorkspace: Bool
    package let isHiddenInMenus: Bool
    package let consolidatedIntoWorkspaceID: UUID?
    package let isEphemeral: Bool
    package let isSavedWorkspace: Bool?
    package let activeContextID: UUID?
    package let revisions: DomainRevisionState
    package let health: DomainAuthorityHealth

    package var id: UUID { workspaceID }

    package var lifecycleKind: WorkspaceLifecycleKind {
        WorkspaceLifecycleKind.classify(
            isEphemeral: isEphemeral,
            isSavedWorkspace: isSavedWorkspace,
            repoPaths: repoPaths
        )
    }

    package var loadableRepoPaths: [String] {
        isSystemWorkspace ? [] : repoPaths
    }

    package var canonicalLoadableRepoPaths: [String] {
        StandardizedPath.canonicalWorkspaceRootPaths(loadableRepoPaths)
    }

    package init(
        workspaceID: UUID,
        name: String,
        repoPaths: [String],
        color: String?,
        dateModified: Date,
        lastUsed: Date,
        customStoragePath: URL?,
        fileURL: URL,
        isSystemWorkspace: Bool,
        isHiddenInMenus: Bool,
        consolidatedIntoWorkspaceID: UUID?,
        isEphemeral: Bool,
        isSavedWorkspace: Bool?,
        activeContextID: UUID?,
        revisions: DomainRevisionState,
        health: DomainAuthorityHealth
    ) {
        self.workspaceID = workspaceID
        self.name = name
        self.repoPaths = repoPaths
        self.color = color
        self.dateModified = dateModified
        self.lastUsed = lastUsed
        self.customStoragePath = customStoragePath
        self.fileURL = fileURL
        self.isSystemWorkspace = isSystemWorkspace
        self.isHiddenInMenus = isHiddenInMenus
        self.consolidatedIntoWorkspaceID = consolidatedIntoWorkspaceID
        self.isEphemeral = isEphemeral
        self.isSavedWorkspace = isSavedWorkspace
        self.activeContextID = activeContextID
        self.revisions = revisions
        self.health = health
    }

    package init(from snapshot: DomainWorkspaceSnapshot) {
        let metadata = snapshot.document.metadata
        self.init(
            workspaceID: metadata.workspaceID,
            name: metadata.name,
            repoPaths: metadata.repoPaths,
            color: metadata.color,
            dateModified: metadata.dateModified,
            lastUsed: metadata.lastUsed,
            customStoragePath: metadata.customStoragePath,
            fileURL: snapshot.document.fileURL,
            isSystemWorkspace: metadata.isSystemWorkspace,
            isHiddenInMenus: metadata.isHiddenInMenus,
            consolidatedIntoWorkspaceID: metadata.consolidatedIntoWorkspaceID,
            isEphemeral: metadata.isEphemeral,
            isSavedWorkspace: metadata.isSavedWorkspace,
            activeContextID: metadata.activeContextID,
            revisions: snapshot.revisions,
            health: snapshot.health
        )
    }
}

package struct DomainWorkspaceCatalogSummarySnapshot: Equatable, Sendable {
    package let runtimeIdentity: DomainRuntimeIdentity
    package let isBootstrapped: Bool
    package let publicationSequence: UInt64
    package let catalogRevision: UInt64
    package let health: DomainAuthorityHealth
    package let entries: [DomainWorkspaceCatalogEntry]
    package let unavailableWorkspaceIDs: Set<UUID>

    package init(
        runtimeIdentity: DomainRuntimeIdentity,
        isBootstrapped: Bool,
        publicationSequence: UInt64,
        catalogRevision: UInt64,
        health: DomainAuthorityHealth,
        entries: [DomainWorkspaceCatalogEntry],
        unavailableWorkspaceIDs: Set<UUID> = []
    ) {
        self.runtimeIdentity = runtimeIdentity
        self.isBootstrapped = isBootstrapped
        self.publicationSequence = publicationSequence
        self.catalogRevision = catalogRevision
        self.health = health
        self.entries = entries
        self.unavailableWorkspaceIDs = unavailableWorkspaceIDs
    }
}

package struct DomainWorkspaceCatalogSummarySubscription: Sendable {
    package let snapshot: DomainWorkspaceCatalogSummarySnapshot
    package let events: AsyncStream<DomainWorkspaceEvent>
}

package struct DomainWorkspaceSnapshotSubscription {
    package let snapshot: DomainWorkspaceCatalogSnapshot
    package let events: AsyncStream<DomainWorkspaceEvent>
}

package enum DomainWorkspaceDocumentError: Error, Equatable {
    case invalidTopLevel
    case missingWorkspaceID
    case futureSchema(Int)
    case invalidContext(UUID?)
}

package enum DomainContentDigest {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    package static func sha256(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private enum DomainWorkspaceDocumentDecoder {
    static let maximumSupportedSchemaVersion = 1

    private static let workspacePresentationOnlyKeys: Set<String> = [
        "color",
        "dateModified",
        "lastUsed",
        "activeComposeTabID"
    ]

    private static let composeTabPresentationOnlyKeys: Set<String> = [
        "name",
        "lastModified",
        "isPinned",
        "pinnedOrder",
        "sidebarGroup",
        "sidebarGroupOrder",
        "color",
        "activeChatSessionID", // Selection in the separate Chat mode.
        "expandedFolders"
    ]

    /// Hashes workspace JSON without save timestamps or presentation-only fields. Changing the
    /// active tab can update its view state and the workspace's prompt mirror. The captured
    /// tab's own prompt, file selection, and Agent session identity still contribute to the
    /// digest. Unreadable or non-object payloads fall back to `fallbackDigest`.
    static func executionContentDigest(from data: Data, fallbackDigest: String) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return fallbackDigest
        }
        return executionContentDigest(fromObject: object, fallbackDigest: fallbackDigest)
    }

    static func executionContentDigest(fromObject parsedObject: [String: Any], fallbackDigest: String) -> String {
        var object = parsedObject
        for key in workspacePresentationOnlyKeys {
            object.removeValue(forKey: key)
        }
        if let rawTabs = object["composeTabs"] as? [Any], !rawTabs.isEmpty {
            // Workspaces without compose tabs still seed the first tab from this legacy prompt.
            object.removeValue(forKey: "currentPromptText")
            var normalizedTabs: [Any] = []
            normalizedTabs.reserveCapacity(rawTabs.count)
            for rawTab in rawTabs {
                guard var tab = rawTab as? [String: Any] else {
                    return fallbackDigest
                }
                for key in composeTabPresentationOnlyKeys {
                    tab.removeValue(forKey: key)
                }
                normalizedTabs.append(tab)
            }
            object["composeTabs"] = normalizedTabs
        }
        guard let normalizedBytes = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        ) else {
            return fallbackDigest
        }
        return DomainContentDigest.sha256(normalizedBytes)
    }

    static func extractAllContextPayloads(from data: Data) -> [UUID: (bytes: Data, digest: String)] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawTabs = object["composeTabs"] as? [Any]
        else { return [:] }
        var result: [UUID: (bytes: Data, digest: String)] = [:]
        result.reserveCapacity(rawTabs.count)
        for raw in rawTabs {
            guard let context = raw as? [String: Any],
                  let idString = context["id"] as? String,
                  let contextID = UUID(uuidString: idString),
                  let bytes = try? JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
            else { continue }
            result[contextID] = (bytes, DomainContentDigest.sha256(bytes))
        }
        return result
    }

    private struct LossyString: Decodable {
        let value: String?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = try? container.decode(String.self)
        }
    }

    private struct LossyBool: Decodable {
        let value: Bool?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = try? container.decode(Bool.self)
        }
    }

    private struct LossyInt: Decodable {
        let value: Int?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if (try? container.decode(Bool.self)) != nil {
                value = nil
            } else if let intVal = try? container.decode(Int.self) {
                value = intVal
            } else if let doubleVal = try? container.decode(Double.self), doubleVal.isFinite {
                value = Int(doubleVal)
            } else {
                value = nil
            }
        }
    }

    private struct LossyDate: Decodable {
        let value: Date?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if (try? container.decode(Bool.self)) != nil {
                value = nil
            } else if let interval = try? container.decode(Double.self), interval.isFinite {
                value = Date(timeIntervalSinceReferenceDate: interval)
            } else {
                value = nil
            }
        }
    }

    private struct LossyStringArray: Decodable {
        let value: [String]?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = try? container.decode([String].self)
        }
    }

    private struct ComposeTabMetadataWire: Decodable {
        let id: String?
        let name: String?
        let activeAgentSessionID: String?
        let activeChatSessionID: String?
        let isPinned: Bool?

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case activeAgentSessionID
            case activeChatSessionID
            case isPinned
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? container.decodeIfPresent(LossyString.self, forKey: .id))?.value
            name = (try? container.decodeIfPresent(LossyString.self, forKey: .name))?.value
            activeAgentSessionID = (try? container.decodeIfPresent(LossyString.self, forKey: .activeAgentSessionID))?.value
            activeChatSessionID = (try? container.decodeIfPresent(LossyString.self, forKey: .activeChatSessionID))?.value
            isPinned = (try? container.decodeIfPresent(LossyBool.self, forKey: .isPinned))?.value
        }
    }

    private struct FailableComposeTabElement: Decodable {
        let tab: ComposeTabMetadataWire?
        init(from decoder: Decoder) throws {
            tab = try? ComposeTabMetadataWire(from: decoder)
        }
    }

    private struct FailableStashedTabElement: Decodable {
        let tab: ComposeTabMetadataWire?
        private enum CodingKeys: String, CodingKey {
            case tab
        }

        init(from decoder: Decoder) throws {
            if let container = try? decoder.container(keyedBy: CodingKeys.self) {
                tab = try? container.decodeIfPresent(ComposeTabMetadataWire.self, forKey: .tab)
            } else {
                tab = nil
            }
        }
    }

    private struct WorkspaceMetadataWire: Decodable {
        let id: String?
        let schemaVersion: Int?
        let dateModified: Date?
        let lastUsed: Date?
        let name: String?
        let repoPaths: [String]?
        let color: String?
        let customStoragePath: String?
        let isSystemWorkspace: Bool?
        let isHiddenInMenus: Bool?
        let consolidatedIntoWorkspaceID: String?
        let ephemeralFlag: Bool?
        let isSavedWorkspace: Bool?
        let activeComposeTabID: String?
        let composeTabs: [FailableComposeTabElement]?
        let stashedTabs: [FailableStashedTabElement]?

        private enum CodingKeys: String, CodingKey {
            case id
            case schemaVersion
            case dateModified
            case lastUsed
            case name
            case repoPaths
            case color
            case customStoragePath
            case isSystemWorkspace
            case isHiddenInMenus
            case consolidatedIntoWorkspaceID
            case ephemeralFlag
            case isSavedWorkspace
            case activeComposeTabID
            case composeTabs
            case stashedTabs
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? container.decodeIfPresent(LossyString.self, forKey: .id))?.value
            schemaVersion = (try? container.decodeIfPresent(LossyInt.self, forKey: .schemaVersion))?.value
            dateModified = (try? container.decodeIfPresent(LossyDate.self, forKey: .dateModified))?.value
            lastUsed = (try? container.decodeIfPresent(LossyDate.self, forKey: .lastUsed))?.value
            name = (try? container.decodeIfPresent(LossyString.self, forKey: .name))?.value
            repoPaths = (try? container.decodeIfPresent(LossyStringArray.self, forKey: .repoPaths))?.value
            color = (try? container.decodeIfPresent(LossyString.self, forKey: .color))?.value
            customStoragePath = (try? container.decodeIfPresent(LossyString.self, forKey: .customStoragePath))?.value
            isSystemWorkspace = (try? container.decodeIfPresent(LossyBool.self, forKey: .isSystemWorkspace))?.value
            isHiddenInMenus = (try? container.decodeIfPresent(LossyBool.self, forKey: .isHiddenInMenus))?.value
            consolidatedIntoWorkspaceID = (try? container.decodeIfPresent(LossyString.self, forKey: .consolidatedIntoWorkspaceID))?.value
            ephemeralFlag = (try? container.decodeIfPresent(LossyBool.self, forKey: .ephemeralFlag))?.value
            isSavedWorkspace = (try? container.decodeIfPresent(LossyBool.self, forKey: .isSavedWorkspace))?.value
            activeComposeTabID = (try? container.decodeIfPresent(LossyString.self, forKey: .activeComposeTabID))?.value
            composeTabs = try? container.decodeIfPresent([FailableComposeTabElement].self, forKey: .composeTabs)
            stashedTabs = try? container.decodeIfPresent([FailableStashedTabElement].self, forKey: .stashedTabs)
        }
    }

    static func decodeMetadata(from data: Data) throws -> DomainWorkspaceMetadata {
        let wire: WorkspaceMetadataWire
        do {
            wire = try JSONDecoder().decode(WorkspaceMetadataWire.self, from: data)
        } catch DecodingError.typeMismatch {
            throw DomainWorkspaceDocumentError.invalidTopLevel
        } catch {
            throw error
        }
        guard let idString = wire.id, let workspaceID = UUID(uuidString: idString) else {
            throw DomainWorkspaceDocumentError.missingWorkspaceID
        }
        let schemaVersion = wire.schemaVersion ?? 1
        guard schemaVersion <= maximumSupportedSchemaVersion else {
            throw DomainWorkspaceDocumentError.futureSchema(schemaVersion)
        }
        let deferredContextsIndex = LazyWorkspaceContextsIndex(workspaceBytes: data)
        var contextIDs = Set<UUID>()
        var agentIdentityClaims: [DomainProtectedAgentIdentity] = []
        let contexts = try (wire.composeTabs ?? []).map { element -> DomainContextMetadata in
            guard let tab = element.tab,
                  let contextIDString = tab.id,
                  let contextID = UUID(uuidString: contextIDString)
            else {
                throw DomainWorkspaceDocumentError.invalidContext(nil)
            }
            guard contextIDs.insert(contextID).inserted else {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
            let activeAgentSessionID = tab.activeAgentSessionID.flatMap(UUID.init(uuidString:))
            agentIdentityClaims.append(DomainProtectedAgentIdentity(
                tabID: contextID,
                location: .composed,
                activeAgentSessionID: activeAgentSessionID,
                isPinned: tab.isPinned ?? false
            ))
            return DomainContextMetadata(
                identity: DomainContextIdentity(workspaceID: workspaceID, contextID: contextID),
                name: tab.name ?? "Untitled",
                activeAgentSessionID: activeAgentSessionID,
                activeChatSessionID: tab.activeChatSessionID.flatMap(UUID.init(uuidString:)),
                deferredIndex: deferredContextsIndex
            )
        }
        // WorkspaceModel treats stashed tabs as recoverable compatibility data: malformed arrays
        // decode as empty and composed/stashed ID collisions are removed during normalization.
        // Mirror that behavior for identity claims instead of making the whole workspace unreadable.
        for element in wire.stashedTabs ?? [] {
            guard let tab = element.tab,
                  let tabIDString = tab.id,
                  let tabID = UUID(uuidString: tabIDString),
                  contextIDs.insert(tabID).inserted
            else { continue }
            agentIdentityClaims.append(DomainProtectedAgentIdentity(
                tabID: tabID,
                location: .stashed,
                activeAgentSessionID: tab.activeAgentSessionID.flatMap(UUID.init(uuidString:)),
                isPinned: tab.isPinned ?? false
            ))
        }
        let customStoragePath: URL? = if let raw = wire.customStoragePath {
            URL(string: raw) ?? URL(fileURLWithPath: raw)
        } else {
            nil
        }
        let persistedDateModified = wire.dateModified
        return DomainWorkspaceMetadata(
            workspaceID: workspaceID,
            schemaVersion: schemaVersion,
            dateModified: persistedDateModified ?? .distantPast,
            lastUsed: wire.lastUsed
                ?? persistedDateModified
                ?? .distantPast,
            name: wire.name ?? "Untitled Workspace",
            repoPaths: wire.repoPaths ?? [],
            color: wire.color,
            customStoragePath: customStoragePath,
            isSystemWorkspace: wire.isSystemWorkspace ?? false,
            isHiddenInMenus: wire.isHiddenInMenus ?? false,
            consolidatedIntoWorkspaceID: wire.consolidatedIntoWorkspaceID.flatMap(UUID.init(uuidString:)),
            isEphemeral: wire.ephemeralFlag ?? false,
            isSavedWorkspace: wire.isSavedWorkspace,
            activeContextID: wire.activeComposeTabID.flatMap(UUID.init(uuidString:)),
            contexts: contexts,
            agentIdentityClaims: agentIdentityClaims
        )
    }
}
