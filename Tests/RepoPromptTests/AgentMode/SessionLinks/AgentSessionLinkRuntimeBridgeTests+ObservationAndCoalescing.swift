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
    // MARK: - Candidate presentation coalescing

    /// A readiness burst must collapse into one queued settle: restore-time binding signals used
    /// to each run a full synchronous candidate scan + name publication on the caller's stack.
    func testCandidateReadinessBurstSettlesOnceAndPublishesLatestNames() async throws {
        let fixture = makeFixture()
        for _ in 0 ..< 64 {
            fixture.bridge.noteCandidateReadinessChanged()
        }
        let late = makeCandidate(windowID: 3, displayName: "Late arrival")
        fixture.host.candidates = [fixture.observer, fixture.target, late]
        fixture.bridge.noteCandidateReadinessChanged()
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(
            fixture.host.candidateReadCount, 1,
            "65 signals in one turn must cost one candidate settle, not 65"
        )
        XCTAssertEqual(
            fixture.host.creatorNameSnapshot[late.sessionID], "Late arrival",
            "The coalesced settle rereads live candidates, so the latest names are published"
        )
    }

    /// A signal landing while a publication is still on the stack must re-arm exactly one more
    /// settle — and that settle must never run nested inside the publication.
    func testCandidateReadinessSignalDuringPublicationReArmsOnce() async throws {
        let fixture = makeFixture()
        var fired = false
        var nestedReads = 0
        var insidePublish = false
        fixture.host.onCandidatesRead = { _ in
            if insidePublish { nestedReads += 1 }
        }
        fixture.host.onPublishCreatorNames = {
            // The live edge: a publish reaches pills/session materialization, which signals
            // readiness again. One extra settle must be scheduled for a later turn, not nested.
            guard !fired else { return }
            fired = true
            insidePublish = true
            fixture.bridge.noteCandidateReadinessChanged()
            insidePublish = false
        }
        fixture.bridge.noteCandidateReadinessChanged()
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(
            fixture.host.candidateReadCount, 2,
            "A mid-settle signal must re-arm exactly one more settle"
        )
        XCTAssertEqual(nestedReads, 0, "No settle may run inside another settle's publication")
    }

    /// Restore-scale regression: ~300 sessions over 32 windows, where each publication
    /// materializes a few bound sessions that signal readiness again. Pre-coalesce, every signal
    /// nested a full settle on the main thread; now each publication burst re-arms one settle.
    func testCandidateReadinessStormAtRestoreScaleSettlesOncePerBurstWithoutNesting() async throws {
        let fixture = makeFixture()
        var candidates = [fixture.observer, fixture.target]
        for index in 0 ..< 300 {
            candidates.append(makeCandidate(
                windowID: 3 + index % 32,
                displayName: "Chat \(index)"
            ))
        }
        fixture.host.candidates = candidates

        let materializations = 64
        let perPublish = 4
        var materializationsRemaining = materializations
        var nestedReads = 0
        var insidePublish = false
        fixture.host.onCandidatesRead = { _ in
            if insidePublish { nestedReads += 1 }
        }
        fixture.host.onPublishCreatorNames = {
            // Each live publication can materialize a few bound sessions (status-pill reads
            // reaching session materialization); each one signals readiness again.
            let fired = min(perPublish, materializationsRemaining)
            materializationsRemaining -= fired
            for _ in 0 ..< fired {
                insidePublish = true
                fixture.bridge.noteCandidateReadinessChanged()
                insidePublish = false
            }
        }

        for _ in 0 ..< 96 {
            fixture.bridge.noteCandidateReadinessChanged()
        }
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(nestedReads, 0, "Settles must not nest inside publications")
        XCTAssertEqual(
            materializationsRemaining, 0,
            "The storm must exercise all publication-triggered signals"
        )
        // One settle absorbs the initial burst; each publication-triggered burst re-arms exactly
        // one more, so the count is pinned to the fixture's own constants.
        let bursts = (materializations + perPublish - 1) / perPublish
        XCTAssertEqual(
            fixture.host.candidateReadCount, 1 + bursts,
            "Coalescing must collapse each burst into exactly one settle"
        )
    }

    /// Link operations must not depend on the queued presentation pass: a signal followed by an
    /// add without a drain establishes the same link as before coalescing — including when the
    /// deferred publication itself mutates candidates and signals again.
    func testLinkOperationImmediatelyAfterReadinessSignalIsUnaffectedByQueuedSettle() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        let midFlight = makeCandidate(windowID: 4, displayName: "Published mid-flight")
        var publicationMutated = false
        fixture.host.onPublishCreatorNames = {
            // The live edge: a publish can materialize sessions and signal again while a link
            // operation is concurrently in flight against the authority.
            guard !publicationMutated else { return }
            publicationMutated = true
            fixture.host.candidates.append(midFlight)
            fixture.bridge.noteCandidateReadinessChanged()
        }
        fixture.bridge.noteCandidateReadinessChanged()
        // No drain: the operation must not wait for the queued settle to run first.
        guard case .added = await addLink(fixture) else {
            return XCTFail("addMonitorLink behind a queued settle must still succeed")
        }
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Planning")
        XCTAssertEqual(
            fixture.host.creatorNameSnapshot[midFlight.sessionID], "Published mid-flight",
            "The deferred publication's own signal must still land exactly once"
        )
        XCTAssertNotNil(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
    }

    /// A producer that re-arms readiness on every publication keeps `pending` true at every poll —
    /// the drain must report `false` after its budget instead of waiting indefinitely — then
    /// converge once the producer is removed.
    func testBoundedDrainReportsNonConvergenceAndRecoversAfterProducerStops() async throws {
        let fixture = makeFixture()
        fixture.host.onPublishCreatorNames = { fixture.bridge.noteCandidateReadinessChanged() }
        fixture.bridge.noteCandidateReadinessChanged()
        let settled = await fixture.bridge.test_settleMonitorProjectionRefresh(maxYields: 64)
        XCTAssertFalse(
            settled,
            "A producer that re-signals on every publish must exhaust the drain budget"
        )
        fixture.host.onPublishCreatorNames = nil
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Planning")
    }

    func testCreatorSoleLinkedObserverNameDeltaRepaintsMenuWithoutAuthorityOrPassiveChanges() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        guard case .added = await addLink(fixture) else { return XCTFail("setup link failed") }
        await fixture.bridge.test_settleProjections()
        let before = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertTrue(before.creatorIsOverseer)
        XCTAssertEqual(before.linkedObservers.map(\.displayName), ["Planning"])
        let authorityBefore = await fixture.authority.snapshot()
        let inventoriesBefore = fixture.host.publishedInventoriesByEndpoint
        let passiveBefore = fixture.host.passiveNoticePublicationCount
        let renamed = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            displayName: "Renamed sole overseer"
        )
        fixture.host.candidates = [renamed, fixture.target]
        let readsBefore = fixture.host.candidateReadCount
        fixture.bridge.noteCreatorNameSourceChanged(windowID: renamed.windowID, sources: [
            renamed.tabID: .init(workspaceID: renamed.workspaceID, sessionID: renamed.sessionID, name: "Renamed sole overseer")
        ])
        XCTAssertEqual(fixture.host.candidateReadCount, readsBefore, "The source delta must not discover candidates inline")
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let after = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint])
        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertTrue(menu.creatorIsOverseer)
        XCTAssertEqual(menu.linkedObservers.map(\.displayName), ["Renamed sole overseer"])
        XCTAssertEqual(menu.inboundObserverNames, ["Renamed sole overseer"])
        XCTAssertEqual(after.inbound.map(\.displayName), ["Renamed sole overseer"])
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoriesBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passiveBefore)
        let authorityAfter = await fixture.authority.snapshot()
        XCTAssertEqual(authorityAfter, authorityBefore)
    }

    func testCreatorFiftyRowsAcrossThreeWindowConsumersHaveBoundedSettledReads() async throws {
        let consumers = (1 ... 3).map { id in
            AgentModeViewModel(
                testWindowID: 90 + id,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
        }
        let host = FakeEndpointHost()
        let creators = (0 ..< 3).map { makeCandidate(windowID: 91 + $0, displayName: "Creator \($0)") }
        host.candidates = creators
        host.creatorNameConsumers = consumers
        var rows: [(AgentModeViewModel, UUID, UUID, String)] = []
        for index in 0 ..< 50 {
            let consumer = consumers[index % 3]
            let tabID = UUID()
            let sessionID = UUID()
            let session = consumer.session(for: tabID)
            _ = consumer.test_installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                updateWorkspaceMetadata: false
            )
            session.createdByOverseerSessionID = creators[index % 3].sessionID
            rows.append((consumer, tabID, sessionID, "Creator \(index % 3)"))
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        bridge.noteCandidateReadinessChanged()
        await bridge.test_settleMonitorProjectionRefresh()
        let readsBefore = host.candidateReadCount
        // Predeclared generous Debug budget: 30 trials of 50 active + 50 archive memory reads,
        // each trial under one second. These are in-process consumers without workspace managers
        // or registered windows: this measures the bounded label getter, not owner updates or UI.
        // Both active/archive getters now avoid the lifecycle/menu workspace walk entirely.
        var durations: [Double] = []
        for _ in 0 ..< 30 {
            let start = Date.timeIntervalSinceReferenceDate
            for (consumer, tabID, sessionID, name) in rows {
                XCTAssertEqual(consumer.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label, name)
                XCTAssertEqual(consumer.agentSidebarLaneCreator(
                    tabID: tabID,
                    expectedSessionID: sessionID,
                    names: consumer.sidebarCreatorDisplayNames,
                    archived: true
                )?.label, name)
            }
            durations.append(Date.timeIntervalSinceReferenceDate - start)
        }
        XCTAssertEqual(host.candidateReadCount, readsBefore)
        XCTAssertLessThan(try XCTUnwrap(durations.max()), 1.0)
        let sorted = durations.sorted()
        print("CREATOR_ROW_MEMORY_STRESS trials=30 rows=50 consumers=3 median_ms=\(sorted[15] * 1000) p95_ms=\(sorted[28] * 1000) additional_candidate_reads=\(host.candidateReadCount - readsBefore)")
    }

    func testCreatorKnownTabProvenancePreservesFreshAndHydratedNilAndIndexOwnership() throws {
        let viewModel = AgentModeViewModel(
            testWindowID: 92, testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in }, mcpServerEnabler: { true }
        )
        let tabID = UUID()
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Provenance")
        defer { withExtendedLifetime(manager) {} }
        let workspace = try XCTUnwrap(manager.activeWorkspace)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        let sessionID = UUID()
        let indexedCreator = UUID()
        let freshCreator = UUID()
        let entry = AgentSessionIndexEntry(
            id: sessionID, tabID: tabID, name: "Archived lane", savedAt: Date(timeIntervalSince1970: 0),
            itemCount: 0, autoEditEnabled: false, createdByOverseerSessionID: indexedCreator,
            hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        viewModel.test_installSessionIndexSnapshot([sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let first = viewModel.session(for: tabID)
        _ = viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: first, updateWorkspaceMetadata: false)
        first.createdByOverseerSessionID = freshCreator
        first.hasLoadedPersistedState = false
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.sessionID, freshCreator)
        let secondTabID = UUID()
        let second = viewModel.session(for: secondTabID)
        XCTAssertEqual(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: second), .conflictingWriter)
        XCTAssertNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: second, updateWorkspaceMetadata: false))
        second.createdByOverseerSessionID = indexedCreator
        // A refused second writer cannot impersonate the first row's provenance.
        XCTAssertNil(second.persistentSessionBindingIdentity)
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.sessionID, freshCreator)
        XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: secondTabID, expectedSessionID: sessionID))
        first.hasLoadedPersistedState = true
        first.createdByOverseerSessionID = nil
        XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID))
        viewModel.test_removeSession(tabID: tabID)
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID, archived: true)?.sessionID, indexedCreator)
        viewModel.test_setActiveWorkspaceIDForSessionIndex(UUID())
        XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID, archived: true))
    }

    func testCreatorWorkspaceReplacementSignalsArchiveAndFencesLatePublication() async throws {
        let viewModel = AgentModeViewModel(
            testWindowID: -1, testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in }, mcpServerEnabler: { true }
        )
        let tabID = UUID()
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Name owner")
        defer { withExtendedLifetime(manager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try XCTUnwrap(viewModel.test_ensureSessionBoundToTab(session))
        session.createdByOverseerSessionID = sessionID
        let endpoint = try XCTUnwrap(viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID))
        let creator = makeCandidate(
            windowID: endpoint.windowID,
            sessionID: sessionID,
            workspaceID: endpoint.workspaceID,
            tabID: tabID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            displayName: "Original"
        )
        let host = FakeEndpointHost()
        host.candidates = [creator]
        host.creatorNameConsumers = [viewModel]
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        bridge.noteCandidateReadinessChanged()
        await bridge.test_settleProjections()
        await bridge.test_settleMonitorProjectionRefresh()
        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .agentSessionLinkOverseerProjectionDidChange,
            object: viewModel,
            queue: nil
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        let reads = host.candidateReadCount
        let propsBefore = viewModel.monitorPillPropsByEndpoint
        // Exercise whole-array reload/sync replacement, not an explicit rename notification.
        var replacement = manager.workspaces
        replacement[0].composeTabs[0].name = "Reloaded creator"
        manager.workspaces = replacement
        XCTAssertEqual(host.candidateReadCount, reads)
        XCTAssertEqual(viewModel.monitorPillPropsByEndpoint, propsBefore)
        XCTAssertEqual(notifications, 1, "Archived/unlinked rows need a settled signal even with equal exact props")
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(
            tabID: tabID,
            expectedSessionID: sessionID,
            names: viewModel.sidebarCreatorDisplayNames,
            archived: true
        )?.label, "Reloaded creator")
        let stale = AgentMonitorPillProps(
            sessionID: sessionID,
            endpoint: endpoint,
            outbound: [],
            inbound: [],
            recentNotices: [],
            canAddReason: nil
        )
        XCTAssertNotNil(host.agentSessionLinkCandidate(for: endpoint, includeLocation: false), "The name fixture must prove the actual VM endpoint")
        viewModel.agentSessionLinkPublishProjection(stale, to: endpoint)
        XCTAssertEqual(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)?.createdByLabel, "Reloaded creator")
        session.hasLoadedPersistedState = true
        session.createdByOverseerSessionID = nil
        viewModel.agentSessionLinkPublishProjection(stale, to: endpoint)
        XCTAssertNil(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)?.creatorSessionID)
        // Same UUID, new incarnation cannot inherit the old exact menu.
        _ = viewModel.test_installPersistentSessionBinding(sessionID: nil, on: session, updateWorkspaceMetadata: false)
        _ = viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: false)
        XCTAssertNil(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID))
    }

    func testCreatorProjectionUsesSuppliedLiveNamesWithoutFallbackDiscovery() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        await fixture.bridge.test_settleProjections() // Install the initial coherent catalog, as attach does.
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let menu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(menu.createdByLabel, "Planning")
        XCTAssertEqual(
            fixture.host.creatorLabelLookupCount,
            0,
            "Supplied live creator names must not trigger fallback discovery"
        )
    }

    func testTargetMenuOffersOnlyExistingOverseersButRetainsUnavailableLinkedObserver() async throws {
        let fixture = makeFixture()
        let existingOverseer = makeCandidate(windowID: 3, displayName: "Existing overseer")
        let ordinaryLane = makeCandidate(windowID: 4, displayName: "Ordinary lane")
        fixture.host.candidates = [
            fixture.observer,
            fixture.target,
            existingOverseer,
            ordinaryLane
        ]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ), case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: existingOverseer.domainEndpoint,
            targetEndpoint: fixture.observer.domainEndpoint
        ) else {
            return XCTFail("setup links failed")
        }
        await fixture.bridge.test_settleProjections()
        XCTAssertTrue(try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[existingOverseer.domainEndpoint]
        ).isOverseer)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[ordinaryLane.domainEndpoint], "Unlinked UI defaults are not authoritative projections")

        // Keep the authority relationship but remove its live candidate. This is the unlink path that
        // must survive an observer closing or otherwise becoming unavailable.
        fixture.host.candidates = [fixture.target, existingOverseer, ordinaryLane]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        let menu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(menu.linkedObservers.map(\.observerEndpoint), [fixture.observer.domainEndpoint])
        guard case .linked(_, peerCurrentlyEligible: false) = menu.linkedObservers.first?.relationship else {
            return XCTFail("the unavailable linked observer must remain visible for unlink")
        }
        XCTAssertEqual(
            menu.availableObservers.map(\.displayName),
            ["Existing overseer"],
            "ordinary live Agent lanes must not appear as Add choices"
        )
    }

    func testSidebarAddFailsClosedWhenPresentedOverseerLosesItsFinalLinkBeforeActivation() async throws {
        let fixture = makeFixture()
        let newTarget = makeCandidate(windowID: 3, displayName: "New target")
        fixture.host.candidates = [fixture.observer, fixture.target, newTarget]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }
        await fixture.bridge.test_settleProjections()
        let presentedMenu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: newTarget.domainEndpoint)
        )
        XCTAssertEqual(
            presentedMenu.availableObservers.map(\.observerEndpoint),
            [fixture.observer.domainEndpoint]
        )
        let currentReference = await linkReference(fixture)
        let existingReference = try XCTUnwrap(currentReference)
        let pair = AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: newTarget.sessionID
        )
        var revokedDuringAdd = false
        fixture.bridge.test_afterReservationBeforeActivation = { pendingPair in
            guard pendingPair == pair, !revokedDuringAdd else { return }
            revokedDuringAdd = true
            let disposition = await fixture.authority.revoke(
                linkID: existingReference.linkID,
                generation: existingReference.generation,
                reason: .userRequested
            )
            guard case .revoked = disposition else {
                return XCTFail("expected the former overseer's final link to revoke")
            }
        }

        let outcome = await fixture.bridge.addSidebarMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: newTarget.domainEndpoint
        )

        XCTAssertTrue(revokedDuringAdd)
        XCTAssertEqual(
            outcome,
            .rejected(message: AgentSessionLinkRuntimeBridge.existingOverseerRequiredMessage)
        )
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        let remainsOverseer = await fixture.authority.hasActiveOutboundLink(
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertFalse(remainsOverseer)
    }

    /// The inbound `Session ID…` sheet resolves a session that is not an overseer yet and the
    /// general establishment path accepts it — the same Add the observer-side "Oversee" menu
    /// uses — so the new overseer's tools are advertised with the first link.
    func testLinkOverseerBySessionIDAcceptsNonOverseerEligibleSession() async throws {
        let fixture = makeFixture()

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(resolution, .success(.candidate(fixture.observer)))

        // Bridge-level half of the sheet flow: the general exact-endpoint Add the sheet submit
        // calls (VM `addAgentOversightLink`). Sheet→callback routing is covered separately.
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("general Add of a zero-link overseer should succeed")
        }
        await fixture.bridge.test_settleProjections()
        let outbound = await fixture.authority.hasActiveOutboundLink(
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertTrue(outbound)
        try await AsyncTestWait.waitUntil("new overseer advertised") {
            await fixture.advertisement.count(of: fixture.observer.sessionID) >= 1
        }
    }

    func testLinkOverseerBySessionIDResolvesExistingOverseer() async {
        let fixture = makeFixture()
        let secondTarget = makeCandidate(windowID: 3, displayName: "Second target")
        fixture.host.candidates = [fixture.observer, fixture.target, secondTarget]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: secondTarget.sessionID
        )
        XCTAssertEqual(resolution, .success(.candidate(fixture.observer)))
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: secondTarget.domainEndpoint
        ) else {
            return XCTFail("existing overseer should accept another target")
        }
    }

    func testLinkOverseerBySessionIDRefusesIneligibleSession() async {
        let fixture = makeFixture()
        let mcpControlled = makeCandidate(
            windowID: 3, isMCPControlled: true, displayName: "Controlled"
        )
        let mcpOriginated = makeCandidate(
            windowID: 4, isMCPOriginated: true, displayName: "MCP originated"
        )
        let roleDenied = makeCandidate(
            windowID: 5, roleAllowsOutboundMonitoring: false, displayName: "Role denied"
        )
        let child = makeCandidate(
            windowID: 6, isTopLevel: false, displayName: "Child"
        )
        fixture.host.candidates = [
            fixture.observer, fixture.target, mcpControlled, mcpOriginated, roleDenied, child
        ]

        for session in [mcpControlled, mcpOriginated, roleDenied, child] {
            let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
                rawSessionID: session.sessionID.uuidString,
                excludingTargetSessionID: fixture.target.sessionID
            )
            XCTAssertEqual(
                resolution,
                .failure(AgentOversightResolutionMessage(
                    message: AgentSessionLinkEndpointEligibility.roleDeniedReason
                )),
                "\(session.displayName) must stay refused"
            )
            let outcome = await fixture.bridge.addMonitorLink(
                observerEndpoint: session.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint
            )
            switch outcome {
            case .added, .alreadyLinked:
                return XCTFail("\(session.displayName) must stay refused at Add time")
            case .failed, .rejected:
                break
            }
        }
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testLinkOverseerBySessionIDAlreadyLinkedResolvesDone() async {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(resolution, .success(.alreadyLinked))
    }

    func testExactStopUnlinksOnlyTheSelectedObserverFromAMultiObserverTarget() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, secondObserver, fixture.target]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ), case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: secondObserver.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup links failed")
        }
        let firstInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let firstItem = try XCTUnwrap(firstInputs.outbound.items.first)
        let firstReference = DomainAgentSessionLinkReference(
            linkID: firstItem.linkID,
            generation: firstItem.generation
        )

        let outcome = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: firstReference
        )

        XCTAssertEqual(outcome, .stopped)
        let stoppedInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let survivingInputs = await fixture.authority.projectionInputs(
            forEndpoint: secondObserver.domainEndpoint
        )
        let targetInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertTrue(stoppedInputs.outbound.items.isEmpty)
        XCTAssertEqual(survivingInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(targetInputs.inbound.items.map(\.observerSessionID), [secondObserver.sessionID])
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)
    }

    func testExactStopRejectsMismatchedGrantEndpointsWithoutMutation() async throws {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup add failed")
        }
        let inputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(inputs.outbound.items.first)
        let reference = DomainAgentSessionLinkReference(
            linkID: item.linkID,
            generation: item.generation
        )
        let wrongObserver = makeCandidate(
            windowID: 9,
            sessionID: fixture.observer.sessionID,
            displayName: "Wrong observer incarnation"
        )
        let wrongTarget = makeCandidate(
            windowID: 10,
            sessionID: fixture.target.sessionID,
            displayName: "Wrong target incarnation"
        )
        let authorityBefore = await fixture.authority.snapshot()

        let observerMismatch = await fixture.bridge.stopMonitorLink(
            observerEndpoint: wrongObserver.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: reference
        )
        let targetMismatch = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: wrongTarget.domainEndpoint,
            expectedReference: reference
        )

        let staleMessage = "That oversight relationship is no longer active."
        XCTAssertEqual(observerMismatch, .failed(message: staleMessage))
        XCTAssertEqual(targetMismatch, .failed(message: staleMessage))
        let authorityAfter = await fixture.authority.snapshot()
        let activeGrant = await fixture.authority.activeGrant(for: reference)
        XCTAssertEqual(authorityAfter, authorityBefore)
        XCTAssertEqual(activeGrant?.observer, fixture.observer.domainEndpoint)
        XCTAssertEqual(activeGrant?.target, fixture.target.domainEndpoint)
    }

    func testDeadObserverCanBeUnlinkedFromTheTargetsAuthorityRecordedGrant() async throws {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup add failed")
        }
        let inputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(inputs.outbound.items.first)
        let reference = DomainAgentSessionLinkReference(
            linkID: item.linkID,
            generation: item.generation
        )
        // Do not run a stale-endpoint sweep. The menu captured this exact authority relationship
        // while the observer was live; Stop must not require that candidate to remain available.
        fixture.host.candidates = [fixture.target]

        let outcome = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: reference
        )

        XCTAssertEqual(outcome, .stopped)
        let activeGrant = await fixture.authority.activeGrant(for: reference)
        let targetInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertNil(activeGrant)
        XCTAssertTrue(targetInputs.inbound.items.isEmpty)
    }

    func testCandidateReadinessRepaintsMenusWithoutPromptInventoryPassiveSamplesOrAuthorityChanges() async throws {
        let fixture = makeFixture()
        let otherTarget = makeCandidate(
            windowID: 3,
            roleAllowsOutboundMonitoring: false,
            displayName: "Other target"
        )
        fixture.host.candidates.append(otherTarget)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: otherTarget.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }
        await fixture.bridge.test_settleProjections()
        let before = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(before.availableObservers.map(\.observerEndpoint), [fixture.observer.domainEndpoint])
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 1)
        let inventoryBefore = fixture.host.publishedInventoriesByEndpoint
        let passivePublicationsBefore = fixture.host.passiveNoticePublicationCount
        let authorityBefore = await fixture.authority.snapshot()

        let loadingObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            hasLoadedPersistedState: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        fixture.host.candidates = [loadingObserver, fixture.target, otherTarget]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        let repainted = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertTrue(repainted.availableObservers.isEmpty)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 0, "Candidate readiness invalidates the census without an authority revision")
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoryBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passivePublicationsBefore)
        let authorityAfter = await fixture.authority.snapshot()
        XCTAssertEqual(authorityAfter, authorityBefore)

        fixture.host.candidates = [fixture.observer, fixture.target, otherTarget]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 1, "Readiness recovery also invalidates the census at the same authority revision")
        let recoveredAuthority = await fixture.authority.snapshot()
        XCTAssertEqual(recoveredAuthority, authorityBefore)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoryBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passivePublicationsBefore)
    }

    func testClosingWindowInvalidatesWarmCensusAfterClosingFlagChanges() async {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let window = WindowState()
        addTeardownBlock { @MainActor in
            window.beginClose()
            await window.tearDown()
        }
        let fixture = makeFixture(observerWindowID: window.windowID, targetWindowID: window.windowID + 100)
        fixture.bridge.attach(host: fixture.host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await addLink(fixture) else { return XCTFail("setup link failed") }
        await fixture.bridge.test_settleProjections()
        let otherTarget = makeCandidate(windowID: window.windowID + 200)
        fixture.host.candidates.append(otherTarget)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1)

        let productionSignal = AgentSessionLinkCandidateReadinessSignal.onChange
        var closingValuesAtEmission: [Bool] = []
        AgentSessionLinkCandidateReadinessSignal.onChange = {
            closingValuesAtEmission.append(window.isClosing)
            productionSignal?() // Exercise attach's real synchronous routing, not a test invalidator.
        }
        // Model exact lookup becoming absent without notifying the bridge ourselves.
        fixture.host.candidates.removeAll { $0.domainEndpoint == fixture.observer.domainEndpoint }
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1, "Negative control: a warm census is stale until the owner emits")
        window.beginClose()
        XCTAssertEqual(closingValuesAtEmission.first, true, "A pre-flip emission would re-cache the closing observer")
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 0)
        let emissionCount = closingValuesAtEmission.count
        window.beginClose()
        XCTAssertEqual(closingValuesAtEmission.count, emissionCount, "Repeated close does not re-emit")
    }

    func testRemovingLinkedObserverSessionInvalidatesWarmCensusBeforeBindingEndedHop() async throws {
        let host = FakeEndpointHost()
        let observer = makeCandidate(windowID: 92)
        let target = makeCandidate(windowID: 93)
        let otherTarget = makeCandidate(windowID: 94)
        let vm = AgentModeViewModel(
            testWindowID: observer.windowID,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let session = vm.session(for: observer.tabID)
        _ = vm.test_installPersistentSessionBinding(sessionID: observer.sessionID, on: session, updateWorkspaceMetadata: false)
        host.candidates = [observer, target, otherTarget]
        host.resolveCurrentCandidate = { candidate in
            candidate.domainEndpoint == observer.domainEndpoint && vm.sessions[observer.tabID] == nil ? nil : candidate
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case let .added(linkID, _) = await bridge.addMonitorLink(
            observerEndpoint: observer.domainEndpoint, targetEndpoint: target.domainEndpoint
        ) else { return XCTFail("setup link failed") }
        addTeardownBlock { @MainActor in
            let remaining = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
            if let owned = remaining.items.first(where: { $0.linkID == linkID }) {
                await bridge.revokeLink(linkID: owned.linkID, generation: owned.generation)
            }
            await bridge.test_settleProjections()
        }
        await bridge.test_settleProjections()
        let inventory = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
        let item = try XCTUnwrap(inventory.items.first { $0.linkID == linkID })
        XCTAssertEqual(bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1)

        vm.test_removeSession(tabID: observer.tabID) // real sessions.removeValue and didSet
        XCTAssertNil(host.agentSessionLinkCandidate(for: observer.domainEndpoint, includeLocation: false))
        // No await, manual invalidation, or catalog refresh may heal this witness.
        XCTAssertEqual(bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 0)
        XCTAssertEqual(bridge.sidebarOversightSummary(for: target.domainEndpoint)?.linkedObserverCount, 1, "The stored membership has not yet been asynchronously retired")
        await bridge.revokeLink(linkID: item.linkID, generation: item.generation)
        await bridge.test_settleProjections()
    }

    func testEachObserverEligibilityAndIncarnationInputInvalidatesWarmCensus() async throws {
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        // Closing-window existence and sessions.removeValue are exercised by the boundary tests
        // above; authority membership revisions retain the existing 250-row revocation witness.
        for input in ["durable-binding", "hydration", "parentage", "mcp-control", "mcp-origin", "binding-transition", "deletion", "role-policy", "binding-incarnation", "session-identity"] {
            let fixture = makeFixture()
            let observer = fixture.observer
            let session = AgentModeViewModel.TabSession(tabID: observer.tabID)
            session.beginPersistentBindingTransition()
            try session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID, generation: XCTUnwrap(observer.persistentBindingGeneration), workspaceID: observer.workspaceID))
            let scope = AgentSessionRuntimeStore().makeScope()
            scope.replaceSessions([session.tabID: session])
            let controlIdentity = try controlWriterIdentity(for: session, scope: scope)
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let registration = await AgentRunSessionStore.register(sessionID: observer.sessionID)
            addTeardownBlock { await AgentRunSessionStore.cleanup(registration: registration) }
            func context(_ kind: AgentModelCatalog.TaskLabelKind) -> AgentModeViewModel.AgentMCPControlContext {
                .init(
                    sessionID: observer.sessionID, activationID: UUID(), writerIdentity: controlIdentity, registration: registration,
                    currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                    originatingConnectionID: nil,
                    interactionTransport: .mcp(sessionID: observer.sessionID, originatingConnectionID: nil),
                    suppressUserNotifications: true, forceAutoEditEnabled: false,
                    autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: kind, autoEditOverride: nil
                )
            }
            if input == "role-policy" { session.mcpControlContext = context(.pair) }
            fixture.host.resolveCurrentCandidate = { [self] candidate in
                guard candidate.domainEndpoint == observer.domainEndpoint else { return candidate }
                var current = makeCandidate(
                    windowID: observer.windowID, sessionID: session.activeAgentSessionID ?? observer.sessionID,
                    workspaceID: observer.workspaceID, tabID: observer.tabID,
                    persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
                    bindingTransitionGeneration: session.bindingTransitionGeneration,
                    hasLoadedPersistedState: session.hasLoadedPersistedState,
                    bindingTransitionInProgress: session.bindingTransitionInProgress,
                    isTopLevel: session.parentSessionID == nil,
                    isMCPControlled: input != "role-policy" && session.mcpControlContext != nil,
                    isMCPOriginated: session.isMCPOriginated,
                    roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(taskLabelKind: session.mcpControlContext?.taskLabelKind),
                    isDeletionInProgress: AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: observer.sessionID)
                )
                current.restorationReadiness = session.qualifiedRestorationReadiness
                return current
            }
            // For role-policy alone, mask the independently tested MCP-control predicate so a
            // task-label-only change has to invalidate the census even when control presence is equal.
            fixture.bridge.attach(host: fixture.host)
            guard case .added = await addLink(fixture) else { return XCTFail("setup failed for \(input)") }
            await fixture.bridge.test_settleProjections()
            let target = makeCandidate(windowID: 3)
            fixture.host.candidates.append(target)
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 1, input)
            var deletion: AgentSessionDeletionRegistry.AttemptToken?
            switch input {
            case "durable-binding": session.installPersistentSessionBinding(nil)
            case "hydration": session.hasLoadedPersistedState = false
            case "parentage": session.parentSessionID = UUID()
            case "mcp-control": session.mcpControlContext = context(.pair)
            case "mcp-origin": session.isMCPOriginated = true
            case "binding-transition": session.beginPersistentBindingTransition()
            case "deletion": deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: observer.sessionID)
            case "role-policy": session.mcpControlContext = context(.explore)
            case "binding-incarnation": session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID))
            default: session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: UUID()))
            }
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 0, "\(input) must invalidate synchronously, without a test-issued readiness call or async revocation")
            if let deletion {
                AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion)
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 1, "Deletion rollback must invalidate too")
            }
            await fixture.bridge.test_settleMonitorProjectionRefresh()
        }
    }

    // MARK: - Activity high-water

    func testActivityHighWaterObservedByOneSeenActionIsRetainedForEveryExactTargetObserver() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let secondOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = secondOutcome,
              let firstReference = await linkReference(fixture),
              let secondReference = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing active links") }

        XCTAssertNotEqual(firstReference, secondReference)

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: firstReference
        )
        XCTAssertEqual(markedSeen, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first?.hasUnreadActivity,
            false
        )

        // A later regressed sample cannot hide the high-water from the other observer.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .idle,
            board: .empty,
            idleForSend: true,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 50)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.outbound.first?.lastActivityAt,
            Date(timeIntervalSince1970: 200)
        )
        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.outbound.first?.hasUnreadActivity,
            true,
            "the other exact observer must still compare its own baseline with the target high-water"
        )
    }

    // MARK: - Unread since seen

    func testSeenUsesPollAuthorization() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }
        await publishTargetActivity(fixture, status: .running, activity: 200)

        var observedOperations: [DomainAgentSessionTargetOperation] = []
        fixture.bridge.test_observeSeenAuthorizationOperation = { operation in
            observedOperations.append(operation)
        }

        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_observeSeenAuthorizationOperation = nil

        XCTAssertEqual(markedSeen, .marked)
        XCTAssertEqual(observedOperations, [.monitorPoll])
    }

    func testSeenCommitsPostValidationActivityAndDeniesAReboundTarget() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        let settledDuringValidation = Date(timeIntervalSince1970: 200)
        fixture.bridge.test_duringFinalSeenLeaseValidation = {
            fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
                sessionID: fixture.target.sessionID,
                displayName: "Build API",
                providerDisplayName: "Codex CLI",
                status: .running,
                board: .empty,
                idleForSend: false,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil,
                visibleRowCount: 1,
                lastActivityAt: settledDuringValidation
            )
            await Task.yield()
        }

        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = nil
        XCTAssertEqual(markedSeen, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.lastActivityAt, settledDuringValidation)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)

        let reboundTarget = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration + 1,
            displayName: "Build API (rebound)"
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = {
            fixture.host.candidates = [fixture.observer, reboundTarget]
            await Task.yield()
        }
        let deniedAfterRebind = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = nil
        guard case .failed = deniedAfterRebind else {
            return XCTFail("a target rebound during final validation must deny Seen")
        }
    }

    func testUnreadBaselinesReadThenTracksStrictlyNewerActivityUntilAcknowledged() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        // The first authoritative row baselines against current activity: work the target did before
        // the user was granted oversight is not something they missed.
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        XCTAssertEqual(outboundRow(fixture)?.lastActivityAt, Date(timeIntervalSince1970: 100))

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        // Repainting an unread row is not review. Only an explicit acknowledgement clears it, which
        // is why opening or scrolling the dashboard changes nothing here.
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        let marked = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(marked, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)

        let repeated = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(repeated, .alreadySeen)

        // A regressed sample cannot re-flag activity the user already acknowledged.
        await publishTargetActivity(fixture, status: .idle, activity: 150)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        await publishTargetActivity(fixture, status: .running, activity: 300)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)
    }

    func testMarkSeenIsScopedToTheExactObserverAndReference() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let secondOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = secondOutcome,
              let firstReference = await linkReference(fixture),
              let secondReference = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing active links") }

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)
        XCTAssertEqual(outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity, true)

        let marked = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: firstReference
        )
        XCTAssertEqual(marked, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        XCTAssertEqual(
            outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity,
            true,
            "acknowledgement is observer-local: one overseer cannot clear another's signal"
        )

        // Another observer's live reference is not a proof of this observer's grant.
        guard case .failed = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: secondReference
        ) else {
            return XCTFail("a foreign reference unexpectedly acknowledged this observer's row")
        }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity, true)
    }

    func testFirstDirectLinkBaselinesSilentlyAndOnlyTheAuthoritativePassSamplesTransitions() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await settlePassive(fixture)

        // The observer never asked for this and the dashboard switch is a different setting entirely,
        // so it stays off while collection runs.
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )
        let baseline = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertTrue(baseline.isEnabled)
        XCTAssertTrue(baseline.isDeliverable)
        XCTAssertTrue(baseline.entries.isEmpty, "the first link is not a claim that past work is news")

        // Ordinary Idle -> Running churn is never narrated.
        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), [])

        await publishTargetActivity(fixture, status: .idle, activity: 300)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])
        let entry = try XCTUnwrap(passiveSnapshot(fixture)?.entries.first)
        XCTAssertEqual(entry.targetSessionID, fixture.target.sessionID)
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(
            entry.displayName,
            inventory.items.first?.displayName,
            "a queued notice is agent-facing, so it carries the grant's name and not a live substitute"
        )

        // The presentation-only repaint reads exactly the live status the rows do, so it is the path
        // that must not narrate: change status, repaint, and prove nothing was sampled or published.
        let publications = fixture.host.passiveNoticePublicationCount
        let settledRevision = try XCTUnwrap(passiveSnapshot(fixture)?.queueRevision)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .awaitingUser,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 400)
        )
        fixture.bridge.requestMonitorLocationRefresh(
            forExactTargetEndpoints: [fixture.target.domainEndpoint]
        )
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.status, .awaitingUser, "the repaint did render the change")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        XCTAssertEqual(passiveSnapshot(fixture)?.queueRevision, settledRevision)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])

        // The next authoritative pass observes the same change from the *unadvanced* baseline, which
        // is what proves the repaint left the reducer's state alone rather than merely staying quiet.
        // First-to-final coalescing then reports the whole still-pending interval, so the surviving
        // entry opens at `running` — where the interval began — rather than at the intermediate idle.
        await publishTargetActivity(fixture, status: .awaitingUser, activity: 400)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->waiting"])
    }

    /// An observer with no direct outbound link publishes no queue at all, so an unrelated endpoint
    /// cannot be handed one by the always-on pass.
    func testAnObserverWithNoDirectLinkGetsNoQueue() async {
        let fixture = makeFixture()
        await settlePassive(fixture)
        XCTAssertTrue(fixture.host.publishedPassiveNoticesByEndpoint.isEmpty)
    }

    func testPassiveQueueFollowsMembershipAndClearsWhenTheLastLinkGoesAway() async {
        let fixture = makeFixture()
        let secondTarget = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondTarget]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: fixture.observer.sessionID,
                  rawTargetSessionID: secondTarget.sessionID.uuidString
              ),
              let secondReference = await linkReference(fixture, target: secondTarget.sessionID),
              let firstReference = await linkReference(fixture)
        else { return XCTFail("missing active links") }

        await settlePassive(fixture)
        for target in [fixture.target, secondTarget] {
            await publishActivity(fixture, for: target, status: .running, activity: 200)
            await publishActivity(fixture, for: target, status: .idle, activity: 300)
        }
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.count, 2)
        XCTAssertEqual(
            passiveSnapshot(fixture)?.linkSetRevision,
            fixture.host.publishedPromptInventories[fixture.observer.sessionID]?.linkSetRevision,
            "a queue that cannot be matched to the current inventory can never be delivered"
        )

        let stoppedSecond = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: secondTarget.sessionID,
            linkID: secondReference.linkID,
            generation: secondReference.generation
        )
        XCTAssertEqual(stoppedSecond, .stopped)
        XCTAssertEqual(
            passiveSnapshot(fixture)?.entries.map(\.targetSessionID),
            [fixture.target.sessionID],
            "a revoked target's pending notice is pruned rather than left deliverable"
        )
        XCTAssertEqual(
            passiveSnapshot(fixture)?.linkSetRevision,
            fixture.host.publishedPromptInventories[fixture.observer.sessionID]?.linkSetRevision
        )

        // Losing the last link publishes one terminal empty snapshot and drops the reducer, so no
        // backlog can survive hidden and start narrating again when a later link is added.
        let stoppedFirst = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: fixture.target.sessionID,
            linkID: firstReference.linkID,
            generation: firstReference.generation
        )
        XCTAssertEqual(stoppedFirst, .stopped)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(passiveSnapshot(fixture)?.isEnabled, false)
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.isEmpty, true)
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // Re-adding a link restarts collection automatically, on a *fresh* queue epoch: the new
        // relationship baselines silently and then narrates its own changes rather than resuming the
        // retired queue's history.
        let retiredEpoch = passiveSnapshot(fixture)?.queueEpoch
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(passiveSnapshot(fixture)?.isEnabled, true)
        XCTAssertNotEqual(passiveSnapshot(fixture)?.queueEpoch, retiredEpoch)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), [])
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false,
            "the persisted setting is untouched by link churn"
        )
        await publishTargetActivity(fixture, status: .running, activity: 400)
        await publishTargetActivity(fixture, status: .idle, activity: 500)
        XCTAssertEqual(
            passiveTransitions(passiveSnapshot(fixture)),
            ["running->idle"],
            "the fresh relationship collects from its own baseline"
        )
    }

    func testSparseRefreshRetiresMissingPassiveOwnerWithoutTouchingLiveSibling() async throws {
        let fixture = makeFixture()
        let sibling = makeCandidate(windowID: 3, displayName: "Live observer")
        fixture.host.candidates.append(sibling)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: sibling.domainEndpoint,
                  targetEndpoint: fixture.target.domainEndpoint
              )
        else { return XCTFail("missing active links") }
        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)
        let retired = try XCTUnwrap(passiveSnapshot(fixture))
        let receipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: retired)

        // Close an exact observer while another observer keeps the same target live. Its missing
        // candidate prevents ordinary last-link projection reconciliation from clearing the queue.
        fixture.host.candidates = [fixture.target, sibling]
        await fixture.bridge.invalidate(endpoint: fixture.observer.domainEndpoint, reason: .observerEndpointInvalidated)
        await fixture.authority.clearRecentRevocationNotices(forEndpoint: fixture.observer.domainEndpoint)
        let liveQueue = try XCTUnwrap(passiveSnapshot(fixture, observer: sibling))
        let fullReads = fixture.host.candidateReadCount
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.target.sessionID])
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "Sparse cleanup must not enumerate global candidates")
        XCTAssertEqual(passiveSnapshot(fixture, observer: sibling), liveQueue, "Unrelated live ownership and its queued edge remain intact")

        let publications = fixture.host.passiveNoticePublicationCount
        fixture.bridge.applyPassiveMonitorNoticeReceipt(receipt, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications, "A delayed receipt must find no retired reducer to republish")
        XCTAssertEqual(passiveSnapshot(fixture), retired, "Nothing may publish to the closed incarnation")
    }

    func testPassiveReceiptAppliesOncePerQueueRevisionAndRepublishesImmediately() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)

        let claimed = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(claimed.entries.count, 1)
        let receipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: claimed)
        let publications = fixture.host.passiveNoticePublicationCount

        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        let reduced = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertTrue(reduced.entries.isEmpty)
        XCTAssertGreaterThan(reduced.queueRevision, claimed.queueRevision)
        XCTAssertEqual(
            fixture.host.passiveNoticePublicationCount,
            publications + 1,
            "the reduced queue must be republished before a second natural dispatch can reclaim it"
        )

        // Duplicate delivery of the same batch, and a receipt addressed to an endpoint that holds no
        // queue, both change nothing.
        let afterAcceptancePublications = fixture.host.passiveNoticePublicationCount
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(passiveSnapshot(fixture), reduced)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, afterAcceptancePublications, "Duplicate acceptance is not a new publication")
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertNil(fixture.host.publishedPassiveNoticesByEndpoint[fixture.target.domainEndpoint])

        // A status that changed after the batch was claimed stays owed: the stale receipt cannot
        // acknowledge an edge it never carried.
        await publishTargetActivity(fixture, status: .awaitingUser, activity: 400)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["idle->waiting"])
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["idle->waiting"])
    }

    func testPassiveQueueIsScopedToTheExactObserverIncarnation() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: secondObserver.sessionID,
                  rawTargetSessionID: fixture.target.sessionID.uuidString
              )
        else { return XCTFail("missing active links") }

        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])
        XCTAssertEqual(
            passiveTransitions(passiveSnapshot(fixture, observer: secondObserver)),
            ["running->idle"],
            "each overseer collects on its own behalf, from its own baseline"
        )
        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // The tab rebinds: the retired incarnation's queue is dropped, and the replacement baselines
        // fresh rather than resuming a backlog it was never granted.
        let retiredQueue = passiveSnapshot(fixture)
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID(),
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target, secondObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: rebound.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else { return XCTFail("re-add from the replacement incarnation failed") }

        // The replacement incarnation collects on its own behalf, from its own baseline and its own
        // queue epoch. What must never happen is inheriting the retired incarnation's backlog.
        let reboundQueue = fixture.host.publishedPassiveNoticesByEndpoint[rebound.domainEndpoint]
        XCTAssertEqual(reboundQueue?.entries.isEmpty, true)
        XCTAssertNotEqual(reboundQueue?.queueEpoch, retiredQueue?.queueEpoch)
        XCTAssertEqual(
            fixture.host.publishedProps[rebound.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // Nothing publishes to the *retired* endpoint again: its queue was dropped rather than left
        // paused, so a completion the replacement never subscribed to cannot reach it.
        await publishTargetActivity(fixture, status: .running, activity: 400)
        await publishTargetActivity(fixture, status: .idle, activity: 500)
        XCTAssertEqual(
            passiveSnapshot(fixture),
            retiredQueue,
            "the retired incarnation's last snapshot is the last thing it ever received"
        )
    }

    // MARK: - Auto-wake snooze routing

    /// The bridge owns routing, not policy: it re-proves the exact observer incarnation and the exact
    /// outbound link generation, then hands the decision to the live owning session.
    func testAutoWakeSnoozeMutationRoutesOnlyForTheExactCurrentObserverLinkAndTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let liveReference = await linkReference(fixture)
        let reference = try XCTUnwrap(liveReference)

        let accepted = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .set(durationSeconds: 1200),
            origin: .agent
        )
        guard case .success = accepted else {
            return XCTFail("an exact current pairing must reach the owning observer session")
        }
        XCTAssertEqual(fixture.host.snoozeMutationCalls.count, 1)
        let routed = try XCTUnwrap(fixture.host.snoozeMutationCalls.first)
        XCTAssertEqual(routed.endpoint, fixture.observer.domainEndpoint)
        XCTAssertEqual(routed.targetSessionID, fixture.target.sessionID)
        XCTAssertEqual(routed.reference, reference)
        XCTAssertEqual(routed.command, .set(durationSeconds: 1200))
        XCTAssertEqual(routed.origin, .agent)

        // A superseded generation is a different lane, and the target must be the one the reference
        // actually names.
        for stale in [
            DomainAgentSessionLinkReference(
                linkID: reference.linkID,
                generation: reference.generation &+ 1
            ),
            DomainAgentSessionLinkReference(linkID: UUID(), generation: reference.generation)
        ] {
            let refused = await fixture.bridge.mutateAutoWakeSnooze(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID,
                expectedReference: stale,
                command: .clear,
                origin: .user
            )
            XCTAssertEqual(snoozeFailure(refused), .staleReference)
        }
        let wrongTarget = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.observer.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(wrongTarget), .staleReference)

        // An in-place rebind keeps the session UUID while advancing the endpoint's generations.
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            sessionID: fixture.observer.sessionID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration &+ 1
        )
        let rebound = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: superseded,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(rebound), .observerUnavailable)

        XCTAssertEqual(
            fixture.host.snoozeMutationCalls.count,
            1,
            "every refusal is decided at the bridge; none of them reached a session"
        )
    }

    /// The read is routed under the identical fence and stays observational.
    func testAutoWakeSnoozeProjectionIsRoutedAndRefusedAfterRevocationOrFreeze() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let liveReference = await linkReference(fixture)
        let reference = try XCTUnwrap(liveReference)
        let expected = AgentSessionLinkAutoWakeSnoozeProjection(
            expiresAt: Date(timeIntervalSince1970: 2000),
            remainingSeconds: 540,
            origin: .user
        )
        fixture.host.snoozeProjectionResult = .success(expected)

        let read = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        guard case let .success(projection) = read else {
            return XCTFail("an exact current pairing must reach the owning observer session")
        }
        XCTAssertEqual(projection, expected)
        XCTAssertEqual(fixture.host.snoozeProjectionCalls.count, 1)

        // A revoked link has no current generation to speak for, in either direction.
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let afterRevocation = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(snoozeFailure(afterRevocation), .staleReference)
        let mutationAfterRevocation = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(mutationAfterRevocation), .staleReference)

        fixture.bridge.freezeForTermination()
        let afterFreeze = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(snoozeFailure(afterFreeze), .shuttingDown)
        XCTAssertEqual(fixture.host.snoozeProjectionCalls.count, 1)
    }

    // MARK: - Unlink and fresh-link recovery

    func testWakeUndoKeepsEditsMadeDuringConfigurationAdmission() async {
        let fixture = makeFixture()
        let host = fixture.host
        let endpoint = fixture.observer.domainEndpoint
        let replacement = UUID()
        let before = host.exactCandidateReadCount
        host.autoWakeTargetsByEndpoint[endpoint] = [UUID()]
        host.resolveCurrentCandidate = { [weak host] candidate in
            if let host, host.exactCandidateReadCount == before + 2, candidate.domainEndpoint == endpoint {
                host.autoWakeTargetsByEndpoint[endpoint] = [replacement]
                host.resolveCurrentCandidate = nil
            }
            return candidate
        }
        defer { host.resolveCurrentCandidate = nil }

        let result = await fixture.bridge.restoreAutoWakeTargetSelection(
            targetSessionID: fixture.target.sessionID, observerSessionID: endpoint.sessionID
        )
        guard case .changed = result else { return XCTFail("Expected an additive restore") }
        XCTAssertEqual(host.autoWakeTargetsByEndpoint[endpoint], [replacement, fixture.target.sessionID])
    }

    func testWakeUndoRejectsAnAmbiguousObserverInsteadOfUsingTheFirstWindow() async {
        let fixture = makeFixture()
        let observer = fixture.observer
        let duplicate = makeCandidate(windowID: 3, sessionID: observer.sessionID)
        fixture.host.candidates = [observer, duplicate, fixture.target]
        fixture.host.autoWakeTargetsByEndpoint[observer.domainEndpoint] = [UUID()]
        fixture.host.autoWakeTargetsByEndpoint[duplicate.domainEndpoint] = [UUID()]
        let before = fixture.host.autoWakeTargetsByEndpoint

        XCTAssertTrue(fixture.bridge.autoWakeTargetSelection(observerSessionID: observer.sessionID).isEmpty)
        let outcome = await fixture.bridge.restoreAutoWakeTargetSelection(
            targetSessionID: fixture.target.sessionID, observerSessionID: observer.sessionID
        )
        guard case .failed = outcome else { return XCTFail("A UUID alone cannot choose a wake policy owner") }
        XCTAssertEqual(fixture.host.autoWakeTargetsByEndpoint, before)
    }

    func testWakeUndoRechecksOwnershipAfterConfigurationAdmission() async {
        let fixture = makeFixture()
        let observer = fixture.observer
        let duplicate = makeCandidate(windowID: 3, sessionID: observer.sessionID)
        let host = fixture.host
        var reads = 0
        host.onUUIDCandidatesRead = { [weak host] ids in
            guard ids == [observer.sessionID] else { return }
            reads += 1
            if reads == 2 { host?.candidates.append(duplicate) }
        }
        defer { host.onUUIDCandidatesRead = nil }

        let outcome = await fixture.bridge.restoreAutoWakeTargetSelection(
            targetSessionID: fixture.target.sessionID, observerSessionID: observer.sessionID
        )
        XCTAssertEqual(reads, 2)
        guard case .failed = outcome else { return XCTFail("A duplicate appeared before the write") }
        XCTAssertTrue(host.autoWakeTargetsByEndpoint.isEmpty)
    }

    /// Undo restores the Auto-wake selection from the *observer's* saved set, whichever row it was
    /// offered on.
    ///
    /// An inbound Unlink is presented on the overseen session's row, and that session's projection
    /// carries its own selections rather than its observer's. Basing recovery on the invoking props
    /// would write the wrong session's set back onto the observer, so both directions resolve the
    /// observer by session ID instead.
    func testRestoringAnUndoneSelectionUnionsOntoTheObserversOwnSavedSet() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let unrelatedTarget = UUID()
        fixture.host.autoWakeTargetsByEndpoint[fixture.observer.domainEndpoint] = [unrelatedTarget]
        // Decoy: the overseen session's own selection must never become the union's base.
        let decoy = UUID()
        fixture.host.autoWakeTargetsByEndpoint[fixture.target.domainEndpoint] = [decoy]

        XCTAssertFalse(
            fixture.bridge.autoWakeTargetSelection(observerSessionID: fixture.observer.sessionID)
                .contains(fixture.target.sessionID),
            "a permanent unlink leaves the observer without this target selected"
        )

        let outcome = await fixture.bridge.restoreAutoWakeTargetSelection(
            targetSessionID: fixture.target.sessionID,
            observerSessionID: fixture.observer.sessionID
        )
        guard case .changed = outcome else {
            return XCTFail("expected the restore to change the observer's saved selection")
        }
        XCTAssertEqual(
            fixture.host.autoWakeTargetsByEndpoint[fixture.observer.domainEndpoint],
            [unrelatedTarget, fixture.target.sessionID],
            "the restore is additive against the observer's current set"
        )
        XCTAssertEqual(
            fixture.host.autoWakeTargetsByEndpoint[fixture.target.domainEndpoint],
            [decoy],
            "the overseen session's own selection is neither read as the base nor written"
        )
    }

    /// The dashboard's Undo is not a restoration API: it runs the ordinary Add with the captured
    /// session pair, so the recovered relationship is a new link that inherits nothing.
    func testUnlinkThenUndoStyleReAddCreatesAFreshLinkCarryingNoSeenState() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let oldReference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        func stop() async -> AgentMonitorStopOutcome {
            await fixture.bridge.stopMonitorLink(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID,
                linkID: oldReference.linkID,
                generation: oldReference.generation
            )
        }

        // Revocation is immediate and complete before any recovery is offered.
        let stopped = await stop()
        XCTAssertEqual(stopped, .stopped)
        XCTAssertEqual(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.isEmpty, true)
        let clearedReference = await linkReference(fixture)
        XCTAssertNil(clearedReference)

        // `.alreadyStopped` does not prove *this* action performed the removal, which is exactly why
        // the dashboard offers no recovery for it.
        let repeatedStop = await stop()
        XCTAssertEqual(repeatedStop, .alreadyStopped)

        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ), let newReference = await linkReference(fixture) else {
            return XCTFail("undo-style re-add failed")
        }
        XCTAssertNotEqual(newReference, oldReference)

        let recovered = outboundRow(fixture)
        XCTAssertEqual(
            recovered?.hasUnreadActivity,
            false,
            "a fresh link baselines current activity instead of inheriting the retired one's state"
        )
        XCTAssertEqual(recovered?.lastActivityAt, Date(timeIntervalSince1970: 200))

        // Seen addressed to the retired reference cannot reach the replacement.
        guard case .failed = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: oldReference
        ) else {
            return XCTFail("a retired reference unexpectedly acknowledged the replacement link")
        }
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
    }

    /// Regression: closing a *duplicate* incarnation's tab must not revoke the granted one's link.
    ///
    /// The `sessions` teardown hook used to escalate one removed tab to a UUID-wide
    /// `invalidateSession`, so an unrelated window closing a tab that merely reused the same session
    /// UUID revoked a grant the user had authorized elsewhere.
    func testClosingADuplicateIncarnationsTabLeavesTheGrantedLinkIntact() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window opens the same observer session UUID as its own incarnation, holding no
        // grant of its own.
        let duplicate = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]
        await fixture.bridge.test_settleProjections()

        // The duplicate's tab closes. Its endpoint is gone; the granted one is untouched.
        fixture.host.candidates = [fixture.observer, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: duplicate.windowID,
            tabID: duplicate.tabID,
            reason: .tabClosed
        )

        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "an ungranted duplicate's teardown must revoke nothing")
        let granted = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(granted.success, "the authorized incarnation still holds its grant")
    }

    /// The tab-close hook is `(window, tab)`-scoped: it revokes only that incarnation's grants.
    func testTabCloseRevokesOnlyThatWindowAndTabsIncarnation() async {
        let fixture = makeFixture()
        let otherObserver = makeCandidate(windowID: 7, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, otherObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: otherObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else { return XCTFail("second add failed") }

        // Only the first observer's tab goes away.
        fixture.host.candidates = [fixture.target, otherObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID,
            reason: .tabClosed
        )

        let survivors = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(
            survivors.items.map(\.observerSessionID),
            [otherObserver.sessionID],
            "an unrelated window's grant on the same target must survive"
        )
        let notices = await fixture.authority.recentRevocationNotices(
            forEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(notices.first?.reason, .tabClosed)
    }

    func testTargetIdentityDriftRevokesInsteadOfPublishing() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Same session ID, new binding generation: a different incarnation that must never inherit
        // the existing grant.
        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration
        )
        fixture.host.candidates = [fixture.observer, rebound]
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let observed8 = await pollState(fixture)
        XCTAssertNil(observed8)
        let observed9 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed9, 0)
    }

    // MARK: - Revocation and projections

    func testAddPublishesProjectionsAtBothEndpoints() async throws {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        XCTAssertEqual(observerProps.outbound.map(\.linkID), [linkID])
        XCTAssertEqual(observerProps.outbound.first?.displayName, "Build API")
        XCTAssertEqual(observerProps.outbound.first?.status, .idle)
        XCTAssertTrue(observerProps.inbound.isEmpty)
        XCTAssertTrue(observerProps.isOverseer)
        XCTAssertNil(observerProps.canAddReason)

        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertEqual(targetProps.inbound.map(\.linkID), [linkID])
        XCTAssertEqual(targetProps.inbound.first?.displayName, "Planning")
        XCTAssertTrue(targetProps.outbound.isEmpty)
        XCTAssertTrue(targetProps.hasInbound)
    }

    func testSidebarObserverCensusIsLinearAcross250RowsAndReusedByUnchangedRenders() async throws {
        let fixture = makeFixture()
        let observers = (0 ..< 250).map { makeCandidate(windowID: 1, displayName: "Observer \($0)") }
        let targets = (0 ..< 250).map { makeCandidate(windowID: 2, displayName: "Target \($0)") }
        fixture.host.candidates = observers + targets
        for (observer, target) in zip(observers, targets) {
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: observer.domainEndpoint, targetEndpoint: target.domainEndpoint
            ) else { return XCTFail("scale link failed") }
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let discoveryReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount
        let peerBatches = fixture.host.uuidCandidateReadCount
        let visits = fixture.host.boundedCandidateVisits
        for (observer, target) in zip(observers, targets) {
            let summary = try XCTUnwrap(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint))
            XCTAssertEqual(summary.availableObserverCount, 249)
            XCTAssertEqual(summary.linkedObserverCount, 1)
            XCTAssertEqual(summary.inboundObserverNames, [observer.resolvedDisplayName])
        }
        XCTAssertEqual(fixture.host.candidateReadCount, discoveryReads, "Closed rows never discover the population")
        XCTAssertEqual(fixture.host.exactCandidateReadCount - exactReads, observers.count + targets.count, "One census plus one exact target read per row")
        XCTAssertEqual(fixture.host.uuidCandidateReadCount - peerBatches, targets.count)
        XCTAssertEqual(fixture.host.boundedCandidateVisits - visits, observers.count + 2 * targets.count)
        let reusedExactReads = fixture.host.exactCandidateReadCount
        let reusedPeerBatches = fixture.host.uuidCandidateReadCount
        let reusedVisits = fixture.host.boundedCandidateVisits
        let repeats = 3
        for _ in 0 ..< repeats {
            for target in targets {
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 249)
            }
        }
        let rows = repeats * targets.count
        XCTAssertEqual(fixture.host.exactCandidateReadCount - reusedExactReads, rows, "Unchanged renders reuse the observer census")
        XCTAssertEqual(fixture.host.uuidCandidateReadCount - reusedPeerBatches, rows)
        XCTAssertEqual(fixture.host.boundedCandidateVisits - reusedVisits, 2 * rows, "One target and its single linked peer per row")
        XCTAssertEqual(fixture.host.candidateReadCount, discoveryReads)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: observers[0].domainEndpoint)?.availableObserverCount, 249, "Semantic self is excluded even for an outbound-only row")

        let inputs = await fixture.authority.projectionInputs(forEndpoint: observers[0].domainEndpoint)
        let item = try XCTUnwrap(inputs.outbound.items.first)
        await fixture.bridge.revokeLink(linkID: item.linkID, generation: item.generation)
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[0].domainEndpoint)?.availableObserverCount, 249)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[0].domainEndpoint)?.linkedObserverCount, 0)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[1].domainEndpoint)?.availableObserverCount, 248, "A new membership revision cannot reuse the old census")
    }

    func testStatusWorkIsBoundedAndFresh() async {
        for windowCount in [3] {
            let fixture = makeFixture()
            let identity: (Int) -> UUID = { index in
                UUID(uuidString: String(format: "00000000-0000-0000-0000-%012X", index + 1))!
            }
            let candidates = (0 ..< 60).map { index in
                makeCandidate(
                    windowID: index % windowCount + 1, sessionID: identity(index),
                    workspaceID: identity(2000 + index % windowCount), tabID: identity(3000 + index),
                    persistentBindingGeneration: identity(5000 + index), displayName: "Task \(index % 7)"
                )
            }
            // Install links before the unrelated population so activation setup is not the work
            // under test. The subsequent settled topology pass sees all 60 real fake addresses.
            fixture.host.candidates = Array(candidates.prefix(50))
            for observerIndex in 0 ..< 10 {
                for lane in 0 ..< 4 {
                    let target = candidates[10 + observerIndex * 4 + lane]
                    fixture.host.laneProvenance[target.domainEndpoint] = candidates[observerIndex].sessionID
                    guard case .added = await fixture.bridge.addMonitorLink(
                        observerSessionID: candidates[observerIndex].sessionID,
                        rawTargetSessionID: target.sessionID.uuidString
                    ) else { return XCTFail("scale link failed") }
                }
            }
            fixture.host.candidates = candidates
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(fixture.host.publishedPropsByEndpoint.count, 50, "Only linked endpoints, not the 60 candidate population, are projected")
            let fullReads = fixture.host.candidateReadCount
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(fixture.host.candidateReadCount - fullReads, 2)
            let menus = Dictionary(uniqueKeysWithValues: candidates.prefix(10).map { candidate in
                (candidate.domainEndpoint, fixture.bridge.sidebarOversightSummary(for: candidate.domainEndpoint))
            })
            let reads = fixture.host.candidateReadCount
            let visits = fixture.host.boundedCandidateVisits
            for target in candidates[10 ..< 50] {
                fixture.host.snapshotOverrides[target.sessionID] = DomainAgentSessionObservationSnapshot(
                    sessionID: target.sessionID, displayName: target.displayName, providerDisplayName: "Codex CLI",
                    status: .awaitingUser, board: .empty, idleForSend: false, pendingInteractionKind: nil,
                    latestVisibleAssistantPreview: nil, visibleRowCount: 5, lastActivityAt: Date(timeIntervalSince1970: 200)
                )
                fixture.host.fireObservation(for: target.sessionID)
            }
            await fixture.bridge.test_settleTargetPublications()
            let sequence = fixture.bridge.test_sourcePublicationSequence(for: candidates[10].sessionID)
            fixture.host.fireObservation(for: candidates[10].sessionID)
            await fixture.bridge.test_settleTargetPublications()
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: candidates[10].sessionID), sequence, "Equal snapshots must not allocate sequences")
            await fixture.bridge.test_refreshStatus(sessionIDs: Set(candidates.prefix(10).map(\.sessionID)))
            XCTAssertEqual(fixture.host.candidateReadCount, reads, "No discovery at \(windowCount) windows / 40 links")
            XCTAssertLessThanOrEqual(fixture.host.boundedCandidateVisits - visits, 300, "Count underlying candidates, not just query calls")
            for observer in candidates.prefix(10) {
                let props = fixture.host.publishedPropsByEndpoint[observer.domainEndpoint]
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: observer.domainEndpoint), menus[observer.domainEndpoint] ?? nil)
                let inventory = fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint]
                XCTAssertEqual(inventory?.items.map(\.createdByYou), Array(repeating: true, count: 4))
                XCTAssertEqual(Set(inventory?.items.map(\.displayName) ?? []), Set(props?.outbound.map(\.displayName) ?? []))
                XCTAssertEqual(props?.outbound.map(\.status), Array(repeating: .awaitingUser, count: 4))
                XCTAssertEqual(passiveTransitions(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint]), Array(repeating: "idle->waiting", count: 4))
            }
            // Ambiguity introduced after authority awaits must remove the provenance claim.
            fixture.host.onUUIDCandidatesRead = { ids in
                if ids.contains(candidates[10].sessionID) {
                    fixture.host.candidates.append(candidates[10])
                }
            }
            await fixture.bridge.test_refreshStatus(sessionIDs: [candidates[0].sessionID])
            fixture.host.onUUIDCandidatesRead = nil
            XCTAssertEqual(fixture.host.candidateReadCount, reads)
            XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[candidates[0].domainEndpoint]?.items.first?.createdByYou, false)
        }
    }
}

private extension Result {
    var failure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }

    var success: Success? {
        guard case let .success(value) = self else { return nil }
        return value
    }
}
