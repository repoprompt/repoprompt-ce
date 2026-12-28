import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainWorkspaceMetadataPatchAndCatalogTests: XCTestCase {
    func testMetadataRejectsUnrepresentableVersionsAndMalformedOpaqueNumbers() throws {
        let workspaceID = UUID()
        let tabID = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")
        func decode(_ fields: String) throws -> DomainWorkspaceDocument {
            let bytes = Data(#"{"id":"\#(workspaceID)",\#(fields)}"#.utf8)
            return try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: url)
        }
        XCTAssertEqual(try decode(#""composeTabs":[]"#).metadata.schemaVersion, 1)
        XCTAssertThrowsError(try decode(#""schemaVersion":2"#)) { error in
            XCTAssertEqual(error as? DomainWorkspaceDocumentError, .futureSchema(2))
        }
        for value in ["1e40", "1.5", "9223372036854775808", "true"] {
            XCTAssertThrowsError(try decode(#""schemaVersion":\#(value)"#), value)
        }
        // A metadata-only decoder can skip unknown numbers the context serializer rejects.
        XCTAssertThrowsError(try decode(#""composeTabs":[{"id":"\#(tabID)","future":1e999}]"#))
    }

    func testAgentTitlePatchPreservesOpaqueFieldsAndExecutionIdentity() throws {
        let workspaceID = UUID()
        let sessionID = UUID()
        let tabID = UUID()
        let siblingID = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")
        let target: [String: Any] = [
            "id": tabID.uuidString, "name": "T7", "activeAgentSessionID": sessionID.uuidString,
            "future": ["version": 23], "promptText": "draft"
        ]
        let sibling: [String: Any] = ["id": siblingID.uuidString, "name": "Manual", "future": [1, 2]]
        var raw: [String: Any] = ["id": workspaceID.uuidString, "future": true, "composeTabs": [sibling, target]]
        func decode() throws -> DomainWorkspaceDocument {
            try DomainWorkspaceDocument.decode(documentBytes: JSONSerialization.data(withJSONObject: raw), fileURL: url)
        }
        let original = try decode()
        let modified = Date(timeIntervalSinceReferenceDate: 1234)
        let renamed = try original.patchingAgentTabName("New title", contextID: tabID, sessionID: sessionID, modified: modified)
        XCTAssertEqual(renamed.metadata.contexts.map(\.name), ["Manual", "New title"])
        XCTAssertEqual(renamed.executionContentDigest, original.executionContentDigest)
        XCTAssertNotEqual(renamed.contentDigest, original.contentDigest)
        var expected = target
        expected["name"] = "New title"
        expected["lastModified"] = modified.timeIntervalSinceReferenceDate
        raw["composeTabs"] = [sibling, expected]
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: renamed.documentBytes) as? NSDictionary)
        XCTAssertEqual(result, raw as NSDictionary)
        XCTAssertThrowsError(try original.patchingAgentTabName("Wrong", contextID: tabID, sessionID: UUID(), modified: modified))
        raw["stashedTabs"] = [["tab": target]]
        let ambiguous = try decode()
        XCTAssertThrowsError(try ambiguous.patchingAgentTabName("Wrong", contextID: tabID, sessionID: sessionID, modified: modified))
    }

    func testLazyContextsRetainUnknownFieldsAndUseTheirOwnCanonicalDigests() throws {
        let workspaceID = UUID()
        let tabIDs = [UUID(), UUID()]
        let tabs: [[String: Any]] = tabIDs.enumerated().map { index, id in
            ["id": id.uuidString, "name": "Tab \(index)", "opaque": ["flag": true, "items": [index, 4]] as [String: Any]]
        }
        let input = try JSONSerialization.data(withJSONObject: ["id": workspaceID.uuidString, "composeTabs": tabs])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")
        let document = try DomainWorkspaceDocument.decode(documentBytes: input, fileURL: file)
        XCTAssertEqual(document.metadata.contexts.map(\.identity.contextID), tabIDs)
        for context in document.metadata.contexts.reversed() {
            let index = try XCTUnwrap(tabIDs.firstIndex(of: context.identity.contextID))
            let expected = try JSONSerialization.data(withJSONObject: tabs[index], options: [.sortedKeys])
            XCTAssertEqual(try context.documentBytes, expected)
            XCTAssertEqual(context.contentDigest, DomainContentDigest.sha256(expected))
        }
        let encoded = try JSONEncoder().encode(document)
        XCTAssertEqual(try JSONDecoder().decode(DomainWorkspaceDocument.self, from: encoded), document)
    }

    #if DEBUG
        func testLazyContextPayloadExtractsSingleTabAndEvictsLosslessly() throws {
            let savedLimits = DomainContextCacheDiagnosticsForTesting.limits()
            DomainContextCacheDiagnosticsForTesting.reset()
            defer {
                DomainContextCacheDiagnosticsForTesting.setLimits(savedLimits)
                DomainContextCacheDiagnosticsForTesting.reset()
            }
            DomainContextCacheDiagnosticsForTesting.setLimits(.init(
                maxPayloadEntries: 2,
                maxPayloadBytes: 1024 * 1024,
                maxDigestTableEntries: 2,
                maxDigestTableEstimatedBytes: 1024 * 1024
            ))

            let workspaceID = UUID()
            let tabIDs = (0 ..< 12).map { _ in UUID() }
            let tabs: [[String: Any]] = tabIDs.enumerated().map { index, id in
                ["id": id.uuidString, "name": "Tab \(index)", "promptText": String(repeating: "p", count: 256 + index)]
            }
            let input = try JSONSerialization.data(withJSONObject: ["id": workspaceID.uuidString, "composeTabs": tabs])
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")
            let document = try DomainWorkspaceDocument.decode(documentBytes: input, fileURL: file)

            // Reading one context's bytes must materialize only that single tab, never all 12.
            let firstBytes = try document.metadata.contexts[0].documentBytes
            let expectedFirst = try JSONSerialization.data(withJSONObject: tabs[0], options: [.sortedKeys])
            XCTAssertEqual(firstBytes, expectedFirst)
            var stats = DomainContextCacheDiagnosticsForTesting.stats()
            XCTAssertEqual(stats.payloadEntries, 1)
            XCTAssertEqual(stats.payloadExtractions, 1)
            XCTAssertEqual(stats.digestTableEntries, 0)

            // Reading two more tabs evicts tab 0 from the 2-entry payload LRU.
            _ = try document.metadata.contexts[1].documentBytes
            _ = try document.metadata.contexts[2].documentBytes
            stats = DomainContextCacheDiagnosticsForTesting.stats()
            XCTAssertEqual(stats.payloadEntries, 2)
            XCTAssertEqual(stats.payloadExtractions, 3)

            // Evicted tab 0 still re-extracts exact canonical bytes losslessly.
            XCTAssertEqual(try document.metadata.contexts[0].documentBytes, expectedFirst)
            XCTAssertEqual(DomainContextCacheDiagnosticsForTesting.stats().payloadEntries, 2)
        }

        func testContextDigestsRetainNoSerializedPayloadsAndBoundDigestTables() throws {
            let savedLimits = DomainContextCacheDiagnosticsForTesting.limits()
            DomainContextCacheDiagnosticsForTesting.reset()
            defer {
                DomainContextCacheDiagnosticsForTesting.setLimits(savedLimits)
                DomainContextCacheDiagnosticsForTesting.reset()
            }
            DomainContextCacheDiagnosticsForTesting.setLimits(.init(
                maxPayloadEntries: 8,
                maxPayloadBytes: 1024 * 1024,
                maxDigestTableEntries: 2,
                maxDigestTableEstimatedBytes: 1024 * 1024
            ))

            let workspaceID = UUID()
            let tabIDs = (0 ..< 6).map { _ in UUID() }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")

            func makeDocument(revision: Int) throws -> DomainWorkspaceDocument {
                let tabs: [[String: Any]] = tabIDs.enumerated().map { index, id in
                    ["id": id.uuidString, "name": "Tab \(index)", "promptText": "rev-\(revision)-tab-\(index)"]
                }
                let data = try JSONSerialization.data(withJSONObject: ["id": workspaceID.uuidString, "composeTabs": tabs])
                return try DomainWorkspaceDocument.decode(documentBytes: data, fileURL: file)
            }

            let docs = try (0 ..< 4).map(makeDocument(revision:))
            let firstDigests = docs[0].contextDigests()
            for doc in docs {
                XCTAssertEqual(doc.contextDigests().count, tabIDs.count)
            }

            let stats = DomainContextCacheDiagnosticsForTesting.stats()
            XCTAssertEqual(stats.payloadEntries, 0, "Digest computation must never retain serialized tab Data payloads")
            XCTAssertEqual(stats.payloadBytes, 0)
            XCTAssertEqual(stats.digestTableEntries, 2, "Digest tables must stay bounded by LRU limit")

            // Evicted doc 0 recomputes identical digests and differs from modified doc 1.
            XCTAssertEqual(docs[0].contextDigests(), firstDigests)
            XCTAssertNotEqual(docs[0].metadata.contexts[0].contentDigest, docs[1].metadata.contexts[0].contentDigest)
            XCTAssertEqual(DomainContextCacheDiagnosticsForTesting.stats().payloadEntries, 0)
        }

        func testDomainContextEqualityShortCircuitsIdenticalBytesWithoutExtraction() throws {
            let savedLimits = DomainContextCacheDiagnosticsForTesting.limits()
            DomainContextCacheDiagnosticsForTesting.reset()
            defer {
                DomainContextCacheDiagnosticsForTesting.setLimits(savedLimits)
                DomainContextCacheDiagnosticsForTesting.reset()
            }

            let workspaceID = UUID()
            let tabIDs = [UUID(), UUID(), UUID(), UUID()]
            let tabsA: [[String: Any]] = tabIDs.enumerated().map { index, id in
                ["id": id.uuidString, "name": "Tab \(index)", "promptText": "same-\(index)"]
            }
            var tabsB = tabsA
            tabsB[0]["promptText"] = "changed-0"
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")
            let bytesA1 = try JSONSerialization.data(withJSONObject: ["id": workspaceID.uuidString, "composeTabs": tabsA], options: [.sortedKeys])
            let bytesA2 = Data(Array(bytesA1)) // Separate backing storage with identical bytes.
            let bytesB = try JSONSerialization.data(withJSONObject: ["id": workspaceID.uuidString, "composeTabs": tabsB], options: [.sortedKeys])

            // Two independent decodes produce distinct LazyWorkspaceContextsIndex instances.
            let docA1 = try DomainWorkspaceDocument.decode(documentBytes: bytesA1, fileURL: file)
            let docA2 = try DomainWorkspaceDocument.decode(documentBytes: bytesA2, fileURL: file)
            let docB = try DomainWorkspaceDocument.decode(documentBytes: bytesB, fileURL: file)

            // 1. Identical separately decoded documents must short-circuit via workspace identity
            // without extracting payloads or digest tables.
            XCTAssertEqual(docA1, docA2)
            for (lhs, rhs) in zip(docA1.metadata.contexts, docA2.metadata.contexts) {
                XCTAssertEqual(lhs, rhs)
            }
            var stats = DomainContextCacheDiagnosticsForTesting.stats()
            XCTAssertEqual(stats.payloadExtractions, 0)
            XCTAssertEqual(stats.digestTableExtractions, 0)

            // 2. When one tab changed, comparing both changed and unchanged deferred contexts
            // must decide equality from digests alone with zero per-tab payload extractions.
            XCTAssertNotEqual(docA1.metadata.contexts[0], docB.metadata.contexts[0])
            for index in 1 ..< tabIDs.count {
                XCTAssertEqual(docA1.metadata.contexts[index], docB.metadata.contexts[index])
            }
            stats = DomainContextCacheDiagnosticsForTesting.stats()
            XCTAssertEqual(stats.payloadExtractions, 0)
            XCTAssertEqual(stats.payloadEntries, 0)
            XCTAssertEqual(stats.digestTableExtractions, 2)
        }
    #endif

    func testExternalEditPreservesDirtyPinnedTabAndDraftAcrossRestart() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let original = try fixture.document(name: "Original", currentPromptText: "saved")
        let id = original.workspaceID
        let created = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(original)))
        XCTAssertEqual(created.disposition, .applied)
        let local = try fixture.document(
            workspaceID: id, name: "Original", currentPromptText: "local draft",
            composeTabs: [["id": UUID().uuidString, "name": "Pending tab", "promptText": "Important text", "isPinned": true]]
        )
        let edit = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .replaceWorkingDocument(local)))
        XCTAssertEqual(edit.disposition, .applied)
        XCTAssertNotNil(edit.workspace?.revisions.dirtyRevision)
        let external = try original.patchingMetadata(.init(color: .set("blue")))
        try external.documentBytes.write(to: original.fileURL, options: .atomic)

        let result = await authority.execute(.init(
            operationID: UUID(), origin: .appPresentation(windowID: 1),
            command: .updateWorkspaceMetadata(workspaceID: id, patch: .init(name: .set("Rename")))
        ))
        XCTAssertEqual(result.disposition, .conflict)
        XCTAssertEqual(result.diagnostic, "external_document_changed_during_metadata_patch")
        let active = await authority.canonicalWorkspaceSnapshot(id)
        XCTAssertEqual(active?.document.documentBytes, local.documentBytes)
        XCTAssertEqual(active?.revisions, edit.workspace?.revisions)
        let restarted = fixture.authority()
        await restarted.bootstrap()
        let recovered = await restarted.canonicalWorkspaceSnapshot(id)
        XCTAssertEqual(recovered?.document.documentBytes, local.documentBytes)
        XCTAssertEqual(recovered?.revisions, edit.workspace?.revisions)
        XCTAssertEqual(try Data(contentsOf: original.fileURL), external.documentBytes)
    }

    func testRenameChecksSanitizedSlashAndColonSibling() throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let original = try fixture.document(name: "Original")
        let id = original.workspaceID
        let folder = fixture.workspacesRoot.appendingPathComponent("Workspace-B_C:D-\(id)/AgentSessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertTrue(DomainWorkspaceStoragePath.permitsRename(id: id, name: "B/C:D", to: "Next", document: original.fileURL))
        try Data().write(to: folder.appendingPathComponent("AgentSession-\(UUID()).json"))
        XCTAssertFalse(DomainWorkspaceStoragePath.permitsRename(id: id, name: "B/C:D", to: "Next", document: original.fileURL))
    }

    func testRenameChecksRawHistoryEvenWhenSanitizedDirectoryIsRegistered() throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let files = FileManager.default
        for (name, sanitized) in [("B/C", "B_C"), ("B//C", "B__C"), (" Edge ", "Edge")] {
            let id = UUID()
            let primary = fixture.workspacesRoot.appendingPathComponent("Workspace-\(sanitized)-\(id)")
            let document = primary.appendingPathComponent("workspace.json")
            let historicalName = name == "B//C" ? "B/C" : name
            let raw = fixture.workspacesRoot.appendingPathComponent("Workspace-\(historicalName)-\(id)")
            let own = primary.appendingPathComponent("Chats/ChatSession-\(UUID()).json")
            try files.createDirectory(at: own.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: own)
            let history = DomainWorkspaceStoragePath.SecondaryHistory(id: id, name: name, registered: primary)
            XCTAssertFalse(try history.contains(folder: "Chats"))
            XCTAssertTrue(DomainWorkspaceStoragePath.permitsRename(id: id, name: name, to: "Next", document: document))
            for (folder, prefix) in [("AgentSessions", "AgentSession"), ("Chats", "ChatSession")] {
                let other = raw.appendingPathComponent(folder)
                try files.createDirectory(at: other, withIntermediateDirectories: true)
                try Data().write(to: other.appendingPathComponent("index.json"))
                XCTAssertTrue(DomainWorkspaceStoragePath.permitsRename(id: id, name: name, to: "Next", document: document))
                let file = other.appendingPathComponent("\(prefix)-\(UUID()).json")
                try Data().write(to: file)
                XCTAssertFalse(DomainWorkspaceStoragePath.permitsRename(id: id, name: name, to: "Next", document: document))
                try files.removeItem(at: file)
            }
        }
    }

    func testHistoryRejectsTraversalAndIntermediateLinksEvenWhenLeafIsAbsent() throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let original = try fixture.document(name: "Original")
        let id = original.workspaceID
        let link = fixture.workspacesRoot.appendingPathComponent("Workspace-Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.root)
        for name in ["B/../C", "B/./C", "B//../C", "B/\u{0}/C", "Link/Missing"] {
            let history = DomainWorkspaceStoragePath.SecondaryHistory(id: id, name: name, registered: original.fileURL.deletingLastPathComponent())
            XCTAssertThrowsError(try history.contains(folder: "Chats"))
            XCTAssertThrowsError(try history.contains(folder: "AgentSessions", filename: "AgentSession-\(UUID()).json"))
            XCTAssertFalse(DomainWorkspaceStoragePath.permitsRename(id: id, name: "Original", to: name, document: original.fileURL))
        }
    }

    func testRenameCannotIntroduceConflictsForWritersHoldingTheOriginalName() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let original = try fixture.document(name: "A")
        let id = original.workspaceID
        let created = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(original)))
        XCTAssertEqual(created.disposition, .applied)
        for (name, folder, prefix) in [("B", "AgentSessions", "AgentSession"), ("B/C", "Chats", "ChatSession")] {
            let sibling = fixture.workspacesRoot.appendingPathComponent("Workspace-\(name)-\(id)/\(folder)")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            let file = sibling.appendingPathComponent("\(prefix)-\(UUID()).json")
            let bytes = Data([1, 2, 3])
            try bytes.write(to: file)
            let patch = DomainWorkspaceMetadataPatch(name: .set(name))
            let replacement = try original.patchingMetadata(patch)
            for command in [DomainWorkspaceCommand.updateWorkspaceMetadata(workspaceID: id, patch: patch), .replaceWorkingDocument(replacement)] {
                let result = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: command))
                XCTAssertEqual(result.diagnostic, "unresolved_session_history")
                XCTAssertEqual(result.after, created.after)
                XCTAssertEqual(result.workspace?.document.metadata.name, "A")
                XCTAssertEqual(try Data(contentsOf: file), bytes)
            }
        }
    }

    func testCorrectingLegacyDotComponentChecksNestedHistoryBeforeRename() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let original = try fixture.document(name: "B/./C")
        let id = original.workspaceID
        let created = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(original)))
        XCTAssertEqual(created.disposition, .applied)
        let patch = DomainWorkspaceMetadataPatch(name: .set("Fixed"))
        let update = DomainWorkspaceCommand.updateWorkspaceMetadata(workspaceID: id, patch: patch)
        let replacement = try original.patchingMetadata(patch)
        let historical = fixture.workspacesRoot.appendingPathComponent("Workspace-B/C-\(id)")
        for (folder, prefix) in [("AgentSessions", "AgentSession"), ("Chats", "ChatSession")] {
            let directory = historical.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("\(prefix)-\(UUID()).json")
            let bytes = Data("{}".utf8)
            try bytes.write(to: file)
            for command in [update, .replaceWorkingDocument(replacement)] {
                let result = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: command))
                XCTAssertEqual(result.disposition, .conflict)
                XCTAssertEqual(result.diagnostic, "unresolved_session_history")
                XCTAssertEqual(result.after, created.after)
                XCTAssertEqual(result.workspace?.document.metadata.name, "B/./C")
                XCTAssertEqual(try Data(contentsOf: file), bytes)
            }
            try FileManager.default.removeItem(at: file)
        }
        let corrected = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: update))
        XCTAssertEqual(corrected.disposition, .applied)
        XCTAssertEqual(corrected.workspace?.document.metadata.name, "Fixed")
    }

    func testUnsafeIncomingNameIsRefusedButExistingNameCanBeCorrected() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        for (old, new, allowed) in [("A", "B/../C", false), ("B/../C", "Fixed", true), ("B//C", "D/E", true)] {
            let original = try fixture.document(name: old)
            let created = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(original)))
            XCTAssertEqual(created.disposition, .applied)
            let result = await authority.execute(.init(
                operationID: UUID(), origin: .standalone,
                command: .updateWorkspaceMetadata(workspaceID: original.workspaceID, patch: .init(name: .set(new)))
            ))
            XCTAssertEqual(result.disposition, allowed ? .applied : .conflict)
            XCTAssertEqual(result.workspace?.document.metadata.name, allowed ? new : old)
        }
    }

    func testRenameCannotLoseSiblingSessionConflictButAllowsIndexOnlyFolders() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let original = try fixture.document(name: "A")
        let id = original.workspaceID
        let created = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(original)))
        XCTAssertEqual(created.disposition, .applied)
        func rename(_ name: String) async -> DomainCommandOutcome {
            await authority.execute(.init(
                operationID: UUID(),
                origin: .standalone,
                command: .updateWorkspaceMetadata(workspaceID: id, patch: .init(name: .set(name)))
            ))
        }
        let initial = await rename("B")
        XCTAssertEqual(initial.disposition, .applied)
        let sibling = fixture.workspacesRoot.appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: "B", id: id))
        for (directory, prefix) in [("AgentSessions", "AgentSession"), ("Chats", "ChatSession")] {
            let folder = sibling.appendingPathComponent(directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("\(prefix)Index.json"))
            let file = folder.appendingPathComponent("\(prefix)-\(UUID()).json")
            try Data("unresolved".utf8).write(to: file)
            let refused = await rename("C")
            XCTAssertEqual(refused.disposition, .conflict)
            XCTAssertEqual(refused.diagnostic, "unresolved_session_history")
            let stale = await authority.execute(.init(
                operationID: UUID(), expectedWorkspaceRevision: created.after?.workingRevision, origin: .standalone,
                command: .replaceWorkingDocument(original)
            ))
            XCTAssertEqual(stale.diagnostic, "workspace_revision_mismatch")
            let fresh = await authority.execute(.init(
                operationID: UUID(), expectedWorkspaceRevision: initial.after?.workingRevision, origin: .standalone,
                command: .replaceWorkingDocument(original)
            ))
            XCTAssertEqual(fresh.diagnostic, "unresolved_session_history")
            let current = await authority.canonicalWorkspaceSnapshot(id)
            XCTAssertEqual(current?.document.metadata.name, "B")
            try FileManager.default.removeItem(at: file)
        }
        let allowed = await rename("C")
        XCTAssertEqual(allowed.disposition, .applied)
    }

    func testExternalRenameRechecksPreconditionsBeforeRetryingMetadataPatch() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let original = try fixture.document(name: "Original")
        let id = original.workspaceID
        let created = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(original)))
        XCTAssertEqual(created.disposition, .applied)
        let external = try original.patchingMetadata(.init(name: .set("Other client")))
        try external.documentBytes.write(to: original.fileURL, options: .atomic)
        let rename = DomainWorkspaceMetadataPatch(name: .set("Stale"), expectedCompatibleNames: ["Original", "Stale"])
        let result = await authority.execute(.init(
            operationID: UUID(), origin: .appPresentation(windowID: 1),
            command: .updateWorkspaceMetadata(workspaceID: id, patch: rename)
        ))
        XCTAssertEqual(result.disposition, .conflict)
        XCTAssertEqual(result.diagnostic, "metadata_patch_incompatible_name")
        let active = await authority.canonicalWorkspaceSnapshot(id)
        XCTAssertEqual(active?.document.documentBytes, external.documentBytes)
        XCTAssertNil(active?.revisions.dirtyRevision)
        XCTAssertEqual(try Data(contentsOf: original.fileURL), external.documentBytes)

        // A compatible edit can still proceed against the fresh document.
        let colored = try external.patchingMetadata(.init(color: .set("blue")))
        try colored.documentBytes.write(to: original.fileURL, options: .atomic)
        let compatible = DomainWorkspaceMetadataPatch(name: .set("Requested"), expectedCompatibleNames: ["Other client"])
        let accepted = await authority.execute(.init(
            operationID: UUID(), origin: .appPresentation(windowID: 1),
            command: .updateWorkspaceMetadata(workspaceID: id, patch: compatible)
        ))
        XCTAssertEqual(accepted.disposition, .applied)
        XCTAssertEqual(accepted.workspace?.document.metadata.name, "Requested")
        XCTAssertEqual(accepted.workspace?.document.metadata.color, "blue")
        XCTAssertEqual(try Data(contentsOf: original.fileURL), accepted.workspace?.document.documentBytes)
    }

    func testMetadataPatchUpdatesTargetedFieldsWhilePreservingTabsAndPrompts() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let tab1ID = UUID()
        let tab2ID = UUID()
        let stashedTabID = UUID()
        let initialDoc = try fixture.document(
            name: "Initial Name",
            repoPaths: ["/tmp/repo-a", "/tmp/repo-b"],
            color: nil,
            isHiddenInMenus: false,
            isSavedWorkspace: false,
            currentPromptText: "Keep this prompt intact",
            composeTabs: [
                [
                    "id": tab1ID.uuidString,
                    "name": "Tab One",
                    "promptText": "Detailed tab 1 prompt",
                    "selectedPaths": ["/tmp/repo-a/main.swift"],
                    "isPinned": true
                ],
                [
                    "id": tab2ID.uuidString,
                    "name": "Tab Two",
                    "promptText": "Detailed tab 2 prompt",
                    "selectedPaths": ["/tmp/repo-b/helper.swift"]
                ]
            ],
            stashedTabs: [
                [
                    "tab": [
                        "id": stashedTabID.uuidString,
                        "name": "Archived Tab",
                        "promptText": "Archived prompt"
                    ]
                ]
            ]
        )

        let created = await authority.execute(.init(
            operationID: UUID(),
            origin: .appPresentation(windowID: 1),
            command: .createWorkspace(initialDoc)
        ))
        XCTAssertEqual(created.disposition, .applied)

        let updatedLastUsed = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let updatedModified = Date(timeIntervalSinceReferenceDate: 750_000_123)
        let patch = DomainWorkspaceMetadataPatch(
            name: .set("Renamed Workspace"),
            color: .set("teal"),
            isHiddenInMenus: .set(true),
            isSavedWorkspace: .set(true),
            lastUsed: .set(updatedLastUsed),
            dateModified: .set(updatedModified),
            preserveNewerDateModified: false
        )

        // Verify Codable round-trip of patch including optional fields
        let encodedPatch = try JSONEncoder().encode(patch)
        let decodedPatch = try JSONDecoder().decode(DomainWorkspaceMetadataPatch.self, from: encodedPatch)
        XCTAssertEqual(decodedPatch, patch)

        let outcome = await authority.execute(.init(
            operationID: UUID(),
            origin: .appPresentation(windowID: 1),
            command: .updateWorkspaceMetadata(workspaceID: initialDoc.workspaceID, patch: patch)
        ))
        XCTAssertEqual(outcome.disposition, .applied)
        let snapshot = try XCTUnwrap(outcome.workspace)
        XCTAssertNil(snapshot.revisions.dirtyRevision)
        XCTAssertEqual(snapshot.document.metadata.name, "Renamed Workspace")
        XCTAssertEqual(snapshot.document.metadata.color, "teal")
        XCTAssertTrue(snapshot.document.metadata.isHiddenInMenus)
        XCTAssertEqual(snapshot.document.metadata.isSavedWorkspace, true)
        XCTAssertEqual(snapshot.document.metadata.lastUsed.timeIntervalSinceReferenceDate, updatedLastUsed.timeIntervalSinceReferenceDate, accuracy: 0.001)

        // Verify tabs, stashed tabs, and prompt text survived intact on disk
        let diskBytes = try Data(contentsOf: initialDoc.fileURL)
        let diskObject = try XCTUnwrap(JSONSerialization.jsonObject(with: diskBytes) as? [String: Any])
        XCTAssertEqual(diskObject["name"] as? String, "Renamed Workspace")
        XCTAssertEqual(diskObject["color"] as? String, "teal")
        XCTAssertEqual(diskObject["isHiddenInMenus"] as? Bool, true)
        XCTAssertEqual(diskObject["isSavedWorkspace"] as? Bool, true)
        XCTAssertEqual(diskObject["currentPromptText"] as? String, "Keep this prompt intact")
        let diskTabs = try XCTUnwrap(diskObject["composeTabs"] as? [[String: Any]])
        XCTAssertEqual(diskTabs.count, 2)
        XCTAssertEqual(diskTabs[0]["promptText"] as? String, "Detailed tab 1 prompt")
        XCTAssertEqual(diskTabs[1]["promptText"] as? String, "Detailed tab 2 prompt")
        let diskStashed = try XCTUnwrap(diskObject["stashedTabs"] as? [[String: Any]])
        XCTAssertEqual(diskStashed.count, 1)

        // Verify clearing optional color to nil removes the key cleanly
        let clearColorPatch = DomainWorkspaceMetadataPatch(color: .set(nil))
        let encodedClear = try JSONEncoder().encode(clearColorPatch)
        XCTAssertEqual(try JSONDecoder().decode(DomainWorkspaceMetadataPatch.self, from: encodedClear), clearColorPatch)

        let cleared = await authority.execute(.init(
            operationID: UUID(),
            origin: .appPresentation(windowID: 1),
            command: .updateWorkspaceMetadata(workspaceID: initialDoc.workspaceID, patch: clearColorPatch)
        ))
        XCTAssertEqual(cleared.disposition, .applied)
        XCTAssertNil(cleared.workspace?.document.metadata.color)
        let clearedDisk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: initialDoc.fileURL)) as? [String: Any])
        XCTAssertNil(clearedDisk["color"])
    }

    func testConcurrentTabMutationAndMetadataPatchProduceZeroRevisionConflicts() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let workspaceID = UUID()
        let tab1ID = UUID()
        let tab2ID = UUID()

        let initialDoc = try fixture.document(
            workspaceID: workspaceID,
            name: "Shared Workspace",
            composeTabs: [
                ["id": tab1ID.uuidString, "name": "Tab 1", "promptText": "Initial prompt"]
            ]
        )
        let created = await authority.execute(.init(
            operationID: UUID(),
            origin: .appPresentation(windowID: 1),
            command: .createWorkspace(initialDoc)
        ))
        XCTAssertEqual(created.disposition, .applied)

        // Window 2 commits a tab edit (advancing the workspace working revision)
        let tabEditedDoc = try fixture.document(
            workspaceID: workspaceID,
            name: "Shared Workspace",
            composeTabs: [
                ["id": tab1ID.uuidString, "name": "Tab 1", "promptText": "Edited by Window 2"],
                ["id": tab2ID.uuidString, "name": "Tab 2", "promptText": "Added by Window 2"]
            ]
        )
        let tabMutation = await authority.execute(.init(
            operationID: UUID(),
            expectedWorkspaceRevision: created.after?.workingRevision,
            origin: .appPresentation(windowID: 2),
            command: .replaceWorkingDocument(tabEditedDoc)
        ))
        XCTAssertEqual(tabMutation.disposition, .applied)

        // Window 1 submits a metadata patch without rebasing its stale view of tabs:
        // must succeed with ZERO revision conflict and preserve Window 2's tabs!
        let metadataOutcome = await authority.execute(.init(
            operationID: UUID(),
            origin: .appPresentation(windowID: 1),
            command: .updateWorkspaceMetadata(
                workspaceID: workspaceID,
                patch: DomainWorkspaceMetadataPatch(
                    name: .set("Renamed by Window 1"),
                    color: .set("blue"),
                    expectedCompatibleNames: ["Shared Workspace", "Renamed by Window 1"],
                    expectedCompatibleColors: [nil, "blue"]
                )
            )
        ))
        XCTAssertEqual(metadataOutcome.disposition, .applied)
        XCTAssertNil(metadataOutcome.errorCode)
        let saved = try XCTUnwrap(metadataOutcome.workspace)
        XCTAssertNil(saved.revisions.dirtyRevision)
        XCTAssertEqual(saved.document.metadata.name, "Renamed by Window 1")
        XCTAssertEqual(saved.document.metadata.color, "blue")
        XCTAssertEqual(saved.document.metadata.contexts.count, 2)
        XCTAssertEqual(Set(saved.document.metadata.contexts.map(\.identity.contextID)), [tab1ID, tab2ID])

        let diskObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: initialDoc.fileURL)) as? [String: Any])
        let diskTabs = try XCTUnwrap(diskObject["composeTabs"] as? [[String: Any]])
        XCTAssertEqual(diskTabs.count, 2)
        XCTAssertEqual(diskTabs[0]["promptText"] as? String, "Edited by Window 2")
        XCTAssertEqual(diskTabs[1]["promptText"] as? String, "Added by Window 2")
    }

    func testMetadataPatchPreconditionsRejectStaleOrDisallowedTargets() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let authority = fixture.authority()

        let systemDoc = try fixture.document(name: "System", isSystemWorkspace: true)
        _ = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(systemDoc)))

        let systemColorOutcome = await authority.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .updateWorkspaceMetadata(
                workspaceID: systemDoc.workspaceID,
                patch: DomainWorkspaceMetadataPatch(color: .set("red"), rejectSystemWorkspace: true)
            )
        ))
        XCTAssertEqual(systemColorOutcome.disposition, .conflict)
        XCTAssertEqual(systemColorOutcome.diagnostic, "metadata_patch_rejected_system_workspace")
        let systemSnapshot = await authority.canonicalWorkspaceSnapshot(systemDoc.workspaceID)
        XCTAssertNil(systemSnapshot?.document.metadata.color)

        let consolidatedTarget = UUID()
        let consolidatedDoc = try fixture.document(name: "Retired", consolidatedIntoWorkspaceID: consolidatedTarget)
        _ = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(consolidatedDoc)))

        let consolidatedColorOutcome = await authority.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .updateWorkspaceMetadata(
                workspaceID: consolidatedDoc.workspaceID,
                patch: DomainWorkspaceMetadataPatch(color: .set("green"), rejectConsolidatedRecoveryCopy: true)
            )
        ))
        XCTAssertEqual(consolidatedColorOutcome.disposition, .conflict)
        XCTAssertEqual(consolidatedColorOutcome.diagnostic, "metadata_patch_rejected_consolidated_workspace")

        let ordinaryDoc = try fixture.document(name: "Peer Renamed", color: "purple")
        _ = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(ordinaryDoc)))

        let staleRename = await authority.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .updateWorkspaceMetadata(
                workspaceID: ordinaryDoc.workspaceID,
                patch: DomainWorkspaceMetadataPatch(
                    name: .set("Stale Name"),
                    expectedCompatibleNames: ["Old Name", "Stale Name"]
                )
            )
        ))
        XCTAssertEqual(staleRename.disposition, .conflict)
        XCTAssertEqual(staleRename.diagnostic, "metadata_patch_incompatible_name")

        let staleColor = await authority.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .updateWorkspaceMetadata(
                workspaceID: ordinaryDoc.workspaceID,
                patch: DomainWorkspaceMetadataPatch(
                    color: .set("teal"),
                    expectedCompatibleColors: [nil, "teal"]
                )
            )
        ))
        XCTAssertEqual(staleColor.disposition, .conflict)
        XCTAssertEqual(staleColor.diagnostic, "metadata_patch_incompatible_color")

        let lifecycleMismatch = await authority.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .updateWorkspaceMetadata(
                workspaceID: ordinaryDoc.workspaceID,
                patch: DomainWorkspaceMetadataPatch(
                    isHiddenInMenus: .set(true),
                    expectedConsolidatedIntoWorkspaceID: .set(UUID())
                )
            )
        ))
        XCTAssertEqual(lifecycleMismatch.disposition, .conflict)
        XCTAssertEqual(lifecycleMismatch.diagnostic, "metadata_patch_consolidation_lifecycle_mismatch")
    }

    func testFastCatalogSummaryLoads125WorkspacesUnder50MillisecondsAndSelfHealsOnExternalEdit() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let writer = fixture.authority()

        // Create 125 workspaces with substantial multi-tab/prompt payloads (~10+ KB each)
        let payloadChunk = String(repeating: "Large workspace prompt context payload line.\n", count: 160)
        var createdIDs: [UUID] = []
        createdIDs.reserveCapacity(125)
        var targetID: UUID!
        var targetURL: URL!

        for index in 0 ..< 125 {
            let id = UUID()
            let tabs: [[String: Any]] = (0 ..< 3).map { tabIndex in
                [
                    "id": UUID().uuidString,
                    "name": "Tab \(tabIndex)",
                    "promptText": "Workspace \(index) tab \(tabIndex)\n\(payloadChunk)",
                    "selectedPaths": ["/tmp/project-\(index)/Sources/File\(tabIndex).swift"]
                ]
            }
            let doc = try fixture.document(
                workspaceID: id,
                name: String(format: "Workspace %03d", index),
                repoPaths: ["/tmp/project-\(index)"],
                color: index.isMultiple(of: 2) ? "teal" : "blue",
                isHiddenInMenus: index == 124,
                isSavedWorkspace: index < 100,
                composeTabs: tabs
            )
            let created = await writer.execute(.init(
                operationID: UUID(),
                origin: .standalone,
                command: .createWorkspace(doc)
            ))
            XCTAssertEqual(created.disposition, .applied)
            createdIDs.append(id)
            if index == 42 {
                targetID = id
                targetURL = doc.fileURL
            }
        }

        // Cold authority reads fast catalog summary WITHOUT bootstrapping full documents
        let cold = fixture.authority()
        let clock = ContinuousClock()
        let start = clock.now
        let summary = await cold.fastCatalogSummarySnapshot()
        let elapsed = clock.now - start
        let elapsedMS = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        print("Fast catalog summary load for 125 workspaces: \(String(format: "%.2f", elapsedMS)) ms")

        XCTAssertFalse(summary.isBootstrapped, "Fast summary must not force full-document bootstrap")
        XCTAssertEqual(summary.entries.count, 125)
        XCTAssertEqual(Set(summary.entries.map(\.workspaceID)), Set(createdIDs))
        let entry42 = try XCTUnwrap(summary.entries.first { $0.workspaceID == targetID })
        XCTAssertEqual(entry42.name, "Workspace 042")
        XCTAssertEqual(entry42.color, "teal")
        XCTAssertEqual(entry42.repoPaths, ["/tmp/project-42"])
        XCTAssertEqual(entry42.isSavedWorkspace, true)
        XCTAssertLessThan(elapsed, .milliseconds(50), "125-workspace warm catalog load exceeded 50 ms budget (\(elapsedMS) ms)")

        // Externally modify workspace 42 on disk and verify stat() invalidates ONLY the changed entry and self-heals
        var editedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: targetURL)) as? [String: Any])
        editedJSON["name"] = "Externally Renamed 042"
        editedJSON["color"] = "amber"
        let editedBytes = try JSONSerialization.data(withJSONObject: editedJSON, options: [.sortedKeys])
        try editedBytes.write(to: targetURL, options: .atomic)

        let afterExternalEdit = await fixture.authority().fastCatalogSummarySnapshot()
        XCTAssertEqual(afterExternalEdit.entries.count, 125)
        let refreshed42 = try XCTUnwrap(afterExternalEdit.entries.first { $0.workspaceID == targetID })
        XCTAssertEqual(refreshed42.name, "Externally Renamed 042")
        XCTAssertEqual(refreshed42.color, "amber")

        // Corrupt the cache sidecar and verify automatic self-healing
        let cacheURL = fixture.root
            .appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: "catalog-patch-tests"))
            .appendingPathComponent("workspace-catalog-cache.json")
        try Data("not valid json".utf8).write(to: cacheURL)
        let healed = await fixture.authority().fastCatalogSummarySnapshot()
        XCTAssertEqual(healed.entries.count, 125)
        XCTAssertEqual(healed.entries.first { $0.workspaceID == targetID }?.name, "Externally Renamed 042")
    }

    func testDomainWorkspaceStoreHeadlessMetadataHelpersAndRuntimeShutdownHooks() async throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }

        let runtime = MCPDomainRuntime(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone,
                profileIdentifier: "headless-metadata-hook-tests",
                storageDirectory: fixture.root,
                workspaceStorageDirectory: fixture.workspacesRoot,
                eventDirectory: fixture.root.appendingPathComponent("Events", isDirectory: true),
                temporaryDirectory: fixture.root.appendingPathComponent("Tmp", isDirectory: true)
            )
        )
        try await runtime.start()

        let doc = try fixture.document(name: "Headless Project", isSavedWorkspace: false)
        let created = await runtime.workspaceStore.execute(
            DomainWorkspaceCommandEnvelope(
                operationID: UUID(),
                origin: .standalone,
                command: .createWorkspace(doc)
            )
        )
        XCTAssertEqual(created.disposition, .applied)

        let renamed = await runtime.workspaceStore.renameWorkspace(workspaceID: doc.workspaceID, newName: "Headless Renamed")
        XCTAssertEqual(renamed.disposition, .applied)
        let colored = await runtime.workspaceStore.setWorkspaceColor(workspaceID: doc.workspaceID, colorRawValue: "teal")
        XCTAssertEqual(colored.disposition, .applied)
        let saved = await runtime.workspaceStore.setWorkspaceLibraryMembership(workspaceID: doc.workspaceID, saved: true)
        XCTAssertEqual(saved.disposition, .applied)
        let hidden = await runtime.workspaceStore.setWorkspaceHiddenInMenus(workspaceID: doc.workspaceID, hidden: true)
        XCTAssertEqual(hidden.disposition, .applied)
        let touchedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let touched = await runtime.workspaceStore.touchWorkspaceLastUsed(workspaceID: doc.workspaceID, date: touchedAt)
        XCTAssertEqual(touched.disposition, .applied)

        let summary = await runtime.workspaceStore.catalogSummarySnapshot()
        let entry = try XCTUnwrap(summary.entries.first { $0.workspaceID == doc.workspaceID })
        XCTAssertEqual(entry.name, "Headless Renamed")
        XCTAssertEqual(entry.color, "teal")
        XCTAssertEqual(entry.isSavedWorkspace, true)
        XCTAssertTrue(entry.isHiddenInMenus)
        XCTAssertEqual(entry.lastUsed.timeIntervalSince1970, touchedAt.timeIntervalSince1970, accuracy: 1.0)

        actor HookRecorder {
            var events: [String] = []
            func record(_ label: String) {
                events.append(label)
            }
        }
        let recorder = HookRecorder()
        _ = runtime.registerShutdownHook { await recorder.record("active") }
        let removedID = runtime.registerShutdownHook { await recorder.record("unregistered") }
        runtime.unregisterShutdownHook(removedID)

        _ = await runtime.shutdown()
        let recorded = await recorder.events
        XCTAssertEqual(recorded, ["active"])
    }

    func testAgentTabCreationPatchPreservesOpaqueFieldsAndMatchesColdDecodeDigests() throws {
        let workspaceID = UUID()
        let existingTabID = UUID()
        let siblingTabID = UUID()
        let draftTabID = UUID()
        let existingSessionID = UUID()
        let draftSessionID = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspaceID).json")
        let sibling: [String: Any] = [
            "id": siblingTabID.uuidString,
            "name": "Sibling",
            "opaqueSibling": ["nested": [1, 2, 3]] as [String: Any]
        ]
        let existingTab: [String: Any] = [
            "id": existingTabID.uuidString,
            "name": "T124",
            "isForegroundAgentDraft": true,
            "isPinned": true,
            "opaqueTarget": "keep-me"
        ]
        let baseRaw: [String: Any] = [
            "id": workspaceID.uuidString,
            "name": "Large Workspace",
            "futureRoot": ["v": 99],
            "composeTabs": [sibling, existingTab]
        ]
        let baseBytes = try JSONSerialization.data(withJSONObject: baseRaw, options: [.sortedKeys])
        let base = try DomainWorkspaceDocument.decode(documentBytes: baseBytes, fileURL: url)
        _ = base.contextDigests() // Warm digest cache for incremental propagation.

        // 1. Binding an existing unbound tab preserves opaque fields and matches cold-decoded digests.
        let modified = Date(timeIntervalSinceReferenceDate: 820_105_751.167298)
        let bound = try base.patchingAgentTabCreation(
            contextID: existingTabID,
            sessionID: existingSessionID,
            modified: modified
        )
        XCTAssertEqual(bound.metadata.contexts.map(\.identity.contextID), [siblingTabID, existingTabID])
        XCTAssertEqual(bound.metadata.contexts[1].activeAgentSessionID, existingSessionID)
        XCTAssertEqual(
            bound.metadata.agentIdentityClaims.first { $0.tabID == existingTabID }?.activeAgentSessionID,
            existingSessionID
        )
        XCTAssertEqual(
            bound.metadata.agentIdentityClaims.first { $0.tabID == existingTabID }?.isPinned,
            true
        )
        let boundJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bound.documentBytes) as? [String: Any])
        XCTAssertEqual((boundJSON["futureRoot"] as? [String: Int])?["v"], 99)
        let boundTabs = try XCTUnwrap(boundJSON["composeTabs"] as? [[String: Any]])
        XCTAssertEqual(boundTabs[1]["opaqueTarget"] as? String, "keep-me")
        XCTAssertEqual(boundTabs[1]["activeAgentSessionID"] as? String, existingSessionID.uuidString)

        let incrementalBoundDigests = bound.contextDigests()
        #if DEBUG
            DomainContextCacheDiagnosticsForTesting.reset()
        #endif
        let coldBound = try DomainWorkspaceDocument.decode(documentBytes: bound.documentBytes, fileURL: url)
        XCTAssertEqual(incrementalBoundDigests, coldBound.contextDigests())
        XCTAssertEqual(bound.metadata, coldBound.metadata)

        // Already-bound tab and duplicate session ID are rejected.
        XCTAssertThrowsError(try bound.patchingAgentTabCreation(
            contextID: existingTabID, sessionID: UUID(), modified: modified
        ))
        XCTAssertThrowsError(try bound.patchingAgentTabCreation(
            contextID: siblingTabID, sessionID: existingSessionID, modified: modified
        ))

        // 2. Appending a new foreground draft tab works and matches cold decode.
        _ = bound.contextDigests()
        let draftPayload: [String: Any] = [
            "id": draftTabID.uuidString,
            "name": "T125",
            "isForegroundAgentDraft": true,
            "isPinned": false,
            "promptText": "hello"
        ]
        let draftBytes = try JSONSerialization.data(withJSONObject: draftPayload, options: [.sortedKeys])
        let inserted = try bound.patchingAgentTabCreation(
            contextID: draftTabID,
            sessionID: draftSessionID,
            modified: modified,
            insertingDraftJSON: draftBytes
        )
        XCTAssertEqual(inserted.metadata.contexts.map(\.identity.contextID), [siblingTabID, existingTabID, draftTabID])
        XCTAssertEqual(inserted.metadata.contexts[2].activeAgentSessionID, draftSessionID)
        XCTAssertEqual(inserted.metadata.contexts[2].name, "T125")
        let incrementalInsertedDigests = inserted.contextDigests()
        #if DEBUG
            DomainContextCacheDiagnosticsForTesting.reset()
        #endif
        let coldInserted = try DomainWorkspaceDocument.decode(documentBytes: inserted.documentBytes, fileURL: url)
        XCTAssertEqual(incrementalInsertedDigests, coldInserted.contextDigests())
        XCTAssertEqual(inserted.metadata, coldInserted.metadata)

        // 3. Stashed-tab collision is refused without modifying the document.
        var collidingRaw = baseRaw
        collidingRaw["stashedTabs"] = [["tab": existingTab]]
        let colliding = try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: collidingRaw),
            fileURL: url
        )
        XCTAssertThrowsError(try colliding.patchingAgentTabCreation(
            contextID: existingTabID, sessionID: UUID(), modified: modified
        ))
    }

    #if DEBUG
        func testAgentTabCreationAndNamePatchesUpdateDigestCacheIncrementallyWithoutReExtractingAllTabs() async throws {
            let savedLimits = DomainContextCacheDiagnosticsForTesting.limits()
            DomainContextCacheDiagnosticsForTesting.reset()
            defer {
                DomainContextCacheDiagnosticsForTesting.setLimits(savedLimits)
                DomainContextCacheDiagnosticsForTesting.reset()
            }
            let fixture = try CatalogFixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let targetTabID = UUID()
            let sessionID = UUID()
            var tabs: [[String: Any]] = (0 ..< 64).map { index in
                ["id": UUID().uuidString, "name": "Tab \(index)", "promptText": "body-\(index)"]
            }
            tabs.append(["id": targetTabID.uuidString, "name": "T125", "isForegroundAgentDraft": true])
            let initial = try fixture.document(name: "Big Workspace", composeTabs: tabs)
            let created = await authority.execute(.init(
                operationID: UUID(), origin: .standalone, command: .createWorkspace(initial)
            ))
            XCTAssertEqual(created.disposition, .applied)

            // Warm cache established by createWorkspace; incremental patches + working commits
            // must not trigger any additional full-workspace digest table extractions.
            let extractionsBefore = DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions
            let bound = try initial.patchingAgentTabCreation(
                contextID: targetTabID, sessionID: sessionID, modified: Date()
            )
            let working = await authority.execute(.init(
                operationID: UUID(),
                expectedWorkspaceRevision: created.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(bound)
            ))
            XCTAssertEqual(working.disposition, .applied)
            XCTAssertEqual(
                DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions,
                extractionsBefore,
                "Single-tab creation patch + working commit must reuse incremental digests without re-hashing every tab"
            )

            let renamed = try bound.patchingAgentTabName(
                "Named Tab", contextID: targetTabID, sessionID: sessionID, modified: Date()
            )
            let workingRename = await authority.execute(.init(
                operationID: UUID(),
                expectedWorkspaceRevision: working.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(renamed)
            ))
            XCTAssertEqual(workingRename.disposition, .applied)
            XCTAssertEqual(
                DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions,
                extractionsBefore,
                "Single-tab title patch + working commit must reuse incremental digests without re-hashing every tab"
            )
        }

        func testInProcessSaveAndWorkingCommitDoNotTimeoutAndDoNotBlockUnrelatedWorkspace() async throws {
            let fixture = try CatalogFixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let tabAID = UUID()
            let tabBID = UUID()
            let docA = try fixture.document(
                name: "Workspace A",
                composeTabs: [["id": tabAID.uuidString, "name": "T1"]]
            )
            let docB = try fixture.document(
                name: "Workspace B",
                composeTabs: [["id": tabBID.uuidString, "name": "T1"]]
            )
            let createdA = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(docA)))
            let createdB = await authority.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(docB)))
            XCTAssertEqual(createdA.disposition, .applied)
            XCTAssertEqual(createdB.disposition, .applied)

            // Make Workspace A dirty so saveWorkspace performs a real persistSavedBlocking call.
            let dirtyA = try fixture.document(
                workspaceID: docA.workspaceID,
                name: "Workspace A",
                currentPromptText: "dirty",
                composeTabs: [["id": tabAID.uuidString, "name": "T1"]]
            )
            let dirtyOutcomeA = await authority.execute(.init(
                operationID: UUID(),
                expectedWorkspaceRevision: createdA.after?.workingRevision,
                origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(dirtyA)
            ))
            XCTAssertEqual(dirtyOutcomeA.disposition, .applied)
            let dirtyRevisionA = try XCTUnwrap(dirtyOutcomeA.after?.workingRevision)

            let enteredSaveLock = DispatchSemaphore(value: 0)
            let releaseSaveLock = DispatchSemaphore(value: 0)
            let targetWorkspaceA = docA.workspaceID
            DomainPersistenceLockHooksForTesting.setInsideSavedWorkspaceLock { workspaceID in
                guard workspaceID == targetWorkspaceA else { return }
                enteredSaveLock.signal()
                releaseSaveLock.wait()
            }
            defer {
                DomainPersistenceLockHooksForTesting.setInsideSavedWorkspaceLock(nil)
                releaseSaveLock.signal()
            }

            let saveATask = Task {
                await authority.execute(.init(
                    operationID: UUID(),
                    expectedWorkspaceRevision: dirtyRevisionA,
                    origin: .appPresentation(windowID: 1),
                    command: .saveWorkspaceDocument(workspaceID: targetWorkspaceA)
                ))
            }

            // Wait until Workspace A's save holds workspace-A.lock (and has released catalog.lock).
            let entered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: enteredSaveLock.wait(timeout: .now() + 5) == .success)
                }
            }
            XCTAssertTrue(entered, "Expected Workspace A save to enter its workspace lock")

            // 1. Unrelated Workspace B must commit immediately without blocking on Workspace A's lock.
            let boundB = try docB.patchingAgentTabCreation(
                contextID: tabBID, sessionID: UUID(), modified: Date()
            )
            let outcomeB = await authority.execute(.init(
                operationID: UUID(),
                expectedWorkspaceRevision: createdB.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(boundB)
            ))
            XCTAssertEqual(outcomeB.disposition, .applied)
            XCTAssertNil(outcomeB.errorCode)

            // 2. Same-workspace fail-closed first-send commit on Workspace A starts while saveA holds
            // workspace-A.lock; it must wait cooperatively and commit cleanly once saveA finishes.
            let boundA = try dirtyA.patchingAgentTabCreation(
                contextID: tabAID, sessionID: UUID(), modified: Date()
            )
            let workingATask = Task {
                await authority.execute(.init(
                    operationID: UUID(),
                    expectedWorkspaceRevision: dirtyRevisionA,
                    conflictRecoveryPolicy: .failClosed,
                    origin: .appPresentation(windowID: 1),
                    command: .replaceWorkingDocument(boundA)
                ))
            }

            // Give workingATask a brief yield to queue behind saveA's persistence gate, then release saveA.
            await Task.yield()
            releaseSaveLock.signal()

            let saveAOutcome = await saveATask.value
            let workingAOutcome = await workingATask.value
            XCTAssertEqual(saveAOutcome.disposition, .applied)
            XCTAssertEqual(workingAOutcome.disposition, .applied, "Concurrent in-process commit must not fail with lockTimedOut")
            XCTAssertNil(workingAOutcome.errorCode)
            XCTAssertEqual(workingAOutcome.after?.savedRevision, dirtyRevisionA)
            XCTAssertEqual(workingAOutcome.after?.workingRevision, dirtyRevisionA + 1)
        }
    #endif
}

