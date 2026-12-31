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

    func testCachedAuthorityCannotProveAbsenceAfterAnotherWriterChangesMembership() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let missing = try await fixture.seedMissing()
        let reader = fixture.store()
        let before = await reader.snapshot()
        let original = await reader.unavailableWorkspacesAreProvenAbsent([missing.workspaceID])
        XCTAssertTrue(original)

        let added = try fixture.document()
        let outcome = await fixture.store().execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(added)))
        XCTAssertEqual(outcome.disposition, .applied)
        let stale = await reader.snapshot()
        XCTAssertEqual(stale.catalogRevision, before.catalogRevision)
        let cached = await reader.unavailableWorkspacesAreProvenAbsent([missing.workspaceID])
        XCTAssertFalse(cached)

        let fresh = fixture.store()
        let latest = await fresh.snapshot()
        XCTAssertGreaterThan(latest.catalogRevision, before.catalogRevision)
        XCTAssertEqual(latest.workspaces.map(\.document.workspaceID), [added.workspaceID])
        let proven = await fresh.unavailableWorkspacesAreProvenAbsent([missing.workspaceID])
        XCTAssertTrue(proven)
    }

    func testRestoredCatalogCannotHideADeletionFromTheCachedReader() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let missing = try await fixture.seedMissing()
        let document = try fixture.document()
        let writer = fixture.store()
        let created = await writer.execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        let reader = fixture.store()
        _ = await reader.snapshot()
        let before = await reader.unavailableWorkspacesAreProvenAbsent([missing.workspaceID])
        XCTAssertTrue(before)
        let original = try Data(contentsOf: fixture.catalog)
        let deleted = await writer.execute(.init(
            operationID: UUID(), expectedWorkspaceRevision: created.after?.workingRevision,
            origin: .appPresentation(windowID: 1), command: .deleteWorkspace(workspaceID: document.workspaceID)
        ))
        XCTAssertEqual(deleted.disposition, .applied)
        let catalog = try fixture.json(fixture.catalog)
        let tombstones = try XCTUnwrap(catalog["deletions"] as? [[String: Any]])
        XCTAssertEqual(tombstones.count, 1)
        try original.write(to: fixture.catalog)
        let sidecar = fixture.runtime.appendingPathComponent("deletion-tombstones/\(document.workspaceID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        let sidecarOnly = await reader.unavailableWorkspacesAreProvenAbsent([missing.workspaceID])
        XCTAssertFalse(sidecarOnly)

        try FileManager.default.removeItem(at: sidecar)
        var restored = try fixture.json(fixture.catalog)
        restored["deletions"] = tombstones
        try JSONSerialization.data(withJSONObject: restored).write(to: fixture.catalog)
        let catalogOnly = await reader.unavailableWorkspacesAreProvenAbsent([missing.workspaceID])
        XCTAssertFalse(catalogOnly)
    }

    func testChangedCatalogRegistrationIsRejectedEvenAtTheSameRevision() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let reader = fixture.store()
        _ = await reader.snapshot()
        var catalog = try fixture.json(fixture.catalog)
        var entries = try XCTUnwrap(catalog["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        entries[0]["fileURL"] = try fixture.document().fileURL.absoluteString
        catalog["entries"] = entries
        try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.catalog)
        let proven = await reader.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(proven)
    }

    func testJournalProbeRejectsSearchOnlyDirectoryAndLinkedRuntimeAncestor() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let reader = fixture.store()
        _ = await reader.snapshot()
        let fm = FileManager.default
        try fm.removeItem(at: fixture.journal(document))
        let directory = fixture.journal(document).deletingLastPathComponent()
        if geteuid() != 0 {
            XCTAssertEqual(chmod(directory.path, 0o100), 0)
            let searchOnly = await reader.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
            XCTAssertEqual(chmod(directory.path, 0o700), 0)
            XCTAssertFalse(searchOnly)
        }
        let accessible = await reader.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertTrue(accessible)

        for ancestor in [fixture.runtime, fixture.runtime.deletingLastPathComponent()] {
            let alternate = fixture.root.appendingPathComponent("renamed-runtime", isDirectory: true)
            try fm.moveItem(at: ancestor, to: alternate)
            try fm.createSymbolicLink(at: ancestor, withDestinationURL: alternate)
            let linked = await reader.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
            XCTAssertFalse(linked, ancestor.path)
            try fm.removeItem(at: ancestor)
            try fm.moveItem(at: alternate, to: ancestor)
        }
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
            ("workingDocumentDigest", document.contentDigest),
            ("pendingSave", ["operationID": UUID().uuidString, "documentDigest": document.contentDigest]),
            ("revisions", dirty),
            ("revisions", unequal),
            ("version", 2), // v2 requires a payload and cannot prove a clean document.
            ("version", DomainWorkingJournal.schemaVersion + 1),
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

        func canProveMissingParent(_ url: URL) async -> Bool {
            let candidate = DomainPersistenceBootstrap.UnavailableWorkspace(
                workspaceID: UUID(), fileURL: url, reason: "workspace_document_unavailable", fileMetadata: .missing
            )
            return await persistence.unavailableDocumentsAreProvenAbsent(
                [candidate], catalogRevision: snapshot.catalogRevision, registrations: [document.workspaceID: document.fileURL]
            )
        }
        let ordinary = await canProveMissingParent(document.fileURL)
        XCTAssertTrue(ordinary)

        // Direct paths targeting protected release roots (default or custom) must still fail closed.
        let releaseDoc = releaseStateRoot.appendingPathComponent("Workspaces/gone/workspace.json")
        let customReleaseDoc = customReleaseRoot.appendingPathComponent("gone/workspace.json")
        for protectedURL in [releaseDoc, customReleaseDoc] {
            XCTAssertThrowsError(try policy.validateReadOnlyNonReleasePath(protectedURL)) { error in
                XCTAssertTrue(String(describing: error).contains("releaseAlias"), "\(error)")
            }
            let result = await canProveMissingParent(protectedURL)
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
        let liveAliasedResult = await canProveMissingParent(liveAliasedDoc)
        XCTAssertFalse(liveAliasedResult)

        // Dangling symlinks targeting a protected release root are also blocked by the lstat walk.
        let danglingAlias = fixture.root.appendingPathComponent("alias-dangling-custom-release")
        try fm.createSymbolicLink(at: danglingAlias, withDestinationURL: customReleaseRoot)
        let danglingAliasedDoc = danglingAlias.appendingPathComponent("gone/workspace.json")
        let danglingAliasedResult = await canProveMissingParent(danglingAliasedDoc)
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
        try FileManager.default.createDirectory(at: fixture.storage, withIntermediateDirectories: true)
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

    func testReloadDoesNotCacheTransientJournalReadFailure() async throws {
        try XCTSkipIf(geteuid() == 0, "Root can read mode 000 files")
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedDocument()
        let journal = fixture.journal(document)
        let persistence = fixture.persistence()
        XCTAssertEqual(chmod(journal.path, 0), 0)
        defer { _ = chmod(journal.path, 0o600) }

        let unreadable = await persistence.reloadWorkspaceIfChanged(
            workspaceID: document.workspaceID, fileURL: document.fileURL, unchangedStamp: nil
        )
        guard case let .loaded(degraded, stamp) = unreadable else {
            return XCTFail("The valid saved document should allow degraded reads")
        }
        XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "working_journal_decode_failed"))
        XCTAssertNil(stamp, "An I/O error is not evidence that decoding the same bytes will fail")

        XCTAssertEqual(chmod(journal.path, 0o600), 0)
        let recovered = await persistence.reloadWorkspaceIfChanged(
            workspaceID: document.workspaceID, fileURL: document.fileURL, unchangedStamp: stamp
        )
        XCTAssertEqual(recovered.workspace?.health, .writable)
        XCTAssertEqual(recovered.workspace?.document.contentDigest, document.contentDigest)
    }

    func testReloadSkipsStableCorruptJournalAndDetectsJournalOnlyRepair() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedDocument()
        let journal = fixture.journal(document)
        let original = try Data(contentsOf: journal)
        let persistence = fixture.persistence()
        try Data("bad journal".utf8).write(to: journal)

        let broken = await persistence.reloadWorkspaceIfChanged(
            workspaceID: document.workspaceID, fileURL: document.fileURL, unchangedStamp: nil
        )
        guard case let .loaded(degraded, stamp?) = broken else {
            return XCTFail("A malformed journal should allow a stable read-only result")
        }
        XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "working_journal_decode_failed"))
        let unchanged = await persistence.reloadWorkspaceIfChanged(
            workspaceID: document.workspaceID, fileURL: document.fileURL, unchangedStamp: stamp
        )
        guard case .unchanged = unchanged else { return XCTFail("Repeated a deterministic decode failure") }

        try original.write(to: journal, options: .atomic)
        let repaired = await persistence.reloadWorkspaceIfChanged(
            workspaceID: document.workspaceID, fileURL: document.fileURL, unchangedStamp: stamp
        )
        XCTAssertEqual(repaired.workspace?.health, .writable)
        XCTAssertEqual(repaired.workspace?.document.contentDigest, document.contentDigest)
    }

    func testReloadWorkspaceIfChangedSkipsRedecodeWhenUnchangedAndRecoversOnFileRepair() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let missing = try await fixture.seedMissing()
        let persistence = fixture.persistence()

        let first = await persistence.reloadWorkspaceIfChanged(
            workspaceID: missing.workspaceID,
            fileURL: missing.fileURL,
            unchangedStamp: nil
        )
        guard case let .unavailable(stamp?) = first else {
            return XCTFail("Expected unavailable workspace with reload stamp, got \(first)")
        }

        // Repeating the poll with unchanged files on disk must short-circuit before decoding the journal.
        let repeatPoll = await persistence.reloadWorkspaceIfChanged(
            workspaceID: missing.workspaceID,
            fileURL: missing.fileURL,
            unchangedStamp: stamp
        )
        guard case .unchanged = repeatPoll else {
            return XCTFail("Expected .unchanged when workspace/journal/revision metadata did not change")
        }

        // Restoring the missing workspace document invalidates the stamp and recovers immediately.
        try FileManager.default.createDirectory(
            at: missing.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try missing.documentBytes.write(to: missing.fileURL)
        let recovered = await persistence.reloadWorkspaceIfChanged(
            workspaceID: missing.workspaceID,
            fileURL: missing.fileURL,
            unchangedStamp: stamp
        )
        guard case let .loaded(workspace, _) = recovered else {
            return XCTFail("Expected restored workspace to reload after file repair, got \(recovered)")
        }
        XCTAssertTrue(workspace.health.acceptsMutations)
        XCTAssertEqual(workspace.document.workspaceID, missing.workspaceID)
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

    func seedDocument() async throws -> DomainWorkspaceDocument {
        let document = try document()
        let created = await store().execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        return document
    }

    func seedMissing() async throws -> DomainWorkspaceDocument {
        let document = try await seedDocument()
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
