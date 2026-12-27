import Foundation
import os
import RepoPromptDomainRuntime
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

    private struct FileCachedWorkspace {
        let workspace: WorkspaceModel
        let decodedByteCost: Int
        var accessSequence: UInt64
    }

    private let lock = NSLock()
    private var cachedWorkspacesByKey: [WorkspaceFileDecodeCacheKey: FileCachedWorkspace] = [:]
    private var fileKeyOrder: [WorkspaceFileDecodeCacheKey] = [] // oldest first (LRU)
    private var cachedFileDecodedBytes = 0

    /// The writer already holds this model. Share its synthesized identities with concurrent
    /// readers only for the lifetime of that write, independent of either LRU budget.
    private struct NormalizationSave {
        let id: UUID
        let result: WorkspaceFileCachedLoadResult
    }

    private var normalizationSaves: [WorkspaceFileDecodeCacheKey: NormalizationSave] = [:]

    /// Digest-keyed decode cache: `decodeWorkspace(documentBytes:)` is a pure
    /// function of the input bytes, so identical document payloads (the same
    /// workspace projected into N windows, or a file whose metadata changed but
    /// whose contents did not) decode once process-wide instead of once per
    /// consumer. Entries are LRU-evicted past the entry/input-byte/decoded-byte bounds.
    private struct DigestCachedDecode {
        let workspace: WorkspaceModel
        let normalizationRequiresSave: Bool
        let inputByteCount: Int
        let decodedByteCost: Int
        var accessSequence: UInt64
    }

    private var cachedDecodesByDigest: [String: DigestCachedDecode] = [:]
    private var decodeOrder: [String] = [] // oldest first (LRU)
    private var cachedDecodeInputBytes = 0
    private var cachedDecodeDecodedBytes = 0
    private var nextAccessSequence: UInt64 = 0
    private var decodeCacheEntryLimit = 128
    private var decodeCacheByteLimit = 64 * 1024 * 1024
    private var decodeCacheDecodedByteLimit = 32 * 1024 * 1024
    private var decodeCacheHits = 0
    private var decodeCacheMisses = 0

    private init() {}

    /// Estimates the retained Swift heap cost of a decoded `WorkspaceModel`,
    /// accounting for compose/stashed tabs, prompts, presets, and selection slice maps
    /// rather than only raw JSON input byte size.
    static func estimatedDecodedHeapBytes(
        for workspace: WorkspaceModel,
        inputByteCount: Int? = nil
    ) -> Int {
        func tabCost(_ tab: ComposeTabState) -> Int {
            var bytes = 512
            bytes += tab.name.utf8.count
            bytes += tab.promptText.utf8.count
            bytes += tab.contextOverrides.overridePromptText.utf8.count
            bytes += tab.selection.selectedPaths.reduce(0) { $0 + $1.utf8.count + 48 }
            bytes += tab.selection.manualCodemapPaths.reduce(0) { $0 + $1.utf8.count + 48 }
            for (path, ranges) in tab.selection.slices {
                bytes += path.utf8.count + 128 + ranges.count * 32 + 64
            }
            bytes += tab.expandedFolders.reduce(0) { $0 + $1.utf8.count + 48 }
            bytes += tab.selectedMetaPromptIDs.count * 16
            return bytes
        }

        var total = 1024
        total += workspace.name.utf8.count
        total += workspace.currentPromptText?.utf8.count ?? 0
        total += workspace.repoPaths.reduce(0) { $0 + $1.utf8.count + 48 }
        for tab in workspace.composeTabs {
            total += tabCost(tab)
        }
        for stashed in workspace.stashedTabs {
            total += 64 + tabCost(stashed.tab)
        }
        for preset in workspace.presets {
            total += 256
            total += preset.name.utf8.count
            total += preset.selectedFilePaths.reduce(0) { $0 + $1.utf8.count + 48 }
            total += preset.expandedFolders.reduce(0) { $0 + $1.utf8.count + 48 }
            total += preset.selectedPromptIDs.count * 16
        }
        return max(total, inputByteCount ?? 0)
    }

    private func cachedLoadLocked(for key: WorkspaceFileDecodeCacheKey) -> WorkspaceFileCachedLoadResult? {
        if let pending = normalizationSaves[key] {
            return pending.result
        }
        guard var cached = cachedWorkspacesByKey[key] else { return nil }
        cached.accessSequence = nextAccessSequenceLocked()
        cachedWorkspacesByKey[key] = cached
        fileKeyOrder.removeAll { $0 == key }
        fileKeyOrder.append(key)
        return cacheHit(for: key, workspace: cached.workspace)
    }

    private func cacheHit(for key: WorkspaceFileDecodeCacheKey, workspace: WorkspaceModel) -> WorkspaceFileCachedLoadResult {
        WorkspaceFileCachedLoadResult(
            workspace: workspace,
            cacheHit: true,
            composeTabsNormalized: workspace.normalizationRequiresSave,
            cacheKey: key
        )
    }

    func loadWorkspace(at fileURL: URL) throws -> WorkspaceFileCachedLoadResult {
        let keyBeforeRead = try metadataKey(for: fileURL)
        if let hit = lock.withLock({ cachedLoadLocked(for: keyBeforeRead) }) {
            return hit
        }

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
            let decodedByteCost = Self.estimatedDecodedHeapBytes(
                for: workspace,
                inputByteCount: data.count
            )
            lock.lock()
            defer { lock.unlock() }
            // A competing reader may have claimed the save during decoding.
            if let hit = cachedLoadLocked(for: keyBeforeRead) {
                return hit
            }
            pruneSupersededFileKeysLocked(
                standardizedPath: keyBeforeRead.standardizedPath,
                keeping: keyBeforeRead
            )
            if decodeCacheEntryLimit > 0, decodedByteCost <= decodeCacheDecodedByteLimit {
                removeFileEntryLocked(for: keyBeforeRead)
                cachedWorkspacesByKey[keyBeforeRead] = FileCachedWorkspace(
                    workspace: workspace,
                    decodedByteCost: decodedByteCost,
                    accessSequence: nextAccessSequenceLocked()
                )
                fileKeyOrder.append(keyBeforeRead)
                cachedFileDecodedBytes += decodedByteCost
                evictCombinedLocked()
            }
        }

        return WorkspaceFileCachedLoadResult(
            workspace: workspace,
            cacheHit: false,
            composeTabsNormalized: normalizationRequiresSave,
            cacheKey: keyBeforeRead
        )
    }

    static func decodeWorkspace(
        documentBytes: Data,
        knownDigest: String? = nil
    ) throws -> (workspace: WorkspaceModel, normalizationRequiresSave: Bool) {
        let digest = knownDigest ?? DomainContentDigest.sha256(documentBytes)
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
        guard var hit = cachedDecodesByDigest[digest] else {
            decodeCacheMisses += 1
            return nil
        }
        decodeCacheHits += 1
        hit.accessSequence = nextAccessSequenceLocked()
        cachedDecodesByDigest[digest] = hit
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
        let decodedByteCost = Self.estimatedDecodedHeapBytes(
            for: workspace,
            inputByteCount: inputByteCount
        )
        lock.lock()
        defer { lock.unlock() }
        // A single document larger than the input or decoded byte budget is never cached —
        // eviction could not bound memory for it anyway.
        guard decodeCacheEntryLimit > 0,
              inputByteCount <= decodeCacheByteLimit,
              decodedByteCost <= decodeCacheDecodedByteLimit
        else { return }
        removeDigestEntryLocked(for: digest)
        cachedDecodesByDigest[digest] = DigestCachedDecode(
            workspace: workspace,
            normalizationRequiresSave: normalizationRequiresSave,
            inputByteCount: inputByteCount,
            decodedByteCost: decodedByteCost,
            accessSequence: nextAccessSequenceLocked()
        )
        decodeOrder.append(digest)
        cachedDecodeInputBytes += inputByteCount
        cachedDecodeDecodedBytes += decodedByteCost
        evictCombinedLocked()
    }

    private func nextAccessSequenceLocked() -> UInt64 {
        nextAccessSequence &+= 1
        return nextAccessSequence
    }

    private func removeFileEntryLocked(for key: WorkspaceFileDecodeCacheKey) {
        guard let removed = cachedWorkspacesByKey.removeValue(forKey: key) else { return }
        cachedFileDecodedBytes -= removed.decodedByteCost
        fileKeyOrder.removeAll { $0 == key }
    }

    private func removeDigestEntryLocked(for digest: String) {
        guard let removed = cachedDecodesByDigest.removeValue(forKey: digest) else { return }
        cachedDecodeInputBytes -= removed.inputByteCount
        cachedDecodeDecodedBytes -= removed.decodedByteCost
        decodeOrder.removeAll { $0 == digest }
    }

    private func pruneSupersededFileKeysLocked(
        standardizedPath: String,
        keeping currentKey: WorkspaceFileDecodeCacheKey?
    ) {
        let staleKeys = cachedWorkspacesByKey.keys.filter {
            $0.standardizedPath == standardizedPath && $0 != currentKey
        }
        for staleKey in staleKeys {
            removeFileEntryLocked(for: staleKey)
        }
    }

    private func evictCombinedLocked() {
        while cachedDecodeInputBytes > decodeCacheByteLimit,
              let oldestDigest = decodeOrder.first
        {
            removeDigestEntryLocked(for: oldestDigest)
        }
        while cachedWorkspacesByKey.count + cachedDecodesByDigest.count > decodeCacheEntryLimit
            || cachedFileDecodedBytes + cachedDecodeDecodedBytes > decodeCacheDecodedByteLimit
        {
            let candidateFileKey = fileKeyOrder.first
            let candidateDigest = decodeOrder.first
            switch (candidateFileKey, candidateDigest) {
            case let (fileKey?, digest?):
                let fileSeq = cachedWorkspacesByKey[fileKey]?.accessSequence ?? 0
                let digestSeq = cachedDecodesByDigest[digest]?.accessSequence ?? 0
                if fileSeq <= digestSeq {
                    removeFileEntryLocked(for: fileKey)
                } else {
                    removeDigestEntryLocked(for: digest)
                }
            case let (fileKey?, nil):
                removeFileEntryLocked(for: fileKey)
            case let (nil, digest?):
                removeDigestEntryLocked(for: digest)
            case (nil, nil):
                return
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

    /// If both readers finished decoding before either claimed the save, the later
    /// reader must adopt the same tab identities that the first reader will persist.
    func claimNormalizationSave(for candidate: inout WorkspaceFileCachedLoadResult) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        let key = candidate.cacheKey
        if let winner = normalizationSaves[key] {
            candidate = winner.result
            return nil
        }
        let id = UUID()
        normalizationSaves[key] = NormalizationSave(id: id, result: cacheHit(for: key, workspace: candidate.workspace))
        removeFileEntryLocked(for: key)
        return id
    }

    func isNormalizationSaveClaimed(for key: WorkspaceFileDecodeCacheKey, claimID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return normalizationSaves[key]?.id == claimID
    }

    func finishNormalizationSave(for key: WorkspaceFileDecodeCacheKey, claimID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard normalizationSaves[key]?.id == claimID else { return }
        normalizationSaves[key] = nil
    }

    func invalidate(url: URL) {
        let standardizedPath = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        pruneSupersededFileKeysLocked(standardizedPath: standardizedPath, keeping: nil)
        normalizationSaves = normalizationSaves.filter { $0.key.standardizedPath != standardizedPath }
    }

    #if DEBUG
        func removeAllForTesting() {
            lock.lock()
            defer { lock.unlock() }
            cachedWorkspacesByKey.removeAll()
            fileKeyOrder.removeAll()
            cachedFileDecodedBytes = 0
            normalizationSaves.removeAll()
            cachedDecodesByDigest.removeAll()
            decodeOrder.removeAll()
            cachedDecodeInputBytes = 0
            cachedDecodeDecodedBytes = 0
            nextAccessSequence = 0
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

        func fileCacheStatsForTesting() -> (
            entries: Int, orderCount: Int, decodedBytes: Int
        ) {
            lock.lock()
            defer { lock.unlock() }
            return (
                cachedWorkspacesByKey.count,
                fileKeyOrder.count,
                cachedFileDecodedBytes
            )
        }

        func combinedDecodedBytesForTesting() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return cachedFileDecodedBytes + cachedDecodeDecodedBytes
        }

        func setDecodeCacheLimitsForTesting(maxEntries: Int, maxInputBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            decodeCacheEntryLimit = maxEntries
            decodeCacheByteLimit = maxInputBytes
            evictCombinedLocked()
        }

        func decodeCacheLimitsForTesting() -> (maxEntries: Int, maxInputBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (decodeCacheEntryLimit, decodeCacheByteLimit)
        }

        func setDecodedByteLimitForTesting(_ maxDecodedBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            decodeCacheDecodedByteLimit = maxDecodedBytes
            evictCombinedLocked()
        }

        func decodedByteLimitForTesting() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return decodeCacheDecodedByteLimit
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
