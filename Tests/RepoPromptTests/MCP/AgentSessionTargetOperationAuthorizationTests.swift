import Combine
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptTestSupport
import XCTest

/// Execution-time isolation for existing target-bearing `agent_run` / `agent_manage` operations.
///
/// A disclosed full session UUID plus same-window routing must not be enough to reach an unrelated
/// session. Denials reuse the exact "not found" wording so an unauthorized UUID is indistinguishable
/// from a nonexistent one.
@MainActor
final class AgentSessionTargetOperationAuthorizationTests: XCTestCase {
    private let callerSessionID = UUID()

    private final class InvocationDiagnostics: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [MCPInvocationContextFailure] = []

        func record(_ failure: MCPInvocationContextFailure) {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(failure)
        }

        var failures: [MCPInvocationContextFailure] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    func testInvocationBridgeMissingContextFailsClosedWithInjectedDiagnostic() async throws {
        let diagnostics = InvocationDiagnostics()
        try await MCPInvocationContextBridge.withDiagnosticSink({ diagnostics.record($0) }) {
            try MCPInvocationContextBridge.currentTaskLocal.withValue(nil) {
                XCTAssertThrowsError(try MCPInvocationContextBridge.require(toolName: "ask_oracle")) { error in
                    XCTAssertEqual(error as? MCPInvocationContextFailure, .missingExpectedContext)
                }
            }
        }
        #if DEBUG
            XCTAssertEqual(diagnostics.failures, [.missingExpectedContext])
        #endif
    }

    func testInvocationBridgeRejectsForeignConnectionAuthority() throws {
        let connection = NSObject()
        let invocationID = UUID()
        let context = ToolInvocationContext(
            origin: .network,
            invocationID: invocationID,
            requestID: nil,
            toolName: "ask_oracle",
            metadata: MCPRequestMetadata(
                connectionID: UUID(), clientName: "test", windowID: nil,
                invocationID: invocationID
            ),
            dispatchAuthorization: MCPToolDispatchAuthorization(
                connectionID: UUID(), connectionIdentity: ObjectIdentifier(connection),
                lifecycleGeneration: 1, windowIdentity: nil
            )
        )
        try MCPInvocationContextBridge.currentTaskLocal.withValue(context) {
            XCTAssertThrowsError(try MCPInvocationContextBridge.require(toolName: "ask_oracle")) { error in
                XCTAssertEqual(error as? MCPInvocationContextFailure, .connectionMismatch)
            }
        }
    }

    func testInvocationBridgeRejectsWrongToolAndMissingNetworkWindowAuthorization() throws {
        let invocationID = UUID()
        let context = ToolInvocationContext(
            origin: .network,
            invocationID: invocationID,
            requestID: nil,
            toolName: "ask_oracle",
            metadata: MCPRequestMetadata(
                connectionID: UUID(), clientName: "test", windowID: 42,
                invocationID: invocationID
            ),
            dispatchAuthorization: nil
        )
        try MCPInvocationContextBridge.currentTaskLocal.withValue(context) {
            XCTAssertThrowsError(try MCPInvocationContextBridge.require(toolName: "ask_user")) { error in
                XCTAssertEqual(error as? MCPInvocationContextFailure, .toolMismatch)
            }
            XCTAssertThrowsError(try MCPInvocationContextBridge.require(toolName: "ask_oracle", expectedWindowID: 42)) { error in
                XCTAssertEqual(error as? MCPInvocationContextFailure, .missingAuthorization)
            }
        }
    }

    // MARK: - agent_run

    func testAgentOriginCallerCannotPollAnUnrelatedSessionByFullUUID() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let service = makeRunService(window: window, callerSessionID: callerSessionID)
        let sibling = UUID()

