import CryptoKit
import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem

/// Stable workspace file identity for incremental token accounting.
package struct TokenAccountingFileIdentity: Hashable {
    package let rootID: UUID
    package let fileID: UUID
    package let standardizedRelativePath: String

    package init(
        rootID: UUID,
        fileID: UUID,
        standardizedRelativePath: String
    ) {
        self.rootID = rootID
        self.fileID = fileID
        self.standardizedRelativePath = standardizedRelativePath
    }
}

/// Content digest used together with `TokenAccountingFileIdentity` to key incremental token counts.
package struct TokenAccountingContentHash: Hashable {
    package let sha256: Data

    package init(sha256: Data) {
        self.sha256 = sha256
    }

    package static func hash(of content: String) -> Self {
        Self(sha256: Data(SHA256.hash(data: Data(content.utf8))))
    }
}

/// Composite `(fileIdentity, contentHash)` cache key for incremental token counting.
package struct TokenAccountingKey: Hashable {
    package let fileIdentity: TokenAccountingFileIdentity
    package let contentHash: TokenAccountingContentHash

    package init(
        fileIdentity: TokenAccountingFileIdentity,
        contentHash: TokenAccountingContentHash
    ) {
        self.fileIdentity = fileIdentity
        self.contentHash = contentHash
    }
}

/// Execution priority for token counting work.
/// Explicit foreground requests preserve caller priority; background/prefetch work runs at `.utility`.
package enum TokenAccountingPriority: Equatable {
    case demand
    case background

    var detachedTaskPriority: TaskPriority {
        switch self {
        case .demand: Task.currentPriority
        case .background: .utility
        }
    }
}

/// Immutable token-count output published by `TokenAccountingActor`.
package struct TokenAccountingCountResult: Equatable {
    package let fileIdentity: TokenAccountingFileIdentity
    package let contentHash: TokenAccountingContentHash
    package let tokenCount: Int
    package let utf8ByteCount: Int
    package let invalidationEpoch: UInt64
    package let cacheHit: Bool

    package init(
        fileIdentity: TokenAccountingFileIdentity,
        contentHash: TokenAccountingContentHash,
        tokenCount: Int,
        utf8ByteCount: Int,
        invalidationEpoch: UInt64,
        cacheHit: Bool
    ) {
        self.fileIdentity = fileIdentity
        self.contentHash = contentHash
        self.tokenCount = tokenCount
        self.utf8ByteCount = utf8ByteCount
        self.invalidationEpoch = invalidationEpoch
        self.cacheHit = cacheHit
    }
}

/// Outcome of a token-counting request after post-count currentness revalidation.
package enum TokenAccountingDisposition: Equatable {
    case ready(TokenAccountingCountResult)
    case stale
}

/// Input item for bounded concurrent batch token counting.
package struct TokenAccountingBatchItem {
    package let fileIdentity: TokenAccountingFileIdentity
    package let content: String
    package let invalidationEpoch: UInt64

    package init(
        fileIdentity: TokenAccountingFileIdentity,
        content: String,
        invalidationEpoch: UInt64
    ) {
        self.fileIdentity = fileIdentity
        self.content = content
        self.invalidationEpoch = invalidationEpoch
    }
}

