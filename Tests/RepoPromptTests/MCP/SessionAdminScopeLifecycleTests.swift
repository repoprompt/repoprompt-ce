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
final class DelegationScopeExpiryTests: XCTestCase {
    /// Deliberately cancellation-insensitive to exercise the generation fence as well as cancellation.
    private final class Sleeper {
        var waits: [(TimeInterval, CheckedContinuation<Void, Never>)] = []
        var onSleep: (() -> Void)?

        func sleep(_ delay: TimeInterval) async {
            await withCheckedContinuation { continuation in
                waits.append((delay, continuation))
                onSleep?()
            }
        }

        func resumeFirst() {
            waits.removeFirst().1.resume()
        }

        func finish() {
            let remaining = waits
            waits = []
            for wait in remaining {
                wait.1.resume()
            }
        }
    }

    private func grant(_ runtime: DelegationScopeRuntime, to session: UUID, seconds: Int?) throws -> DomainDelegationScopeRecord {
        let request = try runtime.requestScope(
            requesterSessionID: session, requesterTabID: nil, kind: .tree(rootSessionID: session),
            capabilities: [.observe, .spawn], guardrails: .init(), expiresInSeconds: seconds,
            reason: nil, idempotencyKey: nil
        ).get()
        return try runtime.approve(requestID: request.id).get()
    }

    func testDeadlineExpiresParentAndChildWithoutQueriesAndNotifiesEachOnce() async throws {
        var now = Date(timeIntervalSince1970: 2_000_000)
        let sleeper = Sleeper()
        let armed = expectation(description: "earliest expiry armed")
        sleeper.onSleep = { armed.fulfill() }
        let runtime = DelegationScopeRuntime(
            persistenceMode: .ephemeral, now: { now }, sleepForExpiry: { await sleeper.sleep($0) }, notifyCatalogChanged: { _ in }
        )
        defer { runtime.freezeForTermination()
            sleeper.finish()
        }
        let parentSession = UUID(), childSession = UUID()
        let parent = try grant(runtime, to: parentSession, seconds: 60)
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(parentSession, parent: nil)
        provenance.add(childSession, parent: parentSession)
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let proof = try XCTUnwrap(projector.membershipProof(for: childSession, in: parent.grant))
        let child = try runtime.attenuate(
            parentScopeID: parent.id, presentedGeneration: parent.generation, caller: .agentSession(parentSession),
            newGranteeSessionID: childSession, newGranteeMemberships: [proof], capabilities: [.observe], guardrails: parent.grant.guardrails
        ).get()
        let expired = expectation(description: "both grantees receive expiry")
        expired.expectedFulfillmentCount = 2
        var recipients: [UUID] = []
        runtime.test_scopeDecision = { session, text in
            XCTAssertTrue(text.contains("decision: expired"))
            XCTAssertTrue(text.contains("grants no authority or new task"))
            recipients.append(session)
            expired.fulfill()
        }
        await fulfillment(of: [armed], timeout: 2)
        XCTAssertEqual(sleeper.waits.map(\.0), [60])
        // A delayed deadline sweeps all overdue scopes, not just the one used to arm it.
        now = now.addingTimeInterval(90)
        sleeper.resumeFirst()
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertEqual(Set(recipients), [parentSession, childSession])
        XCTAssertEqual(runtime.record(id: parent.id)?.state, .expired)
        XCTAssertEqual(runtime.record(id: child.id)?.state, .expired)
        _ = runtime.liveScopes(grantedTo: parentSession)
        XCTAssertEqual(recipients.count, 2, "query fallback cannot duplicate timer notices")
        XCTAssertTrue(sleeper.waits.isEmpty)
    }

    func testRevokingEarliestRearmsAndStaleSleeperCannotExpireSuccessor() async throws {
        var now = Date(timeIntervalSince1970: 2_000_000)
        let sleeper = Sleeper()
        let firstArmed = expectation(description: "first deadline armed")
        let secondArmed = expectation(description: "replacement deadline armed")
        var sleeps = 0
        sleeper.onSleep = {
            sleeps += 1
            (sleeps == 1 ? firstArmed : secondArmed).fulfill()
        }
        let returned = expectation(description: "cancelled sleeper returned")
        let runtime = DelegationScopeRuntime(
            persistenceMode: .ephemeral, now: { now }, sleepForExpiry: {
                await sleeper.sleep($0)
                if Task.isCancelled { returned.fulfill() }
            }, notifyCatalogChanged: { _ in }
        )
        defer { runtime.freezeForTermination()
            sleeper.finish()
        }
        let first = try grant(runtime, to: UUID(), seconds: 60)
        let second = try grant(runtime, to: UUID(), seconds: 120)
        await fulfillment(of: [firstArmed], timeout: 2)
        runtime.revoke(scopeID: first.id)
        await fulfillment(of: [secondArmed], timeout: 2)
        XCTAssertEqual(sleeper.waits.map(\.0), [60, 120])
        var notices: [String] = []
        let expired = expectation(description: "surviving scope expires")
        runtime.test_scopeDecision = { _, text in notices.append(text)
            expired.fulfill()
        }
        now = now.addingTimeInterval(60)
        sleeper.resumeFirst()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(runtime.record(id: second.id)?.state, .active)
        now = now.addingTimeInterval(60)
        sleeper.resumeFirst()
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains(second.id.uuidString))
        XCTAssertEqual(runtime.record(id: second.id)?.state, .expired)
    }

    func testTerminationCancelsExpiryAndUnlimitedScopeArmsNothing() async throws {
        var now = Date(timeIntervalSince1970: 2_000_000)
        let sleeper = Sleeper()
        let armed = expectation(description: "finite scope armed")
        sleeper.onSleep = { armed.fulfill() }
        let returned = expectation(description: "termination sleeper returned")
        let runtime = DelegationScopeRuntime(
            persistenceMode: .ephemeral, now: { now }, sleepForExpiry: {
                await sleeper.sleep($0)
                returned.fulfill()
            }, notifyCatalogChanged: { _ in }
        )
        defer { sleeper.finish() }
        _ = try grant(runtime, to: UUID(), seconds: nil)
        XCTAssertTrue(sleeper.waits.isEmpty)
        _ = try grant(runtime, to: UUID(), seconds: 60)
        await fulfillment(of: [armed], timeout: 2)
        var decisions = 0
        runtime.test_scopeDecision = { _, _ in decisions += 1 }
        runtime.freezeForTermination()
        now = now.addingTimeInterval(120)
        sleeper.resumeFirst()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(decisions, 0)
        XCTAssertTrue(sleeper.waits.isEmpty)
    }
}

/// Deterministic failure injection before a real SQLite transaction.
final class DelegationScopeFileWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    private var rejection: OverseerContinuityError?
    func setRejection(_ error: OverseerContinuityError?) {
        lock.withLock { rejection = error }
    }

    func setFailing(_ value: Bool) {
        lock.withLock { failing = value }
    }

    func check() throws {
        if let rejection = lock.withLock({ rejection }) { throw rejection }
        if lock.withLock({ failing }) { throw CocoaError(.fileWriteOutOfSpace) }
    }
}

private final class ScopeBlockedWriter: @unchecked Sendable {
    let entered = XCTestExpectation(description: "writer reached the pre-commit barrier")
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var armed = true
    func check() {
        let block = lock.withLock { let result = armed
            armed = false
            return result
        }
        if block { entered.fulfill()
            release.wait()
        }
    }
}

/// App-side delegation scopes: durable store, runtime, the `session_admin` scope lifecycle over MCP,
/// and the shared administration core's single authority check and batch cards.
@MainActor
final class SessionAdminScopeLifecycleTests: XCTestCase {
    func testTwoTargetedTasksShareGlobalConsentButOnlyOneGrantNotice() async throws {
        var global = true
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        runtime.isGlobalAutoApproveEnabled = { global }
        let caller = UUID()
        var notices: [String] = []
        var continued: [UUID] = []
        runtime.test_scopeDecision = { _, text in notices.append(text) }
        for target in [UUID(), UUID()] {
            let request = try runtime.requestScope(
                requesterSessionID: caller, requesterTabID: nil, kind: .session(targetSessionID: target),
                capabilities: [.observe, .control, .restructure], guardrails: .init(),
                reason: "task", idempotencyKey: UUID().uuidString, reusePendingOnly: true
            ).get()
            XCTAssertTrue(runtime.installOverseeContinuation(requestID: request.id) { scope in
                XCTAssertTrue(runtime.linkConsent.permits(scopeID: scope.id, observer: caller, target: target, at: Date()))
                continued.append(request.id)
                runtime.notifyOverseeContinuation(sessionID: caller, tabID: UUID(), requestID: request.id, result: "task_delivered")
            })
            XCTAssertTrue(runtime.approveWithStandingConsent(requestID: request.id))
        }
        try await AsyncTestWait.waitUntil("both tasks continue") { continued.count == 2 }
        XCTAssertEqual(notices.count { $0.contains("decision: granted;") }, 1)
        XCTAssertEqual(notices.count { $0.contains("decision: task_delivered;") }, 2)
        let scope = try XCTUnwrap(runtime.allLiveScopes().first)
        XCTAssertFalse(runtime.linkConsent.permits(scopeID: scope.id, observer: UUID(), target: UUID(), at: Date()))
        global = false
        runtime.reconcileGlobalAutoApprove()
        XCTAssertFalse(runtime.linkConsent.permits(scopeID: scope.id, observer: caller, target: UUID(), at: Date()))
        runtime.freezeForTermination()
    }

    func testOverseeConfirmationWaitsForFinalCallerCheckAndSurvivesSameTurnCancellation() async throws {
        for scenario in ["cancel", "replaced", "delivered"] {
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            defer { runtime.freezeForTermination() }
            let id = UUID()
            let committed: Value = .object(["code": .string("task_delivered")])
            var notices = 0
            let waiter = Task { @MainActor in
                _ = await runtime.waitForOverseeInitialOutcome(requestID: id, originalCaller: true)
                return runtime.settleOverseeInitialResponse(requestID: id, callerIsCurrent: scenario != "replaced")
            }
            try await AsyncTestWait.waitUntil("original observer waiting") { runtime.test_hasOriginalOverseeWaiter(id) }
            if scenario == "cancel" { waiter.cancel() }
            // Do not yield between cancellation and completion. The cancellation
            // handler has not removed the original continuation yet.
            runtime.completeOverseeInitialOutcome(requestID: id, value: committed) { notices += 1 }
            XCTAssertEqual(notices, 0)
            let received = await waiter.value
            XCTAssertEqual(received, scenario == "delivered")
            XCTAssertEqual(notices, received ? 0 : 1)
            let retry = await runtime.waitForOverseeInitialOutcome(requestID: id)
            XCTAssertEqual(retry, committed)
            runtime.settleOverseeInitialResponse(requestID: id, callerIsCurrent: false)
            XCTAssertEqual(notices, received ? 0 : 1)
        }
    }

