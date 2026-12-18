import Foundation
@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceFilesOffMainComputeTests: XCTestCase {
    func testSearchFolderSuffixIndexOffMainBuildsAndResolvesNestedSuffixes() async {
        let snapshots: [String: SearchFolderPathSnapshot] = [
            "/repo/Sources/FeatureA/Views": .init(fullPath: "/repo/Sources/FeatureA/Views", relativePath: "Sources/FeatureA/Views"),
            "/repo/Sources/FeatureB/Views": .init(fullPath: "/repo/Sources/FeatureB/Views", relativePath: "Sources/FeatureB/Views"),
            "/repo/Tests/Unit": .init(fullPath: "/repo/Tests/Unit", relativePath: "Tests/Unit")
        ]

        let index = await SearchFolderSuffixIndexOffMain.build(
            foldersByFullPath: snapshots,
            caseInsensitive: true
        )

        let viewMatches = resolveFoldersBySuffixFragment("views", using: index, caseInsensitive: true)
        XCTAssertEqual(Set(viewMatches.map(\.fullPath)), [
            "/repo/Sources/FeatureA/Views",
            "/repo/Sources/FeatureB/Views"
        ])

        let scopedMatch = resolveFoldersBySuffixFragment("FeatureA/Views", using: index, caseInsensitive: true)
        XCTAssertEqual(scopedMatch.map(\.fullPath), ["/repo/Sources/FeatureA/Views"])
    }

    func testWorkspaceExternalReadableFileOffMainResolvesSymlinksAndEnforcesRootBoundary() async throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceFilesOffMainComputeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let allowedDirectory = try XCTUnwrap(
            AgentSupportDirectoryCatalog.effectiveAlwaysReadableDirectories(homeDirectoryURL: tempHome).first
        )
        try FileManager.default.createDirectory(at: allowedDirectory.url, withIntermediateDirectories: true)

        let realFileURL = allowedDirectory.url.appendingPathComponent("notes.md")
        try Data("hello".utf8).write(to: realFileURL)

        let symlinkInAllowedURL = allowedDirectory.url.appendingPathComponent("alias.md")
        try FileManager.default.createSymbolicLink(at: symlinkInAllowedURL, withDestinationURL: realFileURL)

        let outsideFileURL = tempHome.appendingPathComponent("outside.md")
        try Data("secret".utf8).write(to: outsideFileURL)

        let escapingSymlinkURL = allowedDirectory.url.appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: escapingSymlinkURL, withDestinationURL: outsideFileURL)

        let resolvedReal = await WorkspaceExternalReadableFileOffMain.resolveFile(
            atAbsolutePath: realFileURL.path,
            homeDirectoryURL: tempHome
        )
        XCTAssertNotNil(resolvedReal)
        XCTAssertEqual(
            resolvedReal?.absolutePath,
            AgentSupportDirectoryCatalog.normalizedPath(for: realFileURL.resolvingSymlinksInPath().standardizedFileURL.path)
        )

        let resolvedAlias = await WorkspaceExternalReadableFileOffMain.resolveFile(
            atAbsolutePath: symlinkInAllowedURL.path,
            homeDirectoryURL: tempHome
        )
        XCTAssertEqual(resolvedAlias?.absolutePath, resolvedReal?.absolutePath)

        // Directories, outside paths, and symlinks escaping the allowed directory must be rejected.
        let resolvedDirectory = await WorkspaceExternalReadableFileOffMain.resolveFile(
            atAbsolutePath: allowedDirectory.url.path,
            homeDirectoryURL: tempHome
        )
        XCTAssertNil(resolvedDirectory)

        let resolvedOutside = await WorkspaceExternalReadableFileOffMain.resolveFile(
            atAbsolutePath: outsideFileURL.path,
            homeDirectoryURL: tempHome
        )
        XCTAssertNil(resolvedOutside)

        let resolvedEscape = await WorkspaceExternalReadableFileOffMain.resolveFile(
            atAbsolutePath: escapingSymlinkURL.path,
            homeDirectoryURL: tempHome
        )
        XCTAssertNil(resolvedEscape)
    }
}
