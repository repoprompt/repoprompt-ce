import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

final class HeadlessWorkspaceWalkerAndCodeMapTests: XCTestCase {
    func testWalkerPrunesGitignoredDirectoriesHonorsNestedGitignoreNegationAndPackages() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-walker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try write(
            """
            # Ignore build/deps and logs
            node_modules/
            *.log
            docs/reviews/*
            !docs/reviews/keep.md
            """,
            to: root.appendingPathComponent(".gitignore")
        )
        try write("let ignored = true\n", to: root.appendingPathComponent("node_modules/pkg/index.swift"))
        try write("log line\n", to: root.appendingPathComponent("debug.log"))
        try write("drop\n", to: root.appendingPathComponent("docs/reviews/drop.md"))
        try write("keep\n", to: root.appendingPathComponent("docs/reviews/keep.md"))
        try write("generated/\n", to: root.appendingPathComponent("sub/.gitignore"))
        try write("struct Gen {}\n", to: root.appendingPathComponent("sub/generated/gen.swift"))
        try write("struct Live {}\n", to: root.appendingPathComponent("sub/live.swift"))
        try write("<plist/>\n", to: root.appendingPathComponent("Vendor/Foo.xcframework/Info.plist"))
        try write("hidden\n", to: root.appendingPathComponent(".secret.swift"))
        try write("hidden dir\n", to: root.appendingPathComponent(".hidden/file.swift"))

        let rootDescriptor = try HeadlessWorkspaceWalker.RootDescriptor(url: root)
        let cancellation = DomainBlockingCancellation()

        let candidates = try HeadlessWorkspaceWalker.searchCandidates(under: [rootDescriptor], cancellation: cancellation) { _ in true }
        XCTAssertEqual(candidates.map(\.relativePath), ["docs/reviews/keep.md", "sub/live.swift"])

        let limited = try HeadlessWorkspaceWalker.regularFiles(under: [rootDescriptor], limit: 1, cancellation: cancellation)
        XCTAssertEqual(limited.count, 1)
        XCTAssertEqual(try XCTUnwrap(limited.first).lastPathComponent, "keep.md")

        let tree = try HeadlessWorkspaceWalker.treeLines(root: root, maxDepth: 6, cancellation: cancellation).joined(separator: "\n")
        XCTAssertTrue(tree.contains("keep.md"), tree)
        XCTAssertTrue(tree.contains("live.swift"), tree)
        XCTAssertTrue(tree.contains("Foo.xcframework/"), tree)
        XCTAssertFalse(tree.contains("Info.plist"), tree)
        XCTAssertFalse(tree.contains("node_modules"), tree)
        XCTAssertFalse(tree.contains("debug.log"), tree)
        XCTAssertFalse(tree.contains("drop.md"), tree)
        XCTAssertFalse(tree.contains("generated"), tree)
        XCTAssertFalse(tree.contains(".secret.swift"), tree)

