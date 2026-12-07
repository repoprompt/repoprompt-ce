import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceAccountingAndStoreSubsystemTests: XCTestCase {
    func testPromptContextAccountingResolvedContentDeduplicatesAndCalculatesMetrics() async throws {
        let rootURL = URL(fileURLWithPath: "/tmp/rpce-accounting-root")
        let fileAURL = rootURL.appendingPathComponent("Sources/A.swift")
        let fileBURL = rootURL.appendingPathComponent("Sources/B.swift")
        let fileAID = UUID()
        let fileBID = UUID()
        let rootID = UUID()

        let contentsByPath: [String: String] = [
            fileAURL.path: "line1\nline2\nline3\nline4\n",
            fileBURL.path: "let value = 42\n"
        ]
        let service = PromptContextAccountingService(
            resolvedContentReader: { location, _ in
                contentsByPath[location.resolvedFileURL.path]
            }
        )

        let entryA = PromptContextResolvedContentMetricsEntry(
            fileID: fileAID,
            rootID: rootID,
            location: ResolvedFileContentLocation(
                resolvedRootURL: rootURL,
                resolvedFileURL: fileAURL,
                relativePath: "Sources/A.swift"
            ),
            renderedDisplayPath: "Sources/A.swift",
            lineRanges: [LineRange(start: 2, end: 3)]
        )
        let duplicateA = PromptContextResolvedContentMetricsEntry(
            fileID: UUID(),
            rootID: rootID,
            location: ResolvedFileContentLocation(
                resolvedRootURL: rootURL,
                resolvedFileURL: fileAURL,
                relativePath: "Sources/A.swift"
            ),
            renderedDisplayPath: "Sources/A.swift",
            lineRanges: nil
        )
        let entryB = PromptContextResolvedContentMetricsEntry(
            fileID: fileBID,
            rootID: rootID,
            location: ResolvedFileContentLocation(
                resolvedRootURL: rootURL,
                resolvedFileURL: fileBURL,
                relativePath: "Sources/B.swift"
            ),
            renderedDisplayPath: "Sources/B.swift",
            lineRanges: nil
        )

        let snapshot = try await service.calculateEntryMetricsSnapshot(
            resolvedContentEntries: [entryA, duplicateA, entryB]
        )
        XCTAssertEqual(snapshot.metricsByStandardizedFullPath.count, 2)
        let metricA = try XCTUnwrap(snapshot.metric(forFileID: fileAID))
        let metricB = try XCTUnwrap(snapshot.metric(forFileID: fileBID))
        XCTAssertNil(snapshot.metric(forFileID: duplicateA.fileID))
        XCTAssertEqual(metricA.renderMode, .slice)
        XCTAssertEqual(metricA.includedLineCount, 2)
        XCTAssertEqual(metricB.renderMode, .full)
        XCTAssertGreaterThan(snapshot.totalSelectedDisplayTokens, 0)
    }

    func testPromptContextAccountingResolvedContentThrowsOnUnavailableContent() async {
        let rootURL = URL(fileURLWithPath: "/tmp/rpce-accounting-missing")
        let fileURL = rootURL.appendingPathComponent("Missing.swift")
        let location = ResolvedFileContentLocation(
            resolvedRootURL: rootURL,
            resolvedFileURL: fileURL,
            relativePath: "Missing.swift"
        )
        let service = PromptContextAccountingService(resolvedContentReader: { _, _ in nil })
        let entry = PromptContextResolvedContentMetricsEntry(
            fileID: UUID(),
            rootID: UUID(),
            location: location,
            renderedDisplayPath: "Missing.swift",
            lineRanges: nil
        )

        do {
            _ = try await service.calculateEntryMetricsSnapshot(resolvedContentEntries: [entry])
            XCTFail("Expected contentUnavailable error")
        } catch let error as PromptContextResolvedContentAccountingError {
            XCTAssertEqual(error, .contentUnavailable(location))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSliceRebaseSourceCacheLRUEvictionScopedRemovalAndTimestampCheck() {
        var cache = WorkspaceSliceRebaseSourceCache(
            maxEntryCount: 2,
            maxTotalBytes: 20,
            maxEntryBytes: 12
        )
        let rootID = UUID()
        let otherRootID = UUID()
        let lifetimeA = UUID()
        let lifetimeB = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let file1 = WorkspaceFileRecord(
            id: UUID(),
            rootID: rootID,
            name: "One.swift",
            relativePath: "One.swift",
            fullPath: "/tmp/root/One.swift",
            parentFolderID: nil,
            modificationDate: now
        )
        let file2 = WorkspaceFileRecord(
            id: UUID(),
            rootID: rootID,
            name: "Two.swift",
            relativePath: "Two.swift",
            fullPath: "/tmp/root/Two.swift",
            parentFolderID: nil,
            modificationDate: now
        )
        let file3 = WorkspaceFileRecord(
            id: UUID(),
            rootID: otherRootID,
            name: "Three.swift",
            relativePath: "Three.swift",
            fullPath: "/tmp/other/Three.swift",
            parentFolderID: nil,
            modificationDate: now
        )

        // Oversized single entry is ignored.
        cache.retain(content: String(repeating: "x", count: 13), modificationDate: now, file: file1, rootLifetimeID: lifetimeA)
        XCTAssertEqual(cache.count, 0)

        cache.retain(content: "1234567890", modificationDate: now, file: file1, rootLifetimeID: lifetimeA)
        cache.retain(content: "abcdefghij", modificationDate: now, file: file2, rootLifetimeID: lifetimeA)
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.totalEstimatedBytes, 20)

        // Adding a 3rd entry evicts the oldest (file1) to stay within entry/byte limits.
        cache.retain(content: "zzzz", modificationDate: now, file: file3, rootLifetimeID: lifetimeB)
        XCTAssertEqual(cache.count, 2)
        XCTAssertNil(cache.take(rootID: rootID, rootLifetimeID: lifetimeA, file: file1))

        // Timestamp mismatch rejects and consumes the stale entry.
        let newerFile2 = WorkspaceFileRecord(
            id: file2.id,
            rootID: rootID,
            name: file2.name,
            relativePath: file2.relativePath,
            fullPath: file2.fullPath,
            parentFolderID: nil,
            modificationDate: now.addingTimeInterval(5)
        )
        XCTAssertNil(cache.take(rootID: rootID, rootLifetimeID: lifetimeA, file: newerFile2))
        XCTAssertEqual(cache.count, 1)

        // Matching take succeeds once and removes the entry.
        let taken = cache.take(rootID: otherRootID, rootLifetimeID: lifetimeB, file: file3)
        XCTAssertEqual(taken?.text, "zzzz")
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalEstimatedBytes, 0)

        // Scoped removal leaves unrelated roots untouched.
        cache.retain(content: "aaa", modificationDate: now, file: file1, rootLifetimeID: lifetimeA)
        cache.retain(content: "bbb", modificationDate: now, file: file3, rootLifetimeID: lifetimeB)
        cache.remove(rootID: rootID)
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.totalEstimatedBytes, 3)

        cache.clear()
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalEstimatedBytes, 0)
    }

    func testCatalogScopePolicyFiltersRootsAndScopesDeterministically() {
        let primary = WorkspaceRootRecord(name: "Primary", fullPath: "/tmp/primary", kind: .primaryWorkspace)
        let detachedPrimary = WorkspaceRootRecord(name: "Detached", fullPath: "/tmp/detached", kind: .primaryWorkspace)
        let gitData = WorkspaceRootRecord(name: "Git", fullPath: "/tmp/git", kind: .workspaceGitData)
        let worktree = WorkspaceRootRecord(name: "Worktree", fullPath: "/tmp/wt", kind: .sessionWorktree)
        let allRoots = [primary, detachedPrimary, gitData, worktree]
        let detachedIDs: Set<UUID> = [detachedPrimary.id]

        XCTAssertEqual(
            WorkspaceCatalogScopePolicy.rootsMatchingScope(.visibleWorkspace, allRoots: allRoots, isDetachedRetainedRoot: detachedIDs.contains).map(\.id),
            [primary.id]
        )
        XCTAssertEqual(
            WorkspaceCatalogScopePolicy.rootsMatchingScope(.visibleWorkspacePlusGitData, allRoots: allRoots, isDetachedRetainedRoot: detachedIDs.contains).map(\.id),
            [primary.id, gitData.id]
        )
        XCTAssertEqual(
            WorkspaceCatalogScopePolicy.rootsMatchingScope(.allLoadedExcludingGitData, allRoots: allRoots, isDetachedRetainedRoot: detachedIDs.contains).map(\.id),
            [primary.id, detachedPrimary.id, worktree.id]
        )
        XCTAssertEqual(
            WorkspaceCatalogScopePolicy.rootsMatchingScope(
                .sessionBoundWorkspace(canonicalRootPaths: ["/tmp/primary"], physicalRootPaths: ["/tmp/wt"]),
                allRoots: allRoots,
                isDetachedRetainedRoot: detachedIDs.contains
            ).map(\.id),
            [primary.id, worktree.id]
        )

        XCTAssertTrue(WorkspaceCatalogScopePolicy.scopeIncludesAnyRootKind(.visibleWorkspace, [.primaryWorkspace]))
        XCTAssertFalse(WorkspaceCatalogScopePolicy.scopeIncludesAnyRootKind(.visibleWorkspace, [.workspaceGitData]))
        XCTAssertTrue(WorkspaceCatalogScopePolicy.scopeIncludesAnyRootKind(.visibleWorkspacePlusGitData, [.workspaceGitData]))
        XCTAssertFalse(WorkspaceCatalogScopePolicy.scopeIncludesAnyRootKind(.allLoadedExcludingGitData, [.workspaceGitData]))
        XCTAssertEqual(WorkspaceCatalogScopePolicy.normalizeUserInputPath("  /tmp/a/../b  "), "/tmp/b")
    }

    #if DEBUG
        func testWorkspaceSelectionDebugSignatureAndSelectedPathsState() {
            let selectionA = StoredSelection(
                selectedPaths: ["/tmp/a.swift"],
                manualCodemapPaths: ["/tmp/b.swift"],
                slices: ["/tmp/c.swift": [LineRange(start: 1, end: 10)]],
                codemapAutoEnabled: true
            )
            let selectionB = StoredSelection(
                selectedPaths: ["/tmp/a.swift"],
                manualCodemapPaths: ["/tmp/b.swift"],
                slices: ["/tmp/c.swift": [LineRange(start: 1, end: 10)]],
                codemapAutoEnabled: true
            )
            XCTAssertEqual(
                WorkspaceSelectionDebugSignature.signature(for: selectionA),
                WorkspaceSelectionDebugSignature.signature(for: selectionB)
            )
            let fields = WorkspaceSelectionDebugSignature.unprefixedFields(for: selectionA)
            XCTAssertEqual(fields["selectedPaths"], "1")
            XCTAssertEqual(fields["manualCodemapPaths"], "1")
            XCTAssertEqual(fields["sliceFiles"], "1")
            XCTAssertEqual(fields["sliceRanges"], "1")
            XCTAssertEqual(fields["codemapAutoEnabled"], "true")

            let state = PromptTokenRecountSelectedPathsState(selectedPathCount: 2)
            state.beginPath(index: 0, path: "/tmp/a/b/c/d/file.swift")
            state.finishRead()
            state.finish()
            let snapshot = state.snapshot()
            XCTAssertEqual(snapshot["finished"], "true")
            XCTAssertEqual(snapshot["index"], "1")
            XCTAssertEqual(snapshot["filesRead"], "1")
            XCTAssertEqual(snapshot["pathLabel"], "b/c/d/file.swift")
        }
    #endif
}