        await assertUniformDenial(reference: sibling.uuidString) {
            try await service.execute(args: [
                "op": .string("poll"),
                "session_id": .string(sibling.uuidString)
            ])
        }
    }

    func testAgentOriginCallerCannotSteerCancelOrRespondToAnUnrelatedSession() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let service = makeRunService(window: window, callerSessionID: callerSessionID)
        let sibling = UUID()

        for args in [
            ["op": Value.string("steer"), "session_id": .string(sibling.uuidString), "message": .string("hi")],
            ["op": Value.string("cancel"), "session_id": .string(sibling.uuidString)],
            [
                "op": Value.string("respond"),
                "session_id": .string(sibling.uuidString),
                "interaction_id": .string(UUID().uuidString),
                "answer": .string("yes")
            ]
        ] {
            await assertUniformDenial(reference: sibling.uuidString) {
                try await service.execute(args: args)
            }
        }
    }

    func testGlobalOverseerAutoApproveLetsAnAgentRunEveryTargetOperationOnAnySession() throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let unrelated = DomainAgentSessionTargetProvenance.known(targetSessionID: UUID(), parentSessionID: nil)
        let caller = DomainAgentSessionCallerIdentity.agentSession(callerSessionID)
        let operations: [DomainAgentSessionTargetOperation] = [.runSteer, .runCancel, .runRespond, .manageStop, .manageCleanup]

        OverseerGlobalAutoApprove.isEnabled = { false }
        for operation in operations {
            XCTAssertThrowsError(
                try AgentSessionTargetOperationGuard.require(operation: operation, caller: caller, provenance: unrelated, reference: "x"),
                "\(operation.rawValue): off keeps the direct-child and human-only rules"
            )
        }

        OverseerGlobalAutoApprove.isEnabled = { true }
        for operation in operations {
            XCTAssertNoThrow(
                try AgentSessionTargetOperationGuard.require(operation: operation, caller: caller, provenance: unrelated, reference: "x"),
                "\(operation.rawValue): global on removes the barrier, including session deletion"
            )
        }
        XCTAssertThrowsError(
            try AgentSessionTargetOperationGuard.require(
                operation: .runSteer, caller: .unresolvedAgentRun, provenance: unrelated, reference: "x"
            ),
            "unresolved routing is not a caller and still fails closed"
        )
    }

    func testAgentOriginCallerCannotTargetItsOwnSession() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let service = makeRunService(window: window, callerSessionID: callerSessionID)

        await assertUniformDenial(reference: callerSessionID.uuidString) {
            try await service.execute(args: [
                "op": .string("respond"),
                "session_id": .string(callerSessionID.uuidString),
                "interaction_id": .string(UUID().uuidString),
                "answer": .string("yes")
            ])
        }
    }

    func testMultiTargetPollIsAllOrNothing() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let service = makeRunService(window: window, callerSessionID: callerSessionID)
        let siblings = [UUID(), UUID()]

        await assertUniformDenial(reference: siblings[0].uuidString) {
            try await service.execute(args: [
                "op": .string("poll"),
                "session_ids": .array(siblings.map { .string($0.uuidString) })
            ])
        }
    }

    func testUnresolvedAgentRunRoutingFailsClosed() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        // Agent Mode purpose with no exact run-scoped session resolution must never be treated as an
        // administrative principal.
        let service = makeRunService(window: window, callerSessionID: nil, runPurpose: .agentModeRun)
        let sibling = UUID()

        await assertUniformDenial(reference: sibling.uuidString) {
            try await service.execute(args: [
                "op": .string("poll"),
                "session_id": .string(sibling.uuidString)
            ])
        }
    }

    func testReconnectingAgentWithStaleCaptureTimePurposeIsNotTreatedAsAdministrative() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        // Reconnect/handover shape: capture-time metadata still reads `.unknown` while the live
        // connection purpose already says Agent Mode, and exact run-scoped routing has not settled.
        let connectionID = UUID()
        await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: connectionID)
        let staleMetadata = MCPServerViewModel.RequestMetadata(
            connectionID: connectionID,
            clientName: "agent-session-authorization-tests",
            windowID: window.windowID,
            runPurpose: nil
        )

        let isAgentOrigin = await AgentSessionTargetOperationGuard.isAgentOriginConnection(
            metadata: staleMetadata
        )
        XCTAssertTrue(isAgentOrigin, "the live connection purpose is an authoritative Agent Mode signal")
        let caller = await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: staleMetadata,
            targetWindow: window,
            resolveSpawnParentSessionID: { _, _ in nil }
        )
        XCTAssertEqual(caller, .unresolvedAgentRun)

        let service = makeRunService(
            window: window,
            callerSessionID: nil,
            runPurpose: nil,
            connectionID: connectionID
        )
        let sibling = UUID()
        await assertUniformDenial(reference: sibling.uuidString) {
            try await service.execute(args: [
                "op": .string("poll"),
                "session_id": .string(sibling.uuidString)
            ])
        }
        await ServerNetworkManager.shared.setRunPurpose(.unknown, for: connectionID)
    }

    func testCachedRunPolicyPurposeAloneAlsoBlocksAdministrativeClassification() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        // Only the captured signal says Agent Mode; live and cached purposes are unknown. Any single
        // authoritative Agent Mode signal must still fail closed.
        let metadata = MCPServerViewModel.RequestMetadata(
            connectionID: UUID(),
            clientName: "agent-session-authorization-tests",
            windowID: window.windowID,
            runPurpose: .agentModeRun
        )
        let isAgentOrigin = await AgentSessionTargetOperationGuard.isAgentOriginConnection(metadata: metadata)
        XCTAssertTrue(isAgentOrigin)
    }

    /// Regression: run-installed tab context is Agent-origin evidence even with no purpose at all.
    ///
    /// A reconnect or handover can lose the captured, live, *and* cached purposes simultaneously —
    /// capture-time metadata predates the new purpose, the live purpose has not been reapplied, and
    /// no run policy is cached to rehydrate from — while the connection is still the run's own. A
    /// purpose-only classification read exactly that state as an unrestricted administrative
    /// principal and let it operate on any session in the window.
    func testRunInstalledTabContextWithoutAnyPurposeSignalStillFailsClosed() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let connectionID = UUID()
        let runID = UUID()
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let tabID = try XCTUnwrap(workspace.composeTabs.first?.id)

        // Server-installed run routing for this connection; no purpose recorded anywhere. A bound
        // context carrying a run ID resolves as `.runInstall`.
        window.mcpServer.runRouteBindings.tabContextByConnectionID[connectionID] = MCPServerViewModel.TabContextSnapshot(
            tabID: tabID,
            windowID: window.windowID,
            workspaceID: workspace.id,
            promptText: "",
            selection: StoredSelection(),
            selectedMetaPromptIDs: [],
            tabName: "Run tab",
            runID: runID,
            explicitlyBound: false
        )
        defer { window.mcpServer.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID) }

        let metadata = MCPServerViewModel.RequestMetadata(
            connectionID: connectionID,
            clientName: "agent-session-authorization-tests",
            windowID: window.windowID,
            runPurpose: nil
        )
        let livePurpose = await ServerNetworkManager.shared.runPurpose(for: connectionID)
        XCTAssertEqual(livePurpose, .unknown)
        let purposeOnly = await AgentSessionTargetOperationGuard.isAgentOriginConnection(
            metadata: metadata
        )
        XCTAssertFalse(purposeOnly, "the purpose triple alone cannot see this connection")

        let isAgentOrigin = await AgentSessionTargetOperationGuard.isAgentOriginConnection(
            metadata: metadata,
            targetWindow: window
        )
        XCTAssertTrue(isAgentOrigin, "run-installed tab context is server-owned Agent-origin routing")
        let caller = await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata,
            targetWindow: window,
            resolveSpawnParentSessionID: { _, _ in nil }
        )
        XCTAssertEqual(
            caller,
            .unresolvedAgentRun,
            "Unresolved run-scoped routing must never be handed unrestricted administrative authority"
        )
        XCTAssertEqual(
            DomainAgentSessionOperationAuthorizer.discoveryScope(for: caller),
            .none,
            "...and must not be able to enumerate sessions either"
        )
    }

    /// A connection→run mapping alone is deliberately *not* Agent-origin evidence.
    ///
    /// An external supervisor that started a run carries one too, so treating it as proof would
    /// downgrade every such client from administrative to denied.
    func testRunMappingAloneDoesNotMakeASupervisorConnectionAgentOrigin() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let connectionID = UUID()
        let runID = UUID()
        window.mcpServer.runRouteBindings.connectionIDToRunID[connectionID] = runID
        window.mcpServer.runRouteBindings.connectionIDByRunID[runID] = connectionID
        defer {
            window.mcpServer.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
            window.mcpServer.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
        }

        let metadata = MCPServerViewModel.RequestMetadata(
            connectionID: connectionID,
            clientName: "agent-session-authorization-tests",
            windowID: window.windowID,
            runPurpose: nil
        )
        let caller = await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata,
            targetWindow: window,
            resolveSpawnParentSessionID: { _, _ in nil }
        )
        XCTAssertEqual(
            caller,
            .administrativePrincipal,
            "Supervising a run is not the same as being one"
        )
    }

    func testConnectionWithNoAuthoritativePurposeSignalRemainsAdministrative() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let metadata = MCPServerViewModel.RequestMetadata(
            connectionID: UUID(),
            clientName: "agent-session-authorization-tests",
            windowID: window.windowID,
            runPurpose: nil
        )
        let isAgentOrigin = await AgentSessionTargetOperationGuard.isAgentOriginConnection(metadata: metadata)
        XCTAssertFalse(isAgentOrigin)
        let caller = await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata,
            targetWindow: window,
            resolveSpawnParentSessionID: { _, _ in nil }
        )
        XCTAssertEqual(caller, .administrativePrincipal)
    }

    func testAdministrativePrincipalRetainsExistingRoutedBehavior() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let service = makeRunService(window: window, callerSessionID: nil, runPurpose: nil)
        let unknown = UUID()

        // Administrative callers are not gated by spawn provenance, so this reaches the existing
        // expired-handle path rather than an authorization denial.
        let reply = try await service.execute(args: [
            "op": .string("poll"),
            "session_id": .string(unknown.uuidString)
        ])
        XCTAssertEqual(reply.objectValue?["status"]?.stringValue, "expired")
    }

    // MARK: - agent_manage

    func testAgentOriginCallerCannotGetLogOrStopAnUnrelatedSession() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sibling = UUID()
        try await persistSession(id: sibling, workspace: workspace, parentSessionID: nil)
        let service = makeManageService(window: window, callerSessionID: callerSessionID)

        for op in ["get_log", "stop_session", "extract_handoff"] {
            await assertUniformDenial(reference: sibling.uuidString) {
                try await service.execute(args: [
                    "op": .string(op),
                    "session_id": .string(sibling.uuidString)
                ])
            }
        }
    }

    /// Regression: `get_log` and `extract_handoff` must authorize **before** touching the target.
    ///
    /// Both used to resolve the transcript first, which hydrates a live session (or loads its full
    /// persisted transcript) and surfaces target-specific errors — real target-side work performed
    /// for a caller that was then denied. Hydration is the observable proxy: a denied caller must
    /// leave the unrelated session exactly as unloaded as it found it.
    func testGetLogAndExtractHandoffAuthorizeBeforeHydratingTheTarget() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let agentModeVM = window.agentModeViewModel

        // A live, not-yet-hydrated sibling session this caller did not spawn.
        let tabID = try XCTUnwrap(workspace.composeTabs.first?.id)
        let siblingSession = agentModeVM.session(for: tabID)
        let sibling = try XCTUnwrap(
            agentModeVM.test_ensureSessionBoundToTab(siblingSession),
            "expected a durable persistent binding for the sibling tab"
        )
        siblingSession.hasLoadedPersistedState = false

        let service = makeManageService(window: window, callerSessionID: callerSessionID)
        for op in ["get_log", "extract_handoff"] {
            await assertUniformDenial(reference: sibling.uuidString) {
                try await service.execute(args: [
                    "op": .string(op),
                    "session_id": .string(sibling.uuidString)
                ])
            }
            XCTAssertFalse(
                siblingSession.hasLoadedPersistedState,
                "\(op) must deny before hydrating a session the caller has no authority over"
            )
        }
    }

    func testColdTranscriptReadsIgnoreRetiredCopiesAndNeverExportMissingPayloads() async throws {
        for recoveryFirst in [true, false] {
            let window = try await makeWindow(waitForInitialization: true)
            defer { WindowStatesManager.shared.unregisterWindowState(window) }
            let manager = window.workspaceManager
            let vm = window.agentModeViewModel
            vm.test_setSuppressesAgentSessionPersistence(false)
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            let id = UUID()
            let tab = ComposeTabState(name: "Canonical", activeAgentSessionID: id)
            let missing = ComposeTabState(name: "Missing", activeAgentSessionID: UUID())
            let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspace.id })
            manager.workspaces[index].composeTabs.append(contentsOf: [tab, missing])
            var retiredTab = tab
            retiredTab.name = "Old copy"
            let retired = WorkspaceModel(
                name: "Recovery", repoPaths: [], ephemeralFlag: true, consolidatedIntoWorkspaceID: workspace.id,
                composeTabs: [retiredTab] + (0 ..< 1000).map { ComposeTabState(name: "Other \($0)") }
            )
            manager.workspaces.insert(retired, at: recoveryFirst ? 0 : manager.workspaces.count)
            let saved = AgentSession(
                id: id, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name,
                items: [AgentChatItemPersist(from: .user("Canonical transcript", sequenceIndex: 0))]
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            manager.test_sessionCarrierRowsVisited = 0
            let live = vm.session(for: tab.id)
            XCTAssertEqual(live.persistentSessionBindingIdentity?.workspaceID, workspace.id)
            XCTAssertEqual(manager.composeTabName(with: tab.id), tab.name)
            XCTAssertEqual(manager.resolveComposeTabRoutingSnapshot(for: tab.id)?.workspaceID, workspace.id)
            XCTAssertLessThan(manager.test_sessionCarrierRowsVisited, 20)
            let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
            let absent = vm.session(for: missing.id)
            for (op, field) in [("extract_handoff", "handoff_xml"), ("get_log", "transcript_xml")] {
                let reply = try await admin.execute(args: ["op": .string(op), "session_id": .string(id.uuidString)])
                XCTAssertTrue(reply.objectValue?[field]?.stringValue?.contains("Canonical transcript") == true)
                XCTAssertTrue(live.qualifiedRestorationReadiness.isAuthoritative)
                do {
                    _ = try await admin.execute(args: ["op": .string(op), "session_id": .string(XCTUnwrap(missing.activeAgentSessionID).uuidString)])
                    XCTFail("An unavailable session must not export a successful empty transcript")
                } catch let MCPError.invalidParams(message) {
                    XCTAssertEqual(message, absent.restorationAdmissionFailureMessage)
                    XCTAssertEqual(absent.qualifiedRestorationReadiness.terminalFailure, .missingPayload)
                }
            }
            XCTAssertEqual(manager.workspace(withID: retired.id), retired)
            var conflicting = retired
            conflicting.consolidatedIntoWorkspaceID = nil
            manager.workspaces = try [XCTUnwrap(manager.activeWorkspace), conflicting]
            XCTAssertNil(manager.uniqueSessionCarrier(tabID: tab.id))
            XCTAssertNil(manager.resolveComposeTabRoutingSnapshot(for: tab.id))
        }
    }

    func testGetLogTailStartsAtLatestTurnWithoutChangingDefaultOrder() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let saved = AgentSession(
            id: UUID(), workspaceID: workspace.id, name: "History",
            transcript: AgentTranscriptIO.buildTranscript(
                from: [
                    .user("Initial task", sequenceIndex: 0), .assistant("First result", sequenceIndex: 1),
                    .user("More context", sequenceIndex: 2), .assistant("Latest result", sequenceIndex: 3)
                ],
                terminalState: .completed
            ),
            agentKind: "claudeCode", agentModel: "opus"
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        var request: [String: Value] = ["op": .string("get_log"), "session_id": .string(saved.id.uuidString), "limit": .int(1)]
        let first = try await admin.execute(args: request)
        XCTAssertEqual(first.objectValue?["turn_offset"], .int(0))
        XCTAssertTrue(first.objectValue?["transcript_xml"]?.stringValue?.contains("First result") == true)
        request["tail"] = .bool(true)
        request["expected_workspace_id"] = .string(workspace.id.uuidString)
        let newest = try await admin.execute(args: request)
        XCTAssertEqual(newest.objectValue?["workspace_id"], .string(workspace.id.uuidString))
        XCTAssertEqual(newest.objectValue?["turn_offset"], .int(1))
        XCTAssertEqual(newest.objectValue?["total_turns"], .int(2))
        XCTAssertEqual(newest.objectValue?["agent"], .object(["id": .string("claudeCode"), "model": .string("opus")]))
        let xml = try XCTUnwrap(newest.objectValue?["transcript_xml"]?.stringValue)
        XCTAssertTrue(xml.contains("Latest result"))
        XCTAssertFalse(xml.contains("First result"))
        request["offset"] = .int(1)
        do {
            _ = try await admin.execute(args: request)
            XCTFail("An ambiguous page request must fail.")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("tail or offset") == true)
        }
    }

    func testSavedTranscriptExportsNormalizeInterruptedTurnsWithoutRepairingStorage() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let id = UUID()
        let saved = AgentSession(
            id: id, workspaceID: workspace.id, name: "Interrupted",
            transcript: AgentTranscriptIO.buildTranscript(
                from: [.user("Saved-only transcript", sequenceIndex: 0), .assistant("Incomplete", sequenceIndex: 1)],
                terminalState: .running
            ),
            lastRunState: AgentSessionRunState.running.rawValue
        )
        let service = AgentSessionDataService.shared
        // Finish the workspace's first index build before inserting the interrupted
        // session. Otherwise sidebar startup can publish its own write during export.
        _ = try await service.ensureAgentSessionsFolder(for: workspace)
        let existingFolder = try await service.existingAgentSessionsFolder(for: workspace)
        let folder = try XCTUnwrap(existingFolder)
        _ = try await service.indexedAgentSessionMetadataRecords(for: workspace)
        await service.test_waitForMetadataIndexReconciliation(forAgentSessionsFolder: folder)
        let setupWrites = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        let file = try await service.saveAgentSession(saved, for: workspace)
        let bytes = try Data(contentsOf: file)
        let raw = try JSONDecoder().decode(AgentSession.self, from: bytes)
        XCTAssertEqual(raw.transcript?.turns.last?.terminalState, .running)
        let index = await service.metadataIndexFileURL(forAgentSessionsFolder: folder)
        let indexBytes = try Data(contentsOf: index)
        let writes = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        XCTAssertGreaterThan(writes, setupWrites)
        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let info = try await admin.resolveTranscript(
            reference: id.uuidString, workspace: workspace, targetWindow: window, agentModeVM: window.agentModeViewModel
        )
        XCTAssertFalse(info.isLive)
        XCTAssertEqual(info.transcript.turns.last?.terminalState, .cancelled)
        let recent = try await admin.execute(args: [
            "op": .string("list_sessions"), "library": .string("recent"), "query": .string(id.uuidString)
        ])
        XCTAssertEqual(try sessionIDs(in: recent), [id.uuidString])
        XCTAssertEqual(recent.objectValue?["sessions"]?.arrayValue?.first?.objectValue?["state"], .string("idle"))
        XCTAssertEqual(recent.objectValue?["active_count"], .int(0))
        for (op, field) in [("extract_handoff", "handoff_xml"), ("get_log", "transcript_xml")] {
            let reply = try await admin.execute(args: ["op": .string(op), "session_id": .string(id.uuidString)])
            XCTAssertTrue(reply.objectValue?[field]?.stringValue?.contains("Saved-only transcript") == true)
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: index), indexBytes)
        let pending = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        XCTAssertNil(pending)
        let writesAfter = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        XCTAssertEqual(writesAfter, writes)
        guard case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id) else {
            return XCTFail("A saved transcript read must not materialize a writer")
        }
    }

    func testTranscriptReadRejectsDuplicatePhysicalClaimAppearingDuringHydration() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let manager = window.workspaceManager
        let workspace = try XCTUnwrap(manager.activeWorkspace)
        let vm = window.agentModeViewModel
        vm.test_setSuppressesAgentSessionPersistence(false)
        let id = UUID()
        let tab = ComposeTabState(name: "Original", activeAgentSessionID: id)
        let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspace.id })
        manager.workspaces[index].composeTabs.append(tab)
        let saved = AgentSession(
            id: id, workspaceID: workspace.id, composeTabID: tab.id,
            items: [AgentChatItemPersist(from: .user("Original transcript", sequenceIndex: 0))]
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
        let gate = TestReleaseFence(name: "transcript prepared before duplicate claim")
        await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { preparedID in
            if preparedID == id { await gate.enterAndWait() }
        }
        addTeardownBlock { await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil) }
        defer { gate.release() }
        let original = vm.session(for: tab.id)
        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let export = Task { @MainActor in
            try await admin.execute(args: ["op": .string("get_log"), "session_id": .string(id.uuidString)])
        }
        guard await gate.waitUntilEntered() else {
            export.cancel()
            gate.release()
            _ = await export.result
            return
        }
        // The logical UUID census still resolves to the original object.
        manager.workspaces.append(WorkspaceModel(name: "Conflict", repoPaths: [], ephemeralFlag: true, composeTabs: [tab]))
        XCTAssertTrue(try vm.authoritativeLiveSession(for: id) === original)
        gate.release()
        do {
            _ = try await export.value
            XCTFail("A second physical claim must invalidate an in-flight export")
        } catch let MCPError.invalidParams(message) {
            let detail = try XCTUnwrap(message)
            XCTAssertTrue(detail.contains("ambiguous_agent_session"), detail)
        }
    }

    func testCleanupSessionsAuthorizesEveryTargetBeforeAnyMutation() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let child = UUID()
        let sibling = UUID()
        let deleted = DeletionRecorder()
        let service = makeManageService(
            window: window,
            callerSessionID: callerSessionID,
            metadataByID: [
                child: makeMeta(id: child, parentSessionID: callerSessionID),
                sibling: makeMeta(id: sibling, parentSessionID: UUID())
            ],
            deleted: deleted
        )

        await assertHumanOnlyCleanupDenial {
            try await service.execute(args: [
                "op": .string("cleanup_sessions"),
                "session_ids": .array([.string(child.uuidString), .string(sibling.uuidString)])
            ])
        }
        XCTAssertTrue(
            deleted.sessionIDs.isEmpty,
            "Agent Mode must not delete any saved conversation"
        )

        await assertHumanOnlyCleanupDenial {
            try await service.execute(args: [
                "op": .string("cleanup_sessions"),
                "session_ids": .array([.string(child.uuidString)])
            ])
        }
        XCTAssertTrue(deleted.sessionIDs.isEmpty, "Direct spawn provenance does not authorize deletion")
    }

    func testLoadingLiveCarrierCannotErasePersistedSpawnParentFromChildCount() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let child = UUID()
        try await persistSession(id: child, workspace: workspace, parentSessionID: callerSessionID)
        let tabID = try XCTUnwrap(workspace.activeComposeTabID)
        let loading = window.agentModeViewModel.session(for: tabID)
        _ = try XCTUnwrap(window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: child, on: loading, updateWorkspaceMetadata: true))
        loading.hasLoadedPersistedState = false
        XCTAssertNil(loading.parentSessionID)
        let service = makeManageService(window: window, callerSessionID: callerSessionID)
        let reply = try await service.execute(args: ["op": .string("list_sessions")])
        XCTAssertEqual(reply.objectValue?["matching_child_count"], .int(1))
        let ids = try await sessionIDs(in: service.execute(args: ["op": .string("list_sessions")]))
        XCTAssertEqual(ids, [child.uuidString])
        loading.hasLoadedPersistedState = true
        loading.parentSessionID = nil
        let loadedReply = try await service.execute(args: ["op": .string("list_sessions")])
        XCTAssertEqual(loadedReply.objectValue?["matching_child_count"], .int(0), "A hydrated carrier's nil remains authoritative; stale metadata grants no child access")
    }

    func testListSessionsScopesDiscoveryToDirectChildrenAndFailsClosedWhenUnrouted() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let child = UUID()
        let sibling = UUID()
        try await persistSession(id: child, workspace: workspace, parentSessionID: callerSessionID)
        try await persistSession(id: sibling, workspace: workspace, parentSessionID: UUID())

        let scoped = makeManageService(window: window, callerSessionID: callerSessionID)
        let scopedIDs = try await sessionIDs(in: scoped.execute(args: ["op": .string("list_sessions")]))
        XCTAssertEqual(scopedIDs, [child.uuidString])

        let unrouted = makeManageService(window: window, callerSessionID: nil, runPurpose: .agentModeRun)
        let unroutedIDs = try await sessionIDs(in: unrouted.execute(args: ["op": .string("list_sessions")]))
        XCTAssertTrue(unroutedIDs.isEmpty, "an unrouted Agent Mode caller must enumerate nothing")

        let administrative = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let allIDs = try await sessionIDs(in: administrative.execute(args: ["op": .string("list_sessions")]))
        XCTAssertTrue(allIDs.contains(child.uuidString))
        XCTAssertTrue(allIDs.contains(sibling.uuidString))
    }

    func testLibrarySearchOnlyForAdministrativeClientAndOnlyInTargetWorkspace() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let target = UUID()
        try await persistSession(id: target, workspace: workspace, parentSessionID: callerSessionID)
        try await persistSession(id: UUID(), workspace: workspace, parentSessionID: nil)
        let request: [String: Value] = [
            "op": .string("list_sessions"), "library": .string("recent"), "query": .string(target.uuidString)
        ]
        let scoped = makeManageService(window: window, callerSessionID: callerSessionID)
        do {
            _ = try await scoped.execute(args: request)
            XCTFail("The library must not disclose administrative pin or grouping metadata to a child.")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("desktop connection") == true)
        }
        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let result = try await admin.execute(args: request)
        let ids = try sessionIDs(in: result)
        XCTAssertEqual(ids, [target.uuidString])
        XCTAssertEqual(result.objectValue?["workspace_id"], .string(workspace.id.uuidString))
        XCTAssertEqual(result.objectValue?["matching_count"], .int(1))
    }

    func testLibraryReadsCurrentPinsAfterMetadataLookup() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let session = window.agentModeViewModel.session(for: tabID)
        let id = try XCTUnwrap(window.agentModeViewModel.test_ensureSessionBoundToTab(session))
        window.promptManager.setComposeTabPinned(false, for: tabID)
        var admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        admin.testAfterListMetadata = {
            window.promptManager.setComposeTabPinned(true, for: tabID)
        }
        let result = try await admin.execute(args: ["op": .string("list_sessions"), "library": .string("pinned")])
        XCTAssertEqual(try sessionIDs(in: result), [id.uuidString])
    }

    func testLibraryRejectsOldIndexDuringWorkspaceActivationEvenBeforeReading() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let service = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let store = window.agentModeViewModel.sessionIndexStore
        _ = store.receiveWorkspaceSwitchNotification(workspace)
        XCTAssertNotEqual(store.sessionIndexOwner, store.latestSessionIndexOwner)
        do {
            _ = try await service.execute(args: ["op": .string("list_sessions"), "library": .string("recent")])
            XCTFail("Do not mix the previous activation's in-memory rows with a new index.")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("context changed") == true)
        }
    }

    func testChildZeroDoesNotDescribeANonemptyWorkspaceAsEmpty() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let siblingSession = window.agentModeViewModel.session(for: tabID)
        let sibling = try XCTUnwrap(window.agentModeViewModel.test_ensureSessionBoundToTab(siblingSession))
        XCTAssertNil(siblingSession.parentSessionID, "the workspace witness is a real top-level session, not a child")

        let childCaller = makeManageService(window: window, callerSessionID: callerSessionID)
        let reply = try await childCaller.execute(args: ["op": .string("list_sessions")])
        XCTAssertEqual(reply.objectValue?["sessions"], .array([]))
        XCTAssertEqual(reply.objectValue?["scope"], .string("spawned_by_caller"))
        let note = try XCTUnwrap(reply.objectValue?["note"]?.stringValue)
        XCTAssertTrue(note.contains("not a workspace inventory"))
        XCTAssertTrue(note.contains("session_admin request_scope"))
        XCTAssertTrue(note.contains("observe"))
        XCTAssertTrue(note.contains("inventory"))
        XCTAssertTrue(note.contains("become_overseer"))
        XCTAssertTrue(note.contains("user approves the scope card"))
        XCTAssertEqual(reply.objectValue?["workspace_id"], try .string(XCTUnwrap(window.workspaceManager.activeWorkspace).id.uuidString))
        XCTAssertEqual(reply.objectValue?["matching_child_count"], .int(0))
        let rendered = ToolOutputFormatter.formatAgentManage(args: ["op": .string("list_sessions")], value: reply)
        guard case let .text(text, _, _) = rendered.first else { return XCTFail("expected rendered text") }
        XCTAssertTrue(text.contains("spawned_by_caller"))
        XCTAssertTrue(text.contains("Matching child sessions: **0**"))
        XCTAssertFalse(text.contains("- Sessions: **0**"))
        XCTAssertTrue(text.contains(note), "scope guidance must survive the agent-facing formatter")
        XCTAssertFalse(text.contains(sibling.uuidString), "disclosure must not enumerate siblings")

        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let adminReply = try await admin.execute(args: ["op": .string("list_sessions")])
        XCTAssertEqual(try Set(XCTUnwrap(adminReply.objectValue).keys), ["sessions"])
        let adminIDs = try await sessionIDs(in: admin.execute(args: ["op": .string("list_sessions")]))
        XCTAssertTrue(adminIDs.contains(sibling.uuidString))

        let unrouted = makeManageService(window: window, callerSessionID: nil, runPurpose: .agentModeRun)
        let unresolved = try await unrouted.execute(args: ["op": .string("list_sessions")])
        XCTAssertEqual(unresolved.objectValue?["scope"], .string("unresolved_caller"))
        XCTAssertEqual(unresolved.objectValue?["sessions"], .array([]))
        XCTAssertNil(unresolved.objectValue?["workspace_id"])
        XCTAssertNil(unresolved.objectValue?["matching_child_count"])
    }

    func testListSessionsNoteResamplesFullAccess() async throws {
        let original = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = original }
        var fullAccess = false
        OverseerGlobalAutoApprove.isEnabled = { fullAccess }
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let service = makeManageService(window: window, callerSessionID: callerSessionID)
        for enabled in [false, true, false] {
            fullAccess = enabled
            let reply = try await service.execute(args: ["op": .string("list_sessions")])
            let note = try XCTUnwrap(reply.objectValue?["note"]?.stringValue)
            XCTAssertTrue(note.contains("not a workspace inventory"))
            if enabled {
                XCTAssertTrue(note.contains("Overseer full access: ON"))
                XCTAssertTrue(note.contains("session_admin inventory"))
                XCTAssertFalse(note.contains("request_scope"))
                XCTAssertFalse(note.contains("scope card"))
            } else {
                XCTAssertTrue(note.contains("when no current grant covers"))
                XCTAssertTrue(note.contains("standing consent"))
                XCTAssertTrue(note.contains("session_admin request_scope"))
            }
        }
    }

    func testListSessionsRejectsWorkspaceChangeAfterMetadataRead() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let child = UUID()
        try await persistSession(id: child, workspace: workspace, parentSessionID: callerSessionID)
        var service = makeManageService(window: window, callerSessionID: callerSessionID)
        service.testAfterListMetadata = {
            let replacement = window.workspaceManager.createWorkspace(
                name: "Discovery switched", repoPaths: [], ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(to: replacement, saveState: false, reason: "discovery-race-test")
        }
        do {
            _ = try await service.execute(args: ["op": .string("list_sessions")])
            XCTFail("a stale workspace read must not disclose rows or a workspace UUID")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("context changed") == true)
        } catch { XCTFail("unexpected error: \(error)") }
    }

    func testAdministrativePinAndReorderDoesNotResumeIndexOnlySessions() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let firstTabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let firstSession = window.agentModeViewModel.session(for: firstTabID)
        let firstID = try XCTUnwrap(window.agentModeViewModel.test_ensureSessionBoundToTab(firstSession))
        let createdSecondTab = await window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Second")
        let secondTab = try XCTUnwrap(createdSecondTab)
        let secondSession = window.agentModeViewModel.session(for: secondTab.id)
        let secondID = try XCTUnwrap(window.agentModeViewModel.test_ensureSessionBoundToTab(secondSession))
        firstSession.hasLoadedPersistedState = false
        secondSession.hasLoadedPersistedState = false

        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        for sessionID in [firstID, secondID] {
            _ = try await admin.execute(args: [
                "op": .string("set_session_pin"),
                "session_id": .string(sessionID.uuidString),
                "pinned": .bool(true)
            ])
        }
        let beforeValue = try await admin.execute(args: ["op": .string("list_pinned_sessions")])
        let before = try pinnedSessionIDs(in: beforeValue)
        XCTAssertEqual(Set(before), Set([firstID, secondID]))
        let desired = Array(before.reversed())
        _ = try await admin.execute(args: [
            "op": .string("reorder_pinned_sessions"),
            "expected_session_ids": .array(before.map { .string($0.uuidString) }),
            "session_ids": .array(desired.map { .string($0.uuidString) })
        ])
        let afterValue = try await admin.execute(args: ["op": .string("list_pinned_sessions")])
        XCTAssertEqual(try pinnedSessionIDs(in: afterValue), desired)
        XCTAssertFalse(firstSession.hasLoadedPersistedState)
        XCTAssertFalse(secondSession.hasLoadedPersistedState)

        do {
            _ = try await admin.execute(args: [
                "op": .string("reorder_pinned_sessions"),
                "expected_session_ids": .array(before.map { .string($0.uuidString) }),
                "session_ids": .array(before.map { .string($0.uuidString) })
            ])
            XCTFail("Expected a stale-order rejection")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Pinned session order changed"))
        }

        let agent = makeManageService(window: window, callerSessionID: firstID)
        do {
            _ = try await agent.execute(args: ["op": .string("list_pinned_sessions")])
            XCTFail("Agent-origin caller must not enumerate workspace-wide pins")
        } catch {
            XCTAssertTrue(String(describing: error).contains("external administrative MCP connection"))
        }
    }

    func testAdministrativePinPreviewRespectsGroupItemRanksAndStaleDropTargets() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let first = try XCTUnwrap(workspace.activeComposeTabID)
        let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Second")
        let second = try XCTUnwrap(created).id
        let model = window.agentModeViewModel
        let a = try XCTUnwrap(model.test_ensureSessionBoundToTab(model.session(for: first)))
        let b = try XCTUnwrap(model.test_ensureSessionBoundToTab(model.session(for: second)))
        let organizer = OpenWindowsAgentSessionOrganizer { [window] }
        func isCurrentOrdinaryTarget() -> Bool {
            model.canPerformDirectSidebarCommand(
                workspaceID: workspace.id, tabID: second, expectedSessionID: b,
                prompt: window.promptManager, sourceSection: .allSessions
            )
        }
        XCTAssertTrue(isCurrentOrdinaryTarget())
        XCTAssertEqual(organizer.setGroup("Team", order: 0, sessionIDs: [a, b]), [a, b])
        XCTAssertFalse(isCurrentOrdinaryTarget(), "Dropping on a row that moved must not ungroup or unpin the source")
        XCTAssertEqual(organizer.setPinned(true, sessionIDs: [a, b]), [a, b])
        XCTAssertEqual(organizer.setPinnedRanks([a: 9, b: 7]), [a, b])
        XCTAssertEqual(organizer.pinnedSessionOrder(workspaceID: workspace.id), [b, a])
        XCTAssertEqual(organizer.setGroups([a: ("Team", 0, 0), b: ("Team", 0, 1)]), [a, b])
        model.ui.sessionSidebar.setSortMode(.name)
        model.toggleSidebarGroupCollapsed("Team")
        XCTAssertEqual(organizer.pinnedSessionOrder(workspaceID: workspace.id), [a, b])
        XCTAssertEqual(organizer.pinnedSessionOrder(workspaceID: workspace.id, applyingTabRanks: [first: 1, second: 0]), [a, b])
        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        do {
            _ = try await admin.execute(args: [
                "op": .string("reorder_pinned_sessions"),
                "expected_session_ids": .array([a, b].map { .string($0.uuidString) }),
                "session_ids": .array([b, a].map { .string($0.uuidString) })
            ])
            XCTFail("Writing pin ranks cannot override manual group item ranks")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("groups or threads") == true)
        }
        XCTAssertEqual(organizer.state(of: a)?.pinnedOrder, 9)
        XCTAssertEqual(organizer.state(of: b)?.pinnedOrder, 7)
    }

    func testAdministrativePinsFollowSectionsAndRejectImpossibleOrdersBeforeWriting() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let first = try XCTUnwrap(workspace.activeComposeTabID)
        let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Second")
        let second = try XCTUnwrap(created).id
        let model = window.agentModeViewModel
        let grouped = try XCTUnwrap(model.test_ensureSessionBoundToTab(model.session(for: first)))
        let ungrouped = try XCTUnwrap(model.test_ensureSessionBoundToTab(model.session(for: second)))
        let organizer = OpenWindowsAgentSessionOrganizer { [window] }
        XCTAssertEqual(organizer.setPinned(true, sessionIDs: [grouped, ungrouped]), [grouped, ungrouped])
        XCTAssertEqual(organizer.setPinnedRanks([grouped: 7, ungrouped: 9]), [grouped, ungrouped])
        XCTAssertEqual(organizer.setGroup("Team", order: 0, sessionIDs: [grouped]), [grouped])
        model.toggleSidebarGroupCollapsed("Team")

        let admin = makeManageService(window: window, callerSessionID: nil, runPurpose: nil)
        let listing = try await admin.execute(args: ["op": .string("list_pinned_sessions")])
        let displayed = [ungrouped, grouped]
        XCTAssertEqual(try pinnedSessionIDs(in: listing), displayed)
        XCTAssertEqual(organizer.pinnedSessionOrder(workspaceID: workspace.id), displayed)
        do {
            _ = try await admin.execute(args: [
                "op": .string("reorder_pinned_sessions"),
                "expected_session_ids": .array(displayed.map { .string($0.uuidString) }),
                "session_ids": .array(displayed.reversed().map { .string($0.uuidString) })
            ])
            XCTFail("The Team section cannot lead ungrouped pins")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("groups or threads") == true)
        }
        XCTAssertEqual(organizer.state(of: grouped)?.pinnedOrder, 7)
        XCTAssertEqual(organizer.state(of: ungrouped)?.pinnedOrder, 9)
    }

    private func pinnedSessionIDs(in value: Value) throws -> [UUID] {
        let sessions = try XCTUnwrap(value.objectValue?["sessions"]?.arrayValue)
        return try sessions.map { item in
            let raw = try XCTUnwrap(item.objectValue?["session_id"]?.stringValue)
            return try XCTUnwrap(UUID(uuidString: raw))
        }
    }

    // MARK: - Helpers

    func testCleanupSubagentsOnlyDeletesExplicitlyOwnedSavedRowsRegardlessOfFullAccess() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        for fullAccess in [false, true] {
            OverseerGlobalAutoApprove.isEnabled = { fullAccess }
            let window = try await makeWindow()
            defer { WindowStatesManager.shared.unregisterWindowState(window) }
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let parent = UUID(), owned = UUID(), legacy = UUID(), unrelated = UUID()
            let parentTabID = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
            let parentRuntime = window.agentModeViewModel.session(for: parentTabID)
            _ = try XCTUnwrap(window.agentModeViewModel.test_installPersistentSessionBinding(
                sessionID: parent, on: parentRuntime, updateWorkspaceMetadata: true
            ))
            var urls: [UUID: URL] = [:]
            for (id, owner) in [(parent, parent), (owned, parent), (legacy, nil), (unrelated, UUID())] as [(UUID, UUID?)] {
                let session = AgentSession(
                    id: id, workspaceID: workspace.id, name: "Cleanup fixture", itemCount: 0,
                    parentSessionID: parent, ownedSubagentOf: owner, isMCPOriginated: true
                )
                urls[id] = try await AgentSessionDataService.shared.saveAgentSession(session, for: workspace)
            }
            let service = makeManageService(window: window, callerSessionID: parent, sourceTabID: parentTabID)
            let archived = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("archive")])
            XCTAssertEqual(archived.objectValue?["no_tab_count"], .int(1))
            XCTAssertEqual(archived.objectValue?["archived_count"], .int(0))
            let clock = ContinuousClock()
            let dispatched = clock.now
            let deleted = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete"), "limit": .int(1)])
            XCTAssertLessThan(dispatched.duration(to: clock.now), .seconds(25), "Healthy no-tab cleanup must return with watchdog margin")
            XCTAssertEqual(deleted.objectValue?["deleted_count"], .int(1))
            XCTAssertEqual(deleted.objectValue?["failed_count"], .int(0))
            XCTAssertEqual(deleted.objectValue?["remaining_count"], .int(0))
            for (id, url) in urls {
                XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), id != owned)
            }
        }
    }

    func testCleanupSubagentsLoadedTabFencesCompetingStartAndSkipsProviderCleanup() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let parentTabID = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
        let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
        let childTab = try XCTUnwrap(created)
        let parent = UUID(), child = UUID()
        let vm = window.agentModeViewModel
        let parentRuntime = vm.session(for: parentTabID)
        let childRuntime = vm.session(for: childTab.id)
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: parent, on: parentRuntime, updateWorkspaceMetadata: true))
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: child, on: childRuntime, updateWorkspaceMetadata: true))
        let handle = ProviderConversationCleanupHandle(provider: AgentProviderKind.codexExec.rawValue, conversationID: UUID().uuidString)
        childRuntime.providerCleanupHandle = handle
        vm.test_setPersistedProviderConversationCleaner { _, _ in
            XCTFail("Owned subagent deletion must not invoke provider conversation cleanup")
            return .failed(message: "Unexpected conversation cleanup")
        }
        let saved = AgentSession(
            id: child, workspaceID: workspace.id, composeTabID: childTab.id,
            name: "Loaded Codex child", itemCount: 0, agentKind: AgentProviderKind.codexExec.rawValue,
            providerCleanupHandle: handle, parentSessionID: parent, ownedSubagentOf: parent, isMCPOriginated: true
        )
        let url = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
        let service = makeManageService(window: window, callerSessionID: parent, sourceTabID: parentTabID)
        let fence: @Sendable () async -> Bool = { @MainActor in
            XCTAssertTrue(AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: child))
            let start = await vm.startAgentRun(tabID: childTab.id, initialMessage: "Must not start")
            XCTAssertNil(start)
            XCTAssertNil(childRuntime.activeRunOwnership)
            XCTAssertNil(childRuntime.codexController)
            return true
        }
        let clock = ContinuousClock()
        let dispatched = clock.now
        let result = try await AgentSessionDataService.destructiveCommitFence.withValue(fence) {
            try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete")])
        }
        XCTAssertLessThan(dispatched.duration(to: clock.now), .seconds(25))
        XCTAssertEqual(result.objectValue?["deleted_count"], .int(1))
        XCTAssertEqual(result.objectValue?["failed_count"], .int(0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(vm.sessions[childTab.id] === childRuntime)
        XCTAssertNil(window.workspaceManager.activeAgentSessionID(forTabID: childTab.id, inWorkspaceID: workspace.id))
    }

    func testCleanupSubagentsLoadedBatchRetiresRetainedControllersWithinAdmissionBudget() async throws {
        try await assertCleanupSubagentsRetiresLoadedControllersConcurrently(archive: false)
    }

    func testCleanupSubagentsLoadedArchiveRetiresRetainedControllersConcurrently() async throws {
        try await assertCleanupSubagentsRetiresLoadedControllersConcurrently(archive: true)
    }

    private func assertCleanupSubagentsRetiresLoadedControllersConcurrently(archive: Bool) async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let parentTab = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
        let vm = window.agentModeViewModel
        let ownerID = UUID()
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(
            sessionID: ownerID, on: vm.session(for: parentTab), updateWorkspaceMetadata: true
        ))
        let recorder = LifecycleRecorder()
        let count = 16
        var childIDs = Set<UUID>()
        var files: [URL] = []
        for _ in 0 ..< count {
            let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
            let tabID = try XCTUnwrap(created?.id)
            let id = UUID()
            let runtime = vm.session(for: tabID)
            _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: id, on: runtime, updateWorkspaceMetadata: true))
            runtime.recordRestorationAuthoritative(.persistedPayloadApplied)
            runtime.markCurrentBindingHydrated()
            runtime.codexController = LifecycleNoopCodexController(recorder: recorder, shutdownDelay: .milliseconds(40))
            let session = AgentSession(
                id: id, workspaceID: workspace.id, composeTabID: tabID, name: "Retained controller",
                itemCount: 0, parentSessionID: ownerID, ownedSubagentOf: ownerID, isMCPOriginated: true
            )
            let file = try await AgentSessionDataService.shared.saveAgentSession(session, for: workspace)
            files.append(file)
            childIDs.insert(id)
        }
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: parentTab)
        let start = ContinuousClock().now
        let action = archive ? "archive" : "delete"
        let receipt = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string(action)])
        XCTAssertLessThan(start.duration(to: ContinuousClock().now), .seconds(20))
        XCTAssertEqual(receipt.objectValue?[archive ? "archived_count" : "deleted_count"], .int(count))
        XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0))
        XCTAssertEqual(receipt.objectValue?["remaining_count"], .int(0))
        let events = recorder.events
        XCTAssertEqual(events.count(where: { $0 == "codex:shutdown-start" }), count)
        XCTAssertEqual(events.count(where: { $0 == "codex:shutdown" }), count)
        XCTAssertGreaterThan(try XCTUnwrap(events.firstIndex(of: "codex:shutdown")), 1, "Delayed controller shutdowns must overlap")
        for file in files {
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), archive)
        }
        if archive {
            let current = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertEqual(Set(current.stashedTabs.compactMap(\.tab.activeAgentSessionID)), childIDs)
            XCTAssertTrue(Set(current.composeTabs.compactMap(\.activeAgentSessionID)).isDisjoint(with: childIDs))
        }
    }

    func testCleanupSubagentsArchivePreservesChildWithMCPControlActivationInFlight() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (workspace, ownerID, ownerTab, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        let archiveSave = TestReleaseFence(name: "owned subagent archive required save")
        let controlPublication = TestReleaseFence(name: "child MCP control publication")
        vm.test_setAgentSessionSaver { payload, workspace, count in
            if payload.id == childID { await archiveSave.enterAndWait() }
            return try await AgentSessionDataService.shared.saveAgentSession(
                payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
        }
        vm.test_afterMCPControlRegistration = { _ in await controlPublication.enterAndWait() }
        defer { vm.test_afterMCPControlRegistration = nil }
        child.isDirty = true
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let archive = Task { @MainActor in
            try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("archive")])
        }
        guard await archiveSave.waitUntilEntered() else {
            archive.cancel()
            archiveSave.release()
            _ = await archive.result
            return
        }

        let activation = Task { @MainActor in
            try await vm.mcpActivateControlContext(forTabID: child.tabID, sessionID: childID, originatingConnectionID: nil)
        }
        guard await controlPublication.waitUntilEntered() else {
            archive.cancel()
            activation.cancel()
            archiveSave.release()
            controlPublication.release()
            _ = await archive.result
            _ = await activation.result
            return
        }
        archiveSave.release()
        let receipt = await archive.result
        XCTAssertNil(child.mcpControlContext, "The competing registration is established but unpublished")
        controlPublication.release()
        let context = try await activation.value
        _ = await vm.mcpDeactivateOwnedControlContext(sessionID: childID, expectedContext: context)
        await AgentRunSessionStore.cleanup(registration: context.registration)

        let result = try receipt.get().objectValue
        XCTAssertEqual(result?["archived_count"], .int(0))
        XCTAssertEqual(result?["skipped_active_count"], .int(1))
        XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: child.tabID, inWorkspaceID: workspace.id), childID)
        XCTAssertTrue(vm.sessions[child.tabID] === child)
    }

    func testCleanupSubagentsArchiveReleasesMCPControlAndRestoresUserAutoEditPreference() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (workspace, ownerID, ownerTab, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        let approvalScope = vm.applyEditsScope(for: child.tabID)
        await vm.applyEditsApprovalStore.setAutoEditEnabled(false, for: approvalScope, updateGlobalDefault: false)
        let context = try await vm.mcpActivateControlContext(forTabID: child.tabID, sessionID: childID, originatingConnectionID: nil)
        addTeardownBlock { @MainActor in
            _ = await vm.mcpDeactivateOwnedControlContext(sessionID: childID, expectedContext: context)
            await AgentRunSessionStore.cleanup(registration: context.registration)
        }
        XCTAssertFalse(context.autoEditEnabledBeforeOverride)
        XCTAssertTrue(child.autoEditEnabled)
        XCTAssertTrue(vm.isMCPControlled(tabID: child.tabID))
        let forced = await vm.applyEditsApprovalStore.autoEditEnabled(for: approvalScope)
        XCTAssertTrue(forced)
        try await AsyncTestWait.waitUntil("idle MCP control publishes a terminal snapshot") {
            await AgentRunSessionStore.snapshot(for: context.registration)?.status.isTerminal == true
        }
        child.isDirty = true // Exercise the required archive save while the MCP override is active.
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let receipt = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("archive")])
        XCTAssertEqual(receipt.objectValue?["archived_count"], .int(1))
        XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0))
        XCTAssertNil(child.mcpControlContext)
        let retained = await AgentRunSessionStore.currentRegistration(for: childID)
        XCTAssertNil(retained)
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: childID, for: workspace)
        XCTAssertFalse(try XCTUnwrap(saved).autoEditEnabled)
        let restoredTab = await window.promptManager.restoreStashedComposeTab(containingTabID: child.tabID)
        XCTAssertEqual(restoredTab?.id, child.tabID)
        let restored = await vm.ensureSessionReady(tabID: child.tabID)
        XCTAssertFalse(restored === child)
        XCTAssertNil(restored.mcpControlContext)
        XCTAssertFalse(vm.isMCPControlled(tabID: restored.tabID))
        XCTAssertFalse(restored.autoEditEnabled)
        try await AsyncTestWait.waitUntil("the restored tab seeds the user approval preference") {
            await !vm.applyEditsApprovalStore.autoEditEnabled(for: approvalScope)
        }
    }

    func testCleanupSubagentsSkipsOracleBusyChildAndDeletesLaterIdleChild() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let (workspace, ownerID, ownerTab, child, childID) = try await makeLoadedOwnedSubagent(in: window, childID: ids[0])
        let idle = AgentSession(id: ids[1], workspaceID: workspace.id, ownedSubagentOf: ownerID)
        let idleFile = try await AgentSessionDataService.shared.saveAgentSession(idle, for: workspace)
        let registry = OracleBackgroundInvocationRegistry.shared
        let binding = try XCTUnwrap(child.persistentSessionBindingIdentity)
        let backgroundOwner = OracleBackgroundInvocationRegistry.Owner(workspaceID: workspace.id, binding: binding)
        let preparing = TestReleaseFence(name: "owned child's Oracle background preparation")
        let startup = Task {
            try await registry.start(owner: backgroundOwner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                await preparing.enterAndWait()
                XCTAssertFalse(job.isCancellationRequested, "Archive must not cancel the independent Oracle invocation")
                throw CancellationError()
            }
        }
        defer { preparing.release() }
        addTeardownBlock { @MainActor in
            _ = await startup.result
            try? registry.remove(backgroundOwner)
        }
        guard await preparing.waitUntilEntered() else { return }
        XCTAssertFalse(registry.isIdleForDeletion(childID))
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let args: [String: Value] = ["op": .string("cleanup_subagents"), "action": .string("archive")]
        let skipped = try await service.execute(args: args)
        XCTAssertEqual(skipped.objectValue?["archived_count"], .int(0))
        XCTAssertEqual(skipped.objectValue?["skipped_active_count"], .int(1))
        XCTAssertEqual(skipped.objectValue?["failed_count"], .int(0))
        XCTAssertTrue(registry.hasLiveOwner(backgroundOwner))
        XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: child.tabID, inWorkspaceID: workspace.id), childID)
        XCTAssertTrue(window.workspaceManager.activeWorkspace?.stashedTabs.isEmpty == true)
        let deleted = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete")])
        XCTAssertEqual(deleted.objectValue?["deleted_count"], .int(1))
        XCTAssertEqual(deleted.objectValue?["skipped_active_count"], .int(1))
        XCTAssertEqual(deleted.objectValue?["failed_count"], .int(0))
        XCTAssertEqual(deleted.objectValue?["remaining_count"], .int(0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: idleFile.path))
        XCTAssertTrue(registry.hasLiveOwner(backgroundOwner))
        preparing.release()
        _ = await startup.result
        XCTAssertTrue(registry.isIdleForDeletion(childID))
        let archived = try await service.execute(args: args)
        XCTAssertEqual(archived.objectValue?["archived_count"], .int(1))
        XCTAssertEqual(archived.objectValue?["failed_count"], .int(0))
    }

    func testCleanupSubagentsSkipsWorkThatBecomesActiveAfterCensus() async throws {
        for action in ["delete", "archive"] {
            let window = try await makeWindow(waitForInitialization: true)
            defer { WindowStatesManager.shared.unregisterWindowState(window) }
            let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            let (workspace, ownerID, ownerTab, busy, busyID) = try await makeLoadedOwnedSubagent(in: window, childID: ids[0])
            let idle = try await addLoadedOwnedSubagent(in: window, workspace: workspace, ownerID: ownerID, childID: ids[1])
            let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
            let args: [String: Value] = ["op": .string("cleanup_subagents"), "action": .string(action)]
            let receipt: Value
            if action == "delete" {
                let fence: @Sendable () async -> Bool = { @MainActor in
                    if AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: busyID) { busy.runState = .running }
                    return true
                }
                receipt = try await AgentSessionDataService.destructiveCommitFence.withValue(fence) { try await service.execute(args: args) }
            } else {
                receipt = try await AgentManageMCPToolService.$beforeArchiveHeaderReadForTesting.withValue({ id in
                    if id == busyID { busy.runState = .running }
                }) { try await service.execute(args: args) }
            }
            busy.runState = .idle
            XCTAssertEqual(receipt.objectValue?["skipped_active_count"], .int(1), action)
            XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0), action)
            XCTAssertEqual(receipt.objectValue?["remaining_count"], .int(0), action)
            XCTAssertEqual(receipt.objectValue?[action == "archive" ? "archived_count" : "deleted_count"], .int(1))
            XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: busy.tabID, inWorkspaceID: workspace.id), busyID)
            XCTAssertNil(window.agentModeViewModel.sessions[idle.tabID])
        }
    }

    func testCleanupSubagentsPreservesPostTerminalSelfCompaction() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (workspace, ownerID, ownerTab, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        let context = try await vm.mcpActivateControlContext(forTabID: child.tabID, sessionID: childID, originatingConnectionID: nil)
        addTeardownBlock { @MainActor in
            _ = await vm.mcpDeactivateOwnedControlContext(sessionID: childID, expectedContext: context)
            await AgentRunSessionStore.cleanup(registration: context.registration)
        }
        try await AsyncTestWait.waitUntil("idle MCP control publishes a terminal snapshot") {
            await AgentRunSessionStore.snapshot(for: context.registration)?.status.isTerminal == true
        }
        let compaction = AgentSelfCompactAttempt(idempotencyKey: "pending-compact", note: "Continue", phase: .compactDispatchPending)
        child.selfCompactState = AgentSelfCompactState(active: compaction)
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        for action in ["archive", "delete"] {
            let receipt = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string(action)])
            XCTAssertEqual(receipt.objectValue?["skipped_active_count"], .int(1), action)
            XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0), action)
            XCTAssertEqual(child.selfCompactState.active?.id, compaction.id)
        }

        // Terminal publication can clear the state while an exact producer still owns effects.
        let settlement = AsyncStream<Void>.makeStream()
        let producer = Task {
            var iterator = settlement.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        defer { settlement.continuation.finish() }
        vm.linkExecutionRuntime.trackSelfCompactProducer(producer, for: child, requestID: compaction.id)
        child.selfCompactState = AgentSelfCompactState()
        let receipt = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete")])
        XCTAssertEqual(receipt.objectValue?["skipped_active_count"], .int(1))
        XCTAssertEqual(receipt.objectValue?["deleted_count"], .int(0))
        XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: child.tabID, inWorkspaceID: workspace.id), childID)
    }

    func testCleanupSubagentsArchivePreservesActiveContextBuilderAndOracleTabs() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (workspace, ownerID, ownerTab, builderChild, builderChildID) = try await makeLoadedOwnedSubagent(in: window)
        let oracleChild = try await addLoadedOwnedSubagent(in: window, workspace: workspace, ownerID: ownerID, childID: UUID())
        let idleChild = try await addLoadedOwnedSubagent(in: window, workspace: workspace, ownerID: ownerID, childID: UUID())
        let oracle = window.oracleViewModel
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        let chat = await oracle.startNewChatSession(tabID: oracleChild.tabID, activateInUI: false, reuseBlankSession: false)
        let chatID = try XCTUnwrap(chat)
        let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream.stream) }
        defer {
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
            stream.continuation.finish()
        }
        let sent = await oracle.sendMessage("Keep this Oracle stream active", sessionID: chatID, overrideModel: .gpt54)
        _ = try XCTUnwrap(sent)
        try await AsyncTestWait.waitUntil("Oracle stream is active") { oracle.isSessionStreaming(chatID) }

        let builder = window.contextBuilderAgentViewModel
        let builderSession = ContextBuilderAgentViewModel.TabSession(tabID: builderChild.tabID)
        let builderRun = ContextBuilderRunRecord(
            runID: UUID(), tabID: builderChild.tabID, session: builderSession,
            ownership: builderSession.beginRunAttempt(source: "owned-subagent-cleanup-test"),
            origin: .ui, agentKind: .claudeCode, modelRaw: AgentModel.defaultModel.rawValue,
            continuation: nil
        )
        defer {
            if !builderRun.isTerminal { builder.cancelRunForTesting(builderRun) }
        }
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let receipt = try await AgentManageMCPToolService.$beforeArchiveHeaderReadForTesting.withValue({ id in
            // The exact-tab activity fence must also run after the otherwise idle census.
            if id == builderChildID { XCTAssertTrue(builder.registerRunRecordForTesting(builderRun, makeCurrent: true)) }
        }) {
            try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("archive")])
        }
        XCTAssertEqual(receipt.objectValue?["archived_count"], .int(1))
        XCTAssertEqual(receipt.objectValue?["skipped_active_count"], .int(2))
        XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0))
        XCTAssertFalse(builderRun.isTerminal)
        XCTAssertTrue(oracle.isSessionStreaming(chatID))
        XCTAssertTrue(window.agentModeViewModel.sessions[builderChild.tabID] === builderChild)
        XCTAssertTrue(window.agentModeViewModel.sessions[oracleChild.tabID] === oracleChild)
        XCTAssertNil(window.agentModeViewModel.sessions[idleChild.tabID])
    }

    func testRefusedExactArchiveLeavesPendingAutosaveIntact() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (workspace, _, _, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        var saved: [UUID] = []
        vm.test_setAgentSessionSaver { session, _, _ in
            saved.append(session.id)
            return FileManager.default.temporaryDirectory.appendingPathComponent(session.id.uuidString)
        }
        child.isDirty = true
        vm.persistenceRuntime.scheduleSave(for: child)
        let debounce = try XCTUnwrap(child.saveDebounceTask)
        var proofChecks = 0
        let result = await vm.persistenceRuntime.flushSaveRequired(for: child.tabID, workspaceID: workspace.id, operationIsCurrent: {
            proofChecks += 1
            return proofChecks <= 3 // Expire at storage revalidation, not initial write admission.
        })
        guard case .failure = result else { return XCTFail("The expired archive proof must refuse the required save") }
        XCTAssertGreaterThanOrEqual(proofChecks, 4)
        XCTAssertFalse(debounce.isCancelled)
        await debounce.value
        XCTAssertEqual(saved, [childID], "The ordinary autosave, not the refused archive, must still write")
    }

    func testCleanupSubagentsArchiveDoesNotChargeLaterHeaderRefusalBeforeEarlierFailure() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let (workspace, ownerID, ownerTab, first, firstID) = try await makeLoadedOwnedSubagent(in: window, childID: ids[0])
        _ = try await addLoadedOwnedSubagent(in: window, workspace: workspace, ownerID: ownerID, childID: ids[1])
        first.isDirty = true
        var saves: [UUID] = []
        window.agentModeViewModel.test_setAgentSessionSaver { session, _, _ in
            saves.append(session.id)
            throw AgentSessionDestructiveCommitRefused()
        }
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let receipt = try await AgentManageMCPToolService.$beforeArchiveHeaderReadForTesting.withValue({ id in
            if id == ids[1] { throw AgentSessionDestructiveCommitRefused() }
        }) {
            try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("archive")])
        }
        XCTAssertEqual(saves, [firstID])
        XCTAssertEqual(receipt.objectValue?["archived_count"], .int(0))
        XCTAssertEqual(receipt.objectValue?["failed_count"], .int(1))
        XCTAssertEqual(receipt.objectValue?["remaining_count"], .int(1))
    }

    func testCleanupSubagentsArchiveHeaderCancellationLeavesCandidateUnattempted() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (_, ownerID, ownerTab, _, _) = try await makeLoadedOwnedSubagent(in: window)
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let receipt = try await AgentManageMCPToolService.$beforeArchiveHeaderReadForTesting.withValue({ _ in throw CancellationError() }) {
            try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("archive")])
        }
        XCTAssertEqual(receipt.objectValue?["stopped_early"], .bool(true))
        XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0))
        XCTAssertEqual(receipt.objectValue?["archived_count"], .int(0))
        XCTAssertEqual(receipt.objectValue?["remaining_count"], .int(1))
    }

    func testCleanupSubagentsDeleteDoesNotCarryMCPFlagIntoHumanSuccessor() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (_, ownerID, ownerTab, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        let context = try await vm.mcpActivateControlContext(forTabID: child.tabID, sessionID: childID, originatingConnectionID: nil)
        addTeardownBlock { await AgentRunSessionStore.cleanup(registration: context.registration) }
        try await AsyncTestWait.waitUntil("idle MCP control publishes a terminal snapshot") {
            await AgentRunSessionStore.snapshot(for: context.registration)?.status.isTerminal == true
        }
        XCTAssertTrue(vm.isMCPControlled(tabID: child.tabID))
        let successor = AgentTabSession(tabID: child.tabID)
        vm.test_providerSwitchRetirement = { discarded in
            XCTAssertTrue(discarded === child)
            XCTAssertNil(vm.sessions[child.tabID])
            vm.test_installLiveSession(successor)
            XCTAssertFalse(vm.isMCPControlled(tabID: successor.tabID))
        }
        defer { vm.test_providerSwitchRetirement = nil }
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let receipt = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete")])
        XCTAssertEqual(receipt.objectValue?["deleted_count"], .int(1))
        XCTAssertTrue(vm.sessions[child.tabID] === successor)
        XCTAssertNil(successor.mcpControlContext)
        XCTAssertFalse(vm.isMCPControlled(tabID: successor.tabID))
    }

    func testOwnedStashRejectsPersistenceConfirmationEvenWhenReadbackMatches() throws {
        let id = UUID()
        var outcome = AgentSessionArchiveOutcome()
        outcome.recordOwnedStash(id, saveAccepted: false, matchesReadback: true, runtimeSettled: true)
        XCTAssertTrue(outcome.archived.isEmpty)
        let failure = try XCTUnwrap(outcome.failures[id])
        XCTAssertEqual(failure.reason, "persistence_unconfirmed")
        XCTAssertTrue(failure.localChanges)
        XCTAssertFalse(failure.persistenceConfirmed)
    }

    private func makeLoadedOwnedSubagent(
        in window: WindowState, childID: UUID = UUID()
    ) async throws -> (WorkspaceModel, UUID, UUID, AgentTabSession, UUID) {
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let ownerTab = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
        let vm = window.agentModeViewModel
        let ownerID = UUID()
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: ownerID, on: vm.session(for: ownerTab), updateWorkspaceMetadata: true))
        let child = try await addLoadedOwnedSubagent(in: window, workspace: workspace, ownerID: ownerID, childID: childID)
        return (workspace, ownerID, ownerTab, child, childID)
    }

    private func addLoadedOwnedSubagent(in window: WindowState, workspace: WorkspaceModel, ownerID: UUID, childID: UUID) async throws -> AgentTabSession {
        let vm = window.agentModeViewModel
        let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
        let tabID = try XCTUnwrap(created?.id)
        let child = vm.session(for: tabID)
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: childID, on: child, updateWorkspaceMetadata: true))
        child.hasLoadedPersistedState = true
        child.recordRestorationAuthoritative(.persistedPayloadApplied)
        child.markCurrentBindingHydrated()
        child.ownedSubagentOf = ownerID
        child.autoEditEnabled = false
        _ = vm.session(for: tabID)
        let payload = AgentSession(
            id: childID, workspaceID: workspace.id, composeTabID: tabID, name: "Owned subagent",
            itemCount: 0, autoEditEnabled: false, parentSessionID: ownerID, ownedSubagentOf: ownerID, isMCPOriginated: true
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
        return child
    }

    func testCleanupSubagentsSettlesCanonicalCarrierAfterOwningWindowCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("owned-subagent-settlement-\(UUID())", isDirectory: true)
        let workspaceRoot = root.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "owned-subagent-settlement",
            storageDirectory: root.appendingPathComponent("authority", isDirectory: true),
            workspaceStorageDirectory: workspaceRoot,
            eventDirectory: root.appendingPathComponent("events", isDirectory: true),
            temporaryDirectory: root.appendingPathComponent("tmp", isDirectory: true),
            externalReloadInterval: nil
        ))
        let previousStorage = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
        UserDefaults.standard.set(workspaceRoot.path, forKey: "GlobalCustomStorageURL")
        addTeardownBlock { @MainActor in
            _ = await runtime.shutdown()
            if let previousStorage {
                UserDefaults.standard.set(previousStorage, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            try FileManager.default.removeItem(at: root)
        }
        try await runtime.start()

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState(domainRuntime: runtime, automaticProviderModelDiscoveryEnabled: false)
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        addTeardownBlock { @MainActor in
            if !window.isClosing { WindowStatesManager.shared.unregisterWindowState(window) }
            await window.tearDown()
        }
        let manager = window.workspaceManager
        await manager.awaitInitialized()
        let creation = try manager.createPersistentWorkspace(name: "Owned subagent settlement", repoPaths: [])
        let created = try await creation.publishedWorkspace()
        let switched = await manager.switchWorkspace(to: created, saveState: false)
        XCTAssertTrue(switched.didSwitch)
        let adopted = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: created.id)
        XCTAssertTrue(adopted)
        let (workspace, ownerID, ownerTab, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let save = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspace.id)
        XCTAssertTrue(save.acceptedForLifecycleAdmission)
        let before = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
        let previousModel = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(before).document.documentBytes)
        XCTAssertEqual(previousModel.composeTabs.first(where: { $0.id == child.tabID })?.activeAgentSessionID, childID)

        let registry = AgentSessionDeletionRegistry.shared
        let original = registry.commitObserver
        registry.commitObserver = { id, origin, removed in
            if id == childID {
                XCTAssertEqual(removed, true)
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            await original?(id, origin, removed)
        }
        defer { registry.commitObserver = original }
        let service = makeManageService(window: window, callerSessionID: ownerID, sourceTabID: ownerTab)
        let receipt = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete")])
        XCTAssertTrue(window.isClosing)
        XCTAssertEqual(receipt.objectValue?["deleted_count"], .int(1))
        XCTAssertEqual(receipt.objectValue?["failed_count"], .int(0))
        let after = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
        let readback = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(after).document.documentBytes)
        let retainedTab = try XCTUnwrap(readback.composeTabs.first { $0.id == child.tabID })
        XCTAssertNil(retainedTab.activeAgentSessionID)
        XCTAssertEqual(readback.composeTabs.first(where: { $0.id == ownerTab })?.activeAgentSessionID, ownerID)
        let deleted = try await AgentSessionDataService.shared.loadAgentSession(id: childID, for: workspace)
        XCTAssertNil(deleted)
    }

    func testBulkWorkspaceSettlementPublishesCarrierReplacementOnce() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let manager = window.workspaceManager
        let workspace = try XCTUnwrap(manager.activeWorkspace)
        let activeID = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
        let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
        let backgroundID = try XCTUnwrap(created?.id)
        let ids = [UUID(), UUID()]
        for (tabID, sessionID) in zip([activeID, backgroundID], ids) {
            XCTAssertTrue(manager.compareAndSetActiveAgentSessionID(
                expected: nil, replacement: sessionID, forTabID: tabID, inWorkspaceID: workspace.id
            ))
        }
        let rebuilds = manager.test_sessionCarrierIndexRebuildCount
        var bindingPublications: [Int] = []
        let observer = manager.events.workspacesChanges.dropFirst().sink { workspaces in
            guard let value = workspaces.first(where: { $0.id == workspace.id }) else { return }
            bindingPublications.append(value.composeTabs.compactMap(\.activeAgentSessionID).filter(ids.contains).count)
        }
        defer { observer.cancel() }
        let failures = await manager.settleDeletedAgentSessionReferences(Set(ids), workspaceID: workspace.id)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(bindingPublications, [0])
        XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds, "bulk replacement must avoid a full catalog rebuild")
    }

    func testIdentityFencedStashExcludesRestoredTabFromDidRemoveListeners() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let prompt = window.promptManager
        let created = await prompt.createBackgroundComposeTab(strategy: .blank)
        let tabID = try XCTUnwrap(created?.id)
        let willClose = prompt.addComposeTabsWillCloseListener { @MainActor ids, _ in
            guard ids.contains(tabID) else { return }
            XCTAssertTrue(PromptViewModel.permitsPostStashCleanup(tabID: tabID))
            let restored = await prompt.restoreStashedComposeTab(containingTabID: tabID)
            XCTAssertEqual(restored?.id, tabID)
            XCTAssertFalse(PromptViewModel.permitsPostStashCleanup(tabID: tabID))
        }
        let didRemove = prompt.addComposeTabsDidRemoveListener { ids, _, _ in
            XCTAssertFalse(ids.contains(tabID), "A restored tab must not reach deferred removal listeners")
            return []
        }
        defer {
            prompt.removeComposeTabsWillCloseListener(willClose)
            prompt.removeComposeTabsDidRemoveListener(didRemove)
        }
        _ = await prompt.stashComposeTabs(withIDs: [tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
        XCTAssertTrue(window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true)
    }

    func testCommittedStashSettlesOldRuntimeEvenIfAListenerRestoresOrDeletesIt() async throws {
        for restore in [true, false] {
            let window = try await makeWindow(waitForInitialization: true)
            defer { WindowStatesManager.shared.unregisterWindowState(window) }
            let (_, _, _, child, childID) = try await makeLoadedOwnedSubagent(in: window)
            let vm = window.agentModeViewModel
            let prompt = window.promptManager
            let context = try await vm.mcpActivateControlContext(forTabID: child.tabID, sessionID: childID, originatingConnectionID: nil)
            addTeardownBlock { await AgentRunSessionStore.cleanup(registration: context.registration) }
            var retired = false
            vm.test_providerSwitchRetirement = { old in
                XCTAssertTrue(old === child)
                retired = true
            }
            defer { vm.test_providerSwitchRetirement = nil }
            var interleaved = false
            var successor: AgentTabSession?
            let token = prompt.addComposeTabsWillCloseListener { @MainActor ids, _ in
                guard ids.contains(child.tabID), !interleaved else { return }
                interleaved = true
                XCTAssertNil(vm.sessions[child.tabID], "The old runtime must detach before any listener can re-enter")
                XCTAssertNil(child.mcpControlContext)
                if restore {
                    let tab = await prompt.restoreStashedComposeTab(containingTabID: child.tabID)
                    XCTAssertEqual(tab?.id, child.tabID)
                    successor = vm.session(for: child.tabID)
                    XCTAssertFalse(successor === child)
                } else if let stash = window.workspaceManager.activeWorkspace?.stashedTabs.first(where: { $0.tab.id == child.tabID }) {
                    _ = await prompt.deleteStashedTab(stash.id)
                } else {
                    XCTFail("The committed stash must be visible before listeners run")
                }
            }
            defer { prompt.removeComposeTabsWillCloseListener(token) }
            _ = await prompt.stashComposeTabs(withIDs: [child.tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
            XCTAssertTrue(interleaved)
            XCTAssertTrue(retired)
            XCTAssertTrue(vm.sessions[child.tabID] === successor)
            XCTAssertFalse(vm.isMCPControlled(tabID: child.tabID))
            let registration = await AgentRunSessionStore.currentRegistration(for: childID)
            XCTAssertNil(registration)
        }
    }

    func testExactStashWorktreeReleaseCannotInvalidateRestoredOwnership() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (_, _, _, child, childID) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        let prompt = window.promptManager
        let store = window.workspaceFileContextStore
        let fixture = try ReviewGitRepositoryFixture(name: #function)
        addTeardownBlock { fixture.cleanup() }
        let root = try fixture.makeRepository(named: "repo", files: ["hello.txt": "hello"])
        let fingerprint = "restored-binding"
        let original = try await store.prepareSessionWorktreeOwnership(
            ownerID: childID, bindingFingerprint: fingerprint, physicalRootPaths: [root.path]
        )
        _ = try await store.commitSessionWorktreeOwnership(original)
        addTeardownBlock { await store.releaseSessionWorktreeOwnership(ownerID: childID) }
        var resumed: WorkspaceSessionWorktreeOwnershipToken?
        vm.test_beforeExactStashWorktreeRelease = { ownerID in
            XCTAssertEqual(ownerID, childID)
            let restored = await prompt.restoreStashedComposeTab(containingTabID: child.tabID)
            XCTAssertEqual(restored?.activeAgentSessionID, childID)
            do {
                let successor = try await store.prepareSessionWorktreeOwnership(
                    ownerID: childID, bindingFingerprint: fingerprint, physicalRootPaths: [root.path]
                )
                _ = try await store.commitSessionWorktreeOwnership(successor)
                // Reuse intentionally shares the token; generation equality alone cannot fence this race.
                XCTAssertTrue(successor.reusesInstalledOwnership)
                resumed = successor.token
            } catch {
                XCTFail("Restored worktree acquisition failed: \(error)")
            }
        }
        defer { vm.test_beforeExactStashWorktreeRelease = nil }
        _ = await prompt.stashComposeTabs(withIDs: [child.tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
        XCTAssertEqual(try XCTUnwrap(resumed), original.token)
        let stillOwned = await store.sessionWorktreeOwnershipCovers(ownerID: childID, bindingFingerprint: fingerprint, physicalRootPaths: [root.path])
        XCTAssertTrue(stillOwned, "The archived runtime must not release ownership reacquired by its restored successor")
        vm.test_beforeExactStashWorktreeRelease = nil
        _ = await vm.ensureSessionReady(tabID: child.tabID)
        _ = await prompt.stashComposeTabs(withIDs: [child.tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
        let withoutRestore = await store.sessionWorktreeOwnershipCovers(ownerID: childID, bindingFingerprint: fingerprint, physicalRootPaths: [root.path])
        XCTAssertFalse(withoutRestore, "Without a successor, the old ownership must still be released")
    }

    func testExactStashCancelsItsOracleStreamWithoutCancellingSharedRetry() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let prompt = window.promptManager
        let oracle = window.oracleViewModel
        let created = await prompt.createBackgroundComposeTab(strategy: .blank)
        let tabID = try XCTUnwrap(created?.id)
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        let chat = await oracle.startNewChatSession(tabID: tabID, activateInUI: false, reuseBlankSession: false)
        let chatID = try XCTUnwrap(chat)
        let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream.stream) }
        let sent = await oracle.sendMessage("Archived Oracle stream", sessionID: chatID, overrideModel: .gpt54)
        _ = try XCTUnwrap(sent)
        try await AsyncTestWait.waitUntil("Oracle stream is active") { oracle.isSessionStreaming(chatID) }
        let retry = Task<Void, Error> { try await Task.sleep(for: .seconds(60)) }
        oracle.setOracleRetryTaskForTesting(retry)
        defer {
            retry.cancel()
            oracle.setOracleRetryTaskForTesting(nil)
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
            stream.continuation.finish()
        }
        _ = await prompt.stashComposeTabs(withIDs: [tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
        XCTAssertFalse(oracle.isSessionStreaming(chatID))
        XCTAssertFalse(retry.isCancelled)
    }

    func testScopedStashDoesNotClearSuccessorOracleStreamDuringNestedCancellation() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let prompt = window.promptManager
        let oracle = window.oracleViewModel
        let builder = window.contextBuilderAgentViewModel
        let created = await prompt.createBackgroundComposeTab(strategy: .blank)
        let tabID = try XCTUnwrap(created?.id)
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        // Bind the follow-up to a distinct compose tab to isolate the builder's nested listener.
        let chat = await oracle.startNewChatSession(reuseBlankSession: false)
        let chatID = try XCTUnwrap(chat)
        var streams: [AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = []
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            (UUID(), AsyncThrowingStream { streams.append($0) })
        }
        defer {
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
            oracle.workspaceChatSessionCancellationBeforeCleanupForTesting = nil
            for stream in streams {
                stream.finish()
            }
        }
        let sent = await oracle.sendMessage("Archived plan", sessionID: chatID, overrideModel: .gpt54)
        let oldQueryID = try XCTUnwrap(sent)
        try await AsyncTestWait.waitUntil("Original Oracle stream installed") { streams.count == 1 }
        builder.replaceSessionForTesting(tabID: tabID)
        let tab = try XCTUnwrap(builder.sessions[tabID])
        tab.isBackgroundPlanGenerating = true
        tab.followUpOracleSessionID = chatID
        var successorQueryID: UUID?
        oracle.workspaceChatSessionCancellationBeforeCleanupForTesting = { sessionID, queryID in
            guard sessionID == chatID, queryID == oldQueryID else { return }
            oracle.workspaceChatSessionCancellationBeforeCleanupForTesting = nil
            let restored = await prompt.restoreStashedComposeTab(containingTabID: tabID)
            XCTAssertEqual(restored?.id, tabID)
            builder.replaceSessionForTesting(tabID: tabID)
            successorQueryID = await oracle.sendMessage("Restored plan", sessionID: chatID, overrideModel: .gpt54)
        }
        _ = await prompt.stashComposeTabs(withIDs: [tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
        XCTAssertEqual(oracle.activeQueryId(for: chatID), try XCTUnwrap(successorQueryID))
        XCTAssertTrue(oracle.isSessionStreaming(chatID))
        XCTAssertNotNil(builder.sessions[tabID])
        XCTAssertFalse(builder.sessions[tabID] === tab)
    }

    func testExactStashPreflightNeverSavesAReplacementBinding() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let prompt = window.promptManager
        let initialTab = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let created = await prompt.createBackgroundComposeTab(strategy: .blank)
        let ordered = try [initialTab, XCTUnwrap(created?.id)].sorted { $0.uuidString < $1.uuidString }
        let vm = window.agentModeViewModel
        let first = vm.session(for: ordered[0]), second = vm.session(for: ordered[1])
        let firstID = UUID(), secondID = UUID(), replacementID = UUID()
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: firstID, on: first, updateWorkspaceMetadata: true))
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: secondID, on: second, updateWorkspaceMetadata: true))
        for runtime in [first, second] {
            runtime.recordRestorationAuthoritative(.persistedPayloadApplied)
            runtime.markCurrentBindingHydrated()
            runtime.isDirty = true
        }
        var saves: [UUID] = []
        vm.test_setAgentSessionSaver { session, _, _ in
            saves.append(session.id)
            if session.id == firstID {
                _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: replacementID, on: second, updateWorkspaceMetadata: true))
                second.recordRestorationAuthoritative(.persistedPayloadApplied)
                second.markCurrentBindingHydrated()
                second.isDirty = true
            }
            return FileManager.default.temporaryDirectory.appendingPathComponent(session.id.uuidString)
        }
        let report = await prompt.stashComposeTabs(withIDs: Set(ordered), validateBeforeRequiredSave: { true }, expandCascade: false)
        XCTAssertTrue(report.removedComposeTabIDs.isEmpty)
        XCTAssertEqual(saves, [firstID], "The first write's suspension must not authorize a different second writer")
        XCTAssertTrue(second.isDirty)
        XCTAssertEqual(second.activeAgentSessionID, replacementID)
    }

    func testExactStashPreflightStopsSavingWhenAuthorityChangesBetweenTabs() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (workspace, ownerID, _, child, _) = try await makeLoadedOwnedSubagent(in: window)
        let other = try await addLoadedOwnedSubagent(in: window, workspace: workspace, ownerID: ownerID, childID: UUID())
        let tabs = [child, other].sorted { $0.tabID.uuidString < $1.tabID.uuidString }
        tabs.forEach { $0.isDirty = true }
        var current = true
        var saves: [UUID] = []
        window.agentModeViewModel.test_setAgentSessionSaver { session, _, _ in
            saves.append(session.id)
            current = false
            return FileManager.default.temporaryDirectory.appendingPathComponent(session.id.uuidString)
        }
        let report = await window.promptManager.stashComposeTabs(
            withIDs: Set(tabs.map(\.tabID)), isMutationContextCurrent: { current },
            validateBeforeRequiredSave: { true }, expandCascade: false
        )
        XCTAssertTrue(report.removedComposeTabIDs.isEmpty)
        XCTAssertEqual(saves, try [XCTUnwrap(tabs[0].activeAgentSessionID)])
        XCTAssertTrue(tabs[1].isDirty)
    }

    func testExactStashPreflightRefusesAnInFlightWriterWithoutWaiting() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let (_, _, _, child, _) = try await makeLoadedOwnedSubagent(in: window)
        let vm = window.agentModeViewModel
        let gate = TestReleaseFence(name: "existing session write")
        vm.test_setAgentSessionSaver { session, _, _ in
            await gate.enterAndWait()
            return FileManager.default.temporaryDirectory.appendingPathComponent(session.id.uuidString)
        }
        child.isDirty = true
        let writer = Task { await vm.persistenceRuntime.saveSession(for: child.tabID) }
        defer { gate.release() }
        guard await gate.waitUntilEntered() else { return }
        var report: PromptViewModel.ComposeTabMutationReport?
        let archive = Task {
            report = await window.promptManager.stashComposeTabs(withIDs: [child.tabID], validateBeforeRequiredSave: { true }, expandCascade: false)
        }
        try await AsyncTestWait.waitUntil("stash refusal without waiting for the writer") { await MainActor.run { report != nil } }
        XCTAssertTrue(try XCTUnwrap(report).removedComposeTabIDs.isEmpty)
        gate.release()
        _ = await writer.value
        await archive.value
    }

    func testStashRefusesAuthorityBeforeRequiredSaveWithoutRemovingTab() async throws {
        let window = try await makeWindow(waitForInitialization: true)
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let tabID = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
        var validationRan = false
        let report = await window.promptManager.stashComposeTabs(
            withIDs: [tabID],
            validateBeforeRequiredSave: {
                validationRan = true
                return false
            },
            expandCascade: false
        )
        XCTAssertTrue(validationRan)
        XCTAssertTrue(report.removedComposeTabIDs.isEmpty)
        let current = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        XCTAssertTrue(current.composeTabs.contains { $0.id == tabID })
        XCTAssertFalse(current.stashedTabs.contains { $0.tab.id == tabID })
    }

    func testCleanupSubagentsRejectsMissingRouteAndInvalidArguments() async throws {
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        for purpose: MCPRunPurpose? in [nil, .agentModeRun] {
            let service = makeManageService(window: window, callerSessionID: nil, runPurpose: purpose)
            do {
                _ = try await service.execute(args: ["op": .string("cleanup_subagents"), "action": .string("delete")])
                XCTFail("Unrouted clients cannot clean up subagents")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("active routed Agent Mode session"))
            }
        }
        let service = makeManageService(window: window, callerSessionID: UUID())
        for extra: [String: Value] in [
            [:],
            ["action": .string("purge")],
            ["action": .string("delete"), "limit": .int(0)],
            ["action": .string("archive"), "limit": .int(257)],
            ["action": .string("delete"), "session_id": .string(UUID().uuidString)]
        ] {
            do {
                _ = try await service.execute(args: extra.merging(["op": .string("cleanup_subagents")]) { left, _ in left })
                XCTFail("Invalid input must fail before mutation")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("accepts only limit"))
            }
        }
    }

    func testCleanupSubagentsMCPTextReceiptPreservesOutcomeAndRetryCounts() throws {
        let receipt: Value = .object([
            "deleted_count": .int(0), "archived_count": .int(2), "skipped_active_count": .int(1),
            "already_archived_count": .int(1), "no_tab_count": .int(1), "failed_count": .int(1),
            "remaining_count": .int(4), "stopped_early": .bool(true)
        ])
        let content = ToolOutputFormatter.buildContentBlocks(
            toolName: MCPWindowToolName.agentManage,
            args: ["op": .string("cleanup_subagents"), "action": .string("archive")],
            result: receipt, emitResources: false
        )
        guard case let .text(text, _, _) = try XCTUnwrap(content.first) else {
            return XCTFail("Expected the cleanup receipt in the MCP text result.")
        }
        let json = text.split(separator: "\n").dropFirst().dropLast().joined(separator: "\n")
        XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(json.utf8)), receipt)
    }

    func testCleanupFullAccessDeletesNonMCPOriginsAndReportsMixedDiagnostics() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let lane = UUID(), fork = UUID(), absent = UUID(), active = UUID(), broken = UUID()
        let deleted = DeletionRecorder()
        let service = cleanupService(window: window, deleted: deleted, metadata: { id in
            if id == absent { return nil }
            if id == broken { throw CocoaError(.fileReadCorruptFile) }
            return self.makeMeta(
                id: id,
                parentSessionID: nil,
                isMCPOriginated: false,
                lastRunState: id == active ? .running : .completed
            )
        })
        let value = try await service.execute(args: cleanupArgs([lane, fork, absent, active, broken]))
        let result = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(Set(deleted.sessionIDs), Set([lane, fork]))
        XCTAssertEqual(result["result"], .string("partial"))
        let skipped = try XCTUnwrap(result["skipped_sessions"]?.arrayValue)
        XCTAssertEqual(skipped.count, 3)
        for item in skipped {
            assertCleanupDiagnostic(item)
        }
        let text = ToolOutputFormatter.formatAgentManage(args: cleanupArgs([]), value: value).compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined(separator: "\n")
        XCTAssertTrue(text.contains(active.uuidString))
        XCTAssertTrue(text.contains("skipped_active"))
        XCTAssertTrue(text.contains("Next"))
        // Successful deletions are listed by ID too, not only counted.
        XCTAssertTrue(text.contains(lane.uuidString) && text.contains(fork.uuidString), text)
        XCTAssertTrue(text.contains("deleted"))
        for id in [absent, active, broken] {
            XCTAssertTrue(text.contains(id.uuidString), "skipped \(id) must be listed")
        }
    }

    func testCleanupRechecksModeAndCallerAfterResolutionBeforeDeletion() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        for changeCaller in [false, true] {
            var enabled = true
            var caller = callerSessionID
            OverseerGlobalAutoApprove.isEnabled = { enabled }
            let target = UUID(), deleted = DeletionRecorder()
            let service = cleanupService(window: window, deleted: deleted, caller: { caller }, metadata: { id in
                self.makeMeta(id: id, parentSessionID: nil, isMCPOriginated: false)
            }, load: {
                if changeCaller { caller = UUID() } else { enabled = false }
            })
            let result = try await service.execute(args: cleanupArgs([target]))
            XCTAssertTrue(deleted.sessionIDs.isEmpty)
            XCTAssertEqual(result.objectValue?["result"], .string("not_applied"))
            for item in result.objectValue?["skipped_sessions"]?.arrayValue ?? [] {
                assertCleanupDiagnostic(item)
            }
        }
    }

    func testCleanupCommitFenceRevalidatesCallerAndModeWhileDeletionIsParked() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        for change in ["none", "mode_off", "caller_changed"] {
            var enabled = true
            var caller = callerSessionID
            OverseerGlobalAutoApprove.isEnabled = { enabled }
            let target = UUID(), deleted = DeletionRecorder()
            let service = cleanupService(window: window, deleted: deleted, caller: { caller }, metadata: { id in
                self.makeMeta(id: id, parentSessionID: nil, isMCPOriginated: false)
            }, atStorageCommit: {
                switch change {
                case "mode_off": enabled = false
                case "caller_changed": caller = UUID()
                default: break
                }
            })
            let result = try await service.execute(args: cleanupArgs([target]))
            if change == "none" {
                XCTAssertEqual(deleted.sessionIDs, [target], "unchanged authority deletes")
            } else {
                XCTAssertTrue(deleted.sessionIDs.isEmpty, "\(change): authority that ended at commit deletes nothing")
                let skipped = result.objectValue?["skipped_sessions"]?.arrayValue ?? []
                XCTAssertEqual(skipped.first?.objectValue?["reason"], .string("authority_changed_before_commit"), change)
            }
        }
    }

    func testCleanupOffRefusesExplicitlyAndCancellationHasActionableItems() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        OverseerGlobalAutoApprove.isEnabled = { false }
        let target = UUID(), deleted = DeletionRecorder()
        let service = cleanupService(window: window, deleted: deleted, metadata: { self.makeMeta(id: $0, parentSessionID: nil) })
        let denied = try await service.execute(args: cleanupArgs([target]))
        XCTAssertEqual(denied.objectValue?["code"], .string("human_only_operation"))
        XCTAssertEqual(denied.objectValue?["retryable"], .bool(false))
        XCTAssertTrue(deleted.sessionIDs.isEmpty)
        OverseerGlobalAutoApprove.isEnabled = { true }
        let cancelled = cleanupService(window: window, deleted: deleted, metadata: { self.makeMeta(id: $0, parentSessionID: nil) }, cancellation: { throw CancellationError() })
        let result = try await cancelled.execute(args: cleanupArgs([target, UUID()]))
        XCTAssertEqual(result.objectValue?["result"], .string("not_applied"))
        let items = try XCTUnwrap(result.objectValue?["unprocessed_sessions"]?.arrayValue)
        XCTAssertEqual(items.count, 2)
        for item in items {
            assertCleanupDiagnostic(item)
        }
        let text = ToolOutputFormatter.formatAgentManage(args: cleanupArgs([]), value: result).compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined(separator: "\n")
        XCTAssertTrue(text.contains(target.uuidString))
        XCTAssertTrue(text.contains("cancelled_before_processing"))
    }

    func testCleanupAllFailedAbsentAndPostDurableFailureReceipts() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let target = UUID(), deleted = DeletionRecorder()
        let failed = cleanupService(window: window, deleted: deleted, metadata: { _ in throw CocoaError(.fileReadCorruptFile) })
        let failure = try await failed.execute(args: cleanupArgs([target]))
        XCTAssertEqual(failure.objectValue?["result"], .string("not_applied"))
        XCTAssertEqual(failure.objectValue?["retry_session_ids"], .array([]))
        for item in failure.objectValue?["skipped_sessions"]?.arrayValue ?? [] {
            assertCleanupDiagnostic(item)
        }
        let absent = cleanupService(window: window, deleted: deleted, metadata: { _ in nil })
        let absentResult = try await absent.execute(args: cleanupArgs([target]))
        XCTAssertEqual(absentResult.objectValue?["result"], .string("not_applied"))
        XCTAssertEqual(absentResult.objectValue?["status"], .string("completed"))
        let postCommit = cleanupService(window: window, deleted: deleted, metadata: {
            self.makeMeta(id: $0, parentSessionID: nil)
        }, cancellation: {
            if !deleted.sessionIDs.isEmpty { throw CocoaError(.fileWriteUnknown) }
        })
        let committed = try await postCommit.execute(args: cleanupArgs([target]))
        XCTAssertEqual(committed.objectValue?["result"], .string("partial"))
        XCTAssertEqual(committed.objectValue?["deleted_count"], .int(1))
        XCTAssertEqual(committed.objectValue?["retry_session_ids"], .array([]))
        let receipt = try XCTUnwrap(committed.objectValue?["deleted_sessions"]?.arrayValue?.first)
        XCTAssertEqual(receipt.objectValue?["durable"], .bool(true))
        XCTAssertEqual(receipt.objectValue?["retryable"], .bool(false))
        assertCleanupDiagnostic(receipt)
    }

    func testCleanupFinalFenceRejectsNewActivityAndReboundTab() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let tab = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let vm = window.agentModeViewModel
        let session = vm.session(for: tab)
        session.hasLoadedPersistedState = true
        for rebind in [false, true] {
            let target = UUID(), deleted = DeletionRecorder()
            session.runState = .idle
            _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: target, on: session, updateWorkspaceMetadata: true))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            var callerReads = 0
            let service = cleanupService(window: window, deleted: deleted, caller: {
                callerReads += 1
                if callerReads == 4 {
                    if rebind {
                        _ = vm.test_installPersistentSessionBinding(sessionID: self.callerSessionID, on: session, updateWorkspaceMetadata: true)
                    } else { session.runState = .running }
                }
                return self.callerSessionID
            }, metadata: { _ in nil })
            let result = try await service.execute(args: cleanupArgs([target]))
            XCTAssertTrue(deleted.sessionIDs.isEmpty)
            XCTAssertEqual(result.objectValue?["result"], .string("not_applied"))
            let receipt = try XCTUnwrap(result.objectValue?["skipped_sessions"]?.arrayValue?.first)
            XCTAssertEqual(receipt.objectValue?["code"], .string(rebind ? "target_binding_changed" : "skipped_active"))
        }
        session.runState = .idle
    }

    func testCleanupSelfTargetDoesNotMislabelOtherBatchItemsAndRequiresRoutedConnection() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        let window = try await makeWindow()
        defer { WindowStatesManager.shared.unregisterWindowState(window) }
        let other = UUID(), deleted = DeletionRecorder()
        let service = cleanupService(window: window, deleted: deleted, metadata: { _ in nil })
        let result = try await service.execute(args: cleanupArgs([other, callerSessionID]))
        let items = try XCTUnwrap(result.objectValue?["skipped_sessions"]?.arrayValue)
        XCTAssertEqual(items[0].objectValue?["code"], .string("batch_preflight_not_applied"))
        XCTAssertEqual(items[1].objectValue?["code"], .string("self_target"))
        let unidentified = cleanupService(window: window, deleted: deleted, connectionID: nil, metadata: { _ in nil })
        let refused = try await unidentified.execute(args: cleanupArgs([other]))
        XCTAssertEqual(refused.objectValue?["code"], .string("caller_routing_unresolved"))
        XCTAssertTrue(deleted.sessionIDs.isEmpty)
    }

    private func assertHumanOnlyCleanupDenial(_ operation: () async throws -> Value) async {
        do {
            let result = try await operation()
            XCTAssertEqual(result.objectValue?["result"], .string("not_applied"))
            XCTAssertEqual(result.objectValue?["code"], .string("human_only_operation"))
        } catch { XCTFail("Expected an actionable human-only receipt, got \(error)") }
    }

    private func cleanupArgs(_ ids: [UUID]) -> [String: Value] {
        ["op": .string("cleanup_sessions"), "session_ids": .array(ids.map { .string($0.uuidString) })]
    }

    private func assertCleanupDiagnostic(_ value: Value, file: StaticString = #filePath, line: UInt = #line) {
        for key in ["session_id", "code", "subreason", "detail", "next_step", "retryable"] {
            XCTAssertNotNil(value.objectValue?[key], key, file: file, line: line)
        }
    }

    private func cleanupService(
        window: WindowState, deleted: DeletionRecorder,
        caller: (() -> UUID)? = nil,
        connectionID: UUID? = UUID(),
        metadata: @escaping (UUID) throws -> AgentSessionMeta?,
        load: @escaping () -> Void = {},
        cancellation: @escaping () throws -> Void = {},
        atStorageCommit: @escaping @MainActor () -> Void = {}
    ) -> AgentManageMCPToolService {
        AgentManageMCPToolService(
            toolName: MCPWindowToolName.agentManage,
            captureRequestMetadata: { .init(connectionID: connectionID, clientName: "cleanup-regression", windowID: window.windowID, runPurpose: .agentModeRun) },
            requireTargetWindow: { window }, resolveSpawnSourceTabID: { _ in nil },
            resolveSpawnParentSessionID: { _, _ in caller?() ?? self.callerSessionID },
            bindCurrentRequestToTab: { _, _ in },
            cleanupDependencies: .init(
                loadPersistedMetadata: { id, _ in try metadata(id) },
                loadPersistedSession: { _, _ in load()
                    return nil
                },
                deleteOpenSession: { vm, tab, _ in
                    if let id = vm.sessions[tab]?.activeAgentSessionID { deleted.sessionIDs.append(id) }
                    return nil
                },
                deletePersistedSession: { id, _ in
                    // Mirror AgentSessionDataService: authority can change while deletion is parked,
                    // and the caller-supplied fence is evaluated at the commit point.
                    atStorageCommit()
                    if let fence = AgentSessionDataService.destructiveCommitFence.get(), await !fence() {
                        throw AgentSessionDestructiveCommitRefused()
                    }
                    deleted.sessionIDs.append(id)
                },
                finalizePersistedReferences: { _, _, _ in 0 }, checkCancellation: cancellation
            )
        )
    }

    private final class DeletionRecorder {
        var sessionIDs: [UUID] = []
    }

    private func assertUniformDenial(
        reference: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Value
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected an authorization denial for \(reference)", file: file, line: line)
        } catch {
            let message = "\(error)"
            XCTAssertTrue(
                message.contains("is not available to this caller's scope"),
                "Denial must be indistinguishable from a missing session; got: \(message)",
                file: file,
                line: line
            )
        }
    }

    private func sessionIDs(in value: Value) throws -> [String] {
        let sessions = try XCTUnwrap(value.objectValue?["sessions"]?.arrayValue)
        return sessions.compactMap { $0.objectValue?["session_id"]?.stringValue }.sorted()
    }

    private func makeRunService(
        window: WindowState,
        callerSessionID: UUID?,
        runPurpose: MCPRunPurpose? = .agentModeRun,
        connectionID: UUID? = nil
    ) -> AgentRunMCPToolService {
        var service = AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: connectionID,
                    clientName: "agent-session-authorization-tests",
                    windowID: window.windowID,
                    runPurpose: runPurpose
                )
            },
            requireTargetWindow: { window },
            resolveRequestedTabID: { _ in nil },
            resolveSpawnParentSourceTabID: { _ in nil },
            resolveSpawnParentSessionID: { _, _ in callerSessionID },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { _, _, _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("startRun is not used by authorization tests")
            }
        )
        service.testAgentModeViewModel = window.agentModeViewModel
        return service
    }

    private func makeManageService(
        window: WindowState,
        callerSessionID: UUID?,
        runPurpose: MCPRunPurpose? = .agentModeRun,
        metadataByID: [UUID: AgentSessionMeta] = [:],
        deleted: DeletionRecorder = DeletionRecorder(),
        sourceTabID: UUID? = nil
    ) -> AgentManageMCPToolService {
        AgentManageMCPToolService(
            toolName: MCPWindowToolName.agentManage,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: nil,
                    clientName: "agent-session-authorization-tests",
                    windowID: window.windowID,
                    runPurpose: runPurpose
                )
            },
            requireTargetWindow: { window },
            resolveSpawnSourceTabID: { _ in sourceTabID },
            resolveSpawnParentSessionID: { _, _ in callerSessionID },
            bindCurrentRequestToTab: { _, _ in },
            cleanupDependencies: AgentManageMCPToolService.CleanupDependencies(
                loadPersistedMetadata: { sessionID, _ in metadataByID[sessionID] },
                loadPersistedSession: { _, _ in nil },
                deleteOpenSession: { _, _, _ in nil },
                deletePersistedSession: { sessionID, _ in deleted.sessionIDs.append(sessionID) },
                finalizePersistedReferences: { _, _, _ in 0 },
                checkCancellation: {}
            )
        )
    }

    private func makeMeta(
        id: UUID, parentSessionID: UUID?, isMCPOriginated: Bool = true,
        lastRunState: AgentSessionRunState = .completed
    ) -> AgentSessionMeta {
        AgentSessionMeta(
            id: id,
            composeTabID: nil,
            name: "Session \(id.uuidString.prefix(8))",
            lastModified: Date(timeIntervalSinceReferenceDate: 1),
            itemCount: 0,
            agentKind: AgentProviderKind.codexExec.rawValue,
            agentModel: "codex",
            lastRunState: lastRunState.rawValue,
            acpModelParameterSelections: [],
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: nil,
            isMCPOriginated: isMCPOriginated,
            worktreeBindingSummaries: [],
            activeWorktreeMergeSummaries: []
        )
    }

    private func persistSession(
        id: UUID,
        workspace: WorkspaceModel,
        parentSessionID: UUID?
    ) async throws {
        let session = AgentSession(
            id: id,
            workspaceID: workspace.id,
            name: "Session \(id.uuidString.prefix(8))",
            savedAt: Date(timeIntervalSinceReferenceDate: 42),
            itemCount: 0,
            agentKind: AgentProviderKind.codexExec.rawValue,
            lastRunState: AgentSessionRunState.completed.rawValue,
            autoEditEnabled: true,
            parentSessionID: parentSessionID,
            isMCPOriginated: true
        )
        try await AgentSessionDataService.shared.saveAgentSession(
            session,
            for: workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: 0
        )
    }

    private func makeWindow(waitForInitialization: Bool = false) async throws -> WindowState {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        if waitForInitialization {
            // Establish the witness only after launch restoration can no longer switch its workspace.
            await window.workspaceManager.awaitInitialized()
        }

        let workspace = window.workspaceManager.createWorkspace(
            name: "Agent Session Authorization \(UUID().uuidString.prefix(8))",
            repoPaths: [FileManager.default.currentDirectoryPath],
            ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(
            to: workspace,
            saveState: false,
            reason: "agentSessionTargetOperationAuthorizationTests"
        )
        let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        return window
    }
}

