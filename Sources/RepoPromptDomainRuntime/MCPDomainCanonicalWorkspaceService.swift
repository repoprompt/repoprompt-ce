import Foundation
import MCP
import RepoPromptC
import RepoPromptCodeMapCore

package extension DomainPhysicalToolRequest {
    func mcpArguments() throws -> [String: Value] {
        try JSONDecoder().decode([String: Value].self, from: argumentsJSON)
    }
}

package extension DomainPhysicalToolResult {
    static func mcp(_ value: Value) throws -> DomainPhysicalToolResult {
        try DomainPhysicalToolResult(json: JSONEncoder().encode(value))
    }

    static func object(_ value: [String: Value]) throws -> DomainPhysicalToolResult {
        try mcp(.object(value))
    }
}

package struct DomainCanonicalWorkspaceSnapshot {
    package let identity: DomainContextIdentity
    package let roots: [URL]
    package let prompt: String
    package let selection: [String]

    package init(
        identity: DomainContextIdentity,
        roots: [URL],
        prompt: String,
        selection: [String]
    ) {
        self.identity = identity
        self.roots = roots
        self.prompt = prompt
        self.selection = selection
    }
}

package enum DomainCanonicalWorkspaceMutation {
    case setPrompt(String)
    case setSelection([String])
}

package struct DomainCanonicalWorkspaceAdapter {
    package typealias ToolSnapshot = @Sendable (DomainPhysicalToolRequest) async throws -> DomainCanonicalWorkspaceSnapshot
    package typealias ReadSnapshot = @Sendable (DomainPhysicalReadRequest) async throws -> DomainCanonicalWorkspaceSnapshot
    package typealias Mutate = @Sendable (
        DomainPhysicalToolRequest,
        DomainCanonicalWorkspaceMutation
    ) async throws -> DomainCanonicalWorkspaceSnapshot
    package typealias ResolvePath = @Sendable (
        _ rawPath: String,
        _ roots: [URL],
        _ allowMissingLeaf: Bool
    ) throws -> URL

    package let toolSnapshot: ToolSnapshot
    package let readSnapshot: ReadSnapshot
    package let mutate: Mutate
    package let resolvePath: ResolvePath

    package init(
        toolSnapshot: @escaping ToolSnapshot,
        readSnapshot: @escaping ReadSnapshot,
        mutate: @escaping Mutate,
        resolvePath: @escaping ResolvePath
    ) {
        self.toolSnapshot = toolSnapshot
        self.readSnapshot = readSnapshot
        self.mutate = mutate
        self.resolvePath = resolvePath
    }
}

