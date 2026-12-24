import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class HeadlessFileSearchEngineTests: XCTestCase {
    func testParentReplacedWithSymlinkCannotRedirectDiscoveredFile() async throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temp.appendingPathComponent("root")
        let outside = temp.appendingPathComponent("outside")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }
        let target = root.appendingPathComponent("file.txt")
        try "needle".write(to: target, atomically: true, encoding: .utf8)
        let candidate = HeadlessFileSearchEngine.CandidateFile(
            path: try MCPDomainHeadlessFileReader.physicalPath(target.resolvingSymlinksInPath()),
            relativePath: "file.txt", fileSize: 6
        )
        let matcher = try HeadlessFileSearchEngine.compileMatcher(pattern: "needle", regexEnabled: false, wholeWord: false)
        func search(countOnly: Bool) async throws -> HeadlessFileSearchEngine.Matches {
            try await HeadlessFileSearchEngine.search(
                candidates: [candidate], matcher: matcher, searchesPaths: false, searchesContent: true,
                maxResults: 10, countOnly: countOnly
            )
        }

        let before = try await search(countOnly: false)
        XCTAssertEqual(before.entries.first?.text, "needle")
        let counts = try await search(countOnly: true)
        XCTAssertEqual(counts.count, 1)
        XCTAssertTrue(counts.entries.isEmpty)
        try manager.moveItem(at: root, to: outside)
        try manager.createSymbolicLink(at: root, withDestinationURL: outside)
        let after = try await search(countOnly: false)
        XCTAssertEqual(after.count, 0)
    }
}
