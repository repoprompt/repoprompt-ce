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

#if DEBUG
    package struct DomainContextCacheStatsForTesting: Equatable, Sendable {
        package let payloadEntries: Int
        package let payloadBytes: Int
        package let payloadHits: Int
        package let payloadMisses: Int
        package let payloadExtractions: Int
        package let digestTableEntries: Int
        package let digestTableEstimatedBytes: Int
        package let digestTableHits: Int
        package let digestTableMisses: Int
        package let digestTableExtractions: Int
    }

    package struct DomainContextCacheLimitsForTesting: Equatable, Sendable {
        package let maxPayloadEntries: Int
        package let maxPayloadBytes: Int
        package let maxDigestTableEntries: Int
        package let maxDigestTableEstimatedBytes: Int

        package init(
            maxPayloadEntries: Int,
            maxPayloadBytes: Int,
            maxDigestTableEntries: Int,
            maxDigestTableEstimatedBytes: Int
        ) {
            self.maxPayloadEntries = maxPayloadEntries
            self.maxPayloadBytes = maxPayloadBytes
            self.maxDigestTableEntries = maxDigestTableEntries
            self.maxDigestTableEstimatedBytes = maxDigestTableEstimatedBytes
        }
    }

    package enum DomainContextCacheDiagnosticsForTesting {
        package static func reset() {
            DomainWorkspaceContextCache.shared.resetForTesting()
        }

        package static func stats() -> DomainContextCacheStatsForTesting {
            DomainWorkspaceContextCache.shared.statsForTesting()
        }

        package static func limits() -> DomainContextCacheLimitsForTesting {
            DomainWorkspaceContextCache.shared.limitsForTesting()
        }

        package static func setLimits(_ limits: DomainContextCacheLimitsForTesting) {
            DomainWorkspaceContextCache.shared.setLimitsForTesting(limits)
        }
    }
#endif

/// Process-wide bounded caches separating single-context canonical JSON payloads
/// from digest-only `[UUID: String]` tables. Evicting an entry is always lossless
/// because each `LazyWorkspaceContextsIndex` retains the document's shared `Data`
/// buffer and re-extracts identically on demand.
private final class DomainWorkspaceContextCache: Sendable {
    static let shared = DomainWorkspaceContextCache()

    struct PayloadKey: Hashable {
        let workspaceDigest: String
        let workspaceByteCount: Int
        let contextID: UUID
    }

    struct DigestTableKey: Hashable {
        let workspaceDigest: String
        let workspaceByteCount: Int
    }

    private struct PayloadEntry {
        let bytes: Data
        let digest: String
    }

    private struct DigestTableEntry {
        let digests: [UUID: String]
        let estimatedBytes: Int
    }

    private struct State {
        var payloads: [PayloadKey: PayloadEntry] = [:]
        var payloadOrder: [PayloadKey] = []
        var totalPayloadBytes = 0
        var maxPayloadEntries = 32
        var maxPayloadBytes = 4 * 1024 * 1024

        var digestTables: [DigestTableKey: DigestTableEntry] = [:]
        var digestTableOrder: [DigestTableKey] = []
        var totalDigestTableEstimatedBytes = 0
        var maxDigestTableEntries = 8
        var maxDigestTableEstimatedBytes = 4 * 1024 * 1024

        #if DEBUG
            var payloadHits = 0
            var payloadMisses = 0
            var payloadExtractions = 0
            var digestTableHits = 0
            var digestTableMisses = 0
            var digestTableExtractions = 0
        #endif
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    func payload(for key: PayloadKey) -> (bytes: Data, digest: String)? {
        lock.withLock { state in
            guard let entry = state.payloads[key] else {
                #if DEBUG
                    state.payloadMisses += 1
                #endif
                return nil
            }
            #if DEBUG
                state.payloadHits += 1
            #endif
            state.payloadOrder.removeAll { $0 == key }
            state.payloadOrder.append(key)
            return (entry.bytes, entry.digest)
        }
    }

    func cachedPayloadDigest(for key: PayloadKey) -> String? {
        lock.withLock { state in
            guard let entry = state.payloads[key] else { return nil }
            state.payloadOrder.removeAll { $0 == key }
            state.payloadOrder.append(key)
            return entry.digest
        }
    }

    func storePayload(_ payload: (bytes: Data, digest: String), for key: PayloadKey) {
        lock.withLock { state in
            #if DEBUG
                state.payloadExtractions += 1
            #endif
            guard state.maxPayloadEntries > 0, payload.bytes.count <= state.maxPayloadBytes else {
                return
            }
            if let existing = state.payloads.removeValue(forKey: key) {
                state.totalPayloadBytes -= existing.bytes.count
                state.payloadOrder.removeAll { $0 == key }
            }
            state.payloads[key] = PayloadEntry(bytes: payload.bytes, digest: payload.digest)
            state.payloadOrder.append(key)
            state.totalPayloadBytes += payload.bytes.count
            evictPayloadsLocked(&state)
        }
    }

