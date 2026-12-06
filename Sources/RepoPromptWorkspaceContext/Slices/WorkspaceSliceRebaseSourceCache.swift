import Foundation
import RepoPromptWorkspaceCore

/// Single-owner bounded LRU cache of pre-modification file text snapshots used by slice rebasing.
package struct WorkspaceSliceRebaseSourceCache {
    private struct CacheKey: Hashable {
        let rootID: UUID
        let rootLifetimeID: UUID
        let fileID: UUID
        let relativePath: String
    }

    private struct CacheEntry {
        let snapshot: WorkspaceSliceRebaseSourceSnapshot
        let byteCost: Int
        var accessOrdinal: UInt64
    }

    package static let defaultMaxEntryCount = 64
    package static let defaultMaxTotalBytes = 32 * 1024 * 1024
    package static let defaultMaxEntryBytes = 8 * 1024 * 1024

    private let maxEntryCount: Int
    private let maxTotalBytes: Int
    private let maxEntryBytes: Int
    private var entries: [CacheKey: CacheEntry] = [:]
    private var estimatedBytes = 0
    private var accessOrdinal: UInt64 = 0

    package init(
        maxEntryCount: Int = defaultMaxEntryCount,
        maxTotalBytes: Int = defaultMaxTotalBytes,
        maxEntryBytes: Int = defaultMaxEntryBytes
    ) {
        precondition(maxEntryCount > 0)
        precondition(maxTotalBytes > 0)
        precondition(maxEntryBytes > 0)
        self.maxEntryCount = maxEntryCount
        self.maxTotalBytes = maxTotalBytes
        self.maxEntryBytes = maxEntryBytes
    }

    package var count: Int {
        entries.count
    }

    package var totalEstimatedBytes: Int {
        estimatedBytes
    }

    package mutating func retain(
        content: String,
        modificationDate: Date,
        file: WorkspaceFileRecord,
        rootLifetimeID: UUID
    ) {
        let byteCost = content.utf8.count
        guard byteCost <= maxEntryBytes else { return }
        let key = CacheKey(
            rootID: file.rootID,
            rootLifetimeID: rootLifetimeID,
            fileID: file.id,
            relativePath: file.standardizedRelativePath
        )
        if let previous = entries.removeValue(forKey: key) {
            estimatedBytes -= previous.byteCost
        }
        accessOrdinal &+= 1
        let snapshot = WorkspaceSliceRebaseSourceSnapshot(
            rootID: file.rootID,
            rootLifetimeID: rootLifetimeID,
            fileID: file.id,
            relativePath: file.standardizedRelativePath,
            fullPath: file.standardizedFullPath,
            text: content,
            modificationTime: modificationDate.timeIntervalSince1970
        )
        entries[key] = CacheEntry(
            snapshot: snapshot,
            byteCost: byteCost,
            accessOrdinal: accessOrdinal
        )
        estimatedBytes += byteCost
        trimIfNeeded()
    }

    package mutating func take(
        rootID: UUID,
        rootLifetimeID: UUID,
        file: WorkspaceFileRecord
    ) -> WorkspaceSliceRebaseSourceSnapshot? {
        let key = CacheKey(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            fileID: file.id,
            relativePath: file.standardizedRelativePath
        )
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        estimatedBytes -= entry.byteCost
        guard entry.snapshot.fullPath == file.standardizedFullPath else { return nil }
        if let recordTime = file.modificationDate?.timeIntervalSince1970,
           abs(recordTime - entry.snapshot.modificationTime) > 0.001
        {
            return nil
        }
        return entry.snapshot
    }

    package mutating func clear() {
        entries.removeAll(keepingCapacity: true)
        estimatedBytes = 0
    }

    package mutating func remove(
        rootID: UUID,
        rootLifetimeID: UUID? = nil,
        fileID: UUID? = nil
    ) {
        let keys = entries.keys.filter { key in
            guard key.rootID == rootID else { return false }
            if let rootLifetimeID, key.rootLifetimeID != rootLifetimeID { return false }
            if let fileID, key.fileID != fileID { return false }
            return true
        }
        for key in keys {
            if let removed = entries.removeValue(forKey: key) {
                estimatedBytes -= removed.byteCost
            }
        }
    }

    private mutating func trimIfNeeded() {
        while entries.count > maxEntryCount || estimatedBytes > maxTotalBytes {
            guard let oldest = entries.min(by: { $0.value.accessOrdinal < $1.value.accessOrdinal }) else {
                break
            }
            estimatedBytes -= oldest.value.byteCost
            entries.removeValue(forKey: oldest.key)
        }
    }
}
