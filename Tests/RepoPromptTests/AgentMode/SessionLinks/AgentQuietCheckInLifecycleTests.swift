import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

@MainActor
final class AgentQuietCheckInLifecycleTests: XCTestCase {
    private func fixture(_ agent: AgentProviderKind = .claudeCode) -> (AgentSessionLinkRunnerHarness, AgentTabSession, AgentRunOwnership, UUID) {
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let session = harness.makeSession(agent: agent)
        let runID = UUID()
        session.runLifecycle.installRunID(runID)
        session.runState = .running
        let owner = session.beginRunAttempt(source: "quiet-replay")
        // Test-only physical origin. Production marking deliberately does not arrive until C3.
        session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
        return (harness, session, owner, runID)
    }

    @discardableResult
    private func commit(
        _ harness: AgentSessionLinkRunnerHarness,
        _ session: AgentTabSession,
        _ owner: AgentRunOwnership,
        normal: Bool = true,
        successor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = nil,
        prepare: @escaping () -> Void = {}
    ) async -> AgentRunTerminalCommitRevision? {
        await AgentRunTerminalCommitBarrier().commit(.init(
            binding: harness.hooks.bindTerminalSession(session), ownership: owner, expectedRunID: session.runID,
            terminalState: .completed, source: "quiet-replay", attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: false, supportsFollowUp: true, providerSuccessor: successor,
            notifyTurnComplete: true, classifiesQuietCheckIn: normal,
            prepareProviderState: { prepare()
                return nil
            }
        ))
    }

    #if DEBUG
        func testIncompleteQuietObservationsPreventSealingWithoutAFlush() async {
            let (harness, session, owner, _) = fixture()
            var eligibility: [Bool] = []
            session.test_observeQuietSealEligibility = { eligibility.append($0) }
            session.test_quietToolObservationsAreComplete = { false }

            await commit(harness, session, owner)

            XCTAssertEqual(eligibility, [false])
        }

        func testQuietSealUsesTheCompletionCheckBoundBeforeFlush() async {
            let (harness, session, owner, _) = fixture()
            var eligibility: [Bool] = []
            session.test_observeQuietSealEligibility = { eligibility.append($0) }
            session.test_quietToolObservationsAreComplete = { false }
            session.test_flushQuietToolObservations = { [weak session] in
                session?.test_quietToolObservationsAreComplete = { true }
                return true
            }

            await commit(harness, session, owner)

            XCTAssertTrue(session.test_quietToolObservationsAreComplete())
            XCTAssertEqual(eligibility, [false])
        }
    #endif

