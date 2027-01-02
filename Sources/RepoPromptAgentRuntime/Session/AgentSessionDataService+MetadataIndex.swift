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
        if metadataLocationsByFolder[key] != nil || metadataIndexStates[key] != nil {
            invalidateMetadataIndexCache(forFolderKey: key)
        }
        metadataLocationsByFolder[key] = location
    }

    private func validateMetadataLocation(_ location: WorkspaceSessionLocation?, key: URL) throws {
        guard metadataLocationsByFolder[key] == location else { throw WorkspaceSessionLocation.Failure.unavailable }
        do {
            try location?.validate(folder: "AgentSessions")
        } catch {
            invalidateMetadataIndexCache(forFolderKey: key)
            throw error
        }
    }

    func invalidateMetadataIndexCache(forFolderKey key: URL) {
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        metadataIndexReconciliationTasksByFolder.removeValue(forKey: key)?.task.cancel()
        metadataIndexReconciledThisProcess.remove(key)
        metadataIndexStates.removeValue(forKey: key)
    }

    private func metadataDirectory(at key: URL) throws -> stat {
        var directory = stat()
        guard lstat(key.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR else {
            invalidateMetadataIndexCache(forFolderKey: key)
            throw WorkspaceSessionLocation.Failure.unavailable
        }
        return directory
    }

    /// A moved directory can be replaced without the workspace registration changing.
    private func metadataIndexState(for key: URL) throws -> MetadataIndexState {
        let directory = try metadataDirectory(at: key)
        if let existing = metadataIndexStates[key] {
            if existing.matches(directory) { return existing }
            invalidateMetadataIndexCache(forFolderKey: key)
        }
        let state = MetadataIndexState(directory: directory)
        metadataIndexStates[key] = state
        return state
    }

    private func requireCurrentIndex(_ state: MetadataIndexState, key: URL) throws {
        guard metadataIndexStates[key] === state else { throw WorkspaceSessionLocation.Failure.unavailable }
        guard try state.matches(metadataDirectory(at: key)) else {
            invalidateMetadataIndexCache(forFolderKey: key)
            throw WorkspaceSessionLocation.Failure.unavailable
        }
        try validateMetadataLocation(metadataLocationsByFolder[key], key: key)
    }

    private func readMetadataIndexIfAvailable(folder: URL) async throws -> AgentSessionMetadataIndex? {
        #if DEBUG
            let readStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let key = canonicalMetadataFolderKey(folder)
        let state = try metadataIndexState(for: key)
        if let cached = state.index {
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.memoryRead status=hit entries=\(cached.entries.count) quarantined=\(cached.quarantinedFiles.count) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return cached
        }

        let readTask: Task<MetadataIndexDiskReadOutcome, Never>
        if let existing = state.read {
            readTask = existing
        } else {
            let fileURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
            #if DEBUG
                let beforeRead = testBeforeMetadataIndexRead
            #endif
            readTask = Task.detached(priority: .userInitiated) {
                #if DEBUG
                    await beforeRead?()
                #endif
                do {
                    guard let stamp = try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false) else {
                        return .missing
                    }
                    let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                    var index = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: data)
                    guard index.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                        return .schemaMismatch(entryCount: index.entries.count)
                    }
                    index.entries = index.entries.sortedForAgentSessionMetadataIndex()
                    return .decoded(index, byteCount: data.count, stamp: stamp)
                } catch {
                    return .failed(String(describing: error))
                }
            }
            state.read = readTask
        }

        let outcome = await readTask.value
        try requireCurrentIndex(state, key: key)
        // Only the first waiter can install the result. A newer mutation may already own the cache.
        guard state.read == readTask else { return state.index }
        state.read = nil

        switch outcome {
        case .missing:
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=missing duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return nil
        case let .schemaMismatch(entryCount):
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=schemaMismatch entries=\(entryCount) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return nil
        case let .decoded(index, byteCount, stamp):
            state.index = index
            state.persistedStamp = stamp
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=hit entries=\(index.entries.count) quarantined=\(index.quarantinedFiles.count) bytes=\(byteCount) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return index
        case let .failed(errorDescription):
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
        let entryCount = metadataIndexStates[key]?.index?.entries.count ?? 0
        let id = UUID()
        let task = Task(priority: .utility) { [weak self] in
            do { try await delay(entryCount) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flushMetadataIndexUpdate(folder: key, location: location, requestID: id)
        }
        metadataIndexUpdateTasksByFolder[key] = MetadataIndexUpdateTask(id: id, location: location, task: task)
    }

    private func flushMetadataIndexUpdate(folder: URL, location: WorkspaceSessionLocation?, requestID: UUID) async {
        guard metadataIndexUpdateTasksByFolder[folder]?.id == requestID else { return }
        metadataIndexUpdateTasksByFolder.removeValue(forKey: folder)
        guard (try? validateMetadataLocation(location, key: folder)) != nil,
              let index = metadataIndexStates[folder]?.index else { return }
        // A failed derived-index write never invalidates the durable session file. A later
        // update or first-process reconciliation retries it, without an unbounded retry loop.
        try? await writeMetadataIndex(index, folder: folder)
    }

    /// Flushes all pending coalesced metadata index updates (e.g. during graceful app shutdown)
    /// while preserving per-folder workspace location validation.
    func flushPendingMetadataIndexUpdates() async {
        let pendingTasks = metadataIndexUpdateTasksByFolder
        for (folder, taskState) in pendingTasks {
            guard !Task.isCancelled else { return }
            taskState.task.cancel()
            await flushMetadataIndexUpdate(folder: folder, location: taskState.location, requestID: taskState.id)
        }
        for state in metadataIndexStates.values {
            guard !Task.isCancelled else { return }
            _ = await state.pending?.result
            guard !Task.isCancelled else { return }
            _ = await state.writing?.result
        }
    }

    /// At most one snapshot per folder is being encoded, with one more waiting for it.
    /// The pending task samples the latest cache only when it can start. All its callers
    /// observe the same throwing result, including callers that require a durable prune.
    private func writeMetadataIndex(_ index: AgentSessionMetadataIndex, folder: URL) async throws {
        let key = canonicalMetadataFolderKey(folder)
        guard let state = metadataIndexStates[key] else { throw WorkspaceSessionLocation.Failure.unavailable }
        state.index = index
        state.persistedStamp = nil
        state.read = nil
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        if let pending = state.pending {
            try await pending.value
            return
        }
        let previous = state.writing
        let pending = Task {
            // Order the writes. Failure of the previous snapshot belongs to its own callers.
            _ = await previous?.result
            try await self.commitMetadataIndex(state, key: key)
        }
        state.pending = pending
        try await pending.value
    }

    private func commitMetadataIndex(_ state: MetadataIndexState, key: URL) async throws {
        state.writing = state.pending
        state.pending = nil
        defer { state.writing = nil }
        try requireCurrentIndex(state, key: key)
        guard let snapshot = state.index else { throw WorkspaceSessionLocation.Failure.unavailable }
        // Changes made while waiting are included in this snapshot.
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        #if DEBUG
            let writeStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let destination = metadataIndexFileURL(forAgentSessionsFolder: key)
        try AppProfileLocations.current.validateMetadataFile(destination)
        // Hold the original directory during the write so a folder move cannot redirect
        // the publication or the cleanup to a different workspace.
        let directory = open(key.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        var opened = stat()
        guard fstat(directory, &opened) == 0, state.matches(opened) else {
            invalidateMetadataIndexCache(forFolderKey: key)
            throw WorkspaceSessionLocation.Failure.unavailable
        }
        let temporary = ".AgentSessionIndex-\(UUID().uuidString).tmp"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var published = false
        defer {
            if !published { unlinkat(directory, temporary, 0) }
        }
        var staged = stat()
        let hasIdentity = fstat(descriptor, &staged) == 0
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let cachedEncodedEntries = state.encodedEntriesByID
        let write = Task.detached(priority: .utility) {
            let encoded = try Self.encodeMetadataIndexIncrementally(
                snapshot,
                cachedEntries: cachedEncodedEntries
            )
            try handle.write(contentsOf: encoded.data)
            try handle.close()
            return encoded
        }
        let encodedResult = try await write.value
        #if DEBUG
            let byteCount = encodedResult.data.count
            metadataIndexRecordEncodeCountForTesting += encodedResult.encodedRecordCount
            await testBeforeMetadataIndexCommit?()
        #endif
        // No suspension between verifying the owner and the atomic rename.
        try requireCurrentIndex(state, key: key)
        try AppProfileLocations.current.validateMetadataFile(destination)
        guard renameat(directory, temporary, directory, destination.lastPathComponent) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        state.encodedEntriesByID = encodedResult.updatedCache
        published = true
        // If a save arrived during encoding, the cached rows already belong to
        // a later snapshot. An unavailable or replaced file also forces a rewrite.
        if hasIdentity, state.pending == nil, metadataIndexUpdateTasksByFolder[key] == nil,
           let stamp = try? AgentSessionDiskWriter.FileStamp.read(destination),
           stamp.device == staged.st_dev, stamp.inode == staged.st_ino, stamp.size == encodedResult.data.count
        {
            state.persistedStamp = stamp
        }
        #if DEBUG
            metadataIndexWriteCountsByFolder[key, default: 0] += 1
            perfRecorder.increment("cleanup.metadata.writeIndex.bytes", by: byteCount)
            perfRecorder.durationEvent(
                "cleanup.metadata.writeIndex",
                startMS: writeStartMS,
                fields: [
                    "bytes": String(byteCount),
                    "entries": String(snapshot.entries.count),
                    "quarantined": String(snapshot.quarantinedFiles.count)
                ]
            )
        #endif
    }

    private enum MetadataUpsertOutcome {
        case unchanged
        case updatedExisting
        case membershipChanged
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

    /// Disk reads and rebuilds sort once. Preserve that invariant for all subsequent mutations.
    private func applyMetadataRecordUpsert(
        _ record: AgentSessionMetadataRecord,
        to index: inout AgentSessionMetadataIndex
    ) -> MetadataUpsertOutcome {
        var match: Int?
        var duplicates: [Int] = []
        for i in index.entries.indices {
            let entry = index.entries[i]
            guard entry.id == record.id || entry.filename == record.filename else { continue }
            if match == nil {
                match = i
            } else {
                duplicates.append(i)
            }
        }

        var outcome = MetadataUpsertOutcome.membershipChanged
        if let match {
            let existing = index.entries[match]
            if duplicates.isEmpty, existing.id == record.id, existing.filename == record.filename {
                if existing.matchesIndexedSessionMetadata(record) { return .unchanged }
                outcome = .updatedExisting
                let afterPrevious = match == 0 || ![AgentSessionMetadataRecord].isOrderedBefore(record, index.entries[match - 1])
                let beforeNext = match + 1 == index.entries.count || ![AgentSessionMetadataRecord].isOrderedBefore(index.entries[match + 1], record)
                if afterPrevious, beforeNext {
                    index.entries[match] = record
                    return outcome
                }
            }
            for offset in duplicates.reversed() {
                index.entries.remove(at: offset)
            }
            index.entries.remove(at: match)
        }
        let insertion = Self.sortedInsertionIndex(for: record, in: index.entries)
        index.entries.insert(record, at: insertion)
        return outcome
    }

    private func publishMetadataRecord(
        _ record: AgentSessionMetadataRecord, in index: AgentSessionMetadataIndex, folder: URL
    ) async {
        var updated = index
        let outcome = applyMetadataRecordUpsert(record, to: &updated)
        guard outcome != .unchanged else { return }
        updated.generatedAt = Date()
        if outcome == .updatedExisting, metadataIndexUpdateDelay != nil {
            guard let state = metadataIndexStates[canonicalMetadataFolderKey(folder)] else { return }
            state.index = updated
            state.persistedStamp = nil
            state.read = nil
            scheduleMetadataIndexUpdate(folder: folder)
        } else {
            // The durable session remains authoritative if publishing its derived index fails.
            try? await writeMetadataIndex(updated, folder: folder)
        }
    }

    func upsertMetadataRecord(
        _ record: AgentSessionMetadataRecord, folder: URL, fileURL: URL,
        receipt: AgentSessionDiskWriter.Receipt
    ) async {
        do {
            let index = try await readMetadataIndexIfAvailable(folder: folder) ?? AgentSessionMetadataIndex()
            guard acceptMetadataReceipt(receipt, fileURL: fileURL) else { return }
            await publishMetadataRecord(record, in: index, folder: folder)
        } catch {
            // Invalidation is not a cache miss. Never create an empty index for a replacement owner.
        }
    }

    func upsertMetadataRecordIfIndexPresent(
        _ session: AgentSession, fileURL: URL, receipt: AgentSessionDiskWriter.Receipt
    ) async {
        let folder = fileURL.deletingLastPathComponent()
        guard let index = try? await readMetadataIndexIfAvailable(folder: folder),
              acceptMetadataReceipt(receipt, fileURL: fileURL) else { return }
        let record = AgentSessionMetadataRecord.record(
            from: session,
            fileURL: fileURL,
            observedFileSize: receipt.observedFileSize,
            observedFileModificationDate: receipt.observedFileModificationDate
        )
        await publishMetadataRecord(record, in: index, folder: folder)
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
        guard var index = try await readMetadataIndexIfAvailable(folder: folder) else { return }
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
        let state = try metadataIndexState(for: key)
        #if DEBUG
            let rebuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let now = Date()
        // Retain the existing array once. Its records can include large path and timing sets.
        let existingEntries = state.index?.entries ?? []
        var positionByFilename: [String: Int] = [:]
        positionByFilename.reserveCapacity(existingEntries.count)
        for (position, entry) in existingEntries.enumerated() where positionByFilename[entry.filename] == nil {
            positionByFilename[entry.filename] = position
        }
        let files = try agentSessionFiles(in: folder)
        var records: [AgentSessionMetadataRecord] = []
        var quarantinedFiles: [AgentSessionMetadataQuarantineRecord] = []
        records.reserveCapacity(files.count)

        for fileURL in files {
            let values = metadataResourceValues(for: fileURL)
            do {
                // Keep startup header-only. History fills missing transcript metrics
                // on demand if the previous row no longer describes the same session.
                let stub = try await loadAgentSessionStub(
                    from: fileURL,
                    recoverMissingMetadata: false,
                    persistRecoveredMetadata: false
                )
                var record = AgentSessionMetadataRecord.record(
                    from: stub,
                    fileURL: fileURL,
                    observedFileSize: values.size,
                    observedFileModificationDate: values.modified,
                    lastIndexedAt: stub.savedAt
                )
                if record.lacksTranscriptDerivedFields,
                   values.size != nil, values.modified != nil,
                   let position = positionByFilename[record.filename]
                {
                    let existing = existingEntries[position]
                    // This comparison includes identity, savedAt and both observed file attributes.
                    let enriched = record.preservingTranscriptDerivedFields(from: existing)
                    if !existing.lacksTranscriptDerivedFields, enriched.matchesIndexedSessionMetadata(existing) {
                        record = enriched
                    }
                }
                records.append(record)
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

        let sortedEntries = records.sortedForAgentSessionMetadataIndex()
        let index = AgentSessionMetadataIndex(
            generatedAt: now,
            lastReconciledAt: now,
            entries: sortedEntries,
            quarantinedFiles: quarantinedFiles
        )
        try requireCurrentIndex(state, key: key)
        let indexURL = metadataIndexFileURL(forAgentSessionsFolder: key)
        let unchangedFromPersistedIndex = state.persistedStamp != nil
            && state.persistedStamp == (try? AgentSessionDiskWriter.FileStamp.read(indexURL))
            && metadataIndexUpdateTasksByFolder[key] == nil
            && state.writing == nil
            && state.pending == nil
            && state.index.map { existing in
                existing.entries.count == sortedEntries.count
                    && existing.quarantinedFiles == quarantinedFiles
                    && zip(existing.entries, sortedEntries).allSatisfy { $0.matchesIndexedSessionMetadata($1) }
            } == true
        if unchangedFromPersistedIndex {
            state.index?.lastReconciledAt = now
        } else {
            try? await writeMetadataIndex(index, folder: folder)
        }
        try requireCurrentIndex(state, key: key)
        metadataIndexReconciledThisProcess.insert(key)
        #if DEBUG
            if let rebuildStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.rebuild scannedSessionFiles=\(files.count) records=\(records.count) quarantined=\(quarantinedFiles.count) duration=\(restorePerfRecorder.formatElapsedMS(since: rebuildStartMS))"
                )
            }
        #endif
        // Saves may have updated the cache while the rebuilt snapshot was being staged.
        return state.index ?? index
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
            return try await readMetadataIndexIfAvailable(folder: folder)
        case .backfillIfMissing:
            if let index = try await readMetadataIndexIfAvailable(folder: folder) {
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
        let prior = metadataIndexStates[key]
        let wasCached = prior?.index != nil
        guard let index = try await readMetadataIndexIfAvailable(folder: folder) else { return nil }
        let source: FastMetadataRecordsSource = wasCached && prior === metadataIndexStates[key] ? .memoryIndex : .diskIndex
        return FastMetadataRecordsResult(records: index.entries, source: source)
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
        if verifyInventory, let current = index, let folder = try existingAgentSessionsFolder(for: workspace),
           try metadataIndexNeedsFilenameReconciliation(current, folder: folder)
        {
            index = try await reconcileMetadataIndex(folder: folder)
        }
        let records = index?.entries ?? []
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
        if let index = try await readMetadataIndexIfAvailable(folder: folder) {
            scheduleMetadataIndexReconciliationIfNeeded(
                folder: folder,
                delaySeconds: Self.sidebarStreamMetadataIndexReconciliationDelaySeconds,
                reason: "sidebarStreamHotIndex",
                workspaceID: workspace.id
            )
            return index.entries
        }
        let index = try await rebuildMetadataIndex(folder: folder)
        return index.entries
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

    private struct IncrementalEncodedMetadataIndex {
        let data: Data
        let updatedCache: [UUID: CachedEncodedMetadataEntry]
        let encodedRecordCount: Int
    }

    /// Re-encodes only metadata entries that changed since the previous write, reusing cached
    /// UTF-8 JSON payloads for unchanged records while emitting schema-identical JSON.
    private nonisolated static func encodeMetadataIndexIncrementally(
        _ snapshot: AgentSessionMetadataIndex,
        cachedEntries: [UUID: CachedEncodedMetadataEntry]
    ) throws -> IncrementalEncodedMetadataIndex {
        let encoder = JSONEncoder()
        var entryPayloads: [Data] = []
        entryPayloads.reserveCapacity(snapshot.entries.count)
        var updatedCache = cachedEntries
        if updatedCache.capacity < snapshot.entries.count {
            updatedCache.reserveCapacity(snapshot.entries.count)
        }
        // A disk index or rebuild can include multiple rows for one session. Preserve all
        // rows on disk, but count distinct cache keys so a duplicate cannot mask a deletion.
        var activeIDs = Set<UUID>(minimumCapacity: snapshot.entries.count)
        var encodedRecordCount = 0
        var entriesTotalBytes = 0

        for record in snapshot.entries {
            activeIDs.insert(record.id)
            let jsonBytes: Data
            if let cached = updatedCache[record.id], cached.record == record {
                jsonBytes = cached.jsonBytes
            } else {
                jsonBytes = try encoder.encode(record)
                updatedCache[record.id] = CachedEncodedMetadataEntry(record: record, jsonBytes: jsonBytes)
                encodedRecordCount += 1
            }
            entryPayloads.append(jsonBytes)
            entriesTotalBytes += jsonBytes.count
        }
        if activeIDs.count < updatedCache.count {
            updatedCache = updatedCache.filter { activeIDs.contains($0.key) }
        }

        let schemaPrefix = "{\"schemaVersion\":".utf8
        let schemaVersionBytes = Array(String(snapshot.schemaVersion).utf8)
        let generatedAtPrefix = ",\"generatedAt\":".utf8
        let generatedAtBytes = try encoder.encode(snapshot.generatedAt)
        let lastReconciledAtPrefix = ",\"lastReconciledAt\":".utf8
        let lastReconciledAtBytes = try snapshot.lastReconciledAt.map { try encoder.encode($0) }
        let entriesPrefix = ",\"entries\":[".utf8
        let quarantinedPrefix = "],\"quarantinedFiles\":".utf8
        let quarantinedBytes = try encoder.encode(snapshot.quarantinedFiles)

        let exactSize = schemaPrefix.count
            + schemaVersionBytes.count
            + generatedAtPrefix.count
            + generatedAtBytes.count
            + (lastReconciledAtBytes.map { lastReconciledAtPrefix.count + $0.count } ?? 0)
            + entriesPrefix.count
            + entriesTotalBytes
            + max(0, entryPayloads.count - 1)
            + quarantinedPrefix.count
            + quarantinedBytes.count
            + 1

        var data = Data(count: exactSize)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let destination = rawBuffer.baseAddress else { return }
            var offset = 0

            @inline(__always)
            func writeUTF8(_ utf8: String.UTF8View) {
                for byte in utf8 {
                    destination.storeBytes(of: byte, toByteOffset: offset, as: UInt8.self)
                    offset += 1
                }
            }

            @inline(__always)
            func writeBytes(_ bytes: [UInt8]) {
                guard !bytes.isEmpty else { return }
                bytes.withUnsafeBytes { source in
                    if let sourceBase = source.baseAddress {
                        memcpy(destination.advanced(by: offset), sourceBase, bytes.count)
                    }
                }
                offset += bytes.count
            }

            @inline(__always)
            func writeData(_ chunk: Data) {
                guard !chunk.isEmpty else { return }
                chunk.withUnsafeBytes { source in
                    if let sourceBase = source.baseAddress {
                        memcpy(destination.advanced(by: offset), sourceBase, chunk.count)
                    }
                }
                offset += chunk.count
            }

            writeUTF8(schemaPrefix)
            writeBytes(schemaVersionBytes)
            writeUTF8(generatedAtPrefix)
            writeData(generatedAtBytes)
            if let lastReconciledAtBytes {
                writeUTF8(lastReconciledAtPrefix)
                writeData(lastReconciledAtBytes)
            }
            writeUTF8(entriesPrefix)
            for index in entryPayloads.indices {
                if index > 0 {
                    destination.storeBytes(of: UInt8(ascii: ","), toByteOffset: offset, as: UInt8.self)
                    offset += 1
                }
                writeData(entryPayloads[index])
            }
            writeUTF8(quarantinedPrefix)
            writeData(quarantinedBytes)
            destination.storeBytes(of: UInt8(ascii: "}"), toByteOffset: offset, as: UInt8.self)
            offset += 1
            precondition(offset == exactSize)
        }

        return IncrementalEncodedMetadataIndex(
            data: data,
            updatedCache: updatedCache,
            encodedRecordCount: encodedRecordCount
        )
    }

    #if DEBUG
        func metadataIndexRecordEncodeCountForTestingSnapshot() -> Int {
            metadataIndexRecordEncodeCountForTesting
        }
    #endif
}
