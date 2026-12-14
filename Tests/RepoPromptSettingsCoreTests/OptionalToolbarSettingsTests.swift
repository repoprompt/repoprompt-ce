import Foundation
@testable import RepoPromptSettingsCore
import XCTest

@MainActor
final class OptionalToolbarSettingsTests: XCTestCase {
    func testFreshProfileBothCreationPathsHideAllButtons() throws {
        try withFile { url in
            let document = GlobalSettingsFileStore(fileURL: url).loadOrCreateDefault()
            assertFresh(document)
            try FileManager.default.removeItem(at: url)
            try assertFresh(GlobalSettingsFileStore(fileURL: url).load())
        }
    }

    func testRetryOfFailedFirstSavePersistsHiddenDefaults() throws {
        try withFile { url in
            var writes = 0
            let fileStore = GlobalSettingsFileStore(fileURL: url, atomicWriter: { bytes, destination in
                writes += 1
                if writes == 1 {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try bytes.write(to: destination, options: .atomic)
            })
            let store = GlobalSettingsStore(fileStore: fileStore)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(store.persistenceBlockReason, .saveFailed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertTrue(store.shownOptionalToolbarButtons.isEmpty)
            XCTAssertTrue(store.retryBlockedPersistenceSave())
            XCTAssertEqual(writes, 2)
            let reopened = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
            XCTAssertNil(reopened.persistenceBlockReason)
            XCTAssertTrue(reopened.shownOptionalToolbarButtons.isEmpty)
        }
    }

    func testLegacyPartialAndIndependentChangesPersistWithoutNoOpWrite() throws {
        try withFile { url in
            var writeCount = 0
            let fileStore = GlobalSettingsFileStore(fileURL: url, atomicWriter: { data, destination in
                writeCount += 1
                try data.write(to: destination, options: .atomic)
            })
            var ui = GlobalScalarPreferences.UISettings()
            ui.showRepromptButton = false
            try fileStore.save(GlobalSettingsDocument(scalarPreferences: .init(ui: ui)))
            let store = GlobalSettingsStore(fileStore: fileStore)
            XCTAssertEqual(store.shownOptionalToolbarButtons, Set(OptionalToolbarButton.allCases).subtracting([.reprompt]))
            let before = try Data(contentsOf: url)
            let writesBeforeNoOp = writeCount
            store.setOptionalToolbarButton(.interview, shown: true)
            store.setOptionalToolbarButton(.reprompt, shown: false)
            XCTAssertEqual(writeCount, writesBeforeNoOp)
            XCTAssertEqual(try Data(contentsOf: url), before)
            XCTAssertNil(try fileStore.load().scalarPreferences?.ui?.showInterviewButton)
            store.setOptionalToolbarButton(.interview, shown: false)
            store.setOptionalToolbarButton(.reprompt, shown: true)
            let reopened = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
            XCTAssertEqual(reopened.shownOptionalToolbarButtons, Set(OptionalToolbarButton.allCases).subtracting([.interview]))
        }
    }

    func testCorruptProfileDoesNotPersistFreshDefaults() throws {
        try withFile { url in
            let bytes = Data("invalid settings fixture".utf8)
            try bytes.write(to: url)
            let fileStore = GlobalSettingsFileStore(fileURL: url)
            let store = GlobalSettingsStore(fileStore: fileStore)
            XCTAssertEqual(store.shownOptionalToolbarButtons, Set(OptionalToolbarButton.allCases))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertNotNil(store.persistenceBlockReason)
        }
    }

    func testIncompatibleProfileAndCompatibleImportRetainLegacyFallbacks() throws {
        try withFile { url in
            var document = GlobalSettingsDocument()
            document.schemaLineage = "foreign.fixture"
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let bytes = try encoder.encode(document)
            try bytes.write(to: url)
            let store = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
            let legacy = Set(OptionalToolbarButton.allCases)
            XCTAssertEqual(store.persistenceBlockReason, .incompatibleSchema)
            XCTAssertEqual(store.shownOptionalToolbarButtons, legacy)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertTrue(store.importBlockedPersistenceAfterBackup())
            let reopened = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
            XCTAssertEqual(reopened.shownOptionalToolbarButtons, legacy)
            XCTAssertNil(reopened.scalarPreferences.ui?.showCodeMapButtons)
        }
    }

    func testCodeMapVisibilityLeavesFunctionalPreferencesIntact() throws {
        try withFile { url in
            let store = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
            let workspaceID = UUID()
            store.updateCopySettings(.init(workspaceID: workspaceID, fileTreeOption: .files, codeMapUsage: .complete, gitInclusion: .all))
            store.setNonGitCodeMapsEnabled(true)
            store.setOptionalToolbarButton(.codeMaps, shown: true)
            store.setOptionalToolbarButton(.codeMaps, shown: false)
            XCTAssertFalse(store.codeMapsGloballyDisabled)
            XCTAssertTrue(store.nonGitCodeMapsEnabled)
            store.setOptionalToolbarButton(.codeMaps, shown: true)
            store.setCodeMapsGloballyDisabled(true)
            XCTAssertTrue(store.shownOptionalToolbarButtons.contains(.codeMaps))
            store.setOptionalToolbarButton(.codeMaps, shown: false)
            XCTAssertTrue(store.codeMapsGloballyDisabled)
            XCTAssertEqual(store.copySettings(for: workspaceID).codeMapUsage, .complete)
        }
    }

    func testVisibilityPredicatePreservesEligibilityAndActiveControlsExceptCodeMaps() {
        for button in OptionalToolbarButton.allCases {
            XCTAssertTrue(button.isVisible(in: [button]))
            XCTAssertFalse(button.isVisible(in: []))
            XCTAssertFalse(button.isVisible(in: [button], eligible: false, activeOrBusy: true))
            XCTAssertEqual(button.isVisible(in: [], activeOrBusy: true), button != .codeMaps)
        }
    }

    private func assertFresh(_ document: GlobalSettingsDocument, file: StaticString = #filePath, line: UInt = #line) {
        for button in OptionalToolbarButton.allCases {
            XCTAssertEqual(document.scalarPreferences?.ui?[keyPath: button.preference], false, file: file, line: line)
        }
    }

    private func withFile(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("globalSettings.json"))
    }
}
