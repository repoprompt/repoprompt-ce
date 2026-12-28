import Darwin
import Foundation

package extension ChatGPTPluginPackage {
    /// Only for CE's dedicated marketplace, never the user's personal catalog.
    /// Publish immutable plugin revisions before advancing one local source pointer.
    func publish(at root: URL) throws {
        let plugin = root.appendingPathComponent(directory, isDirectory: true)
        let index = root.appendingPathComponent(".agents/plugins/marketplace.json")
        try Self.ensureDirectory(root)
        try Self.ensureDirectory(index.deletingLastPathComponent())
        let existing = try existingCatalog(at: index)
        try Self.ensureDirectory(plugin.deletingLastPathComponent())
        if try Self.entryType(at: plugin) == nil {
            let stage = plugin.deletingLastPathComponent().appendingPathComponent(".stage-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var staged = true
            defer {
                if staged { try? FileManager.default.removeItem(at: stage) }
            }
            for (path, data) in files {
                let url = stage.appendingPathComponent(path)
                try Self.ensureDirectory(url.deletingLastPathComponent())
                try data.write(to: url, options: .withoutOverwriting)
            }
            if renamex_np(stage.path, plugin.path, UInt32(RENAME_EXCL)) == 0 {
                staged = false
            } else if errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try verify(at: plugin)
        guard existing != catalog else { return }
        let pending = index.deletingLastPathComponent().appendingPathComponent(".catalog-\(UUID().uuidString)")
        try catalog.write(to: pending, options: .withoutOverwriting)
        do {
            guard try existingCatalog(at: index) == existing else { throw Failure.unexpectedContents }
            let flags = existing == nil ? UInt32(RENAME_EXCL) : 0
            guard renamex_np(pending.path, index.path, flags) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: pending)
            throw error
        }
    }

    func verifySource(at root: URL) throws {
        let index = root.appendingPathComponent(".agents/plugins/marketplace.json")
        let plugin = root.appendingPathComponent(directory)
        guard index.resolvingSymlinksInPath().path == index.path, plugin.resolvingSymlinksInPath().path == plugin.path else {
            throw Failure.unsafeDestination
        }
        guard try existingCatalog(at: index) == catalog else { throw Failure.unexpectedContents }
        try verify(at: plugin)
    }

    /// Validate both the local source and the host's installed copy, including
    /// hidden manifests. A surprise hook, link or executable invalidates the tree.
    func verify(at root: URL) throws {
        var expected = Set(files.keys)
        let directories = Set(files.keys.flatMap { path in
            let parts = path.split(separator: "/")
            return (1 ..< parts.count).map { parts.prefix($0).joined(separator: "/") }
        })
        func visit(_ directory: URL, prefix: String) throws {
            guard try Self.entryType(at: directory) == .typeDirectory else { throw Failure.unsafeDestination }
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
                let child = directory.appendingPathComponent(name)
                let path = prefix + name
                if directories.contains(path) {
                    try visit(child, prefix: path + "/")
                } else {
                    guard let bytes = files[path], expected.remove(path) != nil,
                          try Self.entryType(at: child) == .typeRegular,
                          try child.resourceValues(forKeys: [.fileSizeKey]).fileSize == bytes.count,
                          try Data(contentsOf: child) == bytes
                    else { throw Failure.unexpectedContents }
                }
            }
        }
        try visit(root, prefix: "")
        guard expected.isEmpty else { throw Failure.unexpectedContents }
    }

    private func existingCatalog(at url: URL) throws -> Data? {
        guard let type = try Self.entryType(at: url) else { return nil }
        guard type == .typeRegular, let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 8192
        else { throw Failure.unexpectedContents }
        let data = try Data(contentsOf: url)
        guard try ownsCatalog(data) else { throw Failure.unexpectedContents }
        return data
    }

    private static func entryType(at url: URL) throws -> FileAttributeType? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    static func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        guard url.isFileURL, url.resolvingSymlinksInPath().path == url.path else {
            throw Failure.unsafeDestination
        }
        if let type = try entryType(at: url) {
            guard type == .typeDirectory else { throw Failure.unsafeDestination }
        } else {
            try ensureDirectory(url.deletingLastPathComponent())
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }
}
