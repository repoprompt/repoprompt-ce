import AppKit
import Combine
import Foundation
import MCP
import Observation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptMCPToolOutput
@_spi(TestSupport) @testable import RepoPromptApp
@testable import RepoPromptPersistence
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
extension AgentSessionLinkRuntimeBridgeTests {
    /// Either endpoint may stop the link. The target's Stop button revokes with the `linkID` and
    /// `generation` carried on its **inbound** row, so this drives revocation from exactly that data
    /// rather than from the observer's outbound row.
    func testTargetInitiatedStopFromItsInboundRowClearsBothEndpoints() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        let inboundRow = try XCTUnwrap(targetProps.inbound.first)
        await fixture.bridge.revokeLink(linkID: inboundRow.linkID, generation: inboundRow.generation)
        await fixture.bridge.test_settleProjections()

        let clearedObserver = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let clearedTarget = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertTrue(clearedObserver.outbound.isEmpty)
        XCTAssertTrue(clearedTarget.inbound.isEmpty)
        XCTAssertEqual(
            clearedObserver.recentNotices.first?.message,
            "Oversight of Build API ended: the relationship was unlinked."
        )
        XCTAssertEqual(
            clearedTarget.recentNotices.first?.message,
            "Planning no longer oversees this session: the relationship was unlinked."
        )
        let stateAfterRevoke = await pollState(fixture)
        XCTAssertNil(stateAfterRevoke)
    }

    /// A revoked last link must publish an empty inventory at a *new* revision: that revision change
    /// is the only signal that owes the observer its single closing supplement.
    func testRevokingTheLastLinkPublishesAnEmptyInventoryAtANewRevision() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let active = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()

        let ended = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertTrue(ended.isEmpty)
        XCTAssertGreaterThan(ended.linkSetRevision, active.linkSetRevision)
    }

    /// Re-adding oversight after the last link was revoked must never leave a published inventory
    /// that says "empty" while the replacement grant is already live and callable.
    ///
    /// Pins the R7-A sequence: an inventory the observer already accepted, a final revocation that
    /// publishes empty, then a replacement activation. `activateLink` commits the grant inside the
    /// authority actor while `addMonitorLink` is suspended on the hop, so between that instant and
    /// the projection refresh the observer is genuinely linked. A dispatch composing its supplement
    /// there against the still-empty published inventory renders the *terminal* revocation notice —
    /// "you are no longer overseeing any session", "the tool is no longer available to you" — both
    /// already false, since `hasActiveOutboundLink` answers `true` and the tool is advertised again.
    ///
    /// The observation install is the assertion point because the bridge performs it after
    /// activation and before the refresh, i.e. strictly inside that window. What must hold there is
    /// that the published inventory is never a claimable *lie*: it is either withheld outright, or it
    /// already names the new target. Never empty-while-linked.
    func testReAddingAfterTheLastRevocationNeverPublishesAnEmptyInventoryWhileLinked() async throws {
        let fixture = makeFixture()
        let observerEndpoint = fixture.observer.domainEndpoint
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()
        let revoked = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observerEndpoint])
        XCTAssertTrue(revoked.isEmpty, "precondition: the closing inventory is published empty")

        var enteredWindow = false
        var publishedInWindow: AgentSessionLinkPromptInventory?
        fixture.host.duringObservationInstall = { host in
            enteredWindow = true
            publishedInWindow = host.publishedInventoriesByEndpoint[observerEndpoint]
        }
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }

        // Guards the assertion below against passing because the window was never reached.
        XCTAssertTrue(enteredWindow, "the post-activation window was never entered")
        if let publishedInWindow {
            XCTAssertEqual(
                publishedInWindow.items.map(\.targetSessionID),
                [fixture.target.sessionID],
                "an inventory published while the grant is live must name it"
            )
        }
        let settled = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observerEndpoint])
        XCTAssertEqual(settled.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertGreaterThan(settled.linkSetRevision, revoked.linkSetRevision)
    }

    /// Status churn on the target must never advance the observer's link-set revision: if it did,
    /// every streamed chunk on a busy target would re-inject an oversight supplement.
    func testTargetStatusTransitionsNeverAdvanceTheObserverLinkSetRevision() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let seeded = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])

        await publishStatus(fixture, .running, preview: "working", at: 200)
        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        await publishStatus(fixture, .idle, preview: "done", at: 400)

        let after = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(after.linkSetRevision, seeded.linkSetRevision)
        XCTAssertEqual(after.items.map(\.targetSessionID), [fixture.target.sessionID])
    }

    /// The observer's poll snapshot and Oversee row must follow the full user-visible arc, and each
    /// distinct state must advance `change_sequence` so a parked `wait` wakes on every one of them.
    func testObserverFollowsRunningThenAwaitingUserThenIdleAndWakesOnEachTransition() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let rawSeeded = await pollState(fixture)
        let seededState = try XCTUnwrap(rawSeeded)
        XCTAssertEqual(seededState.snapshot.status, .idle)

        await publishStatus(fixture, .running, preview: "working", at: 200)
        let rawRunning = await pollState(fixture)
        let running = try XCTUnwrap(rawRunning)
        XCTAssertEqual(running.snapshot.status, .running)
        XCTAssertFalse(running.snapshot.idleForSend)
        XCTAssertGreaterThan(running.changeSequence, seededState.changeSequence)
        let runningRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(runningRow.status, .running)

        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        let rawAwaiting = await pollState(fixture)
        let awaiting = try XCTUnwrap(rawAwaiting)
        XCTAssertEqual(awaiting.snapshot.status, .awaitingUser)
        XCTAssertEqual(awaiting.snapshot.pendingInteractionKind, .approval)
        XCTAssertFalse(awaiting.snapshot.idleForSend)
        XCTAssertGreaterThan(awaiting.changeSequence, running.changeSequence)
        let awaitingRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(awaitingRow.status, .awaitingUser)

        await publishStatus(fixture, .idle, preview: "done", at: 400)
        let rawIdle = await pollState(fixture)
        let idle = try XCTUnwrap(rawIdle)
        XCTAssertEqual(idle.snapshot.status, .idle)
        XCTAssertNil(idle.snapshot.pendingInteractionKind)
        XCTAssertTrue(idle.snapshot.idleForSend)
        XCTAssertGreaterThan(idle.changeSequence, awaiting.changeSequence)
        let idleRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(idleRow.status, .idle)
    }

    func testApprovalPromotionWithSameCoarseStateAdvancesObservation() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let firstApprovalID = UUID()
        let secondApprovalID = UUID()

        await publishStatus(
            fixture,
            .awaitingUser,
            pendingInteraction: .approval,
            pendingApprovalID: firstApprovalID,
            at: 300
        )
        let firstState = await pollState(fixture)
        let first = try XCTUnwrap(firstState)
        XCTAssertEqual(first.snapshot.pendingApprovalID, firstApprovalID)

        await publishStatus(
            fixture,
            .awaitingUser,
            pendingInteraction: .approval,
            pendingApprovalID: secondApprovalID,
            at: 300
        )
        let secondState = await pollState(fixture)
        let second = try XCTUnwrap(secondState)
        XCTAssertEqual(second.snapshot.pendingInteractionKind, .approval)
        XCTAssertEqual(second.snapshot.pendingApprovalID, secondApprovalID)
        XCTAssertGreaterThan(
            second.changeSequence,
            first.changeSequence,
            "same-kind approval promotion is a real observation change, not a no-op refresh"
        )
    }

    /// The first inbound link advertises the self-scoped waiting declaration to the target; the last
    /// revocation removes it. Both endpoints therefore refresh exactly at those membership edges.
    func testAddAndRevokeInvalidateObserverAndTargetsToolAdvertisement() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        let afterAdd = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both add invalidations"
        )
        XCTAssertEqual(Set(afterAdd), [fixture.observer.sessionID, fixture.target.sessionID])

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)

        let afterRevoke = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both revoke invalidations"
        )
        XCTAssertEqual(Set(afterRevoke), [fixture.observer.sessionID, fixture.target.sessionID])
    }

    /// The inline notification is the half that survives a dropped change-feed event, so it has to
    /// land without the feed running at all.
    func testMembershipChangesInvalidateAdvertisementWithoutTheChangeFeed() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let afterAdd = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(afterAdd),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "an add with no feed running must re-advertise both endpoints"
        )

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let afterRevoke = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(afterRevoke),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "a last revoke with no feed running must re-advertise both endpoints"
        )
    }

    /// The stale-endpoint sweep is a self-repair path, so it must not be the one membership mutation
    /// that still depends on the lossy feed to re-advertise. Runs with the feed stopped, so the
    /// inline notification is the whole assertion.
    func testStaleEndpointSweepReAdvertisesWithoutTheChangeFeed() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = await fixture.advertisement.drain()

        // No lifecycle hook fires: the observer's window simply stops reporting the endpoint.
        fixture.host.candidates = [fixture.target]
        await fixture.bridge.revalidateLiveEndpoints()

        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(recorded),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "the sweep revoked the grant without telling both affected endpoints to re-advertise"
        )
    }

    /// Adding a link to a target that rebound in place makes the authority revoke the previous
    /// incarnation's inbound links from inside `reserveLink`. Those belong to a *different* observer,
    /// which loses its grant and must be re-advertised on the same call rather than through the feed.
    func testReAddingAReboundTargetReAdvertisesTheDispossessedObserver() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = await fixture.advertisement.drain()

        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration &+ 1,
            displayName: "Build API"
        )
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, secondObserver, rebound]

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("expected added, got \(second)") }

        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(recorded),
            [fixture.observer.sessionID, secondObserver.sessionID, fixture.target.sessionID],
            "the rebound did not re-advertise every endpoint whose tool availability changed"
        )
        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "only the new observer's link survives the drift")
        let survivor = await linkReference(fixture, observer: secondObserver.sessionID)
        XCTAssertNotNil(survivor)
    }

    /// A target running, asking for approval, and going idle changes nobody's grant, so it must
    /// produce no `list_changed` traffic at all.
    ///
    /// Proven by ordering: the three status events are enqueued ahead of the fence, so draining behind
    /// the fence would surface anything they emitted.
    func testTargetStatusChangeNeverInvalidatesAnyToolAdvertisement() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both add invalidations"
        )

        await publishStatus(fixture, .running, preview: "working", at: 200)
        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        await publishStatus(fixture, .idle, preview: "done", at: 400)

        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(
            recorded,
            [],
            "status churn re-advertised a catalog; a status change grants nothing"
        )
    }

    /// Two observers of one target are independent grants. Adding the second must re-advertise only
    /// the second observer, leaving the first observer's connection untouched.
    func testASecondObserverInvalidatesOnlyItsOwnAdvertisement() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both first-add invalidations"
        )

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        let recorded = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both second-add invalidations"
        )
        XCTAssertEqual(Set(recorded), [secondObserver.sessionID])

        // Each observer's inventory names the shared target without referencing the other observer.
        await fixture.bridge.test_settleProjections()
        let firstInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let secondInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[secondObserver.sessionID])
        XCTAssertEqual(firstInventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(secondInventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(secondInventory.observerSessionID, secondObserver.sessionID)
    }

    /// A duplicate add creates no second generation, so it changes no grant set and must not emit a
    /// redundant `list_changed` to the observer that already holds the link.
    func testDuplicateAddDoesNotReAdvertise() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both add invalidations"
        )

        guard case .alreadyLinked = await addLink(fixture) else { return XCTFail("expected alreadyLinked") }

        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(
            recorded,
            [],
            "the duplicate add re-advertised despite creating no new grant"
        )
    }

    // MARK: - Overseer-created lanes

    func testRoleLaneCreationUsesDestinationAvailabilityWithoutSubstitution() async throws {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .cursor)
        defer { registry.test_reset(providerID: .cursor) }
        let cursorModel = AgentModelOption(
            rawValue: AgentModel.cursorAuto.rawValue, displayName: "Auto", description: nil, isDefault: true
        )
        XCTAssertTrue(registry.updateDiscoveredModels(
            .init(options: [cursorModel], currentModelRaw: cursorModel.rawValue), for: .cursor
        ))

        let store = GlobalSettingsStore.shared
        let originalProfile = store.globalAgentModelsProfile()
        defer { store.setGlobalAgentModelsProfile(originalProfile, contextBuilderWriteIntent: .preserveExistingOwnership) }
        let scenarios: [(name: String, agent: AgentProviderKind, model: String, connected: Bool)] = [
            ("connected Grok", .grokBuild, AgentModel.defaultModel.rawValue, true),
            ("connected Cursor", .cursor, cursorModel.rawValue, true),
            ("disconnected Grok", .grokBuild, AgentModel.defaultModel.rawValue, false),
            ("disconnected Codex", .codexExec, AgentModel.gpt61SolHigh.rawValue, false)
        ]
        for scenario in scenarios {
            let fixture = makeFixture()
            try installLaneIntentStore(fixture)
            guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
            let lane = prepareCreatedLane(fixture)
            let available = AgentModelCatalog.AvailabilityContext(
                claudeCodeAvailable: false,
                codexAvailable: scenario.agent == .codexExec,
                openCodeAvailable: false,
                cursorAvailable: scenario.agent == .cursor,
                grokBuildAvailable: scenario.agent == .grokBuild
            )
            // Opposite states distinguish the destination window from the observer window.
            fixture.host.modelAvailabilityByWindow[fixture.observer.windowID] = scenario.connected ? .none : available
            fixture.host.modelAvailabilityByWindow[fixture.target.windowID] = scenario.connected ? available : .none
            var profile = originalProfile
            profile.mcpAgentRoleOverrides = ["pair": AgentModelSelectionID(
                agentRaw: scenario.agent.rawValue, modelRaw: scenario.model
            ).rawValue]
            store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)

            let receipt = await fixture.bridge.createLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: scenario.name)
            ) {
                .available(AgentSessionLaneDestination(windowID: fixture.target.windowID, workspaceID: fixture.target.workspaceID, workspaceName: "Destination"))
            }
            if scenario.connected {
                XCTAssertEqual(receipt.result, .created, "\(scenario.name): a valid destination pin must create the lane")
                XCTAssertEqual(receipt.sessionID, lane.sessionID, scenario.name)
                XCTAssertEqual(fixture.host.laneCreationCount, 1, scenario.name)
                XCTAssertEqual(fixture.host.lastLaneSelection?.agentRaw, scenario.agent.rawValue, "\(scenario.name): no provider substitution")
                XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, scenario.model, "\(scenario.name): no model substitution")
            } else {
                XCTAssertEqual(receipt.reason, .roleUnavailable, "\(scenario.name): unavailable destination pins must fail closed")
                XCTAssertNil(receipt.sessionID, scenario.name)
                XCTAssertEqual(fixture.host.laneCreationCount, 0, "\(scenario.name): refuse before allocation")
                XCTAssertNil(fixture.host.lastLaneSelection, scenario.name)
            }
        }
    }

    func testUnknownLaneWorkflowRefusesBeforeHostAllocation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let request = AgentSessionLaneCreateRequest(
            idempotencyKey: "unknown-workflow",
            role: "pair",
            sessionName: "Lane",
            message: "Investigate",
            workflowReference: .name("Invesitgate")
        )
        let receipt = await createLane(fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request)
        XCTAssertEqual(receipt.reason, .workflowUnavailable)
        XCTAssertNil(receipt.sessionID)
        XCTAssertFalse(receipt.linked)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLaneWithoutContinuityStoreStillReachesHostAdmission() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .hostUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "Missing continuity is not a live admission veto")
    }

    func testMissingLaneCreationHostHasDistinctRefusalFromDestinationUnavailable() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "missing-host")
        )
        XCTAssertEqual(receipt.result, .refused)
        XCTAssertEqual(receipt.reason, .hostUnavailable)
        XCTAssertNil(receipt.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneCreationJoinsInFlightAndReplaysBoundedReceiptWithoutSecondAllocation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "host creation entered")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let request = laneRequest(fixture)
        var first: AgentSessionLaneCreateReceipt?
        var second: AgentSessionLaneCreateReceipt?
        let completed = expectation(description: "joined creation completed")
        completed.expectedFulfillmentCount = 2
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: request
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        let beforeDurableProof = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(beforeDurableProof.items.isEmpty, "Add must wait for the host's first-save proof")
        Task { @MainActor in
            second = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: request,
                workspaceName: "Changed while creating"
            )
            completed.fulfill()
        }
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
        XCTAssertEqual(first?.sessionID, lane.sessionID)
        XCTAssertEqual(second?.sessionID, lane.sessionID)
        XCTAssertEqual(first?.workspaceName, "Original destination")
        XCTAssertEqual(second?.workspaceName, first?.workspaceName)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        let replay = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: request,
            workspaceName: "Changed before replay"
        )
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(replay.workspaceName, first?.workspaceName)
        let conflict = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "different")
        )
        XCTAssertEqual(conflict.reason, .idempotencyConflict)
    }

    func testLaneKeyIsClaimedBeforeAuthorizationCanSuspend() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "claim is installed")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterLaneCreationClaim = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "both same-key callers settle")
        completed.expectedFulfillmentCount = 2
        var first: AgentSessionLaneCreateReceipt?
        var joined: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        Task { @MainActor in
            joined = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        let conflict = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "different payload")
        )
        XCTAssertEqual(conflict.reason, .idempotencyConflict)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.sessionID, lane.sessionID)
        XCTAssertEqual(joined?.sessionID, lane.sessionID)
        XCTAssertEqual(joined?.duplicate, true)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneFreezeCancelsClaimBeforeTransactionRegistration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let entered = expectation(description: "claimed before registration")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterLaneCreationClaim = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "frozen claim settled")
        var receipt: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        fixture.bridge.freezeForTermination()
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(receipt?.reason, .shuttingDown)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLanePreallocationRefusalCanRetrySameKey() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let refused = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "retry"),
            resolveDestination: { .unavailable(.callerWindowHasNoWorkspace) }
        )
        XCTAssertEqual(refused.reason, .destinationUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        try installLaneIntentStore(fixture)
        _ = prepareCreatedLane(fixture)
        let retried = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "retry")
        )
        XCTAssertEqual(retried.result, .created)
        XCTAssertFalse(retried.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneDestinationRefusalCanRetrySameKeyAfterWorkspaceReturns() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let request = laneRequest(fixture, key: "workspace-retry")
        let unavailable = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .unavailable(.callerWindowHasNoWorkspace) }
        )
        XCTAssertEqual(unavailable.reason, .destinationUnavailable)
        let resumed = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: request
        )
        XCTAssertEqual(resumed.result, .created)
        XCTAssertFalse(resumed.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneSaveFailureNeverCallsAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture, saved: false)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .saveFailed)
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertEqual(receipt.workspaceName, "Original destination")
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertEqual(inbound.items.count, 0)
        let replay = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture),
            workspaceName: "Changed before tombstone replay"
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(replay.workspaceName, receipt.workspaceName)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "an incomplete key cannot allocate again")
    }

    func testAllocatedKeyTombstoneLimitIsPerEndpoint() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture, saved: false)
        for index in 0 ..< 256 {
            let receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "incomplete-\(index)")
            )
            XCTAssertEqual(receipt.result, .creationIncomplete)
        }
        let full = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "incomplete-257")
        )
        XCTAssertEqual(full.reason, .ledgerFull)
        let other = await createLane(
            fixture,
            observerEndpoint: fixture.target.domainEndpoint,
            request: laneRequest(fixture, key: "other-endpoint")
        )
        XCTAssertEqual(other.result, .creationIncomplete)
        XCTAssertEqual(fixture.host.laneCreationCount, 257)
    }

    func testLaneBindingWithoutAuthoritativeFirstSaveCannotBeLinked() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        var lane = prepareCreatedLane(fixture)
        lane.restorationReadiness = .unbound
        fixture.host.laneCandidate = lane
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneReadinessRegressionAfterReservationRollsBackAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.bridge.test_afterReservationBeforeActivation = { pair in
            guard pair.targetSessionID == lane.sessionID,
                  let index = fixture.host.candidates.firstIndex(where: { $0.sessionID == lane.sessionID })
            else { return }
            var regressed = fixture.host.candidates[index]
            regressed.restorationReadiness = .pending(
                regressed.restorationReadiness.bindingToken!
            )
            fixture.host.candidates[index] = regressed
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneObserverPendingAtEntryRefusesBeforeAllocationAndCanRetryAfterRestoration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let token = try XCTUnwrap(fixture.observer.restorationReadiness.bindingToken)
        fixture.host.candidates[0].restorationReadiness = .pending(token)
        let request = laneRequest(fixture, key: "observer-hydration")

        // Existing link authority cannot substitute for the caller's missing payload proof.
        let refused = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(refused.result, .refused)
        XCTAssertEqual(refused.reason, .denied)
        XCTAssertNil(refused.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        XCTAssertFalse(fixture.host.candidates.contains { $0.sessionID == lane.sessionID })
        let beforeRestoration = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(beforeRestoration.items.isEmpty)

        fixture.host.candidates[0].restorationReadiness = .authoritative(token, .persistedPayloadApplied)
        let created = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(created.result, .created)
        XCTAssertTrue(created.linked)
        XCTAssertEqual(created.sessionID, lane.sessionID)
        XCTAssertFalse(created.duplicate, "Pre-allocation refusal must not spend the request key")
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneReadyObserverBecomingTerminalAfterReservationTombstonesAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let token = try XCTUnwrap(fixture.observer.restorationReadiness.bindingToken)
        var reservationReached = false
        fixture.bridge.test_afterReservationBeforeActivation = { pair in
            guard pair.targetSessionID == lane.sessionID else { return }
            reservationReached = true
            fixture.host.candidates[0].restorationReadiness = .terminal(token, .loadFailed)
        }
        let request = laneRequest(fixture, key: "observer-terminal")
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertTrue(reservationReached, "The observer must become unavailable after allocation and reservation")
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)

        let replay = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertEqual(replay.reason, .addFailed)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "An allocated request stays tombstoned after readiness loss")
    }

    func testPublishedHydrationFailureSpendsKeyAndReplayCannotAllocateAgain() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-published-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        let cleanup: @MainActor () async -> Void = {
            window.agentModeViewModel.test_setAfterDurableChildTabCreation(nil)
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: root)
        }
        await window.workspaceManager.awaitInitialized()
        let destination = window.workspaceManager.createWorkspace(
            name: "Lane replay destination", repoPaths: [root.path], ephemeral: true
        )
        let elsewhere = window.workspaceManager.createWorkspace(
            name: "Lane replay elsewhere", repoPaths: [root.path], ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(
            to: destination, saveState: false, reason: "laneReplayTest"
        )
        let originalTabs = Set(destination.composeTabs.map(\.id))
        var publishedTabID: UUID?
        window.agentModeViewModel.test_setAfterDurableChildTabCreation {
            publishedTabID = window.workspaceManager.activeWorkspace?.composeTabs.first(where: {
                !originalTabs.contains($0.id)
            })?.id
            await window.workspaceManager.switchWorkspace(
                to: elsewhere, saveState: false, reason: "interruptLaneHydration"
            )
        }
        fixture.host.laneCreationHandler = { windowID, workspaceID, creatorID, name, selection in
            try await WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCreateLane(
                destinationWindowID: windowID, workspaceID: workspaceID,
                creatorSessionID: creatorID, sessionName: name, selection: selection
            )
        }
        let request = laneRequest(fixture, key: "published-hydration-failure")
        let first = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .available(.init(windowID: window.windowID, workspaceID: destination.id, workspaceName: destination.name)) }
        )
        XCTAssertEqual(first.result, .creationIncomplete)
        XCTAssertNotNil(first.sessionID)
        XCTAssertEqual(first.reason, .saveFailed)
        XCTAssertNotNil(publishedTabID)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, elsewhere.id)
        let retainedDestination = window.workspaceManager.workspaces.first { $0.id == destination.id }
        XCTAssertEqual(retainedDestination?.composeTabs.count(where: {
            $0.activeAgentSessionID == first.sessionID
        }), 1)
        XCTAssertEqual(publishedTabID, retainedDestination?.composeTabs.first(where: {
            $0.activeAgentSessionID == first.sessionID
        })?.id)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        await window.workspaceManager.switchWorkspace(
            to: destination, saveState: false, reason: "restoreLaneDestination"
        )
        window.agentModeViewModel.test_setAfterDurableChildTabCreation(nil)
        let replay = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .available(.init(windowID: window.windowID, workspaceID: destination.id, workspaceName: destination.name)) }
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertEqual(replay.sessionID, first.sessionID)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        let restoredDestination = window.workspaceManager.workspaces.first { $0.id == destination.id }
        XCTAssertEqual(restoredDestination?.composeTabs.count(where: {
            $0.activeAgentSessionID == first.sessionID
        }), 1)
        await cleanup()
    }

    func testLaneSameSessionRebindAfterHostSaveCannotAdoptReplacementProof() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.host.beforeLaneCreationReturn = {
            var replacement = self.makeCandidate(
                windowID: lane.windowID, sessionID: lane.sessionID,
                workspaceID: lane.workspaceID, tabID: lane.tabID,
                persistentBindingGeneration: UUID(),
                bindingTransitionGeneration: lane.bindingTransitionGeneration + 1,
                displayName: lane.displayName ?? "New lane"
            )
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: AgentPersistentSessionBindingIdentity(
                    tabID: replacement.tabID, sessionID: replacement.sessionID,
                    generation: replacement.persistentBindingGeneration!
                ),
                bindingTransitionGeneration: replacement.bindingTransitionGeneration
            )
            replacement.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
            fixture.host.laneCandidate = replacement
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneAdmitsExactAdvertisedAntigravityModelOnlyWhenDestinationIsAvailable() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let windowID = fixture.observer.windowID
        let availability = AgentModelCatalog.AvailabilityContext.none.assumingAvailable(.antigravity)
        let catalog = AgentModelCatalogRuntime.shared
        let model = "fixture-gemini-low"
        XCTAssertTrue(catalog.record([
            AgentModelOption(rawValue: model, displayName: "Fixture Gemini", description: nil, isDefault: true)
        ], for: .antigravity, generation: catalog.productionGeneration(for: .antigravity)))
        defer { catalog.invalidate(.antigravity) }
        XCTAssertEqual(try catalog.selection("antigravity:\(model)", availability: availability).storedModelRaw, model)

        for (key, modelID, destinationAvailability) in [
            ("unadvertised", "antigravity:fixture-gemini-high", availability),
            ("unavailable", "antigravity:\(model)", .none),
            ("available", "antigravity:\(model)", availability)
        ] {
            fixture.host.modelAvailabilityByWindow[windowID] = destinationAvailability
            let receipt = await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: .init(idempotencyKey: key, role: nil, modelID: modelID, sessionName: nil, message: nil, workflowReference: nil)
            )
            if key == "available" {
                XCTAssertEqual(receipt.result, .created, "Unexpected refusal: \(receipt.reason as Any)")
                XCTAssertTrue(receipt.linked)
                XCTAssertEqual(fixture.host.laneCreationCount, 1)
                XCTAssertEqual(fixture.host.lastLaneSelection?.agentRaw, "antigravity")
                XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, model)
                XCTAssertNil(fixture.host.lastLaneSelection?.reasoningEffortRaw)
                XCTAssertTrue(fixture.host.sendRequests.isEmpty)
            } else {
                XCTAssertEqual(receipt.reason, .modelUnavailable, key)
                XCTAssertEqual(fixture.host.laneCreationCount, 0, key)
            }
        }
    }

    func testLaneModelRefusalDiagnosticEmitsOnlyFixedFields() {
        typealias Diagnostic = AgentSessionLaneModelRefusalDiagnostic
        let cases: [(Diagnostic.Stage, Diagnostic.Reason, String)] = [
            (
                .initialResolution,
                .admission(.invalidID),
                "stage=initial_resolution reason=model_id_invalid"
            ),
            (
                .initialResolution,
                .admission(.unavailable),
                "stage=initial_resolution reason=model_agent_unavailable"
            ),
            (
                .initialResolution,
                .admission(.catalogueUnavailable),
                "stage=initial_resolution reason=model_catalog_unavailable"
            ),
            (
                .preAllocationRevalidation,
                .admission(.unadvertised),
                "stage=pre_allocation_revalidation reason=model_not_advertised"
            ),
            (
                .preAllocationRevalidation,
                .selectionChanged,
                "stage=pre_allocation_revalidation reason=model_selection_changed"
            )
        ]
        for (stage, reason, expected) in cases {
            var lines: [String] = []
            Diagnostic.record(stage: stage, reason: reason) { lines.append($0) }
            XCTAssertEqual(lines, ["Lane model refused \(expected)"])
        }
    }

    func testCrossWindowAntigravityLaneRequiresCurrentAdvertisedIndex() async throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        XCTAssertNotEqual(lane.windowID, fixture.observer.windowID)

        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let listing = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        let destination = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        fixture.host.modelAvailabilityByWindow[fixture.observer.windowID] = .some(.none)
        fixture.host.modelAvailabilityByWindow[lane.windowID] = destination.agentAvailability
        let catalog = AgentModelCatalogRuntime.shared
        let registry = catalog.acpRegistry
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let raw = "gemini-3.8-flash-low"
        let id = "antigravity:\(raw)"
        let option = AgentModelOption(rawValue: raw, displayName: "Fixture Flash", description: nil, isDefault: true)
        XCTAssertTrue(registry.updateDiscoveredModels(.init(options: [option], currentModelRaw: raw), for: .antigravity))

        func listModels() {
            let entry = AgentModelCatalog.discoveryAgents(availability: listing.agentModeAvailabilityContext).first { $0.agent == .antigravity }
            XCTAssertTrue(entry?.models.contains { $0.modelID == id } == true)
        }
        func create(_ key: String) async -> AgentSessionLaneCreateReceipt {
            await fixture.bridge.createLane(observerEndpoint: fixture.observer.domainEndpoint, request: .init(
                idempotencyKey: key, role: nil, modelID: id, sessionName: nil, message: nil, workflowReference: nil
            )) {
                .available(.init(windowID: lane.windowID, workspaceID: lane.workspaceID, workspaceName: "Destination"))
            }
        }

        listModels()
        catalog.invalidate(.antigravity)
        XCTAssertThrowsError(try catalog.selection(id, availability: destination.agentAvailability)) {
            XCTAssertEqual($0 as? AgentModelCatalogRuntime.AdmissionError, .catalogueUnavailable)
        }
        let refused = await create("invalidated")
        XCTAssertEqual(refused.reason, .modelUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)

        listModels()
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = { catalog.invalidate(.antigravity) }
        let revalidationRefusal = await create("invalidated-during-admission")
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = nil
        XCTAssertEqual(revalidationRefusal.reason, .modelUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)

        listModels()
        let accepted = await create("republished")
        XCTAssertEqual(accepted.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, raw)
    }

    func testLaneCreationWritesIntentInDormantPersistenceMode() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture, mode: .dormant)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .created)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: lane.sessionID
        )))
    }

    func testLaneFirstTaskUsesOrdinaryAttributedSendAfterLiveAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "Build the API")
        )
        XCTAssertEqual(receipt.result, .created)
        XCTAssertEqual(receipt.firstTask, .delivered)
        XCTAssertTrue(receipt.linked)
        let request = try XCTUnwrap(fixture.host.sendRequests.first?.request)
        XCTAssertEqual(request.message, "Build the API")
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(fixture.host.sendRequests.first?.candidate.sessionID, lane.sessionID)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testCreatedLaneFirstTaskCanRequestAttentionFromItsCrossWindowCreator() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        // The creator starts inbound-only: creation must establish its first outbound baseline.
        let seed = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.target.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        guard case .added = seed else { return XCTFail("seed link failed") }
        XCTAssertNil(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        let lane = prepareCreatedLane(fixture)
        XCTAssertNotEqual(lane.windowID, fixture.observer.windowID)
        XCTAssertNotEqual(lane.workspaceID, fixture.observer.workspaceID)
        stageReadyTarget(fixture)
        var attentionResult: AgentSessionLinkRuntimeBridge.AttentionRequestDisposition?
        fixture.host.beforeSendCommit = {
            attentionResult = await fixture.bridge.requestAttention(
                targetEndpoint: lane.domainEndpoint,
                observerSessionID: fixture.observer.sessionID
            )
        }
        let created = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "create-and-attend", message: "Do the first task")
        ) {
            .available(AgentSessionLaneDestination(windowID: lane.windowID, workspaceID: lane.workspaceID, workspaceName: "Original destination"))
        }
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(created.firstTask, .delivered)
        XCTAssertEqual(attentionResult, .accepted(hasWaitingOn: false))
        let notices = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        XCTAssertEqual(notices.attentionRequests.map(\.targetSessionID), [lane.sessionID])
        let inverse = await fixture.authority.authorizeRequestAttention(
            requesterEndpoint: lane.domainEndpoint,
            liveEndpoints: Set(fixture.host.candidates.map(\.domainEndpoint))
        )
        XCTAssertEqual(notices.attentionRequests.first?.reference, try inverse.get().reference)
        let outbound = await fixture.authority.hasActiveOutboundLink(observerEndpoint: lane.domainEndpoint)
        XCTAssertFalse(outbound, "attention does not create a reverse grant")
    }

    func testCreatedLaneCanRetireAfterFirstTaskTurn() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let created = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "create-then-retire", message: "Run the first turn")
        )
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(created.firstTask, .delivered)
        XCTAssertEqual(fixture.host.sendRequests.first?.candidate.sessionID, lane.sessionID)
        let retired = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: lane.sessionID
        )
        XCTAssertEqual(retired, .retired(sessionID: lane.sessionID))
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
        XCTAssertFalse(fixture.host.candidates.contains(where: { $0.sessionID == lane.sessionID }))
    }

    func testLaneFreezeDuringDurableCreationKeepsSessionButNeverAdds() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "lane save is suspended")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "frozen creation settles")
        var outcome: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            outcome = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        fixture.bridge.freezeForTermination()
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome?.result, .creationIncomplete)
        XCTAssertEqual(outcome?.reason, .shuttingDown)
        XCTAssertEqual(outcome?.sessionID, lane.sessionID)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneCreationCannotLinkAfterSoleDirectGrantStopsDuringHostSave() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.host.beforeLaneCreationReturn = {
            let stop = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: reference
            )
            XCTAssertEqual(stop, .stopped)
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "revoked-before-add", message: "Do work")
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertFalse(receipt.linked)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneDeletionDuringCreationKeepsSavedSessionUnlinkedAndStartsNoTask() async throws {
        AgentSessionDeletionRegistry.shared.test_reset()
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        var deletion: AgentSessionDeletionRegistry.AttemptToken?
        fixture.host.beforeLaneCreationReturn = {
            do {
                deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: lane.sessionID)
            } catch {
                XCTFail("Deletion admission failed: \(error)")
                return
            }
        }
        let completed = expectation(description: "creation settles after deletion begins")
        var receipt: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, message: "Must not dispatch")
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        if let deletion {
            AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion)
        }
        AgentSessionDeletionRegistry.shared.test_reset()
        XCTAssertEqual(receipt?.result, .creationIncomplete)
        XCTAssertEqual(receipt?.sessionID, lane.sessionID)
        XCTAssertFalse(receipt?.linked ?? true)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testConcurrentLaneCapAdmissionCountsInFlightCreations() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let admitted = expectation(description: "eight creations entered the host")
        admitted.expectedFulfillmentCount = 8
        var releases: [CheckedContinuation<Void, Never>] = []
        fixture.host.beforeLaneCreationReturn = {
            admitted.fulfill()
            await withCheckedContinuation { releases.append($0) }
        }
        let completed = expectation(description: "frozen admitted creations settled")
        completed.expectedFulfillmentCount = 8
        for index in 0 ..< 8 {
            Task { @MainActor in
                _ = await createLane(
                    fixture,
                    observerEndpoint: fixture.observer.domainEndpoint,
                    request: laneRequest(fixture, key: "cap-\(index)")
                )
                completed.fulfill()
            }
        }
        await fulfillment(of: [admitted], timeout: 4)
        let refused = expectation(description: "over-cap attempt refuses without waiting for a host save")
        var ninth: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            ninth = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "cap-9")
            )
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 3)
        XCTAssertEqual(ninth?.reason, .ledgerFull)
        XCTAssertEqual(fixture.host.laneCreationCount, 8)
        fixture.bridge.freezeForTermination()
        for release in releases {
            release.resume()
        }
        await fulfillment(of: [completed], timeout: 4)
    }

    func testOneRemainingLaneSlotAdmitsOnlyOneOfTwoOverlappingCreators() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let existing = makeCandidate(windowID: 20 + index)
            fixture.host.candidates.append(existing)
            fixture.host.laneProvenance[existing.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: existing.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let entered = expectation(description: "one allocation entered")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "admitted creation settled")
        var first: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "one-slot-first")
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        let second = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "one-slot-second")
        )
        XCTAssertEqual(second.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
    }

    func testFinalLaneAuthorizationRecountsSettledCompetingReservation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let lane = makeCandidate(windowID: 220 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let allocating = expectation(description: "competitor owns the final slot")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            fixture.host.beforeLaneCreationReturn = nil
            allocating.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let competitor = Task { @MainActor in
            await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "final-slot-competitor")
            )
        }
        await fulfillment(of: [allocating], timeout: 3)
        var authorizationInterleaved = false
        fixture.bridge.test_beforeLaneCapCallerValidation = {
            fixture.bridge.test_beforeLaneCapCallerValidation = nil
            authorizationInterleaved = true
            release?.resume()
            release = nil
            _ = await competitor.value
            // Completion publishes lane 12 and releases its reservation while the other
            // request still holds an inventory of 11. Its last authorization may suspend.
            _ = self.prepareCreatedLane(fixture)
        }
        let refused = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "final-slot-stale-inventory")
        )
        XCTAssertTrue(authorizationInterleaved, "must finish the competitor during final authorization")
        // Settle even if admission skips the seam, so a failed witness cannot leak a parked task.
        release?.resume()
        release = nil
        let created = await competitor.value
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(refused.laneCount, AgentSessionLanePolicy.agentSessionLaneMaximumCount)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testDuplicateLaneIncarnationDoesNotFreeACreatorSlot() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        var firstLane: AgentSessionLinkEndpointCandidate?
        for index in 0 ..< AgentSessionLanePolicy.agentSessionLaneMaximumCount {
            let lane = makeCandidate(windowID: 70 + index)
            if firstLane == nil {
                firstLane = lane
            }
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        let original = try XCTUnwrap(firstLane)
        fixture.host.candidates.append(makeCandidate(windowID: 90, sessionID: original.sessionID))
        _ = prepareCreatedLane(fixture)
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "duplicate-target")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        fixture.host.candidates.removeAll { $0.domainEndpoint == original.domainEndpoint }
        let staleGrant = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "stale-target-binding")
        )
        XCTAssertEqual(staleGrant.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        guard let reference = await linkReference(fixture, target: original.sessionID) else {
            return XCTFail("linked lane reference missing")
        }
        let stopped = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: original.domainEndpoint,
            expectedReference: reference
        )
        XCTAssertEqual(stopped, .stopped)
        let retried = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "stale-target-binding")
        )
        XCTAssertEqual(retried.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testCreatorIncarnationsShareSettledLaneCap() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let sibling = makeCandidate(windowID: 91, sessionID: fixture.observer.sessionID)
        fixture.host.candidates.append(sibling)
        for index in 0 ..< AgentSessionLanePolicy.agentSessionLaneMaximumCount {
            let lane = makeCandidate(windowID: 100 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            let creator = index.isMultiple(of: 2) ? fixture.observer : sibling
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: creator.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "duplicate-creator")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testExternalActivationDuringCapInventoryForcesRecount() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let lane = makeCandidate(windowID: 120 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        let external = makeCandidate(windowID: 129)
        fixture.host.candidates.append(external)
        fixture.host.laneProvenance[external.domainEndpoint] = fixture.observer.sessionID
        _ = prepareCreatedLane(fixture)
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = {
            fixture.bridge.test_afterLaneCapInventoryBeforeRevision = nil
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: external.domainEndpoint
            ) else { XCTFail("external Add failed")
                return
            }
        }
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "external-add")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLaneCapChurnCancellationSettlesWithinTimeBudget() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let churnTargets = (0 ..< 4).map { makeCandidate(windowID: 180 + $0) }
        fixture.host.candidates.append(contentsOf: churnTargets)
        var churnCount = 0
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = {
            guard churnCount < churnTargets.count else { return }
            let target = churnTargets[churnCount]
            churnCount += 1
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: target.domainEndpoint
            ) else { XCTFail("authority churn Add failed")
                return
            }
            if churnCount == 3 {
                fixture.bridge.freezeForTermination()
            }
        }
        let done = expectation(description: "cancelled cap inventory settled")
        var outcome: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            let receipt = await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "churn-cancel")
            )
            outcome = receipt
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(outcome?.reason, .shuttingDown)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLinkedLaneInFirstSendIsNotCountedAgainAsReservation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 2) {
            let lane = makeCandidate(windowID: 140 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let sending = expectation(description: "first lane linked and entered attributed send")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeSendCommit = {
            fixture.host.beforeSendCommit = nil
            sending.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "first creation settled")
        var first: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "first-send", message: "First task")
            )
            completed.fulfill()
        }
        await fulfillment(of: [sending], timeout: 3)
        _ = prepareCreatedLane(fixture)
        let second = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "last-slot")
        )
        XCTAssertEqual(second.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 2)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
    }

    func testLaneRetirementStopsBareAndStashesWithinTimeBudget() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let completed = expectation(description: "retirement settles without pair-lane self-deadlock")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 0)
        XCTAssertFalse(fixture.host.candidates.contains(fixture.target))
    }

    func testLaneRetirementRefusesLaneWithRunningChildSession() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.activeChildSessionIDsByParent[fixture.target.sessionID] = [UUID()]
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseChildren))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testLaneRetirementRefusesUnindexedPersistedActiveChild() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.persistedActiveChildSessionIDsByParent[fixture.target.sessionID] = [UUID()]
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseDiskChild))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetireRemovesDurableRowAfterFencedUnchangedAddBumpedAssertion() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let inserted = expectation(description: "unchanged assertion committed")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterAddInsertionBeforeEstablishment = { pair in
            guard pair.targetSessionID == fixture.target.sessionID else { return }
            inserted.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let addCompleted = expectation(description: "racing Add settled")
        Task { @MainActor in
            _ = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint
            )
            addCompleted.fulfill()
        }
        await fulfillment(of: [inserted], timeout: 3)
        let retirementDone = expectation(description: "retirement settles despite the paused Add")
        var retired: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            retired = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            retirementDone.fulfill()
        }
        await fulfillment(of: [retirementDone], timeout: 3)
        XCTAssertEqual(retired, .retired(sessionID: fixture.target.sessionID))
        release?.resume()
        await fulfillment(of: [addCompleted], timeout: 3)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertFalse(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: fixture.target.sessionID
        )))
    }

    func testLaneRetirementRefusesBusyAndOtherRelationshipsWithoutStopping() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.host.retirePreflightAllowed = false
        let busy = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(busy, .notRetired(sessionID: fixture.target.sessionID, reason: .laneBusy))
        fixture.host.retirePreflightAllowed = true
        let other = makeCandidate(windowID: 4)
        fixture.host.candidates.append(other)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: other.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else { return XCTFail("second link failed") }
        let inUse = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(inUse, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 2)
    }

    func testLaneRetirementRequiresCreatorProvenanceAndUniqueLiveIncarnation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let ordinary = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(ordinary, .notRetired(sessionID: fixture.target.sessionID, reason: .notRetirable))
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        let duplicate = makeCandidate(
            windowID: 5,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID()
        )
        fixture.host.candidates.append(duplicate)
        let ambiguous = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(ambiguous, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseBindings))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetirementRejectsDuplicateBindingInInactiveWorkspace() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.host.hiddenBindingsBySessionID[fixture.target.sessionID] = 1
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseBindings))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetiringFenceRejectsLaneAsObserverAtFinalCutoff() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let other = makeCandidate(windowID: 44)
        fixture.host.candidates.append(other)
        var racedAdd: AgentMonitorAddOutcome?
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            racedAdd = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.target.domainEndpoint,
                targetEndpoint: other.domainEndpoint
            )
        }
        let completed = expectation(description: "retirement settles after observer-side race")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        if case .failed(.closing) = racedAdd {} else {
            XCTFail("retiring observer Add was not fenced")
        }
        XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
        XCTAssertTrue(outbound.items.isEmpty)
    }

    func testRetiringFenceRejectsSecondIncarnationOfLaneAsObserver() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let other = makeCandidate(windowID: 44)
        fixture.host.candidates.append(other)
        var racedAdd: AgentMonitorAddOutcome?
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            let duplicate = self.makeCandidate(
                windowID: 45, sessionID: fixture.target.sessionID,
                displayName: "Second incarnation"
            )
            fixture.host.candidates.append(duplicate)
            racedAdd = await fixture.bridge.addMonitorLink(
                observerEndpoint: duplicate.domainEndpoint,
                targetEndpoint: other.domainEndpoint
            )
            fixture.host.candidates.removeAll { $0.domainEndpoint == duplicate.domainEndpoint }
        }
        _ = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        if case .failed(.closing) = racedAdd {} else {
            XCTFail("second incarnation escaped the retirement fence: \(String(describing: racedAdd))")
        }
        let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
        XCTAssertTrue(outbound.items.isEmpty)
    }

    func testLaneStashRefusalAfterStopReportsUnlinkedNotStashed() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let transcript = AgentSessionLinkTranscriptPage(
            items: [AgentSessionLinkTranscriptItem(
                itemID: UUID().uuidString, sequenceIndex: 0, role: .assistant,
                text: "Retained transcript", toolName: nil, toolStatus: nil,
                attachmentNote: nil, timestamp: Date(timeIntervalSince1970: 100)
            )],
            nextAnchor: nil, hasMore: false, cursorReset: false, cursorResetReason: nil,
            omittedThinkingCount: 0, truncated: false, outputUTF8Bytes: 19
        )
        fixture.host.transcriptPages[fixture.target.sessionID] = transcript
        fixture.host.beforeRetireCommit = { fixture.host.retireCommitAllowed = false }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .unlinkedNotStashed(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        XCTAssertEqual(fixture.host.transcriptPages[fixture.target.sessionID]?.items.first?.text, "Retained transcript")
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testUserStopAndReAddAfterRetireAuthorizationNeverStashesReplacementGeneration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let originalReference = await linkReference(fixture)
        let original = try XCTUnwrap(originalReference)
        fixture.bridge.test_afterRetireAuthorizationBeforeFence = {
            let stopped = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: original
            )
            guard case .stopped = stopped else { return XCTFail("user Stop failed: \(stopped)") }
            guard case .added = await self.addLink(fixture) else { return XCTFail("user re-Add failed") }
        }
        let completed = expectation(description: "retirement rejects stale generation")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundLink))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        let replacementReference = await linkReference(fixture)
        let replacement = try XCTUnwrap(replacementReference)
        XCTAssertNotEqual(replacement, original)
    }

    func testCommittedDeletionAfterRetireAuthorizationNeverStashes() async throws {
        AgentSessionDeletionRegistry.shared.test_reset()
        defer { AgentSessionDeletionRegistry.shared.test_reset() }
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            do {
                let deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(
                    sessionID: fixture.target.sessionID
                )
                await AgentSessionDeletionRegistry.shared.didCommitDurableDeletion(deletion)
            } catch {
                XCTFail("Deletion admission failed: \(error)")
                return
            }
        }
        let completed = expectation(description: "retirement settles after committed deletion")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertNotEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
    }

    func testRetiringFenceRejectsRacingAddPastPreflightAndReservationForBothDirections() async throws {
        let cases: [(label: String, windowID: Int, laneIsObserver: Bool)] = [
            ("inbound Add targeting retiring lane", 4, false),
            ("outbound Add observed by retiring lane", 45, true)
        ]

        for scenario in cases {
            let fixture = makeFixture()
            try installLaneIntentStore(fixture)
            fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await addLink(fixture) else {
                XCTFail("seed link failed (\(scenario.label))")
                continue
            }
            let other = makeCandidate(windowID: scenario.windowID)
            fixture.host.candidates.append(other)
            let observer = scenario.laneIsObserver ? fixture.target : other
            let target = scenario.laneIsObserver ? other : fixture.target
            let reserved = expectation(description: "racing Add owns a reservation (\(scenario.label))")
            var releaseAdd: CheckedContinuation<Void, Never>?
            fixture.bridge.test_afterReservationBeforeActivation = { pair in
                guard pair.observerSessionID == observer.sessionID else { return }
                reserved.fulfill()
                await withCheckedContinuation { releaseAdd = $0 }
            }
            let addCompleted = expectation(description: "racing Add settled (\(scenario.label))")
            var addOutcome: AgentMonitorAddOutcome?
            Task { @MainActor in
                addOutcome = await fixture.bridge.addMonitorLink(
                    observerEndpoint: observer.domainEndpoint,
                    targetEndpoint: target.domainEndpoint
                )
                addCompleted.fulfill()
            }
            await fulfillment(of: [reserved], timeout: 3)
            fixture.host.beforeRetireCommit = {
                releaseAdd?.resume()
                await self.fulfillment(of: [addCompleted], timeout: 3)
            }
            let retired = expectation(description: "retire settled with racing Add fenced (\(scenario.label))")
            var retireOutcome: AgentSessionLaneRetireOutcome?
            Task { @MainActor in
                retireOutcome = await fixture.bridge.retireLane(
                    observerEndpoint: fixture.observer.domainEndpoint,
                    targetSessionID: fixture.target.sessionID
                )
                retired.fulfill()
            }
            await fulfillment(of: [retired], timeout: 3)
            XCTAssertEqual(retireOutcome, .retired(sessionID: fixture.target.sessionID), scenario.label)
            XCTAssertEqual(addOutcome, .failed(.closing), scenario.label)
            if scenario.laneIsObserver {
                let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
                XCTAssertTrue(outbound.items.isEmpty, scenario.label)
            } else {
                let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
                XCTAssertTrue(inbound.items.isEmpty, scenario.label)
            }
        }
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    func testWatchOnlyPassiveSampleOmitsManagedMetadataFromAcceptedObservation() async throws {
        let fixture = makeFixture()
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .awaitingUser, board: .empty, idleForSend: false,
                pendingInteractionKind: .approval, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("watch-only activation failed") }
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        fixture.bridge.test_onPassiveSample = nil
        let sample = try XCTUnwrap(samples.last)
        XCTAssertNil(sample.managedMetadata)
        XCTAssertTrue(sample.hasPendingInteraction)
        XCTAssertNil(sample.supplementalNeedsUser)
    }

    func testSupplementalWaitSeedPublishesInitialProofLossWithoutPublicChange() async throws {
        for pending in [false, true] {
            for lossIsFirstReplay in [false, true] {
                let fixture = makeFixture()
                fixture.host.supplementalNeedsUser[fixture.target.sessionID] = pending
                guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
                await fixture.bridge.test_settleProjections()
                let initial = await pollState(fixture)
                let sequence = try XCTUnwrap(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID))
                if !lossIsFirstReplay {
                    fixture.host.fireObservation(for: fixture.target.sessionID)
                    await fixture.bridge.test_settleTargetPublications()
                    XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
                }
                fixture.host.supplementalNeedsUser.removeValue(forKey: fixture.target.sessionID)
                fixture.host.fireObservation(for: fixture.target.sessionID)
                await fixture.bridge.test_settleTargetPublications()
                let envelope = await fixture.authority.observationSnapshot(forTargetEndpoint: fixture.target.domainEndpoint)
                XCTAssertNil(try XCTUnwrap(envelope).supplementalNeedsUser)
                XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence + 1)
                let final = await pollState(fixture)
                XCTAssertEqual(final?.changeSequence, initial?.changeSequence)
            }
        }
    }

    func testNeedsUserPublicationReachesManagedAndWatchObserversWithIndependentReceipts() async throws {
        for supplementary in [false, true] {
            let fixture = makeFixture()
            let other = makeCandidate(windowID: 3, displayName: "Watch observer")
            fixture.host.candidates.append(other)
            func observation(_ pending: Bool) -> DomainAgentSessionObservationSnapshot {
                .init(
                    sessionID: fixture.target.sessionID,
                    displayName: "Worker",
                    providerDisplayName: nil,
                    status: .awaitingUser,
                    board: .empty,
                    idleForSend: false,
                    pendingInteractionKind: pending ? .approval : nil,
                    latestVisibleAssistantPreview: nil,
                    visibleRowCount: 0,
                    lastActivityAt: .distantPast
                )
            }
            fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(false)
            if supplementary {
                fixture.host.supplementalNeedsUser[fixture.target.sessionID] = false
            }
            guard case .added = await addLink(fixture),
                  case let .reserved(reservation, _) = await fixture.authority.reserveLink(observer: other.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]),
                  case .activated = await fixture.authority.activateLink(reservation: reservation, initialSnapshot: observation(false), sourcePublicationSequence: 1)
            else { return XCTFail("observer setup failed") }
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, other.sessionID])
            let initial = await pollState(fixture)
            if supplementary {
                fixture.host.supplementalNeedsUser[fixture.target.sessionID] = true
            } else {
                fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(true)
            }
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            if !supplementary {
                // No change feed runs in this fixture; public changes need its scoped refresh.
                // Supplemental-only publications must refresh both observers automatically.
                await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, other.sessionID])
            }
            let managed = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
            let watch = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[other.domainEndpoint])
            XCTAssertEqual(managed.attentionRequests.map(\.reason), [.needsUser])
            XCTAssertEqual(watch.attentionRequests.map(\.reason), [.needsUser])
            XCTAssertNil(watch.attentionRequests.first?.managedMetadata)
            XCTAssertTrue(managed.entries.isEmpty)
            XCTAssertTrue(watch.entries.isEmpty)
            if supplementary {
                let final = await pollState(fixture)
                XCTAssertEqual(final?.changeSequence, initial?.changeSequence)
            }
            fixture.bridge.applyPassiveMonitorNoticeReceipt(.init(snapshot: managed), observerEndpoint: fixture.observer.domainEndpoint)
            XCTAssertTrue(try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint]).attentionRequests.isEmpty)
            XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint[other.domainEndpoint]?.attentionRequests, watch.attentionRequests)
        }
    }

    func testManagedPassiveSampleUsesAcceptedCachedObservationWithoutExtraTargetReads() async throws {
        let fixture = makeFixture()
        let observation = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil, status: .idle,
            board: .init(runOutcome: .cancelled, failureReason: .cancelled, sendBlockers: [], subagentRunning: 0, subagentFinished: 1, subagentCountsKnown: true),
            idleForSend: false, pendingInteractionKind: .approval, latestVisibleAssistantPreview: nil,
            visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 1000),
            context: .init(usedTokens: 75, windowTokens: 100, confidence: .bestEffort)
        )
        fixture.host.snapshotOverrides[fixture.target.sessionID] = observation
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let reads = fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0]
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        fixture.bridge.test_onPassiveSample = nil
        let metadata = try XCTUnwrap(samples.last?.managedMetadata)
        XCTAssertEqual(metadata.contextUsedPercent, 75)
        XCTAssertEqual(metadata.contextCountConfidence, .bestEffort)
        XCTAssertEqual(metadata.runOutcome, .cancelled)
        XCTAssertTrue(metadata.hasPendingInteraction)
        XCTAssertEqual(metadata.directRunningHelperCount, 0)
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], reads)
    }

    func testPrivateCensusAvailabilityRefreshesObserverMetadataWithoutPublicChange() async throws {
        let fixture = makeFixture()
        func observation(known: Bool) -> DomainAgentSessionObservationSnapshot {
            .init(
                sessionID: fixture.target.sessionID,
                displayName: "Worker",
                providerDisplayName: nil,
                status: .idle,
                board: .init(runOutcome: .completed, failureReason: nil, sendBlockers: [], subagentRunning: 0, subagentFinished: 0, subagentCountsKnown: known),
                idleForSend: true,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil,
                visibleRowCount: 0,
                lastActivityAt: .distantPast
            )
        }
        fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(known: false)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let initial = await pollState(fixture)
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        defer { fixture.bridge.test_onPassiveSample = nil }
        for known in [true, false] {
            samples.removeAll()
            fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(known: known)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            let metadata = try XCTUnwrap(samples.last?.managedMetadata, "unchanged-publication fanout must refresh private metadata")
            XCTAssertEqual(metadata.directRunningHelperCount, known ? 0 : nil)
            let refreshed = await pollState(fixture)
            XCTAssertEqual(refreshed?.changeSequence, initial?.changeSequence)
            let passive = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
            XCTAssertTrue(passive.entries.isEmpty, "private availability is not new passive status debt")
        }
    }

    func testChildActivityRefreshesPollWithoutPublicChangeOrPassiveDebt() async throws {
        let fixture = makeFixture()
        let child = UUID()
        func publish(activity: Date) {
            fixture.host.snapshotOverrides[fixture.target.sessionID] = .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil, status: .idle,
                board: .init(
                    runOutcome: .completed, failureReason: nil, sendBlockers: [],
                    subagentRunning: 0, subagentFinished: 1, subagentCountsKnown: true,
                    children: [.init(sessionID: child, name: "Child", running: false, lastActivityAt: activity)]
                ),
                idleForSend: true, pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            )
        }
        publish(activity: .distantPast)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let initial = await pollState(fixture)
        let activity = Date(timeIntervalSince1970: 500)
        publish(activity: activity)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let refreshed = await pollState(fixture)
        XCTAssertEqual(refreshed?.snapshot.board.children.first?.lastActivityAt, activity)
        XCTAssertEqual(refreshed?.changeSequence, initial?.changeSequence)
        let passive = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        XCTAssertTrue(passive.entries.isEmpty)
    }

    func testInitialBaselineRejectsAnAbsentObservationOwnerReplacedBeforePublication() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let restoredBridge = AgentSessionLinkRuntimeBridge(authority: fixture.authority, host: fixture.host, toolAdvertisementInvalidator: { _ in })
        defer { restoredBridge.freezeForTermination() }
        var installed = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        restoredBridge.test_onPassiveSample = { applied.append($0) }
        restoredBridge.test_afterMonitorProjection = {
            guard !installed else { return }
            installed = true
            restoredBridge.test_reinstallObservation(for: fixture.target)
        }
        let publications = fixture.host.passiveNoticePublicationCount
        await restoredBridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertTrue(installed, "The initial atomic pair must be collected before installing its local chain")
        XCTAssertTrue(applied.isEmpty, "An absent owner is a witness, not permission to ignore a later installation")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        restoredBridge.test_afterMonitorProjection = nil
        await restoredBridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertEqual(applied.count, 1, "A fresh pass may baseline under the now-current exact owner")
    }

    func testW0dRejectedObserverDoesNotAbortAnotherObserverInTheSamePass() async {
        let fixture = makeFixture()
        let second = makeCandidate(windowID: 3, displayName: "Second observer")
        fixture.host.candidates.append(second)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(observerEndpoint: second.domainEndpoint, targetEndpoint: fixture.target.domainEndpoint)
        else { return XCTFail("add failed") }
        await fixture.bridge.test_settleTargetPublications()
        var replaced = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { applied.append($0) }
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !replaced else { return }
            replaced = true
            fixture.bridge.test_reinstallObservation(for: fixture.target)
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, second.sessionID])
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_onPassiveSample = nil
        XCTAssertTrue(replaced)
        XCTAssertEqual(applied.count, 1, "Reject only the first observer's obsolete pair; the other observer must still receive this same refresh pass")
    }
}
