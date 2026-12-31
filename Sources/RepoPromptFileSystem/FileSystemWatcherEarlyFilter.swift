import CoreServices
import Foundation

/// Filters only callback entries proven ignored by the current immutable root rules.
package final class FileSystemWatcherEarlyFilter: @unchecked Sendable {
    package struct Result {
        package let payload: FSEventCallbackPayload?
        package let filteredEntryCount: Int
    }

    #if DEBUG
        package struct Snapshot: Equatable {
            package let isValid: Bool
            package let filteredEntryCount: UInt64
        }
    #endif

    private let lock = NSLock()
    private let standardizedRootPath: String
    private let rootPrefix: String
    private var rules: IgnoreRulesSnapshot?
    private var generation: UInt64 = 0
    private var explicitlyManagedIgnoredFiles = Set<String>()
    private var filteredEntryCount: UInt64 = 0

    package init(rootPath: String) {
        standardizedRootPath = (rootPath as NSString).standardizingPath
        rootPrefix = standardizedRootPath.hasSuffix("/") ? standardizedRootPath : standardizedRootPath + "/"
    }

    @discardableResult
    package func invalidate() -> UInt64 {
        lock.lock()
        generation &+= 1
        rules = nil
        let currentGeneration = generation
        lock.unlock()
        return currentGeneration
    }

    package func currentGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    package func install(_ snapshot: IgnoreRulesSnapshot, generation expectedGeneration: UInt64) {
        lock.lock()
        if generation == expectedGeneration {
            rules = snapshot
        }
        lock.unlock()
    }

    package func addExplicitlyManagedIgnoredFile(_ relativePath: String) {
        lock.lock()
        explicitlyManagedIgnoredFiles.insert(relativePath)
        lock.unlock()
    }

    package func removeExplicitlyManagedIgnoredFile(_ relativePath: String) {
        lock.lock()
        explicitlyManagedIgnoredFiles.remove(relativePath)
        lock.unlock()
    }

    package func containsExplicitlyManagedIgnoredFile(_ relativePath: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return explicitlyManagedIgnoredFiles.contains(relativePath)
    }

    package func filter(_ payload: FSEventCallbackPayload) -> Result {
        guard !payload.entries.isEmpty else {
            return Result(payload: nil, filteredEntryCount: 0)
        }
        if payload.entries.contains(where: { Self.isIgnoreControlPath($0.path) }) {
            invalidate()
            return Result(payload: payload, filteredEntryCount: 0)
        }
        if payload.entries.contains(where: { Self.hasRecoveryFlags($0.flags) }) {
            return Result(payload: payload, filteredEntryCount: 0)
        }

        lock.lock()
        guard let rules else {
            lock.unlock()
            return Result(payload: payload, filteredEntryCount: 0)
        }

        var retainedEntries: [FSEventCallbackEntry] = []
        retainedEntries.reserveCapacity(payload.entries.count)
        var filteredCount = 0
        for entry in payload.entries {
            if isProvablyIgnored(entry, rules: rules) {
                filteredCount += 1
            } else {
                retainedEntries.append(entry)
            }
        }
        filteredEntryCount &+= UInt64(filteredCount)
        lock.unlock()

        return Result(
            payload: retainedEntries.isEmpty ? nil : FSEventCallbackPayload(entries: retainedEntries),
            filteredEntryCount: filteredCount
        )
    }

    #if DEBUG
        package func snapshotForTesting() -> Snapshot {
            lock.lock()
            defer { lock.unlock() }
            return Snapshot(
                isValid: rules != nil,
                filteredEntryCount: filteredEntryCount
            )
        }
    #endif

    /// Called with `lock` held.
    private func isProvablyIgnored(_ entry: FSEventCallbackEntry, rules: IgnoreRulesSnapshot) -> Bool {
        let rawFlags = UInt32(entry.flags)
        let isFile = (rawFlags & UInt32(kFSEventStreamEventFlagItemIsFile)) != 0
        let isDirectory = (rawFlags & UInt32(kFSEventStreamEventFlagItemIsDir)) != 0
        let isSymlink = (rawFlags & UInt32(kFSEventStreamEventFlagItemIsSymlink)) != 0
        guard isFile != isDirectory, !isSymlink else { return false }

        let relativeSubpath: Substring
        if let fastRelative = Self.fastRelativeSubpathIfCanonical(entry.path, rootPrefix: rootPrefix) {
            relativeSubpath = fastRelative
        } else {
            let standardizedPath = (entry.path as NSString).standardizingPath
            guard standardizedPath.hasPrefix(rootPrefix) else { return false }
            relativeSubpath = standardizedPath.dropFirst(rootPrefix.count)
        }
        guard !relativeSubpath.isEmpty else { return false }
        if !explicitlyManagedIgnoredFiles.isEmpty,
           explicitlyManagedIgnoredFiles.contains(String(relativeSubpath))
        {
            return false
        }

        let components = relativeSubpath.split(separator: "/")
        guard !components.isEmpty else { return false }
        let mayRequireTraversal = rules.mayRequireTraversal
        var prefixComponents: [Substring] = []
        prefixComponents.reserveCapacity(components.count)
        for (index, component) in components.enumerated() {
            prefixComponents.append(component)
            let isLast = index == components.count - 1
            let candidateIsDirectory = !isLast || isDirectory
            if rules.isIgnored(relativePathComponents: prefixComponents, isDirectory: candidateIsDirectory) {
                if !isLast, mayRequireTraversal,
                   rules.requiresTraversal(for: prefixComponents.joined(separator: "/"))
                {
                    continue
                }
                return true
            }
        }
        return false
    }

    /// Returns the relative subpath without ObjC `NSString.standardizingPath` bridging when `path`
    /// already starts with the pre-standardized `rootPrefix` and its suffix contains no empty,
    /// `.`, or `..` segments or trailing slash.
    private static func fastRelativeSubpathIfCanonical(_ path: String, rootPrefix: String) -> Substring? {
        guard path.hasPrefix(rootPrefix) else { return nil }
        let suffix = path.dropFirst(rootPrefix.count)
        let utf8 = suffix.utf8
        guard !utf8.isEmpty else { return nil }
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        var segmentLength = 0
        var dotCount = 0
        for byte in utf8 {
            if byte == slash {
                if segmentLength == 0 || (segmentLength <= 2 && dotCount == segmentLength) {
                    return nil
                }
                segmentLength = 0
                dotCount = 0
            } else {
                if byte == dot {
                    dotCount += 1
                }
                segmentLength += 1
            }
        }
        guard segmentLength > 0, !(segmentLength <= 2 && dotCount == segmentLength) else {
            return nil
        }
        return suffix
    }

    private static func isIgnoreControlPath(_ path: String) -> Bool {
        let utf8 = path.utf8
        let slash = UInt8(ascii: "/")
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != slash { break }
            end = prev
        }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == slash { break }
            start = prev
        }
        let name = utf8[start ..< end]
        switch name.count {
        case 10:
            return asciiEqualsLowercase(name, ".gitignore")
        case 12:
            return asciiEqualsLowercase(name, ".repo_ignore")
        case 13:
            return asciiEqualsLowercase(name, ".cursorignore")
        default:
            return false
        }
    }

    private static func asciiEqualsLowercase(_ bytes: Substring.UTF8View, _ expectedLowercase: StaticString) -> Bool {
        expectedLowercase.withUTF8Buffer { expected in
            guard bytes.count == expected.count else { return false }
            var index = bytes.startIndex
            for expectedByte in expected {
                let raw = bytes[index]
                let lowered = (raw >= UInt8(ascii: "A") && raw <= UInt8(ascii: "Z")) ? (raw &+ 32) : raw
                if lowered != expectedByte { return false }
                index = bytes.index(after: index)
            }
            return true
        }
    }

    private static func hasRecoveryFlags(_ flags: FSEventStreamEventFlags) -> Bool {
        let mask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
        )
        return (flags & mask) != 0
    }
}
