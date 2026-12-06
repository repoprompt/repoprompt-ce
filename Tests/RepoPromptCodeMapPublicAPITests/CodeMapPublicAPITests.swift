import Foundation
import RepoPromptCodeMapCore
import XCTest

/// External-consumer verification suite for the `RepoPromptCodeMap` library product.
///
/// Deliberately imports `RepoPromptCodeMapCore` without `@testable` and uses only the
/// `public` facade (`CodeMapEngine`, `CodeMapLanguage`, `CodeMapOptions`, and public models).
final class CodeMapPublicAPITests: XCTestCase {
    func testLanguageExtensionResolutionCoversAllSupportedLanguages() {
        XCTAssertEqual(CodeMapEngine.supportedLanguages.count, 13)
        for language in CodeMapEngine.supportedLanguages {
            XCTAssertFalse(language.displayName.isEmpty)
            XCTAssertFalse(language.fileExtensions.isEmpty)
            for ext in language.fileExtensions {
                XCTAssertEqual(CodeMapLanguage(fileExtension: ext), language)
                XCTAssertEqual(CodeMapLanguage(fileExtension: ".\(ext.uppercased())"), language)
                XCTAssertEqual(CodeMapEngine.language(forFileExtension: ext), language)
                XCTAssertTrue(CodeMapEngine.isSupportedFileExtension(ext))
                let url = URL(fileURLWithPath: "/tmp/example.\(ext)")
                XCTAssertEqual(CodeMapEngine.language(for: url), language)
            }
        }

        XCTAssertNil(CodeMapLanguage(fileExtension: "unknown"))
        XCTAssertNil(CodeMapLanguage(fileExtension: ""))
        XCTAssertFalse(CodeMapEngine.isSupportedFileExtension("markdown"))
    }

    func testExtractSourceForSwiftPythonAndTypeScript() throws {
        let engine = CodeMapEngine()

        let swiftSource = """
        import Foundation

        protocol Greeter {
            func greet(name: String) -> String
        }

        struct FriendlyGreeter: Greeter {
            let prefix: String

            func greet(name: String) -> String {
                "\\(prefix), \\(name)"
            }
        }

        func makeGreeter(prefix: String) -> Greeter {
            FriendlyGreeter(prefix: prefix)
        }
        """

        let swiftSummary = try engine.extract(source: swiftSource, language: .swift, path: "Sources/Greeter.swift")
        XCTAssertEqual(swiftSummary.language, .swift)
        XCTAssertEqual(swiftSummary.path, "Sources/Greeter.swift")
        XCTAssertTrue(swiftSummary.hasSymbols)
        XCTAssertEqual(swiftSummary.imports, ["import Foundation"])
        XCTAssertEqual(swiftSummary.interfaces.map(\.name), ["Greeter"])
        XCTAssertEqual(swiftSummary.classes.map(\.name), ["FriendlyGreeter"])
        XCTAssertEqual(swiftSummary.classes.first?.methods.map(\.name), ["greet"])
        XCTAssertEqual(swiftSummary.functions.map(\.name), ["makeGreeter"])
        XCTAssertTrue(swiftSummary.definedTypeNames.contains("Greeter"))
        XCTAssertTrue(swiftSummary.definedTypeNames.contains("FriendlyGreeter"))
        XCTAssertTrue(swiftSummary.apiDescription.contains("FriendlyGreeter"))
        XCTAssertTrue(swiftSummary.render().hasPrefix("File: Sources/Greeter.swift\nImports:\n  - import Foundation\n"))

        let pythonSource = """
        from enum import Enum

        class Status(Enum):
            READY = "ready"

        class Worker:
            queue_name = "default"

            def run(self, status: Status) -> str:
                return status.value

        def build_worker() -> Worker:
            return Worker()
        """

        let pythonSummary = try engine.extract(source: pythonSource, language: .python)
        XCTAssertTrue(pythonSummary.hasSymbols)
        XCTAssertEqual(pythonSummary.enums.map(\.name), ["Status"])
        XCTAssertEqual(pythonSummary.classes.map(\.name), ["Worker"])
        XCTAssertEqual(pythonSummary.functions.map(\.name), ["build_worker"])

        let tsSource = """
        export interface UserCardProps {
          user: User;
          onSelect(id: string): void;
        }

        type User = {
          id: string;
          displayName: string;
        };

        export class UserCardModel {
          title: string;

          render(props: UserCardProps): string {
            return props.user.displayName;
          }
        }

        export function formatUser(user: User): string {
          return user.displayName;
        }
        """

        let tsSummary = try engine.extract(source: tsSource, language: .typescript)
        XCTAssertTrue(tsSummary.hasSymbols)
        XCTAssertEqual(tsSummary.interfaces.map(\.name), ["UserCardProps"])
        XCTAssertEqual(tsSummary.typeAliases.map(\.name), ["User"])
        XCTAssertEqual(tsSummary.classes.map(\.name), ["UserCardModel"])
        XCTAssertEqual(tsSummary.functions.map(\.name), ["formatUser"])
    }

