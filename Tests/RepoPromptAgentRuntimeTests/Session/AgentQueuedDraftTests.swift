import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentQueuedDraftTests: XCTestCase {
    func testOnlyManagedReadableCopiesSurviveRecovery() throws {
        let temp = FileManager.default.temporaryDirectory
        let root = AgentAttachmentStore.managedStorageRootURL(for: temp)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copy = root.appendingPathComponent("\(UUID()).txt")
        let outside = temp.appendingPathComponent("\(UUID()).txt")
        let link = root.appendingPathComponent(UUID().uuidString)
        defer {
            for url in [link, outside, copy] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        try Data("ok".utf8).write(to: copy)
        try Data("other".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let files = [copy, outside, link, root.appendingPathComponent(UUID().uuidString)].map {
            AgentFileAttachment(source: .localFile(path: $0.path))
        }
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        var draft = AgentQueuedDraft(text: "review", attachments: files, tags: [tag], workflow: nil)
        draft.removeUnavailableFiles(AgentQueuedDraft.unavailableFiles(files))
        XCTAssertEqual(draft.attachments, [files[0]])
        XCTAssertEqual(draft.tags, [tag])
        XCTAssertEqual(draft.text, "review")
    }

    func testQueueRejectsAliasesMarkersAndMismatchedCopies() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("intake", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let copy = root.appendingPathComponent("file")
        let alias = temp.appendingPathComponent("alias", isDirectory: true)
        let link = root.appendingPathComponent("alias-to-file")
        let marker = root.appendingPathComponent(".queued-test")
        try Data("ok".utf8).write(to: copy)
        try Data("ok".utf8).write(to: marker)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try fm.createSymbolicLink(at: link, withDestinationURL: copy)
        func admitted(_ url: URL, size: Int = 2, in folder: URL) -> String? {
            AgentSessionAttachmentStore.queuedFileName(
                for: .init(source: .localFile(path: url.path), byteCount: size), temporaryRoot: folder
            )
        }
        XCTAssertEqual(admitted(copy, in: root), "file")
        XCTAssertNil(admitted(copy, size: 1, in: root))
        XCTAssertNil(admitted(alias.appendingPathComponent("file"), in: root))
        XCTAssertNil(admitted(alias.appendingPathComponent("file"), in: alias))
        XCTAssertNil(admitted(link, in: root))
        XCTAssertNil(admitted(marker, in: root))
    }

    func testLegacyRecoveryAndFileOnlyRoundTrip() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(AgentQueuedDraft.self, from: Data(#"{"text":"draft","tags":[]}"#.utf8))
        XCTAssertEqual(legacy.attachments, [])
        XCTAssertThrowsError(try decoder.decode(AgentQueuedDraft.self, from: Data(#"{"text":"","tags":[],"attachments":42}"#.utf8)))

        let file = AgentFileAttachment(source: .localFile(path: "/fixture/input.png"))
        let turn = AgentQueuedComposerTurn(displayText: "", attachments: [file], tags: [], workflow: nil, workflowGeneration: 0)
        let instruction = AgentRunPendingInstruction(providerText: "expanded", localDraftText: "", queuedTurn: turn)
        XCTAssertFalse(instruction.canDeliverThroughInstructionWait)
        XCTAssertEqual(instruction.followUpAttachments, [file])
        let data = try JSONEncoder().encode(XCTUnwrap(AgentQueuedDraft(instruction)))
        XCTAssertEqual(try decoder.decode(AgentQueuedDraft.self, from: data), .init(text: "", attachments: [file], tags: [], workflow: nil))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("expanded"))
    }
}
