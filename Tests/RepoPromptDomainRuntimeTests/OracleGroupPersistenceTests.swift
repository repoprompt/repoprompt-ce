import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class OracleGroupPersistenceTests: XCTestCase {
    func testPreparedArtifactGroupColdLoadsThroughEveryMemberAndCommitsTerminalCAS() async throws {
        let fixture = makeStore(profile: "prepared-terminal")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let artifact = Data("exact frozen context".utf8)
        let artifactID = try await fixture.store.storeArtifact(artifact)
        let prepared = try makeGroup(count: 5, seed: "cold", artifactID: artifactID)
        try await fixture.store.create(prepared)

        let coldStore = DomainOracleConversationStore(
            persistence: fixture.persistence,
            identity: makeIdentity()
        )
        for member in prepared.members {
            let loaded = try await coldStore.load(
                member: OracleMemberLookup(publicChatID: member.publicChatID),
                owner: prepared.owner
            )
            XCTAssertEqual(loaded, prepared)
        }
        let loadedArtifact = try await coldStore.loadArtifact(id: artifactID)
        XCTAssertEqual(loadedArtifact, artifact)

        let terminal = try terminalDocument(from: prepared)
        try await coldStore.save(terminal, expectedRevision: prepared.revision)
        let terminalSnapshot = try await coldStore.load(
            groupID: prepared.group.id,
            owner: prepared.owner
        )
        let loadedTerminal = try XCTUnwrap(terminalSnapshot)
        XCTAssertEqual(loadedTerminal.turns.last?.state, .terminal)
        XCTAssertEqual(loadedTerminal.turns.last?.results.count, 5)
        XCTAssertEqual(loadedTerminal.turns.last?.status, .completed)
        XCTAssertEqual(loadedTerminal.turns.last?.warnings, [])

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await coldStore.save(terminal, expectedRevision: prepared.revision)
        } verify: {
            XCTAssertEqual(
                $0 as? OraclePersistenceError,
                .revisionConflict(expected: prepared.revision, actual: terminal.revision)
            )
        }
    }

    func testDirectHeadlessUUIDAliasIsNotVisibleToAppTab() async throws {
        let fixture = makeStore(profile: "uuid-alias-owner")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let directOwner = try OracleConversationOwner(kind: "direct-headless", identifier: "fixture")
        let appOwner = try OracleConversationOwner.appTab(workspaceID: UUID(), tabID: UUID())
        let aliases = [UUID().uuidString, UUID().uuidString]
        let group = try makeGroup(count: 2, seed: "uuid-alias", owner: directOwner, aliases: aliases)
        try await fixture.store.create(group)

        let lookup = try OracleMemberLookup(publicChatID: aliases[0])
        let directMatch = try await fixture.store.load(member: lookup, owner: directOwner)
        let appMatch = try await fixture.store.load(member: lookup, owner: appOwner)
        XCTAssertEqual(directMatch, group)
        XCTAssertNil(appMatch)
    }

    func testPartialFailureRoundTripRetainsCanonicalOutcome() async throws {
        let fixture = makeStore(profile: "partial-round-trip")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let prepared = try makeGroup(count: 3, seed: "partial")
        try await fixture.store.create(prepared)
        let results = try prepared.members.map { member in
            switch member.laneID.index {
            case 0:
                try OracleLaneResult(
                    laneIndex: 0,
                    chatID: member.publicChatID,
                    providerID: member.model.providerID,
                    modelID: member.model.modelID,
                    status: .completed,
                    response: "primary response"
                )
            case 1:
                try OracleLaneResult(
                    laneIndex: 1,
                    chatID: member.publicChatID,
                    providerID: member.model.providerID,
                    modelID: member.model.modelID,
                    status: .failed,
                    error: OracleLaneError(
                        code: "provider_error",
                        message: "provider failed",
                        partialResponse: "partial response"
                    )
                )
            default:
                try OracleLaneResult(
                    laneIndex: 2,
                    chatID: member.publicChatID,
                    providerID: member.model.providerID,
                    modelID: member.model.modelID,
                    status: .cancelled,
                    error: OracleLaneError(code: "cancelled", message: "cancelled")
                )
            }
        }
        let warning = OracleGroupWarning(code: "lane_failures", message: "Two lanes did not complete")
        let result = try OracleGroupResult(
            groupID: prepared.group.id,
            status: .partialFailure,
            oracleResults: results,
            warnings: [warning]
        )
        let terminal = try prepared.settling(result)
        try await fixture.store.save(terminal, expectedRevision: prepared.revision)

        let loadedDocument = try await fixture.store.load(
            groupID: prepared.group.id,
            owner: prepared.owner
        )
        let loaded = try XCTUnwrap(loadedDocument)
        let turn = try XCTUnwrap(loaded.turns.last)
        XCTAssertEqual(turn.status, .partialFailure)
        XCTAssertEqual(turn.warnings, [warning])
        XCTAssertEqual(turn.results, results)
    }

    func testPreparedAndTerminalOutcomeShapeValidation() async throws {
        let fixture = makeStore(profile: "outcome-validation")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let prepared = try makeGroup(count: 2, seed: "invalid-shapes")
        let sourceTurn = try XCTUnwrap(prepared.turns.last)
        let completedResults = try prepared.members.map { member in
            try OracleLaneResult(
                laneIndex: member.laneID.index,
                chatID: member.publicChatID,
                providerID: member.model.providerID,
                modelID: member.model.modelID,
                status: .completed,
                response: "response-\(member.laneID.index)"
            )
        }
        let warning = OracleGroupWarning(code: "lane_failures", message: "One lane did not complete")
        let invalidPreparedTurn = OracleTurnRecord(
            id: sourceTurn.id,
            input: sourceTurn.input,
            state: .prepared,
            startedAt: sourceTurn.startedAt,
            status: .partialFailure,
            warnings: [warning],
            results: completedResults
        )
        let invalidPrepared = try replacingLastTurn(in: prepared, with: invalidPreparedTurn)
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.create(invalidPrepared)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("invalid_prepared_turn"))
        }

        try await fixture.store.create(prepared)
        let missingStatusTurn = OracleTurnRecord(
            id: sourceTurn.id,
            input: sourceTurn.input,
            state: .terminal,
            startedAt: sourceTurn.startedAt,
            finishedAt: sourceTurn.startedAt.addingTimeInterval(1),
            results: completedResults
        )
        let missingStatus = try replacingLastTurn(
            in: prepared,
            with: missingStatusTurn,
            revision: prepared.revision + 1
        )
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.save(missingStatus, expectedRevision: prepared.revision)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("invalid_terminal_turn"))
        }

        var mismatchedResults = completedResults
        mismatchedResults[1] = try OracleLaneResult(
            laneIndex: 1,
            chatID: prepared.members[1].publicChatID,
            providerID: prepared.members[1].model.providerID,
            modelID: prepared.members[1].model.modelID,
            status: .failed,
            error: OracleLaneError(code: "provider_error", message: "failed")
        )
        let mismatchedTurn = OracleTurnRecord(
            id: sourceTurn.id,
            input: sourceTurn.input,
            state: .terminal,
            startedAt: sourceTurn.startedAt,
            finishedAt: sourceTurn.startedAt.addingTimeInterval(1),
            status: .completed,
            results: mismatchedResults
        )
        let mismatched = try replacingLastTurn(
            in: prepared,
            with: mismatchedTurn,
            revision: prepared.revision + 1
        )
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.save(mismatched, expectedRevision: prepared.revision)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("invalid_terminal_outcome"))
        }
    }

    func testSchemaVersionOneGroupLoadsAsCurrentAndUpgradesOnMutation() async throws {
        let fixture = makeStore(profile: "schema-version")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let prepared = try makeGroup(count: 2, seed: "schema")
        try await fixture.store.create(prepared)
        let terminal = try terminalDocument(from: prepared)
        try await fixture.store.save(terminal, expectedRevision: prepared.revision)

        let groupURL = fixture.persistence.oracleStorageRoot
            .appendingPathComponent("groups", isDirectory: true)
            .appendingPathComponent("\(prepared.group.id.rawValue.uuidString).json")
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: groupURL)) as? [String: Any]
        )
        object["schemaVersion"] = 1
        var turns = try XCTUnwrap(object["turns"] as? [[String: Any]])
        for index in turns.indices {
            turns[index].removeValue(forKey: "status")
            turns[index].removeValue(forKey: "warnings")
        }
        object["turns"] = turns
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: groupURL)

        let loadedDocument = try await fixture.store.load(groupID: prepared.group.id, owner: prepared.owner)
        let loaded = try XCTUnwrap(loadedDocument)
        XCTAssertEqual(loaded.schemaVersion, OracleGroupDocument.currentSchemaVersion)
        XCTAssertEqual(loaded.turns.last?.status, .completed)
        XCTAssertEqual(loaded.turns.last?.results.map(\.elapsedSeconds), [0.625, 1.625])
        XCTAssertEqual(loaded.turns.last?.results.map(\.assistantReplyID), terminal.turns.last?.results.map(\.assistantReplyID))
        XCTAssertEqual(loaded.turns.last?.results.first?.assistantReplyID, UUID(uuidString: "A460C1D9-38BA-4A84-B3FE-1967EF8111A8"))

        try await fixture.store.rename(
            groupID: loaded.group.id,
            owner: loaded.owner,
            name: "Migrated",
            expectedRevision: loaded.revision
        )
        let upgraded = try JSONDecoder().decode(OracleGroupDocument.self, from: Data(contentsOf: groupURL))
        XCTAssertEqual(upgraded.schemaVersion, OracleGroupDocument.currentSchemaVersion)
        XCTAssertEqual(upgraded.name, "Migrated")
    }

    func testFutureGroupSchemaIsRejected() async throws {
        let fixture = makeStore(profile: "future-schema")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let current = try makeGroup(count: 2, seed: "future-schema")
        let future = try OracleGroupDocument(
            schemaVersion: OracleGroupDocument.currentSchemaVersion + 1,
            group: current.group,
            owner: current.owner,
            name: current.name,
            revision: current.revision,
            createdAt: current.createdAt,
            updatedAt: current.updatedAt,
            roster: current.roster,
            members: current.members,
            turns: current.turns
        )

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.create(future)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .futureSchema(3))
        }
    }

    func testInterruptedAggregatePublicationRecoversDocumentAndCompleteIndex() async throws {
        let fixture = makeStore(profile: "recovery")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let interrupter = OneShotPersistenceInterrupter()
        let interruptedStore = DomainOracleConversationStore(
            persistence: fixture.persistence,
            identity: makeIdentity(),
            mutationObserver: { phase in try interrupter.observe(phase) }
        )
        let prepared = try makeGroup(count: 2, seed: "recover")

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await interruptedStore.create(prepared)
        } verify: { _ in }

        let recoveredStore = DomainOracleConversationStore(
            persistence: fixture.persistence,
            identity: makeIdentity()
        )
        let loaded = try await recoveredStore.load(
            member: OracleMemberLookup(publicChatID: prepared.members[1].publicChatID),
            owner: prepared.owner
        )
        XCTAssertEqual(loaded, prepared)
        let recoverable = try await recoveredStore.recoverPreparedGroups(owner: prepared.owner)
        XCTAssertTrue(recoverable.contains { $0.group.id == prepared.group.id })
    }

    func testTerminalPublicationIntentRejectsPreparedAndWrongRevision() throws {
        let prepared = try makeGroup(count: 2, seed: "intent-validation")
        let terminal = try terminalDocument(from: prepared)

        XCTAssertThrowsError(
            try OracleTerminalPublicationIntent(
                terminal: prepared,
                expectedRevision: prepared.revision - 1
            )
        ) {
            XCTAssertEqual($0 as? OracleGroupContractError, .invalidTerminalPublicationIntent)
        }
        XCTAssertThrowsError(
            try OracleTerminalPublicationIntent(
                terminal: terminal,
                expectedRevision: prepared.revision + 1
            )
        ) {
            XCTAssertEqual($0 as? OracleGroupContractError, .invalidTerminalPublicationIntent)
        }
    }

    func testStagedTerminalPublicationColdRecoversExactOutcomeBeforePreparedRecovery() async throws {
        let fixture = makeStore(profile: "terminal-publication-cold-recovery")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let prepared = try makeGroup(count: 2, seed: "terminal-publication-cold-recovery")
        try await fixture.store.create(prepared)
        let terminal = try terminalDocument(from: prepared)
        let intent = try OracleTerminalPublicationIntent(
            terminal: terminal,
            expectedRevision: prepared.revision
        )

        try await fixture.store.stageTerminalPublication(intent)

        let groupURL = fixture.persistence.oracleStorageRoot
            .appendingPathComponent("groups", isDirectory: true)
            .appendingPathComponent("\(prepared.group.id.rawValue.uuidString).json")
        let onDiskBeforeRecovery = try JSONDecoder().decode(
            OracleGroupDocument.self,
            from: Data(contentsOf: groupURL)
        )
        XCTAssertEqual(onDiskBeforeRecovery, prepared)
        let transactionsURL = fixture.persistence.oracleStorageRoot
            .appendingPathComponent("transactions", isDirectory: true)
        let pendingJournals = try FileManager.default.contentsOfDirectory(
            at: transactionsURL,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        XCTAssertEqual(pendingJournals.count, 1)

        let coldStore = DomainOracleConversationStore(
            persistence: fixture.persistence,
            identity: makeIdentity()
        )
        let recoverable = try await coldStore.recoverPreparedGroups(owner: prepared.owner)
        XCTAssertFalse(recoverable.contains { $0.group.id == prepared.group.id })
        let recovered = try await coldStore.load(groupID: prepared.group.id, owner: prepared.owner)
        XCTAssertEqual(recovered, terminal)
    }

    func testTerminalPublicationJournalPersistedThrowStillColdRecoversExactOutcome() async throws {
        let fixture = makeStore(profile: "terminal-publication-observer-throw")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let prepared = try makeGroup(count: 2, seed: "terminal-publication-observer-throw")
        try await fixture.store.create(prepared)
        let terminal = try terminalDocument(from: prepared)
        let intent = try OracleTerminalPublicationIntent(
            terminal: terminal,
            expectedRevision: prepared.revision
        )
        let interrupter = OneShotPersistenceInterrupter()
        let interruptedStore = DomainOracleConversationStore(
            persistence: fixture.persistence,
            identity: makeIdentity(),
            mutationObserver: { phase in try interrupter.observe(phase) }
        )

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await interruptedStore.stageTerminalPublication(intent)
        } verify: { _ in }

        let coldStore = DomainOracleConversationStore(
            persistence: fixture.persistence,
            identity: makeIdentity()
        )
        let recovered = try await coldStore.load(groupID: prepared.group.id, owner: prepared.owner)
        XCTAssertEqual(recovered, terminal)
    }

    func testConflictingTerminalPublicationCannotReplaceCanonicalOutcome() async throws {
        let fixture = makeStore(profile: "terminal-publication-conflict")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let prepared = try makeGroup(count: 2, seed: "terminal-publication-conflict")
        try await fixture.store.create(prepared)
        let canonical = try terminalDocument(from: prepared)
        let canonicalIntent = try OracleTerminalPublicationIntent(
            terminal: canonical,
            expectedRevision: prepared.revision
        )
        try await fixture.store.stageTerminalPublication(canonicalIntent)
        _ = try await fixture.store.reconcileTerminalPublication(canonicalIntent)

        let replyID = UUID(uuidString: "A460C1D9-38BA-4A84-B3FE-1967EF8111A8")
        for (responsePrefix, elapsedSeconds, assistantReplyID) in [
            ("conflicting", 0.625, replyID),
            ("response", 2.5, replyID),
            ("response", 0.625, UUID(uuidString: "A460C1D9-38BA-4A84-B3FE-1967EF8111A9"))
        ] {
            let conflicting = try prepared.settling(
                completedResult(for: prepared, responsePrefix: responsePrefix, elapsedSeconds: elapsedSeconds, assistantReplyID: assistantReplyID),
                finishedAt: prepared.updatedAt.addingTimeInterval(1)
            )
            let conflictingIntent = try OracleTerminalPublicationIntent(
                terminal: conflicting,
                expectedRevision: prepared.revision
            )
            await XCTAssertOraclePersistenceThrowsErrorAsync {
                try await fixture.store.stageTerminalPublication(conflictingIntent)
            } verify: {
                XCTAssertEqual($0 as? OraclePersistenceError, .terminalPublicationMismatch)
            }
            let persisted = try await fixture.store.load(groupID: prepared.group.id, owner: prepared.owner)
            XCTAssertEqual(persisted, canonical)
        }
    }

    func testRenameDeleteAndRetentionOperateOnLogicalGroupsAndArtifacts() async throws {
        let fixture = makeStore(profile: "lifecycle")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try OracleConversationOwner(kind: "workspace", identifier: "lifecycle")
        var groups: [OracleGroupDocument] = []
        var artifactIDs: [String] = []
        for index in 0 ..< 3 {
            let artifactID = try await fixture.store.storeArtifact(Data("artifact-\(index)".utf8))
            artifactIDs.append(artifactID)
            let group = try makeGroup(
                count: index == 2 ? 5 : 2,
                seed: "group-\(index)",
                owner: owner,
                artifactID: artifactID,
                timestamp: Date(timeIntervalSince1970: TimeInterval(1000 + index))
            )
            groups.append(group)
            try await fixture.store.create(group)
        }

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.rename(
                groupID: groups[2].group.id,
                owner: owner,
                name: "Too early",
                expectedRevision: groups[2].revision
            )
        } verify: {
            XCTAssertEqual(
                $0 as? OraclePersistenceError,
                .invalidDocument("cannot_rename_prepared_group")
            )
        }
        groups[2] = try terminalDocument(from: groups[2])
        try await fixture.store.save(groups[2], expectedRevision: groups[2].revision - 1)

        try await fixture.store.rename(
            groupID: groups[2].group.id,
            owner: owner,
            name: "Renamed logical group",
            expectedRevision: groups[2].revision
        )
        let renamedSnapshot = try await fixture.store.load(groupID: groups[2].group.id, owner: owner)
        let renamed = try XCTUnwrap(renamedSnapshot)
        XCTAssertEqual(renamed.name, "Renamed logical group")
        XCTAssertEqual(renamed.revision, groups[2].revision + 1)

        let removed = try await fixture.store.retainMostRecentGroups(1, owner: owner)
        XCTAssertEqual(Set(removed), Set([groups[0].group.id, groups[1].group.id]))
        let retainedGroup = try await fixture.store.load(groupID: groups[2].group.id, owner: owner)
        XCTAssertNotNil(retainedGroup)
        for id in artifactIDs.prefix(2) {
            await XCTAssertOraclePersistenceThrowsErrorAsync { try await fixture.store.loadArtifact(id: id) } verify: {
                XCTAssertEqual($0 as? OraclePersistenceError, .artifactMissing(id))
            }
        }

        try await fixture.store.delete(
            groupID: groups[2].group.id,
            owner: owner,
            expectedRevision: renamed.revision
        )
        let deletedGroup = try await fixture.store.load(groupID: groups[2].group.id, owner: owner)
        XCTAssertNil(deletedGroup)
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadArtifact(id: artifactIDs[2])
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .artifactMissing(artifactIDs[2]))
        }
    }

    func testGroupDeletionRevalidatesBeforeCommittingRemoval() async throws {
        let fixture = makeStore(profile: "guarded-deletion")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try OracleConversationOwner(kind: "app-tab", identifier: "workspace:fixture:tab:open")
        let group = try makeGroup(count: 2, seed: "guarded", owner: owner)
        try await fixture.store.create(group)
        let refuse: @Sendable (OracleGroupDocument) throws -> Void = { _ in throw OracleGroupClaimError.conflict }
        for bulk in [false, true] {
            do {
                if bulk {
                    try await fixture.store.deleteAllGroups(ownerKind: owner.kind, identifierPrefix: "workspace:fixture:", validateDeletion: refuse)
                } else {
                    try await fixture.store.delete(groupID: group.group.id, owner: owner, expectedRevision: group.revision, validateDeletion: refuse)
                }
                XCTFail("Refusal did not protect the group")
            } catch OracleGroupClaimError.conflict {}
            let retained = try await fixture.store.load(groupID: group.group.id, owner: owner)
            XCTAssertEqual(retained?.revision, group.revision)
        }
    }

    func testDeleteAllGroupsRemovesOnlyTheRequestedOwnersGroups() async throws {
        let fixture = makeStore(profile: "delete-all")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try OracleConversationOwner(kind: "workspace", identifier: "delete-all")
        let otherOwner = try OracleConversationOwner(kind: "workspace", identifier: "retained")
        let owned = try makeGroup(count: 2, seed: "owned", owner: owner)
        let retained = try makeGroup(count: 2, seed: "retained", owner: otherOwner)
        try await fixture.store.create(owned)
        try await fixture.store.create(retained)

        try await fixture.store.deleteAllGroups(owner: owner)

        let deleted = try await fixture.store.load(groupID: owned.group.id, owner: owner)
        let remaining = try await fixture.store.load(groupID: retained.group.id, owner: otherOwner)
        XCTAssertNil(deleted)
        XCTAssertNotNil(remaining)

        let openTabOwner = try OracleConversationOwner(
            kind: "app-tab",
            identifier: "workspace:workspace-id:tab:open"
        )
        let closedTabOwner = try OracleConversationOwner(
            kind: "app-tab",
            identifier: "workspace:workspace-id:tab:closed"
        )
        let otherWorkspaceOwner = try OracleConversationOwner(
            kind: "app-tab",
            identifier: "workspace:other:tab:closed"
        )
        let openTab = try makeGroup(count: 2, seed: "open-tab", owner: openTabOwner)
        let closedTab = try makeGroup(count: 2, seed: "closed-tab", owner: closedTabOwner)
        let otherWorkspace = try makeGroup(count: 2, seed: "other-workspace", owner: otherWorkspaceOwner)
        try await fixture.store.create(openTab)
        try await fixture.store.create(closedTab)
        try await fixture.store.create(otherWorkspace)

        try await fixture.store.deleteAllGroups(
            ownerKind: "app-tab",
            identifierPrefix: "workspace:workspace-id:tab:"
        )

        let deletedOpenTab = try await fixture.store.load(groupID: openTab.group.id, owner: openTabOwner)
        let deletedClosedTab = try await fixture.store.load(groupID: closedTab.group.id, owner: closedTabOwner)
        let retainedOtherWorkspace = try await fixture.store.load(
            groupID: otherWorkspace.group.id,
            owner: otherWorkspaceOwner
        )
        XCTAssertNil(deletedOpenTab)
        XCTAssertNil(deletedClosedTab)
        XCTAssertNotNil(retainedOtherWorkspace)
    }

    func testDigestMismatchedArtifactFailsColdLoadClosed() async throws {
        let fixture = makeStore(profile: "digest-mismatch")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let artifactID = try await fixture.store.storeArtifact(Data("trusted".utf8))
        let group = try makeGroup(count: 2, seed: "digest", artifactID: artifactID)
        try await fixture.store.create(group)
        let artifactURL = fixture.persistence.oracleStorageRoot
            .appendingPathComponent("artifacts", isDirectory: true)
            .appendingPathComponent("\(artifactID).blob")
        try Data("tampered".utf8).write(to: artifactURL)

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            _ = try await fixture.store.load(groupID: group.group.id, owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .artifactDigestMismatch(artifactID))
        }
    }

    func testUnreferencedArtifactCleanupPreservesReferencedContent() async throws {
        let fixture = makeStore(profile: "artifact-cleanup")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let orphanID = try await fixture.store.storeArtifact(Data("orphan".utf8))
        try await fixture.store.removeArtifactIfUnreferenced(id: orphanID)
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadArtifact(id: orphanID)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .artifactMissing(orphanID))
        }

        let sharedData = Data("shared".utf8)
        let sharedID = try await fixture.store.storeArtifact(sharedData)
        let group = try makeGroup(count: 2, seed: "shared-artifact", artifactID: sharedID)
        try await fixture.store.create(group)
        try await fixture.store.removeArtifactIfUnreferenced(id: sharedID)
        let retainedData = try await fixture.store.loadArtifact(id: sharedID)
        XCTAssertEqual(retainedData, sharedData)
    }

    func testArtifactReservationPreventsConcurrentPublisherCleanup() async throws {
        let fixture = makeStore(profile: "artifact-reservations")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let data = Data("shared-unpublished".utf8)
        let first = try await fixture.store.reserveArtifact(data)
        let second = try await fixture.store.reserveArtifact(data)
        XCTAssertEqual(first.artifactID, second.artifactID)

        try await fixture.store.releaseArtifactReservation(first, removeIfUnreferenced: true)
        let retained = try await fixture.store.loadArtifact(id: second.artifactID)
        XCTAssertEqual(retained, data)

        try await fixture.store.releaseArtifactReservation(second, removeIfUnreferenced: true)
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadArtifact(id: second.artifactID)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .artifactMissing(second.artifactID))
        }
    }

    func testArtifactReservationSurvivesFinalGroupReferenceDeletion() async throws {
        let fixture = makeStore(profile: "reserved-deletion")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try OracleConversationOwner(kind: "workspace", identifier: "reserved-deletion")

        let groupData = Data("reserved-group".utf8)
        let groupReservation = try await fixture.store.reserveArtifact(groupData)
        let group = try makeGroup(
            count: 2,
            seed: "reserved-group",
            owner: owner,
            artifactID: groupReservation.artifactID
        )
        try await fixture.store.create(group)
        try await fixture.store.delete(
            groupID: group.group.id,
            owner: owner,
            expectedRevision: group.revision
        )
        let retainedGroupArtifact = try await fixture.store.loadArtifact(id: groupReservation.artifactID)
        XCTAssertEqual(retainedGroupArtifact, groupData)
        try await fixture.store.releaseArtifactReservation(groupReservation, removeIfUnreferenced: true)
    }

    func testDestructiveGroupOperationsRespectActiveClaim() async throws {
        let fixture = makeStore(profile: "claimed-deletion")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var group = try makeGroup(count: 2, seed: "claimed-deletion")
        try await fixture.store.create(group)
        group = try terminalDocument(from: group)
        try await fixture.store.save(group, expectedRevision: group.revision - 1)
        let claimManager = OracleGroupClaimManager(
            persistence: fixture.persistence,
            identity: makeIdentity()
        )
        let claim = try await claimManager.acquire(
            group: group,
            owner: group.owner,
            invocationID: UUID(),
            runID: UUID()
        )

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.rename(
                groupID: group.group.id,
                owner: group.owner,
                name: "Claimed rename",
                expectedRevision: group.revision
            )
        } verify: {
            XCTAssertEqual($0 as? OracleGroupClaimError, .conflict)
        }
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.delete(
                groupID: group.group.id,
                owner: group.owner,
                expectedRevision: group.revision
            )
        } verify: {
            XCTAssertEqual($0 as? OracleGroupClaimError, .conflict)
        }
        let retainedGroups = try await fixture.store.retainMostRecentGroups(0, owner: group.owner)
        XCTAssertEqual(retainedGroups, [])
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.deleteAllGroups(owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OracleGroupClaimError, .conflict)
        }
        let claimedGroup = try await fixture.store.load(groupID: group.group.id, owner: group.owner)
        XCTAssertNotNil(claimedGroup)

        claim.release()
        try await fixture.store.deleteAllGroups(owner: group.owner)
        let deletedGroup = try await fixture.store.load(groupID: group.group.id, owner: group.owner)
        XCTAssertNil(deletedGroup)
    }

    func testUnreadableGroupFailsRetentionClosedWithoutDeletingValidGroup() async throws {
        let fixture = makeStore(profile: "fail-closed")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let valid = try makeGroup(count: 2, seed: "valid")
        try await fixture.store.create(valid)
        let corruptURL = fixture.persistence.oracleStorageRoot
            .appendingPathComponent("groups", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString).json")
        try Data("not-json".utf8).write(to: corruptURL)

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            _ = try await fixture.store.retainMostRecentGroups(0, owner: valid.owner)
        } verify: { _ in }

        try FileManager.default.removeItem(at: corruptURL)
        let validAfterFailure = try await fixture.store.load(groupID: valid.group.id, owner: valid.owner)
        XCTAssertNotNil(validAfterFailure)
    }

    func testMismatchedGroupFilenameFailsClosedBeforeMutation() async throws {
        let fixture = makeStore(profile: "filename-identity")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let group = try makeGroup(count: 2, seed: "filename")
        try await fixture.store.create(group)
        let groupsDirectory = fixture.persistence.oracleStorageRoot
            .appendingPathComponent("groups", isDirectory: true)
        let canonical = groupsDirectory.appendingPathComponent("\(group.group.id.rawValue.uuidString).json")
        let spoofed = groupsDirectory.appendingPathComponent("\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: canonical, to: spoofed)

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            _ = try await fixture.store.retainMostRecentGroups(0, owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("group_filename_identity_mismatch"))
        }
        let loaded = try await fixture.store.load(groupID: group.group.id, owner: group.owner)
        XCTAssertEqual(loaded, group)
    }

    func testMissingMemberIndexFailsClosedWhenGroupsExist() async throws {
        let fixture = makeStore(profile: "missing-index")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let group = try makeGroup(count: 2, seed: "indexed")
        try await fixture.store.create(group)
        try FileManager.default.removeItem(
            at: fixture.persistence.oracleStorageRoot.appendingPathComponent("index.json")
        )

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.create(try makeGroup(count: 2, seed: "second"))
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("missing_member_index"))
        }
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            _ = try await fixture.store.load(groupID: group.group.id, owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("missing_member_index"))
        }
    }

    func testOrphanIndexFailsClosedWhenGroupsDirectoryIsMissing() async throws {
        let fixture = makeStore(profile: "orphan-index")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let group = try makeGroup(count: 2, seed: "orphaned")
        try await fixture.store.create(group)
        try FileManager.default.removeItem(
            at: fixture.persistence.oracleStorageRoot.appendingPathComponent("groups", isDirectory: true)
        )

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            _ = try await fixture.store.retainMostRecentGroups(0, owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("member_index_mismatch"))
        }
    }

    func testGroupDirectoryEnumerationFailureIsNotTreatedAsEmptyStore() async throws {
        let fixture = makeStore(profile: "enumeration-failure")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let group = try makeGroup(count: 2, seed: "enumeration")
        try await fixture.store.create(group)
        let storageRoot = fixture.persistence.oracleStorageRoot
        let groupsDirectory = storageRoot.appendingPathComponent("groups", isDirectory: true)
        try FileManager.default.removeItem(at: storageRoot.appendingPathComponent("index.json"))
        try FileManager.default.removeItem(at: groupsDirectory)
        try Data("not-a-directory".utf8).write(to: groupsDirectory)

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            _ = try await fixture.store.load(
                member: OracleMemberLookup(publicChatID: group.members[0].publicChatID),
                owner: group.owner
            )
        } verify: { _ in }
    }

    func testDebugRetentionSelectsHealthyReleaseGroupsAndReferencedArtifacts() async throws {
        let release = makeStore(profile: "release"), debug = makeStore(profile: "debug")
        defer {
            try? FileManager.default.removeItem(at: release.root)
            try? FileManager.default.removeItem(at: debug.root)
        }
        let releaseRoot = release.persistence.oracleStorageRoot, debugRoot = debug.persistence.oracleStorageRoot
        let artifact = Data("shared context".utf8)
        let artifactID = try await release.store.storeArtifact(artifact)
        let orphanID = try await release.store.storeArtifact(Data("orphan".utf8))
        let good = try makeGroup(count: 2, seed: "good", artifactID: artifactID)
        let bad = try makeGroup(count: 2, seed: "bad")
        let retained = try makeGroup(count: 2, seed: "debug")
        try await release.store.create(good)
        try await release.store.create(bad)
        try await debug.store.create(retained)
        let badURL = releaseRoot.appendingPathComponent("groups/\(bad.group.id.rawValue.uuidString).json")
        let badBytes = try Data(contentsOf: badURL)
        try Data("invalid".utf8).write(to: badURL)
        let goodURL = releaseRoot.appendingPathComponent("groups/\(good.group.id.rawValue.uuidString).json")
        let bytes = try Data(contentsOf: goodURL)
        let lowerURL = goodURL.deletingLastPathComponent().appendingPathComponent(goodURL.lastPathComponent.lowercased())
        try FileManager.default.moveItem(at: goodURL, to: lowerURL)
        let output = debug.root.appendingPathComponent("merged")
        let omissions = try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot, destination: output,
                                                         isRetained: { $0 == retained.owner }, checkCancellation: {})
        XCTAssertEqual(omissions.map(\.reason), ["invalid_release_group"])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("groups/\(good.group.id.rawValue.uuidString).json")), bytes)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("artifacts/\(artifactID).blob")), artifact)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("artifacts/\(orphanID).blob").path))
        XCTAssertEqual(try Data(contentsOf: badURL), Data("invalid".utf8))
        // Restore a healthy release store before deleting through its normal transaction.
        // Otherwise stale index entries reject the whole import and mask artifact retention.
        try badBytes.write(to: badURL)
        try FileManager.default.moveItem(at: lowerURL, to: goodURL)
        try await release.store.delete(groupID: good.group.id, owner: good.owner, expectedRevision: good.revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: goodURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("artifacts/\(artifactID).blob").path))
        let next = debug.root.appendingPathComponent("next")
        let nextOmissions = try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: output, destination: next,
                                                             isRetained: { $0 == retained.owner }, checkCancellation: {})
        XCTAssertTrue(nextOmissions.isEmpty, "Whole-release rejection must not mask the deletion case")
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.appendingPathComponent("groups/\(good.group.id.rawValue.uuidString).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.appendingPathComponent("artifacts/\(artifactID).blob").path))
        XCTAssertEqual(try Data(contentsOf: next.appendingPathComponent("groups/\(bad.group.id.rawValue.uuidString).json")), badBytes)
        let retainedRelative = "groups/\(retained.group.id.rawValue.uuidString).json"
        XCTAssertEqual(try Data(contentsOf: next.appendingPathComponent(retainedRelative)), try Data(contentsOf: debugRoot.appendingPathComponent(retainedRelative)))
    }

    func testDebugRetentionRecoversCapturedReleaseJournalBeforeRebuildingMemberIndex() async throws {
        let release = makeStore(profile: "release"), debug = makeStore(profile: "debug"), merged = makeStore(profile: "merged")
        defer {
            try? FileManager.default.removeItem(at: release.root)
            try? FileManager.default.removeItem(at: debug.root)
            try? FileManager.default.removeItem(at: merged.root)
        }
        let retained = try makeGroup(count: 2, seed: "retained-debug")
        let excluded = try makeGroup(count: 2, seed: "replaced-release", owner: retained.owner)
        let imported = try makeGroup(count: 2, seed: "pending-release")
        try await debug.store.create(retained)
        try await release.store.create(excluded)
        let interrupter = OneShotPersistenceInterrupter()
        let interrupted = DomainOracleConversationStore(
            persistence: release.persistence,
            identity: makeIdentity(),
            mutationObserver: { phase in try interrupter.observe(phase) }
        )
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await interrupted.create(imported)
        } verify: {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteUnknown)
        }
        let releaseRoot = release.persistence.oracleStorageRoot
        let indexURL = releaseRoot.appendingPathComponent("index.json")
        let indexBytes = try Data(contentsOf: indexURL)
        let journalURL = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: releaseRoot.appendingPathComponent("transactions"), includingPropertiesForKeys: nil
        ).first)
        let journalBytes = try Data(contentsOf: journalURL)
        let importedRelative = "groups/\(imported.group.id.rawValue.uuidString).json"
        XCTAssertFalse(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent(importedRelative).path))
        let capturedRelease = release.root.appendingPathComponent("captured-oracle")
        try FileManager.default.copyItem(at: releaseRoot, to: capturedRelease)
        let destination = merged.persistence.oracleStorageRoot
        let omissions = try OracleDebugRetention.combine(
            releaseRoot: capturedRelease, debugRoot: debug.persistence.oracleStorageRoot, destination: destination,
            isRetained: { $0 == retained.owner }, checkCancellation: {}
        )
        XCTAssertTrue(omissions.isEmpty)
        let journalRelative = "transactions/" + journalURL.lastPathComponent
        XCTAssertFalse(FileManager.default.fileExists(atPath: capturedRelease.appendingPathComponent(journalRelative).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent(journalRelative).path))
        let cold = DomainOracleConversationStore(persistence: merged.persistence, identity: makeIdentity())
        for group in [retained, imported] {
            for member in group.members {
                let loaded = try await cold.load(member: OracleMemberLookup(publicChatID: member.publicChatID), owner: group.owner)
                XCTAssertEqual(loaded, group)
            }
        }
        let absent = try await cold.load(groupID: excluded.group.id, owner: excluded.owner)
        XCTAssertNil(absent)
        for member in excluded.members {
            let absentMember = try await cold.load(member: OracleMemberLookup(publicChatID: member.publicChatID), owner: excluded.owner)
            XCTAssertNil(absentMember)
        }
        // Recovery changed only the disposable capture, not the original release input.
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        XCTAssertEqual(try Data(contentsOf: journalURL), journalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent(importedRelative).path))
    }

    func testDebugRetentionOmitsUnusableReleaseStoreButRejectsDebugDamageAndCancellation() async throws {
        let release = makeStore(profile: "release"), debug = makeStore(profile: "debug")
        defer {
            try? FileManager.default.removeItem(at: release.root)
            try? FileManager.default.removeItem(at: debug.root)
        }
        let retained = try makeGroup(count: 2, seed: "debug")
        let imported = try makeGroup(count: 2, seed: "release")
        try await debug.store.create(retained)
        try await release.store.create(imported)
        let releaseRoot = release.persistence.oracleStorageRoot, debugRoot = debug.persistence.oracleStorageRoot
        let indexURL = releaseRoot.appendingPathComponent("index.json")
        let originalIndex = try Data(contentsOf: indexURL)
        for path in ["index.json", "transactions/bad.json"] {
            let url = releaseRoot.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("invalid".utf8).write(to: url)
            let output = debug.root.appendingPathComponent(UUID().uuidString)
            let omissions = try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot, destination: output,
                                                             isRetained: { $0 == retained.owner }, checkCancellation: {})
            XCTAssertEqual(omissions.map(\.reason), ["invalid_release_journal_or_index"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("groups/\(retained.group.id.rawValue.uuidString).json").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("groups/\(imported.group.id.rawValue.uuidString).json").path))
            try FileManager.default.removeItem(at: url)
            try originalIndex.write(to: indexURL)
        }
        // A decodable index with an orphan entry is also whole-store damage.
        var index = try XCTUnwrap(JSONSerialization.jsonObject(with: originalIndex) as? [String: Any])
        var entries = try XCTUnwrap(index["entries"] as? [[String: Any]])
        var orphan = entries[0]
        orphan["groupID"] = UUID().uuidString
        entries.append(orphan)
        index["entries"] = entries
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        let damagedIndexOutput = debug.root.appendingPathComponent("bad-index")
        let report = try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot, destination: damagedIndexOutput,
                                                     isRetained: { $0 == retained.owner }, checkCancellation: {})
        XCTAssertEqual(report.map(\.reason), ["invalid_release_journal_or_index"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: damagedIndexOutput.appendingPathComponent("groups/\(imported.group.id.rawValue.uuidString).json").path))
        try originalIndex.write(to: indexURL)
        var cancellationChecks = 0
        XCTAssertThrowsError(try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot,
                                                              destination: debug.root.appendingPathComponent("cancelled"), isRetained: { _ in true },
                                                              checkCancellation: {
                                                                  cancellationChecks += 1
                                                                  if cancellationChecks == 5 { throw CancellationError() }
                                                              })) {
            XCTAssertTrue($0 is CancellationError)
        }
        try Data("invalid".utf8).write(to: debugRoot.appendingPathComponent("index.json"))
        XCTAssertThrowsError(try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot,
                                                              destination: debug.root.appendingPathComponent("damaged"), isRetained: { _ in true }, checkCancellation: {}))
    }

    func testDebugRetentionRejectsAllReleaseAliasConflictsAndPreservesOpaqueDirectories() async throws {
        let release = makeStore(profile: "release"), debug = makeStore(profile: "debug")
        defer {
            try? FileManager.default.removeItem(at: release.root)
            try? FileManager.default.removeItem(at: debug.root)
        }
        let retained = try makeGroup(count: 2, seed: "debug")
        try await debug.store.create(retained)
        let first = try makeGroup(count: 2, seed: "duplicate")
        let second = try makeGroup(count: 2, seed: "duplicate")
        let good = try makeGroup(count: 2, seed: "good")
        let collision = try OracleGroupDocument(group: retained.group, owner: good.owner, name: good.name,
                                               revision: good.revision, createdAt: good.createdAt, updatedAt: good.updatedAt,
                                               roster: good.roster, members: good.members, turns: good.turns)
        let releaseRoot = release.persistence.oracleStorageRoot, debugRoot = debug.persistence.oracleStorageRoot
        let groupDirectory = releaseRoot.appendingPathComponent("groups")
        try FileManager.default.createDirectory(at: groupDirectory, withIntermediateDirectories: true)
        var entries: [[String: Any]] = []
        // Deliberately bypass create's alias check to model damaged captured release data.
        for group in [first, second, good, collision] {
            try JSONEncoder().encode(group).write(to: groupDirectory.appendingPathComponent("\(group.group.id.rawValue.uuidString).json"))
            let owner = try JSONSerialization.jsonObject(with: JSONEncoder().encode(group.owner))
            for member in group.members {
                entries.append(["owner": owner, "publicChatID": member.publicChatID,
                                "groupID": group.group.id.rawValue.uuidString, "laneIndex": member.laneID.index])
            }
        }
        // Give the ID-collision record a distinct alias so the unrelated good record survives.
        let collisionURL = groupDirectory.appendingPathComponent("\(collision.group.id.rawValue.uuidString).json")
        var collisionText = String(decoding: try Data(contentsOf: collisionURL), as: UTF8.self)
        collisionText = collisionText.replacingOccurrences(of: "good-chat-", with: "collision-chat-")
        try Data(collisionText.utf8).write(to: collisionURL)
        for index in entries.indices where entries[index]["groupID"] as? String == collision.group.id.rawValue.uuidString {
            entries[index]["publicChatID"] = (entries[index]["publicChatID"] as? String)?.replacingOccurrences(of: "good-chat-", with: "collision-chat-")
        }
        try JSONSerialization.data(withJSONObject: ["version": 1, "revision": 1, "entries": entries])
            .write(to: releaseRoot.appendingPathComponent("index.json"))
        let opaquePath = "artifacts/" + String(repeating: "a", count: 64) + ".blob/future-metadata"
        for root in [debugRoot, releaseRoot] {
            let url = root.appendingPathComponent(opaquePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("opaque".utf8).write(to: url)
        }
        let output = debug.root.appendingPathComponent("merged")
        let report = try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot, destination: output,
                                                     isRetained: { $0 == retained.owner }, checkCancellation: {})
        XCTAssertEqual(report.filter { $0.reason == "release_identity_conflict" }.count, 3)
        XCTAssertTrue(report.contains { $0.path == opaquePath && $0.reason == "opaque_release_file" })
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(opaquePath)), Data("opaque".utf8))
        for group in [retained, good] {
            let relative = "groups/\(group.group.id.rawValue.uuidString).json"
            let source = group.group.id == retained.group.id ? debugRoot : releaseRoot
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(relative)), try Data(contentsOf: source.appendingPathComponent(relative)))
        }
        for group in [first, second] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("groups/\(group.group.id.rawValue.uuidString).json").path))
        }
        // Directory I/O failures are not semantic omissions.
        try FileManager.default.removeItem(at: groupDirectory)
        try Data("not a directory".utf8).write(to: groupDirectory)
        XCTAssertThrowsError(try OracleDebugRetention.combine(releaseRoot: releaseRoot, debugRoot: debugRoot,
                                                              destination: debug.root.appendingPathComponent("io-failure"),
                                                              isRetained: { $0 == retained.owner }, checkCancellation: {})) {
            XCTAssertFalse($0 is OraclePersistenceError)
        }
    }

    private func makeStore(
        profile: String
    ) -> (root: URL, persistence: DomainPersistenceCoordinator, store: DomainOracleConversationStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleGroupPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        let identity = makeIdentity()
        let persistence = DomainPersistenceCoordinator(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone,
                profileIdentifier: profile,
                storageDirectory: root,
                eventDirectory: root.appendingPathComponent("Events"),
                temporaryDirectory: root.appendingPathComponent("Temporary"),
                externalReloadInterval: nil
            ),
            identity: identity
        )
        return (
            root,
            persistence,
            DomainOracleConversationStore(persistence: persistence, identity: identity)
        )
    }

    private func makeIdentity() -> DomainRuntimeIdentity {
        DomainRuntimeIdentity(
            runtimeID: UUID(),
            lifecycleGeneration: 1,
            processID: 42,
            mode: .standalone,
            createdAt: Date()
        )
    }

    private func makeGroup(
        count: Int,
        seed: String,
        owner: OracleConversationOwner? = nil,
        artifactID: String? = nil,
        timestamp: Date = Date(timeIntervalSince1970: 1000),
        aliases: [String]? = nil
    ) throws -> OracleGroupDocument {
        let owner = try owner ?? OracleConversationOwner(kind: "workspace", identifier: seed)
        let models = try (0 ..< count).map {
            try OracleModelReference(providerID: "fixture", modelID: "model-\($0)")
        }
        let roster = try OracleRoster(primary: models[0], additional: Array(models.dropFirst()))
        let group = try OracleGroupDescriptor(size: count)
        let members = try (0 ..< count).map {
            try OracleGroupMember(
                laneID: OracleLaneID(index: $0),
                publicChatID: aliases?[$0] ?? "\(seed)-chat-\($0)",
                model: models[$0]
            )
        }
        let context: OracleContextEnvelope?
        if let artifactID {
            context = OracleContextEnvelope(
                content: .durableArtifact(id: artifactID),
                sha256: artifactID,
                provenance: [OracleEvidenceReference(path: "/fixture/\(seed)")]
            )
        } else {
            let inline = "inline-\(seed)"
            context = OracleContextEnvelope(
                content: .inline(inline),
                sha256: DomainContentDigest.sha256(Data(inline.utf8))
            )
        }
        let turn = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "message-\(seed)", context: context),
            state: .prepared,
            startedAt: timestamp
        )
        return try OracleGroupDocument(
            group: group,
            owner: owner,
            name: "Group \(seed)",
            revision: 1,
            createdAt: timestamp,
            updatedAt: timestamp,
            roster: roster,
            members: members,
            turns: [turn]
        )
    }

    private func replacingLastTurn(
        in document: OracleGroupDocument,
        with turn: OracleTurnRecord,
        revision: UInt64? = nil
    ) throws -> OracleGroupDocument {
        try OracleGroupDocument(
            schemaVersion: document.schemaVersion,
            group: document.group,
            owner: document.owner,
            name: document.name,
            revision: revision ?? document.revision,
            createdAt: document.createdAt,
            updatedAt: turn.finishedAt ?? document.updatedAt,
            roster: document.roster,
            members: document.members,
            turns: Array(document.turns.dropLast()) + [turn]
        )
    }

    private func completedResult(
        for prepared: OracleGroupDocument,
        responsePrefix: String = "response",
        elapsedSeconds: Double = 0.625,
        assistantReplyID: UUID? = UUID(uuidString: "A460C1D9-38BA-4A84-B3FE-1967EF8111A8")
    ) throws -> OracleGroupResult {
        let results = try prepared.members.map { member in
            try OracleLaneResult(
                laneIndex: member.laneID.index,
                chatID: member.publicChatID,
                providerID: member.model.providerID,
                modelID: member.model.modelID,
                status: .completed,
                elapsedSeconds: elapsedSeconds + Double(member.laneID.index),
                response: "\(responsePrefix)-\(member.laneID.index)",
                assistantReplyID: assistantReplyID
            )
        }
        return try OracleGroupResult(
            groupID: prepared.group.id,
            status: .completed,
            oracleResults: results
        )
    }

    private func terminalDocument(from prepared: OracleGroupDocument) throws -> OracleGroupDocument {
        let turn = try XCTUnwrap(prepared.turns.last)
        let results = try completedResult(for: prepared).oracleResults
        let terminal = OracleTurnRecord(
            id: turn.id,
            input: turn.input,
            state: .terminal,
            startedAt: turn.startedAt,
            finishedAt: turn.startedAt.addingTimeInterval(1),
            status: .completed,
            warnings: [],
            results: results
        )
        return try OracleGroupDocument(
            group: prepared.group,
            owner: prepared.owner,
            name: prepared.name,
            revision: prepared.revision + 1,
            createdAt: prepared.createdAt,
            updatedAt: prepared.updatedAt.addingTimeInterval(1),
            roster: prepared.roster,
            members: prepared.members,
            turns: Array(prepared.turns.dropLast()) + [terminal]
        )
    }

    private func directoryInventory(at root: URL) throws -> [String: Data] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [:] }
        var map: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return [:] }
        for case let url as URL in enumerator {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let rel = String(url.path.dropFirst(root.path.count + 1))
            if isDir {
                map["dir:\(rel)"] = Data()
            } else {
                map["file:\(rel)"] = try Data(contentsOf: url)
            }
        }
        return map
    }

    private func copyStoreTree(from source: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }

    func testLoadLogSnapshotPristineStoreIsEmptyAndCreatesNothing() async throws {
        let fixture = makeStore(profile: "snapshot-pristine")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let owner = try OracleConversationOwner(kind: "workspace", identifier: "pristine")

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.persistence.oracleStorageRoot.path))
        let latest = try await fixture.store.loadLogSnapshot(.latest, owner: owner)
        let byGroup = try await fixture.store.loadLogSnapshot(.group(OracleGroupID()), owner: owner)
        let byMember = try await fixture.store.loadLogSnapshot(.member(OracleMemberLookup(publicChatID: "chat-0")), owner: owner)
        XCTAssertNil(latest)
        XCTAssertNil(byGroup)
        XCTAssertNil(byMember)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.persistence.oracleStorageRoot.path),
            "Pristine read-only snapshot must not create any directory or lock file"
        )
    }

    func testLoadLogSnapshotRefusesPopulatedStoreWithoutLockAndLeavesDiskUntouched() async throws {
        let fixture = makeStore(profile: "snapshot-missing-lock")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let group = try makeGroup(count: 2, seed: "missing-lock")
        try await fixture.store.create(group)

        let lockURL = fixture.persistence.oracleStorageRoot.appendingPathComponent("locks/mutation.lock")
        try FileManager.default.removeItem(at: lockURL)
        let before = try directoryInventory(at: fixture.persistence.oracleStorageRoot)

        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("missing_mutation_lock"))
        }
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.member(OracleMemberLookup(publicChatID: group.members[0].publicChatID)), owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("missing_mutation_lock"))
        }
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.latest, owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .invalidDocument("missing_mutation_lock"))
        }

        let after = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
        XCTAssertEqual(before, after, "Refused snapshot must not mutate or recreate lock")
    }

    func testLoadLogSnapshotMatchesRecoveredTwinAcrossInterruptedCreateStageAndDeleteWithoutWrites() async throws {
        // 1. Interrupted create (at journalPersisted and after writeApplied(0))
        for interruptOnWriteZero in [false, true] {
            let fixture = makeStore(profile: "snapshot-create-\(interruptOnWriteZero)")
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let interruptingStore = DomainOracleConversationStore(
                persistence: fixture.persistence,
                identity: makeIdentity(),
                mutationObserver: { phase in
                    switch phase {
                    case .journalPersisted where !interruptOnWriteZero:
                        throw CocoaError(.fileWriteUnknown)
                    case .writeApplied(_, 0) where interruptOnWriteZero:
                        throw CocoaError(.fileWriteUnknown)
                    default:
                        break
                    }
                }
            )
            let group = try makeGroup(count: 2, seed: "int-create-\(interruptOnWriteZero)")
            do {
                try await interruptingStore.create(group)
                XCTFail("Expected interrupted create")
            } catch {}

            let before = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
            let snapByGroup = try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
            let snapByMember = try await fixture.store.loadLogSnapshot(.member(OracleMemberLookup(publicChatID: group.members[1].publicChatID)), owner: group.owner)
            let snapLatest = try await fixture.store.loadLogSnapshot(.latest, owner: group.owner)
            let after = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
            XCTAssertEqual(before, after, "Read-only snapshot must not alter interrupted create files")

            let twinRoot = fixture.root.appendingPathComponent("twin", isDirectory: true)
            let twinPersistence = DomainPersistenceCoordinator(
                configuration: DomainRuntimeConfiguration(
                    mode: .standalone, profileIdentifier: "twin",
                    storageDirectory: twinRoot,
                    eventDirectory: twinRoot.appendingPathComponent("Events"),
                    temporaryDirectory: twinRoot.appendingPathComponent("Temporary"),
                    externalReloadInterval: nil
                ),
                identity: makeIdentity()
            )
            try FileManager.default.createDirectory(
                at: twinPersistence.oracleStorageRoot.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try copyStoreTree(from: fixture.persistence.oracleStorageRoot, to: twinPersistence.oracleStorageRoot)
            let twinStore = DomainOracleConversationStore(persistence: twinPersistence, identity: makeIdentity())
            let recoveredByGroup = try await twinStore.load(groupID: group.group.id, owner: group.owner)
            let recoveredByMember = try await twinStore.load(member: OracleMemberLookup(publicChatID: group.members[1].publicChatID), owner: group.owner)
            let recoveredLatest = try await twinStore.loadMostRecentConversation(owner: group.owner)

            XCTAssertEqual(snapByGroup, recoveredByGroup)
            XCTAssertEqual(snapByMember, recoveredByMember)
            if case let .group(doc)? = recoveredLatest {
                XCTAssertEqual(snapLatest, doc)
            } else {
                XCTFail("Expected recovered group from twin")
            }
        }

        // 2. Staged terminal publication (pending journal without replay)
        do {
            let fixture = makeStore(profile: "snapshot-staged-terminal")
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let artifact = Data("staged frozen pack".utf8)
            let artifactID = try await fixture.store.storeArtifact(artifact)
            let prepared = try makeGroup(count: 2, seed: "staged", artifactID: artifactID)
            try await fixture.store.create(prepared)
            let terminal = try terminalDocument(from: prepared)
            try await fixture.store.stageTerminalPublication(
                OracleTerminalPublicationIntent(terminal: terminal, expectedRevision: prepared.revision)
            )

            let before = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
            let snap = try await fixture.store.loadLogSnapshot(.group(prepared.group.id), owner: prepared.owner)
            let after = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
            XCTAssertEqual(before, after, "Staged terminal snapshot must not replay or clean up journal")
            XCTAssertEqual(snap, terminal)
        }

        // 3. Interrupted deletion
        do {
            let fixture = makeStore(profile: "snapshot-interrupted-delete")
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let group = try makeGroup(count: 2, seed: "del")
            try await fixture.store.create(group)
            let terminal = try terminalDocument(from: group)
            try await fixture.store.save(terminal, expectedRevision: group.revision)

            let interrupter = OneShotPersistenceInterrupter()
            let interruptingStore = DomainOracleConversationStore(
                persistence: fixture.persistence,
                identity: makeIdentity(),
                mutationObserver: interrupter.observe
            )
            do {
                try await interruptingStore.delete(groupID: group.group.id, owner: group.owner, expectedRevision: terminal.revision)
                XCTFail("Expected interrupted delete")
            } catch {}

            let before = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
            let snapDeletedGroup = try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
            let snapDeletedMember = try await fixture.store.loadLogSnapshot(.member(OracleMemberLookup(publicChatID: group.members[0].publicChatID)), owner: group.owner)
            let snapDeletedLatest = try await fixture.store.loadLogSnapshot(.latest, owner: group.owner)
            XCTAssertNil(snapDeletedGroup)
            XCTAssertNil(snapDeletedMember)
            XCTAssertNil(snapDeletedLatest)
            let after = try directoryInventory(at: fixture.persistence.oracleStorageRoot)
            XCTAssertEqual(before, after)
        }
    }

    func testLoadLogSnapshotFailsClosedOnCorruptArtifactWrongOwnerCancellationAndFutureSchemas() async throws {
        let fixture = makeStore(profile: "snapshot-fail-closed")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let artifact = Data("valid artifact payload".utf8)
        let artifactID = try await fixture.store.storeArtifact(artifact)
        let group = try makeGroup(count: 2, seed: "fail-closed", artifactID: artifactID)
        try await fixture.store.create(group)

        // Wrong owner fails closed
        let otherOwner = try OracleConversationOwner(kind: "workspace", identifier: "other-owner")
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: otherOwner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .ownerMismatch)
        }

        // Cancelled task fails closed
        let cancelledTask = Task {
            try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
        } catch is CancellationError {
            // Expected when cancellation wins before completion.
        } catch DomainPersistenceError.cancelled {
            // Expected when blocking I/O observes cancellation.
        }

        // Corrupt artifact fails closed without modifying disk
        let artifactURL = fixture.persistence.oracleStorageRoot.appendingPathComponent("artifacts/\(artifactID).blob")
        try Data("tampered".utf8).write(to: artifactURL)
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .artifactDigestMismatch(artifactID))
        }

        // Removed artifact fails closed
        try FileManager.default.removeItem(at: artifactURL)
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .artifactMissing(artifactID))
        }

        // Restore artifact, then inject future-schema journal -> fails closed
        try artifact.write(to: artifactURL)
        let txDir = fixture.persistence.oracleStorageRoot.appendingPathComponent("transactions", isDirectory: true)
        try FileManager.default.createDirectory(at: txDir, withIntermediateDirectories: true)
        let futureJournal = Data(#"{"version":99,"operationID":"\#(UUID().uuidString)","writes":[]}"#.utf8)
        try futureJournal.write(to: txDir.appendingPathComponent("future.json"))
        await XCTAssertOraclePersistenceThrowsErrorAsync {
            try await fixture.store.loadLogSnapshot(.group(group.group.id), owner: group.owner)
        } verify: {
            XCTAssertEqual($0 as? OraclePersistenceError, .futureSchema(99))
        }
    }
}

private func XCTAssertOraclePersistenceThrowsErrorAsync(
    _ expression: () async throws -> some Any,
    verify: (Error) -> Void
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw")
    } catch {
        verify(error)
    }
}

private final class OneShotPersistenceInterrupter: @unchecked Sendable {
    private let lock = NSLock()
    private var didInterrupt = false

    func observe(_ phase: OraclePersistenceMutationPhase) throws {
        guard case .journalPersisted = phase else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !didInterrupt else { return }
        didInterrupt = true
        throw CocoaError(.fileWriteUnknown)
    }
}
