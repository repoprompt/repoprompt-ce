import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

final class AgentTabSessionSubStatesTests: XCTestCase {
    func testEphemeralToolResultPayloadStoreTracksMonotonicRevisionsAndPrunesStaleIDs() {
        var store = AgentEphemeralToolResultPayloadStore()
        let firstID = UUID()
        let secondID = UUID()

        store.setPayload("raw-1", for: firstID)
        XCTAssertEqual(store.payloadByItemID[firstID], "raw-1")
        XCTAssertEqual(store.revisionByItemID[firstID], 1)

        // Identical write is a no-op and does not advance revision.
        store.setPayload("raw-1", for: firstID)
        XCTAssertEqual(store.revisionByItemID[firstID], 1)

        // Updating payload advances revision; replacing map filters dead IDs and empties.
        store.replaceMap([firstID: "raw-2", secondID: ""], liveItemIDs: [firstID, secondID])
        XCTAssertEqual(store.payloadByItemID, [firstID: "raw-2"])
        XCTAssertEqual(store.revisionByItemID[firstID], 2)
        XCTAssertNil(store.revisionByItemID[secondID])

        store.replaceMap([firstID: "raw-2"], liveItemIDs: [])
        XCTAssertTrue(store.payloadByItemID.isEmpty)
        XCTAssertTrue(store.revisionByItemID.isEmpty)
    }

    func testACPModelParameterSelectionTrackerAdvancesRevisionOnChangesAndExplicitWrites() {
        var tracker = AgentACPModelParameterSelectionTracker()
        let selection = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "claude-sonnet-4-6",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        XCTAssertEqual(tracker.revision(for: selection.identity), 0)

        tracker.selections = [selection]
        let afterAssign = tracker.revision(for: selection.identity)
        XCTAssertGreaterThan(afterAssign, 0)

        // Setting the exact same selections again does not bump revision.
        tracker.selections = [selection]
        XCTAssertEqual(tracker.revision(for: selection.identity), afterAssign)

        // Explicit write bumps revision even for a normalized no-op.
        tracker.recordAcceptedWrite([selection])
        XCTAssertGreaterThan(tracker.revision(for: selection.identity), afterAssign)
    }

    func testSessionRunMetadataPreservesFirstOriginWorkflow() {
        var metadata = AgentSessionRunMetadata()
        let firstWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Initial",
            template: "$ARGUMENTS"
        )
        let secondWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Follow-up",
            template: "$ARGUMENTS"
        )
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let t1 = Date(timeIntervalSinceReferenceDate: 200)

        XCTAssertFalse(metadata.recordIfAccepted(wasActiveBeforeStart: true, dispatchAccepted: true, workflow: firstWorkflow, startedAt: t0))
        XCTAssertTrue(metadata.recordIfAccepted(wasActiveBeforeStart: false, dispatchAccepted: true, workflow: firstWorkflow, startedAt: t0))
        XCTAssertEqual(metadata.originWorkflowID, firstWorkflow.id)
        XCTAssertEqual(metadata.originWorkflowDisplayName, "Initial")
        XCTAssertEqual(metadata.lastRunStartedAt, t0)

        XCTAssertTrue(metadata.recordAccepted(workflow: secondWorkflow, startedAt: t1))
        XCTAssertEqual(metadata.originWorkflowID, firstWorkflow.id)
        XCTAssertEqual(metadata.originWorkflowDisplayName, "Initial")
        XCTAssertEqual(metadata.lastRunStartedAt, t1)
    }

    func testRestorationStateRemapsAuthoritativeProofOnlyAcrossSingleRefusedTransition() {
        var state = AgentTabSessionRestorationState()
        let binding = AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID())
        state.persistentSessionBindingIdentity = binding
        state.bindingTransitionGeneration = 1
        let originalToken = AgentSessionRestorationBindingToken(bindingIdentity: binding, bindingTransitionGeneration: 1)
        let previousReadiness = AgentSessionRestorationReadiness.authoritative(originalToken, .persistedPayloadApplied)

        // Advance generation by 1 and clear readiness to .unbound (simulating refused transition).
        state.bindingTransitionGeneration = 2
        state.restorationReadiness = .unbound
        let remapped = state.remappedReadinessAfterRefusedTransition(previousReadiness)
        XCTAssertEqual(
            remapped,
            .authoritative(
                AgentSessionRestorationBindingToken(bindingIdentity: binding, bindingTransitionGeneration: 2),
                .persistedPayloadApplied
            )
        )

        // Skipping a generation (1 -> 3) must fail closed.
        state.bindingTransitionGeneration = 3
        XCTAssertNil(state.remappedReadinessAfterRefusedTransition(previousReadiness))
    }
}
