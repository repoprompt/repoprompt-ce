import Foundation
import RepoPromptVCS
import XCTest

final class GitReadSafetyUnitTests: XCTestCase {
    func testReadPolicyRecognizesBuilderPrefixesAndLeavesMutationsAlone() throws {
        let status = ["-c", "core.fsmonitor=false", "status", "--porcelain=v2"]
        XCTAssertTrue(GitReadSafety.isRead(status))
        XCTAssertTrue(GitReadSafety.needsDriverCheck(status))
        XCTAssertTrue(GitReadSafety.isRead(["--git-dir", "/repo/.git", "config", "--get", "core.bare"]))
        for arguments in [["fetch", "--all"], ["worktree", "add", "path"], ["commit", "-m", "message"]] {
            XCTAssertFalse(GitReadSafety.isRead(arguments))
            XCTAssertEqual(GitReadSafety.arguments(arguments), arguments)
        }
        let diff = GitReadSafety.arguments(["diff", "HEAD", "--", "file"])
        XCTAssertTrue(diff.contains("--no-textconv"))
        XCTAssertEqual(GitReadSafety.arguments(diff), diff)
        XCTAssertLessThan(try XCTUnwrap(diff.firstIndex(of: "--no-textconv")), try XCTUnwrap(diff.firstIndex(of: "--")))
        XCTAssertEqual(GitReadSafety.arguments(["config", "--get", "core.fsmonitor"]), ["config", "--get", "core.fsmonitor"])
        let show = GitReadSafety.arguments(["show", "-s", "--end-of-options", "HEAD"])
        XCTAssertLessThan(try XCTUnwrap(show.firstIndex(of: "--no-textconv")), try XCTUnwrap(show.firstIndex(of: "--end-of-options")))
        XCTAssertEqual(GitReadSafety.arguments(show), show)
        XCTAssertTrue(show.contains("core.hooksPath=/dev/null"))
        let conflicting = GitReadSafety.arguments(["diff", "--no-ext-diff", "--ext-diff", "--no-textconv", "--textconv", "HEAD", "--", "file"])
        let separator = try XCTUnwrap(conflicting.firstIndex(of: "--"))
        XCTAssertEqual(Array(conflicting[..<separator].suffix(3)), ["--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty"])
        XCTAssertEqual(GitReadSafety.arguments(conflicting), conflicting)
    }

    func testDriverScopeParserFailsClosedWithoutDiscardingUserOnlyDrivers() throws {
        try GitReadSafety.validateDriverConfiguration(Data("global\0filter.lfs.process\nuser-filter\0".utf8))
        try GitReadSafety.validateDriverConfiguration(Data("local\0filter.a=b.c.clean\n\0".utf8))
        for text in [
            "local\0filter.a=b.c.clean\nprogram\0",
            "worktree\0merge.custom.driver\nprogram\0",
            "local\0filter.custom.process\0",
            "unknown\0filter.custom.clean\nprogram\0",
            "local\0filter.custom.clean\nprogram"
        ] {
            XCTAssertThrowsError(try GitReadSafety.validateDriverConfiguration(Data(text.utf8)))
        }
        XCTAssertThrowsError(try GitReadSafety.validateDriverConfiguration(Data([0xFF, 0])))
        let filter = Data("local\0filter.custom.clean\nprogram\0".utf8)
        let merge = Data("local\0merge.custom.driver\nprogram\0".utf8)
        try GitReadSafety.validateDriverConfiguration(filter, for: ["log", "-1"])
        try GitReadSafety.validateDriverConfiguration(merge, for: ["status", "--porcelain"])
        XCTAssertThrowsError(try GitReadSafety.validateDriverConfiguration(filter, for: ["status"]))
        XCTAssertThrowsError(try GitReadSafety.validateDriverConfiguration(merge, for: ["merge-tree"]))
        XCTAssertThrowsError(try GitReadSafety.validateDriverConfiguration(filter, for: ["merge-tree"]))
        XCTAssertFalse(GitReadSafety.needsDriverCheck(["diff-tree", "HEAD"]))
    }

    func testDriverAndOwnershipFailureFormattingPreservesOnlyBoundedRedactedDiagnostics() {
        let stderr = Data(("fatal: bad config line 42 in file /secret/path?token=private\n" + String(repeating: "sensitive-value\n", count: 2000)).utf8)
        for diagnostic in [
            GitReadSafety.driverQueryFailure(exitCode: 128, stderr: stderr),
            GitReadSafety.ownershipProbeFailure(exitCode: 128, stderr: stderr)
        ] {
            XCTAssertTrue(diagnostic.contains("exit 128"))
            XCTAssertTrue(diagnostic.contains("bad config line 42"))
            XCTAssertLessThan(diagnostic.utf8.count, 1024)
            for secret in ["/secret", "private", "sensitive-value"] {
                XCTAssertFalse(diagnostic.contains(secret))
            }
        }
    }
}