    func testExtractSourceHandlesEmptyAndOversizeInputs() throws {
        let engine = CodeMapEngine.shared

        let emptySummary = try engine.extract(source: "// comment only\n", language: .swift)
        XCTAssertFalse(emptySummary.hasSymbols)
        XCTAssertTrue(emptySummary.apiDescription.isEmpty)
        XCTAssertTrue(emptySummary.classes.isEmpty)
        XCTAssertTrue(emptySummary.functions.isEmpty)

        let oversizeSource = String(repeating: "\n", count: CodeMapEngine.parseLineLimit)
        XCTAssertThrowsError(try engine.extract(source: oversizeSource, language: .swift)) { error in
            XCTAssertEqual(
                error as? CodeMapError,
                .sourceTooLarge(.lines(actual: CodeMapEngine.parseLineLimit + 1, limit: CodeMapEngine.parseLineLimit))
            )
        }
    }

    func testExtractFileAndCodableRoundTrip() throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let goFile = tempRoot.appendingPathComponent("worker.go")
        try """
        package main

        type Runner struct {
            Name string
        }

        func Run(r Runner) string {
            return r.Name
        }
        """.write(to: goFile, atomically: true, encoding: .utf8)

        let summary = try CodeMapEngine.shared.extractFile(at: goFile, relativePath: "worker.go")
        XCTAssertEqual(summary.language, .go)
        XCTAssertEqual(summary.path, "worker.go")
        XCTAssertTrue(summary.hasSymbols)
        XCTAssertEqual(summary.classes.map(\.name), ["Runner"])
        XCTAssertEqual(summary.functions.map(\.name), ["Run"])

        let encoded = try JSONEncoder().encode(summary)
        let decoded = try JSONDecoder().decode(CodeMapFileSummary.self, from: encoded)
        XCTAssertEqual(decoded, summary)

        let unsupportedFile = tempRoot.appendingPathComponent("notes.txt")
        try "hello".write(to: unsupportedFile, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CodeMapEngine.shared.extractFile(at: unsupportedFile)) { error in
            XCTAssertEqual(error as? CodeMapError, .unsupportedLanguage(fileExtension: "txt"))
        }

