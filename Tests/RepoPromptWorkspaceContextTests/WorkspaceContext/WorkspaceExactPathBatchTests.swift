import Foundation
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceExactPathBatchTests: XCTestCase {
    func testCancelledPathBatchStopsBeforeReportingValidationErrors() async throws {
        let store = WorkspaceFileContextStore()
        let validation = Task<PathResolutionIssue?, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.firstExactPathResolutionIssue(for: ["   "], kind: .either)
        }
        do {
            let issue = try await validation.value
            XCTFail("Expected cancellation before validation, got \(String(describing: issue))")
        } catch is CancellationError {}
    }

    func testFirstExactPathResolutionIssueValidatesBatchInInputOrder() async throws {
        let store = WorkspaceFileContextStore()
        let emptyBatch = try await store.firstExactPathResolutionIssue(for: [], kind: .either)
        XCTAssertNil(emptyBatch)

        let emptyIssue = try await store.firstExactPathResolutionIssue(
            for: ["App.swift", "   ", "bad\0path"],
            kind: .either
        )
        XCTAssertEqual(emptyIssue, .emptyInput)

        let nulIssue = try await store.firstExactPathResolutionIssue(
            for: ["App.swift", "bad\0path", "  "],
            kind: .either
        )
        guard case let .invalidPathCharacters(input, _) = nulIssue else {
            return XCTFail("Expected the embedded NUL to take precedence over the empty path")
        }
        XCTAssertEqual(input, "bad\0path")
    }

    func testBatchRespectsSessionRootsAndLookupKindForAmbiguousRelativePaths() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExactPathBatch-\(UUID().uuidString)", isDirectory: true)
        let store = WorkspaceFileContextStore()
        addTeardownBlock {
            for root in await store.roots() {
                await store.unloadRoot(id: root.id)
            }
            try FileManager.default.removeItem(at: directory)
        }

        let relative = "Sources/App.swift"
        for name in ["First", "Second"] {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: url.appendingPathComponent("Sources", isDirectory: true),
                withIntermediateDirectories: true
            )
            try Data("let x = 1\n".utf8).write(to: url.appendingPathComponent(relative))
            _ = try await store.loadRoot(path: url.path)
        }
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(roots.count, 2)
        let selected = try XCTUnwrap(roots.first)
        let scope = WorkspaceLookupRootScope.sessionBoundWorkspace(
            canonicalRootPaths: [selected.standardizedFullPath],
            physicalRootPaths: []
        )
        let scoped = try await store.firstExactPathResolutionIssue(for: [relative], kind: .either, rootScope: scope)
        XCTAssertNil(scoped)

        let scalar = await store.exactPathResolutionIssue(for: relative, kind: .file)
        guard case let .ambiguousRootMatch(input, candidates) = scalar else {
            return XCTFail("The same file must be present in both roots")
        }
        XCTAssertEqual(input, relative)
        XCTAssertEqual(Set(candidates.map(\.id)), Set(roots.map(\.id)))
        let ambiguous = try await store.firstExactPathResolutionIssue(for: [relative, "  "], kind: .file)
        XCTAssertEqual(ambiguous, scalar)
        let folders = try await store.firstExactPathResolutionIssue(for: [relative, "  "], kind: .folder)
        XCTAssertEqual(folders, .emptyInput)
    }
}
