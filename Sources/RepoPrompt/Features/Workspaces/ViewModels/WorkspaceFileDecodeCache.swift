import CryptoKit
import Foundation
import os
import RepoPromptShared

enum WorkspaceStoragePaths {
    /// The one-click backup uses a fixed destination (not a user-selected export).
    /// Debug must not replace or consume the release app's recovery archive.
    static var userDataBackupDirectoryName: String {
        MCPFilesystemIdentity.current.buildFlavor == .debug ? "RepoPrompt-Debug-Backup" : "RepoPrompt-Backup"
    }

    static let defaultRoot: URL = {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            .appendingPathComponent("Workspaces", isDirectory: true)
    }()
}

struct WorkspaceFileLoadResult {
    let workspace: WorkspaceModel
    let cacheHit: Bool
    let composeTabsNormalized: Bool

    var normalizationRequiresSave: Bool {
        composeTabsNormalized
    }

    let normalizationSaveTask: Task<Void, Never>?
}

struct WorkspaceFileDecodeCacheKey: Hashable {
    let standardizedPath: String
    let fileSize: Int64
    let modificationDate: Date
}

struct WorkspaceFileCachedLoadResult {
    let workspace: WorkspaceModel
    let cacheHit: Bool
    let composeTabsNormalized: Bool

    var normalizationRequiresSave: Bool {
        composeTabsNormalized
    }

    let cacheKey: WorkspaceFileDecodeCacheKey
}

final class WorkspaceFileDecodeCache: @unchecked Sendable {
    static let shared = WorkspaceFileDecodeCache()

    /// Serialize immutable codec preparation across windows under the existing cache owner,
    /// rather than introduce another process singleton or initialize the app/runtime for a codec.
    let documentPreparation = WorkspaceDocumentPreparation()

    private let lock = NSLock()
    private var cachedWorkspacesByKey: [WorkspaceFileDecodeCacheKey: WorkspaceModel] = [:]
    private var scheduledNormalizationSaveKeys: Set<WorkspaceFileDecodeCacheKey> = []

    /// Digest-keyed decode cache: `decodeWorkspace(documentBytes:)` is a pure
    /// function of the input bytes, so identical document payloads (the same
    /// workspace projected into N windows, or a file whose metadata changed but
    /// whose contents did not) decode once process-wide instead of once per
    /// consumer. Entries are LRU-evicted past the entry/byte bounds.
    private struct DigestCachedDecode {
        let workspace: WorkspaceModel
        let normalizationRequiresSave: Bool
        let inputByteCount: Int
    }

    private var cachedDecodesByDigest: [String: DigestCachedDecode] = [:]
    private var decodeOrder: [String] = [] // oldest first (LRU)
    private var cachedDecodeInputBytes = 0
    private var decodeCacheEntryLimit = 128
    private var decodeCacheByteLimit = 64 * 1024 * 1024
    private var decodeCacheHits = 0
    private var decodeCacheMisses = 0

    private init() {}

    func loadWorkspace(at fileURL: URL) throws -> WorkspaceFileCachedLoadResult {
        let keyBeforeRead = try metadataKey(for: fileURL)
        lock.lock()
        if let cached = cachedWorkspacesByKey[keyBeforeRead] {
            lock.unlock()
            return WorkspaceFileCachedLoadResult(
                workspace: cached,
                cacheHit: true,
                composeTabsNormalized: cached.normalizationRequiresSave,
                cacheKey: keyBeforeRead
            )
        }
        lock.unlock()

        let standardizedURL = URL(fileURLWithPath: keyBeforeRead.standardizedPath)
        let data = try Data(contentsOf: standardizedURL)
        let decoded = try Self.decodeWorkspace(documentBytes: data)
        let workspace = decoded.workspace
        let normalizationRequiresSave = decoded.normalizationRequiresSave
        WorkspaceUnreadableDocumentBackup.preserveIfNeeded(
            documentBytes: data,
            documentURL: standardizedURL,
            droppedComposeTabCount: workspace.composeTabsDroppedDuringDecode
        )

        if let keyAfterRead = try? metadataKey(for: fileURL),
           keyAfterRead == keyBeforeRead
        {
            lock.lock()
            cachedWorkspacesByKey[keyBeforeRead] = workspace
            lock.unlock()
        }

        return WorkspaceFileCachedLoadResult(
            workspace: workspace,
            cacheHit: false,
            composeTabsNormalized: normalizationRequiresSave,
            cacheKey: keyBeforeRead
        )
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func decodeWorkspace(
        documentBytes: Data,
        knownDigest: String? = nil
    ) throws -> (workspace: WorkspaceModel, normalizationRequiresSave: Bool) {
        let digest = knownDigest ?? sha256Hex(documentBytes)
        if let cached = shared.cachedDecode(for: digest) {
            return cached
        }
        // The decode is only memoizable when it is a pure function of the
        // bytes: custom decoders and normalization synthesize UUID()/Date()
        // fallbacks for missing fields, and those results must stay
        // per-document (identical bytes at two files must keep independent
        // synthesized identities).
        let recorder = WorkspaceDecodeSynthesis.Recorder()
        let decoded = try WorkspaceDecodeSynthesis.$recorder.withValue(recorder) {
            var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: documentBytes)
            let decodedRequiresSave = workspace.normalizationRequiresSave
            let normalized = workspace.normalizeComposeTabInvariants()
            let normalizationRequiresSave = decodedRequiresSave
                || normalized || workspace.normalizationRequiresSave
            workspace.normalizationRequiresSave = normalizationRequiresSave
            return (
                workspace: workspace,
                normalizationRequiresSave: normalizationRequiresSave
            )
        }
        if !recorder.occurred {
            shared.storeDecoded(
                decoded.workspace,
                normalizationRequiresSave: decoded.normalizationRequiresSave,
                digest: digest,
                inputByteCount: documentBytes.count
            )
        }
        return (decoded.workspace, decoded.normalizationRequiresSave)
    }

