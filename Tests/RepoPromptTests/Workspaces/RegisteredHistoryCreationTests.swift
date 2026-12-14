import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    @MainActor
    final class RegisteredHistoryCreationTests: XCTestCase {
        func testLocalCreationKeepsRegisteredChatDirectoryAcrossRename() async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                let manager = try XCTUnwrap(fixture.manager)
                let bridge = try XCTUnwrap(fixture.bridge)
                let gate = fixture.makeGate()
                let prepared = XCTestExpectation(description: "Creation projection ready")
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    bridge.catalogPreparationDidFinishForTesting = nil
                    prepared.fulfill()
                    await gate.wait()
                }
                defer {
                    bridge.catalogPreparationDidFinishForTesting = nil
                    gate.release()
                }

                // Let local creation finish before the bridge chooses between decoded bytes
                // and a qualified local descendant. Neither model is constructed by this test.
                let receipt = try await fixture.perform("durable creation") {
                    try await WindowRoutingService.createWorkspaceForRouting(
                        workspaceManager: manager, name: "Created", repoPaths: [],
                        windowID: -944, switchToCreated: false, openedNewWindow: false
                    )
                }
                try await fixture.awaitGateEvent(prepared)
                let id = receipt.workspace.id
                let initial = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(id)
                let registered = try XCTUnwrap(initial).document.fileURL
                let directory = registered.deletingLastPathComponent()
                XCTAssertEqual(directory.deletingLastPathComponent().standardizedFileURL.path, fixture.storage.standardizedFileURL.path)
                gate.release()
                try await fixture.settle()

                let created = try XCTUnwrap(manager.workspace(withID: id))
                let activation = await manager.switchWorkspace(to: created, saveState: false)
                XCTAssertTrue(activation.didSwitch)
                let active = try XCTUnwrap(manager.activeWorkspace)
                XCTAssertEqual(active.id, id)
                let service = ChatDataService(workspaceStorageDirectory: fixture.storage)
                let chat = ChatSession(workspaceID: id, composeTabID: UUID(), name: "Before", messages: [])
                let original = try await service.saveChatSession(chat, for: active)
                XCTAssertEqual(original.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path, directory.standardizedFileURL.path)

                manager.renameWorkspace(active, newName: "Renamed")
                try await fixture.perform("rename completion") {
                    while manager.hasPendingWorkspaceRenameIntentForTesting(workspaceID: id) {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                try await fixture.settle()
                let latest = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(id)
                XCTAssertEqual(latest?.document.metadata.name, "Renamed")
                XCTAssertEqual(latest?.document.fileURL, registered)

                // Use the exact manager row read by autosaveSession, without adding a witness.
                let current = try XCTUnwrap(manager.workspaces.first { $0.id == id })
                XCTAssertEqual(current.name, "Renamed")
                var update = chat
                update.name = "After"
                let saved = try await service.saveChatSession(update, for: current)
                XCTAssertEqual(saved.standardizedFileURL.path, original.standardizedFileURL.path)
                let reopened = try await service.loadChatSession(from: original)
                XCTAssertEqual(reopened.name, "After")
                let sibling = fixture.storage.appendingPathComponent("Workspace-Renamed-\(id)/Chats/\(original.lastPathComponent)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: sibling.path))
                XCTAssertEqual(current.registeredDocumentURL?.standardizedFileURL, registered.standardizedFileURL)
            }
        }
    }
#endif
