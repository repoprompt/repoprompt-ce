import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class MCPConnectionRemovalCompletionTests: XCTestCase {
        func testProgressHandleInheritanceAndExplicitOverrideUseCanonicalHost() async throws {
            let host = AppDomainRuntimeComposition.shared.runtime.domainHost
            let firstID = UUID()
            let otherID = UUID()
            let firstCandidate = await host.beginRequestProgress(
                connectionID: firstID, connectionGeneration: 1, invocationID: UUID(), token: .unique()
            )
            let first = try XCTUnwrap(firstCandidate)
            let secondCandidate = await host.beginRequestProgress(
                connectionID: firstID, connectionGeneration: 1, invocationID: UUID(), token: .unique()
            )
            let second = try XCTUnwrap(secondCandidate)
            await ServerNetworkManager.withConnectionID(firstID, progressHandle: first) {
                XCTAssertEqual(ServerNetworkManager.currentProgressState, first)
                await ServerNetworkManager.withConnectionID(firstID) {
                    XCTAssertEqual(ServerNetworkManager.currentProgressState, first)
                    await ServerNetworkManager.withConnectionID(firstID, progressHandle: second) {
                        XCTAssertEqual(ServerNetworkManager.currentProgressState, second)
                    }
                    XCTAssertEqual(ServerNetworkManager.currentProgressState, first)
                }
                await ServerNetworkManager.withConnectionID(otherID) {
                    XCTAssertNil(ServerNetworkManager.currentProgressState)
                }
                XCTAssertEqual(ServerNetworkManager.currentProgressState, first)
            }
            XCTAssertNil(ServerNetworkManager.currentProgressState)
            await host.finishRequestProgress(first)
            await host.finishRequestProgress(second)
        }

        func testSettledAndTerminalGenerationHandlesCannotDeliverProgress() async throws {
            let host = AppDomainRuntimeComposition.shared.runtime.domainHost
            let id = UUID()
            let beforeCancel = expectation(description: "live generation one progress delivered")
            let afterCancel = expectation(description: "live generation two progress delivered")
            let connection = RemovalTestConnection(onProgress: { message in
                if message == "before-cancel" {
                    beforeCancel.fulfill()
                }
                if message == "live" {
                    afterCancel.fulfill()
                }
            })
            let settledCandidate = await host.beginRequestProgress(
                connectionID: id, connectionGeneration: 1, invocationID: UUID(), token: .unique()
            )
            let settled = try XCTUnwrap(settledCandidate)
            let staleCandidate = await host.beginRequestProgress(
                connectionID: id, connectionGeneration: 1, invocationID: UUID(), token: .unique()
            )
            let stale = try XCTUnwrap(staleCandidate)
            let settledStateCandidate = await host.debugRequestProgressStateForTesting(settled)
            let settledState = try XCTUnwrap(settledStateCandidate)
            let staleStateCandidate = await host.debugRequestProgressStateForTesting(stale)
            let staleState = try XCTUnwrap(staleStateCandidate)
            let forged = MCPDomainRequestProgressHandle(
                stateID: settled.stateID, connectionID: UUID(), invocationID: settled.invocationID
            )
            let forgedState = await host.debugRequestProgressStateForTesting(forged)
            XCTAssertNil(forgedState)
            await host.finishRequestProgress(settled)
            await host.sendRequestProgress(settled, through: connection, message: "settled")
            await settledState.waitUntilQuiescent()
            await host.sendRequestProgress(stale, through: connection, message: "before-cancel")
            await fulfillment(of: [beforeCancel], timeout: 5)
            let beforeMessages = await connection.progressMessages()
            XCTAssertEqual(beforeMessages, ["before-cancel"])
            await host.cancelInvocations(connectionID: id, connectionGeneration: 1)
            await host.sendRequestProgress(stale, through: connection, message: "stale")
            await staleState.waitUntilQuiescent()
            let liveCandidate = await host.beginRequestProgress(
                connectionID: id, connectionGeneration: 2, invocationID: UUID(), token: .unique()
            )
            let live = try XCTUnwrap(liveCandidate)
            await host.sendRequestProgress(live, through: connection, message: "live")
            await fulfillment(of: [afterCancel], timeout: 5)
            let messages = await connection.progressMessages()
            XCTAssertEqual(messages, ["before-cancel", "live"])
            await host.finishRequestProgress(live)
        }

        func testManagerRoutesCanonicalProgressAndControlFallback() async throws {
            let host = AppDomainRuntimeComposition.shared.runtime.domainHost
            let manager = ServerNetworkManager(domainHost: host)
            let id = UUID()
            let otherID = UUID()
            let delivered = expectation(description: "standard progress delivered")
            let connection = RemovalTestConnection(onProgress: { _ in delivered.fulfill() })
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: id, connection: connection, pendingClientID: "RepoPrompt CLI test"
            )
            let candidate = await host.beginRequestProgress(
                connectionID: id, connectionGeneration: 1, invocationID: UUID(), token: .unique()
            )
            let handle = try XCTUnwrap(candidate)
            await ServerNetworkManager.withConnectionID(id, progressHandle: handle) {
                await ServerNetworkManager.withConnectionID(id) {
                    await manager.sendProgress(for: id, tool: "tool", kind: .stage, stage: "nested", message: "ok")
                }
            }
            await fulfillment(of: [delivered], timeout: 5)
            let standardMessages = await connection.progressMessages()
            XCTAssertEqual(standardMessages, ["tool [nested]: ok"])
            let controlBefore = await connection.controlMessages()
            XCTAssertTrue(controlBefore.isEmpty)

            await ServerNetworkManager.withConnectionID(otherID) {
                await manager.sendProgress(for: id, tool: "tool", kind: .stage, stage: "fallback", message: "ok")
            }
            let controlAfter = await connection.controlMessages()
            XCTAssertEqual(controlAfter, ["tool [fallback]: ok"])
            await host.finishRequestProgress(handle)
            await manager.debugRemoveConnection(id)
        }

        func testTerminationRevokesApprovalAndOracleHistoryBeforeTransportCloseCompletes() async throws {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let id = UUID()
            let gate = RemovalGate()
            let entered = expectation(description: "termination paused before transport close completes")
            let connection = RemovalTestConnection(onTerminate: {
                entered.fulfill()
                await gate.wait()
            })
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: id, connection: connection, pendingClientID: "termination-liveness-test"
            )
            let initiallyLive = await manager.isConnectionLiveForApproval(id)
            XCTAssertTrue(initiallyLive)

            let workspace = WorkspaceModel(name: "Revoked Oracle", repoPaths: [])
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let history = OracleConversationHistory(workspace: workspace, data: ChatDataService(workspaceStorageDirectory: directory), tabID: UUID(), sessionID: nil, runID: nil)
            let chat = ChatSession(workspaceID: workspace.id, composeTabID: history.tabID)
            let ticket = try OracleHistoryAdmission.shared.capture(workspaceID: workspace.id)
            let publishGate = RemovalGate()
            let staged = expectation(description: "Oracle history staged before its final caller check")
            var validations = 0
            let write = Task {
                try await history.save(chat, ticket: ticket) {
                    validations += 1
                    if validations == 2 {
                        staged.fulfill()
                        await publishGate.wait()
                    }
                    guard await manager.isConnectionLiveForApproval(id) else { throw MCPFileToolAuthorityFailure.superseded }
                }
            }
            await fulfillment(of: [staged], timeout: 5)
            let termination = Task {
                await manager.terminateConnection(id, reason: .approvalDenied, message: "Denied by user")
            }
            await fulfillment(of: [entered], timeout: 5)
            let liveDuringTermination = await manager.isConnectionLiveForApproval(id)
            XCTAssertFalse(liveDuringTermination, "termination must revoke admission before transport closure becomes observable")

            publishGate.release()
            do {
                _ = try await write.value
                XCTFail("Revoked foreground Oracle installed history")
            } catch MCPFileToolAuthorityFailure.superseded {}
            let stored = try await history.data.chatSessionFiles(for: workspace)
            XCTAssertTrue(stored.isEmpty)
            gate.release()
            await termination.value
            let after = await manager.debugDirectAdmissionStateForTesting(connectionID: id)
            XCTAssertNil(after.pendingClientID)
            XCTAssertNil(after.indexedClientID)
            XCTAssertTrue(after.activeClientIDs.isEmpty)
            XCTAssertFalse(after.hasStats)
            XCTAssertNil(after.connectionLifecycleGeneration)
            let hasRemoval = await manager.debugHasConnectionRemovalOperation(for: id)
            XCTAssertFalse(hasRemoval)
        }

        func testDebugCleanupJoinsInFlightRemovalBeforeReadingAdmissionState() async {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let id = UUID()
            let clientID = "cleanup-owner-test"
            await manager.debugInstallAdmissionEvictionCandidateForTesting(
                connectionID: id,
                connection: RemovalTestConnection(),
                clientID: clientID,
                totalToolCalls: 1,
                createdAt: Date(timeIntervalSince1970: 1234)
            )
            let gate = RemovalGate()
            let ownerPaused = expectation(description: "removal owner paused before registry cleanup")
            await manager.debugSetBeforeActiveToolCancellationScanForTesting { connectionID, _ in
                guard connectionID == id else { return }
                ownerPaused.fulfill()
                await gate.wait()
            }
            let owner = Task { await manager.removeConnection(id) }
            await fulfillment(of: [ownerPaused], timeout: 5)

            // Reproduce the original harness mistake deterministically: requesting a
            // duplicate removal is not a completion barrier for the existing owner.
            await manager.removeConnection(id)
            let before = await manager.debugDirectAdmissionStateForTesting(connectionID: id)
            XCTAssertEqual(before.indexedClientID, clientID)
            XCTAssertEqual(before.activeClientIDs, [clientID])
            XCTAssertTrue(before.hasStats)
            XCTAssertNotNil(before.connectionLifecycleGeneration)

            let joined = expectation(description: "debug cleanup joined the exact removal owner")
            var duplicateFinished = false
            let duplicate = Task {
                await manager.debugRemoveConnection(id, onJoiningRemoval: { joined.fulfill() })
                duplicateFinished = true
            }
            await fulfillment(of: [joined], timeout: 5)
            let waiting = await manager.debugConnectionRemovalWaiterCount(for: id)
            XCTAssertEqual(waiting, 1)
            XCTAssertFalse(duplicateFinished)

            gate.release()
            await owner.value
            await duplicate.value
            await manager.debugSetBeforeActiveToolCancellationScanForTesting(nil)
            let after = await manager.debugDirectAdmissionStateForTesting(connectionID: id)
            XCTAssertTrue(duplicateFinished)
            XCTAssertNil(after.pendingClientID)
            XCTAssertNil(after.indexedClientID)
            XCTAssertTrue(after.activeClientIDs.isEmpty)
            XCTAssertFalse(after.hasStats)
            XCTAssertNil(after.connectionLifecycleGeneration)
            let remainingWaiters = await manager.debugConnectionRemovalWaiterCount(for: id)
            XCTAssertEqual(remainingWaiters, 0)
            let hasOperation = await manager.debugHasConnectionRemovalOperation(for: id)
            XCTAssertFalse(hasOperation)
            let history = await manager.debugConnectionHistoryPayload(
                limit: 200, clientName: nil, sessionFingerprint: nil, connectionID: id
            )
            let events = history["events"] as? [[String: Any]] ?? []
            XCTAssertEqual(events.count(where: { $0["event"] as? String == "removed" }), 1)
            // Already-finished cleanup remains idempotent and does not install a waiter.
            await manager.debugRemoveConnection(id)
            let finalWaiters = await manager.debugConnectionRemovalWaiterCount(for: id)
            XCTAssertEqual(finalWaiters, 0)
        }

        func testDebugCleanupFinishesWhenStopInvalidatesCommittedRemoval() async {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let id = UUID()
            let clientID = "invalidated-cleanup-owner-test"
            await manager.debugInstallAdmissionEvictionCandidateForTesting(
                connectionID: id,
                connection: RemovalTestConnection(),
                clientID: clientID,
                totalToolCalls: 1,
                createdAt: Date(timeIntervalSince1970: 1234)
            )
            let gate = RemovalGate()
            let committed = expectation(description: "eviction committed before removal body entry")
            await manager.debugSetAfterAdmissionEvictionRemovalCommittedForTesting { connectionID in
                guard connectionID == id else { return }
                committed.fulfill()
                await gate.wait()
            }
            let eviction = Task { await manager.debugEvictLeastValuableForTesting(clientID: clientID) }
            await fulfillment(of: [committed], timeout: 5)
            let joined = expectation(description: "debug cleanup joined the committed operation")
            var cleanupFinished = false
            let cleanup = Task {
                await manager.debugRemoveConnection(id, onJoiningRemoval: { joined.fulfill() })
                cleanupFinished = true
            }
            await fulfillment(of: [joined], timeout: 5)
            let waiting = await manager.debugConnectionRemovalWaiterCount(for: id)
            XCTAssertEqual(waiting, 1)
            XCTAssertFalse(cleanupFinished)

            await manager.stop()
            // Stop invalidates the committed identity, but completion belongs to the
            // exact parked operation. It must finish when that owner rejects its commit.
            XCTAssertFalse(cleanupFinished)
            gate.release()
            _ = await eviction.value
            await cleanup.value
            await manager.debugSetAfterAdmissionEvictionRemovalCommittedForTesting(nil)
            XCTAssertTrue(cleanupFinished)
            let after = await manager.debugDirectAdmissionStateForTesting(connectionID: id)
            XCTAssertNil(after.pendingClientID)
            XCTAssertNil(after.indexedClientID)
            XCTAssertTrue(after.activeClientIDs.isEmpty)
            XCTAssertFalse(after.hasStats)
            XCTAssertNil(after.connectionLifecycleGeneration)
            let remainingWaiters = await manager.debugConnectionRemovalWaiterCount(for: id)
            let hasOperation = await manager.debugHasConnectionRemovalOperation(for: id)
            XCTAssertEqual(remainingWaiters, 0)
            XCTAssertFalse(hasOperation)
            await manager.debugRemoveConnection(id)
        }

        @MainActor
        private final class RemovalGate {
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func wait() async {
                guard !released else { return }
                await withCheckedContinuation { waiters.append($0) }
            }

            func release() {
                released = true
                let pending = waiters
                waiters.removeAll()
                pending.forEach { $0.resume() }
            }
        }
    }

    private actor RemovalTestConnection: MCPServerConnection {
        private let onTerminate: (@MainActor @Sendable () async -> Void)?
        private let onProgress: (@Sendable (String?) -> Void)?
        private var messages: [String] = []
        private var controls: [String] = []

        init(
            onTerminate: (@MainActor @Sendable () async -> Void)? = nil,
            onProgress: (@Sendable (String?) -> Void)? = nil
        ) {
            self.onTerminate = onTerminate
            self.onProgress = onProgress
        }

        func progressMessages() -> [String] {
            messages
        }

        func controlMessages() -> [String] {
            controls
        }

        func sendMCPProgress(token _: ProgressToken, progress _: Double, message: String?) async {
            if let message {
                messages.append(message)
            }
            onProgress?(message)
        }

        nonisolated var isFilesystemBacked: Bool {
            false
        }

        nonisolated var connectionFolderURL: URL? {
            nil
        }

        nonisolated var capabilityToken: String? {
            nil
        }

        func start(approvalHandler _: @escaping (MCP.Client.Info) async -> Bool) async throws {}
        func stop() async {}
        func abortForExecutionWatchdog(context _: MCPExecutionWatchdogTerminalContext) async {}
        func notifyToolListChanged() async {}
        func connectionState() -> ConnectionStateSnapshot {
            .ready
        }

        func isViableForRetention() -> Bool {
            true
        }

        func secondsSinceLastActivity() async -> TimeInterval {
            0
        }

        func transportIngressSnapshot() async -> MCPTransportIngressSnapshot? {
            nil
        }

        func terminate(reason _: TerminationReason, message _: String?) async {
            await onTerminate?()
        }

        func sendProgress(tool: String, kind _: RepoPromptProgressKind, stage: String, message: String) async {
            controls.append("\(tool) [\(stage)]: \(message)")
        }
    }

    @MainActor
    final class MCPConnectionReplacementLivenessTests: XCTestCase {
        func testSameSessionReplacementRevokesPredecessorBeforeStopCompletes() async {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let predecessorID = UUID()
            let replacementID = UUID()
            let sessionToken = UUID().uuidString
            let gate = StopGate()
            defer { gate.release() }
            let entered = expectation(description: "predecessor stop paused")
            let predecessor = ReplacementTestConnection(capabilityToken: sessionToken, onFirstStop: {
                entered.fulfill()
                await gate.wait()
            })
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: predecessorID, connection: predecessor, pendingClientID: "predecessor"
            )
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: replacementID,
                connection: ReplacementTestConnection(capabilityToken: sessionToken),
                pendingClientID: "replacement"
            )
            let replacementBefore = await manager.debugDirectAdmissionStateForTesting(connectionID: replacementID)
            let initiallyLive = await manager.isConnectionLiveForApproval(predecessorID)
            XCTAssertTrue(initiallyLive)

            let replacement = Task {
                await manager.handleConnectionReplaced(existing: predecessorID, by: replacementID, runID: UUID())
            }
            await fulfillment(of: [entered], timeout: 5)
            let predecessorLive = await manager.isConnectionLiveForApproval(predecessorID)
            let replacementLive = await manager.isConnectionLiveForApproval(replacementID)
            let blockedDuringStop = await manager.isSessionBlocked(sessionToken)
            XCTAssertFalse(predecessorLive)
            XCTAssertTrue(replacementLive)
            XCTAssertFalse(blockedDuringStop)

            await manager.removeConnection(predecessorID)
            let duringStop = await manager.debugDirectAdmissionStateForTesting(connectionID: predecessorID)
            let ownsRemoval = await manager.debugHasConnectionRemovalOperation(for: predecessorID)
            let stopCountDuringRemoval = await predecessor.stopCount
            XCTAssertEqual(duringStop.pendingClientID, "predecessor")
            XCTAssertNotNil(duringStop.connectionLifecycleGeneration)
            XCTAssertTrue(ownsRemoval)
            XCTAssertEqual(stopCountDuringRemoval, 1)

            gate.release()
            await replacement.value
            let predecessorAfter = await manager.debugDirectAdmissionStateForTesting(connectionID: predecessorID)
            let replacementAfter = await manager.debugDirectAdmissionStateForTesting(connectionID: replacementID)
            let hasRemoval = await manager.debugHasConnectionRemovalOperation(for: predecessorID)
            let stopCount = await predecessor.stopCount
            let blockedAfterStop = await manager.isSessionBlocked(sessionToken)
            XCTAssertNil(predecessorAfter.pendingClientID)
            XCTAssertNil(predecessorAfter.connectionLifecycleGeneration)
            XCTAssertFalse(hasRemoval)
            XCTAssertEqual(stopCount, 1)
            XCTAssertEqual(replacementAfter, replacementBefore)
            XCTAssertFalse(blockedAfterStop)

            await manager.debugRemoveConnection(replacementID)
            await manager.stop()
        }

        @MainActor
        private final class StopGate {
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func wait() async {
                guard !released else { return }
                await withCheckedContinuation { waiters.append($0) }
            }

            func release() {
                released = true
                let pending = waiters
                waiters.removeAll()
                pending.forEach { $0.resume() }
            }
        }
    }

    private actor ReplacementTestConnection: MCPServerConnection {
        nonisolated let capabilityToken: String?
        private let onFirstStop: (@MainActor @Sendable () async -> Void)?
        private(set) var stopCount = 0

        init(capabilityToken: String, onFirstStop: (@MainActor @Sendable () async -> Void)? = nil) {
            self.capabilityToken = capabilityToken
            self.onFirstStop = onFirstStop
        }

        nonisolated var isFilesystemBacked: Bool {
            false
        }

        nonisolated var connectionFolderURL: URL? {
            nil
        }

        func start(approvalHandler _: @escaping (MCP.Client.Info) async -> Bool) async throws {}

        func stop() async {
            stopCount += 1
            if stopCount == 1 {
                await onFirstStop?()
            }
        }

        func abortForExecutionWatchdog(context _: MCPExecutionWatchdogTerminalContext) async {}
        func notifyToolListChanged() async {}
        func connectionState() -> ConnectionStateSnapshot {
            .ready
        }

        func isViableForRetention() -> Bool {
            true
        }

        func secondsSinceLastActivity() async -> TimeInterval {
            0
        }

        func transportIngressSnapshot() async -> MCPTransportIngressSnapshot? {
            nil
        }

        func terminate(reason _: TerminationReason, message _: String?) async {}
        func sendProgress(tool _: String, kind _: RepoPromptProgressKind, stage _: String, message _: String) async {}
    }
#endif