    func peekDigestTable(for key: DigestTableKey) -> [UUID: String]? {
        lock.withLock { state in
            state.digestTables[key]?.digests
        }
    }

    func digestTable(for key: DigestTableKey) -> [UUID: String]? {
        lock.withLock { state in
            guard let entry = state.digestTables[key] else {
                #if DEBUG
                    state.digestTableMisses += 1
                #endif
                return nil
            }
            #if DEBUG
                state.digestTableHits += 1
            #endif
            state.digestTableOrder.removeAll { $0 == key }
            state.digestTableOrder.append(key)
            return entry.digests
        }
    }

    func storeDigestTable(
        _ digests: [UUID: String],
        for key: DigestTableKey,
        countsAsExtraction: Bool = true
    ) {
        let estimatedBytes = max(64, digests.count * 128)
        lock.withLock { state in
            #if DEBUG
                if countsAsExtraction {
                    state.digestTableExtractions += 1
                }
            #endif
            guard state.maxDigestTableEntries > 0,
                  estimatedBytes <= state.maxDigestTableEstimatedBytes
            else {
                return
            }
            if let existing = state.digestTables.removeValue(forKey: key) {
                state.totalDigestTableEstimatedBytes -= existing.estimatedBytes
                state.digestTableOrder.removeAll { $0 == key }
            }
            state.digestTables[key] = DigestTableEntry(digests: digests, estimatedBytes: estimatedBytes)
            state.digestTableOrder.append(key)
            state.totalDigestTableEstimatedBytes += estimatedBytes
            evictDigestTablesLocked(&state)
        }
    }

    private func evictPayloadsLocked(_ state: inout State) {
        while state.payloads.count > state.maxPayloadEntries
            || state.totalPayloadBytes > state.maxPayloadBytes,
            let oldest = state.payloadOrder.first
        {
            state.payloadOrder.removeFirst()
            if let removed = state.payloads.removeValue(forKey: oldest) {
                state.totalPayloadBytes -= removed.bytes.count
            }
        }
    }

    private func evictDigestTablesLocked(_ state: inout State) {
        while state.digestTables.count > state.maxDigestTableEntries
            || state.totalDigestTableEstimatedBytes > state.maxDigestTableEstimatedBytes,
            let oldest = state.digestTableOrder.first
        {
            state.digestTableOrder.removeFirst()
            if let removed = state.digestTables.removeValue(forKey: oldest) {
                state.totalDigestTableEstimatedBytes -= removed.estimatedBytes
            }
        }
    }

    #if DEBUG
        func resetForTesting() {
            lock.withLock { state in
                state.payloads.removeAll()
                state.payloadOrder.removeAll()
                state.totalPayloadBytes = 0
                state.digestTables.removeAll()
                state.digestTableOrder.removeAll()
                state.totalDigestTableEstimatedBytes = 0
                state.payloadHits = 0
                state.payloadMisses = 0
                state.payloadExtractions = 0
                state.digestTableHits = 0
                state.digestTableMisses = 0
                state.digestTableExtractions = 0
            }
        }

        func statsForTesting() -> DomainContextCacheStatsForTesting {
            lock.withLock { state in
                DomainContextCacheStatsForTesting(
                    payloadEntries: state.payloads.count,
                    payloadBytes: state.totalPayloadBytes,
                    payloadHits: state.payloadHits,
                    payloadMisses: state.payloadMisses,
                    payloadExtractions: state.payloadExtractions,
                    digestTableEntries: state.digestTables.count,
                    digestTableEstimatedBytes: state.totalDigestTableEstimatedBytes,
                    digestTableHits: state.digestTableHits,
                    digestTableMisses: state.digestTableMisses,
                    digestTableExtractions: state.digestTableExtractions
                )
            }
        }

        func limitsForTesting() -> DomainContextCacheLimitsForTesting {
            lock.withLock { state in
                DomainContextCacheLimitsForTesting(
                    maxPayloadEntries: state.maxPayloadEntries,
                    maxPayloadBytes: state.maxPayloadBytes,
                    maxDigestTableEntries: state.maxDigestTableEntries,
                    maxDigestTableEstimatedBytes: state.maxDigestTableEstimatedBytes
                )
            }
        }