// MARK: - DelegationMembershipCensusTests regressions

@MainActor
final class DelegationMembershipCensusTests: XCTestCase {
    func testUsageAndMembersEachReadOneCensusWithoutPerMemberSourceResolution() {
        let root = UUID(), workspace = UUID()
        let rows = [row(root, workspace: workspace)] + (0 ..< 1500).map { index in
            row(
                UUID(),
                workspace: workspace,
                parent: root,
                live: index.isMultiple(of: 2),
                worktrees: index.isMultiple(of: 3) ? ["shared"] : []
            )
        }
        let source = CountingSource(rows)
        var projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        projector.ownedUnreleasedWorktreeIDs = { members in
            XCTAssertEqual(members, Set(rows.map(\.sessionID)))
            return ["shared", "owned-unbound"]
        }
        let scope = grant(.tree(rootSessionID: root), grantee: root)
        let usage = projector.usage(of: scope, spawnParentSessionID: rows.last?.sessionID)
        XCTAssertEqual(usage.liveSessionCount, 751)
        XCTAssertEqual(usage.worktreeCount, 2)
        XCTAssertEqual(usage.spawnParentDepth, 1)
        XCTAssertEqual(source.censusReads, 1)
        XCTAssertEqual(source.individualReads, 0)
        XCTAssertEqual(Set(projector.members(of: scope)), Set(rows.map(\.sessionID)))
        XCTAssertEqual(source.censusReads, 2)
        XCTAssertEqual(source.individualReads, 0)

        // A later synchronous call must see changed ownership/liveness, not a cached census.
        source.rows = [row(root, workspace: workspace, live: false)]
        projector.ownedUnreleasedWorktreeIDs = { _ in [] }
        XCTAssertEqual(projector.usage(of: scope, spawnParentSessionID: nil).liveSessionCount, 0)
        XCTAssertEqual(source.censusReads, 3)
    }

