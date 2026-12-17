import Foundation
import os
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import XCTest

private final class StubFileViewModelContentProvider: FileViewModelContentProvider, @unchecked Sendable {
    let text: String
    let date: Date
    let fullPath: String

    init(text: String, date: Date, fullPath: String) {
        self.text = text
        self.date = date
        self.fullPath = fullPath
    }

    func loadContentWithDate() async throws -> (content: String?, modificationDate: Date) {
        (text, date)
    }

    func regularFileExistsOnDisk() async -> Bool {
        true
    }

    func modificationDate() async throws -> Date {
        date
    }

    func fullPathForReveal() async -> String {
        fullPath
    }

    func editContent(_ newContent: String) async throws {}

    func move(toRelativePath newRelativePath: String) async throws {}

    func moveToTrash() async throws {}
}

final class MainThreadOffloadSliceTests: XCTestCase {
    @MainActor
    func testFileViewModelDiskValidatedSearchReadsProviderWithoutMainActorHop() async {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rootPath = "/tmp/rpce-offload-root"
        let fullPath = "/tmp/rpce-offload-root/Sample.swift"
        let file = File(id: UUID(), name: "Sample.swift", path: fullPath, modificationDate: now)
        let provider = StubFileViewModelContentProvider(text: "let value = 1", date: now, fullPath: fullPath)
        let fileVM = FileViewModel(
            file: file,
            rootPath: rootPath,
            rootIdentifier: UUID(),
            rootFolderPath: rootPath,
            fileSystemService: nil,
            contentProvider: provider
        )

        // Warm cache so diskValidatedSearchContentSnapshot takes the fresh metadata path.
        let initial = await fileVM.getLatestContent()
        XCTAssertEqual(initial, "let value = 1")

        let completed = DispatchSemaphore(value: 0)
        let capturedText = OSAllocatedUnfairLock<String?>(initialState: nil)
        let capturedFresh = OSAllocatedUnfairLock<Bool>(initialState: false)

        // Block main thread synchronously while a detached task validates disk metadata.
        // Under the legacy `await MainActor.run { self.contentProvider }`, this deadlocked.
        let waitResult = Self.waitSynchronouslyOnMain(semaphore: completed) {
            Task.detached(priority: .userInitiated) {
                let snapshot = await fileVM.searchContentSnapshot(freshnessPolicy: .validateDiskMetadata)
                capturedText.withLock { $0 = snapshot.content }
                capturedFresh.withLock { $0 = snapshot.isFresh }
                completed.signal()
            }
        }
        XCTAssertEqual(waitResult, .success, "Disk-validated search must read contentProvider without hopping to MainActor")
        XCTAssertEqual(capturedText.withLock { $0 }, "let value = 1")
        XCTAssertTrue(capturedFresh.withLock { $0 })
    }

    private static func waitSynchronouslyOnMain(
        semaphore: DispatchSemaphore,
        launch: () -> Void
    ) -> DispatchTimeoutResult {
        launch()
        return semaphore.wait(timeout: .now() + 2)
    }

    @MainActor
    func testAgentWorkflowStoreLoadsOffMainAndUpdatesIncrementallyOnCreateAndDelete() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentWorkflowStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "AgentWorkflowStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let existingID = UUID()
        let existingMarkdown = AgentWorkflowStore.generateMarkdown(
            id: existingID,
            name: "Existing Flow",
            icon: "bolt.fill",
            accentColor: nil,
            tooltip: nil,
            description: "Loaded from disk",
            templateBody: "# Existing\n\n$ARGUMENTS"
        )
        try existingMarkdown.write(
            to: dir.appendingPathComponent("existing-flow.md"),
            atomically: true,
            encoding: .utf8
        )

        let store = AgentWorkflowStore(workflowsDirectoryURL: dir, userDefaults: defaults)
        await store.refreshAsync()
        XCTAssertEqual(store.customWorkflows.map(\.customID), [existingID])
        XCTAssertEqual(store.customWorkflows.first?.displayName, "Existing Flow")

        let created = try store.createWorkflow(name: "Created Flow")
        XCTAssertEqual(store.customWorkflows.count, 2)
        XCTAssertTrue(store.customWorkflows.contains(where: { $0.customID == created.customID }))
        XCTAssertNotNil(store.fileURL(for: created))

        try store.deleteWorkflow(created)
        XCTAssertEqual(store.customWorkflows.map(\.customID), [existingID])
        XCTAssertNil(store.fileURL(for: created))
    }

    func testWorkspaceDocumentPreparationDecodeAllOrThrowDecodesOffMainAndThrowsOnCorruptRecord() async throws {
        let preparation = WorkspaceDocumentPreparation()
        let workspace = WorkspaceModel(name: "OffMain Workspace", repoPaths: [])
        let validURL = FileManager.default.temporaryDirectory.appendingPathComponent("valid-\(workspace.id.uuidString).json")
        let validDoc = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: validURL)
        let validSnapshot = DomainWorkspaceSnapshot(
            document: validDoc,
            revisions: .init(workingRevision: 1, savedRevision: 1, dirtyRevision: nil),
            health: .writable,
            contexts: []
        )

        let decoded: [WorkspaceModel] = try await preparation.decodeAllOrThrow([validSnapshot])
        XCTAssertEqual(decoded.map(\.id), [workspace.id])
        XCTAssertEqual(decoded.map(\.name), ["OffMain Workspace"])

        let badID = UUID()
        let badURL = FileManager.default.temporaryDirectory.appendingPathComponent("bad-\(badID.uuidString).json")
        let badDoc = DomainWorkspaceDocument(
            workspaceID: badID,
            fileURL: badURL,
            documentBytes: Data("{corrupt".utf8),
            metadata: DomainWorkspaceMetadata(
                workspaceID: badID,
                schemaVersion: 1,
                dateModified: Date(timeIntervalSince1970: 1),
                lastUsed: Date(timeIntervalSince1970: 1),
                name: "Corrupt",
                repoPaths: [],
                color: nil,
                customStoragePath: nil,
                isSystemWorkspace: false,
                isHiddenInMenus: false,
                consolidatedIntoWorkspaceID: nil,
                isEphemeral: false,
                isSavedWorkspace: false,
                activeContextID: nil,
                contexts: []
            )
        )
        let badSnapshot = DomainWorkspaceSnapshot(
            document: badDoc,
            revisions: .init(workingRevision: 1, savedRevision: 1, dirtyRevision: nil),
            health: .writable,
            contexts: []
        )

        do {
            _ = try await preparation.decodeAllOrThrow([validSnapshot, badSnapshot])
            XCTFail("Expected corrupt workspace record to throw")
        } catch {
            // Expected all-or-nothing decode error.
        }
    }
}
