import Darwin
import Foundation
import RepoPromptC

/// Fast, deterministic, `.gitignore`-aware POSIX directory walker for headless workspace tools
/// (`file_search`, `get_file_tree`, and `get_code_structure`).
///
/// Uses `opendir`/`readdir` with `d_type` fast paths to avoid per-entry `stat()` syscalls and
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

    package struct RootDescriptor: Sendable {
        package let rawPath: String
        package let canonicalPath: String

        package init(url: URL) {
            let raw = Self.trimTrailingSlashes(url.standardizedFileURL.path)
            let canonical = Self.trimTrailingSlashes(url.resolvingSymlinksInPath().standardizedFileURL.path)
            rawPath = raw
            canonicalPath = canonical
        }

        private static func trimTrailingSlashes(_ path: String) -> String {
            guard path.count > 1 else { return path }
            var trimmed = path
            while trimmed.count > 1, trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            return trimmed
        }
    }

    package struct VisitedEntry: Sendable {
        package let fullPath: String
        package let relativePath: String
        package let name: String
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
                    scopedRelativePath.withCString { pathC in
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
                    if suffix.hasPrefix("."), !suffix.dropFirst().contains(".") {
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
        let isRegularFile: Bool
    }

    // MARK: - Public Entry Points

    /// Enumerates regular files under `roots` for `file_search`, pruning hidden entries, package
    /// bundles, and `.gitignore`-excluded subtrees.
    static func searchCandidates(
        under roots: [RootDescriptor],
        include: (VisitedEntry) -> Bool
    ) -> [HeadlessFileSearchEngine.CandidateFile] {
        var candidates: [HeadlessFileSearchEngine.CandidateFile] = []
        candidates.reserveCapacity(512)
        var nextIndex = 0

        for root in roots {
            var scopes: [GitignoreScope] = []
            walkDirectory(
                dirPath: root.rawPath,
                relativeDirPath: "",
                canonicalRootPath: root.canonicalPath,
                depth: 1,
                maxDepth: Int.max,
                scopes: &scopes,
                onDirectory: { _, _, _, _ in true },
                onRegularFile: { entry, _ in
                    guard include(entry) else { return true }
                    candidates.append(HeadlessFileSearchEngine.CandidateFile(
                        index: nextIndex,
                        url: URL(fileURLWithPath: entry.fullPath, isDirectory: false),
                        relativePath: entry.relativePath,
                        fileSize: nil
                    ))
                    nextIndex += 1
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
        include: (VisitedEntry) -> Bool = { _ in true }
    ) -> [URL] {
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
            let ancestor = ancestorContext(for: root, workspaceRoots: workspaceRoots)
            var scopes = ancestor.scopes
            walkDirectory(
                dirPath: root.rawPath,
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
                        results.append(URL(fileURLWithPath: entry.fullPath, isDirectory: false))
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
        maxDepth: Int
    ) -> [String] {
        let descriptor = RootDescriptor(url: root)
        var lines: [String] = [root.lastPathComponent + "/"]
        guard maxDepth > 0 else { return lines }

        let ancestor = ancestorContext(for: descriptor, workspaceRoots: workspaceRoots)
        var scopes = ancestor.scopes
        walkDirectory(
            dirPath: descriptor.rawPath,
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

    private static func ancestorContext(
        for target: RootDescriptor,
        workspaceRoots: [RootDescriptor]
    ) -> (scopes: [GitignoreScope], relativeDirPath: String, canonicalRootPath: String) {
        guard let enclosing = workspaceRoots
            .filter({ root in
                target.canonicalPath != root.canonicalPath
                    && target.canonicalPath.hasPrefix(root.canonicalPath == "/" ? "/" : (root.canonicalPath + "/"))
            })
            .max(by: { $0.canonicalPath.count < $1.canonicalPath.count })
        else {
            return ([], "", target.canonicalPath)
        }

        let prefixLen = enclosing.canonicalPath == "/" ? 1 : (enclosing.canonicalPath.count + 1)
        let relative = String(target.canonicalPath.dropFirst(prefixLen))
        let components = relative.split(separator: "/").map(String.init)
        var scopes: [GitignoreScope] = []
        var currentDir = enclosing.rawPath
        var currentRel = ""

        // Load ancestor `.gitignore` files strictly above `target` (target's own `.gitignore` is loaded by walkDirectory).
        if let rootRules = loadGitignoreRules(at: joinPath(currentDir, ".gitignore")), !rootRules.isEmpty {
            scopes.append(GitignoreScope(scopePrefix: "", rules: rootRules))
        }
        if components.count > 1 {
            for component in components.dropLast() {
                currentDir = joinPath(currentDir, component)
                currentRel = currentRel.isEmpty ? component : (currentRel + "/" + component)
                if let rules = loadGitignoreRules(at: joinPath(currentDir, ".gitignore")), !rules.isEmpty {
                    scopes.append(GitignoreScope(scopePrefix: currentRel, rules: rules))
                }
            }
        }
        return (scopes, relative, enclosing.canonicalPath)
    }

    // MARK: - Core POSIX DFS Walker

    @discardableResult
    private static func walkDirectory(
        dirPath: String,
        relativeDirPath: String,
        canonicalRootPath: String,
        depth: Int,
        maxDepth: Int,
        scopes: inout [GitignoreScope],
        onDirectory: (_ name: String, _ depth: Int, _ isPackage: Bool, _ relativePath: String) -> Bool,
        onRegularFile: (VisitedEntry, Int) -> Bool
    ) -> Bool {
        guard depth <= maxDepth else { return true }
        guard let dir = opendir(dirPath) else { return true }

        var items: [DirectoryItem] = []
        var hasGitignore = false

        while let entryPtr = readdir(dir) {
            let nameLength = Int(entryPtr.pointee.d_namlen)
            guard nameLength > 0 else { continue }
            let firstByte: UInt8 = withUnsafePointer(to: entryPtr.pointee.d_name) { ptr in
                UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self).pointee
            }
            if firstByte == 0x2E { // '.'
                if nameLength == 10 {
                    let name = decodeEntryName(entryPtr, length: nameLength)
                    if name == ".gitignore" {
                        hasGitignore = true
                    }
                }
                continue
            }

            let name = decodeEntryName(entryPtr, length: nameLength)
            let dType = Int32(entryPtr.pointee.d_type)
            let isDir: Bool
            let isReg: Bool
            if dType == DT_REG {
                isDir = false
                isReg = true
            } else if dType == DT_DIR {
                isDir = true
                isReg = false
            } else if dType == DT_LNK {
                // Match FileManager.enumerator's isRegularFileKey behavior: skip symlinks and never follow dir symlinks.
                continue
            } else {
                let childFullPath = joinPath(dirPath, name)
                var statBuf = stat()
                guard lstat(childFullPath, &statBuf) == 0 else { continue }
                let mode = statBuf.st_mode & S_IFMT
                isDir = (mode == S_IFDIR)
                isReg = (mode == S_IFREG)
                if !isDir, !isReg {
                    continue
                }
            }

            items.append(DirectoryItem(name: name, isDirectory: isDir, isRegularFile: isReg))
        }
        closedir(dir)

        guard !items.isEmpty else { return true }
        items.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }

        var pushedScope = false
        if hasGitignore {
            let gitignorePath = joinPath(dirPath, ".gitignore")
            if let rules = loadGitignoreRules(at: gitignorePath), !rules.isEmpty {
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
                let isPackage = isSkippedPackageDirectory(dotExtension: dotExt)
                let shouldDescend = onDirectory(item.name, depth, isPackage, childRelPath)
                if shouldDescend, !isPackage, depth < maxDepth {
                    let keepGoing = walkDirectory(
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
            } else if item.isRegularFile {
                let entry = VisitedEntry(
                    fullPath: childFullPath,
                    relativePath: childRelPath,
                    name: item.name,
                    lowercasedDotExtension: asciiLowercased(dotExt),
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

    private static func loadGitignoreRules(at path: String) -> [GitignoreRule]? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var statBuf = stat()
        guard fstat(fd, &statBuf) == 0 else { return nil }
        let fileSize = Int(statBuf.st_size)
        guard fileSize > 0, fileSize <= maxGitignoreBytes else { return nil }

        var bytes = [UInt8](repeating: 0, count: fileSize)
        var totalRead = 0
        let readOK = bytes.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            while totalRead < fileSize {
                let n = read(fd, base.advanced(by: totalRead), fileSize - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard readOK, totalRead > 0 else { return nil }

        var rules: [GitignoreRule] = []
        var lineStart = 0
        var index = 0
        while index <= totalRead {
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

        return rules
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

    private static func decodeEntryName(_ entryPtr: UnsafeMutablePointer<dirent>, length: Int) -> String {
        withUnsafePointer(to: entryPtr.pointee.d_name) { namePtr in
            let rawBytes = UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self)
            let buffer = UnsafeBufferPointer(start: rawBytes, count: length)
            return String(decoding: buffer, as: UTF8.self)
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

    private static func asciiLowercased(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        var needsLowercase = false
        for byte in value.utf8 {
            if byte >= 0x41, byte <= 0x5A {
                needsLowercase = true
                break
            }
            if byte >= 0x80 {
                return value.lowercased()
            }
        }
        guard needsLowercase else { return value }
        var bytes = Array(value.utf8)
        for index in bytes.indices where bytes[index] >= 0x41 && bytes[index] <= 0x5A {
            bytes[index] &+= 32
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isSkippedPackageDirectory(dotExtension: String) -> Bool {
        guard dotExtension.count > 1 else { return false }
        let ext = asciiLowercased(String(dotExtension.dropFirst()))
        return skippedPackageExtensions.contains(ext)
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
