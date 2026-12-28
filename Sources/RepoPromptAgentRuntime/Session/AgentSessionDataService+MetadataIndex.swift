import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared

package extension AgentSessionDataService {
    // MARK: - Metadata Index Helpers

    func canonicalMetadataFolderKey(_ folder: URL) -> URL {
        folder.standardizedFileURL
    }

    func metadataIndexFileURL(forAgentSessionsFolder folder: URL) -> URL {
        folder.appendingPathComponent("AgentSessionIndex.json")
    }

    func agentSessionFileURL(id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(agentSessionFilename(for: id))
    }

    func agentSessionID(fromFilename filename: String) -> UUID? {
        guard filename.hasPrefix("AgentSession-"), filename.hasSuffix(".json") else { return nil }
        let prefixLength = "AgentSession-".count
        let suffixLength = ".json".count
        guard filename.count > prefixLength + suffixLength else { return nil }
        let start = filename.index(filename.startIndex, offsetBy: prefixLength)
        let end = filename.index(filename.endIndex, offsetBy: -suffixLength)
        return UUID(uuidString: String(filename[start ..< end]))
    }

    /// Returns only a canonical, real session file directly under `folder`.
    /// The metadata index is not an authority for this path: callers must discover the URL from the
    /// folder scan, then validate the filename, filesystem object, canonical parent, and decoded ID.
    func canonicalAgentSessionFile(
        _ fileURL: URL,
        in folder: URL
    ) -> (fileURL: URL, sessionID: UUID)? {
        let standardizedFolder = folder.standardizedFileURL
        let standardizedFile = fileURL.standardizedFileURL
        guard standardizedFile.deletingLastPathComponent().path == standardizedFolder.path,
              let sessionID = agentSessionID(fromFilename: standardizedFile.lastPathComponent),
              standardizedFile.lastPathComponent == agentSessionFilename(for: sessionID),
              isRealDirectory(at: standardizedFolder),
              isRegularFileWithoutSymlinks(at: standardizedFile)
        else {
            return nil
        }

        let canonicalFolder = standardizedFolder.resolvingSymlinksInPath().standardizedFileURL
        let canonicalFile = standardizedFile.resolvingSymlinksInPath().standardizedFileURL
        guard canonicalFile.deletingLastPathComponent().path == canonicalFolder.path,
              canonicalFile.lastPathComponent == standardizedFile.lastPathComponent
        else {
            return nil
        }
        return (standardizedFile, sessionID)
    }

    func isRealDirectory(at url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    func isRegularFileWithoutSymlinks(at url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFREG
    }

    func metadataResourceValues(for fileURL: URL) -> (size: Int64?, modified: Date?) {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map(Int64.init)
        return (size, values?.contentModificationDate)
    }

    func metadataRecord(from session: AgentSession, fileURL: URL) -> AgentSessionMetadataRecord {
        let values = metadataResourceValues(for: fileURL)
        return AgentSessionMetadataRecord.record(
            from: session,
            fileURL: fileURL,
            observedFileSize: values.size,
            observedFileModificationDate: values.modified
        )
    }

    /// A custom folder can be reused for a different workspace while a timer is waiting.
    func bindMetadataLocation(_ location: WorkspaceSessionLocation, folder: URL) {
        let key = canonicalMetadataFolderKey(folder)
        guard metadataLocationsByFolder[key] != location else { return }
        if metadataLocationsByFolder[key] != nil || metadataIndexCacheByFolder[key] != nil {
            invalidateMetadataIndexCache(forFolderKey: key)
            metadataIndexReconciliationTasksByFolder.removeValue(forKey: key)?.task.cancel()
            metadataIndexReconciledThisProcess.remove(key)
        }
        metadataLocationsByFolder[key] = location
    }

    private func validateMetadataLocation(_ location: WorkspaceSessionLocation?, key: URL) throws {
        guard metadataLocationsByFolder[key] == location else { throw WorkspaceSessionLocation.Failure.unavailable }
        do {
            try location?.validate(folder: "AgentSessions")
        } catch {
            invalidateMetadataIndexCache(forFolderKey: key)
            metadataIndexReconciledThisProcess.remove(key)
            throw error
        }
    }

    func invalidateMetadataIndexCache(forFolderKey key: URL) {
        metadataIndexReadEpochByFolder[key, default: 0] &+= 1
        metadataIndexWriteEpochByFolder[key, default: 0] &+= 1
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        metadataIndexCacheByFolder.removeValue(forKey: key)
        metadataIndexSortedFolders.remove(key)
        metadataIndexDiskReadStatesByFolder.removeValue(forKey: key)
        metadataIndexLatestWriteTasksByFolder.removeValue(forKey: key)
    }

    func readMetadataIndexIfAvailable(folder: URL, preferCache: Bool = true) async -> AgentSessionMetadataIndex? {
        #if DEBUG
            let readStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let key = canonicalMetadataFolderKey(folder)
        if preferCache, let cached = metadataIndexCacheByFolder[key] {
            guard cached.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                invalidateMetadataIndexCache(forFolderKey: key)
                return nil
            }
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.memoryRead status=hit entries=\(cached.entries.count) quarantined=\(cached.quarantinedFiles.count) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return cached
        }
        #if DEBUG
            return await readMetadataIndexFromDisk(folder: folder, key: key, readStartMS: readStartMS)
        #else
            return await readMetadataIndexFromDisk(folder: folder, key: key)
        #endif
    }

    private func readMetadataIndexFromDisk(
        folder: URL,
        key: URL,
        readStartMS: Double? = nil
    ) async -> AgentSessionMetadataIndex? {
        let readEpoch = metadataIndexReadEpochByFolder[key, default: 0]
        let readTask: Task<MetadataIndexDiskReadOutcome, Never>
        if let existing = metadataIndexDiskReadStatesByFolder[key], existing.epoch == readEpoch {
            readTask = existing.task
        } else {
            let fileURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
            let created = Task.detached(priority: .userInitiated) { () -> MetadataIndexDiskReadOutcome in
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    return .missing
                }
                do {
                    let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                    var index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: data)
                    guard index.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                        return .schemaMismatch(entryCount: index.entries.count)
                    }
                    index.entries = index.entries.sortedForAgentSessionMetadataIndex()
                    return .decoded(index, byteCount: data.count)
                } catch {
                    return .failed(String(describing: error))
                }
            }
            metadataIndexDiskReadStatesByFolder[key] = MetadataIndexDiskReadState(epoch: readEpoch, task: created)
            readTask = created
        }

        let outcome = await readTask.value
        if metadataIndexDiskReadStatesByFolder[key]?.epoch == readEpoch {
            metadataIndexDiskReadStatesByFolder.removeValue(forKey: key)
        }
        // If a cache write, upsert, or invalidation happened while reading from disk, never overwrite newer state.
        guard metadataIndexReadEpochByFolder[key, default: 0] == readEpoch else {
            if let cached = metadataIndexCacheByFolder[key],
               cached.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion
            {
                return cached
            }
            return nil
        }

        switch outcome {
        case .missing:
            invalidateMetadataIndexCache(forFolderKey: key)
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=missing duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return nil
        case let .schemaMismatch(entryCount):
            invalidateMetadataIndexCache(forFolderKey: key)
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=schemaMismatch entries=\(entryCount) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return nil
        case let .decoded(index, byteCount):
            metadataIndexCacheByFolder[key] = index
            metadataIndexSortedFolders.insert(key)
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=hit entries=\(index.entries.count) quarantined=\(index.quarantinedFiles.count) bytes=\(byteCount) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return index
        case let .failed(errorDescription):
            invalidateMetadataIndexCache(forFolderKey: key)
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=error duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS)) error=\(errorDescription)"
                    )
                }
            #endif
            return nil
        }
    }

    /// Do not reset the deadline when another session saves: a busy folder must still flush.
    /// Retain the initiating location and request identity, never a stale copy of the index.
    private func scheduleMetadataIndexUpdate(folder: URL) {
        let key = canonicalMetadataFolderKey(folder)
        let location = metadataLocationsByFolder[key]
        guard metadataIndexUpdateTasksByFolder[key] == nil,
              let delay = metadataIndexUpdateDelay else { return }
        let id = UUID()
        let task = Task(priority: .utility) { [weak self] in
            do { try await delay() } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flushMetadataIndexUpdate(folder: key, location: location, requestID: id)
        }
        metadataIndexUpdateTasksByFolder[key] = MetadataIndexUpdateTask(id: id, task: task)
    }

    private func flushMetadataIndexUpdate(folder: URL, location: WorkspaceSessionLocation?, requestID: UUID) async {
        guard metadataIndexUpdateTasksByFolder[folder]?.id == requestID else { return }
        metadataIndexUpdateTasksByFolder.removeValue(forKey: folder)
        guard (try? validateMetadataLocation(location, key: folder)) != nil,
              let index = metadataIndexCacheByFolder[folder] else { return }
        // A failed derived-index write never invalidates the durable session file. A later
        // update or first-process reconciliation retries it, without an unbounded retry loop.
        try? await writeMetadataIndex(index, folder: folder)
    }

    private func writeMetadataIndex(_ index: AgentSessionMetadataIndex, folder: URL) async throws {
        #if DEBUG
            let writeStartMS = perfRecorder.timestampMSIfEnabled()
        #else
            let writeStartMS: Double? = nil
        #endif
        let key = canonicalMetadataFolderKey(folder)
        let location = metadataLocationsByFolder[key]
        // Membership changes, deletion and reconciliation supersede a pending update.
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        var normalized = index
        normalized.schemaVersion = AgentSessionMetadataIndex.currentSchemaVersion
        normalized.entries = normalized.entries.sortedForAgentSessionMetadataIndex()
        let fileURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        try validateMetadataLocation(location, key: key)

        metadataIndexReadEpochByFolder[key, default: 0] &+= 1
        let writeEpoch = metadataIndexWriteEpochByFolder[key, default: 0] &+ 1
        metadataIndexWriteEpochByFolder[key] = writeEpoch
        metadataIndexCacheByFolder[key] = normalized
        metadataIndexSortedFolders.insert(key)
        metadataIndexDiskReadStatesByFolder.removeValue(forKey: key)

        let snapshot = normalized
        let writeTask = Task<Void, Error> {
            let data = try await Task.detached(priority: .utility) {
                try JSONEncoder().encode(snapshot)
            }.value
            try await self.commitEncodedMetadataIndex(
                data: data,
                entryCount: snapshot.entries.count,
                quarantinedCount: snapshot.quarantinedFiles.count,
                fileURL: fileURL,
                folderKey: key,
                expectedLocation: location,
                expectedEpoch: writeEpoch,
                writeStartMS: writeStartMS
            )
        }
        let tracked = Task<Void, Never> {
            _ = try? await writeTask.value
        }
        metadataIndexLatestWriteTasksByFolder[key] = (epoch: writeEpoch, task: tracked)
        defer {
            if metadataIndexLatestWriteTasksByFolder[key]?.epoch == writeEpoch {
                metadataIndexLatestWriteTasksByFolder.removeValue(forKey: key)
            }
        }
        try await writeTask.value
    }

    private func commitEncodedMetadataIndex(
        data: Data,
        entryCount: Int,
        quarantinedCount: Int,
        fileURL: URL,
        folderKey: URL,
        expectedLocation: WorkspaceSessionLocation?,
        expectedEpoch: UInt64,
        writeStartMS: Double?
    ) async throws {
        let previousCommit = metadataIndexDiskCommitTailsByFolder[folderKey]
        let commitTask = Task<Void, Error> {
            await previousCommit?.value
            try await self.performSerializedMetadataIndexDiskCommit(
                data: data,
                entryCount: entryCount,
                quarantinedCount: quarantinedCount,
                fileURL: fileURL,
                folderKey: folderKey,
                expectedLocation: expectedLocation,
                expectedEpoch: expectedEpoch,
                writeStartMS: writeStartMS
            )
        }
        let tail = Task<Void, Never> {
            _ = try? await commitTask.value
        }
        metadataIndexDiskCommitTailsByFolder[folderKey] = tail
        defer {
            if metadataIndexDiskCommitTailsByFolder[folderKey] == tail {
                metadataIndexDiskCommitTailsByFolder.removeValue(forKey: folderKey)
            }
        }
        try await commitTask.value

        // If a newer write superseded this one while encoding, wait for that superset write to
        // land before returning so callers still observe durable disk state on completion.
        if metadataIndexWriteEpochByFolder[folderKey, default: 0] != expectedEpoch,
           let latest = metadataIndexLatestWriteTasksByFolder[folderKey],
           latest.epoch != expectedEpoch
        {
            await latest.task.value
        }
    }

    private func performSerializedMetadataIndexDiskCommit(
        data: Data,
        entryCount: Int,
        quarantinedCount: Int,
        fileURL: URL,
        folderKey: URL,
        expectedLocation: WorkspaceSessionLocation?,
        expectedEpoch: UInt64,
        writeStartMS: Double?
    ) async throws {
        guard metadataIndexWriteEpochByFolder[folderKey, default: 0] == expectedEpoch else { return }
        try validateMetadataLocation(expectedLocation, key: folderKey)
        try await Task.detached(priority: .utility) {
            try data.write(to: fileURL, options: .atomic)
        }.value
        #if DEBUG
            metadataIndexWriteCountsByFolder[folderKey, default: 0] += 1
            perfRecorder.increment("cleanup.metadata.writeIndex.bytes", by: data.count)
            perfRecorder.durationEvent(
                "cleanup.metadata.writeIndex",
                startMS: writeStartMS,
                fields: [
                    "bytes": String(data.count),
                    "entries": String(entryCount),
                    "quarantined": String(quarantinedCount)
                ]
            )
        #endif
    }

    private enum MetadataUpsertOutcome {
        case unchanged
        case updatedExisting
        case insertedNew
    }

    private static func sortedInsertionIndex(
        for record: AgentSessionMetadataRecord,
        in entries: [AgentSessionMetadataRecord]
    ) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if [AgentSessionMetadataRecord].isOrderedBefore(entries[mid], record) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func applyMetadataRecordUpsert(
        _ record: AgentSessionMetadataRecord,
        to index: inout AgentSessionMetadataIndex,
        folderKey: URL
    ) -> MetadataUpsertOutcome {
        var exactIndex: Int?
        var duplicateIndices: [Int] = []
        for idx in index.entries.indices {
            let entry = index.entries[idx]
            if entry.id == record.id, entry.filename == record.filename {
                if exactIndex == nil {
                    exactIndex = idx
                } else {
                    duplicateIndices.append(idx)
                }
            } else if entry.id == record.id || entry.filename == record.filename {
                duplicateIndices.append(idx)
            }
        }

        if let exactIndex {
            if duplicateIndices.isEmpty, index.entries[exactIndex].matchesIndexedSessionMetadata(record) {
                return .unchanged
            }
            index.entries[exactIndex] = record
            if duplicateIndices.isEmpty {
                if metadataIndexSortedFolders.contains(folderKey) {
                    let afterPrevious = exactIndex == 0
                        || ![AgentSessionMetadataRecord].isOrderedBefore(record, index.entries[exactIndex - 1])
                    let beforeNext = exactIndex + 1 == index.entries.count
                        || ![AgentSessionMetadataRecord].isOrderedBefore(index.entries[exactIndex + 1], record)
                    if !(afterPrevious && beforeNext) {
                        metadataIndexSortedFolders.remove(folderKey)
                    }
                }
            } else {
                for dupIndex in duplicateIndices.reversed() {
                    index.entries.remove(at: dupIndex)
                }
                metadataIndexSortedFolders.remove(folderKey)
            }
            return .updatedExisting
        }

        if !duplicateIndices.isEmpty {
            let targetIndex = duplicateIndices[0]
            index.entries[targetIndex] = record
            for dupIndex in duplicateIndices.dropFirst().reversed() {
                index.entries.remove(at: dupIndex)
            }
            metadataIndexSortedFolders.remove(folderKey)
            return .insertedNew
        }

        if metadataIndexSortedFolders.contains(folderKey) {
            let insertionIndex = Self.sortedInsertionIndex(for: record, in: index.entries)
            index.entries.insert(record, at: insertionIndex)
        } else {
            index.entries.append(record)
        }
        return .insertedNew
    }

    private func sortedMetadataEntries(
        from index: AgentSessionMetadataIndex,
        folderKey: URL
    ) -> [AgentSessionMetadataRecord] {
        if metadataIndexSortedFolders.contains(folderKey) {
            return index.entries
        }
        let sorted = index.entries.sortedForAgentSessionMetadataIndex()
        if var cached = metadataIndexCacheByFolder[folderKey], cached.entries.count == sorted.count {
            cached.entries = sorted
            metadataIndexCacheByFolder[folderKey] = cached
            metadataIndexSortedFolders.insert(folderKey)
        }
        return sorted
    }

    func upsertMetadataRecord(
        _ record: AgentSessionMetadataRecord, folder: URL, fileURL: URL,
        receipt: AgentSessionDiskWriter.Receipt
    ) async {
        do {
            let key = canonicalMetadataFolderKey(folder)
            var index: AgentSessionMetadataIndex = if let cached = metadataIndexCacheByFolder[key] {
                cached
            } else if let existing = await readMetadataIndexIfAvailable(folder: folder) {
                existing
            } else {
                AgentSessionMetadataIndex()
            }
            guard acceptMetadataReceipt(receipt, fileURL: fileURL) else { return }
            let outcome = applyMetadataRecordUpsert(record, to: &index, folderKey: key)
            guard outcome != .unchanged else { return }
            index.generatedAt = Date()
            metadataIndexReadEpochByFolder[key, default: 0] &+= 1
            metadataIndexCacheByFolder[key] = index
            if outcome == .updatedExisting, metadataIndexUpdateDelay != nil {
                scheduleMetadataIndexUpdate(folder: folder)
            } else {
                try await writeMetadataIndex(index, folder: folder)
            }
        } catch {
            // Session files remain authoritative; a later backfill/reconcile can repair the index.
        }
    }

    func upsertMetadataRecordIfIndexPresent(
        _ session: AgentSession, fileURL: URL, receipt: AgentSessionDiskWriter.Receipt
    ) async {
        let folder = fileURL.deletingLastPathComponent()
        let key = canonicalMetadataFolderKey(folder)
        guard var index = await readMetadataIndexIfAvailable(folder: folder) else { return }
        guard acceptMetadataReceipt(receipt, fileURL: fileURL) else { return }
        let record = AgentSessionMetadataRecord.record(
            from: session, fileURL: fileURL,
            observedFileSize: receipt.observedFileSize,
            observedFileModificationDate: receipt.observedFileModificationDate
        )
        let outcome = applyMetadataRecordUpsert(record, to: &index, folderKey: key)
        guard outcome != .unchanged else { return }
        index.generatedAt = Date()
        metadataIndexReadEpochByFolder[key, default: 0] &+= 1
        metadataIndexCacheByFolder[key] = index
        if outcome == .updatedExisting, metadataIndexUpdateDelay != nil {
            scheduleMetadataIndexUpdate(folder: folder)
        } else {
            try? await writeMetadataIndex(index, folder: folder)
        }
    }

    func removeMetadataRecords(
        matching shouldRemove: (AgentSessionMetadataRecord) -> Bool,
        folder: URL
    ) async {
        try? await pruneMetadataRecords(matching: shouldRemove, folder: folder)
    }

    func pruneMetadataRecords(
        matching shouldRemove: (AgentSessionMetadataRecord) -> Bool,
        folder: URL
    ) async throws {
        #if DEBUG
            let removeStartMS = perfRecorder.timestampMSIfEnabled()
            var debugEntriesBefore = 0
            var debugEntriesAfter = 0
            var debugChanged = false
            defer {
                perfRecorder.durationEvent(
                    "cleanup.metadata.removeRecords",
                    startMS: removeStartMS,
                    fields: [
                        "entriesBefore": String(debugEntriesBefore),
                        "entriesAfter": String(debugEntriesAfter),
                        "changed": String(debugChanged)
                    ]
                )
            }
        #endif
        guard var index = await readMetadataIndexIfAvailable(folder: folder) else { return }
        let originalCount = index.entries.count
        #if DEBUG
            debugEntriesBefore = originalCount
            debugEntriesAfter = originalCount
        #endif
        index.entries.removeAll(where: shouldRemove)
        #if DEBUG
            debugEntriesAfter = index.entries.count
            debugChanged = index.entries.count != originalCount
        #endif
        guard index.entries.count != originalCount else { return }
        index.generatedAt = Date()
        try await writeMetadataIndex(index, folder: folder)
    }

    private func agentSessionFiles(in folder: URL, newestFirst: Bool = true) throws -> [URL] {
        #if DEBUG
            let scanStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let contents = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: newestFirst ? [.contentModificationDateKey] : [],
            options: [.skipsHiddenFiles]
        )
        let jsonFiles = contents.filter {
            $0.pathExtension.lowercased() == "json"
                && $0.lastPathComponent.hasPrefix("AgentSession-")
        }
        guard newestFirst else { return jsonFiles }
        let sorted = jsonFiles.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return lhsDate > rhsDate
        }
        #if DEBUG
            if let scanStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.fileScan scannedSessionFiles=\(sorted.count) directoryEntries=\(contents.count) duration=\(restorePerfRecorder.formatElapsedMS(since: scanStartMS))"
                )
            }
        #endif
        return sorted
    }

    /// Retirement scans every workspace. Unrelated restore metadata must not invalidate
    /// the entire inventory, but unreadable identities or parent edges must still throw.
    private struct RetirementHeader: Decodable {
        let id: UUID
        let parentSessionID: UUID?
        let lastRunState: String?
    }

    /// Complete disk lineage for retirement. Read raw run state: list stubs normalize active
    /// states to idle on restore and cannot prove that a descendant's work has settled.
    func persistedChildRetirementRecords(workspace: some AgentSessionWorkspaceTarget) throws -> [AgentSessionLaneChildRetirementRecord] {
        let folder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        let files = try Self.retirementDirectoryContents(at: folder) {
            try agentSessionFiles(in: folder, newestFirst: false)
        }
        return try files.map { file in
            let header = try decoder.decode(RetirementHeader.self, from: Data(contentsOf: file, options: .mappedIfSafe))
            return AgentSessionLaneChildRetirementRecord(
                sessionID: header.id, parentSessionID: header.parentSessionID,
                blocksRetirement: header.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))?.isActive ?? true
            )
        }
    }

    private static func isMissingDirectoryError(_ error: Error) -> Bool {
        let error = error as NSError
        return (
            error.domain == NSCocoaErrorDomain
                && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError)
        )
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    /// A missing path is empty only when a readable ancestor confirms the missing entry.
    /// If a peer creates the directory during that check, scan it for children before retiring.
    internal static func retirementDirectoryContents(at folder: URL, read: () throws -> [URL]) throws -> [URL] {
        do {
            return try read()
        } catch {
            let parent = folder.deletingLastPathComponent()
            guard isMissingDirectoryError(error), parent.path != folder.path else { throw error }
            let siblings = try retirementDirectoryContents(at: parent) {
                try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            }
            guard siblings.contains(where: { $0.lastPathComponent == folder.lastPathComponent }) else { return [] }
            return try read()
        }
    }

    private func metadataIndexNeedsFilenameReconciliation(_ index: AgentSessionMetadataIndex, folder: URL) throws -> Bool {
        #if DEBUG
            let reconcileCheckStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let fileNames = try Set(agentSessionFiles(in: folder).map(\.lastPathComponent))
        let indexedNames = Set(index.entries.map(\.filename))
        let needsReconciliation = fileNames != indexedNames
        #if DEBUG
            if let reconcileCheckStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.reconcileCheck needsRebuild=\(needsReconciliation) scannedSessionFiles=\(fileNames.count) indexedEntries=\(indexedNames.count) duration=\(restorePerfRecorder.formatElapsedMS(since: reconcileCheckStartMS))"
                )
            }
        #endif
        return needsReconciliation
    }

    private func rebuildMetadataIndex(folder: URL) async throws -> AgentSessionMetadataIndex {
        let key = canonicalMetadataFolderKey(folder)
        let location = metadataLocationsByFolder[key]
        #if DEBUG
            let rebuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let now = Date()
        let files = try agentSessionFiles(in: folder)
        var records: [AgentSessionMetadataRecord] = []
        var quarantinedFiles: [AgentSessionMetadataQuarantineRecord] = []
        records.reserveCapacity(files.count)

        for fileURL in files {
            let values = metadataResourceValues(for: fileURL)
            do {
                // Load a lightweight stub (transcript=nil). Transcript-derived v5 fields
                // (duration primitives, keyPaths, toolCount, activity bounds) are left empty
                // here and computed on demand by the `history` tool — see
                // `AgentSessionMetadataRecord.enrichingTranscriptDerivedFields(from:)`. This
                // keeps the shared index rebuild — which feeds the agent-mode sidebar and
                // workspace restore — from decoding every full session transcript just to
                // precompute fields only history consumes. The save/load path still populates
                // these fields for free for sessions touched through normal app use.
                let stub = try await loadAgentSessionStub(
                    from: fileURL,
                    recoverMissingMetadata: false,
                    persistRecoveredMetadata: false
                )
                records.append(
                    AgentSessionMetadataRecord.record(
                        from: stub,
                        fileURL: fileURL,
                        observedFileSize: values.size,
                        observedFileModificationDate: values.modified,
                        lastIndexedAt: now
                    )
                )
            } catch {
                quarantinedFiles.append(
                    AgentSessionMetadataQuarantineRecord(
                        filename: fileURL.lastPathComponent,
                        observedFileSize: values.size,
                        observedFileModificationDate: values.modified,
                        errorDescription: String(describing: error),
                        lastAttemptedAt: now
                    )
                )
            }
        }

        let index = AgentSessionMetadataIndex(
            generatedAt: now,
            lastReconciledAt: now,
            entries: records.sortedForAgentSessionMetadataIndex(),
            quarantinedFiles: quarantinedFiles
        )
        try validateMetadataLocation(location, key: key)
        try? await writeMetadataIndex(index, folder: folder)
        metadataIndexReconciledThisProcess.insert(key)
        #if DEBUG
            if let rebuildStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.rebuild scannedSessionFiles=\(files.count) records=\(records.count) quarantined=\(quarantinedFiles.count) duration=\(restorePerfRecorder.formatElapsedMS(since: rebuildStartMS))"
                )
            }
        #endif
        return index
    }

    private func reconcileMetadataIndex(folder: URL) async throws -> AgentSessionMetadataIndex {
        try await rebuildMetadataIndex(folder: folder)
    }

    private func scheduleMetadataIndexReconciliationIfNeeded(
        folder: URL,
        delaySeconds: TimeInterval = 0,
        reason: String = "metadataIndexBackfill",
        workspaceID: UUID? = nil
    ) {
        let key = canonicalMetadataFolderKey(folder)
        let alreadyReconciled = metadataIndexReconciledThisProcess.contains(key)
        let existingTaskState = metadataIndexReconciliationTasksByFolder[key]
        let alreadyScheduled = existingTaskState != nil
        let effectiveDelaySeconds = max(delaySeconds, 0)
        let promotesDelayedReconciliation = existingTaskState.map {
            $0.delaySeconds > 0 && effectiveDelaySeconds == 0
        } ?? false
        let willSchedule = !alreadyReconciled && (!alreadyScheduled || promotesDelayedReconciliation)
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.reconcileScheduled",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspaceID),
                    "delayMS": "\(Int((effectiveDelaySeconds * 1000).rounded()))",
                    "reason": reason,
                    "alreadyScheduled": "\(alreadyScheduled)",
                    "alreadyReconciled": "\(alreadyReconciled)",
                    "scheduled": "\(willSchedule)"
                ]
            )
        #endif
        guard willSchedule else { return }
        if promotesDelayedReconciliation {
            existingTaskState?.task.cancel()
        }
        let taskID = UUID()
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await reconcileMetadataIndexInBackground(
                folder: folder,
                delaySeconds: effectiveDelaySeconds,
                taskID: taskID
            )
        }
        metadataIndexReconciliationTasksByFolder[key] = MetadataIndexReconciliationTaskState(
            id: taskID,
            task: task,
            delaySeconds: effectiveDelaySeconds
        )
    }

    private func reconcileMetadataIndexInBackground(
        folder: URL,
        delaySeconds: TimeInterval = 0,
        taskID: UUID
    ) async {
        let key = canonicalMetadataFolderKey(folder)
        defer {
            if metadataIndexReconciliationTasksByFolder[key]?.id == taskID {
                metadataIndexReconciliationTasksByFolder.removeValue(forKey: key)
            }
        }
        if delaySeconds > 0 {
            let nanoseconds = UInt64(min(delaySeconds, Double(UInt64.max) / 1_000_000_000) * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
                try Task.checkCancellation()
            } catch {
                return
            }
        }
        guard metadataIndexReconciliationTasksByFolder[key]?.id == taskID else { return }
        do {
            try validateMetadataLocation(metadataLocationsByFolder[key], key: key)
            _ = try await reconcileMetadataIndex(folder: folder)
        } catch {
            // Best-effort: session files remain authoritative, and explicit force-reconcile can repair later.
        }
    }

    private func metadataIndex(
        for workspace: some AgentSessionWorkspaceTarget,
        mode: AgentSessionMetadataIndexLoadMode
    ) async throws -> AgentSessionMetadataIndex? {
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return nil }
        switch mode {
        case .fast:
            return await readMetadataIndexIfAvailable(folder: folder)
        case .backfillIfMissing:
            if let index = await readMetadataIndexIfAvailable(folder: folder) {
                scheduleMetadataIndexReconciliationIfNeeded(folder: folder)
                return index
            }
            return try await rebuildMetadataIndex(folder: folder)
        case .forceReconcile:
            return try await reconcileMetadataIndex(folder: folder)
        }
    }

    func fastMetadataRecordsIfAvailable(for workspace: some AgentSessionWorkspaceTarget) async throws -> FastMetadataRecordsResult? {
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return nil }
        let key = canonicalMetadataFolderKey(folder)
        if let cached = metadataIndexCacheByFolder[key] {
            guard cached.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                invalidateMetadataIndexCache(forFolderKey: key)
                return nil
            }
            return FastMetadataRecordsResult(
                records: sortedMetadataEntries(from: cached, folderKey: key),
                source: .memoryIndex
            )
        }

        guard let index = await readMetadataIndexFromDisk(folder: folder, key: key) else { return nil }
        return FastMetadataRecordsResult(
            records: sortedMetadataEntries(from: index, folderKey: key), source: .diskIndex
        )
    }

    /// Freezes a read-only candidate set. Index membership does not authorize a mutation;
    /// an actionable candidate must still pass `ownedSubagentHeader` at admission.
    func ownedSubagentCensus(
        ownerID: UUID, workspace: some AgentSessionWorkspaceTarget, checkBudget: @Sendable () throws -> Void
    ) async throws -> [UUID] {
        try checkBudget()
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return [] }
        var candidates = Set<UUID>()
        var indexedFilenames = Set<String>()
        if let index = try await fastMetadataRecordsIfAvailable(for: workspace) {
            for record in index.records {
                try checkBudget()
                guard record.workspaceID == workspace.id, record.filename == agentSessionFilename(for: record.id) else { continue }
                indexedFilenames.insert(record.filename)
                if record.id != ownerID, record.ownedSubagentOf == ownerID,
                   canonicalAgentSessionFile(folder.appendingPathComponent(record.filename), in: folder) != nil
                {
                    candidates.insert(record.id)
                }
            }
        }
        // A payload may reach disk before its index row. Verify coverage without hydrating
        // transcripts or rebuilding the index; only uncovered canonical files need a header read.
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for entry in entries {
            try checkBudget()
            guard !indexedFilenames.contains(entry.lastPathComponent),
                  let candidate = canonicalAgentSessionFile(entry, in: folder), candidate.sessionID != ownerID else { continue }
            let header = try await loadAgentSessionStub(from: candidate.fileURL, recoverMissingMetadata: false, persistRecoveredMetadata: false)
            if header.id == candidate.sessionID, header.workspaceID == workspace.id, header.ownedSubagentOf == ownerID {
                candidates.insert(candidate.sessionID)
            }
        }
        let ordered = candidates.sorted { $0.uuidString < $1.uuidString }
        try checkBudget()
        return ordered
    }

    func ownedSubagentHeader(
        sessionID: UUID, ownerID: UUID, workspace: some AgentSessionWorkspaceTarget
    ) async throws -> AgentSession? {
        try WorkspaceSessionLocation(workspace, root: workspaceRootURL()).validateAgent(sessionID)
        guard sessionID != ownerID, let folder = try existingAgentSessionsFolder(for: workspace),
              let candidate = canonicalAgentSessionFile(agentSessionFileURL(id: sessionID, in: folder), in: folder)
        else { return nil }
        let header = try await loadAgentSessionStub(from: candidate.fileURL, recoverMissingMetadata: false, persistRecoveredMetadata: false)
        guard header.id == sessionID, header.workspaceID == workspace.id, header.ownedSubagentOf == ownerID else { return nil }
        return header
    }

    func metadataRecordForSessionID(_ id: UUID, for workspace: some AgentSessionWorkspaceTarget) async throws -> AgentSessionMetadataRecord? {
        try WorkspaceSessionLocation(workspace, root: workspaceRootURL()).validateAgent(id)
        // Exact metadata lookup is a read, including for a workspace with no sessions directory.
        // Oversight uses it before consent; it must not create folders or normalize saved state.
        let folder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        let fileURL = agentSessionFileURL(id: id, in: folder)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let stub = try await loadAgentSessionStub(
            from: fileURL,
            recoverMissingMetadata: false,
            persistRecoveredMetadata: false
        )
        return metadataRecord(from: stub, fileURL: fileURL)
    }

    func metadataRecords(
        for workspace: some AgentSessionWorkspaceTarget,
        limit: Int? = nil,
        verifyInventory: Bool = false
    ) async throws -> [AgentSessionMetadataRecord] {
        var index = try await metadataIndex(for: workspace, mode: .backfillIfMissing)
        let folder = try existingAgentSessionsFolder(for: workspace)
        if verifyInventory, let current = index, let folder,
           try metadataIndexNeedsFilenameReconciliation(current, folder: folder)
        {
            index = try await reconcileMetadataIndex(folder: folder)
        }
        let records: [AgentSessionMetadataRecord] = if let index, let folder {
            sortedMetadataEntries(from: index, folderKey: canonicalMetadataFolderKey(folder))
        } else {
            index?.entries.sortedForAgentSessionMetadataIndex() ?? []
        }
        guard let limit else { return records }
        return Array(records.prefix(max(limit, 0)))
    }

    func indexedAgentSessionMetadataRecords(
        for workspace: some AgentSessionWorkspaceTarget,
        verifyInventory: Bool = false
    ) async throws -> [AgentSessionMetadataRecord] {
        try await metadataRecords(for: workspace, verifyInventory: verifyInventory)
    }

    func sidebarStreamMetadataRecords(for workspace: some AgentSessionWorkspaceTarget) async throws -> [AgentSessionMetadataRecord] {
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return [] }
        let key = canonicalMetadataFolderKey(folder)
        if let index = await readMetadataIndexIfAvailable(folder: folder) {
            scheduleMetadataIndexReconciliationIfNeeded(
                folder: folder,
                delaySeconds: Self.sidebarStreamMetadataIndexReconciliationDelaySeconds,
                reason: "sidebarStreamHotIndex",
                workspaceID: workspace.id
            )
            return sortedMetadataEntries(from: index, folderKey: key)
        }
        let index = try await rebuildMetadataIndex(folder: folder)
        return sortedMetadataEntries(from: index, folderKey: key)
    }

    /// Prepares a retired workspace's session copies without changing either storage tree.
    /// The coordinator prepares Chat sidecars too before allowing either family to write.
    func prepareWorkspaceSessionRehome(
        from sourceWorkspace: some AgentSessionWorkspaceTarget,
        to destinationWorkspace: some AgentSessionWorkspaceTarget
    ) async throws -> WorkspaceSessionSidecarPreparedBatch? {
        let source = WorkspaceSessionLocation(sourceWorkspace, root: workspaceRootURL())
        let destination = WorkspaceSessionLocation(destinationWorkspace, root: workspaceRootURL())
        try source.validate(folder: "AgentSessions")
        try destination.validate(folder: "AgentSessions")
        let sourceWorkspaceDirectory = source.directory
        let destinationWorkspaceDirectory = destination.directory
        let sourceFolder = sourceWorkspaceDirectory
            .appendingPathComponent("AgentSessions", isDirectory: true)
            .standardizedFileURL
        let destinationFolder = destinationWorkspaceDirectory
            .appendingPathComponent("AgentSessions", isDirectory: true)
            .standardizedFileURL
        bindMetadataLocation(destination, folder: destinationFolder)
        try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
            source: sourceFolder,
            destination: destinationFolder
        )
        let sourceFiles = try WorkspaceSessionSidecarMigration.sessionFileURLs(
            in: sourceFolder,
            prefix: "AgentSession-"
        )

        for sourceURL in sourceFiles {
            await diskWriter.waitUntilIdle(for: sourceURL.standardizedFileURL)
            let destinationURL = destinationFolder
                .appendingPathComponent(sourceURL.lastPathComponent)
                .standardizedFileURL
            await diskWriter.waitUntilIdle(for: destinationURL)
        }
        try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
            source: sourceFolder,
            destination: destinationFolder
        )
        let prepared = try WorkspaceSessionSidecarMigration.prepareCopies(
            from: sourceFolder,
            to: destinationFolder,
            filenamePrefix: "AgentSession-",
            canonicalWorkspaceID: destinationWorkspace.id
        )

        return try WorkspaceSessionSidecarPreparedBatch(
            sourceFolder: sourceFolder,
            destinationFolder: destinationFolder,
            filenamePrefix: "AgentSession-",
            copies: prepared,
            sourceLocation: source,
            destinationLocation: destination
        )
    }

    /// Commits one already-preflighted Agent batch. Source files remain untouched, and the metadata
    /// index is rebuilt only after every prepared destination write succeeds.
    func commitWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async throws {
        for copy in batch.copies {
            let destinationURL = copy.destinationURL.standardizedFileURL
            guard !deletedSessionFileURLs.contains(destinationURL) else {
                let rawID = destinationURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "AgentSession-", with: "")
                guard let sessionID = UUID(uuidString: rawID) else {
                    throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
                }
                throw AgentSessionDataError.sessionDeleted(sessionID)
            }
        }
        try await diskWriter.commitPreparedWorkspaceSessionSidecarBatch(batch)
        guard !batch.copies.isEmpty else { return }
        do {
            for copy in batch.copies {
                let destinationURL = copy.destinationURL.standardizedFileURL
                let rawID = destinationURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "AgentSession-", with: "")
                guard let sessionID = UUID(uuidString: rawID) else {
                    throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
                }
                try batch.validateDestination(for: copy)
                if committedSessionDeletionFileURLs.contains(destinationURL) {
                    throw AgentSessionDataError.sessionDeleted(sessionID)
                }
            }
            _ = try await reconcileMetadataIndex(folder: batch.destinationFolder)
        } catch {
            let unresolved = await rollbackWorkspaceSessionRehome(batch)
            guard unresolved.isEmpty else { throw WorkspaceSessionSidecarMigrationError.rollbackIncomplete(unresolved) }
            throw error
        }
    }

    /// Withdraws an Agent batch this service already committed, after a later step of the same
    /// consolidation failed.
    ///
    /// Returns the destinations that could not be returned to their pre-commit state, so the
    /// coordinator can disclose the residue instead of reporting a clean skip.
    @discardableResult
    func rollbackWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async -> [URL] {
        let unresolved = await diskWriter.rollbackPreparedWorkspaceSessionSidecarBatch(batch)
        guard batch.copies.contains(where: \.destinationState.requiresWrite) else {
            return unresolved
        }
        // Refuse to rebuild a replacement owner's index after the disk-writer hop.
        do {
            for copy in batch.copies {
                try batch.validateDestination(for: copy)
            }
            _ = try await reconcileMetadataIndex(folder: batch.destinationFolder)
        } catch {
            // Resolution is about the files. A missing derived index can be regenerated on read.
        }
        return unresolved
    }
}
