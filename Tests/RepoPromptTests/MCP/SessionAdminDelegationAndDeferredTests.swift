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
final class DelegationCommitFenceTests: XCTestCase {
    func testGrantApprovalReReadsBindingAndRejectsAnotherPhysicalWindow() async throws {
        let first = WindowState(), second = WindowState()
        addTeardownBlock { @MainActor in
            await first.tearDown()
            await second.tearDown()
        }
        await first.workspaceManager.awaitInitialized()
        await second.workspaceManager.awaitInitialized()
        let requester = UUID()
        let catalogTab = ComposeTabState(name: "Catalog-only requester", activeAgentSessionID: requester)
        var originalWorkspace = WorkspaceModel(name: "Original requester", repoPaths: [], isSavedWorkspace: false)
        originalWorkspace.isEphemeral = true
        originalWorkspace.composeTabs = [catalogTab]
        first.workspaceManager.workspaces.append(originalWorkspace)
        let tab = catalogTab.id
        let session = AgentModeViewModel.TabSession(tabID: tab)
        first.agentModeViewModel.test_installLiveSession(session)
        _ = try XCTUnwrap(first.agentModeViewModel.test_installPersistentSessionBinding(sessionID: requester, on: session))
        // A different window knows the saved carrier without presenting its Agent session.
        // Exercise the real catalog lookup; do not fabricate a physical endpoint.
        var catalog = WorkspaceModel(name: "Inactive catalog copy", repoPaths: [], isSavedWorkspace: false)
        catalog.isEphemeral = true
        catalog.composeTabs = [catalogTab]
        second.workspaceManager.workspaces.append(catalog)
        XCTAssertNil(second.agentModeViewModel.sessions[tab])
        XCTAssertEqual(
            second.agentModeViewModel.explicitActiveSessionID(for: tab),
            requester,
            "the old lookup sees the non-presenting catalog copy"
        )
        var windows = [first, second]
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, windows: { windows }, notifyCatalogChanged: { _ in })
        let request = try runtime.requestScope(
            requesterSessionID: requester, requesterTabID: tab, kind: .tree(rootSessionID: requester),
            capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        XCTAssertEqual(request.requesterWindowID, first.windowID)
        func approve(in window: WindowState) -> Bool {
            if case .success = runtime.approve(
                requestID: request.id, presentedWindowID: window.windowID,
                presentedTabID: tab, presentedSessionID: requester
            ) { return true }
            return false
        }

        XCTAssertFalse(approve(in: second), "catalog knowledge does not grant physical presentation authority")
        XCTAssertEqual(runtime.requests[request.id]?.state, .pending)
        XCTAssertFalse(runtime.hasLiveScope(grantedTo: requester))

        // No render/task cancellation runs between the rebind and the stale button callback.
        _ = try XCTUnwrap(first.agentModeViewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: session))
        XCTAssertFalse(approve(in: first))
        XCTAssertEqual(runtime.requests[request.id]?.state, .pending)
        XCTAssertFalse(runtime.hasLiveScope(grantedTo: requester))

        let originalBinding = try XCTUnwrap(first.agentModeViewModel.test_installPersistentSessionBinding(sessionID: requester, on: session))
        guard case let .unique(originalWriter) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: requester) else {
            return XCTFail("The original presenter must have the exact writer")
        }
        let otherSession = AgentModeViewModel.TabSession(tabID: tab)
        second.agentModeViewModel.test_installLiveSession(otherSession)
        XCTAssertEqual(second.agentModeViewModel.runtimeSessionStore.bindingRejection(requester, on: otherSession), .conflictingWriter)
        XCTAssertNil(second.agentModeViewModel.test_installPersistentSessionBinding(sessionID: requester, on: otherSession))
        XCTAssertNil(otherSession.persistentSessionBindingIdentity)
        XCTAssertNil(otherSession.activeAgentSessionID)
        XCTAssertEqual(session.persistentSessionBindingIdentity, originalBinding)
        XCTAssertTrue(originalWriter.isCurrent, "refusal cannot replace or invalidate the originating writer")
        guard case let .unique(currentWriter) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: requester) else {
            return XCTFail("The refused presenter must leave no claim")
        }
        XCTAssertEqual(currentWriter.identity, originalWriter.identity)
        XCTAssertTrue(currentWriter.session === session)
        windows = [second]
        XCTAssertFalse(approve(in: second), "matching IDs in a different physical window are not the presented request")
        windows = [first, second]
        XCTAssertFalse(approve(in: second), "a refused second presenter cannot approve")
        XCTAssertEqual(runtime.requests[request.id]?.state, .pending)
        XCTAssertTrue(approve(in: first), "the original physical window's current explicit binding can approve despite a metadata replica")
        XCTAssertTrue(runtime.hasLiveScope(grantedTo: requester))
    }

    func testModelAndEffortCannotCommitAfterTargetLeavesScopeDuringHostSuspension() async throws {
        for operation in [DomainAgentSessionTargetOperation.adminSetModel, .adminSetEffort] {
            let fixture = SessionAdminStructureTests.Fixture()
            let root = UUID(), target = UUID()
            fixture.provenance.add(root, parent: nil)
            fixture.provenance.add(target, parent: root)
            let scope = try fixture.grant(root, [.control])
            let host = ConfigurationHost()
            let context = SessionAdminHandlerContext(scopes: fixture.runtime, projector: fixture.projector)
            fixture.core.register(SessionAdminLifecycleHandler(context: context, host: host))
            host.beforeCommit = {
                await Task.yield()
                fixture.provenance.add(target, parent: nil, org: UUID())
            }
            let args: [String: Value] = operation == .adminSetModel
                ? ["model_id": .string("claudeCode:opus")] : ["effort": .string("high")]
            let blocked = try await fixture.value(operation, caller: root, targets: [target], args: args)
            XCTAssertEqual(blocked["changed_count"], .int(0))
            XCTAssertEqual(host.committed, [])
            XCTAssertEqual(host.attempts, 1)
            XCTAssertEqual(
                fixture.runtime.record(id: scope.id)?.generation,
                scope.generation,
                "the lease remains current; membership loss alone must fence the write"
            )

            fixture.provenance.add(target, parent: root)
            host.beforeCommit = { await Task.yield() }
            let applied = try await fixture.value(operation, caller: root, targets: [target], args: args)
            XCTAssertEqual(applied["changed_count"], .int(1))
            XCTAssertEqual(host.committed, [target])
        }
    }

    private final class ConfigurationHost: SessionAdminStructureHost {
        var beforeCommit: @MainActor () async -> Void = {}
        var committed: [UUID] = []
        var attempts = 0

        private func commit(_ id: UUID, authorized: @escaping @MainActor () -> Bool) async -> SessionAdminLifecycleOutcome {
            attempts += 1
            await beforeCommit()
            guard authorized() else { return .blocked("authority ended") }
            committed.append(id)
            return .applied(changed: true, fields: [:])
        }

        func setModel(sessionID: UUID, modelID _: String, isStillAuthorized: @escaping @MainActor () -> Bool) async -> SessionAdminLifecycleOutcome {
            await commit(sessionID, authorized: isStillAuthorized)
        }

        func setEffort(sessionID: UUID, effort _: String, isStillAuthorized: @escaping @MainActor () -> Bool) async -> SessionAdminLifecycleOutcome {
            await commit(sessionID, authorized: isStillAuthorized)
        }

        var mintedLinkCapabilities: Set<DomainAgentSessionLinkCapability> {
            []
        }

        func commitOrganizationalPlacement(sessionID _: UUID, parentID _: UUID, delegationScopeID _: UUID?) throws -> DelegationPlacementCommit? {
            XCTFail("unexpected placement")
            return nil
        }

        func activeLinkCapabilities(observer _: UUID, target _: UUID) async -> Set<DomainAgentSessionLinkCapability>? {
            XCTFail("unexpected link lookup")
            return nil
        }

        func addLink(observer _: UUID, target _: UUID, isStillAuthorized _: @escaping @MainActor () -> Bool) async -> SessionAdminLinkOutcome {
            XCTFail("unexpected add link")
            return .revoked
        }

        func stopLink(observer _: UUID, target _: UUID, isStillAuthorized _: @escaping @MainActor () -> Bool) async -> SessionAdminLinkOutcome {
            XCTFail("unexpected stop link")
            return .revoked
        }

        func fork(
            sessionID _: UUID,
            upToItemID _: UUID?,
            isStillAuthorized _: @escaping @MainActor () -> Bool
        ) async throws -> UUID {
            throw SessionAdminHostError.sessionUnavailable
        }
    }
}

