import Foundation
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentTabSessionObservationTests: XCTestCase {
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

    func testRebindingInvalidatesRecoveredAttachmentReadersAndPreservesTabFile() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let workspaceID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        let recovered = AgentFileAttachment(source: .url("https://example.invalid/recovered.png"))
        let tab = AgentFileAttachment(source: .url("https://example.invalid/tab.png"))
        let tag = AgentTaggedFileAttachment(relativePath: "Main.swift", displayName: "Main.swift")
        session.pendingFileAttachments = [recovered, tab]
        session.pendingTaggedFileAttachments = [tag]
        session.composerState.recoveredQueue = [.init(text: "", attachments: [recovered], tags: [tag], workflow: nil)]
        let files = OSAllocatedUnfairLock(initialState: 0)
        let tags = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = session.pendingFileAttachments
        } onChange: {
            files.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = session.pendingTaggedFileAttachments
        } onChange: {
            tags.withLock { $0 += 1 }
        }
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        XCTAssertEqual(session.pendingFileAttachments, [tab])
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertEqual(files.withLock { $0 }, 1)
        XCTAssertEqual(tags.withLock { $0 }, 1)
    }
}