        func setLimitsForTesting(_ limits: DomainContextCacheLimitsForTesting) {
            lock.withLock { state in
                state.maxPayloadEntries = limits.maxPayloadEntries
                state.maxPayloadBytes = limits.maxPayloadBytes
                state.maxDigestTableEntries = limits.maxDigestTableEntries
                state.maxDigestTableEstimatedBytes = limits.maxDigestTableEstimatedBytes
                evictPayloadsLocked(&state)
                evictDigestTablesLocked(&state)
            }
        }
    #endif
}

/// The admission pass validates the entire immutable document with the same parser
/// used for payloads. Keep only the shared document bytes on each instance and
/// extract individual payloads or digest-only tables on demand through bounded
/// process-wide caches.
private final class LazyWorkspaceContextsIndex: Sendable {
    private let workspaceBytes: Data
    private let extractLock = NSLock()

    let workspaceDigest: String

    init(workspaceBytes: Data, workspaceDigest: String) {
        self.workspaceBytes = workspaceBytes
        self.workspaceDigest = workspaceDigest
    }

    func hasEqualWorkspaceIdentity(to other: LazyWorkspaceContextsIndex) -> Bool {
        if self === other { return true }
        return workspaceDigest == other.workspaceDigest && workspaceBytes.count == other.workspaceBytes.count
    }

    func payload(for contextID: UUID) throws -> (bytes: Data, digest: String) {
        let key = DomainWorkspaceContextCache.PayloadKey(
            workspaceDigest: workspaceDigest,
            workspaceByteCount: workspaceBytes.count,
            contextID: contextID
        )
        if let cached = DomainWorkspaceContextCache.shared.payload(for: key) {
            return cached
        }
        extractLock.lock()
        defer { extractLock.unlock() }
        if let cached = DomainWorkspaceContextCache.shared.payload(for: key) {
            return cached
        }
        let extracted = try DomainWorkspaceDocumentDecoder.extractContextPayload(
            from: workspaceBytes,
            contextID: contextID
        )
        DomainWorkspaceContextCache.shared.storePayload(extracted, for: key)
        return extracted
    }

    func digest(for contextID: UUID) throws -> String {
        let payloadKey = DomainWorkspaceContextCache.PayloadKey(
            workspaceDigest: workspaceDigest,
            workspaceByteCount: workspaceBytes.count,
            contextID: contextID
        )
        if let cachedDigest = DomainWorkspaceContextCache.shared.cachedPayloadDigest(for: payloadKey) {
            return cachedDigest
        }
        let digests = try allDigests()
        guard let digest = digests[contextID] else {
            throw DomainWorkspaceDocumentError.invalidContext(contextID)
        }
        return digest
    }

    func allDigests() throws -> [UUID: String] {
        let key = DomainWorkspaceContextCache.DigestTableKey(
            workspaceDigest: workspaceDigest,
            workspaceByteCount: workspaceBytes.count
        )
        if let cached = DomainWorkspaceContextCache.shared.digestTable(for: key) {
            return cached
        }
        extractLock.lock()
        defer { extractLock.unlock() }
        if let cached = DomainWorkspaceContextCache.shared.digestTable(for: key) {
            return cached
        }
        let extracted = try DomainWorkspaceDocumentDecoder.extractAllContextDigests(from: workspaceBytes)
        DomainWorkspaceContextCache.shared.storeDigestTable(extracted, for: key)
        return extracted
    }

