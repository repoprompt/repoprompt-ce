import Foundation
import RepoPromptFoundation
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class StoredSelectionPathPromotionTests: XCTestCase {
    func testUnescapeTaggedPathUnescapesPunctuationAndPreservesOrdinaryBackslashes() {
        XCTAssertEqual(
            StoredSelectionPathPromotion.unescapeTaggedPath(#"  Sources/My\ File\ \(1\)\:v2.swift  "#),
            "Sources/My File (1):v2.swift"
        )
        XCTAssertEqual(
            StoredSelectionPathPromotion.unescapeTaggedPath(#"Sources/foo\nbar.swift"#),
            #"Sources/foo\nbar.swift"#
        )
        XCTAssertEqual(
            StoredSelectionPathPromotion.unescapeTaggedPath(#"a\\b\ c"#),
            #"a\b c"#
        )
    }

    func testPromotingPathsToFullSelectionDeduplicatesAndClearsSlicesAndManualCodemap() {
        let existing = StoredSelection(
            selectedPaths: ["/repo/Sources/A.swift"],
            manualCodemapPaths: ["/repo/Sources/B.swift", "/repo/Sources/KeepCodemap.swift"],
            slices: [
                "/repo/Sources/B.swift": [LineRange(start: 1, end: 10)],
                "/repo/Sources/KeepSlice.swift": [LineRange(start: 5, end: 15)]
            ],
            codemapAutoEnabled: true
        )

        let promoted = StoredSelectionPathPromotion.promotingPathsToFullSelection(
            existing,
            paths: ["/repo/Sources/A.swift", "/repo/Sources/B.swift", "/repo/Sources/B.swift"]
        )

        XCTAssertEqual(promoted.selectedPaths, ["/repo/Sources/A.swift", "/repo/Sources/B.swift"])
        XCTAssertEqual(promoted.manualCodemapPaths, ["/repo/Sources/KeepCodemap.swift"])
        XCTAssertEqual(Array(promoted.slices.keys), ["/repo/Sources/KeepSlice.swift"])
        XCTAssertTrue(promoted.codemapAutoEnabled)

        // Promoting an already-full path is an exact no-op.
        let unchanged = StoredSelectionPathPromotion.promotingPathsToFullSelection(
            promoted,
            paths: ["/repo/Sources/A.swift"]
        )
        XCTAssertEqual(unchanged, promoted)
    }

    func testResolveWorkspacePathsBatchResolvesAndDeduplicatesEscapedPaths() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoredSelectionPathPromotionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Sources", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let spacedFile = root.appendingPathComponent("Sources/My File.swift")
        let plainFile = root.appendingPathComponent("Sources/App.swift")
        try Data("let a = 1\n".utf8).write(to: spacedFile)
        try Data("let b = 2\n".utf8).write(to: plainFile)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)

        let resolved = await StoredSelectionPathPromotion.resolveWorkspacePaths(
            rawPaths: [
                #"Sources/My\ File.swift"#,
                "Sources/My File.swift",
                "Sources/App.swift",
                "Sources/DoesNotExist.swift",
                ""
            ],
            store: store,
            lookupContext: .visibleWorkspace
        )
        XCTAssertEqual(resolved, [StandardizedPath.absolute(spacedFile.path), StandardizedPath.absolute(plainFile.path)])
    }

    func testFirstExactPathResolutionIssueValidatesBatchInInputOrder() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExactPathResolutionBatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Sources", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("let x = 1\n".utf8).write(to: root.appendingPathComponent("Sources/App.swift"))

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)

        let cleanIssue = await store.firstExactPathResolutionIssue(
            for: ["Sources/App.swift"],
            kind: .either
        )
        XCTAssertNil(cleanIssue)

        let emptyIssue = await store.firstExactPathResolutionIssue(
            for: ["Sources/App.swift", "   ", "bad\0path"],
            kind: .either
        )
        XCTAssertEqual(emptyIssue, .emptyInput)

        let nulIssue = await store.firstExactPathResolutionIssue(
            for: ["Sources/App.swift", "bad\0path"],
            kind: .either
        )
        if case .invalidPathCharacters = nulIssue {
            // Expected first invalid-character issue.
        } else {
            XCTFail("Expected invalidPathCharacters issue, got \(String(describing: nulIssue))")
        }
    }
}
