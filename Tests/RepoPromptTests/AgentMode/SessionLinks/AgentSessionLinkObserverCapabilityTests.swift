import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Operation-time observer capability re-checks, and redaction of the agent-facing status preview.
///
/// A grant is created against an eligible observer, but eligibility is not frozen at creation. These
/// tests pin the two ways that can go wrong: a session that keeps its endpoint identity while losing
/// the capability, and a status snapshot that carries model-generated prose straight to an observer.
@MainActor
final class AgentSessionLinkObserverCapabilityTests: XCTestCase {
    // MARK: - Redacted status preview

    func testAssistantPreviewIsRedactedBeforeTheByteCap() throws {
        let home = "/Users/monitored"
        let items = [
            AgentChatItem.assistant("older", sequenceIndex: 0),
            AgentChatItem.assistant(
                "Deployed with Authorization: Bearer abc123def456ghi from \(home)/projects/app",
                sequenceIndex: 1
            )
        ]
        let preview = try XCTUnwrap(
            AgentSessionLinkObservationProjection.latestVisibleAssistantPreview(items: items, homeDirectory: home)
        )
        XCTAssertFalse(preview.contains("abc123def456ghi"))
        XCTAssertFalse(preview.contains(home))
        XCTAssertTrue(preview.contains(AgentSessionLinkTextRedactor.placeholder))
        XCTAssertTrue(preview.contains("~/projects/app"))
    }

    func testPreviewRedactionSurvivesTheDomainSnapshotCap() throws {
        let home = "/Users/monitored"
        // A secret placed past the 280-byte preview cap: redacting after capping would leave a
        // truncated credential fragment the redactor never inspected.
        let filler = String(repeating: "a", count: 400)
        let items = [
            AgentChatItem.assistant("\(filler) api_key=sk-abcdefghijklmnopqrstuvwx", sequenceIndex: 0)
        ]
        let preview = try XCTUnwrap(
            AgentSessionLinkObservationProjection.latestVisibleAssistantPreview(items: items, homeDirectory: home)
        )
        XCTAssertFalse(preview.contains("sk-abcdefghijklmnopqrstuvwx"))

        let snapshot = DomainAgentSessionObservationSnapshot(
            sessionID: UUID(),
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: preview,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 1)
        )
        let capped = try XCTUnwrap(snapshot.latestVisibleAssistantPreview)
        XCTAssertLessThanOrEqual(
            capped.utf8.count,
            DomainAgentSessionLinkTextBudget.assistantPreviewMaxBytes
        )
        XCTAssertFalse(capped.contains("sk-"))
    }

    // MARK: - Status projection contract

    private func makeStatusCandidate(tabID: UUID) -> AgentSessionLinkEndpointCandidate {
        AgentSessionLinkEndpointCandidate(
            windowID: 1,
            workspaceID: UUID(),
            tabID: tabID,
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            locationLabel: "worktree/main"
        )
    }

    /// The narrow UI projection and the agent-facing snapshot must never disagree about state.
    ///
    /// They are separate code paths for cost reasons only, so this pins them together across the
    /// states an Oversee row actually distinguishes.
    func testNarrowStatusProjectionMatchesTheFullSnapshotAcrossStates() {
        let mutations: [(String, (AgentModeViewModel.TabSession) -> Void)] = [
            ("idle", { _ in }),
            ("running", { $0.runState = .running }),
            ("completed is still idle", { $0.runState = .completed }),
            ("failed is still idle", { $0.runState = .failed }),
            ("waiting for user", { $0.runState = .waitingForUser }),
            ("waiting for approval", { $0.runState = .waitingForApproval }),
            ("waiting for question", { $0.runState = .waitingForQuestion })
        ]
        for (label, mutate) in mutations {
            let tabID = UUID()
            let session = AgentModeViewModel.TabSession(tabID: tabID)
            mutate(session)
            let candidate = makeStatusCandidate(tabID: tabID)

            let projection = AgentSessionLinkObservationProjection.statusProjection(for: session)
            let snapshot = AgentSessionLinkObservationProjection.observationSnapshot(for: session, candidate: candidate, subagentCounts: (running: 0, finished: 0))

            XCTAssertEqual(projection.status, snapshot.status, label)
            XCTAssertEqual(projection.pendingInteractionKind, snapshot.pendingInteractionKind, label)
            XCTAssertEqual(projection.lastActivityAt, snapshot.lastActivityAt, label)
            XCTAssertEqual(
                AgentMonitorLinkStatus(
                    status: projection.status,
                    pendingInteraction: projection.pendingInteractionKind
                ),
                AgentMonitorLinkStatus(
                    status: snapshot.status,
                    pendingInteraction: snapshot.pendingInteractionKind
                ),
                label
            )
        }
    }

    func testStatusProjectionIgnoresTranscriptContentEntirely() {
        let tabID = UUID()
        let session = AgentModeViewModel.TabSession(tabID: tabID)
        session.runState = .running
        let baseline = AgentSessionLinkObservationProjection.statusProjection(for: session)

        // Transcript churn is the high-frequency event on a streaming target. It must not change,
        // or cost, anything the status projection reads.
        session.items = (0 ..< 200).map {
            AgentChatItem.assistant("chunk \($0) api_key=sk-abcdefghijklmnopqrstuvwx", sequenceIndex: $0)
        }
        XCTAssertEqual(AgentSessionLinkObservationProjection.statusProjection(for: session), baseline)
    }

    func testStreamingAndNonAssistantRowsAreNeverPreviewed() {
        var streaming = AgentChatItem.assistant("partial secret token=abcdefghijklmnop", sequenceIndex: 2)
        streaming.isStreaming = true
        let items = [
            AgentChatItem.assistant("settled answer", sequenceIndex: 0),
            AgentChatItem.thinking("private deliberation", sequenceIndex: 1),
            streaming,
            AgentChatItem.toolResult(
                name: "git",
                argsJSON: nil,
                resultJSON: #"{"token":"abcdefghijklmnop"}"#,
                isError: false,
                sequenceIndex: 3
            )
        ]
        XCTAssertEqual(
            AgentSessionLinkObservationProjection.latestVisibleAssistantPreview(items: items, homeDirectory: "/Users/monitored"),
            "settled answer"
        )
    }
}
