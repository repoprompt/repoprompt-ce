import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared
import XCTest

final class CodexRuntimePoliciesTests: XCTestCase {
    func testDebugLoggingSurvivesRepeatedTranscriptReadsAndProviderReplacement() async {
        let previous = CodexDebugLogging.installProvider { true }
        defer { CodexDebugLogging.installProvider(previous) }

        // Saving several hundred sessions repeatedly consults the live flag on a worker.
        let stayedEnabled = await Task.detached {
            (0 ..< 8192).allSatisfy { _ in CodexDebugLogging.isEnabled }
        }.value
        XCTAssertTrue(stayedEnabled)

        CodexDebugLogging.installProvider {
            CodexDebugLogging.installProvider { false }
            return true
        }
        XCTAssertTrue(CodexDebugLogging.isEnabled)
        XCTAssertFalse(CodexDebugLogging.isEnabled)
    }

    func testComposeGoalObjectiveWithoutAndWithWorkflow() {
        let plain = CodexGoalSlashPolicy.composeGoalObjective(
            rawObjective: "  ship release  ",
            selectedWorkflow: nil,
            housekeeping: .init(enabled: false)
        )
        XCTAssertEqual(plain, .success(.init(objective: "ship release")))

        let workflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Ship Workflow",
            descriptionText: "Keep diffs crisp",
            template: "Follow checklist for {USER_INPUT}"
        )
        let composed = CodexGoalSlashPolicy.composeGoalObjective(
            rawObjective: "verify metrics",
            selectedWorkflow: workflow,
            housekeeping: .init(enabled: false)
        )
        guard case let .success(value) = composed else {
            return XCTFail("Expected composed goal objective")
        }
        XCTAssertTrue(value.objective.contains("User goal:\nverify metrics"))
        XCTAssertTrue(value.objective.contains("Workflow: Ship Workflow"))
        XCTAssertTrue(value.objective.contains("Description: Keep diffs crisp"))
        XCTAssertTrue(value.objective.contains("Workflow instructions:\n"))
        XCTAssertLessThanOrEqual(value.objective.count, CodexGoalSlashPolicy.maxThreadGoalObjectiveCharacters)