    func testUndeclaredBarrierSealsOrdinaryBeforeTeardownWithoutSuppressingNotification() async {
        let (h, s, owner, _) = fixture()
        var completed = 0
        h.onTurnComplete = { completed += 1 }
        var preparingFacts: AgentRunQuietFacts?
        var idleFacts: AgentRunQuietFacts?
        var teardownFacts: AgentRunQuietFacts?
        s.onRunStateChanged = { session in idleFacts = session.quietRunFacts(capturedState: session.runState) }
        s.installRunAttemptTerminalResources(ownership: owner) { _ in
            teardownFacts = s.quietLedger.facts
            return nil
        }
        let revision = await commit(h, s, owner, prepare: { preparingFacts = s.quietRunFacts(capturedState: .running) })
        XCTAssertNotNil(revision)
        XCTAssertEqual(preparingFacts, .zero)
        XCTAssertEqual(idleFacts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertEqual(teardownFacts, idleFacts)
        XCTAssertEqual(completed, 1)
        XCTAssertNil(s.activeRunOwnership)
        XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
        XCTAssertFalse(s.endRunAttempt(ifCurrent: owner, source: "duplicate"))
        XCTAssertEqual(s.quietLedger.facts, idleFacts)
    }

    func testSecondBarrierGuardRejectsOwnerLostDuringFinalization() async {
        let (h, s, owner, _) = fixture()
        var item = AgentChatItem.assistant("[ack]")
        item.isStreaming = true
        s.appendItem(item)
        s.onSourceItemsChanged = { session, _ in _ = session.endCurrentRunAttempt(source: "finalization-owner-loss") }
        let result = await commit(h, s, owner)
        XCTAssertNil(result)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
    }

    func testDefaultFalseAndBothSuccessorKindsRemainOrdinary() async {
        for variant in 0 ..< 3 {
            let (h, s, owner, _) = fixture()
            if variant == 1 { s.pendingInstructions.append(AgentRunPendingInstruction(providerText: "follow up", localDraftText: "follow up")) }
            let successor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = variant == 2
                ? .init(id: UUID(), transitionKind: .relatedFollowUp, consumeAfterPublication: { _, _ in true }) : nil
            _ = await commit(h, s, owner, normal: variant != 0, successor: successor)
            XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
            XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
        }
    }

    func testBothAcceptedProgressAPIsLatchAndStaleSignalsDoNot() async throws {
        for acceptedAPI in [false, true] {
            let (h, s, owner, _) = fixture()
            let stale = AgentRunOwnership(binding: owner.binding)
            _ = s.recordRunProgress(ownership: stale, kind: .toolActivity, stage: .running)
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            if acceptedAPI {
                let live = try XCTUnwrap(s.runLifecycle.liveness)
                _ = s.acceptRunProgress(.init(
                    ownership: owner,
                    sequence: live.lastAcceptedSequence + 1,
                    timestampUptimeNanoseconds: live.lastSignalUptimeNanoseconds + 1,
                    kind: .interaction,
                    stage: .waitingForInteraction,
                    retryIntent: .none
                ))
            } else {
                _ = s.recordRunProgress(ownership: owner, kind: .toolActivity, stage: .running)
            }
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner))
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        }
    }

    func testCentralEndMissingBeginAbandonAndBindingRetirementUseExistingAuthority() {
        let (_, s, first, _) = fixture()
        let next = s.beginRunAttempt(source: "abandon")
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertFalse(s.endRunAttempt(ifCurrent: first, source: "stale"))
        s.quietLedger = AgentRunQuietLedger() // Simulates a missing begin hook, not restoration.
        XCTAssertTrue(s.endRunAttempt(ifCurrent: next, source: "known-untracked-end"))
        XCTAssertFalse(s.endCurrentRunAttempt(source: "duplicate"))
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        let old = s.beginRunAttempt(source: "old-binding")
        _ = s.beginPersistentBindingTransition()
        XCTAssertTrue(s.endRunAttempt(ifCurrent: old, source: "retired-binding"))
        XCTAssertEqual(s.quietLedger.facts, .zero, "Retired old ownership cannot advance the replacement source")
    }

    func testAcceptedPreSealTaskCannotBecomeQuietAfterWithdrawalAndPostSealCannotReopen() async {
        for managed in [false, true] {
            let (h, s, owner, _) = fixture()
            let attribution = managed ? AgentCrossSessionAttribution(sourceSessionID: UUID(), sourceName: "Observer", linkID: UUID()) : nil
            s.appendItem(.user("task", crossSessionAttribution: attribution))
            _ = s.removeItem(at: 0)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
            let sealed = s.quietLedger.facts
            s.noteAcceptedTaskInput()
            XCTAssertEqual(s.quietLedger.facts, sealed)
        }
        let (h, s, owner, _) = fixture()
        _ = await commit(h, s, owner)
        let hidden = s.quietLedger.hiddenSourceIDs
        s.appendItem(.user("later task"))
        XCTAssertEqual(s.quietLedger.hiddenSourceIDs, hidden)
        let successor = s.beginRunAttempt(source: "accepted-successor")
        XCTAssertTrue(s.endRunAttempt(ifCurrent: successor, source: "ordinary-successor"))
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testFinalizationPreservesIdentityWhileOpaqueRangeChangesAndUndeclaredRowsStayOrdinary() async {
        for variant in 0 ..< 5 {
            let (h, s, owner, _) = fixture()
            var row = AgentChatItem.assistant("[ack]")
            row.isStreaming = true
            s.appendItem(row)
            switch variant {
            case 0: h.host.streamRuntime.finalizeStreamingItems(in: s)
            case 1: s.setItemsSilentlyForRetentionCompaction(s.items)
            case 2: s.replaceItem(at: 0, with: .assistant("[ack]", sequenceIndex: 0))
            case 3: s.setItemsSilently(s.items, reason: .persistedSessionHydration)
            default: _ = s.removeItem(at: 0)
            }
            if variant == 0 {
                XCTAssertEqual(s.items.first?.id, row.id)
                XCTAssertEqual(s.items.first?.isStreaming, false)
                XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            } else {
                XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Opaque range mutation cannot qualify")
            }
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, "No declaration: final text is never authority")
        }
    }

    private func antigravityReplayProvider() -> AgentSessionLinkCapturingACPProvider {
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: "/usr/bin/false")
        provider.usesDefaultNormalizer = true
        return provider
    }

    func testAntigravityRawToolUpdatesAlwaysReachOrdinaryVeto() async throws {
        let provider = antigravityReplayProvider()
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let rawStart: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "call_7", "name": "mcp_RepoPromptCE_self_noop",
            "status": "in_progress", "rawInput": ["toolSummary": "Close routine wake"]
        ]
        let rawSuccess = rawStart.merging([
            "sessionUpdate": "tool_call_update", "status": "completed", "rawOutput": #"{"result":"done"}"#
        ]) { _, new in new }
        let inputs: [(String, [String: Any])] = [
            ("session", rawStart), ("session", rawSuccess),
            ("session", rawStart.merging(["sessionUpdate": "tool_call_update", "status": "pending"]) { _, new in new }),
            ("session", rawStart.merging(["sessionUpdate": "tool_call_update"]) { _, new in new }),
            ("session", rawStart.merging(["sessionUpdate": "invalid"]) { _, new in new }),
            ("session", rawStart.merging(["sessionUpdate": "config_option_update"]) { _, new in new }),
            ("session", rawStart.merging(["name": "self_noop"]) { _, new in new }),
            ("session", rawStart.merging(["toolCallId": ""]) { _, new in new }),
            ("session", rawStart.merging(["rawInput": ["unexpected": "argument"]]) { _, new in new }),
            ("session", rawSuccess.merging(["status": "failed"]) { _, new in new }),
            ("session", rawSuccess.merging(["rawOutput": "{}"]) { _, new in new }),
            ("session", rawSuccess.merging(["rawOutput": "```json\n{\"result\":\"done\"}\n``` "]) { _, new in new }),
            ("session", rawSuccess.merging(["rawOutput": #"{"result":"done","extra":"unexpected"}"#]) { _, new in new }),
            ("session", rawSuccess.merging(["isError": true]) { _, new in new }),
            ("foreign", rawStart)
        ]
        for (sessionID, update) in inputs {
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": sessionID, "update": update])], sessionID: "session", loadReplay: false
            )
            XCTAssertEqual(events.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.antigravityQuietEvidence != nil
                    && MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(result.toolName ?? "")
            }, false, "\(update)")
            XCTAssertTrue(events.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.antigravityQuietEvidence == nil
                    && ["event", "tool_call", "tool_result"].contains(result.type)
            }, "Every wire tool activity must reach the quiet veto")
        }
    }

    func testAntigravityOnlyAttributedSessionInfoStatusIsNeutral() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let variants: [(String?, Bool, Bool)] = [("current", false, true), ("foreign", false, false), (nil, false, false), ("current", true, false)]
        for (sessionID, hasToolID, neutral) in variants {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update: [String: Any] = ["sessionUpdate": "session_info_update", "title": "Routine check-in"]
            if hasToolID {
                update["toolCallId"] = "unexpected-tool"
            }
            var params: [String: Any] = ["update": update]
            if let sessionID {
                params["sessionId"] = sessionID
            }
            let events = await controller.test_replayQuietNotifications(
                [("session/update", params)], sessionID: "current", loadReplay: false
            )
            let (_, session, owner, _) = fixture(.antigravity)
            for event in events {
                guard case let .stream(result) = event else { continue }
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), !neutral)
        }
    }

    func testAntigravityBufferedTitleBeforePromptRequiresCompleteAttribution() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        for variant in ["title", "foreign", "missing", "malformed", "tool"] {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update: [String: Any] = ["sessionUpdate": "session_info_update", "title": "Routine check-in"]
            if variant == "malformed" { update["updatedAt"] = 42 }
            if variant == "tool" { update["toolCallId"] = "unexpected" }
            var params: [String: Any] = ["update": update]
            if variant != "missing" { params["sessionId"] = variant == "foreign" ? "other" : "restored" }
            let events = await controller.test_replayQuietNotifications(
                [("session/update", params)], sessionID: "restored", loadReplay: false, activePrompt: false
            )
            let (_, session, owner, _) = fixture(.antigravity)
            var sawTitle = false
            for event in events {
                guard case let .stream(result) = event else { continue }
                if result.type == "status" { sawTitle = true }
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertTrue(sawTitle, variant)
            XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), variant != "title", variant)
        }
    }

    func testAntigravityLegacyUsageRequiresValidCountsAndClosedCost() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let valid: [String: Any] = ["amount": 0.25, "currency": "USD"]
        let variants: [([String: Any], Bool)] = [
            (["used": 0, "size": 1024, "cost": valid], true),
            (["used": -1], false), (["size": true], false), (["used": 1.0], false),
            (["cost": 0.25], false), (["cost": NSNull()], false),
            (["cost": valid.merging(["toolCallId": "x"]) { _, new in new }], false),
            (["cost": ["amount": true, "currency": "USD"]], false),
            (["cost": ["amount": -1, "currency": "USD"]], false),
            (["cost": ["amount": Double.infinity, "currency": "USD"]], false),
            (["cost": ["amount": 0, "currency": " "]], false)
        ]
        for (fields, neutral) in variants {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update = fields
            update["sessionUpdate"] = "usage_update"
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": "current", "update": update])], sessionID: "current", loadReplay: false
            )
            XCTAssertEqual(events.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.antigravityQuietEvidence == .rejectedUsage
            }, !neutral, "\(fields)")
        }
    }

    func testAntigravityUsageMetadataVetoIsClosedAndFirstReasonWins() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let counts: [String: Any] = ["inputTokens": 22233, "outputTokens": 35, "cachedReadTokens": 0, "cachedWriteTokens": 0, "thoughtTokens": 29, "totalTokens": 22268]
        func usage(_ metadata: [String: Any]) -> [String: Any] {
            ["sessionUpdate": "usage_update", "used": 22268, "size": 1_048_576, "_meta": metadata]
        }
        func modified(_ key: String, _ value: Any?) -> [String: Any] {
            var copy = counts
            copy[key] = value
            return usage(["antigravity": ["turnUsage": copy]])
        }
        let valid = usage(["antigravity": ["turnUsage": counts]])
        let invalid = [
            valid.merging(["content": "unexpected"]) { _, new in new },
            valid.merging(["cost": 0]) { _, new in new },
            valid.merging(["used": true]) { _, new in new },
            valid.merging(["size": 1.5]) { _, new in new },
            valid.merging(["_meta": NSNull()]) { _, new in new },
            usage(["antigravity": ["turnUsage": counts], "future": 1]),
            usage(["antigravity": ["turnUsage": counts, "toolCallId": "x"]]),
            modified("rawInput", 0), modified("inputTokens", nil), modified("inputTokens", true),
            modified("inputTokens", 1.0), modified("inputTokens", 1.5), modified("inputTokens", -1), modified("inputTokens", "1")
        ]
        let tool: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": "call", "name": "read_file", "status": "in_progress"]
        for (index, update) in ([valid] + invalid + [tool]).enumerated() {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": "current", "update": update])], sessionID: "current", loadReplay: false
            )
            let (_, session, owner, _) = fixture(.antigravity)
            for case let .stream(result) in events {
                session.noteAcceptedStream(result, owner: owner)
            }
            if index == 0 {
                XCTAssertFalse(session.quietLedger.hasOrdinaryOccurrence(owner: owner))
                continue
            }
            XCTAssertTrue(session.quietLedger.hasOrdinaryOccurrence(owner: owner))
            session.noteAcceptedTaskInput()
            let expected = update["_meta"] == nil ? "tool" : "rejectedUsage"
            let summary = try XCTUnwrap(session.quietLedger.tokenEvidenceSummary(owner: owner))
            XCTAssertTrue(summary.hasSuffix(" veto=\(expected)"), summary)
        }
    }

    func testAntigravityRawUpdatesCannotHideDiscardedContent() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let token: [String: Any] = ["type": "text", "text": "[rp:noop]"]
        let variants: [(String, [String: Any])] = [
            ("mixed content", ["sessionUpdate": "agent_message_chunk", "content": [token, ["type": "image"]]]),
            ("unsupported sibling", ["sessionUpdate": "agent_message_chunk", "content": token, "otherContent": ["type": "image"]]),
            ("plan", ["sessionUpdate": "plan", "entries": []]),
            ("user echo", ["sessionUpdate": "user_message_chunk", "content": token]),
            ("unknown kind", ["sessionUpdate": "future_update"]),
            ("malformed config", ["sessionUpdate": "config_option_update", "configOptions": "invalid"]),
            ("active mode update", ["sessionUpdate": "current_mode_update", "currentModeId": "default"])
        ]
        for (label, update) in variants {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": "current", "update": update])], sessionID: "current", loadReplay: false
            )
            XCTAssertTrue(events.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.type == "event"
            }, label)
        }
    }

    func testAntigravityToolReplayKeepsVisibleRowsAndOrdinaryWakeFactTogether() async throws {
        for variant in ["native-first", "host-first", "error"] {
            let f = try AgentSelfNoopTests.Fixture(agent: .antigravity)
            let harness = AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                sessionLinkHost: f.window.agentModeViewModel
            )
            let runner = ACPIntegratedAgentModeRunner(
                hooks: harness.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
                toolTrackingHooks: .noOp, antigravityHostIsDrained: { _ in true }
            )
            let runID = try XCTUnwrap(f.session.runID)
            let hostID = f.context.invocationID
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let placement = f.session.reserveHostMarkerPlacement()
            let input = ["toolSummary": "Close routine wake"]
            let start: [String: Any] = [
                "sessionUpdate": "tool_call", "toolCallId": "call_7", "name": "mcp_RepoPromptCE_self_noop",
                "status": "in_progress", "rawInput": input, "args": input
            ]
            let pending = start.merging(["sessionUpdate": "tool_call_update", "status": "pending"]) { _, new in new }
            let progress = pending.merging(["status": "in_progress"]) { _, new in new }
            _ = try await f.body()
            let rawOutput = #"{"result":"done"}"#
            let done = start.merging([
                "sessionUpdate": "tool_call_update", "status": variant == "error" ? "failed" : "completed",
                "rawOutput": rawOutput,
                "content": [["type": "content", "content": ["type": "text", "text": rawOutput]]]
            ]) { _, new in new }
            let events = await controller.test_replayQuietNotifications(
                [start, pending, progress, done].map { ("session/update", ["sessionId": "live", "update": $0]) },
                sessionID: "live", loadReplay: false
            )
            XCTAssertNil(f.session.quietLedger.acceptedDeclarationInvocationID(owner: f.owner))
            await runner.testSettleQuietReplay(session: f.session, runID: runID, owner: f.owner, controller: controller) {
                @MainActor func host() {
                    runner.testHandleTrackerToolCall(invocationID: hostID, toolName: "self_noop", args: [:], session: f.session)
                    runner.testHandleTrackerToolResult(invocationID: hostID, toolName: "self_noop", args: [:], resultJSON: #"{"result":"done"}"#, isError: false, session: f.session)
                }
                if variant == "host-first" {
                    host()
                }
                for event in events {
                    guard case let .stream(result) = event else { continue }
                    f.session.noteAcceptedStream(result, owner: f.owner)
                    if let tool = AgentToolStreamEvent.from(result) {
                        XCTAssertTrue(runner.handleToolStreamEvent(tool, session: f.session))
                    }
                }
                if variant != "host-first" {
                    host()
                }
                f.session.noteAcceptedStream(AIStreamResult(type: "content", text: "No action needed."), owner: f.owner)
                let stream = f.window.agentModeViewModel.runtimeSessionStore.stream
                stream.enqueueAssistantDelta("No action needed.", session: f.session)
                XCTAssertTrue(f.session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: placement.sequenceIndex),
                    placement: placement
                ))
                stream.flushPendingAssistantDelta(f.session)
                stream.endActiveAssistantSegment(f.session)
                var stop = AIStreamResult(type: "message_stop", text: nil)
                stop.antigravityQuietEvidence = .idleStartEndTurn
                f.session.noteAcceptedStream(stop, owner: f.owner)
                XCTAssertTrue(f.session.quietLedger.hasOrdinaryOccurrence(owner: f.owner))
            }
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), variant)
            let declarations = f.session.items.filter { $0.toolName == "self_noop" }
            XCTAssertEqual(declarations.count, 1, variant)
            XCTAssertNil(declarations.first?.quietCheckInWakeID, variant)
            let wakeRows = f.session.items.filter { $0.sequenceIndex >= placement.sequenceIndex }
            let declaration = try XCTUnwrap(declarations.first)
            let reply = try XCTUnwrap(wakeRows.first { $0.text == "No action needed." })
            XCTAssertEqual(wakeRows.prefix(3).map(\.id), [f.wakeID, declaration.id, reply.id], variant)
            XCTAssertNil(wakeRows.first?.quietCheckInWakeID, variant)
            XCTAssertNil(reply.quietCheckInWakeID, variant)
            f.window.agentModeViewModel.refreshDerivedTranscriptState(for: f.session, publishActivePresentation: false)
            let local = AgentTranscriptProjectionBuilder.build(from: f.session.transcript, excludingQuiet: true)
            XCTAssertTrue(local.workingRows.contains { $0.id == f.wakeID }, variant)
            XCTAssertTrue(local.workingRows.contains { $0.text == "No action needed." }, variant)
        }
    }

    func testAntigravityReplyBeforeAcknowledgmentSurvivesOnlyIntactRetention() throws {
        for variant in ["no-trim", "intact", "changed", "tool", "substantive"] {
            let f = try AgentSelfNoopTests.Fixture(ordinaryRows: [
                .user("Older request"), .assistant("Older answer"), .user("Current request"), .assistant("Current answer")
            ], agent: .antigravity)
            let session = f.session
            let placement = session.reserveHostMarkerPlacement()
            let stream = f.window.agentModeViewModel.runtimeSessionStore.stream
            let text = variant == "substantive" || variant == "changed" ? "Report [rp:noop]" : "[rp:noop]"
            if variant == "tool" {
                session.noteAcceptedStream(.init(type: "tool_call", text: nil), owner: f.owner)
            }
            session.noteAcceptedStream(.init(type: "content", text: text), owner: f.owner)
            stream.enqueueAssistantDelta(text, session: session)
            stream.flushPendingAssistantDelta(session)
            let reply = try XCTUnwrap(session.items.last)
            XCTAssertEqual(reply.sequenceIndex, placement.sequenceIndex + 1)
            if variant != "no-trim" {
                // Live retention publishes the compacted transcript before replacing its working rows.
                f.window.agentModeViewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)
                var snapshot = session.transcript
                snapshot.turns[0].retentionTier = .summary
                session.transcript = AgentTranscriptCompactor.compact(snapshot)
                var retained = AgentTranscriptIO.workingSourceItems(from: session.transcript)
                XCTAssertEqual(retained.last, reply)
                if variant == "changed" { retained[retained.count - 1].text = "[rp:noop]" }
                session.setItemsSilentlyForRetentionCompaction(retained)
            }
            XCTAssertTrue(session.appendAcceptedHostMarker(
                .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: reply.timestamp.addingTimeInterval(0.18)),
                placement: placement
            ))
            stream.endActiveAssistantSegment(session)
            var stop = AIStreamResult(type: "message_stop", text: nil)
            stop.antigravityQuietEvidence = .idleStartEndTurn
            session.noteAcceptedStream(stop, owner: f.owner)
            let quiet = variant == "intact" || variant == "no-trim"
            XCTAssertEqual(f.seal()?.ordinaryThrough, quiet ? 0 : 1, variant)
            let rows = session.items.suffix(2)
            XCTAssertEqual(rows.map(\.kind), [.system, .assistant], variant)
            XCTAssertTrue(rows.allSatisfy { $0.quietCheckInWakeID == (quiet ? f.wakeID : nil) }, variant)
            guard quiet else { continue }
            session.runState = .completed
            XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "delayed-marker"))
            f.window.agentModeViewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)
            var turn = try XCTUnwrap(session.transcript.turns.last)
            turn.retentionTier = .summary
            let successor = AgentTranscriptIO.buildTranscript(from: [.user("Next request", sequenceIndex: session.nextSequenceIndex)], terminalState: .completed, compact: false)
            let compacted = AgentTranscriptCompactor.compact(AgentTranscript(turns: [turn] + successor.turns, nextSequenceIndex: session.nextSequenceIndex + 1))
            XCTAssertEqual(compacted.turns.first?.summary?.compactConclusionText, "[rp:noop]", variant)
            XCTAssertEqual(compacted.turns.first?.quietLocal?.summary?.compactConclusionText, "Current answer", variant)
        }
    }

    func testAntigravityDiscardedPrefixCannotCertifyAcrossAssistantFlushes() throws {
        for prefix in [" \t\r\n", "\u{00A0}", "\u{200B}"] {
            let f = try AgentSelfNoopTests.Fixture(agent: .antigravity)
            let stream = f.window.agentModeViewModel.runtimeSessionStore.stream
            let start = f.session.items.count
            stream.enqueueAssistantDelta(prefix, session: f.session)
            stream.flushPendingAssistantDelta(f.session)
            XCTAssertEqual(f.session.items.count, start, "Rendering still discards a non-displayable prefix")
            stream.enqueueAssistantDelta("[rp:noop]", session: f.session)
            stream.flushPendingAssistantDelta(f.session)
            stream.endActiveAssistantSegment(f.session)
            var stop = AIStreamResult(type: "message_stop", text: nil)
            stop.antigravityQuietEvidence = .idleStartEndTurn
            f.session.noteAcceptedStream(stop, owner: f.owner)
            XCTAssertEqual(f.session.items.last?.text, "[rp:noop]")
            XCTAssertEqual(f.seal()?.ordinaryThrough, prefix == " \t\r\n" ? 0 : 1, String(reflecting: prefix))
        }
    }

    func testAntigravityNativeHostAndBodyEachIndependentlyVetoAnExactToken() async throws {
        for variant in ["native", "host", "body"] {
            let f = try AgentSelfNoopTests.Fixture(agent: .antigravity)
            let runner = f.window.agentModeViewModel.runService.testACPRunner
            let runID = try XCTUnwrap(f.session.runID)
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            await runner.testSettleQuietReplay(session: f.session, runID: runID, owner: f.owner, controller: controller) {
                XCTAssertFalse(f.session.quietLedger.hasOrdinaryOccurrence(owner: f.owner), variant)
                switch variant {
                case "native":
                    let events = await controller.test_replayQuietNotifications([
                        ("session/update", ["sessionId": "live", "update": ["sessionUpdate": "tool_call_update", "toolCallId": "unseen", "status": "pending"]])
                    ], sessionID: "live", loadReplay: false)
                    for event in events {
                        if case let .stream(result) = event {
                            f.session.noteAcceptedStream(result, owner: f.owner)
                        }
                    }
                case "host":
                    runner.testHandleTrackerToolCall(invocationID: UUID(), toolName: "describe_tool", args: [:], session: f.session)
                default:
                    do { _ = try await f.body() } catch { XCTFail("Declaration acknowledgement failed: \(error)") }
                    XCTAssertNil(f.session.quietLedger.acceptedDeclarationInvocationID(owner: f.owner))
                }
                XCTAssertTrue(f.session.quietLedger.hasOrdinaryOccurrence(owner: f.owner), variant)
                let stream = f.window.agentModeViewModel.runtimeSessionStore.stream
                stream.enqueueAssistantDelta("[rp:noop]", session: f.session)
                stream.flushPendingAssistantDelta(f.session)
                stream.endActiveAssistantSegment(f.session)
                var stop = AIStreamResult(type: "message_stop", text: nil)
                stop.antigravityQuietEvidence = .idleStartEndTurn
                f.session.noteAcceptedStream(stop, owner: f.owner)
            }
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), variant)
            XCTAssertNil(f.session.items.last?.quietCheckInWakeID, variant)
            XCTAssertEqual(f.session.items.last?.text, "[rp:noop]", variant)
        }
    }

    func testRestoredAntigravityControllerCertifiesTwoConsecutiveRoutineWakes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuietACP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try #"""
        #!/usr/bin/python3
        import json, sys
        def send(**frame):
            print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
        def update(kind, **fields):
            send(method="session/update", params={"sessionId": "restored", "update": {"sessionUpdate": kind, **fields}})
        turn = 0
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            id = request["id"]
            method = request.get("method")
            if method == "initialize":
                send(id=id, result={"agentCapabilities": {"loadSession": True}})
            elif method == "session/load":
                update("tool_call", toolCallId="historical", status="in_progress")
                update("tool_call_update", toolCallId="historical", status="completed")
                send(id=id, result={})
            elif method == "session/prompt":
                turn += 1
                # agy 1.5.32 zero-tool turn, with synthetic command names and title.
                usage = dict(inputTokens=22233, outputTokens=35, cachedReadTokens=0,
                             cachedWriteTokens=0, thoughtTokens=29, totalTokens=22268)
                update("available_commands_update", availableCommands=[
                    dict(name=f"command-{i}", description="Command") for i in range(173)])
                update("usage_update", used=0, size=1048576)
                update("session_info_update", title="Routine check-in")
                if turn == 2:
                    update("available_commands_update", availableCommands=[dict(name="search", description="Search", input={"hint": "term"})])
                    update("config_option_update", configOptions=[])
                    update("agent_thought_chunk", content={"type": "text", "text": "Checking"}, messageId="step-0")
                    update("agent_message_chunk", content={"type": "text", "text": "[rp:"})
                    update("agent_message_chunk", content={"type": "text", "text": "noop]"})
                else:
                    reply = "[rp:noop]" if turn == 1 else "Work completed"
                    update("agent_message_chunk", content={"type": "text", "text": reply}, messageId="step-1")
                update("usage_update", used=22268, size=1048576, _meta={"antigravity": {"turnUsage": usage}})
                send(id=id, result={"stopReason": "end_turn", "usage": usage})
            else:
                send(id=id, result={})
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: ["ACP_LOAD": "1"])
        provider.usesDefaultNormalizer = true
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
        addTeardownBlock { await controller.shutdown() }
        _ = try await controller.bootstrap()
        let f = try AgentSelfNoopTests.Fixture(routine: false, agent: .antigravity)
        let runner = f.window.agentModeViewModel.runService.testACPRunner
        let ordinaryTurn = try XCTUnwrap(f.session.transcript.turns.last)
        let initialCompletedAt = try XCTUnwrap(f.session.quietLedger.baseline(owner: f.owner)?.local.completedAt)
        var previousWakeIDs: Set<UUID> = []
        for wake in 1 ... 3 {
            if wake > 1 {
                try f.beginNextAttempt()
                let prepared = await controller.prepareForNextTurn()
                XCTAssertTrue(prepared)
            }
            let owner = f.owner
            let revision = f.session.sourceItemsRevision
            let baseline = try XCTUnwrap(f.session.quietLedger.baseline(owner: owner))
            XCTAssertEqual(baseline.turnID, ordinaryTurn.id)
            XCTAssertEqual(baseline.sourceRevision, revision)
            XCTAssertEqual(baseline.local.completedAt, initialCompletedAt)
            f.session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: f.wakeID, routineQuietCheckIn: true, alreadyAcquired: false, sourceRevision: revision)
            let placement = f.session.reserveHostMarkerPlacement()
            let events = await controller.currentEventsStream()
            try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "[lane-update]"), acknowledgeBeforeTerminal: {
                XCTAssertTrue(f.session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: placement.sequenceIndex),
                    placement: placement
                ))
            })
            var streamed: [NormalizedAgentRuntimeEvent] = []
            for await event in events {
                streamed.append(event)
                if case .terminal = event {
                    break
                }
            }
            XCTAssertTrue(streamed.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.antigravityQuietEvidence == .idleStartEndTurn
            })
            let runID = try XCTUnwrap(f.session.runID)
            let existingSourceCallback = f.session.onSourceItemsChanged
            var observedSeal = false
            var eligible: Bool?
            f.session.test_observeQuietSealEligibility = { eligible = $0 }
            f.session.onSourceItemsChanged = { session, mutation in
                existingSourceCallback?(session, mutation)
                if case .metadataRange = mutation,
                   session.items.contains(where: { $0.quietCheckInWakeID == f.wakeID })
                {
                    observedSeal = true
                    XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: UInt64(wake), ordinaryThrough: 0))
                    XCTAssertFalse(f.window.agentModeViewModel.prepareQuietTranscriptDisplay())
                }
            }
            XCTAssertNil(f.session.quietDisplayCandidate)
            await runner.testSettleQuietReplay(session: f.session, runID: runID, owner: owner, controller: controller) {
                await runner.testConsumeQuietEvents(streamed, session: f.session, runID: runID, owner: owner)
            }
            f.session.onSourceItemsChanged = existingSourceCallback
            XCTAssertEqual(eligible, true)
            if wake == 3 {
                XCTAssertFalse(observedSeal)
                XCTAssertEqual(f.session.items.last?.text, "Work completed")
                XCTAssertNil(f.session.items.last?.quietCheckInWakeID)
                XCTAssertEqual(Set(f.session.items.compactMap(\.quietCheckInWakeID)), previousWakeIDs)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 3, ordinaryThrough: 3))
                continue
            }
            XCTAssertTrue(observedSeal)
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: UInt64(wake), ordinaryThrough: 0))
            XCTAssertEqual(f.session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: f.session, projectionProtection: f.session.transcriptProjectionProtection))
            XCTAssertEqual(f.session.transcript.turns.last?.retentionTier, .full)
            XCTAssertEqual(f.session.transcript.turns.last?.quietLocal?.completedAt, initialCompletedAt)
            previousWakeIDs.insert(f.wakeID)
            XCTAssertEqual(Set(f.session.items.compactMap(\.quietCheckInWakeID)), previousWakeIDs)
            XCTAssertEqual(f.session.items.filter { $0.quietCheckInWakeID == f.wakeID }.map(\.kind), [.system, .assistant])
        }
        await controller.shutdown()
    }

    func testAcknowledgedLaneMarkerDoesNotSplitBufferedAssistantURL() throws {
        let (h, s, _, _) = fixture(.antigravity)
        let stream = h.host.streamRuntime
        let revision = s.sourceItemsRevision
        let placement = s.reserveHostMarkerPlacement()
        let key = placement.sequenceIndex
        XCTAssertEqual(s.sourceItemsRevision, revision)
        stream.enqueueAssistantDelta("Open http://127.0.0.1", session: s)
        stream.flushPendingAssistantDelta(s)
        let assistantID = try XCTUnwrap(s.items.last?.id)
        stream.enqueueAssistantDelta(":47613/", session: s)
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: key)
        XCTAssertTrue(s.appendAcceptedHostMarker(marker, placement: placement))
        XCTAssertFalse(s.appendAcceptedHostMarker(marker, placement: placement))
        stream.flushPendingAssistantDelta(s)
        let rows = s.items.filter { $0.sequenceIndex >= key }
        XCTAssertEqual(rows.map(\.kind), [.system, .assistant])
        XCTAssertEqual(rows.last?.id, assistantID)
        XCTAssertEqual(rows.last?.text, "Open http://127.0.0.1:47613/")
    }

    func testAcceptedMarkerFromClearedChatDoesNotFillReusedSequence() {
        let (_, session, _, _) = fixture(.antigravity)
        session.appendItem(.assistant("Before clear"))
        let stalePlacement = session.reserveHostMarkerPlacement()

        session.setItemsSilently([], reason: .clearedChat)
        session.nextSequenceIndex = 0
        let newPrefix = AgentChatItem.assistant("New prefix")
        session.appendItem(newPrefix)
        let currentPlacement = session.reserveHostMarkerPlacement()
        XCTAssertEqual(currentPlacement.sequenceIndex, stalePlacement.sequenceIndex)
        let newResponse = AgentChatItem.assistant("New response")
        session.appendItem(newResponse)

        let appendSequence = session.nextSequenceIndex
        let lateMarker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: stalePlacement.sequenceIndex)
        XCTAssertTrue(session.appendAcceptedHostMarker(lateMarker, placement: stalePlacement))
        XCTAssertEqual(session.items.map(\.id), [newPrefix.id, newResponse.id, lateMarker.id])
        XCTAssertEqual(session.items.last?.sequenceIndex, appendSequence)

        let currentMarker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: currentPlacement.sequenceIndex)
        XCTAssertTrue(session.appendAcceptedHostMarker(currentMarker, placement: currentPlacement))
        XCTAssertEqual(session.items.map(\.id), [newPrefix.id, currentMarker.id, newResponse.id, lateMarker.id])
    }

    func testReservedMarkerAndExactDeclarationRetentionPreserveQuietProof() async throws {
        let variants = ["exact", "retired-prefix-marker", "changed-invocation", "changed-outcome", "changed-text", "removed-row", "unchanged", "other-reason"]
        for variant in variants {
            let oldMarker = variant == "retired-prefix-marker"
                ? AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: 1)
                : nil
            let f = try AgentSelfNoopTests.Fixture(ordinaryRows: oldMarker.map {
                [.user("Existing ordinary request"), $0, .assistant("Existing ordinary conclusion")]
            })
            let placement = f.session.reserveHostMarkerPlacement()
            let key = placement.sequenceIndex
            _ = try await f.body()
            f.appendDeclaration()
            f.session.noteAcceptedStream(.init(type: "content", text: "."), owner: f.owner)
            f.session.appendItem(.assistant("."))
            XCTAssertTrue(f.session.appendAcceptedHostMarker(
                .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: key), placement: placement
            ))
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: f.owner), key)
            var replacement = f.session.items
            let index = try XCTUnwrap(replacement.firstIndex { $0.kind == .toolResult && $0.toolName == "self_noop" })
            let original = replacement[index]
            let sanitized = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: original))
            XCTAssertTrue(sanitized.shouldRetainEphemeralRawPayload)
            XCTAssertNotEqual(sanitized.resultJSON, original.toolResultJSON)
            if variant != "unchanged" {
                replacement[index].text = sanitized.text
                replacement[index].toolResultJSON = sanitized.resultJSON
            }
            switch variant {
            case "changed-invocation": replacement[index].toolInvocationID = UUID()
            case "changed-outcome": replacement[index].toolIsError = true
            case "changed-text": replacement[index].text += " changed"
            case "removed-row": replacement.removeLast()
            default: break
            }
            if let oldMarker {
                XCTAssertTrue(f.session.liveItemIDs.contains(oldMarker.id))
                XCTAssertTrue(f.session.quietLedger.registerHostMarker(oldMarker))
                let anchor = try XCTUnwrap(f.session.fullTranscriptProjection.rowAnchorIndex.removeValue(forKey: oldMarker.id))
                f.session.reconcileQuietSourceIDs(previousAnchors: [oldMarker.id: anchor])
                XCTAssertTrue(f.session.quietLedger.hostMarkerIDs.contains(oldMarker.id))
                replacement.removeAll { $0.id == oldMarker.id }
            }
            if variant == "other-reason" {
                f.session.setItemsSilently(replacement, reason: .pendingToolFinalizationRepair)
            } else {
                f.session.setItemsSilentlyForRetentionCompaction(replacement)
            }
            if let oldMarker {
                XCTAssertFalse(f.session.liveItemIDs.contains(oldMarker.id))
                XCTAssertFalse(f.session.quietLedger.hostMarkerIDs.contains(oldMarker.id))
            }
            let quiet = variant == "exact" || variant == "retired-prefix-marker"
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: f.owner), quiet ? key : nil, variant)
            XCTAssertEqual(f.seal()?.ordinaryThrough, quiet ? 0 : 1, variant)
            let rows = f.session.items.filter { $0.sequenceIndex >= key }
            XCTAssertEqual(rows.first?.id, f.wakeID, variant)
            XCTAssertTrue(rows.allSatisfy { $0.quietCheckInWakeID == (quiet ? f.wakeID : nil) }, variant)
        }
    }

    func testOlderRowRekeyedAcrossAttemptBoundaryInvalidatesWithoutRangeScan() async {
        let (h, s, owner, _) = fixture()
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, owner)
        let next = s.beginRunAttempt(source: "rekey-boundary")
        s.quietLedger.markRoutineWake(owner: next, wakeID: UUID())
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: next))
        s.mutateItem(at: 0) { $0.sequenceIndex = s.nextSequenceIndex }
        XCTAssertNil(s.quietLedger.candidateStartKey(owner: next))
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, next)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testClearAndFreshAttemptRangesDoNotRequireAllocatorRepairOrCounterReset() async {
        let (h, s, owner, _) = fixture()
        s.appendItem(.assistant("[ack]"))
        s.setItemsSilently([], reason: .clearedChat)
        s.nextSequenceIndex = 0 // The existing clear writer, under the same source binding.
        _ = await commit(h, s, owner)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        let next = s.beginRunAttempt(source: "after-clear")
        s.quietLedger.markRoutineWake(owner: next, wakeID: UUID())
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: next), "A fresh post-clear allocator range is valid, but still needs a declaration")
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, next)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testRawClaudeUndeclaredFinishedMessagesAndSilenceRemainOrdinaryAtBarrier() async {
        let cases: [[String]] = [
            [#"{"type":"system","subtype":"init"}"#, #"{"type":"result","subtype":"success","result":"[ack]"}"#],
            [
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"result","subtype":"success","result":"[ack]"}"#
            ],
            [
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"assistant","message":{"id":"two","content":[{"type":"text","text":"[ack]"}]}}"#,
                #"{"type":"result","subtype":"success","result":"[ack]"}"#
            ],
            [#"{"type":"system","subtype":"init"}"#, #"{"type":"result","subtype":"success"}"#],
            // A result without its completion subtype is not positively successful metadata.
            [#"{"type":"result","result":"[ack]"}"#]
        ]
        for wire in cases {
            let (h, s, owner, runID) = fixture()
            var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
            let events = wire.flatMap { translator.parseNDJSONLine(Data($0.utf8)) }.map { NativeAgentRuntimeEvent.stream($0) }
            let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
            await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, "\(wire)")
        }
    }

    func testClaudeControllerCodecKeepsUndeclaredSilenceAndUnknownActivityOrdinary() async {
        for wire in [
            #"{"type":"system","subtype":"init"}"#,
            #"{"type":"system","subtype":"task_started","task_id":"background"}"#,
            #"{"type":"system","subtype":"task_notification"}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use"}}}"#,
            #"{"type":"stream_event","event":{"type":"future_event"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"prose"}]}}"#,
            #"{"type":"future_activity"}"#,
            #"{"type":"control_request","request_id":"unknown","request":{"subtype":"future_request"}}"#,
            #"{"type":"control_request","request_id":"permission","request":{"subtype":"can_use_tool","tool_name":"mcp__RepoPrompt__get_file_tree","input":{}}}"#,
            #"{"type":"result","result":"[ack]"}"#,
            "malformed provider line"
        ] {
            let (h, s, owner, runID) = fixture()
            let controller = ClaudeNativeProcessSessionController(
                host: ClaudeNativeSessionAppHost(),
                runID: runID, tabID: s.tabID, windowID: -1, workspacePath: nil,
                config: .agentMode(commandName: "/usr/bin/false")
            )
            await controller.test_installConfigurationTransport(write: { _ in })
            let stream = await controller.events
            let turnID = await controller.test_beginTurnTracking()
            s.claudeExpectedTurnIDs.insert(turnID)
            await controller.test_receiveConfigurationResponseLine(Data(wire.utf8))
            if !wire.contains(#""type":"result""#) {
                await controller.test_receiveConfigurationResponseLine(Data(#"{"type":"result","subtype":"success","result":"[ack]"}"#.utf8))
            }
            await controller.shutdown()
            var events: [NativeAgentRuntimeEvent] = []
            for await event in stream {
                events.append(event)
            }
            let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
            let completed = await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
            XCTAssertTrue(completed, "The real runner accepted its expected normal completion")
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, wire)
        }
    }

    func testClaudeControllerStreamingFinalizationPreservesOrdinaryAuthoritativeReplacement() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"one","type":"message","role":"assistant","content":[]}}}"#
        let blockStart = #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#
        let blockStop = #"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#
        let stop = #"{"type":"stream_event","event":{"type":"message_stop"}}"#
        for text in ["[ack]", "prose"] {
            let delta = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}}"#
            await assertClaudeControllerUndeclaredCompletion([start, blockStart, delta, blockStop, stop], expectedTexts: ["[ack]"])
        }
        // Final authoritative replacement follows the same ordinary bubble policy;
        // there is no separate quiet-only message-boundary grammar.
        let prose = #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#
        let ack = #"{"type":"assistant","message":{"id":"two","content":[{"type":"text","text":"[ack]"}]}}"#
        await assertClaudeControllerUndeclaredCompletion([prose, stop, ack, stop], expectedTexts: ["prose", "[ack]"])
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: ["[ack]"])
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: nil)
    }

    func testClaudeControllerMalformedMessageStartCannotBorrowFinishedMessageQuietProof() async {
        for message in [#"{}"#, #"{"id":7}"#, #"{"id":""}"#] {
            await assertClaudeControllerUndeclaredCompletion([
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"stream_event","event":{"type":"message_stop"}}"#,
                #"{"type":"stream_event","event":{"type":"message_start","message":\#(message)}}"#
            ], expectedTexts: ["[ack]"], expectsUncertainty: true)
        }
    }

    func testClaudeControllerMalformedAssistantTextValuesRemainOrdinaryBeforeAuthoritativeAck() async {
        for type in ["assistant", "message"] {
            for field in ["", #", "text":null"#, #", "text":42"#] {
                // Interpolate raw JSON fields without coercing invalid values into Strings.
                let block = #"{"type":"text"\#(field)}"#
                await assertClaudeControllerUndeclaredCompletion([
                    #"{"type":"\#(type)","message":{"id":"m","content":[\#(block)]}}"#
                ], expectedTexts: ["[ack]"], expectsUncertainty: true)
            }
        }
    }

    func testClaudeControllerMalformedSuccessfulResultValuesRemainOrdinary() async {
        for value in [#"{"unexpected":"content"}"#, #"["content"]"#, "42", "null", "true"] {
            await assertClaudeControllerUndeclaredCompletion(
                [], expectedTexts: [], finalResultValue: value, expectsUncertainty: true
            )
        }
        // Omitted and well-formed empty output are ordinary undeclared completions, not uncertainty.
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: nil)
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: "")
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: ["[ack]"])
    }

    func testClaudeControllerMalformedKnownDeltaPayloadsRemainOrdinary() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text_delta", "text"), ("thinking_delta", "thinking"), ("signature_delta", "signature")] {
            for value in [nil, "null", "42"] as [String?] {
                let data = value.map { #", "\#(field)":\#($0)"# } ?? ""
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"\#(type)"\#(data)}}}"#
                ], expectedTexts: ["[ack]"], expectsUncertainty: true)
            }
        }
    }

    func testClaudeControllerMalformedKnownBlockPayloadsRemainOrdinary() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text", "text"), ("thinking", "thinking")] {
            for value in [nil, "null", "42"] as [String?] {
                let data = value.map { #", "\#(field)":\#($0)"# } ?? ""
                let block = #"{"type":"\#(type)"\#(data)}"#
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":\#(block)}}"#
                ], expectedTexts: ["[ack]"], expectsUncertainty: true)
                if type == "thinking" {
                    await assertClaudeControllerUndeclaredCompletion([
                        #"{"type":"assistant","message":{"id":"m","content":[\#(block)]}}"#
                    ], expectedTexts: ["[ack]"], expectsUncertainty: true)
                }
            }
        }
    }

    func testClaudeControllerWellFormedEmptyReasoningAndSameItemReplacementStayUndeclaredOrdinaryWithoutUncertainty() async {
        for content in [
            #"[{"type":"text","text":""}]"#,
            "[]",
            "\"\"",
            #""prose""#,
            #"[{"type":"thinking","thinking":"reasoning"}]"#,
            #"[{"type":"thinking","thinking":""}]"#
        ] {
            await assertClaudeControllerUndeclaredCompletion([
                #"{"type":"assistant","message":{"id":"m","content":\#(content)}}"#
            ], expectedTexts: ["[ack]"])
        }
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text_delta", "text"), ("thinking_delta", "thinking"), ("signature_delta", "signature")] {
            for value in ["", "ordinary streamed prefix"] {
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"\#(type)","\#(field)":"\#(value)"}}}"#
                ], expectedTexts: ["[ack]"])
            }
        }
        for (type, field) in [("text", "text"), ("thinking", "thinking")] {
            await assertClaudeControllerUndeclaredCompletion([
                start, #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"\#(type)","\#(field)":""}}}"#
            ], expectedTexts: ["[ack]"])
        }
    }

    func testClaudeConsumerBindingReplacementRejectsStaleSemanticAndTerminalWhileSameIDRemainsOrdinary() async throws {
        try await assertConsumerBindingReplacementSafety(claude: true)
    }

    func testACPConsumerBindingReplacementRejectsStaleSemanticAndTerminalWhileSameIDRemainsOrdinary() async throws {
        try await assertConsumerBindingReplacementSafety(claude: false)
    }

    private func assertConsumerBindingReplacementSafety(claude: Bool) async throws {
        for replacesBinding in [false, true] {
            let h = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
            // ACP's consumer is provider-neutral; use the same supported quiet-ledger fixture as
            // the existing ACP approval test. This does not enable shipped Devin quiet behavior.
            let s = h.makeSession(agent: claude ? .claudeCode : .codexExec)
            h.host.test_installLiveSession(s)
            let sessionID = UUID()
            let installed = try XCTUnwrap(h.host.test_installPersistentSessionBinding(sessionID: sessionID, on: s))
            let runID = UUID()
            s.installRunID(runID)
            s.runState = .running
            let owner = s.beginRunAttempt(source: "binding-consumer-control")
            s.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            let gate = QuietIngressGate()
            let base = try XCTUnwrap(h.hooks)
            var semanticIngressCount = 0
            let hooks = AgentModeRunService.Hooks(
                usage: base.usage, attachments: base.attachments, presentation: base.presentation,
                bindingObservation: base.bindingObservation, queuedWorkRecovery: base.queuedWorkRecovery,
                persistence: base.persistence,
                transcript: .init(
                    handleHeadlessStreamResult: { result, session, runID, attemptID in
                        if result.type == "usage" { await gate.pass() }
                        if result.type == "event" { semanticIngressCount += 1 }
                        await base.transcript.handleHeadlessStreamResult(result, session, runID, attemptID)
                    },
                    finalizeStreamingItems: base.transcript.finalizeStreamingItems,
                    finalizePendingToolCalls: base.transcript.finalizePendingToolCalls,
                    finalizePendingToolCallsWithUpperBound: base.transcript.finalizePendingToolCallsWithUpperBound,
                    flushPendingAssistantDelta: base.transcript.flushPendingAssistantDelta,
                    beginClaudeProviderOutputSegment: base.transcript.beginClaudeProviderOutputSegment,
                    clearPendingAssistantDelta: base.transcript.clearPendingAssistantDelta
                ),
                providerInput: base.providerInput, interactions: base.interactions,
                terminalSettlement: base.terminalSettlement, continuation: base.continuation
            )
            let turnID = UUID()
            s.claudeExpectedTurnIDs.insert(turnID)
            let results = [AIStreamResult(type: "usage", text: nil), .init(type: "event", text: "semantic activity"), .init(type: "final_content", text: "[ack]", contentMessageID: "m")]
            let task = Task { @MainActor in
                if claude {
                    let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
                    return await runner.testConsumeQuietEvents(results.map(NativeAgentRuntimeEvent.stream) + [.turnCompleted(turnID: turnID, status: .completed)], session: s, runID: runID, owner: owner)
                }
                let runner = ACPIntegratedAgentModeRunner(
                    hooks: hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(), toolTrackingHooks: .noOp
                )
                await runner.testConsumeQuietEvents(results.map(NormalizedAgentRuntimeEvent.stream) + [.terminal(state: .completed, errorText: nil)], session: s, runID: runID, owner: owner)
                return false // ACP's existing test seam intentionally discards its outcome.
            }
            defer { gate.open()
                task.cancel()
            }
            await gate.waitUntilEntered()
            XCTAssertTrue(s.isCurrentRunAttemptForCurrentBinding(owner))
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner), "Paused before semantic ingress")
            let replacement = try XCTUnwrap(h.host.test_installPersistentSessionBinding(sessionID: replacesBinding ? UUID() : sessionID, on: s))
            XCTAssertEqual(replacement == installed, !replacesBinding)
            XCTAssertEqual(s.isCurrentRunAttemptForCurrentBinding(owner), !replacesBinding)
            let replacementFacts = s.quietLedger.facts
            let replacementSequence = s.runLifecycle.liveness?.lastAcceptedSequence
            if replacesBinding { XCTAssertNil(s.quietRunFacts(capturedState: .running), "Retired owner is unknown, not freshly ordinary") }
            gate.open()
            let consumedNormalTerminal = await task.value
            if claude { XCTAssertEqual(consumedNormalTerminal, !replacesBinding) }
            XCTAssertEqual(semanticIngressCount, replacesBinding ? 0 : 1, "The real consumer rejects stale events before the semantic VM hook")
            XCTAssertEqual(s.items.filter { $0.kind == .assistant }.map(\.text), replacesBinding ? [] : ["[ack]"])
            if replacesBinding {
                XCTAssertEqual(s.runLifecycle.liveness?.lastAcceptedSequence, replacementSequence)
                let revision = await commit(h, s, owner)
                XCTAssertNil(revision, "Normal old terminal cannot seal under the replacement binding")
                XCTAssertEqual(s.quietLedger.facts, replacementFacts)
                XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
                XCTAssertNil(s.quietRunFacts(capturedState: .running))
                XCTAssertTrue(s.endRunAttempt(ifCurrent: owner, source: "retired-binding-consumer-control"))
                XCTAssertEqual(s.quietLedger.facts, replacementFacts, "Old central end cannot advance replacement facts")
                XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
            } else {
                XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Accepted semantic activity made the still-current owner ordinary")
                let revision = await commit(h, s, owner)
                XCTAssertNotNil(revision)
                XCTAssertEqual(s.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1))
                XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
            }
        }
    }

    @MainActor
    private final class QuietIngressGate {
        private var entered = false
        private var opened = false
        private var entryWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        func pass() async {
            entered = true
            entryWaiter?.resume()
            entryWaiter = nil
            if !opened { await withCheckedContinuation { releaseWaiter = $0 } }
        }

        func waitUntilEntered() async {
            if !entered { await withCheckedContinuation { entryWaiter = $0 } }
        }

        func open() {
            opened = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private func assertClaudeControllerUndeclaredCompletion(
        _ wire: [String],
        expectedTexts: [String],
        finalText: String? = "[ack]",
        finalResultValue: String? = nil,
        expectsUncertainty: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let (h, s, owner, runID) = fixture()
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner), file: file, line: line)
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: runID, tabID: s.tabID, windowID: -1, workspacePath: nil,
            config: .agentMode(commandName: "/usr/bin/false")
        )
        await controller.test_installConfigurationTransport(write: { _ in })
        let stream = await controller.events
        let turnID = await controller.test_beginTurnTracking()
        s.claudeExpectedTurnIDs.insert(turnID)
        let result = finalResultValue.map { #"{"type":"result","subtype":"success","result":\#($0)}"# }
            ?? finalText.map { #"{"type":"result","subtype":"success","result":"\#($0)"}"# }
            ?? #"{"type":"result","subtype":"success"}"#
        for payload in [#"{"type":"system","subtype":"session_state_changed","session_state":"running"}"#]
            + wire + [result, #"{"type":"system","subtype":"session_state_changed","session_state":"idle"}"#]
        {
            await controller.test_receiveConfigurationResponseLine(Data(payload.utf8))
        }
        // A genuine result + idle completion must arrive before shutdown can recover anything.
        var iterator = stream.makeAsyncIterator()
        var events: [NativeAgentRuntimeEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case .turnCompleted = event { break }
        }
        await controller.shutdown()
        while let event = await iterator.next() {
            events.append(event)
        }
        let completedTurnIDs = events.compactMap { event -> UUID? in
            if case let .turnCompleted(id, status) = event {
                XCTAssertEqual(status, .completed, file: file, line: line)
                return id
            }
            return nil
        }
        XCTAssertEqual(completedTurnIDs, [turnID], file: file, line: line)
        let streams = events.compactMap { event -> AIStreamResult? in
            if case let .stream(result) = event { return result }
            return nil
        }
        XCTAssertEqual(streams.filter { $0.type == "session_state_changed" }.compactMap(\.text), ["running", "idle"], file: file, line: line)
        XCTAssertFalse(streams.contains { $0.text == "Provider completion recovery" }, file: file, line: line)
        let uncertaintyIndex = streams.firstIndex { $0.type == "event" }
        XCTAssertEqual(streams.count { $0.type == "event" }, expectsUncertainty ? 1 : 0, "\(wire)", file: file, line: line)
        if let uncertaintyIndex, let finalIndex = streams.firstIndex(where: { $0.type == "final_content" }) {
            XCTAssertLessThan(uncertaintyIndex, finalIndex, file: file, line: line)
        }
        let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
        let completed = await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
        XCTAssertTrue(completed, file: file, line: line)
        XCTAssertEqual(s.items.filter { $0.kind == .assistant }.map(\.text), expectedTexts, file: file, line: line)
        var notified = 0
        h.onTurnComplete = { notified += 1 }
        let revision = await commit(h, s, owner)
        XCTAssertNotNil(revision, file: file, line: line)
        XCTAssertEqual(notified, 1, file: file, line: line)
        XCTAssertNil(s.activeRunOwnership, file: file, line: line)
        h.host.refreshDerivedTranscriptState(for: s, publishActivePresentation: false)
        let projection = s.workingTranscriptProjection
        let presentation = AgentTranscriptPresentationSnapshot(
            revision: 1, visibleBlocks: projection.workingBlocks, workingBlocks: projection.workingBlocks,
            visibleRows: projection.workingRows, workingRows: projection.workingRows,
            rowAnchorIndex: projection.rowAnchorIndex, anchorBlockIndex: projection.anchorBlockIndex
        )
        let display = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation, archivedBlocks: s.archivedTranscriptSnapshot.blocks, hiddenSourceIDs: s.quietLedger.hiddenSourceIDs)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1), "\(wire)", file: file, line: line)
        XCTAssertEqual(display.presentation.visibleRows.map(\.text), expectedTexts, "\(wire)", file: file, line: line)
        XCTAssertEqual(s.quietLedger.hiddenSourceIDs.isEmpty, true, file: file, line: line)
    }

    func testSemanticIngressBeforeSuppressionAndStaleCallbackCannotPoisonCurrentOwner() async {
        for type in ["tool_call", "tool_result", "tool_progress", "auth_status", "task_progress", "error", "system", "unclassified"] {
            let (h, s, owner, runID) = fixture()
            await h.host.test_handleStreamResult(.init(type: type, text: "semantic activity", toolName: "read_file"), session: s, runID: runID, runAttemptID: UUID())
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            await h.host.test_handleStreamResult(.init(type: type, text: "semantic activity", toolName: "read_file"), session: s, runID: runID, runAttemptID: owner.attemptID)
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), type)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        }
    }

    func testNaturalIngressDoesNotTraverseRangeUntilPositivelyRoutineTerminalCandidate() {
        var ledger = AgentRunQuietLedger()
        let owner = AgentRunOwnership(binding: AgentRunBindingIdentity(tabID: UUID(), persistentSessionID: nil))
        ledger.begin(owner: owner, startKey: 0, provider: .codexExec)
        var visits = 0
        let rows = (0 ..< 10000).lazy.map { index in
            visits += 1
            return AgentChatItem.thinking("thinking", sequenceIndex: index)
        }
        _ = ledger.settle(
            owner: owner,
            terminalState: .completed,
            classifiesQuietCheckIn: true,
            endKey: 9999,
            rangeIsComplete: true,
            rows: rows
        )
        XCTAssertEqual(visits, 0, "Unmarked natural attempt never traverses even a supplied lazy range")
    }
}

