import Darwin
import Foundation
import os
@testable import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

private func collectACPEvents(
    _ stream: AsyncStream<NormalizedAgentRuntimeEvent>,
    firstEvent: XCTestExpectation,
    terminal: XCTestExpectation? = nil
) -> Task<[NormalizedAgentRuntimeEvent], Never> {
    Task {
        var events: [NormalizedAgentRuntimeEvent] = []
        for await event in stream {
            events.append(event)
            if events.count == 1 { firstEvent.fulfill() }
            if case .terminal = event { terminal?.fulfill() }
        }
        return events
    }
}

final class ACPAgentSessionControllerHostTests: XCTestCase {
    func testIdleRetirementClaimProtectsActivePromptsAndLatePermissions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPIdleRetirement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("provider.py")
        try #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            if method == "initialize":
                result = {"agentCapabilities": {"loadSession": True}}
            elif method in ("session/new", "session/load"):
                result = {"sessionId": "restored"}
            elif method == "session/prompt":
                result = {"stopReason": "end_turn"}
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let provider = FixtureProvider(providerID: .antigravity, script: script.path, observations: directory.path)
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        let host = RecordingHost(expectsManualPermission: true)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let stream = await controller.currentEventsStream()
            // Pause the reconnect caller between the actor probe and its final
            // synchronous admission. A whole prompt can run in that interval.
            let initialClaim = await controller.claimIdleRetirement()
            let priorClaim = try XCTUnwrap(initialClaim)
            try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Routine wake")) {
                let duringPrompt = await controller.claimIdleRetirement()
                XCTAssertNil(duringPrompt, "An acknowledged prompt has not reached terminal settlement yet")
            }
            XCTAssertFalse(priorClaim.commit(), "A new prompt superseded the idle probe")
            // A completed turn ends at its terminal event; the warm session keeps its stream open.
            for await event in stream {
                if case .terminal = event { break }
            }

            let pending = await controller.claimIdleRetirement()
            let claim = try XCTUnwrap(pending)
            await controller.handlePermissionRequest(id: .int(42), params: [
                "sessionId": "restored", "toolCall": ["toolCallId": "late", "status": "completed"]
            ])
            XCTAssertFalse(claim.commit())
            let inventory = await controller.antigravityToolInventory
            XCTAssertEqual(inventory, .empty)
            let blocked = await controller.claimIdleRetirement()
            XCTAssertNil(blocked, "The pending permission alone must block retirement after end_turn")
            let permissions = await controller.permissionStorageKeyByApprovalID.count
            XCTAssertEqual(permissions, 1)
            await controller.cancelPendingPermissionRequestsLocally()
            let fresh = await controller.claimIdleRetirement()
            XCTAssertTrue(try XCTUnwrap(fresh).commit())
            let prepared = await controller.prepareForNextTurn()
            XCTAssertFalse(prepared, "A committed claim must exclude work before shutdown starts")
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testIdleRetirementClaimBlocksOpenAndUncertainAntigravityToolInventory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPIdleInventory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("provider.py")
        try #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            result = {"sessionId": "restored"} if method == "session/new" else {"stopReason": "end_turn"} if method == "session/prompt" else {}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let provider = FixtureProvider(providerID: .antigravity, script: script.path, observations: directory.path)
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            await controller.handleNotification(method: "session/update", params: [
                "sessionId": "restored",
                "update": ["sessionUpdate": "tool_call", "toolCallId": "cafe\u{0301}", "status": "running"]
            ], inboundSequence: 1)
            let openInventory = await controller.antigravityToolInventory
            XCTAssertEqual(openInventory, .open)
            let whileOpen = await controller.claimIdleRetirement()
            XCTAssertNil(whileOpen)

            // Canonically equivalent Unicode spellings are distinct opaque tool IDs.
            await controller.handleNotification(method: "session/update", params: [
                "sessionId": "restored",
                "update": ["sessionUpdate": "tool_call_update", "toolCallId": "caf\u{00E9}", "status": "completed"]
            ], inboundSequence: 2)
            let stillOpen = await controller.antigravityToolInventory
            XCTAssertEqual(stillOpen, .open)
            let stillBlocked = await controller.claimIdleRetirement()
            XCTAssertNil(stillBlocked)

            await controller.handleNotification(method: "session/update", params: [
                "sessionId": "restored",
                "update": ["sessionUpdate": "tool_call_update", "toolCallId": "cafe\u{0301}", "status": "completed"]
            ], inboundSequence: 3)
            let clearedInventory = await controller.antigravityToolInventory
            XCTAssertEqual(clearedInventory, .empty)
            let afterClose = await controller.claimIdleRetirement()
            XCTAssertNotNil(afterClose)

            // Malformed update leaves open-tool inventory uncertain and invalidates prior idle claim.
            await controller.handleNotification(method: "session/update", params: ["sessionId": "restored"], inboundSequence: 4)
            let uncertainInventory = await controller.antigravityToolInventory
            XCTAssertEqual(uncertainInventory, .uncertain)
            XCTAssertFalse(try XCTUnwrap(afterClose).commit())
            let whileUncertain = await controller.claimIdleRetirement()
            XCTAssertNil(whileUncertain)
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testLoadedHistoryAndEndedProcessLeaveNoOpenAntigravityTools() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPLoadedInventory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("provider.py")
        // The replayed call was interrupted in an earlier process, so no terminal update follows.
        try #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            result = {"agentCapabilities": {"loadSession": True}} if method == "initialize" else {}
            if method == "session/load":
                update = {"sessionUpdate": "tool_call", "toolCallId": "interrupted", "status": "in_progress"}
                print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "restored", "update": update}}), flush=True)
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let provider = FixtureProvider(providerID: .antigravity, script: script.path, observations: directory.path)
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let loaded = await controller.antigravityToolInventory
            XCTAssertEqual(loaded, .empty, "Replayed history cannot be running in this process")
            let claim = await controller.claimIdleRetirement()
            XCTAssertNotNil(claim)

            // A call made by this process still counts, and its status is matched like the tool policy's.
            for (sequence, status) in ["In_Progress", "Completed", "in_progress"].enumerated() {
                await controller.handleNotification(method: "session/update", params: [
                    "sessionId": "restored",
                    "update": ["sessionUpdate": "tool_call", "toolCallId": "live", "status": status]
                ], inboundSequence: UInt64(100 + sequence))
                let inventory = await controller.antigravityToolInventory
                XCTAssertEqual(inventory, status == "Completed" ? .empty : .open, status)
            }
            await controller.shutdown()
            let ended = await controller.antigravityToolInventory
            XCTAssertEqual(ended, .empty, "No native tool outlives the process that ran it")
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testPromptUsageRejectsMalformedCountersAndOverflowingTotals() async throws {
        let provider = FixtureProvider(providerID: .antigravity, script: "/dev/null", observations: "/dev/null")
        let request = ACPRunRequest(
            agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil
        )
        let host = RecordingHost()
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host)
        let valid = await controller.messageStopResult(
            from: ["usage": ["inputTokens": 100, "cachedReadTokens": 30, "cachedWriteTokens": 5]],
            sessionID: "fixture", stopReason: nil
        )
        XCTAssertEqual(valid.contextUsedTokens, 135)
        for raw in ["1e100", "9223372036854775808", "1.5", "true", "-1"] {
            let invalid = try await controller.messageStopResult(
                from: ["usage": [
                    "inputTokens": JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed),
                    "cachedReadTokens": 5,
                    "outputTokens": 4
                ]],
                sessionID: "fixture", stopReason: nil
            )
            XCTAssertNil(invalid.promptTokens, raw)
            XCTAssertNil(invalid.contextUsedTokens, raw)
            XCTAssertEqual(invalid.completionTokens, 4)
        }
        for key in ["cachedReadTokens", "cachedWriteTokens"] {
            let overflow = await controller.messageStopResult(
                from: ["usage": ["inputTokens": Int.max, key: 1]], sessionID: "fixture", stopReason: nil
            )
            XCTAssertNil(overflow.contextUsedTokens)
            XCTAssertEqual(overflow.promptTokens, Int.max)
        }
        await controller.shutdown()
    }

    func testACPBootstrapRefusesDevinNewAndColdResumeWithoutFixtureOptIn() async throws {
        for resumeID in [nil, "persisted-devin-session"] as [String?] {
            let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ACPRefusal-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            let recordURL = workspace.appendingPathComponent("requests.jsonl")
            let script = workspace.appendingPathComponent("server.py")
            try "import os\nopen(os.environ['OBS_FILE'], 'w').write('launched')\n".write(to: script, atomically: true, encoding: .utf8)
            let provider = FixtureProvider(providerID: .devin, script: script.path, observations: recordURL.path)
            let request = ACPRunRequest(agentKind: .devin, modelString: nil, workspacePath: workspace.path, resumeSessionID: resumeID, attachments: [], taskLabelKind: nil)
            let host = RecordingHost()
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host)
            let expectedMode: ACPSessionConfiguration.Mode = resumeID.map { .load(existingSessionID: $0) } ?? .new
            XCTAssertEqual(host.initialSessionConfiguration()?.mode, expectedMode)
            XCTAssertEqual(host.initialSessionConfiguration()?.workingDirectory, workspace.path)
            do {
                _ = try await controller.bootstrap()
                XCTFail("Discovery and cold resume must fail closed without an explicit fixture permit")
            } catch {
                XCTAssertTrue(error is ProviderProcessLaunchPolicy.Refusal, "Unexpected refusal: \(error)")
            }
            let identity = await controller.currentProviderSessionIdentity()
            XCTAssertNil(identity.runtimeSessionID)
            XCTAssertEqual(identity.loadSessionID, resumeID)
            await controller.shutdown()
            XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path), "Refusal must precede ACP initialization")
        }
    }

    @MainActor
    func testAntigravityBootstrapRefusesYoloRevokedDuringEnvironmentResolution() async throws {
        try await assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: false)
    }

    @MainActor
    func testAntigravityBootstrapCannotSpawnAfterShutdownDuringEnvironmentResolution() async throws {
        try await assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: true)
    }

    @MainActor
    private func assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: Bool) async throws {
        let entered = expectation(description: "bootstrap is resolving the launch environment")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        let host = RecordingHost(beforeFilter: {
            entered.fulfill()
            for await _ in release {
                break
            }
        })
        let provider = FixtureProvider(providerID: .antigravity, script: "/dev/null", observations: "/dev/null")
        let request = ACPRunRequest(
            agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil,
            attachments: [], taskLabelKind: nil, autoApproveAllToolPermissions: true
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
        var yoloEnabled = true
        let bootstrap = Task {
            try await controller.bootstrap(permitsLaunch: { @MainActor in yoloEnabled == request.autoApproveAllToolPermissions })
        }
        await fulfillment(of: [entered], timeout: 5)
        if shutdown {
            await controller.shutdown()
        } else {
            yoloEnabled = false
        }
        continuation.finish()
        switch await bootstrap.result {
        case .success:
            XCTFail("Bootstrap must stop before launching the stale request")
        case let .failure(error):
            XCTAssertTrue(error is CancellationError, "Expected launch refusal, got \(error)")
        }
        XCTAssertFalse(host.events().contains("register"), "A refused launch must not spawn or register a process")
        await controller.shutdown()
    }

    func testAntigravitySteeringKeepsTheSuccessorRunningAcrossTheEarlierPromptResponse() async throws {
        try await exerciseAntigravitySteering(stop: false)
    }

    func testAntigravityStopCancelsAfterOverlappingSteering() async throws {
        try await exerciseAntigravitySteering(stop: true)
    }

    func testAntigravitySuccessorSettlesWhenTheEarlierPromptNeverReplies() async throws {
        try await exerciseAntigravitySteering(stop: false, omitEarlierResponse: true)
    }

    func testAntigravityTransportExitDuringAcknowledgmentDoesNotEmitSuccess() async throws {
        try await exerciseAntigravitySteering(stop: false, exitDuringAcknowledgment: true)
    }

    func testOpenCodeTransportExitDuringAcknowledgmentLeavesControllerFailed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPResponseExit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("provider.py")
        let signal = directory.appendingPathComponent("exit")
        try #"""
        import json, sys, time
        from pathlib import Path
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            result = {"sessionId": "fixture"} if method == "session/new" else {}
            if method == "session/prompt":
                result = {"stopReason": "end_turn"}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
            if method == "session/prompt":
                deadline = time.monotonic() + 15
                while not Path(__file__).with_name("exit").exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                sys.exit(3)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let provider = FixtureProvider(providerID: .openCode, script: script.path, observations: signal.path)
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let terminal = XCTestExpectation(description: "Transport failed during acknowledgment")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: XCTestExpectation(description: "First event"), terminal: terminal)
            let message = AgentMessage(systemPrompt: "", userMessage: "Reply once")
            try await controller.prompt(message, acknowledgeBeforeTerminal: {
                do { try Data().write(to: signal) } catch { XCTFail("Could not request fixture exit: \(error)") }
                let outcome = await XCTWaiter.fulfillment(of: [terminal], timeout: 10)
                XCTAssertEqual(outcome, .completed)
            })
            do {
                try await controller.prompt(message)
                XCTFail("A dead provider must not admit a successor prompt")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("was failed"), error.localizedDescription)
            }
            await controller.shutdown()
            let terminalStates = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminalStates, [.failed])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func exerciseAntigravitySteering(stop: Bool, omitEarlierResponse: Bool = false, exitDuringAcknowledgment: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravitySteering-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-acp-fixture")
        let exitSignal = directory.appendingPathComponent("exit-after-response")
        try #"""
        #!/usr/bin/python3
        import json, sys, time
        from pathlib import Path
        exit_during_ack = \#(exitDuringAcknowledgment ? "True" : "False")
        exit_signal = Path(__file__).with_name("exit-after-response")
        stop = \#(stop ? "True" : "False")
        omit_earlier_response = \#(omitEarlierResponse ? "True" : "False")
        first = second = None
        def send(**frame):
            print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
        def settle(request_id, reason):
            send(id=request_id, result={"stopReason": reason})
        def update(kind, **fields):
            send(method="session/update", params={"sessionId": "fixture", "update": {"sessionUpdate": kind, **fields}})
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "session/new":
                send(id=request_id, result={"sessionId": "fixture"})
            elif method == "session/prompt" and first is None:
                first = request_id
                update("tool_call", toolCallId="timer", name="schedule", title="Timer", status="in_progress")
            elif method == "session/prompt" and second is None:
                second = request_id
                if not omit_earlier_response:
                    settle(first, "end_turn")
                update("agent_message_chunk", content={"type": "text", "text": "ACK"})
                update("tool_call_update", toolCallId="timer", name="schedule", status="completed", rawOutput="TIMER")
                if not stop:
                    update("agent_message_chunk", content={"type": "text", "text": "TIMER"})
                    settle(second, "end_turn")
                    if exit_during_ack:
                        deadline = time.monotonic() + 15
                        while not exit_signal.exists() and time.monotonic() < deadline:
                            time.sleep(0.01)
                        sys.exit(3)
            elif method == "session/cancel":
                assert stop and second is not None, "steering must send prompt before any cancel"
                settle(second, "cancelled")
            elif request_id is not None:
                send(id=request_id, result={})
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let provider = AntigravityACPAgentProvider(
            executablePath: script.path, harnessPath: nil, installedRuntime: { nil }, prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ), includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Earlier prompt started streaming")
            let terminal = XCTestExpectation(description: "Owning prompt terminal")
            let acknowledgment = XCTestExpectation(description: "Owning prompt acknowledged before terminal")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent, terminal: terminal)
            let firstReturned = XCTestExpectation(description: "Earlier prompt returned")
            let first = Task {
                defer { firstReturned.fulfill() }
                try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Start timer"), acknowledgeBeforeTerminal: {
                    if omitEarlierResponse { XCTFail("A retired request must not acknowledge a missing response") }
                })
            }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start a tool")
                await controller.shutdown()
                return
            }
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            let secondReturned = XCTestExpectation(description: "Successor prompt returned")
            let second = Task {
                defer { secondReturned.fulfill() }
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Reply ACK"),
                    writeReceipt: receipt, steeringActivePrompt: true, acknowledgeBeforeTerminal: {
                        acknowledgment.fulfill()
                        if exitDuringAcknowledgment {
                            do { try Data().write(to: exitSignal) } catch { XCTFail("Could not signal fixture exit: \(error)") }
                            let failedDuringAck = await XCTWaiter.fulfillment(of: [terminal], timeout: 10)
                            XCTAssertEqual(failedDuringAck, .completed)
                        }
                    }
                )
            }
            if stop {
                guard await XCTWaiter.fulfillment(of: [firstReturned], timeout: 15) == .completed else {
                    XCTFail("The earlier prompt did not settle before Stop")
                    await controller.shutdown()
                    return
                }
                await controller.cancelPrompt()
            }
            if !exitDuringAcknowledgment {
                let acknowledgedInOrder = await XCTWaiter.fulfillment(of: [acknowledgment, terminal], timeout: 15, enforceOrder: true)
                XCTAssertEqual(acknowledgedInOrder, .completed)
            }
            let remaining = stop ? [secondReturned] : [firstReturned, secondReturned]
            guard await XCTWaiter.fulfillment(of: remaining, timeout: 15) == .completed else {
                XCTFail("The overlapping prompts did not settle")
                await controller.shutdown()
                return
            }
            try await second.value
            if omitEarlierResponse {
                do {
                    try await first.value
                    XCTFail("No response was sent for the earlier prompt")
                } catch ACPAgentSessionController.SupersededPromptFailure.acknowledgedSuccessor {}
            } else {
                try await first.value
            }
            XCTAssertTrue(receipt.wasWritten)
            let lateReceipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Too late to steer"),
                    writeReceipt: lateReceipt, steeringActivePrompt: true,
                    acknowledgeBeforeTerminal: { XCTFail("Pre-write refusal must not acknowledge input") }
                )
                XCTFail("A settled prompt cannot be steered")
            } catch {
                XCTAssertFalse(lateReceipt.mayHaveBeenWritten)
            }
            await controller.shutdown()
            let captured = await events.value
            let timerID = ACPRuntimeEventParsing.stableInvocationUUID(rawValue: "timer")
            guard case let .stream(start)? = captured.first else { return XCTFail("Expected the timer start") }
            XCTAssertEqual(start.type, "tool_call")
            XCTAssertEqual(start.toolInvocationID, timerID)
            var observed: [String] = []
            for event in captured.dropFirst() {
                switch event {
                case let .stream(result):
                    if result.type == "tool_result", result.toolInvocationID == timerID {
                        observed.append("timer completed")
                    }
                    if let text = result.text, result.type == "content" {
                        observed.append(text)
                    }
                    if result.type == "message_stop" {
                        observed.append("message_stop")
                    }
                case let .terminal(state, _):
                    XCTAssertEqual(state, exitDuringAcknowledgment ? .failed : stop ? .cancelled : .completed)
                    observed.append("terminal")
                default: break
                }
            }
            XCTAssertEqual(
                observed,
                exitDuringAcknowledgment ? ["ACK", "timer completed", "TIMER", "terminal"]
                    : stop ? ["ACK", "timer completed", "message_stop", "terminal"] : ["ACK", "timer completed", "TIMER", "message_stop", "terminal"]
            )
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    #if DEBUG
        private func replayAntigravity(_ updates: [[String: Any]], mcp: Bool, interactive: Bool = false) async throws -> [AIStreamResult] {
            let names = ACPToolNameResolution(
                isRepoPromptServerIdentifier: { RepoPromptToolNameResolver.isRepoPromptServerIdentifier($0) },
                canonicalRepoPromptToolName: { RepoPromptToolNameResolver.canonicalRepoPromptToolName($0) },
                isRepoPromptToolNameWithServerPrefix: { RepoPromptToolNameResolver.isRepoPromptToolNameWithServerPrefix($0) }
            )
            let provider = AntigravityACPAgentProvider(
                executablePath: "/usr/bin/true", harnessPath: nil, installedRuntime: { nil },
                prepareSessionHome: { throw CocoaError(.fileWriteNoPermission) }, toolNames: names,
                installedCLI: { "/usr/bin/true" }, includeRepoPromptMCPServer: mcp,
                operation: interactive ? .agentMode : (mcp ? .contextBuilder : .chat)
            )
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost())
            let packets: [(String, [String: Any])] = updates.map { ("session/update", ["sessionId": "current", "update": $0]) }
            let events = await controller.test_replayNotifications(packets, sessionID: "current", loadReplay: false)
            await controller.shutdown()
            let results: [AIStreamResult] = events.compactMap {
                guard case let .stream(result) = $0 else { return nil }
                return result
            }
            if results.contains(where: { $0.type == "error" }) {
                do {
                    try await controller.checkAntigravityHeadlessToolUsage()
                    XCTFail("A late tool report must invalidate the session even after shutdown")
                } catch AIProviderError.invalidConfiguration {}
            } else {
                try await controller.checkAntigravityHeadlessToolUsage()
            }
            return results
        }

        func testHeadlessAntigravityRejectsNativeCallsEvenWithoutApprovalOrVisibleResults() async throws {
            let call = ["sessionUpdate": "tool_call", "toolCallId": "one", "name": "run_command", "title": "read_file (RepoPromptCE)", "rawInput": "private-input"]
            let answer = ["sessionUpdate": "agent_message_chunk", "content": "untrusted output"]
            for mcp in [true, false] {
                for update in [
                    call,
                    ["sessionUpdate": "tool_call_update", "toolCallId": "unknown", "status": "in_progress"],
                    ["sessionUpdate": "usage_update", "rawOutput": "private-input", "toolCallId": "hidden"]
                ] {
                    let results = try await replayAntigravity([update, answer], mcp: mcp)
                    XCTAssertEqual(results.map(\.type), ["error"])
                    let text = try XCTUnwrap(results.first?.text)
                    XCTAssertTrue(text.contains("unexpected tool call"))
                    XCTAssertFalse(text.contains("private-input"))
                }
            }
            for mcp in [true, false] {
                let interactive = try await replayAntigravity([call, answer], mcp: mcp, interactive: true)
                XCTAssertEqual(interactive.map(\.type), ["tool_call", "content"])
            }
        }

        func testOnlyContextBuilderAcceptsQualifiedRepoPromptCallsAndTheirOwnUpdates() async throws {
            let call = ["sessionUpdate": "tool_call", "toolCallId": "one", "name": "mcp_RepoPromptCE_read_file", "title": "Run mcp_RepoPromptCE_read_file", "kind": "other"]
            let done = ["sessionUpdate": "tool_call_update", "toolCallId": "one", "status": "COMPLETED", "rawOutput": "result"]
            let answer = ["sessionUpdate": "agent_message_chunk", "content": "answer"]
            let allowed = try await replayAntigravity([call, done, answer], mcp: true)
            XCTAssertEqual(allowed.map(\.type), ["tool_call", "tool_result", "content"])
            XCTAssertEqual(allowed.first?.toolName, "mcp__RepoPromptCE__read_file")
            let chat = try await replayAntigravity([call, done, answer], mcp: false)
            XCTAssertEqual(chat.map(\.type), ["error"])
            let replayed = try await replayAntigravity([call, done, done, answer], mcp: true)
            XCTAssertEqual(replayed.map(\.type), ["tool_call", "tool_result", "error"])
            for title in ["read_file (RepoPromptCEGrokRuntime)", "file_search (RepoPromptCE)", "mcp__RepoPromptCEGrokRuntime__read_file", "Run mcp_RepoPromptCEGrokRuntime_read_file"] {
                var mismatch = call
                mismatch["title"] = title
                let rejected = try await replayAntigravity([mismatch, answer], mcp: true)
                XCTAssertEqual(rejected.map(\.type), ["error"], title)
            }
            for name in ["mcp_RepoPromptCE_other_read_file", "mcp__RepoPromptCEGrokRuntime__read_file", "read_file", "mcp_RepoPromptCE_file_search", "run_command"] {
                var update = done
                update["toolName"] = name
                let rejected = try await replayAntigravity([call, update, answer], mcp: true)
                XCTAssertEqual(rejected.map(\.type), ["tool_call", "error"], name)
            }
        }
    #endif

    func testAntigravityVerifiesCompoundSelectionAndMapsTheAdvertisedEditMode() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravitySelection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-acp-fixture")
        let observations = directory.appendingPathComponent("requests.jsonl")
        try #"""
        #!/usr/bin/python3
        import json, sys
        base, level, mode = "gemini-pro", "high", "default"
        def selector(key, current, allowed):
            return {"id": key, "category": key, "type": "select", "currentValue": current,
                    "options": [{"value": value, "name": value} for value in allowed]}
        def configuration():
            return {"configOptions": [
                selector("model", base, ["gemini-pro", "gemini-flash"]),
                selector("thought_level", level, ["low", "high", "xhigh"]),
                selector("mode", mode, ["default", "accept-edits", "auto", "plan", "yolo"])]}
        for line in sys.stdin:
            request = json.loads(line)
            with open(r"\#(observations.path)", "a", encoding="utf-8") as output:
                output.write(json.dumps(request) + "\n")
            method = request.get("method")
            if "id" not in request: continue
            if method == "session/new":
                result = {"sessionId": "antigravity-fixture", **configuration(),
                          "models": {"availableModels": [
                              {"modelId": "gemini-pro-high", "name": "Pro (High)"},
                              {"modelId": "gemini-flash-low", "name": "Flash (Low)"},
                              {"modelId": "gemini-flash-xhigh", "name": "Flash (XHigh)"}]}}
            elif method == "session/set_config_option":
                params = request["params"]
                if params["configId"] == "model":
                    base, level = "gemini-flash", "low"
                elif params["configId"] == "mode":
                    assert params["value"] in ["default", "accept-edits", "yolo"]
                    mode = params["value"]
                result = configuration()
            elif method == "session/prompt":
                result = {"stopReason": "end_turn"}
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let provider = AntigravityACPAgentProvider(
            executablePath: script.path,
            harnessPath: nil,
            installedRuntime: { nil },
            prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let fullAccess = OSAllocatedUnfairLock(initialState: true)
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: RecordingHost(),
            diagnosticSink: { event in
                guard case let .outboundJSON(line) = event,
                      let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      frame["method"] as? String == "session/prompt"
                else { return }
                fullAccess.withLock { $0 = false }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        controller.updateAntigravityFullAccessAuthority { fullAccess.withLock { $0 } }
        do {
            _ = try await controller.bootstrap()
            let initial = await controller.currentDiscoveredSessionModels()
            XCTAssertEqual(initial?.currentModelRaw, "gemini-pro-high")
            XCTAssertEqual(initial?.options.map(\.rawValue), ["gemini-pro-high", "gemini-flash-low", "gemini-flash-xhigh"])
            try await controller.setSessionModel("gemini-flash-low")
            try await controller.applyAntigravityPermissionMode("default", yolo: false)
            try await controller.applyAntigravityPermissionMode("auto_edit", yolo: false, allowPrivilegeIncrease: false)
            let defaultAfterProfileChange = await controller.hasConfiguredAntigravityPermissionMode("default", yolo: false)
            XCTAssertTrue(defaultAfterProfileChange, "A programmatic profile change cannot grant Auto Edit")
            try await controller.applyAntigravityPermissionMode("auto_edit", yolo: false, isCurrent: { false })
            let defaultAfterStaleUpdate = await controller.hasConfiguredAntigravityPermissionMode("default", yolo: false)
            XCTAssertTrue(defaultAfterStaleUpdate, "A queued stale mode update cannot change the current selection")
            try await controller.applyAntigravityPermissionMode("auto_edit", yolo: false)
            let autoEditIsConfigured = await controller.hasConfiguredAntigravityPermissionMode("auto_edit", yolo: false)
            XCTAssertTrue(autoEditIsConfigured)
            try await controller.applyAntigravityPermissionMode("yolo", yolo: true)
            let yoloRequest = ACPRunRequest(
                agentKind: .antigravity, modelString: nil, workspacePath: directory.path,
                resumeSessionID: nil, attachments: [], taskLabelKind: nil,
                sessionModeID: "yolo", autoApproveAllToolPermissions: true
            )
            let canSteer = await controller.isCompatibleWith(request: yoloRequest, forActiveSteering: true)
            let canReuse = await controller.isCompatibleWith(request: yoloRequest)
            XCTAssertTrue(canSteer, "Use the granted live permission mode for the current turn")
            XCTAssertFalse(canReuse, "A fresh Yolo turn requires the appropriate launch configuration")

            // Host auto-approval can be cleared before the restrictive native mode is verified.
            await controller.setAutoApproveAllToolPermissions(false)
            let revokedReceipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(AgentMessage(userMessage: "Revoked"), writeReceipt: revokedReceipt)
                XCTFail("Revoking Full Access before the write must refuse the elevated prompt")
            } catch is CancellationError {}
            XCTAssertFalse(fullAccess.withLock { $0 }, "The fixture withdrew authority at the pipe write boundary")
            XCTAssertFalse(revokedReceipt.wasWritten)
            let beforeDowngrade = try recordedMethods(at: observations)
            XCTAssertFalse(beforeDowngrade.contains("session/prompt"))

            try await controller.applyAntigravityPermissionMode("default", yolo: false, allowPrivilegeIncrease: false)
            let defaultIsRestored = await controller.hasConfiguredAntigravityPermissionMode("default", yolo: false)
            XCTAssertTrue(defaultIsRestored, "A restrictive transition replaces a broader live mode")
            try await controller.prompt(AgentMessage(userMessage: "Safe"))
            let afterDowngrade = try recordedMethods(at: observations)
            XCTAssertEqual(afterDowngrade.filter { $0 == "session/prompt" }, ["session/prompt"])
            let selected = await controller.currentDiscoveredSessionModels()
            XCTAssertEqual(selected?.currentModelRaw, "gemini-flash-low")

            do {
                try await controller.setSessionModel("gemini-flash-xhigh")
                XCTFail("The base model alone must not confirm a reasoning-variant selection.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("did not confirm"), error.localizedDescription)
            }
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityBootstrapKeepsRawFramesOutOfTimeoutDiagnostics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("agy-acp-fixture")
        let warning = "W0906 123 local_connection.py:42] Retrying connection"
        let marker = "raw-websocket-fixture-payload"
        try #"""
        #!/bin/sh
        printf '%s\n' '\#(warning)' 'I0906 123 local_connection.py:42] RAW WS MSG: {"content":"\#(marker)"}' >&2
        while IFS= read -r line; do :; done
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let provider = AntigravityACPAgentProvider(
            executablePath: script.path,
            harnessPath: nil,
            installedRuntime: { nil },
            prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: request,
            host: RecordingHost(),
            diagnosticSink: { event in
                if case let .stderrLine(line) = event {
                    XCTAssertFalse(line.contains(marker))
                }
            },
            requestTimeouts: .init(bootstrapSeconds: 2),
            allowsProviderProcessLaunchForTesting: true
        )
        do {
            _ = try await controller.bootstrap()
            XCTFail("The fixture never responds to initialize.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(warning), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains(marker))
        }
        await controller.shutdown()
    }

    func testAntigravityUnexpectedExitSurfacesLastStderrDiagnosticWithoutTranscriptSystemEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityExitStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let startupInfo = "I1121 13:38:11.713540 8556827392 main.py:80] Starting AGY ACP Server..."
        let fatalError = "E1121 13:38:11.900000 8556827392 main.py:99] OAuth token refresh failed: invalid_grant"
        let rawMarker = "raw-websocket-exit-payload"
        let unterminatedError = "fatal: missing credentials without trailing newline"

        let cases: [(name: String, scriptBody: String, exitCode: Int32, expectedStderr: String)] = [
            (
                name: "discarded-frame-after-error",
                scriptBody: #"""
                #!/bin/sh
                printf '%s\n' '\#(startupInfo)' '\#(fatalError)' 'I1121 13:38:11.901000 8556827392 local_connection.py:42] RAW WS MSG: {"content":"\#(rawMarker)"}' >&2
                exit 7
                """#,
                exitCode: 7,
                expectedStderr: fatalError
            ),
            (
                name: "unterminated-stderr-flushed-on-exit",
                scriptBody: #"""
                #!/bin/sh
                printf '%s\n' '\#(startupInfo)' >&2
                printf '%s' '\#(unterminatedError)' >&2
                exit 9
                """#,
                exitCode: 9,
                expectedStderr: unterminatedError
            )
        ]

        for testCase in cases {
            let script = directory.appendingPathComponent("agy-exit-\(testCase.name)")
            try testCase.scriptBody.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

            let provider = AntigravityACPAgentProvider(
                executablePath: script.path,
                harnessPath: nil,
                installedRuntime: { nil },
                prepareSessionHome: { directory },
                toolNames: ACPToolNameResolution(
                    isRepoPromptServerIdentifier: { _ in false },
                    canonicalRepoPromptToolName: { _ in nil },
                    isRepoPromptToolNameWithServerPrefix: { _ in false }
                ),
                includeRepoPromptMCPServer: false
            )
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            final class StderrRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var storage: [String] = []
                var lines: [String] {
                    lock.withLock { storage }
                }

                func append(_ line: String) {
                    lock.withLock { storage.append(line) }
                }
            }
            let recordedDiagnostics = StderrRecorder()
            let controller = try ACPAgentSessionController(
                provider: provider,
                runRequest: request,
                host: RecordingHost(),
                diagnosticSink: { event in
                    if case let .stderrLine(line) = event {
                        XCTAssertFalse(line.contains(rawMarker))
                        recordedDiagnostics.append(line)
                    }
                },
                requestTimeouts: .init(bootstrapSeconds: 5),
                allowsProviderProcessLaunchForTesting: true
            )

            let events = await controller.events
            let collected = Task { () -> [AIStreamResult] in
                var results: [AIStreamResult] = []
                for await event in events {
                    if case let .stream(result) = event {
                        results.append(result)
                    }
                }
                return results
            }

            do {
                _ = try await controller.bootstrap()
                XCTFail("Expected unexpected exit for \(testCase.name)")
            } catch {
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("code \(testCase.exitCode)"), description)
                XCTAssertTrue(description.contains(testCase.expectedStderr), description)
                XCTAssertFalse(description.contains(rawMarker), description)
            }

            await controller.shutdown()
            let results = await collected.value
            XCTAssertFalse(results.contains { $0.type == "system" }, "Unexpected system events for \(testCase.name): \(results)")
            XCTAssertTrue(
                results.contains {
                    $0.type == "error"
                        && ($0.text?.contains("code \(testCase.exitCode)") == true)
                        && ($0.text?.contains(testCase.expectedStderr) == true)
                        && ($0.text?.contains(rawMarker) == false)
                },
                "Expected error event with stderr preview for \(testCase.name), got: \(results)"
            )
            XCTAssertTrue(recordedDiagnostics.lines.contains(startupInfo))
            XCTAssertTrue(recordedDiagnostics.lines.contains(testCase.expectedStderr))
        }
    }

    func testRequiredHostRoutesLaunchAndReadsRegistryAtSelectionTime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPHost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        let observations = directory.appendingPathComponent("observations")
        try #"""
        import json, os, sys
        with open(os.environ['OBS_FILE'], 'w') as output:
            output.write(os.environ.get('FIXTURE_ROUTE', 'missing'))
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get('method')
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'session-one'}
            elif method == 'session/set_model':
                result = {'_meta': {'model': {'Ok': request['params']['modelId']}}}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let clearing = expectation(description: "original shutdown entered host cleanup")
        let joined = expectation(description: "second shutdown joined original producer")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let host = RecordingHost(beforeClear: {
            clearing.fulfill()
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        })
        host.setSnapshot("old")
        let provider = FixtureProvider(providerID: .grokBuild, script: script.path, observations: observations.path)
        let request = ACPRunRequest(agentKind: .grokBuild, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: host,
            diagnosticSink: { event in
                if case .info("Joining ACP controller shutdown") = event { joined.fulfill() }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        XCTAssertEqual(host.events(), ["configuration", "preflight-init"])
        do {
            _ = try await controller.bootstrap()
            XCTAssertEqual(try String(contentsOf: observations, encoding: .utf8), "carrier")
            XCTAssertEqual(Array(host.events().prefix(6)), ["configuration", "preflight-init", "filter", "carrier", "preflight-launch", "register"])
            do {
                try await controller.setSessionModel("new")
                XCTFail("A model absent from the current registry must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("not in the discovered model set"))
            }
            host.setSnapshot("new")
            try await controller.setSessionModel("new")
            XCTAssertGreaterThanOrEqual(host.events().count(where: { $0 == "registry" }), 2)
            let original = Task { await controller.shutdown() }
            await fulfillment(of: [clearing], timeout: 10)
            let repeated = Task { await controller.shutdown() }
            repeated.cancel()
            await fulfillment(of: [joined], timeout: 10)
            XCTAssertFalse(host.events().contains("clear"), "The original host cleanup is still suspended")
            release.continuation.yield(())
            await repeated.value
            XCTAssertTrue(host.events().contains("clear"), "A cancelled waiter must still join actual shutdown completion")
            await original.value
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        } catch {
            release.continuation.finish()
            await controller.shutdown()
            throw error
        }
    }

    /// #1699: Devin's retryable `EmptyResponse` fails only the turn. The live process and session
    /// stay open, nothing is cancelled or resent, and the next explicit prompt runs in that session.
    /// A steer already waiting on the turn when the error lands is refused, as after any failed turn.
    func testDevinEmptyResponseFailsTheTurnButKeepsTheSessionForTheNextPrompt() async throws {
        for (retryable, steers) in [(true, false), (false, false), (true, true)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPEmptyResponse-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let script = directory.appendingPathComponent("server.py")
            let observations = directory.appendingPathComponent("requests.jsonl")
            try #"""
            import json, os, sys
            prompts = 0
            held = None
            for line in sys.stdin:
                request = json.loads(line)
                with open(os.environ['OBS_FILE'], 'a') as output:
                    output.write(json.dumps(request) + '\n')
                if request.get('method') == 'session/cancel' and held is not None:
                    error = json.loads(os.environ['FIXTURE_PROMPT_ERROR'])
                    print(json.dumps({'jsonrpc': '2.0', 'id': held, 'error': error}), flush=True)
                    held = None
                    continue
                if 'id' not in request: continue
                method = request.get('method')
                reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': {}}
                if method == 'initialize':
                    reply['result'] = {'agentCapabilities': {}}
                elif method == 'session/new':
                    reply['result'] = {'sessionId': 'devin-session'}
                elif method == 'session/prompt':
                    prompts += 1
                    if prompts == 1 and \#(steers ? "True" : "False"):
                        held = request['id']
                        continue
                    if prompts == 1:
                        del reply['result']
                        reply['error'] = json.loads(os.environ['FIXTURE_PROMPT_ERROR'])
                    else:
                        reply['result'] = {'stopReason': 'end_turn'}
                print(json.dumps(reply), flush=True)
            """#.write(to: script, atomically: true, encoding: .utf8)
            let promptError: [String: Any] = [
                "code": -32021,
                "message": "The model ended its turn without a response. Send a message to continue.",
                "data": ["cognition.ai/errorKind": "empty_response", "cognition.ai/retryable": retryable]
            ]
            var provider = FixtureProvider(providerID: .grokBuild, script: script.path, observations: observations.path)
            provider.promptError = try String(decoding: JSONSerialization.data(withJSONObject: promptError), as: UTF8.self)
            provider.promptErrorClassifier = makeDevinProvider()
            let host = RecordingHost(allowsDiagnostics: true)
            let request = ACPRunRequest(agentKind: .grokBuild, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
            addTeardownBlock { await controller.shutdown() }
            _ = try await controller.bootstrap()
            let message = AgentMessage(systemPrompt: "", userMessage: "Run the tools", resumeSessionID: nil)

            let firstEvents = await controller.events
            let firstPrompt = Task { try await controller.prompt(message) }
            if steers {
                var sent = false
                for _ in 0 ..< 100 where !sent {
                    sent = try recordedMethods(at: observations).contains("session/prompt")
                    if !sent { try await Task.sleep(nanoseconds: 20_000_000) }
                }
                do {
                    try await controller.interruptActivePromptForSteering()
                    XCTFail("A steer waiting on the turn when the provider ends it must be refused")
                } catch {}
            }
            do {
                try await firstPrompt.value
                XCTFail("The provider error must fail the turn")
            } catch {
                XCTAssertEqual(error is ACPSessionPreservingPromptFailure, retryable, "\(error)")
            }
            let firstTerminal = await terminalEvent(in: firstEvents)
            XCTAssertEqual(firstTerminal?.state, .failed)
            let reusable = await controller.hasReusableSession
            let retained = await controller.retainsSessionAfterLastPromptFailure
            XCTAssertEqual(reusable, retryable)
            XCTAssertEqual(retained, retryable)
            let methods = try recordedMethods(at: observations)
            XCTAssertEqual(methods.count(where: { $0 == "session/prompt" }), 1, "The failed turn must never be resent")

            guard retryable else {
                XCTAssertTrue(try XCTUnwrap(firstTerminal?.errorText).contains("cognition.ai"), "Unclassified errors keep today's detail")
                let retired = await controller.isRetired
                XCTAssertTrue(retired)
                var cancelled = false
                for _ in 0 ..< 100 where !cancelled {
                    cancelled = try recordedMethods(at: observations).contains("session/cancel")
                    if !cancelled { try await Task.sleep(nanoseconds: 50_000_000) }
                }
                XCTAssertTrue(cancelled, "An ordinary prompt failure still cancels the provider turn")
                continue
            }
            XCTAssertEqual(firstTerminal?.errorText, DevinACPAgentProvider.emptyResponseUserMessage)
            do {
                try await controller.interruptActivePromptForSteering()
                XCTFail("Steering into the failed turn's run must be refused, as after any failed turn")
            } catch {}
            let prepared = await controller.prepareForNextTurn()
            XCTAssertTrue(prepared)
            let secondEvents = await controller.events
            try await controller.prompt(message)
            let secondTerminal = await terminalEvent(in: secondEvents)
            XCTAssertEqual(secondTerminal?.state, .completed)
            let retainedAfterSuccess = await controller.retainsSessionAfterLastPromptFailure
            XCTAssertFalse(retainedAfterSuccess)
            let allMethods = try recordedMethods(at: observations)
            XCTAssertEqual(allMethods.count(where: { $0 == "initialize" }), 1, "The next prompt must reuse the live process")
            XCTAssertEqual(allMethods.count(where: { $0 == "session/new" }), 1)
            XCTAssertEqual(allMethods.count(where: { $0 == "session/prompt" }), 2)
            XCTAssertFalse(allMethods.contains("session/load"))
            XCTAssertEqual(allMethods.count(where: { $0 == "session/cancel" }), steers ? 1 : 0, "Only the steer cancels")
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 1)
        }
    }

    func testDevinStderrStaysOutOfTheTranscriptButReachesDiagnostics() async throws {
        let warning = "2026-10-01T16:04:15.144229Z  WARN run_acp_server: [MCP] environment variable 'MISSING' is not set"
        let directory = try makeStderrFixtureDirectory()
        let diagnostics = StderrDiagnosticRecorder()
        let controller = try makeDevinStderrController(
            directory: directory,
            sessionNew: ["print(\(Self.pythonLiteral(warning)), file=sys.stderr, flush=True)"],
            diagnostics: diagnostics
        )
        let collected = await collectStreamResults(from: controller)

        _ = try await controller.bootstrap()
        try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "hi", resumeSessionID: nil), request: makeDevinStderrRequest(directory))
        for _ in 0 ..< 500 where !diagnostics.lines.contains(warning) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.shutdown()
        let results = await collected.value

        XCTAssertEqual(diagnostics.lines, [warning])
        XCTAssertFalse(results.contains { $0.type == "system" }, "Process stderr must never become transcript content")
        XCTAssertFalse(results.compactMap(\.text).joined().contains(warning))
    }

    func testDroppingIdleControllerFinishesStreamAndClearsExpectedPID() async throws {
        let directory = try makeStderrFixtureDirectory()
        let cleared = expectation(description: "retired the dropped controller's PID")
        let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
        func openStream() async throws -> AsyncStream<NormalizedAgentRuntimeEvent> {
            let controller = try makeDevinStderrController(directory: directory, sessionNew: [
                "reply['result'] = {'sessionId': 'fixture'}"
            ], host: host)
            _ = try await controller.bootstrap()
            return await controller.events
        }
        let events = try await openStream()
        let finished = expectation(description: "stream finished without an explicit shutdown")
        let reader = Task {
            for await _ in events {}
            finished.fulfill()
        }
        defer { reader.cancel() }
        await fulfillment(of: [finished, cleared], timeout: 5)
        XCTAssertEqual(host.events().filter { $0 == "register" || $0 == "clear" }, ["register", "clear"])
    }

    func testMalformedLineAfterPromptReplyCannotResurrectTransport() async throws {
        let directory = try makeStderrFixtureDirectory()
        let controller = try makeDevinStderrController(directory: directory, sessionNew: [
            "reply['result'] = {'sessionId': 'fixture'}",
            "print(json.dumps(reply), flush=True)",
            "sys.stdin.readline()",
            "sys.stdin.readline()",
            "os._exit(0)"
        ])
        _ = try await controller.bootstrap()
        let id = await controller.nextRequestID
        let written = expectation(description: "prompt written")
        let receipt = ACPAgentSessionController.PromptWriteReceipt { written.fulfill() }
        let prompt = Task {
            try await controller.prompt(AgentMessage(userMessage: "Start"), writeReceipt: receipt)
        }
        guard await XCTWaiter.fulfillment(of: [written], timeout: 5) == .completed else {
            return XCTFail("Fixture did not receive prompt")
        }
        let events = await controller.events
        let finished = expectation(description: "one failed terminal and end of stream")
        let reader = Task {
            var states: [AgentSessionRunState] = []
            for await event in events {
                if case let .terminal(state, _) = event { states.append(state) }
            }
            finished.fulfill()
            return states
        }
        let chunk = """
        {"jsonrpc":"2.0","id":\(id),"result":{"stopReason":"end_turn"}}
        not-json
        also-invalid

        """
        await controller.handleStdoutChunk(Data(chunk.utf8))
        try await prompt.value
        await fulfillment(of: [finished], timeout: 5)
        reader.cancel()
        let terminals = await reader.value
        XCTAssertEqual(terminals, [.failed])
        let state = await controller.state
        XCTAssertEqual(state, .failed)
        let invalidLines = await controller.invalidACPLineCount
        XCTAssertEqual(invalidLines, 1)
    }

    func testIdleProtocolViolationFinishesEventsAndClearsPIDBeforeShutdown() async throws {
        let directory = try makeStderrFixtureDirectory()
        let host = RecordingHost(allowsDiagnostics: true)
        let controller = try makeDevinStderrController(directory: directory, sessionNew: [
            "reply['result'] = {'sessionId': 'fixture'}",
            "print(json.dumps(reply), flush=True)",
            "sys.stdin.readline()",
            "print('not-json', flush=True)",
            "sys.stdin.readline()",
            "os._exit(0)"
        ], host: host)
        _ = try await controller.bootstrap()
        XCTAssertEqual(host.events().count(where: { $0 == "register" }), 1)
        let events = await controller.events
        let finished = expectation(description: "protocol failure finalized the idle transport")
        let collect = Task {
            var terminals: [AgentSessionRunState] = []
            for await event in events {
                if case let .terminal(state, _) = event { terminals.append(state) }
            }
            finished.fulfill()
            return terminals
        }
        try await controller.sendJSONLine(["method": "fixture/invalid"])
        await fulfillment(of: [finished], timeout: 5)
        collect.cancel()
        let terminals = await collect.value
        XCTAssertEqual(terminals, [.failed])
        XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        let process = await controller.process
        XCTAssertNil(process)
        await controller.shutdown()
        XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        XCTAssertEqual(host.events().count(where: { $0 == "finish" }), 1)
    }

    func testProcessExitAndShutdownReleaseAllThreePipesWhileHandlesAreRetained() async throws {
        for unexpectedExit in [true, false] {
            let directory = try makeStderrFixtureDirectory()
            let controller = try makeDevinStderrController(directory: directory, sessionNew: [
                "reply['result'] = {'sessionId': 'fixture'}",
                "print(json.dumps(reply), flush=True)",
                "sys.stdin.readline()",
                "os._exit(7)"
            ])
            _ = try await controller.bootstrap()
            let installed = await controller.process
            let process = try XCTUnwrap(installed)
            let descriptors = try [XCTUnwrap(process.stdin), process.stdout, process.stderr].map { handle in
                var info = Darwin.stat()
                XCTAssertEqual(fstat(handle.fileDescriptor, &info), 0)
                return (fd: handle.fileDescriptor, inode: info.st_ino)
            }
            if unexpectedExit {
                let events = await controller.events
                let finished = expectation(description: "unexpected exit retired the transport")
                let collect = Task {
                    for await _ in events {}
                    finished.fulfill()
                }
                defer { collect.cancel() }
                try await controller.sendJSONLine(["method": "fixture/exit"])
                await fulfillment(of: [finished], timeout: 5)
            } else {
                await controller.shutdown()
            }
            func remaining() -> Int {
                // The numeric fd can already have been reused by another test.
                descriptors.count(where: { endpoint in
                    var info = Darwin.stat()
                    return fstat(endpoint.fd, &info) == 0 && info.st_ino == endpoint.inode
                })
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while remaining() > 0, ContinuousClock.now < deadline {
                await Task.yield()
            }
            withExtendedLifetime(process) { XCTAssertEqual(remaining(), 0, "unexpectedExit=\(unexpectedExit)") }
            let current = await controller.process
            XCTAssertNil(current)
            await controller.shutdown()
        }
    }

    func testDevinProcessFailureKeepsTheFinalUnterminatedStderrLine() async throws {
        let directory = try makeStderrFixtureDirectory()
        let controller = try makeDevinStderrController(
            directory: directory,
            sessionNew: ["sys.stderr.write('permission denied while reading test config')", "sys.stderr.flush()", "os._exit(7)"]
        )
        let collected = await collectStreamResults(from: controller)

        do {
            _ = try await controller.bootstrap()
            XCTFail("session/new never completes; the process exited")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("permission denied while reading test config"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("code 7"), error.localizedDescription)
        }
        await controller.shutdown()
        let results = await collected.value
        XCTAssertFalse(results.contains { $0.type == "system" })
    }

    func testDevinProcessFailureDoesNotWaitForADescendantHoldingStderrOpen() async throws {
        let directory = try makeStderrFixtureDirectory()
        let controller = try makeDevinStderrController(
            directory: directory,
            sessionNew: [
                "if os.fork() == 0:",
                "    time.sleep(8)",
                "    os._exit(0)",
                "os.write(sys.stderr.fileno(), b'permission denied while reading test config')",
                "os._exit(7)"
            ]
        )
        let collected = await collectStreamResults(from: controller)
        let started = ContinuousClock.now

        do {
            _ = try await controller.bootstrap()
            XCTFail("session/new never completes; the process exited")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("permission denied while reading test config"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("code 7"), error.localizedDescription)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(6), "Failure must not wait for the descendant's stderr EOF")
        await controller.shutdown()
        _ = await collected.value
    }

    private func makeStderrFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPDevinStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeDevinStderrRequest(_ directory: URL) -> ACPRunRequest {
        ACPRunRequest(agentKind: .devin, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
    }

    private func makeDevinStderrController(
        directory: URL,
        sessionNew: [String],
        diagnostics: StderrDiagnosticRecorder? = nil,
        host: RecordingHost = RecordingHost(allowsDiagnostics: true)
    ) throws -> ACPAgentSessionController {
        let script = directory.appendingPathComponent("server.py")
        let body = sessionNew.map { "        \($0)" }.joined(separator: "\n")
        try """
        import json, os, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            if 'id' not in request: continue
            method = request.get('method')
            reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': {}}
            if method == 'initialize':
                reply['result'] = {'agentCapabilities': {}}
            elif method == 'session/new':
        \(body)
                reply['result'] = {'sessionId': 'devin-session'}
            elif method == 'session/prompt':
                reply['result'] = {'stopReason': 'end_turn'}
            print(json.dumps(reply), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        var provider = FixtureProvider(
            providerID: .devin,
            script: script.path,
            observations: directory.appendingPathComponent("requests.jsonl").path
        )
        provider.stderrDisposition = .diagnosticsOnly
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: makeDevinStderrRequest(directory),
            host: host,
            diagnosticSink: { event in
                if case let .stderrLine(line) = event { diagnostics?.append(line) }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        addTeardownBlock { [weak controller] in await controller?.shutdown() }
        return controller
    }

    private func collectStreamResults(from controller: ACPAgentSessionController) async -> Task<[AIStreamResult], Never> {
        let events = await controller.events
        return Task {
            var results: [AIStreamResult] = []
            for await event in events {
                if case let .stream(result) = event { results.append(result) }
            }
            return results
        }
    }

    private static func pythonLiteral(_ text: String) -> String {
        String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    private func terminalEvent(in events: AsyncStream<NormalizedAgentRuntimeEvent>) async -> (state: AgentSessionRunState, errorText: String?)? {
        for await event in events {
            if case let .terminal(state, errorText) = event { return (state, errorText) }
        }
        return nil
    }

    private func makeDevinProvider() -> DevinACPAgentProvider {
        DevinACPAgentProvider(
            config: DevinAgentConfig(additionalPathHints: []),
            repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration(name: "fixture-host", command: "/usr/bin/true"),
            launchResolver: DevinACPLaunchResolver(
                launchEnvironmentProvider: { _ in ACPLaunchEnvironment(environment: [:]) },
                supplementalPathProvider: { $0 },
                environmentFilter: { value, _ in value },
                failureRecorder: { _, _ in }
            ),
            isolateForeignMCPImports: false,
            toolNames: ACPToolNameResolution(isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil }, isRepoPromptToolNameWithServerPrefix: { _ in false }),
            permissionArguments: { _ in [] },
            prepareIntegration: { _, _, _, _ in throw CancellationError() },
            cleanupIntegration: { _ in }
        )
    }
}

private func recordedMethods(at url: URL) throws -> [String] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
        let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        return request?["method"] as? String
    }
}

private struct FixtureProvider: ACPAgentProvider, ACPDirectSessionModelProvider {
    let providerID: ACPProviderID
    let script: String
    let observations: String
    var emitsFixtureText = false
    var responseText: String?
    var promptError: String?
    /// Classifies prompt errors with Devin's shipped rules.
    var promptErrorClassifier: DevinACPAgentProvider?
    /// Overrides the default stderr classification, as Devin does.
    var stderrDisposition: ACPStderrLineDisposition?

    func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for _: ACPRunRequest) throws -> ACPLaunchConfiguration {
        var environment = ["OBS_FILE": observations]
        if let responseText {
            environment["FIXTURE_RESPONSE"] = responseText
        }
        if let promptError {
            environment["FIXTURE_PROMPT_ERROR"] = promptError
        }
        return ACPLaunchConfiguration(providerID: providerID, command: "/usr/bin/python3", arguments: ["-u", script], environment: environment, workingDirectory: nil, additionalPathHints: [], enableDebugLogging: false)
    }

    func makeSessionConfiguration(for request: ACPRunRequest, mcpServer: RepoPromptMCPServerConfiguration) throws -> ACPSessionConfiguration {
        XCTAssertEqual(mcpServer.name, "fixture-host")
        let workingDirectory = request.workspacePath ?? FileManager.default.temporaryDirectory.path
        let mode: ACPSessionConfiguration.Mode = if let resume = request.resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            .load(existingSessionID: resume)
        } else {
            .new
        }
        return ACPSessionConfiguration(mode: mode, workingDirectory: workingDirectory, mcpServers: [])
    }

    func buildPromptBlocks(for message: AgentMessage, request _: ACPRunRequest) throws -> [[String: Any]] {
        message.userMessage.isEmpty ? [] : [["type": "text", "text": message.userMessage]]
    }

    func normalizeSessionUpdate(_ update: [String: Any], sessionID _: String) -> [NormalizedAgentRuntimeEvent] {
        guard emitsFixtureText, let text = update["fixtureText"] as? String else { return [] }
        return [.stream(AIStreamResult(type: "content", text: text))]
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }

    func stderrLineDisposition(_ line: String) -> ACPStderrLineDisposition {
        stderrDisposition ?? (shouldEmitStderrLine(line) ? .transcript : .diagnosticsOnly)
    }

    func sessionPreservingPromptFailure(forResponseError error: [String: Any]) -> ACPSessionPreservingPromptFailure? {
        promptErrorClassifier?.sessionPreservingPromptFailure(forResponseError: error)
    }

    func parseDirectSessionModelSnapshot(from _: [String: Any]) -> ACPProviderModelSnapshotResult {
        .absent
    }

    func parseDirectSessionEffortReport(from _: [[String: Any]], sessionID _: String, options _: [AgentModelOption]) -> ACPDirectSessionEffortReport? {
        nil
    }

    func makeDirectModelSelectionRequest(sessionID: String, baseModelRaw: String, reasoningEffortRaw _: String?) -> ACPDirectModelSelectionRequest {
        ACPDirectModelSelectionRequest(method: "session/set_model", params: ["sessionId": sessionID, "modelId": baseModelRaw], expectedConfirmationModelRaw: baseModelRaw)
    }

    func parseDirectModelSelectionAcknowledgement(_ result: [String: Any], for request: ACPDirectModelSelectionRequest) -> ACPDirectModelSelectionAcknowledgement {
        let confirmed = ((result["_meta"] as? [String: Any])?["model"] as? [String: Any])?["Ok"] as? String
        return confirmed == request.expectedConfirmationModelRaw
            ? .confirmed(effortConfirmed: false)
            : .ambiguous(description: "fixture expected Ok \(request.expectedConfirmationModelRaw)")
    }

    func directModelSelectionRejection(forResponseError _: [String: Any]) -> ACPDirectModelSelectionRejection? {
        nil
    }
}

private final class RecordingHost: ACPAgentSessionHost, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var snapshot: ACPDiscoveredSessionModels?
    private var initialConfiguration: ACPSessionConfiguration?
    private let clearedExpectation: XCTestExpectation?
    private let allowsDiagnostics: Bool
    private let expectsManualPermission: Bool
    private let beforeClear: (@Sendable () async -> Void)?

    private let beforeFilter: (@Sendable () async -> Void)?

    init(
        clearedExpectation: XCTestExpectation? = nil,
        allowsDiagnostics: Bool = false,
        expectsManualPermission: Bool = false,
        beforeClear: (@Sendable () async -> Void)? = nil,
        beforeFilter: (@Sendable () async -> Void)? = nil
    ) {
        self.beforeFilter = beforeFilter
        self.clearedExpectation = clearedExpectation
        self.allowsDiagnostics = allowsDiagnostics
        self.expectsManualPermission = expectsManualPermission
        self.beforeClear = beforeClear
    }

    private func record(_ event: String) {
        lock.withLock { recorded.append(event) }
    }

    func events() -> [String] {
        lock.withLock { recorded }
    }

    func initialSessionConfiguration() -> ACPSessionConfiguration? {
        lock.withLock { initialConfiguration }
    }

    func setSnapshot(_ raw: String) {
        let option = AgentModelOption(rawValue: raw, displayName: raw, description: nil, isPlaceholderDefault: false, isProviderDefault: false)
        lock.withLock { snapshot = ACPDiscoveredSessionModels(options: [option], currentModelRaw: nil) }
    }

    var applicationVersion: String {
        "fixture"
    }

    var repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration {
        record("configuration")
        return RepoPromptMCPServerConfiguration(name: "fixture-host", command: "/usr/bin/true")
    }

    var cursorAutoModelRaw: String {
        "auto"
    }

    func preflightInjectedMCPServers(in configuration: ACPSessionConfiguration) throws {
        lock.withLock {
            initialConfiguration = configuration
            recorded.append("preflight-init")
        }
    }

    func preflightInjectedMCPServers(in _: ACPSessionConfiguration, environment: [String: String]) throws {
        XCTAssertEqual(environment["FIXTURE_ROUTE"], "carrier")
        record("preflight-launch")
    }

    func mcpClientNameHint(for _: AgentProviderKind) -> String? {
        "fixture-client"
    }

    func displayName(for _: AgentProviderKind) -> String {
        "Fixture"
    }

    func normalizedModelParameterSelections(_ selections: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
        selections
    }

    func canonicalParameterModelRaw(_ raw: String, providerID _: ACPProviderID) -> String {
        raw
    }

    func parameterIdentityMatches(_: ACPModelParameterSelection, providerID _: ACPProviderID, baseModelRaw _: String, kind _: ACPModelParameterKind) -> Bool {
        XCTFail("Unexpected identity lookup")
        return false
    }

    func recognizedDevinPermissionMode(_: String?) -> Bool {
        XCTFail("Unexpected Devin policy")
        return false
    }

    func normalizedDevinPermissionMode(_ mode: String?) -> String? {
        mode
    }

    func devinThinkingSelection(for _: String) -> ACPDevinThinkingSelection? {
        XCTFail("Unexpected Devin lookup")
        return nil
    }

    func grokDecomposition(raw: String, options: [AgentModelOption]) -> ACPGrokModelDecomposition? {
        options.first(where: { $0.rawValue == raw }).map { ACPGrokModelDecomposition(base: $0, explicitEffort: nil) }
    }

    func grokCompoundRaw(base: String, effort _: CodexReasoningEffort?) -> String {
        base
    }

    func resolvedModelSnapshot(for _: ACPProviderID) -> ACPDiscoveredSessionModels? {
        record("registry")
        return lock.withLock { snapshot }
    }

    func publishDiscoveredModels(_: ACPDiscoveredSessionModels, for _: ACPProviderID) {
        record("publish")
    }

    func filterEnvironment(_ environment: [String: String], launchConfiguration _: ACPLaunchConfiguration, kind _: AgentProviderKind) async -> [String: String] {
        record("filter")
        await beforeFilter?()
        var result = environment
        result["FIXTURE_ROUTE"] = "filtered"
        return result
    }

    func mergingCurrentCarrier(into environment: [String: String]) -> [String: String] {
        record("carrier")
        var result = environment
        result["FIXTURE_ROUTE"] = "carrier"
        return result
    }

    func registerExpectedAgentPID(_: pid_t, clientName: String, runID _: UUID?) async {
        XCTAssertEqual(clientName, "fixture-client")
        record("register")
    }

    func finishControllerResources() async {
        record("finish")
    }

    func clearExpectedAgentPID(_: pid_t, clientName: String, runID _: UUID?) async {
        XCTAssertEqual(clientName, "fixture-client")
        await beforeClear?()
        record("clear")
        clearedExpectation?.fulfill()
    }

    func permissionIsAutoSelectable(optionID _: String?, providerID _: ACPProviderID) -> Bool {
        XCTFail("Unexpected permission policy")
        return false
    }

    func permissionOneTimeAllow(options: [(optionID: String, kind: String)], providerID: ACPProviderID) -> String? {
        if expectsManualPermission, providerID == .antigravity, options.isEmpty { return nil }
        XCTFail("Unexpected permission policy")
        return nil
    }

    func permissionOneTimeReject(options _: [(optionID: String, kind: String)]) -> String? {
        XCTFail("Unexpected permission policy")
        return nil
    }

    #if DEBUG
        func diagnosticErrorKind(_: Error) -> String {
            "fixture"
        }

        func recordRunRoutingEvent(runID _: UUID, event: String, fields _: [String: String]) async {
            if allowsDiagnostics {
                record("routing:\(event)")
            } else {
                XCTFail("Unexpected diagnostics")
            }
        }
    #endif
}

final class ACPCLIProviderExecutionTests: XCTestCase {
    func testInjectedConfigurationIsResolvedPerRequestAndTerminalStreamsReleaseEachProcess() async throws {
        for consumer in Consumer.allCases {
            let fixture = try makeFixture(consumer: consumer, holdPrompt: false)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let cleared = expectation(description: "\(consumer) terminal processes released")
            cleared.expectedFulfillmentCount = 2
            let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
            var configuredModels: [AIModel] = []
            let cli = makeCLI(consumer: consumer, fixture: fixture.provider, host: host) { model in
                configuredModels.append(model)
                return model == consumer.model("second") ? "second" : "first"
            }
            XCTAssertTrue(configuredModels.isEmpty, "Construction must not eagerly snapshot request policy")
            for name in ["first", "second"] {
                let result = try await cli.completeMessage(AIMessage(systemPrompt: "", userMessage: "Execute"), model: consumer.model(name), maxTokens: nil)
                XCTAssertEqual(result.text, name, "Injected config must reach the actual provider process for this request")
            }
            await fulfillment(of: [cleared], timeout: 10)
            await cli.dispose()
            await cli.dispose()
            XCTAssertEqual(configuredModels, [consumer.model("first"), consumer.model("second")])
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 2)
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 2)
            let methods = try recordedMethods(at: fixture.observations)
            XCTAssertEqual(methods.count(where: { $0 == "session/new" }), 2)
            XCTAssertEqual(methods.count(where: { $0 == "session/prompt" }), 2)
            XCTAssertFalse(methods.contains("session/load"), "CLI requests must not resume an earlier conversation")
        }
    }

    func testCancellingCLIConsumptionDisposesTheExistingHeadlessController() async throws {
        for consumer in Consumer.allCases {
            let fixture = try makeFixture(consumer: consumer, holdPrompt: true)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let cleared = expectation(description: "\(consumer) cancelled process released")
            let content = expectation(description: "\(consumer) partial content received")
            let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
            let cli = makeCLI(consumer: consumer, fixture: fixture.provider, host: host) { _ in "partial" }
            let stream = try await cli.streamMessage(AIMessage(systemPrompt: "", userMessage: "Wait for cancellation"), model: consumer.model("partial"), maxTokens: nil)
            let execution = Task {
                do {
                    for try await result in stream {
                        if result.type == "content", result.text == "partial" {
                            content.fulfill()
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        XCTFail("Unexpected stream failure: \(error)")
                    }
                }
            }
            await fulfillment(of: [content], timeout: 10)
            execution.cancel()
            _ = await execution.result
            await fulfillment(of: [cleared], timeout: 10)
            await cli.dispose()
            await cli.dispose()
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 1)
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        }
    }

    func testOpenCodeStaleTerminationCannotRemoveTheReplacementProvider() {
        final class Provider {}
        let first = Provider()
        let second = Provider()
        let third = Provider()
        let store = ActiveOpenCodeCLIProviderStore<Provider>()
        XCTAssertNil(store.replace(first))
        XCTAssertTrue(store.replace(second) === first)
        XCTAssertTrue(store.remove(first))
        XCTAssertTrue(store.contains(second))
        XCTAssertTrue(store.replace(third) === second)
        XCTAssertTrue(store.remove(second))
        XCTAssertTrue(store.contains(third))
        let remaining = store.removeAll()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertTrue(remaining.first === third)
        XCTAssertFalse(store.contains(third))
        XCTAssertNil(store.replace(first), "Draining must retire the current-provider identity too")
    }

    private enum Consumer: CaseIterable {
        case cursor
        case openCode

        var providerID: ACPProviderID {
            switch self {
            case .cursor: .cursor
            case .openCode: .openCode
            }
        }

        var sessionMode: String {
            switch self {
            case .cursor: CursorAgentConfig.promptOnlySessionModeID
            case .openCode: OpenCodeAgentConfig.managedNoToolsSessionModeID
            }
        }

        func model(_ name: String) -> AIModel {
            switch self {
            case .cursor: .cursorCustom(name: name)
            case .openCode: .openCodeCustom(name: name)
            }
        }
    }

    private func makeCLI(
        consumer: Consumer,
        fixture: FixtureProvider,
        host: RecordingHost,
        resolveConfiguration: @escaping (AIModel) -> String
    ) -> any AIProvider {
        switch consumer {
        case .cursor:
            CursorCLIProvider(
                configurationFactory: { model in
                    let name = resolveConfiguration(model)
                    return CursorAgentConfig(enableDebugLogging: name == "second", modelString: name, includeRepoPromptMCPServer: false, sessionModeID: CursorAgentConfig.promptOnlySessionModeID)
                },
                headlessProviderFactory: { config, workspacePath in
                    XCTAssertNil(workspacePath)
                    var configured = fixture
                    configured.responseText = config.modelString
                    let provider = configured
                    return CursorACPHeadlessAgentProvider(
                        config: config, workspacePath: workspacePath, baseModel: nil,
                        providerFactory: { _ in provider },
                        controllerFactory: { provider, request, diagnosticSink in
                            try ACPAgentSessionController(provider: provider, runRequest: request, host: host, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true)
                        },
                        applySelectedModel: { _, _ in }
                    )
                }
            )
        case .openCode:
            OpenCodeCLIProvider(
                configurationFactory: { model in
                    let name = resolveConfiguration(model)
                    return OpenCodeAgentConfig(modelString: name, enableDebugLogging: name == "second", includeRepoPromptMCPServer: false, toolProfile: .noTools)
                },
                headlessProviderFactory: { config, workspacePath in
                    XCTAssertNil(workspacePath)
                    var configured = fixture
                    configured.responseText = config.modelString
                    let provider = configured
                    return OpenCodeACPHeadlessAgentProvider(
                        config: config, workspacePath: workspacePath,
                        providerFactory: { _ in provider },
                        controllerFactory: { provider, request, diagnosticSink in
                            try ACPAgentSessionController(provider: provider, runRequest: request, host: host, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true)
                        },
                        selectedModel: { _ in nil }
                    )
                }
            )
        }
    }

    func testOpenCodeSteeringStillCancelsTheActivePromptBeforeWritingItsSuccessor() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let message = AgentMessage(systemPrompt: "", userMessage: "First")
            let first = Task { try await controller.prompt(message) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            XCTAssertFalse(controller.steersWithoutCancellingPrompt)
            try await controller.interruptActivePromptForSteering()
            try await first.value
            try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Second"))
            let methods = try recordedMethods(at: fixture.observations).filter { $0 == "session/prompt" || $0 == "session/cancel" }
            XCTAssertEqual(methods, ["session/prompt", "session/cancel", "session/prompt"])
            await controller.shutdown()
            guard case .stream? = await events.value.first else { return XCTFail("Expected the original prompt's update") }
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testCancelFirstAbandonSteeringReplacementPublishesHeldTerminalOnce() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            let batchID = UUID()
            let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: batchID)
            try await first.value
            guard case let .interrupted(token) = disposition else {
                XCTFail("Expected .interrupted(token), got \(disposition)")
                await controller.shutdown()
                return
            }
            XCTAssertEqual(token.replacementBatchID, batchID)

            // Abandoning the token before replacement write must publish the held .cancelled terminal once.
            await controller.abandonSteeringReplacement(token: token)
            await controller.abandonSteeringReplacement(token: token) // idempotent
            await controller.shutdown()

            let terminals = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminals, [.cancelled])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testCancelFirstPrewriteFailureOverridesHeldTerminalWithSingleFailure() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: UUID())
            try await first.value
            guard case let .interrupted(token) = disposition else {
                XCTFail("Expected .interrupted(token), got \(disposition)")
                await controller.shutdown()
                return
            }

            // A non-emitting prewrite refusal (budget exceeded) must release the held .cancelled terminal.
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "oversized replacement"),
                    maximumTextBytes: 4,
                    replacementToken: token
                )
                XCTFail("Expected PromptTextBudgetExceeded")
            } catch is ACPAgentSessionController.PromptTextBudgetExceeded {}

            await controller.shutdown()
            let terminals = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminals, [.cancelled])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testInitialPromptCancelledDuringEncodingRemainsRevocable() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let controller = try ACPAgentSessionController(
            provider: fixture.provider, runRequest: request, host: RecordingHost(),
            diagnosticSink: { event in
                guard case let .outboundJSON(line) = event,
                      let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      frame["method"] as? String == "session/prompt"
                else { return }
                cancelled.withLock { $0 = true }
                withUnsafeCurrentTask { $0?.cancel() }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        do {
            _ = try await controller.bootstrap()
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            let producer = Task {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "cancel before write"), writeReceipt: receipt
                )
            }
            if case .success = await producer.result { XCTFail("Cancelled prompt completed") }
            XCTAssertTrue(cancelled.withLock { $0 })
            XCTAssertTrue(receipt.tryRevokeBeforeWrite())
            XCTAssertFalse(receipt.mayHaveBeenWritten)
            XCTAssertFalse(try recordedMethods(at: fixture.observations).contains("session/prompt"))
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testRevokedPromptWriteReceiptFailsClosedBeforeSendingWireBytes() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "Should not run"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            XCTAssertTrue(receipt.tryRevokeBeforeWrite())
            XCTAssertTrue(receipt.isRevokedBeforeWrite)

            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Revoked before wire"),
                    writeReceipt: receipt
                )
                XCTFail("Expected controller.prompt to refuse revoked receipt before write")
            } catch {}

            XCTAssertFalse(receipt.mayHaveBeenWritten)
            XCTAssertFalse(receipt.wasWritten)
            let methods = try recordedMethods(at: fixture.observations)
            XCTAssertFalse(methods.contains("session/prompt"), "Revoked receipt must never write session/prompt to wire")
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityOverlapZeroByteBrokenPipeRemainsDefinitivelyUnwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPCLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let observations = directory.appendingPathComponent("antigravity-epipe.jsonl")
        let script = directory.appendingPathComponent("server.py")
        try #"""
        import json, os, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.environ['OBS_FILE'], 'a') as output:
                output.write(json.dumps(request) + '\n')
            method = request.get('method')
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'fixture-session', 'configOptions': [{'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': 'default', 'options': [{'value': 'default', 'name': 'Fixture'}]}]}
            elif method == 'session/prompt':
                # Close stdin FD before emitting chunk so any overlap write hits immediate zero-byte EPIPE
                # while the first prompt remains active and the process stays alive.
                os.close(0)
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'fixtureText': 'Antigravity started'}}}), flush=True)
                time.sleep(30)
                break
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)

        let provider = FixtureProvider(
            providerID: .antigravity,
            script: script.path,
            observations: observations.path,
            emitsFixtureText: true,
            responseText: "Antigravity started"
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "First Antigravity prompt started and closed stdin")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                first.cancel()
                await controller.shutdown()
                return
            }

            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Overlap zero-byte EPIPE"),
                    writeReceipt: receipt,
                    steeringActivePrompt: true
                )
                XCTFail("Expected overlap prompt to throw on closed stdin pipe")
            } catch {}

            XCTAssertFalse(receipt.mayHaveBeenWritten, "Zero-byte EPIPE on Antigravity overlap must remain definitively unwritten")
            XCTAssertFalse(receipt.wasWritten)
            first.cancel()
            await controller.shutdown()
            _ = await events.value
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func makeFixture(consumer: Consumer, holdPrompt: Bool) throws -> (directory: URL, observations: URL, provider: FixtureProvider) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPCLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let observations = directory.appendingPathComponent(holdPrompt ? "hold.jsonl" : "terminal.jsonl")
        let script = directory.appendingPathComponent("server.py")
        try #"""
        import json, os, sys
        first_prompt = True
        held_prompt = None
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.environ['OBS_FILE'], 'a') as output:
                output.write(json.dumps(request) + '\n')
            method = request.get('method')
            if method == 'session/cancel' and held_prompt is not None:
                print(json.dumps({'jsonrpc': '2.0', 'id': held_prompt, 'result': {'stopReason': 'cancelled'}}), flush=True)
                held_prompt = None
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'fixture-session', 'configOptions': [{'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': '\#(consumer.sessionMode)', 'options': [{'value': '\#(consumer.sessionMode)', 'name': 'Fixture'}]}]}
            elif method == 'session/prompt':
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'fixtureText': os.environ['FIXTURE_RESPONSE']}}}), flush=True)
                if first_prompt and os.environ['OBS_FILE'].endswith('hold.jsonl'):
                    first_prompt = False
                    held_prompt = request['id']
                    continue
                result = {'stopReason': 'end_turn'}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        return (directory, observations, FixtureProvider(providerID: consumer.providerID, script: script.path, observations: observations.path, emitsFixtureText: true))
    }
}

private final class StderrDiagnosticRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var lines: [String] {
        lock.withLock { recorded }
    }

    func append(_ line: String) {
        lock.withLock { recorded.append(line) }
    }
}
