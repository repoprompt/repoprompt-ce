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

        let rootDescriptor = HeadlessWorkspaceWalker.RootDescriptor(url: root)

        let candidates = HeadlessWorkspaceWalker.searchCandidates(under: [rootDescriptor]) { _ in true }
        XCTAssertEqual(candidates.map(\.relativePath), ["docs/reviews/keep.md", "sub/live.swift"])

        let limited = HeadlessWorkspaceWalker.regularFiles(under: [rootDescriptor], limit: 1)
        XCTAssertEqual(limited.count, 1)
        XCTAssertEqual(limited[0].lastPathComponent, "keep.md")

        let tree = HeadlessWorkspaceWalker.treeLines(root: root, maxDepth: 6).joined(separator: "\n")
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
        let docsTree = HeadlessWorkspaceWalker.treeLines(
            root: root.appendingPathComponent("docs", isDirectory: true),
            workspaceRoots: [rootDescriptor],
            maxDepth: 4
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
        for index in 0 ..< 6 {
            let sig = first[index].objectValue?["signatures"]?.stringValue ?? ""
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
        let updatedSig = third[2].objectValue?["signatures"]?.stringValue ?? ""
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
        XCTAssertEqual(matches[0].objectValue?["path"]?.stringValue, "Sources/Visible.swift")

        // 2. get_code_structure must skip node_modules/ and cache across calls
        let firstRead = try await decodeJSON(service.inspectCodeStructure(makeReadRequest([:])))
        let firstFiles = firstRead.objectValue?["files"]?.arrayValue ?? []
        XCTAssertEqual(firstFiles.count, 1)
        let firstSig = firstFiles[0].objectValue?["signatures"]?.stringValue ?? ""
        XCTAssertTrue(firstSig.contains("VisibleType"), firstSig)
        XCTAssertEqual(service.codeMapCache.metrics(), HeadlessCodeMapCache.Metrics(hits: 0, misses: 1, entryCount: 1))

        let secondRead = try await decodeJSON(service.inspectCodeStructure(makeReadRequest([:])))
        XCTAssertEqual(secondRead, firstRead)
        XCTAssertEqual(service.codeMapCache.metrics(), HeadlessCodeMapCache.Metrics(hits: 1, misses: 1, entryCount: 1))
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
