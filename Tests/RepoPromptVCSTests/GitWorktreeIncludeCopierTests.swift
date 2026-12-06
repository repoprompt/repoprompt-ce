import Darwin
import Foundation
import RepoPromptVCS
import XCTest

final class GitWorktreeIncludeCopierTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitWorktreeIncludeCopierTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
        sandbox = nil
    }

    func testIncludeCopierClonesSelectedIgnoredFilesAndKeepsExistingDestinations() throws {
        let (source, destination) = try makeIncludeRoots(include: ".env.local\nconfig/\n!config/skip.json\n")
        try write("TOKEN=1\n", to: ".env.local", at: source)
        try write("{}\n", to: "config/app.json", at: source)
        try write("{}\n", to: "config/skip.json", at: source)
        try write("new\n", to: "config/existing.json", at: source)
        try write("keep\n", to: "config/existing.json", at: destination)

        let result = try XCTUnwrap(GitWorktreeIncludeCopier.copyIncludedFiles(
            from: source,
            to: destination,
            ignoredFilesNULOutput: ".env.local\0config/app.json\0config/skip.json\0config/existing.json\0"
        ))

        XCTAssertEqual(result.copiedRelativePaths, [".env.local", "config/app.json"])
        XCTAssertEqual(result.copiedCount, 2)
        XCTAssertEqual(result.matchedCount, 3)
        XCTAssertEqual(result.clonedCount, try volumeSupportsCloning(source) ? 2 : 0)
        XCTAssertEqual(result.skippedSummaries, ["destination already exists for config/existing.json"])
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("config/existing.json")), "keep\n")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent(".env.local")), "TOKEN=1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("config/skip.json").path))
    }

    func testIncludeCopierFallsBackToExclusiveCopyWhenCloningIsUnsupported() throws {
        let (source, destination) = try makeIncludeRoots(include: "secrets/\n")
        try write("key\n", to: "secrets/dev.pem", at: source)
        XCTAssertEqual(chmod(source.appendingPathComponent("secrets/dev.pem").path, 0o600), 0)

        let result = try XCTUnwrap(GitWorktreeIncludeCopier.copyIncludedFiles(
            from: source,
            to: destination,
            ignoredFilesNULOutput: "secrets/dev.pem\0",
            clone: { _, _, _, _ in ENOTSUP }
        ))

        XCTAssertEqual(result.copiedCount, 1)
        XCTAssertEqual(result.clonedCount, 0)
        XCTAssertNil(result.warningText)
        let copied = destination.appendingPathComponent("secrets/dev.pem")
        XCTAssertEqual(try String(contentsOf: copied), "key\n")
        let permissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: copied.path)[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(permissions.intValue, 0o600)
    }

    func testIncludeCopierCopiesUntrackedMatchesOnlyWhenListedAndSkipsSymlinks() throws {
        let (source, destination) = try makeIncludeRoots(include: "local/\n")
        try write("draft\n", to: "local/draft.md", at: source)
        try FileManager.default.createSymbolicLink(
            at: source.appendingPathComponent("local/link"),
            withDestinationURL: source.appendingPathComponent("local/draft.md")
        )

        let withoutOptIn = try GitWorktreeIncludeCopier.copyIncludedFiles(
            from: source,
            to: destination,
            ignoredFilesNULOutput: ""
        )
        XCTAssertNil(withoutOptIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("local/draft.md").path))

        let result = try XCTUnwrap(GitWorktreeIncludeCopier.copyIncludedFiles(
            from: source,
            to: destination,
            ignoredFilesNULOutput: "",
            untrackedFilesNULOutput: "local/draft.md\0local/link\0"
        ))
        XCTAssertEqual(result.copiedRelativePaths, ["local/draft.md"])
        XCTAssertEqual(result.copiedUntrackedCount, 1)
        XCTAssertEqual(result.skippedSummaries, ["source is not a regular file for local/link"])
    }

    private func makeIncludeRoots(include: String) throws -> (URL, URL) {
        let name = UUID().uuidString
        let source = sandbox.appendingPathComponent("include-source-\(name)", isDirectory: true)
        let destination = sandbox.appendingPathComponent("include-destination-\(name)", isDirectory: true)
        try write(include, to: ".worktreeinclude", at: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        return (source, destination)
    }

    private func write(_ content: String, to relativePath: String, at root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func volumeSupportsCloning(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning == true
    }
}
