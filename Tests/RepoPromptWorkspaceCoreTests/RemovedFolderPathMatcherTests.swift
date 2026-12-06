import RepoPromptWorkspaceCore
import XCTest

final class RemovedFolderPathMatcherTests: XCTestCase {
    func testExactAndDescendantPathsMatchWhileSiblingPrefixesDoNot() {
        let matcher = RemovedFolderPathMatcher(removedFolderPaths: ["/repo/src/old"])

        XCTAssertTrue(matcher.containsPathEqualToOrInsideRemovedFolder("/repo/src/old"))
        XCTAssertTrue(matcher.containsPathEqualToOrInsideRemovedFolder("/repo/src/old/nested/file.swift"))
        XCTAssertFalse(matcher.containsPathEqualToOrInsideRemovedFolder("/repo/src/old-copy/file.swift"))
        XCTAssertFalse(matcher.containsPathEqualToOrInsideRemovedFolder("/repo/src"))
    }

    func testEmptyRemovedSetNeverMatches() {
        let matcher = RemovedFolderPathMatcher(removedFolderPaths: [])

        XCTAssertFalse(matcher.containsPathEqualToOrInsideRemovedFolder("/repo/file.swift"))
        XCTAssertFalse(matcher.containsPathEqualToOrInsideRemovedFolder("/"))
    }

    func testRootRemovalMatchesAnyAbsolutePath() {
        let matcher = RemovedFolderPathMatcher(removedFolderPaths: ["/"])

        XCTAssertTrue(matcher.containsPathEqualToOrInsideRemovedFolder("/"))
        XCTAssertTrue(matcher.containsPathEqualToOrInsideRemovedFolder("/repo/file.swift"))
    }

    func testCombiningCharacterAfterSlashDoesNotHideSeparator() {
        let matcher = RemovedFolderPathMatcher(removedFolderPaths: ["/repo/dir"])
        let pathWithCombiningAcuteAfterSlash = "/repo/dir/\u{0301}file.swift"

        XCTAssertTrue(matcher.containsPathEqualToOrInsideRemovedFolder(pathWithCombiningAcuteAfterSlash))
    }
}
