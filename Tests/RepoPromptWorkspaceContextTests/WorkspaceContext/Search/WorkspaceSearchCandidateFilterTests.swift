import Foundation
import os
@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceSearchCandidateFilterTests: XCTestCase {
    func testRegexNeedlesAreOnlyTextEveryMatchMustContain() {
        let cases: [(String, [String])] = [
            (#"func\s+resolve\("#, ["func", "resolve("]),
            ("^import Foundation$", ["import", "Foundation"]),
            ("colou?r", ["colo"]),
            ("abcd*", ["abc"]),
            ("abc+d", ["abc"]),
            ("prefix(one|two)suffix", ["prefix", "suffix"]),
            ("prefix(inner)?suffix", ["prefix", "suffix"]),
            ("name[A-Z]rest", ["name", "rest"]),
            ("alpha|beta", []),
            ("(?i)alpha", []),
            ("(?:alpha)?beta", []),
            ("alpha{0,2}", []),
            (#"\Qalpha\E"#, []),
            (#"\x61lpha"#, []),
            ("(alpha", []),
            ("name[A-Z", [])
        ]
        for (pattern, expected) in cases {
            XCTAssertEqual(WorkspaceSearchCandidateFilter.requiredNeedles(regex: pattern), expected, pattern)
        }
        XCTAssertEqual(WorkspaceSearchCandidateFilter.requiredNeedles(literal: "let  value = x"), ["let", "value"])
    }

    func testSearchReadsOnlyKeptFilesAndSurfacesEngineFailure() async throws {
        let root = try makeTestDirectory()
        for index in 0 ..< 40 {
            try "shared needle \(index)\n".write(
                to: root.appendingPathComponent(String(format: "f%02d.txt", index)), atomically: true, encoding: .utf8
            )
        }
        let seen = OSAllocatedUnfairLock<[[String]]>(initialState: [])
        let kept = try await search(root, "shared needle", filter: WorkspaceSearchCandidateFilter { paths, needles in
            seen.withLock { $0.append(needles) }
            return paths.indices.filter { paths[$0].hasSuffix("f03.txt") || paths[$0].hasSuffix("f07.txt") }
        })
        XCTAssertEqual(kept.map { URL(fileURLWithPath: $0.filePath).lastPathComponent }, ["f03.txt", "f07.txt"])
        XCTAssertEqual(seen.withLock { $0 }, [["shared", "needle"]])

        let unconfigured = try await search(root, "shared needle", filter: WorkspaceSearchCandidateFilter { _, _ in nil })
        XCTAssertEqual(unconfigured.count, 40)

        let failure = StoreBackedWorkspaceSearchError.searchEngineUnavailable(reason: "stopped")
        do {
            _ = try await search(root, "shared needle", filter: WorkspaceSearchCandidateFilter { _, _ in throw failure })
            XCTFail("An engine failure must not look like an empty result")
        } catch {
            XCTAssertEqual(error as? StoreBackedWorkspaceSearchError, failure)
        }
    }

    private func search(
        _ root: URL,
        _ pattern: String,
        filter: WorkspaceSearchCandidateFilter
    ) async throws -> [SearchMatch] {
        let store = WorkspaceFileContextStore()
        let record = try await store.loadRoot(path: root.path)
        let files = await store.files(inRoot: record.id)
        return try await FileSearchActor(candidateFilter: filter).search(
            pattern: pattern, isRegex: false, options: SearchOptions(), in: files, rootsByID: [record.id: record], store: store
        )
    }
}