    func testPointAuthorizationReadsOnlyTargetsAndRechecksOwnershipOnEachCall() throws {
        let caller = UUID(), target = UUID(), workspace = UUID(), otherWorkspace = UUID()
        let source = CountingSource([row(target, workspace: workspace, live: true)])
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let pending = try scopes.requestScope(
            requesterSessionID: caller, requesterTabID: nil, kind: .workspace(workspaceID: workspace),
            capabilities: [.observe, .organize], guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        let scope = try scopes.approve(requestID: pending.id).get()
        let core = AgentSessionAdministrationCore(scopes: scopes, projector: projector)
        let request = AgentSessionAdministrationRequest(
            operation: .adminRename, caller: .agentSession(caller), scopeID: scope.id,
            targetSessionIDs: [target], arguments: ["name": .string("Renamed")]
        )
        for unrelatedCount in [0, 1500] {
            source.rows = [row(target, workspace: workspace, live: true)]
                + (0 ..< unrelatedCount).map { _ in row(UUID(), workspace: otherWorkspace) }
            source.resetCounts()
            guard case let .authorized(batch) = core.authorize(request) else {
                return XCTFail("The explicit workspace member should be authorized")
            }
            XCTAssertEqual(batch.admittedSessionIDs, [target])
            XCTAssertEqual(source.censusReads, 0)
            XCTAssertEqual(source.individualReads, 1)
        }
        source.rows = [row(target, workspace: otherWorkspace, live: true)]
        source.resetCounts()
        guard case .denied = core.authorize(request) else {
            return XCTFail("Fresh ownership must refuse a target moved outside the scope")
        }
        XCTAssertEqual(source.censusReads, 0)
        XCTAssertEqual(source.individualReads, 1)
    }

    func testCensusMembershipMatchesIndividualProofsForCyclesMissingParentsAndDepthLimit() {
        let root = UUID(), workspace = UUID(), cycleA = UUID(), cycleB = UUID()
        var rows = [
            row(root, workspace: workspace),
            row(cycleA, workspace: workspace, parent: cycleB),
            row(cycleB, workspace: workspace, parent: cycleA),
            row(UUID(), workspace: workspace, parent: UUID())
        ]
        var parent = root
        for _ in 0 ..< 260 {
            let id = UUID()
            rows.append(row(id, workspace: workspace, parent: parent))
            parent = id
        }
        let source = CountingSource(rows)
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let kinds: [DomainDelegationScopeKind] = [.tree(rootSessionID: root), .workspace(workspaceID: workspace), .allSessions]
        for kind in kinds {
            let scope = grant(kind, grantee: root)
            let individual = rows.filter { projector.membershipProof(for: $0.sessionID, in: scope) != nil }.map(\.sessionID)
            source.resetCounts()
            let members = projector.members(of: scope)
            XCTAssertEqual(Set(members), Set(individual))
            XCTAssertEqual(members.count, individual.count, "Census membership must not duplicate a session")
            XCTAssertEqual(source.censusReads, 1)
            XCTAssertEqual(source.individualReads, 0)
            let usage = projector.usage(of: scope, spawnParentSessionID: parent)
            XCTAssertEqual(usage.liveSessionCount, individual.count)
            XCTAssertEqual(source.censusReads, 2)
            XCTAssertEqual(source.individualReads, 0)
            if case .tree = kind {
                XCTAssertNil(usage.spawnParentDepth)
                XCTAssertFalse(individual.contains(cycleA))
                XCTAssertFalse(individual.contains(parent))
            }
        }
    }

    func testBatchLiveStateMatchesSingleResolutionAndSeesSameTurnAmbiguity() throws {
        let viewModel = AgentModeViewModel(
            testWindowID: -992, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Census tests must not start providers")
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let idleID = UUID(), runningID = UUID(), ambiguousID = UUID(), missingID = UUID()
        for (index, state) in [(idleID, false), (runningID, true), (ambiguousID, false), (ambiguousID, false)].enumerated() {
            let (id, active) = state
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            viewModel.test_installLiveSession(session)
            try installCensusBinding(id, on: session, in: viewModel, conflicting: index == 3)
            if active { session.runState = .running }
        }
        let ids: Set = [idleID, runningID, ambiguousID, missingID]
        var individual: [UUID: AgentModeViewModel.AuthoritativeLiveSessionState] = [:]
        for id in ids {
            do {
                let session = try viewModel.authoritativeLiveSession(for: id)
                individual[id] = session.map { $0.runState.isActive ? .running : .idle } ?? .notFound
            } catch {
                individual[id] = .ambiguous
            }
        }
        viewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        XCTAssertEqual(viewModel.authoritativeLiveSessionStates(for: ids), individual)
        XCTAssertEqual(individual[ambiguousID], .ambiguous)
        XCTAssertEqual(viewModel.test_persistentBindingResolutionBuildCount, 1)
        let secondIdle = AgentModeViewModel.TabSession(tabID: UUID())
        viewModel.test_installLiveSession(secondIdle)
        try installCensusBinding(idleID, on: secondIdle, in: viewModel, conflicting: true)
        XCTAssertEqual(viewModel.authoritativeLiveSessionStates(for: ids)[idleID], .ambiguous)
        XCTAssertEqual(viewModel.test_persistentBindingResolutionBuildCount, 2)
        XCTAssertTrue(viewModel.authoritativeLiveSessionStates(for: []).isEmpty)
        XCTAssertEqual(viewModel.test_persistentBindingResolutionBuildCount, 2)
    }

    func testProductionCensusRetainsConservativeAccountingWithoutGrantingAmbiguousAuthority() async throws {
        let first = WindowState(), second = WindowState()
        addTeardownBlock { @MainActor in
            await first.tearDown()
            await second.tearDown()
        }
        await first.workspaceManager.awaitInitialized()
        await second.workspaceManager.awaitInitialized()
        let ownerWorkspace = WorkspaceModel(name: "Index owner", repoPaths: [], ephemeralFlag: true)
        let ambiguousID = UUID(), runningID = UUID(), idleID = UUID(), absentID = UUID(), replicaID = UUID()
        let ids = [ambiguousID, runningID, idleID, absentID, replicaID] + (0 ..< 1500).map { _ in UUID() }
        installIndex(ids, workspace: ownerWorkspace, on: first)
        second.agentModeViewModel.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("point-index-\(UUID()).json")
        }
        second.workspaceManager.workspaces = [ownerWorkspace]
        second.workspaceManager.activeWorkspace = ownerWorkspace
        second.promptManager.loadComposeTabsFromWorkspace(ownerWorkspace)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: ownerWorkspace.id, activationEpoch: 1)
        second.agentModeViewModel.test_installSessionIndexSnapshot(
            first.agentModeViewModel.sessionIndex.filter { [ambiguousID, runningID, replicaID].contains($0.key) },
            owner: owner, latestOwner: owner, activeWorkspace: ownerWorkspace
        )
        for id in [ambiguousID, runningID] {
            for index in 0 ..< 2 {
                let session = AgentModeViewModel.TabSession(tabID: UUID())
                first.agentModeViewModel.test_installLiveSession(session)
                try installCensusBinding(id, on: session, in: first.agentModeViewModel, conflicting: index == 1)
            }
        }
        let running = AgentModeViewModel.TabSession(tabID: UUID())
        second.agentModeViewModel.test_installLiveSession(running)
        try installCensusBinding(runningID, on: running, in: second.agentModeViewModel, conflicting: true)
        running.runState = .running
        let idle = AgentModeViewModel.TabSession(tabID: UUID())
        second.agentModeViewModel.test_installLiveSession(idle)
        _ = try XCTUnwrap(second.agentModeViewModel.test_installPersistentSessionBinding(sessionID: idleID, on: idle))
        let source = OpenWindowsDelegationProvenanceSource(windows: { [first, second] })
        XCTAssertNil(source.provenance(for: ambiguousID), "A resource claim is not an authority proof")
        XCTAssertNil(source.provenance(for: runningID), "Running must not make conflicting identities actionable")
        XCTAssertEqual(source.provenance(for: replicaID)?.workspaceID, ownerWorkspace.id)
        first.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        second.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        let census = source.allKnownSessions()
        let accounting = Dictionary(uniqueKeysWithValues: census.map { ($0.sessionID, $0) })
        XCTAssertEqual(census.count, ids.count, "Agreeing metadata replicas count once without losing conflicted resources")
        XCTAssertEqual(accounting[ambiguousID]?.workspaceID, ownerWorkspace.id)
        XCTAssertEqual(accounting[ambiguousID]?.runState, .unknown)
        XCTAssertEqual(accounting[ambiguousID]?.isLive, true)
        XCTAssertEqual(accounting[runningID]?.runState, .running, "Running beats ambiguity for conservative accounting")
        XCTAssertEqual(accounting[idleID]?.runState, .idle)
        XCTAssertEqual(accounting[idleID]?.isLive, true)
        XCTAssertEqual(accounting[absentID]?.isLive, false)
        XCTAssertEqual(first.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)
        XCTAssertEqual(second.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)

        var projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        projector.ownedUnreleasedWorktreeIDs = { members in
            XCTAssertTrue(members.isSuperset(of: [ambiguousID, runningID]))
            return ["owned-by-ambiguous-session"]
        }
        let accountingScope = grant(.workspace(workspaceID: ownerWorkspace.id), grantee: UUID())
        let usage = projector.usage(of: accountingScope, spawnParentSessionID: nil)
        XCTAssertEqual(usage.liveSessionCount, 3, "Ambiguous runtime claims must not release occupied capacity")
        XCTAssertEqual(usage.worktreeCount, 1)
        let evidence = try XCTUnwrap(projector.usageEvidence(of: accountingScope, spawnParentSessionID: nil))
        XCTAssertEqual(evidence.liveSessionCount, usage.liveSessionCount)
        XCTAssertEqual(evidence.worktreeCount, usage.worktreeCount)

        // A displaced index must contribute nothing, even if it still physically holds rows.
        first.agentModeViewModel.test_installSessionIndexSnapshot(
            first.agentModeViewModel.sessionIndex, owner: owner,
            latestOwner: .init(workspaceID: UUID(), activationEpoch: 2), activeWorkspace: ownerWorkspace
        )
        XCTAssertEqual(Set(source.allKnownSessions().map(\.sessionID)), [ambiguousID, runningID, replicaID])
        XCTAssertNil(source.provenance(for: ambiguousID), "Displacing one metadata owner does not erase its raw runtime claims")
        XCTAssertEqual(source.provenance(for: replicaID)?.workspaceID, ownerWorkspace.id)
    }