        let overLimit = String(repeating: "x", count: CodexGoalSlashPolicy.maxThreadGoalObjectiveCharacters + 1)
        let rejected = CodexGoalSlashPolicy.composeGoalObjective(
            rawObjective: overLimit,
            selectedWorkflow: workflow,
            housekeeping: .init(enabled: false)
        )
        guard case .failure = rejected else {
            return XCTFail("Expected length validation failure")
        }
    }

    @MainActor
    func testDispatchSerialGatePreservesFIFOAndHandlesCancellation() async {
        let gate = CodexDispatchSerialGate()
        let first = gate.issueTicket()
        let second = gate.issueTicket()
        let third = gate.issueTicket()

        let firstAcquired = await gate.awaitTurn(first)
        XCTAssertTrue(firstAcquired)

        var order: [String] = []
        let secondTask = Task { @MainActor in
            let ok = await gate.awaitTurn(second)
            order.append(ok ? "second-ok" : "second-cancelled")
        }
        let thirdTask = Task { @MainActor in
            let ok = await gate.awaitTurn(third)
            order.append(ok ? "third-ok" : "third-cancelled")
            if ok {
                gate.finish(third)
            }
        }

        await Task.yield()
        gate.cancel(second)
        await secondTask.value
        XCTAssertEqual(order, ["second-cancelled"])

        gate.finish(first)
        await thirdTask.value
        XCTAssertEqual(order, ["second-cancelled", "third-ok"])
    }

    func testWatchdogConfigurationNormalization() {
        let clamped = CodexWatchdogConfiguration(
            leaseRoutingTimeoutMs: 10,
            idleShutdownDelayNanos: 1,
            stallWatchdogPollIntervalNanos: 5,
            stallWatchdogProbeThreshold: 60,
            stallWatchdogRecoveryThreshold: 30,
            transportClosedRecoveryGraceInterval: 0.01,
            recoveryProbeTimeout: 0.01
        )
        XCTAssertEqual(clamped.leaseRoutingTimeoutMs, 500)
        XCTAssertEqual(clamped.idleShutdownDelayNanos, 1_000_000)
        XCTAssertEqual(clamped.stallWatchdogPollIntervalNanos, 10_000_000)
        XCTAssertEqual(clamped.stallWatchdogProbeThreshold, 60)
        XCTAssertEqual(clamped.stallWatchdogRecoveryThreshold, 60)
        XCTAssertEqual(clamped.activeTurnGraceInterval, 120)
        XCTAssertEqual(clamped.transportClosedRecoveryGraceInterval, 0.1)
        XCTAssertEqual(clamped.recoveryProbeTimeout, 0.1)

        let disabled = CodexWatchdogConfiguration(
            stallWatchdogProbeThreshold: 0,
            stallWatchdogRecoveryThreshold: 300
        )
        XCTAssertEqual(disabled.stallWatchdogProbeThreshold, 0)
        XCTAssertEqual(disabled.stallWatchdogRecoveryThreshold, 0)
    }

    func testWatchdogPolicyClassificationAndTerminalStatusRewrite() {
        XCTAssertTrue(CodexWatchdogPolicy.isCapacityRetryError(
            additionalDetails: "Selected model is at capacity. Retrying.",
            codexErrorInfo: nil
        ))
        XCTAssertTrue(CodexWatchdogPolicy.isCapacityRetryError(
            additionalDetails: nil,
            codexErrorInfo: "server_overloaded"
        ))
        XCTAssertFalse(CodexWatchdogPolicy.isCapacityRetryError(
            additionalDetails: "rate limit",
            codexErrorInfo: "timeout"
        ))

        let retry = CodexWatchdogPolicy.retryAttempt(fromReconnectMessage: "  Reconnecting... 2/5 ")
        XCTAssertEqual(retry?.attempt, 2)
        XCTAssertEqual(retry?.maxAttempts, 5)
        XCTAssertNil(CodexWatchdogPolicy.retryAttempt(fromReconnectMessage: "Reconnecting... 6/5"))
        XCTAssertNil(CodexWatchdogPolicy.retryAttempt(fromReconnectMessage: "Connected 1/3"))

        XCTAssertTrue(CodexWatchdogPolicy.isWaitingOnUserInputFlag("waiting_on_user_input"))
        XCTAssertTrue(CodexWatchdogPolicy.isWaitingOnApprovalFlag("waiting-for-approval"))
        XCTAssertFalse(CodexWatchdogPolicy.isWaitingOnApprovalFlag("running"))

        let attemptID = UUID()
        XCTAssertEqual(
            CodexWatchdogPolicy.capacityNoticeTurnKey(
                authoritativeTurnID: "  ",
                notificationTurnID: "turn-9",
                activeRunAttemptID: attemptID
            ),
            "turn-9"
        )
        XCTAssertEqual(
            CodexWatchdogPolicy.capacityNoticeTurnKey(
                authoritativeTurnID: nil,
                notificationTurnID: nil,
                activeRunAttemptID: attemptID
            ),
            "attempt:\(attemptID.uuidString)"
        )

        let rewritten = CodexWatchdogPolicy.withCommandExecutionTerminalStatus(
            raw: #"{"process_id":"p1","status":"running"}"#,
            status: "completed"
        )
        let data = Data(rewritten.utf8)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        XCTAssertEqual(json?["type"] as? String, "commandExecution")
        XCTAssertEqual(json?["status"] as? String, "completed")
        XCTAssertEqual(json?["processId"] as? String, "p1")
        XCTAssertNil(json?["process_id"])
        XCTAssertEqual(json?["exitCode"] as? Int, 0)
    }

    func testCodexApprovalPolicyAndPreferences() {
        XCTAssertFalse(CodexApprovalPolicy.computerUseAllowsDecision(.acceptForSession, computerUseEnabled: true))
        XCTAssertTrue(CodexApprovalPolicy.computerUseAllowsDecision(.accept, computerUseEnabled: true))
        XCTAssertTrue(CodexApprovalPolicy.computerUseAllowsDecision(.acceptForSession, computerUseEnabled: false))

        let receipt = CodexServerRequestReceipt(
            clientInstanceID: UUID(),
            transportGeneration: 1,
            requestID: .string("req-1")
        )
        let mcpRequest = AgentRequestUserInputRequest(
            receipt: receipt,
            method: "item/tool/requestUserInput",
            threadID: "t1",
            turnID: "turn1",
            itemID: "i1",
            questions: [
                .init(
                    id: "mcp_tool_call_approval_1",
                    header: "MCP",
                    question: "Allow?",
                    isOther: false,
                    isSecret: false,
                    options: [
                        .init(label: "Allow once", description: ""),
                        .init(label: "Allow for this session", description: "")
                    ]
                )
            ]
        )
        XCTAssertTrue(CodexApprovalPolicy.shouldAutoApproveMCPToolRequest(mcpRequest))
        let autoResponse = CodexApprovalPolicy.buildAutoApprovalResponse(for: mcpRequest)
        XCTAssertEqual(autoResponse.answersByQuestionID["mcp_tool_call_approval_1"], ["Allow for this session"])

        let permissionsRequest = AgentPermissionsRequest(
            receipt: receipt,
            method: "permissions",
            threadID: "t1",
            turnID: "turn1",
            itemID: "i1",
            cwd: "/tmp",
            permissionsJSON: #"{"network":true}"#
        )
        let sessionResult = CodexApprovalPolicy.buildPermissionsResult(decision: .acceptForSession, request: permissionsRequest)
        XCTAssertEqual(sessionResult["scope"] as? String, "session")
        XCTAssertEqual(sessionResult["strictAutoReview"] as? Bool, false)

        let declinedResult = CodexApprovalPolicy.buildPermissionsResult(decision: .decline, request: permissionsRequest)
        XCTAssertEqual(declinedResult["scope"] as? String, "turn")
        XCTAssertTrue((declinedResult["permissions"] as? [String: Any])?.isEmpty == true)

        let suiteName = "CodexRuntimePoliciesTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Expected isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(CodexCapabilityPreference.apps.isEnabled(defaults: defaults))
        CodexCapabilityPreference.apps.setEnabled(true, defaults: defaults)
        XCTAssertTrue(CodexCapabilityPreference.apps.isEnabled(defaults: defaults))

        XCTAssertFalse(CodexMemories.isEnabled(defaults: defaults))
        CodexMemories.setEnabled(true, defaults: defaults)
        XCTAssertTrue(CodexMemories.isEnabled(defaults: defaults))
    }

    func testLiveBashRunningApplyResultMerge() {
        var result: CodexLiveBashRunningApplyResult = .noChange
        XCTAssertFalse(result.didChange)
        result.merge(.liveStateOnly)
        XCTAssertEqual(result, .liveStateOnly)
        XCTAssertTrue(result.didChange)
        result.merge(.materializedTranscript)
        XCTAssertEqual(result, .materializedTranscript)
        result.merge(.noChange)
        XCTAssertEqual(result, .materializedTranscript)
    }
}