// MARK: - SessionAdminDeferredOutcomeTests regressions

@MainActor
final class SessionAdminDeferredOutcomeTests: XCTestCase {
    func testFailedDeferredBindIsVisibleOnlyWhileTargetRemainsScopeMember() async throws {
        let fixture = SessionAdminStructureTests.Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        let host = Host(base: fixture.worktrees)
        host.failBinding = true
        let handler = SessionAdminWorktreeHandler(
            context: .init(scopes: fixture.runtime, projector: fixture.projector), host: host, ownership: fixture.ownership
        )
        fixture.core.register(handler)
        fixture.worktrees.idle[target] = false
        let queued = try await fixture.value(
            .adminWorktreeBind,
            caller: caller,
            targets: [target],
            args: ["worktree": .string("test-worktree"), "apply": .string("next_boundary")]
        )
        XCTAssertEqual(queued["items"]?.arrayValue?.first?.objectValue?["result"], .string("queued"))
        fixture.worktrees.becomeIdle(target)
        await handler.settleDeferredBinds()
        XCTAssertNil(handler.pendingBinds[target])
        let inventory = try await fixture.value(.adminWorktreeInventory, caller: caller)
        let outcome = try XCTUnwrap(inventory["deferred_outcomes"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(outcome["session_id"], .string(target.uuidString))
        XCTAssertEqual(outcome["result"], .string("not_applied"))
        XCTAssertEqual(outcome["code"], .string("bind_failed"))
        XCTAssertEqual(outcome["detail"], .string("test_bind_failure"))
        // Full error contract on the deferred outcome, not just a code and free text.
        // An unclassified failure (for example a missing worktree path) is not retryable unchanged.
        XCTAssertEqual(outcome["subreason"], .string("bind_error"))
        XCTAssertEqual(outcome["retryable"], .bool(false))
        XCTAssertEqual(outcome["affected"], .array([.string(target.uuidString)]))
        XCTAssertEqual(outcome["next_call"]?.objectValue?["arguments"]?.objectValue?["op"], .string("scope_status"))
        XCTAssertEqual(inventory["pending_binds"], .array([]))
        fixture.provenance.add(target, parent: nil, org: UUID())
        let restricted = try await fixture.value(.adminWorktreeInventory, caller: caller)
        XCTAssertEqual(restricted["deferred_outcomes"], .array([]), "A prior outcome must not disclose an out-of-scope target")
    }

    func testDeferredBindFailureOutcomesClassifyPermanentVsRetryableRecovery() async throws {
        let cases: [(
            label: String,
            bindingError: SessionAdminHostError,
            subreason: String,
            retryable: Bool,
            expectedNextOp: String,
            includesOriginalBindTarget: Bool
        )] = [
            (
                label: "permanent limit refusal points at scope_status",
                bindingError: .guardrailExceeded(limit: 1, current: 1),
                subreason: "worktree_limit_reached",
                retryable: false,
                expectedNextOp: "scope_status",
                includesOriginalBindTarget: false
            ),
            (
                label: "transient idle-boundary timeout retries complete bind call",
                bindingError: .notIdle,
                subreason: "no_idle_boundary",
                retryable: true,
                expectedNextOp: "worktree_bind",
                includesOriginalBindTarget: true
            )
        ]

        for scenario in cases {
            let fixture = SessionAdminStructureTests.Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            let host = Host(base: fixture.worktrees)
            host.bindingError = scenario.bindingError
            let handler = SessionAdminWorktreeHandler(
                context: .init(scopes: fixture.runtime, projector: fixture.projector), host: host, ownership: fixture.ownership
            )
            fixture.core.register(handler)
            fixture.worktrees.idle[target] = false
            let queued = try await fixture.value(
                .adminWorktreeBind,
                caller: caller,
                targets: [target],
                args: ["worktree": .string("test-worktree"), "apply": .string("next_boundary")]
            )
            XCTAssertEqual(queued["items"]?.arrayValue?.first?.objectValue?["result"], .string("queued"), scenario.label)
            fixture.worktrees.becomeIdle(target)
            await handler.settleDeferredBinds()
            XCTAssertNil(handler.pendingBinds[target], scenario.label)
            let inventory = try await fixture.value(.adminWorktreeInventory, caller: caller)
            let outcome = try XCTUnwrap(inventory["deferred_outcomes"]?.arrayValue?.first?.objectValue, scenario.label)
            XCTAssertEqual(outcome["session_id"], .string(target.uuidString), scenario.label)
            XCTAssertEqual(outcome["result"], .string("not_applied"), scenario.label)
            XCTAssertEqual(outcome["code"], .string("bind_failed"), scenario.label)
            XCTAssertEqual(outcome["subreason"], .string(scenario.subreason), scenario.label)
            XCTAssertEqual(outcome["retryable"], .bool(scenario.retryable), scenario.label)
            let recovery = outcome["next_call"]?.objectValue?["arguments"]?.objectValue
            XCTAssertEqual(recovery?["op"], .string(scenario.expectedNextOp), scenario.label)
            if scenario.includesOriginalBindTarget {
                XCTAssertEqual(recovery?["session_id"], .string(target.uuidString), scenario.label)
                XCTAssertEqual(recovery?["worktree"], .string("test-worktree"), scenario.label)
            }
            XCTAssertEqual(inventory["pending_binds"], .array([]), scenario.label)
        }
    }

    func testWorktreeInventoryRefusesRevocationAndMembershipChangeDuringPrunabilityAwait() async throws {
        for revoke in [true, false] {
            let fixture = SessionAdminStructureTests.Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            let scope = try fixture.grant(caller)
            fixture.worktrees.bound[target] = [SessionAdminStructureTests.WorktreeHost.summary("private-worktree")]
            let host = Host(base: fixture.worktrees)
            host.onPrunability = {
                if revoke { fixture.runtime.revoke(scopeID: scope.id) }
                else { fixture.provenance.add(target, parent: nil, org: UUID()) }
            }
            fixture.core.register(SessionAdminWorktreeHandler(
                context: .init(scopes: fixture.runtime, projector: fixture.projector), host: host, ownership: fixture.ownership
            ))
            do {
                _ = try await fixture.value(.adminWorktreeInventory, caller: caller)
                XCTFail("A pre-await inventory must not disclose after authority changes")
            } catch {
                XCTAssertEqual(String(describing: error), String(describing: SessionAdminMCPToolService.unavailableError))
            }
        }
    }

    func testWorktreeInventoryRefusesExpiryDuringPrunabilityAwait() async throws {
        for nested in [false, true] {
            for elapsed in [59.0, 60.0, 61.0] {
                var clock = Date(timeIntervalSince1970: 2_000_000)
                let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, now: { clock }, notifyCatalogChanged: { _ in })
                let fixture = SessionAdminStructureTests.Fixture()
                let root = UUID(), caller = nested ? UUID() : root, target = UUID()
                fixture.provenance.add(root, parent: nil)
                if nested { fixture.provenance.add(caller, parent: root) }
                fixture.provenance.add(target, parent: caller)
                let request = try runtime.requestScope(
                    requesterSessionID: root, requesterTabID: nil, kind: .tree(rootSessionID: root),
                    capabilities: [.observe, .spawn], guardrails: .init(), expiresInSeconds: 60,
                    reason: nil, idempotencyKey: nil
                ).get()
                let parent = try runtime.approve(requestID: request.id).get()
                let scope: DomainDelegationScopeRecord
                if nested {
                    let proof = try XCTUnwrap(fixture.projector.membershipProof(for: caller, in: parent.grant))
                    scope = try runtime.attenuate(
                        parentScopeID: parent.id, presentedGeneration: parent.generation, caller: .agentSession(root),
                        newGranteeSessionID: caller, newGranteeMemberships: [proof], capabilities: [.observe],
                        guardrails: parent.grant.guardrails
                    ).get()
                } else {
                    scope = parent
                }
                fixture.worktrees.bound[target] = [SessionAdminStructureTests.WorktreeHost.summary("private-worktree")]
                let host = Host(base: fixture.worktrees)
                host.onPrunability = {
                    clock = clock.addingTimeInterval(elapsed)
                    // The nested grant inherits the parent's deadline: this covers cascade, not
                    // an independently isolated ancestor-only expiry. No record read refreshes it.
                    XCTAssertEqual(runtime.authorization.scopeChainHolds(.observe, scope: scope), elapsed < 60)
                    XCTAssertEqual(runtime.scopeChain(from: scope.id).allSatisfy(\.isActive), elapsed < 60)
                }
                let core = AgentSessionAdministrationCore(scopes: runtime, projector: fixture.projector)
                core.register(SessionAdminWorktreeHandler(
                    context: .init(scopes: runtime, projector: fixture.projector), host: host, ownership: fixture.ownership
                ))
                do {
                    let outcome = try await core.perform(.init(
                        operation: .adminWorktreeInventory, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: []
                    ))
                    guard elapsed < 60 else { XCTFail("Expired scope must not disclose worktree details (nested: \(nested))")
                        continue
                    }
                    guard case let .completed(value) = outcome else { XCTFail("Live scope should return inventory")
                        continue
                    }
                    XCTAssertEqual(value.objectValue?["worktrees"]?.arrayValue?.count, 1)
                } catch {
                    XCTAssertGreaterThanOrEqual(elapsed, 60, "A still-live scope must not be refused")
                    XCTAssertEqual(String(describing: error), String(describing: SessionAdminMCPToolService.unavailableError))
                }
            }
        }
    }

    private final class Host: SessionAdminWorktreeHost {
        let base: SessionAdminStructureTests.WorktreeHost
        var failBinding = false
        var bindingError: Error?
        var onPrunability: (() -> Void)?
        init(base: SessionAdminStructureTests.WorktreeHost) {
            self.base = base
        }

        func createWorktree(
            forSession sessionID: UUID, repoRoot: String?, branch: String?, baseRef: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async throws -> SessionAdminWorktreeInfo {
            try await base.createWorktree(
                forSession: sessionID, repoRoot: repoRoot, branch: branch, baseRef: baseRef,
                isStillAuthorized: isStillAuthorized
            )
        }

        func bindWorktree(
            sessionID: UUID, worktree: String, repoRoot: String?, isStillAuthorized: @escaping @MainActor () -> Bool,
            admitBindings: @escaping @MainActor (Set<String>) throws -> Void,
            bindingsCommitted: @escaping @MainActor (Set<String>) -> Void
        ) async throws -> SessionAdminWorktreeInfo {
            if let bindingError { throw bindingError }
            if failBinding { throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "test_bind_failure"]) }
            return try await base.bindWorktree(
                sessionID: sessionID, worktree: worktree, repoRoot: repoRoot, isStillAuthorized: isStillAuthorized,
                admitBindings: admitBindings, bindingsCommitted: bindingsCommitted
            )
        }

        func unbindWorktrees(
            sessionID: UUID, worktreeID: String?, isStillAuthorized: @escaping @MainActor () -> Bool,
            bindingsRemoved: @escaping @MainActor (Set<String>) -> Void
        ) async throws -> [String] {
            try await base.unbindWorktrees(
                sessionID: sessionID, worktreeID: worktreeID, isStillAuthorized: isStillAuthorized, bindingsRemoved: bindingsRemoved
            )
        }

        func boundWorktrees(sessionID: UUID) -> [AgentSessionWorktreeBindingSummary] {
            base.boundWorktrees(sessionID: sessionID)
        }

        func isIdleForWorktreeTransition(sessionID: UUID) -> Bool {
            base.isIdleForWorktreeTransition(sessionID: sessionID)
        }

        func waitForIdleBoundary(sessionID: UUID) async {
            await base.waitForIdleBoundary(sessionID: sessionID)
        }

        func allBoundWorktrees() -> [String: Set<UUID>] {
            base.allBoundWorktrees()
        }

        func retainedWorktreeIDsAfterReplacingBinding(sessionID: UUID) -> Set<String> {
            base.retainedWorktreeIDsAfterReplacingBinding(sessionID: sessionID)
        }

        func isWorktreePrunable(path: String, repoRoot: String?) async -> Bool {
            await Task.yield()
            onPrunability?()
            return false
        }

        func previewMerge(sessionID: UUID, repoRoot: String?, mergeTarget: String?, isStillAuthorized: @escaping @MainActor () -> Bool) async throws -> Value {
            try await base.previewMerge(sessionID: sessionID, repoRoot: repoRoot, mergeTarget: mergeTarget, isStillAuthorized: isStillAuthorized)
        }

        func applyMerge(sessionID: UUID, operationID: String, isStillAuthorized: @escaping @MainActor () -> Bool) async throws -> Value {
            try await base.applyMerge(sessionID: sessionID, operationID: operationID, isStillAuthorized: isStillAuthorized)
        }
    }
}