extension AgentQuietCheckInLifecycleTests {
    func testACPApprovalCancellationAndBothWaitingStatesKeepAcceptedInteraction() async {
        let (h, s, owner, runID) = fixture(.codexExec)
        let runner = ACPIntegratedAgentModeRunner(
            hooks: h.hooks,
            terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
            toolTrackingHooks: .noOp
        )
        let approval = AgentApprovalRequest(
            requestID: .acp("approval"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "current",
            turnID: "current",
            itemID: "tool"
        )
        await runner.testConsumeQuietEvents([.approvalRequested(approval), .approvalCancelled(approval.requestID)], session: s, runID: runID, owner: owner)
        XCTAssertNil(s.pendingApproval)
        XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Typed interaction survives cancellation without a tool row")
        XCTAssertTrue(s.items.isEmpty)
        _ = await commit(h, s, owner)
        XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        for state in [AgentSessionRunState.waitingForApproval, .waitingForQuestion] {
            let (_, waiting, waitingOwner, _) = fixture()
            waiting.runState = state
            waiting.runState = .running
            XCTAssertNil(waiting.quietLedger.candidateStartKey(owner: waitingOwner))
        }
    }

    func testACPConcurrentApprovalEventsPreserveFIFOAndExactCancellation() async {
        let (h, s, owner, runID) = fixture(.codexExec)
        _ = h
        let runner = ACPIntegratedAgentModeRunner(
            hooks: h.hooks,
            terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
            toolTrackingHooks: .noOp
        )
        func approval(_ providerID: String) -> AgentApprovalRequest {
            AgentApprovalRequest(
                requestID: .acp(providerID),
                method: "session/request_permission",
                kind: .commandExecution,
                threadID: "current",
                turnID: "current",
                itemID: providerID
            )
        }
        let first = approval("first")
        let second = approval("second")
        let third = approval("third")

        await runner.testConsumeQuietEvents([
            .approvalRequested(first),
            .approvalRequested(second),
            .approvalRequested(third)
        ], session: s, runID: runID, owner: owner)
        XCTAssertEqual(s.pendingApprovals, [first, second, third])
        XCTAssertEqual(s.pendingApproval, first, "The visible singular card remains the FIFO head")
        XCTAssertEqual(s.runState, .waitingForApproval)

        await runner.testConsumeQuietEvents([
            .approvalCancelled(second.requestID)
        ], session: s, runID: runID, owner: owner)
        XCTAssertEqual(s.pendingApprovals, [first, third], "Cancellation removes the exact non-head request")
        XCTAssertEqual(s.pendingApproval, first)
        XCTAssertEqual(s.runState, .waitingForApproval)

        await runner.testConsumeQuietEvents([
            .approvalCancelled(first.requestID)
        ], session: s, runID: runID, owner: owner)
        XCTAssertEqual(s.pendingApprovals, [third], "Removing the head promotes the next queued approval")
        XCTAssertEqual(s.pendingApproval, third)
        XCTAssertEqual(s.runState, .waitingForApproval)

        await runner.testConsumeQuietEvents([
            .approvalCancelled(third.requestID)
        ], session: s, runID: runID, owner: owner)
        XCTAssertTrue(s.pendingApprovals.isEmpty)
        XCTAssertNil(s.pendingApproval)
        XCTAssertEqual(s.runState, .running)
    }

    func testDevinRawUnknownPlanEchoAndControllerForeignLoadFencesRemainDisabledTogether() async throws {
        for providerID in [ACPProviderID.devin, .openCode] {
            for (method, update) in [
                ("session/update", [String: Any]()), ("session/update", ["sessionUpdate": 7]),
                ("session/update", ["sessionUpdate": "future_activity"]), ("session/update", ["sessionUpdate": "plan"]),
                ("session/update", ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "own or foreign fragment"]]),
                ("future/method", [:])
            ] {
                for variant in 0 ..< 4 {
                    let provider = AgentSessionLinkCapturingACPProvider(providerID: providerID, commandPath: "/usr/bin/false")
                    provider.usesDefaultNormalizer = true
                    let request = ACPRunRequest(
                        agentKind: providerID == .devin ? .devin : .openCode,
                        modelString: nil,
                        workspacePath: nil,
                        resumeSessionID: nil,
                        attachments: [],
                        taskLabelKind: nil
                    )
                    let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
                    let params: [String: Any] = variant == 3 ? ["sessionId": "current", "update": "malformed"]
                        : ["sessionId": variant == 1 ? "foreign" : "current", "update": update]
                    let events = await controller.test_replayQuietNotifications([(method, params)], sessionID: "current", loadReplay: variant == 2)
                    let expectedCount = providerID == .devin && variant != 1 && variant != 2 ? 1 : 0
                    XCTAssertEqual(events.count, expectedCount, "\(providerID) \(method) \(variant)")
                    let (h, s, owner, runID) = fixture(providerID == .devin ? .devin : .openCode)
                    let runner = ACPIntegratedAgentModeRunner(
                        hooks: h.hooks,
                        terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
                        toolTrackingHooks: .noOp
                    )
                    let sequenceBefore = s.runLifecycle.liveness?.lastAcceptedSequence ?? 0
                    await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
                    XCTAssertEqual(s.runLifecycle.liveness?.lastAcceptedSequence, sequenceBefore + 1 + UInt64(expectedCount))
                    XCTAssertTrue(s.items.isEmpty, "Uncertainty uses existing non-rendering stream, never a UI row")
                    _ = await commit(h, s, owner)
                    XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
                }
            }
        }
        XCTAssertFalse(AgentSessionLinkPrompts.supportsQuietCheckIn(.devin), "One shared predicate keeps future copy and classification disabled together")
    }
}

