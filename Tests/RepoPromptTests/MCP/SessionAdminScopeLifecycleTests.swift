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
private final class DelegationScopeFileWriteGate: @unchecked Sendable {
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

private extension Array {
    var single: Element? {
        count == 1 ? first : nil
    }
}

// MARK: - Lane C: structure, lifecycle, worktree on behalf

/// Structural `session_admin` ops through the shared administration core with fake app hosts:
/// link ceiling and never-upgrade, re-parent/adopt placement (S9), attenuation, spawn admission and
/// guardrails, lifecycle (model/effort/fork), worktree on behalf (ownership, guardrail, deferred bind,
/// release card), lease re-checks after suspension, and placement persistence.
@MainActor
final class SessionAdminStructureTests: XCTestCase {
    func testBatchResultsReflectEffectsAndFailuresAcrossReceiptFamilies() throws {
        let id = UUID(), other = UUID()
        for op in ["link", "worktree_bind", "worktree_release", "set_model", "reparent"] {
            let failed = SessionAdminItemResult(sessionID: id, result: "not_applied", code: "bind_failed")
            let changed = SessionAdminItemResult(sessionID: other, result: "applied")
            let unchanged = SessionAdminItemResult(sessionID: id, result: "unchanged")
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [failed]).objectValue?["result"], .string("not_applied"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [changed, failed]).objectValue?["result"], .string("partial"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [unchanged]).objectValue?["result"], .string("not_applied"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [changed]).objectValue?["result"], .string("applied"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [failed], preview: true).objectValue?["result"], .string("preview"))
            let failure = try XCTUnwrap(failed.value.objectValue)
            for key in ["code", "subreason", "detail", "affected", "next_call", "retryable"] {
                XCTAssertNotNil(failure[key], key)
            }
        }
        let satisfiedExtra: [String: Value] = [AgentSessionAdminRendering.stateSatisfiedKey: .bool(true)]
        let unchanged = SessionAdminItemResult(sessionID: id, result: "unchanged")
        let satisfied = try XCTUnwrap(SessionAdminReply.batch(
            op: "set_model", items: [unchanged], extra: satisfiedExtra
        ).objectValue)
        XCTAssertEqual(satisfied["result"], .string("applied"))
        XCTAssertEqual(satisfied["state_satisfied"], .bool(true))
        XCTAssertEqual(satisfied["changed_count"], .int(0))
        XCTAssertNil(satisfied["code"])
        XCTAssertNil(satisfied["next_call"])
        XCTAssertFalse(AgentSessionAdministrationFrontDoor.changedSomething(.object(satisfied)))
        let incompleteBatches: [[SessionAdminItemResult]] = [
            [],
            [unchanged, .init(sessionID: other, result: "not_applied", code: "scope_revoked")],
            [unchanged, .init(sessionID: other, result: "not_applied", code: "bind_failed")],
            [unchanged, .init(sessionID: other, result: "unknown_outcome")]
        ]
        for batch in incompleteBatches {
            let reply = try XCTUnwrap(SessionAdminReply.batch(op: "set_model", items: batch, extra: satisfiedExtra).objectValue)
            XCTAssertEqual(reply["result"], .string("not_applied"))
            XCTAssertNil(reply["state_satisfied"])
        }
        let requiringControl = try XCTUnwrap(SessionAdminReply.batch(
            op: "set_model", items: [unchanged], requiresControl: [other], extra: satisfiedExtra
        ).objectValue)
        XCTAssertEqual(requiringControl["result"], .string("not_applied"))
        XCTAssertNil(requiringControl["state_satisfied"])
        var refreshed = satisfied
        refreshed["requires_control"] = .array([.string(other.uuidString)])
        refreshed = AgentSessionAdminRendering.refreshingOrganizingResult(refreshed)
        XCTAssertEqual(refreshed["result"], .string("not_applied"))
        XCTAssertNil(refreshed["state_satisfied"])
        for status in [AgentSessionAdminItemResult.Status.unchanged, .failed, .skipped] {
            XCTAssertEqual(AgentSessionAdminRendering.mutationValue(
                operation: .adminSetGroup, items: [.init(sessionID: id, status: status)], itemsRequiringControl: []
            ).objectValue?["result"], .string("not_applied"))
        }
        XCTAssertEqual(AgentSessionAdminRendering.mutationValue(
            operation: .adminArchive, items: [.init(sessionID: id, status: .failed)], itemsRequiringControl: [],
            extra: [AgentSessionAdminRendering.committedChangesKey: .bool(true)]
        ).objectValue?["result"], .string("partial"))
    }

    func testWorktreeFrontDoorUsesFullAccessSettingAndReplaysPartialCreation() async throws {
        // Override in memory; tests must never write the user's real setting.
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        for enabled in [false, true] {
            OverseerGlobalAutoApprove.isEnabled = { enabled }
            let fixture = Fixture()
            let caller = UUID(), target = UUID(), tab = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            if !enabled { try fixture.grant(caller) }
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
            fixture.worktrees.bound[target] = [WorktreeHost.summary("existing")]
            let release = AgentSessionAdministrationRequest(
                operation: .adminWorktreeRelease, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "release"
            )
            let outcome = try await door.perform(release)
            if enabled {
                guard case .completed = outcome else { return XCTFail("Full access must not raise a card") }
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            } else {
                guard case let .pendingConfirmation(card, _) = outcome else { return XCTFail("OFF must retain the release card") }
                XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
                await door.approveAndApply(confirmationID: card.id, presentedTabID: tab, presentedSessionID: caller)
            }
            XCTAssertEqual(fixture.worktrees.unbindCalls, [target])
            fixture.provenance.censusConflicts = [UUID(): []]
            let bind = AgentSessionAdministrationRequest(
                operation: .adminWorktreeBind, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], arguments: ["worktree": .string("no-limit")]
            )
            guard case let .completed(binding) = try await door.perform(bind) else { return XCTFail("No limit requires no capacity census") }
            XCTAssertEqual(binding.objectValue?["result"], .string("applied"))
            if enabled {
                guard case let .completed(inventory) = try await door.perform(.init(
                    operation: .adminWorktreeInventory, caller: .agentSession(caller), callerTabID: tab
                )) else { return XCTFail("Full access inventory requires no capacity census") }
                XCTAssertNotNil(inventory.objectValue?["worktrees"])
            }
            fixture.provenance.censusConflicts = [:]
            fixture.worktrees.idle[target] = false
            let create = AgentSessionAdministrationRequest(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "create-partial"
            )
            guard case let .completed(value) = try await door.perform(create) else { return XCTFail("Create completes") }
            let result = try XCTUnwrap(value.objectValue)
            XCTAssertEqual(result["result"], .string("partial"))
            XCTAssertEqual(result["changed_count"], .int(1))
            XCTAssertEqual(result["bound"], .bool(false))
            XCTAssertNotNil(result["worktree"])
            for key in ["code", "subreason", "detail", "affected", "next_call", "retryable"] {
                XCTAssertNotNil(result[key], key)
            }
            guard case let .completed(replay) = try await door.perform(create) else { return XCTFail("Replay completes") }
            XCTAssertEqual(replay.objectValue?["idempotent_replay"], .bool(true))
            XCTAssertEqual(fixture.worktrees.created.count, 1)
            fixture.worktrees.idle[target] = true
            guard case let .completed(bound) = try await door.perform(.init(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "create-bound"
            )) else { return XCTFail("Create binds by default") }
            XCTAssertEqual(bound.objectValue?["bound"], .bool(true))
            XCTAssertEqual(fixture.worktrees.bound[target]?.first?.worktreeID, "wt-2")
            guard case let .completed(unbound) = try await door.perform(.init(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "create-unbound", arguments: ["bind": .bool(false)]
            )) else { return XCTFail("Explicit unbound remains supported") }
            XCTAssertEqual(unbound.objectValue?["bound"], .bool(false))
            XCTAssertNotNil(unbound.objectValue?["next_call"])
            if enabled {
                let scope = try XCTUnwrap(fixture.runtime.allLiveScopes().first { $0.grant.unrestricted })
                let status = try XCTUnwrap(SessionAdminMCPToolService.scopeValue(scope, now: Date()).objectValue)
                XCTAssertEqual(status["unrestricted"], .bool(true))
                XCTAssertNil(status["guardrails"]?.objectValue?["bulk_confirmation_threshold"])
            }
            // Restricted mode: a caller cannot hide the restricted scopes its target's bindings count toward.
            // Full access overrides those delegated quotas (`OverseerAuthorizationEngine`). Create restrictions
            // with the setting OFF, then exercise the actual ON/OFF front door.
            OverseerGlobalAutoApprove.isEnabled = { false }
            let ancestor = UUID()
            fixture.provenance.add(ancestor, parent: nil)
            fixture.provenance.add(caller, parent: ancestor)
            let limited = try fixture.grant(ancestor, guardrails: .init(maxWorktrees: 1))
            let proof = try XCTUnwrap(fixture.projector.membershipProof(for: caller, in: limited.grant))
            _ = try fixture.runtime.attenuate(
                parentScopeID: limited.id, presentedGeneration: limited.generation, caller: .agentSession(ancestor),
                newGranteeSessionID: caller, newGranteeMemberships: [proof], capabilities: [.observe, .worktree],
                guardrails: .init(maxWorktrees: 1)
            ).get()
            OverseerGlobalAutoApprove.isEnabled = { enabled }
            let originalID: UUID? = if enabled { nil }
            else { try XCTUnwrap(fixture.runtime.liveScopes(grantedTo: caller).first { $0.grant.parentScopeID == nil }).id }
            @MainActor func limitedBind(_ worktree: String) async throws -> [String: Value] {
                guard case let .completed(value) = try await door.perform(.init(
                    operation: .adminWorktreeBind, caller: .agentSession(caller), callerTabID: tab,
                    scopeID: originalID, targetSessionIDs: [target], arguments: ["worktree": .string(worktree)]
                )) else { XCTFail("A restricted-overlap outcome must be structured")
                    return [:]
                }
                return try XCTUnwrap(value.objectValue)
            }
            let limitedReply = try await limitedBind("over-limit")
            if enabled {
                XCTAssertEqual(limitedReply["result"], .string("applied"), "a legacy maxWorktrees never refuses full access")
            } else {
                XCTAssertEqual(limitedReply["result"], .string("not_applied"))
                XCTAssertEqual(items(limitedReply)[target.uuidString]?["code"], .string("scope_guardrail_exceeded"))
            }
            fixture.provenance.censusConflicts = [UUID(): []]
            let unproven = try await limitedBind("over-limit-unproven")
            if enabled {
                XCTAssertEqual(unproven["result"], .string("applied"), "full access needs no delegated capacity census")
                // The caller's own explicitly named restricted scope does not narrow full access either:
                // the core admits it, and the handler's delegated maxWorktrees no longer applies.
                let named = try XCTUnwrap(fixture.runtime.liveScopes(grantedTo: caller).first { !$0.grant.unrestricted })
                guard case let .completed(namedBind) = try await door.perform(.init(
                    operation: .adminWorktreeBind, caller: .agentSession(caller), callerTabID: tab,
                    scopeID: named.id, targetSessionIDs: [target], arguments: ["worktree": .string("over-limit-named")]
                )) else { return XCTFail("A named restricted scope bind must complete under full access") }
                XCTAssertEqual(namedBind.objectValue?["result"], .string("applied"))
            } else {
                XCTAssertEqual(unproven["result"], .string("not_applied"))
                let item = try XCTUnwrap(items(unproven)[target.uuidString])
                XCTAssertEqual(item["subreason"], .string("usage_evidence_unavailable"))
                XCTAssertEqual(item["retryable"], .bool(false))
                XCTAssertNotNil(item["next_call"])
            }
        }
    }

    fileprivate struct Pair: Hashable {
        let observer: UUID
        let target: UUID
    }

    @MainActor
    final class Provenance: DelegationProvenanceSource {
        var sessions: [UUID: DelegationSessionProvenance] = [:]
        var censusConflicts: [UUID: Set<UUID>] = [:]
        /// Identity resolution overrides (for example `.replicated` agreeing carriers); every read path
        /// (point state, point snapshot, census) reports the same state.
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
            .init(
                records: sessions,
                states: Dictionary(uniqueKeysWithValues: sessions.keys.map { ($0, resolutionState(for: $0)) }),
                placementConflicts: censusConflicts
            )
        }

        func add(
            _ id: UUID,
            parent: UUID?,
            org: UUID? = nil,
            workspace: UUID? = nil,
            scope: UUID? = nil,
            laneCreator: UUID? = nil,
            live: Bool = true,
            state: DomainDelegationScopeTargetState = .idle,
            worktrees: Set<String> = []
        ) {
            sessions[id] = DelegationSessionProvenance(
                sessionID: id, workspaceID: workspace, parentSessionID: parent, createdByOverseerSessionID: laneCreator,
                organizationalParentID: org, delegationScopeID: scope, isLive: live, worktreeCount: worktrees.count,
                boundWorktreeIDs: worktrees, runState: state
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
    final class StructureHost: SessionAdminStructureHost {
        let provenance: Provenance
        var placements: [(session: UUID, parent: UUID, scope: UUID?)] = []
        var placementAttempts: [UUID] = []
        var placementFailures: Set<UUID> = []
        var placementPersistenceFailures: Set<UUID> = []
        var onPlacementAttempt: (@MainActor () -> Void)?
        fileprivate var links: [Pair: Set<DomainAgentSessionLinkCapability>] = [:]
        fileprivate var added: [Pair] = []
        fileprivate var stopped: [Pair] = []
        var onActiveLink: (@MainActor () -> Void)?
        /// Runs where the shared Add suspends (insert, reservation, activation), before its commit fence.
        var onAddLink: (@MainActor () -> Void)?
        var modelCalls: [(UUID, String)] = []
        var effortCalls: [(UUID, String)] = []
        var lastAuthorization: (@MainActor () -> Bool)?
        var forkCalls: [UUID] = []
        var onForkPreparation: (@MainActor () -> Void)?
        var forkPersistenceFails = false
        var nextFork = UUID()
        /// Runs inside each placement's durable write, after the in-memory write (a slow disk rewrite).
        var onPersist: (@MainActor () async -> Void)?

        init(provenance: Provenance) {
            self.provenance = provenance
        }

        func commitOrganizationalPlacement(
            sessionID: UUID,
            parentID: UUID,
            delegationScopeID: UUID?
        ) throws -> DelegationPlacementCommit? {
            placementAttempts.append(sessionID)
            onPlacementAttempt?()
            if placementFailures.contains(sessionID) {
                throw NSError(domain: "PlacementFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Placement rejected before commit"])
            }
            placements.append((sessionID, parentID, delegationScopeID))
            let old = provenance.sessions[sessionID]
            provenance.sessions[sessionID] = DelegationSessionProvenance(
                sessionID: sessionID, workspaceID: old?.workspaceID, parentSessionID: old?.parentSessionID,
                createdByOverseerSessionID: nil, organizationalParentID: parentID,
                delegationScopeID: delegationScopeID ?? old?.delegationScopeID, isLive: old?.isLive ?? true,
                boundWorktreeIDs: old?.boundWorktreeIDs ?? [], runState: old?.runState ?? .idle
            )
            let onPersist = onPersist
            let persistenceFails = placementPersistenceFailures.contains(sessionID)
            return DelegationPlacementCommit(pendingWrite: Task { @MainActor in
                await onPersist?()
                if persistenceFails {
                    throw NSError(domain: "PlacementFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Placement persistence failed"])
                }
            })
        }

        func activeLinkCapabilities(observer: UUID, target: UUID) async -> Set<DomainAgentSessionLinkCapability>? {
            onActiveLink?()
            return links[Pair(observer: observer, target: target)]
        }

        var mintedLinkCapabilities: Set<DomainAgentSessionLinkCapability> {
            DomainAgentSessionLinkCapability.managed
        }

        func addLink(
            observer: UUID,
            target: UUID,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLinkOutcome {
            onAddLink?()
            // The bridge re-proves the carried authority at its commit points and fails closed.
            guard isStillAuthorized() else { return .revoked }
            added.append(Pair(observer: observer, target: target))
            links[Pair(observer: observer, target: target)] = DomainAgentSessionLinkCapability.managed
            return .linked
        }

        func stopLink(
            observer: UUID,
            target: UUID,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLinkOutcome {
            let pair = Pair(observer: observer, target: target)
            guard links[pair] != nil else { return .notLinked }
            onActiveLink?()
            guard isStillAuthorized() else { return .failed("authority ended") }
            links.removeValue(forKey: pair)
            stopped.append(pair)
            return .stopped
        }

        func setModel(
            sessionID: UUID,
            modelID: String,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLifecycleOutcome {
            modelCalls.append((sessionID, modelID))
            lastAuthorization = isStillAuthorized
            return isStillAuthorized() ? .applied(changed: true, fields: ["model_id": modelID]) : .blocked("revoked")
        }

        func setEffort(
            sessionID: UUID,
            effort: String,
            isStillAuthorized _: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLifecycleOutcome {
            effortCalls.append((sessionID, effort))
            return effort == "bogus" ? .invalid("unsupported") : .applied(changed: true, fields: ["effort": effort])
        }

        func fork(
            sessionID: UUID,
            upToItemID _: UUID?,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async throws -> UUID {
            onForkPreparation?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            forkCalls.append(sessionID)
            provenance.add(nextFork, parent: nil)
            if forkPersistenceFails {
                throw SessionAdminPartialForkError(sessionID: nextFork, code: "persist_failed", detail: "Injected first-save failure")
            }
            return nextFork
        }
    }

    @MainActor
    final class Names {
        var map: [UUID: String] = [:]
    }

    @MainActor
    final class WorktreeHost: SessionAdminWorktreeHost {
        var idle: [UUID: Bool] = [:]
        var bound: [UUID: [AgentSessionWorktreeBindingSummary]] = [:]
        var created: [UUID] = []
        var bindCalls: [(UUID, String)] = []
        var unbindCalls: [UUID] = []
        /// Runs inside a bind/unbind just before the write-time authority check (a revocation or a
        /// membership change landing mid-transition).
        var beforeWrite: (@MainActor () -> Void)?
        var beforePreviewReturn: (@MainActor () async -> Void)?
        var beforeCreateCommit: (@MainActor () async -> Void)?
        var afterBindAdmission: (@MainActor (UUID, String) async throws -> Void)?
        var failPersistenceAfterBind = false
        /// Thrown after a bind is published (and its commit callback ran), like a failed required save.
        var bindErrorAfterCommit: (any Error)?
        /// Models the production transition: the unbind is published (and its callback runs), then
        /// this hook runs during the required save and the error, if any, is thrown.
        var afterUnbindPublication: (@MainActor () async -> Void)?
        var unbindErrorAfterPublication: (any Error)?
        var provenance: Provenance?
        var boundElsewhere: [String: Set<UUID>] = [:]
        var retainedBindingsBySession: [UUID: Set<String>] = [:]
        private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

        func becomeIdle(_ sessionID: UUID) {
            idle[sessionID] = true
            for waiter in waiters.removeValue(forKey: sessionID) ?? [] {
                waiter.resume()
            }
        }

        func createWorktree(
            forSession sessionID: UUID,
            repoRoot _: String?,
            branch: String?,
            baseRef _: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async throws -> SessionAdminWorktreeInfo {
            await beforeCreateCommit?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            created.append(sessionID)
            return SessionAdminWorktreeInfo(
                worktreeID: "wt-\(created.count)", repositoryID: "repo", repoRootPath: "/repo",
                path: "/managed/wt-\(created.count)", branch: branch, isPrunable: false
            )
        }

        func bindWorktree(
            sessionID: UUID,
            worktree: String,
            repoRoot _: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool,
            admitBindings: @escaping @MainActor (Set<String>) throws -> Void,
            bindingsCommitted: @escaping @MainActor (Set<String>) -> Void
        ) async throws -> SessionAdminWorktreeInfo {
            guard idle[sessionID] ?? true else { throw SessionAdminHostError.notIdle }
            beforeWrite?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            let worktreeID = worktree.hasPrefix("@id:") ? String(worktree.dropFirst(4)) : worktree
            try admitBindings([worktreeID])
            try await afterBindAdmission?(sessionID, worktreeID)
            bindCalls.append((sessionID, worktree))
            bound[sessionID] = [Self.summary(worktreeID)]
            updateProvenance(sessionID, worktrees: [worktreeID])
            bindingsCommitted([worktreeID])
            if failPersistenceAfterBind { throw SessionAdminHostError.invalid("test_persistence_failure") }
            if let bindErrorAfterCommit { throw bindErrorAfterCommit }
            return SessionAdminWorktreeInfo(
                worktreeID: worktreeID, repositoryID: "repo", repoRootPath: "/repo", path: "/managed/\(worktreeID)",
                branch: nil, isPrunable: false
            )
        }

        func unbindWorktrees(
            sessionID: UUID,
            worktreeID: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool,
            bindingsRemoved: @escaping @MainActor (Set<String>) -> Void
        ) async throws -> [String] {
            guard idle[sessionID] ?? true else { throw SessionAdminHostError.notIdle }
            beforeWrite?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            let removed = (bound[sessionID] ?? []).filter { worktreeID == nil || $0.worktreeID == worktreeID }
            guard !removed.isEmpty else { return [] }
            unbindCalls.append(sessionID)
            bound[sessionID] = (bound[sessionID] ?? []).filter { !removed.contains($0) }
            updateProvenance(sessionID, worktrees: Set((bound[sessionID] ?? []).map(\.worktreeID)))
            bindingsRemoved(Set(removed.map(\.worktreeID)))
            await afterUnbindPublication?()
            if let unbindErrorAfterPublication { throw unbindErrorAfterPublication }
            return removed.map(\.worktreeID)
        }

        private func updateProvenance(_ sessionID: UUID, worktrees: Set<String>) {
            guard let old = provenance?.sessions[sessionID] else { return }
            provenance?.add(
                sessionID, parent: old.parentSessionID, org: old.organizationalParentID,
                workspace: old.workspaceID, scope: old.delegationScopeID,
                laneCreator: old.createdByOverseerSessionID, live: old.isLive, state: old.runState, worktrees: worktrees
            )
        }

        func boundWorktrees(sessionID: UUID) -> [AgentSessionWorktreeBindingSummary] {
            bound[sessionID] ?? []
        }

        func isIdleForWorktreeTransition(sessionID: UUID) -> Bool {
            idle[sessionID] ?? true
        }

        func waitForIdleBoundary(sessionID: UUID) async {
            guard !(idle[sessionID] ?? true) else { return }
            await withCheckedContinuation { waiters[sessionID, default: []].append($0) }
        }

        func allBoundWorktrees() -> [String: Set<UUID>] {
            var result = boundElsewhere
            for (sessionID, ids) in retainedBindingsBySession {
                for id in ids {
                    result[id, default: []].insert(sessionID)
                }
            }
            for (sessionID, summaries) in bound {
                for summary in summaries {
                    result[summary.worktreeID, default: []].insert(sessionID)
                }
            }
            return result
        }

        func retainedWorktreeIDsAfterReplacingBinding(sessionID: UUID) -> Set<String> {
            retainedBindingsBySession[sessionID] ?? []
        }

        func isWorktreePrunable(path _: String, repoRoot _: String?) async -> Bool {
            false
        }

        func previewMerge(sessionID _: UUID, repoRoot _: String?, mergeTarget _: String?, isStillAuthorized: @escaping @MainActor () -> Bool) async throws -> Value {
            await beforePreviewReturn?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            return .object(["operation_id": .string("op-1")])
        }

        func applyMerge(sessionID _: UUID, operationID: String, isStillAuthorized: @escaping @MainActor () -> Bool) async throws -> Value {
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            return .object(["status": .string("completed"), "operation_id": .string(operationID)])
        }

        static func summary(_ worktreeID: String) -> AgentSessionWorktreeBindingSummary {
            AgentSessionWorktreeBindingSummary(
                id: UUID().uuidString, repositoryID: "repo", repoKey: "repo", logicalRootPath: "/repo",
                worktreeID: worktreeID, worktreeRootPath: "/managed/\(worktreeID)", boundAt: Date()
            )
        }
    }

    @MainActor
    final class Fixture {
        let provenance = Provenance()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let structure: StructureHost
        let worktrees = WorktreeHost()
        let ownership = WorktreeOwnershipStore()
        let core: AgentSessionAdministrationCore
        let worktreeHandler: SessionAdminWorktreeHandler
        let projector: SpawnProvenanceDelegationMembershipProjector
        let names = Names()

        init(useProductionProjector: Bool = false) {
            structure = StructureHost(provenance: provenance)
            worktrees.provenance = provenance
            var projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            let ownership = ownership
            if useProductionProjector {
                projector = .production(worktreeOwnership: ownership, source: provenance)
            } else {
                projector.ownedUnreleasedWorktreeIDs = { ownership.ownedUnreleasedWorktreeIDs(createdBy: $0) }
            }
            self.projector = projector
            core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
            var context = SessionAdminHandlerContext(scopes: runtime, projector: projector)
            let names = names
            context.displayName = { names.map[$0] }
            worktreeHandler = SessionAdminWorktreeHandler(context: context, host: worktrees, ownership: ownership)
            core.register(SessionAdminRestructureHandler(context: context, host: structure))
            core.register(SessionAdminLifecycleHandler(context: context, host: structure))
            core.register(worktreeHandler)
        }

        @discardableResult
        func grant(
            _ grantee: UUID,
            _ capabilities: Set<DomainDelegationScopeCapability> = DomainDelegationScopeCapability.manageTreePreset,
            kind: DomainDelegationScopeKind? = nil,
            guardrails: DomainDelegationScopeGuardrails = .init()
        ) throws -> DomainDelegationScopeRecord {
            let request = try runtime.requestScope(
                requesterSessionID: grantee, requesterTabID: nil, kind: kind ?? .tree(rootSessionID: grantee),
                capabilities: capabilities, guardrails: guardrails, reason: nil, idempotencyKey: nil
            ).get()
            return try runtime.approve(requestID: request.id).get()
        }

        func perform(
            _ operation: DomainAgentSessionTargetOperation,
            caller: UUID,
            targets: [UUID] = [],
            args: [String: Value] = [:],
            key: String? = nil,
            confirmation: UUID? = nil
        ) async throws -> AgentSessionAdministrationOutcome {
            try await core.perform(.init(
                operation: operation, caller: .agentSession(caller), callerTabID: UUID(),
                targetSessionIDs: targets, idempotencyKey: key, confirmationID: confirmation, arguments: args
            ))
        }

        func admit(_ creator: UUID?, target: DelegationSpawnTarget = .newSession) -> DelegationSpawnAdmission.Outcome {
            DelegationSpawnAdmission.admit(
                creatorSessionID: creator, target: target, scopes: runtime, administration: core, projector: projector
            )
        }

        func value(
            _ operation: DomainAgentSessionTargetOperation,
            caller: UUID,
            targets: [UUID] = [],
            args: [String: Value] = [:],
            key: String? = nil,
            confirmation: UUID? = nil
        ) async throws -> [String: Value] {
            let outcome = try await perform(operation, caller: caller, targets: targets, args: args, key: key, confirmation: confirmation)
            switch outcome {
            case let .completed(value):
                return try XCTUnwrap(value.objectValue)
            case let .denied(denial, sessionID):
                return try XCTUnwrap(SessionAdminMCPToolService.deniedValue(denial, sessionID: sessionID).objectValue)
            default:
                XCTFail("unexpected outcome \(outcome)")
                return [:]
            }
        }
    }

    /// Every refusal code in a reply: the top-level one and each item's.
    private func codes(_ reply: [String: Value]) -> [String] {
        [reply["code"]?.stringValue].compactMap(\.self)
            + (reply["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["code"]?.stringValue }
    }

    private func items(_ reply: [String: Value]) -> [String: [String: Value]] {
        var result: [String: [String: Value]] = [:]
        for item in reply["items"]?.arrayValue ?? [] {
            guard let object = item.objectValue, let id = object["session_id"]?.stringValue else { continue }
            result[id] = object
        }
        return result
    }

    private func assertUniformDenial(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected the uniform denial", file: file, line: line)
        } catch {
            XCTAssertFalse(String(describing: error).contains("not_implemented"), "\(error)", file: file, line: line)
        }
    }

    // MARK: - Links (S8)

    func testLinkWithoutControlIsRefusedBeforeAnyLinkIsMinted() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer, [.observe, .restructure])
        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [member])
        XCTAssertEqual(reply["code"], .string("scope_capability_missing"))
        XCTAssertEqual(reply["capability"], .string("control"))
        XCTAssertTrue(fixture.structure.added.isEmpty)
    }

    func testAllSessionsScopeCanNeverCreateALink() async throws {
        let fixture = Fixture()
        let overseer = UUID(), other = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(other, parent: nil)
        try fixture.grant(overseer, DomainDelegationScopeCapability.organizeEverythingPreset, kind: .allSessions)
        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [other])
        XCTAssertEqual(reply["code"], .string("scope_capability_missing"))
        XCTAssertTrue(fixture.structure.added.isEmpty)
    }

    func testLinkCreatesThroughTheBridgeAndNeverUpgradesAnExistingLink() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), outsider = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        try fixture.grant(overseer)
        fixture.structure.links[Pair(observer: overseer, target: a)] = [.poll]

        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [a, b])
        let rows = items(reply)
        XCTAssertEqual(rows[a.uuidString]?["result"], .string("already_linked"))
        XCTAssertEqual(rows[a.uuidString]?["capabilities"], .array([.string("poll")]))
        XCTAssertEqual(rows[b.uuidString]?["result"], .string("linked"))
        XCTAssertEqual(fixture.structure.added, [Pair(observer: overseer, target: b)])
        XCTAssertEqual(fixture.structure.links[Pair(observer: overseer, target: a)], [.poll], "never upgraded")

        // A scope only mints links its own grantee observes (S6); links between two other sessions,
        // members or not, are the user's to create.
        for observer in [outsider, a] {
            let refused = try await fixture.value(
                .adminLink, caller: overseer, targets: [b], args: ["observer_session_id": .string(observer.uuidString)]
            )
            XCTAssertEqual(refused["code"], .string("observer_must_be_caller"))
        }
        XCTAssertEqual(fixture.structure.added.count, 1)
        guard case .denied = try await fixture.perform(.adminLink, caller: overseer, targets: [outsider]) else {
            return XCTFail("a non-member target is refused by the core")
        }

        let unlink = try await fixture.value(.adminUnlink, caller: overseer, targets: [b])
        XCTAssertEqual(items(unlink)[b.uuidString]?["result"], .string("unlinked"))
    }

    func testLinkRechecksScopeAfterEverySuspension() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        let scope = try fixture.grant(overseer)
        fixture.structure.onActiveLink = { fixture.runtime.revoke(scopeID: scope.id) }
        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [a, b])
        let rows = items(reply)
        XCTAssertEqual(rows[a.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertEqual(rows[b.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertTrue(fixture.structure.added.isEmpty, "a revocation mid-op mints nothing")
    }

    /// Finding 12: the authority checked before the Add is carried into it. Membership churn or a
    /// revocation landing while the Add itself is suspended fails closed and ends the batch; a live
    /// scope still links.
    func testLinkCarriesScopeAuthorityIntoTheAddTransaction() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), c = UUID(), outside = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        fixture.provenance.add(c, parent: overseer)
        fixture.provenance.add(outside, parent: nil)
        let scope = try fixture.grant(overseer)

        // Live-scope control: the carried predicate holds, so the link is created.
        let live = try await fixture.value(.adminLink, caller: overseer, targets: [a])
        XCTAssertEqual(items(live)[a.uuidString]?["result"], .string("linked"))

        // Membership churn inside the Add: the target leaves the scope's tree mid-transaction.
        fixture.structure.onAddLink = { fixture.provenance.add(b, parent: overseer, org: outside) }
        let churned = try await fixture.value(.adminLink, caller: overseer, targets: [b, c])
        XCTAssertEqual(items(churned)[b.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertEqual(items(churned)[c.uuidString]?["code"], .string("scope_revoked"), "the batch stops")
        XCTAssertEqual(fixture.structure.added, [Pair(observer: overseer, target: a)], "nothing new minted")

        // Revocation inside the Add.
        fixture.structure.onAddLink = { fixture.runtime.revoke(scopeID: scope.id) }
        let revoked = try await fixture.value(.adminLink, caller: overseer, targets: [c])
        XCTAssertEqual(items(revoked)[c.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertEqual(fixture.structure.added, [Pair(observer: overseer, target: a)])
    }

    // MARK: - Re-parent and adopt (S9)

    func testReparentMovesOnlyOrganizationalPlacementWithinTheScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), outsider = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        let scope = try fixture.grant(overseer)

        let reply = try await fixture.value(
            .adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(b.uuidString)]
        )
        XCTAssertEqual(items(reply)[a.uuidString]?["result"], .string("moved"))
        XCTAssertEqual(fixture.structure.placements.single?.parent, b)
        XCTAssertNil(fixture.structure.placements.single?.scope, "reparent keeps the existing scope stamp")
        XCTAssertEqual(fixture.provenance.sessions[a]?.parentSessionID, overseer, "spawn provenance is immutable")
        let projector = SpawnProvenanceDelegationMembershipProjector(source: fixture.provenance)
        XCTAssertEqual(projector.membershipProof(for: a, in: scope.grant)?.basis, .treePath([a, b, overseer]))

        let cycle = try await fixture.value(
            .adminReparent, caller: overseer, targets: [b], args: ["parent_session_id": .string(a.uuidString)]
        )
        XCTAssertEqual(cycle["code"], .string("placement_cycle"))

        // Scopes never grow: an outside destination is the uniform denial.
        await assertUniformDenial {
            _ = try await fixture.perform(
                .adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(outsider.uuidString)]
            )
        }
        XCTAssertEqual(fixture.structure.placements.count, 1)
    }

    func testPlacementFailureKeepsEarlierReceiptsContinuesAndReleasesReservations() async throws {
        for operation in [DomainAgentSessionTargetOperation.adminReparent, .adminAdopt] {
            let fixture = Fixture()
            let overseer = UUID(), first = UUID(), failed = UUID(), last = UUID()
            let targets = [first, failed, last]
            fixture.provenance.add(overseer, parent: nil)
            for target in targets {
                fixture.provenance.add(target, parent: operation == .adminAdopt ? nil : overseer)
            }
            let scope = try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 4, bulkConfirmationThreshold: 1))
            let args: [String: Value] = ["parent_session_id": .string(overseer.uuidString)]
            let key = "placement-failure-\(operation.rawValue)"
            typealias Organizing = SessionAdminOrganizingOperationTests
            let organizer = Organizing.FakeOrganizer(), links = Organizing.FakeLinks()
            let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            // FakeInventory deliberately holds unowned references; retain its inputs through apply.
            defer { withExtendedLifetime((organizer, inventoryProvenance, links)) {} }
            let callerTab = UUID()
            let frontDoor = AgentSessionAdministrationFrontDoor(
                core: fixture.core, scopes: fixture.runtime, projector: fixture.projector,
                inventory: Organizing.FakeInventory(
                    organizer: organizer, provenance: inventoryProvenance, links: links, now: Date()
                ),
                liveBoundSession: { $0 == callerTab ? overseer : nil }
            )
            frontDoor.register(SessionAdminRestructureHandler(
                context: SessionAdminHandlerContext(scopes: fixture.runtime, projector: fixture.projector),
                host: fixture.structure
            ))
            let request = AgentSessionAdministrationRequest(
                operation: operation, caller: .agentSession(overseer), callerTabID: callerTab,
                targetSessionIDs: targets, idempotencyKey: key, arguments: args
            )
            guard case let .pendingConfirmation(card, _) = try await frontDoor.perform(request)
            else { return XCTFail("The whole placement batch must be carded") }
            fixture.structure.placementFailures = [failed]
            var persisted = 0
            fixture.structure.onPersist = { persisted += 1 }
            let projector = fixture.projector, runtime = fixture.runtime
            var reservedAtCommit: [Int] = []
            fixture.structure.onPlacementAttempt = {
                let usage = projector.usage(of: scope.grant, spawnParentSessionID: nil)
                reservedAtCommit.append(runtime.usageIncludingReservations(usage).liveSessionCount - usage.liveSessionCount)
            }

            await frontDoor.approveAndApply(confirmationID: card.id, presentedTabID: callerTab, presentedSessionID: overseer)
            let applied = try XCTUnwrap(frontDoor.appliedResult(forConfirmation: card.id))
            let reply = try XCTUnwrap(applied.objectValue)
            let results = items(reply)
            XCTAssertEqual(results.count, 3)
            XCTAssertEqual(results[first.uuidString]?["result"], .string("moved"))
            XCTAssertEqual(results[failed.uuidString]?["result"], .string("not_applied"))
            XCTAssertEqual(results[failed.uuidString]?["code"], .string("placement_failed"))
            XCTAssertEqual(results[failed.uuidString]?["detail"], .string("Placement rejected before commit"))
            XCTAssertEqual(results[last.uuidString]?["result"], .string("moved"), "A failed item must not abort later placements")
            XCTAssertEqual(fixture.structure.placementAttempts, targets)
            XCTAssertEqual(
                reservedAtCommit,
                operation == .adminAdopt ? [1, 1, 1] : [0, 0, 0],
                "Each adoption, including the failing item, holds a live reservation at commit"
            )
            XCTAssertEqual(reply["changed_count"], .int(2), "The stored approval receipt retains both committed placements")
            XCTAssertEqual(fixture.structure.placements.map(\.session), [first, last])
            XCTAssertEqual(persisted, 2, "Both committed placements must finish their durable writes")
            XCTAssertNil(fixture.provenance.sessions[failed]?.organizationalParentID)
            XCTAssertEqual(fixture.provenance.sessions[first]?.organizationalParentID, overseer)
            XCTAssertEqual(fixture.provenance.sessions[last]?.organizationalParentID, overseer)
            XCTAssertEqual(fixture.runtime.confirmations.confirmation(id: card.id, granteeSessionID: overseer)?.state, .consumed)
            await frontDoor.approveAndApply(confirmationID: card.id, presentedTabID: callerTab, presentedSessionID: overseer)
            XCTAssertEqual(frontDoor.appliedResult(forConfirmation: card.id), applied)
            XCTAssertEqual(fixture.structure.placementAttempts, targets, "A consumed card must not apply any item twice")
            let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
            XCTAssertEqual(
                fixture.runtime.usageIncludingReservations(usage).liveSessionCount,
                usage.liveSessionCount,
                "A failed adoption must release its reservation instead of consuming the last slot"
            )
        }
    }

    func testReparentUnderAnotherOverseerWouldGrowItsScopeAndIsRefused() async throws {
        let fixture = Fixture()
        let overseer = UUID(), other = UUID(), a = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(other, parent: overseer)
        fixture.provenance.add(a, parent: overseer)
        try fixture.grant(overseer)
        let otherScope = try fixture.grant(other, [.observe])
        let reply = try await fixture.value(
            .adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(other.uuidString)]
        )
        XCTAssertEqual(reply["code"], .string("placement_affects_other_scopes"))
        XCTAssertEqual(reply["affected_scope_count"], .int(1))
        XCTAssertNil(reply["affected_scope_ids"], "other scopes' identities are never disclosed")
        _ = otherScope
        XCTAssertTrue(fixture.structure.placements.isEmpty)
    }

    func testAdoptIsCardedAndStampsTheScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), outsider = UUID(), second = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(outsider, parent: nil)
        fixture.provenance.add(second, parent: nil)
        let scope = try fixture.grant(overseer)
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminAdopt, caller: overseer, targets: [outsider, second], key: "adopt-1"
        ) else {
            return XCTFail("adopt always raises a card")
        }
        XCTAssertEqual(card.reason, .adoption)
        XCTAssertEqual(card.items.map(\.sessionID), [outsider, second])
        XCTAssertTrue(fixture.structure.placements.isEmpty, "nothing moves before the user approves")
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
        let reply = try await fixture.value(
            .adminAdopt, caller: overseer, targets: [outsider, second], key: "adopt-1", confirmation: card.id
        )
        XCTAssertEqual(items(reply)[outsider.uuidString]?["result"], .string("moved"))
        XCTAssertEqual(items(reply)[second.uuidString]?["result"], .string("moved"), "each item is re-decided on its own")
        XCTAssertEqual(fixture.structure.placements.map(\.session), [outsider, second])
        XCTAssertEqual(Set(fixture.structure.placements.map(\.parent)), [overseer])
        XCTAssertEqual(Set(fixture.structure.placements.compactMap(\.scope)), [scope.id])
    }

    func testAdoptIsRefusedBeforeAnyCardForNestedScopesAndForeignMembership() async throws {
        let fixture = Fixture()
        let overseer = UUID(), nested = UUID(), outsider = UUID(), otherRoot = UUID(), claimed = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(nested, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        fixture.provenance.add(otherRoot, parent: nil)
        fixture.provenance.add(claimed, parent: otherRoot)
        try fixture.grant(overseer, DomainDelegationScopeCapability.fullPreset)
        let attenuated = try await fixture.value(.adminAttenuate, caller: overseer, targets: [nested])
        XCTAssertEqual(attenuated["result"], .string("attenuated"))

        let nestedAdopt = try await fixture.value(.adminAdopt, caller: nested, targets: [outsider], key: "n-adopt")
        XCTAssertEqual(nestedAdopt["code"], .string("adopt_requires_user_granted_scope"))

        let otherScope = try fixture.grant(otherRoot, [.observe])
        let foreign = try await fixture.value(.adminAdopt, caller: overseer, targets: [claimed], key: "o-adopt")
        XCTAssertEqual(foreign["code"], .string("placement_affects_other_scopes"))
        XCTAssertEqual(foreign["affected_scope_count"], .int(1))
        _ = otherScope
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty, "no card was raised")
    }

    // MARK: - Attenuation

    func testAttenuateIsANoLooserSubsetAndNeedsAMember() async throws {
        let fixture = Fixture()
        let overseer = UUID(), nested = UUID(), outsider = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(nested, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        let parent = try fixture.grant(overseer, [.observe, .spawn, .restructure], guardrails: .init(maxLiveSessions: 5))

        let widened = try await fixture.value(
            .adminAttenuate, caller: overseer, targets: [nested], args: ["capabilities": .array([.string("control")])]
        )
        XCTAssertEqual(widened["code"], .string("attenuation_widens_capabilities"))

        let reply = try await fixture.value(
            .adminAttenuate, caller: overseer, targets: [nested], args: ["capabilities": .array([.string("observe")])]
        )
        let scope = try XCTUnwrap(reply["scope"]?.objectValue)
        XCTAssertEqual(scope["parent_scope_id"], .string(parent.id.uuidString))
        XCTAssertEqual(scope["root_session_id"], .string(nested.uuidString))
        let child = try XCTUnwrap(fixture.runtime.liveScopes(grantedTo: nested).single)
        XCTAssertEqual(child.grant.capabilities, [.observe])
        XCTAssertEqual(child.grant.guardrails.maxLiveSessions, 5, "omitted limits are inherited, never loosened")

        guard case .denied = try await fixture.perform(.adminAttenuate, caller: overseer, targets: [outsider]) else {
            return XCTFail("a non-member cannot receive a nested scope")
        }
    }

    // MARK: - Spawn under scope

    func testSpawnAdmissionIsANoOpWithoutASpawnScopeAndEnforcesGuardrails() throws {
        let fixture = Fixture()
        let unscoped = UUID(), observer = UUID(), overseer = UUID(), member = UUID()
        for id in [unscoped, observer, overseer] {
            fixture.provenance.add(id, parent: nil)
        }
        fixture.provenance.add(member, parent: overseer)
        let admit = { (creator: UUID?) in fixture.admit(creator) }
        XCTAssertEqual(admit(unscoped), .unscoped, "agent_run/agent_manage/create_lane are unchanged without a scope")
        XCTAssertEqual(admit(nil), .unscoped)
        try fixture.grant(observer, [.observe])
        guard case let .admitted(observed) = admit(observer) else { return XCTFail("a member is admitted") }
        XCTAssertNil(observed.stampScopeID, "a scope without spawn checks guardrails but stamps nothing")
        fixture.runtime.release(observed.reservation)

        let scope = try fixture.grant(overseer, [.spawn, .observe], guardrails: .init(maxLiveSessions: 2))
        XCTAssertEqual(admit(overseer), .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2)))
        fixture.provenance.add(member, parent: overseer, live: false)
        guard case let .admitted(admission) = admit(overseer) else { return XCTFail("room under the limit admits") }
        XCTAssertEqual(admission.stampScopeID, scope.id)
        XCTAssertEqual(admission.creatorSessionID, overseer)
        XCTAssertTrue(
            DelegationSpawnAdmission.error(for: .guardrailExceeded(guardrail: .maxDepth, limit: 1, current: 2))
                .localizedDescription.contains("scope_guardrail_exceeded")
        )
    }

    func testNestedSpawnCountsDepthAgainstEveryAncestorScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), nested = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(nested, parent: overseer)
        try fixture.grant(overseer, [.spawn, .observe], guardrails: .init(maxDepth: 1))
        let attenuated = try await fixture.value(.adminAttenuate, caller: overseer, targets: [nested])
        XCTAssertEqual(attenuated["result"], .string("attenuated"))
        XCTAssertEqual(fixture.admit(nested), .denied(.guardrailExceeded(guardrail: .maxDepth, limit: 1, current: 2)))
    }

    // MARK: - Lifecycle

    func testSetModelAndEffortUseTheScopeLeaseAsTheFinalFence() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        let scope = try fixture.grant(overseer)
        let model = try await fixture.value(
            .adminSetModel, caller: overseer, targets: [member], args: ["model_id": .string("claudeCode:opus")]
        )
        XCTAssertEqual(items(model)[member.uuidString]?["result"], .string("applied"))
        XCTAssertEqual(fixture.structure.modelCalls.single?.1, "claudeCode:opus")
        XCTAssertEqual(fixture.structure.lastAuthorization?(), true)
        let effort = try await fixture.value(.adminSetEffort, caller: overseer, targets: [member], args: ["effort": .string("bogus")])
        XCTAssertEqual(items(effort)[member.uuidString]?["code"], .string("invalid_value"))

        // Control over oneself is never delegated.
        guard case .denied = try await fixture.perform(
            .adminSetModel, caller: overseer, targets: [overseer], args: ["model_id": .string("x:y")]
        ) else {
            return XCTFail("self-target control is refused")
        }
        fixture.runtime.revoke(scopeID: scope.id)
        XCTAssertEqual(fixture.structure.lastAuthorization?(), false, "a revoked scope cannot commit a late model change")
    }

    func testForkDepthUsesCallerPlacementRatherThanTranscriptSource() async throws {
        let fixture = Fixture()
        let caller = UUID(), source = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(source, parent: caller)
        try fixture.grant(caller, guardrails: .init(maxDepth: 1))
        let reply = try await fixture.value(.adminFork, caller: caller, targets: [source], key: "depth-one")
        XCTAssertEqual(reply["result"], .string("forked"))
        XCTAssertEqual(fixture.structure.forkCalls, [source])
        XCTAssertEqual(fixture.provenance.sessions[fixture.structure.nextFork]?.effectiveOrganizationalParentID, caller)

        let tooDeep = Fixture()
        let ancestor = UUID()
        tooDeep.provenance.add(ancestor, parent: nil)
        tooDeep.provenance.add(caller, parent: ancestor)
        tooDeep.provenance.add(source, parent: caller)
        let parent = try tooDeep.grant(ancestor, guardrails: .init(maxDepth: 1))
        let proof = try XCTUnwrap(tooDeep.projector.membershipProof(for: caller, in: parent.grant))
        _ = try tooDeep.runtime.attenuate(
            parentScopeID: parent.id, presentedGeneration: parent.generation, caller: .agentSession(ancestor),
            newGranteeSessionID: caller, newGranteeMemberships: [proof], capabilities: [.spawn], guardrails: parent.grant.guardrails
        ).get()
        let refused = try await tooDeep.value(.adminFork, caller: caller, targets: [source], key: "depth-two")
        XCTAssertEqual(refused["guardrail"], .string("max_depth"))
        XCTAssertTrue(tooDeep.structure.forkCalls.isEmpty)
    }

    func testForkIsIdempotentJoinsTheScopeAndHonorsGuardrails() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer, live: false)
        let scope = try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 4))
        let forkID = fixture.structure.nextFork

        let first = try await fixture.value(.adminFork, caller: overseer, targets: [a], key: "fork-1")
        XCTAssertEqual(first["forked_session_id"], .string(forkID.uuidString))
        XCTAssertEqual(first["joined_scope"], .bool(true))
        XCTAssertEqual(fixture.structure.placements.single?.parent, overseer)
        XCTAssertEqual(fixture.structure.placements.single?.scope, scope.id)

        let replay = try await fixture.value(.adminFork, caller: overseer, targets: [a], key: "fork-1")
        XCTAssertEqual(replay["result"], .string("replayed"))
        XCTAssertEqual(fixture.structure.forkCalls, [a])
        let conflict = try await fixture.value(.adminFork, caller: overseer, targets: [b], key: "fork-1")
        XCTAssertEqual(conflict["result"], .string("idempotency_conflict"))
        do {
            _ = try await fixture.perform(.adminFork, caller: overseer, targets: [b])
            XCTFail("fork requires an idempotency key")
        } catch {}

        // The overseer, a, the fork, and now b are live: a fifth would exceed the limit of four.
        fixture.provenance.add(b, parent: overseer, live: true)
        let limited = try await fixture.value(.adminFork, caller: overseer, targets: [a], key: "fork-2")
        XCTAssertEqual(limited["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(limited["guardrail"], .string("max_live_sessions"))
    }

    func testForkPartialPersistenceReceiptsReplayWithoutCreatingAnotherSession() async throws {
        for failure in ["first_save", "placement", "placement_save"] {
            let fixture = Fixture()
            let overseer = UUID(), source = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(source, parent: overseer)
            try fixture.grant(overseer)
            let forked = fixture.structure.nextFork
            if failure == "first_save" { fixture.structure.forkPersistenceFails = true }
            if failure == "placement" { fixture.structure.placementFailures.insert(forked) }
            if failure == "placement_save" { fixture.structure.placementPersistenceFailures.insert(forked) }
            let first = try await fixture.value(.adminFork, caller: overseer, targets: [source], key: "partial-fork")
            XCTAssertEqual(first["result"], .string("partial"))
            XCTAssertEqual(first["forked_session_id"], .string(forked.uuidString))
            XCTAssertEqual(first["changed_count"], .int(1))
            XCTAssertEqual(first["joined_scope"], .bool(failure == "placement_save"))
            XCTAssertEqual(first["code"], .string(failure == "placement" ? "placement_failed" : "persist_failed"))
            let replay = try await fixture.value(.adminFork, caller: overseer, targets: [source], key: "partial-fork")
            XCTAssertEqual(replay["result"], .string("replayed"))
            XCTAssertEqual(replay["forked_session_id"], first["forked_session_id"])
            XCTAssertEqual(replay["code"], first["code"])
            XCTAssertEqual(replay["joined_scope"], first["joined_scope"])
            XCTAssertEqual(replay["changed_count"], .int(0))
            XCTAssertEqual(fixture.structure.forkCalls, [source])
            XCTAssertNotNil(fixture.provenance.sessions[forked])
        }
    }

    func testForkRechecksScopeAndMembershipAfterPreparation() async throws {
        for revokeScope in [true, false] {
            let fixture = Fixture()
            let overseer = UUID(), source = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(source, parent: overseer)
            let scope = try fixture.grant(overseer)
            fixture.structure.onForkPreparation = {
                if revokeScope {
                    fixture.runtime.revoke(scopeID: scope.id)
                } else {
                    fixture.provenance.add(source, parent: UUID())
                }
            }
            let result = try await fixture.value(.adminFork, caller: overseer, targets: [source], key: "fork-raced")
            XCTAssertEqual(items(result)[source.uuidString]?["code"], .string("scope_revoked"))
            XCTAssertTrue(fixture.structure.forkCalls.isEmpty)
            XCTAssertTrue(fixture.structure.placements.isEmpty)
            XCTAssertNil(fixture.provenance.sessions[fixture.structure.nextFork])
        }
    }

    // MARK: - Worktrees on behalf

    @MainActor
    private final class BindGate {
        private var hold: CheckedContinuation<Void, Never>?
        private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
        private var paused = false

        func pause() async {
            paused = true
            for waiter in pausedWaiters {
                waiter.resume()
            }
            pausedWaiters.removeAll()
            await withCheckedContinuation { hold = $0 }
        }

        func waitUntilPaused() async {
            if paused { return }
            await withCheckedContinuation { pausedWaiters.append($0) }
        }

        func resume() {
            hold?.resume()
            hold = nil
        }
    }

    func testWorktreeBindEnforcesLimitAndDeduplicatesSharedAndReplacedIdentities() async throws {
        let fixture = Fixture()
        let caller = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(a, parent: caller, worktrees: ["old"])
        fixture.provenance.add(b, parent: caller)
        fixture.worktrees.bound[a] = [WorktreeHost.summary("old")]
        try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let replacement = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [a], args: ["worktree": .string("new")])
        XCTAssertEqual(items(replacement)[a.uuidString]?["result"], .string("bound"), "Replacing the only binding has no count growth")
        let shared = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [b], args: ["worktree": .string("new")])
        XCTAssertEqual(items(shared)[b.uuidString]?["result"], .string("bound"), "Shared worktree identities count once")
        let denied = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [a], args: ["worktree": .string("third")])
        XCTAssertEqual(items(denied)[a.uuidString]?["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(fixture.worktrees.bound[a]?.map(\.worktreeID), ["new"], "The other member keeps new counted")

        let zero = Fixture()
        let overseer = UUID(), target = UUID()
        zero.provenance.add(overseer, parent: nil)
        zero.provenance.add(target, parent: overseer)
        try zero.grant(overseer, guardrails: .init(maxWorktrees: 0))
        let blocked = try await zero.value(.adminWorktreeBind, caller: overseer, targets: [target], args: ["worktree": .string("external")])
        XCTAssertEqual(items(blocked)[target.uuidString]?["guardrail"], .string("max_worktrees"))
        XCTAssertTrue(zero.worktrees.bindCalls.isEmpty)
    }

    func testWorktreeReplacementCountsTheSameSessionsBindingRetainedInAnotherWindow() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller, worktrees: ["old"])
        fixture.worktrees.bound[target] = [WorktreeHost.summary("old")]
        fixture.worktrees.retainedBindingsBySession[target] = ["old"]
        try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))

        let denied = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("new")])
        XCTAssertEqual(items(denied)[target.uuidString]?["code"], .string("scope_guardrail_exceeded"))
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["old"])
    }

    func testConcurrentBindsReserveDistinctIdentitiesAndShareTheSameIdentity() async throws {
        for sameIdentity in [false, true] {
            let fixture = Fixture()
            let caller = UUID(), a = UUID(), b = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(a, parent: caller)
            fixture.provenance.add(b, parent: caller)
            let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
            let gate = BindGate()
            fixture.worktrees.afterBindAdmission = { target, _ in if target == a { await gate.pause() } }
            let first = Task { try await fixture.value(.adminWorktreeBind, caller: caller, targets: [a], args: ["worktree": .string("one")]) }
            await gate.waitUntilPaused()
            let second = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [b], args: ["worktree": .string(sameIdentity ? "one" : "two")])
            XCTAssertEqual(items(second)[b.uuidString]?["result"], .string(sameIdentity ? "bound" : "not_applied"))
            let creation = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [b])
            XCTAssertEqual(creation["code"], .string("scope_guardrail_exceeded"), "Creation sees a pending bind without double-charging an already-published shared identity")
            gate.resume()
            _ = try await first.value
            let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
            XCTAssertEqual(usage.worktreeCount, 1)
            XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 1, "All binding reservations settle")
        }
    }

    func testCreateAndBindAtTheLimitTransfersReservationToOwnedIdentity() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let reply = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [target], args: ["bind": .bool(true)])
        XCTAssertEqual(reply["binding"]?.objectValue?["result"], .string("bound"))
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["wt-1"])
        let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
        XCTAssertEqual(usage.worktreeCount, 1)
        XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 1)
    }

    func testDeferredBindChecksFreshUsageAndFailedPersistenceKeepsCommittedOwnership() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        fixture.worktrees.idle[target] = false
        _ = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("later"), "apply": .string("next_boundary")])
        _ = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [target])
        fixture.worktrees.becomeIdle(target)
        await fixture.worktreeHandler.settleDeferredBinds()
        guard case .failed? = fixture.worktreeHandler.deferredOutcomes[target] else { return XCTFail("Fresh owned usage must refuse the deferred binding") }
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)

        fixture.ownership.markReleased([WorktreeHost.summary("wt-1")], bySessionID: caller, at: Date())
        fixture.worktrees.failPersistenceAfterBind = true
        let reply = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("wt-1")])
        XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("bind_failed"))
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["wt-1"])
        XCTAssertNil(fixture.ownership.record(worktreeID: "wt-1")?.releasedAt, "Ownership reactivates with publication, even if its later disk flush fails")
        let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
        XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 1)
    }

    func testBindingRejectsOwnershipPublishedBetweenCreatorLookupAndUsageProof() throws {
        let fixture = Fixture()
        let original = UUID(), caller = UUID(), target = UUID()
        fixture.provenance.add(original, parent: nil)
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let creatorScope = try fixture.grant(original, guardrails: .init(maxWorktrees: 0))
        let targetScope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let ownership = fixture.ownership
        var projector = fixture.projector
        // Publish the previously unknown release at the exact point where the target's
        // worktree usage is read, after the lookup of reactivated creators.
        projector.ownedUnreleasedWorktreeIDs = { members in
            if ownership.record(worktreeID: "released") == nil {
                ownership.record(WorktreeOwnershipRecord(
                    worktreeID: "released", path: "/managed/released", createdBySessionID: original,
                    delegationScopeID: creatorScope.id, createdAt: Date(), releasedAt: Date()
                ))
            }
            return ownership.ownedUnreleasedWorktreeIDs(createdBy: members)
        }
        func admit() throws -> [DelegationScopeReservation] {
            try fixture.runtime.authorization.admitWorktreeBinding(
                ["released"], target: target, scope: targetScope,
                census: .init(bound: [:], retainedTargetIDs: [], ownership: ownership), projector: projector
            )
        }
        XCTAssertThrowsError(try admit()) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected refusal: \(error)") }
        }
        XCTAssertNotNil(ownership.record(worktreeID: "released")?.releasedAt)
        let usage = fixture.projector.usage(of: targetScope.grant, spawnParentSessionID: nil)
        XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 0)
        XCTAssertThrowsError(try admit()) { error in
            guard case SessionAdminHostError.guardrailExceeded(limit: 0, current: 0) = error else {
                return XCTFail("Fresh accounting must enforce the original creator's quota: \(error)")
            }
        }
    }

    func testBindingCannotExcludeALimitedCreatorBeforeOwnershipIsReady() async throws {
        let fixture = Fixture(useProductionProjector: true)
        let original = UUID(), caller = UUID(), target = UUID()
        fixture.provenance.add(original, parent: nil)
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller)
        func admit(_ id: String = "unknown") throws -> [DelegationScopeReservation] {
            try fixture.runtime.authorization.admitWorktreeBinding(
                [id], target: target, scope: scope,
                census: .init(bound: [:], retainedTargetIDs: [], ownership: fixture.ownership), projector: fixture.projector
            )
        }
        XCTAssertTrue(try admit().isEmpty, "No quota anywhere requires no ownership proof")
        try fixture.grant(original, guardrails: .init(maxWorktrees: 0))
        XCTAssertThrowsError(try admit()) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected refusal: \(error)") }
        }
        fixture.ownership.record(WorktreeOwnershipRecord(
            worktreeID: "new", path: "/new", createdBySessionID: caller, delegationScopeID: scope.id, createdAt: Date()
        ))
        XCTAssertTrue(try admit("new").isEmpty, "A creation with a known creator is independent of the other tree")
        await fixture.ownership.bootstrapProduction(mode: .suppressed)
        XCTAssertTrue(try admit().isEmpty, "Ready ownership excludes a released creator in the other tree")
    }

    func testBindReactivationCannotExceedTheOriginalCreatorsScopeLimit() async throws {
        let fixture = Fixture()
        let original = UUID(), caller = UUID(), target = UUID()
        fixture.provenance.add(original, parent: nil)
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let originalScope = try fixture.grant(original, guardrails: .init(maxWorktrees: 0))
        try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        fixture.ownership.recordCreation(
            .init(worktreeID: "released", repositoryID: "repo", repoRootPath: "/repo", path: "/managed/released", branch: nil, isPrunable: false),
            createdBySessionID: original, delegationScopeID: originalScope.id, at: Date()
        )
        fixture.ownership.markReleased([WorktreeHost.summary("released")], bySessionID: original, at: Date())
        let reply = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("released")])
        XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("scope_guardrail_exceeded"))
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "released")?.releasedAt)
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
    }

    func testWorktreeCreationRechecksLeaseAndTargetMembershipAtTheFinalFence() async throws {
        for revoke in [true, false] {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
            fixture.worktrees.beforeCreateCommit = {
                await Task.yield()
                if revoke { fixture.runtime.revoke(scopeID: scope.id) }
                else { fixture.provenance.add(target, parent: nil) }
            }
            let reply = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [target])
            XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("scope_revoked"))
            XCTAssertTrue(fixture.worktrees.created.isEmpty)
            XCTAssertTrue(fixture.ownership.records.isEmpty)
            let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
            XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 0)
        }
    }

    @MainActor
    private final class CreationFence {
        var preparatoryQueueFinished = false
        var calls = 0
        func deny() throws {
            XCTAssertTrue(preparatoryQueueFinished)
            calls += 1
            throw SessionAdminHostError.authorityEnded
        }
    }

    func testProductionGitCreationFenceRunsAfterPreparationAndDeniesBeforeGitAdd() async throws {
        let repository = try ReviewGitRepositoryFixture(name: "SessionAdminCreationFence")
        defer { repository.cleanup() }
        let source = try repository.makeRepository(named: "source", files: ["README.md": "fixture\n"])
        let destination = repository.sandbox.appendingPathComponent("denied")
        let service = GitService()
        let fence = CreationFence()
        await service.setWorktreeMutationLockAcquiredHandlerForTesting { _ in
            await MainActor.run { fence.preparatoryQueueFinished = true }
        }
        do {
            _ = try await service.createWorktreeWithResult(
                request: .init(path: destination, branch: "denied-branch", cloneTrackedCheckout: false),
                at: source, beforeCommit: { try await fence.deny() }
            )
            XCTFail("Authority lost during preparation must refuse the actual Git creation")
        } catch {
            XCTAssertEqual(error as? SessionAdminHostError, .authorityEnded)
        }
        XCTAssertEqual(fence.calls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let refs = try repository.runGit(["for-each-ref", "--format=%(refname)", "refs/heads/denied-branch"], at: source)
        XCTAssertEqual(refs.trimmingCharacters(in: .whitespacesAndNewlines), "")
        let worktrees = try repository.runGit(["worktree", "list", "--porcelain"], at: source)
        XCTAssertFalse(worktrees.contains(destination.path))
    }

    func testWorktreeQuotaRefusesBeforeOwnershipBootstrap() async throws {
        try await assertWorktreeQuotaRefusesUnknownOwnership(blocked: false)
    }

    func testWorktreeQuotaRefusesBlockedOwnershipLoad() async throws {
        try await assertWorktreeQuotaRefusesUnknownOwnership(blocked: true)
    }

    func testSessionQuotasRemainAvailableBeforeOwnershipBootstrap() async throws {
        try await assertSessionQuotasWithUnavailableOwnership(blocked: false)
    }

    func testSessionQuotasRemainAvailableWithBlockedOwnership() async throws {
        try await assertSessionQuotasWithUnavailableOwnership(blocked: true)
    }

    private func assertSessionQuotasWithUnavailableOwnership(blocked: Bool) async throws {
        try await withUnavailableOwnership(blocked: blocked) { fixture in
            for worktreeLimit: Int? in [nil, 1] {
                let caller = UUID(), member = UUID()
                fixture.provenance.add(caller, parent: nil)
                fixture.provenance.add(member, parent: caller, live: false)
                let scope = try fixture.grant(caller, guardrails: .init(maxLiveSessions: 2, maxWorktrees: worktreeLimit))
                guard case let .admitted(admission) = fixture.admit(caller) else {
                    return XCTFail("A session-only spawn must not need worktree ownership")
                }
                XCTAssertEqual(admission.stampScopeID, scope.id, "Core authorization must admit the session operation too")
                fixture.runtime.release(admission.reservation)
                guard case .authorized = fixture.core.authorize(.init(
                    operation: .adminFork, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [member]
                )) else { return XCTFail("A fork consumes session capacity independently of ownership") }
                XCTAssertNil(fixture.projector.usageEvidence(of: scope.grant, spawnParentSessionID: caller))
                for snapshot in [false, true] {
                    let check: (any DelegationMembershipProjector) -> Void = { projector in
                        XCTAssertEqual(projector.usageEvidence(
                            of: scope.grant, spawnParentSessionID: caller, requiresWorktreeAccounting: false
                        )?.liveSessionCount, 1)
                        XCTAssertNil(projector.usageEvidence(of: scope.grant, spawnParentSessionID: caller))
                    }
                    if snapshot {
                        fixture.projector.withSynchronousCensus(check)
                    } else {
                        fixture.projector.withSynchronousTargets([caller, member], check)
                    }
                }
                fixture.provenance.censusConflicts = [UUID(): []]
                XCTAssertEqual(fixture.admit(caller), .denied(.usageProofMissing), "Session capacity still needs complete placement")
                fixture.provenance.censusConflicts = [:]
                fixture.provenance.add(member, parent: caller)
                XCTAssertEqual(fixture.admit(caller), .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2)))

                let root = UUID(), child = UUID()
                fixture.provenance.add(root, parent: nil)
                fixture.provenance.add(child, parent: root)
                try fixture.grant(root, guardrails: .init(maxDepth: 1, maxWorktrees: worktreeLimit))
                guard case let .admitted(shallow) = fixture.admit(root) else { return XCTFail("A spawn within maxDepth must be admitted") }
                fixture.runtime.release(shallow.reservation)
                XCTAssertEqual(fixture.admit(child), .denied(.guardrailExceeded(guardrail: .maxDepth, limit: 1, current: 2)))
            }
        }
    }

    func testAdoptionWithoutWorktreeLimitBeforeOwnershipBootstrap() async throws {
        try await assertAdoptionWithUnavailableOwnership(blocked: false)
    }

    func testAdoptionWithoutWorktreeLimitWithBlockedOwnership() async throws {
        try await assertAdoptionWithUnavailableOwnership(blocked: true)
    }

    private func assertAdoptionWithUnavailableOwnership(blocked: Bool) async throws {
        try await withUnavailableOwnership(blocked: blocked) { fixture in
            for sessionLimit: Int? in [nil, 2] {
                let caller = UUID(), outsider = UUID()
                fixture.provenance.add(caller, parent: nil)
                fixture.provenance.add(outsider, parent: nil)
                let scope = try fixture.grant(caller, guardrails: .init(maxLiveSessions: sessionLimit))
                let key = "adopt-\(caller)"
                guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                    .adminAdopt, caller: caller, targets: [outsider], key: key
                ) else { return XCTFail("Adoption without a worktree quota must reach its approval card") }
                XCTAssertFalse(fixture.structure.placements.contains { $0.session == outsider })
                XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
                let reply = try await fixture.value(
                    .adminAdopt, caller: caller, targets: [outsider], key: key, confirmation: card.id
                )
                XCTAssertEqual(self.items(reply)[outsider.uuidString]?["result"], .string("moved"))
                XCTAssertEqual(fixture.provenance.sessions[outsider]?.organizationalParentID, caller)
                XCTAssertEqual(fixture.provenance.sessions[outsider]?.delegationScopeID, scope.id)
                if sessionLimit != nil {
                    let extra = UUID()
                    fixture.provenance.add(extra, parent: nil)
                    XCTAssertEqual(fixture.runtime.authorization.adoptionQuotaDenial(
                        scope: scope, moved: [extra], projector: fixture.projector
                    ), .guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2))
                }
            }
            let limitedCaller = UUID(), limitedOutsider = UUID()
            fixture.provenance.add(limitedCaller, parent: nil)
            fixture.provenance.add(limitedOutsider, parent: nil)
            let limited = try fixture.grant(limitedCaller, guardrails: .init(maxWorktrees: 1))
            XCTAssertEqual(fixture.runtime.authorization.adoptionQuotaDenial(
                scope: limited, moved: [limitedOutsider], projector: fixture.projector
            ), .usageProofMissing, "Adoption still needs ownership when a worktree quota applies")
        }
    }

    private func withUnavailableOwnership(blocked: Bool, _ body: (Fixture) async throws -> Void) async throws {
        let fixture = Fixture(useProductionProjector: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("session-ownership-readiness-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        if blocked {
            let database = directory.appendingPathComponent("blocked.sqlite")
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
            await fixture.ownership.bootstrap(fileURL: directory.appendingPathComponent("legacy.json"), backupsDirectoryURL: nil, databaseURL: database)
            guard case .blocked = fixture.ownership.loadState else { return XCTFail("The directory must block opening the ownership database") }
        } else {
            XCTAssertEqual(fixture.ownership.loadState, .unloaded)
        }
        try await body(fixture)
    }

    private func assertWorktreeQuotaRefusesUnknownOwnership(blocked: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ownership-readiness-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ownership = WorktreeOwnershipStore()
        if blocked {
            let database = directory.appendingPathComponent("blocked.sqlite")
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
            await ownership.bootstrap(fileURL: directory.appendingPathComponent("legacy.json"), backupsDirectoryURL: nil, databaseURL: database)
            guard case .blocked = ownership.loadState else { return XCTFail("The directory must block opening the ownership database") }
        }
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let projector = SpawnProvenanceDelegationMembershipProjector.production(worktreeOwnership: ownership, source: fixture.provenance)
        let core = AgentSessionAdministrationCore(scopes: fixture.runtime, projector: projector)
        core.register(SessionAdminWorktreeHandler(
            context: .init(scopes: fixture.runtime, projector: projector), host: fixture.worktrees, ownership: ownership
        ))
        let request = AgentSessionAdministrationRequest(
            operation: .adminWorktreeCreate, caller: .agentSession(caller), scopeID: scope.id,
            targetSessionIDs: [target], arguments: ["bind": .bool(false)]
        )
        let result = try await core.perform(request)
        guard case let .denied(denial, _) = result else {
            XCTAssertTrue(fixture.worktrees.created.isEmpty, "Unknown durable ownership must not be treated as zero usage")
            return XCTFail("A configured worktree quota needs ready ownership accounting")
        }
        XCTAssertEqual(denial, .usageProofMissing)
        XCTAssertTrue(fixture.worktrees.created.isEmpty)
        XCTAssertThrowsError(try fixture.runtime.authorization.admitWorktreeBinding(
            ["unaccounted"], target: target, scope: scope,
            census: .init(bound: [:], retainedTargetIDs: [], ownership: ownership), projector: projector
        )) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected binding refusal: \(error)") }
        }
        projector.withSynchronousCensus { snapshot in
            XCTAssertNil(snapshot.usageEvidence(of: scope.grant, spawnParentSessionID: nil))
        }
        projector.withSynchronousTargets([caller, target]) { snapshot in
            XCTAssertNil(snapshot.usageEvidence(of: scope.grant, spawnParentSessionID: nil))
        }
        let nested = try fixture.grant(target, guardrails: .init())
        guard case let .completed(inherited) = try await core.perform(.init(
            operation: .adminWorktreeCreate, caller: .agentSession(target), scopeID: nested.id,
            targetSessionIDs: [target], arguments: ["bind": .bool(false)]
        )) else { return XCTFail("The unlimited local scope must reach the ancestor accounting check") }
        XCTAssertEqual(inherited.objectValue?["subreason"], .string("usage_evidence_unavailable"))
        XCTAssertTrue(fixture.worktrees.created.isEmpty)
        XCTAssertThrowsError(try fixture.runtime.authorization.admitWorktreeBinding(
            ["unaccounted"], target: target, scope: nested,
            census: .init(bound: [:], retainedTargetIDs: [], ownership: ownership), projector: projector
        )) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected inherited binding refusal: \(error)") }
        }
        let joining = UUID()
        fixture.provenance.add(joining, parent: nil, worktrees: ["joining-worktree"])
        XCTAssertEqual(DelegationSpawnAdmission.admit(
            creatorSessionID: caller, target: .unplacedSession(joining), scopes: fixture.runtime,
            administration: core, projector: projector
        ), .denied(.usageProofMissing), "Joining an existing worktree must still require ownership accounting")
        if !blocked {
            // Explicit ephemeral bootstrap proves that this process has no durable ownership to load.
            await ownership.bootstrapProduction(mode: .suppressed)
            guard case let .completed(created) = try await core.perform(request) else { return XCTFail("Ready empty accounting should admit one creation") }
            XCTAssertEqual(created.objectValue?["result"], .string("created"))
            XCTAssertEqual(fixture.worktrees.created.count, 1)
            guard case let .denied(exhausted, _) = try await core.perform(request) else { return XCTFail("The owned worktree must exhaust the quota") }
            XCTAssertEqual(exhausted, .guardrailExceeded(guardrail: .maxWorktrees, limit: 1, current: 1))
            XCTAssertEqual(fixture.worktrees.created.count, 1, "Unbound ownership must still consume the quota after readiness")
        }
    }

    func testWorktreeCreateRecordsOwnershipAndCountsTowardMaxWorktrees() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        let scope = try fixture.grant(overseer, guardrails: .init(maxWorktrees: 1))
        let created = try await fixture.value(
            .adminWorktreeCreate, caller: overseer, targets: [member], args: ["branch": .string("feature")]
        )
        XCTAssertEqual(created["result"], .string("created"))
        let record = try XCTUnwrap(fixture.ownership.record(worktreeID: "wt-1"))
        XCTAssertEqual(record.createdBySessionID, overseer)
        XCTAssertEqual(record.delegationScopeID, scope.id)
        XCTAssertNil(record.releasedAt)

        let second = try await fixture.value(.adminWorktreeCreate, caller: overseer, targets: [member])
        XCTAssertEqual(second["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(second["guardrail"], .string("max_worktrees"))
        XCTAssertEqual(fixture.worktrees.created.count, 1, "an unbound owned worktree still counts")
    }

    func testDeferredBindAppliesAtTheNextIdleBoundaryAndRespectsRevocation() async throws {
        let fixture = Fixture()
        let overseer = UUID(), busy = UUID(), revokedTarget = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(busy, parent: overseer)
        fixture.provenance.add(revokedTarget, parent: overseer)
        let scope = try fixture.grant(overseer)
        fixture.worktrees.idle[busy] = false

        let immediate = try await fixture.value(.adminWorktreeBind, caller: overseer, targets: [busy], args: ["worktree": .string("w1")])
        XCTAssertEqual(items(immediate)[busy.uuidString]?["code"], .string("target_busy"))

        let queued = try await fixture.value(
            .adminWorktreeBind, caller: overseer, targets: [busy],
            args: ["worktree": .string("w1"), "apply": .string("next_boundary")]
        )
        XCTAssertEqual(items(queued)[busy.uuidString]?["result"], .string("queued"))
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
        XCTAssertNotNil(fixture.worktreeHandler.pendingBinds[busy])
        fixture.worktrees.becomeIdle(busy)
        await fixture.worktreeHandler.settleDeferredBinds()
        XCTAssertEqual(fixture.worktrees.bindCalls.map(\.0), [busy])
        XCTAssertEqual(fixture.worktreeHandler.deferredOutcomes[busy], .applied(worktreeID: "w1"))

        fixture.worktrees.idle[revokedTarget] = false
        _ = try await fixture.value(
            .adminWorktreeBind, caller: overseer, targets: [revokedTarget],
            args: ["worktree": .string("w2"), "apply": .string("next_boundary")]
        )
        fixture.runtime.revoke(scopeID: scope.id)
        fixture.worktrees.becomeIdle(revokedTarget)
        await fixture.worktreeHandler.settleDeferredBinds()
        XCTAssertEqual(fixture.worktreeHandler.deferredOutcomes[revokedTarget], .revoked)
        XCTAssertEqual(fixture.worktrees.bindCalls.count, 1, "a revoked scope never applies a queued bind")
    }

    func testWorktreeReleaseRefusesBindingsChangedSinceCardOrInsideTransition() async throws {
        for duringTransition in [false, true] {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.bound[target] = [WorktreeHost.summary("approved")]
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-stale"
            ) else { return XCTFail("missing card") }
            XCTAssertEqual(card.items.first?.worktreeIDs, ["approved"])
            _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
            if duringTransition {
                fixture.worktrees.beforeWrite = { fixture.worktrees.bound[target] = [WorktreeHost.summary("replacement")] }
            } else {
                fixture.worktrees.bound[target] = [WorktreeHost.summary("replacement")]
            }
            let reply = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-stale", confirmation: card.id
            )
            XCTAssertTrue(codes(reply).contains("worktree_binding_changed"))
            XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["replacement"])
            XCTAssertNil(fixture.ownership.record(worktreeID: "replacement")?.releasedAt)
            XCTAssertNil(fixture.ownership.record(worktreeID: "approved")?.releasedAt)
            XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .approved)
        }
    }

    func testWorktreeReleaseKeepsOriginalApprovalForLaterBatchItems() async throws {
        let fixture = Fixture()
        let caller = UUID(), first = UUID(), second = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(first, parent: caller)
        fixture.provenance.add(second, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[first] = [WorktreeHost.summary("first")]
        fixture.worktrees.bound[second] = [WorktreeHost.summary("second-approved")]
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: caller, targets: [first, second], key: "release-batch"
        ) else { return XCTFail("missing card") }
        _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
        fixture.worktrees.beforeWrite = { fixture.worktrees.bound[second] = [WorktreeHost.summary("second-replacement")] }
        let reply = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [first, second], key: "release-batch", confirmation: card.id
        )
        XCTAssertEqual(fixture.worktrees.unbindCalls, [first])
        XCTAssertEqual(items(reply)[second.uuidString]?["code"], .string("worktree_binding_changed"))
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "first")?.releasedAt)
        XCTAssertNil(fixture.ownership.record(worktreeID: "second-replacement")?.releasedAt)
        XCTAssertEqual(fixture.worktrees.bound[second]?.map(\.worktreeID), ["second-replacement"])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed, "The committed first item makes this approval single-use")
    }

    func testWorktreeReleaseCardShowsAndReleasesOnlyExplicitSelection() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("selected"), WorktreeHost.summary("not-selected")]
        let args: [String: Value] = ["worktree_id": .string("selected")]
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: caller, targets: [target], args: args, key: "release-selected"
        ) else { return XCTFail("missing card") }
        XCTAssertEqual(card.items.first?.worktreeIDs, ["selected"])
        XCTAssertFalse(card.items.first?.effect.contains("not-selected") ?? true)
        _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("selected"), WorktreeHost.summary("new-unselected")]
        let reply = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [target], args: args, key: "release-selected", confirmation: card.id
        )
        XCTAssertEqual(items(reply)[target.uuidString]?["result"], .string("released"))
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["new-unselected"])
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "selected")?.releasedAt)
        XCTAssertNil(fixture.ownership.record(worktreeID: "new-unselected")?.releasedAt)
    }

    func testWhollyRefusedWorktreeReleaseKeepsApprovalForIdleRetry() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("approved")]
        fixture.worktrees.idle[target] = false
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: caller, targets: [target], key: "release-busy"
        ) else { return XCTFail("missing card") }
        _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
        let refused = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [target], key: "release-busy", confirmation: card.id
        )
        XCTAssertEqual(refused["result"], .string("not_applied"))
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .approved)
        XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
        fixture.worktrees.idle[target] = true
        let retry = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [target], key: "release-busy", confirmation: card.id
        )
        XCTAssertEqual(retry["result"], .string("applied"))
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed)
        XCTAssertEqual(fixture.worktrees.unbindCalls, [target])
    }

    func testCommittedReleaseWithFailedCompletionConsumesApprovalAndMarksStale() async throws {
        // A save failure, a post-save check, a run that started during the save, a late authority
        // check and cancellation all arrive after publication: none may read as a pre-commit refusal.
        let lateErrors: [any Error] = [
            SessionAdminHostError.invalid("test_persistence_failure"), SessionAdminHostError.notIdle,
            SessionAdminHostError.authorityEnded, CancellationError()
        ]
        for lateError in lateErrors {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-save-fails"
            ) else { return XCTFail("missing card") }
            _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
            fixture.worktrees.unbindErrorAfterPublication = lateError
            let reply = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-save-fails", confirmation: card.id
            )
            let label = "\(lateError)"
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), [], label)
            XCTAssertEqual(reply["result"], .string("partial"), label)
            XCTAssertEqual(reply[AgentSessionAdminRendering.committedChangesKey], .bool(true), label)
            let item = items(reply)[target.uuidString]
            XCTAssertEqual(item?["code"], .string("unbind_failed"), label)
            XCTAssertEqual(item?["subreason"], .string("completion_failed"), label)
            XCTAssertEqual(item?["worktree_ids"], .array([.string("w1")]), label)
            XCTAssertEqual(item?[AgentSessionAdminRendering.committedChangesKey], .bool(true), label)
            XCTAssertEqual(item?["retryable"], .bool(false), label)
            XCTAssertTrue(item?["detail"]?.stringValue?.contains("committed") ?? false, label)
            XCTAssertNotNil(fixture.ownership.record(worktreeID: "w1")?.releasedAt, "The committed release keeps its stale mark: \(label)")
            XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed, label)

            // Rebinding the same worktree must not revive the already-used approval.
            fixture.worktrees.unbindErrorAfterPublication = nil
            fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
            let replay = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-save-fails", confirmation: card.id
            )
            XCTAssertEqual(replay["result"], .string("denied"), label)
            XCTAssertEqual(fixture.worktrees.unbindCalls, [target], "A consumed approval cannot release W1 again: \(label)")
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["w1"], label)
        }
    }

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

    private func assertAgentFacingAdoptRepliesHideOutsideTitles(targetOrder: Int) async throws {
        typealias Organizing = SessionAdminOrganizingOperationTests
        let overseer = UUID(), adoptee = UUID(), child = UUID(), grandchild = UUID(), other = UUID(), workspace = UUID()
        let provenance = Provenance()
        let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        let organizer = Organizing.FakeOrganizer()
        let links = Organizing.FakeLinks()
        let tree: [(UUID, UUID?, DomainDelegationScopeTargetState, String)] = [
            (overseer, nil, .idle, "Overseer"), (adoptee, nil, .idle, "Research"),
            (child, adoptee, .running, "SecretWorker"), (grandchild, child, .idle, "SecretGrandchild"),
            (other, nil, .idle, "Other")
        ]
        let names = Names()
        for (id, parent, state, name) in tree {
            provenance.add(id, parent: parent, workspace: workspace, state: state)
            inventoryProvenance.add(id, parent: parent, workspace: workspace, state: state)
            organizer.add(id, workspace: workspace, name: name)
            names.map[id] = name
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
        var context = SessionAdminHandlerContext(scopes: runtime, projector: projector)
        context.displayName = { names.map[$0] }
        let host = StructureHost(provenance: provenance)
        frontDoor.register(SessionAdminRestructureHandler(context: context, host: host))
        let request = try runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: DomainDelegationScopeCapability.manageTreePreset, guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try runtime.approve(requestID: request.id).get()

        let window = WindowState()
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: window.windowID, workspaceID: workspace, tabID: callerTab, sessionID: overseer,
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let service = SessionAdminMCPToolService(
            captureRequestMetadata: { .init(connectionID: UUID(), clientName: "adopt-projection-test", windowID: window.windowID) },
            requireTargetWindow: { window },
            resolveObserverEndpoint: { _, _ in endpoint },
            scopes: { runtime },
            administration: { frontDoor }
        )
        var replies: [Value] = []
        func call(_ args: [String: Value]) async throws -> [String: Value] {
            let value = try await service.execute(args: args)
            replies.append(value)
            return try XCTUnwrap(value.objectValue)
        }

        let namedTargets = targetOrder == 0 ? [adoptee] : targetOrder == 1 ? [adoptee, child] : [child, adoptee]
        let targets = Value.array(namedTargets.map { .string($0.uuidString) })
        let preview = try await call(["op": .string("adopt"), "targets": targets, "preview": .bool(true)])
        XCTAssertEqual(preview["result"], .string("preview"))
        let pending = try await call(["op": .string("adopt"), "targets": targets, "idempotency_key": .string("adopt-1")])
        XCTAssertEqual(pending["result"], .string("pending_confirmation"))
        for reply in [preview, pending] {
            let rows = try XCTUnwrap(reply["items"]?.arrayValue?.compactMap(\.objectValue))
            XCTAssertEqual(rows.map { $0["session_id"] }, namedTargets.map { .string($0.uuidString) }, "only adoptees the caller named")
            XCTAssertEqual(rows.compactMap { $0["descendant_count"]?.intValue }.reduce(0, +), targetOrder == 0 ? 2 : 1)
            XCTAssertEqual(reply["total_session_count"], .int(3))
            XCTAssertEqual(reply["running_session_count"], .int(1))
        }
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let card = try XCTUnwrap(runtime.confirmations.confirmation(id: cardID, granteeSessionID: overseer))
        if targetOrder == 0 {
            XCTAssertEqual(card.items.map(\.sessionID), [adoptee, child, grandchild], "the user's card keeps the ordered subtree")
            XCTAssertEqual(card.items.map(\.title), ["Research", "SecretWorker (running)", "SecretGrandchild"])
        } else {
            XCTAssertEqual(Set(card.items.map(\.sessionID)), [adoptee, child, grandchild])
            XCTAssertEqual(Set(card.items.map(\.title)), ["Research", "SecretWorker (running)", "SecretGrandchild"])
        }
        if targetOrder == 1 {
            XCTAssertEqual(card.items.first { $0.sessionID == child }?.effect, "Moves with Research (descendant)")
        }
        _ = try await call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])

        // A mismatching repeat of an approved card reports approved adoptees only.
        let second = try await call(["op": .string("adopt"), "targets": targets, "idempotency_key": .string("adopt-2")])
        let secondID = try XCTUnwrap(second["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertNotNil(runtime.confirmations.approve(confirmationID: secondID))
        let mismatch = try await call([
            "op": .string("adopt"), "targets": .array([.string(adoptee.uuidString), .string(other.uuidString)]),
            "idempotency_key": .string("adopt-2"), "confirmation_id": .string(secondID.uuidString)
        ])
        XCTAssertEqual(mismatch["code"], .string("confirmation_mismatch"))
        XCTAssertEqual(mismatch["approved_session_ids"], .array(namedTargets.map { .string($0.uuidString) }))

        // Approve the complete subtree and assert successful effects, not merely a stored refusal.
        await frontDoor.approveAndApply(confirmationID: cardID, presentedTabID: callerTab, presentedSessionID: overseer)
        let applied = try await call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        let receipt = try XCTUnwrap(applied["applied_result"]?.objectValue)
        XCTAssertEqual(receipt["result"], .string(targetOrder == 1 ? "partial" : "applied"))
        XCTAssertEqual(receipt["changed_count"], .int(targetOrder == 2 ? 2 : 1))
        let outcomes = items(receipt)
        XCTAssertEqual(Set(outcomes.keys), Set(namedTargets.map(\.uuidString)))
        XCTAssertEqual(outcomes[adoptee.uuidString]?["result"], .string("moved"))
        if targetOrder == 1 {
            XCTAssertEqual(outcomes[child.uuidString]?["code"], .string("already_member"))
        } else if targetOrder == 2 {
            XCTAssertEqual(outcomes[child.uuidString]?["result"], .string("moved"))
        }
        XCTAssertEqual(host.placements.map(\.session), targetOrder == 2 ? [child, adoptee] : [adoptee])
        XCTAssertEqual(provenance.sessions[adoptee]?.effectiveOrganizationalParentID, overseer)
        XCTAssertEqual(provenance.sessions[child]?.effectiveOrganizationalParentID, targetOrder == 2 ? overseer : adoptee)
        XCTAssertEqual(provenance.sessions[grandchild]?.effectiveOrganizationalParentID, child)
        XCTAssertEqual(runtime.confirmations.confirmation(id: cardID, granteeSessionID: overseer)?.state, .consumed)
        let repeated = try await call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        XCTAssertEqual(repeated["applied_result"], applied["applied_result"])

        let rendered = replies.map { String(describing: $0) }.joined(separator: "\n")
        let hiddenIDs = [child, grandchild].filter { !namedTargets.contains($0) }.map(\.uuidString)
        for secret in hiddenIDs + ["Research", "SecretWorker", "SecretGrandchild"] {
            XCTAssertFalse(rendered.contains(secret), "agent-facing adopt replies must not reveal \(secret)")
        }
        XCTAssertTrue(rendered.contains(adoptee.uuidString))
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

// MARK: - Organizing operations (Lane B)

/// `session_admin` inventory, organize, release, batch cards, idempotency, CAS, and undo, driven over
/// MCP through the front door with in-memory backends.
@MainActor
final class SessionAdminOrganizingOperationTests: XCTestCase {
    typealias FakeProvenance = SessionAdminScopeLifecycleTests.FakeProvenance

    @MainActor
    final class FakeOrganizer: AgentSessionOrganizingReadBackend, AgentSessionOrganizingMetadataBackend, AgentSessionOrganizingLifecycleBackend {
        var states: [UUID: AgentSessionOrganizeState] = [:]
        var stopped: [UUID] = []
        /// Distinguishes cancellation admission from its terminal outcome in receipt regressions.
        var stopOutcomeOverride: AgentSessionRunStopOutcome?
        /// Every session whose stored state any write touched, in order.
        var written: [UUID] = []
        /// Archive calls; each re-checks authorization inside the stash's mutation context.
        var archiveAuthorizationChecks = 0
        /// Fail archive after the normal commit-time authority check, without changing stored state.
        var rejectedArchiveSessionIDs: Set<UUID> = []
        /// Models the production carrier rejecting a write while its mutation context is closed.
        var rejectedRenameSessionIDs: Set<UUID> = []
        var carrierTabs: [UUID: UUID] = [:]
        /// Run state of the same session in another window (production aggregates every window).
        var otherWindowRunStates: [UUID: DomainDelegationScopeTargetState] = [:]
        /// Runs inside each per-session stash, at its suspension point before the commit-time check.
        var onStashSuspension: (@MainActor (UUID) -> Void)?
        var beforeGroupOrderCommit: (@MainActor () async -> Void)?

        func add(
            _ id: UUID, workspace: UUID, name: String, pinned: Bool = false, pinnedOrder: Int? = nil,
            group: String? = nil, archived: Bool = false, run: DomainDelegationScopeTargetState = .idle
        ) {
            states[id] = AgentSessionOrganizeState(
                sessionID: id, workspaceID: workspace, tabID: carrierTabs[id] ?? UUID(), name: name, isArchived: archived,
                isPinned: pinned, pinnedOrder: pinnedOrder, sidebarGroup: group, sidebarGroupOrder: group == nil ? nil : 0,
                runState: run
            )
        }

        func state(of sessionID: UUID) -> AgentSessionOrganizeState? {
            states[sessionID]
        }

        func pinnedSessionOrder(workspaceID: UUID, applyingTabRanks ranks: [UUID: Int]) -> [UUID]? {
            func key(_ state: AgentSessionOrganizeState) -> (Int, Int, String) {
                (state.sidebarGroup == nil ? 0 : 1, ranks[state.tabID] ?? state.pinnedOrder ?? .max, state.sessionID.uuidString)
            }
            return states.values
                .filter { $0.workspaceID == workspaceID && $0.isPinned && !$0.isArchived }
                .sorted { key($0) < key($1) }
                .map(\.sessionID)
        }

        func groupEntries(workspaceID: UUID) -> [(sessionID: UUID, group: String, order: Int?)]? {
            states.values.compactMap { state in
                guard state.workspaceID == workspaceID, !state.isArchived, let group = state.sidebarGroup else { return nil }
                return (state.sessionID, group, state.sidebarGroupOrder)
            }
        }

        func rename(_ sessionID: UUID, to name: String) -> Bool {
            guard !rejectedRenameSessionIDs.contains(sessionID) else { return false }
            states[sessionID]?.name = name
            return true
        }

        func setPinned(_ pinned: Bool, sessionIDs: [UUID]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for id in sessionIDs where states[id]?.isPinned != pinned {
                states[id]?.isPinned = pinned
                if !pinned { states[id]?.pinnedOrder = nil }
                changed.insert(id)
            }
            return changed
        }

        func setPinnedRanks(_ ranks: [UUID: Int?]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for (id, rank) in ranks where states[id]?.isPinned == true && states[id]?.isArchived == false {
                guard states[id]?.pinnedOrder != rank else { continue }
                states[id]?.pinnedOrder = rank
                written.append(id)
                changed.insert(id)
            }
            return changed
        }

        func setGroup(_ group: String?, order: Int?, sessionIDs: [UUID]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for id in sessionIDs
                where states[id]?.sidebarGroup != group || states[id]?.sidebarGroupOrder != (group == nil ? nil : order)
            {
                if states[id]?.sidebarGroup != group { states[id]?.sidebarGroupItemOrder = nil }
                states[id]?.sidebarGroup = group
                states[id]?.sidebarGroupOrder = group == nil ? nil : order
                written.append(id)
                changed.insert(id)
            }
            return changed
        }

        func setGroups(_ groups: [UUID: (name: String?, order: Int?, itemOrder: Int?)]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for (id, group) in groups {
                changed.formUnion(setGroup(group.name, order: group.order, sessionIDs: [id]))
                states[id]?.sidebarGroupItemOrder = group.itemOrder
            }
            return changed
        }

        private func setGroupOrderValues(_ values: [UUID: Int?]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for (id, value) in values where states[id]?.sidebarGroup != nil && states[id]?.sidebarGroupOrder != value {
                states[id]?.sidebarGroupOrder = value
                written.append(id)
                changed.insert(id)
            }
            return changed
        }

        func commitGroupOrderValues(
            _ values: [UUID: Int?], workspaceID: UUID,
            expected: Set<AgentSessionGroupOrderEntry>, affectedSessionIDs: Set<UUID>,
            isAuthorized: @escaping @MainActor (UUID) -> Bool
        ) async -> AgentSessionGroupOrderWriteOutcome {
            await beforeGroupOrderCommit?()
            guard !Task.isCancelled, affectedSessionIDs.allSatisfy(isAuthorized) else {
                return .init(failure: "scope_no_longer_current")
            }
            let entries = groupEntries(workspaceID: workspaceID) ?? []
            guard Set(entries.map { AgentSessionGroupOrderEntry(sessionID: $0.sessionID, group: $0.group, order: $0.order) }) == expected
            else { return .init(failure: "group_state_changed") }
            return .init(changed: setGroupOrderValues(values))
        }

        func runState(of sessionID: UUID) -> DomainDelegationScopeTargetState {
            let observed = [states[sessionID]?.runState ?? .unknown, otherWindowRunStates[sessionID] ?? .idle]
            if observed.contains(.running) { return .running }
            return observed.contains(.unknown) ? .unknown : .idle
        }

        func archive(_ sessionIDs: [UUID], isAuthorized: @escaping @MainActor (UUID) -> Bool) async -> AgentSessionArchiveOutcome {
            var changed: Set<UUID> = []
            for id in sessionIDs where states[id]?.isArchived == false {
                // Like the real stash: a suspension (preflight), then the commit-time context check.
                onStashSuspension?(id)
                await Task.yield()
                archiveAuthorizationChecks += 1
                guard isAuthorized(id), !rejectedArchiveSessionIDs.contains(id) else { continue }
                states[id]?.isArchived = true
                changed.insert(id)
            }
            return .init(archived: changed)
        }

        func unarchive(
            _ sessionIDs: [UUID], isAuthorized: @escaping @MainActor (UUID) -> Bool
        ) async -> AgentSessionUnarchiveOutcome {
            var outcome = AgentSessionUnarchiveOutcome()
            for id in sessionIDs where states[id]?.isArchived == true && isAuthorized(id) {
                states[id]?.isArchived = false
                outcome.restored.insert(id)
            }
            return outcome
        }

        func stopRun(
            _ sessionID: UUID, isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> AgentSessionRunStopOutcome {
            guard isStillAuthorized() else {
                return AgentSessionRunStopOutcome(initiatedCancellation: false, stopped: false)
            }
            stopped.append(sessionID)
            states[sessionID]?.runState = .idle
            return stopOutcomeOverride ?? AgentSessionRunStopOutcome(initiatedCancellation: true, stopped: true)
        }
    }

    @MainActor
    final class FakeInventory: AgentSessionInventorySource {
        unowned let organizer: FakeOrganizer
        unowned let provenance: FakeProvenance
        unowned let links: FakeLinks
        var historyOnly: [DomainAgentSessionInventoryRecord] = []
        var idleDays: [UUID: Double] = [:]
        var creators: [UUID: UUID] = [:]
        var recordsComplete = true
        var endpointsComplete = true
        var omittedSessionIDs: Set<UUID> = []
        var unresolvedSessions: [UUID: String] = [:]
        var historyIssue: String?
        var unknownOrganizationSessionIDs: Set<UUID> = []
        var readCount = 0
        let now: Date

        init(organizer: FakeOrganizer, provenance: FakeProvenance, links: FakeLinks, now: Date) {
            self.organizer = organizer
            self.provenance = provenance
            self.links = links
            self.now = now
        }

        func snapshot() async -> DomainAgentSessionInventorySnapshot {
            readCount += 1
            let loaded = organizer.states.values.map { state in
                DomainAgentSessionInventoryRecord(
                    sessionID: state.sessionID, name: state.name, workspaceID: state.workspaceID, isLoaded: true,
                    organizationStateIsKnown: !unknownOrganizationSessionIDs.contains(state.sessionID),
                    isArchived: state.isArchived, isPinned: state.isPinned, pinnedOrder: state.pinnedOrder,
                    sidebarGroup: state.sidebarGroup, sidebarGroupOrder: state.sidebarGroupOrder,
                    runState: state.runState == .idle ? .idle : .running,
                    parentSessionID: provenance.sessions[state.sessionID]?.parentSessionID,
                    createdByOverseerSessionID: creators[state.sessionID],
                    lastActivityAt: now.addingTimeInterval(-(idleDays[state.sessionID] ?? 0) * 86400)
                )
            }
            let edges = DomainAgentSessionInventoryEdge.merge(
                live: links.live.map { ($0.observerSessionID, $0.targetSessionID, $0.linkID, $0.generation) },
                persisted: links.persisted.map { ($0.observerSessionID, $0.targetSessionID) }
            )
            return DomainAgentSessionInventorySnapshot(
                records: (loaded + historyOnly).filter { !omittedSessionIDs.contains($0.sessionID) },
                edges: edges, isComplete: endpointsComplete, recordsComplete: recordsComplete,
                unresolvedSessions: unresolvedSessions, historyIssue: historyIssue
            )
        }
    }

    @MainActor
    final class FakeLinks: AgentSessionLinkReleasing {
        var live: [DomainAgentSessionLinkInventoryItem] = []
        var persisted: [AgentSessionOversightIntent] = []
        var stoppedLinkIDs: [UUID] = []
        /// Links whose stop fails (and stays live), for partial-commit witnesses.
        var failingLinkIDs: Set<UUID> = []
        /// Runs after each stop completes (the stop's suspension), before the next step.
        var afterStop: (@MainActor (DomainAgentSessionLinkInventoryItem) -> Void)?

        func link(_ observer: UUID, _ target: UUID) {
            live.append(DomainAgentSessionLinkInventoryItem(
                linkID: UUID(), generation: 1, observerSessionID: observer, targetSessionID: target,
                displayName: nil, capabilities: [], createdAt: Date()
            ))
            persisted.append(AgentSessionOversightIntent(observerSessionID: observer, targetSessionID: target))
        }

        func oversightInventory() async -> (live: [DomainAgentSessionLinkInventoryItem], persisted: [AgentSessionOversightIntent]) {
            (live, persisted)
        }

        func stopLink(
            _ item: DomainAgentSessionLinkInventoryItem,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> AgentMonitorStopOutcome {
            guard isStillAuthorized() else { return .failed(message: "authority ended") }
            if failingLinkIDs.contains(item.linkID) { return .failed(message: "injected stop failure") }
            stoppedLinkIDs.append(item.linkID)
            live.removeAll { $0.linkID == item.linkID }
            persisted.removeAll { $0.observerSessionID == item.observerSessionID && $0.targetSessionID == item.targetSessionID }
            afterStop?(item)
            return .stopped
        }
    }

    /// Live tab → session bindings the front door re-reads when the user acts on a card.
    @MainActor
    final class FakeTabBindings {
        var sessions: [UUID: UUID] = [:]
    }

    @MainActor
    private final class Fixture {
        let window = WindowState()
        let tabBindings = FakeTabBindings()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let provenance = FakeProvenance()
        let organizer = FakeOrganizer()
        let links = FakeLinks()
        let inventory: FakeInventory
        let core: AgentSessionAdministrationCore
        let frontDoor: AgentSessionAdministrationFrontDoor
        let overseer = UUID()
        let workspace = UUID()
        let tab = UUID()
        let now = Date()

        var physicalObserverEndpoint: (@MainActor () -> DomainAgentSessionLinkEndpointIdentity?)?

        init(liveBoundSessionOverride: (@MainActor (UUID) -> UUID?)? = nil) {
            let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
            inventory = FakeInventory(organizer: organizer, provenance: provenance, links: links, now: now)
            let tabBindings = tabBindings
            frontDoor = AgentSessionAdministrationFrontDoor(
                core: core, scopes: runtime, projector: projector, inventory: inventory,
                liveBoundSession: liveBoundSessionOverride ?? { tabBindings.sessions[$0] }
            )
            tabBindings.sessions[tab] = overseer
            frontDoor.registerOrganizingHandlers(backend: organizer, links: links)
            provenance.add(overseer, parent: nil, workspace: workspace)
            organizer.carrierTabs[overseer] = tab
            organizer.add(overseer, workspace: workspace, name: "Overseer")
        }

        /// A member session of the overseer's tree.
        @discardableResult
        func member(
            _ name: String, pinned: Bool = false, pinnedOrder: Int? = nil, group: String? = nil,
            archived: Bool = false, run: DomainDelegationScopeTargetState = .idle, parent: UUID? = nil
        ) -> UUID {
            let id = UUID()
            provenance.add(id, parent: parent ?? overseer, workspace: workspace, state: run)
            organizer.add(
                id,
                workspace: workspace,
                name: name,
                pinned: pinned,
                pinnedOrder: pinnedOrder,
                group: group,
                archived: archived,
                run: run
            )
            return id
        }

        func outsider(_ name: String) -> UUID {
            let id = UUID()
            provenance.add(id, parent: UUID(), workspace: workspace)
            organizer.add(id, workspace: workspace, name: name)
            return id
        }

        @discardableResult
        func grant(
            _ capabilities: Set<DomainDelegationScopeCapability> = DomainDelegationScopeCapability.manageTreePreset,
            threshold: Int = 25
        ) throws -> DomainDelegationScopeRecord {
            let request = try runtime.requestScope(
                requesterSessionID: overseer, requesterTabID: tab, kind: .tree(rootSessionID: overseer),
                capabilities: capabilities, guardrails: .init(bulkConfirmationThreshold: threshold),
                reason: nil, idempotencyKey: nil
            ).get()
            return try runtime.approve(requestID: request.id).get()
        }

        func call(_ args: [String: Value]) async throws -> [String: Value] {
            let service = SessionAdminMCPToolService(
                captureRequestMetadata: { .init(connectionID: UUID(), clientName: "organize-test", windowID: self.window.windowID) },
                requireTargetWindow: { self.window },
                resolveObserverEndpoint: { _, _ in
                    if let physical = self.physicalObserverEndpoint { return physical() }
                    return DomainAgentSessionLinkEndpointIdentity(
                        windowID: self.window.windowID, workspaceID: self.workspace, tabID: self.tab,
                        sessionID: self.overseer, persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
                    )
                },
                scopes: { self.runtime },
                administration: { self.frontDoor },
                isToolEnabled: { true }
            )
            let value = try await service.execute(args: args)
            return try XCTUnwrap(value.objectValue)
        }

        /// The user approves the card on the tab that still shows the requesting overseer.
        func approveAndApply(_ cardID: UUID) async {
            await frontDoor.approveAndApply(confirmationID: cardID, presentedTabID: tab, presentedSessionID: overseer)
        }
    }

    private func ids(_ values: [UUID]) -> Value {
        .array(values.map { .string($0.uuidString) })
    }

    private func items(_ reply: [String: Value]) -> [String: String] {
        var result: [String: String] = [:]
        for item in reply["items"]?.arrayValue ?? [] {
            if let object = item.objectValue, let id = object["session_id"]?.stringValue {
                result[id] = object["status"]?.stringValue
            }
        }
        return result
    }

    // MARK: - Authority

    func testReleasePreviewRequiresNoMetadataWriteAccess() throws {
        let fixture = Fixture()
        let session = fixture.member("Deploy")
        let backend: any AgentSessionOrganizingReadBackend & AgentSessionOrganizingLifecycleBackend = fixture.organizer
        let handler = AgentSessionReleaseOperationHandler(
            backend: backend, links: fixture.links,
            isLeaseCurrent: { _ in false }, isMember: { _, _ in false }, holdsControl: { _ in false }
        )
        let request = AgentSessionAdministrationRequest(
            operation: .adminRelease, caller: .agentSession(fixture.overseer), targetSessionIDs: [session]
        )
        let preview = try handler.confirmationItems(for: request, scope: fixture.grant())
        XCTAssertEqual(preview.map(\.sessionID), [session])
        XCTAssertEqual(preview.map(\.title), ["Deploy"])
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertTrue(fixture.organizer.stopped.isEmpty)
    }

    func testSetPinActsOnMembersAndDeniesOutsidersAndMissingCapability() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let outsider = fixture.outsider("X")
        try fixture.grant([.observe, .organize])

        let reply = try await fixture.call(["op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true)])
        XCTAssertEqual(reply["result"], .string("applied"))
        XCTAssertEqual(items(reply)[a.uuidString], "changed")
        XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
        XCTAssertNotNil(reply["undo_token"])

        do {
            _ = try await fixture.call(["op": .string("set_pin"), "targets": ids([a, outsider]), "pinned": .bool(false)])
            XCTFail("an outsider is refused with the uniform denial")
        } catch {
            XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true, "a refused batch changes nothing")
        }

        let observeOnly = Fixture()
        let b = observeOnly.member("B")
        try observeOnly.grant([.observe])
        let denied = try await observeOnly.call(["op": .string("rename"), "session_id": .string(b.uuidString), "name": .string("n")])
        XCTAssertEqual(denied["code"], .string("scope_capability_missing"))
        XCTAssertEqual(denied["capability"], .string("organize"))
        XCTAssertEqual(observeOnly.organizer.states[b]?.name, "B")
    }

    // MARK: - Inherent self-rename

    func testUnscopedSelfRenameUsesExactCallerAcrossAuthorityStates() async throws {
        for mode in ["none", "observe", "organize", "full"] {
            let fixture = Fixture()
            switch mode {
            case "observe": _ = try fixture.grant([.observe])
            case "organize": _ = try fixture.grant([.observe, .organize])
            case "full":
                fixture.runtime.isGlobalAutoApproveEnabled = { true }
                _ = fixture.runtime.ensureGlobalAutoApproveScope(for: fixture.overseer)
            default: break
            }
            let name = "Self \(mode)"
            let reply = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "name": .string(name)
            ])
            XCTAssertEqual(reply["result"], .string("applied"), mode)
            XCTAssertEqual(reply["changed_count"], .int(1), mode)
            XCTAssertEqual(items(reply)[fixture.overseer.uuidString], "changed", mode)
            XCTAssertNil(reply["undo_token"], "inherent rename is not scope-generation-bound: \(mode)")
            XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, name, mode)
        }
    }

    func testUnscopedSelfRenameAcceptsOwnUUIDCaseInsensitively() async throws {
        let fixture = Fixture()
        let reply = try await fixture.call([
            "op": .string("rename"),
            "session_id": .string(fixture.overseer.uuidString.lowercased()),
            "name": .string("Lowercase identity")
        ])
        XCTAssertEqual(reply["result"], .string("applied"))
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Lowercase identity")
    }

    func testUnscopedSelfRenamePreviewAndValidationHaveNoSideEffects() async throws {
        let fixture = Fixture()
        let preview = try await fixture.call([
            "op": .string("rename"), "session_id": .string("self"), "name": .string("Previewed"),
            "preview": .bool(true)
        ])
        XCTAssertEqual(preview["result"], .string("preview"))
        XCTAssertEqual(preview["item_count"], .int(1))
        XCTAssertEqual(preview["requires_confirmation"], .bool(false))
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Overseer")

        for name in [nil, "", "   \n\t  "] {
            var args: [String: Value] = ["op": .string("rename"), "session_id": .string("self")]
            if let name { args["name"] = .string(name) }
            do {
                _ = try await fixture.call(args)
                XCTFail("missing/empty rename name must fail")
            } catch {
                XCTAssertTrue(String(describing: error).contains("rename requires a non-empty name"), "\(error)")
            }
        }
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Overseer")
    }

    func testSelfRenamePreviewReportsUnchangedAndSkippedItems() async throws {
        let fixture = Fixture()
        let caller = fixture.overseer
        for reason in [nil, "archived", "workspace_not_loaded"] {
            if reason == "archived" {
                fixture.organizer.add(caller, workspace: fixture.workspace, name: "Archived", archived: true)
            } else if reason == "workspace_not_loaded" {
                fixture.organizer.states.removeValue(forKey: caller)
            }
            let before = fixture.organizer.states[caller]?.name
            let reply = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "name": .string("Overseer"), "preview": .bool(true)
            ])
            XCTAssertEqual(reply["result"], .string("preview"))
            let item = try XCTUnwrap(reply["items"]?.arrayValue?.single?.objectValue)
            XCTAssertEqual(item["status"], .string(reason == nil ? "unchanged" : "skipped"))
            XCTAssertEqual(item["reason"], reason.map(Value.string))
            XCTAssertEqual(fixture.organizer.states[caller]?.name, before)
        }
    }

    func testUnscopedSelfRenameFailsClosedForWorkspaceAndMutationState() async throws {
        let fixture = Fixture()
        let caller = fixture.overseer
        let args: [String: Value] = ["op": .string("rename"), "session_id": .string("self"), "name": .string("Renamed")]

        fixture.organizer.states.removeValue(forKey: caller)
        let unloaded = try await fixture.call(args)
        let unloadedItem = try XCTUnwrap(unloaded["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(unloadedItem["status"], .string("skipped"))
        XCTAssertEqual(unloadedItem["reason"], .string("workspace_not_loaded"))

        fixture.organizer.add(caller, workspace: fixture.workspace, name: "Original", archived: true)
        let archived = try await fixture.call(args)
        let archivedItem = try XCTUnwrap(archived["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(archivedItem["status"], .string("skipped"))
        XCTAssertEqual(archivedItem["reason"], .string("archived"))

        fixture.organizer.add(caller, workspace: fixture.workspace, name: "Original")
        fixture.organizer.rejectedRenameSessionIDs = [caller]
        let rejected = try await fixture.call(args)
        let rejectedItem = try XCTUnwrap(rejected["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(rejectedItem["status"], .string("failed"))
        XCTAssertEqual(rejectedItem["reason"], .string("mutation_rejected"))
        XCTAssertEqual(fixture.organizer.states[caller]?.name, "Original")
    }

    func testUnscopedSelfRenameRejectsAStaleCallerTab() async throws {
        let fixture = Fixture()
        let caller = fixture.overseer
        fixture.organizer.carrierTabs[caller] = UUID()
        fixture.organizer.add(caller, workspace: fixture.workspace, name: "Moved")
        for preview in [true, false] {
            let reply = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "name": .string("New"),
                "preview": .bool(preview)
            ])
            let row = try XCTUnwrap(reply["items"]?.arrayValue?.single?.objectValue)
            XCTAssertEqual(row["reason"], .string("session_moved"))
            if preview { XCTAssertEqual(row["title"], .string(caller.uuidString)) }
            XCTAssertEqual(fixture.organizer.states[caller]?.name, "Moved")
        }
    }

    func testUnscopedSelfRenameIdempotencyReplaysAndConflicts() async throws {
        let fixture = Fixture()
        let args: [String: Value] = [
            "op": .string("rename"), "session_id": .string("self"), "name": .string("Once"),
            "idempotency_key": .string("self-rename-1")
        ]
        let first = try await fixture.call(args)
        XCTAssertEqual(first["result"], .string("applied"))
        fixture.organizer.states[fixture.overseer]?.name = "User edit"
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "User edit")
        var conflict = args
        conflict["name"] = .string("Different")
        let conflictReply = try await fixture.call(conflict)
        XCTAssertEqual(conflictReply["result"], .string("idempotency_conflict"))
    }

    func testSelfRenameSelectorsStayExplicitAndNeverBypassScopeValidation() async throws {
        let fixture = Fixture()
        let original = fixture.organizer.states[fixture.overseer]?.name

        do {
            _ = try await fixture.call(["op": .string("rename"), "name": .string("Implicit")])
            XCTFail("rename without a target must fail fast")
        } catch {
            XCTAssertTrue(String(describing: error).contains("session_id"), "\(error)")
            XCTAssertTrue(String(describing: error).contains("set_status"), "\(error)")
        }
        for op in ["get", "archive"] {
            do {
                _ = try await fixture.call(["op": .string(op), "session_id": .string("self")])
                XCTFail("self is rename-only")
            } catch {
                XCTAssertTrue(String(describing: error).contains("session_id"), "\(error)")
            }
        }
        do {
            _ = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "filter": .object([:]), "name": .string("X")
            ])
            XCTFail("session_id and filter remain exclusive")
        } catch {
            XCTAssertTrue(String(describing: error).contains("not both"), "\(error)")
        }

        let targetArray = try await fixture.call([
            "op": .string("rename"), "targets": ids([fixture.overseer]), "name": .string("Array")
        ])
        XCTAssertEqual(targetArray["result"], .string("denied"), "targets never activates the inherent self path")
        let other = try await fixture.call([
            "op": .string("rename"), "session_id": .string(fixture.member("Other").uuidString), "name": .string("Other")
        ])
        XCTAssertEqual(other["result"], .string("denied"), "another session never activates the inherent self path")
        let unknownScope = try await fixture.call([
            "op": .string("rename"), "session_id": .string("self"), "scope_id": .string(UUID().uuidString),
            "name": .string("Scoped")
        ])
        XCTAssertEqual(unknownScope["result"], .string("denied"), "explicit scope identity is still validated normally")
        do {
            _ = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "scope_id": .string("not-a-uuid"),
                "name": .string("Scoped")
            ])
            XCTFail("malformed explicit scope identity must fail closed")
        } catch {
            XCTAssertTrue(String(describing: error).contains("scope_id"), "\(error)")
        }
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, original)
    }

    func testInherentSelfRenameNeverAdmitsAnAdministrativePrincipal() async throws {
        let fixture = Fixture()
        let outcome = try await fixture.frontDoor.perform(.init(
            operation: .adminRename,
            caller: .administrativePrincipal,
            targetSessionIDs: [fixture.overseer],
            arguments: ["name": .string("Forbidden")]
        ))
        guard case .denied(.callerNotAgentSession, _) = outcome else {
            return XCTFail("administrative caller must stay on the core denial path: \(outcome)")
        }
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Overseer")
    }

    // MARK: - Idempotency

    func testIdempotencyKeyReplaysTheFirstResultAndConflictsOnDifferentArguments() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("rename"), "session_id": .string(a.uuidString), "name": .string("First"),
            "idempotency_key": .string("rename-1")
        ]
        let first = try await fixture.call(args)
        XCTAssertEqual(items(first)[a.uuidString], "changed")
        fixture.organizer.states[a]?.name = "Changed by user"
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(replay["undo_token"], first["undo_token"])
        XCTAssertEqual(fixture.organizer.states[a]?.name, "Changed by user", "a replay re-applies nothing")

        var different = args
        different["name"] = .string("Second")
        let conflict = try await fixture.call(different)
        XCTAssertEqual(conflict["result"], .string("idempotency_conflict"))
    }

    // MARK: - CAS

    func testReorderPinsSwapsDisplayedSlotsWithoutMovingUnrelatedPins() async throws {
        let fixture = Fixture()
        let grouped = fixture.member("Grouped", pinned: true, pinnedOrder: 0, group: "Team")
        let outsider = fixture.outsider("Outside")
        fixture.organizer.states[outsider]?.isPinned = true
        fixture.organizer.states[outsider]?.pinnedOrder = 1
        let first = fixture.member("First", pinned: true, pinnedOrder: 2)
        let second = fixture.member("Second", pinned: true, pinnedOrder: 3)
        try fixture.grant()

        let order = [second, first, grouped]
        let result = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids(order), "expected_order": ids([first, second, grouped])
        ])
        XCTAssertEqual(result["result"], .string("applied"))
        XCTAssertEqual(result["pinned_order"], ids(order))
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), [outsider] + order)
        XCTAssertEqual(Set(fixture.organizer.written), [first, second])
    }

    func testReorderPinsRejectsGroupBoundaryBeforeChangingAnyRank() async throws {
        let fixture = Fixture()
        let first = fixture.member("First", pinned: true, pinnedOrder: 0)
        let grouped = fixture.member("Grouped", pinned: true, pinnedOrder: 1, group: "Team")
        try fixture.grant()

        do {
            _ = try await fixture.call([
                "op": .string("reorder_pins"), "order": ids([grouped, first]), "expected_order": ids([first, grouped])
            ])
            XCTFail("The requested order cannot be displayed")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("groups or threads") == true)
        }
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertEqual(fixture.organizer.states[first]?.pinnedOrder, 0)
        XCTAssertEqual(fixture.organizer.states[grouped]?.pinnedOrder, 1)
    }

    func testReorderPinsIsCompareAndSwapAndKeepsOtherPinsInPlace() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", pinned: true, pinnedOrder: 0)
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.isPinned = true
        fixture.organizer.states[x]?.pinnedOrder = 1
        let b = fixture.member("B", pinned: true, pinnedOrder: 2)
        try fixture.grant()

        let stale = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids([b, a]), "expected_order": ids([b, a])
        ])
        XCTAssertEqual(stale["result"], .string("order_conflict"))
        XCTAssertEqual(stale["current_order"], ids([a, b]))
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), [a, x, b])
        let applied = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids([b, a]), "expected_order": ids([a, b])
        ])
        XCTAssertEqual(applied["result"], .string("applied"))
        XCTAssertEqual(
            fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace),
            [b, x, a],
            "the outsider keeps its slot"
        )
        XCTAssertFalse(fixture.organizer.written.contains(x), "the outsider's rank is never written")

        let token = try XCTUnwrap(applied["undo_token"]?.stringValue)
        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("undone"))
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), [a, x, b])
        XCTAssertFalse(fixture.organizer.written.contains(x), "undo never writes the outsider either")
    }

    func testReorderGroupsRefusesRankCollisionWithUnnamedGroupWithoutWrites() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "A")
        let b = fixture.outsider("B")
        let z = fixture.member("Z", group: "Z")
        fixture.organizer.states[a]?.sidebarGroupOrder = 0
        fixture.organizer.states[b]?.sidebarGroup = "B"
        fixture.organizer.states[b]?.sidebarGroupOrder = 0
        fixture.organizer.states[z]?.sidebarGroupOrder = 1
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Z"), .string("A")]), "expected_order": .array([.string("A"), .string("Z")])
        ])
        XCTAssertEqual(reply["code"], .string("group_rank_collision"))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[z]?.sidebarGroupOrder, 1)
        XCTAssertNil(reply["undo_token"])
    }

    func testReorderGroupsCASOverEveryMemberOfTheNamedGroups() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Alpha")])
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(b.uuidString), "group": .string("Beta")])
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 1, "a new group is appended")

        let conflict = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]),
            "expected_order": .array([.string("Beta"), .string("Alpha")])
        ])
        XCTAssertEqual(conflict["result"], .string("order_conflict"))
        for key in ["code", "subreason", "detail", "next_call", "retryable"] {
            XCTAssertNotNil(conflict[key], key)
        }
        XCTAssertEqual(conflict["retryable"], .bool(false))
        let applied = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]),
            "expected_order": .array([.string("Alpha"), .string("Beta")])
        ])
        XCTAssertEqual(applied["group_order"], .array([.string("Beta"), .string("Alpha")]))
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 1)

        // A group that also holds a session outside the scope is refused without naming it.
        let outsider = fixture.outsider("X")
        fixture.organizer.states[outsider]?.sidebarGroup = "Alpha"
        fixture.organizer.states[outsider]?.sidebarGroupOrder = 1
        let shared = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Alpha"), .string("Beta")]),
            "expected_order": .array([.string("Beta"), .string("Alpha")])
        ])
        XCTAssertEqual(shared["result"], .string("groups_outside_scope"))
        XCTAssertFalse(String(describing: shared).contains(outsider.uuidString))
        XCTAssertEqual(fixture.organizer.states[outsider]?.sidebarGroupOrder, 1)
    }

    func testReplicatedMutationRefusalRequiresAuthorizedTargetBeforeDisclosingWriterConflict() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        OverseerGlobalAutoApprove.isEnabled = { false }
        let fixture = Fixture()
        let member = fixture.member("Member")
        let outsider = fixture.outsider("Private")
        let unknown = UUID()
        for id in [member, outsider, unknown] {
            fixture.provenance.resolutionStates[id] = .replicated
        }
        let noGrant = try await fixture.call([
            "op": .string("rename"), "session_id": .string(member.uuidString), "name": .string("Changed")
        ])
        XCTAssertNotEqual(noGrant["code"], .string("mutation_owner_unavailable"))
        try fixture.grant([.observe, .organize])
        for id in [outsider, unknown] {
            do {
                let refused = try await fixture.call([
                    "op": .string("rename"), "session_id": .string(id.uuidString), "name": .string("Changed")
                ])
                XCTAssertNotEqual(refused["code"], .string("mutation_owner_unavailable"))
            } catch {
                XCTAssertFalse(String(describing: error).contains("mutation_owner_unavailable"))
                XCTAssertFalse(String(describing: error).contains("Private"))
            }
        }
        let refused = try await fixture.call([
            "op": .string("rename"), "session_id": .string(member.uuidString), "name": .string("Changed")
        ])
        XCTAssertEqual(refused["code"], .string("mutation_owner_unavailable"))
        XCTAssertEqual(refused["subreason"], .string("replicated_binding"))
        XCTAssertEqual(refused["retryable"], .bool(false))
        XCTAssertNil(refused["next_call"])
        XCTAssertEqual(fixture.organizer.states[member]?.name, "Member")
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsRechecksAuthorityAndCapturedOrderAfterCommitSuspension() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        OverseerGlobalAutoApprove.isEnabled = { false }
        for change in ["revoke", "rank"] {
            let fixture = Fixture()
            let a = fixture.member("A", group: "Alpha")
            let b = fixture.member("B", group: "Beta")
            fixture.organizer.states[a]?.sidebarGroupOrder = 0
            fixture.organizer.states[b]?.sidebarGroupOrder = 1
            let scope = try fixture.grant([.observe, .organize])
            fixture.organizer.beforeGroupOrderCommit = {
                await Task.yield()
                if change == "revoke" { fixture.runtime.revoke(scopeID: scope.id) }
                else { fixture.organizer.states[a]?.sidebarGroupOrder = 9 }
            }
            let reply = try await fixture.call([
                "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
                "order": .array([.string("Beta"), .string("Alpha")]),
                "expected_order": .array([.string("Alpha"), .string("Beta")])
            ])
            XCTAssertEqual(reply["changed_count"], .int(0), change)
            XCTAssertTrue(fixture.organizer.written.isEmpty, change)
            XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 1, change)
            XCTAssertNil(reply["undo_token"], change)
            let reasons = reply["items"]?.arrayValue?.compactMap { $0.objectValue?["reason"]?.stringValue } ?? []
            XCTAssertEqual(Set(reasons), [change == "revoke" ? "scope_no_longer_current" : "group_state_changed"])
            if change == "rank" { XCTAssertNil(reply["next_call"], "A changed workspace is not repaired by requesting scope") }
        }
    }

    func testReorderGroupsMissingOrderReturnsExecutableAuthorizedRecovery() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let b = fixture.member("B", group: "Beta")
        fixture.organizer.states[a]?.sidebarGroupOrder = nil
        fixture.organizer.states[b]?.sidebarGroupOrder = nil
        let scope = try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "idempotency_key": .string("incomplete")
        ])
        XCTAssertEqual(reply["result"], .string("order_required"))
        XCTAssertEqual(reply["current_groups"], .array([.string("Alpha"), .string("Beta")]))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        let next = try XCTUnwrap(reply["next_call"]?.objectValue)
        XCTAssertEqual(next["tool"], .string("session_admin"))
        let arguments = try XCTUnwrap(next["arguments"]?.objectValue)
        XCTAssertEqual(arguments["scope_id"], .string(scope.id.uuidString))
        XCTAssertEqual(arguments["expected_order"], reply["current_order"])
        XCTAssertEqual(arguments["order"], reply["current_order"])
        XCTAssertNotEqual(arguments["idempotency_key"], .string("incomplete"))
        XCTAssertNil(arguments["targets"], "derived carriers must be rederived at submission")
        XCTAssertNil(arguments["confirmation_id"])
        let unchanged = try await fixture.call(arguments)
        XCTAssertEqual(unchanged["result"], .string("applied"))
        XCTAssertEqual(unchanged["state_satisfied"], .bool(true))
        XCTAssertEqual(unchanged["changed_count"], .int(0))
        XCTAssertEqual(unchanged["group_order"], reply["current_order"])
        XCTAssertEqual(items(unchanged), [a.uuidString: "unchanged", b.uuidString: "unchanged"])
        XCTAssertNil(unchanged["code"])
        XCTAssertNil(unchanged["next_call"])
        XCTAssertNil(unchanged["undo_token"])
        XCTAssertTrue(fixture.organizer.written.isEmpty, "an identity permutation must not materialize ranks")
        XCTAssertNil(fixture.organizer.states[a]?.sidebarGroupOrder)
        XCTAssertNil(fixture.organizer.states[b]?.sidebarGroupOrder)

        let repeated = try await fixture.call(arguments)
        XCTAssertEqual(repeated["result"], .string("applied"))
        XCTAssertEqual(repeated["changed_count"], .int(0))
        XCTAssertNil(repeated["idempotent_replay"], "A satisfied order must be revalidated while no changes were committed")
        fixture.organizer.states[a]?.sidebarGroupOrder = 1
        fixture.organizer.states[b]?.sidebarGroupOrder = 0
        let stale = try await fixture.call(arguments)
        XCTAssertEqual(stale["result"], .string("order_conflict"))
        XCTAssertNil(stale["state_satisfied"])
        XCTAssertNil(stale["idempotent_replay"])
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 1)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
    }

    func testSatisfiedGroupOrderDoesNotHideUnloadedRequestedTarget() async throws {
        let fixture = Fixture()
        let member = fixture.member("Member", group: "Alpha")
        let unloaded = UUID()
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: unloaded, name: "Unloaded", workspaceID: fixture.workspace, isLoaded: false,
            parentSessionID: fixture.overseer, lastActivityAt: fixture.now
        )]
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "targets": ids([member, unloaded]),
            "order": .array([.string("Alpha")]), "expected_order": .array([.string("Alpha")])
        ])
        XCTAssertEqual(reply["result"], .string("not_applied"))
        XCTAssertEqual(reply["changed_count"], .int(0))
        XCTAssertEqual(items(reply), [member.uuidString: "unchanged", unloaded.uuidString: "skipped"])
        XCTAssertEqual(reply["code"], .string("workspace_not_loaded"))
        XCTAssertNil(reply["state_satisfied"])
        XCTAssertNil(reply["undo_token"])
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsMissingExpectedOrderUsesRelativeOrderAndStillChecksCAS() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.sidebarGroup = "Other"
        fixture.organizer.states[x]?.sidebarGroupOrder = 1
        let b = fixture.member("B", group: "Beta")
        fixture.organizer.states[a]?.sidebarGroupOrder = 0
        fixture.organizer.states[b]?.sidebarGroupOrder = 2
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")])
        ])
        XCTAssertEqual(reply["current_order"], .array([.string("Alpha"), .string("Beta")]))
        let arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        let applied = try await fixture.call(arguments)
        XCTAssertEqual(applied["result"], .string("applied"))
        XCTAssertEqual(applied["group_order"], .array([.string("Beta"), .string("Alpha")]))
        XCTAssertFalse(fixture.organizer.written.contains(x))
        fixture.organizer.written.removeAll()
        var staleArguments = arguments
        staleArguments["idempotency_key"] = .string("fresh-stale-expectation")
        let stale = try await fixture.call(staleArguments)
        XCTAssertEqual(stale["result"], .string("order_conflict"))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertNil(stale["undo_token"])
    }

    func testReorderGroupsRecoveryWithExplicitTargetAndMalformedArguments() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        try fixture.grant()
        let input: [String: Value] = [
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "session_id": .string(a.uuidString)
        ]
        let reply = try await fixture.call(input)
        var arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(arguments["session_id"], input["session_id"])
        let unchanged = try await fixture.call(arguments)
        XCTAssertEqual(unchanged["result"], .string("applied"))
        XCTAssertEqual(unchanged["state_satisfied"], .bool(true))
        XCTAssertEqual(unchanged["changed_count"], .int(0))
        for malformed: Value in [.null, .string("Alpha"), .array([.int(1)])] {
            arguments = input
            arguments["expected_order"] = malformed
            do {
                _ = try await fixture.call(arguments)
                XCTFail("A malformed expectation must not become recovery")
            } catch {
                XCTAssertTrue(fixture.organizer.written.isEmpty)
            }
        }
        arguments = input
        arguments["order"] = .array([.string("Alpha"), .string("Alpha")])
        let invalid = try await fixture.call(arguments)
        XCTAssertEqual(invalid["result"], .string("invalid_order"))
        XCTAssertEqual(invalid["subreason"], .string("order_set_mismatch"))
    }

    func testReorderGroupsRecoveryDoesNotDiscloseOutsideScopeGroups() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let outsider = fixture.outsider("X")
        fixture.organizer.states[outsider]?.sidebarGroup = "Private"
        try fixture.grant()
        for explicit in [false, true] {
            var input: [String: Value] = [
                "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
                "preview": .bool(true)
            ]
            if explicit { input["session_id"] = .string(a.uuidString) }
            let reply = try await fixture.call(input)
            XCTAssertNil(reply["current_groups"])
            XCTAssertFalse(String(describing: reply).contains("Private"))
            XCTAssertFalse(String(describing: reply).contains(outsider.uuidString))
        }
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsRecoveryRequiresObserveForDiscovery() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        try fixture.grant([.organize])
        for explicit in [false, true] {
            var arguments: [String: Value] = [
                "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString)
            ]
            if explicit { arguments["session_id"] = .string(a.uuidString) }
            let denied = try await fixture.call(arguments)
            XCTAssertEqual(denied["result"], .string("denied"))
            XCTAssertEqual(denied["capability"], .string("observe"))
            XCTAssertNil(denied["current_groups"])
            XCTAssertFalse(String(describing: denied).contains("Alpha"))
        }
        let denied = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Unknown")]), "expected_order": .array([.string("Unknown")])
        ])
        XCTAssertEqual(denied["result"], .string("denied"))
        XCTAssertEqual(denied["capability"], .string("observe"))
        XCTAssertNil(denied["current_groups"])
        XCTAssertFalse(String(describing: denied).contains("Alpha"))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsEmptyRecoveryValidatesExpectations() async throws {
        let fixture = Fixture()
        try fixture.grant()
        let input: [String: Value] = [
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString)
        ]
        let reply = try await fixture.call(input)
        XCTAssertEqual(reply["result"], .string("order_required"))
        let arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        let empty = try await fixture.call(arguments)
        XCTAssertEqual(empty["result"], .string("no_matching_sessions"))
        for explicitOrder in [false, true] {
            for malformed: Value in [.null, .string("Alpha"), .array([.int(1)])] {
                var invalid = input
                if explicitOrder { invalid["order"] = .array([]) }
                invalid["expected_order"] = malformed
                do {
                    _ = try await fixture.call(invalid)
                    XCTFail("Empty selection must not bypass argument validation")
                } catch {
                    XCTAssertTrue(fixture.organizer.written.isEmpty)
                }
            }
            var mismatch = input
            if explicitOrder { mismatch["order"] = .array([]) }
            mismatch["expected_order"] = .array([.string("Gone")])
            let invalid = try await fixture.call(mismatch)
            XCTAssertEqual(invalid["result"], .string("invalid_order"))
            XCTAssertEqual(invalid["subreason"], .string("order_set_mismatch"))
        }
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsRecoveryPreservesPreviewAndRequiresApproval() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let b = fixture.member("B", group: "Beta")
        fixture.organizer.states[a]?.sidebarGroupOrder = 0
        fixture.organizer.states[b]?.sidebarGroupOrder = 1
        try fixture.grant(threshold: 1)
        let input: [String: Value] = [
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]), "preview": .bool(true)
        ]
        let preview = try await fixture.call(input)
        var arguments = try XCTUnwrap(preview["next_call"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(arguments["preview"], .bool(true))
        _ = try await fixture.call(arguments)
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        arguments.removeValue(forKey: "preview")
        let pending = try await fixture.call(arguments)
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
    }

    func testReorderGroupsUnknownNamesOfferAuthorizedCurrentOrderRecovery() async throws {
        let fixture = Fixture()
        fixture.member("A", group: "Alpha")
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Unknown")]), "expected_order": .array([.string("Unknown")])
        ])
        XCTAssertEqual(reply["result"], .string("groups_not_found"))
        let arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(arguments["order"], .array([.string("Alpha")]))
        let unchanged = try await fixture.call(arguments)
        XCTAssertEqual(unchanged["result"], .string("applied"))
        XCTAssertEqual(unchanged["state_satisfied"], .bool(true))
        XCTAssertEqual(unchanged["changed_count"], .int(0))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsUndoPreservesLaterGroupAssignmentAtSameRank() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Alpha")])
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(b.uuidString), "group": .string("Beta")])
        let applied = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]),
            "expected_order": .array([.string("Alpha"), .string("Beta")])
        ])
        let token = try XCTUnwrap(applied["undo_token"]?.stringValue)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 1)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)

        // A later user edit moves B to another group with the same numeric order.
        fixture.organizer.states[b]?.sidebarGroup = "Gamma"
        fixture.organizer.written.removeAll()
        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("partially_undone"))
        XCTAssertEqual(undone["changed_count"], .int(1))
        XCTAssertEqual(items(undone)[a.uuidString], "changed")
        XCTAssertEqual(items(undone)[b.uuidString], "skipped")
        let rows = try XCTUnwrap(undone["items"]?.arrayValue)
        let skipped = try XCTUnwrap(rows.compactMap(\.objectValue).first { $0["session_id"]?.stringValue == b.uuidString })
        XCTAssertEqual(skipped["reason"], .string("changed_since"))
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroup, "Alpha")
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 0, "unchanged group identity remains undoable")
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroup, "Gamma")
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0, "old undo must preserve the later group's rank")
        XCTAssertEqual(fixture.organizer.written, [a])
    }

    func testMovingGroupsResetsItemRankAndUndoRespectsSubsequentReorder() async throws {
        let fixture = Fixture()
        let id = fixture.member("A")
        try fixture.grant()
        func assign(_ name: String) async throws -> String {
            let result = try await fixture.call([
                "op": .string("set_group"), "session_id": .string(id.uuidString), "group": .string(name)
            ])
            return try XCTUnwrap(result["undo_token"]?.stringValue)
        }
        _ = try await assign("Alpha")
        fixture.organizer.states[id]?.sidebarGroupItemOrder = 5
        let first = try await assign("Beta")
        XCTAssertNil(fixture.organizer.states[id]?.sidebarGroupItemOrder)
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(first)])
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroup, "Alpha")
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroupItemOrder, 5)

        let second = try await assign("Gamma")
        fixture.organizer.states[id]?.sidebarGroupItemOrder = 2
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(second)])
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroup, "Gamma")
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroupItemOrder, 2)
    }

    func testSetGroupWithEmptyStringClearsTheGroup() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Alpha")])
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroup, "Alpha")

        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("")])
        XCTAssertNil(fixture.organizer.states[a]?.sidebarGroup, "an empty string ungroups")
    }

    // MARK: - Cards, untick, apply-on-approval

    func testOverThresholdRaisesOneCardAndApprovalAppliesOnlyTickedItems() async throws {
        // Exercise the actual production allWindows presenter predicate, not the fake tab map.
        let fixture = Fixture(liveBoundSessionOverride: { AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: $0) })
        let second = WindowState()
        WindowStatesManager.shared.registerWindowState(fixture.window)
        WindowStatesManager.shared.registerWindowState(second)
        addTeardownBlock { @MainActor in
            await second.tearDown()
            await fixture.window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(second)
            WindowStatesManager.shared.unregisterWindowState(fixture.window)
        }
        await fixture.window.workspaceManager.awaitInitialized()
        await second.workspaceManager.awaitInitialized()
        // awaitInitialized joins completion, not successful default activation. Establish our own
        // app-owned nonpersisted presentation explicitly before creating lifecycle carriers.
        let requestedPresentation = fixture.window.workspaceManager.createEphemeralWorkspace(
            name: "Batch physical presenter fixture", repoPaths: []
        )
        let activation = await fixture.window.workspaceManager.requestWorkspaceSwitch(
            to: requestedPresentation, saveState: false, reason: "batch physical presenter fixture"
        )
        guard activation.didSwitch else {
            return XCTFail("Fixture presentation activation failed: \(activation)")
        }
        let presentingWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        XCTAssertEqual(presentingWorkspace.id, requestedPresentation.id)
        XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, requestedPresentation.id)
        XCTAssertTrue(presentingWorkspace.isEphemeral)
        let presentingIndex = try XCTUnwrap(fixture.window.workspaceManager.workspaces.firstIndex { $0.id == presentingWorkspace.id })
        fixture.window.workspaceManager.workspaces[presentingIndex].composeTabs.append(
            ComposeTabState(id: fixture.tab, name: "Loaded batch presenter", activeAgentSessionID: fixture.overseer)
        )
        let presenter = AgentModeViewModel.TabSession(tabID: fixture.tab)
        fixture.window.agentModeViewModel.test_installLiveSession(presenter)
        _ = try XCTUnwrap(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(
            sessionID: fixture.overseer, on: presenter
        ))
        let endpoint = try XCTUnwrap(fixture.window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.tab))
        XCTAssertTrue(endpoint.hasResolvedPersistentBinding)
        XCTAssertEqual(endpoint.sessionID, fixture.overseer)
        XCTAssertEqual(endpoint.workspaceID, presentingWorkspace.id)
        XCTAssertEqual(endpoint.windowID, fixture.window.windowID)
        let physicalTab = fixture.tab
        fixture.physicalObserverEndpoint = { [weak window = fixture.window] in
            window?.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: physicalTab)
        }
        var catalog = WorkspaceModel(name: "Non-presenting batch catalog", repoPaths: [], isSavedWorkspace: false)
        catalog.isEphemeral = true
        catalog.composeTabs = [ComposeTabState(id: fixture.tab, name: "Catalog only", activeAgentSessionID: fixture.overseer)]
        let secondActive = second.workspaceManager.activeWorkspaceID
        second.workspaceManager.workspaces.append(catalog)
        XCTAssertEqual(second.workspaceManager.activeWorkspaceID, secondActive)
        XCTAssertNotEqual(second.workspaceManager.activeWorkspaceID, catalog.id)
        XCTAssertNil(second.agentModeViewModel.sessions[fixture.tab])
        XCTAssertEqual(second.agentModeViewModel.explicitActiveSessionID(for: fixture.tab), fixture.overseer)
        XCTAssertEqual(AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: fixture.tab), fixture.overseer)
        let members = (0 ..< 3).map { fixture.member("M\($0)") }
        try fixture.grant(threshold: 2)
        let args: [String: Value] = [
            "op": .string("set_group"), "targets": ids(members), "group": .string("Batch"),
            "idempotency_key": .string("group-batch")
        ]

        let preview = try await fixture.call(args.merging(["preview": .bool(true)]) { $1 })
        XCTAssertEqual(preview["result"], .string("preview"))
        XCTAssertEqual(preview["requires_confirmation"], .bool(true))
        XCTAssertEqual(preview["item_count"], .int(3))
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil }, "a preview mutates nothing")

        let pending = try await fixture.call(args)
        XCTAssertEqual(pending["result"], .string("pending_confirmation"))
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil })

        func cardState() -> PendingBatchConfirmation.State? {
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state
        }
        _ = try await fixture.call(["op": .string("inventory")])
        XCTAssertEqual(cardState(), .pending, "an inactive catalog copy cannot invalidate a pending card")
        // A genuinely loaded duplicate is still ambiguous, even when its session ID matches.
        let duplicate = AgentModeViewModel.TabSession(tabID: fixture.tab)
        second.agentModeViewModel.test_installLiveSession(duplicate)
        XCTAssertEqual(second.agentModeViewModel.runtimeSessionStore.bindingRejection(fixture.overseer, on: duplicate), .conflictingWriter)
        XCTAssertNil(second.agentModeViewModel.test_installPersistentSessionBinding(sessionID: fixture.overseer, on: duplicate))
        XCTAssertNil(duplicate.persistentSessionBindingIdentity)
        // Exercise legacy corruption only after proving ordinary writer admission refuses it.
        duplicate.testInstallPersistentSessionBinding(sessionID: fixture.overseer)
        XCTAssertNil(AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: fixture.tab))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(cardState(), .pending)
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        _ = second.agentModeViewModel.test_installPersistentSessionBinding(sessionID: nil, on: duplicate)
        XCTAssertNil(duplicate.activeAgentSessionID)
        XCTAssertEqual(AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: fixture.tab), fixture.overseer)
        let rebound = UUID()
        _ = try XCTUnwrap(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: rebound, on: presenter))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(cardState(), .pending, "a stale button cannot follow a real rebind")
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        _ = try XCTUnwrap(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: fixture.overseer, on: presenter))
        fixture.runtime.confirmations.setItem(members[2], ticked: false, confirmationID: cardID)
        // Separate state-only card: the coordinator is an explicit approval stand-in here.
        // Never route its already-approved state through a pending-only UI callback.
        let stateOnly = try await fixture.call(args.merging([
            "idempotency_key": .string("approved-state-only"), "group": .string("Approved state only")
        ]) { $1 })
        let approvedID = try XCTUnwrap(stateOnly["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(approvedID, cardID)
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: approvedID))
        _ = try await fixture.call(["op": .string("inventory")])
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: approvedID, granteeSessionID: fixture.overseer)?.state,
            .approved, "an inactive catalog copy cannot invalidate an approved card"
        )
        XCTAssertEqual(cardState(), .pending, "the real UI application card must still be pending")
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        let changed = try await fixture.call(args.merging(["group": .string("Changed")]) { $1 })
        XCTAssertEqual(changed["result"], .string("idempotency_conflict"))
        XCTAssertEqual(cardState(), .pending)
        // Actual pending UI path approves, removes its stored request, applies and records result.
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(Set(fixture.organizer.written), Set(members.prefix(2)))
        XCTAssertEqual(fixture.organizer.written.count, 2)
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.written.count, 2, "approval callback replay applies nothing twice")
        XCTAssertEqual(fixture.organizer.states[members[0]]?.sidebarGroup, "Batch")
        XCTAssertEqual(fixture.organizer.states[members[1]]?.sidebarGroup, "Batch")
        XCTAssertNil(fixture.organizer.states[members[2]]?.sidebarGroup, "an unticked item is never applied")
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .consumed,
            "a card applied below the threshold after unticking still ends applied"
        )

        let status = try await fixture.call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
        XCTAssertEqual(applied["changed_count"], .int(2))

        // Re-calling with the same key reports the card, not a second application.
        let again = try await fixture.call(args)
        XCTAssertEqual(again["confirmation_id"], .string(cardID.uuidString))
        XCTAssertNotNil(again["applied_result"])
    }

    func testApprovalAppliesOnlyForTheTabStillShowingTheRequestingSession() async throws {
        let fixture = Fixture()
        let members = (0 ..< 3).map { fixture.member("M\($0)") }
        try fixture.grant(threshold: 2)
        let pending = try await fixture.call([
            "op": .string("set_group"), "targets": ids(members), "group": .string("Batch"),
            "idempotency_key": .string("group-rebind")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let state = { fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state }

        // A presentation for another session or tab acts on nothing.
        await fixture.frontDoor.approveAndApply(confirmationID: cardID, presentedTabID: fixture.tab, presentedSessionID: UUID())
        fixture.frontDoor.denyConfirmation(confirmationID: cardID, presentedTabID: UUID(), presentedSessionID: fixture.overseer)
        XCTAssertEqual(state(), .pending)

        // The tab was rebound after the user's tap but before the deferred apply ran (and before the
        // view's invalidation pass): the front door re-reads the live binding and refuses.
        fixture.tabBindings.sessions[fixture.tab] = UUID()
        await fixture.approveAndApply(cardID)
        fixture.frontDoor.denyConfirmation(confirmationID: cardID, presentedTabID: fixture.tab, presentedSessionID: fixture.overseer)
        XCTAssertEqual(state(), .pending)
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil })

        // Once the rebind invalidates the card, even its original presentation cannot apply it.
        fixture.tabBindings.sessions[fixture.tab] = fixture.overseer
        fixture.runtime.confirmations.invalidateStaleConfirmations(tabID: fixture.tab, currentSessionID: UUID())
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(state(), .invalidated)
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil })
    }

    func testCardsOnATabThatNoLongerShowsTheGranteeStopHoldingPendingSlots() async throws {
        let fixture = Fixture()
        let members = (0 ..< 3).map { fixture.member("M\($0)") }
        try fixture.grant(threshold: 2)
        let pending = try await fixture.call([
            "op": .string("set_group"), "targets": ids(members), "group": .string("Batch"),
            "idempotency_key": .string("group-moved")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))

        // The grantee's old tab now shows another session while that tab's view is off screen, so the
        // view's invalidation pass never runs. The grantee's next call releases the hidden card.
        fixture.tabBindings.sessions[fixture.tab] = UUID()
        _ = try await fixture.call(["op": .string("inventory")])
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .invalidated
        )
    }

    // MARK: - Undo

    func testUndoRestoresExactPriorStateOnceAndOnlyForTheGrantee() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Old")
        let b = fixture.member("B")
        try fixture.grant()
        let renamed = try await fixture.call(["op": .string("rename"), "targets": ids([a, b]), "name": .string("Same")])
        let token = try XCTUnwrap(renamed["undo_token"]?.stringValue)
        XCTAssertEqual(fixture.organizer.states[a]?.name, "Same")

        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("undone"))
        XCTAssertEqual(fixture.organizer.states[a]?.name, "A")
        XCTAssertEqual(fixture.organizer.states[b]?.name, "B")
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroup, "Old")

        let reused = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(reused["result"], .string("undo_unavailable"))

        // One user edit after the original operation must not hide the other target's undo.
        let renamedAgain = try await fixture.call(["op": .string("rename"), "targets": ids([a, b]), "name": .string("Again")])
        let partialToken = try XCTUnwrap(renamedAgain["undo_token"]?.stringValue)
        fixture.organizer.states[b]?.name = "User title"
        let partialUndo = try await fixture.call(["op": .string("undo"), "undo_token": .string(partialToken)])
        XCTAssertEqual(partialUndo["result"], .string("partially_undone"))
        XCTAssertEqual(partialUndo["changed_count"], .int(1))
        XCTAssertEqual(fixture.organizer.states[a]?.name, "A")
        XCTAssertEqual(fixture.organizer.states[b]?.name, "User title")
        let partialReused = try await fixture.call(["op": .string("undo"), "undo_token": .string(partialToken)])
        XCTAssertEqual(partialReused["result"], .string("undo_unavailable"))

        let archived = try await fixture.call(["op": .string("archive"), "session_id": .string(b.uuidString)])
        XCTAssertEqual(fixture.organizer.states[b]?.isArchived, true)
        let archiveToken = try XCTUnwrap(archived["undo_token"]?.stringValue)
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(archiveToken)])
        XCTAssertEqual(fixture.organizer.states[b]?.isArchived, false, "undoing archive unarchives")

        // A revoked scope undoes nothing.
        let pinned = try await fixture.call(["op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true)])
        let pinToken = try XCTUnwrap(pinned["undo_token"]?.stringValue)
        for scope in fixture.runtime.liveScopes(grantedTo: fixture.overseer) {
            fixture.runtime.revoke(scopeID: scope.id)
        }
        let refused = try await fixture.call(["op": .string("undo"), "undo_token": .string(pinToken)])
        XCTAssertEqual(refused["result"], .string("denied"), "a revoked scope's undo is refused")
        XCTAssertEqual(refused["code"], .string("scope_revoked"))
        XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
    }

    // MARK: - Filters and inventory

    func testHistoryFailureWithoutUnresolvedSessionsReportsActionablePartialAndKeepsRows() async throws {
        for (issue, retryable) in [("history_index_incomplete", false), ("history_lookup_failed", true)] {
            let fixture = Fixture()
            let a = fixture.member("A")
            try fixture.grant(threshold: 25)
            fixture.inventory.recordsComplete = false
            fixture.inventory.historyIssue = issue
            let inventory = try await fixture.call(["op": .string("inventory")])
            XCTAssertEqual(inventory["result"], .string("partial"), issue)
            XCTAssertEqual(inventory["code"], .string("inventory_incomplete"))
            XCTAssertEqual(inventory["subreason"], .string(issue))
            XCTAssertEqual(inventory["retryable"], .bool(retryable))
            XCTAssertNotNil(inventory["next_step"]?.stringValue)
            XCTAssertEqual(inventory["total_complete"], .bool(false))
            let rows = try XCTUnwrap(inventory["sessions"]?.arrayValue).compactMap { $0.objectValue?["session_id"] }
            XCTAssertTrue(rows.contains(.string(a.uuidString)), "healthy open sessions are still listed")
        }
    }

    func testPartialInventoryPreservesFullAccessAndOrdinaryApprovalCards() async throws {
        for fullAccess in [false, true] {
            let fixture = Fixture()
            let a = fixture.member("A"), b = fixture.member("B")
            fixture.inventory.recordsComplete = false
            fixture.inventory.endpointsComplete = false
            fixture.inventory.unresolvedSessions = [UUID(): "replica_mismatch"]
            fixture.runtime.isGlobalAutoApproveEnabled = { fullAccess }
            if !fullAccess { try fixture.grant(threshold: 1) }
            let inventory = try await fixture.call(["op": .string("inventory")])
            XCTAssertEqual(inventory["result"], .string("partial"))
            XCTAssertEqual(inventory["total_complete"], .bool(false))
            let result = try await fixture.call([
                "op": .string("set_pin"), "targets": ids([a, b]), "pinned": .bool(true),
                "idempotency_key": .string("partial-explicit-pin")
            ])
            if fullAccess {
                XCTAssertEqual(result["result"], .string("applied"))
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            } else {
                XCTAssertEqual(result["result"], .string("pending_confirmation"))
                XCTAssertEqual(fixture.organizer.states[a]?.isPinned, false)
                let id = try XCTUnwrap(result["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                await fixture.approveAndApply(id)
                let applied = try await fixture.call(["op": .string("confirmation_status"), "confirmation_id": .string(id.uuidString)])
                XCTAssertEqual(applied["result"], .string("applied"))
            }
            XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
            XCTAssertEqual(fixture.organizer.states[b]?.isPinned, true)
        }
    }

    func testUnknownOrganizationFactsIndependentlyRefuseFilteredPreviewAndMutation() async throws {
        let predicates: [[String: Value]] = [
            ["pinned": .bool(false)], ["group": .null], ["archived": .bool(false)], ["query": .string("Known")]
        ]
        for predicate in predicates {
            let fixture = Fixture()
            let unknown = fixture.member("Known unknown sidebar")
            let selectable = fixture.member("Known selectable sidebar")
            fixture.inventory.unknownOrganizationSessionIDs = [unknown]
            fixture.inventory.recordsComplete = false
            fixture.inventory.endpointsComplete = false
            XCTAssertTrue(fixture.inventory.unresolvedSessions.isEmpty, "Do not let unresolved-binding rejection mask the knowledge guard")
            try fixture.grant()
            for preview in [true, false] {
                let result = try await fixture.call([
                    "op": .string("set_pin"), "filter": .object(predicate),
                    "pinned": .bool(true), "preview": .bool(preview)
                ])
                XCTAssertEqual(result["code"], .string("inventory_incomplete"))
                XCTAssertEqual(result["subreason"], .string("organization_state_unknown"))
                XCTAssertEqual(result["retryable"], .bool(false))
                XCTAssertNil(result["items"])
                XCTAssertEqual(fixture.organizer.states[unknown]?.isPinned, false)
                XCTAssertEqual(fixture.organizer.states[selectable]?.isPinned, false, "A known matching row must not turn an unknown selection into a writable subset")
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            }
        }
    }

    func testPartialInventoryCannotWidenFilteredMutationsWithUnknownFacts() async throws {
        let predicates: [[String: Value]] = [
            ["has_links": .bool(false)], ["role": .string("overseer")],
            ["orphaned": .bool(false)], ["pinned": .bool(false)],
            ["group": .null], ["archived": .bool(false)], ["query": .string("Known")]
        ]
        for predicate in predicates {
            let fixture = Fixture()
            let target = fixture.member("Known", group: "Cleanup")
            fixture.inventory.recordsComplete = false
            fixture.inventory.endpointsComplete = false
            fixture.inventory.unresolvedSessions = [target: "ambiguous_binding"]
            try fixture.grant()
            for preview in [true, false] {
                let result = try await fixture.call([
                    "op": .string("set_pin"), "filter": .object(predicate),
                    "pinned": .bool(true), "preview": .bool(preview)
                ])
                XCTAssertEqual(result["code"], .string("inventory_incomplete"), "\(predicate)")
                XCTAssertNotNil(result["subreason"])
                XCTAssertEqual(result["retryable"], .bool(false))
                XCTAssertNil(result["items"])
                XCTAssertEqual(fixture.organizer.states[target]?.isPinned, false)
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            }
        }
    }

    func testArchiveFilterUsesLoadedSidebarFactsWithSavedDescendants() async throws {
        let fixture = Fixture()
        let loaded = fixture.member("Open child")
        let stashed = fixture.member("Stashed child", archived: true)
        let savedOnly = UUID()
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: savedOnly, name: "Saved descendant", workspaceID: fixture.workspace, isLoaded: false,
            organizationStateIsKnown: false, parentSessionID: loaded, lastActivityAt: fixture.now
        )]
        try fixture.grant()

        let tree = try await fixture.call(["op": .string("tree")])
        let root = try XCTUnwrap(tree["tree"]?.objectValue)
        XCTAssertEqual(root["session_id"], .string(fixture.overseer.uuidString))

        let result = try await fixture.call([
            "op": .string("archive"), "filter": .object([
                "root_overseer": .string(fixture.overseer.uuidString), "archived": .bool(false)
            ])
        ])
        XCTAssertEqual(Set(items(result).keys), [loaded.uuidString])
        XCTAssertEqual(fixture.organizer.states[loaded]?.isArchived, true)
        XCTAssertEqual(fixture.organizer.states[stashed]?.isArchived, true)
        XCTAssertNil(fixture.organizer.states[savedOnly])
    }

    func testFilterResolvesOnlyLoadedMembersAndInventoryHidesNonMembers() async throws {
        let fixture = Fixture()
        let stale = fixture.member("Stale lane")
        let fresh = fixture.member("Fresh lane")
        let outsider = fixture.outsider("Stale outsider")
        fixture.inventory.idleDays = [stale: 10, outsider: 10]
        let unloaded = UUID()
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: unloaded, name: "Unloaded child", workspaceID: UUID(), isLoaded: false,
            parentSessionID: fixture.overseer, lastActivityAt: fixture.now.addingTimeInterval(-20 * 86400)
        )]
        try fixture.grant()

        let archived = try await fixture.call([
            "op": .string("archive"), "filter": .object(["idle_days_gt": .int(5)])
        ])
        XCTAssertEqual(Set(items(archived).keys), [stale.uuidString], "outsiders and unloaded sessions are never resolved")
        XCTAssertEqual(fixture.organizer.states[stale]?.isArchived, true)
        XCTAssertEqual(fixture.organizer.states[outsider]?.isArchived, false)
        XCTAssertEqual(fixture.organizer.states[fresh]?.isArchived, false)

        let inventory = try await fixture.call(["op": .string("inventory"), "filter": .object(["idle_days_gt": .int(5)])])
        let listed = Set((inventory["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["session_id"]?.stringValue })
        XCTAssertEqual(listed, [stale.uuidString, unloaded.uuidString], "history-only members are listed, outsiders never")

        let byQuery = try await fixture.call(["op": .string("inventory"), "filter": .object(["query": .string("fresh")])])
        XCTAssertEqual(byQuery["total"], .int(1))

        do {
            _ = try await fixture.call(["op": .string("archive"), "filter": .object(["bogus": .bool(true)])])
            XCTFail("unknown filter keys are rejected")
        } catch {}
    }

    func testFilteredPreviewAndMutationRetainIncompleteCoverageAndExactReplay() async throws {
        let fixture = Fixture()
        let known = fixture.member("Known", group: "Cleanup")
        let omitted = fixture.member("Omitted", group: "Cleanup")
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        fixture.inventory.omittedSessionIDs = [omitted]
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("partial-filter-pin")
        ]
        let preview = try await fixture.call(args.merging(["preview": .bool(true)]) { $1 })
        XCTAssertEqual(preview["result"], .string("preview"))
        XCTAssertEqual(preview["item_count"], .int(1))
        XCTAssertEqual(preview["selection_complete"], .bool(false))
        let coverage = try XCTUnwrap(preview["selection"]?.objectValue)
        XCTAssertEqual(coverage["domain"], .string("loaded_scope_members"))
        XCTAssertEqual(coverage["read_mode"], .string("loaded_only"))
        XCTAssertEqual(coverage["records_complete"], .bool(false))
        XCTAssertEqual(coverage["endpoints_complete"], .bool(false))
        XCTAssertEqual(fixture.organizer.states[known]?.isPinned, false)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)

        let applied = try await fixture.call(args)
        XCTAssertEqual(applied["result"], .string("partial"))
        XCTAssertEqual(applied["selected_result"], .string("applied"))
        XCTAssertEqual(applied["changed_count"], .int(1))
        XCTAssertEqual(Set(items(applied).keys), [known.uuidString])
        XCTAssertEqual(applied["selection"], preview["selection"])
        XCTAssertEqual(fixture.organizer.states[known]?.isPinned, true)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)

        // A later complete scan must not widen an already committed idempotent operation.
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = true
        fixture.inventory.omittedSessionIDs = []
        let reads = fixture.inventory.readCount
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(replay["result"], .string("partial"))
        XCTAssertEqual(replay["selection"], applied["selection"])
        XCTAssertEqual(fixture.inventory.readCount, reads)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)

        let explicit = try await fixture.call([
            "op": .string("set_pin"), "session_id": .string(omitted.uuidString), "pinned": .bool(true)
        ])
        XCTAssertEqual(explicit["result"], .string("applied"))
        XCTAssertNil(explicit["selection"])
        XCTAssertNil(explicit["selection_complete"])
        XCTAssertEqual(fixture.inventory.readCount, reads, "explicit authorized targets do not enumerate inventory")
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, true)
    }

    func testIncompleteFilteredZeroCannotClaimNoMatchesOrConsumeAnIdempotencyKey() async throws {
        let fixture = Fixture()
        let target = fixture.member("Missing from read", group: "Cleanup")
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        fixture.inventory.omittedSessionIDs = [target]
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("incomplete-empty")
        ]
        for preview in [true, false] {
            let result = try await fixture.call(args.merging(["preview": .bool(preview)]) { $1 })
            XCTAssertEqual(result["result"], .string("incomplete"))
            XCTAssertEqual(result["code"], .string("inventory_incomplete"))
            XCTAssertEqual(result["retryable"], .bool(false))
            XCTAssertEqual(result["subreason"], .string("no_matches_while_inventory_incomplete"))
            XCTAssertEqual(result["selection_complete"], .bool(false))
            XCTAssertNil(result["items"], "an incomplete zero is not a successful empty target set")
            XCTAssertNil(result["idempotent_replay"])
        }
        XCTAssertEqual(fixture.organizer.states[target]?.isPinned, false)
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
        fixture.inventory.omittedSessionIDs = []
        let retry = try await fixture.call(args)
        XCTAssertEqual(retry["result"], .string("partial"))
        XCTAssertEqual(retry["changed_count"], .int(1))
        XCTAssertNil(retry["idempotent_replay"])
        XCTAssertEqual(fixture.organizer.states[target]?.isPinned, true)
    }

    func testFilteredCardRetainsOriginalCoverageAndOnlyApprovedTargets() async throws {
        let fixture = Fixture()
        let selected = [fixture.member("A", group: "Cleanup"), fixture.member("B", group: "Cleanup")]
        let omitted = fixture.member("C", group: "Cleanup")
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        fixture.inventory.omittedSessionIDs = [omitted]
        try fixture.grant(threshold: 1)
        let pending = try await fixture.call([
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("partial-filter-card")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(pending["result"], .string("pending_confirmation"))
        XCTAssertEqual(pending["selection_complete"], .bool(false))
        let before = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(before["selection"], pending["selection"])
        fixture.runtime.confirmations.setItem(selected[1], ticked: false, confirmationID: cardID)
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = true
        fixture.inventory.omittedSessionIDs = []
        let reads = fixture.inventory.readCount
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.inventory.readCount, reads, "approval applies the captured selection without a fresh census")
        XCTAssertEqual(fixture.organizer.states[selected[0]]?.isPinned, true)
        XCTAssertEqual(fixture.organizer.states[selected[1]]?.isPinned, false)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)
        let after = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(after["result"], .string("partial"))
        XCTAssertEqual(after["selection"], pending["selection"])
        let receipt = try XCTUnwrap(after["applied_result"]?.objectValue)
        XCTAssertEqual(receipt["result"], .string("partial"))
        XCTAssertEqual(receipt["selected_result"], .string("applied"))
        XCTAssertEqual(receipt["changed_count"], .int(1))
        XCTAssertEqual(receipt["selection"], pending["selection"])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[cardID]?.state, .consumed)
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.states[selected[1]]?.isPinned, false)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)
    }

    func testFilteredCardRetryAfterHandlerFailureKeepsOriginalCoverage() async throws {
        @MainActor
        final class FailOnce: AgentSessionAdministrationOperationHandler {
            let base: AgentSessionOrganizeOperationHandler
            var shouldFail = true
            var operations: Set<DomainAgentSessionTargetOperation> {
                [.adminSetPin]
            }

            init(base: AgentSessionOrganizeOperationHandler) {
                self.base = base
            }

            func confirmationItems(
                for request: AgentSessionAdministrationRequest, scope: DomainDelegationScopeRecord
            ) -> [BatchConfirmationItem] {
                base.confirmationItems(for: request, scope: scope)
            }

            func perform(_ batch: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
                if shouldFail {
                    shouldFail = false
                    throw NSError(domain: "FilteredCardRetry", code: 1)
                }
                return try await base.perform(batch)
            }
        }
        let fixture = Fixture()
        let targets = [fixture.member("A", group: "Cleanup"), fixture.member("B", group: "Cleanup")]
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        try fixture.grant(threshold: 1)
        let runtime = fixture.runtime
        fixture.frontDoor.register(FailOnce(base: AgentSessionOrganizeOperationHandler(
            backend: fixture.organizer,
            isLeaseCurrent: { runtime.isCurrent($0) },
            holdsControl: { _ in true }
        )))
        let args: [String: Value] = [
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("partial-filter-retry")
        ]
        let pending = try await fixture.call(args)
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[cardID]?.state, .approved)
        XCTAssertTrue(targets.allSatisfy { fixture.organizer.states[$0]?.isPinned == false })
        let failed = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(failed["applied_result"]?.objectValue?["result"], .string("not_applied"))
        XCTAssertEqual(failed["selection"], pending["selection"])
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = true
        let retry = try await fixture.call(args.merging(["confirmation_id": .string(cardID.uuidString)]) { $1 })
        XCTAssertEqual(retry["result"], .string("partial"))
        XCTAssertEqual(retry["selected_result"], .string("applied"))
        XCTAssertEqual(retry["changed_count"], .int(2))
        XCTAssertEqual(retry["selection"], pending["selection"])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[cardID]?.state, .consumed)
        XCTAssertTrue(targets.allSatisfy { fixture.organizer.states[$0]?.isPinned == true })
        let consumed = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(consumed["applied_result"]?.objectValue?["selection"], pending["selection"])
        XCTAssertEqual(consumed["result"], .string("partial"))
    }

    func testCompleteWorkspaceRecordCoverageDoesNotRequireGlobalEndpointsForSimpleFilter() async throws {
        let fixture = Fixture()
        let target = fixture.member("A", group: "Cleanup")
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = false
        let request = try fixture.runtime.requestScope(
            requesterSessionID: fixture.overseer, requesterTabID: fixture.tab,
            kind: .workspace(workspaceID: fixture.workspace), capabilities: [.observe, .organize],
            guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try fixture.runtime.approve(requestID: request.id).get()
        let result = try await fixture.call([
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]), "pinned": .bool(true)
        ])
        XCTAssertEqual(result["result"], .string("applied"))
        XCTAssertEqual(result["changed_count"], .int(1))
        let coverage = try XCTUnwrap(result["selection"]?.objectValue)
        XCTAssertEqual(coverage["read_mode"], .string("history_and_loaded"))
        XCTAssertEqual(coverage["records_complete"], .bool(true))
        XCTAssertEqual(coverage["endpoints_complete"], .bool(false))
        XCTAssertNil(result["selection_complete"], "complete history alone cannot prove every loaded carrier's identity/membership")
        XCTAssertNil(result["selected_result"])
        XCTAssertEqual(fixture.organizer.states[target]?.isPinned, true)
    }

    func testOrphanFilterAndLinksInventory() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let watcher = fixture.member("Watcher", archived: true)
        fixture.links.link(watcher, lane)
        let ghost = UUID()
        fixture.links.persisted.append(AgentSessionOversightIntent(observerSessionID: ghost, targetSessionID: lane))
        try fixture.grant()

        let orphans = try await fixture.call(["op": .string("inventory"), "filter": .object(["orphaned": .bool(true)])])
        let row = try XCTUnwrap(orphans["sessions"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(row["session_id"], .string(lane.uuidString))
        XCTAssertEqual(row["orphan_reasons"], .array([
            .string("link_intent_missing_session"), .string("observer_archived_or_deleted")
        ]))

        let links = try await fixture.call(["op": .string("links"), "session_id": .string(lane.uuidString)])
        XCTAssertEqual(links["total"], .int(2))
        let tree = try await fixture.call(["op": .string("tree")])
        let root = try XCTUnwrap(tree["tree"]?.objectValue)
        XCTAssertEqual(root["session_id"], .string(fixture.overseer.uuidString))
        XCTAssertEqual(root["children"]?.arrayValue?.count, 2)
    }

    func testMutationsOnUnloadedWorkspacesReportWorkspaceNotLoaded() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        try fixture.grant()
        fixture.organizer.states.removeValue(forKey: a)
        let reply = try await fixture.call(["op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true)])
        XCTAssertEqual(items(reply)[a.uuidString], "skipped")
        let item = try XCTUnwrap(reply["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(item["reason"], .string("workspace_not_loaded"))
    }

    // MARK: - Release and retire

    func testRetireAlreadyArchivedReportsUnchangedAndReplaysConsumedConfirmation() async throws {
        for hasLink in [false, true] {
            let fixture = Fixture()
            let lane = fixture.member("Archived lane", archived: true)
            if hasLink {
                fixture.links.link(fixture.member("Peer"), lane)
            }
            try fixture.grant([.observe, .organize, .restructure])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-already-archived")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)

            let statusArgs: [String: Value] = [
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ]
            let status = try await fixture.call(statusArgs)
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            let expected: Value = .string(hasLink ? "applied" : "not_applied")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["changed_count"], .int(hasLink ? 1 : 0))
            XCTAssertEqual(row["status"], .string(hasLink ? "changed" : "unchanged"))
            XCTAssertEqual(row["archived"], .bool(true))
            XCTAssertEqual(row["archive_changed"], .bool(false))
            XCTAssertEqual(row["archive_result"], .string("already_archived"))
            XCTAssertNil(row["reason"])
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 0)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)
            XCTAssertTrue(fixture.links.live.isEmpty, "existing archive state does not skip link release")

            // A later user restore must not be undone by retrying this consumed card's request.
            fixture.organizer.states[lane]?.isArchived = false
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            let repeatedStatus = try await fixture.call(statusArgs)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["confirmation_state"], .string("consumed"))
            XCTAssertEqual(replay["result"], expected)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(repeatedStatus["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 0)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)
        }
    }

    func testRetireArchiveFailureRetainsPartialEffectsAndConsumedReceipt() async throws {
        for hasLink in [false, true] {
            let fixture = Fixture()
            let lane = fixture.member("Lane")
            if hasLink {
                fixture.links.link(fixture.member("Peer"), lane)
            }
            fixture.organizer.rejectedArchiveSessionIDs = [lane]
            try fixture.grant([.observe, .organize, .restructure])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-archive-failure")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)
            let status = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ])
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            let expected: Value = .string(hasLink ? "partial" : "not_applied")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["changed_count"], .int(0))
            XCTAssertEqual(applied["committed_changes"] == .bool(true), hasLink)
            XCTAssertEqual(row["status"], .string("failed"))
            XCTAssertEqual(row["reason"], .string("archive_rejected"))
            XCTAssertEqual(row["archived"], .bool(false))
            XCTAssertEqual(row["archive_changed"], .bool(false))
            XCTAssertEqual(row["archive_result"], .string("rejected"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)

            // Removing the failure does not make the consumed card grant a second attempt.
            fixture.organizer.rejectedArchiveSessionIDs = []
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["result"], expected)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)

            // A new request still requires a new approval before finishing the archive.
            var freshArgs = args
            freshArgs["idempotency_key"] = .string("retire-archive-failure-new-attempt")
            let fresh = try await fixture.call(freshArgs)
            let freshCardID = try XCTUnwrap(fresh["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            XCTAssertNotEqual(freshCardID, cardID)
            XCTAssertEqual(fresh["result"], .string("pending_confirmation"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            await fixture.approveAndApply(freshCardID)
            let finished = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(freshCardID.uuidString)
            ])
            XCTAssertEqual(finished["confirmation_state"], .string("consumed"))
            XCTAssertEqual(finished["result"], .string("applied"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, true)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 2)
        }
    }

    func testRetireKeepsInitiatedStopReceiptWhenCompletionWinsAndArchiveFails() async throws {
        let fixture = Fixture()
        do {
            let lane = fixture.member("Running lane", run: .running)
            fixture.organizer.stopOutcomeOverride = AgentSessionRunStopOutcome(initiatedCancellation: true, stopped: false)
            fixture.organizer.rejectedArchiveSessionIDs = [lane]
            try fixture.grant([.observe, .organize, .restructure, .control])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-admitted-stop-archive-failure")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)
            let status = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ])
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], .string("partial"))
            XCTAssertEqual(applied["result"], .string("partial"))
            XCTAssertEqual(applied["committed_changes"], .bool(true))
            XCTAssertEqual(applied["changed_count"], .int(0))
            XCTAssertEqual(row["stop_requested"], .bool(true))
            XCTAssertEqual(row["stopped"], .bool(false), "cancellation admission must not claim the terminal Stop won")
            XCTAssertEqual(row["status"], .string("failed"))
            XCTAssertEqual(row["reason"], .string("archive_rejected"))
            XCTAssertEqual(row["archive_changed"], .bool(false))
            XCTAssertEqual(row["archive_result"], .string("rejected"))
            XCTAssertEqual(row["archived"], .bool(false))
            XCTAssertEqual(fixture.organizer.stopped, [lane])
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)

            fixture.organizer.stopOutcomeOverride = nil
            fixture.organizer.rejectedArchiveSessionIDs = []
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["result"], .string("partial"))
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.organizer.stopped, [lane], "replay must not issue a second Stop")
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            await fixture.window.tearDown()
        } catch {
            await fixture.window.tearDown()
            throw error
        }
    }

    func testRetireUnlinkFailurePreservesArchiveOutcome() async throws {
        for alreadyArchived in [false, true] {
            let fixture = Fixture()
            let lane = fixture.member("Lane", archived: alreadyArchived)
            fixture.links.link(fixture.member("Peer"), lane)
            let failingLink = try XCTUnwrap(fixture.links.live.single?.linkID)
            fixture.links.failingLinkIDs = [failingLink]
            try fixture.grant([.observe, .organize, .restructure])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-unlink-failure")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)
            let status = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ])
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            let expected: Value = .string(alreadyArchived ? "not_applied" : "partial")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["changed_count"], .int(0))
            XCTAssertEqual(applied["committed_changes"] == .bool(true), !alreadyArchived)
            XCTAssertEqual(row["status"], .string("failed"))
            XCTAssertEqual(row["reason"], .string("unlink_failed"))
            XCTAssertEqual(row["archived"], .bool(true))
            XCTAssertEqual(row["archive_changed"], .bool(!alreadyArchived))
            XCTAssertEqual(row["archive_result"], .string(alreadyArchived ? "already_archived" : "changed"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, true)
            XCTAssertEqual(fixture.links.live.map(\.linkID), [failingLink])
            XCTAssertTrue(fixture.links.stoppedLinkIDs.isEmpty)

            fixture.links.failingLinkIDs = []
            let replay = try await fixture.call(args)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.links.live.map(\.linkID), [failingLink], "a consumed card does not retry its failed link")
        }
    }

    func testReleaseInterruptedTraversalRetainsReceiptButCompletedTraversalRemainsApplied() async throws {
        for hasRemainingLink in [true, false] {
            let fixture = Fixture()
            addTeardownBlock { @MainActor in
                fixture.links.afterStop = nil
                await fixture.window.tearDown()
            }
            let completedFirst = fixture.member("No links")
            let lane = fixture.member("Lane")
            let first = fixture.member("First")
            let second = fixture.member("Second")
            fixture.links.link(first, lane)
            let firstLink = try XCTUnwrap(fixture.links.live.single?.linkID)
            if hasRemainingLink { fixture.links.link(second, lane) }
            let remainingLink = hasRemainingLink ? fixture.links.live.last?.linkID : nil
            try fixture.grant([.observe, .organize, .restructure], threshold: 1)
            let args: [String: Value] = [
                "op": .string("release"), "targets": ids([completedFirst, lane]),
                "idempotency_key": .string("release-interrupted")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            // Both the target and the remaining counterpart leave the tree after the first commit.
            // Checking the counterpart first would hide the interruption as an outside-scope link.
            fixture.links.afterStop = { _ in
                fixture.provenance.add(lane, parent: UUID(), workspace: fixture.workspace)
                fixture.provenance.add(second, parent: UUID(), workspace: fixture.workspace)
            }
            await fixture.approveAndApply(cardID)
            let statusArgs: [String: Value] = [
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ]
            let status = try await fixture.call(statusArgs)
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(
                applied["items"]?.arrayValue?.compactMap(\.objectValue)
                    .first { $0["session_id"] == .string(lane.uuidString) }
            )
            let expected: Value = .string(hasRemainingLink ? "partial" : "applied")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["committed_changes"], .bool(true))
            XCTAssertEqual(applied["changed_count"], .int(hasRemainingLink ? 0 : 1))
            XCTAssertEqual(applied["unlinked_total"], .int(1))
            XCTAssertEqual(items(applied)[completedFirst.uuidString], "unchanged")
            XCTAssertEqual(row["status"], .string(hasRemainingLink ? "failed" : "changed"))
            XCTAssertEqual(row["reason"]?.stringValue, hasRemainingLink ? "scope_no_longer_current" : nil)
            XCTAssertEqual(row["unlinked"], .int(1))
            XCTAssertNil(row["links_outside_scope"], "authority loss is not an ordinary outsider filter")
            XCTAssertEqual(fixture.links.stoppedLinkIDs, [firstLink])
            XCTAssertEqual(fixture.links.live.map(\.linkID), remainingLink.map { [$0] } ?? [])

            // Restoring membership does not let the consumed approval retry the unfinished link.
            fixture.provenance.add(lane, parent: fixture.overseer, workspace: fixture.workspace)
            fixture.provenance.add(second, parent: fixture.overseer, workspace: fixture.workspace)
            fixture.links.afterStop = nil
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            let repeatedStatus = try await fixture.call(statusArgs)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["confirmation_state"], .string("consumed"))
            XCTAssertEqual(replay["result"], expected)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(repeatedStatus["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.links.stoppedLinkIDs, [firstLink])
            XCTAssertEqual(fixture.links.live.map(\.linkID), remainingLink.map { [$0] } ?? [])
        }
    }

    func testPartiallyCommittedReleaseIsRecordedAndReplayedUnderItsKey() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        let c = fixture.member("C")
        fixture.links.link(a, b)
        fixture.links.link(a, c)
        let failing = try XCTUnwrap(fixture.links.live.last?.linkID)
        fixture.links.failingLinkIDs = [failing]
        try fixture.grant([.observe, .organize, .restructure])
        let args: [String: Value] = [
            "op": .string("release"), "session_id": .string(a.uuidString), "idempotency_key": .string("release-partial")
        ]

        let first = try await fixture.call(args)
        XCTAssertEqual(items(first)[a.uuidString], "failed", "a later unlink failed")
        XCTAssertEqual(first["changed_count"], .int(0))
        XCTAssertEqual(first["result"], .string("partial"))
        XCTAssertEqual(first["committed_changes"], .bool(true), "the first unlink still took effect")
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1)

        // The same key replays the partial receipt; it never re-runs the release.
        fixture.links.failingLinkIDs = []
        let retry = try await fixture.call(args)
        XCTAssertEqual(retry["idempotent_replay"], .bool(true))
        XCTAssertEqual(retry["result"], .string("partial"))
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1, "a replay unlinks nothing further")
        XCTAssertEqual(fixture.links.live.map(\.linkID), [failing])

        // A new key is a new release and finishes the remaining link.
        var fresh = args
        fresh["idempotency_key"] = .string("release-partial-2")
        let finished = try await fixture.call(fresh)
        XCTAssertEqual(items(finished)[a.uuidString], "changed")
        XCTAssertTrue(fixture.links.live.isEmpty)
    }

    func testReleaseUnlinksOnlyAmongMembersAndRetireReportsRunningWithoutControl() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        let running = fixture.member("Running", run: .running)
        let outsider = fixture.outsider("X")
        fixture.links.link(a, b)
        fixture.links.link(outsider, a)
        try fixture.grant([.observe, .organize, .restructure])

        let released = try await fixture.call(["op": .string("release"), "session_id": .string(a.uuidString)])
        XCTAssertEqual(items(released)[a.uuidString], "changed")
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1, "the outsider's link is outside the scope")
        XCTAssertEqual(fixture.links.live.map(\.observerSessionID), [outsider])

        let retire = try await fixture.call([
            "op": .string("retire"), "targets": ids([b, running]), "idempotency_key": .string("retire-1")
        ])
        XCTAssertEqual(retire["result"], .string("pending_confirmation"), "retire is always carded")
        XCTAssertEqual(retire["requires_control"], ids([running]))
        let cardID = try XCTUnwrap(retire["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.states[b]?.isArchived, true)
        XCTAssertEqual(fixture.organizer.states[running]?.isArchived, false, "a running member needs control")
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .consumed,
            "an always-carded op is claimed by the core and ends applied"
        )
        XCTAssertTrue(fixture.organizer.stopped.isEmpty)
    }

    // MARK: - Review fixes

    func testApprovedRetireWhoseTargetsAllStartedRunningSettlesAndReportsRequiresControl() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        try fixture.grant([.observe, .organize, .restructure])
        let retire = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-raced")
        ])
        let cardID = try XCTUnwrap(retire["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))

        // The only approved item starts running before the approval is applied; there is no `control`.
        fixture.provenance.add(lane, parent: fixture.overseer, workspace: fixture.workspace, state: .running)
        fixture.organizer.states[lane]?.runState = .running
        await fixture.approveAndApply(cardID)

        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .consumed,
            "the card is settled rather than stranded as approved"
        )
        XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
        let status = try await fixture.call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
        XCTAssertEqual(status["confirmation_state"], .string("consumed"))
        XCTAssertEqual(status["result"], .string("not_applied"))
        XCTAssertEqual(applied["result"], .string("not_applied"))
        XCTAssertEqual(applied["requires_control"], ids([lane]), "reported as requires_control, not confirmation_mismatch")
    }

    /// M1: archive stashes the tab (cancelling a run), so a non-idle target needs `control`, both as
    /// authorized and as re-read by the handler; undo of unarchive follows the same rule.
    func testArchiveRequiresControlForNonIdleTargetsIncludingFreshStateAndUndo() async throws {
        let fixture = Fixture()
        let running = fixture.member("Running", run: .running)
        let turnedRunning = fixture.member("Turned running")
        let idle = fixture.member("Idle")
        try fixture.grant([.observe, .organize, .restructure])
        // Authorized as idle (projector) but running when the handler re-reads it.
        fixture.organizer.states[turnedRunning]?.runState = .running

        let reply = try await fixture.call(["op": .string("archive"), "targets": ids([running, turnedRunning, idle])])
        XCTAssertEqual(reply["result"], .string("partial"))
        XCTAssertEqual(reply["requires_control"], ids([running]))
        XCTAssertEqual(items(reply)[turnedRunning.uuidString], "skipped")
        XCTAssertEqual(items(reply)[idle.uuidString], "changed")
        XCTAssertEqual(fixture.organizer.states[running]?.isArchived, false)
        XCTAssertEqual(fixture.organizer.states[turnedRunning]?.isArchived, false)
        XCTAssertEqual(fixture.organizer.states[idle]?.isArchived, true)

        // Undo of unarchive is an archive: re-authorized and re-checked the same way.
        let unarchived = try await fixture.call(["op": .string("unarchive"), "session_id": .string(idle.uuidString)])
        let token = try XCTUnwrap(unarchived["undo_token"]?.stringValue)
        fixture.provenance.add(idle, parent: fixture.overseer, workspace: fixture.workspace, state: .running)
        fixture.organizer.states[idle]?.runState = .running
        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("not_undone"))
        XCTAssertEqual(undone["requires_control"], ids([idle]))
        XCTAssertNil(items(undone)[idle.uuidString], "reported once, under requires_control")
        XCTAssertEqual(fixture.organizer.states[idle]?.isArchived, false, "a running session is not stashed without control")

        // With control, a running member is archived.
        let full = Fixture()
        let busy = full.member("Busy", run: .running)
        try full.grant()
        _ = try await full.call(["op": .string("archive"), "session_id": .string(busy.uuidString)])
        XCTAssertEqual(full.organizer.states[busy]?.isArchived, true)
    }

    /// M2: a retire target that started running after authorization is neither stopped, unlinked,
    /// nor archived without `control`.
    func testRetireReverifiesControlForATargetThatStartedRunning() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let peer = fixture.member("Peer")
        fixture.links.link(peer, lane)
        try fixture.grant([.observe, .organize, .restructure])
        let pending = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-m2")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        // Starts running after the card; the projector still reports idle, the handler re-reads it.
        fixture.organizer.states[lane]?.runState = .running
        await fixture.approveAndApply(cardID)
        let result = try XCTUnwrap(fixture.frontDoor.appliedResult(forConfirmation: cardID)?.objectValue)
        let item = try XCTUnwrap(result["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(item["reason"], .string("requires_control"))
        XCTAssertTrue(fixture.organizer.stopped.isEmpty)
        XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
        XCTAssertTrue(fixture.links.stoppedLinkIDs.isEmpty, "nothing is done to the target")
    }

    /// M4: no output names, counts, or reflects a session outside the scope.
    func testInventoryOutputsNeverRevealOutOfScopeSessions() async throws {
        let fixture = Fixture()
        let secretName = "SECRET-OUTSIDER"
        let outsider = fixture.outsider(secretName)
        let lane = fixture.member("Lane")
        let spawned = fixture.member("Spawned")
        fixture.inventory.creators[spawned] = outsider
        fixture.links.link(outsider, lane)
        fixture.links.link(lane, outsider)
        let ghost = UUID()
        fixture.links.persisted.append(AgentSessionOversightIntent(observerSessionID: ghost, targetSessionID: lane))
        try fixture.grant()

        var outputs: [[String: Value]] = []
        try await outputs.append(fixture.call(["op": .string("inventory")]))
        try await outputs.append(fixture.call(["op": .string("inventory"), "filter": .object(["has_links": .bool(true)])]))
        try await outputs.append(fixture.call(["op": .string("get"), "session_id": .string(lane.uuidString)]))
        try await outputs.append(fixture.call(["op": .string("get"), "session_id": .string(spawned.uuidString)]))
        try await outputs.append(fixture.call(["op": .string("tree")]))
        try await outputs.append(fixture.call(["op": .string("links")]))
        try await outputs.append(fixture.call(["op": .string("links"), "session_id": .string(lane.uuidString)]))
        for output in outputs {
            let text = String(describing: output)
            XCTAssertFalse(text.contains(outsider.uuidString), text)
            XCTAssertFalse(text.contains(secretName), text)
            XCTAssertFalse(text.contains(ghost.uuidString), "deleted sessions are reported as missing, without IDs")
        }
        let laneRow = try XCTUnwrap(outputs[2]["session"]?.objectValue)
        XCTAssertEqual(laneRow["link_count"], .int(1), "only the deleted-observer intent counts")
        XCTAssertEqual(
            laneRow["orphan_reasons"],
            .array([.string("link_intent_missing_session"), .string("observer_archived_or_deleted")])
        )
        let spawnedRow = try XCTUnwrap(outputs[3]["session"]?.objectValue)
        XCTAssertNil(spawnedRow["created_by_overseer_session_id"])
        XCTAssertEqual(spawnedRow["orphaned"], .bool(false), "an out-of-scope creator is hidden, not missing")
        do {
            _ = try await fixture.call(["op": .string("links"), "session_id": .string(outsider.uuidString)])
            XCTFail("focusing an outside session is refused uniformly")
        } catch {}
    }

    /// S2: explicit targets in an unloaded workspace get a per-item result; unknown ones stay uniform.
    func testExplicitUnloadedTargetsReportWorkspaceNotLoadedWithAProductionShapedProjector() async throws {
        let fixture = Fixture()
        let loaded = fixture.member("Loaded")
        let unloaded = UUID()
        // Production projectors only see loaded workspaces: the unloaded member is in history only.
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: unloaded, name: "Unloaded", workspaceID: UUID(), isLoaded: false,
            parentSessionID: fixture.overseer, lastActivityAt: fixture.now
        )]
        try fixture.grant()
        let reply = try await fixture.call(["op": .string("set_pin"), "targets": ids([loaded, unloaded]), "pinned": .bool(true)])
        XCTAssertEqual(reply["result"], .string("partial"))
        XCTAssertEqual(reply["changed_count"], .int(1))
        XCTAssertEqual(items(reply)[loaded.uuidString], "changed")
        XCTAssertEqual(items(reply)[unloaded.uuidString], "skipped")
        let only = try await fixture.call(["op": .string("set_pin"), "session_id": .string(unloaded.uuidString), "pinned": .bool(true)])
        XCTAssertEqual(only["result"], .string("not_applied"))
        XCTAssertEqual(items(only)[unloaded.uuidString], "skipped")
        do {
            _ = try await fixture.call(["op": .string("set_pin"), "session_id": .string(UUID().uuidString), "pinned": .bool(true)])
            XCTFail("an unknown session keeps the uniform denial")
        } catch {}
    }

    /// S3/S4: joining a group takes the group's own order value; a new group goes after the largest.
    func testSetGroupUsesExistingOrderValuesAndNewGroupsAppend() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        let c = fixture.member("C")
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.sidebarGroup = "Shared"
        fixture.organizer.states[x]?.sidebarGroupOrder = 7
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Shared")])
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 7)
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(b.uuidString), "group": .string("New")])
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 8)
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(c.uuidString), "group": .string("Newer")])
        XCTAssertEqual(fixture.organizer.states[c]?.sidebarGroupOrder, 9)
        XCTAssertFalse(fixture.organizer.written.contains(x))

        // Reordering two groups swaps only their values and writes only their carriers.
        _ = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Newer"), .string("New")]),
            "expected_order": .array([.string("New"), .string("Newer")])
        ])
        XCTAssertEqual(fixture.organizer.states[c]?.sidebarGroupOrder, 8)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 9)
        XCTAssertEqual(fixture.organizer.states[x]?.sidebarGroupOrder, 7)
        XCTAssertFalse(fixture.organizer.written.contains(x))
    }

    /// S8: only calls that changed something are replayed; a no-op is re-evaluated on retry.
    func testIdempotencyLedgerRecordsOnlyChangingResults() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", pinned: true)
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true),
            "idempotency_key": .string("pin-noop")
        ]
        let noop = try await fixture.call(args)
        XCTAssertEqual(noop["result"], .string("not_applied"))
        XCTAssertEqual(items(noop)[a.uuidString], "unchanged")
        fixture.organizer.states[a]?.isPinned = false
        let retry = try await fixture.call(args)
        XCTAssertNil(retry["idempotent_replay"])
        XCTAssertEqual(retry["result"], .string("applied"))
        XCTAssertEqual(items(retry)[a.uuidString], "changed")
        XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
    }

    /// Named pins without distinct explicit ranks move to the end of the ranked block; no pin outside
    /// the call is ever written, and undo restores the original sort exactly.
    func testReorderPinsWithUnrankedPinsNeverWritesOtherPinsAndUndoRestoresTheSort() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", pinned: true)
        let b = fixture.member("B", pinned: true, pinnedOrder: 0)
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.isPinned = true
        try fixture.grant()
        let original = try XCTUnwrap(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace))
        let reply = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids([a, b]), "expected_order": ids([b, a])
        ])
        XCTAssertEqual(reply["moved_to_ordered_block"], .bool(true))
        XCTAssertNil(reply["ranks_materialized"])
        XCTAssertEqual(Array(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace)?.prefix(2) ?? []), [a, b])
        XCTAssertFalse(fixture.organizer.written.contains(x))
        XCTAssertNil(fixture.organizer.states[x]?.pinnedOrder)

        let token = try XCTUnwrap(reply["undo_token"]?.stringValue)
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), original)
        XCTAssertNil(fixture.organizer.states[a]?.pinnedOrder)
        XCTAssertFalse(fixture.organizer.written.contains(x))
    }

    // MARK: - Commit-time run-state races

    private func reason(_ reply: [String: Value], _ id: UUID) -> String? {
        (reply["items"]?.arrayValue ?? []).compactMap(\.objectValue)
            .first { $0["session_id"] == .string(id.uuidString) }?["reason"]?.stringValue
    }

    /// A target that starts running while its stash is suspended is refused at commit time, in this
    /// or another window; with `control` the same race archives.
    func testArchiveRechecksMembershipAfterStashPreparation() async throws {
        let fixture = Fixture()
        let target = fixture.member("Moving target")
        try fixture.grant([.observe, .organize])
        fixture.organizer.onStashSuspension = { id in
            fixture.provenance.add(id, parent: UUID(), workspace: fixture.workspace)
        }
        let reply = try await fixture.call(["op": .string("archive"), "session_id": .string(target.uuidString)])
        XCTAssertEqual(reply["changed_count"], .int(0))
        XCTAssertEqual(fixture.organizer.states[target]?.isArchived, false)
    }

    func testArchiveChecksRunStateAtStashCommitTime() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let other = fixture.member("Other")
        let elsewhere = fixture.member("Elsewhere")
        try fixture.grant([.observe, .organize, .restructure])
        let organizer = fixture.organizer
        organizer.onStashSuspension = { id in
            if id == lane { organizer.states[lane]?.runState = .running }
            if id == elsewhere { organizer.otherWindowRunStates[elsewhere] = .running }
        }
        let reply = try await fixture.call(["op": .string("archive"), "targets": ids([lane, other, elsewhere])])
        XCTAssertEqual(reason(reply, lane), "requires_control")
        XCTAssertEqual(reason(reply, elsewhere), "requires_control", "running in another window counts")
        XCTAssertEqual(items(reply)[other.uuidString], "changed")
        XCTAssertEqual(organizer.states[lane]?.isArchived, false)
        XCTAssertEqual(organizer.states[elsewhere]?.isArchived, false)
        XCTAssertEqual(organizer.states[other]?.isArchived, true)

        let full = Fixture()
        let busy = full.member("Busy")
        try full.grant()
        let fullOrganizer = full.organizer
        fullOrganizer.onStashSuspension = { _ in fullOrganizer.states[busy]?.runState = .running }
        _ = try await full.call(["op": .string("archive"), "session_id": .string(busy.uuidString)])
        XCTAssertEqual(fullOrganizer.states[busy]?.isArchived, true, "control covers a target that started running")
    }

    /// Retire re-checks at stash commit time too.
    func testRetireArchiveChecksRunStateAtStashCommitTime() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        try fixture.grant([.observe, .organize, .restructure])
        let pending = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-race-1")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let organizer = fixture.organizer
        organizer.onStashSuspension = { _ in organizer.states[lane]?.runState = .running }
        await fixture.approveAndApply(cardID)
        let result = try XCTUnwrap(fixture.frontDoor.appliedResult(forConfirmation: cardID)?.objectValue)
        XCTAssertEqual(reason(result, lane), "requires_control")
        XCTAssertEqual(organizer.states[lane]?.isArchived, false)
    }

    /// Retire re-checks run state after each unlink suspension: a target that starts running is
    /// neither unlinked further nor archived.
    func testRetireStopsUnlinkingATargetThatStartsRunning() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let first = fixture.member("First")
        let second = fixture.member("Second")
        fixture.links.link(first, lane)
        fixture.links.link(second, lane)
        try fixture.grant([.observe, .organize, .restructure])
        let pending = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-race-2")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let organizer = fixture.organizer
        fixture.links.afterStop = { _ in organizer.states[lane]?.runState = .running }
        await fixture.approveAndApply(cardID)
        let result = try XCTUnwrap(fixture.frontDoor.appliedResult(forConfirmation: cardID)?.objectValue)
        XCTAssertEqual(reason(result, lane), "requires_control")
        XCTAssertEqual(result["result"], .string("partial"))
        XCTAssertEqual(result["committed_changes"], .bool(true))
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1, "no link is stopped after the target started running")
        XCTAssertEqual(fixture.links.live.count, 1)
        XCTAssertEqual(organizer.states[lane]?.isArchived, false)
        XCTAssertTrue(organizer.stopped.isEmpty)
    }

    /// S1: an index written under another schema leaves the scan incomplete (orphan detection off).
    func testSchemaMismatchedHistoryIndexMakesTheScanIncomplete() {
        let directory = URL(fileURLWithPath: "/tmp/history-fixture")
        func scan(schema: Int?, readFailed: Bool = false) -> HistoryInventoryScan {
            HistoryInventoryScan(
                workspaces: [HistoryWorkspaceScanResult(
                    workspaceDir: directory, workspaceName: "W", workspaceID: UUID(), records: [],
                    indexReadFailed: readFailed, indexSchemaVersion: schema
                )],
                diagnostics: []
            )
        }
        XCTAssertTrue(LiveAgentSessionInventorySource.isComplete(scan(schema: nil)))
        XCTAssertFalse(LiveAgentSessionInventorySource.isComplete(scan(schema: 7)))
        XCTAssertFalse(LiveAgentSessionInventorySource.isComplete(scan(schema: nil, readFailed: true)))
    }
}

// MARK: - DelegationCommitFenceTests regressions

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

// MARK: - SessionAdminInventoryReadTests regressions

@MainActor
final class SessionAdminInventoryReadTests: XCTestCase {
    private final class Flag {
        var value: Bool
        init(_ value: Bool) {
            self.value = value
        }
    }

    /// Exercises the production inventory source, not a replacement snapshot implementation.
    private actor Scanner: HistorySessionScanning {
        var queries: [String?] = []
        var budgets: [HistoryRequestBudget] = []
        var cancelOnScan = false
        var workspaces: [HistoryWorkspaceScanResult] = []
        var directRecords: [UUID: AgentSessionMetadataRecord] = [:]
        var directQueries: [UUID] = []

        func setDirectRecords(_ records: [AgentSessionMetadataRecord]) {
            directRecords = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        }

        func capturedDirectQueries() -> [UUID] {
            directQueries
        }

        func locateSession(sessionID: UUID, requestBudget: HistoryRequestBudget) async throws -> HistoryDirectSessionLookup {
            directQueries.append(sessionID)
            budgets.append(requestBudget)
            if cancelOnScan { throw CancellationError() }
            let location = directRecords[sessionID].map {
                HistoryDirectSessionLocation(record: $0, workspaceName: "Exact history", workspaceDir: URL(fileURLWithPath: "/tmp/inventory-direct"))
            }
            return HistoryDirectSessionLookup(location: location, diagnostics: [], isComplete: true)
        }

        func setWorkspaces(_ value: [HistoryWorkspaceScanResult]) {
            workspaces = value
        }

        func setCancellation() {
            cancelOnScan = true
        }

        func capturedQueries() -> [String?] {
            queries
        }

        func capturedBudgets() -> [HistoryRequestBudget] {
            budgets
        }

        func scanWorkspaces(matching workspace: String?, requestBudget: HistoryRequestBudget) async throws -> HistoryInventoryScan {
            queries.append(workspace)
            budgets.append(requestBudget)
            if cancelOnScan { throw CancellationError() }
            return HistoryInventoryScan(workspaces: workspaces)
        }

        func scanAllWorkspaces() async throws -> [HistoryWorkspaceScanResult] {
            XCTFail("inventory must use the budget-aware scanner seam")
            return []
        }

        func scanAllWorkspacesRefreshing() async throws -> [HistoryWorkspaceScanResult] {
            []
        }

        nonisolated func sessionsMatchingFilters(
            _: [HistoryWorkspaceScanResult], workspace _: String?, agentKind _: String?, model _: String?,
            filePath _: String?, from _: Date?, to _: Date?
        ) -> [HistoryFilteredSessionRecord] {
            []
        }

        func loadTranscriptForSearch(sessionID _: UUID, workspaceDir _: URL) async throws -> AgentTranscript {
            throw CancellationError()
        }

        func transcriptDerivedFieldsAreStale(
            for _: AgentSessionMetadataRecord, sessionID _: UUID, workspaceDir _: URL
        ) async -> Bool {
            false
        }
    }

    private func grant(
        runtime: DelegationScopeRuntime, caller: UUID, kind: DomainDelegationScopeKind
    ) throws -> DomainDelegationScopeRecord {
        let request = try runtime.requestScope(
            requesterSessionID: caller, requesterTabID: UUID(), kind: kind,
            capabilities: [.observe, .organize], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        return try runtime.approve(requestID: request.id).get()
    }

    func testWorkspaceReadPushesSelectorAndBudgetIntoProductionScannerWithoutClaimingGlobalCompleteness() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let workspace = UUID()
        let budget = HistoryRequestBudget.standalone()
        let snapshot = try await source.snapshot(read: .init(workspaceID: workspace, budget: budget))
        let queries = await scanner.capturedQueries()
        let budgets = await scanner.capturedBudgets()
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first, workspace.uuidString)
        XCTAssertTrue(budgets.first === budget)
        XCTAssertFalse(snapshot.isComplete, "workspace absence is not global deletion proof")
        XCTAssertTrue(snapshot.recordsComplete, "the selected workspace can still have complete record coverage")
    }

    func testWorkspaceInventoryUsesOwnerSelectedCustomLocationWithoutEnumeratingOtherWorkspaces() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-owner-location-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspaceID = UUID(), caller = UUID(), target = UUID()
        // Capture both URL representations before storage exists. An unhinted URL must keep
        // naming this same registered directory after Foundation recognizes it as a directory.
        let locations = [false, true].map { isDirectory in
            HistoryWorkspaceLocation(
                runtimeID: UUID(), workspaceID: workspaceID, name: "Custom inventory",
                directory: directory.appendingPathComponent("CustomWorkspace", isDirectory: isDirectory)
            )
        }
        let sessions = locations[0].directory.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONEncoder().encode(AgentSessionMetadataIndex(entries: [directRecord(id: target, parent: nil, workspace: workspaceID)]))
            .write(to: sessions.appendingPathComponent("AgentSessionIndex.json"))
        for location in locations {
            let scanner = HistorySessionScanner(
                applicationSupportRoot: directory,
                workspaceDirectoryProvider: { _ in XCTFail("workspace inventory must not enumerate the application root")
                    return []
                },
                workspaceLocations: .init(resolve: { selector in
                    guard selector == .id(workspaceID) else {
                        XCTFail("scope selector must reach the owner as its UUID")
                        return .unavailable
                    }
                    return .matched(location)
                })
            )
            let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspaceID))
            let handler = AgentSessionInventoryOperationHandler(
                source: source, scopeChain: { runtime.scopeChain(from: $0) },
                isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
                isLeaseCurrent: { runtime.isCurrent($0) }
            )
            let value = try await handler.perform(.init(
                request: .init(operation: .adminInventory, caller: .agentSession(caller)),
                scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
            ))
            let reply = try XCTUnwrap(value.objectValue)
            XCTAssertEqual(reply["total"], .int(1))
            XCTAssertEqual(reply["total_complete"], .bool(true))
            XCTAssertEqual(reply["history_complete"], .bool(true))
            XCTAssertEqual(reply["endpoints_complete"], .bool(false))
            let rows = try XCTUnwrap(reply["sessions"]?.arrayValue)
            XCTAssertEqual(rows.compactMap { $0.objectValue?["session_id"]?.stringValue }, [target.uuidString])
            XCTAssertEqual(rows.first?.objectValue?["workspace_id"], .string(workspaceID.uuidString))
            let indexReads = await scanner.indexDecodeCountForTesting
            let transcriptReads = await scanner.transcriptDecodeCountForTesting
            XCTAssertEqual(indexReads, 1)
            XCTAssertEqual(transcriptReads, 0)
        }
    }

    func testWorkspaceInventorySeparatesRecordCoverageFromUnknownOrganizationAndEndpoints() async throws {
        let scanner = Scanner()
        let stored = projectionWorkspace(count: 2)
        await scanner.setWorkspaces([stored])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: XCTUnwrap(stored.workspaceID)))
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        func read(_ filter: [String: Value]? = nil) async throws -> [String: Value] {
            let batch = AgentSessionAdministrationAuthorizedBatch(
                request: .init(
                    operation: .adminInventory, caller: .agentSession(caller),
                    arguments: filter.map { ["filter": .object($0)] } ?? [:]
                ), scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
            )
            let value = try await handler.perform(batch)
            return try XCTUnwrap(value.objectValue)
        }
        let result = try await read()
        XCTAssertEqual(result["total"], .int(2))
        XCTAssertEqual(result["total_complete"], .bool(true))
        XCTAssertEqual(result["history_complete"], .bool(true))
        XCTAssertEqual(result["endpoints_complete"], .bool(false))
        for row in try XCTUnwrap(result["sessions"]?.arrayValue) {
            let object = try XCTUnwrap(row.objectValue)
            XCTAssertEqual(object["organization_complete"], .bool(false))
            XCTAssertNil(object["archived"])
            XCTAssertNil(object["pinned"])
            XCTAssertNil(object["group"])
            XCTAssertEqual(object["orphan_status_complete"], .bool(false))
        }
        let filters: [[String: Value]] = [["pinned": .bool(false)], ["archived": .bool(false)], ["group": .string("")]]
        for filter in filters {
            let filtered = try await read(filter)
            XCTAssertEqual(filtered["sessions"], .array([]))
            XCTAssertEqual(filtered["total_complete"], .bool(false), "unknown sidebar state may hide matches")
        }
        let projector = SpawnProvenanceDelegationMembershipProjector(source: SessionAdminScopeLifecycleTests.FakeProvenance())
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let mutation = Handler()
        frontDoor.register(mutation)
        let outcome = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            arguments: ["filter": .object(["pinned": .bool(false)]), "name": .string("Renamed")]
        ))
        guard case let .completed(value) = outcome else { return XCTFail("expected incomplete inventory outcome") }
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_incomplete"))
        XCTAssertFalse(mutation.performed, "unknown sidebar state must not produce a mutation or false no-matching result")
    }

    func testLoadedOnlyReadDoesNotOpenHistoryAndCannotProveOrphans() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
        let queries = await scanner.capturedQueries()
        XCTAssertTrue(queries.isEmpty)
        XCTAssertFalse(snapshot.isComplete)
    }

    func testProductionScannerCancellationPropagatesInsteadOfReturningEmptySuccess() async throws {
        let scanner = Scanner()
        await scanner.setCancellation()
        let readLinks = Flag(false)
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            readLinks.value = true
            return ([], [])
        })
        do {
            _ = try await source.snapshot(read: .init())
            XCTFail("cancelled scans must fail the operation")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        XCTAssertFalse(readLinks.value)
    }

    func testHandlerRechecksAuthorityAfterProductionRead() async throws {
        let scanner = Scanner()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: UUID()))
        let current = Flag(true)
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            current.value = false
            return ([], [])
        })
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { _ in current.value }, isLeaseCurrent: { _ in true }
        )
        let batch = AgentSessionAdministrationAuthorizedBatch(
            request: .init(operation: .adminInventory, caller: .agentSession(caller)), scope: scope,
            leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
        )
        do {
            _ = try await handler.perform(batch)
            XCTFail("revoked authority must not disclose even empty inventory")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
    }

    private final class Handler: AgentSessionAdministrationOperationHandler {
        let operations: Set<DomainAgentSessionTargetOperation>
        var performed = false
        var targets: [UUID] = []
        init(_ operations: Set<DomainAgentSessionTargetOperation> = [.adminRename]) {
            self.operations = operations
        }

        func perform(_ batch: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
            performed = true
            targets = batch.request.targetSessionIDs
            return .object(["result": .string("ok")])
        }
    }

    func testExactLoadedFrontDoorTargetAvoidsUnrelatedProductionHistoryScan() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        provenance.add(target, parent: nil, workspace: workspace)
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        _ = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            targetSessionIDs: [target], arguments: ["name": .string("Renamed")]
        ))
        let queries = await scanner.capturedQueries()
        XCTAssertTrue(queries.isEmpty)
        XCTAssertTrue(handler.performed)
    }

    func testAuthorizedExactGetDoesNotScanHistoryWhenLoadedProjectionDisappears() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .allSessions)
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        provenance.add(target, parent: nil, workspace: workspace)
        let core = AgentSessionAdministrationCore(
            scopes: runtime, projector: SpawnProvenanceDelegationMembershipProjector(source: provenance)
        )
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        core.register(handler)
        do {
            _ = try await core.perform(.init(
                operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
            ))
            XCTFail("an absent live projection must remain uniformly unavailable")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
        let queries = await scanner.capturedQueries()
        XCTAssertTrue(queries.isEmpty, "authorized exact get must not fall back to a global history scan")
    }

    func testFrontDoorRechecksAuthorityBeforeEmptyFilterEarlyResult() async throws {
        let scanner = Scanner()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: UUID()))
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            _ = runtime.release(scopeID: scope.id, caller: .agentSession(caller))
            return ([], [])
        })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: SessionAdminScopeLifecycleTests.FakeProvenance())
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        do {
            _ = try await frontDoor.perform(.init(
                operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
                arguments: ["filter": .object(["loaded": .bool(true)])]
            ))
            XCTFail("revocation must fence no_matching_sessions too")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
        XCTAssertFalse(handler.performed)
    }

    func testExactTabIdentityNeverUsesIndexFallbackOverDifferentActiveSession() {
        let requested = UUID()
        let other = UUID()
        var tab = ComposeTabState(activeAgentSessionID: other)
        XCTAssertFalse(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: tab.id))
        tab.activeAgentSessionID = nil
        XCTAssertTrue(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: tab.id))
        XCTAssertFalse(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: UUID()))
        tab.activeAgentSessionID = requested
        XCTAssertTrue(LiveAgentSessionInventorySource.exactTabMatches(tab, sessionID: requested, indexTabID: nil))
        // Active and stashed lookups intentionally use this same identity predicate.
    }

    private final class FailureSource: AgentSessionInventorySource {
        var afterRead: () -> Void = {}
        func snapshot() async -> DomainAgentSessionInventorySnapshot {
            .init(records: [], edges: [], isComplete: false)
        }

        func snapshot(read _: AgentSessionInventoryRead) async throws -> DomainAgentSessionInventorySnapshot {
            afterRead()
            throw AgentSessionInventoryReadFailure.budgetExceeded
        }
    }

    func testGranteeGetsTypedBudgetOutcomeButRevocationStillGetsUniformDenial() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: UUID()))
        let source = FailureSource()
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { record in
                runtime.record(id: record.id).map { $0.isActive && $0.generation == record.generation } ?? false
            }, isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let batch = AgentSessionAdministrationAuthorizedBatch(
            request: .init(operation: .adminInventory, caller: .agentSession(caller)), scope: scope,
            leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
        )
        let value = try await handler.perform(batch)
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_budget_exceeded"))
        XCTAssertEqual(value.objectValue?["retryable"], .bool(false))
        source.afterRead = { _ = runtime.release(scopeID: scope.id, caller: .agentSession(caller)) }
        do {
            _ = try await handler.perform(batch)
            XCTFail("revocation must not be mislabeled as an operational budget outcome")
        } catch is MCPError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testHistoryOnlyGetReturnsReadUnavailableInsteadOfAppliedSkippedMutation() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        let source = LoadedProjectionSource(records: [
            .init(
                sessionID: target,
                name: "History member",
                workspaceID: workspace,
                isLoaded: false,
                runState: .idle,
                lastActivityAt: Date()
            )
        ])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler([.adminGet])
        frontDoor.register(handler)
        guard case let .completed(value) = try await frontDoor.perform(.init(
            operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
        )) else { return XCTFail("history-only scope member must get a read-shaped outcome") }
        XCTAssertEqual(value.objectValue?["result"], .string("unavailable"))
        XCTAssertEqual(value.objectValue?["code"], .string("workspace_not_loaded"))
        XCTAssertNil(value.objectValue?["items"])
        XCTAssertFalse(handler.performed)
    }

    func testIncompleteEndpointCensusRefusesFilterWithRecoverableCode() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(target, parent: nil, workspace: workspace)
        let source = LoadedProjectionSource(records: [
            .init(
                sessionID: target,
                name: "Unknown endpoints",
                workspaceID: workspace,
                isLoaded: true,
                runState: .idle,
                lastActivityAt: Date()
            )
        ])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        guard case let .completed(value) = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            arguments: ["filter": .object(["has_links": .bool(false)])]
        )) else { return XCTFail("incomplete census must return a typed refusal") }
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_incomplete"))
        XCTAssertEqual(value.objectValue?["subreason"], .string("filter_needs_complete_census"))
        XCTAssertEqual(value.objectValue?["retryable"], .bool(false))
        XCTAssertFalse(handler.performed)
    }

    private final class LoadedProjectionSource: AgentSessionInventorySource {
        let source: LiveAgentSessionInventorySource?
        let records: [DomainAgentSessionInventoryRecord]
        let edges: [DomainAgentSessionInventoryEdge]
        var unresolvedSessions: [UUID: String] = [:]

        init(
            source: LiveAgentSessionInventorySource? = nil,
            records: [DomainAgentSessionInventoryRecord], edges: [DomainAgentSessionInventoryEdge] = []
        ) {
            self.source = source
            self.records = records
            self.edges = edges
        }

        func snapshot() async -> DomainAgentSessionInventorySnapshot {
            .init(records: records, edges: edges, isComplete: false, unresolvedSessions: unresolvedSessions)
        }

        func snapshot(read: AgentSessionInventoryRead) async throws -> DomainAgentSessionInventorySnapshot {
            if let source {
                let snapshot = try await source.snapshot(read: read)
                return .init(records: records, edges: snapshot.edges, isComplete: snapshot.isComplete)
            }
            return .init(
                records: records.filter { read.sessionIDs?.contains($0.sessionID) ?? true },
                edges: edges, isComplete: false, unresolvedSessions: unresolvedSessions
            )
        }
    }

    func testBoundedLoadedGetWithKnownSameScopeNeighborDoesNotPresentEmptyLinksOrChildren() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let child = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(caller, parent: nil, workspace: workspace)
        provenance.add(target, parent: nil, workspace: workspace)
        provenance.add(child, parent: target, workspace: workspace)
        let edge = DomainAgentSessionInventoryEdge(
            observerSessionID: target, targetSessionID: child, isLive: true, isPersisted: true
        )
        let source = LoadedProjectionSource(records: [
            .init(sessionID: target, name: "Target", workspaceID: workspace, isLoaded: true, runState: .idle, lastActivityAt: Date()),
            .init(
                sessionID: child,
                name: "Child",
                workspaceID: workspace,
                isLoaded: true,
                runState: .idle,
                parentSessionID: target,
                lastActivityAt: Date()
            )
        ], edges: [edge])
        let core = AgentSessionAdministrationCore(
            scopes: runtime, projector: SpawnProvenanceDelegationMembershipProjector(source: provenance)
        )
        core.register(AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        ))
        guard case let .completed(value) = try await core.perform(.init(
            operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
        )) else { return XCTFail("authorized loaded target must be readable") }
        let row = try XCTUnwrap(value.objectValue?["session"]?.objectValue)
        XCTAssertEqual(row["links_complete"], .bool(false))
        XCTAssertEqual(row["children_complete"], .bool(false))
        XCTAssertNil(row["links"], "unknown neighbor links must not be shown as factual empty arrays")
        XCTAssertNil(row["children"], "unknown children must not be shown as factual empty arrays")
        XCTAssertNil(row["link_count"])
        XCTAssertNil(row["roles"])
        XCTAssertEqual(value.objectValue?["history_complete"], .bool(false))
    }

    func testProjectionDeadlineCannotWidenNoLinksMutationFilter() async throws {
        let scanner = Scanner()
        await scanner.setWorkspaces([projectionWorkspace(count: 256)])
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let child = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(target, parent: nil, workspace: workspace)
        provenance.add(child, parent: target, workspace: workspace)
        let liveSource = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: {
            ([], [.init(observerSessionID: target, targetSessionID: child)])
        })
        let source = LoadedProjectionSource(source: liveSource, records: [
            .init(
                sessionID: target,
                name: "Linked target",
                workspaceID: workspace,
                isLoaded: true,
                runState: .idle,
                lastActivityAt: Date()
            )
        ])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in caller }
        )
        let handler = Handler()
        frontDoor.register(handler)
        let clock = ProjectionClock(stopAt: 80)
        let outcome = try await AgentSessionInventoryInvocation.budgetTaskLocal.withValue(clock.budget()) {
            try await frontDoor.perform(.init(
                operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
                arguments: ["filter": .object(["has_links": .bool(false)])]
            ))
        }
        guard case let .completed(value) = outcome else { return XCTFail("budget refusal must be a typed grantee-only outcome") }
        XCTAssertEqual(value.objectValue?["code"], .string("inventory_budget_exceeded"))
        XCTAssertEqual(value.objectValue?["subreason"], .string("request_budget_exhausted"))
        XCTAssertEqual(value.objectValue?["retryable"], .bool(false))
        XCTAssertFalse(handler.performed)
    }

    private final class ProjectionClock: @unchecked Sendable {
        let startedAt = ContinuousClock().now
        let lock = NSLock()
        var calls = 0
        let stopAt: Int
        let cancels: Bool

        init(stopAt: Int, cancels: Bool = false) {
            self.stopAt = stopAt
            self.cancels = cancels
        }

        func now() -> ContinuousClock.Instant {
            let stopped = lock.withLock {
                calls += 1
                return calls >= stopAt
            }
            if stopped, cancels { withUnsafeCurrentTask { $0?.cancel() } }
            return stopped && !cancels ? startedAt + .seconds(2) : startedAt
        }

        func budget() -> HistoryRequestBudget {
            HistoryRequestBudget(
                startedAt: startedAt, deadline: startedAt + .seconds(1), maxTurns: 1000,
                yieldEveryTurns: 64, maxIndexBytes: 1_000_000, maxIndexFileBytes: 1_000_000,
                maxTranscriptBytes: 1_000_000, maxTranscriptFileBytes: 1_000_000,
                nowProvider: { self.now() }
            )
        }
    }

    private func projectionWorkspace(count: Int) -> HistoryWorkspaceScanResult {
        let workspaceID = UUID()
        let records = (0 ..< count).map { index in
            AgentSessionMetadataRecord(
                id: UUID(), filename: "\(index).json", workspaceID: workspaceID, composeTabID: nil,
                name: "Record \(index)", savedAt: Date(), lastUserMessageAt: nil, itemCount: 0,
                transcriptProjectionCounts: nil, hasUnknownConversationContent: false,
                agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
                lastRunStateRaw: nil, autoEditEnabled: false, parentSessionID: nil,
                isMCPOriginated: false, serializationVersion: nil, observedFileSize: nil,
                observedFileModificationDate: nil, lastIndexedAt: Date()
            )
        }
        return HistoryWorkspaceScanResult(
            workspaceDir: URL(fileURLWithPath: "/tmp/inventory-projection-fixture"),
            workspaceName: "Projection", workspaceID: workspaceID, records: records,
            indexReadFailed: false, indexSchemaVersion: nil
        )
    }

    func testProjectionDeadlineFailsClosedAfterSuccessfulScan() async throws {
        let scanner = Scanner()
        await scanner.setWorkspaces([projectionWorkspace(count: 256)])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let clock = ProjectionClock(stopAt: 80)
        do {
            _ = try await source.snapshot(read: .init(budget: clock.budget()))
            XCTFail("deadline exhaustion must not return factual empty edges")
        } catch let failure as AgentSessionInventoryReadFailure {
            XCTAssertEqual(failure, .budgetExceeded)
        } catch { XCTFail("unexpected error: \(error)") }
    }

    func testCancellationDuringSuccessfulScanProjectionPropagates() async throws {
        let scanner = Scanner()
        await scanner.setWorkspaces([projectionWorkspace(count: 256)])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let clock = ProjectionClock(stopAt: 80, cancels: true)
        let task = Task { @MainActor in
            try await source.snapshot(read: .init(budget: clock.budget()))
        }
        do {
            _ = try await task.value
            XCTFail("cancellation must be checked within the record projection, not just around scan")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testCancellationDuringLinkAwaitDoesNotReturnSuccess() async throws {
        let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { [] }, links: {
            withUnsafeCurrentTask { $0?.cancel() }
            return ([], [])
        })
        let task = Task { @MainActor in
            try await source.snapshot(read: .init(loadedOnly: true))
        }
        do {
            _ = try await task.value
            XCTFail("cancellation after an await must propagate")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testSuccessiveReadsShareInvocationBudget() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let budget = HistoryRequestBudget.standalone()
        try await AgentSessionInventoryInvocation.budgetTaskLocal.withValue(budget) {
            _ = try await source.snapshot(read: .init())
            _ = try await source.snapshot(read: .init())
        }
        let budgets = await scanner.capturedBudgets()
        XCTAssertEqual(budgets.count, 2)
        XCTAssertTrue(budgets.allSatisfy { $0 === budget })
    }

    func testOutputWorkspaceAndLoadedPredicatesDoNotDiscardInScopeLinkEndpoints() {
        var filter = DomainAgentSessionInventoryFilter()
        filter.workspaceID = UUID()
        filter.loaded = true
        filter.hasLinks = false
        let read = AgentSessionInventoryRead.scoped(chain: [], filter: filter)
        XCTAssertNil(read.workspaceID, "an output workspace filter must not narrow all-sessions visibility")
        XCTAssertFalse(read.loadedOnly, "loaded output rows still need unloaded link endpoints")
    }

    func testOrdinaryAllSessionsWorkspaceSelectorPushesDownButEdgePredicateDoesNot() async throws {
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        var filter = DomainAgentSessionInventoryFilter()
        let workspace = UUID()
        filter.workspaceID = workspace
        let read = AgentSessionInventoryRead.scoped(chain: [], filter: filter)
        XCTAssertEqual(read.workspaceID, workspace)
        _ = try await source.snapshot(read: read)
        let queries = await scanner.capturedQueries()
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first, workspace.uuidString)
        filter.hasLinks = false
        XCTAssertNil(AgentSessionInventoryRead.scoped(chain: [], filter: filter).workspaceID)
    }

    func testInventoryReadPredicatesRefuseIncompleteCensusAndPartialRowsOmitNegativeFacts() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let target = UUID()
        let workspace = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
        let record = DomainAgentSessionInventoryRecord(
            sessionID: target, name: "Unknown endpoints", workspaceID: workspace, isLoaded: true,
            runState: .idle, lastActivityAt: Date()
        )
        let source = LoadedProjectionSource(records: [record])
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { record in
                runtime.record(id: record.id).map { $0.isActive && $0.generation == record.generation } ?? false
            }, isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let predicates: [[String: Value]] = [
            ["has_links": .bool(false)], ["orphaned": .bool(false)], ["role": .string("overseer")]
        ]
        for predicate in predicates {
            let batch = AgentSessionAdministrationAuthorizedBatch(
                request: .init(
                    operation: .adminInventory,
                    caller: .agentSession(caller),
                    arguments: ["filter": .object(predicate)]
                ), scope: scope,
                leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
            )
            let value = try await handler.perform(batch)
            XCTAssertEqual(value.objectValue?["code"], .string("inventory_incomplete"))
            XCTAssertNil(value.objectValue?["sessions"], "unknown endpoints must not yield actionable candidate IDs")
        }
        let snapshot = DomainAgentSessionInventorySnapshot(records: [record], edges: [], isComplete: false)
        let row = try XCTUnwrap(AgentSessionInventoryRendering.row(record, snapshot: snapshot, now: Date()).objectValue)
        XCTAssertNil(row["link_count"])
        XCTAssertNil(row["roles"])
        XCTAssertNil(row["orphaned"])
        XCTAssertEqual(row["links_complete"], .bool(false))
        XCTAssertEqual(row["orphan_status_complete"], .bool(false))
    }

    @MainActor
    private final class LoadedWindowFixture {
        let window: WindowState
        let runtime: MCPDomainRuntime
        let directory: URL
        let ownsRuntime: Bool
        var carriers: WorkspaceModel?
        var indexEntries: [UUID: AgentSessionIndexEntry] = [:]

        private func indexOwner(workspaceID: UUID) async throws -> AgentModeViewModel.SessionIndexOwner {
            let viewModel = window.agentModeViewModel
            // Injected view models use a legacy fixture host without workspace adoption observers.
            guard viewModel.canonicalWorkspaceHostPreparation != nil else {
                return viewModel.sessionIndexStore.latestSessionIndexOwner
                    .flatMap { $0.workspaceID == workspaceID ? $0 : nil }
                    ?? .init(workspaceID: workspaceID, activationEpoch: 1)
            }

            let adopted = await viewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceID)
            let owner = try XCTUnwrap(
                adopted ? viewModel.currentPaneOwner : nil,
                "Fixture must adopt workspace \(workspaceID) before installing carrier metadata"
            )
            await viewModel.test_waitForSessionListCacheRefresh()
            return try XCTUnwrap(
                owner.workspaceID == workspaceID && viewModel.currentPaneOwner == owner && !viewModel.isAwaitingWorkspaceAdoption ? owner : nil,
                "Fixture must retain the adopted workspace owner through its index refresh"
            )
        }

        private func installIndexSnapshot(owner: AgentModeViewModel.SessionIndexOwner, workspace: WorkspaceModel) {
            let viewModel = window.agentModeViewModel
            viewModel.test_installSessionIndexSnapshot(indexEntries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
            if viewModel.canonicalWorkspaceHostPreparation != nil {
                // Keep later workspace switches on the real workspace manager's identity.
                viewModel.test_setActiveWorkspaceIDForSessionIndex(nil)
                XCTAssertFalse(viewModel.isAwaitingWorkspaceAdoption, "Fixture metadata must preserve workspace adoption")
            }
        }

        /// Install a value-only census fixture after all asynchronous window activation work.
        /// An earlier window's unpublished test projection can otherwise be refreshed while
        /// the next fixture is being activated. No production inventory read is mocked here.
        func installCarriers() async throws {
            let expected = try XCTUnwrap(carriers)
            let owner = try await indexOwner(workspaceID: expected.id)
            let manager = window.workspaceManager
            let catalog = manager.workspaces.map { "\($0.id):ephemeral=\($0.isEphemeral)" }
            var current = try XCTUnwrap(
                manager.activeWorkspace,
                "window=\(window.windowID) closing=\(window.isClosing) activeID=\(String(describing: manager.activeWorkspaceID)) established=\(manager.hasEstablishedWorkspaceSelectionForTesting) expected=\(expected.id) catalog=\(catalog)"
            )
            XCTAssertEqual(current.id, expected.id, "fixture activation must still own its workspace")
            guard current.id == expected.id else { throw AgentSessionInventoryReadFailure.incomplete(.sessionsChangedDuringRead) }
            current.composeTabs = expected.composeTabs
            current.stashedTabs = expected.stashedTabs
            current.activeComposeTabID = expected.activeComposeTabID
            let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == current.id })
            window.workspaceManager.workspaces[index] = current
            window.promptManager.loadComposeTabsFromWorkspace(current, syncPromptText: true)
            installIndexSnapshot(owner: owner, workspace: current)
        }

        /// These carriers belong to a live window. Capture through its save owner so a
        /// deferred UI publication is recaptured instead of racing a caller-local proposal.
        ///
        /// Activation also schedules a post-switch Git-data root load. Its root expansion marks
        /// the workspace dirty and reaches the stored tab (`expandedFolders`) only on a later
        /// publication, without another version bump. If it lands during save preparation it
        /// is a second pending edit, and a fixture that deliberately spends the save's single
        /// retry on its own edit then exhausts it. Join the activation's load, and the main-queue
        /// work it scheduled, so this capture starts from a settled foreground.
        func persistActiveCarriers() async throws -> URL {
            let manager = window.workspaceManager
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            manager.markWorkspaceDirty()
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspace.id, source: WorkspaceSaveSource("inventoryFixture")
            )
            let persistedID: UUID? = if case let .persisted(workspaceID, _) = outcome {
                workspaceID
            } else {
                nil
            }
            XCTAssertEqual(try XCTUnwrap(persistedID, "Fixture save must persist: \(outcome)"), workspace.id)
            return manager.workspaceFileURL(for: workspace)
        }

        init(window: WindowState, runtime: MCPDomainRuntime, directory: URL, ownsRuntime: Bool = true) {
            self.window = window
            self.runtime = runtime
            self.directory = directory
            self.ownsRuntime = ownsRuntime
        }

        static func make(
            activeID: UUID, parentID: UUID?, stashedID: UUID? = nil,
            agentFactory: WindowStateCompositionFactory.AgentModeViewModelFactory? = nil,
            processRuntime: MCPDomainRuntime? = nil, commitCarriersBeforeActivation: Bool = false
        ) async throws -> LoadedWindowFixture {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-loaded-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // WindowState() is the legacy/no-runtime composition in these headless tests.
            // Persistent creation requires an explicitly started app authority; give this
            // fixture its own bounded storage and lifecycle rather than weakening that guard.
            let runtime = processRuntime ?? MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "inventory-loaded-\(UUID())",
                storageDirectory: directory.appendingPathComponent("runtime"),
                workspaceStorageDirectory: directory.appendingPathComponent("Workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            if processRuntime == nil { try await runtime.start() }
            let window = if let agentFactory {
                WindowState(
                    agentModeViewModelFactory: agentFactory,
                    contextBuilderProviderFactory: { _, _, _, _ in AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1) },
                    domainRuntime: runtime
                )
            } else { WindowState(domainRuntime: runtime) }
            let fixture = LoadedWindowFixture(window: window, runtime: runtime, directory: directory, ownsRuntime: processRuntime == nil)
            window.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                print("WORKSPACE_SAVE_CONFLICT \(fields.sorted { $0.key < $1.key })")
            }
            WindowStatesManager.shared.registerWindowState(window)
            do {
                await window.workspaceManager.awaitInitialized()
                let active = ComposeTabState(name: "Loaded", activeAgentSessionID: activeID)
                let stashed = stashedID.map { ComposeTabState(name: "Stashed", activeAgentSessionID: $0) }
                // Publish the blank workspace through this fixture's own runtime. The
                // presentation creation API derives a new path from process-wide preferences,
                // which may still describe another test fixture's workspace storage.
                var blank = WorkspaceModel(name: "Inventory loaded \(activeID)", repoPaths: [], isSavedWorkspace: true)
                let root = runtime.configuration.workspaceStorageDirectory
                let manager = window.workspaceManager
                let file = manager.workspaceFileURL(for: blank, baseRoot: root)
                blank.customStoragePath = file.deletingLastPathComponent()
                let authority = DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore, windowID: window.windowID, metadataPathPolicy: runtime.configuration.metadataPathPolicy
                )
                let published = try await authority.create(blank, fileURL: file)
                _ = try XCTUnwrap(published.disposition == .applied ? published : nil, "Fixture creation failed: \(published.diagnostic ?? "")")
                let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await projection.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                var workspace = try XCTUnwrap(manager.workspace(withID: blank.id))
                workspace.composeTabs = [active]
                workspace.stashedTabs = stashed.map { [StashedTab(tab: $0)] } ?? []
                workspace.activeComposeTabID = active.id
                if commitCarriersBeforeActivation {
                    fixture.carriers = workspace
                    let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: window.windowID)
                    let saved = try await authority.save(
                        workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace),
                        expectedWorkspaceRevision: nil, expectedContentDigest: nil
                    )
                    guard saved.disposition == .applied else { throw DomainWorkspaceAuthorityOperationError(outcome: saved) }
                    _ = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(
                            id: activeID, workspaceID: workspace.id, composeTabID: active.id, name: "Targeted child",
                            agentKind: AgentProviderKind.claudeCode.rawValue, agentModel: "", parentSessionID: parentID,
                            isMCPOriginated: parentID != nil
                        ), for: workspace
                    )
                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                }
                let switched = await window.workspaceManager.reactivateWorkspaceAfterReplacement(workspace, reason: "inventoryLoadedTreeTest")
                XCTAssertEqual(switched, .switched)
                let owner = try await fixture.indexOwner(workspaceID: workspace.id)
                if commitCarriersBeforeActivation {
                    let vm = window.agentModeViewModel
                    let session = await vm.ensureSessionReady(tabID: active.id, expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(session.permitsBoundOperationAndSave)
                    XCTAssertEqual(session.activeAgentSessionID, activeID)
                    XCTAssertEqual(session.parentSessionID, parentID)
                    return fixture
                }
                // Activation reloads the manager's canonical projection; it does not publish
                // arbitrary fields from the caller's local workspace value. Install carriers
                // after activation has settled, rather than assuming that value was accepted.
                var current = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                current.composeTabs = workspace.composeTabs
                current.stashedTabs = workspace.stashedTabs
                current.activeComposeTabID = workspace.activeComposeTabID
                let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == current.id })
                window.workspaceManager.workspaces[index] = current
                window.promptManager.loadComposeTabsFromWorkspace(current, syncPromptText: true)
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.composeTabs.map(\.activeAgentSessionID), [activeID])
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.count, stashedID == nil ? 0 : 1)
                let entries = ([active] + (stashed.map { [$0] } ?? [])).map { tab in
                    var entry = AgentSessionIndexEntry(
                        id: tab.activeAgentSessionID!, tabID: tab.id, name: tab.name, savedAt: Date(),
                        itemCount: 0, autoEditEnabled: false, hasUnknownConversationContent: false,
                        isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
                    )
                    entry.lastRunStateRaw = "idle"
                    entry.parentSessionID = tab.activeAgentSessionID == activeID ? parentID : UUID()
                    if tab.activeAgentSessionID != activeID { entry.organizationalParentID = activeID }
                    return entry
                }
                fixture.carriers = current
                fixture.indexEntries = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
                fixture.installIndexSnapshot(owner: owner, workspace: current)
                return fixture
            } catch { await fixture.cleanup()
                throw error
            }
        }

        func cleanup() async {
            if !ownsRuntime, let carriers { _ = await window.workspaceManager.deleteWorkspaceAsync(carriers) }
            await window.agentModeViewModel.test_retireAndCancelFixture()
            WindowStatesManager.shared.unregisterWindowState(window)
            await window.workspaceManager.debugDrainScheduledSaves()
            await window.tearDown()
            if ownsRuntime {
                let shutdown = await runtime.shutdown()
                XCTAssertEqual(shutdown.finalLifecycle, .stopped)
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// W0(b): actual saved hydration and scheduled idle dispatch, with no pre-dispatch refresh.
    func testQuietW0OrdinaryBaselineCurrencyAtActiveInactiveAndSavedHostDispatch() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            for placement in ["active", "inactive", "saved"] {
                let selectedID = UUID(), targetID = placement == "active" ? selectedID : UUID()
                let factory: WindowStateCompositionFactory.AgentModeViewModelFactory = { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
                        headlessProviderFactory: { _, _ in XCTFail("Dispatch must stop before a provider")
                            return AgentSessionLinkCapturingHeadlessProvider()
                        },
                        mcpServerEnabler: { false }, testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    return vm
                }
                let fixture = try await LoadedWindowFixture.make(
                    activeID: selectedID, parentID: nil, agentFactory: factory,
                    processRuntime: placement == "saved" ? AppDomainRuntimeComposition.shared.runtime : nil
                )
                addTeardownBlock { @MainActor in await fixture.cleanup() }
                var carriers = try XCTUnwrap(fixture.carriers)
                let selectedTab = try XCTUnwrap(carriers.composeTabs.first)
                let targetTab: ComposeTabState
                if placement == "inactive" {
                    targetTab = ComposeTabState(name: "Inactive W0", activeAgentSessionID: targetID)
                    carriers.composeTabs.append(targetTab)
                    fixture.carriers = carriers
                } else { targetTab = selectedTab }
                fixture.indexEntries[targetID] = AgentSessionIndexEntry(
                    id: targetID, tabID: targetTab.id, name: "Quiet W0", savedAt: .distantPast,
                    itemCount: 2, autoEditEnabled: false, hasUnknownConversationContent: false,
                    isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
                )
                try await fixture.installCarriers()
                if placement == "saved" { _ = try await fixture.persistActiveCarriers() }
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let rows = [
                    AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), kind: .user, text: "Ordinary request", sequenceIndex: 0),
                    AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 2), kind: .assistant, text: "Ordinary completion", sequenceIndex: 1)
                ]
                let url = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                    id: targetID, workspaceID: workspace.id, composeTabID: targetTab.id, name: "Quiet W0",
                    transcript: AgentTranscriptIO.buildTranscript(from: rows, terminalState: .idle),
                    agentKind: "openCode", lastRunState: "idle"
                ), for: workspace)
                addTeardownBlock { try? FileManager.default.removeItem(at: url) }
                let vm = fixture.window.agentModeViewModel
                let runtime: AgentSessionLinkExecutionRuntime
                let session: AgentTabSession
                if placement == "saved" {
                    let manager = WindowStatesManager.shared
                    let keys = KeyManager()
                    let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
                    manager.sessionLinkHost.beginPreparedOversightPreparation(targetID)
                    addTeardownBlock { @MainActor in manager.sessionLinkHost.endPreparedOversightPreparation(targetID) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(
                        targetID, providerEnvironment: .init(resources: .live(), settings: settings), isStillAuthorized: { true }
                    ).get()
                    let host = try XCTUnwrap(writer.scope.executableHost)
                    XCTAssertEqual(host.route.identity.kind, .independent)
                    addTeardownBlock { @MainActor in
                        let drain = host.beginFinalShutdown()
                        drain.startIfNeeded()
                        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
                        XCTAssertEqual(result, .released)
                    }
                    session = writer.session
                    runtime = try XCTUnwrap(host.scope.linkExecution)
                } else {
                    session = await vm.ensureSessionReady(tabID: targetTab.id)
                    runtime = vm.linkExecutionRuntime
                }
                XCTAssertEqual(session.activeAgentSessionID, targetID)
                if placement == "inactive" { XCTAssertNotEqual(vm.currentTabID, targetTab.id) }
                session.oversight.autoWakeOnUpdates = true
                let laterOrdinary = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 3), kind: .assistant, text: "Later ordinary completion", sequenceIndex: 2)
                session.appendItem(laterOrdinary)
                let endpoint = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: targetTab.id))
                let observed = expectation(description: "\(placement) actual routine idle boundary")
                var currentAtDispatch = false
                runtime.test_beforeRoutineIdleFollowUpStart = { candidate, _ in
                    XCTAssertTrue(candidate === session)
                    let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: candidate)
                    currentAtDispatch = AgentSessionTranscriptRefreshRuntime.canReuseDerivedTranscriptForSave(for: candidate, projectionProtection: protection)
                    XCTAssertEqual(candidate.transcript.turns.last?.conclusionActivityID, laterOrdinary.id)
                    XCTAssertEqual(candidate.transcript.turns.last?.completedAt, laterOrdinary.timestamp)
                    observed.fulfill()
                    return false
                }
                defer { runtime.test_beforeRoutineIdleFollowUpStart = nil }
                runtime.agentSessionLinkPublishPromptInventory(
                    AgentSessionLinkAutoWakeTests.inventory(observerSessionID: targetID, revision: 1), to: endpoint
                )
                runtime.agentSessionLinkPublishPassiveStatusNotices(
                    AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: endpoint), to: endpoint
                )
                await fulfillment(of: [observed], timeout: 5)
                XCTAssertTrue(currentAtDispatch, "\(placement): cannot silently manufacture baseline currency")
                XCTAssertNil(session.activeRunOwnership, "The observer hook cannot start a fake provider run")
                XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, selectedTab.id)
            }
        }
    }

    func testHistoricalAndStashedMetadataResolutionDoesNotChangeVisibleBindingOrHydrate() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let current = UUID(), historical = UUID(), stashed = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: current, parentID: nil, stashedID: stashed)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            let tab = try XCTUnwrap(fixture.carriers?.composeTabs.first)
            fixture.indexEntries[historical] = AgentSessionIndexEntry(
                id: historical, tabID: tab.id, name: "Historical", savedAt: .distantPast,
                itemCount: 0, autoEditEnabled: false, hasUnknownConversationContent: false,
                isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
            try await fixture.installCarriers()
            _ = try await fixture.persistActiveCarriers()
            // The production resolver point-reads the saved payload, not a sidebar index.
            let savedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            for id in [historical, stashed] {
                let carrier = try XCTUnwrap(fixture.indexEntries[id])
                var payload = AgentSession(
                    id: id, workspaceID: savedWorkspace.id, composeTabID: carrier.tabID,
                    name: carrier.name, agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
                )
                // The index and durable payload must describe the same provenance.
                payload.parentSessionID = carrier.parentSessionID
                payload.createdByOverseerSessionID = carrier.createdByOverseerSessionID
                payload.organizationalParentID = carrier.organizationalParentID
                payload.delegationScopeID = carrier.delegationScopeID
                let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: savedWorkspace)
                addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            }
            let vm = fixture.window.agentModeViewModel
            let requester = vm.session(for: tab.id)
            _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: current, on: requester, updateWorkspaceMetadata: true))
            requester.hasLoadedPersistedState = true
            requester.recordRestorationAuthoritative(.persistedPayloadApplied)
            _ = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: tab.id)
            let selected = fixture.window.promptManager.activeComposeTabID
            let runtimeCount = vm.sessions.count
            for id in [historical, stashed] {
                let location = try await AppSavedAgentSessionExecution.resolve(id, domain: fixture.runtime, isStillAuthorized: { true }).target
                XCTAssertEqual(location.entry.id, id)
                XCTAssertNotNil(location.carrier(in: savedWorkspace))
                XCTAssertFalse(WindowStatesManager.shared.sessionLinkHost.hasPreparedRuntime(id), "Metadata lookup must not create a runtime")
                if id == stashed {
                    // A conflicting durable claim, not a mutable sidebar replica, must fail closed.
                    let tab = ComposeTabState(activeAgentSessionID: id)
                    var duplicate = WorkspaceModel(name: "Conflicting saved identity", repoPaths: [])
                    duplicate.customStoragePath = fixture.directory.appendingPathComponent("conflicting-sessions")
                    duplicate.composeTabs = [tab]
                    duplicate.activeComposeTabID = tab.id
                    let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: 101)
                    let created = try await authority.create(duplicate, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: duplicate))
                    XCTAssertEqual(created.disposition, .applied)
                    var conflicting = AgentSession(id: id, workspaceID: duplicate.id, composeTabID: tab.id, name: "Conflicting")
                    conflicting.parentSessionID = UUID()
                    _ = try await AgentSessionDataService.shared.saveAgentSession(conflicting, for: duplicate)
                    do {
                        _ = try await AppSavedAgentSessionExecution.resolve(id, domain: fixture.runtime, isStillAuthorized: { true })
                        XCTFail("Conflicting saved carriers must not choose a writer")
                    } catch AgentSavedSessionTargetLoader.Failure.ambiguous {
                        XCTAssertFalse(WindowStatesManager.shared.sessionLinkHost.hasPreparedRuntime(id))
                    }
                }
            }
            XCTAssertTrue(AgentSessionLinkRuntimeBridge.shared.delegationScopes.pendingRequests(forTab: tab.id, sessionID: current).isEmpty)
            XCTAssertEqual(vm.sessions.count, runtimeCount)
            XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, selected)
            XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.composeTabs.first?.activeAgentSessionID, current)
        }
    }

    func testTargetedChildLinkUsesGlobalOrApprovedExactConsentAndReturnsActualOutcome() async throws {
        try await assertTargetedChildLink(global: true, ownChild: true)
        try await assertTargetedChildLink(global: true, ownChild: false)
        try await assertTargetedChildLink(global: false, ownChild: true)
        try await assertTargetedChildLink(global: false, ownChild: false)
    }

    func testTargetedPostLinkRevocationReturnsPartialAndRetainsRetryReceipt() async throws {
        try await assertTargetedChildLink(global: true, ownChild: true, revokeAfterLink: true)
    }

    func testFullAccessOffAfterLinkRevalidatesConsentBeforeDelivery() async throws {
        try await assertTargetedChildLink(global: true, ownChild: false, revokeAfterLink: true, disableAfterLink: true)
    }

    private func assertTargetedChildLink(global: Bool, ownChild: Bool, revokeAfterLink: Bool = false, disableAfterLink: Bool = false) async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let caller = UUID(), target = UUID()
            let parent = ownChild ? caller : UUID()
            var fullAccess = global
            let appRuntime = AppDomainRuntimeComposition.shared.runtime
            let observerFixture = try await LoadedWindowFixture.make(
                activeID: caller, parentID: nil, processRuntime: appRuntime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await observerFixture.cleanup() }
            let targetFixture = try await LoadedWindowFixture.make(
                activeID: target, parentID: parent, processRuntime: appRuntime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await targetFixture.cleanup() }
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let previousGlobal = bridge.delegationScopes.isGlobalAutoApproveEnabled
            bridge.delegationScopes.isGlobalAutoApproveEnabled = { fullAccess }
            var decisions: [String] = []
            bridge.delegationScopes.test_scopeDecision = { _, text in decisions.append(text) }
            addTeardownBlock { @MainActor in
                bridge.test_afterTargetedLink = nil
                bridge.delegationScopes.test_scopeDecision = nil
                for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == caller {
                    bridge.delegationScopes.revoke(scopeID: scope.id)
                }
                bridge.delegationScopes.isGlobalAutoApproveEnabled = previousGlobal
            }
            for (fixture, id, parent) in [(observerFixture, caller, UUID?.none), (targetFixture, target, Optional(parent))] {
                let vm = fixture.window.agentModeViewModel
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                vm.test_refreshSessionListCache(for: workspace)
                await vm.test_waitForSessionListCacheRefresh()
                let entry = try XCTUnwrap(vm.ownerValidatedSessionIndex[id], "The real sidecar must refresh the owning index")
                XCTAssertEqual(entry.parentSessionID, parent)
            }
            let observerTab = try XCTUnwrap(observerFixture.carriers?.composeTabs.first)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(observerFixture.window.agentModeViewModel, tabID: observerTab.id)
            if revokeAfterLink {
                bridge.test_afterTargetedLink = {
                    if disableAfterLink { fullAccess = false
                        return
                    }
                    for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == caller {
                        bridge.delegationScopes.revoke(scopeID: scope.id)
                    }
                }
            }
            if !global, !ownChild {
                let targetTab = try XCTUnwrap(targetFixture.carriers?.composeTabs.first)
                let targetEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(targetFixture.window.agentModeViewModel, tabID: targetTab.id)
                let refusal = await bridge.addDelegatedMonitorLink(
                    observerEndpoint: endpoint,
                    targetEndpoint: targetEndpoint,
                    authorization: .init(isCurrent: { true })
                )
                XCTAssertEqual(refusal, .failed(.childSession), "OFF: another parent's child is not linkable without applicable consent")
            }
            if global, ownChild, !revokeAfterLink {
                // Both canonical writers remain exact while the sidebar has neither row.
                for (fixture, id) in [(observerFixture, caller), (targetFixture, target)] {
                    let vm = fixture.window.agentModeViewModel
                    let owner = try XCTUnwrap(vm.sessionIndexStore.sessionIndexOwner)
                    let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                    vm.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
                    XCTAssertNil(vm.ownerValidatedSessionIndex[id])
                }
            }
            let key = UUID().uuidString
            let response = await bridge.requestTargetedOversight(observer: endpoint, targetSessionID: target, message: revokeAfterLink ? "must not dispatch" : nil, idempotencyKey: key)
            if global {
                XCTAssertEqual(response.objectValue?["result"], .string(revokeAfterLink ? "partial" : "applied"), "\(response)")
                if revokeAfterLink {
                    XCTAssertEqual(response.objectValue?["code"], .string("scope_revoked"))
                    XCTAssertNotNil(response.objectValue?["link_id"]?.stringValue)
                    XCTAssertEqual(response.objectValue?["retryable"], .bool(false))
                    let replay = await bridge.requestTargetedOversight(observer: endpoint, targetSessionID: target, message: "must not dispatch", idempotencyKey: key)
                    XCTAssertEqual(replay, response, "A retry inspects the existing receipt, never starts the task again")
                }
            } else {
                XCTAssertEqual(response.objectValue?["result"], .string("approval_requested"))
                let before = await bridge.delegationActiveLink(observerSessionID: caller, targetSessionID: target)
                XCTAssertNil(before, "Neither parenthood nor a UUID bypasses the OFF-mode card")
                let requestID = try XCTUnwrap(response.objectValue?["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                _ = try bridge.delegationScopes.approve(requestID: requestID).get()
                try await AsyncTestWait.waitUntil("approved child link outcome") { decisions.contains { $0.contains("linked;") || $0.contains("link_refused") } }
            }
            if !revokeAfterLink {
                let link = await bridge.delegationActiveLink(observerSessionID: caller, targetSessionID: target)
                XCTAssertNotNil(link)
            }
        }
    }

    func testReducedTargetApprovalReportsTheMissingCapabilitiesWithoutDelivering() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let runtime = AppDomainRuntimeComposition.shared.runtime
            // Both sides need canonical carriers: target preparation may refresh the shared
            // catalog before reduced consent is evaluated. It must not erase the observer.
            let observerFixture = try await LoadedWindowFixture.make(
                activeID: UUID(), parentID: nil, processRuntime: runtime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await observerFixture.cleanup() }
            let targetFixture = try await LoadedWindowFixture.make(
                activeID: UUID(), parentID: nil, processRuntime: runtime, commitCarriersBeforeActivation: true
            )
            addTeardownBlock { @MainActor in await targetFixture.cleanup() }
            let vm = observerFixture.window.agentModeViewModel
            let tab = try XCTUnwrap(observerFixture.carriers?.composeTabs.first)
            let sessionID = try XCTUnwrap(tab.activeAgentSessionID)
            let session = try XCTUnwrap(vm.sessions[tab.id])
            XCTAssertTrue(session.permitsBoundOperationAndSave)
            XCTAssertEqual(session.persistentSessionBindingIdentity?.sessionID, sessionID)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: tab.id)
            let target = try XCTUnwrap(targetFixture.carriers?.composeTabs.first?.activeAgentSessionID)
            let bridge = AgentSessionLinkRuntimeBridge.shared
            var notices: [String] = []
            let previousGlobal = bridge.delegationScopes.isGlobalAutoApproveEnabled
            bridge.delegationScopes.isGlobalAutoApproveEnabled = { false }
            bridge.delegationScopes.test_scopeDecision = { _, text in notices.append(text) }
            addTeardownBlock { @MainActor in
                bridge.delegationScopes.test_scopeDecision = nil
                for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == sessionID {
                    bridge.delegationScopes.revoke(scopeID: scope.id)
                }
                bridge.delegationScopes.isGlobalAutoApproveEnabled = previousGlobal
            }
            let response = await bridge.requestTargetedOversight(observer: endpoint, targetSessionID: target, message: "say hi", idempotencyKey: UUID().uuidString)
            guard case let .string(rawID) = response.objectValue?["request_id"], let id = UUID(uuidString: rawID) else { return XCTFail("Expected one card; received \(response)") }
            _ = try bridge.delegationScopes.approve(requestID: id, capabilities: [.observe]).get()
            try await AsyncTestWait.waitUntil("precise reduced-consent notice") { notices.contains { $0.contains("missing_capabilities=control,restructure") } }
            XCTAssertFalse(notices.contains { $0.contains("task_delivered") || $0.contains("caller_changed_or_scope_revoked") })
            let link = await bridge.delegationActiveLink(observerSessionID: sessionID, targetSessionID: target)
            XCTAssertNil(link, "Reduced consent must not establish a management link")
        }
    }

    func testIdleDecisionIndeterminateSaveIsFlaggedAndPersistedOnlyRetriesStartWithoutAnotherRow() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            for mode in ["indeterminate", "persisted", "exhausted"] {
                let indeterminate = mode == "indeterminate"
                let exhausted = mode == "exhausted"
                let controller = MonitorFakeNativeController()
                var starts = 0
                let factory: WindowStateCompositionFactory.AgentModeViewModelFactory = { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in fatalError("Unexpected Codex") },
                        claudeControllerFactory: { _, _, _, _ in starts += 1
                            return controller
                        },
                        mcpServerEnabler: { true }, testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    return vm // Real pending-policy installer and lease; no catalog-witness stub.
                }
                let requesterID = UUID()
                let fixture = try await LoadedWindowFixture.make(activeID: requesterID, parentID: nil, agentFactory: factory)
                var cleaned = false
                addTeardownBlock { @MainActor in if !cleaned { await fixture.cleanup() } }
                try await fixture.installCarriers()
                let vm = fixture.window.agentModeViewModel
                let tab = try XCTUnwrap(fixture.carriers?.composeTabs.first)
                let session = vm.session(for: tab.id)
                _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: requesterID, on: session, updateWorkspaceMetadata: true))
                session.hasLoadedPersistedState = true
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.selectedAgent = .claudeCode
                fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                try await AsyncTestWait.waitUntil("notification provider available") { fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
                _ = try await fixture.persistActiveCarriers()
                var writes = 0
                vm.test_setAgentSessionSaver { _, _, _ in
                    writes += 1
                    if indeterminate { throw CocoaError(.fileWriteOutOfSpace) }
                    if writes == 1 { session.mcpFollowUpRunPending = true } // Drift after row save, before start.
                    return fixture.directory.appendingPathComponent("notice.json")
                }
                let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, windows: { [fixture.window] }, notifyCatalogChanged: { _ in })
                runtime.test_suppressDecisionDelivery = false
                if exhausted { runtime.test_decisionStartRetryDelay = .milliseconds(1) }
                var notices: [String] = []
                runtime.test_scopeDecision = { _, text in notices.append(text) }
                let grantTarget = UUID()
                let request = try runtime.requestScope(
                    requesterSessionID: requesterID, requesterTabID: tab.id, kind: .session(targetSessionID: grantTarget),
                    capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
                ).get()
                _ = try runtime.approve(requestID: request.id).get()
                let targets = [UUID(), UUID()]
                for target in targets {
                    runtime.notifyOverseeContinuation(
                        sessionID: requesterID, tabID: tab.id, requestID: UUID(),
                        result: "oversee target=\(target.uuidString); linked", outcome: "linked", targetSessionID: target
                    )
                }
                let exactPayload = notices.joined(separator: "\n")
                XCTAssertEqual(notices.count, 3)
                XCTAssertFalse(try XCTUnwrap(notices.first).contains(grantTarget.uuidString))
                if indeterminate {
                    try await AsyncTestWait.waitUntil("uncertain save flagged, never requeued") {
                        session.items.contains { $0.kind == .error && $0.text.contains("save is unconfirmed") } && runtime.test_pendingDecisionCount == 0
                    }
                    XCTAssertGreaterThanOrEqual(writes, 2, "Both write and compensating removal failed")
                    XCTAssertEqual(starts, 0)
                    session.notifyStateChanged()
                    XCTAssertEqual(runtime.test_pendingDecisionCount, 0)
                    XCTAssertEqual(AgentModeViewModel.delegationDecisionOutcome(.blocked(.persistenceIndeterminate)), .indeterminate)
                } else {
                    try await AsyncTestWait.waitUntil("saved row remains owned for start-only retry") {
                        runtime.test_pendingDecisionStartCount == 1 || (exhausted && session.items.contains { $0.kind == .error && $0.text.contains("after five retries") })
                    }
                    let rows = session.items.filter { $0.kind == .user }
                    XCTAssertEqual(rows.count, 1)
                    let row = try XCTUnwrap(rows.first)
                    let encoded = try JSONEncoder().encode(AgentTranscriptRequestAnchor(from: row))
                    let restored = try JSONDecoder().decode(AgentTranscriptRequestAnchor.self, from: encoded).toItem()
                    let batch = try XCTUnwrap(AgentTranscriptRow.delegationBatch(for: restored))
                    XCTAssertEqual(batch.decisions.map(\.outcome), ["granted", "linked", "linked"])
                    XCTAssertEqual(batch.decisions.compactMap(\.targetSessionID), [grantTarget] + targets)
                    XCTAssertEqual(batch.decisions.map(\.text), notices)
                    XCTAssertEqual(batch.text, exactPayload)
                    XCTAssertEqual(row.text, exactPayload)
                    let lookalike = AgentChatItem.user(exactPayload)
                    let legacy = try JSONDecoder().decode(AgentTranscriptRequestAnchor.self, from: JSONEncoder().encode(AgentTranscriptRequestAnchor(from: lookalike))).toItem()
                    XCTAssertNil(AgentTranscriptRow.delegationBatch(for: lookalike))
                    XCTAssertNil(AgentTranscriptRow.delegationBatch(for: legacy))
                    XCTAssertEqual(starts, 0)
                    if exhausted {
                        try await AsyncTestWait.waitUntil("bounded retries visibly give up without another row") {
                            runtime.test_pendingDecisionCount == 0 && session.items.contains { $0.kind == .error && $0.text.contains("after five retries") }
                        }
                        XCTAssertEqual(starts, 0)
                        XCTAssertEqual(writes, 1)
                        session.mcpFollowUpRunPending = false
                        session.notifyStateChanged()
                        XCTAssertEqual(runtime.test_pendingDecisionCount, 0)
                    } else {
                        session.mcpFollowUpRunPending = false
                        try await AsyncTestWait.waitUntil("saved notice starts without another approval or append", timeout: 15) { await controller.sentCount == 1 }
                        let sent = await controller.sentMessages
                        XCTAssertEqual(sent, [exactPayload])
                        XCTAssertEqual(starts, 1)
                    }
                    XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.id), rows.map(\.id))
                    let failedStart = try AgentSessionLinkSendDelivery(targetItemID: XCTUnwrap(rows.first?.id), acceptedAt: Date(), deliveryState: .runStartFailed, resultingRunState: "idle")
                    XCTAssertEqual(AgentModeViewModel.delegationDecisionOutcome(.delivered(failedStart)), .persisted(failedStart))
                }
                runtime.freezeForTermination()
                vm.test_setAgentSessionSaver { _, _, _ in fixture.directory.appendingPathComponent("notice.json") }
                await fixture.cleanup()
                cleaned = true
            }
        }
    }

    func testTargetedPostDeliveryRevocationReportsAcceptedPartialWithoutDuplicateTask() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "revoke-after-delivery")
    }

    func testExactTargetApprovalContinuesColdSavedLinkAndManagedTaskWithoutUserTurn() async throws {
        try await assertExactTargetFlow(placement: "current")
    }

    func testExactTargetApprovalPreparesHistoricalSessionWithoutRebindingVisibleTab() async throws {
        try await assertExactTargetFlow(placement: "historical")
    }

    func testExactTargetApprovalPreparesStashedSessionWithoutUnstashing() async throws {
        try await assertExactTargetFlow(placement: "stashed")
    }

    func testExactTargetApprovalPreparesInactiveWorkspaceWithoutSwitchingIt() async throws {
        try await assertExactTargetFlow(placement: "inactive")
    }

    private func humanSessionFactory(
        _ controller: MonitorFakeNativeController, onStart: @escaping @MainActor () -> Void
    ) -> WindowStateCompositionFactory.AgentModeViewModelFactory {
        { windowID, prompt, manager, server in
            let vm = AgentModeViewModel(
                testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                codexControllerFactory: { _, _, _, _, _, _ in fatalError("No Codex") },
                claudeControllerFactory: { _, _, _, _ in
                    onStart()
                    return controller
                },
                mcpServerEnabler: { true }, testMCPServer: server,
                testWorkspaceFileContextStore: prompt.workspaceFileContextStore
            )
            vm.promptManager = prompt
            vm.workspaceManager = manager
            return vm
        }
    }

    func testPeerWindowSendsTextWithoutConsumingTheWritersAttachments() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let controller = MonitorFakeNativeController()
            let fixture = try await LoadedWindowFixture.make(
                activeID: UUID(), parentID: nil, agentFactory: humanSessionFactory(controller) {}
            )
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            _ = try await fixture.persistActiveCarriers()
            let window = fixture.window, vm = window.agentModeViewModel
            let settings = window.apiSettingsViewModel
            let connected = settings.isClaudeCodeConnected, cli = settings.claudeCodeCLIStatus
            defer {
                settings.isClaudeCodeConnected = connected
                settings.test_setClaudeCodeCLIStatus(cli)
            }
            settings.isClaudeCodeConnected = true
            settings.test_setClaudeCodeCLIStatus(.binaryPresent)
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let created = try await vm.createHumanSessionWithoutActivation(
                sessionName: "Shared chat",
                selection: .init(role: .pair, agentRaw: "claudeCode", modelRaw: "claude-fable-5-2", reasoningEffortRaw: nil, modelParameterSelections: []),
                expectedWorkspaceID: workspace.id
            )
            guard case let .created(id, tab, _) = created else { return XCTFail("Expected a saved session") }
            let writer = try XCTUnwrap(vm.runtimeWriter(sessionID: id))
            let actions = try XCTUnwrap(AgentWindowSessionActions.live(writer.identity, tabID: tab))
            let session = writer.session
            let image = AgentFileAttachment(source: .localFile(path: fixture.directory.appendingPathComponent("private.png").path))
            let file = AgentTaggedFileAttachment(relativePath: "private.txt", displayName: "private.txt")
            session.pendingFileAttachments = [image]
            session.pendingTaggedFileAttachments = [file]
            vm.storeDraftText(for: tab, "owner draft")
            let result = await actions.submit("peer text only")
            guard result == .submitted else { return XCTFail("The peer should send its text: \(result)") }
            try await AsyncTestWait.waitUntil("peer message dispatch", timeout: 15) { await controller.sentCount == 1 }
            let messages = await controller.sentMessages
            XCTAssertTrue(messages.first?.contains("peer text only") == true)
            let row = try XCTUnwrap(session.items.last { $0.kind == .user })
            XCTAssertTrue(row.attachments.isEmpty)
            XCTAssertTrue(row.taggedFileAttachments.isEmpty)
            XCTAssertEqual(session.pendingFileAttachments, [image])
            XCTAssertEqual(session.pendingTaggedFileAttachments, [file])
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "owner draft")
            _ = await vm.cancelAgentRun(target: vm.makeRunCancelTarget(tabID: tab, session: session))
        }
    }

    private func verifyPendingChildWithdrawal(
        reader: AgentWindowSessionProjection, owner: AgentSessionRuntimeStore.Writer,
        actions: AgentWindowSessionActions, window: WindowState
    ) async throws {
        let store = window.agentModeViewModel.ui.sharedSession
        let original = store.resolveActions
        let session = owner.session
        let savedDraft = session.draftText
        var producer: AgentComposerStartCancellation?
        defer {
            store.resolveActions = original
            producer?.releaseProducer()
        }
        // Keep a real start claimed without allowing the provider to begin. The reader handles
        // acceptance and the normal Stop path owns withdrawal and restoration.
        store.resolveActions = { identity, tabID in
            guard identity == owner.identity, tabID == session.tabID else { return nil }
            return AgentWindowSessionActions(submit: { text, editor in
                guard let editor, editor.isCurrent(for: session),
                      let command = try? owner.admitCommand().get(),
                      let target = owner.scope.submissions.programmaticTarget(command)
                else { return .blocked(message: "Missing start target") }
                let attempt = AgentComposerSubmitAttempt(
                    id: UUID(), target: target, inputRevision: 0, noticeRevision: 0,
                    rawDraftSnapshot: text, draftOrigin: .peerWindow
                )
                guard case let .claimed(claim) = owner.scope.submissions.claim(attempt, command: command)
                else { return .blocked(message: "Start could not claim the writer") }
                claim.cancellation.peerInput = editor
                claim.cancellation.admitProducer()
                producer = claim.cancellation
                owner.scope.submissions.release(claim)
                return .submitted
            }, stop: actions.stop)
        }
        reader.draft.text = "Unsent turn"
        let submitted = await reader.send(reader.draft.text)
        store.resolveActions = original
        XCTAssertEqual(submitted, .submitted)
        XCTAssertTrue(reader.draft.text.isEmpty)
        let pending = try XCTUnwrap(producer)
        try await AsyncTestWait.waitUntil("Stop can withdraw the pending turn") {
            reader.transcript.snapshot?.turn.cancellation.expectedPendingComposerAttemptID == pending.attemptID
        }
        reader.draft.text = "Follow up after handoff"
        let target = try XCTUnwrap(reader.transcript.snapshot?.turn.cancellation)
        let stopped = await reader.stop(target)
        XCTAssertTrue(stopped)
        XCTAssertTrue(pending.isWithdrawn)
        XCTAssertEqual(reader.draft.text, "Unsent turn\nFollow up after handoff")
        XCTAssertEqual(session.draftText, savedDraft)
    }

    func testLiveSubagentChildHostInteractionSendStopQuestionAndAutoHandoff() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let controller = MonitorFakeNativeController()
            await controller.setSupportsCooperativeSteering(true)
            let fixture = try await LoadedWindowFixture.make(activeID: UUID(), parentID: nil)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            _ = try await fixture.persistActiveCarriers()
            let window = fixture.window
            let vm = window.agentModeViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
            XCTAssertTrue(adopted)
            let parentHost = vm.runtimeHost
            let parentActivation = try XCTUnwrap(parentHost.workspaceActivation)
            let parentTabID = try XCTUnwrap(window.promptManager.activeComposeTabID)
            let settings = window.apiSettingsViewModel
            let connected = settings.isClaudeCodeConnected, cli = settings.claudeCodeCLIStatus
            defer {
                settings.isClaudeCodeConnected = connected
                settings.test_setClaudeCodeCLIStatus(cli)
            }
            settings.isClaudeCodeConnected = true
            settings.test_setClaudeCodeCLIStatus(.binaryPresent)

            let parentSessionID = try XCTUnwrap(workspace.composeTabs.first(where: { $0.id == parentTabID })?.activeAgentSessionID)

            // Compose a genuine independent child AgentSessionRuntimeHost (retainedChildSessionID == childID, savedCarrierSessionID == nil).
            let allocation = AgentSessionCreationClaim(workspaceID: workspace.id)
            let childID = allocation.sessionID
            let routeResources = try XCTUnwrap(parentHost.route.makeChildExecutionRoute())
            let executionLease = try XCTUnwrap(routeResources.owner.acquire(.execution))
            let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
                FileManager.default.temporaryDirectory.path
            }
            let diagnostics = AppAgentSessionLinkCatalogEventSink()
            let perf = AppAgentModePerfRecorder()
            let childHost = AgentSessionRuntimeHost(
                route: routeResources.owner.route,
                executionRouteLease: executionLease,
                workspacePath: paths.sessionWorkspacePath,
                runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
                connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
                modelRouterSettingsStore: parentHost.modelRouterSettingsStore,
                catalogDiagnosticsSink: diagnostics,
                perfRecorder: perf,
                providerResources: parentHost.providerResources,
                claudeControllerFactory: { _, _, _, _ in controller }
            )
            await routeResources.owner.requestTerminalDisposal()
            addTeardownBlock { @MainActor in
                if !childHost.scope.hasReleasedWriterClaims {
                    let drain = childHost.beginAuthorizedRetirement()
                    _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                }
            }

            let childActivation = try await parentActivation.makeChildActivation(
                routeID: childHost.routeID, workspace: workspace, childSessionID: childID
            )
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id,
                workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { _ in "Live Subagent" },
                isSuppressed: { false },
                attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
            )
            let canonical = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspace.id) { id in
                guard let snapshot = await childActivation.authority.canonicalWorkspaceSnapshot(id),
                      snapshot.document.workspaceID == id, snapshot.health != .removed else { return nil }
                return try? WorkspaceModel.sessionWorkspace(from: snapshot.document)
            }
            childHost.scope.persistence.composition = storage.persistenceComposition(scope: childHost.scope, canonicalStorage: canonical)
            try await childHost.installWorkspaceActivation(
                childActivation, attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory,
                suppressesAttachmentPersistence: false
            )
            try await childActivation.retainHostFileResources(rootIDs: [])
            try childHost.installHostRunExecution(
                sessionTitle: { _ in "Live Subagent" },
                settings: parentHost.modelRouterSettingsStore,
                perf: perf,
                diagnostics: diagnostics
            )
            try await childHost.registerHostCatalog(service: routeResources.transport)
            childHost.scope.retainExecutableHost()

            let creation = try await AgentHostSessionCreation.publish(
                on: childHost,
                allocation: allocation,
                kind: .child(parentID: parentSessionID),
                name: "Live Subagent",
                connectionID: nil,
                validateSource: { true },
                sourceIsCurrent: { true },
                provesSource: { _ in true }
            )
            let childSession = creation.command.writer.session
            childSession.selectedAgent = .claudeCode
            childSession.selectedModelRaw = "claude-opus-4-6"
            childSession.selectedClaudeEffortRaw = "high"
            let committed = try await creation.commitConfiguredCreation()
            let childWriter = committed.writer
            let childTabID = childSession.tabID
            await controller.installOwnedRouteConnector { receipt in
                _ = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: childTabID)
            }

            // Refresh the window's workspace projection so the newly published subagent tab is visible in the sidebar.
            let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            let updatedWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertTrue(updatedWorkspace.composeTabs.contains { $0.id == childTabID && $0.activeAgentSessionID == childID })

            // Verify live headless actions resolve for the independent child host with no peer window to reveal.
            let liveActions = try XCTUnwrap(AgentWindowSessionActions.live(childWriter.identity, tabID: childTabID))
            XCTAssertNil(liveActions.reveal)

            // Mark the subagent as actively running and click it from the sidebar.
            let initialRunID = UUID()
            childSession.installRunID(initialRunID)
            childSession.runState = .running
            childHost.scope.presentation.runStateChanged(childSession)

            vm.setAgentModeActive(true)
            let sidebar = AgentSidebarActiveRowActions()
            sidebar.bind(agentModeVM: vm, promptManager: window.promptManager)
            let childRow = try XCTUnwrap(vm.agentChatsSidebarSessions(for: updatedWorkspace.composeTabs).first { $0.tabID == childTabID })
            sidebar.select(.init(
                session: childRow, workspaceID: workspace.id, isActive: false, runState: .running,
                attentionRunState: nil, oversight: .none, isSelected: false, showsSelectionPresentation: false,
                isInteractionEnabled: true, commandProgressKind: nil
            ))
            try await AsyncTestWait.waitUntil("clicking running subagent opens it in-pane") {
                vm.ui.sharedSession.current?.tabID == childTabID
            }
            XCTAssertNil(vm.ui.runningSessionTranscript.transcript, "Running subagent must not open the read-only modal sheet")
            XCTAssertEqual(window.promptManager.activeComposeTabID, childTabID)
            XCTAssertNil(vm.sessions[childTabID], "Opening the subagent in-pane must preserve the single writer")

            let projection = try XCTUnwrap(vm.ui.sharedSession.current)
            XCTAssertTrue(projection.isRetainedSession)
            XCTAssertTrue(projection.isSubagent)
            XCTAssertTrue(projection.canSend)
            XCTAssertEqual(projection.transcript.snapshot?.providerDisplayName, AgentProviderKind.claudeCode.displayName)
            XCTAssertEqual(projection.transcript.snapshot?.effortDisplayName, "High")
            XCTAssertEqual(projection.transcript.snapshot?.runState, .running)
            let originalTurn = try XCTUnwrap(projection.transcript.snapshot?.turn)
            let resolver = vm.ui.sharedSession.resolveActions
            vm.ui.sharedSession.resolveActions = { _, _ in nil }
            let refused = await projection.stop(originalTurn.cancellation)
            vm.ui.sharedSession.resolveActions = resolver
            XCTAssertFalse(refused, "A denied resolver must never fall through to the child host")
            XCTAssertEqual(childSession.runID, initialRunID)
            projection.draft.text = "Only in this window"

            // Switching away detaches the projection without disturbing the child host's independent lifetime.
            await window.promptManager.switchComposeTab(parentTabID)
            XCTAssertNil(vm.ui.sharedSession.current)
            XCTAssertTrue(childWriter.isCurrent)
            XCTAssertFalse(childHost.scope.isRetiring)
            XCTAssertEqual(childSession.runState, .running)

            // Switch back to the subagent tab and answer a pending ask_user question in-pane.
            await window.promptManager.switchComposeTab(childTabID)
            let reopened = try XCTUnwrap(vm.ui.sharedSession.current)
            XCTAssertEqual(reopened.tabID, childTabID)
            XCTAssertEqual(reopened.draft.text, "Only in this window")
            /// Reusing a provider request number after a reconnect creates a different Stop target.
            func pendingQuestion(generation: UInt64) -> AgentRequestUserInputRequest {
                AgentRequestUserInputRequest(
                    receipt: .fixture(.int(9), generation: generation), method: "item/tool/requestUserInput",
                    threadID: "t", turnID: "t", itemID: "i", questions: []
                )
            }
            childSession.pendingUserInputRequest = pendingQuestion(generation: 1)
            let obsoleteQuestion = AgentSessionRuntimeStore.captureSharedTurnTarget(for: childSession).cancellation
            childSession.pendingUserInputRequest = pendingQuestion(generation: 2)
            let stoppedReplacement = await reopened.stop(obsoleteQuestion)
            XCTAssertFalse(stoppedReplacement)
            XCTAssertEqual(childSession.pendingUserInputRequest?.receipt, pendingQuestion(generation: 2).receipt)
            childSession.pendingUserInputRequest = nil
            let detachedStop = await projection.stop(originalTurn.cancellation)
            XCTAssertFalse(detachedStop)
            XCTAssertEqual(childSession.runID, initialRunID)

            let question = AgentAskUserQuestion(
                id: "q1",
                header: "Confirm",
                question: "Proceed with subagent patch?",
                options: [
                    AgentAskUserOption(label: "Test", description: "Run tests"),
                    AgentAskUserOption(label: "Review", description: "Review changes")
                ],
                allowsMultiple: true,
                allowsCustom: false
            )
            let askInteraction = AgentAskUserInteraction(
                id: UUID(),
                title: "Subagent Question",
                context: nil,
                timeoutSeconds: 30,
                askedAt: Date(),
                questions: [question]
            )
            let childInteractions = try XCTUnwrap(childHost.scope.installedInteractions)
            let askTask = Task { @MainActor in
                try await childInteractions.askUser(command: committed, interaction: askInteraction)
            }
            defer { askTask.cancel() }
            try await AsyncTestWait.waitUntil("pending question surfaces in-pane") {
                if case let .askUser(pending) = reopened.transcript.snapshot?.pendingInteraction {
                    return pending.interaction.id == askInteraction.id && reopened.transcript.snapshot?.runState == .waitingForQuestion
                }
                return false
            }
            reopened.updateAskUserDraft(
                interactionID: askInteraction.id,
                questionID: "q1",
                draft: AgentAskUserDraft(selectedOptionLabels: ["Test"], customResponse: "")
            )
            // No event-loop turn between edits. The next edit must start with the first selection.
            var second = try XCTUnwrap(reopened.latestAnswer(interactionID: askInteraction.id, questionID: "q1"))
            second.selectedOptionLabels.append("Review")
            reopened.updateAskUserDraft(interactionID: askInteraction.id, questionID: "q1", draft: second)
            guard case let .askUser(answer)? = reopened.transcript.snapshot?.pendingInteraction else {
                return XCTFail("Expected immediate answer feedback")
            }
            XCTAssertEqual(answer.draftsByQuestionID["q1"]?.selectedOptionLabels, ["Test", "Review"])
            XCTAssertNil(reopened.latestAnswer(interactionID: UUID(), questionID: "q1"))
            reopened.resolveAskUserResponse(interactionID: askInteraction.id, skipAll: false)
            let askResponse = try await askTask.value
            XCTAssertFalse(askResponse.skipped)
            XCTAssertFalse(askResponse.timedOut)
            XCTAssertEqual(askResponse.answersByQuestionID["q1"]?.selectedOptions, ["Test", "Review"])

            // Clear the synthetic run ID and send a real turn through the child host's submission pipeline.
            _ = childSession.clearRunID(ifCurrent: initialRunID)
            childSession.runState = .completed
            // Hold prepared-oversight preparation briefly so we can send & stop before automatic handoff.
            WindowStatesManager.shared.sessionLinkHost.beginPreparedOversightPreparation(childID)
            var endedPreparation = false
            defer {
                if !endedPreparation {
                    WindowStatesManager.shared.sessionLinkHost.endPreparedOversightPreparation(childID)
                }
            }
            let staleSend = await reopened.send("late steer", expected: originalTurn)
            guard case .blocked = staleSend else { return XCTFail("A finished run must reject stale steering") }
            childSession.pendingHandoff.providerSwitchDelivery = .ready
            let handoff = await reopened.send("premature provider handoff")
            childSession.pendingHandoff.providerSwitchDelivery = nil
            XCTAssertEqual(handoff, .blocked(message: AgentSessionLinkSendFailure.providerHandoverNeedsReview.message))
            childSession.selectedAgent = .codexExec
            let control = await reopened.send("/computer-use off")
            childSession.selectedAgent = .claudeCode
            guard case .blocked = control else { return XCTFail("Local controls must never reach a provider") }
            XCTAssertFalse(childSession.items.contains { $0.text.contains("/computer-use off") })
            XCTAssertEqual(reopened.draft.text, "Only in this window")
            let sendResult = await reopened.send("start a fresh turn")
            XCTAssertEqual(sendResult, .submitted)
            try await AsyncTestWait.waitUntil("subagent turn dispatches through child host", timeout: 15) {
                await controller.sentCount == 1
            }
            let sentMessages = await controller.sentMessages
            XCTAssertTrue(sentMessages.first?.contains("start a fresh turn") == true)
            XCTAssertNil(vm.sessions[childTabID])

            try await AsyncTestWait.waitUntil("first turn is live and visible") {
                childSession.runState.isActive && !childSession.claudeExpectedTurnIDs.isEmpty
                    && reopened.transcript.snapshot?.turn == AgentSessionRuntimeStore.captureSharedTurnTarget(for: childSession)
            }
            let active = try XCTUnwrap(reopened.transcript.snapshot?.turn)
            let activeRunID = try XCTUnwrap(active.cancellation.expectedRunID)
            let staleStop = await reopened.stop(originalTurn.cancellation)
            XCTAssertFalse(staleStop)
            XCTAssertEqual(childSession.runID, activeRunID)
            // Stop between the claim and the workspace response must fence even an active steer.
            var fenced = false
            let observation = childHost.scope.presentation.observeTranscriptChanges(for: childSession) {
                guard !fenced, childSession.composerStartCancellation != nil else { return }
                fenced = true
                childSession.stopState.invalidateScheduledStarts()
            }
            let late = await reopened.send("discard this late steer", expected: active)
            observation.cancel()
            XCTAssertTrue(fenced)
            guard case .blocked = late else { return XCTFail("A stopped steer must not publish a row") }
            XCTAssertFalse(childSession.items.contains { $0.text.contains("discard this late steer") })
            XCTAssertEqual(childSession.runID, activeRunID)
            try await AsyncTestWait.waitUntil("reader receives the new Stop generation") {
                reopened.transcript.snapshot?.turn == AgentSessionRuntimeStore.captureSharedTurnTarget(for: childSession)
            }
            let steer = await reopened.send("steer live subagent", expected: reopened.transcript.snapshot?.turn)
            XCTAssertEqual(steer, .submitted)
            try await AsyncTestWait.waitUntil("second input reaches the same live provider", timeout: 15) {
                await controller.sentCount == 2
            }
            let deliveries = await controller.sentDeliveries
            let messages = await controller.sentMessages
            XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
            XCTAssertTrue(messages.last?.contains("steer live subagent") == true)
            XCTAssertEqual(childSession.runID, activeRunID)
            XCTAssertNil(vm.sessions[childTabID])
            let stopTarget = try XCTUnwrap(reopened.transcript.snapshot?.turn.cancellation)
            let stopped = await reopened.stop(stopTarget)
            XCTAssertTrue(stopped)
            try await AsyncTestWait.waitUntil("subagent run settles after stop") {
                !childSession.runState.isActive && childHost.scope.settlement(for: childSession).canJoinHostDrain
            }

            try await AsyncTestWait.waitUntil("reader sees settlement while preparation holds the writer") {
                reopened.transcript.snapshot?.canHandOffToLocalTab == true
            }
            XCTAssertTrue(vm.ui.sharedSession.current === reopened)
            // Releasing preparation must automatically move the tab onto the normal local host
            // without adopting the pinned child host as the window's workspace runtimeHost.
            try await verifyPendingChildWithdrawal(
                reader: reopened, owner: childWriter, actions: liveActions, window: window
            )
            WindowStatesManager.shared.sessionLinkHost.endPreparedOversightPreparation(childID)
            endedPreparation = true
            try await AsyncTestWait.waitUntil("idle child begins retiring after preparation ends") {
                childHost.scope.isRetiring
            }
            try await AsyncTestWait.waitUntil("retiring child releases the sole writer") {
                childHost.scope.hasReleasedWriterClaims
            }
            try await AsyncTestWait.waitUntil("selected tab acquires the exact local writer") {
                vm.ui.sharedSession.current == nil && vm.sessions[childTabID]?.activeAgentSessionID == childID
            }
            try await AsyncTestWait.waitUntil("local session finishes loading") {
                vm.sessions[childTabID]?.hasLoadedPersistedState == true
                    && vm.activeSessionLoadInProgressTabID == nil
            }
            XCTAssertTrue(vm.sessions[childTabID]?.qualifiedRestorationReadiness.isAuthoritative == true)
            XCTAssertTrue(vm.runtimeHost === parentHost, "Must never adopt a pinned child host as the window workspace host")
            XCTAssertEqual(vm.draftRuntime.text(for: childTabID), "Unsent turn\nFollow up after handoff")
        }
    }

    func testCommandCenterHumanCreationAndExistingSendLeaveRegularPresentationUnchanged() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            var starts = 0
            let controller = MonitorFakeNativeController()
            let factory = humanSessionFactory(controller) { starts += 1 }
            let fixture = try await LoadedWindowFixture.make(activeID: UUID(), parentID: nil, agentFactory: factory)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            _ = try await fixture.persistActiveCarriers()
            let window = fixture.window, vm = window.agentModeViewModel
            let priorConnected = window.apiSettingsViewModel.isClaudeCodeConnected
            let priorCLIStatus = window.apiSettingsViewModel.claudeCodeCLIStatus
            // The controller is fake; its provider availability must be fake too, rather than
            // depending on the developer's installed CLI/login or bypassing production admission.
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            window.apiSettingsViewModel.test_setClaudeCodeCLIStatus(.binaryPresent)
            defer {
                window.apiSettingsViewModel.isClaudeCodeConnected = priorConnected
                window.apiSettingsViewModel.test_setClaudeCodeCLIStatus(priorCLIStatus)
            }
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let tab = try XCTUnwrap(window.promptManager.activeComposeTabID)
            vm.storeDraftText(for: tab, "regular foreground draft")
            let initialAgent = vm.selectedAgent, initialModel = vm.selectedModelRaw
            let focused = window.isCurrentlyFocused
            let selection = AgentSessionLanePolicy.RoleSelection(
                role: .pair,
                agentRaw: "claudeCode",
                modelRaw: "claude-fable-5-2",
                reasoningEffortRaw: nil,
                modelParameterSelections: []
            )
            let created = try await vm.createHumanSessionWithoutActivation(sessionName: "CC human", selection: selection, expectedWorkspaceID: workspace.id)
            guard case let .created(sessionID, tabID, binding) = created else { return XCTFail("Expected a proven first save, got \(created)") }
            let session = try XCTUnwrap(vm.sessions[tabID])
            XCTAssertEqual(session.selectedAgent.rawValue, selection.agentRaw)
            XCTAssertFalse(session.isMCPOriginated)
            XCTAssertNil(session.mcpControlContext)
            XCTAssertNil(session.parentSessionID)
            XCTAssertNil(session.createdByOverseerSessionID)
            XCTAssertNil(session.organizationalParentID)
            XCTAssertNil(session.delegationScopeID)
            XCTAssertEqual(session.currentRestorationBindingToken, binding)
            XCTAssertEqual(session.restorationReadiness, .authoritative(binding, .freshBindingDurablyCreated))
            XCTAssertEqual(starts, 0, "Creation must not start a provider")
            XCTAssertEqual(window.promptManager.activeComposeTabID, tab)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.activeComposeTabID, tab)
            XCTAssertEqual(vm.currentTabID, tab)
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "regular foreground draft")
            let props = AgentComposerProjection.props(vm: vm, subject: .tab(tabID))
            XCTAssertEqual(props.currentTabID, tabID)
            XCTAssertEqual(props.selectedAgent, session.selectedAgent)
            XCTAssertEqual(props.attachments.attachments, session.pendingFileAttachments)
            XCTAssertEqual(props.autoEffortServiceName, vm.makeComposerProps().autoEffortServiceName)
            XCTAssertNil(props.stagedSlashCommand)
            let endpoint = try XCTUnwrap(vm.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID))
            let row = CommandCenterSessionRow(
                sessionID: sessionID, workspaceID: workspace.id, tabID: tabID, name: "CC human",
                provider: nil, attention: .idle, detail: nil, provenance: .live(endpoint, sequence: 0, observedAt: Date())
            )
            let settings = GlobalSettingsStore.shared
            let priorGate = settings.experimentalCommandCenter()
            defer { settings.setExperimentalCommandCenter(priorGate, commit: false) }
            settings.setExperimentalCommandCenter(false, commit: false)
            XCTAssertFalse(CommandCenterSubmissionHost.edit(row, .togglePin))
            settings.setExperimentalCommandCenter(true, commit: false)
            XCTAssertTrue(CommandCenterSubmissionHost.edit(row, .togglePin))
            XCTAssertTrue(window.promptManager.currentComposeTabs.first { $0.id == tabID }?.isPinned == true)
            XCTAssertTrue(CommandCenterSubmissionHost.edit(row, .rename("CC renamed")))
            XCTAssertEqual(window.promptManager.currentComposeTabs.first { $0.id == tabID }?.name, "CC renamed")
            let otherIncarnation = DomainAgentSessionLinkEndpointIdentity(
                windowID: endpoint.windowID, workspaceID: endpoint.workspaceID,
                tabID: endpoint.tabID, sessionID: endpoint.sessionID,
                persistentBindingGeneration: endpoint.persistentBindingGeneration,
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration &+ 1
            )
            let staleBindingRow = CommandCenterSessionRow(
                sessionID: sessionID, workspaceID: workspace.id, tabID: tabID, name: row.name,
                provider: nil, attention: .idle, detail: nil, provenance: .live(otherIncarnation, sequence: 0, observedAt: Date())
            )
            XCTAssertFalse(CommandCenterSubmissionHost.canEdit(staleBindingRow))
            XCTAssertFalse(CommandCenterSubmissionHost.edit(staleBindingRow, .rename("Must not rename another incarnation")))
            XCTAssertEqual(window.promptManager.currentComposeTabs.first { $0.id == tabID }?.name, "CC renamed")
            let staleRow = CommandCenterSessionRow(sessionID: sessionID, workspaceID: UUID(), tabID: tabID, name: "Wrong project", provider: nil, attention: .idle, detail: nil, provenance: row.provenance)
            XCTAssertFalse(CommandCenterSubmissionHost.edit(staleRow, .rename("Must not rename")))
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(vm.currentTabID, tab)
            let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: session))
            XCTAssertEqual(target.expectedSourceAgentSessionID, sessionID)
            XCTAssertEqual(target.route, .existingAgentSession)
            vm.storeDraftText(for: tabID, "CC actual human turn")
            let sent = await vm.submitUserTurnCreatingSessionIfNeeded(text: "CC actual human turn", target: target, createAndActivateSessionTab: {
                XCTFail("CC must never activate/create through Send")
                return nil
            })
            guard sent == .submitted else { return XCTFail("The production submit refused the fake connected provider: \(sent)") }
            try await AsyncTestWait.waitUntil("one native message dispatch", timeout: 15) { await controller.sentCount == 1 }
            let messages = await controller.sentMessages
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages[0].contains("CC actual human turn"))
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(window.promptManager.activeComposeTabID, tab)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "regular foreground draft")
            XCTAssertEqual(vm.selectedAgent, initialAgent)
            XCTAssertEqual(vm.selectedModelRaw, initialModel)
            XCTAssertEqual(window.isCurrentlyFocused, focused)
            _ = await vm.cancelAgentRun(target: vm.makeRunCancelTarget(tabID: tabID, session: session))
            // Exercise the real shared CC actions, not the compatibility model.send branch.
            let ccStore = AgentComposerUIStore(props: AgentComposerProjection.props(vm: vm, subject: .tab(tabID)))
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tabID), composerUI: ccStore, windowID: window.windowID)
            actions.storeDraft(tabID, "rejected from CC", 0)
            let blockedTarget = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tabID, session: session))
            let attempt = AgentComposerSubmitAttempt(id: UUID(), target: blockedTarget, inputRevision: 1, noticeRevision: 0, rawDraftSnapshot: "rejected from CC")
            guard case let .accepted(submission) = actions.send(attempt, "rejected from CC") else {
                return XCTFail("Exact inactive send refused")
            }
            XCTAssertTrue(ccStore.hasPendingSubmission(tabID: tabID))
            XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tab))
            actions.storeDraft(tabID, "newer typing", 0)
            window.apiSettingsViewModel.isClaudeCodeConnected = false
            let blocked = await submission.value
            guard case .blocked = blocked else { return XCTFail("Disconnected provider must reject before dispatch") }
            XCTAssertEqual(vm.draftRuntime.text(for: tabID), "rejected from CC\nnewer typing")
            XCTAssertFalse(ccStore.hasPendingSubmission(tabID: tabID))
            XCTAssertFalse(vm.ui.composer.hasPendingSubmission(tabID: tabID))
            XCTAssertFalse(session.isComposerSubmissionInFlight)
            XCTAssertEqual(vm.draftRuntime.text(for: tab), "regular foreground draft")
            XCTAssertEqual(vm.currentTabID, tab)
            XCTAssertEqual(starts, 1)
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            let priorAutoEdit = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
            defer { ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(priorAutoEdit) }
            var humanDraft = AgentComposerDraftState(text: "production host turn", agent: .claudeCode, model: selection.modelRaw)
            humanDraft.autoEdit = true
            let attachment = fixture.directory.appendingPathComponent("deliberate.txt")
            try Data("Command Center attachment".utf8).write(to: attachment)
            let receipt = await CommandCenterSubmissionHost.coordinator().send(
                target: .draft(projectID: workspace.id, draftID: humanDraft.id),
                text: humanDraft.text,
                windowID: window.windowID,
                selection: selection,
                attachments: [attachment],
                draftConfiguration: humanDraft
            )
            XCTAssertEqual(receipt.outcome, .sent, receipt.message ?? "production host receipt")
            let hostedID = try XCTUnwrap(receipt.sessionID)
            let hosted = try XCTUnwrap(CommandCenterSubmissionHost.owner(hostedID))
            XCTAssertTrue(hosted.session.autoEditEnabled)
            XCTAssertFalse(hosted.session.isMCPOriginated)
            XCTAssertEqual(hosted.session.restorationReadiness, .authoritative(hosted.binding, .freshBindingDurablyCreated))
            let firstTurn = try XCTUnwrap(hosted.session.items.first { $0.kind == .user })
            XCTAssertEqual(firstTurn.attachments.map(\.fileName), [attachment.lastPathComponent])
            try await AsyncTestWait.waitUntil("production host native dispatch", timeout: 15) { await controller.sentCount == 2 }
            XCTAssertEqual(vm.currentTabID, tab)
            XCTAssertEqual(window.promptManager.activeComposeTabID, tab)
            _ = await vm.cancelAgentRun(target: vm.makeRunCancelTarget(tabID: hosted.session.tabID, session: hosted.session))
        }
    }

    func testCommandCenterConversationLoadsExactInactiveTabWithoutChangingRegularPresentation() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let foregroundID = UUID(), targetID = UUID()
            var providerStarts = 0
            let factory: WindowStateCompositionFactory.AgentModeViewModelFactory = { windowID, prompt, manager, server in
                let vm = AgentModeViewModel(
                    testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                    codexControllerFactory: { _, _, _, _, _, _ in fatalError("Conversation loading must not start Codex") },
                    headlessProviderFactory: { _, _ in
                        providerStarts += 1
                        return AgentSessionLinkCapturingHeadlessProvider()
                    }, mcpServerEnabler: { false }, testMCPServer: server,
                    testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                )
                vm.promptManager = prompt
                vm.workspaceManager = manager
                return vm
            }
            let fixture = try await LoadedWindowFixture.make(activeID: foregroundID, parentID: nil, agentFactory: factory)
            addTeardownBlock { @MainActor in await fixture.cleanup() }
            let window = fixture.window, vm = window.agentModeViewModel
            let initial = try XCTUnwrap(fixture.carriers)
            let foregroundTab = try XCTUnwrap(initial.activeComposeTabID)
            if let prior = vm.sessions[foregroundTab] {
                prior.saveDebounceTask?.cancel()
                prior.persistedLoadTask?.cancel()
                await prior.persistedLoadTask?.value
            }
            _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: foregroundID, workspaceID: initial.id, composeTabID: foregroundTab, name: "Foreground",
                transcript: AgentTranscriptIO.buildTranscript(from: [.user("foreground conversation", sequenceIndex: 0)], terminalState: .idle),
                agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
            ), for: initial)
            vm.test_removeSession(tabID: foregroundTab)
            try await fixture.installCarriers()
            _ = await vm.ensureSessionReady(tabID: foregroundTab, reconnectActiveProviders: false)
            // Use the existing non-activating tab owner instead of manufacturing a document
            // replacement. Stashed carriers deliberately have no canonical runtime-owner route.
            let created = await window.promptManager.createBackgroundComposeTab(
                strategy: .blank, name: "Selected", freshAgentSessionID: targetID
            )
            let targetTab = try XCTUnwrap(created)
            await window.workspaceManager.awaitOwnSavesForWindowClose()
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertEqual(workspace.activeComposeTabID, foregroundTab)
            XCTAssertTrue(workspace.composeTabs.contains { $0.id == targetTab.id && $0.activeAgentSessionID == targetID })
            let rows = [AgentChatItem.user("selected conversation", sequenceIndex: 0), AgentChatItem.assistant("saved reply", sequenceIndex: 1)]
            let savedFile = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: targetID, workspaceID: workspace.id, composeTabID: targetTab.id, name: targetTab.name,
                transcript: AgentTranscriptIO.buildTranscript(from: rows, terminalState: .idle),
                agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
            ), for: workspace)
            fixture.carriers = workspace
            fixture.indexEntries[targetID] = AgentSessionIndexEntry(
                id: targetID, tabID: targetTab.id, name: targetTab.name, savedAt: Date(), itemCount: 2,
                autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
            try await fixture.installCarriers()
            vm.test_removeSession(tabID: targetTab.id)
            vm.storeDraftText(for: foregroundTab, "regular draft")
            let foregroundSnapshot = vm.ui.transcript.snapshot
            let selectedAgent = vm.selectedAgent
            let selectedModel = vm.selectedModelRaw
            let focus = window.isCurrentlyFocused
            let windows = WindowStatesManager.shared.allWindows.map(\.windowID)
            let selectedRow = CommandCenterSessionRow(
                sessionID: targetID, workspaceID: workspace.id, tabID: targetTab.id, name: "Selected",
                provider: nil, attention: .saved, detail: nil, provenance: .saved(recordedAt: Date())
            )
            let savedBytes = try Data(contentsOf: savedFile)
            XCTAssertNil(SessionAdminWindows.runtimeOwner(for: targetID))
            let conversation = CommandCenterConversationModel(isEnabled: { true }, load: {
                await CommandCenterConversationHost.load($0, isEnabled: { true }, workspaceStore: fixture.runtime.workspaceStore)
            })
            defer { conversation.stop() }
            conversation.select(selectedRow)
            try await AsyncTestWait.waitUntil("selected inactive conversation loaded", timeout: 10) {
                !conversation.isLoading
            }
            XCTAssertNil(conversation.message)
            XCTAssertTrue(try XCTUnwrap(conversation.snapshot).rows.contains { $0.text == "selected conversation" })
            XCTAssertEqual(conversation.selectedID, selectedRow.id)
            XCTAssertEqual(window.promptManager.activeComposeTabID, foregroundTab)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.count, 0)
            XCTAssertEqual(vm.ui.transcript.snapshot, foregroundSnapshot)
            XCTAssertEqual(vm.draftRuntime.text(for: foregroundTab), "regular draft")
            XCTAssertEqual(vm.selectedAgent, selectedAgent)
            XCTAssertEqual(vm.selectedModelRaw, selectedModel)
            XCTAssertEqual(window.isCurrentlyFocused, focus)
            XCTAssertEqual(WindowStatesManager.shared.allWindows.map(\.windowID), windows)
            XCTAssertEqual(providerStarts, 0)
            XCTAssertNil(conversation.snapshot?.windowID, "Saved history has no runtime action route")
            XCTAssertNil(vm.sessions[targetTab.id], "Browsing must not materialize the inactive session")
            XCTAssertNil(SessionAdminWindows.runtimeOwner(for: targetID))
            XCTAssertEqual(try Data(contentsOf: savedFile), savedBytes)
            // A separate explicit owner activation may later make this session live. The
            // conversation must then adopt that exact owner, never manufacture another.
            _ = await vm.ensureSessionReady(tabID: targetTab.id, reconnectActiveProviders: false)
            let canonical = try XCTUnwrap(SessionAdminWindows.runtimeOwner(for: targetID))
            conversation.refresh()
            try await AsyncTestWait.waitUntil("saved conversation follows explicit live owner", timeout: 10) {
                conversation.snapshot?.windowID == window.windowID
            }
            XCTAssertTrue(SessionAdminWindows.runtimeOwner(for: targetID)?.session === canonical.session)
            XCTAssertTrue(canonical.location.window === window)
            XCTAssertTrue(vm.sessions[targetTab.id] === canonical.session)
            canonical.session.appendItem(.assistant("background update", sequenceIndex: 10))
            conversation.refresh()
            XCTAssertTrue(try XCTUnwrap(conversation.snapshot).rows.contains { $0.text == "background update" })
            XCTAssertEqual(vm.ui.transcript.snapshot, foregroundSnapshot)
            XCTAssertEqual(window.promptManager.activeComposeTabID, foregroundTab)
            XCTAssertEqual(providerStarts, 0)
        }
    }

    func testCommandCenterCensusWitnessesPreparedOwnerWithoutPresentationOrAuthority() async throws {
        try await assertExactTargetFlow(placement: "historical", checksLookout: true)
    }

    func testLinkToInactiveSavedTabRequiresProofOfUnrelatedTemporaryWorkspaceAbsence() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let root = directory.appendingPathComponent("workspaces", isDirectory: true)
            let unrelated = root.appendingPathComponent("unrelated", isDirectory: true)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
            let missing = WorkspaceIndexEntry(
                id: UUID(), name: "Unrelated", customStoragePath: unrelated, isSystemWorkspace: false, isHiddenInMenus: false
            )
            try JSONEncoder().encode([missing]).write(to: root.appendingPathComponent("workspacesIndex.json"))
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "saved-link-\(UUID())", storageDirectory: directory,
                workspaceStorageDirectory: root, eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            try await runtime.start()
            do {
                try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                    let observerID = UUID(), targetID = UUID()
                    let fixture = try await LoadedWindowFixture.make(
                        activeID: observerID, parentID: nil, stashedID: targetID, processRuntime: runtime, commitCarriersBeforeActivation: true
                    )
                    let manager = WindowStatesManager.shared
                    manager.attachAgentSessionLinkBridge()
                    let host = SessionAdminWindowsStructureHost()
                    @MainActor func cleanup() async {
                        _ = await host.stopLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                        manager.sessionLinkHost.schedulePreparedOversightCleanup()
                        await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                        await fixture.cleanup()
                    }
                    do {
                        let workspace = try XCTUnwrap(fixture.carriers)
                        let tab = try XCTUnwrap(workspace.stashedTabs.first?.tab)
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: targetID, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name,
                            agentKind: AgentProviderKind.claudeCode.rawValue
                        ), for: workspace)
                        let before = await runtime.workspaceStore.snapshot()
                        XCTAssertEqual(before.unavailableWorkspaceIDs, [missing.id])
                        let refused = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                        guard case let .failed(message) = refused, message.hasPrefix("workspace_catalog_incomplete:") else {
                            throw SessionAdminHostError.invalid("An existing parent must block saved lookup: \(refused)")
                        }
                        XCTAssertFalse(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                        let link = await AgentSessionLinkRuntimeBridge.shared.delegationActiveLink(
                            observerSessionID: observerID, targetSessionID: targetID
                        )
                        XCTAssertNil(link)

                        // Only the on-disk evidence changes; the unavailable registration stays in the catalog.
                        try FileManager.default.removeItem(at: unrelated)
                        let result = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                        guard case .linked = result else { throw SessionAdminHostError.invalid("Saved link failed: \(result)") }
                        let command = try XCTUnwrap(SessionAdminWindows.command(for: targetID))
                        XCTAssertEqual(command.identity.workspaceID, workspace.id)
                        XCTAssertEqual(command.writer.session.tabID, tab.id)
                        XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, workspace.activeComposeTabID)
                        XCTAssertNil(fixture.window.agentModeViewModel.sessions[tab.id])
                        let after = await runtime.workspaceStore.snapshot()
                        XCTAssertEqual(after.unavailableWorkspaceIDs, before.unavailableWorkspaceIDs)
                        XCTAssertEqual(after.catalogRevision, before.catalogRevision)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: unrelated.path))
                    } catch {
                        await cleanup()
                        throw error
                    }
                    await cleanup()
                }
            } catch {
                _ = await runtime.shutdown()
                throw error
            }
            _ = await runtime.shutdown()
        }
    }

    func testCanonicalSavedOwnerIsReleasedAfterLinkRetirement() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let observerID = UUID(), targetID = UUID()
            let observerTab = ComposeTabState(name: "Observer", activeAgentSessionID: observerID)
            let historical = ComposeTabState(name: "Historical carrier", activeAgentSessionID: UUID())
            var workspace = WorkspaceModel(name: "Saved host retirement", repoPaths: [])
            workspace.composeTabs = [observerTab, historical]
            workspace.activeComposeTabID = observerTab.id
            // The observer and target must use the same runtime for the exact carrier proof.
            try await CanonicalSavedWorkspaceFixture.run(workspace) { canonical in
                let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                WindowStatesManager.shared.registerWindowState(window)
                let observerVM = window.agentModeViewModel
                let cleanup: @MainActor () async -> Void = {
                    await observerVM.test_retireAndCancelFixture()
                    await window.tearDown()
                    WindowStatesManager.shared.unregisterWindowState(window)
                }
                do {
                    for (id, tab) in [(observerID, observerTab), (targetID, historical)] {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(
                            AgentSession(id: id, workspaceID: canonical.id, composeTabID: tab.id, name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue),
                            for: canonical
                        )
                    }
                    await window.workspaceManager.awaitInitialized()
                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                    let switched = await window.workspaceManager.switchWorkspace(to: canonical, saveState: false)
                    XCTAssertTrue(switched.didSwitch)
                    let observer = await observerVM.ensureSessionReady(tabID: observerTab.id, expectedWorkspaceID: canonical.id)
                    XCTAssertTrue(observer.permitsBoundOperationAndSave)
                    let manager = WindowStatesManager.shared
                    manager.attachAgentSessionLinkBridge()
                    let host = SessionAdminWindowsStructureHost()
                    let windowCount = WindowState.windowCounter
                    let result = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    guard case .linked = result else { throw SessionAdminHostError.invalid("Canonical saved link failed: \(result)") }
                    let command = try XCTUnwrap(SessionAdminWindows.command(for: targetID))
                    let executable = try XCTUnwrap(command.writer.scope.executableHost)
                    XCTAssertEqual(executable.route.identity.kind, .independent)
                    XCTAssertEqual(command.writer.session.tabID, historical.id)
                    XCTAssertEqual(command.writer.session.activeAgentSessionID, targetID)
                    XCTAssertEqual(WindowState.windowCounter, windowCount)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, observerTab.id)
                    XCTAssertNil(observerVM.sessions[historical.id])
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    XCTAssertTrue(command.isCurrent, "A valid link must keep its original idle owner")
                    let stopped = await host.stopLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    guard case .stopped = stopped else { throw SessionAdminHostError.invalid("Canonical saved unlink failed: \(stopped)") }
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    try await AsyncTestWait.waitUntil("unlink drains original saved host", timeout: 5) {
                        executable.scope.hasReleasedWriterClaims && executable.scope.retainedDrain == nil && executable.route.isClosing
                    }
                    XCTAssertFalse(command.isCurrent)
                    XCTAssertNil(try SessionAdminWindows.command(for: targetID))
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    }

    func testRetiringManagedSavedLaneKeepsItsHostThroughArchiveAndReleasesIt() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let observerID = UUID(), targetID = UUID()
            let observerTab = ComposeTabState(name: "Observer", activeAgentSessionID: observerID)
            let targetTab = ComposeTabState(name: "Managed lane", activeAgentSessionID: targetID)
            var workspace = WorkspaceModel(name: "Saved lane archive", repoPaths: [])
            workspace.composeTabs = [observerTab, targetTab]
            workspace.activeComposeTabID = observerTab.id
            try await CanonicalSavedWorkspaceFixture.run(workspace) { canonical in
                let manager = WindowStatesManager.shared
                let host = SessionAdminWindowsStructureHost()
                let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
                let workspaceID = canonical.id
                manager.attachAgentSessionLinkBridge()
                manager.sessionLinkHost.beginPreparedOversightPreparation(observerID)
                let cleanup: @MainActor () async -> Void = {
                    await store.testSetBeforeWorkingPersistence(nil)
                    await store.testSetBeforeSavedPersistence(nil)
                    _ = await host.stopLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    manager.sessionLinkHost.endPreparedOversightPreparation(observerID)
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    let sessionIDs = Set([observerID, targetID])
                    let owners = AgentSessionRuntimeStore.shared.retainedExecutionHosts.filter { owner in
                        owner.workspaceActivation?.retainedCarrierSessionID.map(sessionIDs.contains) == true
                    }
                    for owner in owners {
                        guard let id = owner.workspaceActivation?.retainedCarrierSessionID else { continue }
                        _ = manager.sessionLinkHost.startSavedHostRetirement(owner, sessionID: id, destructive: false)
                    }
                    try? await AsyncTestWait.waitUntil("saved lane fixture releases both hosts", timeout: 5) {
                        owners.allSatisfy { $0.scope.hasReleasedWriterClaims && $0.scope.retainedDrain == nil }
                    }
                }
                do {
                    for (id, tab) in [(observerID, observerTab), (targetID, targetTab)] {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: id, workspaceID: workspaceID, composeTabID: tab.id, name: tab.name,
                            agentKind: AgentProviderKind.claudeCode.rawValue, lastRunState: AgentSessionRunState.idle.rawValue,
                            createdByOverseerSessionID: id == targetID ? observerID : nil
                        ), for: canonical)
                    }
                    let observer = try await manager.sessionLinkHost.prepareSavedOversightTarget(observerID, isStillAuthorized: { true }).get()
                    let endpoint = try XCTUnwrap(observer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: observerTab.id))
                    let linked = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    guard case .linked = linked else { throw SessionAdminHostError.invalid("Managed saved link failed: \(linked)") }
                    let command = try XCTUnwrap(SessionAdminWindows.command(for: targetID))
                    let executable = try XCTUnwrap(command.writer.scope.executableHost)
                    XCTAssertEqual(executable.workspaceActivation?.savedCarrierSessionID, targetID)
                    let initialSnapshot = await store.canonicalWorkspaceSnapshot(workspaceID)
                    XCTAssertNil(try XCTUnwrap(initialSnapshot).revisions.dirtyRevision)

                    // The link is gone when the archive reaches its journal write. Let ordinary
                    // unlinked-host cleanup finish a pass before authorizing that write.
                    await store.testSetBeforeWorkingPersistence { id in
                        guard id == workspaceID else { return }
                        await MainActor.run {
                            let activity = manager.workspaceActivityCoordinator
                            if let lease = activity.beginActivation(workspaceID: id) {
                                activity.endActivation(lease)
                                XCTFail("The canonical archive must fence activation through its journal write")
                            }
                            manager.sessionLinkHost.schedulePreparedOversightCleanup()
                        }
                        await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    }
                    let savedCheckpoint = expectation(description: "Archive reached its final workspace file write")
                    let targetTabID = targetTab.id
                    await store.testSetBeforeSavedPersistence { id in
                        guard id == workspaceID else { return }
                        defer { savedCheckpoint.fulfill() }
                        let claimHeld = await MainActor.run {
                            AgentSessionRuntimeStore.shared.hasLaneArchiveClaim(.init(workspaceID: workspaceID, tabID: targetTabID, sessionID: targetID))
                        }
                        XCTAssertTrue(claimHeld)
                        do {
                            try await AsyncTestWait.waitUntil("archive releases its dedicated route before the file write", timeout: 5) {
                                await MainActor.run {
                                    executable.scope.hasReleasedWriterClaims && executable.scope.retainedDrain == nil && executable.route.isClosing
                                }
                            }
                        } catch {
                            XCTFail(error.localizedDescription)
                        }
                    }
                    let retired = await AgentSessionLinkRuntimeBridge.shared.retireLane(observerEndpoint: endpoint, targetSessionID: targetID)
                    guard retired == .retired(sessionID: targetID) else {
                        throw SessionAdminHostError.invalid("Managed saved lane archive failed: \(retired)")
                    }
                    let activity = manager.workspaceActivityCoordinator
                    let lease = try XCTUnwrap(activity.beginActivation(workspaceID: workspaceID))
                    activity.endActivation(lease)
                    await fulfillment(of: [savedCheckpoint], timeout: 1)
                    XCTAssertTrue(executable.scope.isRetiring, "Committed archive starts the dedicated host drain")
                    let snapshot = await store.canonicalWorkspaceSnapshot(workspaceID)
                    let document = try XCTUnwrap(snapshot?.document)
                    let archived = try JSONDecoder().decode(WorkspaceModel.self, from: document.documentBytes)
                    XCTAssertEqual(archived.stashedTabs.map(\.tab.id), [targetTab.id])
                    XCTAssertEqual(archived.composeTabs.map(\.id), [observerTab.id])
                    XCTAssertFalse(command.isCurrent)
                    XCTAssertTrue(observer.isCurrent)
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    }

    func testPreparedOwnerRetirementBlocksAdmissionAndResumesLatestVisitAfterDrain() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "retire-during-visit")
    }

    func testPreparedOwnerFailedFinalSaveRetainsWriterAndVisitUntilExplicitRetry() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "retire-save-failure")
    }

    func testPreparedOwnerHandoffSaveFailureRetainsWriterWithoutCleanupRetryLoop() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "handoff-save-failure")
    }

    func testPreparedOwnerDeletionCommitReleasesPreviouslyBlockedDrain() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "delete-during-drain")
    }

    func testPreparedSavedOwnerHandsOffWhenUserVisitsHistory() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "visit")
    }

    func testPreparedSavedOwnerIsReleasedWhenUserRebindsCarrier() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "rebind")
    }

    func testPreparedSavedOwnerQuitDoesNotJoinBlockedWriterPastDeadline() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "blocked-termination")
    }

    func testPreparedSavedOwnerUsesLiveConnectionAuthorityAcrossDisconnectAndReconnect() async throws {
        try await assertExactTargetFlow(placement: "historical", checksConnectionChanges: true)
    }

    func testActiveManagedRunSurvivesCarrierSessionSwitch() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "switch", deferredFixturePublication: true)
    }

    func testActiveManagedRunSurvivesUnstash() async throws {
        try await assertExactTargetFlow(placement: "stashed", duringRun: "unstash")
    }

    func testActiveManagedRunAndSettingsLeaseSurviveSourceWindowClose() async throws {
        try await assertExactTargetFlow(placement: "inactive", duringRun: "close")
    }

    func testVisitDuringManagedRunAutomaticallyHandsOffAfterCompletion() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "visit-during", duringRun: "visit")
    }

    func testExactTargetApprovalAfterRequesterReconnectUsesProductionCatalog() async throws {
        try await assertExactTargetFlow(placement: "current", reconnectBeforeActivation: true)
    }

    func testManagedTaskOutlivesSixtySecondWatchAndStillResumesRequester() async throws {
        try await assertExactTargetFlow(placement: "historical", longWatch: true)
    }

    func testRearmedWatchStopsOnFailureWithoutDuplicateResult() async throws {
        try await assertExactTargetFlow(placement: "historical", longWatch: true, terminalStatus: .failed)
    }

    func testRearmedWatchAndActiveOwnerStopOnRevoke() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "revoke-active", longWatch: true)
    }

    func testRearmedWatchAndActiveOwnerStopOnDeletion() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "delete-active", longWatch: true)
    }

    func testRearmedWatchAndActiveOwnerStopWithinShutdownBudget() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "shutdown-active", longWatch: true)
    }

    private func assertExactTargetFlow(placement: String, retirement: String = "revoke", checksConnectionChanges: Bool = false, duringRun: String? = nil, longWatch: Bool = false, terminalStatus: NativeAgentRuntimeTurnStatus = .completed, reconnectBeforeActivation: Bool = false, deferredFixturePublication: Bool = false, checksLookout: Bool = false) async throws {
        // This is the full-access OFF approval-card flow. Never inherit the machine's real setting.
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { false }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        try await MCPSharedServerTestLease.shared.withLease { _ in
            // Fresh IDs: reusing a real session's UUID (the original T30 report) collides with the
            // signed-in user's saved sessions and history on a developer machine.
            let requesterID = UUID()
            let targetID = UUID()
            let controller = MonitorFakeNativeController()
            var providerStarts = 0
            let observerController = MonitorFakeNativeController()
            let realCatalog = placement == "current"
            let network = ServerNetworkManager.shared
            var connections: [UUID: PersistentMCPTestEndpoint] = [:]
            var targetRoutingConnections: [UUID: UUID] = [:]
            var registrations: [MCPDomainToolRegistrationHandle] = []
            var registeredWindows: Set<Int> = []
            var connectionTasks: [Task<Void, Never>] = []
            var connectionErrors: [String] = []
            let catalogChanged = realCatalog ? expectation(description: "Production activation emits tools/list_changed on the real requester socket") : nil
            catalogChanged?.assertForOverFulfill = false
            @MainActor func registerCatalog(_ server: MCPServerViewModel, windowID: Int) async throws {
                if registeredWindows.insert(windowID).inserted {
                    let registration = try await AppDomainRuntimeComposition.shared.register(server.windowMCPToolCatalogService)
                    registrations.append(registration.handle)
                }
            }
            if realCatalog { try await AppGlobalMCPServiceComposition.shared.ensureRegistered() }
            await network.setEnabled(true)
            await controller.installOwnedRouteConnector { receipt in
                // Only the requester is a real socket peer; using the same XCTest PID for both
                // controllers lets that peer consume the fake target's one-shot policy.
                if targetRoutingConnections[receipt.policyID] != nil { return }
                XCTAssertTrue(receipt.usesExplicitProviderContext)
                let route = try XCTUnwrap(receipt.routeOwner)
                let resolution = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: targetID)
                let writer: AgentSessionRuntimeStore.Writer? = if case let .unique(writer) = resolution { writer } else { nil }
                let target = try XCTUnwrap(writer)
                XCTAssertTrue(target.scope.executableHost?.route === route)
                targetRoutingConnections[receipt.policyID] = try await MonitorFakeNativeController.installFixtureRoute(
                    receipt, tabID: target.session.tabID
                )
            }
            addTeardownBlock { @MainActor in
                for task in connectionTasks {
                    await task.value
                }
                for (runID, connection) in connections {
                    connection.client.close()
                    await connection.connectionManager.stop()
                    await network.debugRemoveConnection(connection.connectionID)
                    await network.clearExpectedAgentPID(getpid(), for: AgentProviderKind.claudeMCPClientID, runID: runID)
                    await network.clearClientConnectionPolicy(for: AgentProviderKind.claudeMCPClientID, runID: runID)
                }
                for connectionID in targetRoutingConnections.values {
                    await network.debugRemoveConnection(connectionID)
                }
                for handle in registrations {
                    await AppDomainRuntimeComposition.shared.unregister(handle)
                }
            }
            @MainActor func providerFactory(_ controller: MonitorFakeNativeController, catalogPeer: Bool = false, onStart: @escaping @MainActor () -> Void) -> WindowStateCompositionFactory.AgentModeViewModelFactory {
                { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in fatalError("This fixture must never launch Codex") },
                        claudeControllerFactory: { runID, _, windowID, _ in
                            onStart()
                            if realCatalog, catalogPeer {
                                connectionTasks.append(Task { @MainActor in
                                    do {
                                        try await registerCatalog(server, windowID: windowID)
                                        // The external controller is fake; its socket peer is the
                                        // actual XCTest PID. Policy, route proof and tools/list
                                        // admission below are real, not a catalog projection stub.
                                        await network.registerExpectedAgentPID(getpid(), for: AgentProviderKind.claudeMCPClientID, runID: runID)
                                        connections[runID] = try await PersistentMCPTestEndpoint.make(
                                            label: "oversee-resumed", networkManager: network,
                                            clientName: AgentProviderKind.claudeMCPClientID,
                                            useProductionAgentAdmission: true,
                                            requiredToolNames: [MCPWindowToolName.agentSessionLink],
                                            retryCatalogDiscoveryForRunID: runID
                                        )
                                    } catch {
                                        let history = await network.debugRunRoutingHistoryPayload(runID: runID, limit: 20)
                                        connectionErrors.append("window=\(windowID) run=\(runID): \(error); routing=\(history)")
                                    }
                                })
                            }
                            return controller
                        },
                        // Keep real pending-policy arming: native PID leases must not see a no-op installer.
                        mcpServerEnabler: { true }, testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    // This disposable provider has no MCP process to register a tools/list reply.
                    // Supply only its transport/catalog witness; real scope/link authority stays live.
                    if !realCatalog {
                        let connectionID = UUID()
                        vm.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { [weak vm] runID, _, tabID in
                            guard let vm, let endpoint = vm.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) else { return nil }
                            let token = AgentSessionLinkRunCatalogRouteToken(
                                runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                                routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                            )
                            vm.linkExecutionRuntime.agentSessionLinkPublishRunCatalogProjection(.init(
                                runID: runID, routeToken: token, projectionRevision: 1,
                                hasAgentSessionLink: true, hasAnyActiveLink: true
                            ), to: endpoint)
                            return token
                        }
                        vm.test_agentSessionLinkCurrentRunCatalogRouteToken = { [weak vm] token, tabID in
                            // The synchronous fence receives the tab ID, not the run ID.
                            vm?.sessions[tabID]?.runID == token.runID
                                && vm?.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) == token.observerEndpoint
                        }
                    }
                    return vm
                }
            }
            let appRuntime = AppDomainRuntimeComposition.shared.runtime
            let observerFixture = try await LoadedWindowFixture.make(activeID: requesterID, parentID: nil, agentFactory: providerFactory(observerController, catalogPeer: true, onStart: {}), processRuntime: appRuntime)
            let targetFixture = try await LoadedWindowFixture.make(activeID: targetID, parentID: nil, processRuntime: appRuntime)
            addTeardownBlock { @MainActor in
                await targetFixture.cleanup()
                await observerFixture.cleanup()
                WindowStatesManager.shared.attachAgentSessionLinkBridge()
            }
            try await observerFixture.installCarriers()
            try await targetFixture.installCarriers()
            let observerVM = observerFixture.window.agentModeViewModel
            let observerTab = try XCTUnwrap(observerFixture.carriers?.composeTabs.first)
            let observer = observerVM.session(for: observerTab.id)
            observer.selectedAgent = .claudeCode
            _ = try XCTUnwrap(observerVM.test_installPersistentSessionBinding(sessionID: requesterID, on: observer, updateWorkspaceMetadata: true))
            observer.hasLoadedPersistedState = true
            observer.recordRestorationAuthoritative(.persistedPayloadApplied)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(observerVM, tabID: observerTab.id)
            let targetVM = targetFixture.window.agentModeViewModel
            let manager = WindowStatesManager.shared
            var sourceWorkspacePreparations = 0
            let keys = KeyManager()
            let targetSettings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
            targetSettings.isClaudeCodeConnected = true
            manager.sessionLinkHost.test_savedHostProviderEnvironments[targetID] = .init(
                resources: .live(), settings: targetSettings,
                claudeControllerFactory: { _, _, _, _ in
                    providerStarts += 1
                    return controller
                }
            )
            addTeardownBlock { @MainActor in
                manager.sessionLinkHost.test_savedHostProviderEnvironments.removeValue(forKey: targetID)
                if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: targetID),
                   let host = writer.scope.executableHost, host.route.identity.kind == .independent
                {
                    let drain = host.beginFinalShutdown()
                    drain.startIfNeeded()
                    _ = await drain.wait(until: .now.advanced(by: .seconds(15)))
                }
            }
            observerFixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
            try await AsyncTestWait.waitUntil("in-memory Claude availability", timeout: 5) {
                targetSettings.agentAvailability.claudeCodeAvailable
                    && observerFixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
            }
            let targetTab = try XCTUnwrap(targetFixture.carriers?.composeTabs.first)
            let workspaceIndex = try XCTUnwrap(targetFixture.window.workspaceManager.workspaces.firstIndex { $0.id == targetFixture.carriers?.id })
            let workspace = targetFixture.window.workspaceManager.workspaces[workspaceIndex]
            // Unlike the read-only inventory fixtures, this test dispatches a real write. Publish
            // both carriers through the workspace owner so a save cannot reload their older disk tabs.
            let targetManager = targetFixture.window.workspaceManager
            let targetPrompt = targetFixture.window.promptManager
            let nextFixtureView: FilesTab = targetPrompt.storedActiveSubView == .selected ? .context : .selected
            var fixturePreparations = 0
            if deferredFixturePublication {
                targetManager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, _ in
                    guard workspaceID == workspace.id else { return }
                    fixturePreparations += 1
                    if fixturePreparations == 1 {
                        targetPrompt.setActiveFilesTab(nextFixtureView, source: .user)
                    } else {
                        targetManager.publishActiveComposeTabSnapshot(commitToMemory: true)
                    }
                }
            }
            defer { targetManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let sourceWorkspaceURL = try await targetFixture.persistActiveCarriers()
            targetManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            if deferredFixturePublication {
                XCTAssertEqual(fixturePreparations, 2, "The active save must recapture one pending UI edit")
                let saved = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: Data(contentsOf: sourceWorkspaceURL), fileURL: sourceWorkspaceURL
                )
                XCTAssertEqual(saved.composeTabs.first { $0.id == targetTab.id }?.activeSubView, nextFixtureView)
            }
            _ = try await observerFixture.persistActiveCarriers()
            if let prior = targetVM.sessions[targetTab.id] {
                prior.saveDebounceTask?.cancel()
                prior.persistedLoadTask?.cancel()
                await prior.persistedLoadTask?.value
            }
            let savedURL = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                id: targetID, workspaceID: workspace.id, composeTabID: targetTab.id, name: "Never visited idle target",
                agentKind: "claudeCode", agentModel: "", isMCPOriginated: false
            ), for: workspace)
            addTeardownBlock { try? FileManager.default.removeItem(at: savedURL) }
            // Workspace activation can materialize the selected row. Remove only this disposable
            // runtime to reproduce the never-visited saved carrier, not a fake live endpoint.
            targetVM.test_removeSession(tabID: targetTab.id)
            if placement == "stashed" {
                // Exercise the real mutation owner rather than racing a caller-local stash
                // replacement against the domain workspace projection's save preparation.
                _ = await targetFixture.window.promptManager.stashTab(targetTab.id)
                let stashedWorkspace = try XCTUnwrap(targetFixture.window.workspaceManager.activeWorkspace)
                XCTAssertTrue(stashedWorkspace.stashedTabs.contains { $0.tab.id == targetTab.id })
                targetFixture.carriers = stashedWorkspace
                targetVM.test_removeSession(tabID: targetTab.id)
            } else if placement == "historical" {
                var placed = workspace
                placed.composeTabs[0].activeAgentSessionID = UUID()
                targetFixture.carriers = placed
                try await targetFixture.installCarriers()
                _ = try await targetFixture.persistActiveCarriers()
                targetVM.test_removeSession(tabID: targetTab.id)
            } else if placement == "inactive" {
                let created = try targetFixture.window.workspaceManager.createPersistentWorkspace(name: "Unrelated visible workspace", repoPaths: [])
                let other = try await created.publishedWorkspace()
                let switched = await targetFixture.window.workspaceManager.requestWorkspaceSwitch(to: other)
                XCTAssertEqual(switched, .switched)
                XCTAssertNotEqual(targetFixture.window.workspaceManager.activeWorkspaceID, workspace.id)
            }
            await targetFixture.window.workspaceManager.awaitOwnSavesForWindowClose()
            let sourceWorkspaceBytesBefore = try Data(contentsOf: sourceWorkspaceURL)
            targetFixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                sourceWorkspacePreparations += 1
            }
            let visibleWorkspaceBefore = try XCTUnwrap(targetFixture.window.workspaceManager.activeWorkspace)
            let windowIDsBefore = manager.allWindows.map(\.windowID)
            let focusedBefore = targetFixture.window.isCurrentlyFocused
            let selectedBefore = targetFixture.window.promptManager.activeComposeTabID
            let bridge = AgentSessionLinkRuntimeBridge.shared
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            // The production test launch can suppress continuity persistence. Use the fixture's
            // directory so this journey can assert that the real store retains the pair.
            let previousIntentStore = bridge.intentStore
            let continuityDirectory = observerFixture.directory.appendingPathComponent("continuity")
            let intentStore = AgentSessionOversightIntentStore(
                fileURL: continuityDirectory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: continuityDirectory.appendingPathComponent("Backups"), mode: .enabled
            )
            bridge.installIntentStore(intentStore)
            defer { bridge.installIntentStore(previousIntentStore) }
            let previousTimeout = bridge.test_overseeWatchTimeout
            var completedTimeouts = 0
            if longWatch {
                bridge.test_overseeWatchTimeout = { count in
                    completedTimeouts = count
                    // Exercise the authority's immediate timeout twice, then park on a real wait.
                    return count < 2 ? 0 : 60
                }
            }
            defer { bridge.test_overseeWatchTimeout = previousTimeout }
            var decisions: [String] = []
            bridge.delegationScopes.test_scopeDecision = { _, text in decisions.append(text) }
            let wasSuppressed = bridge.delegationScopes.test_suppressDecisionDelivery
            bridge.delegationScopes.test_suppressDecisionDelivery = false
            addTeardownBlock { @MainActor in
                bridge.delegationScopes.test_scopeDecision = nil
                bridge.delegationScopes.test_suppressDecisionDelivery = wasSuppressed
            }
            var service = BecomeOverseerMCPToolService(
                captureRequestMetadata: { .init(connectionID: UUID(), clientName: "exact-target-flow", windowID: endpoint.windowID) },
                resolveObserverEndpoint: { _ in endpoint }, isEnabled: { true }, bridge: bridge
            )
            if !realCatalog {
                service.prepareActivationCommit = { _, _ in .init(commitIfCurrent: { $0() }, invalidate: {}) }
            } else {
                try await registerCatalog(observerFixture.window.mcpServer, windowID: endpoint.windowID)
                let runID = UUID()
                observer.installRunID(runID)
                await network.installClientConnectionPolicy(
                    for: AgentProviderKind.claudeMCPClientID, windowID: endpoint.windowID,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                    reason: "Exact-target activation production route", ttl: 60,
                    tabID: endpoint.tabID, runID: runID, additionalTools: nil,
                    purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: false
                )
                await network.setEnabled(true)
                var initialConnection = try await PersistentMCPTestEndpoint.make(
                    label: "oversee-bootstrap", networkManager: network,
                    clientName: AgentProviderKind.claudeMCPClientID,
                    useProductionAgentAdmission: true,
                    requiredToolNames: [MCPWindowToolName.becomeOverseer]
                )
                if reconnectBeforeActivation {
                    let predecessor = initialConnection
                    let token = try XCTUnwrap(predecessor.connectionManager.capabilityToken)
                    initialConnection = try await PersistentMCPTestEndpoint.make(
                        label: "oversee-bootstrap-reconnected", networkManager: network,
                        clientName: AgentProviderKind.claudeMCPClientID,
                        useProductionAgentAdmission: true, sessionToken: token,
                        requiredToolNames: [MCPWindowToolName.becomeOverseer]
                    )
                    // Exercise real predecessor disconnect after successor admission, not a
                    // global policy reset. The successor's exact route must survive it.
                    predecessor.client.close()
                    await predecessor.connectionManager.stop()
                    await network.debugRemoveConnection(predecessor.connectionID)
                    let reconnectedRun = await network.debugCachedRunID(for: initialConnection.connectionID)
                    XCTAssertEqual(reconnectedRun, runID)
                    XCTAssertEqual(observerFixture.window.mcpServer.runRouteBindings.connectionID(forRunID: runID), initialConnection.connectionID)
                }
                connections[runID] = initialConnection
                initialConnection.client.observeNotifications { data in
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       object["method"] as? String == "notifications/tools/list_changed"
                    {
                        catalogChanged?.fulfill()
                    }
                }
            }
            @MainActor func executeOversee(_ args: [String: Value]) async throws -> Value {
                guard realCatalog else { return try await service.execute(args: args) }
                let connection = try XCTUnwrap(observer.runID.flatMap { connections[$0] })
                let arguments: [String: Any] = args.reduce(into: ["_rawJSON": true]) { result, entry in
                    if case let .string(text) = entry.value { result[entry.key] = text }
                }
                let response = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: arguments)
                let envelope = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let result = try XCTUnwrap(envelope["result"] as? [String: Any])
                XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let text = content.compactMap { $0["text"] as? String }.joined()
                return try JSONDecoder().decode(Value.self, from: Data(text.utf8))
            }
            let args: [String: Value] = ["session_id": .string(targetID.uuidString), "message": .string("say hi"), "idempotency_key": .string("T30-one-request")]
            let requested = try await executeOversee(args)
            if let catalogChanged { await fulfillment(of: [catalogChanged], timeout: 5) }
            guard case let .object(result) = requested, case let .string(rawID) = result["request_id"], let requestID = UUID(uuidString: rawID) else { return XCTFail("\(requested)") }
            let request = try XCTUnwrap(bridge.delegationScopes.request(id: requestID, requesterSessionID: requesterID))
            XCTAssertEqual(request.kind, .session(targetSessionID: targetID))
            XCTAssertEqual(request.capabilities, [.observe, .control, .restructure])
            XCTAssertEqual(providerStarts, 0)
            XCTAssertNil(targetVM.sessions[targetTab.id], "No provider or hydration before consent")
            if !realCatalog { _ = try await executeOversee(args) }
            XCTAssertEqual(bridge.delegationScopes.pendingRequests(forTab: endpoint.tabID, sessionID: requesterID).count, 1, "one card, no blind retry")
            if realCatalog, let runID = observer.runID, let initial = connections.removeValue(forKey: runID) {
                // The synthetic original turn is over while the human reviews the card. Do not
                // let its still-open XCTest-PID socket steal the next native run's one-shot policy.
                initial.client.close()
                await initial.connectionManager.stop()
                await network.debugRemoveConnection(initial.connectionID)
                await network.clearClientConnectionPolicy(for: AgentProviderKind.claudeMCPClientID, windowID: endpoint.windowID, runID: runID)
                await network.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
            }
            if duringRun == "revoke-after-delivery" {
                bridge.test_afterTargetedDelivery = {
                    for scope in bridge.delegationScopes.allLiveScopes() where scope.grant.granteeSessionID == requesterID {
                        bridge.delegationScopes.revoke(scopeID: scope.id)
                    }
                }
                addTeardownBlock { @MainActor in bridge.test_afterTargetedDelivery = nil }
            }
            @MainActor func canonicalWriter() throws -> AgentSessionRuntimeStore.Writer {
                let resolution = AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: workspace.id, sessionID: targetID)
                let writer: AgentSessionRuntimeStore.Writer? = if case let .unique(writer) = resolution { writer } else { nil }
                return try XCTUnwrap(writer, "Expected the saved target's canonical writer")
            }
            let granted = try bridge.delegationScopes.approve(
                requestID: requestID, presentedWindowID: endpoint.windowID,
                presentedTabID: endpoint.tabID, presentedSessionID: requesterID
            ).get()
            defer { _ = bridge.delegationScopes.revoke(scopeID: granted.id) }
            if duringRun == "revoke-after-delivery" {
                try await AsyncTestWait.waitUntil("accepted delivery reports revoked authority", timeout: 15) { decisions.contains { $0.contains("delivery_accepted_scope_revoked") } }
                let replay = try await executeOversee(args)
                XCTAssertEqual(replay.objectValue?["result"], .string("partial"))
                XCTAssertEqual(replay.objectValue?["code"], .string("delivery_accepted_scope_revoked"))
                XCTAssertEqual(replay.objectValue?["retryable"], .bool(false))
                // Revocation can cancel the accepted run before its provider starts.
                XCTAssertLessThanOrEqual(providerStarts, 1, "the replay must not start the task again")
                // Revocation right after acceptance may stop the run before the provider sends; the
                // invariant is that the replay never sends the task a second time.
                let sent = await controller.sentCount
                XCTAssertLessThanOrEqual(sent, 1, "the replay must not deliver the task again")
                return
            }
            try await AsyncTestWait.waitUntil("one approval automatically prepares, links and dispatches", timeout: 15) {
                decisions.contains { $0.contains("task_delivered") || $0.contains("refused") || $0.contains("failed") || $0.contains("not_dispatched") }
            }
            guard decisions.contains(where: { $0.contains("task_delivered") }) else {
                let failed = try? canonicalWriter().session
                return XCTFail("\(placement): availability=\(targetSettings.agentAvailability.claudeCodeAvailable), starts=\(providerStarts), agent=\(String(describing: failed?.selectedAgent)), state=\(String(describing: failed?.runState)), admission=\(String(describing: failed?.operationAdmissionFailureMessage)), items=\(String(describing: failed?.items.map(\.text))), decisions=\(decisions)")
            }
            let writer = try canonicalWriter()
            let targetSession = writer.session
            let targetHost = try XCTUnwrap(writer.scope.executableHost)
            XCTAssertEqual(targetHost.route.identity.kind, .independent)
            XCTAssertFalse(manager.allWindows.contains { $0.windowID == targetHost.routeID })
            XCTAssertEqual(writer.identity.workspaceID, workspace.id)
            XCTAssertEqual(targetSession.tabID, targetTab.id)
            do {
                try await AsyncTestWait.waitUntil("assigned task reaches the provider", timeout: 15) { await controller.sentCount == 1 }
            } catch {
                return XCTFail("Provider dispatch did not settle: starts=\(providerStarts), state=\(targetSession.runState), items=\(targetSession.items.map(\.text)), decisions=\(decisions)")
            }
            var lookoutRows: [AgentSessionStatusCensus.Row] = []
            let lookout = checksLookout ? AgentSessionStatusCensus.appCensus(isEnabled: { true }) : nil
            defer { lookout?.stop() }
            if let lookout {
                let startsBefore = providerStarts
                lookout.start { lookoutRows = $0 }
                lookout.refresh()
                let witnessed = try XCTUnwrap(lookoutRows.first { $0.sample.candidate.sessionID == targetID })
                XCTAssertEqual(witnessed.sample.status?.status, .running)
                XCTAssertEqual(witnessed.sample.outcome, .running)
                XCTAssertEqual(targetHost.routeID, witnessed.sample.candidate.windowID)
                XCTAssertEqual(providerStarts, startsBefore, "Looking never dispatches a provider")
                XCTAssertEqual(manager.allWindows.map(\.windowID), windowIDsBefore)
                XCTAssertEqual(targetFixture.window.promptManager.activeComposeTabID, selectedBefore)
                XCTAssertEqual(targetFixture.window.isCurrentlyFocused, focusedBefore)
            }
            // Retry while the app-owned continuation is watching: point at it, never steer twice.
            if realCatalog {
                try await AsyncTestWait.waitUntil("resumed requester has a real catalog connection", timeout: 15) { observer.runID.flatMap { connections[$0] } != nil || !connectionErrors.isEmpty }
                XCTAssertTrue(connectionErrors.isEmpty, "\(connectionErrors)")
                let resumedRunID = try XCTUnwrap(observer.runID)
                let connection = try XCTUnwrap(connections[resumedRunID])
                let route = await network.authoritativeRunCatalogRouteToken(
                    runID: resumedRunID, windowID: endpoint.windowID, tabID: endpoint.tabID
                )
                let proof = try XCTUnwrap(route, "The resumed requester must own a production route proof, not merely another run's catalog")
                XCTAssertEqual(proof.runID, resumedRunID)
                XCTAssertEqual(proof.connectionID, connection.connectionID)
                XCTAssertEqual(proof.observerEndpoint, endpoint)
                let mappedRoute = await network.cachedModelRunRoute(connectionID: connection.connectionID)
                XCTAssertEqual(mappedRoute?.runID, resumedRunID)
                let listed = try await connection.client.request(method: "tools/list", params: [:])
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: listed)
                let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                XCTAssertTrue(tools.contains { $0["name"] as? String == MCPWindowToolName.agentSessionLink }, "Resumed real Agent route must discover the management tool")
                XCTAssertNil(observerVM.test_agentSessionLinkAuthoritativeRunCatalogRouteToken)
                XCTAssertNil(observerVM.test_agentSessionLinkCurrentRunCatalogRouteToken)
            }
            let repeated = try await executeOversee(args)
            // A replay returns the retained outcome of the one delivered task, never a second task.
            XCTAssertEqual(repeated.objectValue?["result"], .string("applied"))
            XCTAssertEqual(repeated.objectValue?["request_id"], .string(requestID.uuidString))
            XCTAssertEqual(providerStarts, 1, "The provider starts for the assigned task, never merely to link")
            XCTAssertEqual(targetFixture.window.promptManager.activeComposeTabID, selectedBefore)
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspaceID, visibleWorkspaceBefore.id)
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id), visibleWorkspaceBefore.composeTabs.map(\.id))
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.activeAgentSessionID), visibleWorkspaceBefore.composeTabs.map(\.activeAgentSessionID))
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.stashedTabs.map(\.id), visibleWorkspaceBefore.stashedTabs.map(\.id))
            XCTAssertEqual(targetFixture.window.workspaceManager.activeWorkspace?.stashedTabs.map(\.tab.activeAgentSessionID), visibleWorkspaceBefore.stashedTabs.map(\.tab.activeAgentSessionID))
            XCTAssertEqual(manager.allWindows.map(\.windowID), windowIDsBefore)
            XCTAssertEqual(targetFixture.window.isCurrentlyFocused, focusedBefore)
            let messages = await controller.sentMessages
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages.first?.contains("say hi") == true)
            let link = await bridge.delegationActiveLink(observerSessionID: requesterID, targetSessionID: targetID)
            XCTAssertEqual(link?.sourceScopeID, granted.id)
            if placement != "current" {
                XCTAssertEqual(sourceWorkspacePreparations, 0, "Preparing/running a hidden target must not enlist its UI workspace writer")
                XCTAssertEqual(try Data(contentsOf: sourceWorkspaceURL), sourceWorkspaceBytesBefore, "Only the exact session payload may be saved; source UI placement bytes stay untouched")
            }
            XCTAssertTrue(targetSession.permitsBoundOperationAndSave)
            XCTAssertFalse(decisions.contains { $0.contains("target_idle_with_new_activity") }, "Dispatch alone is not a reply")
            if longWatch {
                try await AsyncTestWait.waitUntil("watch rearms after two quiet timeouts") { completedTimeouts >= 2 }
                XCTAssertTrue(targetSession.runState.isActive)
                XCTAssertEqual(bridge.test_activeOverseeWatches, 1)
                let notices = decisions.filter { $0.contains("oversee target=\(targetID.uuidString)") }
                XCTAssertEqual(notices.count, 1, "Only the asynchronous delivery receipt should resume the requester")
                XCTAssertTrue(notices.first?.contains("task_delivered") == true)
                if duringRun == nil, terminalStatus == .completed {
                    let approval = AgentApprovalRequest(
                        requestID: .codex(.fixture(.int(7))), method: "item/commandExecution/requestApproval",
                        kind: .commandExecution, threadID: "thread", turnID: "turn", itemID: "pending"
                    )
                    targetSession.enqueuePendingApproval(approval)
                    bridge.publishTargetSnapshot(forTargetSession: targetID)
                    try await AsyncTestWait.waitUntil("approval resumes the requester after quiet timeouts") {
                        decisions.contains { $0.contains("target_waiting_for_approval") }
                    }
                    let removed = targetSession.removePendingApproval(id: approval.id)
                    XCTAssertEqual(removed?.id, approval.id)
                    bridge.publishTargetSnapshot(forTargetSession: targetID)
                }
            }
            if let duringRun, duringRun.hasSuffix("-active") {
                XCTAssertEqual(bridge.test_activeOverseeWatches, 1)
                switch duringRun {
                case "revoke-active": _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                case "delete-active":
                    // Completed retirement must include the original owned teardown, not just
                    // terminal publication or watch withdrawal. Hold its real lease cleanup.
                    let session = targetSession
                    let ownership = try XCTUnwrap(session.activeRunOwnership)
                    let original = try XCTUnwrap(session.runAttemptTerminalResources)
                    guard session.runState.isActive, original.ownership == ownership, !original.isClaimed,
                          session.claudeController === controller
                    else { return XCTFail("Deletion requires the original active attempt and unclaimed native resources") }
                    let release = AgentSessionLinkStopSignal<Void>()
                    defer { release.finish(()) }
                    var entered = false
                    var originalFinished = false
                    session.installRunAttemptTerminalResources(ownership: ownership) { terminalState in
                        let cleanup = original.claim(for: ownership, terminalState: terminalState)
                        XCTAssertNotNil(cleanup, "Preserve the original attempt's lease cleanup")
                        return {
                            entered = true
                            await release.value()
                            await cleanup?()
                            originalFinished = true
                        }
                    }
                    let installed = try XCTUnwrap(session.runAttemptTerminalResources)
                    guard installed !== original, installed.ownership == ownership, !installed.isClaimed else {
                        return XCTFail("The owned cleanup wrapper must actually be installed before deletion")
                    }
                    var deletionFinished = false
                    let deletion = Task { @MainActor in
                        defer { deletionFinished = true }
                        let registry = AgentSessionDeletionRegistry.shared
                        let token = try registry.beginDurableDeletion(sessionID: targetID)
                        do { try FileManager.default.removeItem(at: savedURL) }
                        catch { registry.didFailDurableDeletion(token)
                            throw error
                        }
                        await registry.didCommitDurableDeletion(token)
                        manager.sessionLinkHost.schedulePreparedOversightCleanup()
                        await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    }
                    @MainActor func drainAfterFailure() async {
                        release.finish(())
                        // A cancelled test still needs an uncancelled, bounded cleanup observer.
                        await Task { @MainActor in
                            var drainFinished = false
                            let drain = Task { @MainActor in
                                defer { drainFinished = true }
                                _ = await deletion.result
                                let originalDrain = targetHost.beginFinalShutdown()
                                originalDrain.startIfNeeded()
                                _ = await originalDrain.wait(until: .now.advanced(by: .seconds(4)))
                            }
                            do {
                                try await AsyncTestWait.waitUntil("owned failure cleanup settles", timeout: 5) { drainFinished }
                                await drain.value
                                if case let .failure(error) = await deletion.result {
                                    XCTFail("Deletion failed before retirement: \(error)")
                                }
                                XCTAssertTrue(writer.session === session)
                            } catch {
                                XCTFail("Owned cleanup remains retained but unjoined after its observation budget: \(error)")
                            }
                        }.value
                    }
                    let retired = {
                        bridge.test_activeOverseeWatches == 0 && bridge.delegationScopes.test_activeOverseeContinuationCount == 0
                            && targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                    }
                    do {
                        try await AsyncTestWait.waitUntil("original attempt cleanup entered", timeout: 5) { entered }
                        do {
                            try await AsyncTestWait.waitUntil("retirement cannot finish while cleanup is held", timeout: 5, condition: retired)
                        } catch is CancellationError { throw CancellationError() }
                        catch { /* The observation budget alone proves nothing; assert owned state below. */ }
                        let ownerHeld = targetHost.scope.isRetiring && targetHost.scope.retainedDrain?.scope === targetHost.scope
                            && !targetHost.scope.hasReleasedWriterClaims
                        let resourcesHeld = installed.isClaimed && original.isClaimed && !originalFinished
                            && session.lastTerminalCommitRevision?.ownership == ownership
                        XCTAssertTrue(ownerHeld, "The exact owner must remain retiring while original cleanup is held")
                        XCTAssertTrue(resourcesHeld, "The installed wrapper must hold the claimed original cleanup for this revision")
                        release.finish(())
                        try await AsyncTestWait.waitUntil("deletion and actual manager retirement settle", timeout: 5) { deletionFinished }
                        try await deletion.value
                        try await AsyncTestWait.waitUntil("the exact host and watcher have retired", timeout: 5, condition: retired)
                        // Observe actual retirement before any failure-only rescue join can run.
                        let finishedOriginal = originalFinished
                        let fullyRetired = retired()
                        let stops = await controller.shutdownCount
                        XCTAssertTrue(finishedOriginal, "Actual retirement must finish original cleanup before returning")
                        XCTAssertGreaterThan(stops, 0, "Actual retirement must finish provider shutdown before returning")
                        XCTAssertTrue(fullyRetired)
                        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
                        XCTAssertFalse(decisions.contains { $0.contains("target_idle_with_new_activity") })
                        if !ownerHeld || !resourcesHeld || !finishedOriginal || !fullyRetired || stops == 0 {
                            await drainAfterFailure()
                        }
                    } catch {
                        await drainAfterFailure()
                        throw error
                    }
                    return
                case "shutdown-active":
                    manager.setTerminatingForTesting(true)
                    let start = ContinuousClock.now
                    let outcomes = await AgentSessionHostDrainRuntime.shutdown([targetHost.beginFinalShutdown()])
                    XCTAssertEqual(outcomes, [.released])
                    XCTAssertLessThan(start.duration(to: .now), .seconds(4))
                    manager.setTerminatingForTesting(false)
                default: XCTFail("Unknown authority transition")
                }
                manager.sessionLinkHost.schedulePreparedOversightCleanup()
                try await AsyncTestWait.waitUntil("authority teardown leaves no live watcher, continuation or owner", timeout: 5) {
                    bridge.test_activeOverseeWatches == 0 && bridge.delegationScopes.test_activeOverseeContinuationCount == 0
                        && targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                }
                let stops = await controller.shutdownCount
                XCTAssertGreaterThan(stops, 0)
                XCTAssertFalse(decisions.contains { $0.contains("target_idle_with_new_activity") })
                if duringRun == "revoke-active" {
                    XCTAssertEqual(decisions.count { $0.contains("watch_ended") }, 1)
                }
                return
            }
            if let duringRun {
                XCTAssertTrue(targetSession.runState.isActive)
                switch duringRun {
                case "switch":
                    let index = try XCTUnwrap(targetFixture.window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                    targetFixture.window.workspaceManager.workspaces[index].composeTabs[0].activeAgentSessionID = UUID()
                case "unstash":
                    _ = try await targetFixture.window.promptManager.unstashTab(XCTUnwrap(targetFixture.window.workspaceManager.activeWorkspace?.stashedTabs.first?.id))
                case "close":
                    let sourceWindow = targetFixture.window
                    let visibleHost = sourceWindow.agentModeViewModel.runtimeHost
                    let visibleSettings = sourceWindow.apiSettingsViewModel
                    let savedActivation = try XCTUnwrap(targetHost.workspaceActivation)
                    XCTAssertTrue(savedActivation.test_hasSettingsLease(from: targetSettings))
                    XCTAssertFalse(savedActivation.test_hasSettingsLease(from: visibleSettings))
                    let visibleActivation = visibleHost.workspaceActivation
                    let visibleLeaseCount = visibleSettings.managedRuntimeLeaseCount
                    let hadVisibleLease = visibleActivation?.test_hasSettingsLease(from: visibleSettings) == true
                    sourceWindow.beginClose()
                    XCTAssertEqual(visibleSettings.managedRuntimeLeaseCount, visibleLeaseCount)
                    XCTAssertEqual(targetSettings.managedRuntimeLeaseCount, 1)
                    XCTAssertTrue(savedActivation.modelAvailability?.claudeCodeAvailable == true)
                    if hadVisibleLease {
                        await sourceWindow.tearDown()
                        if !visibleHost.scope.hasReleasedWriterClaims {
                            XCTAssertFalse(visibleHost.scope.sessions.values.contains { $0.runState.isActive })
                            let drain = visibleHost.beginAuthorizedRetirement()
                            let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
                            XCTAssertEqual(outcome, .released)
                        }
                        XCTAssertFalse(visibleActivation?.test_hasSettingsLease(from: visibleSettings) == true)
                        XCTAssertTrue(savedActivation.test_hasSettingsLease(from: targetSettings))
                    }
                    let stillLinked = await SessionAdminWindowsStructureHost().addLink(
                        observer: requesterID, target: targetID, sourceScopeID: granted.id,
                        isStillAuthorized: { bridge.delegationScopes.linkConsent.permits(scopeID: granted.id, observer: requesterID, target: targetID, at: Date()) }
                    )
                    XCTAssertEqual(stillLinked, .alreadyLinked, "An exact live runtime stays usable after its UI carrier closes")
                case "visit":
                    let origin = writer.identity
                    let blocked = await targetFixture.window.navigateAgentDeepLinkTab(targetTab.id, sessionID: targetID, workspaceID: workspace.id)
                    XCTAssertEqual(blocked, .blockedByActiveDifferentSession)
                    XCTAssertNotNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                    XCTAssertEqual(
                        try canonicalWriter().identity,
                        origin,
                        "A deferred visit keeps the exact saved writer, never elects the visitor"
                    )
                    XCTAssertNotEqual(
                        targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.activeAgentSessionID,
                        targetID,
                        "A busy prepared owner must not be hydrated into the visiting scope"
                    )
                default: XCTFail("Unknown active transition")
                }
                manager.sessionLinkHost.schedulePreparedOversightCleanup()
                await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                XCTAssertEqual(try canonicalWriter().identity, writer.identity, "Placement must not retire or replace an accepted run")
                XCTAssertFalse(targetHost.scope.isRetiring)
                XCTAssertTrue(targetSession.runState.isActive)
                let live = await bridge.delegationActiveLink(observerSessionID: requesterID, targetSessionID: targetID)
                XCTAssertEqual(live?.sourceScopeID, granted.id)
                let intents = await bridge.oversightInventory(includeLocation: false).persisted
                XCTAssertTrue(intents.contains { $0.observerSessionID == requesterID && $0.targetSessionID == targetID })
                let shutdowns = await controller.shutdownCount
                XCTAssertEqual(shutdowns, 0)
            }
            let terminalNotice = switch terminalStatus {
            case .completed: "target_idle_with_new_activity"
            case .failed, .claudeSizeFailure: "target_failed_with_new_activity"
            case .cancelled: "target_cancelled_with_new_activity"
            }
            await controller.completeLastTurn(text: "Hi!", status: terminalStatus)
            try await AsyncTestWait.waitUntil("target completion resumes requester automatically", timeout: 25) {
                decisions.contains { $0.contains(terminalNotice) }
            }
            try await AsyncTestWait.waitUntil("terminal result releases the rearmed watcher and task", timeout: 5) {
                bridge.test_activeOverseeWatches == 0 && bridge.delegationScopes.test_activeOverseeContinuationCount == 0
            }
            XCTAssertEqual(decisions.count(where: { $0.contains(terminalNotice) }), 1)
            if checksLookout {
                try await AsyncTestWait.waitUntil("Lookout receives prepared-owner terminal status through settled signals", timeout: 5) {
                    lookoutRows.contains { $0.sample.candidate.sessionID == targetID && $0.sample.outcome == .completed }
                }
                XCTAssertEqual(providerStarts, 1)
                XCTAssertEqual(manager.allWindows.map(\.windowID), windowIDsBefore)
            }
            if duringRun == "visit" {
                try await AsyncTestWait.waitUntil("queued UI visit hydrates the completed session without a second click", timeout: 15) {
                    targetHost.scope.hasReleasedWriterClaims
                        && targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.activeAgentSessionID == targetID
                        && targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.items.contains { $0.text.contains("Hi!") } == true
                }
                XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID], "The single queued visit was consumed at settlement")
                let visited = try XCTUnwrap(targetVM.sessions[targetTab.id])
                XCTAssertNotEqual(try controlWriterIdentity(for: visited), writer.identity)
            }
            XCTAssertTrue(targetSession.items.contains { $0.kind == .assistant && $0.text.contains("Hi!") })
            do {
                try await AsyncTestWait.waitUntil("approval and result actually reach the requester provider without user input", timeout: 30) {
                    await observerController.completeLastTurn()
                    return await observerController.sentMessages.contains { $0.contains(terminalNotice) }
                }
            } catch {
                let resumed = await observerController.sentMessages
                let readiness = AgentSessionLinkDeliveryReadiness.snapshot(session: observer, endpointMatchesGrant: true, isClosing: false)
                return XCTFail("Requester delivery did not settle: messages=\(resumed), state=\(observer.runState), readiness=\(String(describing: AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness))), items=\(observer.items.map(\.text)), terminating=\(WindowStatesManager.shared.isTerminating), admission=\(String(describing: observer.operationAdmissionFailureMessage)), endpoint=\(String(describing: observerVM.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: observerTab.id))), presentation=\(String(describing: DelegationScopeRuntime.loadedPresentation(forTab: observerTab.id, in: WindowStatesManager.shared.allWindows)?.sessionID)), sameSession=\(observerVM.sessions[observerTab.id] === observer), closing=\(observerFixture.window.isClosing), authority=\(bridge.delegationScopes.availability)")
            }
            let resumed = await observerController.sentMessages
            XCTAssertEqual(resumed.count(where: { $0.contains(terminalNotice) }), 1, "One final result across all watch re-arms")
            XCTAssertTrue(resumed.contains { $0.contains("RepoPrompt delegation decision") })
            if longWatch, terminalStatus == .completed {
                let followUp = try await executeOversee(["session_id": .string(targetID.uuidString), "message": .string("say hi again"), "idempotency_key": .string("T30-follow-up")])
                XCTAssertEqual(followUp.objectValue?["code"], .string("task_delivered"))
                XCTAssertEqual(decisions.count { $0.contains("task_delivered") }, 1, "Existing consent returns delivery directly without a second wake")
                try await AsyncTestWait.waitUntil("follow-up reaches provider") { await controller.sentCount == 2 }
                await controller.completeLastTurn(text: "Hi again!")
                try await AsyncTestWait.waitUntil("direct delivery still watches for completion", timeout: 30) {
                    await observerController.completeLastTurn()
                    return await observerController.sentMessages.count(where: { $0.contains(terminalNotice) }) == 2
                }
                let replies = await observerController.sentMessages
                XCTAssertEqual(replies.count(where: { $0.contains("task_delivered") }), 1)
                XCTAssertEqual(decisions.count { $0.contains(terminalNotice) }, 2)
            }
            if checksConnectionChanges {
                let disconnected = AgentRunStartOutcomeRecorder()
                targetSettings.isClaudeCodeConnected = false
                let command = try writer.admitCommand().get()
                _ = await targetHost.startCanonicalRequest(command: command, message: "must not start while disconnected", options: .init(), outcome: disconnected)
                guard case let .startFailed(reason) = disconnected.outcome else { return XCTFail("Disconnected connection must refuse startup") }
                XCTAssertTrue(reason?.contains("Claude Code is not connected") == true)
                let disconnectedSentCount = await controller.sentCount
                XCTAssertEqual(disconnectedSentCount, 1)
                targetSettings.isClaudeCodeConnected = true
                let reconnected = AgentRunStartOutcomeRecorder()
                let resumedCommand = try writer.admitCommand().get()
                _ = await targetHost.startCanonicalRequest(command: resumedCommand, message: "say hi after reconnect", options: .init(), outcome: reconnected)
                XCTAssertTrue(reconnected.outcome.didStart)
                try await AsyncTestWait.waitUntil("same canonical owner observes reconnect and starts") { await controller.sentCount == 2 }
                await controller.completeLastTurn(text: "Hi again!")
                try await AsyncTestWait.waitUntil("reconnected turn settles", timeout: 25) { !targetSession.runState.isActive }
            }
            if placement != "current" {
                switch retirement {
                case "retire":
                    let result = await SessionAdminWindowsStructureHost().stopLink(observer: requesterID, target: targetID, isStillAuthorized: {
                        bridge.delegationScopes.linkConsent.permits(scopeID: granted.id, observer: requesterID, target: targetID, at: Date())
                    })
                    XCTAssertEqual(result, .stopped)
                case "delete":
                    let registry = AgentSessionDeletionRegistry.shared
                    let token = try registry.beginDurableDeletion(sessionID: targetID)
                    try FileManager.default.removeItem(at: savedURL)
                    await registry.didCommitDurableDeletion(token)
                case "visit":
                    let visited = await targetFixture.window.navigateAgentDeepLinkTab(targetTab.id, sessionID: targetID, workspaceID: workspace.id)
                    XCTAssertEqual(visited, .routed)
                    XCTAssertTrue(targetFixture.window.agentModeViewModel.sessions[targetTab.id]?.items.contains { $0.text.contains("Hi!") } == true, "Handoff reads the latest settled payload")
                    XCTAssertEqual(providerStarts, 1, "Visiting an idle owner must not launch another provider")
                case "visit-during":
                    XCTAssertTrue(targetHost.scope.hasReleasedWriterClaims)
                case "rebind":
                    let index = try XCTUnwrap(targetFixture.window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                    targetFixture.window.workspaceManager.workspaces[index].composeTabs[0].activeAgentSessionID = UUID()
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    XCTAssertEqual(try canonicalWriter().identity, writer.identity, "UI binding changes do not withdraw live consent")
                    _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                case "retire-during-visit", "retire-save-failure":
                    let ownedSession = targetSession
                    var release: CheckedContinuation<Void, Never>?
                    var holdNextSave = true
                    var failNextSave = retirement == "retire-save-failure"
                    defer { release?.resume() }
                    targetHost.scope.persistence.saver = { payload, borrowedWorkspace, counts in
                        if holdNextSave {
                            holdNextSave = false
                            await withCheckedContinuation { release = $0 }
                        }
                        if failNextSave {
                            failNextSave = false
                            throw CocoaError(.fileWriteNoPermission)
                        }
                        return try await AgentSessionDataService.shared.saveAgentSession(payload, for: borrowedWorkspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: counts)
                    }
                    ownedSession.isDirty = true
                    _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    try await AsyncTestWait.waitUntil("retiring owner is held inside final storage") { release != nil }
                    let drain = try XCTUnwrap(targetHost.scope.retainedDrain)
                    XCTAssertTrue(targetHost.scope.isRetiring)
                    XCTAssertFalse((try? writer.admitCommand().get()) != nil, "Retiring writer must not admit new commands")
                    XCTAssertTrue(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                    let prematureVisit = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID)
                    XCTAssertFalse(prematureVisit)
                    let prematurePrepare = await manager.sessionLinkHost.prepareSavedOversightTarget(targetID, isStillAuthorized: { true })
                    guard case .failure(.changed) = prematurePrepare else { return XCTFail("Draining owner cannot be replaced") }
                    var visits: [String] = []
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) { visits.append("obsolete") }
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) {
                        XCTAssertFalse(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                        guard case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: workspace.id, sessionID: targetID) else {
                            return XCTFail("The old exact writer must be released before a successor visit")
                        }
                        visits.append("latest")
                    }
                    XCTAssertTrue(visits.isEmpty)
                    release?.resume()
                    release = nil
                    let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    if retirement == "retire-save-failure" {
                        guard case .retained = outcome else { return XCTFail("Expected recoverable failure; got \(outcome)") }
                        XCTAssertTrue(visits.isEmpty, "Failed durability must not run the queued visit")
                        XCTAssertTrue(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                        XCTAssertTrue(ownedSession.isDirty)
                        XCTAssertTrue(targetHost.scope.retainedDrain === drain)
                        let ordinaryVisit = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID)
                        XCTAssertFalse(ordinaryVisit, "Visiting is not permission to retry the final save")
                        await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString)
                    } else {
                        XCTAssertEqual(outcome, .released)
                    }
                    try await AsyncTestWait.waitUntil("settled canonical writer resumes only the latest visit") { visits == ["latest"] }
                    XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                    XCTAssertFalse(ownedSession.isDirty)
                    XCTAssertNil(targetHost.scope.retainedDrain)
                    XCTAssertTrue(targetHost.scope.hasReleasedWriterClaims, "A retained presentation cannot retain a writer claim")
                case "handoff-save-failure":
                    var saves = 0
                    targetHost.scope.persistence.saver = { payload, workspace, count in
                        saves += 1
                        if saves == 1 { throw CocoaError(.fileWriteNoPermission) }
                        return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                    }
                    targetSession.isDirty = true
                    let released = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID)
                    XCTAssertFalse(released)
                    XCTAssertEqual(saves, 1)
                    let drain = try XCTUnwrap(targetHost.scope.retainedDrain)
                    guard case .retained? = drain.outcome else { return XCTFail("The failed handoff must retain its exact drain") }
                    XCTAssertTrue(targetSession.isDirty)
                    var visits = 0
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) { visits += 1 }
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    XCTAssertEqual(visits, 0)
                    XCTAssertTrue(targetSession.isDirty, "Cleanup must not retry a failed handoff save")
                    XCTAssertEqual(saves, 1)
                    await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString)
                    try await AsyncTestWait.waitUntil("the original drain delivers one deferred visit") { visits == 1 }
                    XCTAssertEqual(saves, 2)
                    XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                case "delete-during-drain":
                    var release: CheckedContinuation<Void, Never>?
                    defer { release?.resume() }
                    var saves = 0
                    targetHost.scope.persistence.saver = { _, _, _ in
                        saves += 1
                        await withCheckedContinuation { release = $0 }
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    targetSession.isDirty = true
                    let visit = Task { @MainActor in await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: targetID) }
                    try await AsyncTestWait.waitUntil("original final save is in progress") { release != nil }
                    XCTAssertTrue(targetHost.scope.isRetiring)
                    XCTAssertTrue(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                    var visited = false
                    manager.sessionLinkHost.queuePreparedRuntimeVisit(targetID) { visited = true }
                    let registry = AgentSessionDeletionRegistry.shared
                    let token = try registry.beginDurableDeletion(sessionID: targetID)
                    do { try FileManager.default.removeItem(at: savedURL) } catch {
                        registry.didFailDurableDeletion(token)
                        throw error
                    }
                    await registry.didCommitDurableDeletion(token)
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    release?.resume()
                    release = nil
                    _ = await visit.value
                    try await AsyncTestWait.waitUntil("durable deletion retires the save that failed after the tombstone") {
                        targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                    }
                    XCTAssertFalse(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                    XCTAssertFalse(visited, "A deleted target must not be hydrated by a deferred visit")
                    XCTAssertEqual(saves, 1, "A tombstone is not another attempt to write the deleted session")
                    XCTAssertFalse(FileManager.default.fileExists(atPath: savedURL.path))
                    XCTAssertNil(manager.sessionLinkHost.preparedOversightPendingVisits[targetID])
                case "blocked-termination":
                    var release: CheckedContinuation<Void, Never>?
                    var shouldBlock = true
                    defer {
                        shouldBlock = false
                        release?.resume()
                        manager.setTerminatingForTesting(false)
                    }
                    targetHost.scope.persistence.saver = { payload, borrowedWorkspace, counts in
                        if shouldBlock {
                            shouldBlock = false
                            await withCheckedContinuation { release = $0 }
                        }
                        return try await AgentSessionDataService.shared.saveAgentSession(payload, for: borrowedWorkspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: counts)
                    }
                    targetSession.isDirty = true
                    manager.setTerminatingForTesting(true)
                    let start = ContinuousClock.now
                    let drain = targetHost.beginFinalShutdown()
                    drain.startIfNeeded()
                    let shutdown = Task { @MainActor in await drain.wait(until: start.advanced(by: .milliseconds(50))) }
                    try await AsyncTestWait.waitUntil("original saved-session writer is blocked") { release != nil }
                    let settled = await shutdown.value
                    XCTAssertEqual(settled, .timedOut, "A blocked write is not a durable teardown")
                    XCTAssertLessThan(start.duration(to: .now), .seconds(2))
                    XCTAssertThrowsError(try writer.admitCommand().get(), "The live writer stopped admitting commands at shutdown")
                    XCTAssertTrue(targetHost.scope.retainedDrain === drain, "The still-writing teardown retains the original data")
                    release?.resume()
                    release = nil
                    let final = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    XCTAssertEqual(final, .released)
                    XCTAssertTrue(targetHost.scope.hasReleasedWriterClaims)
                case "termination":
                    manager.setTerminatingForTesting(true)
                    let start = ContinuousClock.now
                    let outcomes = await AgentSessionHostDrainRuntime.shutdown([targetHost.beginFinalShutdown()])
                    XCTAssertEqual(outcomes, [.released])
                    XCTAssertLessThan(start.duration(to: .now), .seconds(4))
                    manager.setTerminatingForTesting(false)
                default:
                    _ = bridge.delegationScopes.revoke(scopeID: granted.id)
                }
                try await AsyncTestWait.waitUntil("exact saved writer, execution route and settings lease released after \(retirement)", timeout: 5) {
                    targetHost.scope.hasReleasedWriterClaims && targetHost.scope.retainedDrain == nil
                        && targetHost.route.isClosing && targetSettings.managedRuntimeLeaseCount == 0
                }
            }
            _ = bridge.delegationScopes.revoke(scopeID: granted.id)
            let denied = await bridge.authorizeTarget(operation: .monitorSteer, observerEndpoint: endpoint, targetSessionID: targetID)
            guard case .failure = denied else { return XCTFail("Exact-target revocation must deny immediately") }
            bridge.delegationScopes.test_scopeDecision = nil
            await bridge.test_settleProjections()
        }
    }

    func testOrdinaryTreeProductionReadAvoidsHistoryAndKeepsCrossWorkspaceLoadedAncestryAndEdges() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let root = UUID()
            let child = UUID()
            let stashed = UUID()
            let first = try await LoadedWindowFixture.make(activeID: root, parentID: nil)
            var second: LoadedWindowFixture?
            do {
                let other = try await LoadedWindowFixture.make(activeID: child, parentID: root, stashedID: stashed)
                second = other
                XCTAssertNotEqual(first.window.windowID, other.window.windowID, "headless windows must have distinct registered identities")
                XCTAssertTrue(WindowStatesManager.shared.allWindows.contains { $0 === first.window })
                XCTAssertTrue(WindowStatesManager.shared.allWindows.contains { $0 === other.window })
                XCTAssertFalse(first.window.isClosing)
                XCTAssertFalse(other.window.isClosing)
                // Both window activations are now complete; publish the test carriers together.
                try await first.installCarriers()
                try await other.installCarriers()
                let firstWorkspace = try XCTUnwrap(first.window.workspaceManager.activeWorkspace)
                let otherWorkspace = try XCTUnwrap(other.window.workspaceManager.activeWorkspace)
                XCTAssertNotEqual(firstWorkspace.id, otherWorkspace.id)
                XCTAssertEqual(firstWorkspace.composeTabs.compactMap(\.activeAgentSessionID), [root], "root carrier precondition")
                XCTAssertEqual(otherWorkspace.composeTabs.compactMap(\.activeAgentSessionID), [child], "cross-workspace child carrier precondition")
                XCTAssertEqual(otherWorkspace.stashedTabs.compactMap(\.tab.activeAgentSessionID), [stashed], "archived carrier precondition")
                XCTAssertNotNil(first.window.agentModeViewModel.test_ownerValidatedSessionIndex[root])
                XCTAssertNotNil(other.window.agentModeViewModel.test_ownerValidatedSessionIndex[child])
                XCTAssertNotNil(other.window.agentModeViewModel.test_ownerValidatedSessionIndex[stashed])
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [first.window, other.window] }, links: {
                    (
                        [.init(
                            linkID: UUID(),
                            generation: 1,
                            observerSessionID: root,
                            targetSessionID: child,
                            displayName: nil,
                            capabilities: [],
                            createdAt: Date()
                        )],
                        [.init(observerSessionID: child, targetSessionID: stashed)]
                    )
                })
                let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
                let scope = try grant(runtime: runtime, caller: root, kind: .tree(rootSessionID: root))
                var filter = DomainAgentSessionInventoryFilter()
                filter.workspaceID = try XCTUnwrap(other.window.workspaceManager.activeWorkspaceID)
                let read = AgentSessionInventoryRead.scoped(chain: [scope], filter: filter)
                XCTAssertTrue(read.loadedOnly)
                XCTAssertNil(read.workspaceID, "output workspace must not remove the root or cross-workspace endpoints")
                let snapshot = try await source.snapshot(read: read)
                let queries = await scanner.capturedQueries()
                XCTAssertTrue(queries.isEmpty)
                XCTAssertNotNil(snapshot.records[root], "root record \(root) disappeared despite its current carrier")
                XCTAssertNotNil(snapshot.records[child], "cross-workspace child record \(child) disappeared")
                XCTAssertNotNil(snapshot.records[stashed], "archived record \(stashed) disappeared")
                XCTAssertEqual(Set(snapshot.records.keys), Set([root, child, stashed]))
                XCTAssertTrue(snapshot.isInTree(child, rootSessionID: root))
                XCTAssertTrue(snapshot.isInTree(stashed, rootSessionID: root))
                XCTAssertTrue(snapshot.records[stashed]?.isArchived == true)
                XCTAssertFalse(snapshot.isComplete)
                XCTAssertFalse(snapshot.isMissing(UUID()))
                let view = snapshot.restricted(to: Set(snapshot.records.keys))
                XCTAssertEqual(view.edges.count, 2, "live and durable same-tree endpoints must survive across workspaces")
                await other.cleanup()
                second = nil
                await first.cleanup()
            } catch {
                if let second { await second.cleanup() }
                await first.cleanup()
                throw error
            }
        }
    }

    private func carrierEntry(
        _ id: UUID, tabID: UUID, savedAt: TimeInterval = 20, state: String? = "idle"
    ) -> AgentSessionIndexEntry {
        var entry = AgentSessionIndexEntry(
            id: id, tabID: tabID, name: "Metadata", savedAt: Date(timeIntervalSince1970: savedAt),
            itemCount: 1, autoEditEnabled: false, hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        entry.lastRunStateRaw = state
        return entry
    }

    private func carrierGet(
        _ source: LiveAgentSessionInventorySource, sessionID: UUID, workspaceID: UUID
    ) async throws -> [String: Value] {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspaceID))
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let lease = DomainDelegationScopeLease(
            scopeID: scope.id, generation: scope.generation, capability: .observe,
            granteeSessionID: caller, targetSessionID: sessionID
        )
        let value = try await handler.perform(.init(
            request: .init(operation: .adminGet, caller: .agentSession(caller), targetSessionIDs: [sessionID]),
            scope: scope, leases: [lease], bases: [], itemsRequiringControl: [], confirmation: nil
        ))
        return try XCTUnwrap(value.objectValue)
    }

    private func assertCarrierReadIncomplete(
        _ source: LiveAgentSessionInventorySource, sessionIDs: Set<UUID>? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let snapshot = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: sessionIDs))
        XCTAssertFalse(snapshot.unresolvedSessions.isEmpty, file: file, line: line)
        XCTAssertFalse(snapshot.recordsComplete, file: file, line: line)
        XCTAssertTrue(Set(snapshot.records.keys).isDisjoint(with: snapshot.unresolvedSessions.keys), file: file, line: line)
    }

    func testExactGetAndCensusChooseTheSameCarrierBeforeFilteringRequestedIDs() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let a = UUID(), b = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: b, parentID: nil)
            do {
                var workspace = try XCTUnwrap(fixture.carriers)
                let x = ComposeTabState(name: "X fallback")
                var y = try XCTUnwrap(workspace.composeTabs.first)
                y.name = "Y explicit"
                y.isPinned = true
                y.sidebarGroup = "Y group"
                y.sidebarGroupOrder = 7
                fixture.indexEntries = [
                    a: carrierEntry(a, tabID: x.id, savedAt: 10),
                    b: carrierEntry(b, tabID: x.id, savedAt: 20)
                ]
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [fixture.window] }, links: { ([], []) })
                for tabs in [[x, y], [y, x]] {
                    workspace.composeTabs = tabs
                    fixture.carriers = workspace
                    try await fixture.installCarriers()
                    let census = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(census.records.keys), Set([a, b]))
                    XCTAssertEqual(census.records[a]?.name, x.name)
                    XCTAssertEqual(census.records[b]?.name, y.name)
                    for ids in [Set([a]), Set([b]), Set([a, b])] {
                        let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: ids))
                        XCTAssertEqual(Set(exact.records.keys), ids)
                        for id in ids {
                            XCTAssertEqual(exact.records[id], census.records[id])
                        }
                    }
                    let result = try await carrierGet(source, sessionID: b, workspaceID: workspace.id)
                    let row = try XCTUnwrap(result["session"]?.objectValue)
                    XCTAssertEqual(row["name"], .string(y.name))
                    XCTAssertEqual(row["pinned"], .bool(true))
                    XCTAssertEqual(row["group"], .string("Y group"))
                    XCTAssertEqual(row["group_order"], .int(7))
                }
                let scans = await scanner.capturedQueries()
                let direct = await scanner.capturedDirectQueries()
                XCTAssertTrue(scans.isEmpty && direct.isEmpty)
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testExactLiveAddressSurvivesStaleMetadataButPersistedLiveConflictIsIncomplete() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let b = UUID(), c = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: b, parentID: nil)
            do {
                var workspace = try XCTUnwrap(fixture.carriers)
                let x = ComposeTabState(name: "Stale metadata address")
                var y = try XCTUnwrap(workspace.composeTabs.first)
                y.name = "Live carrier"
                y.activeAgentSessionID = nil
                workspace.composeTabs = [x, y]
                fixture.carriers = workspace
                fixture.indexEntries = [c: carrierEntry(c, tabID: x.id)]
                try await fixture.installCarriers()
                let live = AgentModeViewModel.TabSession(tabID: y.id)
                live.installPersistentSessionBinding(.init(tabID: y.id, sessionID: c, workspaceID: workspace.id))
                live.runState = .running
                fixture.window.agentModeViewModel.test_installLiveSession(live)
                let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { [fixture.window] }, links: { ([], []) })
                let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [c]))
                let census = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(exact.records[c], census.records[c])
                XCTAssertEqual(exact.records[c]?.name, y.name)
                XCTAssertEqual(exact.records[c]?.runState, .running)

                // Presentation still prefers C, but B's persisted claim is real authority conflict.
                y.activeAgentSessionID = b
                workspace.composeTabs = [x, y]
                fixture.carriers = workspace
                try await fixture.installCarriers()
                fixture.window.agentModeViewModel.test_installLiveSession(live)
                try await assertCarrierReadIncomplete(source, sessionIDs: [c])
                let result = try await carrierGet(source, sessionID: c, workspaceID: workspace.id)
                XCTAssertEqual(result["code"], .string("ambiguous_binding"))
                XCTAssertNil(result["session"])
                XCTAssertNil(result["sessions"])
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testNilBoundArchivedCarrierRanksMetadataWithoutPromotingTheHistoryOnlyLoser() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let window = try XCTUnwrap(windows.first)
                let active = UUID(), older = UUID(), newer = UUID()
                let activeTab = ComposeTabState(name: "Active carrier", activeAgentSessionID: active)
                let archived = ComposeTabState(name: "Archived carrier")
                var workspace = WorkspaceModel(name: "Archived metadata ranking", repoPaths: [], ephemeralFlag: true, composeTabs: [activeTab])
                workspace.stashedTabs = [StashedTab(tab: archived)]
                let entries = [
                    active: carrierEntry(active, tabID: activeTab.id),
                    older: carrierEntry(older, tabID: archived.id, savedAt: 10),
                    newer: carrierEntry(newer, tabID: archived.id, savedAt: 20)
                ]
                let scanner = Scanner()
                await scanner.setWorkspaces([.init(
                    workspaceDir: URL(fileURLWithPath: "/tmp/inventory-archived-carrier"),
                    workspaceName: workspace.name, workspaceID: workspace.id,
                    records: [directRecord(id: older, parent: nil, workspace: workspace.id)],
                    indexReadFailed: false, indexSchemaVersion: nil
                )])
                // This exercises projection, not workspace restoration. Install the value fixture
                // after scanner setup so no durable activation can replace its synthetic metadata.
                installCarrierWindow(window, workspace: workspace, entries: entries)
                let installed = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                XCTAssertEqual(installed.id, workspace.id)
                XCTAssertEqual(installed.stashedTabs.map(\.tab.id), [archived.id])
                XCTAssertNil(installed.stashedTabs.first?.tab.activeAgentSessionID)
                let viewModel = window.agentModeViewModel
                let owner = try XCTUnwrap(viewModel.sessionIndexStore.sessionIndexOwner)
                XCTAssertEqual(owner.workspaceID, workspace.id)
                XCTAssertTrue(viewModel.sessionIndexStore.isOwnerCurrent(owner))
                XCTAssertEqual(Set(viewModel.test_ownerValidatedSessionIndex.keys), Set(entries.keys))
                let preferred = try XCTUnwrap(AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: archived.id, tabName: archived.name, entries: viewModel.sessionIndexStore.ownerValidatedEntries(forTabID: archived.id)))
                XCTAssertEqual(preferred.id, newer)

                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [window] }, links: { ([], []) })
                let census = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(Set(census.records.keys), Set([active, newer]))
                let censusWinner = try XCTUnwrap(census.records[newer])
                for ids in [Set([older]), Set([newer]), Set([older, newer])] {
                    let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: ids))
                    XCTAssertEqual(Set(exact.records.keys), ids.intersection([newer]))
                    XCTAssertNil(exact.records[older])
                    if ids.contains(newer) { XCTAssertEqual(try XCTUnwrap(exact.records[newer]), censusWinner) }
                }
                XCTAssertEqual(censusWinner.name, archived.name)
                XCTAssertTrue(censusWinner.isArchived)
                XCTAssertTrue(censusWinner.isLoaded)
                XCTAssertTrue(censusWinner.organizationStateIsKnown)
                let history = try await source.snapshot(read: .init())
                XCTAssertEqual(Set(history.records.keys), Set([active, older, newer]))
                let historyLoser = try XCTUnwrap(history.records[older])
                XCTAssertFalse(historyLoser.isLoaded)
                XCTAssertFalse(historyLoser.organizationStateIsKnown)
                let historyWinner = try XCTUnwrap(history.records[newer])
                XCTAssertTrue(historyWinner.isLoaded)
                XCTAssertTrue(historyWinner.isArchived)
                XCTAssertTrue(historyWinner.organizationStateIsKnown)
                XCTAssertEqual(historyWinner.name, archived.name)
            }
        }
    }

    /// All asynchronous initialization precedes installing these identical value projections.
    /// These tests exercise production source joining without independent persistent authorities
    /// turning a same-canonical-carrier fixture into different-workspace conflict accidentally.
    private func withCarrierWindows(
        count: Int, _ body: ([WindowState]) async throws -> Void
    ) async throws {
        var windows: [WindowState] = []
        for _ in 0 ..< count {
            let window = WindowState()
            windows.append(window)
            await window.workspaceManager.awaitInitialized()
        }
        do { try await body(windows) } catch {
            for window in windows.reversed() {
                await window.tearDown()
            }
            throw error
        }
        for window in windows.reversed() {
            await window.tearDown()
        }
    }

    private func installCarrierWindow(
        _ window: WindowState, workspace: WorkspaceModel, entries: [UUID: AgentSessionIndexEntry],
        live: (sessionID: UUID, tabID: UUID, state: AgentSessionRunState)? = nil
    ) {
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        let vm = window.agentModeViewModel
        for tabID in Array(vm.sessions.keys) {
            vm.test_removeSession(tabID: tabID)
        }
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        vm.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
        if let live {
            let session = AgentModeViewModel.TabSession(tabID: live.tabID)
            session.installPersistentSessionBinding(.init(tabID: live.tabID, sessionID: live.sessionID, workspaceID: workspace.id))
            session.runState = live.state
            vm.test_installLiveSession(session)
        }
    }

    func testInactiveCachedWorkspaceCannotOverrideActiveOwnerInventoryOrReviveRemovedCarrier() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID()
                let original = ComposeTabState(name: "Original", activeAgentSessionID: target)
                let cached = WorkspaceModel(
                    name: "Active owner", repoPaths: [], ephemeralFlag: true, composeTabs: [original]
                )
                let peer = WorkspaceModel(name: "Other active workspace", repoPaths: [], ephemeralFlag: true)
                let entries = [target: carrierEntry(target, tabID: original.id)]
                // Model the owning window's committed projections while the other workspace's
                // catalog still holds the original active tab. Real mutation/undo is exercised
                // by the paired production-organizer test; this test covers exact get/census.
                var changed = original
                changed.name = "Renamed"
                changed.isPinned = true
                changed.sidebarGroup = "New group"
                changed.sidebarGroupOrder = 3
                var changedWorkspace = cached
                changedWorkspace.composeTabs = [changed]
                var archivedWorkspace = changedWorkspace
                archivedWorkspace.composeTabs = []
                archivedWorkspace.stashedTabs = [StashedTab(tab: changed)]
                var removedWorkspace = cached
                removedWorkspace.composeTabs = []
                for projected in [changedWorkspace, archivedWorkspace, cached, removedWorkspace] {
                    installCarrierWindow(windows[0], workspace: projected, entries: entries)
                    installCarrierWindow(windows[1], workspace: peer, entries: [:])
                    windows[1].workspaceManager.workspaces.append(cached)
                    for ordered in [windows, Array(windows.reversed())] {
                        let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                        let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [target]))
                        let census = try await source.snapshot(read: .init(workspaceID: cached.id, loadedOnly: true))
                        if projected.composeTabs.isEmpty, projected.stashedTabs.isEmpty {
                            XCTAssertTrue(exact.records.isEmpty)
                            XCTAssertTrue(census.records.isEmpty, "Inactive cached carrier cannot revive a removed active-owner carrier")
                            continue
                        }
                        let record = try XCTUnwrap(exact.records[target])
                        XCTAssertEqual(Set(exact.records.keys), [target])
                        XCTAssertEqual(census.records[target], record)
                        let expected = try XCTUnwrap(projected.composeTabs.first ?? projected.stashedTabs.first?.tab)
                        XCTAssertEqual(record.name, expected.name)
                        XCTAssertEqual(record.isPinned, expected.isPinned)
                        XCTAssertEqual(record.sidebarGroup, expected.sidebarGroup)
                        XCTAssertEqual(record.isArchived, !projected.stashedTabs.isEmpty)
                        let result = try await carrierGet(source, sessionID: target, workspaceID: cached.id)
                        let row = try XCTUnwrap(result["session"]?.objectValue)
                        XCTAssertEqual(row["name"], .string(expected.name))
                        XCTAssertEqual(row["archived"], .bool(!projected.stashedTabs.isEmpty))
                        XCTAssertEqual(windows[1].workspaceManager.workspace(withID: cached.id)?.composeTabs, [original])
                    }
                }
            }
        }
    }

    func testDuplicatePhysicalCarriersFailClosedWithoutPoisoningUnrelatedExactTargets() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), unaffected = UUID()
                let tab = ComposeTabState(name: "Duplicate", activeAgentSessionID: target)
                let other = ComposeTabState(name: "Other carrier", activeAgentSessionID: target)
                let safe = ComposeTabState(name: "Unaffected", activeAgentSessionID: unaffected)
                let base = WorkspaceModel(name: "Duplicates", repoPaths: [], ephemeralFlag: true, composeTabs: [tab, safe])
                let empty = WorkspaceModel(name: "Other workspace", repoPaths: [], ephemeralFlag: true)
                for shape in ["active-active", "active-stash", "same-tab", "another-workspace"] {
                    var first = base, second = empty
                    switch shape {
                    case "active-active": first.composeTabs.append(other)
                    case "active-stash": first.stashedTabs = [StashedTab(tab: other)]
                    case "same-tab": first.composeTabs.append(tab)
                    default: second.composeTabs = [tab]
                    }
                    installCarrierWindow(windows[0], workspace: first, entries: [
                        target: carrierEntry(target, tabID: tab.id), unaffected: carrierEntry(unaffected, tabID: safe.id)
                    ])
                    installCarrierWindow(windows[1], workspace: second, entries: [target: carrierEntry(target, tabID: tab.id)])
                    for ordered in [windows, Array(windows.reversed())] {
                        let scanner = Scanner()
                        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { ordered }, links: { ([], []) })
                        let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [unaffected]))
                        XCTAssertEqual(Set(exact.records.keys), Set([unaffected]), shape)
                        XCTAssertEqual(exact.records[unaffected]?.name, safe.name, shape)
                        try await assertCarrierReadIncomplete(source, sessionIDs: [target])
                        try await assertCarrierReadIncomplete(source)
                        let scans = await scanner.capturedQueries()
                        XCTAssertTrue(scans.isEmpty)
                    }
                }
            }
        }
    }

    func testAmbiguousBindingOmitsOnlyThatSessionAndNeverFallsBackToHistory() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let target = UUID(), healthy = UUID()
                let tabs = [
                    ComposeTabState(name: "First binding", activeAgentSessionID: target),
                    ComposeTabState(name: "Second binding", activeAgentSessionID: target),
                    ComposeTabState(name: "Healthy", activeAgentSessionID: healthy)
                ]
                let workspace = WorkspaceModel(name: "Mixed carriers", repoPaths: [], ephemeralFlag: true, composeTabs: tabs)
                installCarrierWindow(windows[0], workspace: workspace, entries: [:])
                let scanner = Scanner()
                await scanner.setWorkspaces([.init(
                    workspaceDir: URL(fileURLWithPath: "/tmp/inventory-unresolved-history"),
                    workspaceName: workspace.name, workspaceID: workspace.id,
                    records: [directRecord(id: target, parent: nil, workspace: workspace.id)],
                    indexReadFailed: false, indexSchemaVersion: nil
                )])
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { windows }, links: { ([], []) })
                for loadedOnly in [true, false] {
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: loadedOnly))
                    XCTAssertEqual(Set(snapshot.records.keys), [healthy])
                    XCTAssertEqual(snapshot.unresolvedSessions, [target: "ambiguous_binding"])
                    XCTAssertFalse(snapshot.isComplete)
                    XCTAssertFalse(snapshot.recordsComplete)
                    XCTAssertTrue(snapshot.knownSessionIDs.contains(target))
                    XCTAssertFalse(snapshot.isMissing(target))
                }
            }
        }
    }

    func testReplicaSaveDateDriftRetainsSessionAndUsesLatestActivity() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), healthy = UUID()
                let tab = ComposeTabState(name: "Replica", activeAgentSessionID: target)
                let safe = ComposeTabState(name: "Healthy", activeAgentSessionID: healthy)
                let workspace = WorkspaceModel(name: "Replicas", repoPaths: [], ephemeralFlag: true, composeTabs: [tab, safe])
                for (index, window) in windows.enumerated() {
                    installCarrierWindow(window, workspace: workspace, entries: [
                        target: carrierEntry(target, tabID: tab.id, savedAt: Double(20 + index)),
                        healthy: carrierEntry(healthy, tabID: safe.id)
                    ])
                }
                for ordered in [windows, Array(windows.reversed())] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(snapshot.records.keys), [healthy, target])
                    XCTAssertEqual(snapshot.records[target]?.lastActivityAt, Date(timeIntervalSince1970: 21))
                    XCTAssertTrue(snapshot.unresolvedSessions.isEmpty)
                    XCTAssertTrue(snapshot.recordsComplete)
                }
            }
        }
    }

    func testReplicaAwaitingWorkspaceAdoptionDoesNotCauseReplicaMismatch() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), parent = UUID()
                let tab = ComposeTabState(name: "Adopted Replica", activeAgentSessionID: target)
                let workspace = WorkspaceModel(name: "Replicas", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                var populated = carrierEntry(target, tabID: tab.id, savedAt: 25, state: "completed")
                populated.parentSessionID = parent
                installCarrierWindow(windows[0], workspace: workspace, entries: [target: populated])
                // Simulate a second window whose destination owner was installed before host preparation finished.
                installCarrierWindow(windows[1], workspace: workspace, entries: [:])
                windows[1].agentModeViewModel.runtimeSessionStore.setWorkspaceAdoptionPending(true)
                defer { windows[1].agentModeViewModel.runtimeSessionStore.setWorkspaceAdoptionPending(false) }

                let capture = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: [target])
                let awaitingRow = try XCTUnwrap(capture.rows.first { $0.window === windows[1] })
                XCTAssertFalse(awaitingRow.hasCurrentMetadataOwner)

                for ordered in [windows, Array(windows.reversed())] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(snapshot.records.keys), [target])
                    XCTAssertEqual(snapshot.records[target]?.parentSessionID, parent)
                    XCTAssertEqual(snapshot.records[target]?.runState, .completed)
                    XCTAssertTrue(snapshot.unresolvedSessions.isEmpty)
                    XCTAssertTrue(snapshot.recordsComplete)
                }
            }
        }
    }

    /// Defect #4 (#1877): After host adoption clears `isAwaitingWorkspaceAdoption`, `refreshSessionListCache`
    /// populates the index asynchronously (`ownerValidatedSessionListCacheReady == false`). A replica in that
    /// window must not claim `hasCurrentMetadataOwner == true` and trigger `replica_mismatch` against a ready peer,
    /// and flipping readiness must invalidate `WindowFence.isCurrent()`.
    func testPostAdoptionUnreadySessionListCacheYieldsMetadataWithoutReplicaMismatch() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), parent = UUID()
                let tab = ComposeTabState(name: "Indexing Replica", activeAgentSessionID: target)
                let workspace = WorkspaceModel(name: "Indexing Replicas", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                var populated = carrierEntry(target, tabID: tab.id, savedAt: 25, state: "completed")
                populated.parentSessionID = parent
                installCarrierWindow(windows[0], workspace: workspace, entries: [target: populated])
                // Window 1 has completed workspace adoption (isAwaitingWorkspaceAdoption == false)
                // with a current owner, but its async session-list cache has not finished populating yet.
                installCarrierWindow(windows[1], workspace: workspace, entries: [:])
                let owner1 = try XCTUnwrap(windows[1].agentModeViewModel.sessionIndexStore.sessionIndexOwner)
                windows[1].agentModeViewModel.sessionIndexStore.setSessionListCacheReady(false, for: owner1)
                XCTAssertFalse(windows[1].agentModeViewModel.isAwaitingWorkspaceAdoption)
                XCTAssertFalse(windows[1].agentModeViewModel.ownerValidatedSessionListCacheReady)

                let capture = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: [target])
                let readyRow = try XCTUnwrap(capture.rows.first { $0.window === windows[0] })
                let indexingRow = try XCTUnwrap(capture.rows.first { $0.window === windows[1] })
                XCTAssertTrue(readyRow.hasCurrentMetadataOwner)
                XCTAssertFalse(indexingRow.hasCurrentMetadataOwner)
                XCTAssertTrue(capture.isCurrent())

                for ordered in [windows, Array(windows.reversed())] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(snapshot.records.keys), [target])
                    XCTAssertEqual(snapshot.records[target]?.parentSessionID, parent)
                    XCTAssertEqual(snapshot.records[target]?.runState, .completed)
                    XCTAssertTrue(snapshot.unresolvedSessions.isEmpty)
                    XCTAssertTrue(snapshot.recordsComplete)
                }

                // When Window 1's index finishes, the pre-ready capture fence must invalidate cleanly.
                windows[1].agentModeViewModel.sessionIndexStore.setSessionListCacheReady(true, for: owner1)
                XCTAssertFalse(capture.isCurrent(), "Flipping ownerValidatedSessionListCacheReady must invalidate WindowFence")
            }
        }
    }

    /// Defect #4 (#1877): A retained live session whose sole physical carrier is its matching stashed
    /// tab must not be falsely flagged as a contradictory carrier, while a mismatched tab/workspace
    /// live session must remain contradictory.
    func testRetainedLiveSessionOnMatchingStashedCarrierIsNotMarkedContradictory() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let window = try XCTUnwrap(windows.first)
                let target = UUID(), mismatched = UUID()
                let archivedTab = ComposeTabState(name: "Archived Running", activeAgentSessionID: target)
                let otherArchivedTab = ComposeTabState(name: "Other Archived", activeAgentSessionID: mismatched)
                var workspace = WorkspaceModel(name: "Stashed Live", repoPaths: [], ephemeralFlag: true, composeTabs: [])
                workspace.stashedTabs = [StashedTab(tab: archivedTab), StashedTab(tab: otherArchivedTab)]
                installCarrierWindow(
                    window, workspace: workspace,
                    entries: [
                        target: carrierEntry(target, tabID: archivedTab.id, state: "completed"),
                        mismatched: carrierEntry(mismatched, tabID: otherArchivedTab.id)
                    ],
                    live: (sessionID: target, tabID: archivedTab.id, state: .running)
                )
                // Also install a mismatched live session at a different tabID for `mismatched`.
                let wrongTabSession = AgentModeViewModel.TabSession(tabID: UUID())
                wrongTabSession.installPersistentSessionBinding(
                    .init(tabID: wrongTabSession.tabID, sessionID: mismatched, workspaceID: workspace.id)
                )
                window.agentModeViewModel.test_installLiveSession(wrongTabSession)

                let capture = AgentSessionCarrierResolver.capture(windows: [window], sessionIDs: [target, mismatched])
                XCTAssertFalse(capture.contradictoryCarrierSessionIDs.contains(target))
                XCTAssertFalse(capture.ambiguousSessionIDs.contains(target))
                XCTAssertEqual(capture.uniqueLocations[target]?.tab.id, archivedTab.id)
                XCTAssertNotNil(capture.uniqueLocations[target]?.stashedTabID)

                XCTAssertTrue(capture.contradictoryCarrierSessionIDs.contains(mismatched))
                XCTAssertTrue(capture.ambiguousSessionIDs.contains(mismatched))

                let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { windows }, links: { ([], []) })
                let inventory = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(inventory.records[target]?.isArchived, true)
                XCTAssertEqual(inventory.records[target]?.runState, .running)
                XCTAssertEqual(inventory.unresolvedSessions[mismatched], "ambiguous_binding")

                // A second process-owned writer can exist without a presenting window.
                let competingScope = AgentSessionRuntimeStore.shared.makeScope()
                let competingSession = competingScope.makeSession(tabID: archivedTab.id)
                competingSession.installPersistentSessionBinding(
                    .init(tabID: archivedTab.id, sessionID: target, workspaceID: workspace.id)
                )
                competingScope.installSession(competingSession)
                defer { competingScope.removeAllSessions() }

                let conflicted = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertNil(conflicted.records[target])
                XCTAssertEqual(conflicted.unresolvedSessions[target], "ambiguous_binding")
            }
        }
    }

    /// Defect #4 (#1877): When a canonical window attempts a workspace switch A -> B that suspends
    /// or is refused before host adoption, `AgentSessionCarrierResolver.capture` and
    /// `OpenWindowsDelegationProvenanceSource` must keep Workspace A's live session unique to A
    /// without stamping it with B or marking it contradictory/ambiguous.
    func testCanonicalHostSuspendedAndRefusedSwitchPreservesCarrierAndProvenanceUniqueness() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            struct StubSwitchRefusal: Error {}

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CanonicalCarrierSwitch-\(UUID().uuidString)", isDirectory: true)
            let repoA = directory.appendingPathComponent("repo-a", isDirectory: true)
            let repoB = directory.appendingPathComponent("repo-b", isDirectory: true)
            try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "canonical-carrier-\(UUID().uuidString)", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            addTeardownBlock { @MainActor in
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            }
            let transport = MCPService(
                controller: ServerController(), hostBootstrapOperation: {},
                controllerStartOperation: {}, controllerFullShutdownOperation: {}
            )
            addTeardownBlock { await transport.fullShutdown() }

            let providerResources = AgentRunProviderComposition(
                headless: { _, _ in preconditionFailure("Carrier switch test must not launch headless provider") },
                acp: { _, _ in preconditionFailure("Carrier switch test must not launch ACP provider") },
                controller: { _, _ in preconditionFailure("Carrier switch test must not launch ACP controller") }
            )
            let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
            WindowStatesManager.shared.registerWindowState(window)
            addTeardownBlock { @MainActor in
                let activeHost = window.agentModeViewModel.runtimeHost
                if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                    WindowStatesManager.shared.unregisterWindowState(window)
                    await window.tearDown()
                }
                if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                    _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
                }
            }

            let sessionID = UUID()
            let tabA = ComposeTabState(name: "Host A Session", activeAgentSessionID: sessionID)
            var workspaceA = WorkspaceModel(
                name: "Workspace A", repoPaths: [repoA.path],
                customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
            )
            workspaceA.composeTabs = [tabA]
            workspaceA.activeComposeTabID = tabA.id
            let savedA = AgentSession(
                id: sessionID, workspaceID: workspaceA.id, composeTabID: tabA.id,
                name: tabA.name, items: [AgentChatItemPersist(from: .user("hello", sequenceIndex: 0))]
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(savedA, for: workspaceA)
            let workspaceB = WorkspaceModel(
                name: "Workspace B", repoPaths: [repoB.path],
                customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
            )

            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
            _ = try await authority.create(
                workspaceA, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceA)
            )
            _ = try await authority.create(
                workspaceB, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceB)
            )
            try await AsyncTestWait.waitUntil("project workspaces A and B") {
                window.workspaceManager.workspace(withID: workspaceA.id) != nil
                    && window.workspaceManager.workspace(withID: workspaceB.id) != nil
            }
            let switchedA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "carrierA", silent: true)
            XCTAssertTrue(switchedA.didSwitch)
            let adoptedA = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
            XCTAssertTrue(adoptedA)
            let vm = window.agentModeViewModel
            let hostA = vm.runtimeHost
            let sessionA = await vm.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
            XCTAssertEqual(sessionA.activeAgentSessionID, sessionID)

            // Suspend and then refuse host preparation for Workspace B.
            let enteredPreparation = expectation(description: "entered workspace B host preparation")
            let releasePreparation = AsyncStream<Void>.makeStream()
            let previousPreparation = vm.canonicalWorkspaceHostPreparation
            vm.canonicalWorkspaceHostPreparation = { _, _, _ in
                enteredPreparation.fulfill()
                var release = releasePreparation.stream.makeAsyncIterator()
                _ = await release.next()
                throw StubSwitchRefusal()
            }
            defer {
                releasePreparation.continuation.finish()
                vm.canonicalWorkspaceHostPreparation = previousPreparation
            }

            let switchTask = Task { @MainActor in
                await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "carrierB", silent: true)
            }
            await fulfillment(of: [enteredPreparation], timeout: 3)

            // While switch to B is suspended: capture must not stamp S_A with B or mark contradictory.
            let suspendedCapture = AgentSessionCarrierResolver.capture(windows: [window], sessionIDs: [sessionID])
            XCTAssertFalse(suspendedCapture.contradictoryCarrierSessionIDs.contains(sessionID))
            XCTAssertFalse(suspendedCapture.ambiguousSessionIDs.contains(sessionID))
            XCTAssertFalse(suspendedCapture.claimedWorkspaceIDs[sessionID]?.contains(workspaceB.id) == true)
            let provenanceSource = OpenWindowsDelegationProvenanceSource(windows: { [window] })
            XCTAssertEqual(provenanceSource.resolutionState(for: sessionID), .unique)

            // Release preparation to refuse B: S_A must still stay unique to A, never stamped with B.
            releasePreparation.continuation.finish()
            _ = await switchTask.value
            try await AsyncTestWait.waitUntil("workspace B activation refusal settles") {
                vm.refusedWorkspaceActivationOwner != nil
            }
            XCTAssertNotNil(vm.refusedWorkspaceActivationOwner)

            let refusedCapture = AgentSessionCarrierResolver.capture(windows: [window], sessionIDs: [sessionID])
            XCTAssertFalse(refusedCapture.contradictoryCarrierSessionIDs.contains(sessionID))
            XCTAssertFalse(refusedCapture.ambiguousSessionIDs.contains(sessionID))
            XCTAssertFalse(refusedCapture.claimedWorkspaceIDs[sessionID]?.contains(workspaceB.id) == true)
            XCTAssertEqual(provenanceSource.resolutionState(for: sessionID), .unique)

            if !hostA.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([hostA.beginFinalShutdown()])
            }
        }
    }

    func testLoadedCaptureRetriesWhenAdoptionSettlesWithoutChangingIndexOwner() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let target = UUID(), parent = UUID()
                let tab = ComposeTabState(name: "Adoption capture", activeAgentSessionID: target)
                let workspace = WorkspaceModel(name: "Adoption", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                var entry = carrierEntry(target, tabID: tab.id)
                entry.parentSessionID = parent
                let window = windows[0]
                installCarrierWindow(window, workspace: workspace, entries: [target: entry])
                let viewModel = window.agentModeViewModel
                let scope = viewModel.runtimeSessionStore
                let owner = try XCTUnwrap(viewModel.sessionIndexStore.sessionIndexOwner)
                scope.setWorkspaceAdoptionPending(true)
                defer { scope.setWorkspaceAdoptionPending(false) }

                var attempts = 0
                let source = LiveAgentSessionInventorySource(
                    scanner: Scanner(), windows: { windows },
                    loadedProjectionCheckpoint: {
                        attempts += 1
                        if attempts == 1 { scope.setWorkspaceAdoptionPending(false) }
                    },
                    links: { ([], []) }
                )
                let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(viewModel.sessionIndexStore.sessionIndexOwner, owner)
                XCTAssertEqual(viewModel.sessionIndexStore.latestSessionIndexOwner, owner)
                XCTAssertEqual(attempts, 2)
                XCTAssertEqual(snapshot.records[target]?.parentSessionID, parent)
                XCTAssertTrue(snapshot.recordsComplete)
            }
        }
    }

    func testLoadedCaptureRetriesOnceDiscardsInvalidatedRowsAndPropagatesCancellation() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                for outcome in ["recover", "exhaust", "cancel", "budget"] {
                    let target = UUID()
                    let tab = ComposeTabState(name: "Invalidated row", activeAgentSessionID: target)
                    var workspace = WorkspaceModel(name: "Capture", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                    installCarrierWindow(windows[0], workspace: workspace, entries: [:])
                    var attempts = 0
                    let clock = ProjectionClock(stopAt: 100)
                    let source = LiveAgentSessionInventorySource(
                        scanner: Scanner(), windows: { windows },
                        loadedProjectionCheckpoint: {
                            attempts += 1
                            if outcome == "cancel" { throw CancellationError() }
                            if outcome == "budget", attempts == 2 {
                                for _ in 0 ..< 100 {
                                    _ = clock.now()
                                }
                            }
                            if attempts == 1 || outcome == "exhaust" {
                                workspace.composeTabs[0].name = "Fresh capture"
                                self.installCarrierWindow(windows[0], workspace: workspace, entries: [:])
                                // Owner generations are the production capture's freshness fence.
                                let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: UInt64(attempts + 1))
                                windows[0].agentModeViewModel.test_installSessionIndexSnapshot(
                                    [:], owner: owner, latestOwner: owner, activeWorkspace: workspace
                                )
                            }
                        }, links: { ([], []) }
                    )
                    do {
                        let snapshot = try await source.snapshot(read: .init(loadedOnly: true, budget: clock.budget()))
                        XCTAssertEqual(outcome, "recover")
                        XCTAssertEqual(snapshot.records[target]?.name, "Fresh capture", "invalidated rows must never escape")
                    } catch let failure as AgentSessionInventoryReadFailure {
                        if outcome == "budget" {
                            XCTAssertEqual(failure, .budgetExceeded, "retry must not replace the invocation’s expired budget")
                        } else {
                            XCTAssertEqual(outcome, "exhaust")
                            XCTAssertEqual(failure, .incomplete(.sessionsChangedDuringRead))
                        }
                    } catch is CancellationError {
                        XCTAssertEqual(outcome, "cancel")
                    }
                    XCTAssertEqual(attempts, outcome == "cancel" ? 1 : 2, "exactly one internal retry, and none for cancellation")
                }
            }
        }
    }

    func testUnresolvedDiagnosticsAreRenderedAndIDsRedactedAcrossInventoryTreeAndLinks() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID(), hidden = UUID(), workspace = UUID()
        let source = LoadedProjectionSource(records: [
            .init(sessionID: caller, name: "Root", workspaceID: workspace, isLoaded: true, lastActivityAt: Date())
        ])
        source.unresolvedSessions = [hidden: "ambiguous_binding"]
        for kind in [DomainDelegationScopeKind.allSessions, .workspace(workspaceID: workspace)] {
            let scope = try grant(runtime: runtime, caller: caller, kind: kind)
            let handler = AgentSessionInventoryOperationHandler(
                source: source, scopeChain: { runtime.scopeChain(from: $0) },
                isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
                isLeaseCurrent: { runtime.isCurrent($0) }
            )
            for operation in [DomainAgentSessionTargetOperation.adminInventory, .adminTree, .adminLinks] {
                let value = try await handler.perform(.init(
                    request: .init(operation: operation, caller: .agentSession(caller)),
                    scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
                ))
                let object = try XCTUnwrap(value.objectValue)
                XCTAssertEqual(object["result"], .string("partial"))
                XCTAssertEqual(object["total_complete"], .bool(false))
                XCTAssertEqual(object["unresolved_session_count"], .int(1))
                let items = try XCTUnwrap(object["unresolved_sessions"]?.arrayValue)
                if kind == .allSessions {
                    XCTAssertEqual(items.first?.objectValue?["session_id"], .string(hidden.uuidString))
                    XCTAssertEqual(items.first?.objectValue?["code"], .string("ambiguous_binding"))
                    XCTAssertNotNil(items.first?.objectValue?["next_step"])
                } else {
                    XCTAssertTrue(items.isEmpty)
                    XCTAssertEqual(object["unresolved_sessions_redacted_count"], .int(1))
                    XCTAssertFalse(String(describing: value).contains(hidden.uuidString))
                }
            }
        }
    }

    func testUnresolvedGrantedTreeRootReturnsPartialInsteadOfAbortingDiscovery() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .tree(rootSessionID: caller))
        let source = LoadedProjectionSource(records: [])
        source.unresolvedSessions = [caller: "ambiguous_binding"]
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let result = try await handler.perform(.init(
            request: .init(operation: .adminTree, caller: .agentSession(caller)),
            scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
        ))
        XCTAssertEqual(result.objectValue?["result"], .string("partial"))
        XCTAssertEqual(result.objectValue?["tree"], .null)
        XCTAssertEqual(result.objectValue?["unresolved_sessions"]?.arrayValue?.first?.objectValue?["session_id"], .string(caller.uuidString))
    }

    func testLoadedFilterSkipsHistoryButGlobalPredicatesStillRequireIt() async throws {
        var filter = DomainAgentSessionInventoryFilter()
        filter.loaded = true
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let read = AgentSessionInventoryRead.scoped(chain: [], filter: filter)
        XCTAssertTrue(read.loadedOnly)
        _ = try await source.snapshot(read: read)
        let scans = await scanner.capturedQueries()
        XCTAssertTrue(scans.isEmpty)
        filter.hasLinks = false
        XCTAssertFalse(AgentSessionInventoryRead.scoped(chain: [], filter: filter).loadedOnly)
        // Loaded rows obtain their creation dates from history, not sidebar carriers.
        filter.hasLinks = nil
        filter.createdBefore = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(AgentSessionInventoryRead.scoped(chain: [], filter: filter).loadedOnly)
        filter.createdBefore = nil
        filter.createdAfter = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(AgentSessionInventoryRead.scoped(chain: [], filter: filter).loadedOnly)
    }

    func testCanonicalCarrierRuntimeJoinPreservesLiveEvidenceAcrossWindowOrders() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 3) { windows in
                let target = UUID()
                var tab = ComposeTabState(name: "Canonical carrier", activeAgentSessionID: target)
                tab.lastModified = Date(timeIntervalSince1970: 20)
                let workspace = WorkspaceModel(name: "Shared canonical workspace", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                typealias Observation = (live: AgentSessionRunState?, fallback: String?)
                let cases: [(String, [Observation], DomainAgentSessionInventoryRunState)] = [
                    ("absent then live", [(nil, nil), (.running, "idle")], .running),
                    ("equal live", [(.running, "idle"), (.running, "idle")], .running),
                    ("different live", [(.running, "idle"), (.idle, "idle")], .unknown),
                    ("different fallback", [(nil, "running"), (nil, "idle")], .unknown),
                    ("live fallback live", [(.running, "idle"), (nil, "idle"), (.idle, "idle")], .unknown),
                    ("conflicting fallback plus live", [(nil, "idle"), (nil, "completed"), (.running, "idle")], .running)
                ]
                for (label, observations, expected) in cases {
                    for (index, observation) in observations.enumerated() {
                        let entries = observation.fallback.map { [target: carrierEntry(target, tabID: tab.id, state: $0)] } ?? [:]
                        installCarrierWindow(
                            windows[index], workspace: workspace, entries: entries,
                            live: observation.live.map { (target, tab.id, $0) }
                        )
                    }
                    let orders = observations.count == 2 ? [[0, 1], [1, 0]] : [
                        [0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]
                    ]
                    for order in orders {
                        let ordered = order.map { windows[$0] }
                        let scanner = Scanner()
                        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { ordered }, links: { ([], []) })
                        let selectors: [Set<UUID>?] = [Set([target]), nil]
                        for ids in selectors {
                            let snapshot = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: ids))
                            XCTAssertEqual(Set(snapshot.records.keys), Set([target]), "\(label) \(order)")
                            XCTAssertEqual(snapshot.records[target]?.runState, expected, "\(label) \(order)")
                            XCTAssertTrue(snapshot.unresolvedSessions.isEmpty, "Run-state disagreement is not a binding conflict")
                        }
                        let result = try await carrierGet(source, sessionID: target, workspaceID: workspace.id)
                        XCTAssertEqual(result["session"]?.objectValue?["state"], .string(expected.rawValue), label)
                        let scans = await scanner.capturedQueries()
                        let direct = await scanner.capturedDirectQueries()
                        XCTAssertTrue(scans.isEmpty && direct.isEmpty)
                    }
                }

                // A shared canonical key cannot reconcile different organization projections.
                var pinnedWorkspace = workspace
                pinnedWorkspace.composeTabs[0].isPinned = true
                let entries = [target: carrierEntry(target, tabID: tab.id)]
                installCarrierWindow(windows[0], workspace: workspace, entries: entries)
                installCarrierWindow(windows[1], workspace: pinnedWorkspace, entries: entries)
                for order in [[0, 1], [1, 0]] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { order.map { windows[$0] } }, links: { ([], []) })
                    try await assertCarrierReadIncomplete(source, sessionIDs: [target])
                    try await assertCarrierReadIncomplete(source)
                    let result = try await carrierGet(source, sessionID: target, workspaceID: workspace.id)
                    XCTAssertEqual(result["code"], .string("ambiguous_binding"))
                    XCTAssertNil(result["session"])
                }

                // Real history fallback is weaker than exact live evidence too; keep every other
                // projected field identical so this tests evidence precedence, not metadata conflict.
                for window in windows.prefix(2) {
                    installCarrierWindow(window, workspace: workspace, entries: [:])
                }
                installCarrierWindow(windows[1], workspace: workspace, entries: [:], live: (target, tab.id, .running))
                let scanner = Scanner()
                var history = directRecord(id: target, parent: nil, workspace: workspace.id)
                history.savedAt = tab.lastModified
                history.lastRunStateRaw = "failed"
                await scanner.setWorkspaces([.init(
                    workspaceDir: URL(fileURLWithPath: "/tmp/inventory-runtime-evidence"),
                    workspaceName: workspace.name, workspaceID: workspace.id, records: [history],
                    indexReadFailed: false, indexSchemaVersion: nil
                )])
                for order in [[0, 1], [1, 0]] {
                    let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { order.map { windows[$0] } }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init())
                    XCTAssertEqual(snapshot.records[target]?.runState, .running)
                    XCTAssertEqual(snapshot.records[target]?.isLoaded, true)
                }
            }
        }
    }

    private func directRecord(id: UUID, parent: UUID?, workspace: UUID?) -> AgentSessionMetadataRecord {
        AgentSessionMetadataRecord(
            id: id, filename: "AgentSession-\(id.uuidString).json", workspaceID: workspace, composeTabID: nil,
            name: "Exact member", savedAt: Date(), lastUserMessageAt: nil, itemCount: 0,
            transcriptProjectionCounts: nil, hasUnknownConversationContent: false,
            agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            lastRunStateRaw: "idle", autoEditEnabled: false, parentSessionID: parent,
            isMCPOriginated: false, serializationVersion: nil, observedFileSize: nil,
            observedFileModificationDate: nil, lastIndexedAt: Date()
        )
    }

    func testUnloadedTreeGetAndMixedRenameUseExactPersistedAncestryWithoutGlobalScan() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let root = UUID(), loaded = UUID(), unloaded = UUID(), ancestor = UUID(), workspace = UUID()
        let scope = try grant(runtime: runtime, caller: root, kind: .tree(rootSessionID: root))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(root, parent: nil, workspace: workspace)
        provenance.add(loaded, parent: root, workspace: workspace)
        let scanner = Scanner()
        await scanner.setDirectRecords([
            directRecord(id: unloaded, parent: ancestor, workspace: workspace),
            directRecord(id: ancestor, parent: root, workspace: workspace)
        ])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in root }
        )
        let handler = Handler([.adminGet, .adminRename])
        frontDoor.register(handler)
        guard case let .completed(get) = try await frontDoor.perform(.init(
            operation: .adminGet, caller: .agentSession(root), scopeID: scope.id, targetSessionIDs: [unloaded]
        )) else { return XCTFail("persisted tree member must have a read-shaped unavailable outcome") }
        XCTAssertEqual(get.objectValue?["code"], .string("workspace_not_loaded"))
        XCTAssertNil(get.objectValue?["items"])
        XCTAssertFalse(handler.performed)
        guard case let .completed(rename) = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(root), scopeID: scope.id,
            targetSessionIDs: [loaded, unloaded], arguments: ["name": .string("Renamed")]
        )) else { return XCTFail("mixed batch must retain the proven loaded member") }
        XCTAssertTrue(handler.performed)
        XCTAssertEqual(handler.targets, [loaded])
        guard case let .array(items)? = rename.objectValue?["items"] else {
            return XCTFail("mixed mutation must include an unloaded item receipt")
        }
        XCTAssertEqual(items.first?.objectValue?["session_id"], .string(unloaded.uuidString))
        XCTAssertEqual(items.first?.objectValue?["reason"], .string("workspace_not_loaded"))
        let global = await scanner.capturedQueries()
        let exact = await scanner.capturedDirectQueries()
        let budgets = await scanner.capturedBudgets()
        XCTAssertTrue(global.isEmpty)
        XCTAssertEqual(Set(exact), Set([unloaded, ancestor, root]))
        XCTAssertEqual(exact.count, 6)
        XCTAssertTrue(budgets[0] === budgets[1] && budgets[1] === budgets[2])
    }

    func testColdRealScannerUnloadedTreeGetAndMixedRenameReadOnlyTheExactWorkspaceIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-cold-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = UUID(), loaded = UUID(), unloaded = UUID(), ancestor = UUID(), workspace = UUID()
        let selected = directory.appendingPathComponent("Workspaces/Workspace-\(workspace.uuidString)")
        let unrelated = directory.appendingPathComponent("Workspaces/Workspace-\(UUID().uuidString)")
        let records = [
            directRecord(id: unloaded, parent: ancestor, workspace: workspace),
            directRecord(id: ancestor, parent: root, workspace: workspace)
        ]
        for location in [selected, unrelated] {
            let sessions = location.appendingPathComponent("AgentSessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let entries = location == selected ? records : [directRecord(id: UUID(), parent: nil, workspace: UUID())]
            try JSONEncoder().encode(AgentSessionMetadataIndex(entries: entries))
                .write(to: sessions.appendingPathComponent("AgentSessionIndex.json"))
            for entry in entries {
                try JSONEncoder().encode(AgentSession(id: entry.id, name: entry.name))
                    .write(to: sessions.appendingPathComponent(entry.filename))
            }
            try Data("{\"id\":\"\(workspace.uuidString)\",\"name\":\"Cold workspace\"}".utf8)
                .write(to: location.appendingPathComponent("workspace.json"))
        }
        for operation in [DomainAgentSessionTargetOperation.adminGet, .adminRename] {
            // A fresh scanner for each operation: neither receipt may depend on a warm global cache.
            let scanner = HistorySessionScanner(
                applicationSupportRoot: directory, workspaceDirectoryProvider: { _ in [selected, unrelated] }
            )
            let initialEntries = await scanner.indexScanCacheEntryCountForTesting
            XCTAssertEqual(initialEntries, 0)
            let cold = try await scanner.locateSession(sessionID: unloaded, requestBudget: .standalone())
            XCTAssertEqual(cold.location?.workspaceDir, selected)
            XCTAssertNil(cold.location?.record, "real cold lookup intentionally has location but no cached metadata")
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let scope = try grant(runtime: runtime, caller: root, kind: .tree(rootSessionID: root))
            let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            provenance.add(root, parent: nil, workspace: workspace)
            provenance.add(loaded, parent: root, workspace: workspace)
            let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
            let frontDoor = AgentSessionAdministrationFrontDoor(
                core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
                projector: projector, inventory: source, liveBoundSession: { _ in root }
            )
            let handler = Handler([operation])
            frontDoor.register(handler)
            guard case let .completed(value) = try await frontDoor.perform(.init(
                operation: operation, caller: .agentSession(root), scopeID: scope.id,
                targetSessionIDs: operation == .adminGet ? [unloaded] : [loaded, unloaded],
                arguments: operation == .adminGet ? [:] : ["name": .string("Renamed")]
            )) else { return XCTFail("cold persisted ancestry must prove the unloaded tree member") }
            if operation == .adminGet {
                XCTAssertEqual(value.objectValue?["code"], .string("workspace_not_loaded"))
                XCTAssertNil(value.objectValue?["items"])
                XCTAssertFalse(handler.performed)
            } else {
                XCTAssertEqual(handler.targets, [loaded])
                guard case let .array(items)? = value.objectValue?["items"] else { return XCTFail("missing unloaded receipt") }
                XCTAssertEqual(items.first?.objectValue?["session_id"], .string(unloaded.uuidString))
                XCTAssertEqual(items.first?.objectValue?["reason"], .string("workspace_not_loaded"))
            }
            let decoded = await scanner.indexDecodeCountForTesting
            let inspected = await scanner.workspaceInspectionCountForTesting
            let transcripts = await scanner.transcriptDecodeCountForTesting
            XCTAssertEqual(decoded, 1, "unrelated current-schema index must not be decoded")
            XCTAssertEqual(inspected, 1, "exact metadata fallback must not perform a global inventory")
            XCTAssertEqual(transcripts, 0, "provenance needs only the bounded index, not transcript hydration")
        }
    }

    func testColdAndWarmRealWorkspaceScopeResolveLegacyRecordWorkspaceFromExactIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-legacy-workspace-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let caller = UUID(), target = UUID(), workspace = UUID()
        let selected = directory.appendingPathComponent("Workspaces/Workspace-\(workspace.uuidString)")
        let sessions = selected.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let record = directRecord(id: target, parent: nil, workspace: nil)
        try JSONEncoder().encode(AgentSessionMetadataIndex(entries: [record]))
            .write(to: sessions.appendingPathComponent("AgentSessionIndex.json"))
        try JSONEncoder().encode(AgentSession(id: target, name: record.name))
            .write(to: sessions.appendingPathComponent(record.filename))
        try Data("{\"id\":\"\(workspace.uuidString)\",\"name\":\"Legacy placement\"}".utf8)
            .write(to: selected.appendingPathComponent("workspace.json"))
        for warm in [false, true] {
            let scanner = HistorySessionScanner(applicationSupportRoot: directory, workspaceDirectoryProvider: { _ in [selected] })
            if warm {
                _ = try await scanner.scanWorkspaces(matching: selected.lastPathComponent, requestBudget: .standalone())
                let lookup = try await scanner.locateSession(sessionID: target, requestBudget: .standalone())
                XCTAssertNotNil(lookup.location?.record)
                XCTAssertNil(lookup.location?.record?.workspaceID, "warm legacy records still need scanner-owned placement")
            }
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
            let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            provenance.add(caller, parent: nil, workspace: workspace)
            let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
            let frontDoor = AgentSessionAdministrationFrontDoor(
                core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
                projector: projector, inventory: source, liveBoundSession: { _ in caller }
            )
            let handler = Handler([.adminGet])
            frontDoor.register(handler)
            guard case let .completed(value) = try await frontDoor.perform(.init(
                operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
            )) else { return XCTFail("scanner-owned exact workspace must prove legacy placement, warm=\(warm)") }
            XCTAssertEqual(value.objectValue?["code"], .string("workspace_not_loaded"))
            XCTAssertFalse(handler.performed)
            let decoded = await scanner.indexDecodeCountForTesting
            let hydrated = await scanner.transcriptDecodeCountForTesting
            XCTAssertEqual(decoded, 1)
            XCTAssertEqual(hydrated, 0)
        }
    }

    func testExactAncestryProbePropagatesCancellation() async throws {
        let scanner = Scanner()
        await scanner.setCancellation()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        do {
            _ = try await source.snapshot(read: .init(loadedOnly: true, historyTargetIDs: [UUID()]))
            XCTFail("exact provenance cancellation cannot become a missing target")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        let global = await scanner.capturedQueries()
        XCTAssertTrue(global.isEmpty)
    }

    func testOrdinaryInventoryDoesNotTrustSidebarRowsCachedBeforeIndexOwnerInvalidation() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let target = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: target, parentID: nil)
            do {
                let window = fixture.window
                var workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                var tab = try XCTUnwrap(workspace.composeTabs.first)
                tab.activeAgentSessionID = nil
                workspace.composeTabs = [tab]
                let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                window.workspaceManager.workspaces[index] = workspace
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let vm = window.agentModeViewModel
                let oldOwner = try XCTUnwrap(vm.sessionIndexStore.sessionIndexOwner)
                let primed = vm.sidebarSessions(for: workspace.composeTabs)
                XCTAssertTrue(primed.contains { $0.sessionID == target }, "fixture must prime the indexed sidebar row")
                vm.sessionIndexStore.test_installOwnerState(
                    owner: oldOwner,
                    latestOwner: .init(workspaceID: workspace.id, activationEpoch: oldOwner.activationEpoch + 1)
                )
                XCTAssertTrue(vm.test_ownerValidatedSessionIndex.isEmpty)
                let cached = try XCTUnwrap(vm.sidebarSessionRowsCache)
                XCTAssertTrue(cached.rows.contains { $0.sessionID == target }, "fixture retains the previously cached presentation row")
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [window] }, links: { ([], []) })
                let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertNil(snapshot.records[target], "cached sidebar identity cannot override absent physical binding and stale index ownership")
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testStaleIndexOwnerCannotSupplyExactOrArchivedFallbackOrPlacementMetadata() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let explicit = UUID(), indexedOnly = UUID(), parent = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: explicit, parentID: parent, stashedID: indexedOnly)
            do {
                let window = fixture.window
                var workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let entries = window.agentModeViewModel.sessionIndex
                XCTAssertNotNil(entries[indexedOnly], "fixture must contain the stale reverse-index candidate")
                // Remove the archived tab's explicit binding: only the stale reverse index can name it.
                var archived = try XCTUnwrap(workspace.stashedTabs.first, "fixture must really contain an archived carrier")
                archived.tab.activeAgentSessionID = nil
                workspace.stashedTabs = [archived]
                let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                window.workspaceManager.workspaces[index] = workspace
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let current = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let vm = window.agentModeViewModel
                let stale = AgentModeViewModel.SessionIndexOwner(workspaceID: current.id, activationEpoch: 1)
                let latest = AgentModeViewModel.SessionIndexOwner(workspaceID: current.id, activationEpoch: 2)
                vm.test_installSessionIndexSnapshot(entries, owner: stale, latestOwner: latest, activeWorkspace: current)
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [window] }, links: { ([], []) })
                let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [explicit, indexedOnly]))
                XCTAssertNotNil(exact.records[explicit], "genuine explicit tab bindings survive a stale metadata index")
                XCTAssertNil(exact.records[indexedOnly], "stale index cannot invent an exact tab binding")
                XCTAssertNil(exact.records[explicit]?.parentSessionID)
                XCTAssertNil(exact.records[explicit]?.organizationalParentID)
                XCTAssertFalse(exact.isInTree(explicit, rootSessionID: parent))
                let census = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertNil(census.records[indexedOnly], "stale reverse index cannot name archived rows")
                XCTAssertNil(census.records[explicit]?.parentSessionID)
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testOrdinaryTreeIsBoundedPartialButAbsenceAndEdgePredicatesRequireGlobalHistory() throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let tree = try grant(runtime: runtime, caller: caller, kind: .tree(rootSessionID: caller))
        var filter = DomainAgentSessionInventoryFilter()
        filter.workspaceID = UUID()
        filter.loaded = true
        let treeRead = AgentSessionInventoryRead.scoped(chain: [tree], filter: filter)
        XCTAssertNil(treeRead.workspaceID)
        XCTAssertTrue(treeRead.loadedOnly)
        var orphan = filter
        orphan.orphaned = true
        var links = filter
        links.hasLinks = false
        var role = filter
        role.role = .overseer
        for requiringCensus in [orphan, links, role] {
            let read = AgentSessionInventoryRead.scoped(chain: [tree], filter: requiringCensus)
            XCTAssertNil(read.workspaceID)
            XCTAssertFalse(read.loadedOnly)
        }
    }
}

// MARK: - In-flight structure operation idempotency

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
