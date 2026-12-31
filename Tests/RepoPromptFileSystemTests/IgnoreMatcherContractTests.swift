import CoreServices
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

    func testGitSubrootKeepsLeadingCombiningMarkInItsOwnComponent() {
        let policy = IgnoreRulePolicy.gitRoot(repositoryRelativeRootPrefix: IgnoreRootPrefix(value: "sub"))
        let rules = IgnoreRules(policy: policy)
        rules.addCompiledLayer(GitignoreCompiler.compile(content: "sub/\n"), authority: .mandatoryGit)
        // Rejoining these components before splitting would combine the mark with the slash.
        let name = "\u{301}a.swift"
        let components = policy.repositoryRelativeComponents(appending: [name[...]])
        XCTAssertEqual(components.map(String.init), ["sub", name])
        XCTAssertTrue(rules.isIgnored(relativePath: name, isDirectory: false))
        XCTAssertTrue(rules.snapshot().isIgnored(relativePath: name, isDirectory: false))
    }

    func testOwnedEventPathSurvivesMutationOfCallbackString() throws {
        let path = "/tmp/作業/ファイル-\u{1F4C1}.swift"
        let source = try XCTUnwrap(CFStringCreateMutableCopy(kCFAllocatorDefault, 0, path as CFString))
        let copy = try XCTUnwrap(FileSystemService.deepCopyEventPath(source))
        CFStringAppend(source, ".changed" as CFString)
        XCTAssertEqual(source as String, path + ".changed")
        XCTAssertEqual(copy, path)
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

        func testWatcherEarlyFilterFastPathFallbackNegationAndControlFiles() {
            let root = "/tmp/rp-early-filter-root"
            let filter = FileSystemWatcherEarlyFilter(rootPath: root)
            let rules = IgnoreRules(policy: .gitRoot(repositoryRelativeRootPrefix: IgnoreRootPrefix(value: "sub")))
            rules.addCompiledLayer(
                GitignoreCompiler.compile(content: "sub/.build/\nsub/ignored/\n!sub/ignored/keep.swift\n"),
                authority: .mandatoryGit
            )
            filter.install(rules.snapshot(), generation: filter.currentGeneration())
            filter.addExplicitlyManagedIgnoredFile(".build/managed.swift")

            let fileFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            let payload = FSEventCallbackPayload(entries: [
                // Canonical fast path: ignored hidden directory & normal visible file
                FSEventCallbackEntry(path: "\(root)/.build/arm64/Foo.o", flags: fileFlag, id: 1),
                FSEventCallbackEntry(path: "\(root)/Sources/App.swift", flags: fileFlag, id: 2),
                // Non-canonical paths fall back to NSString.standardizingPath
                FSEventCallbackEntry(path: "\(root)//.build/./debug/../Foo.o", flags: fileFlag, id: 3),
                FSEventCallbackEntry(path: "\(root)/Sources/../.build/bar.o", flags: fileFlag, id: 4),
                // Explicitly managed ignored file must be retained
                FSEventCallbackEntry(path: "\(root)/.build/managed.swift", flags: fileFlag, id: 5),
                // Negation traversal keeps un-ignored file inside ignored directory
                FSEventCallbackEntry(path: "\(root)/ignored/drop.o", flags: fileFlag, id: 6),
                FSEventCallbackEntry(path: "\(root)/ignored/keep.swift", flags: fileFlag, id: 7)
            ])

            let result = filter.filter(payload)
            XCTAssertEqual(result.filteredEntryCount, 4)
            XCTAssertEqual(
                result.payload?.entries.map(\.id),
                [2, 5, 7],
                "Fast path, standardizing fallback, explicit overrides, and negation traversal must all agree"
            )

            for control in [".GITIGNORE/", ".Repo_Ignore", ".CURSORIGNORE"] {
                filter.install(rules.snapshot(), generation: filter.currentGeneration())
                XCTAssertTrue(filter.snapshotForTesting().isValid)
                let controlPayload = FSEventCallbackPayload(entries: [
                    FSEventCallbackEntry(path: "\(root)/.build/should-not-filter.o", flags: fileFlag, id: 8),
                    FSEventCallbackEntry(path: "\(root)/sub/\(control)", flags: fileFlag, id: 9)
                ])
                let controlResult = filter.filter(controlPayload)
                XCTAssertEqual(controlResult.filteredEntryCount, 0, control)
                XCTAssertEqual(controlResult.payload?.entries.map(\.id), [8, 9], control)
                XCTAssertFalse(filter.snapshotForTesting().isValid, control)
            }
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
