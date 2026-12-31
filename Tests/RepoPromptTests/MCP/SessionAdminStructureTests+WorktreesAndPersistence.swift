import Combine
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptTestSupport
import RepoPromptVCS
import RepoPromptWorkspaceContext
import XCTest

@MainActor
extension SessionAdminStructureTests {
    func testCommittedPlainUnbindWithFailedCompletionReportsCommittedChangesWithoutStaleMark() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
        fixture.worktrees.unbindErrorAfterPublication = SessionAdminHostError.notIdle
        let reply = try await fixture.value(.adminWorktreeUnbind, caller: caller, targets: [target])
        XCTAssertEqual(reply["result"], .string("partial"))
        XCTAssertEqual(reply[AgentSessionAdminRendering.committedChangesKey], .bool(true))
        XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("unbind_failed"), "Not target_busy: the unbind committed")
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), [])
        XCTAssertNil(fixture.ownership.record(worktreeID: "w1")?.releasedAt, "Only a release records a stale mark")
    }

    func testReleaseStaleMarkIsRecordedAtPublicationSoAConcurrentRebindKeepsItCleared() async throws {
        for saveFails in [false, true] {
            let fixture = Fixture()
            let caller = UUID(), target = UUID(), other = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            fixture.provenance.add(other, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-race"
            ) else { return XCTFail("missing card") }
            _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
            var markedAtPublication = false
            fixture.worktrees.afterUnbindPublication = {
                markedAtPublication = fixture.ownership.record(worktreeID: "w1")?.releasedAt != nil
                // While the release awaits its required save, another member binds W1, which
                // reactivates (clears) the stale mark.
                let bind = try? await fixture.value(.adminWorktreeBind, caller: caller, targets: [other], args: ["worktree": .string("w1")])
                XCTAssertEqual(bind?["result"], .string("applied"))
            }
            if saveFails { fixture.worktrees.unbindErrorAfterPublication = SessionAdminHostError.invalid("test_persistence_failure") }
            _ = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-race", confirmation: card.id
            )
            XCTAssertTrue(markedAtPublication, "saveFails=\(saveFails)")
            XCTAssertEqual(fixture.worktrees.bound[other]?.map(\.worktreeID), ["w1"])
            XCTAssertNil(
                fixture.ownership.record(worktreeID: "w1")?.releasedAt,
                "A late release completion must not re-mark W1 stale after another session bound it: saveFails=\(saveFails)"
            )
            XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed)
        }
    }

    func testCommittedChangesConsumeApprovalEvenWithAnInconsistentNotAppliedResult() async throws {
        @MainActor final class InconsistentReleaseHandler: AgentSessionAdministrationOperationHandler {
            let operations: Set<DomainAgentSessionTargetOperation> = [.adminWorktreeRelease]
            var committed = true
            func perform(_: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
                .object(["result": .string("not_applied"), AgentSessionAdminRendering.committedChangesKey: .bool(committed)])
            }
        }
        for committed in [true, false] {
            let fixture = Fixture()
            let handler = InconsistentReleaseHandler()
            handler.committed = committed
            fixture.core.register(handler)
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "inconsistent"
            ) else { return XCTFail("missing card") }
            _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
            _ = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "inconsistent", confirmation: card.id
            )
            XCTAssertEqual(
                fixture.runtime.confirmations.confirmations[card.id]?.state, committed ? .consumed : .approved,
                "committed_changes is effect evidence; without it a wholly refused release stays retryable"
            )
        }
    }

    func testFrontDoorRecordsCommittedUnbindForKeyedReplayAndRefusesRedeemingAConsumedReleaseCard() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID(), tab = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        typealias Organizing = SessionAdminOrganizingOperationTests
        let organizer = Organizing.FakeOrganizer(), links = Organizing.FakeLinks()
        let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        defer { withExtendedLifetime((organizer, links, inventoryProvenance)) {} }
        let door = AgentSessionAdministrationFrontDoor(
            core: fixture.core, scopes: fixture.runtime, projector: fixture.projector,
            inventory: Organizing.FakeInventory(organizer: organizer, provenance: inventoryProvenance, links: links, now: Date()),
            liveBoundSession: { $0 == tab ? caller : nil }
        )
        door.registerStructureHandlers(
            scopes: fixture.runtime, worktreeOwnership: fixture.ownership, projector: fixture.projector,
            structureHost: fixture.structure, worktreeHost: fixture.worktrees
        )

        // Direct, uncarded keyed call: committed_changes is recorded even though changed_count is 0.
        fixture.worktrees.bound[target] = [WorktreeHost.summary("w0")]
        fixture.worktrees.unbindErrorAfterPublication = SessionAdminHostError.invalid("test_persistence_failure")
        let unbind = AgentSessionAdministrationRequest(
            operation: .adminWorktreeUnbind, caller: .agentSession(caller), callerTabID: tab,
            targetSessionIDs: [target], idempotencyKey: "unbind-key"
        )
        guard case let .completed(first) = try await door.perform(unbind) else { return XCTFail("Unbind completes") }
        XCTAssertEqual(first.objectValue?["result"], .string("partial"))
        XCTAssertEqual(first.objectValue?["changed_count"], .int(0))
        XCTAssertEqual(first.objectValue?[AgentSessionAdminRendering.committedChangesKey], .bool(true))
        fixture.worktrees.unbindErrorAfterPublication = nil
        fixture.worktrees.bound[target] = [WorktreeHost.summary("w0")]
        guard case let .completed(replay) = try await door.perform(unbind) else { return XCTFail("Replay completes") }
        XCTAssertEqual(replay.objectValue?["idempotent_replay"], .bool(true))
        XCTAssertEqual(fixture.worktrees.unbindCalls, [target], "The committed keyed call replays instead of re-running")

        // Carded release: bypasses the ledger, consumes the card, and keeps its applied result.
        fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
        let release = AgentSessionAdministrationRequest(
            operation: .adminWorktreeRelease, caller: .agentSession(caller), callerTabID: tab,
            targetSessionIDs: [target], idempotencyKey: "release-key"
        )
        guard case let .pendingConfirmation(card, _) = try await door.perform(release) else { return XCTFail("missing card") }
        fixture.worktrees.unbindErrorAfterPublication = SessionAdminHostError.invalid("test_persistence_failure")
        await door.approveAndApply(confirmationID: card.id, presentedTabID: tab, presentedSessionID: caller)
        XCTAssertEqual(fixture.worktrees.unbindCalls, [target, target])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed)
        let applied = try XCTUnwrap(door.appliedResult(forConfirmation: card.id)?.objectValue)
        XCTAssertEqual(applied["result"], .string("partial"))
        XCTAssertEqual(applied[AgentSessionAdminRendering.committedChangesKey], .bool(true))
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "w1")?.releasedAt)

        fixture.worktrees.unbindErrorAfterPublication = nil
        fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
        let redeemed = try await door.perform(release.rebuilt(targets: [target], confirmationID: card.id))
        guard case .denied = redeemed else { return XCTFail("Redeeming a consumed card must be refused, got \(redeemed)") }
        XCTAssertEqual(fixture.worktrees.unbindCalls, [target, target], "The consumed approval cannot release a rebound W1")
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["w1"])
    }

    func testProviderRetirementThenScopeRevocationReportsPartialEffectsWithoutBindingOrRetry() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID(), workspaceID = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        defer { withExtendedLifetime((store, scope)) {} }
        let session = scope.makeSession(tabID: UUID())
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: target, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        scope.replaceSessions([session.tabID: session])
        guard case let .unique(writer) = scope.resolveWriter(sessionID: target) else { return XCTFail("Missing exact test writer") }
        fixture.worktrees.afterBindAdmission = { _, _ in
            throw AgentSessionWorktreeRuntime.PartialTransition(
                writer: writer.identity, bindingsPublished: false, providerRetired: true, recoverySaved: true,
                detail: "Authority ended after provider retirement.", cause: SessionAdminHostError.authorityEnded
            )
        }
        let reply = try await fixture.value(
            .adminWorktreeBind, caller: caller, targets: [target],
            args: ["worktree": .string("w1"), "apply": .string("next_boundary")]
        )
        let item = try XCTUnwrap(items(reply)[target.uuidString])
        XCTAssertEqual(reply["result"], .string("partial"))
        XCTAssertEqual(item["code"], .string("scope_revoked"))
        XCTAssertEqual(item["bindings_published"], .bool(false))
        XCTAssertEqual(item["provider_retired"], .bool(true))
        XCTAssertEqual(item["recovery_saved"], .bool(true))
        XCTAssertEqual(item["retryable"], .bool(false))
        XCTAssertEqual(item[AgentSessionAdminRendering.committedChangesKey], .bool(true))
        XCTAssertTrue(fixture.worktreeHandler.pendingBinds.isEmpty)
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
    }

    func testCommittedImmediateBindWithLateFailureIsNotRequeuedOrRevoked() async throws {
        let lateErrors: [any Error] = [SessionAdminHostError.notIdle, SessionAdminHostError.authorityEnded, CancellationError()]
        for lateError in lateErrors {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.bindErrorAfterCommit = lateError
            let reply = try await fixture.value(
                .adminWorktreeBind, caller: caller, targets: [target],
                args: ["worktree": .string("w1"), "apply": .string("next_boundary")]
            )
            let label = "\(lateError)"
            let item = items(reply)[target.uuidString]
            XCTAssertEqual(reply["result"], .string("partial"), label)
            XCTAssertEqual(item?["code"], .string("bind_failed"), label)
            XCTAssertEqual(item?["worktree_ids"], .array([.string("w1")]), label)
            XCTAssertEqual(item?[AgentSessionAdminRendering.committedChangesKey], .bool(true), label)
            XCTAssertTrue(fixture.worktreeHandler.pendingBinds.isEmpty, "A committed bind is never queued again: \(label)")
            XCTAssertEqual(fixture.worktrees.bindCalls.count, 1, label)
        }
    }

    func testDeferredBindCommittedThenFailingSettlesWithoutRetrying() async throws {
        let lateErrors: [any Error] = [
            SessionAdminHostError.invalid("test_persistence_failure"), SessionAdminHostError.notIdle, CancellationError()
        ]
        for lateError in lateErrors {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.idle[target] = false
            let queued = try await fixture.value(
                .adminWorktreeBind, caller: caller, targets: [target],
                args: ["worktree": .string("later"), "apply": .string("next_boundary")]
            )
            XCTAssertEqual(items(queued)[target.uuidString]?["result"], .string("queued"))
            XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty, "The bind is genuinely deferred")
            fixture.worktrees.bindErrorAfterCommit = lateError
            fixture.worktrees.becomeIdle(target)
            await fixture.worktreeHandler.settleDeferredBinds()
            let label = "\(lateError)"
            XCTAssertEqual(fixture.worktrees.bindCalls.count, 1, "A committed deferred bind is not retried: \(label)")
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["later"], label)
            guard case let .committedIncomplete(worktreeIDs, detail)? = fixture.worktreeHandler.deferredOutcomes[target] else {
                return XCTFail("Expected a committed-incomplete outcome for \(label), got \(String(describing: fixture.worktreeHandler.deferredOutcomes[target]))")
            }
            XCTAssertEqual(worktreeIDs, ["later"], label)
            XCTAssertTrue(detail.contains("committed"), label)
            XCTAssertTrue(fixture.worktreeHandler.pendingBinds.isEmpty, label)
            let inventory = try await fixture.value(.adminWorktreeInventory, caller: caller)
            let row = inventory["deferred_outcomes"]?.arrayValue?.first?.objectValue
            XCTAssertEqual(row?["result"], .string("partial"), label)
            XCTAssertEqual(row?[AgentSessionAdminRendering.committedChangesKey], .bool(true), label)
            XCTAssertEqual(row?["worktree_ids"], .array([.string("later")]), label)
            XCTAssertEqual(row?["retryable"], .bool(false), label)
        }
    }

    func testWorktreeReleaseIsAlwaysCardedUnbindsAndMarksStale() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer)
        fixture.worktrees.bound[member] = [WorktreeHost.summary("w1")]

        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: overseer, targets: [member], key: "release-1"
        ) else { return XCTFail("worktree_release always raises a card, even for one item") }
        XCTAssertTrue(card.items.single?.effect.contains("nothing is deleted") ?? false)
        XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))

        let reply = try await fixture.value(
            .adminWorktreeRelease, caller: overseer, targets: [member], key: "release-1", confirmation: card.id
        )
        XCTAssertEqual(items(reply)[member.uuidString]?["result"], .string("released"))
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "w1")?.releasedAt)
        XCTAssertEqual(fixture.worktrees.unbindCalls, [member])
    }

    func testWorktreeReleaseByWorktreeIDDerivesBoundSessionsAndExplainsUnboundOnes() throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.worktrees.boundElsewhere["w1"] = [member]
        func request(_ args: [String: Value]) -> AgentSessionAdministrationRequest {
            .init(operation: .adminWorktreeRelease, caller: .agentSession(overseer), arguments: args)
        }
        XCTAssertEqual(try fixture.worktreeHandler.derivedTargets(for: request(["worktree_id": .string("w1")])), [member])
        for (args, code) in [([String: Value](), "target_required"), (["worktree_id": .string("w-gone")], "worktree_not_bound")] {
            do {
                _ = try fixture.worktreeHandler.derivedTargets(for: request(args))
                XCTFail("\(code) must be explained, not left to a target-less denial")
            } catch let early as AgentSessionAdminEarlyResult {
                XCTAssertEqual(early.value.objectValue?["code"], .string(code))
                XCTAssertNotNil(early.value.objectValue?["detail"])
            }
        }
    }

    func testWorktreeInventoryFlagsUnboundOwnedWorktrees() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer)
        _ = try await fixture.value(.adminWorktreeCreate, caller: overseer, targets: [member])
        fixture.worktrees.bound[member] = [WorktreeHost.summary("w-bound")]
        let inventory = try await fixture.value(.adminWorktreeInventory, caller: overseer)
        var flags: [String: Value] = [:]
        for entry in inventory["worktrees"]?.arrayValue ?? [] {
            guard let object = entry.objectValue, let id = object["worktree_id"]?.stringValue else { continue }
            flags[id] = object["stale_flags"]
        }
        XCTAssertEqual(flags["wt-1"], .array([.string("unbound")]))
        XCTAssertEqual(flags["w-bound"], .array([]))
    }

    func testMergeApplyRoutesThroughTheReviewHost() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer)
        let preview = try await fixture.value(.adminMergePreview, caller: overseer, targets: [member])
        XCTAssertEqual(preview["merge"]?.objectValue?["operation_id"], .string("op-1"))
        let applied = try await fixture.value(
            .adminMergeApply, caller: overseer, targets: [member], args: ["operation_id": .string("op-1")]
        )
        XCTAssertEqual(applied["result"], .string("reviewed"))
    }

    func testMergePreviewRechecksAuthorityAfterHostSuspension() async throws {
        for revokeScope in [true, false] {
            let fixture = Fixture()
            let overseer = UUID(), member = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(member, parent: overseer)
            let scope = try fixture.grant(overseer)
            fixture.worktrees.beforePreviewReturn = {
                await Task.yield()
                if revokeScope {
                    fixture.runtime.revoke(scopeID: scope.id)
                } else {
                    fixture.provenance.add(member, parent: nil)
                }
            }
            do {
                _ = try await fixture.value(.adminMergePreview, caller: overseer, targets: [member])
                XCTFail("A preview must not disclose worktree details after its authority ends")
            } catch is MCPError {} catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - Persistence

    func testOrganizationalPlacementPersistsAndLegacyFilesFallBackToSpawnProvenance() throws {
        let parent = UUID(), org = UUID(), scope = UUID()
        let session = AgentSession(name: "Placed", parentSessionID: parent, organizationalParentID: org, delegationScopeID: scope)
        let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded.parentSessionID, parent)
        XCTAssertEqual(decoded.organizationalParentID, org)
        XCTAssertEqual(decoded.delegationScopeID, scope)
        XCTAssertEqual(decoded.serializationVersion, 9)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        legacy.removeValue(forKey: "organizationalParentID")
        legacy.removeValue(forKey: "delegationScopeID")
        legacy["serializationVersion"] = 8
        let migrated = try JSONDecoder().decode(AgentSession.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(migrated.organizationalParentID)
        XCTAssertEqual(migrated.parentSessionID, parent)

        let record = AgentSessionMetadataRecord.record(
            from: session, fileURL: URL(fileURLWithPath: "/tmp/AgentSession-x.json"),
            observedFileSize: nil, observedFileModificationDate: nil
        )
        XCTAssertEqual(record.organizationalParentID, org)
        XCTAssertEqual(AgentSessionMetadataIndex.currentSchemaVersion, 8, "placement is additive; history keeps reading v8 indexes")
        let roundTripped = try JSONDecoder().decode(AgentSessionMetadataRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(roundTripped.delegationScopeID, scope)
        XCTAssertEqual(roundTripped.sidebarEntry(tabID: UUID())?.organizationalParentID, org)

        let provenance = DelegationSessionProvenance(
            sessionID: UUID(), workspaceID: nil, parentSessionID: parent, createdByOverseerSessionID: nil,
            organizationalParentID: nil, isLive: true
        )
        XCTAssertEqual(provenance.effectiveOrganizationalParentID, parent, "no placement follows spawn provenance")
    }

    // MARK: - Review fixes (M1, S2, M2, M3, S1, S3, S6, nits)

    /// M1: a worker inside an overseer's tree is bounded by the overseer's guardrails, whatever the
    /// worker's own capabilities, and a session in no scope is untouched.
    func testWorkerOfAnOverseerCannotBypassSpawnGuardrails() throws {
        let fixture = Fixture()
        let overseer = UUID(), worker = UUID(), stranger = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(worker, parent: overseer)
        fixture.provenance.add(stranger, parent: nil)
        try fixture.grant(overseer, [.observe], guardrails: .init(maxLiveSessions: 2))
        XCTAssertEqual(
            fixture.admit(worker),
            .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2)),
            "the worker's spawn joins the overseer's tree, so the overseer's limit applies"
        )
        XCTAssertEqual(fixture.admit(stranger), .unscoped)
        let error = DelegationSpawnAdmission.error(for: .guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2))
        XCTAssertTrue(error.localizedDescription.contains("\"code\":\"scope_guardrail_exceeded\""), "\(error)")
        XCTAssertTrue(error.localizedDescription.contains("\"guardrail\":\"max_live_sessions\""), "\(error)")
    }

    /// S2: an in-flight creation is reserved until it settles, so two concurrent spawns (or forks or
    /// worktree creations) cannot both pass a limit with room for one.
    func testConcurrentCreationsCannotOvershootAGuardrail() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        let scope = try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 3, maxWorktrees: 1))
        guard case let .admitted(first) = fixture.admit(overseer) else { return XCTFail("room for one") }
        XCTAssertEqual(fixture.admit(overseer), .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 3, current: 3)))
        let forkWhileReserved = try await fixture.value(.adminFork, caller: overseer, targets: [member], key: "f")
        XCTAssertEqual(forkWhileReserved["code"], .string("scope_guardrail_exceeded"), "a fork counts the pending spawn too")
        DelegationSpawnAdmission.finish(first, scopes: fixture.runtime)
        guard case .admitted = fixture.admit(overseer) else { return XCTFail("released reservations free the slot") }

        let held = fixture.runtime.reserve(scopeIDs: [scope.id], worktrees: 1)
        let blocked = try await fixture.value(.adminWorktreeCreate, caller: overseer, targets: [member])
        XCTAssertEqual(blocked["guardrail"], .string("max_worktrees"))
        fixture.runtime.release(held)
    }

    /// M1: `agent_run start` with a `tab_id` adds a member unless the tab's session already has a
    /// tree placement; an empty or unknown tab always does.
    func testSpawnIntoAnEmptyTabIsANewMember() {
        let viewModel = WindowState().agentModeViewModel
        XCTAssertEqual(viewModel.delegationSpawnTarget(tabID: nil, creatorSessionID: UUID()), .newSession)
        XCTAssertEqual(
            viewModel.delegationSpawnTarget(tabID: UUID(), creatorSessionID: UUID()), .newSession, "a tab with no bound session"
        )
    }

    /// Review M2: an `agent_run start` whose `tab_id` holds an adopted session (organizational parent,
    /// no spawn parent) or a lane is already placed: it is neither admitted, nor stamped, nor moved,
    /// and a stamp never overwrites another overseer's placement or scope.
    func testAgentRunIntoAnAlreadyPlacedSessionKeepsItsPlacementAndScope() throws {
        let session = UUID(), overseerA = UUID(), overseerB = UUID(), scopeA = UUID()
        func classify(_ placement: DelegationSpawnTargetPlacement?, by creator: UUID? = overseerB) -> DelegationSpawnTarget {
            DelegationSpawnTarget.classify(sessionID: session, placement: placement, creatorSessionID: creator)
        }
        let adopted = DelegationSpawnTargetPlacement(organizationalParentID: overseerA, delegationScopeID: scopeA)
        XCTAssertEqual(classify(adopted), .placedSession, "the organizational parent wins over any spawn parent agent_run writes")
        XCTAssertFalse(adopted.admitsStamp(by: overseerB), "another overseer never re-stamps an adopted session")
        XCTAssertFalse(adopted.admitsStamp(by: overseerA), "an existing placement is never overwritten")
        XCTAssertNil(
            try DelegationSpawnAdmission.admitOrThrow(creatorSessionID: overseerB, target: .placedSession),
            "a placed target is not admitted, so nothing is reserved or stamped"
        )

        let lane = DelegationSpawnTargetPlacement(createdByOverseerSessionID: overseerA)
        XCTAssertEqual(classify(lane, by: overseerA), .placedSession, "its own creator's start leaves a lane in place")
        XCTAssertEqual(classify(lane), .otherCreatorsLane(session), "another creator's spawn parent would move the lane")
        XCTAssertTrue(lane.admitsStamp(by: overseerA), "a lane's own creator stamps it at creation")
        XCTAssertFalse(lane.admitsStamp(by: overseerB))

        let spawned = DelegationSpawnTargetPlacement(parentSessionID: overseerA)
        XCTAssertEqual(classify(spawned), .placedSession, "a spawn parent is write-once")
        XCTAssertTrue(spawned.admitsStamp(by: overseerA), "a new child is stamped under its own spawn parent")
        XCTAssertFalse(spawned.admitsStamp(by: overseerB))

        XCTAssertEqual(classify(DelegationSpawnTargetPlacement()), .unplacedSession(session))
        XCTAssertEqual(classify(nil), .unplacedSession(session))
        XCTAssertEqual(DelegationSpawnTarget.classify(sessionID: nil, placement: nil, creatorSessionID: overseerB), .newSession)
    }

    /// Review M2 (follow-up): `agent_run`'s spawn-parent write would move another overseer's lane out
    /// of that overseer's tree, so the start is refused whenever that changes a live scope's members,
    /// even for a creator with no scope of its own.
    func testAnotherOverseersLaneIsNotMovedBetweenScopes() throws {
        let fixture = Fixture()
        let overseerA = UUID(), overseerB = UUID(), lane = UUID(), freeLane = UUID(), freeCreator = UUID()
        fixture.provenance.add(overseerA, parent: nil)
        fixture.provenance.add(overseerB, parent: nil)
        fixture.provenance.add(lane, parent: nil, laneCreator: overseerA)
        fixture.provenance.add(freeCreator, parent: nil)
        fixture.provenance.add(freeLane, parent: nil, laneCreator: freeCreator)
        try fixture.grant(overseerA, [.observe])
        XCTAssertEqual(fixture.admit(overseerB, target: .otherCreatorsLane(lane)), .targetMovesBetweenScopes(count: 1))
        XCTAssertEqual(
            fixture.admit(overseerB, target: .otherCreatorsLane(freeLane)), .unscoped,
            "a lane in no scope moves no scope's membership"
        )
        XCTAssertEqual(fixture.admit(overseerB, target: .placedSession), .unscoped)
    }

    /// Review M1: placement writes for a session with no live tab are queued per session in the order
    /// they were applied, so the last applied placement is the last written.
    func testPlacementDiskWritesRunInTheOrderTheyWereApplied() async throws {
        @MainActor final class Log {
            var entries: [Int] = []
        }
        let log = Log()
        let session = UUID()
        let first = DelegationPlacementWriteQueue.schedule(session) {
            for _ in 0 ..< 5 {
                await Task.yield()
            }
            log.entries.append(1)
        }
        let second = DelegationPlacementWriteQueue.schedule(session) { log.entries.append(2) }
        try await second.value
        try await first.value
        XCTAssertEqual(log.entries, [1, 2])
    }

    /// Review M2: an unplaced `tab_id` target joins with its whole subtree, so a scoped creator may not
    /// graft a scope anchor (or a tree holding one), and the joining subtree counts against limits.
    func testScopeAnchorTabIsNotGraftedAndAJoiningSubtreeIsCounted() throws {
        let fixture = Fixture()
        let overseer = UUID(), worker = UUID(), stranger = UUID()
        let anchor = UUID(), holder = UUID(), nestedAnchor = UUID()
        let loose = UUID(), looseChildA = UUID(), looseChildB = UUID(), single = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(worker, parent: overseer)
        fixture.provenance.add(stranger, parent: nil)
        fixture.provenance.add(anchor, parent: nil)
        fixture.provenance.add(holder, parent: nil)
        fixture.provenance.add(nestedAnchor, parent: holder)
        fixture.provenance.add(loose, parent: nil)
        fixture.provenance.add(looseChildA, parent: loose)
        fixture.provenance.add(looseChildB, parent: loose)
        fixture.provenance.add(single, parent: nil)
        try fixture.grant(overseer, [.spawn, .observe], guardrails: .init(maxLiveSessions: 4))
        try fixture.grant(anchor, [.observe])
        try fixture.grant(nestedAnchor, [.observe])

        XCTAssertEqual(fixture.admit(overseer, target: .unplacedSession(anchor)), .targetAnchorsScope, "a scope root is never grafted")
        XCTAssertEqual(fixture.admit(worker, target: .unplacedSession(anchor)), .targetAnchorsScope, "nor by a worker inside the scope")
        XCTAssertEqual(fixture.admit(overseer, target: .unplacedSession(holder)), .targetAnchorsScope, "nor a tree that holds a scope")
        XCTAssertEqual(
            fixture.admit(stranger, target: .unplacedSession(anchor)), .unscoped,
            "an unscoped creator moves no scope's membership"
        )

        // overseer + worker are live; the loose tree (its idle root is about to run) adds three to a
        // limit of four. `current` is the scope's own count.
        fixture.provenance.add(loose, parent: nil, live: false)
        XCTAssertEqual(
            fixture.admit(overseer, target: .unplacedSession(loose)),
            .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 4, current: 2))
        )
        guard case let .admitted(admission) = fixture.admit(overseer, target: .unplacedSession(single)) else {
            return XCTFail("a single unplaced session fits")
        }
        XCTAssertEqual(admission.reservation.sessions, 1)
        fixture.runtime.release(admission.reservation)

        // A joining subtree's bound worktrees count against `maxWorktrees` too.
        let busyRoot = UUID()
        fixture.provenance.add(busyRoot, parent: nil, worktrees: ["w1", "w2"])
        try fixture.grant(worker, [.observe], guardrails: .init(maxWorktrees: 1))
        XCTAssertEqual(
            fixture.admit(worker, target: .unplacedSession(busyRoot)),
            .denied(.guardrailExceeded(guardrail: .maxWorktrees, limit: 1, current: 0))
        )
    }

    /// Review S3: a `.workspace` scope's guardrails bound only its grantee and the sessions stamped
    /// with it, never an unrelated session that merely lives in the workspace.
    func testWorkspaceScopeGuardrailsBoundOnlyItsDelegatedSessions() throws {
        let fixture = Fixture()
        let workspace = UUID(), grantee = UUID(), unrelated = UUID(), delegated = UUID()
        fixture.provenance.add(grantee, parent: nil, workspace: workspace)
        fixture.provenance.add(unrelated, parent: nil, workspace: workspace)
        let scope = try fixture.grant(
            grantee, [.observe], kind: .workspace(workspaceID: workspace), guardrails: .init(maxLiveSessions: 2)
        )
        fixture.provenance.add(delegated, parent: grantee, workspace: workspace, scope: scope.id)
        let child = UUID(), grandchild = UUID(), unrelatedChild = UUID()
        fixture.provenance.add(child, parent: grantee, workspace: workspace)
        fixture.provenance.add(grandchild, parent: delegated, workspace: workspace)
        fixture.provenance.add(unrelatedChild, parent: unrelated, workspace: workspace)
        let atLimit = DelegationSpawnAdmission.Outcome.denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 6))
        XCTAssertEqual(fixture.admit(unrelated), .unscoped, "an unrelated session can still agent_run start")
        XCTAssertEqual(fixture.admit(unrelatedChild), .unscoped, "and so can its own descendants")
        XCTAssertEqual(fixture.admit(grantee), atLimit)
        XCTAssertEqual(fixture.admit(delegated), atLimit, "a session stamped with the scope is bounded by it")
        XCTAssertEqual(fixture.admit(child), atLimit, "the grantee's unstamped descendants cannot escape the limit")
        XCTAssertEqual(fixture.admit(grandchild), atLimit, "nor can a stamped session's descendants")
    }

    /// Review S2: `fork` and `worktree_create` count toward every scope the caller's creations join,
    /// not only the caller's own chain: a worker with its own unlimited scope inside an overseer's
    /// limited tree is bounded by the overseer's limits.
    func testForkAndWorktreeCreateHonorEveryScopeTheyCountToward() async throws {
        let fixture = Fixture()
        let overseer = UUID(), worker = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(worker, parent: overseer)
        fixture.provenance.add(member, parent: worker, worktrees: ["w0"])
        try fixture.grant(overseer, [.observe], guardrails: .init(maxLiveSessions: 3, maxWorktrees: 1))
        try fixture.grant(worker)

        let fork = try await fixture.value(.adminFork, caller: worker, targets: [member], key: "fork-1")
        XCTAssertEqual(fork["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(fork["guardrail"], .string("max_live_sessions"))
        XCTAssertTrue(fixture.structure.forkCalls.isEmpty)

        let worktree = try await fixture.value(.adminWorktreeCreate, caller: worker, targets: [member])
        XCTAssertEqual(worktree["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(worktree["guardrail"], .string("max_worktrees"))
        XCTAssertTrue(fixture.worktrees.created.isEmpty)
    }

    /// Review M1: two concurrent cross re-parents (A under B, B under A) both pass preflight, but each
    /// item's final check and its in-memory write are one synchronous step: one is refused as a cycle
    /// and no cycle forms.
    func testConcurrentCrossReparentsCannotFormACycle() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), x = UUID(), y = UUID()
        fixture.provenance.add(overseer, parent: nil)
        for id in [a, b, x, y] {
            fixture.provenance.add(id, parent: overseer)
        }
        try fixture.grant(overseer)
        // Every durable write suspends, so the two batches interleave item by item.
        fixture.structure.onPersist = {
            for _ in 0 ..< 5 {
                await Task.yield()
            }
        }
        async let first = fixture.value(
            .adminReparent, caller: overseer, targets: [x, a], args: ["parent_session_id": .string(b.uuidString)]
        )
        async let second = fixture.value(
            .adminReparent, caller: overseer, targets: [y, b], args: ["parent_session_id": .string(a.uuidString)]
        )
        let replies = try await [first, second]
        XCTAssertTrue(replies.flatMap(codes).contains("placement_cycle"), "\(replies)")
        let movedEndpoints = Set(fixture.structure.placements.map(\.session)).intersection([a, b])
        XCTAssertEqual(movedEndpoints.count, 1, "exactly one of the cross moves applies")
        XCTAssertNotNil(fixture.projector.organizationalAncestry(of: a), "no cycle formed")
        XCTAssertNotNil(fixture.projector.organizationalAncestry(of: b), "no cycle formed")
    }

    /// Review M1: two approved adopts racing for the last slot under `maxLiveSessions`: the second
    /// sees the first adoptee as a member (and its reservation) at its final check, so only one applies.
    func testConcurrentAdoptsAtTheLimitApplyOnlyOne() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID(), p = UUID(), q = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        fixture.provenance.add(p, parent: nil)
        fixture.provenance.add(q, parent: nil)
        let scope = try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 3))
        var cards: [UUID: UUID] = [:]
        for (adoptee, key) in [(p, "adopt-p"), (q, "adopt-q")] {
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminAdopt, caller: overseer, targets: [adoptee], key: key
            ) else { return XCTFail("adopt always raises a card, and each fits the limit on its own") }
            XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
            cards[adoptee] = card.id
        }
        fixture.structure.onPersist = {
            for _ in 0 ..< 5 {
                await Task.yield()
            }
        }
        let cardP = cards[p], cardQ = cards[q]
        async let first = fixture.value(.adminAdopt, caller: overseer, targets: [p], key: "adopt-p", confirmation: cardP)
        async let second = fixture.value(.adminAdopt, caller: overseer, targets: [q], key: "adopt-q", confirmation: cardQ)
        let replies = try await [first, second]
        XCTAssertEqual(fixture.structure.placements.count, 1, "only one adoption fits the limit: \(replies)")
        XCTAssertTrue(replies.flatMap(codes).contains("scope_guardrail_exceeded"), "\(replies)")
        XCTAssertEqual(fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil).liveSessionCount, 3)
        XCTAssertEqual(
            fixture.runtime.usageIncludingReservations(fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil))
                .liveSessionCount,
            3,
            "adopt reservations are released once placement is durable"
        )
    }

    /// M2: a `.workspace` caller cannot re-parent a session whose organizational parent lives in a
    /// closed workspace: a scope could be rooted there.
    func testWorkspaceCallerCannotReparentAcrossAnUnloadedWorkspace() async throws {
        let fixture = Fixture()
        let workspace = UUID(), caller = UUID(), source = UUID(), destination = UUID(), closedParent = UUID()
        fixture.provenance.add(caller, parent: nil, workspace: workspace)
        fixture.provenance.add(source, parent: closedParent, workspace: workspace)
        fixture.provenance.add(destination, parent: nil, workspace: workspace)
        try fixture.grant(caller, [.observe, .restructure], kind: .workspace(workspaceID: workspace))
        let reply = try await fixture.value(
            .adminReparent, caller: caller, targets: [source], args: ["parent_session_id": .string(destination.uuidString)]
        )
        XCTAssertEqual(reply["code"], .string("placement_unresolved"))
        XCTAssertTrue(fixture.structure.placements.isEmpty)
    }

    func testAdoptThroughAnUnloadedSessionIsUnresolved() async throws {
        let fixture = Fixture()
        let overseer = UUID(), adoptee = UUID(), unloadedParent = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(adoptee, parent: unloadedParent)
        try fixture.grant(overseer)
        let reply = try await fixture.value(.adminAdopt, caller: overseer, targets: [adoptee], key: "a")
        XCTAssertEqual(reply["code"], .string("placement_unresolved"))
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty, "refused before any card")
    }

    /// M3: the card lists every session that moves, with names and run state; a descendant the user
    /// unticks keeps its parent from moving.
    func testAdoptCardListsTheWholeSubtreeAndHonorsUnticks() async throws {
        let fixture = Fixture()
        let overseer = UUID(), adoptee = UUID(), child = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(adoptee, parent: nil)
        fixture.provenance.add(child, parent: adoptee, state: .running)
        fixture.names.map = [adoptee: "Research", child: "Worker"]
        try fixture.grant(overseer)
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminAdopt, caller: overseer, targets: [adoptee], key: "adopt-tree"
        ) else { return XCTFail("adopt is carded") }
        XCTAssertEqual(card.items.map(\.sessionID), [adoptee, child])
        XCTAssertEqual(card.items.map(\.title), ["Research", "Worker (running)"])
        XCTAssertTrue(card.items[1].effect.contains("Moves with Research"))

        fixture.runtime.confirmations.setItem(child, ticked: false, confirmationID: card.id)
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
        let reply = try await fixture.value(.adminAdopt, caller: overseer, targets: [adoptee], key: "adopt-tree", confirmation: card.id)
        XCTAssertEqual(items(reply)[adoptee.uuidString]?["code"], .string("subtree_not_approved"))
        XCTAssertTrue(fixture.structure.placements.isEmpty)
    }

    func testAdoptRefusesScopeAnchorsAndPostAdoptGuardrailsBeforeAnyCard() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID(), otherOverseer = UUID(), adoptee = UUID(), adopteeChild = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        fixture.provenance.add(otherOverseer, parent: nil)
        fixture.provenance.add(adoptee, parent: nil)
        fixture.provenance.add(adopteeChild, parent: adoptee)
        try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 3))
        try fixture.grant(otherOverseer, [.observe])

        let anchor = try await fixture.value(.adminAdopt, caller: overseer, targets: [otherOverseer], key: "anchor")
        XCTAssertEqual(anchor["code"], .string("adopt_target_anchors_scope"))

        // Two live members plus a live adoptee and its live child would be four.
        let limited = try await fixture.value(.adminAdopt, caller: overseer, targets: [adoptee], key: "limit")
        XCTAssertEqual(limited["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(limited["guardrail"], .string("max_live_sessions"))
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
    }

    func testReparentEnforcesMaxDepthOnTheMovedSubtree() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), a1 = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(a1, parent: a)
        fixture.provenance.add(b, parent: overseer)
        try fixture.grant(overseer, guardrails: .init(maxDepth: 2))
        let reply = try await fixture.value(.adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(b.uuidString)])
        XCTAssertEqual(reply["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(reply["guardrail"], .string("max_depth"))
        XCTAssertEqual(reply["current"], .int(3))
        XCTAssertTrue(fixture.structure.placements.isEmpty)
    }

    /// S1: authority (lease and membership) is re-checked at the write itself, for immediate and
    /// deferred binds.
    func testBindsRecheckLeaseAndMembershipAtTheWrite() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID(), queued = UUID(), outsideRoot = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        fixture.provenance.add(queued, parent: overseer)
        fixture.provenance.add(outsideRoot, parent: nil)
        let scope = try fixture.grant(overseer)

        // A deferred bind whose target leaves the scope before its idle boundary never applies.
        fixture.worktrees.idle[queued] = false
        _ = try await fixture.value(
            .adminWorktreeBind, caller: overseer, targets: [queued], args: ["worktree": .string("w-q"), "apply": .string("next_boundary")]
        )
        fixture.provenance.add(queued, parent: overseer, org: outsideRoot)
        fixture.worktrees.becomeIdle(queued)
        await fixture.worktreeHandler.settleDeferredBinds()
        XCTAssertEqual(fixture.worktreeHandler.deferredOutcomes[queued], .revoked)

        // A revocation landing mid-await (inside the host, before the write) stops the bind.
        fixture.worktrees.beforeWrite = { fixture.runtime.revoke(scopeID: scope.id) }
        let reply = try await fixture.value(.adminWorktreeBind, caller: overseer, targets: [member], args: ["worktree": .string("w1")])
        XCTAssertEqual(items(reply)[member.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
    }

    /// S3: binding a released worktree clears its stale mark, and inventory judges `unbound` and
    /// `released` against every loaded session's bindings.
    func testBindClearsTheStaleMarkAndInventoryCountsBindingsOutsideTheScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID(), elsewhere = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer)
        fixture.ownership.markReleased([WorktreeHost.summary("w-old")], bySessionID: overseer, at: Date())
        _ = try await fixture.value(.adminWorktreeBind, caller: overseer, targets: [member], args: ["worktree": .string("w-old")])
        XCTAssertNil(fixture.ownership.record(worktreeID: "w-old")?.releasedAt)

        _ = try await fixture.value(.adminWorktreeCreate, caller: overseer, targets: [member], args: ["bind": .bool(false)])
        fixture.ownership.markReleased([WorktreeHost.summary("wt-1")], bySessionID: overseer, at: Date())
        fixture.worktrees.boundElsewhere["wt-1"] = [elsewhere]
        let inventory = try await fixture.value(.adminWorktreeInventory, caller: overseer)
        let row = try XCTUnwrap(inventory["worktrees"]?.arrayValue?.compactMap(\.objectValue).first { $0["worktree_id"] == .string("wt-1") })
        XCTAssertEqual(row["stale_flags"], .array([]), "bound elsewhere: neither unbound nor released")
        XCTAssertEqual(row["bound_session_ids"], .array([]), "a non-member is never named")
        XCTAssertNil(row["bound_outside_scope_count"], "scope-restricted: sessions outside the scope are not counted either")
        XCTAssertFalse(String(describing: inventory).contains(elsewhere.uuidString))
    }

    func testUnlinkStopsThroughTheBridgeAndRechecksBeforeTheStop() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        let scope = try fixture.grant(overseer)
        fixture.structure.links[Pair(observer: overseer, target: a)] = DomainAgentSessionLinkCapability.managed
        fixture.structure.links[Pair(observer: overseer, target: b)] = DomainAgentSessionLinkCapability.managed
        let first = try await fixture.value(.adminUnlink, caller: overseer, targets: [a])
        XCTAssertEqual(items(first)[a.uuidString]?["result"], .string("unlinked"))
        XCTAssertEqual(fixture.structure.stopped, [Pair(observer: overseer, target: a)])

        // Review S4: the target leaving the scope during the lookup (a membership change, not a
        // revocation) also stops the unlink.
        let c = UUID(), outside = UUID()
        fixture.provenance.add(c, parent: overseer)
        fixture.provenance.add(outside, parent: nil)
        fixture.structure.links[Pair(observer: overseer, target: c)] = DomainAgentSessionLinkCapability.managed
        fixture.structure.onActiveLink = { fixture.provenance.add(c, parent: overseer, org: outside) }
        let moved = try await fixture.value(.adminUnlink, caller: overseer, targets: [c])
        XCTAssertEqual(items(moved)[c.uuidString]?["code"], .string("link_failed"))
        XCTAssertNotNil(fixture.structure.links[Pair(observer: overseer, target: c)], "a non-member's link is not stopped")

        fixture.structure.onActiveLink = { fixture.runtime.revoke(scopeID: scope.id) }
        let second = try await fixture.value(.adminUnlink, caller: overseer, targets: [b])
        XCTAssertEqual(items(second)[b.uuidString]?["code"], .string("link_failed"))
        XCTAssertNotNil(fixture.structure.links[Pair(observer: overseer, target: b)], "nothing was stopped")
    }

    func testLinkAboveTheThresholdRaisesOneCard() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        try fixture.grant(overseer, guardrails: .init(bulkConfirmationThreshold: 1))
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminLink, caller: overseer, targets: [a, b], key: "bulk-link"
        ) else { return XCTFail("two links over a threshold of one are carded") }
        XCTAssertEqual(card.reason, .bulkThreshold)
        XCTAssertEqual(Set(card.items.map(\.sessionID)), [a, b])
        XCTAssertTrue(fixture.structure.added.isEmpty)
    }

    func testForkReplayIsBoundToTheCutoffAndReportsJoinedScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID(), cutoff = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer)
        let args: [String: Value] = ["up_to_item_id": .string(cutoff.uuidString)]
        _ = try await fixture.value(.adminFork, caller: overseer, targets: [member], args: args, key: "k")
        let replay = try await fixture.value(.adminFork, caller: overseer, targets: [member], args: args, key: "k")
        XCTAssertEqual(replay["result"], .string("replayed"))
        XCTAssertEqual(replay["joined_scope"], .bool(true))
        let other = try await fixture.value(.adminFork, caller: overseer, targets: [member], key: "k")
        XCTAssertEqual(other["result"], .string("idempotency_conflict"), "a different cutoff is a different fork")
        XCTAssertEqual(fixture.structure.forkCalls.count, 1)
    }

    func testWorktreeOwnershipStorePreservesUnsupportedLegacyBytesWithoutVetoingCurrentProvenance() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wt-ownership-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let backups = directory.appendingPathComponent("Backups")

        try Data(#"{"version": 99, "worktrees": []}"#.utf8).write(to: fileURL)
        let future = WorktreeOwnershipStore()
        await future.bootstrap(fileURL: fileURL, backupsDirectoryURL: backups)
        XCTAssertEqual(future.loadState, .ready)
        future.markReleased([WorktreeHost.summary("w")], bySessionID: UUID(), at: Date())
        await future.flushPersistence()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), #"{"version": 99, "worktrees": []}"#, "a future file is preserved")

        try Data("not json".utf8).write(to: fileURL)
        let corrupt = WorktreeOwnershipStore()
        await corrupt.bootstrap(fileURL: fileURL, backupsDirectoryURL: backups)
        XCTAssertEqual(corrupt.loadState, .ready)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "not json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
        let database = OverseerContinuityStore(databaseURL: directory.appendingPathComponent("Overseer/continuity.sqlite"), profile: "temporary-overseer")
        XCTAssertEqual(try database.legacySources().count, 2)
        XCTAssertEqual(future.continuityStatus.saveState, "saved")
    }

    func testWorktreeContinuityFailureKeepsLiveCreationAndReleaseAndRetries() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wt-continuity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let gate = DelegationScopeFileWriteGate()
        let ownership = WorktreeOwnershipStore(beforeCommit: { try gate.check() })
        await ownership.bootstrap(fileURL: file, backupsDirectoryURL: nil)
        gate.setFailing(true)
        let creator = UUID(), scope = UUID()
        ownership.recordCreation(
            .init(worktreeID: "w", repositoryID: "r", repoRootPath: "/r", path: "/managed/w", branch: nil, isPrunable: false),
            createdBySessionID: creator,
            delegationScopeID: scope,
            at: Date(timeIntervalSince1970: 100)
        )
        await ownership.flushPersistence()
        XCTAssertEqual(ownership.continuityStatus.saveState, "failed")
        XCTAssertEqual(ownership.record(worktreeID: "w")?.createdBySessionID, creator)
        ownership.markReleased([WorktreeHost.summary("w")], bySessionID: creator, at: Date(timeIntervalSince1970: 200))
        XCTAssertTrue(ownership.ownedUnreleasedWorktreeIDs(createdBy: [creator]).isEmpty)
        await ownership.flushPersistence()
        gate.setFailing(false)
        await ownership.flushPersistence()
        XCTAssertEqual(ownership.continuityStatus.saveState, "saved")
        let restored = WorktreeOwnershipStore()
        await restored.bootstrap(fileURL: file, backupsDirectoryURL: nil)
        XCTAssertEqual(restored.record(worktreeID: "w")?.createdBySessionID, creator)
        XCTAssertEqual(restored.record(worktreeID: "w")?.delegationScopeID, scope)
        XCTAssertEqual(restored.record(worktreeID: "w")?.releasedAt, Date(timeIntervalSince1970: 200))
    }

    /// The pre-load stale mark is merged onto the durable ownership row, never lost.
    func testWorktreeOwnershipStoreMergesAPreLoadReleaseOntoTheDurableRow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wt-ownership-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let creator = UUID()
        let first = WorktreeOwnershipStore()
        await first.bootstrap(fileURL: fileURL, backupsDirectoryURL: nil)
        first.recordCreation(
            SessionAdminWorktreeInfo(worktreeID: "w1", repositoryID: "r", repoRootPath: "/r", path: "/m/w1", branch: nil, isPrunable: false),
            createdBySessionID: creator, delegationScopeID: UUID(), at: Date(timeIntervalSince1970: 100)
        )
        await first.flushPersistence()

        let second = WorktreeOwnershipStore()
        second.markReleased([WorktreeHost.summary("w1")], bySessionID: creator, at: Date(timeIntervalSince1970: 200))
        await second.bootstrap(fileURL: fileURL, backupsDirectoryURL: nil)
        let row = try XCTUnwrap(second.record(worktreeID: "w1"))
        XCTAssertEqual(row.createdBySessionID, creator, "the durable creator survives")
        XCTAssertEqual(row.releasedAt, Date(timeIntervalSince1970: 200), "the pre-load release survives")
        await second.flushPersistence()
        let third = WorktreeOwnershipStore()
        await third.bootstrap(fileURL: fileURL, backupsDirectoryURL: nil)
        XCTAssertEqual(third.record(worktreeID: "w1"), row, "The merged release must be a committed row transition, not just a projection")
    }

    /// Production wiring: structure ops registered through Lane B's front door get filter targeting,
    /// preview (which runs preflight), and apply-on-approval.
    func testStructureOpsThroughTheProductionFrontDoor() async throws {
        typealias Organizing = SessionAdminOrganizingOperationTests
        let overseer = UUID(), a = UUID(), b = UUID(), outsider = UUID(), workspace = UUID()
        let provenance = Provenance()
        let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        let organizer = Organizing.FakeOrganizer()
        let links = Organizing.FakeLinks()
        for (id, parent) in [(overseer, nil), (a, overseer), (b, overseer), (outsider, nil)] as [(UUID, UUID?)] {
            provenance.add(id, parent: parent, workspace: workspace)
            inventoryProvenance.add(id, parent: parent, workspace: workspace)
            organizer.add(id, workspace: workspace, name: id == outsider ? "Outsider" : "Member")
        }
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        // The overseer's tab, live-bound to it: cards are presented and approved only there.
        let callerTab = UUID()
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector,
            inventory: Organizing.FakeInventory(organizer: organizer, provenance: inventoryProvenance, links: links, now: Date()),
            liveBoundSession: { $0 == callerTab ? overseer : nil }
        )
        frontDoor.registerOrganizingHandlers(backend: organizer, links: links)
        let host = StructureHost(provenance: provenance)
        let worktreeHost = WorktreeHost()
        frontDoor.registerStructureHandlers(
            scopes: runtime, worktreeOwnership: WorktreeOwnershipStore(), projector: projector,
            structureHost: host, worktreeHost: worktreeHost
        )
        let request = try runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: DomainDelegationScopeCapability.manageTreePreset, guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try runtime.approve(requestID: request.id).get()
        func perform(
            _ operation: DomainAgentSessionTargetOperation,
            targets: [UUID] = [],
            args: [String: Value] = [:],
            key: String? = nil,
            preview: Bool = false
        ) async throws -> AgentSessionAdministrationOutcome {
            try await frontDoor.perform(.init(
                operation: operation, caller: .agentSession(overseer), callerTabID: callerTab, targetSessionIDs: targets,
                idempotencyKey: key, preview: preview, arguments: args
            ))
        }

        // Preview runs the handler preflight: the refusal a real call would return.
        guard case let .completed(previewed) = try await perform(
            .adminLink, targets: [b], args: ["observer_session_id": .string(a.uuidString)], preview: true
        ) else { return XCTFail("preview completes") }
        XCTAssertEqual(previewed.objectValue?["code"], .string("observer_must_be_caller"))

        // Filter targeting: every loaded member except the caller (control never targets itself).
        guard case .completed = try await perform(
            .adminSetModel, args: ["filter": .object(["workspace": .string(workspace.uuidString)]), "model_id": .string("claudeCode:opus")]
        ) else { return XCTFail("filtered set_model completes") }
        XCTAssertEqual(Set(host.modelCalls.map(\.0)), [a, b])

        // Apply-on-approval: the approved adopt card applies without a second call.
        guard case let .pendingConfirmation(card, _) = try await perform(.adminAdopt, targets: [outsider], key: "adopt") else {
            return XCTFail("adopt is carded")
        }
        await frontDoor.approveAndApply(confirmationID: card.id, presentedTabID: callerTab, presentedSessionID: overseer)
        XCTAssertEqual(host.placements.single?.session, outsider)
        XCTAssertEqual(host.placements.single?.parent, overseer)
        XCTAssertNotNil(frontDoor.appliedResult(forConfirmation: card.id))

        // The front door's idempotency ledger replays a changed result: a retry never creates twice.
        guard case let .completed(created) = try await perform(.adminWorktreeCreate, targets: [a], key: "wc"),
              case let .completed(replayed) = try await perform(.adminWorktreeCreate, targets: [a], key: "wc")
        else { return XCTFail("worktree_create completes") }
        XCTAssertEqual(created.objectValue?["changed_count"], .int(1))
        XCTAssertEqual(replayed.objectValue?["idempotent_replay"], .bool(true))
        XCTAssertEqual(worktreeHost.created.count, 1)
    }

    /// The user's adopt card lists the whole subtree; every agent-facing reply (preview,
    /// pending_confirmation, confirmation_status before and after apply, confirmation_mismatch) shows
    /// only the adoptee the caller named, its descendant count, and aggregates — never an outside
    /// descendant's ID or title.
    func testAgentFacingAdoptRepliesNeverRevealOutsideDescendants() async throws {
        for targetOrder in 0 ... 2 {
            try await assertAgentFacingAdoptRepliesHideOutsideTitles(targetOrder: targetOrder)
        }
    }

    /// A descendant already in the caller's scope is shown normally; one outside it is only counted.
    func testAdoptProjectionShowsMemberDescendantsAndCountsOutsideOnes() {
        let adoptee = UUID(), member = UUID(), outside = UUID()
        let items = [
            // A retained human card may still carry a title-bearing descendant effect after promotion.
            BatchConfirmationItem(sessionID: adoptee, title: "Research", effect: "Moves with PRIVATE_OUTSIDE_TITLE (running) (descendant)"),
            BatchConfirmationItem(sessionID: member, title: "KnownWorker", effect: "Moves with Research (descendant)"),
            BatchConfirmationItem(sessionID: outside, title: "SecretWorker", effect: "Moves with Research (descendant)")
        ]
        let layout = SessionAdminAdoptCardProjection.Layout(
            adoptees: [adoptee], descendantsByAdoptee: [adoptee: [member, outside]],
            runningSessionIDs: [outside], memberDescendants: [member]
        )
        let rows = SessionAdminAdoptCardProjection.agentItems(items, layout: layout, approved: [adoptee, member])
            .compactMap(\.objectValue)
        XCTAssertEqual(rows.map { $0["session_id"] }, [.string(adoptee.uuidString), .string(member.uuidString)])
        XCTAssertEqual(rows[0]["descendant_count"], .int(2))
        XCTAssertEqual(rows[0]["all_descendants_approved"], .bool(false))
        XCTAssertNil(rows[0]["title"], "the adoptee's title is not the caller's to see")
        XCTAssertEqual(rows[1]["title"], .string("KnownWorker"))
        XCTAssertEqual(rows[1]["moves_with_session_id"], .string(adoptee.uuidString))
        XCTAssertEqual(layout.visibleSessionIDs, [adoptee, member])
        let aggregates = SessionAdminAdoptCardProjection.aggregates(items, layout: layout)
        XCTAssertEqual(aggregates["total_session_count"], .int(3))
        XCTAssertEqual(aggregates["running_session_count"], .int(1))
        let rendered = String(describing: Value.array(rows.map(Value.object)))
        XCTAssertFalse(rendered.contains(outside.uuidString))
        XCTAssertFalse(rendered.contains("SecretWorker"))
        XCTAssertFalse(rendered.contains("Research"))
        XCTAssertFalse(rendered.contains("PRIVATE_OUTSIDE_TITLE"))
        XCTAssertEqual(rows[0]["effect"], .string("Bring into this delegation scope"))
    }

    func testWorktreeMigrationAndRejectedRowDoNotLoseOwnershipOrBlockRelease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wt-migration-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let creator = UUID(), scope = UUID()
        let legacy = WorktreeOwnershipRecord(worktreeID: "saved", path: "/r/saved", createdBySessionID: creator, delegationScopeID: scope, createdAt: Date(timeIntervalSince1970: 1))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(WorktreeOwnershipDocument(version: 1, worktrees: [legacy]))
        try bytes.write(to: file)
        let gate = DelegationScopeFileWriteGate()
        let store = WorktreeOwnershipStore(beforeCommit: { try gate.check() })
        await store.bootstrap(fileURL: file, backupsDirectoryURL: nil, legacyPolicy: .sameProfile)
        XCTAssertEqual(store.ownedUnreleasedWorktreeIDs(createdBy: [creator]), ["saved"])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        gate.setRejection(.revisionConflict)
        store.recordCreation(.init(worktreeID: "rejected", repositoryID: "r", repoRootPath: "/r", path: "/r/rejected", branch: "b", isPrunable: false), createdBySessionID: creator, delegationScopeID: scope, at: Date())
        await store.flushPersistence()
        gate.setRejection(nil)
        store.markReleased([WorktreeHost.summary("saved")], bySessionID: creator, at: Date(timeIntervalSince1970: 2))
        await store.flushPersistence()
        XCTAssertEqual(store.continuityStatus.saveState, "failed", "Retain the rejected operation diagnostic while later rows progress")
        let restart = WorktreeOwnershipStore()
        await restart.bootstrap(fileURL: file, backupsDirectoryURL: nil)
        XCTAssertEqual(restart.record(worktreeID: "saved")?.releasedAt, Date(timeIntervalSince1970: 2))
        XCTAssertNil(restart.record(worktreeID: "rejected"))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testWorktreeOwnershipStoreRoundTripsAndMarksReleased() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wt-ownership-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let store = WorktreeOwnershipStore()
        await store.bootstrap(fileURL: fileURL, backupsDirectoryURL: directory.appendingPathComponent("Backups"))
        let creator = UUID(), scope = UUID()
        store.recordCreation(
            SessionAdminWorktreeInfo(worktreeID: "w1", repositoryID: "r", repoRootPath: "/r", path: "/m/w1", branch: "b", isPrunable: false),
            createdBySessionID: creator, delegationScopeID: scope, at: Date(timeIntervalSince1970: 100)
        )
        store.markReleased([WorktreeHost.summary("w1")], bySessionID: creator, at: Date(timeIntervalSince1970: 200))
        await store.flushPersistence()
        XCTAssertTrue(store.ownedUnreleasedWorktreeIDs(createdBy: [creator]).isEmpty)

        let reloaded = WorktreeOwnershipStore()
        await reloaded.bootstrap(fileURL: fileURL, backupsDirectoryURL: nil)
        let row = try XCTUnwrap(reloaded.record(worktreeID: "w1"))
        XCTAssertEqual(row.createdBySessionID, creator)
        XCTAssertEqual(row.delegationScopeID, scope)
        XCTAssertEqual(row.releasedAt, Date(timeIntervalSince1970: 200))
    }
}
