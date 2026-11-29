import CoreServices
import Darwin
import Foundation
@testable import RepoPromptFileSystem
import XCTest

/// Incremental scans may remove tracked paths only on definitive evidence. Ambiguous `readdir`
/// and `stat` failures must throw so the target stays dirty for recovery instead of publishing
/// subtree removals.
final class DirectoryScanFailClosedTests: XCTestCase {
    private var root: URL!
    private var lockedPaths: [String] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("DirectoryScanFailClosed-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for path in lockedPaths {
            _ = chmod(path, 0o755)
        }
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - readdir

    func testMidScanReaddirFailureThrowsInsteadOfReturningPartialListing() throws {
        let folder = root.appendingPathComponent("target")
        try writeFiles(["target/a.txt", "target/b.txt", "target/c.txt", "target/d.txt"])

        // Calls 0-2 succeed (including "." / ".."), so the failure lands mid-listing.
        XCTAssertThrowsError(try FileSystemService.$readdirFaultForTesting.withValue({ _, callIndex in
            callIndex == 3 ? EIO : nil
        }) {
            try FileSystemService.listDirectoryWithIgnoreDetection(folder.path)
        }) { error in
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(folder.path, posixCode: EIO))
        }

        let complete = try FileSystemService.listDirectoryWithIgnoreDetection(folder.path)
        XCTAssertEqual(Set(complete.entries.map(\.name)), ["a.txt", "b.txt", "c.txt", "d.txt"])
    }

    func testMidScanReaddirFailureLeavesInventoryAndEmitsNoRemovals() async throws {
        try writeFiles([
            "target/a.txt", "target/b.txt", "target/c.txt", "target/d.txt",
            "other1/e.txt", "other2/f.txt"
        ])
        let service = try await makeLoadedService()
        // A real change elsewhere in the batch must also roll back with the failed folder.
        try writeFiles(["other1/new.txt"])
        let baseline = await service.getTestState()
        XCTAssertTrue(baseline.visitedPaths.contains("target/d.txt"))

        let fault: @Sendable (String, Int) -> Int32? = { path, callIndex in
            path.hasSuffix("/target") && callIndex == 3 ? EIO : nil
        }

        do {
            _ = try await FileSystemService.$readdirFaultForTesting.withValue(fault) {
                try await service.scanOneLevelAndDiff("target")
            }
            XCTFail("A mid-scan readdir failure must not return a partial diff")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(absolutePath("target"), posixCode: EIO))
        }
        await assertInventoryUnchanged(service, baseline)

        // Three existing folders plus a missing folder take the bounded parallel enumeration path;
        // the missing folder's removal must also roll back when a sibling fails mid-scan.
        try writeFiles(["gone/g.txt"])
        let parallelService = try await makeLoadedService()
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try writeFiles(["other1/new.txt"])
        let parallelBaseline = await parallelService.getTestState()
        XCTAssertTrue(parallelBaseline.visitedPaths.contains("gone/g.txt"))

        do {
            _ = try await FileSystemService.$readdirFaultForTesting.withValue(fault) {
                try await parallelService.scanFoldersInParallel(["gone", "other1", "other2", "target"])
            }
            XCTFail("A mid-scan readdir failure must fail the whole batch")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(absolutePath("target"), posixCode: EIO))
        }
        await assertInventoryUnchanged(parallelService, parallelBaseline)
    }

    // MARK: - stat precheck

    func testDirectoryPresenceClassifiesSymlinksAndPosixErrors() throws {
        try writeFiles(["real-dir/a.txt", "real-file.txt"])

        let dirLink = root.appendingPathComponent("link-to-dir")
        let fileLink = root.appendingPathComponent("link-to-file")
        let danglingLink = root.appendingPathComponent("dangling-link")
        let loopA = root.appendingPathComponent("loop-a")
        let loopB = root.appendingPathComponent("loop-b")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: root.appendingPathComponent("real-dir"))
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: root.appendingPathComponent("real-file.txt"))
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "does-not-exist")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loop-b")
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loop-a")

        XCTAssertEqual(try FileSystemService.directoryPresence(atPath: dirLink.path), .directory)
        XCTAssertEqual(try FileSystemService.directoryPresence(atPath: fileLink.path), .absent)
        XCTAssertEqual(try FileSystemService.directoryPresence(atPath: danglingLink.path), .absent)
        // ENOTDIR: ancestor component is a regular file
        XCTAssertEqual(
            try FileSystemService.directoryPresence(atPath: absolutePath("real-file.txt/child")),
            .absent
        )
        // ELOOP: non-ENOENT/ENOTDIR stat error must fail closed even when process bypasses DAC permissions
        XCTAssertThrowsError(try FileSystemService.directoryPresence(atPath: loopA.path)) { error in
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(loopA.path, posixCode: ELOOP))
        }
    }

    func testUnreadableAncestorThrowsInsteadOfRemovingSubtree() async throws {
        try writeFiles(["locked/sub/f.txt", "keep.txt"])
        let service = try await makeLoadedService()
        let baseline = await service.getTestState()
        XCTAssertTrue(baseline.visitedPaths.contains("locked/sub/f.txt"))
        try lockSearchPermission("locked", probing: "locked/sub")

        do {
            _ = try await service.scanOneLevelAndDiff("locked/sub")
            XCTFail("An EACCES precheck must not be treated as a deleted folder")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(absolutePath("locked/sub"), posixCode: EACCES))
        }
        await assertInventoryUnchanged(service, baseline)
    }

    func testWatcherBatchRetainsDirtyRecoveryStateForUnreadableAncestor() async throws {
        try writeFiles(["locked/sub/f.txt", "keep.txt"])
        let service = try await makeLoadedService()
        try lockSearchPermission("locked", probing: "locked/sub")

        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified)
        let deltas = await service.simulateFSEvents([
            (absolutePath: absolutePath("locked/sub"), flags: flags, eventId: 10)
        ])

        XCTAssertEqual(Self.removedPaths(deltas), [])
        let state = await service.getTestState()
        XCTAssertTrue(state.visitedPaths.contains("locked/sub/f.txt"))
        let watcher = await service.watcherStateForTesting()
        XCTAssertTrue(watcher.dirtyRecoveryScanTargets.contains("locked/sub"))
        XCTAssertGreaterThanOrEqual(watcher.recoveryScanFailureCountByFolder["locked/sub"] ?? 0, 1)
        XCTAssertNotNil(watcher.pendingScanTargets["locked/sub"])
    }

    func testBatchWithMissingAndUnreadableFoldersLeavesInventoryIntact() async throws {
        try writeFiles(["gone/a.txt", "gone/nested/b.txt", "locked/sub/f.txt"])
        let service = try await makeLoadedService()
        let baseline = await service.getTestState()
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try lockSearchPermission("locked", probing: "locked/sub")

        // The missing folder is classified first; its removal must not leak when the next one throws.
        do {
            _ = try await service.scanFoldersInParallel(["gone", "locked/sub"])
            XCTFail("An ambiguous precheck must fail the whole batch")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(absolutePath("locked/sub"), posixCode: EACCES))
        }
        await assertInventoryUnchanged(service, baseline)
    }

    func testDeletedAndReplacedFoldersStillEmitRemovalDeltas() async throws {
        try writeFiles([
            "gone/a.txt", "gone/nested/b.txt", "replaced/c.txt", "stay/d.txt", "solo/e.txt"
        ])
        let service = try await makeLoadedService()
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("replaced"))
        try writeFiles(["replaced"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("solo"))

        let batch = try await service.scanFoldersInParallel(["gone", "replaced", "stay"])
        XCTAssertEqual(
            Self.removedPaths(batch.deltas),
            ["gone", "gone/a.txt", "gone/nested", "gone/nested/b.txt", "replaced", "replaced/c.txt"]
        )
        XCTAssertEqual(batch.scannedFolders, ["gone", "replaced", "stay"])

        let solo = try await service.scanOneLevelAndDiff("solo")
        XCTAssertEqual(Self.removedPaths(solo), ["solo", "solo/e.txt"])

        let state = await service.getTestState()
        XCTAssertEqual(state.visitedPaths, ["stay", "stay/d.txt"])
    }

    func testVirtualFileSystemOverridePreservesExistenceAndBatchAtomicity() async throws {
        let virtualRoot = "/virtual-rpce-\(UUID().uuidString)"
        let stub = VirtualFileSystemStub(
            directories: [
                virtualRoot,
                "\(virtualRoot)/live",
                "\(virtualRoot)/failing"
            ],
            files: [
                "\(virtualRoot)/live/a.txt",
                "\(virtualRoot)/live/added.txt"
            ],
            failingDirectories: ["\(virtualRoot)/failing"]
        )
        let manager = IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let initialItems: [String: Bool] = [
            "live": true,
            "live/a.txt": false,
            "gone": true,
            "gone/old.txt": false,
            "failing": true,
            "failing/kept.txt": false
        ]
        let service = try await FileSystemService(
            path: virtualRoot,
            enableHierarchicalIgnores: false,
            testVisitedPaths: Set(initialItems.keys),
            testVisitedItems: initialItems,
            testIgnoreRules: IgnoreRules(policy: .nonGitRoot),
            isTestMode: true,
            fileManagerOverride: stub,
            ignoreRulesManager: manager
        )
        let baseline = await service.getTestState()

        // Virtual batch containing a missing folder + failing folder must roll back atomically.
        do {
            _ = try await service.scanFoldersInParallel(["gone", "failing"])
            XCTFail("Injected virtual listing error must abort the batch")
        } catch {
            XCTAssertTrue(error is VirtualFileSystemStub.InjectedError)
        }
        await assertInventoryUnchanged(service, baseline)

        // Healthy virtual batch must use the injected provider rather than POSIX stat/opendir.
        let batch = try await service.scanFoldersInParallel(["gone", "live"])
        XCTAssertEqual(Self.removedPaths(batch.deltas), ["gone", "gone/old.txt"])
        XCTAssertTrue(batch.deltas.contains(.fileAdded("live/added.txt")))
        let updated = await service.getTestState()
        XCTAssertEqual(updated.visitedPaths, ["live", "live/a.txt", "live/added.txt", "failing", "failing/kept.txt"])
    }

    // MARK: - Helpers

    private func makeLoadedService() async throws -> FileSystemService {
        let manager = IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let service = try await FileSystemService(path: root.path, ignoreRulesManager: manager)
        _ = try await service.scanOneLevelAndDiff("")
        return service
    }

    private func writeFiles(_ relativePaths: [String]) throws {
        for relativePath in relativePaths {
            let url = root.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("fixture\n".utf8).write(to: url)
        }
    }

    private func absolutePath(_ relativePath: String) -> String {
        root.path + "/" + relativePath
    }

    /// Removes search permission from `relativeFolder` and verifies `stat` on the probe now fails
    /// with `EACCES` (skips when the process can bypass permissions, e.g. running as root).
    private func lockSearchPermission(_ relativeFolder: String, probing probe: String) throws {
        let folder = absolutePath(relativeFolder)
        lockedPaths.append(folder)
        XCTAssertEqual(chmod(folder, 0), 0)
        var status = stat()
        let result = stat(absolutePath(probe), &status)
        let code = errno
        try XCTSkipIf(result == 0, "Process can traverse a mode-000 directory; EACCES cannot be simulated")
        XCTAssertEqual(code, EACCES)
    }

    private func assertInventoryUnchanged(
        _ service: FileSystemService,
        _ baseline: (visitedPaths: Set<String>, visitedItems: [String: Bool]),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let state = await service.getTestState()
        XCTAssertEqual(state.visitedPaths, baseline.visitedPaths, file: file, line: line)
        XCTAssertEqual(state.visitedItems, baseline.visitedItems, file: file, line: line)
    }

    private static func removedPaths(_ deltas: [FileSystemDelta]) -> Set<String> {
        Set(deltas.compactMap { delta in
            switch delta {
            case let .fileRemoved(path), let .folderRemoved(path): path
            default: nil
            }
        })
    }
}