@MainActor
final class SessionAdminInFlightIdempotencyTests: XCTestCase {
    @MainActor
    private final class Gate {
        var paused = false
        private var continuation: CheckedContinuation<Void, Never>?
        private var observers: [CheckedContinuation<Void, Never>] = []

        func suspend() async {
            paused = true
            for observer in observers {
                observer.resume()
            }
            observers.removeAll()
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilPaused() async {
            if paused { return }
            await withCheckedContinuation { observers.append($0) }
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    private final class Fixture {
        let base = SessionAdminStructureTests.Fixture()
        let frontDoor: AgentSessionAdministrationFrontDoor
        let inventory: SessionAdminOrganizingOperationTests.FakeInventory
        let organizer = SessionAdminOrganizingOperationTests.FakeOrganizer()
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        let links = SessionAdminOrganizingOperationTests.FakeLinks()
        let caller = UUID()
        let target = UUID()
        let tab = UUID()
        let scopeID: UUID

        init() throws {
            let workspace = UUID()
            base.provenance.add(caller, parent: nil, workspace: workspace)
            base.provenance.add(target, parent: caller, workspace: workspace)
            provenance.add(caller, parent: nil, workspace: workspace)
            provenance.add(target, parent: caller, workspace: workspace)
            organizer.add(caller, workspace: workspace, name: "Caller")
            organizer.add(target, workspace: workspace, name: "Target")
            inventory = .init(organizer: organizer, provenance: provenance, links: links, now: Date())
            let caller = caller, tab = tab
            frontDoor = .init(
                core: base.core, scopes: base.runtime, projector: base.projector,
                inventory: inventory, liveBoundSession: { $0 == tab ? caller : nil }
            )
            frontDoor.register(base.worktreeHandler)
            scopeID = try base.grant(caller).id
        }

        func request(branch: String = "branch") -> AgentSessionAdministrationRequest {
            .init(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                scopeID: scopeID, targetSessionIDs: [target], idempotencyKey: "create-once",
                arguments: ["branch": .string(branch)]
            )
        }

        func value(_ request: AgentSessionAdministrationRequest) async throws -> [String: Value] {
            guard case let .completed(value) = try await frontDoor.perform(request) else {
                XCTFail("Expected completed response")
                return [:]
            }
            return try XCTUnwrap(value.objectValue)
        }
    }

    /// Suspend at the real handler's creation boundary, then retry through the production front
    /// door. Both equal and conflicting concurrent calls must leave the host with one creation.
    func testConcurrentDirectCreateIsReservedUntilItsReceiptCanBeReplayed() async throws {
        let fixture = try Fixture()
        let gate = Gate()
        fixture.base.worktrees.beforeCreateCommit = { await gate.suspend() }
        let request = fixture.request()
        let first = Task { try await fixture.value(request) }
        await gate.waitUntilPaused()
        let pending = try await fixture.value(request)
        XCTAssertEqual(pending["result"], .string("in_progress"))
        XCTAssertEqual(pending["retryable"], .bool(true))
        guard case .idempotencyConflict = try await fixture.frontDoor.perform(fixture.request(branch: "different")) else {
            gate.resume()
            _ = try await first.value
            return XCTFail("A different concurrent request must conflict")
        }
        XCTAssertTrue(fixture.base.worktrees.created.isEmpty)
        gate.resume()
        let applied = try await first.value
        XCTAssertEqual(applied["changed_count"], .int(1))
        let replay = try await fixture.value(request)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(fixture.base.worktrees.created, [fixture.target])
    }

    func testExplicitRevokedScopeCannotReplayPriorSuccess() async throws {
        let fixture = try Fixture()
        let request = fixture.request()
        _ = try await fixture.value(request)
        _ = fixture.base.runtime.revoke(scopeID: fixture.scopeID)
        guard case .denied = try await fixture.frontDoor.perform(request) else {
            return XCTFail("Revoked authority must reach the core denial before cached success")
        }
        XCTAssertEqual(fixture.base.worktrees.created, [fixture.target])
    }

    func testCancelledCreationReleasesReservationWithoutCachingAnEffect() async throws {
        let fixture = try Fixture()
        let gate = Gate()
        fixture.base.worktrees.beforeCreateCommit = { await gate.suspend() }
        let first = Task { try await fixture.value(fixture.request()) }
        await gate.waitUntilPaused()
        first.cancel()
        gate.resume()
        // The production handler's commit predicate includes cancellation, so the resumed host
        // refuses the effect. Either a cancellation or a structured refusal is acceptable.
        do { _ = try await first.value } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertTrue(fixture.base.worktrees.created.isEmpty)
        fixture.base.worktrees.beforeCreateCommit = nil
        let retry = try await fixture.value(fixture.request())
        XCTAssertNotEqual(retry["result"], .string("in_progress"))
        XCTAssertNotEqual(retry["idempotent_replay"], .bool(true))
        XCTAssertEqual(fixture.base.worktrees.created, [fixture.target])
    }
}

/// `OverseerAuthorizationEngine` is the single owner of full access versus restricted delegation.
/// These tests pin the gate inventory and prove the front doors consuming the engine agree in both modes.
@MainActor
final class OverseerAuthorizationEngineTests: XCTestCase {
    private func runtime(fullAccess: Bool) -> DelegationScopeRuntime {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        runtime.isGlobalAutoApproveEnabled = { fullAccess }
        return runtime
    }

    func testEngineWaivesExactlyThePermissionGatesAndOnlyUnderFullAccess() {
        for fullAccess in [false, true] {
            // The engine holds its runtime weakly; keep the runtime alive for the assertions.
            let scopes = runtime(fullAccess: fullAccess)
            let engine = scopes.authorization
            XCTAssertEqual(engine.mayOpenWorkspaceWithoutApproval, fullAccess)
            for gate in OverseerAuthorizationGate.allCases {
                XCTAssertEqual(
                    engine.waives(gate), fullAccess && gate.classification == .permission,
                    "\(gate.rawValue) fullAccess=\(fullAccess)"
                )
            }
        }
    }

    func testModeComesFromTheRuntimeSettingInputOnly() {
        let on = runtime(fullAccess: true), off = runtime(fullAccess: false)
        XCTAssertTrue(on.authorization.waives(.scopeCoverage))
        XCTAssertFalse(off.authorization.waives(.scopeCoverage))

        // A recorded unrestricted grant is not authority: once the setting is off, the engine is
        // restricted and reconciliation revokes the grant.
        let flag = Flag()
        flag.value = true
        let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        scopes.isGlobalAutoApproveEnabled = { flag.value }
        let grantee = UUID()
        XCTAssertNotNil(scopes.ensureGlobalAutoApproveScope(for: grantee))
        flag.value = false
        XCTAssertFalse(scopes.authorization.waives(.scopeCoverage))
        XCTAssertTrue(scopes.allLiveScopes().contains { $0.grant.unrestricted }, "precondition: the stale grant is still recorded")
        scopes.reconcileGlobalAutoApprove()
        XCTAssertFalse(scopes.allLiveScopes().contains { $0.grant.unrestricted })
        XCTAssertNil(scopes.ensureGlobalAutoApproveScope(for: grantee))
    }

    func testTargetOwnershipWaiverKeepsIdentityRulesInBothModes() {
        let caller = UUID(), other = UUID()
        let fullScopes = runtime(fullAccess: true), restrictedScopes = runtime(fullAccess: false)
        let full = fullScopes.authorization
        let restricted = restrictedScopes.authorization
        for gate in [OverseerAuthorizationGate.directChildOrCreatorOwnership, .humanOnlyForAgent] {
            XCTAssertTrue(full.waivesTargetOwnership(gate, caller: .agentSession(caller), targetSessionID: other))
            XCTAssertFalse(full.waivesTargetOwnership(gate, caller: .agentSession(caller), targetSessionID: caller), "self-targeting keeps its own rule")
            XCTAssertFalse(full.waivesTargetOwnership(gate, caller: .unresolvedAgentRun, targetSessionID: other), "unresolved routing never becomes a caller")
            XCTAssertFalse(
                full.waivesTargetOwnership(gate, caller: .administrativePrincipal, targetSessionID: other),
                "administrative callers keep their own authority path"
            )
            XCTAssertFalse(restricted.waivesTargetOwnership(gate, caller: .agentSession(caller), targetSessionID: other))
        }
    }

    func testFullAccessCoversAdministrationWithoutAnyScope() throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let overseer = UUID(), member = UUID(), outsider = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(member, parent: overseer)
            fixture.provenance.add(outsider, parent: nil)
            flag.value = fullAccess
            // `scopeCoverage`: no scope at all.
            switch fixture.core.authorize(.init(operation: .adminRename, caller: .agentSession(overseer), targetSessionIDs: [member])) {
            case let .authorized(batch):
                XCTAssertTrue(fullAccess, "restricted mode needs a covering scope")
                XCTAssertTrue(batch.scope.grant.unrestricted)
            case .denied(.unknownScope, _):
                XCTAssertFalse(fullAccess, "full access needs no scope request")
            default:
                XCTFail("unexpected coverage outcome, fullAccess=\(fullAccess)")
            }
            // `scopeMembership`: a named restricted scope that does not contain the target.
            flag.value = false
            let restricted = try fixture.grant(overseer, [.observe, .organize])
            flag.value = fullAccess
            switch fixture.core.authorize(.init(
                operation: .adminRename, caller: .agentSession(overseer), scopeID: restricted.id, targetSessionIDs: [outsider]
            )) {
            case let .authorized(batch):
                XCTAssertTrue(fullAccess, "restricted mode never reaches a non-member")
                XCTAssertTrue(batch.scope.grant.unrestricted)
            case .denied:
                XCTAssertFalse(fullAccess, "a named scope's membership never narrows full access")
            default:
                XCTFail("unexpected membership outcome, fullAccess=\(fullAccess)")
            }
        }
    }

