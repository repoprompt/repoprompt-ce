import Combine
import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class TestPersistenceComposition: AgentSessionPersistenceComposition {
    private let workspaceProvider: () -> (any AgentSessionWorkspaceTarget)?
    private let workspaceByIDProvider: (UUID) -> (any AgentSessionWorkspaceTarget)?
    private let displayNameProvider: (UUID) -> String
    private let isPreparedSavedHostFlag: Bool
    private let creationIsCurrentCheck: (AgentSessionCreationHandle) -> Bool
    private let admitBindingCheck: (AgentTabSession) -> AgentSessionPersistenceRuntime.Admission?
    var canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage?
    var canonicalDisplayName: ((any AgentSessionWorkspaceTarget, UUID) -> String?)?

    init(
        workspace: @escaping () -> (any AgentSessionWorkspaceTarget)? = { nil },
        workspaceWithID: @escaping (UUID) -> (any AgentSessionWorkspaceTarget)? = { _ in nil },
        displayName: String,
        isPreparedSavedHost: Bool = true,
        creationIsCurrent: @escaping (AgentSessionCreationHandle) -> Bool = { _ in false },
        admitBinding: @escaping (AgentTabSession) -> AgentSessionPersistenceRuntime.Admission? = { _ in nil }
    ) {
        workspaceProvider = workspace
        workspaceByIDProvider = workspaceWithID
        displayNameProvider = { _ in displayName }
        isPreparedSavedHostFlag = isPreparedSavedHost
        creationIsCurrentCheck = creationIsCurrent
        admitBindingCheck = admitBinding
    }

    func workspace() -> (any AgentSessionWorkspaceTarget)? {
        workspaceProvider()
    }

    func workspaceWithID(_ id: UUID) -> (any AgentSessionWorkspaceTarget)? {
        workspaceByIDProvider(id)
    }

    func displayName(_ tabID: UUID) -> String {
        displayNameProvider(tabID)
    }

    func isSuppressed() -> Bool {
        false
    }

    func bypassesSuppression() -> Bool {
        false
    }

    func isPreparedSavedHost() -> Bool {
        isPreparedSavedHostFlag
    }

    func creationIsCurrent(_ handle: AgentSessionCreationHandle) -> Bool {
        creationIsCurrentCheck(handle)
    }

    func admitBinding(_ session: AgentTabSession) -> AgentSessionPersistenceRuntime.Admission? {
        admitBindingCheck(session)
    }
}

@MainActor
final class AgentSessionPersistenceRuntimeTests: XCTestCase {
    func testExternalInputMetadataSurvivesCanonicalDiskSaveAndReload() async throws {
        let fixture = try Fixture(canonicalOnly: true)
        defer { fixture.cleanUp() }
        let metadata = AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>")
        let input = AgentChatItem.user("plain body", sequenceIndex: 0, externalInputMetadata: metadata, dispatchedProviderText: "prepared provider input")
        fixture.session.setItemsSilently([input, .assistant("done", sequenceIndex: 1)], reason: .persistedSessionHydration)
        fixture.session.isDirty = true
        fixture.scope.persistence.saver = { payload, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        try await fixture.scope.persistence.flushSaveRequired(for: fixture.session.tabID, workspaceID: fixture.placement.workspace.id).get()
        let id = try XCTUnwrap(fixture.session.activeAgentSessionID)
        let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: id, for: fixture.placement.workspace)
        let transcript = try XCTUnwrap(loaded?.transcript)
        let restored = try XCTUnwrap(AgentTranscriptIO.flattenFullTranscript(transcript).first { $0.kind == .user })
        XCTAssertEqual(restored.id, input.id)
        XCTAssertEqual(restored.text, input.text)
        XCTAssertEqual(restored.externalInputMetadata, metadata)
        XCTAssertTrue(restored.hasNonLocalProvenance)
        XCTAssertNil(restored.userInputOrigin)
        XCTAssertNil(restored.dispatchedProviderText, "Canonical replay must safely drop an unavailable prepared payload")
    }