extension AgentQuietCheckInLifecycleTests {
    func testClaudeTranslatorAndNativeIngressPreserveUnknownOutputBeforeSuppression() async throws {
        let cases: [(String, String)] = [
            ("unknown-assistant-output", #"{"type":"assistant","message":{"id":"w0e-message","content":[{"type":"future_output","value":"opaque"}]}}"#),
            ("unknown-stream-output", #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"future_delta","value":"opaque"}}}"#),
            ("malformed-text-output", #"{"type":"assistant","message":{"id":"w0e-message","content":[{"type":"text","text":17}]}}"#),
            ("system-metadata", #"{"type":"system","subtype":"future_metadata","metadata":{"value":17}}"#)
        ]
        for (label, wire) in cases {
            let (h, s, owner, runID) = fixture()
            defer { s.saveDebounceTask?.cancel() }
            var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
            let normalized = translator.parseNDJSONLine(Data(wire.utf8))
            XCTAssertEqual(normalized.map(\.type), ["event"], label)
            XCTAssertNil(normalized.first?.text, "No new model-facing text: \(label)")
            guard let decoded = try ClaudeCompatiblePluginProtocolCodec.decodeLine(Data(wire.utf8)),
                  case let .streamPayload(payload) = decoded
            else {
                XCTFail("Expected the actual codec's stream payload: \(label)")
                continue
            }
            var providerTranslator = ClaudeCompatiblePluginNDJSONTranslator()
            let dtoResults = providerTranslator.parseStreamPayload(payload).map { ClaudeCompatibleProviderRuntimeBridge.streamResult(from: $0) }
            XCTAssertEqual(dtoResults.map(\.type), normalized.map(\.type), "Both entry points preserve the same negative evidence: \(label)")
            for result in normalized {
                await h.host.test_handleStreamResult(result, session: s, runID: runID, runAttemptID: owner.attemptID)
            }
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "The semantic owner sees negative evidence without the native raw guard: \(label)")
            // Real native codec/controller emits negative evidence before the runner's VM hook.
            await assertClaudeControllerUndeclaredCompletion([wire], expectedTexts: [], finalText: nil, expectsUncertainty: true)
        }
    }
}
