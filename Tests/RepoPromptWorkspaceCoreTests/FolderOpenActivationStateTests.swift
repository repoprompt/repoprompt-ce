import Foundation
import RepoPromptWorkspaceCore
import XCTest

final class FolderOpenActivationStateTests: XCTestCase {
    func testContainsRequiresRootInBothDeclaredAndLoadedSets() {
        let rootA = WorkspaceRootSetKey(paths: ["/tmp/repo-a"])
        let rootB = WorkspaceRootSetKey(paths: ["/tmp/repo-b"])
        let state = FolderOpenActivationState(
            workspaceID: UUID(),
            declaredRoots: WorkspaceRootSetKey(paths: ["/tmp/repo-a", "/tmp/repo-b"]),
            loadedRoots: WorkspaceRootSetKey(paths: ["/tmp/repo-a"])
        )

        XCTAssertTrue(state.contains(rootA))
        XCTAssertFalse(state.contains(rootB))
    }

    func testContainsReturnsFalseForEmptyExpectedRoot() {
        let state = FolderOpenActivationState(
            workspaceID: nil,
            declaredRoots: WorkspaceRootSetKey(paths: ["/tmp/repo-a"]),
            loadedRoots: WorkspaceRootSetKey(paths: ["/tmp/repo-a"])
        )

        XCTAssertFalse(state.contains(WorkspaceRootSetKey(paths: [])))
    }

    func testContainsMatchesCaseInsensitivelyLikeWorkspaceRootSetKey() {
        let state = FolderOpenActivationState(
            workspaceID: UUID(),
            declaredRoots: WorkspaceRootSetKey(paths: ["/tmp/Repo-A/"]),
            loadedRoots: WorkspaceRootSetKey(paths: ["/tmp/repo-a"])
        )

        XCTAssertTrue(state.contains(WorkspaceRootSetKey(paths: ["/tmp/REPO-A"])))
    }
}
