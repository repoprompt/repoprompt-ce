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

    /// Listings validate many filenames against one registration. Reuse decoded IDs per workspace
    /// document while the regular file, inode, size, mtime and ctime still agree so multi-workspace
    /// validation does not evict peers from a single global slot.
    private struct VerifiedOwner {
        let stamp: AgentSessionDiskWriter.FileStamp
        let id: UUID
    }

    private static let maxCachedOwners = 64
    private static let recentOwners = OSAllocatedUnfairLock<[URL: VerifiedOwner]>(initialState: [:])

    #if DEBUG
        static let afterOwnerReadForTesting = BoxedTaskLocal<(@Sendable (URL, Data) -> Void)?>(nil)
    #endif

    /// Fast-path top-level JSON `"id"` UUID extractor. `WorkspaceModel` encodes `"id"` as its first
    /// top-level field, so reading a memory-mapped multi-MB `workspace.json` faults only the initial
    /// page instead of scanning every compose/stashed tab with `JSONDecoder`. Returns `nil` for
    /// escaped keys/values or non-standard structure so callers fall back to `JSONDecoder`.
    package static func fastDecodeDocumentOwnerID(from bytes: Data) -> UUID? {
        bytes.withUnsafeBytes { rawBuffer -> UUID? in
            let buffer = rawBuffer.bindMemory(to: UInt8.self)
            let count = buffer.count
            var index = 0

            // Skip optional UTF-8 BOM.
            if count >= 3, buffer[0] == 0xEF, buffer[1] == 0xBB, buffer[2] == 0xBF {
                index = 3
            }

            func skipWhitespace() {
                while index < count {
                    switch buffer[index] {
                    case 0x20, 0x09, 0x0A, 0x0D:
                        index += 1
                    default:
                        return
                    }
                }
            }

            func skipJSONString() -> Bool {
                guard index < count, buffer[index] == 0x22 else { return false }
                index += 1
                while index < count {
                    let byte = buffer[index]
                    index += 1
                    if byte == 0x22 {
                        return true
                    }
                    if byte == 0x5C { // '\'
                        guard index < count else { return false }
                        index += 1
                    }
                }
                return false
            }

            func skipJSONValue() -> Bool {
                skipWhitespace()
                guard index < count else { return false }
                switch buffer[index] {
                case 0x22: // '"'
                    return skipJSONString()
                case 0x7B, 0x5B: // '{' or '['
                    var depth = 1
                    index += 1
                    while index < count, depth > 0 {
                        let byte = buffer[index]
                        if byte == 0x22 {
                            guard skipJSONString() else { return false }
                            continue
                        }
                        if byte == 0x7B || byte == 0x5B {
                            depth += 1
                        } else if byte == 0x7D || byte == 0x5D {
                            depth -= 1
                        }
                        index += 1
                    }
                    return depth == 0
                default:
                    let start = index
                    while index < count {
                        switch buffer[index] {
                        case 0x2C, 0x7D, 0x20, 0x09, 0x0A, 0x0D:
                            return index > start
                        default:
                            index += 1
                        }
                    }
                    return index > start
                }
            }

            skipWhitespace()
            guard index < count, buffer[index] == 0x7B else { return nil } // '{'
            index += 1

            while true {
                skipWhitespace()
                guard index < count else { return nil }
                if buffer[index] == 0x7D { // '}'
                    return nil
                }
                guard buffer[index] == 0x22 else { return nil } // '"'
                index += 1
                let keyStart = index
                var keyHasEscape = false
                while index < count {
                    let byte = buffer[index]
                    if byte == 0x22 {
                        break
                    }
                    if byte == 0x5C {
                        keyHasEscape = true
                        index += 2
                    } else {
                        index += 1
                    }
                }
                guard index < count, buffer[index] == 0x22 else { return nil }
                let keyEnd = index
                index += 1

                let isIDKey = !keyHasEscape
                    && (keyEnd - keyStart) == 2
                    && buffer[keyStart] == 0x69 // 'i'
                    && buffer[keyStart + 1] == 0x64 // 'd'

                skipWhitespace()
                guard index < count, buffer[index] == 0x3A else { return nil } // ':'
                index += 1

                if isIDKey {
                    skipWhitespace()
                    guard index < count, buffer[index] == 0x22 else { return nil }
                    index += 1
                    let valueStart = index
                    while index < count {
                        let byte = buffer[index]
                        if byte == 0x22 {
                            break
                        }
                        if byte == 0x5C {
                            return nil
                        }
                        index += 1
                    }
                    guard index < count, buffer[index] == 0x22 else { return nil }
                    let valueLength = index - valueStart
                    guard valueLength == 36 else { return nil }
                    let uuidSlice = UnsafeBufferPointer(
                        start: buffer.baseAddress?.advanced(by: valueStart),
                        count: valueLength
                    )
                    return UUID(uuidString: String(decoding: uuidSlice, as: UTF8.self))
                }

                guard skipJSONValue() else { return nil }
                skipWhitespace()
                guard index < count else { return nil }
                if buffer[index] == 0x2C { // ','
                    index += 1
                    continue
                }
                return nil
            }
        }
    }

    private static func decodeDocumentOwnerID(from bytes: Data) -> UUID? {
        if let fastID = fastDecodeDocumentOwnerID(from: bytes) {
            return fastID
        }
        return (try? JSONDecoder().decode(DocumentOwner.self, from: bytes))?.id
    }

    private func matchesDocumentOwner(_ url: URL) -> Bool {
        guard var stamp = try? AgentSessionDiskWriter.FileStamp.read(url, allowDirectory: false) else { return false }
        if let cached = Self.recentOwners.withLock({ $0[url] }), cached.stamp == stamp {
            return cached.id == workspaceID
        }
        // A second window can atomically save the same workspace during validation.
        // Read its replacement once. Never accept an unstable or different owner.
        for _ in 0 ..< 2 {
            guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let ownerID = Self.decodeDocumentOwnerID(from: bytes),
                  ownerID == workspaceID
            else { return false }
            #if DEBUG
                Self.afterOwnerReadForTesting.get()?(url, bytes)
            #endif
            guard let observed = try? AgentSessionDiskWriter.FileStamp.read(url, allowDirectory: false) else { return false }
            if observed == stamp {
                Self.recentOwners.withLock { cache in
                    if cache.count >= Self.maxCachedOwners, cache[url] == nil, let evicted = cache.keys.first {
                        cache.removeValue(forKey: evicted)
                    }
                    cache[url] = VerifiedOwner(stamp: observed, id: ownerID)
                }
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
