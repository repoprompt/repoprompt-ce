import Darwin
import Foundation

package extension DomainWorkspaceStoragePath {
    /// Outstanding writes still carry the old name. Neither spelling may hide prior history.
    static func permitsRename(id: UUID, name: String, to newName: String, document: URL) -> Bool {
        let directory = document.deletingLastPathComponent().standardizedFileURL
        let outgoing = SecondaryHistory(id: id, name: name, registered: directory, correctingName: true)
        let incoming = SecondaryHistory(id: id, name: newName, registered: directory)
        return outgoing.permitsRename && incoming.permitsRename
    }

    /// Earlier writers interpolated the untrimmed display name, including slashes.
    /// Neither spelling can ever supply a transcript or a save destination.
    struct SecondaryHistory: Equatable {
        private let registered: URL
        private let candidates: [String]

        package init(id: UUID, name: String, registered: URL) {
            self.init(id: id, name: name, registered: registered, correctingName: false)
        }

        fileprivate init(id: UUID, name: String, registered: URL, correctingName: Bool) {
            self.registered = registered
            let sanitized = DomainWorkspaceStoragePath.directoryName(name: name, id: id)
            var raw = DomainWorkspaceStoragePath.rawDirectoryName(name: name, id: id)
            if correctingName, !sanitized.utf8.elementsEqual(raw.utf8) {
                // A legacy writer treated "." as the current directory. Probe that location
                // only to veto a correction. Never resolve ".." against the storage root.
                let parts = Self.components(raw)
                if parts.contains("..") {
                    raw = sanitized
                } else if parts.contains(".") {
                    raw = parts.filter { $0 != "." }.joined(separator: "/")
                }
            }
            let names = sanitized.utf8.elementsEqual(raw.utf8) ? [sanitized] : [sanitized, raw]
            candidates = names.filter { !$0.utf8.elementsEqual(registered.lastPathComponent.utf8) }
        }

        package func contains(folder: String, filename: String? = nil) throws -> Bool {
            try matches(folder: folder) { directory in
                guard let filename else { return true }
                guard Self.validComponent(filename) else { throw CocoaError(.fileReadUnknown) }
                var entry = stat()
                if fstatat(directory, filename, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard entry.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
                    return true
                }
                guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
                return false
            }
        }

        package static func validComponent(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(UInt8(ascii: "/"))
        }

        fileprivate var permitsRename: Bool {
            do {
                for (folder, prefix) in [("AgentSessions", "AgentSession-"), ("Chats", "ChatSession-")] {
                    if try matches(folder: folder, check: { try Self.containsTranscript($0, prefix: prefix) }) { return false }
                }
                return true
            } catch { return false }
        }

        private static func components(_ name: String) -> [String] {
            name.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
        }

        private func matches(folder: String, check: (Int32) throws -> Bool) throws -> Bool {
            guard !candidates.isEmpty else { return false }
            guard Self.validComponent(folder) else { throw CocoaError(.fileReadUnknown) }
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
            let root = open(registered.deletingLastPathComponent().path, flags | O_NOFOLLOW)
            guard root >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { close(root) }
            var primary = stat()
            let exists = fstatat(root, registered.lastPathComponent, &primary, AT_SYMLINK_NOFOLLOW) == 0
            if exists {
                guard primary.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
            } else if errno != ENOENT {
                throw CocoaError(.fileReadUnknown)
            }

            for name in candidates {
                // POSIX treats repeated separators as one. Keep dot components for rejection
                // and preserve every slash in the separately sanitized spelling.
                let parts = Self.components(name)
                guard parts.allSatisfy(Self.validComponent) else {
                    throw CocoaError(.fileReadUnknown)
                }
                let relative = parts.count > 1 ? parts.joined(separator: "/") : name
                let other = openat(root, relative, flags | O_NOFOLLOW_ANY)
                if other < 0, errno == ENOENT { continue }
                guard other >= 0 else { throw CocoaError(.fileReadUnknown) }
                defer { close(other) }
                var identity = stat()
                guard fstat(other, &identity) == 0 else { throw CocoaError(.fileReadUnknown) }
                if exists, primary.st_dev == identity.st_dev, primary.st_ino == identity.st_ino { continue }
                let child = openat(other, folder, flags | O_NOFOLLOW)
                if child < 0, errno == ENOENT { continue }
                guard child >= 0 else { throw CocoaError(.fileReadUnknown) }
                defer { close(child) }
                if try check(child) { return true }
            }
            return false
        }

        /// Only rename needs a listing. Stop on the first potential transcript.
        private static func containsTranscript(_ directory: Int32, prefix: String) throws -> Bool {
            let fd = fcntl(directory, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            guard let stream = fdopendir(fd) else {
                close(fd)
                throw CocoaError(.fileReadUnknown)
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw CocoaError(.fileReadUnknown) }
                    return false
                }
                let length = Int(entry.pointee.d_namlen) + 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: length) { String(cString: $0) }
                }
                if name.hasPrefix(prefix), name.lowercased().hasSuffix(".json") { return true }
            }
        }
    }
}
