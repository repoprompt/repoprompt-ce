import Foundation
import RepoPromptTestSupport
import XCTest

final class ReviewGitRepositoryFixtureTests: XCTestCase {
    func testInitializationPreservesExistingLocalConfiguration() throws {
        let fixture = try ReviewGitRepositoryFixture()
        let root = try fixture.makeRepository(named: "existing", files: ["root.txt": "one"])
        try fixture.runGit(["config", "user.name", "Existing identity"], at: root)
        let config = root.appendingPathComponent(".git/config")
        let original = try Data(contentsOf: config)

        XCTAssertThrowsError(try fixture.initializeRepository(at: root)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertEqual(try fixture.runGit(["branch", "--show-current"], at: root), "main\n")
    }

    func testSeparateDirectoryOwnsSettingsAndCannotBeReused() throws {
        let fixture = try ReviewGitRepositoryFixture()
        let root = fixture.sandbox.appendingPathComponent("checkout")
        let metadata = fixture.sandbox.appendingPathComponent("settings.git")
        try fixture.initializeRepository(at: root, separateGitDirectory: metadata)
        try fixture.write("one", to: "file.txt", at: root)
        try fixture.stage("file.txt", at: root)
        try fixture.commit("Initial", at: root)
        XCTAssertEqual(
            try fixture.runGit(["log", "-1", "--format=%an <%ae>"], at: root),
            "RepoPrompt Test <repoprompt@example.test>\n"
        )
        let second = fixture.sandbox.appendingPathComponent("second")
        XCTAssertThrowsError(try fixture.initializeRepository(at: second, separateGitDirectory: metadata)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.appendingPathComponent(".git").path))
    }
}