        // Subdirectory tree walk must still honor ancestor root `.gitignore` rules.
        let docsTree = try HeadlessWorkspaceWalker.treeLines(
            root: root.appendingPathComponent("docs", isDirectory: true),
            workspaceRoots: [rootDescriptor],
            maxDepth: 4, cancellation: cancellation
        ).joined(separator: "\n")
        XCTAssertTrue(docsTree.contains("keep.md"), docsTree)
        XCTAssertFalse(docsTree.contains("drop.md"), docsTree)
    }

    func testCodeMapCacheHitsOnUnchangedInvalidatesOnEditPreservesOrderAndRespectsCapacity() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-headless-codemap-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var urls: [URL] = []
        for index in 0 ..< 6 {
            let fileURL = root.appendingPathComponent("File\(index).swift")
            try write("struct Symbol\(index) { func run\(index)() {} }\n", to: fileURL)
            urls.append(fileURL)
        }

        let cache = HeadlessCodeMapCache(maxEntries: 64)
        let first = try await cache.resolveAll(urls)
        XCTAssertEqual(first.count, 6)
        for (index, file) in first.enumerated() {
            let sig = file.objectValue?["signatures"]?.stringValue ?? ""
            XCTAssertTrue(sig.contains("Symbol\(index)"), "index \(index): \(sig)")
        }
        XCTAssertEqual(cache.metrics(), HeadlessCodeMapCache.Metrics(hits: 0, misses: 6, entryCount: 6))

        let second = try await cache.resolveAll(urls)
        XCTAssertEqual(second, first)
        XCTAssertEqual(cache.metrics(), HeadlessCodeMapCache.Metrics(hits: 6, misses: 6, entryCount: 6))

        // Mutate file 2 (changing size + content) and verify only file 2 re-parses.
        try write(
            "struct Symbol2Updated { let count: Int\n func runUpdated() -> Int { count } }\n",
            to: urls[2]
        )
        let third = try await cache.resolveAll(urls)
        XCTAssertEqual(third.count, 6)
        let updatedSig = try XCTUnwrap(third.dropFirst(2).first).objectValue?["signatures"]?.stringValue ?? ""
        XCTAssertTrue(updatedSig.contains("Symbol2Updated"), updatedSig)
        XCTAssertEqual(cache.metrics(), HeadlessCodeMapCache.Metrics(hits: 11, misses: 7, entryCount: 6))

        // Bounded eviction enforces maxEntries cap.
        let smallCache = HeadlessCodeMapCache(maxEntries: 3)
        _ = try await smallCache.resolveAll(urls)
        XCTAssertLessThanOrEqual(smallCache.metrics().entryCount, 3)
    }

    func testCanonicalWorkspaceServiceHonorsGitignoreAndCachesCodeStructure() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-canonical-walker-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try write("node_modules/\n", to: root.appendingPathComponent(".gitignore"))
        try write("struct VisibleType { func ping() {} }\n", to: root.appendingPathComponent("Sources/Visible.swift"))
        try write("struct IgnoredType { func ping() {} }\n", to: root.appendingPathComponent("node_modules/Hidden.swift"))

        let service = makeService(roots: [root])

        // 1. file_search must skip gitignored node_modules/
        let searchPayload = try await decodeJSON(
            service.searchFiles(makeReadRequest(["pattern": .string("ping"), "mode": .string("content")]))
        )
        let matches = searchPayload.objectValue?["matches"]?.arrayValue ?? []
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(try XCTUnwrap(matches.first).objectValue?["path"]?.stringValue, "Sources/Visible.swift")

        // Discovery and explicit paths must use the same public URL, even under /var.
        let firstRead = try await decodeJSON(service.inspectCodeStructure(makeReadRequest([:])))
        let firstFiles = firstRead.objectValue?["files"]?.arrayValue ?? []
        XCTAssertEqual(firstFiles.count, 1)
        let firstSig = try XCTUnwrap(firstFiles.first).objectValue?["signatures"]?.stringValue ?? ""
        XCTAssertTrue(firstSig.contains("VisibleType"), firstSig)
        XCTAssertEqual(service.codeMapCache.metrics(), HeadlessCodeMapCache.Metrics(hits: 0, misses: 1, entryCount: 1))

        let url = root.appendingPathComponent("Sources/Visible.swift")
        XCTAssertEqual(firstFiles.first?.objectValue?["path"]?.stringValue, url.path)
        let secondRead = try await decodeJSON(service.inspectCodeStructure(makeReadRequest([
            "paths": .array([.string(url.path)])
        ])))
        XCTAssertEqual(secondRead, firstRead)
        XCTAssertEqual(service.codeMapCache.metrics(), HeadlessCodeMapCache.Metrics(hits: 1, misses: 1, entryCount: 1))
    }

    func testEmptySuffixRuleAndMixedCaseUnicodeExtension() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("*.\n", to: root.appendingPathComponent(".gitignore"))
        try write("ignore", to: root.appendingPathComponent("drop."))
        try write("keep", to: root.appendingPathComponent("keep.AÉ"))
        let files = try HeadlessWorkspaceWalker.regularFiles(
            under: [.init(url: root)], cancellation: DomainBlockingCancellation()
        ) { entry in
            XCTAssertEqual(entry.lowercasedDotExtension, ".aé")
            return true
        }
        XCTAssertEqual(files.map(\.lastPathComponent), ["keep.AÉ"])
    }

    func testAncestorPruningAndUnignoredDirectoriesApplyToRequestedSubtrees() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("build*\n!build/\nprivate/\n", to: root.appendingPathComponent(".gitignore"))
        try write("struct Live {}", to: root.appendingPathComponent("build/Live.swift"))
        let descriptor = try HeadlessWorkspaceWalker.RootDescriptor(url: root)
        let token = DomainBlockingCancellation()
        for path in ["private/inner", ".internal/sub", "Example.app/Contents", "Report.rtfd/sub"] {
            let subtree = root.appendingPathComponent(path, isDirectory: true)
            try write("struct Hidden {}", to: subtree.appendingPathComponent("Hidden.swift"))
            let files = try HeadlessWorkspaceWalker.regularFiles(
                under: [.init(url: subtree)], workspaceRoots: [descriptor], cancellation: token
            )
            XCTAssertEqual(files, [], path)
            let tree = try HeadlessWorkspaceWalker.treeLines(
                root: subtree, workspaceRoots: [descriptor], maxDepth: 3, cancellation: token
            )
            XCTAssertEqual(tree, [subtree.lastPathComponent + "/"], path)
        }
        let visible = try HeadlessWorkspaceWalker.regularFiles(under: [descriptor], cancellation: token)
        XCTAssertEqual(visible.map(\.lastPathComponent), ["Live.swift"])
    }

    func testDiscoverySkipsHiddenAndRedirectedEntriesAndNeverFollowsIgnoreSymlinks() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("workspace", isDirectory: true)
        let outside = folder.appendingPathComponent("outside", isDirectory: true)
        try write("struct Visible {}", to: root.appendingPathComponent("Visible.swift"))
        var hidden = root.appendingPathComponent("Hidden.swift")
        try write("struct Secret {}", to: hidden)
        var attributes = URLResourceValues()
        attributes.isHidden = true
        try hidden.setResourceValues(attributes)
        try write("Visible.swift\n", to: outside.appendingPathComponent("rules"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".gitignore"), withDestinationURL: outside.appendingPathComponent("rules")
        )
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        let token = DomainBlockingCancellation()
        let descriptor = try HeadlessWorkspaceWalker.RootDescriptor(url: root)
        let visible = try HeadlessWorkspaceWalker.searchCandidates(under: [descriptor], cancellation: token) { _ in true }
        XCTAssertEqual(visible.map(\.relativePath), ["Visible.swift"])
        try FileManager.default.moveItem(at: root, to: folder.appendingPathComponent("old"))
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside)
        XCTAssertTrue(try HeadlessWorkspaceWalker.regularFiles(under: [descriptor], cancellation: token).isEmpty)
        token.cancel()
        XCTAssertThrowsError(try HeadlessWorkspaceWalker.regularFiles(under: [descriptor], cancellation: token)) {
            guard case DomainPersistenceError.cancelled = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    func testPreservedTimestampReplacementInvalidatesCacheAndSymlinkCannotReuseIt() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Source.swift")
        let cache = HeadlessCodeMapCache()
        let date = Date(timeIntervalSince1970: 1_710_000_000)
        for name in ["OldType", "NewType"] {
            try write("struct \(name) { func run() {} }\n", to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            let files = try await cache.resolveAll([url])
            let signature = try XCTUnwrap(files.first?.objectValue?["signatures"]?.stringValue)
            XCTAssertTrue(signature.contains(name), signature)
        }
        XCTAssertEqual(cache.metrics(), .init(hits: 0, misses: 2, entryCount: 1))
        let moved = root.appendingPathComponent("Renamed.swift")
        try FileManager.default.moveItem(at: url, to: moved)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
        do {
            _ = try await cache.resolveAll([url])
            XCTFail("A replacement symlink must not expose a cached code map")
        } catch is POSIXError {
            XCTAssertEqual(cache.metrics().hits, 0)
        }
    }

    func testOversizedCacheEntryIsReturnedWithoutRetention() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Type.swift")
        try write("struct Uncached { func run() {} }\n", to: file)
        let cache = HeadlessCodeMapCache(maxBytes: 1)
        let first = try await cache.resolveAll([file])
        XCTAssertTrue(try XCTUnwrap(first.first?.objectValue?["signatures"]?.stringValue).contains("Uncached"))
        let second = try await cache.resolveAll([file])
        XCTAssertEqual(first, second)
        XCTAssertEqual(cache.metrics(), .init(hits: 0, misses: 2, entryCount: 0))
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Helpers

    private func write(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeService(roots: [URL]) -> MCPDomainCanonicalWorkspaceService {
        let identity = DomainContextIdentity(workspaceID: UUID(), contextID: UUID())
        let snapshot = DomainCanonicalWorkspaceSnapshot(
            identity: identity,
            roots: roots,
            prompt: "",
            selection: []
        )
        return MCPDomainCanonicalWorkspaceService(
            adapter: DomainCanonicalWorkspaceAdapter(
                toolSnapshot: { _ in snapshot },
                readSnapshot: { _ in snapshot },
                mutate: { _, _ in snapshot },
                resolvePath: { rawPath, allowedRoots, _ in
                    if rawPath.hasPrefix("/") {
                        return URL(fileURLWithPath: rawPath).standardizedFileURL
                    }
                    return allowedRoots[0].appendingPathComponent(rawPath).standardizedFileURL
                }
            )
        )
    }

    private func makeReadRequest(_ args: [String: Value]) throws -> DomainPhysicalReadRequest {
        try DomainPhysicalReadRequest(
            request: DomainPhysicalToolRequest(
                argumentsJSON: JSONEncoder().encode(args),
                securityContext: nil
            ),
            context: DomainReadInvocationContext(handle: nil, connectionID: nil),
            sideEffects: MCPDomainReadSideEffectEmitter(submit: { _, _, _, _, _ in })
        )
    }

    private func decodeJSON(_ result: DomainPhysicalToolResult) throws -> Value {
        try JSONDecoder().decode(Value.self, from: result.json)
    }
}