        let invalidUTF8File = tempRoot.appendingPathComponent("broken.swift")
        try Data([0xFF, 0xFE, 0x00, 0xD8]).write(to: invalidUTF8File)
        XCTAssertThrowsError(try CodeMapEngine.shared.extractFile(at: invalidUTF8File)) { error in
            XCTAssertEqual(error as? CodeMapError, .undecodableFile(path: invalidUTF8File.path))
        }
    }

    func testExtractDirectoryRespectsOptionsDeterminismAndSkips() throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let srcDir = tempRoot.appendingPathComponent("src", isDirectory: true)
        let nestedDir = srcDir.appendingPathComponent("nested", isDirectory: true)
        let excludedDir = tempRoot.appendingPathComponent("node_modules", isDirectory: true)
        let hiddenDir = tempRoot.appendingPathComponent(".hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: excludedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)

        try "struct Alpha { let id: Int }\n".write(
            to: srcDir.appendingPathComponent("alpha.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "def compute(x: int) -> int:\n    return x\n".write(
            to: nestedDir.appendingPathComponent("beta.py"),
            atomically: true,
            encoding: .utf8
        )
        try "// empty\n".write(
            to: srcDir.appendingPathComponent("empty.swift"),
            atomically: true,
            encoding: .utf8
        )
        try Data([0xFF, 0xD8, 0xFF, 0x00, 0x80]).write(
            to: srcDir.appendingPathComponent("binary.swift")
        )
        try "ignored readme".write(
            to: tempRoot.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try "export function ignoredDep() {}\n".write(
            to: excludedDir.appendingPathComponent("dep.ts"),
            atomically: true,
            encoding: .utf8
        )
        try "struct Secret {}\n".write(
            to: hiddenDir.appendingPathComponent("secret.swift"),
            atomically: true,
            encoding: .utf8
        )

        let symlinkURL = srcDir.appendingPathComponent("link.swift")
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: srcDir.appendingPathComponent("alpha.swift")
        )

        let engine = CodeMapEngine()
        let result = try engine.extractDirectory(at: tempRoot)
        XCTAssertFalse(result.truncated)
        XCTAssertEqual(result.files.map(\.path), ["src/alpha.swift", "src/nested/beta.py"])
        XCTAssertEqual(
            result.skippedFiles,
            [
                CodeMapSkippedFile(relativePath: "src/binary.swift", language: .swift, reason: .undecodable),
                CodeMapSkippedFile(relativePath: "src/empty.swift", language: .swift, reason: .noSymbols)
            ]
        )
        XCTAssertTrue(result.render().contains("File: src/alpha.swift"))
        XCTAssertTrue(result.render().contains("File: src/nested/beta.py"))

        let filtered = try engine.extractDirectory(
            at: tempRoot,
            options: CodeMapOptions(
                languages: [.swift],
                includeHidden: true,
                includeEmptyFiles: true
            )
        )
        XCTAssertEqual(
            filtered.files.map(\.path),
            [".hidden/secret.swift", "src/alpha.swift", "src/empty.swift"]
        )

        let capped = try engine.extractDirectory(
            at: tempRoot,
            options: CodeMapOptions(languages: [.python, .swift], maxFiles: 1)
        )
        XCTAssertTrue(capped.truncated)
        XCTAssertEqual(capped.files.count + capped.skippedFiles.count, 1)

        let fileURL = srcDir.appendingPathComponent("alpha.swift")
        XCTAssertThrowsError(try engine.extractDirectory(at: fileURL)) { error in
            XCTAssertEqual(error as? CodeMapError, .notADirectory(path: fileURL.path))
        }
    }

    func testDirectoryOrdersPrefixSiblingsBeforeApplyingFileLimit() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        for name in ["lib", "unmapped"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name),
                withIntermediateDirectories: true
            )
        }
        for path in ["lib.swift", "lib/index.swift"] {
            try "struct Example { let id: Int }\n".write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        for path in ["unmapped.swift", "unmapped/index.swift"] {
            try "// empty\n".write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        let engine = CodeMapEngine()
        let summary = try engine.extractDirectory(at: root)
        XCTAssertEqual(summary.files.map(\.path), ["lib.swift", "lib/index.swift"])
        XCTAssertEqual(summary.skippedFiles.map(\.relativePath), ["unmapped.swift", "unmapped/index.swift"])

        let limited = try engine.extractDirectory(at: root, options: CodeMapOptions(maxFiles: 1))
        XCTAssertTrue(limited.truncated)
        XCTAssertEqual(limited.files.map(\.path), ["lib.swift"])
        XCTAssertTrue(limited.skippedFiles.isEmpty)
    }

    func testDirectoryFollowsOnlyLinksWithinCanonicalRoot() throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let root = tempRoot.appendingPathComponent("root", isDirectory: true)
        let internalDirectory = root.appendingPathComponent("internal", isDirectory: true)
        let sibling = tempRoot.appendingPathComponent("root-sibling", isDirectory: true)
        let internalFile = internalDirectory.appendingPathComponent("valid.swift")
        let siblingFile = sibling.appendingPathComponent("unrelated.swift")
        let fileManager = FileManager.default

        for directory in [internalDirectory, sibling] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for file in [internalFile, siblingFile] {
            try "struct Example { let id: Int }\n".write(to: file, atomically: true, encoding: .utf8)
        }

        try fileManager.createSymbolicLink(at: root.appendingPathComponent("alias.swift"), withDestinationURL: internalFile)
        try fileManager.createSymbolicLink(at: root.appendingPathComponent("cycle"), withDestinationURL: root)
        try fileManager.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: sibling)
        try fileManager.createSymbolicLink(at: root.appendingPathComponent("outside.swift"), withDestinationURL: siblingFile)

        let summary = try CodeMapEngine.shared.extractDirectory(at: root, options: CodeMapOptions(followSymlinks: true))
        XCTAssertEqual(summary.files.map(\.path), ["alias.swift", "internal/valid.swift"])
        XCTAssertTrue(summary.skippedFiles.isEmpty)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeMapPublicAPITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