    func transientAllPayloadsForEncoding() throws -> [UUID: (bytes: Data, digest: String)] {
        try DomainWorkspaceDocumentDecoder.extractAllContextPayloads(from: workspaceBytes)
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

        func resolve() throws -> (bytes: Data, digest: String) {
            switch self {
            case let .materialized(bytes, digest):
                (bytes, digest)
            case let .deferred(index, contextID):
                try index.payload(for: contextID)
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
        get throws { try payload.resolve().bytes }
    }

    package var contentDigest: String {
        switch payload {
        case let .materialized(_, digest):
            digest
        case let .deferred(index, contextID):
            // If canonical serialization ever fails, invalidate on any document change.
            // Reading or exporting that context still throws rather than returning empty bytes.
            (try? index.digest(for: contextID)) ?? index.workspaceDigest
        }
    }

    fileprivate var deferredIndex: LazyWorkspaceContextsIndex? {
        guard case let .deferred(index, _) = payload else { return nil }
        return index
    }

    fileprivate func deferredIndexIfShared(across contexts: [DomainContextMetadata]) -> LazyWorkspaceContextsIndex? {
        guard let index = deferredIndex else { return nil }
        for context in contexts where context.deferredIndex !== index {
            return nil
        }
        return index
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

    fileprivate init(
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
        let resolved = try payload.resolve()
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
           lhsID == rhsID
        {
            if lhsIndex.hasEqualWorkspaceIdentity(to: rhsIndex) {
                return true
            }
            guard let lhsDigest = try? lhsIndex.digest(for: lhsID),
                  let rhsDigest = try? rhsIndex.digest(for: rhsID)
            else { return false }
            return lhsDigest == rhsDigest
        }
        guard let lhsResolved = try? lhs.payload.resolve(),
              let rhsResolved = try? rhs.payload.resolve()
        else { return false }
        return lhsResolved.digest == rhsResolved.digest && lhsResolved.bytes == rhsResolved.bytes
    }
}

package struct DomainWorkspaceMetadata: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case workspaceID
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
        case isEphemeral
        case isSavedWorkspace
        case activeContextID
        case contexts
        case agentIdentityClaims
    }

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

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(dateModified, forKey: .dateModified)
        try container.encode(lastUsed, forKey: .lastUsed)
        try container.encode(name, forKey: .name)
        try container.encode(repoPaths, forKey: .repoPaths)
        try container.encodeIfPresent(color, forKey: .color)
        try container.encodeIfPresent(customStoragePath, forKey: .customStoragePath)
        try container.encode(isSystemWorkspace, forKey: .isSystemWorkspace)
        try container.encode(isHiddenInMenus, forKey: .isHiddenInMenus)
        try container.encodeIfPresent(consolidatedIntoWorkspaceID, forKey: .consolidatedIntoWorkspaceID)
        try container.encode(isEphemeral, forKey: .isEphemeral)
        try container.encodeIfPresent(isSavedWorkspace, forKey: .isSavedWorkspace)
        try container.encodeIfPresent(activeContextID, forKey: .activeContextID)
        if contexts.count > 1,
           let sharedIndex = contexts.first?.deferredIndexIfShared(across: contexts)
        {
            try autoreleasepool {
                let payloads = try sharedIndex.transientAllPayloadsForEncoding()
                let materialized = try contexts.map { context -> DomainContextMetadata in
                    guard let payload = payloads[context.identity.contextID] else {
                        throw DomainWorkspaceDocumentError.invalidContext(context.identity.contextID)
                    }
                    return DomainContextMetadata(
                        identity: context.identity,
                        name: context.name,
                        activeAgentSessionID: context.activeAgentSessionID,
                        activeChatSessionID: context.activeChatSessionID,
                        documentBytes: payload.bytes,
                        contentDigest: payload.digest
                    )
                }
                try container.encode(materialized, forKey: .contexts)
            }
        } else {
            try container.encode(contexts, forKey: .contexts)
        }
        try container.encode(agentIdentityClaims, forKey: .agentIdentityClaims)
    }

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

    package func hasSameExecutionContent(as other: DomainWorkspaceDocument) -> Bool {
        executionDigestBox.isEqual(to: other.executionDigestBox)
    }

    /// Returns canonical SHA-256 digests for all compose contexts without materializing
    /// or retaining serialized per-tab JSON payloads.
    package func contextDigests() -> [UUID: String] {
        if let first = metadata.contexts.first,
           let sharedIndex = first.deferredIndexIfShared(across: metadata.contexts),
           let digests = try? sharedIndex.allDigests()
        {
            return digests
        }
        return Dictionary(uniqueKeysWithValues: metadata.contexts.map {
            ($0.identity.contextID, $0.contentDigest)
        })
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
        let metadata = try DomainWorkspaceDocumentDecoder.decodeMetadata(from: documentBytes, workspaceDigest: rawDigest)
        return DomainWorkspaceDocument(
            workspaceID: metadata.workspaceID,
            fileURL: fileURL,
            documentBytes: documentBytes,
            contentDigest: rawDigest,
            executionDigestBox: LazyExecutionDigestBox(documentBytes: documentBytes, fallbackDigest: rawDigest),
            metadata: metadata
        )
    }

