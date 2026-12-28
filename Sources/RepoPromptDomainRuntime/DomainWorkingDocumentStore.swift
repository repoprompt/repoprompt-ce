import Darwin
import Foundation
import RepoPromptShared

/// A v1 reader cannot distinguish an external draft from an absent draft.
/// Keep clean and inline journals at v1. Only a v2 journal can name a payload.
package struct DomainWorkingDocumentStore {
    struct Stamp: Codable, Equatable {
        let digest: String
        let metadata: DomainFileMetadata
    }

    let root: URL
    let pathPolicy: AppMetadataPathPolicy?

    package static func accepts(
        version: Int,
        hasInline: Bool,
        digest: String?,
        isDirty: Bool,
        pendingDigest: String?
    ) -> Bool {
        if let pendingDigest {
            guard validDigest(pendingDigest), digest == nil || digest == pendingDigest else { return false }
        }
        switch version {
        case 1: return digest == nil && (hasInline || (!isDirty && pendingDigest == nil))
        case DomainWorkingJournal.schemaVersion: return !hasInline && digest.map(validDigest) == true
        default: return false
        }
    }

    private static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    package static func relativePath(workspaceID: UUID, digest: String) throws -> String {
        guard validDigest(digest) else { throw DomainPersistenceError.corruptJournal }
        return "working-documents/\(workspaceID.uuidString)-\(digest).json"
    }

    /// Check the container even on hosts without a profile path policy.
    private func location(_ id: UUID, _ digest: String) throws -> URL {
        let url = try root.appendingPathComponent(Self.relativePath(workspaceID: id, digest: digest))
        try pathPolicy?.validate(url)
        var info = stat()
        if lstat(url.deletingLastPathComponent().path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw DomainPersistenceError.corruptJournal }
        } else if errno != ENOENT {
            throw DomainPersistenceError.corruptJournal
        }
        return url
    }

    private func metadata(_ url: URL) throws -> DomainFileMetadata? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            guard errno == ENOENT else { throw DomainPersistenceError.corruptJournal }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw DomainPersistenceError.corruptJournal }
        return DomainFileMetadata(observing: info)
    }

    func matches(_ stamp: Stamp?, workspaceID: UUID) -> Bool {
        guard let stamp else { return true }
        guard let url = try? location(workspaceID, stamp.digest) else { return false }
        return (try? metadata(url)) == stamp.metadata
    }

    func read(_ journal: DomainWorkingJournal) throws -> (bytes: Data, stamp: Stamp?)? {
        if let inline = journal.workingDocument { return (inline, nil) }
        guard let digest = journal.workingDocumentDigest else { return nil }
        let url = try location(journal.workspaceID, digest)
        guard let observed = try metadata(url) else { throw DomainPersistenceError.corruptJournal }
        let bytes = try Data(contentsOf: url)
        guard DomainContentDigest.sha256(bytes) == digest,
              try metadata(url) == observed else { throw DomainPersistenceError.corruptJournal }
        return (bytes, Stamp(digest: digest, metadata: observed))
    }

    /// The caller holds the workspace writer lock. Publish before the journal.
    /// Existing files can also be left by an interrupted write. Reuse only exact bytes.
    @discardableResult
    func publish(
        _ document: DomainWorkspaceDocument,
        reusing verified: Stamp? = nil,
        commitJournal: () throws -> Void
    ) throws -> Stamp {
        let digest = document.contentDigest
        if let verified {
            guard verified.digest == digest, matches(verified, workspaceID: document.workspaceID) else {
                throw DomainPersistenceError.corruptJournal
            }
            try commitJournal()
            return verified
        }
        let url = try location(document.workspaceID, digest)
        guard DomainContentDigest.sha256(document.documentBytes) == digest else {
            throw DomainPersistenceError.invalidWorkspaceDocument
        }
        if let existing = try metadata(url) {
            guard existing.byteCount == UInt64(document.documentBytes.count),
                  try Data(contentsOf: url) == document.documentBytes,
                  try metadata(url) == existing else { throw DomainPersistenceError.corruptJournal }
            try commitJournal()
            return Stamp(digest: digest, metadata: existing)
        }
        try DomainPersistenceLock.atomicWrite(document.documentBytes, to: url)
        guard let written = try metadata(url) else { throw DomainPersistenceError.corruptJournal }
        let stamp = Stamp(digest: digest, metadata: written)
        do {
            try commitJournal()
        } catch {
            // Only undo this invocation's new file. A reused payload may still
            // be the sole working copy referenced by the previous journal.
            if matches(stamp, workspaceID: document.workspaceID) { _ = unlink(url.path) }
            throw error
        }
        return stamp
    }

    /// Cleanup follows journal publication under the same workspace lock. Only
    /// unlink the previous payload, never a directory or an unreferenced sibling.
    @discardableResult
    func removeSuperseded(_ journal: DomainWorkingJournal?, keeping next: String? = nil) -> String? {
        guard let journal, let digest = journal.workingDocumentDigest, digest != next else { return nil }
        do {
            let url = try location(journal.workspaceID, digest)
            guard try metadata(url) != nil else { return nil }
            if unlink(url.path) != 0, errno != ENOENT { return "working document: unlink failed (\(errno))" }
            return nil
        } catch {
            return "working document: could not verify payload location"
        }
    }
}

extension DomainFileMetadata {
    init(observing info: stat) {
        self.init(
            exists: true,
            byteCount: UInt64(max(0, info.st_size)),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_mtimespec.tv_nsec),
            fileSystemNumber: UInt64(bitPattern: Int64(info.st_dev)),
            fileNumber: UInt64(info.st_ino)
        )
    }
}