    private func cachedDecode(
        for digest: String
    ) -> (workspace: WorkspaceModel, normalizationRequiresSave: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let hit = cachedDecodesByDigest[digest] else {
            decodeCacheMisses += 1
            return nil
        }
        decodeCacheHits += 1
        decodeOrder.removeAll { $0 == digest }
        decodeOrder.append(digest)
        return (hit.workspace, hit.normalizationRequiresSave)
    }

    private func storeDecoded(
        _ workspace: WorkspaceModel,
        normalizationRequiresSave: Bool,
        digest: String,
        inputByteCount: Int
    ) {
        lock.lock()
        defer { lock.unlock() }
        // A single document larger than the byte budget is never cached —
        // eviction could not bound memory for it anyway.
        guard inputByteCount <= decodeCacheByteLimit else { return }
        if let existing = cachedDecodesByDigest[digest] {
            cachedDecodeInputBytes -= existing.inputByteCount
            decodeOrder.removeAll { $0 == digest }
        }
        cachedDecodesByDigest[digest] = DigestCachedDecode(
            workspace: workspace,
            normalizationRequiresSave: normalizationRequiresSave,
            inputByteCount: inputByteCount
        )
        decodeOrder.append(digest)
        cachedDecodeInputBytes += inputByteCount
        while cachedDecodesByDigest.count > decodeCacheEntryLimit
            || cachedDecodeInputBytes > decodeCacheByteLimit,
            let oldest = decodeOrder.first
        {
            decodeOrder.removeFirst()
            if let evicted = cachedDecodesByDigest.removeValue(forKey: oldest) {
                cachedDecodeInputBytes -= evicted.inputByteCount
            }
        }
    }

    func metadataKey(for fileURL: URL) throws -> WorkspaceFileDecodeCacheKey {
        let standardizedURL = fileURL.standardizedFileURL
        let values = try standardizedURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let fileSize = values.fileSize,
              let modificationDate = values.contentModificationDate
        else {
            throw CocoaError(.fileReadUnknown)
        }
        return WorkspaceFileDecodeCacheKey(
            standardizedPath: standardizedURL.path,
            fileSize: Int64(fileSize),
            modificationDate: modificationDate
        )
    }

    func claimNormalizationSave(for key: WorkspaceFileDecodeCacheKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !scheduledNormalizationSaveKeys.contains(key) else { return false }
        scheduledNormalizationSaveKeys.insert(key)
        return true
    }

    func isNormalizationSaveClaimed(for key: WorkspaceFileDecodeCacheKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return scheduledNormalizationSaveKeys.contains(key)
    }

    func finishNormalizationSave(for key: WorkspaceFileDecodeCacheKey) {
        lock.lock()
        defer { lock.unlock() }
        scheduledNormalizationSaveKeys.remove(key)
        cachedWorkspacesByKey = cachedWorkspacesByKey.filter { $0.key.standardizedPath != key.standardizedPath }
    }

    func invalidate(url: URL) {
        let standardizedPath = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        cachedWorkspacesByKey = cachedWorkspacesByKey.filter { $0.key.standardizedPath != standardizedPath }
        scheduledNormalizationSaveKeys = scheduledNormalizationSaveKeys.filter { $0.standardizedPath != standardizedPath }
    }

    #if DEBUG
        func removeAllForTesting() {
            lock.lock()
            defer { lock.unlock() }
            cachedWorkspacesByKey.removeAll()
            scheduledNormalizationSaveKeys.removeAll()
            cachedDecodesByDigest.removeAll()
            decodeOrder.removeAll()
            cachedDecodeInputBytes = 0
            decodeCacheHits = 0
            decodeCacheMisses = 0
        }

        func digestDecodeStatsForTesting() -> (
            entries: Int, orderCount: Int, inputBytes: Int, hits: Int, misses: Int
        ) {
            lock.lock()
            defer { lock.unlock() }
            return (
                cachedDecodesByDigest.count,
                decodeOrder.count,
                cachedDecodeInputBytes,
                decodeCacheHits,
                decodeCacheMisses
            )
        }

        func setDecodeCacheLimitsForTesting(maxEntries: Int, maxInputBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            decodeCacheEntryLimit = maxEntries
            decodeCacheByteLimit = maxInputBytes
        }

        func decodeCacheLimitsForTesting() -> (maxEntries: Int, maxInputBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (decodeCacheEntryLimit, decodeCacheByteLimit)
        }

        /// Exercises the existing-key replacement path in `storeDecoded`
        /// deterministically — concurrent cold misses in production can store
        /// the same digest twice, and the accounting must charge it once.
        func storeDecodedForTesting(
            workspace: WorkspaceModel,
            normalizationRequiresSave: Bool,
            digest: String,
            inputByteCount: Int
        ) {
            storeDecoded(
                workspace,
                normalizationRequiresSave: normalizationRequiresSave,
                digest: digest,
                inputByteCount: inputByteCount
            )
        }
    #endif
}