    /// Change just the presentation fields of the bound tab. A model round trip would
    /// discard unrecognized fields and can inadvertently change execution identity.
    package func patchingAgentTabName(
        _ name: String, contextID: UUID, sessionID: UUID, modified: Date
    ) throws -> DomainWorkspaceDocument {
        let (bytes, patchedTabDigest, tabIndex) = try autoreleasepool { () -> (Data, String, Int) in
            guard var object = try JSONSerialization.jsonObject(with: documentBytes) as? [String: Any],
                  var tabs = object["composeTabs"] as? [Any],
                  let index = metadata.contexts.firstIndex(where: { $0.identity.contextID == contextID }),
                  tabs.indices.contains(index), var tab = tabs[index] as? [String: Any],
                  (tab["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID,
                  (tab["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)) == sessionID
            else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
            // Metadata rejects duplicate active IDs, but intentionally normalizes away
            // collisions with stashed IDs. A write must not pick a winner in that case.
            for stash in (object["stashedTabs"] as? [Any]) ?? [] {
                let archived = (stash as? [String: Any])?["tab"] as? [String: Any]
                if (archived?["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID {
                    throw DomainWorkspaceDocumentError.invalidContext(contextID)
                }
            }
            tab["name"] = name
            tab["lastModified"] = modified.timeIntervalSinceReferenceDate
            let tabBytes = try JSONSerialization.data(withJSONObject: tab, options: [.sortedKeys])
            let tabDigest = DomainContentDigest.sha256(tabBytes)
            tabs[index] = tab
            object["composeTabs"] = tabs
            try Task.checkCancellation()
            let serialized = try JSONSerialization.data(withJSONObject: object)
            return (serialized, tabDigest, index)
        }
        try Task.checkCancellation()
        return makeIncrementallyPatchedDocument(
            bytes: bytes,
            updatedContextID: contextID,
            updatedContextDigest: patchedTabDigest,
            preservesExecutionIdentity: true
        ) { deferredIndex in
            let contexts = metadata.contexts.enumerated().map { index, existing in
                DomainContextMetadata(
                    identity: existing.identity,
                    name: index == tabIndex ? name : existing.name,
                    activeAgentSessionID: existing.activeAgentSessionID,
                    activeChatSessionID: existing.activeChatSessionID,
                    deferredIndex: deferredIndex
                )
            }
            return (contexts, metadata.agentIdentityClaims)
        }
    }

    /// Bind an existing unbound tab (or append a new foreground draft tab) to a fresh agent
    /// session directly in the canonical JSON. Avoids full `WorkspaceModel` round-trips,
    /// preserves unrecognized/future fields on all tabs, and updates cached context digests
    /// incrementally in O(1) instead of re-hashing every tab in the workspace.
    package func patchingAgentTabCreation(
        contextID: UUID,
        sessionID: UUID,
        modified: Date,
        insertingDraftJSON: Data? = nil
    ) throws -> DomainWorkspaceDocument {
        guard !metadata.agentIdentityClaims.contains(where: { $0.activeAgentSessionID == sessionID }) else {
            throw DomainWorkspaceDocumentError.invalidContext(contextID)
        }
        enum PatchResult {
            case updated(index: Int, tabDigest: String, bytes: Data)
            case inserted(name: String, activeChatSessionID: UUID?, isPinned: Bool, tabDigest: String, bytes: Data)
        }
        let patchResult = try autoreleasepool { () -> PatchResult in
            guard var object = try JSONSerialization.jsonObject(with: documentBytes) as? [String: Any] else {
                throw DomainWorkspaceDocumentError.invalidTopLevel
            }
            var tabs: [Any]
            if let existingTabs = object["composeTabs"] as? [Any] {
                tabs = existingTabs
            } else if object["composeTabs"] == nil, insertingDraftJSON != nil {
                tabs = []
            } else {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
            // Reject any collision with stashed tabs rather than picking a winner.
            for stash in (object["stashedTabs"] as? [Any]) ?? [] {
                let archived = (stash as? [String: Any])?["tab"] as? [String: Any]
                if (archived?["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID {
                    throw DomainWorkspaceDocumentError.invalidContext(contextID)
                }
            }
            var matchingIndices: [Int] = []
            for (index, raw) in tabs.enumerated() {
                if let tab = raw as? [String: Any],
                   (tab["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID
                {
                    matchingIndices.append(index)
                }
            }
            if let index = matchingIndices.first {
                guard matchingIndices.count == 1,
                      var tab = tabs[index] as? [String: Any],
                      tab["activeAgentSessionID"] == nil || tab["activeAgentSessionID"] is NSNull
                else {
                    throw DomainWorkspaceDocumentError.invalidContext(contextID)
                }
                tab["activeAgentSessionID"] = sessionID.uuidString
                tab["lastModified"] = modified.timeIntervalSinceReferenceDate
                let tabBytes = try JSONSerialization.data(withJSONObject: tab, options: [.sortedKeys])
                let tabDigest = DomainContentDigest.sha256(tabBytes)
                tabs[index] = tab
                object["composeTabs"] = tabs
                try Task.checkCancellation()
                let serialized = try JSONSerialization.data(withJSONObject: object)
                return .updated(index: index, tabDigest: tabDigest, bytes: serialized)
            }
            guard let insertingDraftJSON,
                  var draft = try JSONSerialization.jsonObject(with: insertingDraftJSON) as? [String: Any],
                  (draft["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID,
                  draft["activeAgentSessionID"] == nil || draft["activeAgentSessionID"] is NSNull
            else {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
            draft["activeAgentSessionID"] = sessionID.uuidString
            draft["lastModified"] = modified.timeIntervalSinceReferenceDate
            let tabBytes = try JSONSerialization.data(withJSONObject: draft, options: [.sortedKeys])
            let tabDigest = DomainContentDigest.sha256(tabBytes)
            let tabName = draft["name"] as? String ?? "Untitled"
            let activeChatSessionID = (draft["activeChatSessionID"] as? String).flatMap(UUID.init(uuidString:))
            let isPinned = draft["isPinned"] as? Bool ?? false
            tabs.append(draft)
            object["composeTabs"] = tabs
            try Task.checkCancellation()
            let serialized = try JSONSerialization.data(withJSONObject: object)
            return .inserted(
                name: tabName,
                activeChatSessionID: activeChatSessionID,
                isPinned: isPinned,
                tabDigest: tabDigest,
                bytes: serialized
            )
        }
        try Task.checkCancellation()
        switch patchResult {
        case let .updated(tabIndex, tabDigest, bytes):
            return makeIncrementallyPatchedDocument(
                bytes: bytes,
                updatedContextID: contextID,
                updatedContextDigest: tabDigest,
                preservesExecutionIdentity: false
            ) { deferredIndex in
                let contexts = metadata.contexts.enumerated().map { index, existing in
                    DomainContextMetadata(
                        identity: existing.identity,
                        name: existing.name,
                        activeAgentSessionID: index == tabIndex ? sessionID : existing.activeAgentSessionID,
                        activeChatSessionID: existing.activeChatSessionID,
                        deferredIndex: deferredIndex
                    )
                }
                let claims = metadata.agentIdentityClaims.map { claim -> DomainProtectedAgentIdentity in
                    guard claim.tabID == contextID, claim.location == .composed else { return claim }
                    return DomainProtectedAgentIdentity(
                        tabID: claim.tabID,
                        location: claim.location,
                        activeAgentSessionID: sessionID,
                        isPinned: claim.isPinned
                    )
                }
                return (contexts, claims)
            }
        case let .inserted(name, activeChatSessionID, isPinned, tabDigest, bytes):
            return makeIncrementallyPatchedDocument(
                bytes: bytes,
                updatedContextID: contextID,
                updatedContextDigest: tabDigest,
                preservesExecutionIdentity: false
            ) { deferredIndex in
                var contexts = metadata.contexts.map { existing in
                    DomainContextMetadata(
                        identity: existing.identity,
                        name: existing.name,
                        activeAgentSessionID: existing.activeAgentSessionID,
                        activeChatSessionID: existing.activeChatSessionID,
                        deferredIndex: deferredIndex
                    )
                }
                contexts.append(DomainContextMetadata(
                    identity: DomainContextIdentity(workspaceID: workspaceID, contextID: contextID),
                    name: name,
                    activeAgentSessionID: sessionID,
                    activeChatSessionID: activeChatSessionID,
                    deferredIndex: deferredIndex
                ))
                var claims = metadata.agentIdentityClaims
                claims.append(DomainProtectedAgentIdentity(
                    tabID: contextID,
                    location: .composed,
                    activeAgentSessionID: sessionID,
                    isPinned: isPinned
                ))
                return (contexts, claims)
            }
        }
    }

    private func makeIncrementallyPatchedDocument(
        bytes: Data,
        updatedContextID: UUID,
        updatedContextDigest: String,
        preservesExecutionIdentity: Bool,
        updatingContexts: (LazyWorkspaceContextsIndex) -> ([DomainContextMetadata], [DomainProtectedAgentIdentity])
    ) -> DomainWorkspaceDocument {
        let rawDigest = DomainContentDigest.sha256(bytes)
        let deferredIndex = LazyWorkspaceContextsIndex(workspaceBytes: bytes, workspaceDigest: rawDigest)
        let (contexts, claims) = updatingContexts(deferredIndex)
        let updatedMetadata = DomainWorkspaceMetadata(
            workspaceID: metadata.workspaceID,
            schemaVersion: metadata.schemaVersion,
            dateModified: metadata.dateModified,
            lastUsed: metadata.lastUsed,
            name: metadata.name,
            repoPaths: metadata.repoPaths,
            color: metadata.color,
            customStoragePath: metadata.customStoragePath,
            isSystemWorkspace: metadata.isSystemWorkspace,
            isHiddenInMenus: metadata.isHiddenInMenus,
            consolidatedIntoWorkspaceID: metadata.consolidatedIntoWorkspaceID,
            isEphemeral: metadata.isEphemeral,
            isSavedWorkspace: metadata.isSavedWorkspace,
            activeContextID: metadata.activeContextID,
            contexts: contexts,
            agentIdentityClaims: claims
        )
        let priorKey = DomainWorkspaceContextCache.DigestTableKey(
            workspaceDigest: contentDigest,
            workspaceByteCount: documentBytes.count
        )
        if var priorDigests = DomainWorkspaceContextCache.shared.peekDigestTable(for: priorKey) {
            priorDigests[updatedContextID] = updatedContextDigest
            let nextKey = DomainWorkspaceContextCache.DigestTableKey(
                workspaceDigest: rawDigest,
                workspaceByteCount: bytes.count
            )
            DomainWorkspaceContextCache.shared.storeDigestTable(
                priorDigests,
                for: nextKey,
                countsAsExtraction: false
            )
        }
        return DomainWorkspaceDocument(
            workspaceID: workspaceID,
            fileURL: fileURL,
            documentBytes: bytes,
            contentDigest: rawDigest,
            executionDigestBox: preservesExecutionIdentity
                ? executionDigestBox
                : LazyExecutionDigestBox(documentBytes: bytes, fallbackDigest: rawDigest),
            metadata: updatedMetadata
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
    case invalidSchemaVersion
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
        "sidebarGroupItemOrder",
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
        // Stashing moves the same tab under a wrapper. Keep the archive identity
        // and content in the digest, excluding only the tab's presentation colour.
        if var stashes = object["stashedTabs"] as? [[String: Any]] {
            for index in stashes.indices {
                guard var tab = stashes[index]["tab"] as? [String: Any],
                      tab.removeValue(forKey: "color") != nil
                else { continue }
                stashes[index]["tab"] = tab
            }
            object["stashedTabs"] = stashes
        }
        guard let normalizedBytes = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        ) else {
            return fallbackDigest
        }
        return DomainContentDigest.sha256(normalizedBytes)
    }

    static func extractContextPayload(from data: Data, contextID targetID: UUID) throws -> (bytes: Data, digest: String) {
        try autoreleasepool {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawTabs = object["composeTabs"] as? [Any]
            else { throw DomainWorkspaceDocumentError.invalidTopLevel }
            var seenIDs = Set<UUID>()
            seenIDs.reserveCapacity(rawTabs.count)
            var matchedContext: [String: Any]?
            for raw in rawTabs {
                guard let context = raw as? [String: Any],
                      let idString = context["id"] as? String,
                      let contextID = UUID(uuidString: idString)
                else { throw DomainWorkspaceDocumentError.invalidContext(nil) }
                guard seenIDs.insert(contextID).inserted else {
                    throw DomainWorkspaceDocumentError.invalidContext(contextID)
                }
                if contextID == targetID {
                    matchedContext = context
                }
            }
            guard let matchedContext else {
                throw DomainWorkspaceDocumentError.invalidContext(targetID)
            }
            let bytes = try JSONSerialization.data(withJSONObject: matchedContext, options: [.sortedKeys])
            return (bytes, DomainContentDigest.sha256(bytes))
        }
    }

    static func extractAllContextDigests(from data: Data) throws -> [UUID: String] {
        try autoreleasepool {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawTabs = object["composeTabs"] as? [Any]
            else { throw DomainWorkspaceDocumentError.invalidTopLevel }
            var result: [UUID: String] = [:]
            result.reserveCapacity(rawTabs.count)
            for raw in rawTabs {
                guard let context = raw as? [String: Any],
                      let idString = context["id"] as? String,
                      let contextID = UUID(uuidString: idString)
                else { throw DomainWorkspaceDocumentError.invalidContext(nil) }
                guard result[contextID] == nil else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
                let digest: String = try autoreleasepool {
                    let bytes = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
                    return DomainContentDigest.sha256(bytes)
                }
                result[contextID] = digest
            }
            return result
        }
    }

    static func extractAllContextPayloads(from data: Data) throws -> [UUID: (bytes: Data, digest: String)] {
        try autoreleasepool {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawTabs = object["composeTabs"] as? [Any]
            else { throw DomainWorkspaceDocumentError.invalidTopLevel }
            var result: [UUID: (bytes: Data, digest: String)] = [:]
            result.reserveCapacity(rawTabs.count)
            for raw in rawTabs {
                guard let context = raw as? [String: Any],
                      let idString = context["id"] as? String,
                      let contextID = UUID(uuidString: idString)
                else { throw DomainWorkspaceDocumentError.invalidContext(nil) }
                guard result[contextID] == nil else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
                let bytes = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
                result[contextID] = (bytes, DomainContentDigest.sha256(bytes))
            }
            return result
        }
    }

    private static func persistedDate(forKey key: String, in object: [String: Any]) -> Date? {
        guard let value = object[key] as? NSNumber,
              CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite
        else {
            return nil
        }
        let interval = value.doubleValue
        return Date(timeIntervalSinceReferenceDate: interval)
    }

    static func decodeMetadata(from data: Data, workspaceDigest: String) throws -> DomainWorkspaceMetadata {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DomainWorkspaceDocumentError.invalidTopLevel
        }
        guard let idString = object["id"] as? String, let workspaceID = UUID(uuidString: idString) else {
            throw DomainWorkspaceDocumentError.missingWorkspaceID
        }
        let schemaVersion: Int
        if let raw = object["schemaVersion"], !(raw is NSNull) {
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let version = Int(exactly: number), version >= 0
            else { throw DomainWorkspaceDocumentError.invalidSchemaVersion }
            schemaVersion = version
        } else {
            schemaVersion = 1
        }
        guard schemaVersion <= maximumSupportedSchemaVersion else {
            throw DomainWorkspaceDocumentError.futureSchema(schemaVersion)
        }
        let deferredIndex = LazyWorkspaceContextsIndex(workspaceBytes: data, workspaceDigest: workspaceDigest)
        var contextIDs = Set<UUID>()
        var agentIdentityClaims: [DomainProtectedAgentIdentity] = []
        let contexts = try ((object["composeTabs"] as? [Any]) ?? []).map { raw -> DomainContextMetadata in
            guard let context = raw as? [String: Any],
                  let contextIDString = context["id"] as? String,
                  let contextID = UUID(uuidString: contextIDString)
            else {
                throw DomainWorkspaceDocumentError.invalidContext(nil)
            }
            guard contextIDs.insert(contextID).inserted else {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
            agentIdentityClaims.append(DomainProtectedAgentIdentity(
                tabID: contextID,
                location: .composed,
                activeAgentSessionID: (context["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)),
                isPinned: context["isPinned"] as? Bool ?? false
            ))
            return DomainContextMetadata(
                identity: DomainContextIdentity(workspaceID: workspaceID, contextID: contextID),
                name: context["name"] as? String ?? "Untitled",
                activeAgentSessionID: (context["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)),
                activeChatSessionID: (context["activeChatSessionID"] as? String).flatMap(UUID.init(uuidString:)),
                deferredIndex: deferredIndex
            )
        }
        // WorkspaceModel treats stashed tabs as recoverable compatibility data: malformed arrays
        // decode as empty and composed/stashed ID collisions are removed during normalization.
        // Mirror that behavior for identity claims instead of making the whole workspace unreadable.
        for raw in (object["stashedTabs"] as? [Any]) ?? [] {
            guard let stashed = raw as? [String: Any],
                  let tab = stashed["tab"] as? [String: Any],
                  let tabIDString = tab["id"] as? String,
                  let tabID = UUID(uuidString: tabIDString),
                  contextIDs.insert(tabID).inserted
            else { continue }
            agentIdentityClaims.append(DomainProtectedAgentIdentity(
                tabID: tabID,
                location: .stashed,
                activeAgentSessionID: (tab["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)),
                isPinned: tab["isPinned"] as? Bool ?? false
            ))
        }
        let customStoragePath: URL? = if let raw = object["customStoragePath"] as? String {
            URL(string: raw) ?? URL(fileURLWithPath: raw)
        } else {
            nil
        }
        let persistedDateModified = persistedDate(forKey: "dateModified", in: object)
        return DomainWorkspaceMetadata(
            workspaceID: workspaceID,
            schemaVersion: schemaVersion,
            dateModified: persistedDateModified ?? .distantPast,
            lastUsed: persistedDate(forKey: "lastUsed", in: object)
                ?? persistedDateModified
                ?? .distantPast,
            name: object["name"] as? String ?? "Untitled Workspace",
            repoPaths: object["repoPaths"] as? [String] ?? [],
            color: object["color"] as? String,
            customStoragePath: customStoragePath,
            isSystemWorkspace: object["isSystemWorkspace"] as? Bool ?? false,
            isHiddenInMenus: object["isHiddenInMenus"] as? Bool ?? false,
            consolidatedIntoWorkspaceID: (object["consolidatedIntoWorkspaceID"] as? String)
                .flatMap(UUID.init(uuidString:)),
            isEphemeral: object["ephemeralFlag"] as? Bool ?? false,
            isSavedWorkspace: object["isSavedWorkspace"] as? Bool,
            activeContextID: (object["activeComposeTabID"] as? String).flatMap(UUID.init(uuidString:)),
            contexts: contexts,
            agentIdentityClaims: agentIdentityClaims
        )
    }
}