    func testProductionMembershipReadsPlacementWithoutBuildingLivenessAndRemainsFresh() async throws {
        let window = WindowState()
        addTeardownBlock { @MainActor in await window.tearDown() }
        await window.workspaceManager.awaitInitialized()
        let workspace = WorkspaceModel(name: "Placement only", repoPaths: [], ephemeralFlag: true)
        let root = UUID(), middle = UUID(), child = UUID()
        installIndex([root, middle, child], workspace: workspace, on: window)
        var entries = window.agentModeViewModel.sessionIndex
        entries[middle]?.parentSessionID = root
        entries[child]?.parentSessionID = middle
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        window.agentModeViewModel.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let session = try AgentModeViewModel.TabSession(tabID: XCTUnwrap(entries[child]?.tabID))
        window.agentModeViewModel.test_installLiveSession(session)
        _ = try XCTUnwrap(window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: child, on: session))
        session.runState = .running
        let projector = SpawnProvenanceDelegationMembershipProjector(source: OpenWindowsDelegationProvenanceSource(windows: { [window] }))
        let scope = grant(.tree(rootSessionID: root), grantee: root)
        window.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        XCTAssertEqual(projector.membershipProof(for: child, in: scope)?.basis, .treePath([child, middle, root]))
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 0, "Placement walks must not census liveness for each ancestor")
        XCTAssertEqual(projector.targetState(for: child), .running, "State-dependent authority still resolves real liveness")
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)
        entries[child]?.organizationalParentID = UUID()
        window.agentModeViewModel.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
        XCTAssertNil(projector.membershipProof(for: child, in: scope), "A same-turn reparent cannot ride the preceding placement proof")
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)
        window.agentModeViewModel.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: .init(workspaceID: UUID(), activationEpoch: 2), activeWorkspace: workspace)
        XCTAssertNil(projector.membershipProof(for: child, in: grant(.workspace(workspaceID: workspace.id), grantee: root)), "Stale-owner indexes remain unavailable")
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)
    }

    func testBatchAuthorizationUsesOneFreshCensusAndSameTurnAmbiguityTightensSpawnGuardrail() async throws {
        let window = WindowState()
        addTeardownBlock { @MainActor in await window.tearDown() }
        await window.workspaceManager.awaitInitialized()
        let workspace = WorkspaceModel(name: "Authorization census", repoPaths: [], ephemeralFlag: true)
        let callerID = UUID(), targetID = UUID(), conflictID = UUID()
        let ids = [callerID, targetID, conflictID] + (0 ..< 253).map { _ in UUID() }
        installIndex(ids, workspace: workspace, on: window)
        let source = OpenWindowsDelegationProvenanceSource(windows: { [window] })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let requested = try scopes.requestScope(
            requesterSessionID: callerID, requesterTabID: nil, kind: .workspace(workspaceID: workspace.id),
            capabilities: [.observe, .organize, .spawn],
            guardrails: .init(maxLiveSessions: 1, bulkConfirmationThreshold: 1000),
            reason: nil, idempotencyKey: nil
        ).get()
        XCTAssertEqual(
            requested.guardrails.bulkConfirmationThreshold,
            25,
            "An agent cannot loosen the default bulk-card threshold in its request"
        )
        // This fixture measures authorization census work, not the bulk-card workflow. Only the
        // user's approval may permit this 256-item reversible batch without a separate card.
        let scope = try scopes.approve(
            requestID: requested.id,
            guardrails: .init(maxLiveSessions: 1, bulkConfirmationThreshold: 1000)
        ).get()
        XCTAssertEqual(scope.grant.guardrails.bulkConfirmationThreshold, 1000)
        let core = AgentSessionAdministrationCore(scopes: scopes, projector: projector)
        window.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        guard case .authorized = core.authorize(.init(
            operation: .adminInventory, caller: .agentSession(callerID), scopeID: scope.id
        )) else { return XCTFail("Scope-only inventory authorization should not need a session census") }
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 0)
        let rename = core.authorize(.init(
            operation: .adminRename, caller: .agentSession(callerID), scopeID: scope.id,
            targetSessionIDs: ids, arguments: ["name": .string("Batch")]
        ))
        guard case let .authorized(batch) = rename else {
            return XCTFail("Every indexed workspace member should be authorized; got \(String(describing: rename))")
        }
        XCTAssertEqual(Set(batch.admittedSessionIDs), Set(ids))
        XCTAssertTrue(batch.itemsRequiringControl.isEmpty)
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)

        let fork = AgentSessionAdministrationRequest(
            operation: .adminFork, caller: .agentSession(callerID), scopeID: scope.id, targetSessionIDs: [targetID]
        )
        window.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        guard case .authorized = core.authorize(fork) else { return XCTFail("No live member consumes the available slot yet") }
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)
        // Two idle runtime claims are not a proven idle endpoint. Ambiguity must count as live
        // on the very next synchronous authorization, without awaiting a publication or cache reset.
        for index in 0 ..< 2 {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            window.agentModeViewModel.test_installLiveSession(session)
            try installCensusBinding(conflictID, on: session, in: window.agentModeViewModel, conflicting: index == 1)
        }
        window.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
        guard case let .denied(denial, _) = core.authorize(fork) else { return XCTFail("Ambiguous live membership must consume the last slot") }
        XCTAssertEqual(denial, DomainDelegationScopeDenial.guardrailExceeded(guardrail: .maxLiveSessions, limit: 1, current: 1))
        XCTAssertEqual(window.agentModeViewModel.test_persistentBindingResolutionBuildCount, 1)
    }

    func testExplicitAdministrationRefusesCrossWindowCarrierAndPlacementConflictsInEitherOrder() async throws {
        for conflict in ["archive", "tab", "workspace", "metadata-only", "name", "pin", "ancestry", "scope-stamp"] {
            let target = UUID()
            let tab = ComposeTabState(name: "Original", activeAgentSessionID: target)
            var firstWorkspace = WorkspaceModel(
                name: "Carrier owner", repoPaths: [], ephemeralFlag: true,
                composeTabs: [tab], activeComposeTabID: tab.id
            )
            var secondWorkspace = firstWorkspace
            let firstEntry = carrierEntry(target, tabID: tab.id)
            var secondEntry = firstEntry
            switch conflict {
            case "archive":
                firstWorkspace.composeTabs = []
                firstWorkspace.activeComposeTabID = nil
                firstWorkspace.stashedTabs = [StashedTab(tab: tab)]
            case "tab":
                let otherTab = ComposeTabState(name: "Original", activeAgentSessionID: target)
                secondWorkspace.composeTabs = [otherTab]
                secondWorkspace.activeComposeTabID = otherTab.id
                secondEntry = carrierEntry(target, tabID: otherTab.id)
            case "workspace", "metadata-only":
                secondWorkspace = WorkspaceModel(
                    name: "Other owner", repoPaths: [], ephemeralFlag: true,
                    composeTabs: [tab], activeComposeTabID: tab.id
                )
                if conflict == "metadata-only" {
                    firstWorkspace.composeTabs = []
                    firstWorkspace.activeComposeTabID = nil
                }
            case "name": secondWorkspace.composeTabs[0].name = "Conflicting title"
            case "pin": secondWorkspace.composeTabs[0].isPinned = true
            case "ancestry": secondEntry.organizationalParentID = UUID()
            case "scope-stamp": secondEntry.delegationScopeID = UUID()
            default: XCTFail("Unhandled fixture")
            }
            let first = await carrierWindow(workspace: firstWorkspace, entries: [firstEntry])
            let second = await carrierWindow(workspace: secondWorkspace, entries: [secondEntry])
            if let firstTab = firstWorkspace.composeTabs.first {
                installIdleCarrier(target, tabID: firstTab.id, on: first)
            }
            let liveTab = try XCTUnwrap(secondWorkspace.composeTabs.first)
            installIdleCarrier(target, tabID: liveTab.id, on: second, injectConflictingWriter: !firstWorkspace.composeTabs.isEmpty)
            for windows in [[first, second], [second, first]] {
                try await assertAmbiguousAdministrationRefused(
                    target, workspaceID: firstWorkspace.id, windows: windows, context: conflict
                )
            }
        }
    }

    func testExplicitAdministrationRetainsEverySameWindowPhysicalOccurrence() async throws {
        for conflict in ["two-tabs", "repeated-tab", "active-and-stashed", "two-stashes"] {
            let target = UUID()
            let tab = ComposeTabState(name: "Original", activeAgentSessionID: target)
            var workspace = WorkspaceModel(
                name: "Physical collisions", repoPaths: [], ephemeralFlag: true,
                composeTabs: [tab], activeComposeTabID: tab.id
            )
            switch conflict {
            case "two-tabs": workspace.composeTabs.append(ComposeTabState(name: "Other carrier", activeAgentSessionID: target))
            case "repeated-tab": workspace.composeTabs.append(tab)
            case "active-and-stashed": workspace.stashedTabs = [StashedTab(tab: tab)]
            case "two-stashes":
                workspace.composeTabs = []
                workspace.activeComposeTabID = nil
                workspace.stashedTabs = [StashedTab(tab: tab), StashedTab(tab: tab)]
            default: XCTFail("Unhandled fixture")
            }
            let window = await carrierWindow(workspace: workspace, entries: [carrierEntry(target, tabID: tab.id)])
            XCTAssertEqual(window.workspaceManager.activeWorkspace, workspace)
            XCTAssertEqual(window.workspaceManager.sessionCarriers(sessionIDs: [target]).count, 2, conflict)
            if !workspace.composeTabs.isEmpty { installIdleCarrier(target, tabID: tab.id, on: window) }
            try await assertAmbiguousAdministrationRefused(target, workspaceID: workspace.id, windows: [window], context: conflict)
        }
    }

    func testCoherentReplicasRemainReadableAndConflictingWritersRefuseWrites() async throws {
        let root = UUID(), middle = UUID(), target = UUID()
        let tab = ComposeTabState(name: "Original", activeAgentSessionID: target)
        let workspace = WorkspaceModel(
            name: "Coherent replicas", repoPaths: [], ephemeralFlag: true,
            composeTabs: [tab], activeComposeTabID: tab.id
        )
        var middleEntry = carrierEntry(middle, tabID: UUID())
        middleEntry.parentSessionID = root
        var targetEntry = carrierEntry(target, tabID: tab.id)
        targetEntry.parentSessionID = middle
        let entries = [carrierEntry(root, tabID: UUID()), middleEntry, targetEntry]
        let first = await carrierWindow(workspace: workspace, entries: entries)
        let second = await carrierWindow(workspace: workspace, entries: entries)
        // The cold replica observes the same physical carrier; runtime absence is not a second identity.
        installIdleCarrier(target, tabID: tab.id, on: second)
        for windows in [[first, second], [second, first]] {
            let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
            let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
            let tree = grant(.tree(rootSessionID: root), grantee: UUID())
            first.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
            second.agentModeViewModel.test_resetPersistentBindingResolutionSnapshotBuildCount()
            XCTAssertEqual(projector.membershipProof(for: target, in: tree)?.basis, .treePath([target, middle, root]))
            XCTAssertEqual(projector.pointResolutionState(for: root), .indexOnly)
            XCTAssertEqual(projector.pointResolutionState(for: target), .replicated)
            XCTAssertEqual(first.agentModeViewModel.test_persistentBindingResolutionBuildCount, 0)
            XCTAssertEqual(second.agentModeViewModel.test_persistentBindingResolutionBuildCount, 0)
            XCTAssertEqual(source.provenance(for: target)?.workspaceID, workspace.id)
            let organizer = OpenWindowsAgentSessionOrganizer(windows: { windows })
            XCTAssertEqual(organizer.state(of: target)?.tabID, tab.id)
            XCTAssertNil(organizer.state(of: root), "Metadata ancestry does not manufacture a mutation address")
            let fixture = try carrierAdministration(windows: windows, workspaceID: workspace.id)
            guard case let .authorized(batch) = fixture.core.authorize(.init(
                operation: .adminGet, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                targetSessionIDs: [target]
            )) else { return XCTFail("Coherent replicas must remain readable") }
            XCTAssertEqual(batch.admittedSessionIDs, [target])
        }

        let accountingProjector = SpawnProvenanceDelegationMembershipProjector(source: OpenWindowsDelegationProvenanceSource(windows: { [first, second] }))
        let accountingScope = grant(.tree(rootSessionID: root), grantee: UUID())
        let beforeInactive = try XCTUnwrap(accountingProjector.usageEvidence(of: accountingScope, spawnParentSessionID: nil))
        first.workspaceManager.workspaces.append(WorkspaceModel(
            name: "Unrelated inactive workspace", repoPaths: [], ephemeralFlag: true,
            composeTabs: [ComposeTabState(name: "Unloaded metadata", activeAgentSessionID: UUID())]
        ))
        XCTAssertEqual(
            accountingProjector.usageEvidence(of: accountingScope, spawnParentSessionID: nil), beforeInactive,
            "An unrelated inactive-only carrier must not become missing usage evidence for the active tree"
        )

        // An ancestor conflict must be checked even when a tree walk reaches its root directly.
        var conflictingEntries = second.agentModeViewModel.sessionIndex
        conflictingEntries[root]?.delegationScopeID = UUID()
        installCarrierIndex(conflictingEntries, workspace: workspace, on: second)
        let source = OpenWindowsDelegationProvenanceSource(windows: { [first, second] })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        XCTAssertNil(projector.membershipProof(for: target, in: grant(.tree(rootSessionID: root), grantee: UUID())))
        XCTAssertTrue(projector.authorityConflictInAncestry(of: target))

        installCarrierIndex(first.agentModeViewModel.sessionIndex, workspace: workspace, on: second)
        installIdleCarrier(target, tabID: tab.id, on: first, injectConflictingWriter: true)
        var undoTokens = 0
        let fixture = try carrierAdministration(windows: [first, second], workspaceID: workspace.id, makeToken: {
            undoTokens += 1
            return "coherent-replica-undo"
        })
        let windows = [first, second]
        let beforeWorkspaces = windows.map(\.workspaceManager.workspaces)
        let beforeIndexes = windows.map(\.agentModeViewModel.sessionIndex)
        let operations: [(DomainAgentSessionTargetOperation, [String: Value])] = [
            (.adminRename, ["name": .string("Must not write one replica")]),
            (.adminSetPin, ["pinned": .bool(true)]),
            (.adminSetGroup, ["group": .string("Must not diverge")]),
            (.adminArchive, [:])
        ]
        for (operation, arguments) in operations {
            guard case let .denied(_, deniedTarget) = try await fixture.core.perform(.init(
                operation: operation, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                targetSessionIDs: [target], arguments: arguments
            )) else { return XCTFail("Replicated active carriers cannot be mutated atomically yet") }
            XCTAssertEqual(deniedTarget, target)
        }
        let organizer = OpenWindowsAgentSessionOrganizer(windows: { windows })
        XCTAssertTrue(organizer.rename([target: "Rejected replica rename"]).isEmpty)
        XCTAssertTrue(organizer.setPinned(true, sessionIDs: [target]).isEmpty)
        XCTAssertTrue(organizer.setGroup("Rejected replica group", order: 1, sessionIDs: [target]).isEmpty)
        let archived = await organizer.archive([target], isAuthorized: { _ in true })
        XCTAssertTrue(archived.archived.isEmpty)
        XCTAssertEqual(windows.map(\.workspaceManager.workspaces), beforeWorkspaces)
        XCTAssertEqual(windows.map(\.agentModeViewModel.sessionIndex), beforeIndexes)
        XCTAssertEqual(undoTokens, 0)
    }

    func testInactiveWorkspaceCacheDoesNotPoisonActiveMutationReadbackOrUndo() async throws {
        let target = UUID()
        let tab = ComposeTabState(name: "Original", activeAgentSessionID: target)
        let keepAlive = ComposeTabState(name: "Keep active")
        let workspace = WorkspaceModel(
            name: "Active owner", repoPaths: [], ephemeralFlag: true,
            composeTabs: [tab, keepAlive], activeComposeTabID: keepAlive.id
        )
        let otherWorkspace = WorkspaceModel(name: "Other active workspace", repoPaths: [], ephemeralFlag: true)
        let owner = await carrierWindow(workspace: workspace, entries: [carrierEntry(target, tabID: tab.id)])
        let cached = await carrierWindow(workspace: otherWorkspace, entries: [])
        cached.workspaceManager.workspaces.append(workspace)
        let operations: [(DomainAgentSessionTargetOperation, [String: Value])] = [
            (.adminRename, ["name": .string("New title")]),
            (.adminSetPin, ["pinned": .bool(true)]),
            (.adminSetGroup, ["group": .string("New group")]),
            (.adminArchive, [:])
        ]
        for windows in [[owner, cached], [cached, owner]] {
            installIdleCarrier(target, tabID: tab.id, on: owner)
            let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
            let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
            let organizer = OpenWindowsAgentSessionOrganizer(windows: { windows })
            let fixture = try carrierAdministration(windows: windows, workspaceID: workspace.id)
            for (operation, arguments) in operations {
                let before = try XCTUnwrap(organizer.state(of: target))
                guard case let .completed(value) = try await fixture.core.perform(.init(
                    operation: operation, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                    targetSessionIDs: [target], arguments: arguments
                )) else { return XCTFail("An inactive catalog copy must not block \(operation)") }
                XCTAssertEqual(value.objectValue?["result"]?.stringValue, "applied")
                XCTAssertEqual(value.objectValue?["changed_count"]?.intValue, 1)
                let after = try XCTUnwrap(organizer.state(of: target), "Stale cached placement must not hide the committed result")
                switch operation {
                case .adminRename: XCTAssertEqual(after.name, "New title")
                case .adminSetPin: XCTAssertTrue(after.isPinned)
                case .adminSetGroup: XCTAssertEqual(after.sidebarGroup, "New group")
                case .adminArchive: XCTAssertTrue(after.isArchived)
                default: XCTFail("Unhandled fixture")
                }
                XCTAssertEqual(projector.pointResolutionState(for: target), .unique)
                XCTAssertEqual(source.provenance(for: target)?.workspaceID, workspace.id)
                guard case .authorized = fixture.core.authorize(.init(
                    operation: .adminGet, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                    targetSessionIDs: [target]
                )) else { return XCTFail("A committed mutation must remain readable") }
                XCTAssertEqual(cached.workspaceManager.workspaces.first { $0.id == workspace.id }, workspace)

                let token = try XCTUnwrap(value.objectValue?["undo_token"]?.stringValue)
                guard case let .redeemed(entry) = fixture.handler.redeemUndo(token: token, granteeSessionID: fixture.callerID) else {
                    return XCTFail("The real handler must issue a usable undo token")
                }
                guard case let .authorized(batch) = fixture.core.authorize(.init(
                    operation: entry.payload.authorizationOperation(original: entry.operation),
                    caller: .agentSession(fixture.callerID), scopeID: entry.scopeID, targetSessionIDs: entry.targetSessionIDs
                )) else { return XCTFail("Undo must reauthorize against the active owner") }
                let undone = try await fixture.handler.performUndo(entry, batch: batch)
                XCTAssertEqual(undone.objectValue?["result"]?.stringValue, "undone")
                XCTAssertEqual(undone.objectValue?["changed_count"]?.intValue, 1)
                let restored = try XCTUnwrap(organizer.state(of: target))
                XCTAssertEqual(restored.name, before.name)
                XCTAssertEqual(restored.isPinned, before.isPinned)
                XCTAssertEqual(restored.sidebarGroup, before.sidebarGroup)
                XCTAssertEqual(restored.isArchived, before.isArchived)
                XCTAssertEqual(projector.pointResolutionState(for: target), .unique)
            }
        }

        // The active owner is authoritative even after it stops carrying this session. An old
        // cached active tab may not resurrect a physical mutation address in another window.
        owner.workspaceManager.workspaces[0].composeTabs.removeAll { $0.id == tab.id }
        let source = OpenWindowsDelegationProvenanceSource(windows: { [cached, owner] })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let organizer = OpenWindowsAgentSessionOrganizer(windows: { [cached, owner] })
        XCTAssertEqual(projector.pointResolutionState(for: target), .indexOnly)
        XCTAssertNil(organizer.state(of: target))
        XCTAssertTrue(organizer.rename([target: "Must not revive cached carrier"]).isEmpty)
        XCTAssertEqual(cached.workspaceManager.workspaces.first { $0.id == workspace.id }, workspace)
    }

    func testPointAuthorizationAndOrganizerVisitsStayBoundedWithUnrelatedConflicts() async throws {
        var baselineVisits: [Int]?
        for unrelatedCount in [0, 4000] {
            let target = UUID(), conflicting = UUID()
            let tab = ComposeTabState(name: "Original", activeAgentSessionID: target)
            let unrelated = (0 ..< unrelatedCount).map { index in
                ComposeTabState(name: "Unrelated \(index)", activeAgentSessionID: UUID())
            }
            let duplicate = ComposeTabState(name: "Unrelated conflict", activeAgentSessionID: conflicting)
            let competing = ComposeTabState(name: "Other unrelated carrier", activeAgentSessionID: conflicting)
            let workspace = WorkspaceModel(
                name: "Bounded point proof", repoPaths: [], ephemeralFlag: true,
                composeTabs: [tab, duplicate, competing] + unrelated, activeComposeTabID: tab.id
            )
            let entries = [carrierEntry(target, tabID: tab.id), carrierEntry(conflicting, tabID: duplicate.id)]
                + unrelated.map { carrierEntry($0.activeAgentSessionID!, tabID: $0.id) }
            let window = await carrierWindow(workspace: workspace, entries: entries)
            installIdleCarrier(target, tabID: tab.id, on: window)
            XCTAssertEqual(window.workspaceManager.sessionCarriers(sessionIDs: [conflicting]).count, 2)
            XCTAssertEqual(
                SpawnProvenanceDelegationMembershipProjector(source: OpenWindowsDelegationProvenanceSource(windows: { [window] }))
                    .pointResolutionState(for: conflicting),
                .ambiguous
            )
            let fixture = try carrierAdministration(windows: [window], workspaceID: workspace.id)
            let manager = window.workspaceManager
            let viewModel = window.agentModeViewModel
            manager.test_sessionCarrierRowsVisited = 0
            viewModel.sessionIndexStore.test_metadataRowsVisited = 0
            viewModel.test_persistentBindingClaimRowsVisited = 0
            let request = AgentSessionAdministrationRequest(
                operation: .adminRename, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                targetSessionIDs: [target], arguments: ["name": .string("Renamed")]
            )
            guard case let .authorized(batch) = fixture.core.authorize(request) else {
                return XCTFail("An unrelated conflicting identity must not poison a valid point proof")
            }
            XCTAssertEqual(batch.admittedSessionIDs, [target])
            let organizer = OpenWindowsAgentSessionOrganizer(windows: { [window] })
            XCTAssertEqual(organizer.state(of: target)?.tabID, tab.id)
            let visits = [
                manager.test_sessionCarrierRowsVisited,
                viewModel.test_persistentBindingClaimRowsVisited,
                viewModel.sessionIndexStore.test_metadataRowsVisited
            ]
            XCTAssertGreaterThan(visits[0], 0, "The test must exercise real indexed carrier reads")
            XCTAssertGreaterThan(visits[1], 0, "The test must exercise real indexed binding reads")
            if let baselineVisits { XCTAssertEqual(visits, baselineVisits) }
            else { baselineVisits = visits }
            XCTAssertEqual(organizer.rename([target: "Renamed"]), [target])
            XCTAssertEqual(manager.workspaces[0].composeTabs.first?.name, "Renamed")
            XCTAssertEqual(Array(manager.workspaces[0].composeTabs.dropFirst()), Array(workspace.composeTabs.dropFirst()))
        }
    }

    func testArchiveRechecksWritableCarrierAfterPreflightActivatesAReplica() async throws {
        let target = UUID()
        let tab = ComposeTabState(name: "Original", activeAgentSessionID: target)
        let keepAlive = ComposeTabState(name: "Keep active")
        let workspace = WorkspaceModel(
            name: "Archive owner", repoPaths: [], ephemeralFlag: true,
            composeTabs: [tab, keepAlive], activeComposeTabID: keepAlive.id
        )
        let otherWorkspace = WorkspaceModel(name: "Peer before activation", repoPaths: [], ephemeralFlag: true)
        let entry = carrierEntry(target, tabID: tab.id)
        let owner = await carrierWindow(workspace: workspace, entries: [entry])
        let peer = await carrierWindow(workspace: otherWorkspace, entries: [])
        let ownerChatID = await owner.oracleViewModel.ensureActiveSessionForCurrentTab(createIfMissing: true)
        XCTAssertNotNil(ownerChatID)
        let settledOwnerWorkspace = try XCTUnwrap(owner.workspaceManager.activeWorkspace)
        XCTAssertEqual(settledOwnerWorkspace.composeTabs.first { $0.id == keepAlive.id }?.activeChatSessionID, ownerChatID)
        peer.workspaceManager.workspaces.append(settledOwnerWorkspace)
        installIdleCarrier(target, tabID: tab.id, on: owner)
        let windows = [owner, peer]
        let projector = SpawnProvenanceDelegationMembershipProjector(source: OpenWindowsDelegationProvenanceSource(windows: { windows }))
        let fixture = try carrierAdministration(windows: windows, workspaceID: workspace.id)
        guard case let .authorized(organizeBatch) = fixture.core.authorize(.init(
            operation: .adminArchive, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
            targetSessionIDs: [target]
        )), case let .authorized(observeBatch) = fixture.core.authorize(.init(
            operation: .adminGet, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
            targetSessionIDs: [target]
        )) else { return XCTFail("The original unique owner must admit both operations before preflight") }
        let organizeLease = try XCTUnwrap(organizeBatch.leases.first)
        let observeLease = try XCTUnwrap(observeBatch.leases.first)
        let context = SessionAdminHandlerContext(scopes: fixture.scopes, projector: projector)
        XCTAssertTrue(context.isStillAuthorized(organizeLease, scope: fixture.scope))
        XCTAssertTrue(context.isStillAuthorized(observeLease, scope: fixture.scope, requiresMutationOwner: false))
        let beforeOwnerIndex = owner.agentModeViewModel.sessionIndex
        var preflightVisits = 0
        var beforePeerWorkspace: WorkspaceModel?
        let token = owner.promptManager.setComposeTabsRemovalPreflight { tabIDs, _, workspaceID in
            XCTAssertEqual(tabIDs, [tab.id])
            XCTAssertEqual(workspaceID, workspace.id)
            preflightVisits += 1
            peer.workspaceManager.activeWorkspace = settledOwnerWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(settledOwnerWorkspace)
            let peerChatID = await peer.oracleViewModel.ensureActiveSessionForCurrentTab(createIfMissing: true)
            XCTAssertNotNil(peerChatID)
            beforePeerWorkspace = peer.workspaceManager.activeWorkspace
            XCTAssertEqual(beforePeerWorkspace?.composeTabs.first { $0.id == keepAlive.id }?.activeChatSessionID, peerChatID)
            self.installCarrierIndex([target: entry], workspace: settledOwnerWorkspace, on: peer)
            return .proceed
        }
        defer { owner.promptManager.removeComposeTabsRemovalPreflight(token) }
        let organizer = OpenWindowsAgentSessionOrganizer(windows: { windows })
        // The callback deliberately grants authority: the backend must independently re-prove
        // one writable physical carrier after its awaited preflight.
        let archived = await organizer.archive([target], isAuthorized: { _ in true })
        XCTAssertEqual(preflightVisits, 1)
        XCTAssertTrue(archived.archived.isEmpty)
        XCTAssertEqual(owner.workspaceManager.activeWorkspace, settledOwnerWorkspace)
        XCTAssertEqual(peer.workspaceManager.activeWorkspace, try XCTUnwrap(beforePeerWorkspace))
        XCTAssertEqual(owner.agentModeViewModel.sessionIndex, beforeOwnerIndex)
        XCTAssertEqual(peer.agentModeViewModel.sessionIndex, [target: entry])
        XCTAssertEqual(projector.pointResolutionState(for: target), .replicated)
        XCTAssertTrue(fixture.scopes.isCurrent(organizeLease), "The refusal must come from changed carrier ownership, not revoked authority")
        XCTAssertFalse(context.isStillAuthorized(organizeLease, scope: fixture.scope))
        XCTAssertTrue(context.isStillAuthorized(observeLease, scope: fixture.scope, requiresMutationOwner: false))
    }

    func testArchiveBatchRetainsEarlierReceiptAndUndoWhenLaterPreflightCreatesAReplica() async throws {
        let first = UUID(), second = UUID()
        let firstTab = ComposeTabState(name: "First", activeAgentSessionID: first)
        let secondTab = ComposeTabState(name: "Second", activeAgentSessionID: second)
        let keepAlive = ComposeTabState(name: "Keep active")
        let workspace = WorkspaceModel(
            name: "Partial archive owner", repoPaths: [], ephemeralFlag: true,
            composeTabs: [firstTab, secondTab, keepAlive], activeComposeTabID: keepAlive.id
        )
        let otherWorkspace = WorkspaceModel(name: "Peer before partial archive", repoPaths: [], ephemeralFlag: true)
        let entries = [carrierEntry(first, tabID: firstTab.id), carrierEntry(second, tabID: secondTab.id)]
        let owner = await carrierWindow(workspace: workspace, entries: entries)
        let peer = await carrierWindow(workspace: otherWorkspace, entries: [])
        let ownerChatIDValue = await owner.oracleViewModel.ensureActiveSessionForCurrentTab(createIfMissing: true)
        let ownerChatID = try XCTUnwrap(ownerChatIDValue)
        let ownerForegroundChat = try XCTUnwrap(owner.oracleViewModel.sessions.first { $0.id == ownerChatID })
        let settledOwnerWorkspace = try XCTUnwrap(owner.workspaceManager.activeWorkspace)
        XCTAssertEqual(settledOwnerWorkspace.composeTabs.first { $0.id == keepAlive.id }?.activeChatSessionID, ownerChatID)
        peer.workspaceManager.workspaces.append(settledOwnerWorkspace)
        installIdleCarrier(first, tabID: firstTab.id, on: owner)
        installIdleCarrier(second, tabID: secondTab.id, on: owner)
        let windows = [owner, peer]
        var undoTokens = 0
        let fixture = try carrierAdministration(windows: windows, workspaceID: workspace.id, makeToken: {
            undoTokens += 1
            return "earlier-archive-undo"
        })
        var preflightTargets: [Set<UUID>] = []
        var copiedStashID: UUID?
        let hook = owner.promptManager.setComposeTabsRemovalPreflight { tabIDs, _, workspaceID in
            preflightTargets.append(tabIDs)
            XCTAssertEqual(workspaceID, workspace.id)
            if tabIDs == [secondTab.id] {
                guard let current = owner.workspaceManager.activeWorkspace,
                      let firstStash = current.stashedTabs.first(where: { $0.tab.id == firstTab.id })
                else {
                    XCTFail("The first archive must have committed before the second preflight")
                    return .proceed
                }
                copiedStashID = firstStash.id
                // Copy the committed state, including the exact stash wrapper. Both observations
                // agree; only the second target's newly replicated mutation ownership is refused.
                peer.workspaceManager.workspaces = [otherWorkspace, current]
                peer.workspaceManager.activeWorkspace = current
                peer.promptManager.loadComposeTabsFromWorkspace(current)
                // Replicate the unsaved foreground chat as well as its tab pointer, so the peer's
                // independent Oracle initialization cannot replace it with a different blank chat.
                peer.oracleViewModel.prepareChatSessionCatalog(for: current)
                peer.oracleViewModel.sessions = [ownerForegroundChat]
                let peerChatID = await peer.oracleViewModel.ensureActiveSessionForCurrentTab(createIfMissing: true)
                XCTAssertEqual(peerChatID, ownerChatID)
                XCTAssertEqual(peer.workspaceManager.activeWorkspace, current)
                self.installCarrierIndex(owner.agentModeViewModel.sessionIndex, workspace: current, on: peer)
            }
            return .proceed
        }
        defer { owner.promptManager.removeComposeTabsRemovalPreflight(hook) }
        guard case let .completed(value) = try await fixture.core.perform(.init(
            operation: .adminArchive, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
            targetSessionIDs: [first, second]
        )) else { return XCTFail("A later refusal must retain the earlier committed archive result") }
        XCTAssertEqual(preflightTargets, [[firstTab.id], [secondTab.id]])
        XCTAssertEqual(value.objectValue?["result"]?.stringValue, "partial")
        XCTAssertEqual(value.objectValue?["changed_count"]?.intValue, 1)
        let items = try XCTUnwrap(value.objectValue?["items"]?.arrayValue)
        XCTAssertEqual(items.count, 2)
        let firstResult = try XCTUnwrap(items.first { $0.objectValue?["session_id"]?.stringValue == first.uuidString }?.objectValue)
        let secondResult = try XCTUnwrap(items.first { $0.objectValue?["session_id"]?.stringValue == second.uuidString }?.objectValue)
        XCTAssertEqual(firstResult["status"]?.stringValue, "changed")
        XCTAssertNil(firstResult["reason"])
        XCTAssertEqual(secondResult["status"]?.stringValue, "failed")
        XCTAssertEqual(secondResult["reason"]?.stringValue, "mutation_rejected")

        let committed = try XCTUnwrap(owner.workspaceManager.activeWorkspace)
        XCTAssertEqual(committed.composeTabs.map(\.id), [secondTab.id, keepAlive.id])
        XCTAssertEqual(committed.stashedTabs.map(\.tab.id), [firstTab.id])
        XCTAssertEqual(committed.stashedTabs.first?.id, try XCTUnwrap(copiedStashID))
        XCTAssertEqual(peer.workspaceManager.activeWorkspace, committed)
        let organizer = OpenWindowsAgentSessionOrganizer(windows: { windows })
        XCTAssertEqual(organizer.state(of: first)?.isArchived, true)
        XCTAssertEqual(organizer.state(of: second)?.isArchived, false)
        let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
        XCTAssertEqual(source.provenance(for: first)?.workspaceID, workspace.id)
        XCTAssertEqual(source.provenance(for: second)?.workspaceID, workspace.id)
        guard case .authorized = fixture.core.authorize(.init(
            operation: .adminGet, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
            targetSessionIDs: [first, second]
        )) else { return XCTFail("Fresh read authority must agree with the partial archive receipt") }

        XCTAssertEqual(undoTokens, 1)
        let token = try XCTUnwrap(value.objectValue?["undo_token"]?.stringValue)
        guard case let .redeemed(entry) = fixture.handler.redeemUndo(token: token, granteeSessionID: fixture.callerID),
              case let .unarchive(restorable) = entry.payload
        else { return XCTFail("The committed first archive must retain its real undo payload") }
        XCTAssertEqual(restorable, [first], "The refused second archive must never appear in the undo payload")
    }

    func testApprovedCardRechecksSameTurnCarrierConflictBeforeAnyEffectAndCanRecover() async throws {
        let targets = [UUID(), UUID()]
        let tabs = targets.map { ComposeTabState(name: "Original", activeAgentSessionID: $0) }
        let workspace = WorkspaceModel(
            name: "Fresh card proof", repoPaths: [], ephemeralFlag: true,
            composeTabs: tabs, activeComposeTabID: tabs[0].id
        )
        let window = await carrierWindow(workspace: workspace, entries: zip(targets, tabs).map { carrierEntry($0.0, tabID: $0.1.id) })
        for (target, tab) in zip(targets, tabs) {
            installIdleCarrier(target, tabID: tab.id, on: window)
        }
        var undoTokens = 0
        let fixture = try carrierAdministration(windows: [window], workspaceID: workspace.id, threshold: 1, makeToken: {
            undoTokens += 1
            return "carrier-card-undo"
        })
        func request(preview: Bool = false, confirmation: UUID? = nil) -> AgentSessionAdministrationRequest {
            .init(
                operation: .adminRename, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                targetSessionIDs: targets, idempotencyKey: "carrier-card", confirmationID: confirmation,
                preview: preview, arguments: ["name": .string("Approved rename")]
            )
        }
        guard case .confirmationRequired = fixture.core.authorize(request(preview: true)) else {
            return XCTFail("A coherent preview should require the real two-item card")
        }
        guard case let .pendingConfirmation(card, _) = try await fixture.core.perform(request()) else {
            return XCTFail("The coherent batch must produce a reviewable card")
        }
        XCTAssertNotNil(fixture.scopes.confirmations.approve(confirmationID: card.id))
        XCTAssertEqual(window.workspaceManager.workspaces, [workspace])
        XCTAssertEqual(undoTokens, 0)

        window.workspaceManager.workspaces[0].stashedTabs.append(StashedTab(tab: tabs[0]))
        let conflictedWorkspaces = window.workspaceManager.workspaces
        let beforeIndex = window.agentModeViewModel.sessionIndex
        guard case let .denied(_, target) = fixture.core.authorize(request(preview: true)) else {
            return XCTFail("Preview must resolve identity again after the card was created")
        }
        XCTAssertEqual(target, targets[0])
        guard case let .denied(_, target) = try await fixture.core.perform(request(confirmation: card.id)) else {
            return XCTFail("An approved card cannot override fresh identity ambiguity")
        }
        XCTAssertEqual(target, targets[0])
        XCTAssertEqual(window.workspaceManager.workspaces, conflictedWorkspaces)
        XCTAssertEqual(window.agentModeViewModel.sessionIndex, beforeIndex)
        XCTAssertEqual(undoTokens, 0)
        XCTAssertEqual(fixture.scopes.confirmations.confirmation(id: card.id, granteeSessionID: fixture.callerID)?.state, .approved)

        window.workspaceManager.workspaces[0].stashedTabs.removeAll()
        guard case .authorized = fixture.core.authorize(request(confirmation: card.id)) else {
            return XCTFail("Removing the competing carrier must restore the next proof without cache invalidation")
        }
    }

    func testReplicatedCreatorRequiresOneWriterAndStillReservesDelegatedCapacity() async throws {
        let originalFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { false }
        defer { OverseerGlobalAutoApprove.isEnabled = originalFullAccess }
        let creator = UUID()
        let tab = ComposeTabState(name: "Creator", activeAgentSessionID: creator)
        let workspace = WorkspaceModel(
            name: "Replicated creator", repoPaths: [], ephemeralFlag: true,
            composeTabs: [tab], activeComposeTabID: tab.id
        )
        let entry = carrierEntry(creator, tabID: tab.id)
        let owner = await carrierWindow(workspace: workspace, entries: [entry])
        let replica = await carrierWindow(workspace: workspace, entries: [entry])
        var windows = [replica, owner]
        let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let requested = try scopes.requestScope(
            requesterSessionID: creator, requesterTabID: tab.id, kind: .tree(rootSessionID: creator),
            capabilities: [.observe, .spawn], guardrails: .init(maxLiveSessions: 2), reason: nil, idempotencyKey: nil
        ).get()
        let scope = try scopes.approve(requestID: requested.id).get()
        let core = AgentSessionAdministrationCore(scopes: scopes, projector: projector)
        func admit() -> DelegationSpawnAdmission.Outcome {
            DelegationSpawnAdmission.admit(
                creatorSessionID: creator, target: .newSession, scopes: scopes, administration: core, projector: projector
            )
        }
        XCTAssertEqual(projector.pointResolutionState(for: creator), .replicated)
        XCTAssertEqual(projector.knownProvenance(for: creator)?.canPrepareRuntimeWriter, true)
        XCTAssertEqual(admit(), .creatorPlacementUnresolved("creator_replicated"), "Cold target preparation is not an existing creator writer")

        installIdleCarrier(creator, tabID: tab.id, on: owner)
        let command = try XCTUnwrap(owner.agentModeViewModel.runtimeCommand(sessionID: creator))
        XCTAssertEqual(projector.knownProvenance(for: creator)?.hasUniqueRuntimeOwner, true)
        let usage = try XCTUnwrap(projector.usageEvidence(of: scope.grant, spawnParentSessionID: creator))
        XCTAssertEqual(usage.liveSessionCount, 1, "Agreeing UI replicas count the logical creator only once")
        for ordered in [[replica, owner], [owner, replica]] {
            windows = ordered
            guard case let .admitted(admission) = admit() else { return XCTFail("The unique writer must authorize accounting in either presentation order") }
            XCTAssertEqual(admission.stampScopeID, scope.id)
            XCTAssertNotNil(admission.stampLease)
            XCTAssertEqual(scopes.usageIncludingReservations(usage).liveSessionCount, 2)
            XCTAssertEqual(admit(), .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2)))
            DelegationSpawnAdmission.finish(admission, scopes: scopes)
            XCTAssertEqual(scopes.usageIncludingReservations(usage), usage)
        }
        // Normal installation refuses a second writer without changing the valid creator.
        let contender = AgentModeViewModel.TabSession(tabID: tab.id)
        XCTAssertEqual(replica.agentModeViewModel.runtimeSessionStore.bindingRejection(creator, on: contender), .conflictingWriter)
        XCTAssertNil(replica.agentModeViewModel.test_installPersistentSessionBinding(sessionID: creator, on: contender))
        XCTAssertNil(contender.persistentSessionBindingIdentity)
        XCTAssertNil(replica.agentModeViewModel.sessions[tab.id])
        XCTAssertTrue(command.isCurrent)
        XCTAssertEqual(projector.knownProvenance(for: creator)?.hasUniqueRuntimeOwner, true)

        // A unique payload writer does not repair conflicting organizational provenance.
        var conflicting = entry
        conflicting.organizationalParentID = UUID()
        installCarrierIndex([creator: conflicting], workspace: workspace, on: replica)
        XCTAssertEqual(admit(), .creatorPlacementUnresolved("creator_ancestry_conflict"))
        XCTAssertEqual(scopes.usageIncludingReservations(usage), usage)
        installCarrierIndex([creator: entry], workspace: workspace, on: replica)

        // Inject a second writer at the same carrier after ordinary admission rejects it.
        _ = contender.beginPersistentBindingTransition()
        contender.installPersistentSessionBinding(.init(tabID: contender.tabID, sessionID: creator, workspaceID: workspace.id))
        contender.hasLoadedPersistedState = true
        replica.agentModeViewModel.test_installLiveSession(contender)
        guard case .conflicting = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: creator) else {
            return XCTFail("The raw competing claim must be visible to canonical writer resolution")
        }
        XCTAssertFalse(command.isCurrent)
        XCTAssertNotEqual(projector.knownProvenance(for: creator)?.hasUniqueRuntimeOwner, true)
        // The physical address and metadata still agree; only the runtime writer conflicts.
        XCTAssertEqual(projector.pointResolutionState(for: creator), .replicated)
        XCTAssertEqual(admit(), .creatorPlacementUnresolved("creator_replicated"))
        XCTAssertEqual(scopes.usageIncludingReservations(usage), usage, "A refused creator never reserves capacity")
    }

    func testConflictingPlacementRetainsAccountingButDeniesUsageAndNewSessionAdmission() async throws {
        let creator = UUID(), caller = UUID()
        let tab = ComposeTabState(name: "Creator", activeAgentSessionID: creator)
        let firstWorkspace = WorkspaceModel(
            name: "First placement", repoPaths: [], ephemeralFlag: true,
            composeTabs: [tab], activeComposeTabID: tab.id
        )
        let secondWorkspace = WorkspaceModel(
            name: "Conflicting placement", repoPaths: [], ephemeralFlag: true,
            composeTabs: [tab], activeComposeTabID: tab.id
        )
        let first = await carrierWindow(workspace: firstWorkspace, entries: [carrierEntry(creator, tabID: tab.id)])
        let second = await carrierWindow(workspace: secondWorkspace, entries: [carrierEntry(creator, tabID: tab.id)])
        installIdleCarrier(creator, tabID: tab.id, on: second)
        let windows = [first, second]
        let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let fixture = try carrierAdministration(windows: windows, workspaceID: firstWorkspace.id, callerID: caller)
        let accounting = source.allKnownSessions()
        XCTAssertEqual(accounting.map(\.sessionID), [creator])
        XCTAssertNil(accounting.first?.workspaceID, "Conflicting placement cannot choose a first owner for accounting")
        XCTAssertEqual(accounting.first?.isLive, true, "Uncertain placement must not erase a live resource")
        XCTAssertNil(projector.usageEvidence(of: fixture.scope.grant, spawnParentSessionID: creator))
        XCTAssertNotNil(projector.usageEvidence(of: grant(.workspace(workspaceID: UUID()), grantee: caller), spawnParentSessionID: nil))

        let pending = try fixture.scopes.requestScope(
            requesterSessionID: creator, requesterTabID: nil, kind: .workspace(workspaceID: firstWorkspace.id),
            capabilities: [.observe, .spawn], guardrails: .init(maxLiveSessions: 10), reason: nil, idempotencyKey: nil
        ).get()
        let spawnScope = try fixture.scopes.approve(requestID: pending.id).get()
        let emptyUsage = DomainDelegationScopeUsage(scopeID: spawnScope.id, liveSessionCount: 0, worktreeCount: 0, spawnParentDepth: nil)
        let before = fixture.scopes.usageIncludingReservations(emptyUsage)
        XCTAssertEqual(DelegationSpawnAdmission.admit(
            creatorSessionID: creator, target: .newSession,
            scopes: fixture.scopes, administration: fixture.core, projector: projector
        ), .creatorPlacementUnresolved(projector.pointResolutionState(for: creator) == .replicated ? "creator_replicated" : "creator_ancestry_conflict"), "A missing safe placement is not evidence that this creator is unscoped")
        let after = fixture.scopes.usageIncludingReservations(emptyUsage)
        XCTAssertEqual(after.liveSessionCount, before.liveSessionCount)
        XCTAssertEqual(after.worktreeCount, before.worktreeCount)
    }

    func testKnownUnprovenTreeRootCannotUseUnloadedAncestorShortcutOrUnscopedSpawn() async throws {
        let root = UUID(), child = UUID()
        let rootTab = ComposeTabState(name: "Unproven root", activeAgentSessionID: root)
        let childTab = ComposeTabState(name: "Trusted child", activeAgentSessionID: child)
        let workspace = WorkspaceModel(
            name: "Root identity fence", repoPaths: [], ephemeralFlag: true,
            composeTabs: [rootTab, childTab], activeComposeTabID: childTab.id
        )
        var childEntry = carrierEntry(child, tabID: childTab.id)
        childEntry.parentSessionID = root
        let window = await carrierWindow(workspace: workspace, entries: [childEntry])
        let source = OpenWindowsDelegationProvenanceSource(windows: { [window] })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let unscopedCore = AgentSessionAdministrationCore(scopes: scopes, projector: projector)
        XCTAssertEqual(DelegationSpawnAdmission.admit(
            creatorSessionID: child, target: .newSession, scopes: scopes, administration: unscopedCore, projector: projector
        ), .unscoped, "With no live delegation anywhere, scope provenance cannot revoke the creation surface's own authority")
        let pending = try scopes.requestScope(
            requesterSessionID: child, requesterTabID: nil, kind: .tree(rootSessionID: root),
            capabilities: [.observe, .spawn], guardrails: .init(maxLiveSessions: 10), reason: nil, idempotencyKey: nil
        ).get()
        let scope = try scopes.approve(requestID: pending.id).get()
        let core = AgentSessionAdministrationCore(scopes: scopes, projector: projector)
        XCTAssertEqual(projector.pointResolutionState(for: root), .unproven)
        XCTAssertNil(projector.membershipProof(for: child, in: scope.grant))
        XCTAssertTrue(projector.authorityConflictInAncestry(of: child))
        let emptyUsage = DomainDelegationScopeUsage(scopeID: scope.id, liveSessionCount: 0, worktreeCount: 0)
        XCTAssertEqual(DelegationSpawnAdmission.admit(
            creatorSessionID: child, target: .newSession, scopes: scopes, administration: core, projector: projector
        ), .creatorPlacementUnresolved("creator_ancestry_conflict"))
        for subreason in ["creator_ancestry_conflict", "creator_replicated"] {
            guard case let .invalidParams(message) = DelegationSpawnAdmission.error(for: .usageProofMissing, subreason: subreason),
                  let message, let start = message.firstIndex(of: "{"),
                  let fields = try JSONSerialization.jsonObject(with: Data(message[start...].utf8)) as? [String: Any]
            else { return XCTFail("placement refusal must stay a structured invalid-params error") }
            XCTAssertEqual(fields["reason"] as? String, "placement_unresolved")
            XCTAssertEqual(fields["subreason"] as? String, subreason)
            XCTAssertEqual(fields["retryable"] as? Bool, false)
            XCTAssertEqual(fields["recovery"] as? String, "manual")
            XCTAssertNil(fields["next_call"], "no executable call repairs placement; a generic scope_status is not a repair")
            XCTAssertEqual(fields["detail"] as? String, DelegationSpawnAdmission.placementUnresolvedDetail(subreason: subreason))
        }
        XCTAssertTrue(DelegationSpawnAdmission.placementUnresolvedDetail(subreason: "creator_replicated").contains("duplicate presentation"))
        XCTAssertEqual(scopes.usageIncludingReservations(emptyUsage), emptyUsage)

        // An actually unloaded root retains the existing ancestry contract; it is distinct from a
        // loaded root whose authority metadata is missing or stale.
        window.workspaceManager.workspaces[0].composeTabs.removeAll { $0.id == rootTab.id }
        XCTAssertEqual(projector.pointResolutionState(for: root), .absent)
        XCTAssertEqual(projector.membershipProof(for: child, in: scope.grant)?.basis, .treePath([child, root]))
        XCTAssertFalse(projector.authorityConflictInAncestry(of: child))
    }

    private func assertAmbiguousAdministrationRefused(
        _ sessionID: UUID,
        workspaceID: UUID,
        windows: [WindowState],
        context: String
    ) async throws {
        let beforeWorkspaces = windows.map(\.workspaceManager.workspaces)
        let beforeIndexes = windows.map(\.agentModeViewModel.sessionIndex)
        let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
        XCTAssertNil(source.placement(for: sessionID), context)
        XCTAssertNil(source.provenance(for: sessionID), context)
        XCTAssertNil(source.provenance(for: [sessionID])[sessionID], context)
        let organizer = OpenWindowsAgentSessionOrganizer(windows: { windows })
        XCTAssertNil(organizer.state(of: sessionID), context)
        for control in [false, true] {
            var undoTokens = 0
            let capabilities: Set<DomainDelegationScopeCapability> = control ? [.observe, .organize, .control] : [.observe, .organize]
            let fixture = try carrierAdministration(windows: windows, workspaceID: workspaceID, capabilities: capabilities, makeToken: {
                undoTokens += 1
                return UUID().uuidString
            })
            let operations: [(DomainAgentSessionTargetOperation, [String: Value])] = [
                (.adminRename, ["name": .string("Must not rename")]),
                (.adminSetPin, ["pinned": .bool(true)]),
                (.adminSetGroup, ["group": .string("Must not regroup")]),
                (.adminArchive, [:])
            ]
            for (operation, arguments) in operations {
                for preview in [false, true] {
                    let result = try await fixture.core.perform(.init(
                        operation: operation, caller: .agentSession(fixture.callerID), scopeID: fixture.scope.id,
                        targetSessionIDs: [sessionID], idempotencyKey: UUID().uuidString, preview: preview, arguments: arguments
                    ))
                    guard case let .denied(_, target) = result else {
                        XCTFail("\(context): ambiguous \(operation) must be refused even with control=\(control), preview=\(preview)")
                        continue
                    }
                    XCTAssertEqual(target, sessionID, context)
                }
            }
            XCTAssertEqual(undoTokens, 0, context)
        }
        // The backend must independently refuse an address even when its caller already holds a lease.
        XCTAssertTrue(organizer.rename([sessionID: "Must not rename"]).isEmpty, context)
        XCTAssertTrue(organizer.setPinned(true, sessionIDs: [sessionID]).isEmpty, context)
        XCTAssertTrue(organizer.setGroup("Must not regroup", order: 1, sessionIDs: [sessionID]).isEmpty, context)
        let archived = await organizer.archive([sessionID], isAuthorized: { _ in true })
        XCTAssertTrue(archived.archived.isEmpty, context)
        XCTAssertEqual(windows.map(\.workspaceManager.workspaces), beforeWorkspaces, context)
        XCTAssertEqual(windows.map(\.agentModeViewModel.sessionIndex), beforeIndexes, context)
    }

    private func carrierWindow(workspace: WorkspaceModel, entries: [AgentSessionIndexEntry]) async -> WindowState {
        let window = WindowState()
        addTeardownBlock { @MainActor in await window.tearDown() }
        await window.workspaceManager.awaitInitialized()
        // These fixtures prove authority and model mutation, not durable transcript persistence.
        window.agentModeViewModel.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("point-carrier-\(UUID()).json")
        }
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        // Keep every raw carrier claim in the mutation owner, including deliberately repeated
        // tab IDs. Sidebar rendering requires one UI row per tab and is not the proof under test.
        var presentation = workspace
        var presentedTabIDs: Set<UUID> = []
        presentation.composeTabs = workspace.composeTabs.filter { presentedTabIDs.insert($0.id).inserted }
        window.promptManager.loadComposeTabsFromWorkspace(presentation)
        installCarrierIndex(Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }), workspace: workspace, on: window)
        return window
    }

    private func installCarrierIndex(_ entries: [UUID: AgentSessionIndexEntry], workspace: WorkspaceModel, on window: WindowState) {
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        window.agentModeViewModel.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
    }

    private func installCensusBinding(
        _ sessionID: UUID, on session: AgentTabSession, in viewModel: AgentModeViewModel, conflicting: Bool
    ) throws {
        if conflicting {
            XCTAssertEqual(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: session), .conflictingWriter)
            XCTAssertNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session))
            XCTAssertNil(session.persistentSessionBindingIdentity)
            // These read-only census cases deliberately retain evidence of legacy corruption.
            session.testInstallPersistentSessionBinding(sessionID: sessionID)
        } else {
            _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session))
        }
    }

    private func installIdleCarrier(_ sessionID: UUID, tabID: UUID, on window: WindowState, injectConflictingWriter: Bool = false) {
        let live = AgentModeViewModel.TabSession(tabID: tabID)
        if injectConflictingWriter {
            XCTAssertEqual(window.agentModeViewModel.runtimeSessionStore.bindingRejection(sessionID, on: live), .conflictingWriter)
            XCTAssertNil(window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: live))
            XCTAssertNil(live.persistentSessionBindingIdentity)
            live.testInstallPersistentSessionBinding(sessionID: sessionID)
        } else {
            // Archive requires a real workspace-qualified payload writer, not a raw test claim.
            let binding = window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: live)
            XCTAssertEqual(binding?.sessionID, sessionID)
            XCTAssertEqual(binding?.workspaceID, window.workspaceManager.activeWorkspace?.id)
        }
        live.hasLoadedPersistedState = true
        live.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertNil(live.operationAdmissionFailureMessage)
        window.agentModeViewModel.test_installLiveSession(live)
    }

    private func carrierEntry(_ sessionID: UUID, tabID: UUID) -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: sessionID, tabID: tabID, name: "Original", savedAt: Date(timeIntervalSince1970: 0),
            itemCount: 1, autoEditEnabled: false, hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
    }

    private func carrierAdministration(
        windows: [WindowState],
        workspaceID: UUID,
        callerID: UUID = UUID(),
        capabilities: Set<DomainDelegationScopeCapability> = [.observe, .organize, .control],
        threshold: Int = 25,
        makeToken: @escaping () -> String = { UUID().uuidString }
    ) throws -> (
        core: AgentSessionAdministrationCore, scopes: DelegationScopeRuntime,
        scope: DomainDelegationScopeRecord, callerID: UUID, handler: AgentSessionOrganizeOperationHandler
    ) {
        let source = OpenWindowsDelegationProvenanceSource(windows: { windows })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: source)
        let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let pending = try scopes.requestScope(
            requesterSessionID: callerID, requesterTabID: nil, kind: .workspace(workspaceID: workspaceID),
            capabilities: capabilities, guardrails: .init(bulkConfirmationThreshold: threshold), reason: nil, idempotencyKey: nil
        ).get()
        let scope = try scopes.approve(requestID: pending.id).get()
        let core = AgentSessionAdministrationCore(scopes: scopes, projector: projector)
        let handler = AgentSessionOrganizeOperationHandler(
            backend: OpenWindowsAgentSessionOrganizer(windows: { windows }),
            isLeaseCurrent: { scopes.isCurrent($0) }, holdsControl: { $0.grant.capabilities.contains(.control) }, makeToken: makeToken
        )
        core.register(handler)
        return (core, scopes, scope, callerID, handler)
    }

    private func installIndex(_ ids: [UUID], workspace: WorkspaceModel, on window: WindowState) {
        window.agentModeViewModel.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("point-index-\(UUID()).json")
        }
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.promptManager.loadComposeTabsFromWorkspace(workspace)
        let entries = ids.map { id in
            AgentSessionIndexEntry(
                id: id, tabID: UUID(), name: "Indexed", savedAt: Date(timeIntervalSince1970: 0),
                itemCount: 0, autoEditEnabled: false, hasUnknownConversationContent: false,
                isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
        }
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        window.agentModeViewModel.test_installSessionIndexSnapshot(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
            owner: owner, latestOwner: owner, activeWorkspace: workspace
        )
    }

    private func grant(_ kind: DomainDelegationScopeKind, grantee: UUID) -> DomainDelegationScopeGrant {
        .init(
            id: UUID(),
            granteeSessionID: grantee,
            kind: kind,
            capabilities: [.observe, .organize],
            guardrails: .init(),
            origin: .user,
            grantedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func row(_ id: UUID, workspace: UUID, parent: UUID? = nil, live: Bool = true, worktrees: Set<String> = []) -> DelegationSessionProvenance {
        .init(
            sessionID: id,
            workspaceID: workspace,
            parentSessionID: parent,
            createdByOverseerSessionID: nil,
            isLive: live,
            worktreeCount: worktrees.count,
            boundWorktreeIDs: worktrees,
            runState: live ? .idle : .unknown
        )
    }

    @MainActor
    private final class CountingSource: DelegationProvenanceSource {
        var rows: [DelegationSessionProvenance]
        var censusReads = 0
        var individualReads = 0
        init(_ rows: [DelegationSessionProvenance]) {
            self.rows = rows
        }

        func provenance(for sessionID: UUID) -> DelegationSessionProvenance? {
            individualReads += 1
            return rows.first { $0.sessionID == sessionID }
        }

        func allKnownSessions() -> [DelegationSessionProvenance] {
            censusReads += 1
            return rows
        }

        func resetCounts() {
            censusReads = 0
            individualReads = 0
        }
    }
}

@MainActor
final class AgentSessionPointReadScalingTests: XCTestCase {
    func testContextBuilderSaveSkipsEquivalentConfigAndKeepsWorkspaceOwnership() async {
        for rawFollowUp in [nil, "unsupported"] as [String?] {
            let window = WindowState()
            await window.workspaceManager.awaitInitialized()
            let manager = window.workspaceManager
            let promptID = UUID()
            let secondPromptID = UUID()
            let target = ComposeTabState(
                name: "Active target",
                contextBuilder: ContextBuilderTabConfig(
                    instructions: "Active instructions", followUpTypeRaw: rawFollowUp,
                    selectedContextBuilderPromptIDs: [secondPromptID, promptID, secondPromptID]
                )
            )
            var shadow = target
            shadow.name = "Inactive target"
            shadow.contextBuilder.instructions = "Inactive instructions"
            let inactive = WorkspaceModel(
                name: "Inactive workspace", repoPaths: [], ephemeralFlag: true,
                composeTabs: [shadow], activeComposeTabID: shadow.id
            )
            let active = WorkspaceModel(
                name: "Active workspace", repoPaths: [], ephemeralFlag: true,
                composeTabs: [target], activeComposeTabID: target.id
            )
            manager.workspaces = [inactive, active]
            manager.activeWorkspace = active
            window.promptManager.loadComposeTabsFromWorkspace(active)
            let viewModel = window.contextBuilderAgentViewModel
            XCTAssertNotNil(viewModel.sessions[target.id])
            XCTAssertEqual(viewModel.contextBuilderInstructions, "Active instructions")
            XCTAssertEqual(viewModel.selectedFollowUpType, .plan)
            XCTAssertEqual(viewModel.selectedContextBuilderPromptIDs, [promptID, secondPromptID])

            let initialRebuilds = manager.test_sessionCarrierIndexRebuildCount
            manager.pollAndSaveState()
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, initialRebuilds)
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: active.id, tabID: target.id)?.contextBuilder, target.contextBuilder)
            XCTAssertEqual(manager.workspaces.first(where: { $0.id == inactive.id })?.composeTabs.first(where: { $0.id == shadow.id }), shadow)

            viewModel.contextBuilderInstructions = "Edited instructions"
            viewModel.selectedFollowUpType = .review
            viewModel.selectedContextBuilderPromptIDs = [secondPromptID]
            let saved = manager.modelRoutingTab(workspaceID: active.id, tabID: target.id)
            XCTAssertNotNil(saved)
            XCTAssertEqual(saved?.contextBuilder.instructions, "Edited instructions")
            XCTAssertEqual(saved?.contextBuilder.followUpTypeRaw, ContextBuilderFollowUpType.review.rawValue)
            XCTAssertEqual(saved?.contextBuilder.selectedContextBuilderPromptIDs, [secondPromptID])
            XCTAssertEqual(manager.workspaces.first(where: { $0.id == inactive.id })?.composeTabs.first(where: { $0.id == shadow.id }), shadow)
            let changedRebuilds = manager.test_sessionCarrierIndexRebuildCount
            manager.pollAndSaveState()
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, changedRebuilds)
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: active.id, tabID: target.id)?.contextBuilder, saved?.contextBuilder)
            await window.tearDown()
        }
    }

    func testPointReadsVisitOnlyClaimsAndPresentationWritesKeepIdentityIndexes() async {
        for unrelatedCount in [0, 4000] {
            let window = WindowState()
            await window.workspaceManager.awaitInitialized()
            let manager = window.workspaceManager
            let viewModel = window.agentModeViewModel
            let targetID = UUID()
            let target = ComposeTabState(name: "Target", activeAgentSessionID: targetID)
            let unrelated = (0 ..< unrelatedCount).map {
                ComposeTabState(name: "Unrelated \($0)", activeAgentSessionID: UUID())
            }
            let workspace = WorkspaceModel(
                name: "Point read scale", repoPaths: [], ephemeralFlag: true,
                composeTabs: unrelated + [target], activeComposeTabID: target.id
            )
            manager.workspaces = [workspace]
            manager.activeWorkspace = workspace
            window.promptManager.loadComposeTabsFromWorkspace(workspace)
            let entries = workspace.composeTabs.compactMap { tab -> AgentSessionIndexEntry? in
                guard let sessionID = tab.activeAgentSessionID else { return nil }
                return AgentSessionIndexEntry(
                    id: sessionID, tabID: tab.id, name: tab.name,
                    savedAt: Date(timeIntervalSince1970: 0), itemCount: 1,
                    autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                    worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
                )
            }
            let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
            viewModel.test_installSessionIndexSnapshot(
                Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
                owner: owner, latestOwner: owner, activeWorkspace: workspace
            )
            let organizer = OpenWindowsAgentSessionOrganizer(windows: { [window] })
            manager.test_sessionCarrierRowsVisited = 0
            viewModel.test_persistentBindingClaimRowsVisited = 0
            viewModel.test_sidebarSessionRowsBuildCount = 0
            XCTAssertEqual(organizer.states(of: [targetID])[targetID]?.name, "Target")
            XCTAssertLessThanOrEqual(manager.test_sessionCarrierRowsVisited, 3, "Unrelated carriers must not enter a point read")
            XCTAssertEqual(viewModel.test_persistentBindingClaimRowsVisited, 1)
            XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, 0, "Authority lookup must not construct presentation rows")

            let rebuilds = manager.test_sessionCarrierIndexRebuildCount
            window.promptManager.renameComposeTab(target.id, to: "Renamed")
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds)
            XCTAssertEqual(organizer.setPinned(true, sessionIDs: [targetID]), [targetID])
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds)
            XCTAssertEqual(organizer.setGroup("Group", order: 1, sessionIDs: [targetID]), [targetID])
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds)
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspace.id, tabID: target.id)?.name, "Renamed")
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspace.id, tabID: target.id)?.sidebarGroup, "Group")

            // Fresh same-turn identity mutations must invalidate the point result, even for a
            // conflicting claim in a stash rather than an active sidebar row.
            var duplicate = target
            duplicate.id = UUID()
            manager.workspaces[0].stashedTabs.append(StashedTab(tab: duplicate))
            XCTAssertEqual(viewModel.authoritativeLiveSessionStates(for: [targetID])[targetID], .ambiguous)
            manager.workspaces[0].stashedTabs.removeAll()
            let live = AgentModeViewModel.TabSession(tabID: target.id)
            viewModel.test_installLiveSession(live)
            live.testInstallPersistentSessionBinding(sessionID: targetID)
            XCTAssertEqual(viewModel.authoritativeLiveSessionStates(for: [targetID])[targetID], .idle)
            live.testInstallPersistentSessionBinding(sessionID: UUID())
            XCTAssertEqual(viewModel.authoritativeLiveSessionStates(for: [targetID])[targetID], .ambiguous)
            await window.tearDown()
        }
    }

    func testScalarWorktreeBindingReadIsBoundedAndRejectsFreshConflictingClaims() async {
        let window = WindowState()
        await window.workspaceManager.awaitInitialized()
        let manager = window.workspaceManager
        let vm = window.agentModeViewModel
        let sessionID = UUID()
        var target = ComposeTabState(name: "Drawer target", activeAgentSessionID: sessionID)
        target.selection = StoredSelection(selectedPaths: (0 ..< 500).map { "/repo/File\($0).swift" })
        let unrelated = (0 ..< 1000).map { ComposeTabState(name: "Other \($0)", activeAgentSessionID: UUID()) }
        let workspace = WorkspaceModel(
            name: "Drawer scale", repoPaths: [], ephemeralFlag: true,
            composeTabs: unrelated + [target], activeComposeTabID: target.id
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let live = AgentModeViewModel.TabSession(tabID: target.id)
        vm.test_installLiveSession(live)
        live.testInstallPersistentSessionBinding(sessionID: sessionID)
        live.hasLoadedPersistedState = true
        manager.test_sessionCarrierRowsVisited = 0
        vm.test_persistentBindingClaimRowsVisited = 0
        XCTAssertEqual(vm.worktreeBindingState(forAgentSessionID: sessionID, tabID: target.id), .hydrated([]))
        XCTAssertLessThanOrEqual(manager.test_sessionCarrierRowsVisited, 3)
        XCTAssertEqual(vm.test_persistentBindingClaimRowsVisited, 1)

        var duplicate = target
        duplicate.id = UUID()
        manager.workspaces[0].stashedTabs.append(StashedTab(tab: duplicate))
        XCTAssertEqual(vm.worktreeBindingState(forAgentSessionID: sessionID, tabID: target.id), .unavailable)
        manager.workspaces[0].stashedTabs.removeAll()
        let otherWorkspace = WorkspaceModel(name: "Other owner", repoPaths: [], ephemeralFlag: true, composeTabs: [duplicate])
        manager.workspaces.append(otherWorkspace)
        XCTAssertEqual(vm.worktreeBindingState(forAgentSessionID: sessionID, tabID: target.id), .unavailable)
        manager.workspaces.removeLast()
        let secondLive = AgentModeViewModel.TabSession(tabID: UUID())
        vm.test_installLiveSession(secondLive)
        secondLive.testInstallPersistentSessionBinding(sessionID: sessionID)
        XCTAssertEqual(vm.worktreeBindingState(forAgentSessionID: sessionID, tabID: target.id), .unavailable)
        secondLive.testInstallPersistentSessionBinding(sessionID: nil)
        XCTAssertEqual(vm.worktreeBindingState(forAgentSessionID: sessionID, tabID: target.id), .hydrated([]))
        manager.workspaces[0].composeTabs[unrelated.count].activeAgentSessionID = UUID()
        XCTAssertEqual(
            vm.worktreeBindingState(forAgentSessionID: sessionID, tabID: target.id),
            .unavailable,
            "An explicit tab must not bypass a conflicting persisted claim"
        )
        await window.tearDown()
    }

    func testPointMetadataUpdatePreservesOtherRowsAndReadsOnlyTheChangedTab() async {
        let window = WindowState()
        await window.workspaceManager.awaitInitialized()
        let viewModel = window.agentModeViewModel
        let workspace = WorkspaceModel(name: "Metadata delta", repoPaths: [], ephemeralFlag: true)
        let entries = (0 ..< 4000).map { number in
            AgentSessionIndexEntry(
                id: UUID(), tabID: UUID(), name: "Row \(number)",
                savedAt: Date(timeIntervalSince1970: 0), itemCount: 1,
                autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
        }
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
            owner: owner, latestOwner: owner, activeWorkspace: workspace
        )
        let store = viewModel.sessionIndexStore
        var changed = entries[0]
        changed.name = "Renamed"
        store.test_metadataRowsVisited = 0
        store.applyLocalUpsert(changed)
        XCTAssertEqual(store.ownerValidatedEntries(forTabID: changed.tabID).first?.name, "Renamed")
        XCTAssertEqual(store.test_metadataRowsVisited, 1)
        XCTAssertEqual(store.sessionIndex[entries[1].id], entries[1])
        XCTAssertEqual(store.sessionIndex.count, entries.count)
        await window.tearDown()
    }

    func testPointFallbackMatchesSidebarAndMutatesOnlyResolvedSession() async throws {
        for binding in [FallbackOtherBinding.persistedNewer, .liveNewer, .liveOverride] {
            let fixture = await makeFallbackFixture(otherBinding: binding)
            let window = fixture.window
            let manager = window.workspaceManager
            let viewModel = window.agentModeViewModel
            let organizer = OpenWindowsAgentSessionOrganizer(windows: { [window] })
            let expectedID = binding == .liveOverride ? fixture.newerID : fixture.olderID
            let unchangedID = expectedID == fixture.olderID ? fixture.newerID : fixture.olderID
            let originalUnchangedEntry = viewModel.ownerValidatedSessionIndex[unchangedID]
            let workspaceID = fixture.workspaceID
            let rows = try viewModel.sidebarSessions(for: XCTUnwrap(manager.activeWorkspace?.composeTabs))
            XCTAssertEqual(rows.first { $0.tabID == fixture.targetID }?.sessionID, expectedID)
            XCTAssertEqual(viewModel.boundSessionID(for: fixture.targetID), expectedID)
            if binding == .persistedNewer {
                XCTAssertEqual(organizer.states(of: [fixture.newerID])[fixture.newerID]?.tabID, fixture.otherID)
            } else {
                XCTAssertNil(organizer.state(of: fixture.newerID), "Presentation may choose a fallback while raw persisted/live identity remains conflicted")
            }
            if binding == .liveOverride {
                let beforeWorkspaces = manager.workspaces
                let beforeIndex = viewModel.sessionIndex
                XCTAssertNil(organizer.state(of: expectedID))
                XCTAssertTrue(organizer.setPinned(true, sessionIDs: [expectedID]).isEmpty)
                XCTAssertTrue(organizer.setGroup("Rejected group", order: 1, sessionIDs: [expectedID]).isEmpty)
                XCTAssertTrue(organizer.rename([expectedID: "Rejected rename"]).isEmpty)
                XCTAssertEqual(manager.workspaces, beforeWorkspaces)
                XCTAssertEqual(viewModel.sessionIndex, beforeIndex)
                await window.tearDown()
                continue
            }
            XCTAssertEqual(organizer.states(of: [expectedID])[expectedID]?.tabID, fixture.targetID)

            XCTAssertEqual(organizer.setPinned(true, sessionIDs: [expectedID]), [expectedID])
            XCTAssertEqual(organizer.setGroup("Chosen group", order: 1, sessionIDs: [expectedID]), [expectedID])
            XCTAssertEqual(organizer.rename([expectedID: "Renamed chosen session"]), [expectedID])
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: fixture.targetID)?.name, "Renamed chosen session")
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: fixture.targetID)?.isPinned, true)
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: fixture.targetID)?.sidebarGroup, "Chosen group")
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: fixture.otherID)?.name, "Other tab")
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: fixture.otherID)?.isPinned, false)
            XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: fixture.otherID)?.sidebarGroup)
            XCTAssertEqual(viewModel.ownerValidatedSessionIndex[expectedID]?.name, "Renamed chosen session")
            XCTAssertEqual(viewModel.ownerValidatedSessionIndex[unchangedID], originalUnchangedEntry)
            XCTAssertEqual(viewModel.sessions[fixture.targetID]?.activeAgentSessionID, expectedID)
            await window.tearDown()
        }
    }

    func testPointFallbackRechecksPresentationButRefusesConflictingMutationClaims() async throws {
        for unrelatedCount in [0, 4000] {
            let fixture = await makeFallbackFixture(otherBinding: .liveOverride, unrelatedCount: unrelatedCount)
            let window = fixture.window
            let manager = window.workspaceManager
            let viewModel = window.agentModeViewModel
            let organizer = OpenWindowsAgentSessionOrganizer(windows: { [window] })
            manager.workspaces[0].stashedTabs.append(StashedTab(tab: ComposeTabState(name: "Archived claim", activeAgentSessionID: fixture.newerID)))
            manager.workspaces.append(WorkspaceModel(
                name: "Inactive claim", repoPaths: [], ephemeralFlag: true,
                composeTabs: [ComposeTabState(name: "Inactive", activeAgentSessionID: fixture.newerID)]
            ))
            let orphan = AgentModeViewModel.TabSession(tabID: UUID())
            orphan.testInstallPersistentSessionBinding(sessionID: fixture.newerID)
            viewModel.test_installLiveSession(orphan)

            manager.test_sessionCarrierRowsVisited = 0
            viewModel.sessionIndexStore.test_metadataRowsVisited = 0
            XCTAssertEqual(viewModel.preferredActiveSidebarEntry(for: fixture.targetID, workspaceID: fixture.workspaceID)?.id, fixture.newerID)
            XCTAssertEqual(manager.test_sessionCarrierRowsVisited, 3, "Only the competing active, archived, and inactive claims should be visited")
            XCTAssertEqual(viewModel.sessionIndexStore.test_metadataRowsVisited, 2, "Only this tab's competing metadata should be visited")
            XCTAssertNil(organizer.state(of: fixture.newerID), "Archived, inactive and orphan claims must not become an arbitrary active mutation address")
            XCTAssertEqual(viewModel.boundSessionID(for: fixture.targetID), fixture.newerID)

            // A same-turn live rebind must change the fallback immediately, even though the
            // metadata and persisted bindings have not changed.
            let other = try XCTUnwrap(viewModel.sessions[fixture.otherID])
            other.testInstallPersistentSessionBinding(sessionID: fixture.newerID)
            XCTAssertEqual(viewModel.preferredActiveSidebarEntry(for: fixture.targetID, workspaceID: fixture.workspaceID)?.id, fixture.olderID)
            XCTAssertEqual(organizer.state(of: fixture.olderID)?.tabID, fixture.targetID)
            XCTAssertNil(organizer.state(of: fixture.newerID), "A live rebind does not erase the other physical claimants")
            XCTAssertEqual(viewModel.boundSessionID(for: fixture.targetID), fixture.olderID)
            // Archived fallback keeps its own metadata preference; active shadowing is separate.
            XCTAssertEqual(AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: fixture.targetID, tabName: nil, entries: viewModel.sessionIndexStore.ownerValidatedEntries(forTabID: fixture.targetID))?.id, fixture.newerID)

            other.testInstallPersistentSessionBinding(sessionID: nil)
            XCTAssertEqual(viewModel.preferredActiveSidebarEntry(for: fixture.targetID, workspaceID: fixture.workspaceID)?.id, fixture.olderID)
            manager.workspaces[0].composeTabs[1].activeAgentSessionID = nil
            XCTAssertEqual(viewModel.preferredActiveSidebarEntry(for: fixture.targetID, workspaceID: fixture.workspaceID)?.id, fixture.newerID)
            XCTAssertEqual(viewModel.boundSessionID(for: fixture.targetID), fixture.newerID)
            await window.tearDown()
        }
    }

    private enum FallbackOtherBinding {
        case persistedNewer
        case liveNewer
        case liveOverride
    }

    private func makeFallbackFixture(
        otherBinding: FallbackOtherBinding,
        unrelatedCount: Int = 0
    ) async -> (window: WindowState, workspaceID: UUID, targetID: UUID, otherID: UUID, olderID: UUID, newerID: UUID) {
        let window = WindowState()
        await window.workspaceManager.awaitInitialized()
        let manager = window.workspaceManager
        let viewModel = window.agentModeViewModel
        viewModel.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("point-fallback-\(UUID()).json")
        }
        let olderID = UUID()
        let newerID = UUID()
        let overrideID = UUID()
        let target = ComposeTabState(name: "Fallback tab")
        let other = ComposeTabState(name: "Other tab", activeAgentSessionID: otherBinding == .liveNewer ? overrideID : newerID)
        let unrelated = (0 ..< unrelatedCount).map {
            ComposeTabState(name: "Unrelated \($0)", activeAgentSessionID: UUID())
        }
        let workspace = WorkspaceModel(
            name: "Competing fallback", repoPaths: [], ephemeralFlag: true,
            composeTabs: [target, other] + unrelated, activeComposeTabID: target.id
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        window.promptManager.loadComposeTabsFromWorkspace(workspace)
        let targetLive = AgentModeViewModel.TabSession(tabID: target.id)
        viewModel.test_installLiveSession(targetLive)
        if otherBinding != .persistedNewer {
            let otherLive = AgentModeViewModel.TabSession(tabID: other.id)
            otherLive.testInstallPersistentSessionBinding(sessionID: otherBinding == .liveNewer ? newerID : overrideID)
            viewModel.test_installLiveSession(otherLive)
        }
        var entries = unrelated.map { tab in
            AgentSessionIndexEntry(
                id: tab.activeAgentSessionID!, tabID: tab.id, name: tab.name,
                savedAt: Date(timeIntervalSince1970: 0), itemCount: 1,
                autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
        }
        entries += [(olderID, "Older metadata", 1.0), (newerID, "Newer metadata", 2.0)].map { id, name, timestamp in
            AgentSessionIndexEntry(
                id: id, tabID: target.id, name: name,
                savedAt: Date(timeIntervalSince1970: timestamp), itemCount: 1,
                autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
        }
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
            owner: owner, latestOwner: owner, activeWorkspace: workspace
        )
        return (window, workspace.id, target.id, other.id, olderID, newerID)
    }
}
