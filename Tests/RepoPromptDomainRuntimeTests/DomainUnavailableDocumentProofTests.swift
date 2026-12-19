import Darwin
import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainUnavailableDocumentProofTests: XCTestCase {
    func testProofIsReadOnlyAndGatedCreationRetainsUnavailableCatalogEntries() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let first = try await fixture.seedMissing()
        let second = try await fixture.seedMissing()
        let ids: Set<UUID> = [first.workspaceID, second.workspaceID]
        try FileManager.default.removeItem(at: fixture.journal(second))
        let store = fixture.store()
        let cold = await store.unavailableWorkspacesAreProvenAbsent(ids)
        XCTAssertFalse(cold)
        let before = await store.snapshot()
        XCTAssertEqual(before.unavailableWorkspaceIDs, ids)
        let catalog = try Data(contentsOf: fixture.catalog)
        let journal = try Data(contentsOf: fixture.journal(first))
        let proven = await store.unavailableWorkspacesAreProvenAbsent(ids)
        XCTAssertTrue(proven)
        let after = await store.snapshot()
        XCTAssertEqual(after.publicationSequence, before.publicationSequence)
        XCTAssertEqual(after.unavailableWorkspaceIDs, ids)
        XCTAssertEqual(try Data(contentsOf: fixture.catalog), catalog)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(first)), journal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal(second).path))
        for document in [first, second] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: document.fileURL.deletingLastPathComponent().path))
        }

        let added = try fixture.document()
        let created = await store.createAgentWorkspace(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(added))) {
            await store.unavailableWorkspacesAreProvenAbsent(ids)
        }
        XCTAssertEqual(created.disposition, .applied)
        let restarted = await fixture.store().snapshot()
        XCTAssertEqual(restarted.unavailableWorkspaceIDs, ids)
        XCTAssertEqual(restarted.workspaces.map(\.document.workspaceID), [added.workspaceID])
        let live = await store.snapshot()
        XCTAssertEqual(live.unavailableWorkspaceIDs, ids)
        let loaded = await store.unavailableWorkspacesAreProvenAbsent([added.workspaceID])
        XCTAssertFalse(loaded)
    }

    func testProofRequiresCurrentUnavailableIDsAndWritableHealth() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        let empty = await store.unavailableWorkspacesAreProvenAbsent([])
        XCTAssertTrue(empty)
        _ = await store.snapshot()
        let unknown = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID, UUID()])
        XCTAssertFalse(unknown)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        }.value
        XCTAssertFalse(cancelled)
        var catalog = try fixture.json(fixture.catalog)
        catalog["version"] = 2
        try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.catalog)
        _ = await store.reloadExternalChanges()
        let snapshot = await store.snapshot()
        XCTAssertFalse(snapshot.health.acceptsMutations)
        XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [document.workspaceID])
        let degraded = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(degraded)
    }

    func testExistingParentMalformedAndUnreadableDocumentsBlockProof() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        _ = await store.snapshot()
        try FileManager.default.createDirectory(at: document.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let emptyParent = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(emptyParent)
        try Data("{".utf8).write(to: document.fileURL)
        let malformed = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(malformed)
        try document.documentBytes.write(to: document.fileURL)
        XCTAssertEqual(chmod(document.fileURL.path, 0), 0)
        let unreadable = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(unreadable)
    }

    func testDanglingParentAncestorAndInaccessibleDirectoryBlockProof() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        _ = await store.snapshot()
        let parent = document.fileURL.deletingLastPathComponent()
        let ancestor = parent.deletingLastPathComponent()
        let missing = fixture.root.appendingPathComponent("missing")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: parent, withDestinationURL: missing)
        let linkedParent = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(linkedParent)
        try fm.removeItem(at: ancestor)
        try fm.createSymbolicLink(at: ancestor, withDestinationURL: missing)
        let linkedAncestor = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(linkedAncestor)
        try fm.removeItem(at: ancestor)
        try fm.createDirectory(at: ancestor, withIntermediateDirectories: false)
        try XCTSkipIf(geteuid() == 0, "Root can traverse mode 000 directories")
        XCTAssertEqual(chmod(ancestor.path, 0), 0)
        defer { _ = chmod(ancestor.path, 0o700) }
        let denied = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(denied)
    }

    func testJournalMustBeAbsentOrCleanCurrentAndMatching() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        _ = await store.snapshot()
        let url = fixture.journal(document)
        let clean = try fixture.json(url)
        let revisions = try XCTUnwrap(clean["revisions"] as? [String: Any])
        var dirty = revisions
        dirty["dirtyRevision"] = 1
        var unequal = revisions
        unequal["workingRevision"] = try XCTUnwrap(revisions["savedRevision"] as? Int) + 1
        let changes: [(String, Any)] = [
            ("workingDocument", document.documentBytes.base64EncodedString()),
            ("pendingSave", ["operationID": UUID().uuidString, "documentDigest": document.contentDigest]),
            ("revisions", dirty),
            ("revisions", unequal),
            ("version", 2),
            ("workspaceID", UUID().uuidString),
            ("fileURL", try fixture.document().fileURL.absoluteString)
        ]
        for (key, value) in changes {
            var changed = clean
            changed[key] = value
            let bytes = try JSONSerialization.data(withJSONObject: changed)
            _ = try JSONDecoder().decode(DomainWorkingJournal.self, from: bytes)
            try bytes.write(to: url)
            let proven = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
            XCTAssertFalse(proven, key)
        }
        try Data("{".utf8).write(to: url)
        let corrupt = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(corrupt)
        try FileManager.default.removeItem(at: url)
        let target = fixture.root.appendingPathComponent("linked-journal")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let dangling = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(dangling)
        try JSONSerialization.data(withJSONObject: clean).write(to: target)
        let linked = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(linked)
    }

    func testDebugMetadataPolicyAdmitsMissingTempDocumentAndBlocksProtectedReleaseRoots() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let fm = FileManager.default
        let home = fixture.root.appendingPathComponent("home", isDirectory: true)
        let debugAppSupport = home.appendingPathComponent("Library/Application Support/RepoPrompt CE Debug", isDirectory: true)
        let debugWorkspaces = debugAppSupport.appendingPathComponent("Workspaces", isDirectory: true)
        let releaseStateRoot = home.appendingPathComponent("Library/Application Support/RepoPrompt CE", isDirectory: true)
        let customReleaseRoot = fixture.root.appendingPathComponent("release-custom", isDirectory: true)
        try fm.createDirectory(at: debugWorkspaces, withIntermediateDirectories: true)

        let document = try fixture.document()
        let seedStore = fixture.store(storage: debugAppSupport, workspaceStorage: debugWorkspaces)
        let created = await seedStore.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        try fm.removeItem(at: document.fileURL.deletingLastPathComponent())

        let debugConfig = fixture.configuration(
            storage: debugAppSupport,
            workspaceStorage: debugWorkspaces,
            homeDirectory: home,
            admittedRoots: [debugAppSupport, debugWorkspaces],
            releaseCustomStorageRoots: [customReleaseRoot]
        )
        let policy = try XCTUnwrap(debugConfig.metadataPathPolicy)
        // Real reads/writes still enforce outsideOwnedRoot on temporary paths.
        XCTAssertThrowsError(try policy.validate(document.fileURL)) { error in
            XCTAssertTrue(String(describing: error).contains("outsideOwnedRoot"), "\(error)")
        }

        let persistence = DomainPersistenceCoordinator(configuration: debugConfig, identity: fixture.identity)
        let store = DomainWorkspaceStore(authority: .init(identity: fixture.identity, persistence: persistence, metrics: .disabled))
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [document.workspaceID])
        let proven = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertTrue(proven)

        // Direct paths targeting protected release roots (default or custom) must still fail closed.
        let releaseDoc = releaseStateRoot.appendingPathComponent("Workspaces/gone/workspace.json")
        let customReleaseDoc = customReleaseRoot.appendingPathComponent("gone/workspace.json")
        for protectedURL in [releaseDoc, customReleaseDoc] {
            XCTAssertThrowsError(try policy.validateReadOnlyNonReleasePath(protectedURL)) { error in
                XCTAssertTrue(String(describing: error).contains("releaseAlias"), "\(error)")
            }
            let result = await persistence.unavailableDocumentsAreProvenAbsent([.init(
                workspaceID: UUID(), fileURL: protectedURL, reason: "workspace_document_unavailable", fileMetadata: .missing
            )])
            XCTAssertFalse(result, protectedURL.path)
        }

        // Symlinks under temp pointing into a protected release root (live or dangling) must fail closed.
        try fm.createDirectory(at: releaseStateRoot, withIntermediateDirectories: true)
        let liveAlias = fixture.root.appendingPathComponent("alias-live-release")
        try fm.createSymbolicLink(at: liveAlias, withDestinationURL: releaseStateRoot)
        let liveAliasedDoc = liveAlias.appendingPathComponent("gone/workspace.json")
        XCTAssertThrowsError(try policy.validateReadOnlyNonReleasePath(liveAliasedDoc)) { error in
            XCTAssertTrue(String(describing: error).contains("releaseAlias"), "\(error)")
        }
        let liveAliasedResult = await persistence.unavailableDocumentsAreProvenAbsent([.init(
            workspaceID: UUID(), fileURL: liveAliasedDoc, reason: "workspace_document_unavailable", fileMetadata: .missing
        )])
        XCTAssertFalse(liveAliasedResult)

        // Dangling symlinks targeting a protected release root are also blocked by the lstat walk.
        let danglingAlias = fixture.root.appendingPathComponent("alias-dangling-custom-release")
        try fm.createSymbolicLink(at: danglingAlias, withDestinationURL: customReleaseRoot)
        let danglingAliasedDoc = danglingAlias.appendingPathComponent("gone/workspace.json")
        let danglingAliasedResult = await persistence.unavailableDocumentsAreProvenAbsent([.init(
            workspaceID: UUID(), fileURL: danglingAliasedDoc, reason: "workspace_document_unavailable", fileMetadata: .missing
        )])
        XCTAssertFalse(danglingAliasedResult)
    }

    func testAbsentJournalDirectoryFallsBackToRuntimeRootAndFailsClosedOnInvalidState() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let fm = FileManager.default
        let document = try await fixture.seedMissing()
        let journalDir = fixture.runtime.appendingPathComponent("working-journals", isDirectory: true)
        try fm.removeItem(at: journalDir)
        XCTAssertFalse(fm.fileExists(atPath: journalDir.path))

        let store = fixture.store()
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [document.workspaceID])
        XCTAssertFalse(fm.fileExists(atPath: journalDir.path))

        let provenWithoutJournalDir = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertTrue(provenWithoutJournalDir)
        XCTAssertFalse(fm.fileExists(atPath: journalDir.path))

        // Legacy profile where even runtimeRoot has not been created yet falls back to storageDirectory.
        let legacyFixture = ProofFixture()
        defer { legacyFixture.remove() }
        try fm.createDirectory(at: legacyFixture.storage, withIntermediateDirectories: true)
        let legacyMissingDoc = legacyFixture.root.appendingPathComponent("legacy-gone/workspace.json")
        let legacyProven = await legacyFixture.persistence().unavailableDocumentsAreProvenAbsent([.init(
            workspaceID: UUID(), fileURL: legacyMissingDoc, reason: "workspace_document_unavailable", fileMetadata: .missing
        )])
        XCTAssertTrue(legacyProven)
        XCTAssertFalse(fm.fileExists(atPath: legacyFixture.runtime.path))

        // Missing storageDirectory must fail closed even if a separate workspaceStorageDirectory exists.
        let unmountedFixture = ProofFixture()
        defer { unmountedFixture.remove() }
        let separateWorkspaceRoot = unmountedFixture.root.appendingPathComponent("custom-workspaces", isDirectory: true)
        try fm.createDirectory(at: separateWorkspaceRoot, withIntermediateDirectories: true)
        let unmountedPersistence = unmountedFixture.persistence(workspaceStorage: separateWorkspaceRoot)
        let unmountedDoc = unmountedFixture.root.appendingPathComponent("unmounted-gone/workspace.json")
        let unmountedResult = await unmountedPersistence.unavailableDocumentsAreProvenAbsent([.init(
            workspaceID: UUID(), fileURL: unmountedDoc, reason: "workspace_document_unavailable", fileMetadata: .missing
        )])
        XCTAssertFalse(unmountedResult)

        // Regular file at working-journals/ must fail closed.
        try Data("not-a-dir".utf8).write(to: journalDir)
        let fileJournalDir = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(fileJournalDir)
        try fm.removeItem(at: journalDir)

        // Symlink at working-journals/ (dangling or to real dir) must fail closed.
        let realTarget = fixture.root.appendingPathComponent("real-journals", isDirectory: true)
        try fm.createSymbolicLink(at: journalDir, withDestinationURL: realTarget)
        let danglingJournalLink = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(danglingJournalLink)
        try fm.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let liveJournalLink = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(liveJournalLink)
        try fm.removeItem(at: journalDir)

        // Search-only (0o100: hits access(R_OK | X_OK)) and mode-000 (EACCES) runtimeRoot must fail closed.
        try XCTSkipIf(geteuid() == 0, "Root can traverse mode 000/100 directories")
        defer { _ = chmod(fixture.runtime.path, 0o700) }
        XCTAssertEqual(chmod(fixture.runtime.path, 0o100), 0)
        let searchOnlyRuntimeRoot = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(searchOnlyRuntimeRoot)
        XCTAssertEqual(chmod(fixture.runtime.path, 0), 0)
        let deniedRuntimeRoot = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(deniedRuntimeRoot)
    }

    func testOnlyLocalAbsoluteTemporaryURLsQualify() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        _ = try await fixture.seedMissing()
        let persistence = fixture.persistence()
        let unique = UUID().uuidString
        var roots = ["/tmp", "/private/tmp"]
        // /var/folders itself may be searchable but not readable. Probe below the existing fixture instead.
        let parent = fixture.root.path
        let alias = parent.hasPrefix("/private/") ? String(parent.dropFirst("/private".count)) : parent
        if alias.hasPrefix("/var/folders/") {
            roots += [alias, "/private" + alias]
        }
        for root in roots {
            let url = URL(fileURLWithPath: "\(root)/\(unique)/gone/workspace.json", isDirectory: false)
            let result = await persistence.unavailableDocumentsAreProvenAbsent([.init(
                workspaceID: UUID(), fileURL: url, reason: "workspace_document_unavailable", fileMetadata: .missing
            )])
            XCTAssertTrue(result, root)
        }
        // A single batch spanning multiple temporary roots (and repeated roots) reuses cached root checks.
        let multiRootBatch: [DomainPersistenceBootstrap.UnavailableWorkspace] = (roots + roots).enumerated().map { index, root in
            let url = URL(fileURLWithPath: "\(root)/\(unique)-batch-\(index)/gone/workspace.json", isDirectory: false)
            return .init(workspaceID: UUID(), fileURL: url, reason: "workspace_document_unavailable", fileMetadata: .missing)
        }
        let multiRootResult = await persistence.unavailableDocumentsAreProvenAbsent(multiRootBatch)
        XCTAssertTrue(multiRootResult)
        for raw in [
            "file:///Volumes/\(unique)/gone/workspace.json", "file://server/tmp/\(unique)/workspace.json",
            "file:tmp/\(unique)/workspace.json", "file:///tmp/\(unique)/../gone/workspace.json",
            "file:///tmp/\(unique)%00/workspace.json", "file:///tmp/\(unique)/workspace.json?query"
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            let result = await persistence.unavailableDocumentsAreProvenAbsent([.init(
                workspaceID: UUID(), fileURL: url, reason: "workspace_document_unavailable", fileMetadata: .missing
            )])
            XCTAssertFalse(result, raw)
        }
    }
}