/// Canonical transport-neutral implementation of the standalone workspace capability family.
/// The executable supplies only authoritative snapshot/mutation/path adapters; argument parsing,
/// selection semantics, file reads, search, tree rendering, codemaps, prompt/context projection,
/// mutation admission, and response shapes are owned here.
package struct MCPDomainCanonicalWorkspaceService {
    private let adapter: DomainCanonicalWorkspaceAdapter
    private let fileReadSlotDirectory: URL?
    package let codeMapCache: HeadlessCodeMapCache

    package init(
        adapter: DomainCanonicalWorkspaceAdapter,
        fileReadSlotDirectory: URL? = nil,
        codeMapCache: HeadlessCodeMapCache = HeadlessCodeMapCache()
    ) {
        self.adapter = adapter
        self.fileReadSlotDirectory = fileReadSlotDirectory
        self.codeMapCache = codeMapCache
    }

    package func mutateSelection(_ request: DomainPhysicalToolRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.mcpArguments()
        let snapshot = try await adapter.toolSnapshot(request)
        let op = args["op"]?.stringValue ?? "get"
        var paths = snapshot.selection
        let requested = args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
        switch op {
        case "get", "preview":
            break
        case "clear":
            paths = []
        case "set":
            paths = requested
        case "add":
            for path in requested where !paths.contains(path) {
                paths.append(path)
            }
        case "remove":
            let removed = Set(requested)
            paths.removeAll { removed.contains($0) }
        case "promote", "demote":
            break
        default:
            throw MCPError.invalidParams("unknown manage_selection op: \(op)")
        }
        if paths != snapshot.selection {
            _ = try await adapter.mutate(request, .setSelection(paths))
        }
        return try .object([
            "selection": .array(paths.map(Value.string)),
            "count": .int(paths.count),
            "operation": .string(op)
        ])
    }

    package func inspectCodeStructure(_ request: DomainPhysicalReadRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.request.mcpArguments()
        let snapshot = try await adapter.readSnapshot(request)
        let requested = args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? snapshot.selection
        let snapshotRoots = snapshot.roots
        let resolve = adapter.resolvePath
        let limited = try await DomainBlockingIO.runAdmitted(.io) { cancellation -> [URL] in
            let roots = Self.admittedRoots(snapshotRoots, resolve: resolve)
            let descriptors = try roots.map(HeadlessWorkspaceWalker.RootDescriptor.init(url:))
            let maxFiles = 256
            func supported(_ entry: HeadlessWorkspaceWalker.VisitedEntry) -> Bool {
                CodeMapSyntaxEngine.supportsCodeMap(fileExtension: String(entry.lowercasedDotExtension.dropFirst()))
            }
            if requested.isEmpty {
                return try HeadlessWorkspaceWalker.regularFiles(
                    under: descriptors, limit: maxFiles, cancellation: cancellation, include: supported
                )
            }
            var collected: [URL] = []
            for raw in requested.prefix(maxFiles) {
                try cancellation.check()
                guard collected.count < maxFiles else { break }
                let url = try resolve(raw, roots, false)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    let directory = try HeadlessWorkspaceWalker.RootDescriptor(url: url)
                    collected += try HeadlessWorkspaceWalker.regularFiles(
                        under: [directory], workspaceRoots: descriptors, limit: maxFiles - collected.count,
                        cancellation: cancellation, include: supported
                    )
                } else if CodeMapSyntaxEngine.supportsCodeMap(fileExtension: url.pathExtension) {
                    // An explicitly selected source is not a recursive discovery request.
                    collected.append(url)
                }
            }
            return collected
        }
        let files = try await codeMapCache.resolveAll(limited)
        return try .object([
            "files": .array(files),
            "updates_pending": .bool(false),
            "backend": .string("headless")
        ])
    }

    package func renderFileTree(_ request: DomainPhysicalReadRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.request.mcpArguments()
        let snapshot = try await adapter.readSnapshot(request)
        if args["type"]?.stringValue == "roots" {
            return try .mcp(.string(snapshot.roots.map(\.path).joined(separator: "\n")))
        }
        let maxDepth = max(0, min(args["max_depth"]?.intValue ?? 6, 32))
        let snapshotRoots = snapshot.roots
        let path = args["path"]?.stringValue
        let resolve = adapter.resolvePath
        let lines = try await DomainBlockingIO.runAdmitted(.io) { cancellation in
            let roots = Self.admittedRoots(snapshotRoots, resolve: resolve)
            let targets: [URL] = if let path { try [resolve(path, roots, false)] } else { roots }
            let workspace = try roots.map(HeadlessWorkspaceWalker.RootDescriptor.init(url:))
            return try targets.flatMap { root in
                try HeadlessWorkspaceWalker.treeLines(
                    root: root, workspaceRoots: workspace, maxDepth: maxDepth, cancellation: cancellation
                )
            }
        }
        return try .mcp(.string(lines.joined(separator: "\n")))
    }

    package func readFile(_ request: DomainPhysicalReadRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.request.mcpArguments()
        let snapshot = try await adapter.readSnapshot(request)
        guard let rawPath = args["path"]?.stringValue else {
            throw MCPError.invalidParams("missing path")
        }
        let url = try adapter.resolvePath(rawPath, snapshot.roots, false)
        do {
            let text = try await MCPDomainHeadlessFileReader.read(
                at: url,
                startLine: args["start_line"]?.intValue,
                limit: args["limit"]?.intValue,
                slotDirectory: fileReadSlotDirectory
            )
            return try .mcp(.string(text))
        } catch let error as POSIXError {
            // Tool errors describe the requested operation, not hidden physical aliases.
            throw MCPError.invalidParams("Cannot read requested file (POSIX \(error.code.rawValue): \(String(cString: strerror(error.code.rawValue))))")
        }
    }

    package func searchFiles(_ request: DomainPhysicalReadRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.request.mcpArguments()
        let snapshot = try await adapter.readSnapshot(request)
        guard let pattern = args["pattern"]?.stringValue, !pattern.isEmpty else {
            throw MCPError.invalidParams("pattern cannot be empty")
        }
        let maxResults = max(1, min(args["max_results"]?.intValue ?? 50, 1000))
        let regexEnabled = args["regex"]?.boolValue ?? Self.looksLikeRegex(pattern)
        let wholeWord = args["whole_word"]?.boolValue ?? false
        let mode = (args["mode"]?.stringValue ?? "auto").lowercased()
        guard ["auto", "path", "content", "both"].contains(mode) else {
            throw MCPError.invalidParams("mode must be auto, path, content, or both")
        }
        let searchesPaths = mode == "path" || mode == "both" || (mode == "auto" && pattern.contains("*"))
        let searchesContent = mode == "content" || mode == "both" || (mode == "auto" && !searchesPaths)
        // Validate the expression before doing any filesystem work, even for an empty filter.
        let matcher = try HeadlessFileSearchEngine.compileMatcher(
            pattern: pattern, regexEnabled: regexEnabled, wholeWord: wholeWord
        )
        let countOnly = args["count_only"]?.boolValue == true
        let snapshotRoots = snapshot.roots
        let resolve = adapter.resolvePath
        let candidates = try await DomainBlockingIO.runAdmitted(.io) { cancellation in
            let roots = Self.admittedRoots(snapshotRoots, resolve: resolve)
            let descriptors = try roots.map(HeadlessWorkspaceWalker.RootDescriptor.init(url:))
            let filter = Self.searchFilter(args, roots: roots, resolve: resolve)
            return try HeadlessWorkspaceWalker.searchCandidates(under: descriptors, cancellation: cancellation) { entry in
                Self.includes(entry: entry, filter: filter)
            }
        }
        let result = try await HeadlessFileSearchEngine.search(
            candidates: candidates, matcher: matcher, searchesPaths: searchesPaths,
            searchesContent: searchesContent, maxResults: maxResults, countOnly: countOnly
        )
        if countOnly {
            return try .object(["count": .int(result.count)])
        }
        return try .object([
            "matches": .array(result.entries.map(\.mcpValue)),
            "count": .int(result.count)
        ])
    }

    private enum SearchPathFilter {
        case relative(String)
        case absolute(AbsoluteSearchPathFilter?)
    }

    /// A canonical bound-root prefix is literal and case-sensitive, even when its suffix is a glob.
    /// Kept value-only so root identity can be tested without relying on the host volume's case mode.
    package struct AbsoluteSearchPathFilter {
        private let rootPrefix: String
        private let suffix: String

        package init?(canonicalPath: String, canonicalRoots: [String]) {
            guard let root = canonicalRoots.filter({ root in
                canonicalPath == root || canonicalPath.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            }).max(by: { $0.count < $1.count }) else { return nil }
            rootPrefix = root.hasSuffix("/") ? root : root + "/"
            suffix = canonicalPath == root ? "" : String(canonicalPath.dropFirst(rootPrefix.count))
        }

        package func matches(canonicalFilePath: String) -> Bool {
            guard canonicalFilePath.hasPrefix(rootPrefix) else { return false }
            let relative = String(canonicalFilePath.dropFirst(rootPrefix.count))
            if suffix.isEmpty || relative == suffix || relative.hasPrefix(suffix + "/") { return true }
            guard MCPDomainCanonicalWorkspaceService.containsWildcard(suffix) else { return false }
            return MCPDomainCanonicalWorkspaceService.globMatches(suffix, relative, caseInsensitive: false)
        }
    }

    private struct SearchFilter {
        let extensions: Set<String>
        let paths: [SearchPathFilter]
        let excludes: [String]
    }

    private static func admittedRoots(_ roots: [URL], resolve: DomainCanonicalWorkspaceAdapter.ResolvePath) -> [URL] {
        // A replacement symlink cannot grant admission to a new destination.
        roots.filter { root in
            let path = root.standardizedFileURL.path
            return (try? resolve(path, roots, false))?.path == path
        }
    }

    private static func searchFilter(
        _ args: [String: Value], roots: [URL], resolve: DomainCanonicalWorkspaceAdapter.ResolvePath
    ) -> SearchFilter {
        let canonicalRoots = roots.map(\.path)
        let object = args["filter"]?.objectValue ?? [:]
        let extensions = Set(Self.strings(object["extensions"]).map {
            let normalized = $0.lowercased()
            return normalized.hasPrefix(".") ? normalized : "." + normalized
        })
        var paths = Self.strings(object["paths"])
        if let path = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty
        {
            paths.append(path)
        }
        return SearchFilter(
            extensions: extensions,
            paths: paths.map { path in
                guard path.hasPrefix("/") else { return .relative(path) }
                // Keep unresolved/unauthorized filters as nonmatches, not an empty filter list.
                // The adapter owns canonicalization and the bound-workspace path fence.
                let resolved = try? resolve(path, roots, false)
                return .absolute(resolved.flatMap {
                    AbsoluteSearchPathFilter(canonicalPath: $0.path, canonicalRoots: canonicalRoots)
                })
            },
            excludes: Self.strings(object["exclude"])
        )
    }

    private static func strings(_ value: Value?) -> [String] {
        guard let value else { return [] }
        switch value {
        case let .array(values):
            return values.compactMap(\.stringValue).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        case let .string(value):
            return value.split(separator: ",").map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        default:
            return []
        }
    }

    private static func includes(entry: HeadlessWorkspaceWalker.VisitedEntry, filter: SearchFilter) -> Bool {
        if !filter.extensions.isEmpty {
            guard filter.extensions.contains(entry.lowercasedDotExtension) else { return false }
        }
        if !filter.paths.isEmpty,
           !filter.paths.contains(where: { matchesPathFilter($0, entry: entry) })
        {
            return false
        }
        return !filter.excludes.contains(where: { matchesExclude($0, relativePath: entry.relativePath) })
    }

    private static func matchesPathFilter(_ filter: SearchPathFilter, entry: HeadlessWorkspaceWalker.VisitedEntry) -> Bool {
        switch filter {
        case let .relative(rawPattern):
            let pattern = rawPattern.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !pattern.isEmpty else { return true }
            if containsWildcard(pattern) {
                return globMatches(pattern, entry.relativePath)
            }
            let candidate = pattern.lowercased()
            let path = entry.relativePath.lowercased()
            return path == candidate || path.hasPrefix(candidate + "/")
        case let .absolute(absolute):
            guard let absolute else { return false }
            let canonicalFilePath = entry.canonicalRootPath == "/"
                ? ("/" + entry.relativePath)
                : (entry.canonicalRootPath + "/" + entry.relativePath)
            return absolute.matches(canonicalFilePath: canonicalFilePath)
        }
    }

    private static func matchesExclude(_ pattern: String, relativePath: String) -> Bool {
        if containsWildcard(pattern) {
            return globMatches(pattern, relativePath)
        }
        return relativePath.localizedCaseInsensitiveContains(pattern)
    }

    private static func containsWildcard(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?") || pattern.contains("[")
    }

    static func globMatches(_ pattern: String, _ path: String, caseInsensitive: Bool = true) -> Bool {
        let wildstar: UInt32 = 0x40
        let casefold: UInt32 = 0x10
        let flags = (pattern.contains("**") ? wildstar : 0) | (caseInsensitive ? casefold : 0)
        return pattern.withCString { patternCString in
            path.withCString { pathCString in
                repo_wildmatch(patternCString, pathCString, flags) == 0
            }
        }
    }

    package func renderWorkspaceContext(_ request: DomainPhysicalReadRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.request.mcpArguments()
        let snapshot = try await adapter.readSnapshot(request)
        let op = args["op"]?.stringValue ?? "snapshot"
        switch op {
        case "snapshot":
            return try .object([
                "prompt": .string(snapshot.prompt),
                "selection": .array(snapshot.selection.map(Value.string)),
                "roots": .array(snapshot.roots.map { .string($0.path) }),
                "workspace_id": .string(snapshot.identity.workspaceID.uuidString),
                "context_id": .string(snapshot.identity.contextID.uuidString)
            ])
        case "export":
            guard let path = args["path"]?.stringValue else {
                throw MCPError.invalidParams("export requires path")
            }
            let destination = try adapter.resolvePath(path, snapshot.roots, true)
            let content = "Prompt:\n\(snapshot.prompt)\n\nSelection:\n\(snapshot.selection.joined(separator: "\n"))\n"
            let capability = try await admitExport(destination, roots: snapshot.roots)
            guard let data = content.data(using: .utf8) else {
                throw MCPError.invalidParams("export content is not UTF-8")
            }
            try capability.writeFile(
                at: destination.path,
                data: data,
                overwrite: false,
                expectedContentDigest: nil,
                requireExisting: false
            )
            return try .object(["path": .string(destination.path), "exported": .bool(true)])
        case "list_presets":
            return try .object(["presets": .array([])])
        case "select_preset":
            throw MCPError.invalidRequest("copy presets are unavailable without an extracted preset backend")
        default:
            throw MCPError.invalidParams("unknown workspace_context op: \(op)")
        }
    }

    package func accessPrompt(_ request: DomainPhysicalReadRequest) async throws -> DomainPhysicalToolResult {
        let args = try request.request.mcpArguments()
        let snapshot = try await adapter.readSnapshot(request)
        let op = args["op"]?.stringValue ?? "get"
        switch op {
        case "get":
            return try .object(["prompt": .string(snapshot.prompt)])
        case "set", "append", "clear":
            let prompt: String = switch op {
            case "set": args["text"]?.stringValue ?? ""
            case "append": snapshot.prompt + (args["text"]?.stringValue ?? "")
            default: ""
            }
            let physical = DomainPhysicalToolRequest(
                argumentsJSON: request.request.argumentsJSON,
                securityContext: request.request.securityContext
            )
            let updated = try await adapter.mutate(physical, .setPrompt(prompt))
            return try .object(["prompt": .string(updated.prompt), "operation": .string(op)])
        case "export":
            guard let path = args["path"]?.stringValue else {
                throw MCPError.invalidParams("export requires path")
            }
            let destination = try adapter.resolvePath(path, snapshot.roots, true)
            let capability = try await admitExport(destination, roots: snapshot.roots)
            guard let data = snapshot.prompt.data(using: .utf8) else {
                throw MCPError.invalidParams("export content is not UTF-8")
            }
            try capability.writeFile(
                at: destination.path,
                data: data,
                overwrite: false,
                expectedContentDigest: nil,
                requireExisting: false
            )
            return try .object(["path": .string(destination.path), "exported": .bool(true)])
        case "list_presets":
            return try .object(["presets": .array([])])
        case "select_preset":
            throw MCPError.invalidRequest("select_preset is unavailable without an extracted preset backend")
        default:
            throw MCPError.invalidParams("unknown prompt op: \(op)")
        }
    }

    private func admitExport(_ destination: URL, roots: [URL]) async throws -> DomainMutationPhysicalCapability {
        let mappings = roots.map {
            DomainMutationPhysicalRootMapping(canonicalRoot: $0.path, physicalRoot: $0.path)
        }
        try await MCPDomainMutationCommitContext.admitPhysicalTargets(
            [destination.path],
            rootMappings: mappings
        )
        guard let capability = try await MCPDomainMutationCommitContext.physicalMutationCapability() else {
            throw DomainMutationPhysicalCapabilityError.scopeUnavailable
        }
        try capability.validateWriteTarget(
            at: destination.path,
            overwrite: false,
            expectedContentDigest: nil,
            requireExisting: false
        )
        try await MCPDomainMutationCommitContext.willCommit()
        return capability
    }

    private static func looksLikeRegex(_ pattern: String) -> Bool {
        pattern.range(of: #"[\[\](){}|+?^$\\]"#, options: .regularExpression) != nil
    }
}
