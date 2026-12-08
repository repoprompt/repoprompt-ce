import Foundation
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class FileTreeSelectionSnapshotHotPathTests: XCTestCase {
    private func createFixtureFile(at url: URL, contents: String = "let x = 1\n") throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func populateMultiRootFixture(in base: URL) throws -> (rootA: URL, rootB: URL, worktreeC: URL) {
        let rootA = base.appendingPathComponent("RootA", isDirectory: true)
        let rootB = base.appendingPathComponent("RootB", isDirectory: true)
        let worktreeC = base.appendingPathComponent("WorktreeC", isDirectory: true)

        try createFixtureFile(at: rootA.appendingPathComponent("Sources/Alpha/Keep.swift"))
        try createFixtureFile(at: rootA.appendingPathComponent("Sources/Beta/Other.swift"))
        for index in 0 ..< 12 {
            try createFixtureFile(at: rootB.appendingPathComponent("Modules/Mod\(index)/Sub\(index)/File\(index).swift"))
        }
        for index in 0 ..< 8 {
            try createFixtureFile(at: worktreeC.appendingPathComponent("Worktree/Dir\(index)/Item\(index).swift"))
        }
        return (rootA, rootB, worktreeC)
    }

    func testEmptySelectionWithSelectedRootFilterSkipsWalkingAllRootsAndPreservesCandidateRootCount() async throws {
        let base = try makeTestDirectory()
        let (rootA, rootB, worktreeC) = try populateMultiRootFixture(in: base)
        let store = WorkspaceFileContextStore()
        let loadedA = try await store.loadRoot(path: rootA.path)
        let loadedB = try await store.loadRoot(path: rootB.path)
        let loadedC = try await store.loadRoot(path: worktreeC.path, kind: .sessionWorktree)
        defer {
            Task { await store.unloadRoots(ids: [loadedA.id, loadedB.id, loadedC.id]) }
        }

        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let presentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: StoredSelection(selectedPaths: []),
            request: WorkspaceFileTreePresentationRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .allLoaded
            ),
            lookupContext: .visibleWorkspace
        )
        let visits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()

        XCTAssertEqual(visits, 0, "Idle recount with empty selection must not walk any loaded root")
        XCTAssertEqual(presentation.content, "")
        XCTAssertEqual(presentation.rootCount, 3, "Candidate rootCount must remain preserved for downstream DTO/MCP callers")
    }

    func testSingleSelectedRootSkipsUnselectedRootsAndSelectedModePrunesSiblingBranches() async throws {
        let base = try makeTestDirectory()
        let (rootA, rootB, worktreeC) = try populateMultiRootFixture(in: base)
        let store = WorkspaceFileContextStore()
        let loadedA = try await store.loadRoot(path: rootA.path)
        let loadedB = try await store.loadRoot(path: rootB.path)
        let loadedC = try await store.loadRoot(path: worktreeC.path, kind: .sessionWorktree)
        defer {
            Task { await store.unloadRoots(ids: [loadedA.id, loadedB.id, loadedC.id]) }
        }

        let selectedFile = rootA.appendingPathComponent("Sources/Alpha/Keep.swift")
        let selection = StoredSelection(selectedPaths: [selectedFile.path])

        // .auto with onlyIncludeRootsWithSelectedFiles: walks RootA (4 folders: RootA, Sources, Alpha, Beta) and skips RootB + WorktreeC.
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let autoPresentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: selection,
            request: WorkspaceFileTreePresentationRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .allLoaded
            ),
            lookupContext: .visibleWorkspace
        )
        let autoVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(autoVisits, 4, "Only RootA's 4 folders should be walked; RootB and WorktreeC must be skipped")
        XCTAssertEqual(autoPresentation.rootCount, 3)
        XCTAssertTrue(autoPresentation.content.contains("Keep.swift"))
        XCTAssertFalse(autoPresentation.content.contains("File0.swift"))

        // .selected additionally prunes non-selected sibling folders (Beta) inside RootA -> only 3 folders (RootA, Sources, Alpha).
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let selectedPresentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: selection,
            request: WorkspaceFileTreePresentationRequest(
                mode: .selected,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .allLoaded
            ),
            lookupContext: .visibleWorkspace
        )
        let selectedVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(selectedVisits, 3, "Selected mode should only walk ancestor folders of selected files")
        XCTAssertEqual(selectedPresentation.rootCount, 3)
        XCTAssertTrue(selectedPresentation.content.contains("Keep.swift"))
        XCTAssertFalse(selectedPresentation.content.contains("Other.swift"))
    }

    func testFullModeWithEmptySelectionStillWalksAllRootsWhenOnlyIncludeRootsFlagIsSet() async throws {
        let base = try makeTestDirectory()
        let (rootA, rootB, _) = try populateMultiRootFixture(in: base)
        let store = WorkspaceFileContextStore()
        let loadedA = try await store.loadRoot(path: rootA.path)
        let loadedB = try await store.loadRoot(path: rootB.path)
        defer {
            Task { await store.unloadRoots(ids: [loadedA.id, loadedB.id]) }
        }

        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let presentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: StoredSelection(selectedPaths: []),
            request: WorkspaceFileTreePresentationRequest(
                mode: .full,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .visibleWorkspace
            ),
            lookupContext: .visibleWorkspace
        )
        let visits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()

        XCTAssertGreaterThan(visits, 4, ".full mode with empty selection must still render all roots")
        XCTAssertTrue(presentation.content.contains("Keep.swift"))
        XCTAssertTrue(presentation.content.contains("File0.swift"))
    }

    func testStartPathAndNoneModeAndPreCancelledTaskAvoidUnnecessaryWalks() async throws {
        let base = try makeTestDirectory()
        let (rootA, rootB, _) = try populateMultiRootFixture(in: base)
        let store = WorkspaceFileContextStore()
        let loadedA = try await store.loadRoot(path: rootA.path)
        let loadedB = try await store.loadRoot(path: rootB.path)
        defer {
            Task { await store.unloadRoots(ids: [loadedA.id, loadedB.id]) }
        }

        // 1. startPath pointing to subfolder without the selected file -> 0 visits, rootCount == 1.
        let selectedInAlpha = StoredSelection(selectedPaths: [rootA.appendingPathComponent("Sources/Alpha/Keep.swift").path])
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let startPathPresentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: selectedInAlpha,
            request: WorkspaceFileTreePresentationRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .visibleWorkspace,
                startPath: rootA.appendingPathComponent("Sources/Beta").path
            ),
            lookupContext: .visibleWorkspace
        )
        let startPathVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(startPathVisits, 0)
        XCTAssertEqual(startPathPresentation.content, "")
        XCTAssertEqual(startPathPresentation.rootCount, 1)

        // 2. mode == .none -> 0 visits, candidate rootCount preserved.
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let sourcesPath = rootA.appendingPathComponent("Sources").path
        let nonePresentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: StoredSelection(selectedPaths: [sourcesPath]),
            request: WorkspaceFileTreePresentationRequest(
                mode: .none,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: false,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .visibleWorkspace
            ),
            lookupContext: .visibleWorkspace
        )
        let noneVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(noneVisits, 0)
        XCTAssertEqual(nonePresentation.content, "")
        XCTAssertEqual(nonePresentation.rootCount, 2)

        // 3. Pre-cancelled task -> 0 visits, empty content.
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertTrue(Task.isCancelled)
            let presentation = await store.makeCurrentSnapshotFileTreePresentation(
                selection: selectedInAlpha,
                request: WorkspaceFileTreePresentationRequest(
                    mode: .full,
                    filePathDisplay: .relative,
                    onlyIncludeRootsWithSelectedFiles: false,
                    includeLegend: false,
                    showCodeMapMarkers: false,
                    rootScope: .visibleWorkspace
                ),
                lookupContext: .visibleWorkspace
            )
            let expansion = await store.expandFolderInputToFiles(sourcesPath)
            XCTAssertTrue(expansion.handled)
            XCTAssertEqual(
                expansion.files.map(\.standardizedRelativePath),
                ["Sources/Alpha/Keep.swift", "Sources/Beta/Other.swift"]
            )
            return presentation
        }
        let cancelledPresentation = await cancelledTask.value
        let cancelledVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(cancelledVisits, 0, "Cancelled task must bail before walking folder snapshots")
        XCTAssertEqual(cancelledPresentation.content, "")
        XCTAssertEqual(cancelledPresentation.rootCount, 0)
    }

    func testManagedOnlyMaterializedFileVisibilityParityAcrossAutoAndSelectedModes() async throws {
        let base = try makeTestDirectory()
        let rootA = base.appendingPathComponent("RootManaged", isDirectory: true)
        try createFixtureFile(at: rootA.appendingPathComponent(".gitignore"), contents: "ignored/\n")
        try createFixtureFile(at: rootA.appendingPathComponent("Visible/App.swift"))
        let ignoredFile = rootA.appendingPathComponent("ignored/deep/Secret.swift")
        try createFixtureFile(at: ignoredFile)

        let store = WorkspaceFileContextStore()
        let loadedA = try await store.loadRoot(path: rootA.path)
        defer {
            Task { await store.unloadRoot(id: loadedA.id) }
        }
        await store.indexFile(relativePath: "ignored/deep/Secret.swift", root: loadedA, managedOnly: true)
        let selection = StoredSelection(selectedPaths: [ignoredFile.path])

        // In .auto mode, managedOnly files are excluded -> root must not be walked or emitted.
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let autoPresentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: selection,
            request: WorkspaceFileTreePresentationRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .visibleWorkspace
            ),
            lookupContext: .visibleWorkspace
        )
        let autoVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(autoVisits, 0)
        XCTAssertEqual(autoPresentation.content, "")

        // In .selected mode, explicitly selected managedOnly files ARE included -> walked and emitted.
        await store.resetFileTreeFolderSnapshotVisitCountForTesting()
        let selectedPresentation = await store.makeCurrentSnapshotFileTreePresentation(
            selection: selection,
            request: WorkspaceFileTreePresentationRequest(
                mode: .selected,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: true,
                includeLegend: false,
                showCodeMapMarkers: false,
                rootScope: .visibleWorkspace
            ),
            lookupContext: .visibleWorkspace
        )
        let selectedVisits = await store.fileTreeFolderSnapshotVisitCountValueForTesting()
        XCTAssertEqual(selectedVisits, 3, "Only root -> ignored -> deep should be walked for the selected managedOnly file")
        XCTAssertTrue(selectedPresentation.content.contains("Secret.swift"))
        XCTAssertFalse(selectedPresentation.content.contains("App.swift"))
    }
}
