import CoreFoundation
import CoreServices
import Foundation

#if DEBUG
    package extension FileSystemService {
        // MARK: - Testing Support

        /// Test-only method to get current state
        func getTestState() -> (visitedPaths: Set<String>, visitedItems: [String: Bool]) {
            let state = visitedInventory.materializedStateForTesting()
            return (state.paths, state.items)
        }

        func cachedPathComponentsKeysForTesting() -> Set<String> {
            pathCompsCache.cachedPathsForTesting
        }

        @discardableResult
        func acceptWatcherPayloadForTesting(
            _ events: [(absolutePath: String, flags: FSEventStreamEventFlags, eventId: FSEventStreamEventId)],
            scheduleDrain: Bool = true
        ) -> FileSystemWatcherIngressMailbox.Watermark? {
            watcherIngressMailbox.startAccepting(for: watcherIngressGeneration)
            let payload = FSEventCallbackPayload(
                entries: events.map { event in
                    FSEventCallbackEntry(path: event.absolutePath, flags: event.flags, id: event.eventId)
                }
            )
            let filterResult = watcherEarlyFilter.filter(payload)
            guard let retainedPayload = filterResult.payload else { return nil }
            let drain: (@Sendable () async -> Void)? = if scheduleDrain {
                { [weak self] in await self?.drainAcceptedWatcherIngressMailbox() }
            } else {
                nil
            }
            return watcherIngressMailbox.accept(
                retainedPayload,
                ingressGeneration: watcherIngressGeneration,
                lifecycleCorrelation: nil,
                scheduleDrain: drain
            )
        }

        func watcherIngressGenerationForTesting() -> UInt64 {
            watcherIngressGeneration
        }

        func fseventStreamGenerationForTesting() -> UInt64 {
            fseventStreamGeneration
        }

        func publicationStateForTesting() -> (
            lastServicePublicationSequence: UInt64,
            lastPublishedWatcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark
        ) {
            (lastServicePublicationSequence, lastPublishedWatcherAcceptedWatermark)
        }

        func setWatcherActivationFailureForTesting(_ failurePoint: WatcherActivationFailurePoint?) {
            watcherActivationFailurePointForTesting = failurePoint
        }

        func setFolderScanFailureCountForTesting(_ count: Int, folder: String) {
            if count > 0 {
                folderScanFailuresRemainingForTesting[folder] = count
            } else {
                folderScanFailuresRemainingForTesting.removeValue(forKey: folder)
            }
        }

        func setContentReadChunkHandlerForTesting(
            _ handler: (@Sendable (String) async -> Void)?
        ) {
            contentReadChunkHandler = handler
        }

        func setContentPhysicalReadHandlerForTesting(
            _ handler: (@Sendable () throws -> Void)?
        ) {
            contentPhysicalReadHandler = handler
        }

        func setContentReadCacheCommitHandlerForTesting(
            _ handler: (@Sendable () async -> Void)?
        ) {
            contentReadCacheCommitHandler = handler
        }

        func setCachedSearchContentWatcherActiveOverrideForTesting(_ isActive: Bool?) {
            cachedSearchContentWatcherActiveOverrideForTesting = isActive
        }

        func setParallelFolderEnumerationHookForTesting(
            _ handler: (@Sendable (String) async throws -> Void)?
        ) {
            parallelFolderEnumerationHookForTesting = handler
        }

        func cachedEncodingForTesting(relativePath: String) -> String.Encoding? {
            encodingMap[relativePath]
        }

        func advanceContentReadCacheRevisionForTesting() {
            contentReadCacheRevision &+= 1
        }

        func isWatchingForChangesForTesting() -> Bool {
            fseventStreamRef != nil
        }

        func watcherStateForTesting() -> (
            pendingRawEventCount: Int,
            hasPendingOverflowRescan: Bool,
            overflowChangedIgnoreDirs: Set<String>,
            pendingScanTargets: [String: FSEventStreamEventId],
            pendingQuietFolderScanTargets: Set<String>,
            dirtyRecoveryScanTargets: Set<String>,
            recoveryScanFailureCountByFolder: [String: Int],
            lastScannedEventIdByFolder: [String: FSEventStreamEventId],
            lastVerifiedAtByFolder: [String: TimeInterval],
            fileEventCountSinceLastScan: [String: Int]
        ) {
            (
                pendingFSEvents.count,
                hasPendingOverflowRescan,
                overflowChangedIgnoreDirs,
                pendingScanTargets,
                pendingQuietFolderScanTargets,
                dirtyRecoveryScanTargets,
                recoveryScanFailureCountByFolder,
                lastScannedEventIdByFolder,
                lastVerifiedAtByFolder,
                fileEventCountSinceLastScan
            )
        }

        nonisolated static var ignoreCacheCapacityForTesting: Int {
            ignoreCacheCapacity
        }

        /// Public wrapper for scanOneLevelAndDiff for testing
        func scanOneLevelAndDiff(relativeFolderPath: String) async throws -> [FileSystemDelta] {
            try await scanOneLevelAndDiff(relativeFolderPath)
        }
    }
#endif
