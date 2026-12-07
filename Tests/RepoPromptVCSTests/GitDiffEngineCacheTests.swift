import Foundation
import RepoPromptTestSupport
@testable import RepoPromptVCS
import XCTest

#if DEBUG
    final class GitDiffEngineCacheTests: XCTestCase {
        func testHitRefreshesRecencyBeforeEntryLimitEviction() throws {
            var cache = GitDiffEngine.DiffTextCache(
                limits: .init(maximumEntryCount: 2, maximumRetainedUTF8Bytes: .max)
            )
            let first = makeKey("a")
            let second = makeKey("b")
            let third = makeKey("c")

            cache.admit(makeResult("first"), for: first)
            cache.admit(makeResult("second"), for: second)
            XCTAssertEqual(try XCTUnwrap(cache.value(for: first)).text, "first")
            cache.admit(makeResult("third"), for: third)

            XCTAssertNil(cache.value(for: second))
            XCTAssertEqual(cache.value(for: first)?.text, "first")
            XCTAssertEqual(cache.value(for: third)?.text, "third")
            XCTAssertEqual(cache.healthSnapshot.entryCount, 2)
            XCTAssertEqual(cache.healthSnapshot.evictionCount, 1)
        }

        func testRetainedByteLimitCountsFullAndPerFileStringsAndEvictsLRU() throws {
            let firstKey = makeKey("a")
            let secondKey = makeKey("b")
            let thirdKey = makeKey("c")
            let result = makeResult("full", perFile: ["file.swift": "full"])
            let oneEntryBytes = GitDiffEngine.DiffTextCache.retainedUTF8ByteCount(
                for: firstKey,
                result: result
            )
            let expectedBytes = [
                firstKey.repoPath,
                firstKey.targetKey,
                firstKey.selectedPathsKey,
                firstKey.statusHash,
                result.fingerprint.headSHA,
                result.fingerprint.baseRef,
                result.fingerprint.statusHash,
                result.text,
                "file.swift",
                "full"
            ].reduce(0) { $0 + $1.utf8.count }
            XCTAssertEqual(oneEntryBytes, expectedBytes)
            var cache = GitDiffEngine.DiffTextCache(
                limits: .init(maximumEntryCount: 3, maximumRetainedUTF8Bytes: oneEntryBytes * 2)
            )

            cache.admit(result, for: firstKey)
            cache.admit(result, for: secondKey)
            _ = try XCTUnwrap(cache.value(for: firstKey))
            cache.admit(result, for: thirdKey)

            XCTAssertNil(cache.value(for: secondKey))
            XCTAssertNotNil(cache.value(for: firstKey))
            XCTAssertNotNil(cache.value(for: thirdKey))
            XCTAssertEqual(cache.count, 2)
            XCTAssertEqual(cache.retainedUTF8Bytes, oneEntryBytes * 2)
        }

        func testReplacementUpdatesAccountingAndOversizedReplacementRemovesOldValue() {
            let key = makeKey("same")
            let small = makeResult("small")
            let replacement = makeResult("replacement", perFile: ["file": "replacement"])
            let replacementBytes = GitDiffEngine.DiffTextCache.retainedUTF8ByteCount(
                for: key,
                result: replacement
            )
            var cache = GitDiffEngine.DiffTextCache(
                limits: .init(maximumEntryCount: 2, maximumRetainedUTF8Bytes: replacementBytes)
            )

            XCTAssertTrue(cache.admit(small, for: key))
            XCTAssertTrue(cache.admit(replacement, for: key))
            XCTAssertEqual(cache.count, 1)
            XCTAssertEqual(cache.retainedUTF8Bytes, replacementBytes)
            XCTAssertEqual(cache.value(for: key)?.text, "replacement")
            XCTAssertEqual(cache.healthSnapshot.replacementCount, 1)

            let oversized = makeResult(String(repeating: "x", count: replacementBytes + 1))
            XCTAssertFalse(cache.admit(oversized, for: key))
            XCTAssertNil(cache.value(for: key))
            XCTAssertEqual(cache.count, 0)
            XCTAssertEqual(cache.retainedUTF8Bytes, 0)
            XCTAssertEqual(cache.healthSnapshot.oversizedRejectionCount, 1)
        }

        func testByteAccountingSaturatesOnOverflow() {
            XCTAssertEqual(GitDiffEngine.DiffTextCache.saturatingAdd(.max, 1), .max)
            XCTAssertEqual(GitDiffEngine.DiffTextCache.saturatingAdd(.max - 1, 1), .max)
        }

        func testLookupBypassStillAdmitsRecomputedResult() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try makeModifiedRepository(using: fixture)
            let engine = GitDiffEngine(
                vcsService: VCSService(),
                gitService: GitService(),
                cacheLimits: .init(maximumEntryCount: 2, maximumRetainedUTF8Bytes: 1024 * 1024)
            )

            let cached = try await engine.diffText(
                target: .uncommitted(base: "HEAD"),
                scope: .all,
                selectedAbsolutePaths: [],
                repoURL: repo
            )
            let beforeBypass = await engine.cacheHealthSnapshot()

            let bypassed = try await engine.diffText(
                target: .uncommitted(base: "HEAD"),
                scope: .all,
                selectedAbsolutePaths: [],
                repoURL: repo,
                allowCachedResult: false
            )

            XCTAssertEqual(bypassed.text, cached.text)
            XCTAssertFalse(bypassed.text.isEmpty)
            XCTAssertFalse(bypassed.perFile?.isEmpty ?? true)
            let snapshot = await engine.cacheHealthSnapshot()
            XCTAssertEqual(snapshot.entryCount, 1)
            XCTAssertEqual(snapshot.hitCount, 0)
            XCTAssertEqual(snapshot.missCount, 1)
            XCTAssertEqual(snapshot.bypassCount, 1)
            // Force refresh must replace the resident entry, not leave it stale.
            XCTAssertEqual(snapshot.admissionCount, beforeBypass.admissionCount + 1)
            XCTAssertEqual(snapshot.replacementCount, 1)
        }

        func testEditAfterStagedRenameRefreshesCachedDiff() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(named: "repo", files: ["Original.swift": "let value = 1\n"])
            try fixture.runGit(["config", "status.renames", "true"], at: repo)
            try fixture.runGit(["mv", "Original.swift", "Renamed.swift"], at: repo)
            try fixture.write("let value = 2\n", to: "Renamed.swift", at: repo)

            let git = GitService()
            let statusBefore = try await git.getStatusPorcelainZ(at: repo)
            XCTAssertEqual(statusBefore, Data("RM Renamed.swift\0Original.swift\0".utf8))

            let engine = GitDiffEngine(vcsService: VCSService(), gitService: git)
            let initial = try await engine.diffText(
                target: .uncommitted(base: "HEAD"),
                scope: .all,
                selectedAbsolutePaths: [],
                repoURL: repo
            )
            XCTAssertTrue(initial.text.contains("+let value = 2"))

            // The status records stay the same while the destination's file metadata changes.
            try fixture.write("let value = 30\n", to: "Renamed.swift", at: repo)
            let statusAfter = try await git.getStatusPorcelainZ(at: repo)
            XCTAssertEqual(statusAfter, statusBefore)

            let fresh = try await engine.diffText(
                target: .uncommitted(base: "HEAD"),
                scope: .all,
                selectedAbsolutePaths: [],
                repoURL: repo
            )
            XCTAssertNotEqual(fresh.fingerprint.statusHash, initial.fingerprint.statusHash)
            XCTAssertTrue(fresh.text.contains("+let value = 30"))
            XCTAssertFalse(fresh.text.contains("+let value = 2"))
        }

        func testForcedRefreshReplacesStaleSameKeyEntryForLaterCachedReads() {
            // Simulates force-refresh (allowCachedResult:false) when fingerprint/statusHash is
            // unchanged across content edits: recompute must admit/replace so the next
            // ordinary lookup returns the refreshed diff.
            let key = makeKey("same-status-hash")
            var cache = GitDiffEngine.DiffTextCache(
                limits: .init(maximumEntryCount: 4, maximumRetainedUTF8Bytes: 1024 * 1024)
            )

            XCTAssertTrue(cache.admit(makeResult("stale-diff"), for: key))
            XCTAssertEqual(cache.value(for: key)?.text, "stale-diff")

            // Forced recompute path: skip lookup, still admit.
            cache.recordBypass()
            XCTAssertTrue(cache.admit(makeResult("fresh-diff"), for: key))

            XCTAssertEqual(cache.value(for: key)?.text, "fresh-diff")
            XCTAssertEqual(cache.count, 1)
            XCTAssertEqual(cache.healthSnapshot.bypassCount, 1)
            XCTAssertEqual(cache.healthSnapshot.replacementCount, 1)
            XCTAssertEqual(cache.healthSnapshot.admissionCount, 2)
        }

        func testForcedRefreshThenOrdinaryRequestReturnsRefreshedDiffText() async throws {
            try await assertSameFingerprintCallerRefresh(oversized: false)
        }

        func testOversizedForcedRefreshRemovesStaleSameKeyEntry() async throws {
            try await assertSameFingerprintCallerRefresh(oversized: true)
        }

        private func assertSameFingerprintCallerRefresh(oversized: Bool) async throws {
            let fixture = try ReviewGitRepositoryFixture(name: "GitDiffEngineCacheCallerRefresh")
            let padding = String(repeating: "let padding = 0\n", count: 256)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Feature.swift": "let value = 1\n" + padding]
            )
            let initialContent = "let value = 2\n" + padding
            try fixture.write(initialContent, to: "Feature.swift", at: repo)
            let fileURL = repo.appendingPathComponent("Feature.swift")
            // Use an exactly representable whole-second timestamp for both writes. Restoring
            // an arbitrary filesystem timestamp through Date can lose fractional precision.
            let originalModificationDate = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes(
                [.modificationDate: originalModificationDate],
                ofItemAtPath: fileURL.path
            )
            let service = VCSService()
            let engine = GitDiffEngine(
                vcsService: service,
                gitService: GitService(),
                cacheLimits: .init(maximumEntryCount: 2, maximumRetainedUTF8Bytes: 4096)
            )
            let status = GitStatusActor(vcsService: service, diffEngine: engine)
            _ = await status.updateRoots([repo.path])
            await status.setSelectedRoot(repo.path)
            // Do not enable polling: this test drives every refresh explicitly.
            let initial = await status.generateDiff(
                rootPath: repo.path,
                inclusionMode: .all,
                selectedAbsolutePaths: []
            )
            XCTAssertTrue(try XCTUnwrap(initial).contains("+let value = 2"))
            let initialFingerprint = try await engine.statusFingerprint(baseRef: "HEAD", repoURL: repo)
            let beforeRefresh = await engine.cacheHealthSnapshot()
            XCTAssertEqual(beforeRefresh.entryCount, 1)
            XCTAssertEqual(beforeRefresh.admissionCount, 1)

            let freshPadding = oversized ? padding.replacingOccurrences(of: "= 0", with: "= 9") : padding
            let freshContent = "let value = 3\n" + freshPadding
            XCTAssertEqual(freshContent.utf8.count, initialContent.utf8.count)
            try fixture.write(freshContent, to: "Feature.swift", at: repo)
            try FileManager.default.setAttributes(
                [.modificationDate: originalModificationDate],
                ofItemAtPath: fileURL.path
            )
            let freshFingerprint = try await engine.statusFingerprint(baseRef: "HEAD", repoURL: repo)
            XCTAssertEqual(freshFingerprint.headSHA, initialFingerprint.headSHA)
            XCTAssertEqual(freshFingerprint.baseRef, initialFingerprint.baseRef)
            XCTAssertEqual(freshFingerprint.statusHash, initialFingerprint.statusHash)

            let forced = await status.generateDiff(
                rootPath: repo.path,
                inclusionMode: .all,
                selectedAbsolutePaths: [],
                forceRefreshSnapshot: true
            )
            let freshText = try XCTUnwrap(forced)
            XCTAssertTrue(freshText.contains("+let value = 3"))
            XCTAssertFalse(freshText.contains("+let value = 2"))
            let afterRefresh = await engine.cacheHealthSnapshot()
            XCTAssertEqual(afterRefresh.bypassCount, beforeRefresh.bypassCount + 1)
            XCTAssertEqual(afterRefresh.hitCount, beforeRefresh.hitCount)
            XCTAssertEqual(afterRefresh.missCount, beforeRefresh.missCount)
            XCTAssertEqual(afterRefresh.replacementCount, beforeRefresh.replacementCount + 1)
            if oversized {
                XCTAssertGreaterThan(freshText.utf8.count, 4096)
                XCTAssertEqual(afterRefresh.entryCount, 0)
                XCTAssertEqual(afterRefresh.retainedUTF8Bytes, 0)
                XCTAssertEqual(afterRefresh.admissionCount, beforeRefresh.admissionCount)
                XCTAssertEqual(afterRefresh.oversizedRejectionCount, 1)
            } else {
                XCTAssertEqual(afterRefresh.entryCount, 1)
                XCTAssertEqual(afterRefresh.admissionCount, beforeRefresh.admissionCount + 1)
                XCTAssertEqual(afterRefresh.oversizedRejectionCount, 0)
            }

            let ordinary = await status.generateDiff(
                rootPath: repo.path,
                inclusionMode: .all,
                selectedAbsolutePaths: []
            )
            XCTAssertEqual(ordinary, freshText)
            let afterOrdinary = await engine.cacheHealthSnapshot()
            if oversized {
                XCTAssertEqual(afterOrdinary.hitCount, afterRefresh.hitCount)
                XCTAssertEqual(afterOrdinary.missCount, afterRefresh.missCount + 1)
                XCTAssertEqual(afterOrdinary.oversizedRejectionCount, 2)
                XCTAssertEqual(afterOrdinary.entryCount, 0)
                XCTAssertEqual(afterOrdinary.retainedUTF8Bytes, 0)
            } else {
                XCTAssertEqual(afterOrdinary.hitCount, afterRefresh.hitCount + 1)
                XCTAssertEqual(afterOrdinary.missCount, afterRefresh.missCount)
                XCTAssertEqual(afterOrdinary.admissionCount, afterRefresh.admissionCount)
            }
        }

        func testOversizedResultIsReturnedButNotCached() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try makeModifiedRepository(using: fixture)
            let engine = GitDiffEngine(
                vcsService: VCSService(),
                gitService: GitService(),
                cacheLimits: .init(maximumEntryCount: 2, maximumRetainedUTF8Bytes: 1)
            )

            let result = try await engine.diffText(
                target: .uncommitted(base: "HEAD"),
                scope: .all,
                selectedAbsolutePaths: [],
                repoURL: repo
            )

            XCTAssertFalse(result.text.isEmpty)
            XCTAssertFalse(result.perFile?.isEmpty ?? true)
            let snapshot = await engine.cacheHealthSnapshot()
            XCTAssertEqual(snapshot.entryCount, 0)
            XCTAssertEqual(snapshot.retainedUTF8Bytes, 0)
            XCTAssertEqual(snapshot.oversizedRejectionCount, 1)
        }

        func testConcurrentActorRequestsReturnFullResultsWithinBounds() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            // Distinct paths produce distinct cache keys so concurrent work is not
            // all hits on one identical request under actor isolation.
            let repo = try fixture.makeRepository(
                named: "repo",
                files: [
                    "A.swift": "let a = 1\n",
                    "B.swift": "let b = 1\n",
                    "C.swift": "let c = 1\n"
                ]
            )
            try fixture.write("let a = 2\n", to: "A.swift", at: repo)
            try fixture.write("let b = 2\n", to: "B.swift", at: repo)
            try fixture.write("let c = 2\n", to: "C.swift", at: repo)

            let pathA = repo.appendingPathComponent("A.swift").path
            let pathB = repo.appendingPathComponent("B.swift").path
            let pathC = repo.appendingPathComponent("C.swift").path
            let requests: [(GitDiffScope, [String])] = [
                (.all, []),
                (.selected, [pathA]),
                (.selected, [pathB]),
                (.selected, [pathC]),
                (.all, []),
                (.selected, [pathA]),
                (.selected, [pathB]),
                (.selected, [pathC])
            ]

            let maximumBytes = 1024 * 1024
            let engine = GitDiffEngine(
                vcsService: VCSService(),
                gitService: GitService(),
                cacheLimits: .init(maximumEntryCount: 2, maximumRetainedUTF8Bytes: maximumBytes)
            )

            let results = try await withThrowingTaskGroup(
                of: (Int, GitDiffEngine.DiffTextResult).self
            ) { group in
                for (index, request) in requests.enumerated() {
                    group.addTask {
                        let result = try await engine.diffText(
                            target: .uncommitted(base: "HEAD"),
                            scope: request.0,
                            selectedAbsolutePaths: request.1,
                            repoURL: repo
                        )
                        return (index, result)
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }

            XCTAssertEqual(results.count, requests.count)
            for (index, result) in results {
                XCTAssertFalse(result.text.isEmpty, "request \(index) returned empty diff")
                XCTAssertFalse(result.perFile?.isEmpty ?? true, "request \(index) missing per-file map")
            }
            // Distinct selected-path requests must not all collapse to the same body.
            let selectedBodies = results
                .filter { requests[$0.0].0 == .selected }
                .map(\.1.text)
            XCTAssertGreaterThan(Set(selectedBodies).count, 1)

            let snapshot = await engine.cacheHealthSnapshot()
            XCTAssertLessThanOrEqual(snapshot.entryCount, 2)
            XCTAssertLessThanOrEqual(snapshot.retainedUTF8Bytes, maximumBytes)
        }

        func testLeadingSpaceRelativeGlobKeepsGitMatchedSnapshotFiles() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: [
                    " /file1.swift": "let leadingFirst = 1\n",
                    " /file2.swift": "let leadingSecond = 1\n",
                    " /file.txt": "let excludedText = 1\n",
                    "ordinary.swift": "let ordinary = 1\n"
                ]
            )
            try fixture.write("let leadingFirst = 2\n", to: " /file1.swift", at: repo)
            try fixture.write("let leadingSecond = 2\n", to: " /file2.swift", at: repo)
            try fixture.write("let excludedText = 2\n", to: " /file.txt", at: repo)
            try fixture.write("let ordinary = 2\n", to: "ordinary.swift", at: repo)
            let engine = GitDiffEngine(vcsService: VCSService(), gitService: GitService())

            let result = try await engine.buildSnapshotInputs(
                compare: .uncommitted(base: "HEAD"),
                pathspecs: [" /file*.swift"],
                repoURL: repo,
                contextLines: 3,
                detectRenames: false,
                generateDiffText: true
            )

            let expectedPaths = Set([Data(" /file1.swift".utf8), Data(" /file2.swift".utf8)])
            XCTAssertEqual(Set(result.changedFiles.map { Data($0.path.utf8) }), expectedPaths)
            XCTAssertEqual(result.scope, .selected)
            XCTAssertEqual(result.requestedPaths?.map { Data($0.utf8) }, [Data(" /file*.swift".utf8)])
            XCTAssertEqual(result.summary.files, 2)
            let diff = try XCTUnwrap(result.diffText)
            XCTAssertTrue(diff.contains("+let leadingFirst = 2"))
            XCTAssertTrue(diff.contains("+let leadingSecond = 2"))
            XCTAssertFalse(diff.contains("+let excludedText = 2"))
            XCTAssertFalse(diff.contains("+let ordinary = 2"))
            XCTAssertEqual(try Set(XCTUnwrap(result.perFile).keys.map { Data($0.utf8) }), expectedPaths)
        }

        func testAbsoluteWildcardIsLiteralAndRelativeAndNoPathControlsRemain() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: [
                    "file*.swift": "let literal = 1\n",
                    "file1.swift": "let wildcardPeer = 1\n",
                    "ordinary.swift": "let ordinary = 1\n"
                ]
            )
            try fixture.write("let literal = 2\n", to: "file*.swift", at: repo)
            try fixture.write("let wildcardPeer = 2\n", to: "file1.swift", at: repo)
            try fixture.write("let ordinary = 2\n", to: "ordinary.swift", at: repo)
            let engine = GitDiffEngine(vcsService: VCSService(), gitService: GitService())
            let requests: [(pathspecs: [String]?, expected: [String], scope: GitDiffScope)] = [
                ([repo.appendingPathComponent("file*.swift").path], ["file*.swift"], .selected),
                (["ordinary.swift"], ["ordinary.swift"], .selected),
                (["file*.swift"], ["file*.swift", "file1.swift"], .selected),
                (nil, ["file*.swift", "file1.swift", "ordinary.swift"], .all),
                ([], ["file*.swift", "file1.swift", "ordinary.swift"], .all)
            ]

            for request in requests {
                let result = try await engine.buildSnapshotInputs(
                    compare: .uncommitted(base: "HEAD"),
                    pathspecs: request.pathspecs,
                    repoURL: repo,
                    contextLines: 3,
                    detectRenames: false,
                    generateDiffText: true
                )
                let expectedPaths = Set(request.expected.map { Data($0.utf8) })
                XCTAssertEqual(Set(result.changedFiles.map { Data($0.path.utf8) }), expectedPaths)
                XCTAssertEqual(result.summary.files, request.expected.count)
                XCTAssertEqual(result.scope, request.scope)
                let diff = try XCTUnwrap(result.diffText)
                XCTAssertFalse(diff.isEmpty)
                XCTAssertEqual(diff.contains("+let literal = 2"), request.expected.contains("file*.swift"))
                XCTAssertEqual(diff.contains("+let wildcardPeer = 2"), request.expected.contains("file1.swift"))
                XCTAssertEqual(diff.contains("+let ordinary = 2"), request.expected.contains("ordinary.swift"))
                XCTAssertEqual(try Set(XCTUnwrap(result.perFile).keys.map { Data($0.utf8) }), expectedPaths)
                if request.scope == .all {
                    XCTAssertNil(result.requestedPaths)
                }
            }
        }

        func testAbsoluteDotComponentsKeepGitMatchedSnapshotFiles() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["file*.swift": "let literal = 1\n", "file1.swift": "let peer = 1\n", "sub/keep.txt": "keep\n"]
            )
            try fixture.write("let literal = 2\n", to: "file*.swift", at: repo)
            try fixture.write("let peer = 2\n", to: "file1.swift", at: repo)
            let engine = GitDiffEngine(vcsService: VCSService(), gitService: GitService())
            // Construct raw strings: URL path projection can remove the dot components.
            let requests = [
                repo.path + "/./file*.swift",
                repo.path + "/sub/../file*.swift",
                repo.deletingLastPathComponent().path + "/./" + repo.lastPathComponent + "/file*.swift"
            ]
            for spelling in requests {
                let result = try await engine.buildSnapshotInputs(
                    compare: .uncommitted(base: "HEAD"),
                    pathspecs: [spelling],
                    repoURL: repo,
                    contextLines: 3,
                    detectRenames: false,
                    generateDiffText: true
                )
                XCTAssertEqual(result.changedFiles.map(\.path), ["file*.swift"], spelling)
                XCTAssertEqual(result.summary.files, 1, spelling)
                let diff = try XCTUnwrap(result.diffText)
                XCTAssertTrue(diff.contains("+let literal = 2"), spelling)
                XCTAssertFalse(diff.contains("+let peer = 2"), spelling)
                XCTAssertEqual(try Set(XCTUnwrap(result.perFile).keys), ["file*.swift"], spelling)
            }
        }

        func testRejectedPathspecsKeepSnapshotEmpty() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try makeModifiedRepository(using: fixture)
            let engine = GitDiffEngine(vcsService: VCSService(), gitService: GitService())
            for request in ["", "/outside-the-repository/file.swift", "bad\0path"] {
                let result = try await engine.buildSnapshotInputs(
                    compare: .uncommitted(base: "HEAD"),
                    pathspecs: [request],
                    repoURL: repo,
                    contextLines: 3,
                    detectRenames: false,
                    generateDiffText: true
                )
                XCTAssertTrue(result.changedFiles.isEmpty)
                XCTAssertEqual(result.summary.files, 0)
                XCTAssertNil(result.diffText)
            }
        }

        func testMergeCommitInspectionAcceptsCombinedStatusRecords() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(named: "repo", files: ["file.txt": "base\n"])
            try fixture.runGit(["checkout", "-b", "side"], at: repo)
            try fixture.write("side\n", to: "file.txt", at: repo)
            try fixture.stage("file.txt", at: repo)
            try fixture.commit("Side", at: repo)
            try fixture.runGit(["checkout", "main"], at: repo)
            try fixture.write("main\n", to: "file.txt", at: repo)
            try fixture.stage("file.txt", at: repo)
            try fixture.commit("Main", at: repo)
            XCTAssertThrowsError(try fixture.runGit(["merge", "--no-ff", "--no-commit", "side"], at: repo))
            try fixture.write("resolved\n", to: "file.txt", at: repo)
            try fixture.stage("file.txt", at: repo)
            try fixture.commit("Merge resolution", at: repo)
            XCTAssertEqual(try fixture.runGit(["diff", "--name-status", "-z", "HEAD^!"], at: repo), "MM\0file.txt\0")

            let records = try await GitService().getChangedFilesStats(
                compare: .revspec("HEAD^!"),
                includeUntrackedWhenApplicable: false,
                detectRenames: true,
                paths: nil,
                at: repo
            )
            let record = try XCTUnwrap(records.first)
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(record.path, "file.txt")
            XCTAssertEqual(record.status, "M")
            XCTAssertEqual(record.additions, 1)
            XCTAssertEqual(record.deletions, 1)
        }

        func testGitChangedFileStatsPreserveMachineRecordNamesAndRenames() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let names = [" leading.txt ", "line\nbreak.txt", "tab\tname.txt", "literal => arrow.txt", "dir/{old => new}/file.txt", "caf\u{e9}.txt"]
            let old = "old\t => {name}\n.txt"
            let renamed = " renamed\t => {name}\n.txt "
            let repo = try fixture.makeRepository(
                named: "repo",
                files: Dictionary(uniqueKeysWithValues: (names + [old]).map { ($0, "before\n") })
            )
            for name in names {
                try fixture.write("after\n", to: name, at: repo)
            }
            _ = try fixture.runGit(["mv", "--", old, renamed], at: repo)
            let untracked = " untracked\nfile.txt "
            try fixture.write("new\n", to: untracked, at: repo)
            let service = GitService()
            let expected = Set((names + [renamed, untracked]).map { Data($0.utf8) })
            let relative = try await service.getChangedFilesStats(relativeTo: .head, at: repo)
            let scoped = try await service.getChangedFilesStats(
                compare: .uncommitted(base: "HEAD"),
                includeUntrackedWhenApplicable: true,
                detectRenames: true,
                paths: nil,
                at: repo
            )
            for records in [relative, scoped] {
                XCTAssertEqual(Set(records.map { Data($0.path.utf8) }), expected)
                XCTAssertEqual(records.count, expected.count)
                for record in records where names.contains(record.path) {
                    XCTAssertEqual(record.status, "M")
                    XCTAssertEqual(record.additions, 1)
                    XCTAssertEqual(record.deletions, 1)
                }
                XCTAssertEqual(records.first { Data($0.path.utf8) == Data(renamed.utf8) }?.status, "R")
                XCTAssertEqual(records.first { Data($0.path.utf8) == Data(untracked.utf8) }?.status, "??")
            }
        }

        func testDiffChunkJoinKeepsLegacyTextDecodingSeparateFromMachineBytes() {
            var text = Data()
            for chunk in [Data("first".utf8), Data([0xFF]), Data("last\n".utf8)] {
                GitOutputParsers.appendDiffChunk(chunk, to: &text, legacyTextOutput: true)
            }
            XCTAssertEqual(text, Data("first\nlast\n".utf8))
            XCTAssertTrue(GitOutputParsers.diffTextChunkBytes(Data([0xFF])).isEmpty)

            var machine = Data()
            for chunk in [Data([97, 0]), Data([0xFF]), Data([98, 0])] {
                GitOutputParsers.appendDiffChunk(chunk, to: &machine, legacyTextOutput: false)
            }
            XCTAssertEqual(machine, Data([97, 0, 0xFF, 98, 0]))
        }

        private func makeModifiedRepository(using fixture: ReviewGitRepositoryFixture) throws -> URL {
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Feature.swift": "let value = 1\n"]
            )
            try fixture.write("let value = 2\nlet added = true\n", to: "Feature.swift", at: repo)
            return repo
        }

        private func makeKey(_ id: String) -> GitDiffEngine.CacheKey {
            GitDiffEngine.CacheKey(
                repoPath: "/repo/\(id)",
                targetKey: "target-\(id)",
                scope: .all,
                selectedPathsKey: "selected-\(id)",
                statusHash: "status-\(id)",
                backendKind: .git
            )
        }

        private func makeResult(
            _ text: String,
            perFile: [String: String]? = nil
        ) -> GitDiffEngine.DiffTextResult {
            GitDiffEngine.DiffTextResult(
                fingerprint: GitDiffFingerprint(
                    headSHA: "head",
                    baseRef: "HEAD",
                    statusHash: "status",
                    generatedAt: Date(timeIntervalSince1970: 0)
                ),
                text: text,
                perFile: perFile
            )
        }
    }
#endif