private struct CatalogFixture {
    let root: URL
    let workspacesRoot: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DomainCatalogPatchTests-\(UUID().uuidString)", isDirectory: true)
        workspacesRoot = root.appendingPathComponent("Workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func authority() -> DomainWorkspaceContextAuthority {
        let configuration = DomainRuntimeConfiguration(
            mode: .app,
            profileIdentifier: "catalog-patch-tests",
            storageDirectory: root,
            workspaceStorageDirectory: workspacesRoot,
            eventDirectory: root.appendingPathComponent("Events", isDirectory: true),
            temporaryDirectory: root.appendingPathComponent("Tmp", isDirectory: true)
        )
        let identity = DomainRuntimeIdentity(
            runtimeID: UUID(),
            lifecycleGeneration: 1,
            processID: ProcessInfo.processInfo.processIdentifier,
            mode: .app,
            createdAt: Date()
        )
        let persistence = DomainPersistenceCoordinator(configuration: configuration, identity: identity)
        return DomainWorkspaceContextAuthority(
            identity: identity,
            persistence: persistence,
            metrics: DomainRuntimeMetricsSink { _ in }
        )
    }

    func document(
        workspaceID: UUID = UUID(),
        name: String,
        repoPaths: [String] = [],
        color: String? = nil,
        isSystemWorkspace: Bool = false,
        isHiddenInMenus: Bool = false,
        consolidatedIntoWorkspaceID: UUID? = nil,
        isSavedWorkspace: Bool? = true,
        currentPromptText: String = "",
        composeTabs: [[String: Any]] = [],
        stashedTabs: [[String: Any]] = []
    ) throws -> DomainWorkspaceDocument {
        let dir = workspacesRoot.appendingPathComponent(
            DomainWorkspaceStoragePath.directoryName(name: name, id: workspaceID),
            isDirectory: true
        )
        let fileURL = dir.appendingPathComponent("workspace.json")
        let now = Date().timeIntervalSinceReferenceDate
        var object: [String: Any] = [
            "id": workspaceID.uuidString,
            "schemaVersion": 1,
            "name": name,
            "repoPaths": repoPaths,
            "isSystemWorkspace": isSystemWorkspace,
            "isHiddenInMenus": isHiddenInMenus,
            "ephemeralFlag": false,
            "dateModified": now,
            "lastUsed": now,
            "currentPromptText": currentPromptText,
            "composeTabs": composeTabs,
            "stashedTabs": stashedTabs
        ]
        if let color {
            object["color"] = color
        }
        if let consolidatedIntoWorkspaceID {
            object["consolidatedIntoWorkspaceID"] = consolidatedIntoWorkspaceID.uuidString
        }
        if let isSavedWorkspace {
            object["isSavedWorkspace"] = isSavedWorkspace
        }
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL)
    }
}