    func testCancellingInitialOutcomeWaitDoesNotReplaceTheTaskReceipt() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let request = try runtime.requestScope(
            requesterSessionID: UUID(),
            requesterTabID: nil,
            kind: .session(targetSessionID: UUID()),
            capabilities: [.observe, .control, .restructure],
            guardrails: .init(),
            reason: "task",
            idempotencyKey: "wait"
        ).get()
        runtime.beginOverseeInitialOutcome(requestID: request.id)
        let waiter = Task { @MainActor in await runtime.waitForOverseeInitialOutcome(requestID: request.id, originalCaller: true) }
        await Task.yield()
        waiter.cancel()
        let interrupted = await waiter.value
        XCTAssertEqual(interrupted.objectValue?["code"], .string("continuation_pending"))
        XCTAssertNil(runtime.overseeInitialOutcome(requestID: request.id))
        let committed: Value = .object(["result": .string("applied"), "code": .string("task_delivered")])
        var notices = 0
        runtime.completeOverseeInitialOutcome(requestID: request.id, value: committed) { notices += 1 }
        XCTAssertEqual(notices, 1, "A cancelled caller still needs asynchronous delivery")
        let outcome = await runtime.waitForOverseeInitialOutcome(requestID: request.id)
        XCTAssertEqual(outcome, committed)
        runtime.freezeForTermination()
    }

    func testTargetedRequestReusesOnlyPendingAndContinuesFreshGrantedDeniedAndCancelledRequests() async throws {
        for terminal in ["granted", "denied", "cancelled"] {
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let caller = UUID(), target = UUID()
            @MainActor func request() throws -> DelegationScopeRequest {
                try runtime.requestScope(
                    requesterSessionID: caller, requesterTabID: nil, kind: .session(targetSessionID: target),
                    capabilities: [.observe, .control, .restructure], guardrails: .init(),
                    reason: "same task", idempotencyKey: "same-key", reusePendingOnly: true
                ).get()
            }
            let original = try request()
            XCTAssertEqual(try request().id, original.id, "Only a pending card is deduplicated")
            var scopeID: UUID?
            switch terminal {
            case "granted": scopeID = try runtime.approve(requestID: original.id).get().id
            case "denied": runtime.deny(requestID: original.id)
            default: _ = runtime.withdrawRequest(id: original.id, requesterSessionID: caller)
            }
            let next = try request()
            XCTAssertNotEqual(next.id, original.id, terminal)
            XCTAssertEqual(next.state, .pending)
            var continuedScopeID: UUID?
            XCTAssertTrue(runtime.installOverseeContinuation(requestID: next.id) { continuedScopeID = $0.id })
            let reusedConsent = runtime.continueOverseeWithExistingConsent(requestID: next.id)
            XCTAssertEqual(reusedConsent, terminal == "granted")
            if let scopeID {
                try await AsyncTestWait.waitUntil("fresh task reuses real live consent") { continuedScopeID == scopeID }
            } else { XCTAssertNil(continuedScopeID) }
        }
    }

    func testIdenticalOverseeTaskReusesRunningAndRecentlyFinishedRequestAcrossClientKeys() async throws {
        var date = Date()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, now: { date }, notifyCatalogChanged: { _ in })
        let caller = UUID(), target = UUID()
        @MainActor func request(_ reason: String = "say hi") throws -> DelegationScopeRequest {
            try runtime.requestScope(
                requesterSessionID: caller, requesterTabID: nil, kind: .session(targetSessionID: target),
                capabilities: [.observe, .control, .restructure], guardrails: .init(), reason: reason,
                idempotencyKey: UUID().uuidString, reusePendingOnly: true
            ).get()
        }
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        var starts = 0
        var finished = false
        let original = try request()
        XCTAssertTrue(runtime.installOverseeContinuation(requestID: original.id) { _ in
            starts += 1
            await withCheckedContinuation { release = $0 }
            finished = true
        })
        _ = try runtime.approve(requestID: original.id).get()
        try await AsyncTestWait.waitUntil("first continuation running") { release != nil }
        XCTAssertEqual(try request().id, original.id, "A new client key must not create another task")
        XCTAssertTrue(runtime.continueOverseeWithExistingConsent(requestID: original.id))
        XCTAssertNotEqual(try request("different task").id, original.id)
        XCTAssertEqual(starts, 1)
        release?.resume()
        release = nil
        try await AsyncTestWait.waitUntil("first continuation finished") { finished }
        XCTAssertEqual(try request().id, original.id, "Absorb a retry just after completion too")
        date = date.addingTimeInterval(31)
        XCTAssertNotEqual(try request().id, original.id, "A later deliberate repeat remains possible")
        XCTAssertEqual(starts, 1)
        runtime.freezeForTermination()
    }

    func testRefusedLinkDoesNotAbsorbCorrectedRetryAsRecentlyDelivered() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID(), target = UUID()
        @MainActor func request() throws -> DelegationScopeRequest {
            try runtime.requestScope(
                requesterSessionID: caller,
                requesterTabID: nil,
                kind: .session(targetSessionID: target),
                capabilities: [.observe, .control, .restructure],
                guardrails: .init(),
                reason: "say hi",
                idempotencyKey: UUID().uuidString,
                reusePendingOnly: true
            ).get()
        }
        // The producer's current format ("link_refused; result=not_applied; …") carries a typed
        // delivered-nothing flag; retention follows that flag, never the notice text.
        for deliveredNothing in [true, false] {
            let original = try request()
            XCTAssertTrue(runtime.installOverseeContinuation(requestID: original.id) { _ in
                runtime.notifyOverseeContinuation(
                    sessionID: caller,
                    tabID: UUID(),
                    requestID: original.id,
                    result: "oversee target=\(target.uuidString); link_refused; result=\(deliveredNothing ? "not_applied" : "partial"); subreason=target_binding_changed",
                    deliveredNothing: deliveredNothing
                )
            })
            _ = try runtime.approve(requestID: original.id).get()
            try await AsyncTestWait.waitUntil("continuation settles") { runtime.test_activeOverseeContinuationCount == 0 }
            if deliveredNothing {
                XCTAssertNotEqual(try request().id, original.id, "a corrected retry starts fresh")
            } else {
                XCTAssertEqual(try request().id, original.id, "a task with effects is not re-run by a quick retry")
            }
        }
        runtime.freezeForTermination()
    }

    func testTypedLinkRefusalSurvivesContinuationFormatting() {
        let outcome = AgentSessionAdministrationOutcome.completed(.object(["items": .array([.object([
            "result": .string("not_applied"), "code": .string("link_refused"), "subreason": .string("child_session")
        ])])]))
        XCTAssertEqual(AgentSessionLinkRuntimeBridge.overseeLinkRefusalCode(outcome), "child_session")
    }

    func testOverseeRefusalNoticesContainOnlyCodesAndCardReasonIsBounded() {
        let privateDetail = "target_unloaded_unpreparable: SECRET /Users/private/project workspace title"
        let outcome = AgentSessionAdministrationOutcome.completed(.object(["items": .array([.object([
            "result": .string("not_applied"), "detail": .string(privateDetail)
        ])])]))
        XCTAssertEqual(AgentSessionLinkRuntimeBridge.overseeLinkRefusalCode(outcome), "target_unloaded_unpreparable")
        XCTAssertEqual(AgentSessionLinkRuntimeBridge.overseeDeliveryRefusalCode(.workflowUnavailable(reference: privateDetail)), "workflow_unavailable")
        XCTAssertEqual(DelegationScopeApprovalCard.displayReason("short"), "short")
        let text = DelegationScopeApprovalCard.displayReason(String(repeating: "x", count: 32768))
        XCTAssertLessThan(text.count, 1100)
        XCTAssertTrue(text.hasSuffix("… (truncated)"))
    }

    private var temporaryDirectory: URL!

    override func setUp() async throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-admin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    // MARK: - Fixtures

    private func makeStore(
        mode: AgentSessionOversightPersistenceMode = .enabled,
        directory: URL? = nil,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) -> DelegationScopeStore {
        let directory = directory ?? temporaryDirectory!
        return DelegationScopeStore(
            fileURL: directory.appendingPathComponent(DelegationScopeStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent("Backups", isDirectory: true),
            mode: mode,
            beforeCommit: beforeCommit
        )
    }

    private var scopeFile: URL {
        temporaryDirectory.appendingPathComponent(DelegationScopeStore.filename)
    }

    private func scopeDocument() throws -> DelegationScopeDocument {
        if case let .ready(_, grants, revoked) = makeStore().loadForLaunch() {
            return DelegationScopeDocument(scopes: grants, revokedScopeIDs: revoked.isEmpty ? nil : revoked)
        }
        return try JSONDecoder().decode(DelegationScopeDocument.self, from: Data(contentsOf: scopeFile))
    }

    private func grantScope(
        _ runtime: DelegationScopeRuntime, to overseer: UUID
    ) throws -> DomainDelegationScopeRecord {
        let request = try runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: [.observe, .organize], guardrails: .init(maxDepth: 2), reason: "tidy", idempotencyKey: nil
        ).get()
        return try runtime.approve(requestID: request.id).get()
    }

    private func authorizationRequest(_ record: DomainDelegationScopeRecord) -> DomainDelegationScopeAuthorizationRequest {
        .init(
            operation: .adminInventory,
            caller: .agentSession(record.grant.granteeSessionID),
            scopeID: record.id,
            presentedGeneration: record.generation
        )
    }

    private func lease(_ record: DomainDelegationScopeRecord) -> DomainDelegationScopeLease {
        .init(
            scopeID: record.id, generation: record.generation, capability: .observe,
            granteeSessionID: record.grant.granteeSessionID, targetSessionID: record.grant.granteeSessionID
        )
    }

    @MainActor
    private final class Fixture {
        let window = WindowState()
        let runtime: DelegationScopeRuntime
        let core: AgentSessionAdministrationCore
        let notificationBox = NotificationBox()
        let source = FakeProvenance()
        var endpoint: DomainAgentSessionLinkEndpointIdentity?
        var enabled = true

        init(runtime injectedRuntime: DelegationScopeRuntime? = nil) {
            let box = notificationBox
            runtime = injectedRuntime ?? DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { box.ids.append($0) })
            core = AgentSessionAdministrationCore(
                scopes: runtime,
                projector: SpawnProvenanceDelegationMembershipProjector(source: source)
            )
        }

        func makeEndpoint(session: UUID, tab: UUID = UUID(), workspace: UUID = UUID()) -> DomainAgentSessionLinkEndpointIdentity {
            DomainAgentSessionLinkEndpointIdentity(
                windowID: window.windowID, workspaceID: workspace, tabID: tab, sessionID: session,
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
        }

        var service: SessionAdminMCPToolService {
            var service = SessionAdminMCPToolService(
                captureRequestMetadata: { .init(connectionID: UUID(), clientName: "session-admin-test", windowID: self.window.windowID) },
                requireTargetWindow: { self.window },
                resolveObserverEndpoint: { _, _ in self.endpoint },
                scopes: { self.runtime },
                administration: { self.core }
            )
            service.isToolEnabled = { self.enabled }
            return service
        }

        func call(_ args: [String: Value]) async throws -> [String: Value] {
            let value = try await service.execute(args: args)
            return try XCTUnwrap(value.objectValue)
        }
    }

    @MainActor
    private final class NotificationBox {
        var ids: [UUID] = []
    }

    @MainActor
    final class FakeProvenance: DelegationProvenanceSource {
        var sessions: [UUID: DelegationSessionProvenance] = [:]
        var resolutionStates: [UUID: DelegationSessionResolutionState] = [:]

        func resolutionState(for sessionID: UUID) -> DelegationSessionResolutionState {
            resolutionStates[sessionID] ?? (sessions[sessionID] == nil ? .absent : .indexOnly)
        }

        func pointSnapshot(for sessionIDs: Set<UUID>) -> DelegationProvenanceSnapshot {
            .init(
                records: sessions.filter { sessionIDs.contains($0.key) },
                states: Dictionary(uniqueKeysWithValues: sessionIDs.map { ($0, resolutionState(for: $0)) })
            )
        }

        func censusSnapshot() -> DelegationProvenanceSnapshot {
            .init(records: sessions, states: sessions.mapValues { resolutionState(for: $0.sessionID) })
        }

        func add(
            _ id: UUID,
            parent: UUID?,
            workspace: UUID? = nil,
            live: Bool = true,
            state: DomainDelegationScopeTargetState = .idle
        ) {
            sessions[id] = DelegationSessionProvenance(
                sessionID: id, workspaceID: workspace, parentSessionID: parent,
                createdByOverseerSessionID: nil, isLive: live, runState: state
            )
        }

        func provenance(for sessionID: UUID) -> DelegationSessionProvenance? {
            sessions[sessionID]
        }

        func allKnownSessions() -> [DelegationSessionProvenance] {
            Array(sessions.values)
        }
    }

    @MainActor
    private final class RecordingHandler: AgentSessionAdministrationOperationHandler {
        let operations: Set<DomainAgentSessionTargetOperation>
        var batches: [AgentSessionAdministrationAuthorizedBatch] = []

        init(_ operations: Set<DomainAgentSessionTargetOperation>) {
            self.operations = operations
        }

        func perform(_ batch: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
            batches.append(batch)
            return .object(["result": .string("applied"), "count": .int(batch.leases.count)])
        }
    }

    private func grantTree(_ fixture: Fixture, grantee: UUID, threshold: Int = 25) throws -> DomainDelegationScopeRecord {
        let request = try fixture.runtime.requestScope(
            requesterSessionID: grantee, requesterTabID: UUID(), kind: .tree(rootSessionID: grantee),
            capabilities: DomainDelegationScopeCapability.fullPreset,
            guardrails: .init(bulkConfirmationThreshold: threshold), reason: nil, idempotencyKey: nil
        ).get()
        return try fixture.runtime.approve(requestID: request.id).get()
    }

    func testReadOnlyApprovalAllowlistFailsClosedForShellAndMutationOptions() {
        let allowed = [
            "git --no-pager -c core.fsmonitor= -c core.hooksPath=/dev/null status --short", "git --no-pager log --no-ext-diff --no-textconv --oneline -n5",
            "git --no-pager -c core.fsmonitor= -c core.hooksPath=/dev/null diff --no-ext-diff --no-textconv --stat HEAD~1",
            "gh run view 123 --log-failed", "grep -rn needle Sources"
        ]
        for command in allowed {
            XCTAssertTrue(AgentSessionLinkReadOnlyApprovalPolicy.allows(command), command)
        }
        let denied = [
            "git status; rm -rf .", "git status && echo unsafe", "git diff > output", "grep $(touch x) Sources",
            "grep `touch x` Sources", "grep needle ~/.ssh/config", "grep needle Sources\ntouch x", "bash -c git status", "env git status",
            "git --no-pager status --short", "git --no-pager diff --no-ext-diff --no-textconv",
            "git --no-pager -c core.fsmonitor= -c core.hooksPath=/dev/null -c alias.diff=unsafe diff",
            "git -c alias.log=unsafe log", "git --no-pager diff --output=out", "git --no-pager log --ext-diff",
            "git --no-pager reset --hard", "gh run view 123 --web", "gh run cancel 123",
            "./conductor job list", "conductor job status abc", "./conductor job wait --request-key validation --full-log",
            "conductor job list", "./conductor job cancel abc", "./conductor app relaunch", "grep 'quoted pattern' Sources"
        ]
        for command in denied {
            XCTAssertFalse(AgentSessionLinkReadOnlyApprovalPolicy.allows(command), command)
        }
        let refusal = AgentSessionLaneMCPToolService.render(.refused(.destinationUnavailable)).objectValue
        XCTAssertEqual(refusal?["result"], .string("destination_unavailable"))
        XCTAssertEqual(refusal?["subreason"], .string("destination_changed"))
        // Listing workspaces cannot repair a changed destination; do not advertise it as a fix.
        XCTAssertNil(refusal?["next_call"])
        XCTAssertTrue(refusal?["hint"]?.stringValue?.contains("Open the intended workspace") == true)
    }

    func testGrantAllIsExplicitRevocableAndNotAvailableThroughMCPArguments() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        var decisions: [(UUID, String)] = []
        fixture.runtime.test_scopeDecision = { decisions.append(($0, $1)) }
        let request = try fixture.runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: [.observe], guardrails: .init(maxLiveSessions: 4), expiresInSeconds: 60,
            reason: nil, idempotencyKey: nil
        ).get()
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertThrowsError(try fixture.runtime.approve(requestID: request.id, capabilities: [.spawn]).get())
        let scope = try fixture.runtime.approve(requestID: request.id, grantAllForSession: true).get()
        XCTAssertEqual(scope.grant.capabilities, DomainDelegationScopeCapability.fullPreset)
        XCTAssertNil(scope.grant.guardrails.expiresAt)
        XCTAssertEqual(scope.grant.guardrails.maxLiveSessions, 4)
        XCTAssertEqual(decisions.count, 1)
        XCTAssertEqual(decisions.first?.0, overseer)
        XCTAssertTrue(decisions.first?.1.contains("granted") == true)
        fixture.runtime.revoke(scopeID: scope.id)
        XCTAssertFalse(fixture.runtime.hasLiveScope(grantedTo: overseer))
        XCTAssertEqual(decisions.count, 2)
        XCTAssertTrue(decisions.last?.1.contains("revoked") == true)
        do {
            _ = try await fixture.call(["op": .string("request_scope"), "grant_all": .bool(true)])
            XCTFail("Grant all is a user action, never an agent argument")
        } catch {}
        let denied = try fixture.runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .allSessions,
            capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        fixture.runtime.deny(requestID: denied.id)
        XCTAssertEqual(decisions.count, 3)
        XCTAssertTrue(decisions.last?.1.contains("denied") == true)
        let global = try fixture.runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .allSessions,
            capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        XCTAssertEqual(try fixture.runtime.approve(requestID: global.id, grantAllForSession: true).get().grant.capabilities, DomainDelegationScopeCapability.allSessionsPermitted)
    }

    func testRequestScopeReportsActualFullAccessGrantAndOffModeCardStillWorks() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: caller)
        var enabled = true
        fixture.runtime.isGlobalAutoApproveEnabled = { enabled }
        let args: [String: Value] = [
            "op": .string("request_scope"), "kind": .string("session"),
            "session_id": .string(target.uuidString),
            "capabilities": .array([.string("observe"), .string("control")])
        ]
        let granted = try await fixture.call(args)
        XCTAssertEqual(granted["result"], .string("granted"))
        let scope = try XCTUnwrap(granted["scope"]?.objectValue)
        let record = try XCTUnwrap(fixture.runtime.allLiveScopes().first { $0.grant.unrestricted })
        XCTAssertEqual(granted["scope_id"], .string(record.id.uuidString))
        XCTAssertEqual(scope["scope_id"], granted["scope_id"])
        XCTAssertEqual(scope["kind"], .string("all_sessions"))
        XCTAssertEqual(scope["unrestricted"], .bool(true))
        XCTAssertEqual(scope["capabilities"], .array(DomainDelegationScopeCapability.allCases.map { .string($0.rawValue) }))
        XCTAssertTrue(granted["guidance"]?.stringValue?.contains("Overseer full access") == true)
        XCTAssertFalse(granted["guidance"]?.stringValue?.contains("standing approval for this session") == true)
        for key in ["kind", "capabilities", "guardrails"] {
            XCTAssertEqual(granted[key], scope[key], "Legacy receipt fields must describe the actual covering grant")
        }
        XCTAssertEqual(granted["requested_scope"]?.objectValue?["kind"], .string("session"))
        XCTAssertEqual(granted["requested_scope"]?.objectValue?["capabilities"], args["capabilities"])
        enabled = false
        fixture.runtime.reconcileGlobalAutoApprove()
        let pending = try await fixture.call(args)
        XCTAssertEqual(pending["result"], .string("pending_user_approval"))
        let requestID = try XCTUnwrap(pending["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let ordinary = try fixture.runtime.approve(requestID: requestID).get()
        let status = try await fixture.call(["op": .string("scope_status"), "request_id": .string(requestID.uuidString)])
        XCTAssertEqual(status["scope"]?.objectValue?["scope_id"], .string(ordinary.id.uuidString))
        XCTAssertFalse(ordinary.grant.unrestricted)
    }

    func testContinuityMetadataIsReservedForScopeStatus() async throws {
        let fixture = Fixture()
        fixture.runtime.isGlobalAutoApproveEnabled = { false }
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        let pending = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        let requestID = try XCTUnwrap(pending["request_id"])
        let status = try await fixture.call(["op": .string("scope_status"), "request_id": requestID])
        XCTAssertNotNil(status["continuity_save_state"])
        XCTAssertNotNil(status["continuity_durable"])
        let released = try await fixture.call(["op": .string("release_scope"), "request_id": requestID])
        for result in [pending, released] {
            XCTAssertNotNil(result["authority_available"])
            for key in ["continuity_save_state", "continuity_durable", "continuity_detail", "continuity_operation_id", "unsettled_scope_ids"] {
                XCTAssertNil(result[key], key)
            }
        }
    }

    func testGrantAllForSessionAndGlobalSettingApproveLaterRequestsWithoutAnotherCard() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        var globalEnabled = false
        fixture.runtime.isGlobalAutoApproveEnabled = { globalEnabled }
        func requestID(_ value: [String: Value]) throws -> UUID {
            try XCTUnwrap(value["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        }

        // No standing consent: the request waits for a card.
        let first = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        XCTAssertEqual(first["result"], .string("pending_user_approval"))
        let firstScope = try fixture.runtime.approve(requestID: requestID(first), grantAllForSession: true).get()
        XCTAssertEqual(fixture.runtime.sessionWideApprovals, [overseer])

        // Grant all covers this session's later requests of any kind: granted at once, no card.
        let second = try await fixture.call([
            "op": .string("request_scope"), "kind": .string("all_sessions"), "capabilities": .array([.string("observe")])
        ])
        XCTAssertEqual(second["result"], .string("granted"))
        XCTAssertEqual(try fixture.runtime.requests[requestID(second)]?.state.label, "granted")
        XCTAssertEqual(fixture.runtime.allLiveScopes().count, 2)

        // Another session gets no free pass from this session's Grant all.
        let other = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: other)
        let otherRequest = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        XCTAssertEqual(otherRequest["result"], .string("pending_user_approval"))
        try fixture.runtime.deny(requestID: requestID(otherRequest))

        // Revoking one of the session's grants withdraws its standing approval.
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        fixture.runtime.revoke(scopeID: firstScope.id)
        XCTAssertTrue(fixture.runtime.sessionWideApprovals.isEmpty)
        let third = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        XCTAssertEqual(third["result"], .string("pending_user_approval"))
        try fixture.runtime.deny(requestID: requestID(third))

        // The global setting is global: any request is answered with one unrestricted grant that
        // holds every capability over every session, however narrow the request was.
        globalEnabled = true
        fixture.endpoint = fixture.makeEndpoint(session: other)
        let global = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        XCTAssertEqual(global["result"], .string("granted"))
        let globalScope = try XCTUnwrap(fixture.runtime.allLiveScopes().first { $0.grant.granteeSessionID == other })
        XCTAssertEqual(globalScope.grant.kind, .allSessions)
        XCTAssertEqual(globalScope.grant.capabilities, DomainDelegationScopeCapability.fullPreset)
        XCTAssertTrue(globalScope.grant.unrestricted)
        XCTAssertFalse(fixture.runtime.sessionWideApprovals.contains(other), "the global setting is not Grant all")
        fixture.runtime.reconcileGlobalAutoApprove()
        XCTAssertTrue(fixture.runtime.hasLiveScope(grantedTo: other), "still on: the global grant stays")

        // Turning the setting off withdraws every global grant at once.
        globalEnabled = false
        fixture.runtime.reconcileGlobalAutoApprove()
        XCTAssertFalse(fixture.runtime.hasLiveScope(grantedTo: other), "off means off")
        // Stopping a standing approval from Active delegations brings the card back.
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        let again = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        _ = try fixture.runtime.approve(requestID: requestID(again), grantAllForSession: true).get()
        fixture.runtime.endSessionWideApproval(sessionID: overseer)
        let afterStop = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe")])])
        XCTAssertEqual(afterStop["result"], .string("pending_user_approval"))
    }

    func testScopeValueSerializesRestrictedAndUnrestrictedGrantsWithoutDuplicateKeys() throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let grantee = UUID()
        let request = try runtime.requestScope(
            requesterSessionID: grantee, requesterTabID: nil, kind: .tree(rootSessionID: grantee),
            capabilities: [.observe], guardrails: .init(bulkConfirmationThreshold: 5), reason: nil, idempotencyKey: nil
        ).get()
        let restricted = try runtime.approve(requestID: request.id).get()
        runtime.isGlobalAutoApproveEnabled = { true }
        let unrestricted = try XCTUnwrap(runtime.ensureGlobalAutoApproveScope(for: grantee))
        let restrictedValue = try XCTUnwrap(SessionAdminMCPToolService.scopeValue(restricted, now: Date()).objectValue)
        XCTAssertEqual(restrictedValue["unrestricted"], .bool(false))
        XCTAssertEqual(restrictedValue["guardrails"]?.objectValue?["bulk_confirmation_threshold"], .int(5))
        let unrestrictedValue = try XCTUnwrap(SessionAdminMCPToolService.scopeValue(unrestricted, now: Date()).objectValue)
        XCTAssertEqual(unrestrictedValue["unrestricted"], .bool(true))
        XCTAssertNil(unrestrictedValue["guardrails"]?.objectValue?["bulk_confirmation_threshold"])
    }

    func testForkPreparesUnloadedSourceAndReportsPreparationFailures() async throws {
        let source = UUID()
        var prepared: [UUID] = []
        for (failure, authorized, expected) in [
            (SessionAdminWindowsStructureHost.ForkPreparation.missing, true, "not found"),
            (.ambiguous, true, "more than one place"),
            (.unreadable, true, "could not be read"),
            (.changed, true, "Retry fork")
        ] {
            let host = SessionAdminWindowsStructureHost(preparation: { target, _ in
                prepared.append(target)
                return failure
            })
            do {
                _ = try await host.fork(sessionID: source, upToItemID: nil, isStillAuthorized: { authorized })
                XCTFail("fork must refuse when preparation fails (\(failure))")
            } catch let SessionAdminHostError.refused(code, detail, _) {
                XCTAssertTrue(code.hasPrefix("target_"), code)
                XCTAssertTrue(detail.contains(expected), detail)
            }
        }
        XCTAssertEqual(prepared, Array(repeating: source, count: 4), "an unloaded source is prepared, never refused outright")
        var modelPrepared = 0
        let modelHost = SessionAdminWindowsStructureHost(preparation: { _, _ in modelPrepared += 1
            return .missing
        })
        let model = await modelHost.setModel(sessionID: source, modelID: "explore", isStillAuthorized: { true })
        XCTAssertEqual(modelPrepared, 1, "set_model prepares an unloaded target instead of refusing it as not live")
        guard case let .invalid(detail) = model else { return XCTFail("expected the preparation refusal, got \(model)") }
        XCTAssertTrue(detail.contains("not found"), detail)
        let revoked = SessionAdminWindowsStructureHost(preparation: { _, _ in .changed })
        do {
            _ = try await revoked.fork(sessionID: source, upToItemID: nil, isStillAuthorized: { false })
            XCTFail("revoked authority must not fork")
        } catch SessionAdminHostError.authorityEnded {}
    }

    func testCreateLaneReportsAppRefusalDetailWithoutDestinationHint() throws {
        var receipt = AgentSessionLaneCreateReceipt.refused(.destinationUnavailable)
        receipt.destinationFailure = .creationRejected("The Agent session could not be started because its workspace binding was not durably accepted (reason=workspace_persistence_rejected).")
        receipt.refusalDetail = "The Agent session could not be started because its workspace binding was not durably accepted (reason=workspace_persistence_rejected)."
        receipt.refusalStage = "host_allocation"
        let value = try XCTUnwrap(AgentSessionLaneMCPToolService.render(receipt).objectValue)
        XCTAssertEqual(value["subreason"], .string("lane_creation_rejected"))
        XCTAssertEqual(value["retryable"], .bool(false))
        XCTAssertNil(value["next_call"])
        XCTAssertTrue(value["detail"]?.stringValue?.contains("workspace_persistence_rejected") == true)
        XCTAssertFalse(value["hint"]?.stringValue?.contains("No unambiguous active destination") == true)
    }

    func testTargetlessHiddenDenialsAreStructuredNotARouteError() throws {
        for (denial, code) in [
            (DomainDelegationScopeDenial.selfTarget, "self_target"),
            (.generationStale, "scope_changed"),
            (.operationNotScopeAuthorizable, "operation_not_scope_authorizable"),
            (.membershipProofMissing, "not_authorized"),
            (.unknownScope, "not_authorized")
        ] {
            let value = try XCTUnwrap(SessionAdminMCPToolService.deniedValue(denial, sessionID: nil).objectValue)
            XCTAssertEqual(value["result"], .string("denied"))
            XCTAssertEqual(value["code"], .string(code))
            XCTAssertFalse(value["detail"]?.stringValue?.contains("exact route") ?? true)
            XCTAssertEqual(value["next_call"]?.objectValue?["tool"], .string("session_admin"))
        }
    }

    func testExistingBranchRefusalNamesTheWorktreeAndNextStep() {
        XCTAssertEqual(SessionAdminWindowsWorktreeHost.shortBranch("refs/heads/e2e/1392"), "e2e/1392")
        let held = SessionAdminWindowsWorktreeHost.branchExistsDetail(
            "e2e/1392", repository: "/tmp/repo-wt", workspaceRoot: "/tmp/repo", checkedOutAt: "/tmp/wt", provenBeforeCreation: true
        )
        XCTAssertTrue(held.contains("/tmp/wt") && held.contains("worktree_bind"), held)
        XCTAssertTrue(held.contains("repository /tmp/repo-wt (for workspace root /tmp/repo)"), held)
        XCTAssertTrue(held.contains("Nothing was created."), held)
        let bare = SessionAdminWindowsWorktreeHost.branchExistsDetail(
            "e2e/1392", repository: "/tmp/repo", workspaceRoot: nil, checkedOutAt: nil, provenBeforeCreation: true
        )
        XCTAssertTrue(bare.contains("new branch name"), bare)
        XCTAssertTrue(bare.contains("already exists in repository /tmp/repo.") && !bare.contains("workspace root"), bare)
        // Git's own failure past the commit fence keeps the branch_exists text but proves nothing about creation.
        let raced = SessionAdminWindowsWorktreeHost.branchExistsDetail(
            "e2e/1392", repository: "/tmp/repo", workspaceRoot: nil, checkedOutAt: nil, provenBeforeCreation: false
        )
        XCTAssertTrue(raced.contains("Branch 'e2e/1392' already exists in repository /tmp/repo"), raced)
        XCTAssertFalse(raced.contains("Nothing was created"), raced)
    }

    func testHostErrorsRenderAsStructuredRefusalsNotBareEnumNames() throws {
        let target = UUID()
        let cases: [(SessionAdminHostError, String, Bool)] = [
            (.sessionUnavailable, "session_unavailable", false),
            (.notIdle, "target_busy", true),
            (.authorityEnded, "scope_revoked", false),
            (.usageEvidenceUnavailable, "usage_evidence_unavailable", false),
            (.guardrailExceeded(limit: 1, current: 1), "guardrail_exceeded", false),
            (.invalid("bad"), "invalid_request", false)
        ]
        for (error, code, retryable) in cases {
            let value = try XCTUnwrap(error.refusalValue(op: "fork", targets: [target]).objectValue)
            XCTAssertEqual(value["result"], .string("not_applied"), code)
            XCTAssertEqual(value["code"], .string(code))
            XCTAssertEqual(value["retryable"], .bool(retryable), code)
            XCTAssertEqual(value["affected"], .array([.string(target.uuidString)]))
            XCTAssertNotNil(value["next_call"]?.objectValue?["tool"], code)
            XCTAssertNotEqual(value["detail"]?.stringValue, String(describing: error), "detail is the readable message")
        }
        let branch = try XCTUnwrap(SessionAdminHostError.refused(
            code: "branch_exists", detail: "exists",
            nextCall: .object(["tool": .string("session_admin"), "arguments": .object(["op": .string("worktree_bind")])])
        ).refusalValue(op: "worktree_create", targets: [target]).objectValue)
        XCTAssertEqual(branch["code"], .string("branch_exists"))
        XCTAssertEqual(branch["next_call"]?.objectValue?["arguments"]?.objectValue?["op"], .string("worktree_bind"))
        let invalid = try XCTUnwrap(SessionAdminHostError.invalid("bad").refusalValue(op: "fork", targets: [target]).objectValue)
        XCTAssertEqual(invalid["next_call"]?.objectValue?["arguments"]?.objectValue?["op"], .string("get"), "not a generic scope_status")
        let unavailable = try XCTUnwrap(SessionAdminHostError.sessionUnavailable.refusalValue(op: "fork", targets: [target]).objectValue)
        XCTAssertEqual(unavailable["next_call"]?.objectValue?["tool"], .string("become_overseer"))
    }

    func testRequestScopeAcceptsSessionKindWithItsSessionID() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        let target = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        let value = try await fixture.call([
            "op": .string("request_scope"), "kind": .string("session"), "session_id": .string(target.uuidString),
            "capabilities": .array([.string("observe"), .string("control")])
        ])
        XCTAssertEqual(value["result"], .string("pending_user_approval"))
        let id = try XCTUnwrap(value["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(fixture.runtime.requests[id]?.kind, .session(targetSessionID: target))
    }

    func testDiscoveryCatalogDoesNotClaimLaneOrRunCreationNeedsSpawn() throws {
        let rows = try XCTUnwrap(SessionAdminMCPToolService.operationCatalog().arrayValue).compactMap(\.objectValue)
        func row(_ tool: String, _ op: String) throws -> [String: Value] {
            try XCTUnwrap(rows.first { $0["tool"] == .string(tool) && $0["op"] == .string(op) }, "\(tool).\(op)")
        }
        for (tool, op) in [("agent_session_link", "create_lane"), ("agent_run", "start")] {
            let entry = try row(tool, op)
            // Creation is authorized by activation/a link (lanes) or routing (runs); a scope only adds
            // limits. Listing spawn as required made agents refuse to try.
            XCTAssertNil(entry["scope_capabilities"], "\(tool).\(op) requires no scope capability")
            XCTAssertFalse(entry["guidance"]?.stringValue?.isEmpty ?? true)
        }
    }

    func testGlobalAutoApproveAuthorizesEveryOperationWithoutRequestScopeOrCard() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        let unrelated = UUID()
        let lane = UUID()
        for id in [overseer, unrelated, lane] {
            fixture.source.add(id, parent: nil)
        }
        var global = false
        fixture.runtime.isGlobalAutoApproveEnabled = { global }
        let handler = RecordingHandler([.adminRename, .adminRetire])
        fixture.core.register(handler)
        func perform(
            _ operation: DomainAgentSessionTargetOperation, _ targets: [UUID], key: String? = nil
        ) async throws -> AgentSessionAdministrationOutcome {
            try await fixture.core.perform(.init(
                operation: operation, caller: .agentSession(overseer), targetSessionIDs: targets, idempotencyKey: key
            ))
        }

        guard case .denied(.unknownScope, _) = try await perform(.adminRename, [unrelated]) else {
            return XCTFail("with the setting off and no grant, nothing is authorized")
        }
        XCTAssertTrue(fixture.runtime.allLiveScopes().isEmpty)

        global = true
        guard case .completed = try await perform(.adminRename, [unrelated]) else {
            return XCTFail("global on: an unrelated session is managed without any request")
        }
        var many: [UUID] = []
        for _ in 0 ..< 40 {
            let id = UUID()
            fixture.source.add(id, parent: nil)
            many.append(id)
        }
        guard case .completed = try await perform(.adminRename, many, key: "bulk") else {
            return XCTFail("global on: no bulk card")
        }
        guard case .completed = try await perform(.adminRetire, [lane], key: "retire") else {
            return XCTFail("global on: no always-carded retire card")
        }
        XCTAssertEqual(handler.batches.count, 3)
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty, "no card was ever raised")
        let scopes = fixture.runtime.allLiveScopes()
        XCTAssertEqual(scopes.count, 1, "one standing global grant is minted once and reused")
        let scope = try XCTUnwrap(scopes.first)
        XCTAssertEqual(scope.grant.granteeSessionID, overseer)
        XCTAssertEqual(scope.grant.kind, .allSessions)
        XCTAssertEqual(scope.grant.capabilities, DomainDelegationScopeCapability.fullPreset)
        XCTAssertTrue(scope.grant.unrestricted)
        XCTAssertNil(scope.grant.guardrails.expiresAt)

        global = false
        fixture.runtime.reconcileGlobalAutoApprove()
        XCTAssertTrue(fixture.runtime.allLiveScopes().isEmpty, "turning the setting off revokes the global grant")
        guard case .denied = try await perform(.adminRename, [unrelated]) else {
            return XCTFail("off means off")
        }
    }

    func testScopeStatusDiscoversOperationsAndCurrentGrantsBeforeFailure() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        let scope = try grantTree(fixture, grantee: overseer)
        let value = try await fixture.call(["op": .string("scope_status")])
        let catalog = try XCTUnwrap(value["operation_catalog"]?.arrayValue).compactMap(\.objectValue)
        let link = try XCTUnwrap(catalog.first { $0["tool"] == .string("session_admin") && $0["op"] == .string("link") })
        XCTAssertEqual(try Set(XCTUnwrap(link["scope_capabilities"]?.arrayValue).compactMap(\.stringValue)), ["observe", "control", "restructure"])
        XCTAssertTrue(catalog.contains { $0["tool"] == .string("agent_session_link") && $0["op"] == .string("create_lane") })
        XCTAssertTrue(catalog.contains { $0["tool"] == .string("agent_run") && $0["op"] == .string("start") })
        let steer = try XCTUnwrap(catalog.first { $0["tool"] == .string("agent_run") && $0["op"] == .string("steer") })
        XCTAssertEqual(steer["authority"], .string("direct_child_or_exact_manage_link"))
        XCTAssertEqual(steer["managed_target_op"], .string("steer"))
        XCTAssertNil(steer["scope_capabilities"], "A broad scope must not be advertised as raw child control authority")
        XCTAssertEqual(value["scopes"]?.arrayValue?.first?.objectValue?["scope_id"], .string(scope.id.uuidString))
    }

    func testImplicitScopeSelectsUniqueCapableGrantAndRefusesAmbiguity() throws {
        let fixture = Fixture()
        let overseer = UUID(), target = UUID()
        fixture.source.add(overseer, parent: nil)
        fixture.source.add(target, parent: overseer)
        let request = try fixture.runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try fixture.runtime.approve(requestID: request.id).get()
        let capable = try grantTree(fixture, grantee: overseer)
        let link = AgentSessionAdministrationRequest(operation: .adminLink, caller: .agentSession(overseer), targetSessionIDs: [target])
        guard case let .authorized(batch) = fixture.core.authorize(link) else { return XCTFail("Unique capable grant must be selected") }
        XCTAssertEqual(batch.scope.id, capable.id)
        _ = try grantTree(fixture, grantee: overseer)
        guard case let .scopeSelectionRequired(ids) = fixture.core.authorize(link) else { return XCTFail("Multiple capable grants must require selection") }
        XCTAssertEqual(ids.count, 2)
    }

    // MARK: - Transactional continuity, not a live permission gate

    func testStoreRoundTripsCommittedGrantsWithoutAnyTerminationSeal() async throws {
        let store = makeStore()
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: store)
        let kept = try grantScope(runtime, to: UUID())
        let revoked = try grantScope(runtime, to: UUID())
        XCTAssertTrue(runtime.authorize(authorizationRequest(kept)).isAuthorized, "Live approval does not wait for a disk commit")
        await runtime.flushPersistence()
        XCTAssertEqual(runtime.continuityState, "saved")
        runtime.revoke(scopeID: revoked.id)
        XCTAssertFalse(runtime.authorize(authorizationRequest(revoked)).isAuthorized)
        await runtime.flushPersistence()
        // No quit, freeze, seal, or JSON rewrite is necessary for committed continuity.
        let restarted = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await restarted.bootstrap(store: makeStore())
        XCTAssertEqual(restarted.liveScopes(grantedTo: kept.grant.granteeSessionID).map(\.id), [kept.id])
        XCTAssertFalse(restarted.hasLiveScope(grantedTo: revoked.grant.granteeSessionID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scopeFile.path), "New writes must never recreate the legacy JSON")
    }

    func testFractionalExpiryRoundTripsWithoutDiscardingAValidGrant() throws {
        let date = Date(timeIntervalSince1970: 2_000_000_000.123456)
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, now: { date }, notifyCatalogChanged: { _ in })
        let requester = UUID()
        let request = try runtime.requestScope(
            requesterSessionID: requester,
            requesterTabID: nil,
            kind: .tree(rootSessionID: requester),
            capabilities: [.observe],
            guardrails: .init(),
            expiresInSeconds: 60,
            reason: nil,
            idempotencyKey: nil
        ).get()
        let record = try runtime.approve(requestID: request.id).get()
        let store = makeStore()
        XCTAssertEqual(store.replace(with: [record.grant]), .applied)
        guard case let .ready(_, grants, _) = store.loadForLaunch() else { return XCTFail("Fractional epoch conversion must not discard a valid grant") }
        XCTAssertEqual(grants, [record.grant])
    }

    func testMixedSourceRecoveryRequiresUserActionPreservesExpiryAndDoesNotReapproveOnRestart() async throws {
        let date = Date(timeIntervalSince1970: 2_000_000_000.123456), requester = UUID()
        let prior = DelegationScopeRuntime(persistenceMode: .ephemeral, now: { date }, notifyCatalogChanged: { _ in })
        let request = try prior.requestScope(
            requesterSessionID: requester, requesterTabID: nil, kind: .tree(rootSessionID: requester),
            capabilities: [.observe, .organize], guardrails: .init(maxLiveSessions: 3), expiresInSeconds: 60,
            reason: nil, idempotencyKey: nil
        ).get()
        let original = try prior.approve(requestID: request.id).get().grant
        let bytes = try JSONEncoder().encode(DelegationScopeDocument(scopes: [original]))
        try bytes.write(to: scopeFile)
        let makeRecoveryStore = { [self] in
            DelegationScopeStore(fileURL: scopeFile, backupsDirectoryURL: temporaryDirectory, mode: .enabled, legacyPolicy: .userReview)
        }
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, now: { date }, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: makeRecoveryStore())
        XCTAssertFalse(runtime.hasLiveScope(grantedTo: requester))
        let offer = try XCTUnwrap(runtime.continuityRecoveryOffers.first)
        runtime.approveContinuityRecovery(sourceID: offer.id) // Explicit user-facing recovery action.
        let recovered = try XCTUnwrap(runtime.liveScopes(grantedTo: requester).first)
        XCTAssertNotEqual(recovered.id, original.id)
        XCTAssertEqual(recovered.grant.capabilities, original.capabilities)
        XCTAssertEqual(recovered.grant.guardrails, original.guardrails, "Recovery cannot remove the displayed absolute expiry or limits")
        await runtime.flushPersistence()
        let restarted = DelegationScopeRuntime(persistenceMode: .requiresStore, now: { date }, notifyCatalogChanged: { _ in })
        await restarted.bootstrap(store: makeRecoveryStore())
        XCTAssertEqual(restarted.liveScopes(grantedTo: requester).map(\.id), [recovered.id])
        XCTAssertTrue(restarted.continuityRecoveryOffers.isEmpty, "Already saved compatible authority needs no repeated approval")
        XCTAssertEqual(try Data(contentsOf: scopeFile), bytes)
    }

    func testLegacyLockAndFailedOpenNeverVetoExplicitLiveApprovedTask() async throws {
        let locations = OverseerContinuityRepository.production()
        XCTAssertEqual(locations.databaseURL.deletingLastPathComponent().deletingLastPathComponent(), locations.legacyDirectory)
        #if DEBUG
            // A test process is isolated from the user's real overseer state, never the app's path.
            XCTAssertTrue(locations.legacyDirectory.lastPathComponent.hasPrefix("RepoPromptCE-XCTest-Overseer-"))
            XCTAssertTrue(locations.databaseURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))
            XCTAssertFalse(locations.databaseURL.path.contains("RepoPrompt CE Debug"))
        #else
            XCTAssertEqual(locations.legacyDirectory.lastPathComponent, "RepoPrompt CE")
        #endif
        let legacyGrant = try grantScope(DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in }), to: UUID())
        let original = try JSONEncoder().encode(DelegationScopeDocument(scopes: [legacyGrant.grant]))
        try original.write(to: scopeFile)
        let child = Process(), ready = Pipe(), release = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import fcntl,sys; f=open(sys.argv[1],'a'); fcntl.flock(f,fcntl.LOCK_EX); print('locked',flush=True); sys.stdin.readline()", scopeFile.path + ".lock"]
        child.standardOutput = ready
        child.standardInput = release
        try child.run()
        defer { if child.isRunning { child.terminate()
            child.waitUntilExit()
        } }
        XCTAssertEqual(String(data: ready.fileHandleForReading.availableData, encoding: .utf8), "locked\n")
        for failOpen in [true, false] {
            let directory = temporaryDirectory.appendingPathComponent("destination-\(failOpen)")
            let obstruction = directory.appendingPathComponent("blocked")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if failOpen { try Data("not a directory".utf8).write(to: obstruction) }
            let store = DelegationScopeStore(
                fileURL: scopeFile,
                backupsDirectoryURL: directory,
                mode: .enabled,
                databaseURL: obstruction.appendingPathComponent("Overseer/continuity.sqlite"),
                legacyPolicy: .userReview
            )
            let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
            await runtime.bootstrap(store: store)
            XCTAssertTrue(runtime.canUseAuthority)
            XCTAssertNil(runtime.authorityUnavailableReason)
            XCTAssertFalse(runtime.hasLiveScope(grantedTo: legacyGrant.grant.granteeSessionID), "Unknown mixed saved grants cannot become permission")
            let fixture = Fixture(runtime: runtime), caller = UUID(), target = UUID()
            fixture.endpoint = fixture.makeEndpoint(session: caller)
            fixture.source.add(caller, parent: nil)
            fixture.source.add(target, parent: caller)
            let handler = RecordingHandler([.adminRename])
            fixture.core.register(handler)
            let unapproved = try? await fixture.call(["op": .string("rename"), "session_id": .string(target.uuidString), "name": .string("Unapproved")])
            if let unapproved {
                XCTAssertEqual(unapproved["result"], .string("denied"), "Storage failure cannot invent authority before the user approves")
            }
            XCTAssertTrue(handler.batches.isEmpty)
            let requested = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("observe"), .string("organize")])])
            XCTAssertEqual(requested["authority_available"], .bool(true))
            let id = try XCTUnwrap(requested["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            let grant = try runtime.approve(requestID: id).get() // Actual app-owned user approval, never a tool argument.
            let result = try await fixture.call(["op": .string("rename"), "session_id": .string(target.uuidString), "name": .string("Assigned task")])
            XCTAssertEqual(handler.batches.count, 1, "The approved action must actually reach its handler")
            XCTAssertNotNil(result["result"])
            await runtime.flushPersistence()
            let status = try await fixture.call(["op": .string("scope_status")])
            XCTAssertEqual(status["authority_available"], .bool(true))
            XCTAssertEqual(status["continuity_save_state"], .string(failOpen ? "failed" : "saved"))
            if failOpen {
                XCTAssertNotNil(status["continuity_detail"])
                XCTAssertTrue(runtime.isCurrent(lease(grant)))
                try FileManager.default.removeItem(at: obstruction)
                await runtime.retryContinuityNow()
                XCTAssertEqual(runtime.continuityState, "saved", "The same failed runtime must recover without relaunch")
            }
            XCTAssertEqual(try Data(contentsOf: scopeFile), original, "A debug repair cannot modify the mixed/release source")
            runtime.revoke(scopeID: grant.id)
            await runtime.flushPersistence()
            XCTAssertFalse(runtime.authorize(authorizationRequest(grant)).isAuthorized)
        }
        release.fileHandleForWriting.write(Data("done\n".utf8))
        child.waitUntilExit()
    }

    func testFailedSaveKeepsLiveApprovalAndLocalRevokeAndRetriesSameOperation() async throws {
        let gate = DelegationScopeFileWriteGate()
        let store = makeStore(beforeCommit: { try gate.check() })
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: store)
        gate.setFailing(true)
        let grant = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        XCTAssertEqual(runtime.continuityState, "failed")
        XCTAssertTrue(runtime.authorize(authorizationRequest(grant)).isAuthorized)
        XCTAssertNil(runtime.lastContinuityOperationID, "A failed write cannot produce a committed receipt")
        runtime.revoke(scopeID: grant.id)
        XCTAssertFalse(runtime.authorize(authorizationRequest(grant)).isAuthorized)
        await runtime.flushPersistence()
        gate.setFailing(false)
        await runtime.retryContinuityNow()
        XCTAssertEqual(runtime.continuityState, "saved")
        XCTAssertNotNil(runtime.lastContinuityOperationID)
        let restored = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await restored.bootstrap(store: makeStore())
        XCTAssertFalse(restored.hasLiveScope(grantedTo: grant.grant.granteeSessionID))
    }

    func testSavedGrantFailedRevokeReportsUnsettledWithoutClaimingCrashDurability() async throws {
        let gate = DelegationScopeFileWriteGate()
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: makeStore(beforeCommit: { try gate.check() }))
        let revoked = try grantScope(runtime, to: UUID()), unrelated = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        let committedGrantReceipt = runtime.lastContinuityOperationID
        gate.setFailing(true)
        runtime.revoke(scopeID: revoked.id)
        XCTAssertFalse(runtime.authorize(authorizationRequest(revoked)).isAuthorized)
        XCTAssertEqual(runtime.unsettledScopeIDs, [revoked.id])
        XCTAssertTrue(runtime.persistenceStatusMessage?.contains("unsettled") == true)
        XCTAssertEqual(runtime.lastContinuityOperationID, committedGrantReceipt, "Failed revoke cannot masquerade as a committed receipt")
        await runtime.flushPersistence()
        runtime.freezeForTermination() // Crash boundary: no retry can now commit the failed write.
        let settled = await runtime.settleForTermination(timeout: 0.05)
        XCTAssertFalse(settled)
        let restarted = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await restarted.bootstrap(store: makeStore())
        XCTAssertTrue(restarted.hasLiveScope(grantedTo: unrelated.grant.granteeSessionID), "Never wipe unrelated valid continuity")
        // No record exists for a wholly failed transaction. The receipt explicitly reports that
        // recovery can only restore the last committed grant; it must never claim a durable revoke.
        XCTAssertTrue(restarted.hasLiveScope(grantedTo: revoked.grant.granteeSessionID))
        gate.setFailing(false)
    }

    func testRevokeCommitsBeforeReturnAndSurvivesStaleLegacyImportAndRestart() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: makeStore())
        let grant = try grantScope(runtime, to: UUID()), kept = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        runtime.revoke(scopeID: grant.id)
        XCTAssertEqual(runtime.continuityState, "saved", "A successful terminal transaction is acknowledged before revoke returns")
        XCTAssertFalse(makeStore().currentGrants.contains { $0.id == grant.id })
        try JSONEncoder().encode(DelegationScopeDocument(scopes: [grant.grant, kept.grant])).write(to: scopeFile)
        let restart = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await restart.bootstrap(store: makeStore())
        XCTAssertFalse(restart.hasLiveScope(grantedTo: grant.grant.granteeSessionID))
        XCTAssertEqual(restart.liveScopes(grantedTo: kept.grant.granteeSessionID).map(\.id), [kept.id])
    }

    func testPermanentGrantRejectionDoesNotStrandALaterRevokeOrIndependentGrant() async throws {
        let gate = DelegationScopeFileWriteGate()
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: makeStore(beforeCommit: { try gate.check() }))
        let saved = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        gate.setRejection(.terminalIdentity)
        _ = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        XCTAssertTrue(runtime.persistenceStatusMessage?.contains("rejected") == true)
        gate.setRejection(nil)
        runtime.revoke(scopeID: saved.id)
        let later = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        XCTAssertEqual(runtime.continuityState, "failed", "The rejected operation remains honestly failed even after unrelated success")
        XCTAssertFalse(makeStore().currentGrants.contains { $0.id == saved.id })
        XCTAssertTrue(makeStore().currentGrants.contains { $0.id == later.id })
    }

    func testBlockedWriterQuitDeadlineAndLateDeletionsDuringAndAfterSettlement() async throws {
        let block = ScopeBlockedWriter()
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: makeStore(beforeCommit: { block.check() }))
        let first = try grantScope(runtime, to: UUID())
        await fulfillment(of: [block.entered], timeout: 3)
        defer { block.release.signal() }
        runtime.freezeForTermination()
        let enteredSettlement = expectation(description: "termination settlement started")
        let settling = Task { @MainActor in
            enteredSettlement.fulfill()
            // Time the settlement call itself, not XCTest's expectation scheduling around it.
            let start = ContinuousClock.now
            let settled = await runtime.settleForTermination(timeout: 0.25)
            return (settled, start.duration(to: .now))
        }
        await fulfillment(of: [enteredSettlement], timeout: 3)
        runtime.revokeAll(involving: first.grant.granteeSessionID)
        let (settled, elapsed) = await settling.value
        XCTAssertFalse(settled)
        XCTAssertLessThan(elapsed, .seconds(1), "Do not structurally join a blocked writer past the deadline")
        let after = UUID()
        runtime.revokeAll(involving: after)
        block.release.signal()
        await runtime.flushPersistence()
        let rows = try makeStore().repository.database.rows(kind: .scope)
        XCTAssertEqual(rows.first { $0.id == first.id.uuidString }?.terminal, true)
        let later = try grantScope(DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in }), to: after)
        XCTAssertEqual(makeStore().replace(with: [later.grant]), .rejected, "A deletion after settlement still permanently fences its session")
    }

    func testMalformedScopeEntryDoesNotDiscardUnrelatedCommittedGrant() async throws {
        let store = makeStore()
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: store)
        let valid = try grantScope(runtime, to: UUID())
        await runtime.flushPersistence()
        let badID = UUID().uuidString, bytes = Data("malformed grant payload".utf8)
        _ = try store.repository.database.commit(operationID: UUID(), origin: "corrupt-fixture", mutations: [.grant(.init(kind: .scope, id: badID, payload: bytes))])
        let restarted = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        let restartStore = makeStore()
        await restarted.bootstrap(store: restartStore)
        XCTAssertEqual(restarted.liveScopes(grantedTo: valid.grant.granteeSessionID).map(\.id), [valid.id])
        XCTAssertEqual(try restartStore.repository.database.rows(kind: .scope).first { $0.id == badID }?.payload, bytes)
        XCTAssertTrue(restarted.persistenceStatusMessage?.contains("preserved and inactive") == true)
    }

    func testMalformedLegacyTerminalHistoryPreservesBytesWithoutSilentlyRestoringGrant() throws {
        let grant = try grantScope(DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in }), to: UUID())
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(DelegationScopeDocument(scopes: [grant.grant]))) as? [String: Any])
        document["revoked_scope_ids"] = ["not-a-valid-uuid"]
        let bytes = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try bytes.write(to: scopeFile)
        let store = makeStore()
        XCTAssertTrue(store.currentGrants.isEmpty, "Unparseable terminal history cannot silently grant authority")
        XCTAssertEqual(try Data(contentsOf: scopeFile), bytes)
        XCTAssertEqual(try store.repository.database.legacySources().first?.bytes, bytes)
        XCTAssertTrue(store.diagnostic?.contains("malformed terminal history") == true)
    }

    func testLegacySourcesArePreservedIncludingUnknownRowsAndUncleanV1() throws {
        let grant = try grantScope(DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in }), to: UUID())
        for (index, bytes) in try [JSONEncoder().encode(DelegationScopeDocument(version: 1, scopes: [grant.grant], cleanShutdown: false)), Data("not JSON".utf8), Data(#"{"version":99,"scopes":[]}"#.utf8)].enumerated() {
            let directory = temporaryDirectory.appendingPathComponent("source-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(DelegationScopeStore.filename)
            try bytes.write(to: file)
            let store = makeStore(directory: directory)
            guard case let .ready(_, grants, _) = store.loadForLaunch() else { return XCTFail("Legacy recovery must not poison the destination") }
            XCTAssertEqual(grants.map(\.id), index == 0 ? [grant.id] : [])
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(try store.repository.database.legacySources().first?.bytes, bytes)
        }
    }

    func testStaleSnapshotsCannotEraseOtherRowsOrResurrectTerminalIDs() throws {
        let first = makeStore(), second = makeStore()
        _ = first.loadForLaunch()
        _ = second.loadForLaunch()
        let one = try grantScope(DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in }), to: UUID())
        let two = try grantScope(DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in }), to: UUID())
        XCTAssertEqual(first.replace(with: [one.grant]), .applied)
        XCTAssertEqual(second.replace(with: [two.grant]), .applied)
        XCTAssertEqual(Set(first.currentGrants.map(\.id)), [one.id, two.id])
        XCTAssertEqual(first.replace(with: [], revokedScopeIDs: [one.id]), .applied)
        XCTAssertEqual(second.replace(with: [one.grant]), .rejected)
        XCTAssertEqual(first.currentGrants.map(\.id), [two.id])
    }

    func testSuppressionPerformsNoFileIOButExplicitAuthorityStillWorks() async throws {
        let untouched = temporaryDirectory.appendingPathComponent("suppressed-does-not-exist")
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        let store = DelegationScopeStore(
            fileURL: untouched.appendingPathComponent(DelegationScopeStore.filename),
            backupsDirectoryURL: untouched,
            mode: .suppressed,
            legacyPolicy: .userReview
        )
        await runtime.bootstrap(store: store)
        let grant = try grantScope(runtime, to: UUID())
        XCTAssertTrue(runtime.authorize(authorizationRequest(grant)).isAuthorized)
        XCTAssertNil(runtime.durableDeletionUnavailableReason)
        XCTAssertEqual(runtime.continuityState, "not_persisted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: untouched.path))
    }

    // MARK: - undo strict keys

    /// `undo` accepts only `op` and `undo_token`: any other key is refused before the caller or the
    /// token is resolved, so an extra key can never ride a redemption. The public description and
    /// schema must state that exception instead of the generic "mutating calls take idempotency_key".
    func testUndoAcceptsOnlyOpAndTokenAndThePublicContractSaysSo() async throws {
        let fixture = Fixture()
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        let base: [String: Value] = ["op": .string("undo"), "undo_token": .string(UUID().uuidString)]
        let extras: [String: Value] = [
            "scope_id": .string(UUID().uuidString),
            "idempotency_key": .string("k"),
            "preview": .bool(true),
            "session_id": .string(UUID().uuidString)
        ]
        for (key, value) in extras.sorted(by: { $0.key < $1.key }) {
            var args = base
            args[key] = value
            do {
                _ = try await fixture.call(args)
                XCTFail("undo must refuse '\(key)'")
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, "session_admin undo does not support '\(key)'.", key)
            }
        }
        // Parser contract only: the bare form passes key validation. This fixture administers through
        // the core, not the front door, so the service then stops at its explicit not_implemented
        // guard; no redemption is exercised here. Success or any other error fails the test.
        do {
            _ = try await fixture.call(base)
            XCTFail("the bare undo form must reach the service's not_implemented guard in this fixture")
        } catch let MCPError.invalidParams(message) {
            XCTAssertEqual(message, "not_implemented: session_admin 'undo' is not implemented yet in this build.")
        }

        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.sessionAdmin))
        XCTAssertTrue(definition.description.contains("except `undo`, which accepts only `op` and `undo_token`"))
        let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        for key in ["scope_id", "idempotency_key", "preview"] {
            let text = try XCTUnwrap(properties[key]?.objectValue?["description"]?.stringValue)
            XCTAssertTrue(text.contains("except undo"), "\(key): \(text)")
        }
        let token = try XCTUnwrap(properties["undo_token"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(token.contains("undo accepts only op and undo_token"), token)
    }

    // MARK: - request_scope / scope_status / release_scope

    func testRequestScopeIsPendingUntilTheUserApprovesThenStatusAndReleaseFollow() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        let tab = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: overseer, tab: tab)

        let requested = try await fixture.call(["op": .string("request_scope"), "reason": .string("Clean up my lanes")])
        XCTAssertEqual(requested["result"], .string("pending_user_approval"))
        XCTAssertEqual(requested["kind"], .string("tree"))
        let requestID = try XCTUnwrap(requested["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertFalse(fixture.runtime.hasLiveScope(grantedTo: overseer), "nothing is granted before approval")
        XCTAssertEqual(
            fixture.runtime.pendingRequests(forTab: tab, sessionID: overseer).map(\.id), [requestID],
            "the card shows in the requester's tab while it is bound to the requesting session"
        )
        XCTAssertTrue(fixture.runtime.pendingRequests(forTab: tab, sessionID: UUID()).isEmpty)

        let pending = try await fixture.call(["op": .string("scope_status"), "request_id": .string(requestID.uuidString)])
        XCTAssertEqual(pending["result"], .string("pending_user_approval"))

        let record = try fixture.runtime.approve(requestID: requestID, capabilities: [.observe, .organize]).get()
        XCTAssertEqual(fixture.notificationBox.ids, [overseer], "the grantee's catalog is republished")
        let granted = try await fixture.call(["op": .string("scope_status"), "request_id": .string(requestID.uuidString)])
        XCTAssertEqual(granted["result"], .string("granted"))
        XCTAssertEqual(granted["scope"]?.objectValue?["capabilities"], .array([.string("observe"), .string("organize")]))

        let all = try await fixture.call(["op": .string("scope_status")])
        XCTAssertEqual(all["has_live_scope"], .bool(true))

        let released = try await fixture.call(["op": .string("release_scope")])
        XCTAssertEqual(released["result"], .string("released"))
        XCTAssertEqual(released["revoked_scope_ids"], .array([.string(record.id.uuidString)]))
        XCTAssertFalse(fixture.runtime.hasLiveScope(grantedTo: overseer))

        let afterRelease = try await fixture.call(["op": .string("scope_status"), "scope_id": .string(record.id.uuidString)])
        XCTAssertEqual(afterRelease["scope"]?.objectValue?["state"], .string("revoked"))
        let none = try await fixture.call(["op": .string("release_scope")])
        XCTAssertEqual(none["result"], .string("no_live_scope"))
    }

    func testRequesterCanWithdrawPendingScopeWithoutGrantingAuthority() async throws {
        let fixture = Fixture()
        let requester = UUID(), tab = UUID()
        let endpoint = fixture.makeEndpoint(session: requester, tab: tab)
        fixture.endpoint = endpoint
        let requested = try await fixture.call([
            "op": .string("request_scope"), "idempotency_key": .string("withdraw-pending")
        ])
        let requestID = try XCTUnwrap(requested["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let release: [String: Value] = ["op": .string("release_scope"), "request_id": .string(requestID.uuidString)]
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        do {
            _ = try await fixture.call(release)
            XCTFail("another requester cannot withdraw the pending card")
        } catch {}
        XCTAssertEqual(fixture.runtime.pendingRequests(forTab: tab, sessionID: requester).map(\.id), [requestID])
        fixture.endpoint = endpoint
        let cancelled = try await fixture.call(release)
        XCTAssertEqual(cancelled["result"], .string("cancelled"))
        XCTAssertTrue(fixture.runtime.pendingRequests(forTab: tab, sessionID: requester).isEmpty)
        XCTAssertFalse(fixture.runtime.hasLiveScope(grantedTo: requester))
        XCTAssertThrowsError(try fixture.runtime.approve(requestID: requestID).get(), "a stale approval card cannot mint authority")
        let repeated = try await fixture.call(release)
        XCTAssertEqual(repeated["result"], .string("already_cancelled"))
        let status = try await fixture.call(["op": .string("scope_status"), "request_id": .string(requestID.uuidString)])
        XCTAssertEqual(status["result"], .string("cancelled"))
        let retriedRequest = try await fixture.call([
            "op": .string("request_scope"), "idempotency_key": .string("withdraw-pending")
        ])
        XCTAssertEqual(retriedRequest["request_id"], requested["request_id"], "withdrawal keeps the idempotency receipt")
        XCTAssertEqual(retriedRequest["result"], .string("cancelled"))
    }

    func testRequestWithdrawalDoesNotReleaseAnAlreadyGrantedScope() async throws {
        let fixture = Fixture()
        let requester = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: requester)
        let requested = try await fixture.call(["op": .string("request_scope")])
        let requestID = try XCTUnwrap(requested["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let granted = try fixture.runtime.approve(requestID: requestID).get()
        let result = try await fixture.call(["op": .string("release_scope"), "request_id": .string(requestID.uuidString)])
        XCTAssertEqual(result["result"], .string("request_not_pending"))
        XCTAssertTrue(fixture.runtime.hasLiveScope(grantedTo: requester))
        do {
            _ = try await fixture.call([
                "op": .string("release_scope"), "request_id": .string(requestID.uuidString),
                "scope_id": .string(granted.id.uuidString)
            ])
            XCTFail("request and grant selectors must not be ambiguous")
        } catch {}
        XCTAssertTrue(fixture.runtime.hasLiveScope(grantedTo: requester))
    }

    func testRequestScopeIdempotencyReplaysAndConflicts() async throws {
        let fixture = Fixture()
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        let args: [String: Value] = [
            "op": .string("request_scope"), "idempotency_key": .string("k1"),
            "capabilities": .array([.string("observe")]),
            "guardrails": .object(["expires_in_seconds": .int(600)])
        ]
        let first = try await fixture.call(args)
        let replay = try await fixture.call(args)
        XCTAssertEqual(first["request_id"], replay["request_id"], "a relative lifetime makes the retry identical")
        XCTAssertEqual(first["guardrails"]?.objectValue?["expires_in_seconds"], .int(600))

        // The lifetime starts at approval.
        let requestID = try XCTUnwrap(first["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let beforeApproval = Date()
        let record = try fixture.runtime.approve(requestID: requestID).get()
        let expiresAt = try XCTUnwrap(record.grant.guardrails.expiresAt)
        XCTAssertGreaterThanOrEqual(expiresAt.timeIntervalSince(beforeApproval), 600)

        var changed = args
        changed["capabilities"] = .array([.string("organize")])
        let conflict = try await fixture.call(changed)
        XCTAssertEqual(conflict["result"], .string("idempotency_conflict"))
    }

    func testRequestScopeValidationIsReportedToTheRequester() async throws {
        let fixture = Fixture()
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        let restricted = try await fixture.call([
            "op": .string("request_scope"), "kind": .string("all_sessions"),
            "capabilities": .array([.string("observe"), .string("control")])
        ])
        XCTAssertEqual(restricted["result"], .string("invalid_request"))
        XCTAssertEqual(restricted["code"], .string("capability_not_permitted_for_kind"))

        let allSessions = try await fixture.call(["op": .string("request_scope"), "kind": .string("all_sessions")])
        XCTAssertEqual(allSessions["capabilities"], .array([.string("observe"), .string("organize"), .string("restructure")]))

        do {
            _ = try await fixture.call(["op": .string("request_scope"), "capabilities": .array([.string("delete_session")])])
            XCTFail("human-only actions are not capabilities")
        } catch {}
        do {
            _ = try await fixture.call(["op": .string("scope_status"), "targets": .array([])])
            XCTFail("lifecycle ops reject unknown keys")
        } catch {}
    }

    func testUnresolvedCallersAndOtherSessionsSeeOnlyTheUniformDenial() async throws {
        let fixture = Fixture()
        fixture.endpoint = nil
        await assertUnavailable { _ = try await fixture.call(["op": .string("request_scope")]) }

        var unbound = fixture.makeEndpoint(session: UUID())
        unbound = DomainAgentSessionLinkEndpointIdentity(
            windowID: unbound.windowID, workspaceID: unbound.workspaceID, tabID: unbound.tabID,
            sessionID: unbound.sessionID, persistentBindingGeneration: nil, bindingTransitionGeneration: 1
        )
        fixture.endpoint = unbound
        await assertUnavailable { _ = try await fixture.call(["op": .string("scope_status")]) }

        let owner = UUID()
        let record = try grantTree(fixture, grantee: owner)
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        await assertUnavailable {
            _ = try await fixture.call(["op": .string("scope_status"), "scope_id": .string(record.id.uuidString)])
        }
        await assertUnavailable {
            _ = try await fixture.call(["op": .string("release_scope"), "scope_id": .string(record.id.uuidString)])
        }
        XCTAssertTrue(fixture.runtime.hasLiveScope(grantedTo: owner), "a non-grantee cannot release")

        fixture.enabled = false
        do {
            _ = try await fixture.call(["op": .string("scope_status")])
            XCTFail("a disabled tool refuses every call")
        } catch {}
    }

    func testUnimplementedOperationsReportNotImplemented() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        _ = try grantTree(fixture, grantee: overseer)
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        do {
            _ = try await fixture.call(["op": .string("rename"), "session_id": .string(UUID().uuidString)])
            XCTFail("rename has no handler in this lane")
        } catch {
            XCTAssertTrue(String(describing: error).contains("not_implemented"), "\(error)")
        }
    }

    // MARK: - Administration core

    func testCoreRaisesOneCardHonoursUntickAndAppliesOnlyTheApprovedSubset() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let d = UUID()
        fixture.source.add(overseer, parent: nil)
        for child in [a, b, c, d] {
            fixture.source.add(child, parent: overseer)
        }
        // Unticking narrows to the threshold: the supplied card must still bind and apply once.
        let scope = try grantTree(fixture, grantee: overseer, threshold: 2)
        let handler = RecordingHandler([.adminSetPin])
        fixture.core.register(handler)
        let tab = UUID()
        func request(
            _ targets: [UUID],
            confirmation: UUID? = nil,
            key: String = "pin-1",
            arguments: [String: Value] = ["pinned": .bool(true)]
        ) -> AgentSessionAdministrationRequest {
            .init(
                operation: .adminSetPin, caller: .agentSession(overseer), callerTabID: tab,
                targetSessionIDs: targets, idempotencyKey: key, confirmationID: confirmation,
                arguments: arguments
            )
        }

        guard case let .pendingConfirmation(card, _) = try await fixture.core.perform(request([a, b, c])) else {
            return XCTFail("three items over a threshold of two must raise a card")
        }
        XCTAssertEqual(card.reason, .bulkThreshold)
        XCTAssertEqual(card.scopeID, scope.id)
        XCTAssertEqual(fixture.runtime.confirmations.pendingConfirmations(forTab: tab, sessionID: overseer).map(\.id), [card.id])
        guard case let .pendingConfirmation(replayed, _) = try await fixture.core.perform(request([a, b, c])) else {
            return XCTFail("an identical retry returns the same card")
        }
        XCTAssertEqual(replayed.id, card.id)
        guard case .idempotencyConflict = try await fixture.core.perform(request([a, b, d])) else {
            return XCTFail("the key is bound to the exact item set")
        }
        guard case .idempotencyConflict = try await fixture.core.perform(request([a, b, c], arguments: ["pinned": .bool(false)])) else {
            return XCTFail("the key is bound to the exact arguments: never the earlier card")
        }

        fixture.runtime.confirmations.setItem(c, ticked: false, confirmationID: card.id)
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
        guard case .denied(.confirmationMismatch, _) = try await fixture.core.perform(request([a, b, c], confirmation: card.id)) else {
            return XCTFail("an unticked item cannot be acted on")
        }
        guard case .denied(.confirmationMismatch, _) = try await fixture.core.perform(
            request([a, b], confirmation: card.id, arguments: ["pinned": .bool(false)])
        ) else {
            return XCTFail("changed arguments cannot ride an approval")
        }
        // The grantee gets a recoverable answer listing what was actually approved.
        let mismatch = try XCTUnwrap(SessionAdminMCPToolService.confirmationMismatchValue(
            fixture.runtime.confirmations.confirmation(id: card.id, granteeSessionID: overseer)
        ).objectValue)
        XCTAssertEqual(mismatch["code"], .string("confirmation_mismatch"))
        XCTAssertEqual(mismatch["approved_session_ids"], .array([.string(a.uuidString), .string(b.uuidString)]))
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: card.id, granteeSessionID: overseer)?.state, .approved,
            "a refused call never consumes the approval"
        )
        guard case .completed = try await fixture.core.perform(request([a, b], confirmation: card.id)) else {
            return XCTFail("the approved subset applies")
        }
        XCTAssertEqual(handler.batches.single?.leases.map(\.targetSessionID), [a, b])
        XCTAssertEqual(handler.batches.single?.confirmation?.approvedSessionIDs, [a, b])

        // The approval was consumed: replaying the carded request cannot re-authorize it.
        guard case .denied(.confirmationMismatch, _) = try await fixture.core.perform(request([a, b], confirmation: card.id)) else {
            return XCTFail("a consumed card authorizes nothing, even below the threshold")
        }
        XCTAssertEqual(handler.batches.count, 1)
        guard case .completed = try await fixture.core.perform(request([a], key: "uncarded")) else {
            return XCTFail("under-threshold scope authority still works without a supplied card")
        }
        XCTAssertEqual(handler.batches.count, 2)
    }

    func testBatchCardsCannotFollowATabRebindAndApplyingCardsRetainTheirKeys() throws {
        let fixture = Fixture()
        let owner = UUID()
        let rebound = UUID()
        let tab = UUID()
        let scope = try grantTree(fixture, grantee: owner)
        let coordinator = fixture.runtime.confirmations
        func request(_ key: String) throws -> PendingBatchConfirmation {
            guard case let .created(card) = coordinator.request(
                scope: scope, operation: .adminRetire, idempotencyKey: key,
                granteeTabID: tab, reason: .destructive,
                items: [.init(sessionID: UUID(), title: "Member", effect: "Retire")]
            ) else { throw NSError(domain: "test", code: 1) }
            return card
        }
        let pending = try request("pending")
        let applying = try request("applying")
        XCTAssertNotNil(coordinator.approve(confirmationID: applying.id))
        XCTAssertTrue(coordinator.beginApplying(confirmationID: applying.id))
        XCTAssertTrue(coordinator.pendingConfirmations(forTab: tab, sessionID: rebound).isEmpty)
        XCTAssertFalse(coordinator.isCurrentPresentation(confirmationID: pending.id, tabID: tab, sessionID: rebound))
        // A persisted sidebar candidate is not a live requesting-session binding. With no
        // explicit binding, even a card whose old owner still exists must not be actionable.
        XCTAssertFalse(coordinator.isCurrentPresentation(confirmationID: pending.id, tabID: tab, sessionID: nil))
        XCTAssertTrue(coordinator.isCurrentPresentation(confirmationID: pending.id, tabID: tab, sessionID: owner))
        coordinator.invalidateStaleConfirmations(tabID: tab, currentSessionID: rebound)
        XCTAssertNil(coordinator.approve(confirmationID: pending.id))
        for index in 0 ... BatchConfirmationCoordinator.maxRetainedConfirmations {
            let terminal = try request("terminal-\(index)")
            coordinator.deny(confirmationID: terminal.id)
        }
        XCTAssertEqual(coordinator.confirmation(id: applying.id, granteeSessionID: owner)?.state, .applying)
        guard case let .existing(retained) = coordinator.request(
            scope: scope, operation: .adminRetire, idempotencyKey: applying.idempotencyKey,
            granteeTabID: tab, reason: .destructive, items: applying.items
        ) else { return XCTFail("applying card must keep its key ownership") }
        XCTAssertEqual(retained.id, applying.id)
        coordinator.finishApplying(confirmationID: applying.id, succeeded: true)
        XCTAssertEqual(coordinator.confirmation(id: applying.id, granteeSessionID: owner)?.state, .consumed)
    }

    func testCoreDeniesNonMembersUniformlyAndRevocationInvalidatesCards() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        let member = UUID()
        let outsider = UUID()
        fixture.source.add(overseer, parent: nil)
        fixture.source.add(member, parent: overseer)
        fixture.source.add(outsider, parent: UUID())
        let scope = try grantTree(fixture, grantee: overseer)
        let handler = RecordingHandler([.adminRetire, .adminRename])
        fixture.core.register(handler)

        guard case let .denied(denial, sessionID) = try await fixture.core.perform(.init(
            operation: .adminRename, caller: .agentSession(overseer), targetSessionIDs: [member, outsider]
        )) else { return XCTFail("a non-member is refused") }
        XCTAssertEqual(denial, .membershipProofMissing)
        XCTAssertEqual(sessionID, outsider)
        XCTAssertNil(denial.publicCode, "non-membership is never disclosed with a specific code")
        XCTAssertThrowsError(try SessionAdminMCPToolService.deniedValue(denial, sessionID: sessionID))

        guard case let .pendingConfirmation(card, _) = try await fixture.core.perform(.init(
            operation: .adminRetire, caller: .agentSession(overseer), targetSessionIDs: [member], idempotencyKey: "retire-1"
        )) else { return XCTFail("retire always raises a card") }
        XCTAssertEqual(card.reason, .destructive)
        fixture.runtime.revoke(scopeID: scope.id)
        XCTAssertEqual(fixture.runtime.confirmations.confirmation(id: card.id, granteeSessionID: overseer)?.state, .invalidated)

        guard case .denied(.unknownScope, _) = try await fixture.core.perform(.init(
            operation: .adminRename, caller: .agentSession(overseer), targetSessionIDs: [member]
        )) else { return XCTFail("no live scope remains") }
        XCTAssertTrue(handler.batches.isEmpty)
    }

    func testAbsentAndUnauthorizedTargetsHaveIdenticalScopeDenials() async throws {
        let fixture = Fixture()
        let caller = UUID()
        let target = UUID()
        fixture.source.add(caller, parent: nil)
        _ = try grantTree(fixture, grantee: caller)
        fixture.endpoint = fixture.makeEndpoint(session: caller)
        let handler = RecordingHandler([.adminRename])
        fixture.core.register(handler)
        let args: [String: Value] = ["op": .string("rename"), "session_id": .string(target.uuidString)]
        var messages: [String] = []
        // The same target is first absent, then present but outside this caller's tree.
        for exists in [false, true] {
            if exists { fixture.source.add(target, parent: UUID()) }
            do {
                _ = try await fixture.call(args)
                XCTFail("target must be refused")
            } catch {
                messages.append(String(describing: error))
            }
        }
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first, messages.last)
        XCTAssertTrue(messages[0].contains("Session '\(target.uuidString)' is not available to this caller's scope."))
        XCTAssertFalse(messages[0].contains("active workspace"))
        XCTAssertTrue(handler.batches.isEmpty)

        // No-scope failure remains distinct and tells the caller how to request authority.
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        do {
            let refused = try await fixture.call(args)
            let message = String(describing: refused)
            XCTAssertEqual(refused["result"], .string("denied"), "a scope is required")
            XCTAssertEqual(refused["code"], .string("not_authorized"))
            XCTAssertFalse(message.contains("exact route"), "the caller is resolved; a route error would be false")
            XCTAssertTrue(message.contains("request_scope"))
            XCTAssertFalse(message.contains(target.uuidString))
        }
    }

    func testCleanupGuidanceDoesNotSilentlyAddObserve() async throws {
        let fixture = Fixture()
        let caller = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: caller)
        let reply = try await fixture.call([
            "op": .string("request_scope"), "kind": .string("workspace"),
            "capabilities": .array([.string("organize"), .string("restructure")])
        ])
        let guidance = try XCTUnwrap(reply["guidance"]?.stringValue)
        for text in ["observe", "inventory", "only that workspace", "history is not a scope inventory"] {
            XCTAssertTrue(guidance.contains(text), guidance)
        }
        XCTAssertEqual(reply["capabilities"], .array([.string("organize"), .string("restructure")]))
        let requestID = try XCTUnwrap(reply["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let grant = try fixture.runtime.approve(requestID: requestID).get()
        XCTAssertEqual(grant.grant.capabilities, [.organize, .restructure])
        let missingObserve = try SessionAdminMCPToolService.deniedValue(.capabilityMissing(.observe), sessionID: nil)
        XCTAssertTrue(try XCTUnwrap(missingObserve.objectValue?["detail"]?.stringValue).contains("Request a new scope including observe"))
        let noScope = SessionAdminMCPToolService.scopeSelectionRequiredValue([])
        XCTAssertTrue(try XCTUnwrap(noScope.objectValue?["guidance"]?.stringValue).contains("request_scope"))
    }

    func testCoreRetireCardsIdleMembersAndReportsRunningOnesWithoutControl() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        let idle = UUID()
        let running = UUID()
        fixture.source.add(overseer, parent: nil)
        fixture.source.add(idle, parent: overseer, state: .idle)
        fixture.source.add(running, parent: overseer, state: .running)
        let request = try fixture.runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: [.organize, .restructure], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try fixture.runtime.approve(requestID: request.id).get()
        let handler = RecordingHandler([.adminRetire])
        fixture.core.register(handler)
        func retire(_ confirmation: UUID? = nil, targets: [UUID]) -> AgentSessionAdministrationRequest {
            .init(
                operation: .adminRetire, caller: .agentSession(overseer), targetSessionIDs: targets,
                idempotencyKey: "retire-mixed", confirmationID: confirmation
            )
        }

        guard case let .pendingConfirmation(card, requiresControl) = try await fixture.core.perform(retire(targets: [idle, running])) else {
            return XCTFail("the idle member is carded")
        }
        XCTAssertEqual(card.items.map(\.sessionID), [idle], "running members are never carded")
        XCTAssertEqual(requiresControl, [running])
        let rendered = try XCTUnwrap(SessionAdminMCPToolService.confirmationValue(card, itemsRequiringControl: requiresControl).objectValue)
        XCTAssertEqual(rendered["requires_control"], .array([.string(running.uuidString)]))

        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
        guard case .completed = try await fixture.core.perform(retire(card.id, targets: [idle, running])) else {
            return XCTFail("the approved idle member is retired")
        }
        let batch = try XCTUnwrap(handler.batches.single)
        XCTAssertEqual(batch.admittedSessionIDs, [idle])
        XCTAssertEqual(batch.itemsRequiringControl, [running], "the handler reports it and must not stop it")
    }

    func testCoreRefusesAdministrativeAndUnresolvedCallers() async throws {
        let fixture = Fixture()
        fixture.core.register(RecordingHandler([.adminRename]))
        for caller in [DomainAgentSessionCallerIdentity.administrativePrincipal, .unresolvedAgentRun] {
            guard case .denied(.callerNotAgentSession, _) = try await fixture.core.perform(.init(
                operation: .adminRename, caller: caller, targetSessionIDs: [UUID()]
            )) else { return XCTFail("\(caller) must never act through a scope") }
        }
    }

    // MARK: - Review fixes

    func testWorkspaceScopeIsLimitedToTheRequestersOwnWorkspace() async throws {
        let fixture = Fixture()
        let ownWorkspace = UUID()
        fixture.endpoint = fixture.makeEndpoint(session: UUID(), workspace: ownWorkspace)
        let foreign = try await fixture.call([
            "op": .string("request_scope"), "kind": .string("workspace"), "workspace": .string(UUID().uuidString)
        ])
        XCTAssertEqual(foreign["result"], .string("invalid_request"))
        XCTAssertEqual(foreign["code"], .string("workspace_not_own"))
        XCTAssertTrue(fixture.runtime.requests.isEmpty, "a refused request raises no card")

        let own = try await fixture.call([
            "op": .string("request_scope"), "kind": .string("workspace"), "workspace": .string(ownWorkspace.uuidString)
        ])
        XCTAssertEqual(own["result"], .string("pending_user_approval"))
        let request = try XCTUnwrap(fixture.runtime.requests.values.first)
        XCTAssertEqual(request.kind, .workspace(workspaceID: ownWorkspace))
    }

    func testGrantRevokeReleaseAndExpiryRepublishTheGranteeCatalog() throws {
        var clock = Date(timeIntervalSince1970: 2_000_000)
        let box = NotificationBox()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, now: { clock }, notifyCatalogChanged: { box.ids.append($0) })
        let overseer = UUID()
        func grant(seconds: Int? = nil) throws -> DomainDelegationScopeRecord {
            let request = try runtime.requestScope(
                requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
                capabilities: [.observe], guardrails: .init(), expiresInSeconds: seconds, reason: nil, idempotencyKey: nil
            ).get()
            return try runtime.approve(requestID: request.id).get()
        }
        let first = try grant()
        XCTAssertEqual(box.ids, [overseer])
        runtime.revoke(scopeID: first.id)
        XCTAssertEqual(box.ids.count, 2, "revocation relists")
        let second = try grant()
        _ = runtime.release(scopeID: second.id, caller: .agentSession(overseer))
        XCTAssertEqual(box.ids.count, 4, "grant and release each relist")
        _ = try grant(seconds: 60)
        XCTAssertEqual(box.ids.count, 5)
        clock = clock.addingTimeInterval(61)
        let revisionBeforeCatalogRead = runtime.revision
        XCTAssertFalse(runtime.hasLiveScopeForCatalog(grantedTo: overseer))
        XCTAssertEqual(runtime.revision, revisionBeforeCatalogRead, "Catalog reads must not publish or persist expiration")
        XCTAssertEqual(box.ids.count, 5, "Memory-only discovery does not schedule catalog maintenance")
        XCTAssertFalse(runtime.hasLiveScope(grantedTo: overseer))
        XCTAssertEqual(box.ids.count, 6, "expiry relists")
    }

    func testTerminationSealsRevocationAndCleanReloadStillHonorsTombstones() async throws {
        let store = makeStore()
        let runtime = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await runtime.bootstrap(store: store)
        let overseer = UUID()
        let record = try grantScope(runtime, to: overseer)
        await runtime.flushPersistence()
        runtime.revoke(scopeID: record.id)
        // The final snapshot must include the revoke even when its ordinary write is still queued.
        runtime.freezeForTermination(allowRestoration: true)
        let sealed = await runtime.settleForTermination()
        XCTAssertTrue(sealed)
        await runtime.flushPersistence()
        XCTAssertTrue(try scopeDocument().scopes.isEmpty)
        XCTAssertEqual(try scopeDocument().revokedScopeIDs, [record.id])
        store.closeWithoutSealingForTesting()

        // Domain reactivation remains the only decision owner. A clean file with a stale row next
        // to its tombstone never brings the grant back.
        let stale = DelegationScopeDocument(scopes: [record.grant], revokedScopeIDs: [record.id], cleanShutdown: true)
        try JSONEncoder().encode(stale).write(to: scopeFile)
        let nextStore = makeStore()
        let relaunched = DelegationScopeRuntime(persistenceMode: .requiresStore, notifyCatalogChanged: { _ in })
        await relaunched.bootstrap(store: nextStore)
        XCTAssertFalse(relaunched.hasLiveScope(grantedTo: overseer))
        await relaunched.flushPersistence()
        XCTAssertTrue(try scopeDocument().scopes.isEmpty)
        nextStore.closeWithoutSealingForTesting()
    }

    func testAgentProposedGuardrailsAreClampedAndApprovalCannotWidenTheRequest() throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let overseer = UUID()
        func request(threshold: Int, seconds: Int? = 600) throws -> DelegationScopeRequest {
            try runtime.requestScope(
                requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
                capabilities: [.observe, .organize], guardrails: .init(bulkConfirmationThreshold: threshold),
                expiresInSeconds: seconds, reason: nil, idempotencyKey: nil
            ).get()
        }
        XCTAssertEqual(try request(threshold: 100).guardrails.bulkConfirmationThreshold, 25, "an agent cannot loosen the card threshold")
        XCTAssertEqual(try request(threshold: 5).guardrails.bulkConfirmationThreshold, 5, "an agent may tighten it")
        XCTAssertEqual(
            runtime.requestScope(
                requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
                capabilities: [.observe], guardrails: .init(), expiresInSeconds: DelegationScopeRuntime.maximumExpirySeconds + 1,
                reason: nil, idempotencyKey: nil
            ).map(\.id),
            .failure(.invalid(.expiryInPast)),
            "agent-proposed lifetimes are capped"
        )

        let pending = try request(threshold: 10)
        XCTAssertEqual(
            runtime.approve(requestID: pending.id, capabilities: [.observe, .control]).map(\.id),
            .failure(.approvalExceedsRequest)
        )
        XCTAssertEqual(runtime.requests[pending.id]?.state, .pending, "a refused approval leaves the card open")

        // The user may loosen the threshold, but the requested lifetime survives a guardrail override.
        var loosened = pending.guardrails
        loosened.bulkConfirmationThreshold = 100
        let before = Date()
        let granted = try runtime.approve(requestID: pending.id, capabilities: [.observe], guardrails: loosened).get()
        XCTAssertEqual(granted.grant.guardrails.bulkConfirmationThreshold, 100)
        XCTAssertEqual(granted.grant.capabilities, [.observe])
        let expiresAt = try XCTUnwrap(granted.grant.guardrails.expiresAt)
        XCTAssertLessThanOrEqual(expiresAt.timeIntervalSince(before), 601)
    }

    func testGrantCardIsCancelledWhenTheTabSessionChanges() throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let overseer = UUID()
        let tab = UUID()
        let request = try runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: tab, kind: .tree(rootSessionID: overseer),
            capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil, requesterTitle: "Overseer"
        ).get()
        XCTAssertEqual(request.requesterTitle, "Overseer")
        runtime.cancelStaleRequests(tabID: tab, currentSessionID: overseer)
        XCTAssertEqual(runtime.requests[request.id]?.state, .pending)
        runtime.cancelStaleRequests(tabID: tab, currentSessionID: UUID())
        XCTAssertEqual(runtime.requests[request.id]?.state.label, "cancelled")
        XCTAssertEqual(runtime.approve(requestID: request.id).map(\.id), .failure(.unknownScope))
    }

    func testScopeIsKeyedBySessionAcrossIncarnations() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        _ = try grantTree(fixture, grantee: overseer)
        // The same session open in two windows/tabs: both incarnations hold the scope.
        for _ in 0 ..< 2 {
            fixture.endpoint = fixture.makeEndpoint(session: overseer)
            let status = try await fixture.call(["op": .string("scope_status")])
            XCTAssertEqual(status["has_live_scope"], .bool(true))
        }
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        let other = try await fixture.call(["op": .string("scope_status")])
        XCTAssertEqual(other["has_live_scope"], .bool(false))
    }

    func testScopeLevelOperationsRejectTargetSelectors() async throws {
        let fixture = Fixture()
        let overseer = UUID()
        _ = try grantTree(fixture, grantee: overseer)
        fixture.endpoint = fixture.makeEndpoint(session: overseer)
        for key in ["targets", "session_id"] {
            let value: Value = key == "targets" ? .array([.string(UUID().uuidString)]) : .string(UUID().uuidString)
            do {
                _ = try await fixture.call(["op": .string("inventory"), key: value])
                XCTFail("\(key) must be rejected on a scope-level op")
            } catch {
                XCTAssertTrue(String(describing: error).contains("names no target"), "\(error)")
            }
        }
    }

    func testOpenWorkspaceApprovalsAreOneTimeAndIdentifyTheFolder() {
        let folder = WorkspaceApprovalRequest(clientID: "test", operation: .openWorkspace, folderPath: "/Users/test/project")
        let saved = WorkspaceApprovalRequest(clientID: "test", operation: .openWorkspace, workspaceID: UUID())
        XCTAssertFalse(folder.operation.allowsStandingApproval)
        XCTAssertFalse(saved.operation.allowsStandingApproval)
        XCTAssertTrue(folder.summary.contains("/Users/test/project"))
        XCTAssertTrue(folder.detailedDescription.hasPrefix("Create a new saved workspace"))
    }

    func testOneTimeWorkspaceApprovalRejectsInjectedStandingDecision() async {
        for allowsStanding in [false, true] {
            let broker = DomainMutationApprovalBroker()
            await broker.registerPresenter(DomainMutationApprovalPresenter(
                present: { request in
                    await broker.resolve(requestID: request.id, approved: true, alwaysAllow: true)
                    return true
                },
                dismiss: { _ in }
            ))
            let result = await broker.request(DomainMutationApprovalRequest(
                principalSummary: "test", toolName: "session_admin", action: "open_workspace", risk: .low,
                summary: "test", windowID: 1, deadline: Date().addingTimeInterval(30),
                allowsStandingApproval: allowsStanding
            ))
            XCTAssertEqual(result, allowsStanding ? .approved(alwaysAllow: true) : .denied)
            await broker.shutdown()
        }
    }

    func testScopeStatusOmitsWorkspaceOpenWithoutHandler() async throws {
        let fixture = Fixture()
        let endpoint = fixture.makeEndpoint(session: UUID())
        var service = fixture.service
        service.resolveCanonicalObserverEndpoint = { _ in endpoint }
        let value = try await service.execute(args: ["op": .string("scope_status")])
        let operations = try XCTUnwrap(value.objectValue?["operation_catalog"]?.arrayValue)
            .compactMap { $0.objectValue?["op"]?.stringValue }
        XCTAssertTrue(operations.contains("link"))
        XCTAssertFalse(operations.contains("open_workspace"))
    }

    func testIndependentWorkspaceOpenRequiresCanonicalCallerAndNeverFallsBackToWindow() async throws {
        let fixture = Fixture()
        let endpoint = fixture.makeEndpoint(session: UUID())
        fixture.endpoint = fixture.makeEndpoint(session: UUID())
        var service = fixture.service
        service.resolveCanonicalObserverEndpoint = { _ in endpoint }
        let id = UUID()
        let args: [String: Value] = ["op": .string("open_workspace"), "workspace_id": .string(id.uuidString)]
        var calls = 0
        service.openWorkspace = { selector, caller, window, _ in
            calls += 1
            XCTAssertEqual(selector, .id(id))
            XCTAssertEqual(caller, endpoint)
            XCTAssertNil(window)
            return .object(["status": .string("opened")])
        }
        let status = try await service.execute(args: ["op": .string("scope_status")])
        let operations = try XCTUnwrap(status.objectValue?["operation_catalog"]?.arrayValue)
        XCTAssertTrue(operations.contains { $0.objectValue?["op"] == .string("open_workspace") })
        _ = try await service.execute(args: args)
        service.resolveCanonicalObserverEndpoint = { _ in nil }
        do {
            _ = try await service.execute(args: args)
            XCTFail("A missing canonical writer must fail closed")
        } catch is MCPError {}
        XCTAssertEqual(calls, 1)
    }

    func testOpenWorkspaceRequiresExactlyOneSelectorAndRejectsSiblingOperationArguments() async throws {
        let fixture = Fixture()
        let endpoint = fixture.makeEndpoint(session: UUID())
        fixture.endpoint = endpoint
        var service = fixture.service
        let workspace = UUID()
        var opened: [SessionAdminMCPToolService.WorkspaceSelector] = []
        service.openWorkspace = { id, caller, window, _ in
            XCTAssertEqual(caller, endpoint)
            XCTAssertTrue(window === fixture.window)
            opened.append(id)
            return .object(["status": .string("opened")])
        }
        for args: [String: Value] in [
            ["op": .string("open_workspace")],
            ["op": .string("open_workspace"), "workspace_id": .string(workspace.uuidString), "folder_path": .string("/Users")],
            ["op": .string("open_workspace"), "workspace": .string(workspace.uuidString), "workspace_id": .string(workspace.uuidString)],
            ["op": .string("open_workspace"), "workspace_id": .string("invalid")],
            ["op": .string("open_workspace"), "folder_path": .string("relative")],
            ["op": .string("open_workspace"), "folder_path": .string("")],
            ["op": .string("open_workspace"), "workspace": .string("/tmp/some-folder")],
            ["op": .string("open_workspace"), "workspace": .string(workspace.uuidString), "scope_id": .string(UUID().uuidString)]
        ] {
            do {
                _ = try await service.execute(args: args)
                XCTFail("Expected exact argument refusal")
            } catch {
                XCTAssertTrue(String(describing: error).contains("folder_path"), "\(error)")
            }
        }
        XCTAssertTrue(opened.isEmpty)
        _ = try await service.execute(args: ["op": .string("open_workspace"), "workspace": .string(workspace.uuidString.lowercased())])
        _ = try await service.execute(args: ["op": .string("open_workspace"), "workspace_id": .string(workspace.uuidString)])
        _ = try await service.execute(args: ["op": .string("open_workspace"), "folder_path": .string("~/Projects")])
        XCTAssertEqual(opened, [.id(workspace), .id(workspace), .folder("~/Projects")])
        let statusValue = try await service.execute(args: ["op": .string("scope_status")])
        let status = try XCTUnwrap(statusValue.objectValue)
        let row = status["operation_catalog"]?.arrayValue?.compactMap(\.objectValue).first { $0["op"] == .string("open_workspace") }
        XCTAssertEqual(row?["authority"], .string("full_access_or_one_time_workspace_approval"))
        XCTAssertNil(row?["scope_capabilities"])
    }

    // MARK: - App adapter schema

    /// The app catalog reprojects every canonical schema through `Tool(canonicalizing:)`, whose
    /// JSONSchema decoder accepts only a single-string `type`. A union such as `["string","null"]`
    /// fails the whole `session_admin` registration, so decode it through that production path.
    func testSessionAdminSchemaDecodesThroughAppAdapterCanonicalization() throws {
        let definition = MCPDomainSessionAdminToolDefinition.definition
        let adapted = try RepoPromptApp.Tool(domainBinding: MCPDomainToolBinding(definition: definition) { _ in .null })
        let canonical = try RepoPromptApp.Tool(canonicalizing: adapted)
        XCTAssertEqual(canonical.name, MCPWindowToolName.sessionAdmin)

        let schema = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(canonical.inputSchema))
        let properties = try XCTUnwrap(schema.objectValue?["properties"]?.objectValue)
        let expected = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        XCTAssertEqual(Set(properties.keys), Set(expected.keys), "decoding must keep every property")
        XCTAssertEqual(properties["group"]?.objectValue?["type"], .string("string"))

        for candidate in MCPDomainCanonicalToolDefinitions.definitions {
            XCTAssertNoThrow(
                try RepoPromptApp.Tool(domainBinding: MCPDomainToolBinding(definition: candidate) { _ in .null }),
                candidate.name
            )
        }
    }

    // MARK: - Helpers

    private func assertUnavailable(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected the uniform unavailable denial", file: file, line: line)
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("session_admin is not available"),
                "\(error)", file: file, line: line
            )
        }
    }
}

extension Array {
    var single: Element? {
        count == 1 ? first : nil
    }
}
