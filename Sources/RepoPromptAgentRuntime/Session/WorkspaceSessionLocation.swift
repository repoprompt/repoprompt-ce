import Darwin
import Foundation
import RepoPromptDomainRuntime

/// A registration is a location witness, never a second source of workspace identity.
/// A sibling left by a rename can veto access but can never supply a save destination.
package struct WorkspaceSessionLocation: Equatable {
    package let directory: URL
    let workspaceID: UUID
    private let document: URL?
    private let sibling: URL?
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
        let legacy = self.root.appendingPathComponent(
            DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id), isDirectory: true
        ).standardizedFileURL
        sibling = document != nil && workspace.customStoragePath == nil && legacy.path != directory.path ? legacy : nil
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
        guard let sibling else { return false }
        guard sibling.deletingLastPathComponent().path == root.path else { throw Failure.unavailable }
        guard try Self.entry(sibling, type: mode_t(S_IFDIR)) != nil else { return false }
        return try Self.entry(sibling.appendingPathComponent(folder), type: mode_t(S_IFDIR)) != nil
    }

    package func validateAgent(_ id: UUID) throws {
        try validate(folder: "AgentSessions", filename: "AgentSession-\(id.uuidString).json")
    }

    package func validate(folder: String, filename: String? = nil) throws {
        guard let document else { return }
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
              let primary = try Self.entry(directory, type: mode_t(S_IFDIR)),
              try Self.entry(document, type: mode_t(S_IFREG)) != nil
        else { throw Failure.unavailable }
        let base = directory.appendingPathComponent(folder)
        _ = try Self.entry(base, type: mode_t(S_IFDIR))
        if let filename {
            _ = try Self.entry(base.appendingPathComponent(filename), type: mode_t(S_IFREG))
        }
        guard let sibling, let filename else { return }
        guard sibling.deletingLastPathComponent().path == root.path else { throw Failure.unavailable }
        guard let other = try Self.entry(sibling, type: mode_t(S_IFDIR)),
              other.st_dev != primary.st_dev || other.st_ino != primary.st_ino else { return }
        let otherFolder = sibling.appendingPathComponent(folder)
        guard try Self.entry(otherFolder, type: mode_t(S_IFDIR)) != nil else { return }
        if try Self.entry(otherFolder.appendingPathComponent(filename), type: mode_t(S_IFREG)) != nil {
            throw Failure.conflictingHistory
        }
    }
}