    func testFullAccessWaivesTheCreatorLaneQuota() {
        let maximum = AgentSessionLanePolicy.agentSessionLaneMaximumCount
        for fullAccess in [false, true] {
            let scopes = runtime(fullAccess: fullAccess)
            XCTAssertTrue(scopes.authorization.admitsAdditionalLane(admittedLaneCount: maximum - 1))
            XCTAssertEqual(scopes.authorization.admitsAdditionalLane(admittedLaneCount: maximum), fullAccess)
        }
    }

    /// Implicit full access adopts through the real handler: the full-access grant contains every
    /// session, so "already a member" must not refuse, and the stamp stays placement-consistent.
    func testFullAccessAdoptsThroughTheHandlerWithoutAScope() async throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let overseer = UUID(), member = UUID(), outsider = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(member, parent: overseer)
            fixture.provenance.add(outsider, parent: nil)
            flag.value = fullAccess
            let outcome = try await fixture.perform(
                .adminAdopt, caller: overseer, targets: [outsider],
                args: ["parent_session_id": .string(member.uuidString)], key: "adopt-\(fullAccess)"
            )
            if fullAccess {
                guard case .completed = outcome else { return XCTFail("full access adopts: \(outcome)") }
                let placement = try XCTUnwrap(fixture.structure.placements.last)
                XCTAssertEqual(placement.session, outsider)
                XCTAssertEqual(placement.parent, member)
                let stamp = try XCTUnwrap(placement.scope.flatMap { fixture.runtime.record(id: $0) })
                XCTAssertTrue(stamp.grant.unrestricted, "the stamp is the full-access grant, which contains every session")
            } else {
                guard case .denied(.unknownScope, _) = outcome else { return XCTFail("restricted mode needs a covering scope") }
                XCTAssertTrue(fixture.structure.placements.isEmpty)
            }
        }
    }

    func testFullAccessWaivesPlacementPermissionRefusalsButKeepsStructure() throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let overseer = UUID(), member = UUID(), other = UUID(), otherMember = UUID(), outside = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(member, parent: overseer)
            fixture.provenance.add(other, parent: nil)
            fixture.provenance.add(otherMember, parent: other)
            fixture.provenance.add(outside, parent: nil)
            let mine = try fixture.grant(overseer)
            try fixture.grant(other)
            flag.value = fullAccess
            let engine = fixture.runtime.authorization
            let roots = fixture.runtime.liveTreeScopeRoots()
            let chain = Set(fixture.runtime.scopeChain(from: mine.id).map(\.id))
            func ancestry(_ id: UUID) -> DomainDelegationOrganizationalAncestry? {
                fixture.projector.organizationalAncestry(of: id)
            }
            // `otherScopeMembershipMove`: moving another overseer's member changes its scope.
            XCTAssertEqual(engine.reparentPlacementDenial(
                source: otherMember, destination: member, sourceAncestry: ancestry(otherMember),
                destinationAncestry: ancestry(member), liveTreeScopes: roots, callerScopeChain: chain
            ), fullAccess ? nil : .affectsOtherScopes(count: 1))
            // `organizationalStructure`: a cycle is refused in both modes.
            XCTAssertEqual(engine.reparentPlacementDenial(
                source: overseer, destination: member, sourceAncestry: ancestry(overseer),
                destinationAncestry: ancestry(member), liveTreeScopes: roots, callerScopeChain: chain
            ), .cycle)
            // `scopeAnchorMoveRestriction`: adopting another scope's anchor; full access still refuses
            // the structural cycle the domain rule would only have reached after the anchor check.
            let anchors = fixture.runtime.liveScopeAnchors()
            XCTAssertEqual(engine.adoptPlacementDenial(
                adoptee: other, destination: member, adopteeAncestry: ancestry(other), destinationAncestry: ancestry(member),
                adopteeSubtree: [other, otherMember], scopeAnchors: anchors, liveTreeScopes: roots, callerScope: mine.grant
            ), fullAccess ? nil : .adopteeAnchorsScope)
            XCTAssertEqual(engine.adoptPlacementDenial(
                adoptee: other, destination: otherMember, adopteeAncestry: ancestry(other), destinationAncestry: ancestry(otherMember),
                adopteeSubtree: [other, otherMember], scopeAnchors: anchors, liveTreeScopes: roots, callerScope: mine.grant
            ), fullAccess ? .cycle : .adopteeAnchorsScope)
            // Adoption stamps a scope consistent with placement; full access chooses its own grant
            // for a destination outside the admitted scope instead of refusing.
            XCTAssertEqual(
                engine.adoptionStampScope(admitted: mine, callerSessionID: overseer, destination: member, projector: fixture.projector)?.id,
                mine.id
            )
            let outsideStamp = engine.adoptionStampScope(
                admitted: mine, callerSessionID: overseer, destination: outside, projector: fixture.projector
            )
            XCTAssertEqual(outsideStamp?.grant.unrestricted, fullAccess ? true : nil)
        }
    }

    func testFullAccessWaivesScopeLinkCeilingAndObserverRestriction() async throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let overseer = UUID(), target = UUID(), sibling = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(target, parent: overseer)
            fixture.provenance.add(sibling, parent: overseer)
            let watchOnly = try fixture.grant(overseer, [.observe, .restructure])
            let manage = try fixture.grant(overseer)
            flag.value = fullAccess
            func link(_ scope: UUID, observer: UUID? = nil) async throws -> [String: Value] {
                var args: [String: Value] = [:]
                if let observer { args["observer_session_id"] = .string(observer.uuidString) }
                switch try await fixture.core.perform(.init(
                    operation: .adminLink, caller: .agentSession(overseer), callerTabID: UUID(), scopeID: scope,
                    targetSessionIDs: [target], arguments: args
                )) {
                case let .completed(value):
                    return try XCTUnwrap(value.objectValue)
                case let .denied(denial, sessionID):
                    return try XCTUnwrap(SessionAdminMCPToolService.deniedValue(denial, sessionID: sessionID).objectValue)
                default:
                    XCTFail("unexpected link outcome")
                    return [:]
                }
            }
            // `linkCapabilityCeiling`: the named scope lacks `control`, so a managed link exceeds it.
            let ceiling = try await link(watchOnly.id)
            if fullAccess {
                XCTAssertTrue(fixture.structure.added.contains(SessionAdminStructureTests.Pair(observer: overseer, target: target)), "\(ceiling)")
            } else {
                XCTAssertEqual(ceiling["code"], .string("scope_capability_missing"))
                XCTAssertTrue(fixture.structure.added.isEmpty)
            }
            // `observerMustBeCaller`: a link observed by another member.
            let delegated = try await link(manage.id, observer: sibling)
            if fullAccess {
                XCTAssertTrue(fixture.structure.added.contains(SessionAdminStructureTests.Pair(observer: sibling, target: target)), "\(delegated)")
            } else {
                XCTAssertEqual(delegated["code"], .string("observer_must_be_caller"))
                XCTAssertFalse(fixture.structure.added.contains(SessionAdminStructureTests.Pair(observer: sibling, target: target)))
            }
        }
    }

    @MainActor
    private final class RecordingRetire: AgentSessionAdministrationOperationHandler {
        let operations: Set<DomainAgentSessionTargetOperation> = [.adminRetire]
        var performed: [[UUID]] = []

        func perform(_ batch: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
            performed.append(batch.admittedSessionIDs)
            return .object(["result": .string("applied"), "changed_count": .int(batch.admittedSessionIDs.count)])
        }
    }

    /// The approved-card-then-later-denial gap: a card the user approved for a named restricted scope
    /// stays valid when that scope later stops admitting the request (here the target started running
    /// and the scope lacks `control`). Full access re-authorizes, validates the card on its own against
    /// the scope it was issued for, carries it, and `perform` claims it exactly once.
    func testApprovedCardSurvivesALaterRestrictedDenialUnderFullAccessAndIsClaimedOnce() async throws {
        let flag = Flag()
        let fixture = structureFixture(flag)
        let overseer = UUID(), target = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(target, parent: overseer)
        let restricted = try fixture.grant(overseer, [.observe, .organize, .restructure])
        let recorder = RecordingRetire()
        let core = AgentSessionAdministrationCore(scopes: fixture.runtime, projector: fixture.projector, handlers: [recorder])
        let tab = UUID()
        func request(_ confirmation: UUID? = nil, key: String = "retire-1") -> AgentSessionAdministrationRequest {
            .init(
                operation: .adminRetire, caller: .agentSession(overseer), callerTabID: tab, scopeID: restricted.id,
                targetSessionIDs: [target], idempotencyKey: key, confirmationID: confirmation
            )
        }
        guard case let .pendingConfirmation(card, _) = try await core.perform(request()) else {
            return XCTFail("restricted retire raises a card")
        }
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
        fixture.provenance.add(target, parent: overseer, state: .running)
        flag.value = true

        if case .completed = try await core.perform(request(card.id, key: "another-request")) {
            XCTFail("a card bound to another request is input and is never carried")
        }
        XCTAssertTrue(recorder.performed.isEmpty)

        guard case .completed = try await core.perform(request(card.id)) else {
            return XCTFail("full access applies the approved request despite the later restricted denial")
        }
        XCTAssertEqual(recorder.performed, [[target]])
        XCTAssertEqual(fixture.runtime.confirmations.confirmation(id: card.id, granteeSessionID: overseer)?.state, .consumed)

        if case .completed = try await core.perform(request(card.id)) {
            XCTFail("an applied card authorizes one application")
        }
        XCTAssertEqual(recorder.performed.count, 1)
    }

    func testScopeRequestValidationAndGlobalGrantFollowThePolicy() {
        for fullAccess in [false, true] {
            let scopes = runtime(fullAccess: fullAccess)
            let requester = UUID()
            // An all-sessions scope cannot hold spawn unless the request will be answered by the
            // unrestricted full-access grant.
            let result = scopes.requestScope(
                requesterSessionID: requester, requesterTabID: nil, kind: .allSessions,
                capabilities: [.observe, .spawn], guardrails: .init(), reason: nil, idempotencyKey: nil
            )
            switch result {
            case .success:
                XCTAssertTrue(fullAccess, "restricted mode keeps the all-sessions capability limit")
            case .failure:
                XCTAssertFalse(fullAccess, "full access never refuses a capability for its kind")
            }
            XCTAssertEqual(scopes.ensureGlobalAutoApproveScope(for: requester) != nil, fullAccess)
        }
    }

    // MARK: - Front doors agree in both modes

    private final class Flag {
        var value = false
    }

    /// Legacy restricted scopes are minted while full access is off (when on, every request is answered
    /// by the unrestricted grant), then the setting flips, so restricted and full-access grants coexist.
    private func structureFixture(_ flag: Flag) -> SessionAdminStructureTests.Fixture {
        let fixture = SessionAdminStructureTests.Fixture()
        fixture.runtime.isGlobalAutoApproveEnabled = { flag.value }
        return fixture
    }

    /// The live failure: full access ON, a creator whose agreeing duplicate carriers make it
    /// `.replicated`, and a legacy restricted scope (here already over its limit) next to the
    /// unrestricted grant. Full access admits; restricted mode keeps every refusal.
    func testFullAccessAdmitsReplicatedCreatorDespiteLegacyRestrictedScopeAtItsLimit() throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let creator = UUID(), member = UUID(), unplaced = UUID(), anchor = UUID()
            fixture.provenance.add(creator, parent: nil)
            fixture.provenance.add(member, parent: creator)
            fixture.provenance.add(unplaced, parent: nil)
            fixture.provenance.add(anchor, parent: nil)
            let legacy = try fixture.grant(creator, [.observe, .spawn], guardrails: .init(maxLiveSessions: 1))
            try fixture.grant(anchor, [.observe])
            flag.value = fullAccess
            if fullAccess {
                XCTAssertNotNil(fixture.runtime.ensureGlobalAutoApproveScope(for: creator), "mixed restricted + unrestricted grants")
            }
            let emptyUsage = DomainDelegationScopeUsage(scopeID: legacy.id, liveSessionCount: 0, worktreeCount: 0)

            fixture.provenance.resolutionStates[creator] = .replicated
            for target in [DelegationSpawnTarget.newSession, .unplacedSession(unplaced)] {
                XCTAssertEqual(
                    fixture.admit(creator, target: target),
                    fullAccess ? .unscoped : .creatorPlacementUnresolved("creator_replicated"),
                    "\(target) fullAccess=\(fullAccess)"
                )
            }

            fixture.provenance.resolutionStates[creator] = nil
            XCTAssertEqual(
                fixture.admit(creator, target: .unplacedSession(anchor)),
                fullAccess ? .unscoped : .targetAnchorsScope,
                "grafting a session that anchors another live scope is delegated accounting"
            )
            let admitted = fixture.admit(creator)
            if fullAccess {
                XCTAssertEqual(admitted, .unscoped, "a legacy quota never narrows full access")
            } else if case .denied(.guardrailExceeded) = admitted {
                // Restricted mode keeps the legacy limit.
            } else {
                XCTFail("restricted mode must keep the legacy limit, got \(admitted)")
            }
            // `session_admin fork` / `worktree_create` share the same accounting decision.
            XCTAssertEqual(
                try DelegationSpawnAdmission.guardrailScopes(forCreator: creator, scopes: fixture.runtime, projector: fixture.projector).isEmpty,
                fullAccess
            )
            XCTAssertEqual(fixture.runtime.usageIncludingReservations(emptyUsage), emptyUsage, "refusals and full-access admissions reserve nothing")
        }
    }

    func testFullAccessSkipsScopeMoveAccountingButKeepsLaneStructureChecks() throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let otherOverseer = UUID(), lane = UUID(), laneChild = UUID(), creator = UUID()
            fixture.provenance.add(otherOverseer, parent: nil)
            fixture.provenance.add(lane, parent: nil, laneCreator: otherOverseer)
            fixture.provenance.add(laneChild, parent: lane)
            fixture.provenance.add(creator, parent: nil)
            try fixture.grant(otherOverseer)
            flag.value = fullAccess

            XCTAssertEqual(
                fixture.admit(creator, target: .otherCreatorsLane(lane)),
                fullAccess ? .unscoped : .targetMovesBetweenScopes(count: 1),
                "moving another overseer's lane between scopes is delegated accounting"
            )
            XCTAssertEqual(
                fixture.admit(laneChild, target: .otherCreatorsLane(lane)), .targetUnresolved,
                "a lane is never re-parented under its own descendant"
            )
            fixture.provenance.resolutionStates[creator] = .ambiguous
            XCTAssertEqual(
                fixture.admit(creator, target: .otherCreatorsLane(lane)), .targetUnresolved,
                "conflicting actual identity in the destination ancestry stays structural"
            )
        }
    }

    func testFullAccessOverridesExplicitRestrictedScopeButKeepsInputIdentityAndIntegrity() throws {
        for fullAccess in [false, true] {
            let flag = Flag()
            let fixture = structureFixture(flag)
            let overseer = UUID(), member = UUID(), sibling = UUID(), stranger = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(member, parent: overseer)
            fixture.provenance.add(sibling, parent: overseer)
            fixture.provenance.add(stranger, parent: nil)
            let observeOnly = try fixture.grant(overseer, [.observe])
            let carded = try fixture.grant(overseer, [.observe, .organize], guardrails: .init(bulkConfirmationThreshold: 1))
            let organizer = try fixture.grant(overseer, [.observe, .organize])
            let quota = try fixture.grant(overseer, [.observe, .spawn], guardrails: .init(maxLiveSessions: 1))
            let foreign = try fixture.grant(stranger, [.observe, .organize])
            let stale = try fixture.grant(overseer, [.observe, .organize])
            fixture.runtime.revoke(scopeID: stale.id)
            flag.value = fullAccess

            func authorize(_ operation: DomainAgentSessionTargetOperation, scope: UUID) -> AgentSessionAdministrationAuthorization {
                fixture.core.authorize(.init(
                    operation: operation, caller: .agentSession(overseer), scopeID: scope, targetSessionIDs: [member]
                ))
            }

            switch authorize(.adminRename, scope: observeOnly.id) {
            case let .authorized(batch):
                XCTAssertTrue(fullAccess, "restricted mode keeps the named scope's capability limit")
                XCTAssertTrue(batch.scope.grant.unrestricted, "authority moves to the full-access grant")
            case .denied(.capabilityMissing(.organize), _):
                XCTAssertFalse(fullAccess, "full access is never narrowed by a named restricted scope")
            default:
                XCTFail("unexpected capability outcome, fullAccess=\(fullAccess)")
            }

            switch authorize(.adminFork, scope: quota.id) {
            case let .authorized(batch):
                XCTAssertTrue(fullAccess, "restricted mode keeps the named scope's quota")
                XCTAssertTrue(batch.scope.grant.unrestricted)
            case .denied(.guardrailExceeded, _):
                XCTAssertFalse(fullAccess, "a named scope's quota never refuses full access")
            default:
                XCTFail("unexpected quota outcome, fullAccess=\(fullAccess)")
            }

            guard case let .authorized(kept) = authorize(.adminRename, scope: organizer.id) else {
                return XCTFail("a named scope that admits the request authorizes it")
            }
            XCTAssertEqual(kept.scope.id, organizer.id, "a fully admitting named scope keeps its placement data")

            // The named scope's batch card is a delegated restriction; full access never raises it.
            switch fixture.core.authorize(.init(
                operation: .adminRename, caller: .agentSession(overseer), scopeID: carded.id, targetSessionIDs: [member, sibling]
            )) {
            case let .authorized(batch):
                XCTAssertTrue(fullAccess, "restricted mode keeps the named scope's card")
                XCTAssertTrue(batch.scope.grant.unrestricted)
                XCTAssertNil(batch.confirmation)
            case .confirmationRequired:
                XCTAssertFalse(fullAccess, "full access never requires a card")
            default:
                XCTFail("unexpected card outcome, fullAccess=\(fullAccess)")
            }
            // A presented card that does not exist is an input error in both modes, never retried.
            guard case .denied(.confirmationMismatch, _) = fixture.core.authorize(.init(
                operation: .adminRename, caller: .agentSession(overseer), scopeID: organizer.id,
                targetSessionIDs: [member], confirmationID: UUID()
            )) else {
                return XCTFail("an unknown confirmation_id stays a mismatch, fullAccess=\(fullAccess)")
            }

            // Input validity and identity are never retried as permission.
            guard case .denied(.unknownScope, _) = authorize(.adminRename, scope: UUID()) else {
                return XCTFail("an unknown scope_id stays unknown")
            }
            guard case .denied(.granteeMismatch, _) = authorize(.adminRename, scope: foreign.id) else {
                return XCTFail("another session's scope never becomes the caller's authority")
            }
            // The caller's own revoked scope is input that full access does not need: it authorizes with
            // the full-access grant (valid placement). Restricted mode refuses the stale scope.
            switch authorize(.adminRename, scope: stale.id) {
            case let .authorized(batch):
                XCTAssertTrue(fullAccess, "restricted mode refuses a revoked scope_id")
                XCTAssertTrue(batch.scope.grant.unrestricted)
            case .denied:
                XCTAssertFalse(fullAccess, "full access is not narrowed by the caller's own stale scope")
            default:
                XCTFail("unexpected stale-scope outcome, fullAccess=\(fullAccess)")
            }

            // Canonical write ownership holds on both authorization passes.
            fixture.provenance.resolutionStates[member] = .replicated
            guard case let .denied(denial, refused) = authorize(.adminRename, scope: observeOnly.id),
                  denial == (fullAccess ? .mutationOwnerUnavailable : .capabilityMissing(.organize))
            else {
                return XCTFail("a replicated mutation target stays refused, fullAccess=\(fullAccess)")
            }
            XCTAssertEqual(refused, member)
        }
    }
}