/// Isolated background actor for incremental file token counting keyed by `(fileIdentity, contentHash)`.
///
/// Hashing and token estimation always execute off-actor so neither `WorkspaceFileContextStore` nor
/// `TokenAccountingActor` holds an actor mailbox during CPU work. Results are revalidated against
/// per-file invalidation epochs and per-root generations before publication so stale counts are
/// discarded and never cached.
package actor TokenAccountingActor {
    #if DEBUG
        package struct DebugSnapshot: Equatable {
            package let cachedEntryCount: Int
            package let cacheHitCount: Int
            package let cacheMissCount: Int
            package let staleDiscardCount: Int
            package let activeBackgroundTaskCount: Int
        }
    #endif

    private struct CachedEntry {
        let contentHash: TokenAccountingContentHash
        let tokenCount: Int
        let utf8ByteCount: Int
        let invalidationEpoch: UInt64
        var accessOrdinal: UInt64
    }

    private struct BackgroundFlight {
        let id: UUID
        let rootID: UUID
        let task: Task<TokenAccountingDisposition, Never>
    }

    private let maxEntryCount: Int
    private let defaultBatchConcurrency: Int
    private let counter: @Sendable (String) async throws -> Int

    private var entriesByIdentity: [TokenAccountingFileIdentity: CachedEntry] = [:]
    private var minimumValidEpochByFileID: [UUID: UInt64] = [:]
    private var rootGenerationByRootID: [UUID: UInt64] = [:]
    private var nextAccessOrdinal: UInt64 = 0
    private var backgroundFlightsByFileID: [UUID: BackgroundFlight] = [:]

    #if DEBUG
        private var cacheHitCount = 0
        private var cacheMissCount = 0
        private var staleDiscardCount = 0
    #endif

    package init(
        maxEntryCount: Int = 8192,
        defaultBatchConcurrency: Int = HostResourceCapacity.baseline.cpu,
        counter: @escaping @Sendable (String) async throws -> Int = { text in
            TokenCalculationService.estimateTokens(for: text)
        }
    ) {
        precondition(maxEntryCount > 0)
        precondition(defaultBatchConcurrency > 0)
        self.maxEntryCount = maxEntryCount
        self.defaultBatchConcurrency = defaultBatchConcurrency
        self.counter = counter
    }

    /// Returns the currently cached count for `fileIdentity` (optionally requiring an exact `contentHash`),
    /// or `nil` if absent or superseded by a newer invalidation epoch.
    package func cachedTokenCount(
        for fileIdentity: TokenAccountingFileIdentity,
        contentHash: TokenAccountingContentHash? = nil,
        minimumInvalidationEpoch: UInt64 = 0
    ) -> TokenAccountingCountResult? {
        guard var entry = entriesByIdentity[fileIdentity] else { return nil }
        let floorEpoch = max(minimumInvalidationEpoch, minimumValidEpochByFileID[fileIdentity.fileID] ?? 0)
        guard entry.invalidationEpoch >= floorEpoch else {
            entriesByIdentity.removeValue(forKey: fileIdentity)
            return nil
        }
        if let contentHash, entry.contentHash != contentHash {
            return nil
        }
        nextAccessOrdinal &+= 1
        entry.accessOrdinal = nextAccessOrdinal
        entriesByIdentity[fileIdentity] = entry
        return TokenAccountingCountResult(
            fileIdentity: fileIdentity,
            contentHash: entry.contentHash,
            tokenCount: entry.tokenCount,
            utf8ByteCount: entry.utf8ByteCount,
            invalidationEpoch: entry.invalidationEpoch,
            cacheHit: true
        )
    }

    /// Counts tokens for `content` off-actor, reusing a cached result when `(fileIdentity, contentHash)`
    /// matches and the invalidation epoch/root generation remain current.
    ///
    /// If the file or root is invalidated while counting is in flight, the computed result is discarded
    /// without being published into the cache and `.stale` is returned.
    package func countTokens(
        for fileIdentity: TokenAccountingFileIdentity,
        content: String,
        invalidationEpoch: UInt64 = 0,
        priority: TokenAccountingPriority = .demand
    ) async throws -> TokenAccountingDisposition {
        try Task.checkCancellation()
        guard let capturedRootGeneration = captureCurrentRootGenerationIfValid(
            fileIdentity: fileIdentity,
            invalidationEpoch: invalidationEpoch
        ) else {
            recordStaleDiscard()
            return .stale
        }

        let taskPriority = priority.detachedTaskPriority
        let hashTask = Task.detached(priority: taskPriority) { () -> (TokenAccountingContentHash, Int) in
            (TokenAccountingContentHash.hash(of: content), content.utf8.count)
        }
        let (contentHash, utf8ByteCount) = await withTaskCancellationHandler {
            await hashTask.value
        } onCancel: {
            hashTask.cancel()
        }
        try Task.checkCancellation()

        guard isCurrent(
            fileIdentity: fileIdentity,
            invalidationEpoch: invalidationEpoch,
            expectedRootGeneration: capturedRootGeneration
        ) else {
            recordStaleDiscard()
            return .stale
        }

        if let cached = lookupMatchingCacheEntry(
            fileIdentity: fileIdentity,
            contentHash: contentHash,
            invalidationEpoch: invalidationEpoch
        ) {
            return .ready(cached)
        }

        #if DEBUG
            cacheMissCount += 1
        #endif

        let counter = counter
        let countTask = Task.detached(priority: taskPriority) { () async throws -> Int in
            if priority == .background {
                let hostLease = try await HostResourceBudget.shared.acquire(.cpu, background: true)
                defer { hostLease.release() }
                try Task.checkCancellation()
                return try await counter(content)
            }
            try Task.checkCancellation()
            return try await counter(content)
        }
        let computedTokens = try await withTaskCancellationHandler {
            try await countTask.value
        } onCancel: {
            countTask.cancel()
        }
        try Task.checkCancellation()

        return publishCountIfCurrent(
            fileIdentity: fileIdentity,
            contentHash: contentHash,
            tokenCount: computedTokens,
            utf8ByteCount: utf8ByteCount,
            invalidationEpoch: invalidationEpoch,
            expectedRootGeneration: capturedRootGeneration
        )
    }

    /// Counts a batch of immutable file snapshots with bounded off-actor concurrency.
    package func countBatch(
        _ items: [TokenAccountingBatchItem],
        priority: TokenAccountingPriority = .demand,
        maxConcurrency: Int? = nil
    ) async throws -> [UUID: TokenAccountingDisposition] {
        guard !items.isEmpty else { return [:] }
        try Task.checkCancellation()
        let concurrencyLimit = max(1, min(items.count, maxConcurrency ?? defaultBatchConcurrency))

        return try await withThrowingTaskGroup(
            of: (UUID, TokenAccountingDisposition).self,
            returning: [UUID: TokenAccountingDisposition].self
        ) { group in
            var results: [UUID: TokenAccountingDisposition] = [:]
            results.reserveCapacity(items.count)
            var nextIndex = 0

            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < items.count else { return }
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    let disposition = try await self.countTokens(
                        for: item.fileIdentity,
                        content: item.content,
                        invalidationEpoch: item.invalidationEpoch,
                        priority: priority
                    )
                    return (item.fileIdentity.fileID, disposition)
                }
            }

            for _ in 0 ..< concurrencyLimit {
                enqueueNext()
            }

            while let (fileID, disposition) = try await group.next() {
                results[fileID] = disposition
                if Task.isCancelled {
                    group.cancelAll()
                    throw CancellationError()
                }
                enqueueNext()
            }
            return results
        }
    }

    /// Schedules background `.utility` token counting for `fileIdentity`, cancelling any superseded
    /// background count for the same file.
    @discardableResult
    package func scheduleBackgroundCount(
        for fileIdentity: TokenAccountingFileIdentity,
        content: String,
        invalidationEpoch: UInt64
    ) -> Task<TokenAccountingDisposition, Never> {
        backgroundFlightsByFileID.removeValue(forKey: fileIdentity.fileID)?.task.cancel()
        let flightID = UUID()
        let task = Task<TokenAccountingDisposition, Never>(priority: .utility) { [weak self] in
            guard let self else { return .stale }
            let result: TokenAccountingDisposition
            do {
                result = try await countTokens(
                    for: fileIdentity,
                    content: content,
                    invalidationEpoch: invalidationEpoch,
                    priority: .background
                )
            } catch {
                result = .stale
            }
            await finishBackgroundFlight(fileID: fileIdentity.fileID, flightID: flightID)
            return result
        }
        backgroundFlightsByFileID[fileIdentity.fileID] = BackgroundFlight(
            id: flightID,
            rootID: fileIdentity.rootID,
            task: task
        )
        return task
    }

    /// Invalidates cached token counts for a single file through `invalidationEpoch` and cancels any
    /// in-flight background count for that file.
    package func invalidate(
        _ fileIdentity: TokenAccountingFileIdentity,
        through invalidationEpoch: UInt64
    ) {
        let nextFloor = max(minimumValidEpochByFileID[fileIdentity.fileID] ?? 0, invalidationEpoch)
        minimumValidEpochByFileID[fileIdentity.fileID] = nextFloor
        entriesByIdentity.removeValue(forKey: fileIdentity)
        backgroundFlightsByFileID.removeValue(forKey: fileIdentity.fileID)?.task.cancel()
    }

    /// Applies a batched file-content invalidation emitted by `WorkspaceFileContextStore`.
    func invalidate(_ batch: WorkspaceSearchContentInvalidationBatch) {
        guard !batch.isEmpty else { return }
        for (key, epoch) in batch.maximumEpochsByKey {
            let identity = TokenAccountingFileIdentity(
                rootID: key.rootID,
                fileID: key.fileID,
                standardizedRelativePath: key.standardizedRelativePath
            )
            invalidate(identity, through: epoch)
        }
    }

    /// Invalidates all cached counts and cancels all background count tasks belonging to `rootID`.
    package func invalidate(rootID: UUID) {
        rootGenerationByRootID[rootID] = (rootGenerationByRootID[rootID] ?? 0) &+ 1
        let removedIdentities = entriesByIdentity.keys.filter { $0.rootID == rootID }
        for identity in removedIdentities {
            entriesByIdentity.removeValue(forKey: identity)
            minimumValidEpochByFileID.removeValue(forKey: identity.fileID)
        }
        let cancelledFileIDs = backgroundFlightsByFileID.compactMap { fileID, flight in
            flight.rootID == rootID ? fileID : nil
        }
        for fileID in cancelledFileIDs {
            backgroundFlightsByFileID.removeValue(forKey: fileID)?.task.cancel()
        }
    }

    /// Clears all cached token counts and cancels all background count tasks across all roots.
    package func clear() {
        for rootID in Set(entriesByIdentity.keys.map(\.rootID)).union(rootGenerationByRootID.keys) {
            rootGenerationByRootID[rootID] = (rootGenerationByRootID[rootID] ?? 0) &+ 1
        }
        entriesByIdentity.removeAll()
        for flight in backgroundFlightsByFileID.values {
            flight.task.cancel()
        }
        backgroundFlightsByFileID.removeAll()
    }

    #if DEBUG
        package func debugSnapshot() -> DebugSnapshot {
            DebugSnapshot(
                cachedEntryCount: entriesByIdentity.count,
                cacheHitCount: cacheHitCount,
                cacheMissCount: cacheMissCount,
                staleDiscardCount: staleDiscardCount,
                activeBackgroundTaskCount: backgroundFlightsByFileID.count
            )
        }
    #endif

    private func finishBackgroundFlight(fileID: UUID, flightID: UUID) {
        guard backgroundFlightsByFileID[fileID]?.id == flightID else { return }
        backgroundFlightsByFileID.removeValue(forKey: fileID)
    }

    private func captureCurrentRootGenerationIfValid(
        fileIdentity: TokenAccountingFileIdentity,
        invalidationEpoch: UInt64
    ) -> UInt64? {
        let floorEpoch = minimumValidEpochByFileID[fileIdentity.fileID] ?? 0
        guard invalidationEpoch >= floorEpoch else { return nil }
        return rootGenerationByRootID[fileIdentity.rootID] ?? 0
    }

    private func isCurrent(
        fileIdentity: TokenAccountingFileIdentity,
        invalidationEpoch: UInt64,
        expectedRootGeneration: UInt64
    ) -> Bool {
        let floorEpoch = minimumValidEpochByFileID[fileIdentity.fileID] ?? 0
        let currentRootGeneration = rootGenerationByRootID[fileIdentity.rootID] ?? 0
        return invalidationEpoch >= floorEpoch && currentRootGeneration == expectedRootGeneration
    }

    private func lookupMatchingCacheEntry(
        fileIdentity: TokenAccountingFileIdentity,
        contentHash: TokenAccountingContentHash,
        invalidationEpoch: UInt64
    ) -> TokenAccountingCountResult? {
        guard var cached = entriesByIdentity[fileIdentity],
              cached.contentHash == contentHash,
              cached.invalidationEpoch <= invalidationEpoch
        else { return nil }
        nextAccessOrdinal &+= 1
        cached.accessOrdinal = nextAccessOrdinal
        entriesByIdentity[fileIdentity] = cached
        #if DEBUG
            cacheHitCount += 1
        #endif
        return TokenAccountingCountResult(
            fileIdentity: fileIdentity,
            contentHash: cached.contentHash,
            tokenCount: cached.tokenCount,
            utf8ByteCount: cached.utf8ByteCount,
            invalidationEpoch: invalidationEpoch,
            cacheHit: true
        )
    }

    private func publishCountIfCurrent(
        fileIdentity: TokenAccountingFileIdentity,
        contentHash: TokenAccountingContentHash,
        tokenCount: Int,
        utf8ByteCount: Int,
        invalidationEpoch: UInt64,
        expectedRootGeneration: UInt64
    ) -> TokenAccountingDisposition {
        guard !Task.isCancelled,
              isCurrent(
                  fileIdentity: fileIdentity,
                  invalidationEpoch: invalidationEpoch,
                  expectedRootGeneration: expectedRootGeneration
              )
        else {
            recordStaleDiscard()
            return .stale
        }

        nextAccessOrdinal &+= 1
        entriesByIdentity[fileIdentity] = CachedEntry(
            contentHash: contentHash,
            tokenCount: tokenCount,
            utf8ByteCount: utf8ByteCount,
            invalidationEpoch: invalidationEpoch,
            accessOrdinal: nextAccessOrdinal
        )
        evictIfNeeded()
        return .ready(TokenAccountingCountResult(
            fileIdentity: fileIdentity,
            contentHash: contentHash,
            tokenCount: tokenCount,
            utf8ByteCount: utf8ByteCount,
            invalidationEpoch: invalidationEpoch,
            cacheHit: false
        ))
    }

    private func evictIfNeeded() {
        while entriesByIdentity.count > maxEntryCount {
            guard let oldestKey = entriesByIdentity.min(by: { $0.value.accessOrdinal < $1.value.accessOrdinal })?.key else {
                break
            }
            entriesByIdentity.removeValue(forKey: oldestKey)
        }
    }

    private func recordStaleDiscard() {
        #if DEBUG
            staleDiscardCount += 1
        #endif
    }
}