private struct ProofFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Proof Tests-\(UUID())", isDirectory: true)
    let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .app, createdAt: Date())
    var storage: URL { root.appendingPathComponent("storage", isDirectory: true) }
    var runtime: URL { storage.appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: "proof")) }
    var catalog: URL { runtime.appendingPathComponent("workspace-catalog.json") }

    func journal(_ document: DomainWorkspaceDocument) -> URL {
        runtime.appendingPathComponent("working-journals/\(document.workspaceID.uuidString).json")
    }

    func configuration(
        storage: URL? = nil,
        workspaceStorage: URL? = nil,
        homeDirectory: URL? = nil,
        admittedRoots: [URL]? = nil,
        releaseCustomStorageRoots: [URL] = []
    ) -> DomainRuntimeConfiguration {
        let storageDir = storage ?? self.storage
        return DomainRuntimeConfiguration(
            mode: .app, profileIdentifier: "proof", storageDirectory: storageDir,
            workspaceStorageDirectory: workspaceStorage ?? storageDir.appendingPathComponent("Workspaces", isDirectory: true),
            eventDirectory: root.appendingPathComponent("events"), temporaryDirectory: root,
            externalReloadInterval: nil,
            metadataPathPolicy: admittedRoots.map { roots in
                .init(
                    locations: .init(
                        identity: .repoPromptCE(.debug),
                        homeDirectory: homeDirectory ?? root,
                        releaseCustomStorageRoots: releaseCustomStorageRoots
                    ),
                    roots: roots
                )
            }
        )
    }

    func persistence(
        storage: URL? = nil,
        workspaceStorage: URL? = nil
    ) -> DomainPersistenceCoordinator {
        .init(
            configuration: configuration(
                storage: storage,
                workspaceStorage: workspaceStorage
            ),
            identity: identity
        )
    }

    func store(
        storage: URL? = nil,
        workspaceStorage: URL? = nil
    ) -> DomainWorkspaceStore {
        .init(authority: .init(
            identity: identity,
            persistence: persistence(storage: storage, workspaceStorage: workspaceStorage),
            metrics: .disabled
        ))
    }

    func document() throws -> DomainWorkspaceDocument {
        let id = UUID()
        return try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: ["id": id.uuidString, "name": "Proof", "repoPaths": []] as [String: Any]),
            fileURL: root.appendingPathComponent("documents/\(id.uuidString)/workspace.json")
        )
    }

    func seedMissing() async throws -> DomainWorkspaceDocument {
        let document = try document()
        let created = await store().execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        try FileManager.default.removeItem(at: document.fileURL.deletingLastPathComponent())
        return document
    }

    func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
