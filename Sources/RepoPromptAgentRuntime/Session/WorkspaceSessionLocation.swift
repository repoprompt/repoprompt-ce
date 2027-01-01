import Darwin
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptShared

/// A registration is a location witness, never a second source of workspace identity.
/// A sibling left by a rename can veto access but can never supply a save destination.
package struct WorkspaceSessionLocation: Equatable {
    package let directory: URL
    package let workspaceID: UUID
    private let document: URL?
    private let secondary: DomainWorkspaceStoragePath.SecondaryHistory?
    private let custom: URL?
    private let root: URL

    package init(_ workspace: some AgentSessionWorkspaceTarget, root: URL) {
        /// A first save can create the folder. Keep directory identity stable across that change.
        func folder(_ url: URL) -> URL {
            URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
        }
        self.root = folder(workspace.registeredStorageRoot ?? root)
        custom = workspace.customStoragePath.map(folder)
        workspaceID = workspace.id
        directory = folder(WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: root))
        document = workspace.isEphemeral ? nil : workspace.registeredDocumentURL?.standardizedFileURL
        secondary = document != nil && custom == nil
            ? .init(id: workspace.id, name: workspace.name, registered: directory) : nil
    }

    package enum Failure: Error {
        case unavailable, conflictingHistory
    }

    private static func entry(_ url: URL, type: mode_t) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == type else { throw Failure.unavailable }
        return info
    }

    /// While a split folder exists, absence in the registered history cannot authorize cleanup.
    package func hasSecondaryFolder(_ folder: String) throws -> Bool {
        try hasSecondaryEntry(folder: folder, filename: nil)
    }

    private func hasSecondaryEntry(folder: String, filename: String?) throws -> Bool {
        guard let secondary else { return false }
        guard directory.deletingLastPathComponent().path == root.path else { throw Failure.unavailable }
        do { return try secondary.contains(folder: folder, filename: filename) }
        catch { throw Failure.unavailable }
    }

    private struct DocumentOwner: Decodable {
        let id: UUID
    }

    /// Listings interleave many files across workspaces. Keep hits read-only and evict in
    /// insertion order so a full cache cannot repeatedly discard the two most recent peers.
    private struct VerifiedOwner {
        let stamp: AgentSessionDiskWriter.FileStamp
        let id: UUID
    }

    private struct OwnerCache {
        private(set) var entries: [URL: VerifiedOwner] = [:]
        private var insertionOrder: [URL] = []

        mutating func store(_ owner: VerifiedOwner, for url: URL) {
            if entries[url] == nil {
                if insertionOrder.count == 64 {
                    entries.removeValue(forKey: insertionOrder.removeFirst())
                }
                insertionOrder.append(url)
            }
            entries[url] = owner
        }
    }

    private static let recentOwners = OSAllocatedUnfairLock(initialState: OwnerCache())

    #if DEBUG
        static let afterOwnerReadForTesting = BoxedTaskLocal<(@Sendable (URL, Data) -> Void)?>(nil)
    #endif

    private func matchesDocumentOwner(_ url: URL) -> Bool {
        guard var stamp = try? AgentSessionDiskWriter.FileStamp.read(url, allowDirectory: false) else { return false }
        if let cached = Self.recentOwners.withLock({ $0.entries[url] }), cached.stamp == stamp {
            return cached.id == workspaceID
        }
        // A second window can atomically save the same workspace during validation.
        // Read its replacement once. Never accept an unstable or different owner.
        // A matching ID in a truncated document must never authorize session access.
        for _ in 0 ..< 2 {
            guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let owner = try? JSONDecoder().decode(DocumentOwner.self, from: bytes),
                  owner.id == workspaceID
            else { return false }
            #if DEBUG
                Self.afterOwnerReadForTesting.get()?(url, bytes)
            #endif
            guard let observed = try? AgentSessionDiskWriter.FileStamp.read(url, allowDirectory: false) else { return false }
            if observed == stamp {
                Self.recentOwners.withLock { $0.store(VerifiedOwner(stamp: observed, id: owner.id), for: url) }
                return true
            }
            stamp = observed
        }
        return false
    }

    package func validateAgent(_ id: UUID) throws {
        try validate(folder: "AgentSessions", filename: "AgentSession-\(id.uuidString).json")
    }

    package func validate(folder: String, filename: String? = nil) throws {
        guard let document else { return }
        guard DomainWorkspaceStoragePath.SecondaryHistory.validComponent(folder),
              filename.map(DomainWorkspaceStoragePath.SecondaryHistory.validComponent) != false
        else { throw Failure.unavailable }
        if custom == nil {
            guard directory.deletingLastPathComponent().path == root.path,
                  try Self.entry(root, type: mode_t(S_IFDIR)) != nil else { throw Failure.unavailable }
            if let namedID = WorkspaceDirectoryName.parse(directory.lastPathComponent).id, namedID != workspaceID {
                throw Failure.unavailable
            }
        }
        guard (custom?.path ?? directory.path) == directory.path,
              document.isFileURL, document.lastPathComponent == "workspace.json",
              document.deletingLastPathComponent().path == directory.path,
              try Self.entry(directory, type: mode_t(S_IFDIR)) != nil,
              matchesDocumentOwner(document)
        else { throw Failure.unavailable }
        let base = directory.appendingPathComponent(folder)
        _ = try Self.entry(base, type: mode_t(S_IFDIR))
        if let filename {
            _ = try Self.entry(base.appendingPathComponent(filename), type: mode_t(S_IFREG))
        }
        if let filename, try hasSecondaryEntry(folder: folder, filename: filename) {
            throw Failure.conflictingHistory
        }
    }
}