    func testConcurrentSourceBurstsCoalesceAndDoNotRearmIdleSessions() async throws {
        let fixtures = try (0 ..< 3).map { _ in try Fixture() }
        let gate = TestReleaseFence(name: "streaming burst debounce")
        defer {
            gate.release()
            fixtures.forEach { $0.cleanUp() }
        }
        var writes: [UUID: Int] = [:]
        for fixture in fixtures {
            fixture.session.hasLoadedPersistedState = true
            fixture.session.runState = .running
            fixture.scope.observation.install(on: fixture.session)
            fixture.scope.persistence.debounce = { await gate.enterAndWait() }
            fixture.scope.persistence.saver = { payload, workspace, count in
                writes[payload.id, default: 0] += 1
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }
        }
        for delta in 0 ..< 30 {
            for fixture in fixtures {
                fixture.session.appendItem(.init(kind: .assistant, text: "Stream delta \(delta)", sequenceIndex: delta + 2))
            }
            await Task.yield()
        }
        let pending = try fixtures.map { try XCTUnwrap($0.session.saveDebounceTask) }
        gate.release()
        for task in pending {
            await task.value
        }
        for fixture in fixtures {
            let sessionID = try XCTUnwrap(fixture.session.activeAgentSessionID)
            XCTAssertEqual(writes[sessionID], 1, "All deltas must share one source debounce")
            XCTAssertFalse(fixture.session.isDirty)
            XCTAssertNil(fixture.session.saveDebounceTask, "An idle session must not retain/rearm a save loop")
            XCTAssertFalse(fixture.scope.persistence.queue.hasPendingSave(sessionID: sessionID))
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.placement.workspace)
            XCTAssertEqual(saved?.effectiveItemCount, 32, "Coalescing must retain every delta")
        }
    }

    func testRunHookPersistsWithoutPresentationAndRetainsScopeUntilDebounceSettles() async throws {
        var fixture: Fixture? = try Fixture()
        let root = try XCTUnwrap(fixture?.root)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try XCTUnwrap(fixture?.scope.persistence)
        let session = try XCTUnwrap(fixture?.session)
        let workspace = try XCTUnwrap(fixture?.placement.workspace)
        weak let scope = fixture?.scope
        let entered = expectation(description: "Debounce admitted")
        var release: CheckedContinuation<Void, Never>?
        runtime.debounce = {
            await withCheckedContinuation { release = $0
                entered.fulfill()
            }
        }
        runtime.makeRunHooks().scheduleSave(session)
        let task = try XCTUnwrap(session.saveDebounceTask)
        await fulfillment(of: [entered], timeout: 5)
        fixture = nil
        XCTAssertNotNil(scope, "An admitted debounce retains its exact scope, not a presentation")
        XCTAssertNil(runtime.presentation)
        release?.resume()
        await task.value
        XCTAssertFalse(session.isDirty)
        XCTAssertNil(scope, "The completed debounce releases its exact scope")
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 2)
        XCTAssertEqual(saved?.name, "Headless persistence")
    }

    func testDebounceRequalifiesSameObjectButCannotPersistRecycledTab() async throws {
        for replaceObject in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let entered = expectation(description: "Original debounce admitted")
            let rearmed = replaceObject ? nil : expectation(description: "Requalified debounce admitted")
            var releases: [CheckedContinuation<Void, Never>] = []
            var writes = 0
            f.scope.persistence.debounce = {
                await withCheckedContinuation { continuation in
                    releases.append(continuation)
                    if releases.count == 1 { entered.fulfill() } else { rearmed?.fulfill() }
                }
            }
            f.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            }
            f.scope.persistence.scheduleSave(for: f.session)
            let originalTask = try XCTUnwrap(f.session.saveDebounceTask)
            await fulfillment(of: [entered], timeout: 5)
            if replaceObject {
                let successor = AgentTabSession(tabID: f.session.tabID)
                successor.isDirty = true
                f.scope.replaceSessions([successor.tabID: successor])
            } else {
                let prior = f.session.currentRestorationBindingToken
                try f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID), workspaceID: f.placement.workspace.id))
                XCTAssertNotEqual(prior, f.session.currentRestorationBindingToken)
                f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
            releases[0].resume()
            await originalTask.value
            XCTAssertEqual(writes, 0, "The old timer cannot write a different incarnation")
            if replaceObject {
                XCTAssertEqual(releases.count, 1)
                XCTAssertNil(f.scope.sessions[f.session.tabID]?.saveDebounceTask)
                XCTAssertTrue(try XCTUnwrap(f.scope.sessions[f.session.tabID]).isDirty)
            } else {
                try await fulfillment(of: [XCTUnwrap(rearmed)], timeout: 5)
                let newTask = try XCTUnwrap(f.session.saveDebounceTask)
                releases[1].resume()
                await newTask.value
                XCTAssertEqual(writes, 1)
                XCTAssertFalse(f.session.isDirty, "A transition follow-up must not be lost")
            }
        }
    }

    func testDetachedSaveNotifiesTranscriptReadersAfterFoldingPendingRefresh() async throws {
        let fixture = try Fixture(canonicalOnly: true)
        defer { fixture.cleanUp() }
        let session = fixture.session
        let workspace = fixture.placement.workspace
        let persistence = fixture.scope.persistence
        session.hasLoadedPersistedState = true
        session.runState = .running
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
        fixture.scope.observation.install(on: session)
        persistence.debounce = { throw CancellationError() }
        XCTAssertNil(persistence.presentation)

        let originalText = try XCTUnwrap(session.workingTranscriptProjection.workingRows.last?.text)
        let updatedText = originalText + " while detached"
        var readWorkspace = false
        var pendingRefresh: Task<Void, Never>?
        persistence.composition?.canonicalStorage = .init(workspaceID: workspace.id) { _ in
            readWorkspace = true
            return workspace
        }
        let composition = try XCTUnwrap(persistence.composition as? SavedHostPersistenceComposition)
        composition.saveAdmissionOverride = { session in
            // Admit the edit after the workspace read, before the save captures its snapshot.
            if readWorkspace, pendingRefresh == nil {
                session.updateLastItem { $0.text = updatedText }
                pendingRefresh = session.derivedTranscriptRefreshTask
            }
            return nil
        }

        var publishedText: String?
        let observation = fixture.scope.presentation.observeTranscriptChanges(for: session) {
            publishedText = session.workingTranscriptProjection.workingRows.last?.text
        }
        defer { observation.cancel() }

        // The save must fold the pending edit into storage independently of the display worker.
        #if DEBUG
            let gate = TestReleaseFence(name: "detached transcript refresh")
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID) { onMain in
                XCTAssertFalse(onMain)
                await gate.enterAndWait()
            }
            defer {
                AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: session.tabID, nil)
                gate.release()
            }
            let saved = expectation(description: "Save finished with the display refresh suspended")
            let save = Task {
                defer { saved.fulfill() }
                return await persistence.flushSaveRequired(for: session.tabID, workspaceID: workspace.id)
            }
            await fulfillment(of: [saved], timeout: 10)
            XCTAssertEqual(session.workingTranscriptProjection.workingRows.last?.text, originalText)
            gate.release()
            try await save.value.get()
        #else
            try await persistence.flushSaveRequired(for: session.tabID, workspaceID: workspace.id).get()
        #endif

        let refresh = try XCTUnwrap(pendingRefresh)
        await refresh.value
        XCTAssertFalse(refresh.isCancelled)
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.last?.text, updatedText)
        XCTAssertEqual(publishedText, updatedText)
        let id = try XCTUnwrap(session.activeAgentSessionID)
        let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: id, for: workspace)
        let transcript = try XCTUnwrap(loaded?.transcript)
        XCTAssertEqual(AgentTranscriptIO.flattenFullTranscript(transcript).last?.text, updatedText)
    }

    func testObservedSourceMutationPersistsAndRefreshesWithoutPresentation() async throws {
        var fixture: Fixture? = try Fixture()
        let root = try XCTUnwrap(fixture?.root)
        defer { try? FileManager.default.removeItem(at: root) }
        weak let owner = fixture?.scope
        let session = try XCTUnwrap(fixture?.session)
        let workspace = try XCTUnwrap(fixture?.placement.workspace)
        try XCTUnwrap(owner).observation.install(on: session)
        try XCTUnwrap(owner).persistence.debounce = {}
        session.hasLoadedPersistedState = true
        session.appendItem(AgentChatItem(kind: .assistant, text: "Observed without a VM", sequenceIndex: 2))
        let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let save = try XCTUnwrap(session.saveDebounceTask)
        XCTAssertNil(owner?.persistence.presentation)
        fixture = nil
        XCTAssertNotNil(owner, "Pending source-derived work retains the exact runtime scope")
        await refresh.value
        await save.value
        XCTAssertNil(owner, "Completed source work does not retain a hidden owner")
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session)))
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 3)
    }

    func testRuntimeConstructionCoalescesSourceChangesAndFencesRecycledObjects() async throws {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        session.appendItem(.init(kind: .user, text: "First", sequenceIndex: 0))
        let generation = session.derivedTranscriptRefreshGeneration
        let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        session.appendItem(.init(kind: .assistant, text: "Second", sequenceIndex: 1))
        XCTAssertEqual(session.derivedTranscriptRefreshGeneration, generation)
        await refresh.value
        XCTAssertEqual(session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session)))
        session.appendItem(.init(kind: .assistant, text: "Old object", sequenceIndex: 2))
        let staleRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let replacement = scope.makeSession(tabID: session.tabID)
        scope.replaceSessions([replacement.tabID: replacement])
        await staleRefresh.value
        XCTAssertNil(session.derivedTranscriptRefreshTask, "A refused scheduled refresh cannot wedge later readmission")
        XCTAssertTrue(replacement.items.isEmpty)
        XCTAssertNil(replacement.derivedTranscriptRefreshTask)
        let priorSummary = session.pendingSourceItemsMutationSummary
        session.appendItem(.init(kind: .assistant, text: "Retired source", sequenceIndex: 3))
        XCTAssertEqual(session.pendingSourceItemsMutationSummary, priorSummary)
        XCTAssertNil(session.derivedTranscriptRefreshTask)
        XCTAssertNil(session.saveDebounceTask)
        XCTAssertNil(replacement.saveDebounceTask)
        XCTAssertTrue(replacement.items.isEmpty)
        scope.replaceSessions([session.tabID: session])
        session.appendItem(.init(kind: .assistant, text: "Readmitted", sequenceIndex: 4))
        let readmittedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        await readmittedRefresh.value
        XCTAssertEqual(session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session)))
    }

    func testObservedRunStateHonorsRestorationAndCanPersistDuringOriginatingDrain() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.scope.observation.install(on: f.session)
        f.session.hasLoadedPersistedState = true
        f.session.isDirty = false
        let composition = try XCTUnwrap(f.scope.persistence.composition as? SavedHostPersistenceComposition)
        composition.isRestoringConfigurationOverride = { true }
        f.session.runState = .running
        XCTAssertFalse(f.session.isDirty)
        XCTAssertNil(f.session.saveDebounceTask)
        composition.isRestoringConfigurationOverride = { false }
        f.scope.persistence.debounce = {}
        f.scope.beginRetirement()
        f.session.runState = .completed
        let save = try XCTUnwrap(f.session.saveDebounceTask)
        XCTAssertTrue(f.session.isDirty)
        await save.value
        XCTAssertFalse(f.session.isDirty, "Retirement must retain the originating final writer")
        // Persistence keeps its completed debounce handle. Discard that settled handle so
        // the following assertion witnesses new scheduling, not historical task storage.
        f.session.saveDebounceTask = nil
        XCTAssertTrue(f.scope.releaseWriterClaimsAfterDrain())
        let generation = f.session.saveRequestGeneration
        f.session.appendItem(.init(kind: .assistant, text: "Released source", sequenceIndex: 2))
        f.session.runState = .running
        XCTAssertEqual(f.session.saveRequestGeneration, generation, "Configured persistence cannot be rearmed by a released object")
        XCTAssertNil(f.session.saveDebounceTask)
        XCTAssertNil(f.session.derivedTranscriptRefreshTask)
    }

    func testMissingCompositionCannotAcknowledgeRequiredPersistence() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        session.isDirty = true
        scope.replaceSessions([session.tabID: session])
        scope.persistence.scheduleSave(for: session)
        XCTAssertNil(session.saveDebounceTask)
        let result = await scope.persistence.flushSaveRequired(for: session.tabID, workspaceID: UUID())
        guard case .failure = result else { return XCTFail("Missing runtime composition is not a durable acknowledgment") }
        XCTAssertTrue(session.isDirty)
    }

    func testConfiguredCreationRenewsDraftApprovalSyncWithoutViewModelLookup() async throws {
        for scenario in ["draft", "bound-seed", "unacknowledged"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("CreationApproval-\(UUID())")
            let workspace = WorkspaceModel(name: "Creation approval", repoPaths: [], customStoragePath: root)
            let scope = AgentSessionRuntimeStore().makeScope()
            let session = AgentTabSession(tabID: UUID())
            session.autoEditEnabled = true
            scope.replaceSessions([session.tabID: session])
            let approvals = ApplyEditsApprovalStore()
            let interactions = scope.interactions(routeID: 42, approvalStore: approvals)
            addTeardownBlock { @MainActor in
                await interactions.teardownApprovalSync(for: session, cleanupScope: true)
                session.saveDebounceTask?.cancel()
                try? FileManager.default.removeItem(at: root)
                withExtendedLifetime(scope) {}
            }
            interactions.ensureApprovalSync(for: session)
            await interactions.drainPendingEffects(for: session)
            let address = interactions.approvalScope(for: session)
            let draftValue = await approvals.autoEditEnabled(for: address)
            XCTAssertTrue(draftValue)

            let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
            let handle = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspace.id))
            // A refused save must preserve a current binding's subscription, not a draft
            // subscription whose membership was already invalidated by binding installation.
            if scenario != "draft" {
                let seeded = expectation(description: "Bound seed projected before configuring the payload")
                var didSeed = false
                let attachment = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
                    permissions: { _ in
                        if !didSeed {
                            didSeed = true
                            seeded.fulfill()
                        }
                    }
                ))
                interactions.ensureApprovalSync(for: session)
                await interactions.drainPendingEffects(for: session)
                await fulfillment(of: [seeded], timeout: 3)
                scope.presentation.detach(attachment)
            }
            let beforeSaveSubscription = try XCTUnwrap(session.applyEditsApprovalSubscriptionID)
            let projected = XCTestExpectation(description: "Configured approval snapshot projected: \(scenario)")
            projected.isInverted = scenario == "unacknowledged"
            var didProject = false
            // Observation only: no VM or command callback is needed to earn readiness.
            // This callback runs after auto-edit projection, unlike joining the finite seed task.
            _ = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
                permissions: { current in
                    if !didProject, current.applyEditsApprovalSubscriptionID != beforeSaveSubscription {
                        didProject = true
                        projected.fulfill()
                    }
                }
            ))
            session.autoEditEnabled = false
            session.isDirty = true
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id,
                workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { _ in "Creation approval" }, isSuppressed: { false },
                attachmentWorkspaceDirectory: { root }
            )
            scope.persistence.composition = storage.persistenceComposition(scope: scope, saveAdmission: { _ in nil })
            if scenario == "unacknowledged" {
                scope.persistence.saver = { payload, workspace, count in
                    let url = try await AgentSessionDataService.shared.saveAgentSession(
                        payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                    )
                    session.autoEditEnabled = true
                    return url
                }
            }
            let result = await scope.persistence.saveSessionCore(for: session.tabID, creationSave: .configured(handle))
            await interactions.drainPendingEffects(for: session)
            let configuredValue = await approvals.autoEditEnabled(for: address)
            if scenario == "unacknowledged" {
                guard case .deferred = result else { return XCTFail("Configuration drift must not earn readiness") }
                XCTAssertEqual(session.applyEditsApprovalSubscriptionID, beforeSaveSubscription)
                XCTAssertTrue(configuredValue)
                await fulfillment(of: [projected], timeout: 0.05)
                continue
            }
            guard case .durablySaved = result else { return XCTFail("The actual configured payload must earn readiness (\(scenario)): \(result)") }
            await fulfillment(of: [projected], timeout: 3)
            XCTAssertFalse(configuredValue, "The draft resource must adopt the configured value without a VM lookup")
            XCTAssertNotEqual(session.applyEditsApprovalSubscriptionID, beforeSaveSubscription)
            XCTAssertNotNil(session.applyEditsApprovalSubscriptionID)
            XCTAssertFalse(session.autoEditEnabled)
            XCTAssertFalse(session.isDirty, "Renewal must not overwrite and resave the newly configured payload")
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: claim.sessionID, for: workspace)
            XCTAssertFalse(try XCTUnwrap(saved).autoEditEnabled)
        }
    }

    func testConfiguredCreationAndRequiredFlushUseSameRuntimeTransaction() async throws {
        let f = try Fixture(fresh: true, canonicalOnly: true)
        defer { f.cleanUp() }
        let handle = try XCTUnwrap(f.creation)
        let prematureFlush = await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id)
        guard case .failure = prematureFlush else { return XCTFail("Required flush cannot qualify an unconfigured creation") }
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        var phases: [AgentSessionRequiredSavePhase] = []
        let result = await f.scope.persistence.saveSessionCore(for: f.session.tabID, creationSave: .configured(handle), observingPhase: { phases.append($0) })
        guard case let .durablySaved(binding) = result else { return XCTFail("Configured first save must acknowledge its exact incarnation") }
        XCTAssertEqual(binding, f.session.currentRestorationBindingToken)
        XCTAssertTrue(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(f.session.isDirty)
        XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned, .durablySaved(binding)])
        // Completion retains the actual acknowledgment after creationState is cleared; it
        // must neither re-admit a pending creation nor replay the already committed write.
        f.scope.persistence.saver = { _, _, _ in XCTFail("An acknowledged creation must not be written again")
            return f.root
        }
        guard case .durablySaved(binding) = await f.scope.persistence.commitConfiguredCreation(handle) else {
            return XCTFail("The exact durable creation receipt must remain available")
        }
        f.scope.persistence.saver = { payload, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        f.session.isDirty = true
        let flush = await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id)
        try flush.get()
        XCTAssertFalse(f.session.isDirty)
    }

    func testExactRequiredSaveCannotAcknowledgeSuppressedDirtyState() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        guard case let .unique(writer) = try f.scope.resolveWriter(
            workspaceID: f.placement.workspace.id, sessionID: XCTUnwrap(f.session.activeAgentSessionID)
        ) else { return XCTFail("The restored fixture must have one canonical writer") }
        var writes = 0
        f.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        try await f.scope.persistence.flushSaveRequired(writer: writer).get()
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(f.session.isDirty)

        f.placement.suppressed = true
        var phases: [AgentSessionRequiredSavePhase] = []
        try await f.scope.persistence.flushSaveRequired(writer: writer, observingSavePhase: { phases.append($0) }).get()
        XCTAssertEqual(writes, 1, "An already clean, restored writer needs no additional write")
        XCTAssertEqual(phases, [.beforeWrite])

        f.session.isDirty = true
        phases.removeAll()
        let skipped = await f.scope.persistence.flushSaveRequired(writer: writer, observingSavePhase: { phases.append($0) })
        guard case let .failure(failure) = skipped else { return XCTFail("Suppression is not a required-save acknowledgment") }
        XCTAssertEqual(failure.message, "Required persistence was skipped without a clean, restored session.")
        XCTAssertEqual(writes, 1)
        XCTAssertTrue(f.session.isDirty, "A refusal preserves the outstanding save obligation")
        XCTAssertEqual(phases, [.beforeWrite], "A skipped write must not publish a durable-save phase")

        f.placement.suppressed = false
        f.scope.beginRetirement()
        try await f.scope.persistence.flushSaveRequired(writer: writer).get()
        XCTAssertEqual(writes, 2, "The originating writer may still commit its final retirement save")
        XCTAssertFalse(f.session.isDirty)
    }

    func testBoundTabRequiredSaveKeepsItsWriterAcrossQueueWait() async throws {
        for reacquire in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
            let binding = f.session.currentRestorationBindingToken
            var writes = 0
            f.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            }
            let debounce = TestReleaseFence(name: "ordinary save retained through tab required-save wait")
            f.scope.persistence.debounce = {
                await debounce.enterAndWait()
                try Task.checkCancellation()
            }
            f.scope.persistence.scheduleSave(for: f.session)
            let pendingTask = try XCTUnwrap(f.session.saveDebounceTask)
            let pendingID = try XCTUnwrap(f.session.saveDebounceRequestID)
            XCTAssertTrue(f.scope.persistence.queue.begin(sessionID: sessionID))
            var ownsQueueSlot = true
            let entered = expectation(description: "Tab required save entered its queue wait")
            let task = Task {
                await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id, observingSavePhase: { phase in
                    if phase == .beforeWrite { entered.fulfill() }
                })
            }
            defer {
                if ownsQueueSlot { _ = f.scope.persistence.queue.finish(sessionID: sessionID) }
                task.cancel()
                pendingTask.cancel()
                debounce.release()
            }
            await fulfillment(of: [entered], timeout: 5)
            if reacquire {
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([f.session.tabID: f.session])
                XCTAssertEqual(f.session.currentRestorationBindingToken, binding, "Binding checks alone cannot detect this ABA")
            }
            _ = f.scope.persistence.queue.finish(sessionID: sessionID)
            ownsQueueSlot = false
            let result = await task.value
            if reacquire {
                guard case let .failure(failure) = result else { return XCTFail("A queued tab save must not adopt a reacquired writer") }
                XCTAssertEqual(failure.message, "The live session owner changed during required persistence.")
                XCTAssertEqual(writes, 0)
                XCTAssertTrue(f.session.isDirty)
                XCTAssertEqual(f.session.saveDebounceRequestID, pendingID)
                XCTAssertFalse(pendingTask.isCancelled, "Refusal must preserve the independent ordinary save")
            } else {
                try result.get()
                XCTAssertEqual(writes, 1)
                XCTAssertFalse(f.session.isDirty)
                XCTAssertNil(f.session.saveDebounceTask)
                XCTAssertTrue(pendingTask.isCancelled)
            }
            debounce.release()
            await pendingTask.value
            XCTAssertEqual(writes, 1, "Either the exact flush or the retained ordinary save writes, not both")
            XCTAssertFalse(f.session.isDirty)
        }
    }

    func testBoundTabRequiredSaveRefusesObserverReacquisitionAndUnownedCleanClaims() async throws {
        enum Refusal: CaseIterable { case observerReacquire, conflicting, unscoped, wrongWorkspace, suppressedDirty }
        for refusal in Refusal.allCases {
            let f = try Fixture()
            defer { f.cleanUp() }
            var writes = 0
            f.scope.persistence.saver = { [root = f.root] _, _, _ in writes += 1
                return root
            }
            f.session.isDirty = refusal == .suppressedDirty
            let otherScope = f.store.makeScope()
            if refusal == .conflicting {
                let other = AgentTabSession(tabID: UUID())
                try other.installPersistentSessionBinding(.init(tabID: other.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID), workspaceID: f.placement.workspace.id))
                otherScope.replaceSessions([other.tabID: other])
            } else if refusal == .unscoped {
                try f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
                f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
            f.placement.suppressed = refusal == .suppressedDirty
            var phases: [AgentSessionRequiredSavePhase] = []
            let result = await f.scope.persistence.flushSaveRequired(
                for: f.session.tabID, workspaceID: refusal == .wrongWorkspace ? UUID() : f.placement.workspace.id,
                observingSavePhase: { phase in
                    phases.append(phase)
                    if refusal == .observerReacquire, phase == .beforeWrite {
                        f.scope.replaceSessions([:])
                        f.scope.replaceSessions([f.session.tabID: f.session])
                    }
                }
            )
            withExtendedLifetime(otherScope) {}
            guard case let .failure(failure) = result else { return XCTFail("Unowned or suppressed persistence must refuse: \(refusal)") }
            let expectedMessage = switch refusal {
            case .observerReacquire: "The originating writer changed before required persistence."
            case .conflicting, .unscoped, .wrongWorkspace: "The session does not have a unique runtime writer for this workspace."
            case .suppressedDirty: "Required persistence was skipped without a clean, restored session."
            }
            XCTAssertEqual(failure.message, expectedMessage)
            XCTAssertEqual(writes, 0)
            XCTAssertEqual(phases, [.beforeWrite])
            XCTAssertEqual(f.session.isDirty, refusal == .suppressedDirty)
        }
    }

    func testTabRequiredSavePreservesCleanAndBlankNoOpPolicy() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var writes = 0
        f.scope.persistence.saver = { [root = f.root] _, _, _ in writes += 1
            return root
        }
        f.session.isDirty = false
        f.placement.suppressed = true
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id).get()
        f.placement.suppressed = false
        let blank = AgentTabSession(tabID: UUID())
        f.scope.replaceSessions([blank.tabID: blank])
        try await f.scope.persistence.flushSaveRequired(for: blank.tabID, workspaceID: f.placement.workspace.id).get()
        try await f.scope.persistence.flushSaveRequired(for: UUID(), workspaceID: f.placement.workspace.id).get()
        XCTAssertNil(blank.activeAgentSessionID, "Closing a blank tab must not allocate a persistent identity")
        XCTAssertEqual(writes, 0)
        let insertedBinding = await f.scope.persistence.flushSaveRequired(for: blank.tabID, workspaceID: f.placement.workspace.id, observingSavePhase: { phase in
            if phase == .beforeWrite {
                blank.installPersistentSessionBinding(.init(tabID: blank.tabID, sessionID: UUID(), workspaceID: f.placement.workspace.id))
                blank.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
        })
        guard case .failure = insertedBinding else { return XCTFail("An observer cannot promote an unbound ingress into an uncaptured writer") }
        XCTAssertEqual(writes, 0)
    }

    func testCanonicalWorkspaceReadsRetainQueueAndOriginatingSaveAdmission() async throws {
        enum Invalidation: CaseIterable { case writer, suppression, deletion }
        for heldRead in [1, 2] {
            for invalidation in Invalidation.allCases {
                let f = try Fixture(canonicalOnly: true)
                defer { f.cleanUp() }
                let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
                let entered = expectation(description: "Canonical workspace read \(heldRead)")
                var release: CheckedContinuation<Void, Never>?
                var reads = 0
                var writes = 0
                f.scope.persistence.composition?.canonicalStorage = .init(workspaceID: f.placement.workspace.id) { _ in
                    reads += 1
                    if reads == heldRead {
                        await withCheckedContinuation { release = $0
                            entered.fulfill()
                        }
                    }
                    return f.placement.workspace
                }
                f.scope.persistence.saver = { _, _, _ in writes += 1
                    return f.root
                }
                let task = Task { await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id) }
                await fulfillment(of: [entered], timeout: 5)
                XCTAssertTrue(f.scope.persistence.queue.inFlightSessionIDs.contains(sessionID), "Canonical reads must remain inside the save queue slot")
                var deletion: AgentSessionDeletionRegistry.AttemptToken?
                switch invalidation {
                case .writer:
                    f.scope.replaceSessions([:])
                    f.scope.replaceSessions([f.session.tabID: f.session])
                case .suppression:
                    f.placement.suppressed = true
                case .deletion:
                    deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: sessionID)
                }
                release?.resume()
                let result = await task.value
                if let deletion { AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion) }
                guard case .failure = result else { return XCTFail("A suspended read must retain the original save admission: \(invalidation)") }
                XCTAssertEqual(writes, 0)
                XCTAssertTrue(f.session.isDirty)
                XCTAssertFalse(f.scope.persistence.queue.inFlightSessionIDs.contains(sessionID))
            }
        }
    }

    func testHeldRequiredSaveDoesNotAcknowledgeMovedStorageOrReboundIncarnation() async throws {
        for rebind in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            f.scope.persistence.composition?.canonicalStorage = .init(workspaceID: f.placement.workspace.id) { _ in f.placement.workspace }
            let entered = expectation(description: "Disk write completed")
            var release: CheckedContinuation<Void, Never>?
            var savedURL: URL?
            f.scope.persistence.saver = { payload, workspace, count in
                savedURL = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                await withCheckedContinuation { release = $0
                    entered.fulfill()
                }
                return try XCTUnwrap(savedURL)
            }
            let work = Task { await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id) }
            await fulfillment(of: [entered], timeout: 5)
            if rebind {
                try f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID), workspaceID: f.placement.workspace.id))
            } else {
                f.placement.workspace.customStoragePath = f.root.appendingPathComponent("moved")
            }
            release?.resume()
            guard case .failure = await work.value else { return XCTFail("A stale disk write is not a required-save receipt") }
            f.session.saveDebounceTask?.cancel()
            XCTAssertNotNil(savedURL, "Partial disk effect must remain observable")
            XCTAssertTrue(f.session.isDirty)
        }
    }

    func testSessionLinkHostUsesInjectedStoreAndRejectsVisitsAfterManagerRelease() throws {
        let fixture = try Fixture(canonicalOnly: true)
        defer { fixture.cleanUp() }
        let id = UUID()
        func makeHost() -> AppAgentSessionLinkHost {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: fixture.root.appendingPathComponent("windows.json"), agentRuntimeStore: fixture.store
            )
            let host = manager.sessionLinkHost
            XCTAssertTrue(host === manager.sessionLinkHost)
            XCTAssertTrue(host.agentRuntimeStore === fixture.store)
            XCTAssertTrue(host.workspaceActivityCoordinator === manager.workspaceActivityCoordinator)
            withExtendedLifetime(manager) {
                XCTAssertNotNil(host.beginRuntimeVisitIntent(id))
            }
            return host
        }
        let retained = makeHost()
        XCTAssertTrue(retained.isTerminating)
        XCTAssertNil(retained.beginRuntimeVisitIntent(id))
    }

    func testHostDrainRetainsRealFailedSaveUntilExplicitRecovery() async throws {
        let f = try Fixture()
        let membership = try XCTUnwrap(f.scope.membership(of: f.session)).identity
        let cleanSibling = f.scope.makeSession(tabID: UUID())
        f.scope.replaceSessions([f.session.tabID: f.session, cleanSibling.tabID: cleanSibling])
        defer { f.cleanUp() }
        var writes = 0
        var savedURL: URL?
        f.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            let url = try await AgentSessionDataService.shared.saveAgentSession(
                payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
            savedURL = url
            return url
        }
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id).get()
        let url = try XCTUnwrap(savedURL)
        // Replace the real payload's destination with a directory: real atomic IO must fail.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        f.session.isDirty = true
        let drain = AgentSessionHostDrainRuntime.begin(scope: f.scope, owner: AgentSessionHostDrainTestOwner(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        let presenterID = UUID()
        @MainActor final class Destination { var isCurrent = true }
        let destination = Destination()
        var resumedVisits = 0
        var reentrantVisits = 0
        let first = UUID(), second = UUID()
        for (presenter, other) in [(first, second), (second, first)] {
            drain.deferVisit(presenterID: presenter, isDestinationCurrent: { true }) { [weak drain] in
                reentrantVisits += 1
                drain?.withdrawDeferredVisit(presenterID: other)
            }
        }
        drain.deferVisit(presenterID: presenterID, isDestinationCurrent: { true }) {
            XCTFail("A replaced visit must not resume")
        }
        drain.deferVisit(presenterID: presenterID, isDestinationCurrent: { true }) {
            XCTAssertTrue(f.scope.hasReleasedWriterClaims)
            XCTAssertTrue(f.store.retainedDrains.isEmpty)
            resumedVisits += 1
        }
        drain.deferVisit(presenterID: UUID(), isDestinationCurrent: { destination.isCurrent }) {
            XCTFail("The destination was superseded during recovery")
        }
        drain.attemptRecovery()
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("Failed real save must retain recovery") }
        XCTAssertEqual(resumedVisits, 0)
        destination.isCurrent = false
        XCTAssertEqual(writes, 2)
        let status = try XCTUnwrap(drain.sessionOutcomes[f.session.tabID])
        XCTAssertEqual(status.membership, membership)
        XCTAssertEqual(status.sessionID, f.session.activeAgentSessionID)
        guard case .retained = status.outcome else { return XCTFail("Inventory must expose the exact failed session's recovery obligation") }
        XCTAssertTrue(f.session.isDirty)
        XCTAssertTrue(f.scope.sessions[f.session.tabID] === f.session)
        XCTAssertFalse(f.scope.hasReleasedWriterClaims)
        XCTAssertEqual(f.store.retainedDrains.count, 1)
        XCTAssertFalse(f.session.runState.isActive)
        XCTAssertTrue(AppDelegate.hasUnsettledAgentExecution(store: f.store), "A failed final save still owns process lifetime")
        let windowManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: f.root.appendingPathComponent("windows.json"), agentRuntimeStore: f.store
        )
        defer { withExtendedLifetime(windowManager) {} }
        let sessionLinkHost = windowManager.sessionLinkHost
        let visitID = try XCTUnwrap(f.session.activeAgentSessionID)
        var productionVisitCount = 0
        var scheduledResume: (@MainActor () async -> Void)?
        sessionLinkHost.test_scheduleCanonicalVisitResume = { scheduledResume = $0 }
        XCTAssertTrue(sessionLinkHost.hasPreparedRuntime(visitID))
        let older = sessionLinkHost.beginRuntimeVisitIntent(visitID)
        let queued = sessionLinkHost.beginRuntimeVisitIntent(visitID)
        XCTAssertTrue(sessionLinkHost.claimPreparedRuntimeVisit(visitID))
        XCTAssertNil(sessionLinkHost.beginRuntimeVisitIntent(visitID), "A visit blocked by an active handoff must preserve its intent")
        XCTAssertTrue(sessionLinkHost.isRuntimeVisitIntentCurrent(visitID, intent: queued))
        sessionLinkHost.finishPreparedRuntimeVisit(visitID)
        let released = await sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: visitID)
        XCTAssertFalse(released, "Visit admission must use the same runtime store as the drain lookup")
        sessionLinkHost.queuePreparedRuntimeVisit(visitID, intent: queued) {
            XCTAssertTrue(f.scope.hasReleasedWriterClaims)
            productionVisitCount += 1
        }
        sessionLinkHost.queuePreparedRuntimeVisit(visitID, intent: older) { XCTFail("An older in-flight visit must not replace the latest visit") }
        XCTAssertTrue(sessionLinkHost.preparedOversightPendingVisits.isEmpty, "Canonical visits must not enter legacy cleanup")
        XCTAssertEqual(productionVisitCount, 0)
        XCTAssertNil(f.scope.sessions[cleanSibling.tabID], "A failed sibling save does not withhold this exact clean release")
        XCTAssertEqual(drain.sessionOutcomes[cleanSibling.tabID]?.outcome, .released)
        f.scope.noteSettlementChanged()
        XCTAssertEqual(writes, 2, "Observation cannot retry a failed save")
        try FileManager.default.removeItem(at: url)
        let prefix = AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix
        await sessionLinkHost.retryRetainedAgentHostDrain(warningID: prefix + UUID().uuidString)
        XCTAssertEqual(writes, 2, "An unrelated warning cannot retry the retained writer")
        await sessionLinkHost.retryRetainedAgentHostDrain(warningID: prefix + drain.recoveryID.uuidString)
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertEqual(writes, 3)
        XCTAssertEqual(resumedVisits, 1)
        let oldResume = try XCTUnwrap(scheduledResume, "A released drain schedules the latest queued visit")
        XCTAssertFalse(sessionLinkHost.hasPreparedRuntime(visitID))
        sessionLinkHost.queuePreparedRuntimeVisit(visitID, intent: nil) { XCTFail("Passive readiness must not enqueue a visit") }
        XCTAssertTrue(sessionLinkHost.isRuntimeVisitIntentCurrent(visitID, intent: queued))
        let direct = sessionLinkHost.beginRuntimeVisitIntent(visitID)
        XCTAssertTrue(sessionLinkHost.isRuntimeVisitIntentCurrent(visitID, intent: direct))
        await oldResume()
        XCTAssertEqual(productionVisitCount, 0, "A newer direct visit supersedes the scheduled resume")
        XCTAssertEqual(reentrantVisits, 1, "Withdrawal must still apply to a visit queued for dispatch")
        XCTAssertFalse(f.session.isDirty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(f.store.retainedDrains.isEmpty)
        XCTAssertFalse(AppDelegate.hasUnsettledAgentExecution(store: f.store))
        XCTAssertEqual(drain.sessionOutcomes[cleanSibling.tabID]?.outcome, .released, "Recovery preserves the original exact sibling acknowledgement")
    }

    func testAdmissionRefusalLeavesDirtyWithoutStartingIO() async throws {
        let f = try Fixture(canonicalOnly: true)
        defer { f.cleanUp() }
        var writes = 0
        f.scope.persistence.saver = { _, _, _ in writes += 1
            return f.root
        }
        f.placement.refusal = "provider transition"
        let result = await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id)
        guard case let .failure(error) = result else { return XCTFail("An existing authority's refusal must defer persistence") }
        XCTAssertEqual(error.message, "provider transition")
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(f.session.isDirty)
        f.placement.refusal = nil
        f.scope.persistence.saver = { payload, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id).get()
        XCTAssertFalse(f.session.isDirty)
    }

    @MainActor
    private final class Placement {
        var workspace: WorkspaceModel
        var refusal: String?
        var suppressed = false
        init(_ workspace: WorkspaceModel) {
            self.workspace = workspace
        }
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9Persistence-\(UUID())")
        let store = AgentSessionRuntimeStore()
        let scope: AgentSessionRuntimeStore.Scope
        let session = AgentTabSession(tabID: UUID())
        let placement: Placement
        let creation: AgentSessionCreationHandle?

        init(fresh: Bool = false, canonicalOnly: Bool = false) throws {
            let workspace = WorkspaceModel(name: "Headless persistence", repoPaths: [], customStoragePath: root)
            placement = Placement(workspace)
            scope = store.makeScope()
            let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
            if fresh { creation = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspace.id)) }
            else { creation = nil
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
            session.runState = .completed
            session.setItemsSilently([
                AgentChatItem(kind: .user, text: "Persist me without a window", sequenceIndex: 0),
                AgentChatItem(kind: .assistant, text: "A real saved response", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            session.nextSequenceIndex = 2
            session.isDirty = true
            scope.replaceSessions([session.tabID: session])
            let placement = placement
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id,
                workspaceWithID: { !canonicalOnly && $0 == placement.workspace.id ? placement.workspace : nil },
                displayName: { _ in "Headless persistence" }, isSuppressed: { placement.suppressed },
                attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
            )
            scope.persistence.composition = storage.persistenceComposition(
                scope: scope, saveAdmission: { _ in placement.refusal },
                canonicalStorage: canonicalOnly ? .init(workspaceID: workspace.id, readWorkspace: { _ in placement.workspace }) : nil
            )
        }

        func cleanUp() {
            session.saveDebounceTask?.cancel()
            try? FileManager.default.removeItem(at: root)
        }
    }
}
