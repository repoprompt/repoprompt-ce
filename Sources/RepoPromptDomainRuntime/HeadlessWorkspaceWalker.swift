import Darwin
import Foundation
import RepoPromptC

/// Fast, deterministic, `.gitignore`-aware POSIX directory walker for headless workspace tools
/// (`file_search`, `get_file_tree`, and `get_code_structure`).
///
/// Uses descriptor-relative metadata and sorted directory entries to avoid per-file
/// `FileManager.enumerator` / `URL` bridging overhead, while pruning hidden entries, macOS
/// package bundles, and `.gitignore`-excluded directories before descending into them.
package enum HeadlessWorkspaceWalker {
    private static let maxGitignoreBytes = 256 * 1024

    /// Package extensions skipped to preserve `FileManager.DirectoryEnumerationOptions.skipsPackageDescendants`
    /// without invoking CoreServices/LaunchServices per directory.
    private static let skippedPackageExtensions: Set<String> = [
        "app",
        "appex",
        "bundle",
        "dsym",
        "framework",
        "kext",
        "mdimporter",
        "pkg",
        "playground",
        "plugin",
        "prefpane",
        "qlgenerator",
        "saver",
        "xcarchive",
        "xcframework",
        "xcodeproj",
        "xcresult",
        "xcworkspace",
        "xpc"
    ]

    package struct RootDescriptor {
        package let physicalPath: String
        package let logicalPath: String

        package init(url: URL) throws {
            logicalPath = url.path
            physicalPath = try MCPDomainHeadlessFileReader.physicalPath(url)
        }
    }

    package struct VisitedEntry {
        package let fullPath: String
        package let relativePath: String
        package let name: String
        let fileSize: Int
        package let lowercasedDotExtension: String
        package let canonicalRootPath: String
    }

    private enum FastMatcher {
        case none
        case anchoredLiteral
        case basenameLiteral
        case basenameSuffix(String)
    }

    private struct GitignoreRule {
        let pattern: String
        let isNegation: Bool
        let directoryOnly: Bool
        let anchored: Bool
        let fastMatcher: FastMatcher

        func matches(scopedRelativePath: String, entryName: String, isDirectory: Bool) -> Bool {
            if directoryOnly, !isDirectory {
                return false
            }
            switch fastMatcher {
            case .anchoredLiteral:
                return scopedRelativePath == pattern
            case .basenameLiteral:
                return entryName == pattern
            case let .basenameSuffix(suffix):
                return entryName.hasSuffix(suffix)
            case .none:
                return pattern.withCString { patternC in
                    // Ancestors were matched at descent. A negated directory must
                    // not get excluded again by a basename glob on its children.
                    (anchored ? scopedRelativePath : entryName).withCString { pathC in
                        let result = anchored
                            ? repo_gitignore_match_anchored(patternC, pathC)
                            : repo_gitignore_match_anywhere(patternC, pathC)
                        return result == 0
                    }
                }
            }
        }
    }

    private struct GitignoreScope {
        let scopePrefix: String
        let rules: [GitignoreRule]
        let hasNegations: Bool
        // O(1) positive prefilters: when `ignored == false`, if none of these match,
        // no positive rule in this scope can match (100% sound short-circuit).
        let positiveBasenameAny: Set<String>
        let positiveBasenameDirOnly: Set<String>
        let positiveAnchoredAny: Set<String>
        let positiveAnchoredDirOnly: Set<String>
        let positiveDotSuffixAny: Set<String>
        let positiveDotSuffixDirOnly: Set<String>
        let positiveAnchoredPrefixRules: [(prefix: String, directoryOnly: Bool)]
        let positiveFallbackAny: [GitignoreRule]
        let positiveFallbackDirOnly: [GitignoreRule]

        init(scopePrefix: String, rules: [GitignoreRule]) {
            self.scopePrefix = scopePrefix
            self.rules = rules
            var hasNegations = false
            var baseAny: Set<String> = []
            var baseDir: Set<String> = []
            var anchAny: Set<String> = []
            var anchDir: Set<String> = []
            var sufAny: Set<String> = []
            var sufDir: Set<String> = []
            var prefRules: [(prefix: String, directoryOnly: Bool)] = []
            var fbAny: [GitignoreRule] = []
            var fbDir: [GitignoreRule] = []

            for rule in rules {
                if rule.isNegation {
                    hasNegations = true
                    continue
                }
                switch rule.fastMatcher {
                case .basenameLiteral:
                    if rule.directoryOnly { baseDir.insert(rule.pattern) } else { baseAny.insert(rule.pattern) }
                case .anchoredLiteral:
                    if rule.directoryOnly { anchDir.insert(rule.pattern) } else { anchAny.insert(rule.pattern) }
                case let .basenameSuffix(suffix):
                    if suffix.count > 1, suffix.hasPrefix("."), !suffix.dropFirst().contains(".") {
                        if rule.directoryOnly { sufDir.insert(suffix) } else { sufAny.insert(suffix) }
                    } else if rule.directoryOnly {
                        fbDir.append(rule)
                    } else {
                        fbAny.append(rule)
                    }
                case .none:
                    if rule.anchored, let literalPrefix = Self.extractAnchoredLiteralPrefix(rule.pattern) {
                        prefRules.append((literalPrefix, rule.directoryOnly))
                    } else if rule.directoryOnly {
                        fbDir.append(rule)
                    } else {
                        fbAny.append(rule)
                    }
                }
            }

            self.hasNegations = hasNegations
            positiveBasenameAny = baseAny
            positiveBasenameDirOnly = baseDir
            positiveAnchoredAny = anchAny
            positiveAnchoredDirOnly = anchDir
            positiveDotSuffixAny = sufAny
            positiveDotSuffixDirOnly = sufDir
            positiveAnchoredPrefixRules = prefRules
            positiveFallbackAny = fbAny
            positiveFallbackDirOnly = fbDir
        }

        func mayMatchPositive(
            scopedRelativePath: String,
            entryName: String,
            dotExtension: String,
            isDirectory: Bool
        ) -> Bool {
            if positiveBasenameAny.contains(entryName) { return true }
            if isDirectory, positiveBasenameDirOnly.contains(entryName) { return true }
            if !dotExtension.isEmpty {
                if positiveDotSuffixAny.contains(dotExtension) { return true }
                if isDirectory, positiveDotSuffixDirOnly.contains(dotExtension) { return true }
            }
            if !positiveAnchoredAny.isEmpty, positiveAnchoredAny.contains(scopedRelativePath) { return true }
            if isDirectory, !positiveAnchoredDirOnly.isEmpty, positiveAnchoredDirOnly.contains(scopedRelativePath) {
                return true
            }
            for item in positiveAnchoredPrefixRules {
                if item.directoryOnly, !isDirectory { continue }
                if scopedRelativePath.hasPrefix(item.prefix) { return true }
            }
            for rule in positiveFallbackAny where rule.matches(scopedRelativePath: scopedRelativePath, entryName: entryName, isDirectory: isDirectory) {
                return true
            }
            if isDirectory {
                for rule in positiveFallbackDirOnly where rule.matches(scopedRelativePath: scopedRelativePath, entryName: entryName, isDirectory: true) {
                    return true
                }
            }
            return false
        }

        private static func extractAnchoredLiteralPrefix(_ pattern: String) -> String? {
            var prefixEnd = pattern.startIndex
            var lastSlashAfterLiteral: String.Index?
            var idx = pattern.startIndex
            while idx < pattern.endIndex {
                let ch = pattern[idx]
                if ch == "*" || ch == "?" || ch == "[" || ch == "\\" {
                    break
                }
                let next = pattern.index(after: idx)
                if ch == "/" {
                    lastSlashAfterLiteral = next
                }
                prefixEnd = next
                idx = next
            }
            if let slash = lastSlashAfterLiteral, slash > pattern.startIndex {
                return String(pattern[..<slash])
            }
            if prefixEnd > pattern.startIndex {
                return String(pattern[..<prefixEnd])
            }
            return nil
        }
    }

    private struct DirectoryItem {
        let name: String
        let isDirectory: Bool
        let size: Int
    }

    // MARK: - Public Entry Points

    /// Enumerates regular files under `roots` for `file_search`, pruning hidden entries, package
    /// bundles, and `.gitignore`-excluded subtrees.
    static func searchCandidates(
        under roots: [RootDescriptor],
        cancellation: DomainBlockingCancellation,
        include: (VisitedEntry) -> Bool
    ) throws -> [HeadlessFileSearchEngine.CandidateFile] {
        var candidates: [HeadlessFileSearchEngine.CandidateFile] = []
        candidates.reserveCapacity(512)

        for root in roots {
            var scopes: [GitignoreScope] = []
            try walkDirectory(
                cancellation: cancellation,
                dirPath: root.physicalPath,
                relativeDirPath: "",
                canonicalRootPath: root.logicalPath,
                depth: 1,
                maxDepth: Int.max,
                scopes: &scopes,
                onDirectory: { _, _, _, _ in true },
                onRegularFile: { entry, _ in
                    guard include(entry) else { return true }
                    candidates.append(HeadlessFileSearchEngine.CandidateFile(
                        path: entry.fullPath,
                        relativePath: entry.relativePath,
                        fileSize: entry.fileSize
                    ))
                    return true
                }
            )
        }

        return candidates
    }

    /// Enumerates regular files under `roots` up to an optional `limit` (stopping the walk as soon
    /// as `limit` matching files are collected).
    package static func regularFiles(
        under roots: [RootDescriptor],
        workspaceRoots: [RootDescriptor] = [],
        limit: Int? = nil,
        cancellation: DomainBlockingCancellation,
        include: (VisitedEntry) -> Bool = { _ in true }
    ) throws -> [URL] {
        if let limit, limit <= 0 {
            return []
        }
        var results: [URL] = []
        if let limit {
            results.reserveCapacity(min(limit, 512))
        }

        for root in roots {
            if let limit, results.count >= limit {
                break
            }
            guard let ancestor = try ancestorContext(
                for: root, workspaceRoots: workspaceRoots, cancellation: cancellation
            ) else { continue }
            var scopes = ancestor.scopes
            try walkDirectory(
                cancellation: cancellation,
                dirPath: root.physicalPath,
                relativeDirPath: ancestor.relativeDirPath,
                canonicalRootPath: ancestor.canonicalRootPath,
                depth: 1,
                maxDepth: Int.max,
                scopes: &scopes,
                onDirectory: { _, _, _, _ in
                    guard let limit else { return true }
                    return results.count < limit
                },
                onRegularFile: { entry, _ in
                    if let limit, results.count >= limit {
                        return false
                    }
                    if include(entry) {
                        let path = joinPath(entry.canonicalRootPath, entry.relativePath)
                        results.append(URL(fileURLWithPath: path, isDirectory: false))
                    }
                    if let limit {
                        return results.count < limit
                    }
                    return true
                }
            )
        }

        return results
    }

    /// Renders an indented directory tree up to `maxDepth`, pruning hidden entries, package
    /// descendants, and `.gitignore`-excluded subtrees.
    package static func treeLines(
        root: URL,
        workspaceRoots: [RootDescriptor] = [],
        maxDepth: Int,
        cancellation: DomainBlockingCancellation
    ) throws -> [String] {
        let descriptor = try RootDescriptor(url: root)
        var lines: [String] = [root.lastPathComponent + "/"]
        guard maxDepth > 0 else { return lines }

        guard let ancestor = try ancestorContext(
            for: descriptor, workspaceRoots: workspaceRoots, cancellation: cancellation
        ) else { return lines }
        var scopes = ancestor.scopes
        try walkDirectory(
            cancellation: cancellation,
            dirPath: descriptor.physicalPath,
            relativeDirPath: ancestor.relativeDirPath,
            canonicalRootPath: ancestor.canonicalRootPath,
            depth: 1,
            maxDepth: maxDepth,
            scopes: &scopes,
            onDirectory: { name, depth, isPackage, _ in
                lines.append(String(repeating: "  ", count: depth) + name + "/")
                return !isPackage && depth < maxDepth
            },
            onRegularFile: { entry, depth in
                lines.append(String(repeating: "  ", count: depth) + entry.name)
                return true
            }
        )

        return lines
    }

    /// A direct subtree request must pass the same directory checks as a walk from the root.
    private static func ancestorContext(
        for target: RootDescriptor, workspaceRoots: [RootDescriptor], cancellation: DomainBlockingCancellation
    ) throws -> (scopes: [GitignoreScope], relativeDirPath: String, canonicalRootPath: String)? {
        if workspaceRoots.isEmpty || workspaceRoots.contains(where: { $0.physicalPath == target.physicalPath }) {
            return ([], "", target.logicalPath)
        }
        guard let root = workspaceRoots.filter({
            target.physicalPath.hasPrefix($0.physicalPath == "/" ? "/" : $0.physicalPath + "/")
        }).max(by: { $0.physicalPath.count < $1.physicalPath.count }) else { return nil }

        var scopes: [GitignoreScope] = []
        var directory = root.physicalPath
        var relative = ""
        for part in target.physicalPath.dropFirst(directory.count).split(separator: "/") {
            try cancellation.check()
            let name = String(part)
            guard !name.hasPrefix(".") else { return nil }
            if let rules = try loadGitignoreRules(at: joinPath(directory, ".gitignore"), cancellation: cancellation) {
                scopes.append(GitignoreScope(scopePrefix: relative, rules: rules))
            }
            relative = relative.isEmpty ? name : relative + "/" + name
            directory = joinPath(directory, name)
            let suffix = dotExtension(of: name)
            guard !isIgnored(relativePath: relative, entryName: name, dotExtension: suffix, isDirectory: true, scopes: scopes),
                  let fd = try? MCPDomainHeadlessFileReader.openWithoutSymlinks(directory, directory: true)
            else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) == 0,
                  !isPackage(directory, dotExtension: suffix)
            else { return nil }
        }
        return (scopes, relative, root.logicalPath)
    }

    // MARK: - Core POSIX DFS Walker

    /// Close the directory before visiting its children, even when enumeration throws.
    private static func contents(
        of path: String, cancellation: DomainBlockingCancellation
    ) throws -> ([DirectoryItem], Bool) {
        guard let fd = try? MCPDomainHeadlessFileReader.openWithoutSymlinks(path, directory: true) else {
            return ([], false)
        }
        guard let dir = fdopendir(fd) else {
            close(fd)
            return ([], false)
        }
        defer { closedir(dir) }
        var items: [DirectoryItem] = []
        var hasGitignore = false
        while true {
            try cancellation.check()
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
            let type = Int32(entry.pointee.d_type)
            guard type == DT_DIR || type == DT_REG || type == DT_UNKNOWN else { continue }
            let length = Int(entry.pointee.d_namlen)
            guard length > 0, let name = decodeEntryName(entry, length: length) else { continue }
            if name.hasPrefix(".") {
                if name == ".gitignore" { hasGitignore = true }
                continue
            }
            // d_type does not include Finder's hidden bit. Keep this lookup relative
            // to the open directory and never follow a replacement symlink.
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_flags & UInt32(UF_HIDDEN) == 0
            else { continue }
            let mode = info.st_mode & S_IFMT
            guard mode == S_IFDIR || mode == S_IFREG else { continue }
            items.append(DirectoryItem(name: name, isDirectory: mode == S_IFDIR, size: Int(info.st_size)))
        }
        return (items, hasGitignore)
    }

    @discardableResult
    private static func walkDirectory(
        cancellation: DomainBlockingCancellation,
        dirPath: String,
        relativeDirPath: String,
        canonicalRootPath: String,
        depth: Int,
        maxDepth: Int,
        scopes: inout [GitignoreScope],
        onDirectory: (_ name: String, _ depth: Int, _ isPackage: Bool, _ relativePath: String) -> Bool,
        onRegularFile: (VisitedEntry, Int) -> Bool
    ) throws -> Bool {
        try cancellation.check()
        guard depth <= maxDepth else { return true }
        let listing = try contents(of: dirPath, cancellation: cancellation)
        var items = listing.0
        let hasGitignore = listing.1
        guard !items.isEmpty else { return true }
        items.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }

        var pushedScope = false
        if hasGitignore {
            let gitignorePath = joinPath(dirPath, ".gitignore")
            if let rules = try loadGitignoreRules(at: gitignorePath, cancellation: cancellation) {
                scopes.append(GitignoreScope(scopePrefix: relativeDirPath, rules: rules))
                pushedScope = true
            }
        }
        defer {
            if pushedScope {
                scopes.removeLast()
            }
        }

        for item in items {
            try cancellation.check()
            let childRelPath = relativeDirPath.isEmpty ? item.name : (relativeDirPath + "/" + item.name)
            let dotExt = dotExtension(of: item.name)
            if !scopes.isEmpty, isIgnored(
                relativePath: childRelPath,
                entryName: item.name,
                dotExtension: dotExt,
                isDirectory: item.isDirectory,
                scopes: scopes
            ) {
                continue
            }

            let childFullPath = joinPath(dirPath, item.name)
            if item.isDirectory {
                let isPackage = Self.isPackage(childFullPath, dotExtension: dotExt)
                let shouldDescend = onDirectory(item.name, depth, isPackage, childRelPath)
                if shouldDescend, !isPackage, depth < maxDepth {
                    let keepGoing = try walkDirectory(
                        cancellation: cancellation,
                        dirPath: childFullPath,
                        relativeDirPath: childRelPath,
                        canonicalRootPath: canonicalRootPath,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        scopes: &scopes,
                        onDirectory: onDirectory,
                        onRegularFile: onRegularFile
                    )
                    if !keepGoing {
                        return false
                    }
                }
            } else {
                let entry = VisitedEntry(
                    fullPath: childFullPath,
                    relativePath: childRelPath,
                    name: item.name,
                    fileSize: item.size,
                    lowercasedDotExtension: dotExt.lowercased(),
                    canonicalRootPath: canonicalRootPath
                )
                if !onRegularFile(entry, depth) {
                    return false
                }
            }
        }

        return true
    }

    // MARK: - Gitignore Loading & Evaluation

    private static func loadGitignoreRules(
        at path: String, cancellation: DomainBlockingCancellation
    ) throws -> [GitignoreRule]? {
        guard let fd = try? MCPDomainHeadlessFileReader.openWithoutSymlinks(path) else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maxGitignoreBytes
        else { return nil }
        let totalRead = Int(info.st_size)
        let bytes = try MCPDomainHeadlessFileReader.readExactly(fd, count: totalRead, cancellation: cancellation)
        var rules: [GitignoreRule] = []
        var lineStart = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var index = lineStart
        while index <= totalRead {
            if index % 4096 == 0 { try cancellation.check() }
            let isEOL = (index == totalRead) || (bytes[index] == 0x0A)
            if isEOL {
                var lineEnd = index
                if lineEnd > lineStart, bytes[lineEnd - 1] == 0x0D {
                    lineEnd -= 1
                }
                if lineEnd > lineStart {
                    let slice = bytes[lineStart ..< lineEnd]
                    if let line = String(bytes: slice, encoding: .utf8) {
                        var parsed = repo_gitignore_pattern()
                        let didParse = line.withCString { lineC in
                            repo_parse_gitignore_line(lineC, &parsed)
                        }
                        if didParse {
                            let patternStr = withUnsafeBytes(of: parsed.pattern) { rawBytes -> String in
                                let cStr = rawBytes.bindMemory(to: CChar.self).baseAddress!
                                return String(cString: cStr)
                            }
                            if !patternStr.isEmpty {
                                let anchored = parsed.absolute || patternStr.contains("/")
                                let fastMatcher = makeFastMatcher(pattern: patternStr, anchored: anchored)
                                rules.append(GitignoreRule(
                                    pattern: patternStr,
                                    isNegation: parsed.is_negation,
                                    directoryOnly: parsed.directory_only,
                                    anchored: anchored,
                                    fastMatcher: fastMatcher
                                ))
                            }
                        }
                    }
                }
                lineStart = index + 1
            }
            index += 1
        }

        return rules.isEmpty ? nil : rules
    }

    private static func isIgnored(
        relativePath: String,
        entryName: String,
        dotExtension: String,
        isDirectory: Bool,
        scopes: [GitignoreScope]
    ) -> Bool {
        var ignored = false
        for scope in scopes {
            let scopedRelPath: String
            if scope.scopePrefix.isEmpty {
                scopedRelPath = relativePath
            } else {
                let prefixLen = scope.scopePrefix.utf8.count
                // relativePath is guaranteed to start with scopePrefix + "/"
                let dropCount = prefixLen + 1
                guard relativePath.utf8.count > dropCount else { continue }
                let startIndex = relativePath.utf8.index(relativePath.utf8.startIndex, offsetBy: dropCount)
                scopedRelPath = String(relativePath[startIndex...])
            }

            if !ignored {
                guard scope.mayMatchPositive(
                    scopedRelativePath: scopedRelPath,
                    entryName: entryName,
                    dotExtension: dotExtension,
                    isDirectory: isDirectory
                ) else {
                    continue
                }
            } else if !scope.hasNegations {
                continue
            }

            for rule in scope.rules {
                // Skip rules that cannot change the current decision.
                if rule.isNegation == !ignored {
                    continue
                }
                if rule.matches(scopedRelativePath: scopedRelPath, entryName: entryName, isDirectory: isDirectory) {
                    ignored = !rule.isNegation
                }
            }
        }
        return ignored
    }

    // MARK: - Helpers

    private static func decodeEntryName(_ entryPtr: UnsafeMutablePointer<dirent>, length: Int) -> String? {
        withUnsafePointer(to: entryPtr.pointee.d_name) { namePtr in
            let rawBytes = UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self)
            let buffer = UnsafeBufferPointer(start: rawBytes, count: length)
            return String(bytes: buffer, encoding: .utf8)
        }
    }

    @inline(__always)
    private static func joinPath(_ base: String, _ component: String) -> String {
        if base == "/" {
            return "/" + component
        }
        return base + "/" + component
    }

    private static func dotExtension(of fileName: String) -> String {
        let utf8 = fileName.utf8
        var idx = utf8.endIndex
        while idx > utf8.startIndex {
            idx = utf8.index(before: idx)
            if utf8[idx] == 0x2E { // '.'
                guard idx != utf8.startIndex else { return "" }
                let afterDot = utf8.index(after: idx)
                guard afterDot < utf8.endIndex else { return "" }
                return String(fileName[idx...])
            }
        }
        return ""
    }

    private static func isPackage(_ path: String, dotExtension: String) -> Bool {
        if skippedPackageExtensions.contains(dotExtension.dropFirst().lowercased()) { return true }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    private static func makeFastMatcher(pattern: String, anchored: Bool) -> FastMatcher {
        if !containsWildcardOrEscape(pattern) {
            return anchored ? .anchoredLiteral : .basenameLiteral
        }
        if !anchored, pattern.hasPrefix("*"), pattern.count > 1 {
            let suffix = String(pattern.dropFirst())
            if !suffix.contains("/"), !containsWildcardOrEscape(suffix) {
                return .basenameSuffix(suffix)
            }
        }
        return .none
    }

    private static func containsWildcardOrEscape(_ pattern: String) -> Bool {
        for byte in pattern.utf8 {
            if byte == 0x2A || byte == 0x3F || byte == 0x5B || byte == 0x5C { // * ? [ \
                return true
            }
        }
        return false
    }
}
