import Foundation
import os
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptSettingsCore
import XCTest

private final class StubFileViewModelContentProvider: FileViewModelContentProvider {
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
    func testFirstModelBindingEditKeepsOtherSavedKeysAndTemperatureRemoval() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("settings.json")
        let saved = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        saved.setModelStreamOverrides(["A": false])
        saved.setModelTemperatureOverrides(["A": 0.7, "B": 0.3])
        saved.setModelResponsesOverrides(["A": true])
        let store = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        store.setStreamOverride(for: "B", value: true)
        store.setTemperatureOverride(for: "B", value: nil)
        store.setDiffOverride(for: "B", value: false)
        let reloaded = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        XCTAssertEqual(reloaded.modelStreamOverrides(), ["A": false, "B": true])
        XCTAssertEqual(reloaded.modelTemperatureOverrides(), ["A": 0.7])
        XCTAssertEqual(reloaded.modelResponsesOverrides(), ["A": true])
        XCTAssertEqual(reloaded.modelDiffOverrides(), ["B": false])
        XCTAssertEqual(reloaded.modelOverrideReader.snapshot, store.modelOverrideReader.snapshot)
        XCTAssertNil(store.temperatureOverride(for: "B"))
    }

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
        await store.waitForRefresh()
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

    @MainActor
    func testWorkflowMutationDuringInitialScanKeepsExistingFilesAndFavorites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteName = "WorkflowMutationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let id = UUID()
        let favorite = "custom-\(id.uuidString)"
        let key = "AgentWorkflowStore.featuredWorkflowIDs"
        defaults.set([favorite], forKey: key)
        defaults.set(3, forKey: "AgentWorkflowStore.featuredDefaultsVersion")
        let originalURL = dir.appendingPathComponent("original.md")
        let original = AgentWorkflowStore.generateMarkdown(
            id: id, name: "Original", icon: nil, accentColor: nil, tooltip: nil, description: nil, templateBody: "Keep me"
        )
        try original.write(to: originalURL, atomically: true, encoding: .utf8)
        let store = AgentWorkflowStore(workflowsDirectoryURL: dir, userDefaults: defaults)
        // Deliberately do not yield the main actor until all three changes finish.
        let removed = try store.createWorkflow(name: "Temporary")
        store.toggleFeatured(removed)
        try store.deleteWorkflow(removed)
        let created = try store.createWorkflow(name: "New")
        XCTAssertEqual(defaults.stringArray(forKey: key), [favorite])
        await store.waitForRefresh()
        XCTAssertEqual(store.customWorkflows.map(\.id), [created.id, favorite])
        let saved = try XCTUnwrap(store.resolveWorkflowReference("original"))
        XCTAssertEqual(saved.id, favorite)
        // Directory enumeration can expand macOS's /var symlink to /private/var.
        let savedURL = try XCTUnwrap(store.fileURL(for: saved))
        XCTAssertEqual(savedURL.resolvingSymlinksInPath().path, originalURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: savedURL), Data(original.utf8))
        XCTAssertEqual(store.featuredWorkflows.map(\.id), [favorite])

        // A temporarily unreadable file must not erase its saved favorite.
        try Data([0xFF, 0xFE, 0xFF]).write(to: originalURL, options: .atomic)
        store.refresh()
        await store.waitForRefresh()
        XCTAssertEqual(store.customWorkflows.map(\.id), [created.id])
        XCTAssertEqual(defaults.stringArray(forKey: key), [favorite])
        try original.write(to: originalURL, atomically: true, encoding: .utf8)
        store.refresh()
        await store.waitForRefresh()
        XCTAssertEqual(store.featuredWorkflows.map(\.id), [favorite])
        try store.deleteWorkflow(saved)
        XCTAssertEqual(defaults.stringArray(forKey: key), [])
    }

    @MainActor
    func testWorkspaceDocumentPreparationPreservesOrderAndThrowsTheOriginalDecodeError() async throws {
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

        var renamed = workspace
        renamed.name = "New name"
        let later = try DomainWorkspaceSnapshot(
            document: DomainWorkspaceAuthorityClient.document(for: renamed, fileURL: validURL),
            revisions: .init(workingRevision: 2, savedRevision: 2, dirtyRevision: nil),
            health: .writable, contexts: []
        )
        let decoded = try await preparation.decodeAllOrThrow([validSnapshot, later])
        XCTAssertFalse(decoded.wasOnMainThread)
        XCTAssertEqual(decoded.models.map(\.id), [workspace.id, workspace.id])
        XCTAssertEqual(decoded.models.map(\.name), ["OffMain Workspace", "New name"])

        let badID = workspace.id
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
        } catch DecodingError.dataCorrupted {
            // A generic lookup error would lose the failing record's diagnostic.
        }
    }
}
