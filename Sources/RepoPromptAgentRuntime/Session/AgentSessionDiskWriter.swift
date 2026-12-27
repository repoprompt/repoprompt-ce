import Darwin
import Foundation
import RepoPromptDomainRuntime
import RepoPromptShared

package actor AgentSessionDiskWriter {
    package init() {}

    package struct Receipt {
        package let sequence: UInt64
        package let observedFileSize: Int64
        package let observedFileModificationDate: Date?
        let fileStamp: FileStamp?

        fileprivate init(
            sequence: UInt64,
            observedFileSize: Int64,
            observedFileModificationDate: Date?,
            fileStamp: FileStamp?
        ) {
            self.sequence = sequence
            self.observedFileSize = observedFileSize
            self.observedFileModificationDate = observedFileModificationDate
            self.fileStamp = fileStamp
        }
    }

    private struct Write {
        let sequence: UInt64
        let encode: @Sendable () throws -> Data
        let protectsSubscriptionBinding: Bool
        let location: WorkspaceSessionLocation?
        let queuedFiles: [AgentFileAttachment]?
        let validate: @Sendable () throws -> Void
    }

    struct FileStamp: Equatable {
        let inode: UInt64
        let device: Int32
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        let size: Int64

        static func read(_ url: URL, allowDirectory: Bool = true) throws -> Self? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let kind = info.st_mode & mode_t(S_IFMT)
            // Let the existing atomic writer report a destination directory as a write
            // failure. It is not a session payload to inspect, and a failed successor
            // must not change the earlier write's receipt or established error contract.
            if allowDirectory, kind == mode_t(S_IFDIR) { return nil }
            guard kind == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            return Self(
                inode: info.st_ino, device: info.st_dev,
                modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec,
                size: info.st_size
            )
        }
    }

    private struct BindingHeader: Decodable {
        let id: UUID
        let workspaceID: UUID?
        let subscriptionAccountBinding: AgentSessionSubscriptionBinding
    }

    package enum ProtectedDestinationError: Error {
        case subscriptionAccountBinding
    }

    private struct PendingWrite {
        var pendingWrite: Write?
        var isWriting: Bool
        var waiters: [(sequence: UInt64, continuation: CheckedContinuation<Receipt?, Error>)]
    }

    private var pendingByURL: [URL: PendingWrite] = [:]
    private var idleWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]
    private var sequence: UInt64 = 0
    private struct ValidatedDestination {
        let stamp: FileStamp
        let workspaceID: UUID?
    }

    private var knownLegacyFileStamps: [URL: ValidatedDestination] = [:]

    #if DEBUG
        private var beforeWriteHook: (@Sendable (URL) async -> Void)?
    #endif

    package func enqueueAndWait(
        data: Data, url: URL, protectsSubscriptionBinding: Bool = false,
        location: WorkspaceSessionLocation? = nil, isLoadRepair: Bool = false,
        queuedFiles: [AgentFileAttachment]? = nil,
        validate: @escaping @Sendable () throws -> Void = {}
    ) async throws -> Receipt? {
        try await enqueueAndWait(
            encode: { data }, url: url, protectsSubscriptionBinding: protectsSubscriptionBinding,
            location: location, isLoadRepair: isLoadRepair, queuedFiles: queuedFiles, validate: validate
        )
    }

    /// Admit snapshots before encoding so a slow encoder cannot overtake a newer save.
    /// Only the last actually committed submission receives publication authority; coalesced callers get nil.
    func enqueueAndWait(
        encode: @escaping @Sendable () throws -> Data, url: URL, protectsSubscriptionBinding: Bool,
        location: WorkspaceSessionLocation?, isLoadRepair: Bool, queuedFiles: [AgentFileAttachment]?,
        validate: @escaping @Sendable () throws -> Void
    ) async throws -> Receipt? {
        let url = url.standardizedFileURL
        // A repair observes older bytes. Never let it replace a queued save, even if
        // the repair would later refuse to commit because those bytes changed.
        if isLoadRepair, pendingByURL[url] != nil { throw AgentSessionDataService.StrictSaveError.superseded }
        sequence += 1
        let write = Write(
            sequence: sequence, encode: encode, protectsSubscriptionBinding: protectsSubscriptionBinding,
            location: location, queuedFiles: queuedFiles, validate: validate
        )
        return try await withCheckedThrowingContinuation { continuation in
            var pending = pendingByURL[url] ?? PendingWrite(
                pendingWrite: nil,
                isWriting: false,
                waiters: []
            )
            pending.pendingWrite = write
            pending.waiters.append((write.sequence, continuation))
            let shouldStartWriter = !pending.isWriting
            pending.isWriting = true
            pendingByURL[url] = pending
            if shouldStartWriter {
                Task { await self.drainWrites(for: url) }
            }
        }
    }

    /// A decoded snapshot may publish metadata only while it still describes the current bytes.
    /// Pending writers fail closed; checking and capturing the signature never suspend this owner.
    package func metadataReceiptIfUnchanged(data: Data, url: URL) -> Receipt? {
        let url = url.standardizedFileURL
        guard pendingByURL[url] == nil,
              let current = try? Data(contentsOf: url, options: .mappedIfSafe), current == data
        else { return nil }
        sequence += 1
        return Self.receipt(sequence: sequence, data: data, url: url)
    }

    package func hasPendingWrite(for url: URL) -> Bool {
        pendingByURL[url.standardizedFileURL] != nil
    }

    package func waitUntilIdle(for url: URL) async {
        let url = url.standardizedFileURL
        guard pendingByURL[url] != nil else { return }
        await withCheckedContinuation { continuation in
            idleWaitersByURL[url, default: []].append(continuation)
        }
    }

    /// Validates and conditionally commits one prepared rehome batch without suspending the actor.
    /// A normal write already queued or in flight for any destination makes the batch fail closed.
    package func commitPreparedWorkspaceSessionSidecarBatch(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) throws {
        let sourceFolder = batch.sourceFolder.standardizedFileURL
        if let pendingSourceURL = pendingByURL.keys.first(where: { url in
            let url = url.standardizedFileURL
            return url.deletingLastPathComponent() == sourceFolder
                && url.lastPathComponent.hasPrefix(batch.filenamePrefix)
                && url.pathExtension.lowercased() == "json"
        }) {
            throw WorkspaceSessionSidecarMigrationError.sourceWriteInProgress(pendingSourceURL)
        }
        for copy in batch.copies {
            let destinationURL = copy.destinationURL.standardizedFileURL
            guard pendingByURL[destinationURL] == nil else {
                throw WorkspaceSessionSidecarMigrationError.destinationWriteInProgress(destinationURL)
            }
        }
        try WorkspaceSessionSidecarMigration.commitPreparedBatch(batch)
    }

    /// Withdraws a committed batch on the same serialized boundary that published it, so a normal
    /// save cannot interleave between the two.
    package func rollbackPreparedWorkspaceSessionSidecarBatch(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) -> [URL] {
        WorkspaceSessionSidecarMigration.rollbackPreparedBatch(batch)
    }

    #if DEBUG
        package func test_setBeforeWriteHook(_ hook: (@Sendable (URL) async -> Void)?) {
            beforeWriteHook = hook
        }

        package func test_pendingWriteCount(for url: URL) -> Int {
            // Preserve the admitted file URL's identity if a failure fixture replaces it with a
            // directory: re-standardizing then appends a slash and can falsely report idle.
            pendingByURL[url]?.waiters.count ?? pendingByURL[url.standardizedFileURL]?.waiters.count ?? 0
        }
    #endif

    private static func receipt(sequence: UInt64, data: Data, url: URL, stamp: FileStamp? = nil) -> Receipt {
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey])
        return Receipt(
            sequence: sequence, observedFileSize: Int64(data.count),
            observedFileModificationDate: values?.contentModificationDate, fileStamp: stamp
        )
    }

    private func drainWrites(for url: URL) async {
        var lastError: Error?
        var lastReceipt: Receipt?
        while true {
            guard var pending = pendingByURL[url] else { return }
            guard let write = pending.pendingWrite else {
                pending.isWriting = false
                let waiters = pending.waiters
                pendingByURL.removeValue(forKey: url)
                for waiter in waiters {
                    // A failed successor cannot revoke the receipt for bytes that committed.
                    if let lastReceipt, lastReceipt.sequence == waiter.sequence {
                        waiter.continuation.resume(returning: lastReceipt)
                    } else if let lastError {
                        waiter.continuation.resume(throwing: lastError)
                    } else {
                        waiter.continuation.resume(returning: nil)
                    }
                }
                let idleWaiters = idleWaitersByURL.removeValue(forKey: url) ?? []
                for waiter in idleWaiters {
                    waiter.resume()
                }
                return
            }
            pending.pendingWrite = nil
            pendingByURL[url] = pending

            #if DEBUG
                if let beforeWriteHook {
                    await beforeWriteHook(url)
                }
            #endif

            let cached = knownLegacyFileStamps[url]
            let cachedStamp = cached?.workspaceID == write.location?.workspaceID ? cached?.stamp : nil
            let writeResult: Result<Receipt, Error> = await Task.detached(priority: .utility) {
                do {
                    let data = try write.encode()
                    try AppProfileLocations.current.validateMetadataFile(url)
                    if write.protectsSubscriptionBinding,
                       let stamp = try FileStamp.read(url), stamp != cachedStamp
                    {
                        let existing = try Data(contentsOf: url, options: .mappedIfSafe)
                        let header = try JSONDecoder().decode(BindingHeader.self, from: existing)
                        if let location = write.location {
                            guard header.workspaceID == nil || header.workspaceID == location.workspaceID,
                                  url.lastPathComponent == "AgentSession-\(header.id.uuidString).json"
                            else {
                                throw WorkspaceSessionLocation.Failure.unavailable
                            }
                        }
                        guard !header.subscriptionAccountBinding.blocksProviderOperations else {
                            throw ProtectedDestinationError.subscriptionAccountBinding
                        }
                    }
                    let commit = {
                        try write.validate()
                        try data.write(to: url, options: .atomic)
                    }
                    if let queue = write.queuedFiles {
                        try AgentSessionAttachmentStore.commitQueuedFiles(queue, sessionURL: url, commit: commit)
                    } else {
                        try commit()
                    }
                    let stamp = write.protectsSubscriptionBinding ? (try? FileStamp.read(url)) : nil
                    return .success(Self.receipt(sequence: write.sequence, data: data, url: url, stamp: stamp))
                } catch {
                    return .failure(error)
                }
            }.value

            switch writeResult {
            case let .success(receipt):
                lastError = nil
                lastReceipt = receipt
                // Exact metadata avoids reparsing the transcript after our own writes. Bounded;
                // uncertainty or an external edit forces a fresh destination read.
                if knownLegacyFileStamps.count >= 256, cachedStamp == nil {
                    knownLegacyFileStamps.removeAll(keepingCapacity: true)
                }
                knownLegacyFileStamps[url] = receipt.fileStamp.map { ValidatedDestination(stamp: $0, workspaceID: write.location?.workspaceID) }
            case let .failure(error):
                knownLegacyFileStamps.removeValue(forKey: url)
                lastError = error
            }
        }
    }
}
