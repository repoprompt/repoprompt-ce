import Observation
import os
@testable import RepoPromptApp
import XCTest

@MainActor
final class ContextBuilderAskUserStateTests: XCTestCase {
    func testTabSessionInitializesWithNoPendingAskUserInteraction() {
        let session = ContextBuilderAgentViewModel.TabSession(tabID: UUID())

        XCTAssertNil(session.pendingAskUser)
        XCTAssertNil(session.askUserContinuation)
        XCTAssertNil(session.pendingAskUserRunID)
        XCTAssertNil(session.askUserTimeoutTask)
        XCTAssertEqual(session.pendingAskUserTimeoutGeneration, 0)
    }

    func testTabSessionStoresStructuredPendingAskUserState() throws {
        let tabID = UUID()
        let interactionID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000128"))
        let session = ContextBuilderAgentViewModel.TabSession(tabID: tabID)
        let interaction = AgentAskUserInteraction(
            id: interactionID,
            title: "Clarify selection",
            context: "Context Builder needs one more detail.",
            timeoutSeconds: 30,
            questions: [
                AgentAskUserQuestion(
                    id: "scope",
                    header: "Scope",
                    question: "Which files should be included?",
                    options: [
                        AgentAskUserOption(label: "Changed only"),
                        AgentAskUserOption(label: "All relevant")
                    ],
                    allowsMultiple: false,
                    allowsCustom: false
                ),
                AgentAskUserQuestion(
                    id: "notes",
                    question: "Any extra constraints?",
                    allowsCustom: true
                )
            ]
        )
        try interaction.validate()

        var drafts = interaction.emptyDrafts()
        drafts["scope"] = AgentAskUserDraft(selectedOptionLabels: ["All relevant"])
        let pending = AgentAskUserPendingState(
            interaction: interaction,
            draftsByQuestionID: drafts,
            currentQuestionIndex: 1
        )

        let runID = UUID()
        session.pendingAskUser = pending
        session.pendingAskUserRunID = runID

        let stored = try XCTUnwrap(session.pendingAskUser)
        XCTAssertEqual(session.pendingAskUserRunID, runID)
        XCTAssertEqual(stored.id, interactionID)
        XCTAssertEqual(stored.currentQuestion?.id, "notes")
        XCTAssertEqual(stored.draftsByQuestionID["scope"]?.selectedOptionLabels, ["All relevant"])
        XCTAssertEqual(stored.legacyDiscoveryQuestion?.id, interactionID)
        XCTAssertEqual(stored.legacyDiscoveryQuestion?.question, "Which files should be included?")
    }

    func testTabSessionObservationIsolatesPendingAskUserFromAgentLogUpdates() throws {
        let session = ContextBuilderAgentViewModel.TabSession(tabID: UUID())
        let pendingAskUserInvalidations = OSAllocatedUnfairLock(initialState: 0)

        withObservationTracking {
            _ = session.pendingAskUser
        } onChange: {
            pendingAskUserInvalidations.withLock { $0 += 1 }
        }

        session.appendLogEntry(AgentLogEntry(timestamp: Date(), type: .tool, message: "read_file"))
        XCTAssertEqual(session.toolCallCount, 1)
        XCTAssertEqual(pendingAskUserInvalidations.withLock { $0 }, 0)

        let interaction = AgentAskUserInteraction(
            id: UUID(),
            title: "Clarify scope",
            timeoutSeconds: 30,
            questions: [
                AgentAskUserQuestion(id: "q1", question: "Continue?", allowsCustom: true)
            ]
        )
        try interaction.validate()
        session.pendingAskUser = AgentAskUserPendingState(
            interaction: interaction,
            draftsByQuestionID: interaction.emptyDrafts(),
            currentQuestionIndex: 0
        )
        XCTAssertEqual(pendingAskUserInvalidations.withLock { $0 }, 1)
    }

    func testTabSessionPlanStatusObservationTracksBackgroundPlanMutations() {
        let session = ContextBuilderAgentViewModel.TabSession(tabID: UUID())
        let planStatusInvalidations = OSAllocatedUnfairLock(initialState: 0)

        withObservationTracking {
            _ = session.planStatus
        } onChange: {
            planStatusInvalidations.withLock { $0 += 1 }
        }

        session.appendLogEntry(AgentLogEntry(timestamp: Date(), type: .system, message: "Scanning"))
        XCTAssertEqual(planStatusInvalidations.withLock { $0 }, 0)

        session.isBackgroundPlanGenerating = true
        XCTAssertEqual(planStatusInvalidations.withLock { $0 }, 1)
        XCTAssertEqual(session.planStatus, .generating)
    }
}
