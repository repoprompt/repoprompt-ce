import Foundation
import RepoPromptVCS
import XCTest

final class GitOutputParsersTests: XCTestCase {
    func testParseStatusUsesRenameDestinationAndIgnoresDirectoryPlaceholders() {
        let status = """
         M Sources/A.swift
        R  old/B.swift -> new/B.swift
        ?? Untracked.txt
        ?? IgnoredDir/
        """
        let files = GitOutputParsers.parseStatusOutput(status)
        XCTAssertEqual(files, [
            VCSUncommittedFile(path: "Sources/A.swift", status: "M"),
            VCSUncommittedFile(path: "new/B.swift", status: "R"),
            VCSUncommittedFile(path: "Untracked.txt", status: "??")
        ])
    }

    func testPorcelainZUsesDestinationsAndSkipsRenameAndCopySources() {
        let records = [
            " M Sources/A.swift",
            "RM new/B.swift", "M  old/B.swift",
            " C new/C.swift", "?? old/C.swift",
            "?? Untracked.txt",
            ""
        ]
        let porcelainZ = Data(records.joined(separator: "\0").utf8)

        XCTAssertEqual(
            GitOutputParsers.changedPathsFromPorcelainZ(porcelainZ),
            ["Sources/A.swift", "new/B.swift", "new/C.swift", "Untracked.txt"]
        )
    }

    func testParseLogSummariesCommitInfoAndBlameOutput() throws {
        let log = """
        __C__aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\taaaaaaa\tAda\t2026-01-02T03:04:05Z\tInitial commit
        10\t2\tSources/A.swift
        -\t-\tAssets/icon.png
        """
        let summaries = GitOutputParsers.parseLogSummaries(log)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].id, String(repeating: "a", count: 40))
        XCTAssertEqual(summaries[0].shortID, "aaaaaaa")
        XCTAssertEqual(summaries[0].filesChanged, 2)
        XCTAssertEqual(summaries[0].insertions, 10)
        XCTAssertEqual(summaries[0].deletions, 2)

        let info = try GitOutputParsers.parseCommitInfo(
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\tbbbbbbb\tGrace\t2026-01-03T04:05:06Z\tSubject\n\nBody\n"
        )
        XCTAssertEqual(info.id, String(repeating: "b", count: 40))
        XCTAssertEqual(info.message, "Subject\n\nBody")

        let sha = String(repeating: "c", count: 40)
        let blame = """
        \(sha) 1 1 1
        author Linus
        author-time 1700000000
        \tlet x = 1
        """
        let lines = GitOutputParsers.parseBlameOutput(blame)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].line, 1)
        XCTAssertEqual(lines[0].id, "ccccccc")
        XCTAssertEqual(lines[0].author, "Linus")
        XCTAssertEqual(lines[0].content, "let x = 1")
    }

    func testParseBranchesTagsAheadBehindAndMergeConflicts() throws {
        let branches = GitOutputParsers.parseBranchOutputWithDates(
            "main\t2026-01-02 03:04:05 +0000\t*\nfeature\t2026-01-01 00:00:00 +0000\t\n"
        )
        XCTAssertEqual(branches.count, 2)
        XCTAssertTrue(branches[0].isCurrent)
        XCTAssertNotNil(branches[0].lastCommitDate)
        XCTAssertFalse(branches[1].isCurrent)

        let tags = GitOutputParsers.parseTagOutputWithDates("v1.0.0\t2026-01-02 03:04:05 +0000\n")
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(tags[0].name, "v1.0.0")
        XCTAssertNotNil(tags[0].commitDate)

        let aheadBehind = try GitOutputParsers.parseAheadBehind("3\t5\n")
        XCTAssertEqual(aheadBehind.behind, 3)
        XCTAssertEqual(aheadBehind.ahead, 5)

        let treeOID = String(repeating: "f", count: 40)
        XCTAssertEqual(
            GitOutputParsers.parseMergeTreeConflictFiles("\(treeOID)\nSources/Z.swift\nSources/A.swift\n"),
            ["Sources/A.swift", "Sources/Z.swift"]
        )
    }

    func testBranchSwitchValidationAndSwitchFallback() throws {
        XCTAssertNoThrow(try GitBranchSwitchValidation.validateLocalBranchName("feature/ok"))
        XCTAssertThrowsError(try GitBranchSwitchValidation.validateLocalBranchName("-bad"))
        XCTAssertThrowsError(try GitBranchSwitchValidation.validateLocalBranchName(" main"))
        XCTAssertThrowsError(try GitBranchSwitchValidation.validateExpectedCheckout(
            expectedBranch: "main",
            expectedHead: nil,
            actualBranch: "other",
            actualHead: "1234567"
        ))
        XCTAssertTrue(GitBranchSwitchValidation.shouldFallbackFromGitSwitchError("git: 'switch' is not a git command."))
        XCTAssertFalse(GitBranchSwitchValidation.shouldFallbackFromGitSwitchError("error: local changes would be overwritten"))
    }
}
