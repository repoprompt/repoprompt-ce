import Foundation
import RepoPromptTestSupport
import RepoPromptVCS
import RepoPromptWorkspaceContext
import XCTest

final class GitTreeInventorySpoolTests: XCTestCase {
    func testMissingTreePreservesTypedGitFailure() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: #function)
        let root = fixture.sandbox.appendingPathComponent("repo", isDirectory: true)
        try fixture.runGit(["init", "--object-format=sha1", root.path], at: fixture.sandbox)
        let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: root))
        let missingTree = try GitObjectID(
            objectFormat: .sha1,
            lowercaseHex: String(repeating: "0", count: GitObjectFormat.sha1.oidHexCount)
        )
        let prefix = try GitRepositoryRelativeRootPrefix("")

        do {
            _ = try await GitService().spoolLoadedRootTreeInventory(
                missingTree,
                in: layout,
                prefix: prefix
            )
            XCTFail("Expected the missing tree to fail the Git inventory command")
        } catch let GitTargetEvidenceCollectionError.gitFailure(exitCode, stderr) {
            XCTAssertNotEqual(exitCode, 0)
            XCTAssertFalse(stderr.isEmpty)
        }
    }
}
