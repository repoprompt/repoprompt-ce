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
    func testRetiredCallbackCannotSampleOrRemoveSuccessorIncludingSameEndpoint() async throws {
        for sameEndpoint in [true, false] {
            let fixture = makeFixture()
            guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
            let oldCallback = try XCTUnwrap(fixture.host.liveObservations[fixture.target.sessionID])
            let authorized = try await authorizedTarget(fixture.bridge, operation: .monitorPoll, observer: fixture.observer, target: fixture.target)
            let gate = TestReleaseFence(name: "retained originating chain")
            defer { gate.release() }
            fixture.host.duringSubagentCensus = { await gate.enterAndWait() }
            // The census retains the OLD chain across this gate. The callback must reject object
            // identity, not merely rely on weak deallocation or equality of endpoint generations.
            let census = Task { @MainActor in await fixture.bridge.refreshLaneBoardCensus(for: [authorized]) }
            guard await gate.waitUntilEntered() else { return }
            let successor = sameEndpoint ? fixture.target : makeCandidate(
                windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
                workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
                bindingTransitionGeneration: fixture.target.bindingTransitionGeneration + 1
            )
            fixture.host.candidates = [fixture.observer, successor]
            fixture.bridge.test_reinstallObservation(for: successor)
            // A missing current candidate would make an unguarded old callback remove the successor.
            fixture.host.candidates = [fixture.observer]
            let fullReads = fixture.host.candidateReadCount
            let exactReads = fixture.host.exactCandidateReadCount
            let uuidReads = fixture.host.uuidCandidateReadCount
            let samples = fixture.host.observationSnapshotCalls
            let sequence = fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID)
            oldCallback()
            XCTAssertEqual(fixture.host.candidateReadCount, fullReads)
            XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads)
            XCTAssertEqual(fixture.host.uuidCandidateReadCount, uuidReads)
            XCTAssertEqual(fixture.host.observationSnapshotCalls, samples)
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID), sequence)
            XCTAssertNotNil(fixture.host.liveObservations[successor.sessionID])
            gate.release()
            await census.value
            fixture.host.duringSubagentCensus = nil
            XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads, "An old census must not query or touch its successor either")
            fixture.host.candidates.append(successor)
            let successorSnapshots = fixture.host.observationSnapshotCalls[successor.sessionID, default: 0]
            fixture.host.fireObservation(for: successor.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            // A valid unchanged-pair publication now fans out even with nil facts. Count the actual
            // producer frame, not downstream candidate reads; stale callback/census checks above stay exact.
            XCTAssertEqual(fixture.host.observationSnapshotCalls[successor.sessionID, default: 0], successorSnapshots + 1, "The successor must retain its own observation")
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID), (sequence ?? 0) + 1)
        }
    }

    func testCensusReadCompletesWhileTheProjectionIsSuspended() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Could not establish a link") }
        await fixture.bridge.test_settleTargetPublications()
        let target = try await authorizedTarget(fixture.bridge, operation: .monitorWait, observer: fixture.observer, target: fixture.target)
        fixture.host.supplementalNeedsUser[fixture.target.sessionID] = true
        let gate = TestReleaseFence(name: "downstream presentation")
        fixture.bridge.test_afterPresentationSnapshot = { await gate.enterAndWait() }
        defer {
            fixture.bridge.test_afterPresentationSnapshot = nil
            gate.release()
        }
        let completed = expectation(description: "target publication releases the wait preflight")
        let census = Task {
            await fixture.bridge.refreshLaneBoardCensus(for: [target])
            completed.fulfill()
        }
        guard await gate.waitUntilEntered() else { return }
        await fulfillment(of: [completed], timeout: 3)
        gate.release()
        await census.value
    }

    func testCensusKnownAbsenceDoesNotRediscoverOrSample() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let target = try await authorizedTarget(fixture.bridge, operation: .monitorPoll, observer: fixture.observer, target: fixture.target)
        fixture.host.candidates = [fixture.observer]
        let fullReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount
        let samples = fixture.host.observationSnapshotCalls
        let sequence = fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID)
        await fixture.bridge.refreshLaneBoardCensus(for: [target])
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads + 1, "Known absence must not retry the exact lookup either")
        XCTAssertEqual(fixture.host.observationSnapshotCalls, samples)
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
        await fixture.bridge.test_settleProjections()
        let count = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(count, 0, "Actual current-chain absence still revokes the drifted grant")
    }

    func testLazyMenusMatchPureChoicesAndClosedRowsObserveAvailabilityWithoutProjection() async throws {
        let fixture = makeFixture()
        let third = makeCandidate(windowID: 3, displayName: "Planning")
        fixture.host.candidates.append(third)
        XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint), "No default before the first coherent catalog")
        await fixture.bridge.test_settleProjections()
        var observedCounts: [Int] = []
        let cancellable = NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)
            .sink { _ in
                observedCounts.append(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint)?.availableObserverCount ?? -1)
            }
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 1)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[third.domainEndpoint])
        XCTAssertNil(fixture.host.publishedInventoriesByEndpoint[third.domainEndpoint])
        let reads = fixture.host.candidateReadCount
        var menuResolutions = 0
        var endpointResolutions = 0
        let row = AgentSessionRow(
            title: "Third", isActive: false, isPinned: false, isMCPControlled: false, runState: .idle,
            threadDepth: 0, onSelectionGesture: { _ in .ignored }, onSelect: {}, onTogglePin: {},
            onDelete: {}, onRename: { _ in },
            sidebarOversightSummary: fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint),
            sidebarOversightTargetEndpoint: third.domainEndpoint,
            resolveSidebarOversightMenu: { menuResolutions += 1
                return fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint)
            },
            resolveSidebarOversightTargetEndpoint: {
                endpointResolutions += 1
                return third.domainEndpoint
            },
            sessionIDCopyAction: .init(sessionID: third.sessionID, clipboardWriter: { _ in })
        )
        _ = row.body
        XCTAssertEqual(endpointResolutions, 0, "Rendering must not observe live session ownership")
        XCTAssertEqual(menuResolutions, 0, "Rendering may not materialize choices")
        XCTAssertEqual(fixture.host.candidateReadCount, reads, "Summary must not discover all chats")
        for candidate in fixture.host.candidates {
            let inputs = await fixture.authority.projectionInputs(forEndpoint: candidate.domainEndpoint)
            let expected = AgentSidebarOversightMenuProjection.make(target: candidate, inputs: inputs, candidates: fixture.host.candidates)
            let opened = fixture.bridge.sidebarOversightMenu(for: candidate.domainEndpoint)
            XCTAssertEqual(opened, expected)
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: candidate.domainEndpoint)?.availableObserverCount, opened?.availableObservers.count)
            let actualNative = try NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(XCTUnwrap(opened), busyKeys: [], actions: .init()))
            let expectedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(expected, busyKeys: [], actions: .init()))
            func nativeSignature(_ menu: NSMenu) -> [String] {
                menu.items.flatMap { item in
                    ["\(item.title)|\(item.isEnabled)|\(item.state.rawValue)|\(item.accessibilityLabel() ?? "")|\(item.accessibilityValue() ?? "")|\(item.accessibilityHelp() ?? "")"]
                        + (item.submenu.map(nativeSignature) ?? [])
                }
            }
            XCTAssertEqual(nativeSignature(actualNative), nativeSignature(expectedNative), "Mark/hover/context use this same native builder")
        }
        // Continuity diagnostics must not turn fresh, explicitly approved menu choices into a veto.
        let openedObserver = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.observer.domainEndpoint))
        let blocked = AgentSessionOversightPersistencePresentation(availability: .blocked("Persistence blocked"))
        let displayed = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID, published: nil,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring, persistence: blocked
        )
        let overlaid = openedObserver.withObserverIneligibleReason(displayed.canAddReason)
        XCTAssertEqual(overlaid.availableTargets, openedObserver.availableTargets)
        let blockedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(overlaid, busyKeys: [], actions: .init()))
        let blockedChoices = try XCTUnwrap(blockedNative.items.first { $0.title == AgentOversightUICopy.overseeNewTitle })
        let submenu = try XCTUnwrap(blockedChoices.submenu)
        XCTAssertNil(blocked.addBlockerMessage)
        let unblockedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(openedObserver, busyKeys: [], actions: .init()))
        let unblockedChoices = try XCTUnwrap(unblockedNative.items.first { $0.title == AgentOversightUICopy.overseeNewTitle }?.submenu)
        XCTAssertEqual(submenu.items.map(\.title), unblockedChoices.items.map(\.title))
        XCTAssertEqual(submenu.items.map(\.isEnabled), unblockedChoices.items.map(\.isEnabled))
        XCTAssertEqual(blockedChoices.accessibilityValue() as? String, AgentOversightUICopy.overseeMenuAccessibilityValue(overseeingCount: overlaid.linkedTargets.count, availableCount: overlaid.availableTargets.count))
        let tracked = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        let trackedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(tracked, busyKeys: [], actions: .init()))
        let trackedTitles = trackedNative.items.map(\.title)
        let renamed = makeCandidate(
            windowID: fixture.observer.windowID, sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID, tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            displayName: "Renamed", locationLabel: "another/worktree"
        )
        fixture.host.candidates = [renamed, fixture.target, third]
        let fresh = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        XCTAssertEqual(fresh.availableObservers.first?.displayName, "Renamed")
        XCTAssertNotEqual(fresh, tracked, "The next opening is fresh, while a tracked root stays immutable")
        XCTAssertEqual(trackedNative.items.map(\.title), trackedTitles)
        let loading = makeCandidate(
            windowID: renamed.windowID, sessionID: renamed.sessionID,
            workspaceID: renamed.workspaceID, tabID: renamed.tabID,
            persistentBindingGeneration: renamed.persistentBindingGeneration,
            bindingTransitionGeneration: renamed.bindingTransitionGeneration,
            hasLoadedPersistedState: false, displayName: renamed.resolvedDisplayName,
            locationLabel: renamed.locationLabel
        )
        fixture.host.candidates = [loading, fixture.target, third]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 0, "An active but ineligible observer invalidates closed rows")
        fixture.host.candidates = [renamed, fixture.target, third]
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 0, "Final outbound removal invalidates closed rows")
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[third.domainEndpoint])
        withExtendedLifetime(cancellable) {}
        // A catalog belongs to its attached host, including across an in-flight authority hop.
        let replacementHost = FakeEndpointHost()
        replacementHost.candidates = [renamed, fixture.target, third]
        fixture.bridge.test_afterPresentationSnapshot = {
            fixture.bridge.test_afterPresentationSnapshot = nil
            fixture.bridge.attach(host: replacementHost)
            XCTAssertNil(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
            XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint))
        }
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        await fixture.bridge.test_settleProjections() // The old-host transaction is rejected.
        await fixture.bridge.test_settleProjections() // Join the replacement host's serialized pass.
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertNotNil(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        XCTAssertNil(replacementHost.publishedInventoriesByEndpoint[third.domainEndpoint])
    }

    func testRefreshAbandonsPublicationsWhenFrozenAfterStatusCollection() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        let gate = TestReleaseFence(name: "status collection completed")
        defer { gate.release() }
        fixture.bridge.test_afterMonitorProjection = { await gate.enterAndWait() }
        let refresh = Task { @MainActor in
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        }
        guard await gate.waitUntilEntered() else { return }
        fixture.bridge.freezeForTermination()
        let props = fixture.host.publishedPropsByEndpoint
        let inventories = fixture.host.publishedInventoriesByEndpoint
        let passive = fixture.host.publishedPassiveNoticesByEndpoint
        gate.release()
        await refresh.value
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint, props)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventories)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint, passive)
        XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: fixture.observer.domainEndpoint))
    }

    func testSparseCatalogClearsEvictedNoticesAndSerializedEqualRevisionDismissal() async throws {
        let fixture = makeFixture()
        let observers = (0 ..< 34).map { makeCandidate(windowID: 1, displayName: "Observer \($0)") }
        let targets = (0 ..< 34).map { makeCandidate(windowID: 2, displayName: "Target \($0)") }
        let survivingTarget = makeCandidate(windowID: 3, displayName: "Surviving target")
        let survivingObserver = makeCandidate(windowID: 4, displayName: "Surviving observer")
        fixture.host.candidates = observers + targets + [survivingTarget, survivingObserver]
        guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: observers[0].domainEndpoint, targetEndpoint: survivingTarget.domainEndpoint),
              case .added = await fixture.bridge.addMonitorLink(observerEndpoint: survivingObserver.domainEndpoint, targetEndpoint: targets[0].domainEndpoint)
        else { return XCTFail("surviving links setup failed") }
        for index in observers.indices {
            guard case let .added(linkID, _) = await fixture.bridge.addMonitorLink(observerEndpoint: observers[index].domainEndpoint, targetEndpoint: targets[index].domainEndpoint) else { return XCTFail("setup add failed") }
            let inventory = await fixture.authority.links(forObserverEndpoint: observers[index].domainEndpoint)
            let item = try XCTUnwrap(inventory.items.first { $0.linkID == linkID })
            await fixture.bridge.revokeLink(linkID: linkID, generation: item.generation)
        }
        let outboundOwner = observers[0].domainEndpoint
        let inboundOwner = targets[0].domainEndpoint
        let outboundInputs = await fixture.authority.projectionInputs(forEndpoint: outboundOwner)
        let inboundInputs = await fixture.authority.projectionInputs(forEndpoint: inboundOwner)
        XCTAssertEqual(outboundInputs.notices, [])
        XCTAssertEqual(inboundInputs.notices, [])
        let outboundProps = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[outboundOwner])
        let inboundProps = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[inboundOwner])
        XCTAssertEqual(outboundProps.recentNotices, [], "Eviction clears notices even while outbound membership retains the owner")
        XCTAssertEqual(inboundProps.recentNotices, [], "Inbound-only retained owners need the same clear")
        XCTAssertEqual(outboundProps.outbound.map(\.targetEndpoint), [survivingTarget.domainEndpoint])
        XCTAssertEqual(outboundProps.inbound, [])
        XCTAssertEqual(inboundProps.outbound, [])
        XCTAssertEqual(inboundProps.inbound.map(\.observerEndpoint), [survivingObserver.domainEndpoint])
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[outboundOwner], AgentSessionLinkPromptInventory(outboundInputs.outbound), "Surviving authoritative inventory and revision remain intact")
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[inboundOwner], AgentSessionLinkPromptInventory(inboundInputs.outbound))
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint[observers[1].domainEndpoint]?.recentNotices, [], "An unlinked evicted bucket still receives its final empty props")
        let endpoint = try XCTUnwrap(targets.last?.domainEndpoint)
        let revision = await fixture.authority.snapshot().authorityRevision
        fixture.bridge.test_afterPresentationSnapshot = {
            fixture.bridge.test_afterPresentationSnapshot = nil
            await fixture.authority.clearRecentRevocationNotices(forEndpoint: endpoint)
            fixture.bridge.test_enqueueProjectionRefresh(sessionIDs: [endpoint.sessionID])
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
        let finalRevision = await fixture.authority.snapshot().authorityRevision
        XCTAssertEqual(finalRevision, revision, "Dismissal has no authority revision bump")
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint[endpoint]?.recentNotices, [])
        let input = await fixture.authority.projectionInputs(forEndpoint: endpoint)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[endpoint]?.linkSetRevision, input.outbound.linkSetRevision, "Final clear uses authority inventories, never UI defaults")
    }

    func testFullProjectionRefreshReadsCandidatesIndependentlyOfOpenChatCount() async {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.candidates += (0 ..< 200).map { makeCandidate(windowID: 3 + $0 % 3, displayName: "Chat \($0)") }
        let readsBefore = fixture.host.candidateReadCount
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        XCTAssertLessThan(
            fixture.host.candidateReadCount - readsBefore,
            50,
            "A full refresh must not re-read every candidate once per candidate"
        )
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[fixture.observer.domainEndpoint]?.items.first?.createdByYou, true)

        let duplicate = makeCandidate(windowID: 6, sessionID: fixture.target.sessionID, displayName: "Duplicate target")
        fixture.host.onUUIDCandidatesRead = { ids in
            // The fresh census runs after this observer's final authority hop.
            if ids.contains(fixture.target.sessionID) {
                fixture.host.candidates.append(duplicate)
            }
        }
        await fixture.bridge.test_settleProjections()
        fixture.host.onUUIDCandidatesRead = nil
        XCTAssertEqual(
            fixture.host.publishedInventoriesByEndpoint[fixture.observer.domainEndpoint]?.items.first?.createdByYou,
            false,
            "Pass-local presentation indexes must not supply pre-hop UUID uniqueness to prompt provenance"
        )
    }

    func testRevokeClearsBothProjectionsAndLeavesEndpointRelativeNotices() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertTrue(observerProps.outbound.isEmpty)
        XCTAssertTrue(targetProps.inbound.isEmpty)
        XCTAssertEqual(observerProps.recentNotices.first?.message, "Oversight of Build API ended: the relationship was unlinked.")
        XCTAssertEqual(
            targetProps.recentNotices.first?.message,
            "Planning no longer oversees this session: the relationship was unlinked."
        )
        let observed10 = await pollState(fixture)
        XCTAssertNil(observed10)
    }

    func testRevokedGenerationNeverResurrects() async {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)

        // A second revoke of the same generation is a no-op, and re-adding mints a new link.
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        guard case let .added(newLinkID, _) = await addLink(fixture) else { return XCTFail("re-add failed") }
        XCTAssertNotEqual(newLinkID, linkID)
        let observed11 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed11, 1)
    }

    // MARK: - Lifecycle invalidation

    func testWindowCloseRevokesLinksAndTearsDownObservation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        fixture.host.candidates = [fixture.observer]
        await fixture.bridge.invalidateWindow(fixture.target.windowID, reason: .windowClosed)

        let observed12 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed12, 0)
        let observed13 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed13, 0)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testWorkspaceSwitchRevokesOnlyThatWindowsLinks() async {
        let fixture = makeFixture()
        let thirdObserver = makeCandidate(
            windowID: 3,
            workspaceID: fixture.target.workspaceID,
            displayName: "Docs"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, thirdObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: thirdObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        // Window 1 switches away; window 3 stays on the same workspace and keeps its link.
        await fixture.bridge.invalidateWorkspace(
            fixture.observer.workspaceID,
            windowID: fixture.observer.windowID,
            reason: .workspaceSwitched
        )

        let observed14 = await pollState(fixture)
        XCTAssertNil(observed14)
        let observed15 = await pollState(fixture, observer: thirdObserver)
        XCTAssertNotNil(observed15)
    }

    func testSessionDeletionRevokesEveryIncarnation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.candidates = [fixture.observer]
        await fixture.bridge.invalidateSession(fixture.target.sessionID, reason: .sessionDeleted)
        let observed16 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed16, 0)
    }

    func testLazySweepRevokesEndpointsThatDisappearedWithoutAnEagerHook() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // No lifecycle hook fires: the observer's window simply stops reporting the endpoint.
        fixture.host.candidates = [fixture.target]
        await fixture.bridge.revalidateLiveEndpoints()

        let observed17 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed17, 0)
        let observed18 = await pollState(fixture)
        XCTAssertNil(observed18)
    }

    // MARK: - Incarnation-scoped teardown (audit issue 3)

    func testSweepingAStaleIncarnationNeverTearsDownTheNewerChainForTheSameSessionUUID() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let staleTargetEndpoint = fixture.target.domainEndpoint

        // The target rebinds in place: same session UUID, new incarnation E2. The observer re-adds,
        // so E2 owns a live chain while E1 is still remembered.
        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration &+ 1,
            displayName: "Build API"
        )
        fixture.host.candidates = [fixture.observer, rebound]
        await fixture.bridge.invalidate(endpoint: staleTargetEndpoint, reason: .targetIdentityDrift)
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }
        XCTAssertNotNil(fixture.host.liveObservations[fixture.target.sessionID])

        // A later sweep must not act on E1 at all: it was pruned on revocation, and teardown is
        // incarnation-scoped even if it had not been.
        await fixture.bridge.revalidateLiveEndpoints()

        XCTAssertNotNil(
            fixture.host.liveObservations[fixture.target.sessionID],
            "stale incarnation tore down the live chain for the same session UUID"
        )
        let state = await pollState(fixture)
        XCTAssertNotNil(state, "live link revoked by a stale incarnation sweep")
    }

    // MARK: - Snapshot dedupe (audit issue 4)

    func testIdenticalRepublicationsDoNotAdvanceChangeSequence() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)

        // Simulates the replay burst every new `@Published` subscription emits: many wakes, no state
        // change. None of them may advance `change_sequence` or wake a parked waiter.
        for _ in 0 ..< 5 {
            fixture.host.fireObservation(for: fixture.target.sessionID)
        }
        await fixture.bridge.test_settleProjections()

        let rawAfter = await pollState(fixture)
        let after = try XCTUnwrap(rawAfter)
        XCTAssertEqual(after.changeSequence, seeded.changeSequence)

        // A real change still gets through.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawChanged = await pollState(fixture)
        let changed = try XCTUnwrap(rawChanged)
        XCTAssertEqual(changed.snapshot.status, .running)
        XCTAssertGreaterThan(changed.changeSequence, seeded.changeSequence)
    }

    // MARK: - Observer-side binding changes (audit issue 2)

    func testLinklessPillEndpointCanCreateFirstExactLink() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        let props = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID,
            published: nil,
            currentEndpoint: fixture.observer.domainEndpoint,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring
        )
        XCTAssertTrue(props.canAdd)
        XCTAssertFalse(props.isOverseer)
        let outcome = try await fixture.bridge.addMonitorLink(
            observerEndpoint: XCTUnwrap(props.endpoint),
            targetEndpoint: fixture.target.domainEndpoint
        )
        guard case .added = outcome else { return XCTFail("First exact Add failed: \(outcome)") }
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 1)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID
        )))
    }

    func testAddIsSavedAfterRetryableWriterBusyDefersTheFirstCommit() async throws {
        let fixture = makeFixture()
        let gate = OneShotContinuityWriterBusy()
        let directory = try installLaneIntentStore(fixture, beforeCommit: { try gate.beforeCommit() })
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(gate.didFire, "The first commit must have met bounded store admission contention")
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID
        )), "A retryable writerBusy defers the save to the store's own retry; it does not lose the intent")
    }

    func testLinklessPillEndpointCapturedBeforeConsentRejectsSameSessionRebind() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        let captured = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID,
            published: nil,
            currentEndpoint: fixture.observer.domainEndpoint,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring
        )
        // Model a consent dialog remaining open while the same UUID gets a new incarnation.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID()
        )
        fixture.host.candidates = [rebound, fixture.target]
        let outcome = try await fixture.bridge.addMonitorLink(
            observerEndpoint: XCTUnwrap(captured.endpoint),
            targetEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertEqual(outcome, .rejected(message: AgentSessionLinkResolveFailure.rebinding.uiMessage))
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.isEmpty, "Stale consent must not leave a durable intent")
    }

    func testObserverRebindRevokesItsOutboundLink() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // The observer tab stays alive but rebinds to a different session: `sessions.didSet` sees no
        // removal, so only the binding seam can catch this.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let state = await pollState(fixture)
        XCTAssertNil(state)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.observedTargetCount, 0)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testObserverBindingGenerationChangeAloneRevokes() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Same session UUID, new persistent binding generation: a different incarnation that must not
        // inherit the grant.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID(),
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let state = await pollState(fixture)
        XCTAssertNil(state)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testBindingChangeInOneWindowLeavesAnotherWindowsLinkToTheSameTargetIntact() async {
        let fixture = makeFixture()
        let otherObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, otherObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: otherObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        let reboundObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            displayName: "Planning"
        )
        fixture.host.candidates = [reboundObserver, fixture.target, otherObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let revoked = await pollState(fixture)
        XCTAssertNil(revoked)
        let survivor = await pollState(fixture, observer: otherObserver)
        XCTAssertNotNil(survivor, "an unrelated window's link was revoked by a binding change")
        // The target's observation must survive because an inbound link remains.
        XCTAssertNotNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testBindingInvalidationChecksOnlyMatchingKnownEndpoints() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let catalogReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount

        await fixture.bridge.invalidateBinding(windowID: 99, tabID: UUID())
        XCTAssertEqual(fixture.host.candidateReadCount, catalogReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads)

        await fixture.bridge.invalidateBinding(windowID: fixture.observer.windowID, tabID: fixture.observer.tabID)
        XCTAssertEqual(fixture.host.candidateReadCount, catalogReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads + 1)
        let state = await pollState(fixture)
        XCTAssertNotNil(state)
    }

    // MARK: - Observer rejection messages (audit issue 6)

    func testObserverLifecycleReasonsStaySpecificWhileRoleDenialStaysGeneric() async {
        let loading = makeFixture()
        loading.host.candidates = [
            makeCandidate(
                windowID: loading.observer.windowID,
                sessionID: loading.observer.sessionID,
                workspaceID: loading.observer.workspaceID,
                tabID: loading.observer.tabID,
                persistentBindingGeneration: loading.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: loading.observer.bindingTransitionGeneration,
                hasLoadedPersistedState: false
            ),
            loading.target
        ]
        let loadingOutcome = await addLink(loading)
        XCTAssertEqual(loadingOutcome, .rejected(message: AgentSessionLinkResolveFailure.loading.uiMessage))

        let rebinding = makeFixture()
        rebinding.host.candidates = [
            makeCandidate(
                windowID: rebinding.observer.windowID,
                sessionID: rebinding.observer.sessionID,
                workspaceID: rebinding.observer.workspaceID,
                tabID: rebinding.observer.tabID,
                persistentBindingGeneration: rebinding.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: rebinding.observer.bindingTransitionGeneration,
                bindingTransitionInProgress: true
            ),
            rebinding.target
        ]
        let rebindingOutcome = await addLink(rebinding)
        XCTAssertEqual(rebindingOutcome, .rejected(message: AgentSessionLinkResolveFailure.rebinding.uiMessage))

        // A child observer must not learn *why* it was refused beyond the generic role sentence.
        let child = makeFixture()
        child.host.candidates = [
            makeCandidate(
                windowID: child.observer.windowID,
                sessionID: child.observer.sessionID,
                workspaceID: child.observer.workspaceID,
                tabID: child.observer.tabID,
                persistentBindingGeneration: child.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: child.observer.bindingTransitionGeneration,
                isTopLevel: false
            ),
            child.target
        ]
        let childOutcome = await addLink(child)
        XCTAssertEqual(childOutcome, .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason))

        // An observer with no live binding at all is indistinguishable from a role denial.
        let absent = makeFixture()
        absent.host.candidates = [absent.target]
        let absentOutcome = await addLink(absent)
        XCTAssertEqual(absentOutcome, .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason))
    }

    // MARK: - Preview

    func testResolvePreviewDoesNotGrantAnything() async {
        let fixture = makeFixture()
        let preview = fixture.bridge.resolvePreview(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString,
            existingOutboundTargetIDs: []
        )
        guard case let .success(resolved) = preview else { return XCTFail("preview failed") }
        XCTAssertEqual(resolved.displayName, "Build API")
        XCTAssertEqual(resolved.status, .idle)
        XCTAssertEqual(resolved.fullID, fixture.target.sessionID.uuidString)

        // Knowing and resolving a UUID is never authority.
        let observed19 = await pollState(fixture)
        XCTAssertNil(observed19)
        let observed20 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed20, 0)
    }

    func testPreviewReportsSelfAndDuplicateBeforeResolution() {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: fixture.observer.sessionID.uuidString,
                existingOutboundTargetIDs: []
            ).failure,
            .selfMonitor
        )
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: fixture.target.sessionID.uuidString,
                existingOutboundTargetIDs: [fixture.target.sessionID]
            ).failure,
            .alreadyMonitoring
        )
    }

    func testPreviewReportsUnavailableStatusForAnUnresolvableTarget() {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: UUID().uuidString,
                existingOutboundTargetIDs: []
            ).failure,
            .notFound
        )
    }

    // MARK: - Status projection cost

    func testMonitorRowStatusUsesTheNarrowProjectionAndNeverTheFullSnapshot() async {
        let fixture = makeFixture()
        // Three outbound rows: the old path built one full snapshot per row per refresh.
        let extraTargets = (0 ..< 2).map { makeCandidate(windowID: 10 + $0, displayName: "Target \($0)") }
        fixture.host.candidates.append(contentsOf: extraTargets)
        _ = await addLink(fixture)
        for target in extraTargets {
            _ = await fixture.bridge.addMonitorLink(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: target.sessionID.uuidString
            )
        }
        await fixture.bridge.test_settleProjections()

        let observer = fixture.observer.sessionID
        XCTAssertEqual(fixture.host.publishedProps[observer]?.outbound.count, 3)

        let snapshotsBefore = fixture.host.observationSnapshotCalls
        let statusBefore = fixture.host.statusProjectionCalls[fixture.target.sessionID] ?? 0

        await fixture.bridge.revalidateLiveEndpoints()

        // Row *rendering* still reads only the narrow projection. The authoritative pass does build
        // one observation snapshot per outbound target, because the lane sample carries the redacted
        // preview and send readiness the row knows nothing about — but it must never build more than
        // one per target per pass, and the presentation-only repaint below builds none.
        let snapshotDelta = fixture.host.observationSnapshotCalls.reduce(into: 0) { total, entry in
            total += entry.value - (snapshotsBefore[entry.key] ?? 0)
        }
        XCTAssertLessThanOrEqual(
            snapshotDelta,
            3,
            "one observation snapshot per outbound target per authoritative pass, and no more"
        )
        XCTAssertGreaterThan(
            fixture.host.statusProjectionCalls[fixture.target.sessionID] ?? 0,
            statusBefore,
            "Oversee rows must read status through the narrow projection"
        )
    }

    func testTargetPublicationStillUsesTheFullRedactedSnapshot() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let before = fixture.host.observationSnapshotCalls[fixture.target.sessionID] ?? 0

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "streaming",
            visibleRowCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        // The agent-facing path is unchanged: `poll` still receives the redacted preview.
        XCTAssertGreaterThan(fixture.host.observationSnapshotCalls[fixture.target.sessionID] ?? 0, before)
        let state = await pollState(fixture)
        XCTAssertEqual(state?.snapshot.latestVisibleAssistantPreview, "streaming")
        XCTAssertEqual(state?.snapshot.status, .running)
    }

    func testObserverCapturedByExternalMCPControlLosesItsGrantAtOperationTime() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        var authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(authorized.success)

        replaceObserver(fixture, isMCPControlled: true)

        authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        // Atomically revoked, not merely denied: a later retry must not find the grant intact.
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testRoleDeniedObserverLosesItsGrantAtOperationTime() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        replaceObserver(fixture, roleAllowsOutboundMonitoring: false)

        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorRead,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testDisqualifiedObserverIncarnationDoesNotRevokeLiveSiblingGrants() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else {
            return XCTFail("first exact observer link was not created")
        }
        let siblingObserver = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning sibling"
        )
        let siblingTarget = makeCandidate(windowID: 4, displayName: "Sibling target")
        fixture.host.candidates.append(contentsOf: [siblingObserver, siblingTarget])
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: siblingObserver.domainEndpoint,
            targetEndpoint: siblingTarget.domainEndpoint
        ) else {
            return XCTFail("sibling exact observer link was not created")
        }

        let disqualified = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        fixture.host.candidates = fixture.host.candidates.map {
            $0.domainEndpoint == fixture.observer.domainEndpoint ? disqualified : $0
        }

        let denied = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(denied.failure, .denied)
        let disqualifiedInventory = await fixture.authority.links(
            forObserverEndpoint: fixture.observer.domainEndpoint
        )
        let siblingInventory = await fixture.authority.links(
            forObserverEndpoint: siblingObserver.domainEndpoint
        )
        XCTAssertTrue(disqualifiedInventory.isEmpty)
        XCTAssertEqual(
            siblingInventory.items.map(\.targetSessionID),
            [siblingTarget.sessionID],
            "one disqualified incarnation must not revoke another exact incarnation's grants"
        )
    }

    func testTargetlessListIsAlsoReCheckedAgainstObserverCapability() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let granted = await fixture.bridge.inventory(forObserverEndpoint: fixture.observer.domainEndpoint)
        XCTAssertNotNil(granted.success)

        replaceObserver(fixture, isMCPOriginated: true)

        // `list` presents no per-target proof, so it needs its own re-check or it stays callable.
        let denied = await fixture.bridge.inventory(forObserverEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(denied.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testMomentaryObserverStateDeniesButKeepsTheGrant() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        replaceObserver(fixture, bindingTransitionInProgress: true)

        let denied = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(denied.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertFalse(outbound.isEmpty, "A rebinding observer must not lose a healthy link")

        // Settling restores access without re-adding.
        replaceObserver(fixture)
        let restored = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(restored.success)
    }

    func testLosingOutboundCapabilityKeepsTheSessionMonitorableByOthers() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)

        // A third session monitors our observer. Being observed requires no outbound eligibility.
        let watcher = makeCandidate(windowID: 3, displayName: "Watcher")
        fixture.host.candidates.append(watcher)
        let inboundAdd = await fixture.bridge.addMonitorLink(
            observerSessionID: watcher.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        guard case .added = inboundAdd else {
            return XCTFail("Expected the watcher link to be created, got \(inboundAdd)")
        }

        replaceObserver(fixture, isMCPControlled: true)
        _ = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )

        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty, "Outbound oversight must end")
        let inbound = await fixture.authority.links(forTarget: fixture.observer.sessionID)
        XCTAssertEqual(
            inbound.items.map(\.observerSessionID),
            [watcher.sessionID],
            "Losing the ability to oversee must not stop the session from being overseen"
        )
    }

    /// The observer's live candidate supplies identity and the badge name — and nothing else.
    ///
    /// The user's exact direct grant is the delegation, so a send carries no proof about what started
    /// the caller's own turn. What must still hold is that every delivery is structurally attributed
    /// to the exact granted incarnation, which is what stops an observer from speaking anonymously.
    func testSendPassesObserverIdentityAndNameToTheTargetTransactionWithNoCallerTurnProof() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1"
        )

        guard case .receipt = outcome else {
            return XCTFail("A grant-authorized send into an idle target must deliver: \(outcome)")
        }
        let request = try XCTUnwrap(fixture.host.sendRequests.first?.request)
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.observerDisplayName, "Planning")
        XCTAssertEqual(request.message, "ship it")
        XCTAssertEqual(request.attribution.sourceSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.attribution.linkID, target.lease.linkID)
    }

    func testInFlightSendUsesItsValidatedHostAcrossAttachmentRefresh() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        fixture.host.readsLivenessAfterCommit = true
        let replacement = FakeEndpointHost()
        replacement.targetWindowIsClosing = true
        fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
            bridge.attach(host: replacement)
        }

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "continue",
            idempotencyKey: "host-refresh"
        )

        guard case .receipt = outcome else {
            return XCTFail("An unchanged exact endpoint must survive host attachment refresh: \(outcome)")
        }
        XCTAssertEqual(fixture.host.sendLivenessReadings.count, 2)
        XCTAssertTrue(fixture.host.sendLivenessReadings.allSatisfy(\.permitsDelivery))
    }

    func testActivityWriteFailureDoesNotAffectAcceptedSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("link-activity.sqlite")
        let recorder = AgentSessionLinkActivityRecorder(databaseURL: url, interval: .seconds(1))
        let fixture = makeFixture()
        fixture.bridge.installActivityRecorder(recorder)
        _ = await addLink(fixture)
        let itemID = UUID()
        fixture.host.sendOutcome = .delivered(.init(
            targetItemID: itemID,
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))
        let resolved = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolved)
        guard case let .receipt(delivery) = await fixture.bridge.send(
            target: target, message: "ship it", idempotencyKey: "recorder-first", workflowReference: nil
        ) else { return XCTFail("Expected the target's delivery receipt") }
        XCTAssertEqual(delivery.targetItemID, itemID.uuidString)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let scheduled = await recorder.scheduled
            if FileManager.default.fileExists(atPath: url.path), !scheduled { break }
            guard ContinuousClock.now < deadline else { return XCTFail("Accepted send did not flush activity") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let db = try SessionCatalogDatabase(url: url)
        let bindings: [SessionCatalogDatabase.Binding] = [.text(target.lease.linkID.uuidString)]
        let timestampQuery = "SELECT cast(last_instruction_at AS INTEGER) FROM link_activity WHERE link_id = ?"
        XCTAssertEqual(try db.integer(timestampQuery, bindings), 2000)
        try db.execute("BEGIN IMMEDIATE")
        defer { try? db.execute("ROLLBACK") }
        fixture.host.sendOutcome = .delivered(.init(
            targetItemID: UUID(),
            acceptedAt: Date(timeIntervalSince1970: 3000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))
        guard case let .receipt(second) = await fixture.bridge.send(
            target: target, message: "continue", idempotencyKey: "recorder-locked", workflowReference: nil
        ) else { return XCTFail("The target must deliver even when activity cannot be written") }
        XCTAssertEqual(second.acceptedAt.timeIntervalSince1970, 3000)
        let flushDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !recorder.hasBufferedActivity(for: target.lease.activityLink) {
            guard ContinuousClock.now < flushDeadline else { return XCTFail("Accepted send did not enqueue activity") }
            try await Task.sleep(for: .milliseconds(10))
        }
        while await recorder.scheduled {
            guard ContinuousClock.now < flushDeadline else { return XCTFail("Recorder failed to settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try db.integer(timestampQuery, bindings), 2000)
        XCTAssertEqual(fixture.host.sendRequests.count, 2)
    }

    func testDeliveredSendRetainsAStableReceiptAndReplaysItForADuplicateRetry() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let itemID = UUID()
        fixture.host.sendOutcome = .delivered(AgentSessionLinkSendDelivery(
            targetItemID: itemID,
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(first) = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected a delivery receipt") }
        XCTAssertEqual(first.targetItemID, itemID.uuidString)
        XCTAssertEqual(first.deliveryState, .runStarted)
        XCTAssertFalse(first.duplicate)

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case let .receipt(replay) = await fixture.bridge.send(
            target: retryTarget,
            message: "ship it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, first.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A duplicate retry must never reach the target transaction again"
        )
    }

    func testSetModelValidatesOriginalLeaseInsideHostHopWithoutCandidateSweep() async throws {
        for revokeBeforeFence in [true, false] {
            let fixture = makeFixture()
            _ = await addLink(fixture)
            let resolved = await fixture.bridge.authorizeTarget(
                operation: .monitorSetModel, observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            let target = try XCTUnwrap(resolved.success)
            let referenceValue = await linkReference(fixture)
            let reference = try XCTUnwrap(referenceValue)
            let revoke: () async -> Void = {
                _ = await fixture.authority.revoke(linkID: reference.linkID, generation: reference.generation, reason: .userRequested)
            }
            if revokeBeforeFence {
                fixture.host.beforeModelFence = revoke
            } else {
                fixture.host.afterModelFence = revoke
            }
            let reads = fixture.host.candidateReadCount
            let result = await fixture.bridge.setModel(target: target, modelID: "claudeCode:test")
            if revokeBeforeFence {
                guard case .blocked(.linkRevoked) = result else { return XCTFail("Original lease must fail at final host hop") }
            } else {
                guard case .accepted = result else { return XCTFail("Already-authorized synchronous commit must settle") }
            }
            XCTAssertEqual(fixture.host.modelMutationCount, revokeBeforeFence ? 0 : 1)
            XCTAssertEqual(fixture.host.candidateReadCount, reads, "set_model must use exact memory lookups, not sweep endpoints")
        }
    }

    func testSetModelPostFenceEndpointReplacementCannotMutate() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolved = await fixture.bridge.authorizeTarget(
            operation: .monitorSetModel, observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(resolved.success)
        fixture.host.afterModelFence = { fixture.host.candidates.removeAll { $0.sessionID == fixture.target.sessionID } }
        guard case .blocked(.endpointInvalidated) = await fixture.bridge.setModel(target: target, modelID: "claudeCode:test") else {
            return XCTFail("Endpoint lost during the final hop must fail closed")
        }
        XCTAssertEqual(fixture.host.modelMutationCount, 0)
    }

    func testCompactionIsAuthorizedByTheSendGrantAndCarriesExactObserverAttribution() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.compactOutcome = delivered()

        let resolved = await authorizedCompactTarget(fixture)
        let target = try XCTUnwrap(resolved, "the send_when_idle grant authorizes compact")
        XCTAssertEqual(target.lease.capability, .sendWhenIdle)
        guard case .receipt = await fixture.bridge.compact(target: target, idempotencyKey: "compact-1") else {
            return XCTFail("Expected an accepted compaction receipt")
        }
        let request = try XCTUnwrap(fixture.host.compactRequests.first?.1)
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.observerDisplayName, "Planning")
        XCTAssertEqual(request.attribution.linkID, target.lease.linkID)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty, "A compaction is never routed as a message")
    }

    func testCompactionRetriesReplayTheReceiptAndSendKeysNeverDoubleAsCompactKeys() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.compactOutcome = delivered()
        fixture.host.sendOutcome = delivered()

        let first = await authorizedCompactTarget(fixture)
        guard case let .receipt(receipt) = try await fixture.bridge.compact(
            target: XCTUnwrap(first),
            idempotencyKey: "compact-1"
        ) else { return XCTFail("Expected a receipt") }
        let retry = await authorizedCompactTarget(fixture)
        guard case let .receipt(replay) = try await fixture.bridge.compact(
            target: XCTUnwrap(retry),
            idempotencyKey: "compact-1"
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, receipt.targetItemID)
        XCTAssertEqual(fixture.host.compactRequests.count, 1, "A duplicate retry never reaches the target again")

        let sendTarget = await authorizedSendTarget(fixture)
        _ = try await fixture.bridge.send(target: XCTUnwrap(sendTarget), message: "hello", idempotencyKey: "shared-key")
        let compactTarget = await authorizedCompactTarget(fixture)
        let conflict = try await fixture.bridge.compact(target: XCTUnwrap(compactTarget), idempotencyKey: "shared-key")
        XCTAssertEqual(conflict, .rejected(.idempotencyConflict))
        XCTAssertEqual(fixture.host.compactRequests.count, 1)
    }

    func testSameKeyWithDifferentTextConflictsAndDeliversNothing() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        _ = await fixture.bridge.send(target: target, message: "first", idempotencyKey: "key-1")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let conflict = await fixture.bridge.send(
            target: retryTarget,
            message: "second",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(conflict, .rejected(.idempotencyConflict))
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A conflicting key must deliver neither the new nor the old payload"
        )
    }

    func testIntentionallyRepeatedMessageIsDeliverableUnderANewKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        for key in ["key-1", "key-2"] {
            let resolvedTarget = await authorizedSendTarget(fixture)
            let target = try XCTUnwrap(resolvedTarget)
            guard case .receipt = await fixture.bridge.send(
                target: target,
                message: "status?",
                idempotencyKey: key
            ) else { return XCTFail("Expected \(key) to deliver") }
        }
        XCTAssertEqual(fixture.host.sendRequests.count, 2)
    }

    /// Revocation that wins the commit fence must leave the target untouched. The fake host runs the
    /// real fence, so this exercises the same ordering production uses.
    func testManualRevocationBeforeTheCommitFenceCancelsWithoutMutatingTheTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        fixture.host.sendOutcome = delivered()
        fixture.host.invokesSendCommit = true
        // Revoke inside the reservation-to-commit window: the fence, not the pre-reservation lease
        // check, has to be what refuses.
        fixture.host.beforeSendCommit = { [authority = fixture.authority] in
            _ = await authority.revoke(
                linkID: reference.linkID,
                generation: reference.generation,
                reason: .userRequested
            )
        }

        let outcome = await fixture.bridge.send(
            target: target,
            message: "too late",
            idempotencyKey: "key-1"
        )

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "A send cancelled at the fence must retain no receipt to replay."
        )
    }

    /// Winning the fence lets an already-authorized send settle even though Stop follows, and the
    /// stored receipt survives only as long as its generation can still be referenced.
    func testCommitBeforeManualRevocationSettlesExactlyOnce() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        fixture.host.sendOutcome = delivered()

        guard case .receipt = await fixture.bridge.send(
            target: target,
            message: "in time",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the committed send to settle") }

        _ = await fixture.authority.revoke(
            linkID: reference.linkID,
            generation: reference.generation,
            reason: .userRequested
        )
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "Revocation releases the ledger slots owned by that generation"
        )
    }

    /// A refusal must not burn the key: the observer fixes the target's state and retries.
    func testBlockedSendReleasesTheReservationSoTheSameKeyCanRetry() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = .blocked(.targetNotIdle)

        let resolvedBusyTarget = await authorizedSendTarget(fixture)
        let busyTarget = try XCTUnwrap(resolvedBusyTarget)
        let busyOutcome = await fixture.bridge.send(
            target: busyTarget,
            message: "now?",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(busyOutcome, .blocked(.targetNotIdle))
        let inFlight = await fixture.authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, 0, "A refused send must not hold a ledger slot")

        fixture.host.sendOutcome = delivered()
        let resolvedIdleTarget = await authorizedSendTarget(fixture)
        let idleTarget = try XCTUnwrap(resolvedIdleTarget)
        guard case .receipt = await fixture.bridge.send(
            target: idleTarget,
            message: "now?",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the retry to deliver") }
    }

    /// A run start that fails after durable persistence keeps the row and reports the state, so the
    /// observer polls instead of re-delivering.
    func testRunStartFailureAfterDurableAcceptanceStillProducesAStableReceipt() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered(state: .runStartFailed, runState: "failed")

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(receipt) = await fixture.bridge.send(
            target: target,
            message: "go",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected a receipt") }
        XCTAssertEqual(receipt.deliveryState, .runStartFailed)
        XCTAssertEqual(receipt.resultingRunState, "failed")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let replayOutcome = await fixture.bridge.send(
            target: retryTarget,
            message: "go",
            idempotencyKey: "key-1"
        )
        guard case let .receipt(replay) = replayOutcome else {
            return XCTFail("Expected the stored run_start_failed receipt to replay")
        }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.deliveryState, .runStartFailed)
        XCTAssertEqual(fixture.host.sendRequests.count, 1)
    }

    // MARK: - Stop

    func testInFlightStopUsesItsValidatedHostAcrossAttachmentRefresh() async throws {
        enum Scenario: CaseIterable {
            case stable, swapped, detachedAfterCommit, missingAtEntry, closing, rebound
        }
        for scenario in Scenario.allCases {
            let fixture = makeFixture()
            defer { fixture.host.afterSendCommit = nil }
            _ = await addLink(fixture)
            fixture.host.stopResult = .stopped
            let runID = UUID()
            fixture.host.currentStopRunID = runID
            let authorized = await fixture.bridge.authorizeTarget(
                operation: .monitorStop,
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            let target = try XCTUnwrap(authorized.success)
            let replacement = FakeEndpointHost()
            replacement.targetWindowIsClosing = true
            switch scenario {
            case .stable:
                break
            case .swapped:
                fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
                    bridge.attach(host: replacement)
                }
            case .detachedAfterCommit:
                fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
                    // The bridge's weak attachment becomes nil when this temporary host dies.
                    bridge.attach(host: FakeEndpointHost())
                }
            case .missingAtEntry:
                fixture.bridge.attach(host: FakeEndpointHost())
            case .closing:
                fixture.host.afterSendCommit = { fixture.host.targetWindowIsClosing = true }
            case .rebound:
                fixture.host.afterSendCommit = {
                    fixture.host.candidates.removeAll { $0.domainEndpoint == fixture.target.domainEndpoint }
                }
            }

            let outcome = await fixture.bridge.stop(target: target, idempotencyKey: "host-refresh")
            switch scenario {
            case .stable, .swapped, .detachedAfterCommit:
                guard case let .receipt(receipt) = outcome else {
                    XCTFail("\(scenario): unchanged exact endpoints must survive attachment refresh: \(outcome)")
                    continue
                }
                XCTAssertEqual(receipt.result, .stopped, "\(scenario)")
                XCTAssertEqual(fixture.host.stoppedRunIDs, [runID], "\(scenario)")
                XCTAssertEqual(fixture.host.stopLivenessReadings.count, 2, "\(scenario)")
                XCTAssertTrue(fixture.host.stopLivenessReadings.allSatisfy(\.permitsDelivery), "\(scenario)")
            case .missingAtEntry:
                XCTAssertEqual(outcome, .rejected(.denied))
                XCTAssertTrue(fixture.host.stopRequests.isEmpty)
                XCTAssertTrue(fixture.host.stoppedRunIDs.isEmpty)
            case .closing, .rebound:
                XCTAssertEqual(outcome, .blocked(.endpointInvalidated), "\(scenario)")
                XCTAssertEqual(fixture.host.stopLivenessReadings.count, 2, "\(scenario)")
                XCTAssertTrue(fixture.host.stoppedRunIDs.isEmpty, "\(scenario)")
            }
            XCTAssertTrue(replacement.stopRequests.isEmpty, "Never retarget Stop to the new attachment")
        }
    }

    func testStopUsesOneTargetInvocationPerKeyAndReplaysStoredReceipt() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let first = await fixture.bridge.stop(target: target, idempotencyKey: "stop-once")
        guard case let .receipt(receipt) = first else { return XCTFail("expected Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        let replay = await fixture.bridge.stop(target: target, idempotencyKey: "stop-once")
        guard case let .receipt(duplicate) = replay else { return XCTFail("expected duplicate receipt") }
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(duplicate.requestID, receipt.requestID)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        XCTAssertEqual(fixture.host.stopRequests.first?.1.observerDisplayName, "Planning")
    }

    func testTimedOutStopReceiptCannotRetargetASuccessorRunOnDuplicateKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.stopResult = .stopped
        fixture.host.stopTeardownCompleted = false
        let firstRunID = UUID()
        fixture.host.currentStopRunID = firstRunID
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        guard case let .receipt(first) = await fixture.bridge.stop(
            target: target, idempotencyKey: "teardown-timeout"
        ) else { return XCTFail("expected timeout receipt") }
        XCTAssertEqual(first.result, .stopped)
        XCTAssertEqual(first.teardownCompleted, false)

        // The same endpoint now owns another run; replay must not invoke the host again.
        let successorRunID = UUID()
        fixture.host.currentStopRunID = successorRunID
        fixture.host.stopTeardownCompleted = true
        guard case let .receipt(replay) = await fixture.bridge.stop(
            target: target, idempotencyKey: "teardown-timeout"
        ) else { return XCTFail("expected retained receipt") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.requestID, first.requestID)
        XCTAssertEqual(replay.teardownCompleted, false)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        XCTAssertEqual(fixture.host.stoppedRunIDs, [firstRunID])
        XCTAssertNotEqual(fixture.host.stoppedRunIDs.last, successorRunID)
    }

    func testStopRevokedBeforeAuthorityFenceNeverMutatesTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        fixture.host.beforeSendCommit = {
            _ = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: reference
            )
        }
        let result = await fixture.bridge.stop(target: target, idempotencyKey: "revoked-stop")
        XCTAssertEqual(result, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
    }

    func testStopRevokedAfterAuthorityFenceStillSettlesAdmittedRequest() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        fixture.host.afterSendCommit = {
            _ = await fixture.authority.revoke(
                linkID: reference.linkID,
                generation: reference.generation,
                reason: .userRequested
            )
        }
        let result = await fixture.bridge.stop(target: target, idempotencyKey: "revoke-after-fence")
        guard case let .receipt(receipt) = result else { return XCTFail("committed Stop should finish") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.committed])
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
    }

    // MARK: - Per-message workflow

    /// The ledger has to answer before a workflow is looked up, which is what lets a retry stay
    /// idempotent across a workflow the user renamed or deleted in between.
    ///
    /// Proved through the conflict branch on purpose: the second call names a workflow that cannot
    /// resolve, so `idempotency_conflict` rather than a workflow error is only possible if the digest
    /// was compared first.
    func testWorkflowSelectorBelongsToTheDeliveryIdentityAndIsComparedBeforeResolution() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case .receipt = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1",
            workflowReference: nil
        ) else { return XCTFail("Expected the plain send to deliver") }

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let conflict = await fixture.bridge.send(
            target: retryTarget,
            message: "ship it",
            idempotencyKey: "key-1",
            workflowReference: .name("A workflow that does not exist \(UUID().uuidString)")
        )

        XCTAssertEqual(
            conflict,
            .rejected(.idempotencyConflict),
            "Same key and text under a different workflow is a different payload, not a retry"
        )
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A conflicting key must deliver neither payload"
        )
    }

    /// A workflow that stops existing after delivery must not turn a legitimate retry into an error:
    /// the stored receipt is replayed without any lookup at all.
    func testDuplicateRetryReplaysWithoutResolvingAWorkflowThatIsGone() async throws {
        let store = AgentWorkflowStore.shared
        let wasHidden = store.isBuiltInHidden(.deepPlan)
        store.setBuiltInVisibility(.deepPlan, isVisible: true)
        defer { store.setBuiltInVisibility(.deepPlan, isVisible: !wasHidden) }

        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()
        let reference = AgentWorkflowReference.name(AgentWorkflow.deepPlan.displayName)
        XCTAssertNotNil(reference.resolved(), "precondition: the workflow resolves before delivery")

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(first) = await fixture.bridge.send(
            target: target,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: reference
        ) else { return XCTFail("Expected the workflow send to deliver") }
        XCTAssertFalse(first.duplicate)
        XCTAssertEqual(
            fixture.host.sendRequests.first?.request.workflow,
            AgentWorkflow.deepPlan.definition,
            "The resolved one-shot workflow must reach the target transaction"
        )

        // The workflow disappears between the delivery and the retry.
        store.setBuiltInVisibility(.deepPlan, isVisible: false)
        XCTAssertNil(reference.resolved(), "precondition: the workflow no longer resolves")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case let .receipt(replay) = await fixture.bridge.send(
            target: retryTarget,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: reference
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, first.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A duplicate retry must never reach the target transaction again"
        )
    }

    /// A workflow nothing answers to is a caller mistake: nothing is delivered, nothing is staged,
    /// and the key stays free for a corrected retry.
    func testUnresolvableWorkflowRefusesWithoutTouchingTheTargetOrBurningTheKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: .id("missing-workflow")
        )

        XCTAssertEqual(outcome, .workflowUnavailable(reference: "missing-workflow"))
        XCTAssertTrue(fixture.host.sendRequests.isEmpty, "Nothing may reach the target transaction")
        let inFlight = await fixture.authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, 0, "The abandoned reservation must not hold a ledger slot")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case .receipt = await fixture.bridge.send(
            target: retryTarget,
            message: "plan it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the corrected retry to deliver under the same key") }
    }

    func testSendFromADriftedObserverIsDeniedWithoutReachingTheTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        // The observer's incarnation changes after the lease was issued.
        fixture.host.candidates = [fixture.target]

        let driftedOutcome = await fixture.bridge.send(
            target: target,
            message: "hi",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(driftedOutcome, .rejected(.denied))
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
    }

    func testLocalInputBridgeReadProofConsumptionAndRevocationLeaveWakeSnapshotUnchanged() async throws {
        let fixture = makeFixture()
        fixture.host.localInputIndexes[fixture.target.domainEndpoint] = AgentSessionLinkRetainedLocalInputIndex()
        guard case .added = await addLink(fixture) else { return XCTFail("link setup failed") }
        await publishStatus(fixture, .running, at: 1001)
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        let authorityBeforeStamp = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let passiveBeforeStamp = try agentSessionLinkEvidenceBytes((before, before.wakeEligibilityFingerprint))
        fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(
            AgentChatItem.user("Research only; do not edit.", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        XCTAssertEqual(passiveSnapshot(fixture), before, "retained input is not an observation publisher")
        let authorityAfterStamp = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let afterStamp = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(authorityAfterStamp, authorityBeforeStamp)
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((afterStamp, afterStamp.wakeEligibilityFingerprint)), passiveBeforeStamp)
        await publishStatus(fixture, .idle, at: 1002)
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        XCTAssertTrue(decoration.fragment.contains("Research only; do not edit."))
        let authorityBeforeProof = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let statusBeforeProof = try agentSessionLinkEvidenceBytes((snapshot, snapshot.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot)))
        let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertTrue(proof)
        let publications = fixture.host.passiveNoticePublicationCount
        XCTAssertTrue(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        XCTAssertEqual(passiveSnapshot(fixture), snapshot)
        let authorityAfterProof = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let afterProof = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(authorityAfterProof, authorityBeforeProof)
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((afterProof, afterProof.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: afterProof))), statusBeforeProof)
        print("LOCAL_INPUT_AUTHORITY_BYTE_TRACE stamp=identical proof_handoff=identical authority_bytes=\(authorityBeforeProof.count) status_wake_receipt_bytes=\(statusBeforeProof.count)")
        XCTAssertNil(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let revokedProof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertFalse(revokedProof)
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        guard case .added = await addLink(fixture) else { return XCTFail("relink failed") }
        await publishStatus(fixture, .running, at: 1003)
        await publishStatus(fixture, .idle, at: 1004)
        let regranted = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let rebaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: regranted, passiveNotices: passiveSnapshot(fixture)))
        XCTAssertNil(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: regranted, baseline: rebaseline), "relink is not catch-up")
    }

    func testLocalInputKnownRevocationRetiresDisclosureBeforeDurableSettlementHop() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.localInputIndexes[fixture.target.domainEndpoint] = .init()
        guard case .added = await addLink(fixture) else { return XCTFail("link setup failed") }
        await publishStatus(fixture, .running, at: 1001)
        fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(
            .user("Already proved; now revoked.", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        await publishStatus(fixture, .idle, at: 1002)
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertTrue(proof)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let bytes = try agentSessionLinkEvidenceBytes((snapshot, snapshot.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot)))
        let gate = TestReleaseFence(name: "known revocation before durable settlement")
        fixture.bridge.test_beforeDurableIntentSettlement = { _ in await gate.enterAndWait() }
        let revoke = Task { @MainActor in await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation) }
        defer { gate.release()
            fixture.bridge.test_beforeDurableIntentSettlement = nil
            revoke.cancel()
        }
        let entered = await gate.waitUntilEntered()
        guard entered else { return XCTFail("revocation must reach existing durable settlement seam") }
        XCTAssertFalse(fixture.bridge.localInputContentIsCurrent(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        let during = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((during, during.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: during))), bytes)
        gate.release()
        await revoke.value
    }

    func testLocalInputWarm30PreparationDeltaWithTenSaturatedLinksAnd300Chats() async throws {
        let fixture = makeFixture()
        let targets = [fixture.target] + (1 ..< 10).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Alpha \($0)") }
        let unrelated = (0 ..< 289).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Unrelated \($0)") }
        fixture.host.candidates = [fixture.observer] + targets + unrelated
        let text = String(repeating: "<&'\"e\u{301}", count: 120)
        for target in targets {
            fixture.host.localInputIndexes[target.domainEndpoint] = .init()
            guard case .added = await fixture.bridge.addMonitorLink(observerSessionID: fixture.observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else { return XCTFail("ten-link setup") }
            let local = Fixture(
                authority: fixture.authority,
                host: fixture.host,
                bridge: fixture.bridge,
                observer: fixture.observer,
                target: target,
                advertisement: fixture.advertisement
            )
            await publishStatus(local, .running, at: 1001)
            for row in 0 ..< 16 {
                fixture.host.localInputIndexes[target.domainEndpoint]?.settle(.user(text, sequenceIndex: row, userInputOrigin: .localComposer), at: row)
            }
            await publishStatus(local, .idle, at: 1002)
        }
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let epoch = AgentSessionLinkPromptEpoch(endpoint: fixture.observer.domainEndpoint, allowsSupplement: true)
        let census = fixture.host.candidateReadCount
        let materializations = fixture.host.transcriptMaterializations
        let recordVisits = fixture.host.localInputRecordVisits
        var baselineTimes: [Double] = [], decoratedTimes: [Double] = [], proofTimes: [Double] = []
        var lastClaim: AgentSessionLinkOutboundPromptClaim?
        func prepare(decorated: Bool) throws -> Double {
            let store = AgentSessionLinkOutboundPromptClaimStore()
            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
            let start = ProcessInfo.processInfo.systemUptime
            if decorated {
                fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(.user(text, sequenceIndex: 100, userInputOrigin: .localComposer), at: 100)
            }
            let outcome = store.claimOutcome(
                dispatchID: dispatch,
                epoch: epoch,
                inventory: inventory,
                passiveNotices: snapshot,
                decorateLocalInputs: { baseline in
                    decorated ? fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline) : nil
                },
                render: AgentSessionLinkPrompts.rendered
            )
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let claim = try XCTUnwrap(outcome.claim)
            if decorated {
                let decoration = try XCTUnwrap(claim.localInput)
                XCTAssertLessThanOrEqual(decoration.markupDeltaBytes, 4096)
                XCTAssertEqual(decoration.requirements.count, 10)
                lastClaim = claim
            }
            return elapsed
        }
        for _ in 0 ..< 5 {
            _ = try prepare(decorated: false)
            _ = try prepare(decorated: true)
        }
        for sample in 0 ..< 30 {
            // Alternate ordering to avoid crediting cache/thermal drift to either variant.
            if sample.isMultiple(of: 2) {
                try baselineTimes.append(prepare(decorated: false))
                try decoratedTimes.append(prepare(decorated: true))
            } else {
                let decorated = try prepare(decorated: true)
                try baselineTimes.append(prepare(decorated: false))
                decoratedTimes.append(decorated)
            }
            let decoration = try XCTUnwrap(lastClaim?.localInput)
            let start = ProcessInfo.processInfo.systemUptime
            let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
            proofTimes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertTrue(proof)
        }
        func distribution(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return "p50=\(sorted[14]) p95=\(sorted[28]) max=\(sorted[29])"
        }
        let deltas = zip(decoratedTimes, baselineTimes).map { $0.0 - $0.1 }
        print("LOCAL_INPUT_WARM30 mode=Debug chats=300 windows=3 links=10 records_per_target=16 candidates=40 warmups=5 samples=30 units=ms baseline[\(distribution(baselineTimes))] decorated[\(distribution(decoratedTimes))] delta[\(distribution(deltas))] authority[\(distribution(proofTimes))] budget_p95_delta=5")
        XCTAssertEqual(fixture.host.candidateReadCount, census)
        XCTAssertEqual(fixture.host.transcriptMaterializations, materializations)
        XCTAssertLessThanOrEqual(fixture.host.localInputRecordVisits - recordVisits, (35 + 30) * 10 * 16)
        print("LOCAL_INPUT_WARM30 full_hot_census=0 transcript_materializations=0 bounded_record_visits=\(fixture.host.localInputRecordVisits - recordVisits)")
    }

    func testLocalInputRealScale300ChatsThreeWindowsThreeObserversTenLinksNoHotCensus() async throws {
        let fixture = makeFixture()
        let observers = [fixture.observer, makeCandidate(windowID: 2, displayName: "Delta"), makeCandidate(windowID: 3, displayName: "Echo")]
        let targets = [fixture.target] + (1 ..< 10).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Alpha \($0)") }
        let unrelated = (0 ..< 287).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Unrelated \($0)") }
        fixture.host.candidates = observers + targets + unrelated
        for target in targets {
            fixture.host.localInputIndexes[target.domainEndpoint] = AgentSessionLinkRetainedLocalInputIndex()
        }
        for (position, target) in targets.enumerated() {
            let result = await fixture.bridge.addMonitorLink(observerSessionID: observers[position % 3].sessionID, rawTargetSessionID: target.sessionID.uuidString)
            guard case .added = result else { return XCTFail("setup link failed") }
        }
        for target in targets {
            let localFixture = Fixture(
                authority: fixture.authority,
                host: fixture.host,
                bridge: fixture.bridge,
                observer: fixture.observer,
                target: target,
                advertisement: fixture.advertisement
            )
            await publishStatus(localFixture, .running, at: 1001)
            await publishStatus(localFixture, .idle, at: 1002)
        }
        let baselines = try observers.map { observer -> (AgentSessionLinkEndpointCandidate, AgentSessionLinkPromptInventory, AgentSessionLinkPromptRenderResult) in
            let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[observer.sessionID])
            let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
            return (observer, inventory, AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot)))
        }
        let censusBefore = fixture.host.candidateReadCount
        let readsBefore = fixture.host.localInputSnapshotReads
        let visitsBefore = fixture.host.localInputRecordVisits
        let started = ProcessInfo.processInfo.systemUptime
        for turn in 0 ..< 100 {
            for target in targets {
                fixture.host.localInputIndexes[target.domainEndpoint]?.settle(
                    AgentChatItem.user("Correction \(turn): research only", sequenceIndex: turn, userInputOrigin: .localComposer), at: turn
                )
            }
            for (observer, inventory, baseline) in baselines {
                let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: observer.domainEndpoint, inventory: inventory, baseline: baseline))
                let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: observer.domainEndpoint)
                XCTAssertTrue(proof)
                XCTAssertTrue(fixture.bridge.consumeLocalInputHandoff(decoration, observer: observer.domainEndpoint))
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let reads = fixture.host.localInputSnapshotReads - readsBefore
        let visits = fixture.host.localInputRecordVisits - visitsBefore
        print("LOCAL_INPUT_SCALE chats=300 windows=3 observers=3 links=10 turns=100 seconds=\(elapsed) target_reads=\(reads) bounded_record_visits=\(visits) full_hot_census=\(fixture.host.candidateReadCount - censusBefore)")
        XCTAssertEqual(fixture.host.candidateReadCount, censusBefore)
        XCTAssertEqual(reads, 3000, "ten target-local reads per harvest/preproof/handoff, independent of 300 chats")
        XCTAssertLessThanOrEqual(visits, reads * 16)
    }

    /// The whole point of the feature: one add in window 1 must leave window 2's Oversee rows, the
    /// observer's agent-facing inventory, and the authority's grant describing the same membership.
    ///
    /// `testAddPublishesProjectionsAtBothEndpoints` already covers the UI rows. This adds the
    /// agent-facing half: nothing else proves the bridge publishes the prompt inventory the
    /// supplement renders from, so a regression there would silently stop teaching the observer
    /// about a monitor the UI still shows.
    func testTwoWindowAddPublishesUIRowsAndPromptInventoryFromOneMembershipRevision() async throws {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertEqual(observerProps.outbound.map(\.linkID), [linkID])
        XCTAssertEqual(targetProps.inbound.map(\.linkID), [linkID])

        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(inventory.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(inventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertGreaterThan(inventory.linkSetRevision, 0)
        XCTAssertFalse(inventory.isEmpty)

        // Being observed grants the target nothing, so its own outbound inventory stays empty at the
        // never-acknowledged revision and can never owe it a supplement.
        let targetInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.target.sessionID])
        XCTAssertTrue(targetInventory.isEmpty)
        XCTAssertEqual(targetInventory.linkSetRevision, 0)
    }
}

private extension AgentSessionLinkRuntimeBridge {
    /// Sends with no per-message workflow.
    ///
    /// Every case above this line predates the override and exercises the plain path; the workflow
    /// cases call the full API. Deliberately a forwarding overload rather than a production default:
    /// a real caller that forgets to pass a workflow must not silently drop the user's one.
    func send(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String
    ) async -> SendOutcome {
        await send(
            target: target,
            message: message,
            idempotencyKey: idempotencyKey,
            workflowReference: nil
        )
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
