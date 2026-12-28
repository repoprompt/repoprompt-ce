import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceContentSearchTests: XCTestCase {
    func testPlainLiteralsMatchFoundationPerLineWithMixedSeparatorsAndUnicode() async throws {
        let lines = [
            "first needle needle", "", "🚀 NeedLE", "cafe\u{301} café", "Kelvin", "ſ S İ i",
            "needle\u{2028}needle", "needle", "last needle"
        ]
        let separators = ["\r\n", "\n", "\r"]
        let text = lines.enumerated().map { i, line in
            line + separators[i % separators.count]
        }.joined()
        let (store, root, files) = try await fixture([text])
        let actor = FileSearchActor()
        for needle in ["needle", "café", "K", "s", "i", "needle\r\n", "needle\n", "missing", "\u{2028}n"] {
            for insensitive in [false, true] {
                let expected = lines.indices.filter { i in
                    (lines[i] as NSString).range(of: needle, options: insensitive ? [.caseInsensitive] : []).location != NSNotFound
                }
                var options = SearchOptions(
                    mode: .content, caseInsensitive: insensitive, contextLines: 1,
                    maxResults: 2, fuzzySpaceMatching: false, allowLiteralUnescapeFallback: false
                )
                let result = try await actor.searchUnified(
                    pattern: needle, options: options, in: files, rootsByID: [root.id: root], store: store
                )
                let matches = result.matches ?? []
                XCTAssertEqual(matches.map(\.lineNumber), Array(expected.prefix(2)), needle)
                for match in matches {
                    let i = match.lineNumber
                    XCTAssertEqual(match.lineText, lines[i])
                    XCTAssertEqual(match.contextBefore, i > 0 ? [lines[i - 1]] : nil)
                    XCTAssertEqual(match.contextAfter, i + 1 < lines.count ? [lines[i + 1]] : nil)
                }
                options.countOnly = true
                let counts = try await actor.searchUnified(
                    pattern: needle, options: options, in: files, rootsByID: [root.id: root], store: store
                )
                XCTAssertEqual(counts.totalCount ?? 0, expected.count, needle)
                XCTAssertEqual(counts.contentFileCount ?? 0, expected.isEmpty ? 0 : 1)
                XCTAssertNil(counts.matches)
            }
        }
    }

    func testPlainLiteralOnALongLineIsReportedOncePerLine() async throws {
        let text = String(repeating: "x", count: 65531) + "🧱needle needle\r\nother\rneedle"
        let (store, root, files) = try await fixture([text])
        let actor = FileSearchActor()
        for countOnly in [false, true] {
            let result = try await actor.searchUnified(
                pattern: "needle", options: SearchOptions(mode: .content, countOnly: countOnly),
                in: files, rootsByID: [root.id: root], store: store
            )
            if countOnly {
                XCTAssertEqual(result.totalCount, 2)
            } else {
                XCTAssertEqual(result.matches?.map(\.lineNumber), [0, 2])
            }
        }
    }

    func testLiteralPrefilterPreservesCasePunctuationAndUnicodeLineBoundaries() async throws {
        let lines = [
            "abc", "Kelvin", "KELVIN", "kelvin", "@BCD", "`bcd", "prefix `BCD then @BCD",
            "क\u{301}", "क\u{fe0f}", "क", String(repeating: "z", count: 65535) + "KELVIN"
        ]
        let text = lines.joined(separator: "\n")
        let subject = text as NSString
        let (store, root, files) = try await fixture([text])
        let actor = FileSearchActor()
        for needle in ["kelvin", "@BCD", "क"] {
            for insensitive in [false, true] {
                var start = 0
                let expected = lines.indices.filter { i in
                    let range = NSRange(location: start, length: lines[i].utf16.count)
                    start = NSMaxRange(range) + 1
                    return subject.range(of: needle, options: insensitive ? [.caseInsensitive] : [], range: range).location != NSNotFound
                }
                for countOnly in [false, true] {
                    let result = try await actor.searchUnified(
                        pattern: needle, options: SearchOptions(mode: .content, caseInsensitive: insensitive, countOnly: countOnly),
                        in: files, rootsByID: [root.id: root], store: store
                    )
                    if countOnly {
                        XCTAssertEqual(result.totalCount ?? 0, expected.count, needle)
                    } else {
                        XCTAssertEqual((result.matches ?? []).map(\.lineNumber), expected, needle)
                        XCTAssertEqual((result.matches ?? []).map(\.lineText), expected.map { lines[$0] }, needle)
                    }
                }
            }
        }
    }

    func testFuzzyAndWholeWordLiteralsStayWithinLinesAndRespectTheLimit() async throws {
        let (store, root, files) = try await fixture([
            "α one\r\ntwo\rone\ttwo one two\none    two\r\none two\nstone alone\n"
        ])
        let actor = FileSearchActor()
        for (pattern, wholeWord, expected) in [("one two", false, [2, 3, 4]), ("one", true, [0, 2, 3, 4])] {
            for countOnly in [false, true] {
                let result = try await actor.searchUnified(
                    pattern: pattern,
                    options: SearchOptions(mode: .content, wholeWord: wholeWord, maxResults: 2, countOnly: countOnly),
                    in: files, rootsByID: [root.id: root], store: store
                )
                XCTAssertNil(result.perFileErrors)
                if countOnly {
                    XCTAssertEqual(result.totalCount, expected.count)
                } else {
                    XCTAssertEqual(result.matches?.map(\.lineNumber), Array(expected.prefix(2)))
                }
            }
        }
    }

    func testSameSizeReplacementMovesMatchAfterDiskValidationOrAppliedChange() async throws {
        let (store, root, files) = try await fixture(["hit\nabc\nxyz"])
        let file = try XCTUnwrap(files.first)
        let actor = FileSearchActor()
        func lines(_ policy: FileContentFreshnessPolicy) async throws -> [Int] {
            let result = try await actor.searchUnified(
                pattern: "hit", options: SearchOptions(mode: .content, contentFreshnessPolicy: policy),
                in: files, rootsByID: [root.id: root], store: store
            )
            return result.matches?.map(\.lineNumber) ?? []
        }
        let first = try await lines(.cachedMetadata)
        XCTAssertEqual(first, [0])
        try "abcxyz\nhit\n".write(toFile: file.fullPath, atomically: true, encoding: .utf8)
        let replaced = try await lines(.validateDiskMetadata)
        XCTAssertEqual(replaced, [1])
        try "abc\nxyz\nhit".write(toFile: file.fullPath, atomically: true, encoding: .utf8)
        await store.replayObservedFileSystemDeltas(rootID: root.id, deltas: [.fileModified(file.relativePath, Date())])
        let reapplied = try await lines(.cachedMetadata)
        XCTAssertEqual(reapplied, [2])
    }

    #if DEBUG
        func testUncontendedWatchedMissAndHitSkipTheSeparateMetadataProbe() async throws {
            let (store, root, files) = try await fixture(["unchanged"])
            let file = try XCTUnwrap(files.first)
            let rootService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(rootService)
            let probes = await service.contentFingerprintRequestCountForTesting
            let first = try await store.searchContentSnapshot(for: file, freshnessPolicy: .cachedMetadata)
            let next = try await store.searchContentSnapshot(for: file, freshnessPolicy: .cachedMetadata)
            XCTAssertEqual(first.content, "unchanged")
            XCTAssertNotNil(first.contentRevision)
            XCTAssertEqual(next.contentRevision, first.contentRevision)
            let after = await service.contentFingerprintRequestCountForTesting
            XCTAssertEqual(after, probes)
        }

        func testWatchedReplacementDuringReadRevalidatesOnceBeforeReusingTheResult() async throws {
            let (store, root, files) = try await fixture(["old\n"])
            let file = try XCTUnwrap(files.first)
            let rootService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(rootService)
            let probes = await service.contentFingerprintRequestCountForTesting
            await service.setContentReadChunkHandlerForTesting { _ in
                // The old handle is already open. The validated read must
                // reject it, then retry against the replacement at this path.
                await service.setContentReadChunkHandlerForTesting(nil)
                do {
                    try "new\n".write(toFile: file.fullPath, atomically: true, encoding: .utf8)
                } catch {
                    XCTFail("Could not replace the open file: \(error)")
                }
            }
            addTeardownBlock { await service.setContentReadChunkHandlerForTesting(nil) }
            let first = try await store.searchContentSnapshot(for: file, freshnessPolicy: .cachedMetadata)
            let next = try await store.searchContentSnapshot(for: file, freshnessPolicy: .cachedMetadata)
            XCTAssertEqual(first.content, "new\n")
            XCTAssertNotNil(first.contentRevision)
            XCTAssertEqual(next.contentRevision, first.contentRevision)
            let cachedProbes = await service.contentFingerprintRequestCountForTesting
            XCTAssertEqual(cachedProbes, probes + 1)

            try "now\n".write(toFile: file.fullPath, atomically: true, encoding: .utf8)
            let validated = try await store.searchContentSnapshot(for: file, freshnessPolicy: .validateDiskMetadata)
            let validatedProbes = await service.contentFingerprintRequestCountForTesting
            XCTAssertEqual(validatedProbes, cachedProbes + 1)
            XCTAssertEqual(validated.content, "now\n")
            XCTAssertNotEqual(validated.contentRevision, first.contentRevision)
        }

        func testWatchedReadRevalidatesWhenACompetingLoadPublishedAnOlderVersion() async throws {
            let (store, root, files) = try await fixture(["old"])
            let file = try XCTUnwrap(files.first)
            let rootService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(rootService)
            let key = WorkspaceSearchContentCacheKey(
                rootID: root.id, fileID: file.id, standardizedRelativePath: file.standardizedRelativePath
            )
            let cache = await store.searchDecodedContentCache
            let previous = try await service.loadValidatedContent(ofRelativePath: file.relativePath, expectedFingerprint: nil)
            let probes = await service.contentFingerprintRequestCountForTesting
            try "new".write(toFile: file.fullPath, atomically: true, encoding: .utf8)
            let epoch = await store.searchContentInvalidationEpochsByFileID[file.id] ?? 0
            await service.setContentReadCacheCommitHandlerForTesting {
                await service.setContentReadCacheCommitHandlerForTesting(nil)
                // A strict read of the old file finishes after the watched read
                // validated the new bytes, but before it can publish them.
                do {
                    let winner = try await cache.snapshot(for: key, fingerprint: previous.fingerprint, invalidationEpoch: epoch) {
                        previous
                    }
                    XCTAssertEqual(winner?.content, "old")
                } catch {
                    XCTFail("Could not publish the competing read: \(error)")
                }
            }
            addTeardownBlock { await service.setContentReadCacheCommitHandlerForTesting(nil) }

            let result = try await store.searchContentSnapshot(for: file, freshnessPolicy: .cachedMetadata)
            XCTAssertTrue(result.isFresh)
            XCTAssertEqual(result.content, "new")
            let next = await store.cachedSearchContentSnapshot(for: file)
            XCTAssertEqual(next.content, "new")
            XCTAssertEqual(next.contentRevision, result.contentRevision)
            let after = await service.contentFingerprintRequestCountForTesting
            XCTAssertEqual(after, probes + 1)
        }

        func testOnlyMatchingFilesRequestALineIndex() async throws {
            let (store, root, files) = try await fixture(["abc\nhit\nhit", "abc\r\nxyz"])
            let actor = FileSearchActor()
            guard case .started = EditFlowPerf.beginDebugCapture(label: "search-index-elision", maxSamples: 256) else {
                return XCTFail("Expected to own the search performance capture")
            }
            defer { EditFlowPerf.resetDebugCaptureForTesting() }
            for (pattern, regex) in [("hit", false), ("h[i]t", true)] {
                let result = try await actor.searchUnified(
                    pattern: pattern, isRegex: regex, options: SearchOptions(mode: .content),
                    in: files, rootsByID: [root.id: root], store: store
                )
                XCTAssertEqual(result.matches?.map(\.lineNumber), [1, 2])
            }
            let capture = EditFlowPerf.debugCaptureSnapshot(finish: true)
            func samples(_ stage: StaticString) -> Int {
                capture.stages.filter { $0.stageName == String(describing: stage) }.reduce(0) { $0 + $1.sampleCount }
            }
            XCTAssertEqual(capture.droppedSampleCount, 0)
            XCTAssertEqual(samples(EditFlowPerf.Stage.Search.fileContentFetch), 4)
            XCTAssertEqual(samples(EditFlowPerf.Stage.Search.lineIndexLookup), 2)
        }
    #endif

    private func fixture(_ contents: [String]) async throws -> (WorkspaceFileContextStore, WorkspaceRootRecord, [WorkspaceFileRecord]) {
        let directory = try makeTestDirectory(name: "WorkspaceContentSearch")
        for (i, text) in contents.enumerated() {
            try text.write(to: directory.appendingPathComponent("file-\(i).txt"), atomically: true, encoding: .utf8)
        }
        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: directory.path)
        let files = await store.files(inRoot: root.id)
        XCTAssertEqual(files.count, contents.count)
        return (store, root, files)
    }
}
