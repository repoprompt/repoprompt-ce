import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentTabSessionObservationTests: XCTestCase {
    func testLastUserInteractionDateCachesMissesAndInvalidatesOnSourceEdits() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        session.items = [AgentChatItem(timestamp: start, kind: .assistant, text: "hello")]
        let scans = session.test_lastUserInteractionDateScanCount
        XCTAssertNil(session.lastUserInteractionDate)
        XCTAssertNil(session.lastUserInteractionDate)
        XCTAssertEqual(session.test_lastUserInteractionDateScanCount, scans + 1)

        let sent = start.addingTimeInterval(10)
        session.appendItem(AgentChatItem(timestamp: sent, kind: .user, text: "follow up"))
        XCTAssertEqual(session.lastUserInteractionDate, sent)
        XCTAssertEqual(session.lastUserInteractionDate, sent)
        XCTAssertEqual(session.test_lastUserInteractionDateScanCount, scans + 2)

        // A completed ask_user result changes the date without changing the array length.
        let answered = sent.addingTimeInterval(30)
        var result = AgentChatItem(
            timestamp: answered, kind: .toolResult, text: "", toolName: "ask_user",
            toolInvocationID: UUID(), toolResultJSON: "{}", sequenceIndex: 2
        )
        session.appendItem(result)
        XCTAssertEqual(session.lastUserInteractionDate, sent)
        result.toolResultJSON = #"{"response":"yes"}"#
        session.replaceItem(at: 2, with: result)
        XCTAssertEqual(session.lastUserInteractionDate, answered)
        XCTAssertEqual(session.lastUserInteractionDate, answered)
        XCTAssertEqual(session.test_lastUserInteractionDateScanCount, scans + 4)
        session.items = []
        XCTAssertNil(session.lastUserInteractionDate)
    }

    func testClaudeRecoveryTracksConversationChangesWithAnExistingHold() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.providerSessionID = "first"
        session.oversight.claudeContextAutoWakeHold = ClaudeContextAutoWakeHold(
            provider: .claudeCode,
            failure: ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .apiError, conversationID: "first"),
            conversationID: "first"
        )
        var visible: [Bool] = []
        let observation = session.observeBannerStateChanges { visible.append(session.activeClaudeContextAutoWakeHold != nil) }
        defer { observation.cancel() }
        session.providerSessionID = "second"
        session.providerSessionID = "third"
        session.providerSessionID = "first"
        XCTAssertEqual(visible, [false, true])
    }

    func testSwitchInputsObserveNonemptyDraftEditsOnlyWhileSubscribed() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.composerState.draftText = "first"
        var edits: [String] = []
        var banners = 0
        let observation = session.observeProviderSwitchInputs { edits.append(session.composerState.draftText) }
        let recovery = session.observeBannerStateChanges { banners += 1 }
        defer { recovery.cancel() }
        session.composerState.draftText = "second"
        observation.cancel()
        session.composerState.draftText = "third"
        XCTAssertEqual(edits, ["second"])
        XCTAssertEqual(banners, 0)
    }

    func testSwitchInputsTrackEffortChangesWithoutDuplicateEvents() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var emissions = 0
        let observation = session.observeProviderSwitchInputs { emissions += 1 }
        defer { observation.cancel() }
        session.selectedReasoningEffortRaw = "high"
        session.selectedReasoningEffortRaw = "high"
        session.selectedClaudeEffortRaw = "low"
        XCTAssertEqual(emissions, 2)
    }

    func testCombinedObserverReceivesEachChangeOnceAndReadsSettledState() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var prompts: [String?] = []
        let observation = session.observeStateAndMonitorReadinessChanges {
            prompts.append(session.waitingPrompt)
        }
        defer { observation.cancel() }

        session.waitingPrompt = "Continue?"
        XCTAssertEqual(prompts, ["Continue?"])
        session.runState = .waitingForUser
        XCTAssertEqual(prompts.count, 2)
        session.attachmentNotice = (UUID(), "Invalid image")
        session.emitMonitorObservationSignal()
        session.waitingPrompt = nil
        XCTAssertEqual(prompts, ["Continue?", "Continue?", "Continue?", "Continue?", nil])
    }

    func testQueuedInitialAndSubsequentReadinessDeliveryRespectCancellation() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var cancelled = 0
        var active: [String?] = []
        let obsolete = session.observeMonitorReadinessChanges(emitInitial: true, deliverOnMainAsync: true) {
            cancelled += 1
        }
        let live = session.observeMonitorReadinessChanges(deliverOnMainAsync: true) {
            active.append(session.waitingPrompt)
        }
        defer { live.cancel() }
        session.waitingPrompt = "Confirm"
        obsolete.cancel()
        XCTAssertTrue(active.isEmpty)
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(active, ["Confirm"])
        XCTAssertEqual(cancelled, 0)
    }

    func testMCPAndReadinessSeeCommittedItemRevisionsAndIndices() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var revisions: [Int] = []
        var counts: [Int] = []
        let mcp = session.observeMCPStateChanges {
            XCTAssertFalse(session.suppressSourceItemsChanged)
            XCTAssertEqual(session.liveItemIDs, Set(session.items.map(\.id)))
            revisions.append(session.sourceItemsRevision)
        }
        let monitor = session.observeMonitorReadinessChanges {
            counts.append(session.liveItemIDs.count)
        }
        defer {
            monitor.cancel()
            mcp.cancel()
        }
        var item = AgentChatItem(kind: .assistant, text: "start", sequenceIndex: 0)
        item.isStreaming = true
        session.appendItem(item)
        XCTAssertTrue(session.appendAssistantText(" end", at: 0))
        XCTAssertTrue(session.mutateItemsBatch { $0.append(.init(kind: .user, text: "next", sequenceIndex: 1)) })
        session.removeItem(at: 0)
        session.setItemsSilently([], reason: .clearedChat)
        XCTAssertEqual(revisions, [1, 2, 3, 4, 5])
        XCTAssertEqual(counts, [1, 1, 2, 1, 0])
    }

    func testDirectDuplicateIDRepairOnlyPublishesTheRepairedList() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var observations: [Set<UUID>] = []
        let token = session.observeStateChanges { observations.append(session.liveItemIDs) }
        defer { token.cancel() }
        let item = AgentChatItem(kind: .assistant, text: "same ID", sequenceIndex: 0)
        session.items = [item, item]
        XCTAssertEqual(session.items, [item])
        XCTAssertEqual(observations, [[item.id]])
    }

    func testRebindingNotifiesRecoveredAttachmentStateChangeAndPreservesTabFile() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let workspaceID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        let recovered = AgentFileAttachment(source: .url("https://example.invalid/recovered.png"))
        let tab = AgentFileAttachment(source: .url("https://example.invalid/tab.png"))
        let tag = AgentTaggedFileAttachment(relativePath: "Main.swift", displayName: "Main.swift")
        session.pendingFileAttachments = [recovered, tab]
        session.pendingTaggedFileAttachments = [tag]
        session.composerState.recoveredQueue = [.init(text: "", attachments: [recovered], tags: [tag], workflow: nil)]
        var stateChanges = 0
        var bannerChanges = 0
        let stateToken = session.observeStateChanges { stateChanges += 1 }
        let bannerToken = session.observeBannerStateChanges { bannerChanges += 1 }
        defer {
            stateToken.cancel()
            bannerToken.cancel()
        }
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        XCTAssertEqual(session.pendingFileAttachments, [tab])
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertGreaterThanOrEqual(stateChanges, 1)
        XCTAssertGreaterThanOrEqual(bannerChanges, 1)
    }

    func testBannerObserverFiresOnBannerTransitionsAndIgnoresHotStreamMutations() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var bannerChanges = 0
        let token = session.observeBannerStateChanges { bannerChanges += 1 }
        defer { token.cancel() }

        // Hot streaming/transcript/draft mutations must never notify banner observers.
        session.draftText = "typing"
        session.pendingAssistantDelta += "token"
        session.appendItem(.assistant("streamed", sequenceIndex: 0))
        XCTAssertEqual(bannerChanges, 0)

        // Banner-relevant transitions notify cleanly.
        session.pendingHandoff.awaitsLocalClaudeOverflowInput = true
        XCTAssertEqual(bannerChanges, 1)
        session.runState = .running
        XCTAssertEqual(bannerChanges, 2)
        session.runState = .completed
        XCTAssertEqual(bannerChanges, 3)
        session.providerSessionID = "claude-conv-1"
        XCTAssertEqual(bannerChanges, 4)
        session.providerSessionID = "claude-conv-2"
        XCTAssertEqual(bannerChanges, 4, "Non-nil -> non-nil session ID update does not alter banner presence")
    }
}
