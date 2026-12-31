import Foundation
@testable import RepoPromptFileSystem
import XCTest

final class IgnoreMatcherContractTests: XCTestCase {
    func testSnapshotPreservesMandatoryFloorAndLayerPrecedence() {
        let rules = IgnoreRules(policy: .gitRoot(repositoryRelativeRootPrefix: IgnoreRootPrefix(value: "")))
        rules.addCompiledLayer(GitignoreCompiler.compile(content: "private/\n"), authority: .mandatoryGit)
        rules.addCompiledLayer(GitignoreCompiler.compile(content: "!private/**\n*.tmp\n!keep.tmp\n"), authority: .secondary)
        let matcher: any IgnoreMatcher = rules.snapshot()

        XCTAssertTrue(matcher.isIgnored(relativePath: "private/secret.txt", isDirectory: false))
        XCTAssertTrue(matcher.isIgnored(relativePath: "scratch.tmp", isDirectory: false))
        XCTAssertFalse(matcher.isIgnored(relativePath: "keep.tmp", isDirectory: false))
        XCTAssertTrue(matcher.isIgnored(relativePath: ".git/config", isDirectory: false))
    }

    func testSnapshotDoesNotObserveLaterLayerMutation() {
        let rules = IgnoreRules(policy: .nonGitRoot)
        let matcher: any IgnoreMatcher = rules.snapshot()
        rules.addCompiledLayer(GitignoreCompiler.compile(content: "later.txt\n"), authority: .secondary)

        XCTAssertFalse(matcher.isIgnored(relativePath: "later.txt", isDirectory: false))
        XCTAssertTrue(rules.isIgnored(relativePath: "later.txt", isDirectory: false))
    }

    func testInjectedDefaultsAreReadAgainOnRebuild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = LockedDefaults("first.txt\n")
        let manager = IgnoreRulesManager(
            globalIgnoreProvider: { defaults.snapshot() },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let first = try await manager.resolvedIgnoreRules(for: root.path, policy: .nonGitRoot)
        defaults.install("second.txt\n")
        let second = try await manager.resolvedIgnoreRules(for: root.path, policy: .nonGitRoot)

        XCTAssertTrue(first.rules.snapshot().isIgnored(relativePath: "first.txt", isDirectory: false))
        XCTAssertFalse(second.rules.snapshot().isIgnored(relativePath: "first.txt", isDirectory: false))
        XCTAssertTrue(second.rules.snapshot().isIgnored(relativePath: "second.txt", isDirectory: false))
        XCTAssertNotEqual(first.globalIgnoreDefaultsDigest, second.globalIgnoreDefaultsDigest)
    }

    func testDirectoryOnlyPatternsMatchInPlaceAcrossASCIIAndUTF8Ancestors() {
        let compiled = GitignoreCompiler.compile(content: """
        build/
        /dist/
        cache/**/
        フォルダ/
        !build/keep.txt
        """)

        // Unanchored directory-only matches directory and descendants, never a file of the same name.
        XCTAssertEqual(compiled.outcome(for: "build", isDirectory: true), .ignore)
        XCTAssertEqual(compiled.outcome(for: "build", isDirectory: false), .noMatch)
        XCTAssertEqual(compiled.outcome(for: "pkg/build/output.o", isDirectory: false), .ignore)
        XCTAssertEqual(compiled.outcome(for: "pkg/build", isDirectory: false), .noMatch)

        // Anchored directory-only matches only at root prefix.
        XCTAssertEqual(compiled.outcome(for: "dist", isDirectory: true), .ignore)
        XCTAssertEqual(compiled.outcome(for: "dist/app.js", isDirectory: false), .ignore)
        XCTAssertEqual(compiled.outcome(for: "dist_extra/app.js", isDirectory: false), .noMatch)
        XCTAssertEqual(compiled.outcome(for: "nested/dist/app.js", isDirectory: false), .noMatch)

        // Trailing /** directory-only pattern matches nested ancestors and base directory.
        XCTAssertEqual(compiled.outcome(for: "cache", isDirectory: true), .ignore)
        XCTAssertEqual(compiled.outcome(for: "cache/a/b/c.bin", isDirectory: false), .ignore)

        // Multibyte UTF-8 directory component boundary.
        XCTAssertEqual(compiled.outcome(for: "src/フォルダ/ファイル.txt", isDirectory: false), .ignore)
        XCTAssertEqual(compiled.outcome(for: "src/フォルダ", isDirectory: false), .noMatch)
        XCTAssertEqual(compiled.outcome(for: "src/フォルダ", isDirectory: true), .ignore)

        // Negation overrides directory ignore for the explicit file path.
        XCTAssertEqual(compiled.outcome(for: "build/keep.txt", isDirectory: false), .allow)
    }

    func testVisitedInventoryKeysCaptureItemsBeforeReplacement() {
        let inventory = FileSystemVisitedInventory()
        inventory.installOrdinary(paths: ["one"], items: ["one": false])
        let keys = inventory.items.keys
        inventory.installOrdinary(paths: ["two"], items: ["two": true])
        XCTAssertEqual(Array(keys), ["one"])
        XCTAssertEqual(Array(inventory.items.keys), ["two"])
    }

    func testVisitedInventoryConcreteIteratorsMatchOrdinaryStorage() {
        let inventory = FileSystemVisitedInventory()
        inventory.installOrdinary(
            paths: ["a/file.swift", "a", "b.txt"],
            items: ["a/file.swift": false, "a": true, "b.txt": false]
        )
        XCTAssertEqual(Set(inventory.paths), ["a", "a/file.swift", "b.txt"])
        XCTAssertEqual(Set(inventory.items.keys), ["a", "a/file.swift", "b.txt"])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: inventory.items.map { ($0.key, $0.value) }), [
            "a": true,
            "a/file.swift": false,
            "b.txt": false
        ])
    }

    #if DEBUG
        func testVisitedInventoryIteratorsTrackSeededOverlays() throws {
            let inventory = FileSystemVisitedInventory()
            let manifest = try FileSystemSeededInventoryManifest.makeForTesting(records: [
                FileSystemSeededInventoryRecord(relativePath: "dir", isDirectory: true),
                FileSystemSeededInventoryRecord(relativePath: "dir/old.swift", isDirectory: false),
                FileSystemSeededInventoryRecord(relativePath: "keep.md", isDirectory: false)
            ])
            inventory.installSeeded(manifest: manifest)
            let originalKeys = inventory.items.keys
            inventory.items["dir/added.swift"] = false
            _ = inventory.items.removeValue(forKey: "dir/old.swift")

            XCTAssertEqual(Array(originalKeys), ["dir", "dir/old.swift", "keep.md"])
            XCTAssertEqual(Array(inventory.paths), ["dir", "dir/added.swift", "keep.md"])
            XCTAssertEqual(Array(inventory.items.keys), ["dir", "dir/added.swift", "keep.md"])
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: inventory.items.map { ($0.key, $0.value) }), [
                "dir": true,
                "dir/added.swift": false,
                "keep.md": false
            ])
        }
    #endif
}

private final class LockedDefaults: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ value: String) {
        self.value = value
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func install(_ value: String) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}