private final class VirtualFileSystemStub: FileSystemProviding {
    struct InjectedError: Error {}

    let directories: Set<String>
    let files: Set<String>
    let failingDirectories: Set<String>

    init(directories: Set<String>, files: Set<String>, failingDirectories: Set<String> = []) {
        self.directories = directories
        self.files = files
        self.failingDirectories = failingDirectories
    }

    func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        if directories.contains(path) {
            isDirectory?.pointee = true
            return true
        }
        if files.contains(path) {
            isDirectory?.pointee = false
            return true
        }
        isDirectory?.pointee = false
        return false
    }

    func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys _: [URLResourceKey]?,
        options _: FileManager.DirectoryEnumerationOptions
    ) throws -> [URL] {
        let dirPath = url.path
        if failingDirectories.contains(dirPath) {
            throw InjectedError()
        }
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        let allPaths = directories.union(files)
        return allPaths.compactMap { candidate -> URL? in
            guard candidate.hasPrefix(prefix) else { return nil }
            let remainder = candidate.dropFirst(prefix.count)
            guard !remainder.isEmpty, !remainder.contains("/") else { return nil }
            return URL(fileURLWithPath: candidate)
        }.sorted { $0.path < $1.path }
    }

    func attributesOfItem(atPath _: String) throws -> [FileAttributeKey: Any] {
        [:]
    }

    func createDirectory(atPath _: String, withIntermediateDirectories _: Bool, attributes _: [FileAttributeKey: Any]?) throws {}
    func createDirectory(at _: URL, withIntermediateDirectories _: Bool, attributes _: [FileAttributeKey: Any]?) throws {}
    func removeItem(at _: URL) throws {}
    func moveItemToTrash(at _: URL) throws -> URL? {
        nil
    }

    func isWritableFile(atPath _: String) -> Bool {
        true
    }

    func enumerator(
        at _: URL,
        includingPropertiesForKeys _: [URLResourceKey]?,
        options _: FileManager.DirectoryEnumerationOptions,
        errorHandler _: ((URL, Error) -> Bool)?
    ) -> FileManager.DirectoryEnumerator? {
        nil
    }

    func contents(atPath _: String) -> Data? {
        nil
    }
}
