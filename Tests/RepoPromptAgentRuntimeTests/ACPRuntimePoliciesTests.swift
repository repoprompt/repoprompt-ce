import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class ACPRuntimePoliciesTests: XCTestCase {
    func testDisplayTextFormatsProviderAndNSErrors() {
        XCTAssertEqual(ACPExecutionPolicy.displayText(for: AIProviderError.missingAPIKey), "Missing API key.")
        XCTAssertEqual(
            ACPExecutionPolicy.displayText(for: AIProviderError.invalidConfiguration(detail: "Bad ACP config")),
            "Bad ACP config"
        )
        XCTAssertEqual(
            ACPExecutionPolicy.displayText(for: AIProviderError.apiError(source: AIProviderError.invalidModel)),
            "Invalid model."
        )
        let customNSError = NSError(
            domain: "ACPRuntimePoliciesTests",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "Transport disconnected"]
        )
        XCTAssertEqual(ACPExecutionPolicy.displayText(for: customNSError), "Transport disconnected")
    }

    @MainActor
    func testExecuteTransientOperationClassifiesAllDispositions() async {
        let completed = await ACPExecutionPolicy.executeTransientOperation { .completed }
        XCTAssertFalse(completed.retainsController)
        XCTAssertEqual(completed.attachmentDisposition, .deleteFiles)
        XCTAssertNil(completed.errorText)

        let cancelledBeforeSend = await ACPExecutionPolicy.executeTransientOperation { .cancelledBeforeSend }
        XCTAssertTrue(cancelledBeforeSend.retainsController)
        XCTAssertEqual(cancelledBeforeSend.attachmentDisposition, .deleteFiles)

        let refused = await ACPExecutionPolicy.executeTransientOperation { .refusedBeforeSend(errorText: "busy") }
        XCTAssertTrue(refused.retainsController)
        XCTAssertEqual(refused.errorText, "busy")

        let unwritten = await ACPExecutionPolicy.executeTransientOperation { .unwrittenProviderSwitch(errorText: "switched") }
        XCTAssertTrue(unwritten.retainsController)
        XCTAssertEqual(unwritten.attachmentDisposition, .keepFiles)
        XCTAssertEqual(unwritten.errorText, "switched")

        let retainedFailure = await ACPExecutionPolicy.executeTransientOperation { .failedRetainingController(errorText: "retryable") }
        XCTAssertTrue(retainedFailure.retainsController)
        XCTAssertEqual(retainedFailure.errorText, "retryable")

        let superseded = await ACPExecutionPolicy.executeTransientOperation { .superseded }
        XCTAssertFalse(superseded.retainsController)
        if case .superseded = superseded.report.result {
            // Expected
        } else {
            XCTFail("Expected superseded execution report")
        }
    }

    @MainActor
    func testPerformConfigurationSequenceStopsOnStaleOrInterrupt() async throws {
        var current = true
        var executed: [Int] = []
        let completed = try await ACPExecutionPolicy.performConfigurationSequenceIfCurrent(
            isCurrent: { current },
            operations: [
                { executed.append(1) },
                {
                    executed.append(2)
                    current = false
                },
                { executed.append(3) }
            ]
        )
        XCTAssertFalse(completed)
        XCTAssertEqual(executed, [1, 2])

        var interruptedSteps: [Int] = []
        let interrupted = try await ACPExecutionPolicy.performConfigurationSequenceIfCurrent(
            isCurrent: { true },
            operations: [
                { interruptedSteps.append(1) },
                { throw ACPConfigurationInterruptedError() },
                { interruptedSteps.append(3) }
            ]
        )
        XCTAssertFalse(interrupted)
        XCTAssertEqual(interruptedSteps, [1])
    }

    func testControlCommandUnreusableOutcomeAndFailureText() {
        XCTAssertEqual(
            ACPExecutionPolicy.controlCommandUnreusableOutcome(isRetired: true, agentDisplayName: "Antigravity"),
            .failed(errorText: "Antigravity ACP session is no longer reusable, so the requested command was not run.")
        )
        XCTAssertEqual(
            ACPExecutionPolicy.controlCommandUnreusableOutcome(isRetired: false, agentDisplayName: "Antigravity"),
            .refusedBeforeSend(errorText: "Antigravity ACP session was busy, so the requested command was not run.")
        )
        XCTAssertEqual(
            ACPExecutionPolicy.promptFailureErrorText(
                outcome: .failed(errorText: ACPExecutionPolicy.unexpectedStreamEndMessage),
                fallback: "Socket closed"
            ),
            "Socket closed"
        )
        XCTAssertEqual(
            ACPExecutionPolicy.promptFailureErrorText(
                outcome: .failed(errorText: "Explicit provider failure"),
                fallback: "Socket closed"
            ),
            "Explicit provider failure"
        )
    }

    @MainActor
    func testToolCorrelationStatePairingAliasesPlaceholdersAndReset() {
        let state = ACPToolCorrelationState()
        let tabID = UUID()
        let trackerID = UUID()
        let providerID = UUID()

        state.recordTrackerInvocation(trackerID, tabID: tabID)
        state.recordProviderInvocationSeen(providerID, tabID: tabID)

        // Cross-source pairing is allowed; same-source pairing is forbidden.
        XCTAssertTrue(state.canPairObservation(itemInvocationID: providerID, source: .tracker, tabID: tabID))
        XCTAssertFalse(state.canPairObservation(itemInvocationID: trackerID, source: .tracker, tabID: tabID))
        XCTAssertTrue(state.canPairObservation(itemInvocationID: trackerID, source: .provider, tabID: tabID))
        XCTAssertFalse(state.canPairObservation(itemInvocationID: providerID, source: .provider, tabID: tabID))

        // Recording the alias prevents re-pairing either side.
        state.recordProviderInvocation(providerID, forTrackerInvocationID: trackerID, tabID: tabID)
        XCTAssertEqual(state.providerInvocation(forTrackerInvocationID: trackerID, tabID: tabID), providerID)
        XCTAssertFalse(state.canPairObservation(itemInvocationID: providerID, source: .tracker, tabID: tabID))
        XCTAssertFalse(state.canPairObservation(itemInvocationID: trackerID, source: .provider, tabID: tabID))

        // Placeholder tracking & removal.
        state.recordProviderPlaceholderInvocationIfNeeded(providerID, argsJSON: " { } ", tabID: tabID)
        XCTAssertTrue(state.isProviderPlaceholderInvocation(providerID, tabID: tabID))
        state.removeProviderPlaceholderInvocation(providerID, tabID: tabID)
        XCTAssertFalse(state.isProviderPlaceholderInvocation(providerID, tabID: tabID))

        // Antigravity self_noop qualification and one-shot row accounting.
        let rowID = UUID()
        state.recordQualifiedAntigravitySelfNoop(providerID, tabID: tabID)
        XCTAssertEqual(state.qualifiedAntigravitySelfNoopIDs(for: tabID), [providerID])
        XCTAssertTrue(state.claimAccountedAntigravitySelfNoopRow(rowID, tabID: tabID))
        XCTAssertFalse(state.claimAccountedAntigravitySelfNoopRow(rowID, tabID: tabID))

        state.reset(for: tabID)
        XCTAssertNil(state.providerInvocation(forTrackerInvocationID: trackerID, tabID: tabID))
        XCTAssertTrue(state.qualifiedAntigravitySelfNoopIDs(for: tabID).isEmpty)
        XCTAssertTrue(state.claimAccountedAntigravitySelfNoopRow(rowID, tabID: tabID))
    }

    func testToolCorrelationPredicatesAndContextUsageSnapshot() throws {
        XCTAssertTrue(ACPToolCorrelationState.isPlaceholderToolArgs(nil))
        XCTAssertTrue(ACPToolCorrelationState.isPlaceholderToolArgs("  {}  "))
        XCTAssertFalse(ACPToolCorrelationState.isPlaceholderToolArgs(#"{"path":"a.swift"}"#))
        XCTAssertTrue(ACPToolCorrelationState.isToolSummaryOnly(#"{"toolSummary":"Running"}"#))
        XCTAssertFalse(ACPToolCorrelationState.isToolSummaryOnly(#"{"toolSummary":"Running","extra":1}"#))
        XCTAssertEqual(
            ACPToolCorrelationState.normalizedProviderToolName(
                "mcp_RepoPrompt_self_noop",
                agent: .antigravity,
                serverName: "RepoPrompt"
            ),
            "mcp__RepoPrompt__self_noop"
        )
        XCTAssertEqual(
            ACPToolCorrelationState.normalizedProviderToolName(
                "mcp_RepoPrompt_self_noop",
                agent: .claudeCode,
                serverName: "RepoPrompt"
            ),
            "mcp_RepoPrompt_self_noop"
        )

        XCTAssertNil(ContextUsageSnapshot.fromAgentContextUsage(nil, source: .codexNativeUsage, confidence: .exact))
        let snapshot = try XCTUnwrap(ContextUsageSnapshot.fromAgentContextUsage(
            AgentContextUsage(modelContextWindow: 200_000, lastTotalTokens: 12000),
            source: .codexNativeUsage,
            confidence: .exact
        ))
        XCTAssertEqual(snapshot.used, 12000)
        XCTAssertEqual(snapshot.window, 200_000)
        XCTAssertEqual(snapshot.confidence, .exact)
        XCTAssertEqual(snapshot.source, .codexNativeUsage)
    }
}
